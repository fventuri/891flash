// Run with Node 22.7+ (ES module syntax detection), no browser or radio.
import test from 'node:test';
import assert from 'node:assert/strict';
import { flashDsp, flashFirmware, FIRMWARE_SIZE, prepareImage, validateDSP } from './web/src/flash.js';
import { decodeSFL } from './web/src/sfl.js';
import { applyPatch, applyPatches, hexToBytes, isTargetStackable, parseDSP, serializeDSP, sha256hex } from './web/src/patch.js';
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
    put(0, 28); put(8, 0x11802000); put(12, 4); put(16, 0x11802000); put(20, 1);
    for (const [off, n] of Object.entries(fields)) put(off, n);
    put(4, data.subarray(8).reduce((sum, b) => sum + b, 0));
    return data;
  };
  await flashDsp(radio(), { firmware: table(), dryRun: true });
  const corrupt = table(); corrupt[20]++;
  for (const firmware of [new Uint8Array(), corrupt, table({ 0: 27 }), table({ 8: 0x11802004 }),
    table({ 12: 0 }), table({ 12: 0xffffffff }), table({ 24: 4 })])
    await assert.rejects(flashDsp({}, { firmware }), /DSP/);
});

test('validateDSP enforces stock/scope/eq pass, L2 bounds, l2_unloaded_low exclusion, and 192 KiB NOR ceiling', async () => {
  const mk = (entry, specs) => serializeDSP(entry, specs.map(([addr, size]) => ({ addr, data: new Uint8Array(size) })));

  // Exact section layout of stock AH065_V0205.dat (124,260 B) and ft891_scope (127,988 B).
  const stockSpecs = [
    [0x11802000, 512],
    [0x11802200, 86528],
    [0x1181d090, 6856],
    [0x1181eb60, 132],
    [0x1181ebe4, 96],
    [0x11817400, 13836],
    [0x1181aa10, 9856],
    [0x11833448, 6364],
  ];
  const stock = mk(0x11816f00, stockSpecs);
  assert.equal(stock.length, 124260);
  validateDSP(stock);
  await prepareImage('dsp', { firmware: stock });
  await flashDsp(radio(), { firmware: stock, dryRun: true });

  const scope = mk(0x11816f00, [...stockSpecs, [0x1183f000, 0x0e88]]);
  assert.equal(scope.length, 127988);
  validateDSP(scope);
  await prepareImage('dsp', { firmware: scope });
  await flashDsp(radio(), { firmware: scope, dryRun: true });

  // Sections targeting reserved l2_unloaded_low [0x11800000, 0x11802000) must fail loudly.
  for (const specs of [
    [[0x11800000, 4], [0x11802000, 4]],
    [[0x11800020, 16], [0x11802000, 4]],
    [[0x11801ffc, 4], [0x11802000, 4]],
    [[0x11801ff8, 16]],
  ]) {
    const bad = mk(0x11802000, specs);
    assert.throws(() => validateDSP(bad), /l2_unloaded_low/);
    await assert.rejects(flashDsp({}, { firmware: bad }), /l2_unloaded_low/);
  }

  // Sections targeting outside C6746 L2 SRAM [0x11800000, 0x11840000) must fail loudly.
  for (const specs of [
    [[0x11802000, 4], [0x60000000, 4]],
    [[0x11802000, 4], [0x11840000, 4]],
    [[0x11802000, 4], [0x1183fffc, 8]],
    [[0x117ffffc, 8], [0x11802000, 4]],
  ]) {
    const bad = mk(0x11802000, specs);
    assert.throws(() => validateDSP(bad), /outside C6746 L2 SRAM/);
    await assert.rejects(flashDsp({}, { firmware: bad }), /outside C6746 L2 SRAM/);
  }

  // Unaligned or overlapping sections fail loudly.
  assert.throws(() => validateDSP(mk(0x11802002, [[0x11802002, 4]])), /unaligned/);
  assert.throws(() => validateDSP(mk(0x11802000, [[0x11802000, 6]])), /unaligned/);
  assert.throws(() => validateDSP(mk(0x11802000, [[0x11802000, 16], [0x11802008, 16]])), /overlapping/);

  // 3-sector NOR ceiling: 144,628 B (ft891_eq size) and exact 196,608 B pass; 196,612 B fails by default, passes with allowOversizeDsp.
  const eqSized = mk(0x11802000, [[0x11802000, 144628 - 24]]);
  assert.equal(eqSized.length, 144628);
  validateDSP(eqSized);
  const exactCeiling = mk(0x11802000, [[0x11802000, 0x30000 - 24]]);
  assert.equal(exactCeiling.length, 196608);
  validateDSP(exactCeiling);

  const oversize = mk(0x11802000, [[0x11802000, 0x30000 - 20]]);
  assert.equal(oversize.length, 196612);
  assert.throws(() => validateDSP(oversize), /192 KiB/);
  await assert.rejects(flashDsp({}, { firmware: oversize }), /192 KiB/);
  validateDSP(oversize, { allowOversizeDsp: true });
  await prepareImage('dsp', { firmware: oversize, allowOversizeDsp: true });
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

function toHex(bytes) {
  return Array.from(bytes, (b) => b.toString(16).padStart(2, '0')).join('');
}

function makeLegacyDatPatch(base, mod) {
  const regions = [];
  const n = Math.min(base.length, mod.length);
  let i = 0;
  while (i < n) {
    if (base[i] !== mod[i]) {
      let j = i + 1;
      while (j < n && base[j] !== mod[j]) j++;
      regions.push({
        offset: '0x' + i.toString(16),
        expect: toHex(base.subarray(i, j)),
        hex: toHex(mod.subarray(i, j)),
      });
      i = j;
    } else {
      i++;
    }
  }
  if (mod.length > base.length) {
    regions.push({
      offset: '0x' + base.length.toString(16),
      hex: toHex(mod.subarray(base.length)),
    });
  }
  return regions;
}

test('parseDSP rejects malformed, unaligned, out-of-L2, and overlapping .dat images', () => {
  const good = serializeDSP(0x11802000, [{ addr: 0x11802000, data: Uint8Array.of(1, 2, 3, 4, 5, 6, 7, 8) }]);
  const parsed = parseDSP(good);
  assert.equal(parsed.entry, 0x11802000);
  assert.equal(parsed.sections.length, 1);

  const rehash = (b) => {
    const v = new DataView(b.buffer, b.byteOffset, b.byteLength);
    v.setUint32(0, b.length, true);
    v.setUint32(4, b.subarray(8).reduce((s, x) => (s + x) >>> 0, 0), true);
    return b;
  };
  const mutate = (fn) => { const b = new Uint8Array(good); fn(b, new DataView(b.buffer)); return b; };

  const badCases = [
    new Uint8Array(8),
    mutate((b, v) => v.setUint32(0, b.length - 1, true)),
    mutate((b) => { b[4] ^= 0xff; }),
    mutate((b, v) => { v.setUint32(8, 0, true); rehash(b); }),
    mutate((b, v) => { v.setUint32(8, 0x11803000, true); rehash(b); }),
    rehash(new Uint8Array([...good, 0, 0, 0, 0])),
    rehash(good.slice(0, -4)),
    mutate((b, v) => { v.setUint32(8, 0x11802002, true); v.setUint32(16, 0x11802002, true); rehash(b); }),
    mutate((b, v) => { v.setUint32(8, 0x117ffffc, true); v.setUint32(16, 0x117ffffc, true); rehash(b); }),
    mutate((b, v) => { v.setUint32(8, 0x1183fffc, true); v.setUint32(16, 0x1183fffc, true); rehash(b); }),
    serializeDSP(0x11802000, [
      { addr: 0x11800000, data: new Uint8Array(4) },
      { addr: 0x11802000, data: new Uint8Array(8) },
    ]),
    serializeDSP(0x11802000, [
      { addr: 0x11801ffc, data: new Uint8Array(4) },
      { addr: 0x11802000, data: new Uint8Array(8) },
    ]),
    serializeDSP(0x11802000, [
      { addr: 0x11802000, data: new Uint8Array(16) },
      { addr: 0x11802008, data: new Uint8Array(16) },
    ]),
  ];
  for (const bad of badCases) {
    assert.throws(() => parseDSP(bad));
  }
});

test('DSP dat-l2 solo, dat-l2 stacking, legacy dat lift, overlap errors and 192 KiB ceiling', async () => {
  const sec0 = new Uint8Array(64).fill(0x11);
  const sec1 = new Uint8Array(32).fill(0x22);
  const stock = serializeDSP(0x11802000, [
    { addr: 0x11802000, data: sec0 },
    { addr: 0x11810000, data: sec1 },
  ]);
  const stockHash = await sha256hex(stock);

  const caveA = new Uint8Array(16).fill(0xa1);
  const sec0A = new Uint8Array(sec0);
  sec0A.set([0xaa, 0xbb, 0xcc], 0x10);
  const wantSoloA = serializeDSP(0x11802000, [
    { addr: 0x11802000, data: sec0A },
    { addr: 0x11810000, data: sec1 },
    { addr: 0x1183e000, data: caveA },
  ]);
  const soloAHash = await sha256hex(wantSoloA);

  const patchA = {
    id: 'mod-a', name: 'Mod A', dsp_release: '02-05', hardware_guard: { min_dsp: '02-05' },
    targets: {
      dsp: {
        format: 'dat-l2', base_name: 'stock.dat', base_size: stock.length,
        base_sha256: stockHash, result_sha256: soloAHash,
        sections: [{ address: '0x1183e000', hex: toHex(caveA) }],
        regions: [{ offset: '0x11802010', expect: '111111', hex: 'aabbcc' }],
      },
    },
  };
  assert.equal(isTargetStackable(patchA.targets.dsp), true);

  // Solo dat-l2 via applyPatch and applyPatches.
  const soloRes = await applyPatch(stock, patchA, { target: 'dsp' });
  assert.deepEqual(soloRes.image, wantSoloA);
  assert.equal(soloRes.resultHash, soloAHash);

  const caveB = new Uint8Array(12).fill(0xb2);
  const patchB = {
    id: 'mod-b', name: 'Mod B',
    targets: {
      dsp: {
        format: 'dat-l2', base_name: 'stock.dat', base_size: stock.length, base_sha256: stockHash,
        sections: [{ address: '0x1183d000', hex: toHex(caveB) }],
        regions: [{ offset: '0x11810004', expect: '2222', hex: 'ddee' }],
      },
    },
  };

  // Stack dat-l2 + dat-l2 in BOTH orders.
  const eA = { patch: patchA, target: 'dsp', name: 'Mod A' };
  const eB = { patch: patchB, target: 'dsp', name: 'Mod B' };
  for (const order of [[eA, eB], [eB, eA]]) {
    const { image: stacked, applied } = await applyPatches(stock, order);
    assert.equal(applied.length, 2);
    const p = parseDSP(stacked);
    assert.equal(p.sections.length, 4);
    assert.deepEqual([...p.sections[0].data.subarray(0x10, 0x13)], [0xaa, 0xbb, 0xcc]);
    assert.deepEqual([...p.sections[1].data.subarray(0x04, 0x06)], [0xdd, 0xee]);
    const byAddr = new Map(p.sections.slice(2).map((s) => [s.addr, s.data]));
    assert.deepEqual(byAddr.get(0x1183e000), caveA);
    assert.deepEqual(byAddr.get(0x1183d000), caveB);
  }

  // Legacy "dat" patch + "dat-l2" patch in BOTH orders.
  const legacySec0 = new Uint8Array(sec0);
  legacySec0.set([0x13, 0x9c, 0x60], 0x20);
  const legacyCave = new Uint8Array(24).fill(0x5a);
  const legacyMod = serializeDSP(0x11802000, [
    { addr: 0x11802000, data: legacySec0 },
    { addr: 0x11810000, data: sec1 },
    { addr: 0x1183f000, data: legacyCave },
  ]);
  const legacyPatch = {
    id: 'legacy-scope', name: 'Legacy Scope',
    targets: {
      dsp: {
        format: 'dat', base_name: 'stock.dat', base_size: stock.length,
        result_size: legacyMod.length, base_sha256: stockHash,
        result_sha256: await sha256hex(legacyMod),
        regions: makeLegacyDatPatch(stock, legacyMod),
      },
    },
  };
  assert.equal(isTargetStackable(legacyPatch.targets.dsp), true);
  const eLegacy = { patch: legacyPatch, target: 'dsp', name: 'Legacy Scope' };
  for (const order of [[eLegacy, eA], [eA, eLegacy]]) {
    const { image: stacked } = await applyPatches(stock, order);
    const p = parseDSP(stacked);
    assert.equal(p.sections.length, 4);
    assert.deepEqual([...p.sections[0].data.subarray(0x10, 0x13)], [0xaa, 0xbb, 0xcc]);
    assert.deepEqual([...p.sections[0].data.subarray(0x20, 0x23)], [0x13, 0x9c, 0x60]);
    const byAddr = new Map(p.sections.slice(2).map((s) => [s.addr, s.data]));
    assert.deepEqual(byAddr.get(0x1183f000), legacyCave);
    assert.deepEqual(byAddr.get(0x1183e000), caveA);
  }

  // Legacy "dat" missing expect on in-base region is not stackable second.
  const legacyNoExp = structuredClone(legacyPatch);
  legacyNoExp.id = 'legacy-noexp';
  for (const r of legacyNoExp.targets.dsp.regions) delete r.expect;
  assert.equal(isTargetStackable(legacyNoExp.targets.dsp), false);
  await assert.rejects(
    applyPatches(stock, [eA, { patch: legacyNoExp, target: 'dsp', name: 'NoExp' }]),
    /no "expect" bytes/,
  );

  // Hook overlap and cave overlap errors.
  const hookOverlap = {
    id: 'hook-ov', name: 'Hook Overlap',
    targets: {
      dsp: {
        format: 'dat-l2', base_name: 'stock.dat', base_size: stock.length, base_sha256: stockHash,
        regions: [{ offset: '0x11802011', expect: '11', hex: '99' }],
      },
    },
  };
  await assert.rejects(
    applyPatches(stock, [eA, { patch: hookOverlap, target: 'dsp', name: 'Hook Overlap' }]),
    /expected|overlaps/,
  );

  const caveOverlap = {
    id: 'cave-ov', name: 'Cave Overlap',
    targets: {
      dsp: {
        format: 'dat-l2', base_name: 'stock.dat', base_size: stock.length, base_sha256: stockHash,
        sections: [{ address: '0x1183e008', hex: toHex(new Uint8Array(16)) }],
      },
    },
  };
  await assert.rejects(
    applyPatches(stock, [eA, { patch: caveOverlap, target: 'dsp', name: 'Cave Overlap' }]),
    /overlaps/,
  );

  // 192 KiB (0x30000) ceiling rejected by default, allowed with allowOversizeDsp.
  const bigStock = serializeDSP(0x11802000, [{ addr: 0x11802000, data: new Uint8Array(0x2f000) }]);
  const bigPatch = {
    id: 'big', name: 'Big',
    targets: {
      dsp: {
        format: 'dat-l2', base_name: 'big.dat', base_size: bigStock.length,
        base_sha256: await sha256hex(bigStock),
        sections: [{ address: '0x11834000', hex: toHex(new Uint8Array(0x2000)) }],
      },
    },
  };
  await assert.rejects(applyPatch(bigStock, bigPatch, { target: 'dsp' }), /192 KiB/);
  const okBig = await applyPatch(bigStock, bigPatch, { target: 'dsp', allowOversizeDsp: true });
  assert.ok(okBig.image.length > 0x30000);
});
