// Run with Node 22.7+ (ES module syntax detection), no browser or radio.
import test from 'node:test';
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
    0x20: packet(0x30, 15, 1, 13, 52, 67, 48, 51, ...new Array(9).fill(0)),
    0x27: packet(0x37, 2, 0, 128), 0x4f: packet(0x5f, 2, 0, 0),
    0x4b: packet(0x5b, 4, 0, 0, 1, 0xce), // 7 + 200 + 255
    ...overrides,
  };
  return {
    open() {}, reopen() {}, clearInput() {},
    send(bytes) { this.cmd = bytes[0] === 0x50 && bytes.length === 6 ? 'end' : bytes[0]; },
    readExactly(n) {
      const data = this.cmd in replies ? replies[this.cmd] : [6];
      if (!data) return null;
      assert.equal(data.length, n);
      return Uint8Array.from(data);
    },
  };
}

test('programming requires a final ACK and matching User MAT sum', async () => {
  const run = (r) => flashFirmware(radio(r), { target: 'main', firmware: image() });
  await run({});
  for (const end of [null, [0x15]]) await assert.rejects(run({ end }), /end-of-transfer/);
  for (const reply of [null, packet(0x5b, 4, 0, 0, 1, 0xcf), packet(0x5a, 4, 0, 0, 1, 0xce),
    packet(0x5b, 3, 0, 0, 1, 0xce), [0x5b, 4, 0, 0, 1, 0xce, 0]])
    await assert.rejects(run({ 0x4b: reply }), /User MAT|timeout/);
  for (const [cmd, n] of [[0x20, 18], [0x27, 5], [0x4f, 5]])
    await assert.rejects(run({ [cmd]: new Uint8Array(n) }), /checksum/);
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

test('readback is bounded, checks each reply and compares even the last byte', async () => {
  const firmware = image();
  const expected = 'main:' + await sha256hex(firmware);
  for (const [fault, failure, requested] of [
    ['valid', null, FIRMWARE_SIZE], ['disabled', null, 0], ['sum', /sum mismatch/, 0],
    ['unsupported', /unsupported/, 1024], ['timeout', /timeout/, 1024],
    ['count', /invalid read count/, 1024], ['short header', /truncated/, 1024],
    ['short data', /truncated/, 1024], ['checksum', /bad read reply checksum/, 1024],
    ['corruption', /flash data mismatch/, FIRMWARE_SIZE],
  ]) {
    const base = radio(fault === 'sum' ? { 0x4b: packet(0x5b, 4, 0, 0, 0, 0) } : {});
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
        if (fault === 'corruption' && next === firmware.length) {
          reply[1027]++; reply[1028]--; // preserves both sums
        }
      },
      readExactly(n, timeout) {
        if (base.cmd === 'end') finished = true;
        if (base.cmd === 0x4b) sumChecked = true;
        if (base.cmd !== 0x52) return base.readExactly(n);
        assert.ok(timeout > 0 && timeout <= 3000 && n <= 1025);
        if (fault === 'timeout') return null;
        const chunk = reply.subarray(0, n);
        reply = reply.subarray(n);
        return chunk;
      },
    };
    const logs = [];
    const run = flashFirmware(fake, { target: 'main', firmware, expected, readback: fault !== 'disabled',
      ui: { log: msg => logs.push(msg) } });
    if (failure) {
      await assert.rejects(run, failure);
      assert.doesNotMatch(logs.join(' '), /successfully|readback matched/);
    } else {
      await run;
      assert.match(logs.join(' '), fault === 'valid' ? /readback matched all 384 KiB/ : /checksum only/);
    }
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
