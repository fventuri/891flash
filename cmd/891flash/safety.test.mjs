// Run with Node 22.7+ (ES module syntax detection), no browser or radio.
import test from 'node:test';
import { blockMap } from './boot-fixture.mjs';
import assert from 'node:assert/strict';
import { flashDsp, flashFirmware, FIRMWARE_SIZE, prepareImage } from './web/src/flash.js';
import { decodeSFL } from './web/src/sfl.js';
import { applyPatch, applyPatches, hexToBytes, sha256hex } from './web/src/patch.js';
import { WebSerialTransport } from './web/src/transport.js';

function packet(...body) {
  return Uint8Array.of(...body, -body.reduce((sum, b) => sum + b, 0));
}

function image(vector = 0x7c8) {
  const data = new Uint8Array(FIRMWARE_SIZE);
  new DataView(data.buffer).setUint32(0, vector);
  data[data.length - 1] = 255;
  return data;
}

// Exercise the public writer through the last block, marker and sum check.
function radio(overrides = {}) {
  const replies = {
    0: [0], 0x55: [0xe6],
    0x20: packet(0x30, 15, 1, 13, ...Buffer.from('4C03R5F61653R')),
    0x25: packet(0x35, 9, 1, 0, 0, 0, 0, 0, 5, 255, 255),
    0x26: blockMap(),
    0x27: packet(0x37, 2, 0, 128), 0x4f: packet(0x5f, 2, 0, 0),
    0x4b: null, // each successful completion case must supply its own total
    ...overrides,
  };
  return {
    open() {}, reopen() {}, clearInput() {}, drainTail() { return []; },
    send(bytes) { this.cmd = bytes[0] === 0x50 && bytes.length === 6 ? 'end' : bytes[0]; },
    readExactly(n, timeout) {
      const data = this.cmd in replies ? replies[this.cmd] : [6];
      if (!data) return null;
      if (this.cmd === 0x26) {
        assert.ok(timeout > 0 && timeout <= 500 && n <= 194);
        replies[0x26] = data.slice(n);
        return data.slice(0, n);
      }
      assert.equal(data.length, n);
      return Uint8Array.from(data);
    },
  };
}

test('programming requires readback, a final ACK and valid User MAT framing', async () => {
  const run = (r) => flashFirmware(radio(r), { target: 'panel', firmware: image(0x10f6), readback: true });
  for (const [target, vector] of [['main', 0x7c8], ['panel', 0x10f6]]) {
    await assert.rejects(flashFirmware({}, { target, firmware: image(vector) }), /requires same-session readback/);
  }
  for (const end of [null, [0x15]]) await assert.rejects(run({ end }), /end-of-transfer/);
  for (const reply of [null, packet(0x5a, 4, 0, 0, 1, 0xce),
    packet(0x5b, 3, 0, 0, 1, 0xce), [0x5b, 4, 0, 0, 1, 0xce, 0]])
    await assert.rejects(run({ 0x4b: reply }), /User MAT|timeout/);
  for (const [cmd, n] of [[0x20, 18], [0x27, 5], [0x4f, 5]])
    await assert.rejects(run({ [cmd]: new Uint8Array(n) }), /checksum/);
});

test('inquiry logs product and inclusive bounds; unknown geometry stops before selections', async () => {
  const valid = packet(0x35, 9, 1, 0, 0, 0, 0, 0, 5, 255, 255);
  const bad = valid.slice(); bad[11]++;
  for (const [overrides, error] of [
    [{}, null],
    [{ 0x20: packet(0x30, 15, 1, 13, ...Buffer.from('4C03R5F61654R')) }, /Unexpected device/],
    [{ 0x25: packet(0x35, 9, 1, 0, 0, 0, 0, 0, 7, 255, 255) }, /0x7ffff/],
    [{ 0x25: packet(0x35, 9, 1, 0, 0, 0, 1, 0, 5, 255, 255) }, /geometry/],
    [{ 0x25: packet(0x35, 9, 1, 0, 0, 0, 0, 0, 6, 0, 0) }, /geometry/],
    [{ 0x25: packet(0x35, 9, 2, 0, 0, 0, 0, 0, 5, 255, 255) }, /one User MAT/],
    [{ 0x25: packet(0x34, 9, 1, 0, 0, 0, 0, 0, 5, 255, 255) }, /header/],
    [{ 0x25: packet(0x35, 8, 1, 0, 0, 0, 0, 0, 5, 255, 255) }, /header/],
    [{ 0x25: bad }, /checksum/], [{ 0x25: null }, /timeout/],
  ]) {
    const commands = [], logs = [], t = radio(overrides);
    const send = t.send.bind(t);
    t.send = bytes => { commands.push(bytes[0]); send(bytes); };
    const run = flashFirmware(t, { target: 'main', firmware: image(), dryRun: !error, readback: Boolean(error),
      ui: { log: msg => logs.push(msg) } });
    if (error) await assert.rejects(run, error);
    else {
      await run;
      assert.match(logs.join(' '), /4C03R5F61653R.*0x0..0x5ffff inclusive/);
    }
    const expected = [0, 0x55, 0x20];
    if (!overrides[0x20]) expected.push(0x27, 0x25);
    if (!error || overrides[0x25]?.[8] === 7) expected.push(0x26);
    assert.deepEqual(commands, expected);
  }
});

test('collect bounded maps and stop on invalid framing or geometry, even on a live attempt', async () => {
  const bad = blockMap(); bad[12]++;
  const gap = blockMap(); gap[7]++; gap[gap.length - 1]--;
  const count = blockMap(); count[3]--; count[count.length - 1]++;
  for (const map of [bad, gap, count, blockMap(2, 16), blockMap().slice(0,-1), null,
    [0x80,0x26], [0x36,255], [0x36,0,0,0], [0x36,112]]) {
    const t = radio({ 0x26: map });
    let info;
    await assert.rejects(flashFirmware(t, { target: 'main', firmware: image(), readback: true,
      ui: { diagnostics: d => { info = d; } } }), /erase|geometry/i);
    assert.equal(info.phase, 'erase-map');
    assert.equal(info.outcome, 'stopped');
    assert.deepEqual(info.userMat, { first: 0, last: 0x5ffff });
    assert.equal(t.cmd, 0x26);
  }
  for (const width of [1, 2, 3]) {
    let report;
    await flashFirmware(radio({ 0x26: blockMap(width) }), { target: 'main', dryRun: true,
      ui: { diagnostics: d => { report = d; throw new Error('render failure'); } } });
    assert.equal(report.device, '4C03R5F61653R');
    assert.equal(report.unitBytes, 128);
    assert.equal(report.blockLengthBytes, width);
    assert.equal(report.eraseBlocks.length, 14);
    assert.equal(report.outcome, 'inquiries-complete');
    assert.equal(report.eraseAttempted, false);
    assert.equal(report.eraseAck, false);
  }
});

test('reject invalid device count, length, ASCII and code before any more commands', async () => {
  for (const [count, length, product] of [[2, 13, '4C03R5F61653R'], [1, 4, '4C03R5F61653R'],
    [1, 13, '4C03R5F61653\0'], [1, 13, '4C04R5F61653R']]) {
    const t = radio({ 0x20: packet(0x30, 15, count, length, ...Buffer.from(product)) });
    await assert.rejects(flashFirmware(t, { target: 'main', firmware: image(), readback: true }), /device/);
    assert.equal(t.cmd, 0x20);
  }
});

test('no completion or readback after interrupted programming', async () => {
  for (const cmd of [0x50, 'end']) {
    for (const reply of [null, [0x15]]) {
      const t = radio({ [cmd]: reply });
      await assert.rejects(flashFirmware(t, { target: 'main', firmware: image(), readback: true }), /ACK|end-of-transfer/);
      assert.equal(t.cmd, cmd);
    }
  }
});

test('dry run validates the selected board before opening serial', async () => {
  for (const [target, vector, other] of [['main', 0x7c8, 0x10f6], ['panel', 0x10f6, 0x7c8]]) {
    await flashFirmware(radio(), { target, firmware: image(vector), dryRun: true });
    for (const bad of [other, 0, 0xffffffff, 0x1234])
      await assert.rejects(flashFirmware({}, { target, firmware: image(bad), dryRun: true }), /reset vector/);
    await assert.rejects(flashFirmware({}, { target, firmware: new Uint8Array(1) }), /size/);
  }
});

test('preflight binds the final bytes to a board and takes a private copy', async () => {
  const firmware = image();
  const digest = await sha256hex(firmware);
  const expected = 'main:' + digest;
  const opts = { target: 'main', firmware, expected };
  await assert.rejects(prepareImage('main', { ...opts, firmware: firmware.buffer }), /Uint8Array/);
  const prepared = prepareImage('main', opts);
  firmware[100]++;
  assert.deepEqual(await prepared, image());
  for (const dryRun of [true, false]) {
    // No port functions: these must fail before an open or erase attempt.
    await assert.rejects(flashFirmware({}, { ...opts, dryRun }), /SHA-256 mismatch/);
    for (const pin of ['panel:' + digest, digest, 'main:abc', expected + '0'])
      await assert.rejects(flashFirmware({}, { ...opts, firmware: image(), expected: pin, dryRun }), /SHA-256 mismatch/);
  }
  await assert.rejects(flashFirmware({}, { target: 'main', dryRun: true, expected }), /Firmware required/);
  await assert.rejects(flashFirmware({}, { ...opts, dryRun: true, readback: true }), /real MAIN/);
  await assert.rejects(flashDsp({}, { ...opts, readback: true }), /real MAIN/);
  const logs = [];
  await flashFirmware(radio(), { target: 'main', dryRun: true, ui: { log: msg => logs.push(msg) } });
  assert.match(logs.join(' '), /Handshake only: no image/);
});

// Synthetic totals: #190 MAIN and the stock PANEL PC calculation, not a
// PANEL hardware observation. Use compensating corruption in the final block.
for (const [target, vector, rawTotal, pcTotal] of [
  ['main', 0x7c8, 0x03f60950, 0x05f40950],
  ['panel', 0x10f6, 0x056805cc, 0x076605cc],
]) test(target + ': require the updater total and every readback byte', async () => {
  const firmware = image(vector);
  for (let i = 4, left = rawTotal - (vector >> 8) - (vector & 255) - 255; left > 0; i++) {
    firmware[i] = Math.min(255, left);
    left -= firmware[i];
  }
  const expected = target + ':' + await sha256hex(firmware);
  const sumReply = n => packet(0x5b, 4, n >>> 24, n >>> 16 & 255, n >>> 8 & 255, n & 255);
  const raw = sumReply(rawTotal);
  const reported = sumReply(pcTotal);
  const bad = reported.slice(); bad[6]++;
  for (const [fault, failure, requested, sum = raw] of [
    ['valid', null, FIRMWARE_SIZE, reported],
    ['raw', /Readback matched all 384 KiB.*sum mismatch/, FIRMWARE_SIZE, raw],
    ['off by one', /sum mismatch/, FIRMWARE_SIZE, sumReply(pcTotal + 1)],
    ['sum', /sum mismatch/, FIRMWARE_SIZE, packet(0x5b, 4, 0, 0, 0, 0)],
    ['malformed', /checksum/, 0, bad], ['missing', /timeout/, 0, null],
    ['wrong byte', /User MAT .*raw image .*flash data mismatch/, 1024, reported],
    ['corruption', /flash data mismatch/, FIRMWARE_SIZE, reported],
    ['unsupported', /unsupported/, 1024, reported], ['short data', /truncated/, 1024, reported],
    ['unsupported', /unsupported/, 1024], ['timeout', /timeout/, 1024],
    ['count', /invalid read count/, 1024], ['short header', /truncated/, 1024],
    ['short data', /truncated/, 1024], ['checksum', /bad read reply checksum/, 1024],
    ['corruption', /flash data mismatch/, FIRMWARE_SIZE],
  ]) {
    const base = radio({ 0x4b: sum });
    let next = 0, reply, finished = false, sumChecked = false;
    const fake = {
      ...base,
      send(bytes) {
        base.send(bytes);
        if (base.cmd !== 0x52) return;
        assert.ok(finished && sumChecked);
        assert.equal(bytes.length, 12);
        assert.deepEqual([...bytes.slice(0, 3)], [0x52, 9, 1]);
        assert.equal(bytes.reduce((a, b) => a + b, 0) & 255, 0);
        const fields = new DataView(bytes.buffer, bytes.byteOffset);
        assert.equal(fields.getUint32(3), next);
        assert.equal(fields.getUint32(7), 1024);
        reply = packet(0x52, 0, 0, 4, 0, ...firmware.subarray(next, next + 1024));
        next += 1024;
        if (fault === 'unsupported') reply = Uint8Array.of(0xd2, 0x2b);
        if (fault === 'count') reply[1] = 255;
        if (fault === 'short header') reply = reply.slice(0, 3);
        if (fault === 'short data') reply = reply.slice(0, -2);
        if (fault === 'checksum') reply[reply.length - 1]++;
        if (fault === 'wrong byte') { reply[5]--; reply[reply.length - 1]++; }
        if (fault === 'corruption' && next === firmware.length) {
          reply[1027]++; reply[1028]--; // preserves both sums
        }
      },
      readExactly(n, timeout) {
        if (base.cmd === 'end') finished = true;
        if (base.cmd === 0x4b) sumChecked = true;
        if (base.cmd !== 0x52) return base.readExactly(n, timeout);
        assert.ok(timeout > 0 && timeout <= 3000 && n <= 1025);
        if (fault === 'timeout') return null;
        const chunk = reply.subarray(0, n);
        reply = reply.subarray(n);
        return chunk;
      },
    };
    const logs = [];
    let report;
    const run = flashFirmware(fake, { target, firmware, expected, readback: true,
      ui: { log: msg => logs.push(msg), diagnostics: d => { report = d; } } });
    if (failure) {
      await assert.rejects(run, failure);
      assert.doesNotMatch(logs.join(' '), /successfully|readback matched|Power OFF/i);
    } else {
      await run;
      assert.match(logs.join(' '), /Readback matched all 384 KiB/);
      assert.equal(report.expectedSum, pcTotal);
      assert.equal(report.baud, target === 'panel' ? 19200 : 57600);
      assert.equal(report.sumDelta, 0x01fe0000);
      assert.equal(target + ':' + report.imageSha256, expected);
      assert.equal(report.vector, vector);
      assert.equal(report.rawSum, rawTotal);
      assert.equal(report.reportedSum, report.expectedSum);
      assert.equal(report.matchedBytes, FIRMWARE_SIZE);
    }
    assert.equal(report.outcome, failure ? 'stopped' : 'complete');
    assert.equal(report.blockAcks, 3072);
    assert.ok(report.eraseAttempted && report.endAck && report.eraseAck);
    assert.equal(report.status.length, 3);
    assert.ok(!('firmware' in report) && !('port' in report));
    assert.equal(next, requested, fault);
  }
});

test('DSP checks length, checksum, sections, entry and terminator before sync', async () => {
  const table = (fields = {}) => {
    const data = new Uint8Array(28);
    const put = (off, n) => new DataView(data.buffer).setUint32(off, n, true);
    put(0, 28); put(8, 0x1000); put(12, 4); put(16, 0x1000); put(20, 1);
    for (const [off, n] of Object.entries(fields)) put(off, n);
    put(4, data.subarray(8).reduce((sum, b) => sum + b, 0));
    return data;
  };
  await flashDsp(radio(), { firmware: table(), dryRun: true });
  const corrupt = table(); corrupt[20]++;
  for (const firmware of [new Uint8Array(), corrupt, table({ 0: 27 }), table({ 8: 0x1004 }),
    table({ 12: 0 }), table({ 12: 0xffffffff }), table({ 24: 4 })])
    await assert.rejects(flashDsp({}, { firmware }), /DSP/);
});

test('SFL checks framing, line checksums, bounds and the complete image sum', () => {
  // Synthetic S0, one S1 byte at address zero, S9. Cipher continues across lines.
  const header = '; [CHECK SUM] 05F9FF02(00000-5FFFF)';
  const vs = 'VS' + String.fromCharCode(78, 90, 75, 66, 65, 70, 95, 90);
  const data = String.fromCharCode(119, 86, 89, 80, 61, 59, 54, 52, 51, 50, 72, 70);
  const end = String.fromCharCode(90, 69, 62, 66, 72, 77, 80, 82, 112, 110);
  const decode = (lines, sep = '\n') => decodeSFL(Buffer.from(lines.join(sep), 'latin1'));
  for (const sep of ['\n', '\r\n']) {
    const got = decode([header, vs, data, end], sep);
    assert.equal(got.records, 1);
    assert.equal(got.image[0], 1);
    assert.equal(got.checksum, got.expected);
  }
  for (const lines of [[], [header, data, end], [header, vs], [header, vs, data], [vs, data, end],
    [header.replace('02(', '03('), vs, data, end], [header, vs, data + 'x', end]])
    assert.throws(() => decode(lines));
  assert.throws(() => decode([header, vs, data.slice(0, -1) + 'G', end]), /checksum/);
  // S2 byte at 0x60000.
  assert.throws(() => decode([header, vs, String.fromCharCode(119, 87, 89, 81, 61, 65, 54, 52, 51, 49, 50, 54, 77, 63)]), /outside/);
});

test('patch bytes, original size and SHA are mandatory even with an explicit target', async () => {
  for (const bad of ['', '0', '0z', 'zz', 'ff 00']) assert.throws(() => hexToBytes(bad));
  const base = Uint8Array.of(1, 2);
  const hash = await sha256hex(base);
  const entry = (offset, fields = {}) => ({ target: 'main', patch: { targets: { main: {
    base_size: 2, base_sha256: hash, regions: [{ offset, hex: '03', expect: '02' }], ...fields,
  } } } });
  const first = entry('0x0', { regions: [{ offset: '0x0', hex: '03', expect: '01' }] });
  assert.deepEqual((await applyPatches(base, [first, entry('0x1')])).image, Uint8Array.of(3, 3));
  for (const item of [entry('1'), entry('0x1z'), entry('0x1', { base_size: 3 }), entry('0x1', { base_sha256: '' }), entry('0x1', { base_sha256: 'bad' })]) {
    await assert.rejects(applyPatch(base, item.patch, { target: 'main' }));
    await assert.rejects(applyPatches(base, [first, item]));
  }
  await assert.rejects(applyPatches(base, [first, first]));
  assert.deepEqual(base, Uint8Array.of(1, 2));
  await assert.rejects(applyPatches(base.buffer, [first]), /Uint8Array/);
  const pending = applyPatches(base, [first]);
  base[1] = 9;
  assert.deepEqual((await pending).image, Uint8Array.of(3, 2));
});

test('a successful read cancels its pending timer', async (t) => {
  const clear = t.mock.method(globalThis, 'clearTimeout');
  const tr = new WebSerialTransport({});
  const result = tr.readExactly(1, 1000);
  tr.buf = Uint8Array.of(6);
  tr._waiter();
  assert.deepEqual(await result, Uint8Array.of(6));
  assert.equal(clear.mock.callCount(), 1);
  assert.equal(tr._waiter, null);
});
