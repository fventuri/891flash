// flash.js — FT-891 firmware writer state machine (MAIN / PANEL / DSP).
//
// Port of ft891flash (Go), which was reverse-engineered from YFSW023.exe. Drives
// a Transport (see transport.js). No EINTR concerns here — that was a native
// signal issue; the browser has none. Pacing comes from ACK-gating, as before.
//
// UI hooks (all optional): ui.log(msg, level) with level 'ok'|'err'|'dim';
// ui.progress(fraction 0..1, detail).

import { sleep, hex, hexSpace } from './util.js';
import { sha256hex } from './patch.js';

export const FIRMWARE_SIZE = 0x60000; // 384 KB (MAIN and PANEL)
export const PUBLIC_BOARD_VERSIONS = Object.freeze({
  main: '01-10',
  panel: '01-01',
  dsp: '02-05',
});
export const KNOWN_DSP_V0205_SHA256 = Object.freeze({
  c5ca7361d8baa5891994c54baf94b1f879a7e504bc2a3f8f3e4181c7f7d53600: 'stock AH065_V0205.dat (V02-05)',
  ecb7f23e335c3759a2c8b412ec23c0ea8de595b3d982d13f5e6a5894388ccf80: 'bundled DSP-FFT scope image (V02-05)',
  be98a47aab00d5243cad5b03e97bdfcd8c87c8edef91ef6c318f0ccce43ee65b: 'bundled RX audio EQ v1.0 image (V02-05)',
  f27b34af250a2be1715b70860aa2f60ae27ad8a4cbc8d1b5062e7fdcf877d0ab: 'bundled RX audio EQ v2.0 image (V02-05)',
});
const BLOCK_SIZE = 128;
const XFER_CMD = 0x50;
const XFER_ACK = 0x06;

const PROGRAM_BAUD = { main: 57600, panel: 19200 };
const DSP_BAUD = 38400, DSP_SYNC = 0x07, DSP_BLOCK = 1024, DSP_ACK = 0x06;

const MODEL_ID = [0x34, 0x43, 0x30, 0x33]; // "4C03"
const PKT_ECHO_MODEL = [0x10, 0x04, 0x34, 0x43, 0x30, 0x33, 0x12];
const PKT_SEGMENT_SEL = [0x11, 0x01, 0x00, 0xee];
const PKT_CONFIG = {
  main:  [0x3f, 0x07, 0x02, 0x40, 0x04, 0x56, 0x02, 0x04, 0x02, 0x16],
  panel: [0x3f, 0x07, 0x00, 0xc0, 0x04, 0x56, 0x02, 0x04, 0x02, 0x98],
};

const ENTRY = {
  main:  'rear PGM slide switch LEFT, supply ON (blank display, do NOT press POWER)',
  panel: 'supply ON while holding [PWR/LOCK]+[BAND]+[FAST] (TX/BUSY LED orange)',
  dsp:   'PGM switch RIGHT; hold [PWR/LOCK]+[F]+[C] at power-on ("DSP WRITE MODE")',
};

/** Two's-complement sum-to-zero checksum: (-sum) & 0xFF. */
function checksum(body) {
  let sum = 0;
  for (const b of body) sum += b;
  return (-sum) & 0xff;
}

function byteSum(data) {
  return data.reduce((sum, b) => sum + b, 0) >>> 0;
}

function checkReply(r, marker, label) {
  if (r[0] !== marker || r[1] !== r.length - 3 || checksum(r) !== 0)
    throw new Error(label + ': invalid reply header or checksum: ' + hexSpace(r));
}

function validateImage(data, target) {
  if (data.length !== FIRMWARE_SIZE) throw new Error('invalid firmware size: ' + data.length);
  const vector = new DataView(data.buffer, data.byteOffset, data.byteLength).getUint32(0);
  const expected = { main: 0x7c8, panel: 0x10f6 }[target];
  if (vector !== expected)
    throw new Error(`unsupported ${target} reset vector 0x${vector.toString(16)}`);
}

function validateDSP(data) {
  const view = new DataView(data.buffer, data.byteOffset, data.byteLength);
  const word = (off) => view.getUint32(off, true);
  if (data.length <= 12 || word(0) !== data.length) throw new Error('invalid DSP .dat length');
  if (word(4) !== byteSum(data.subarray(8))) throw new Error('DSP .dat checksum mismatch');
  const entry = word(8);
  let loaded = false;
  for (let off = 12; off + 4 <= data.length;) {
    const size = word(off);
    if (size === 0) {
      if (off + 4 !== data.length || !entry || entry === 0xffffffff || !loaded)
        throw new Error('invalid DSP entry point or terminator');
      return;
    }
    if (off + 8 + size > data.length) throw new Error('truncated DSP section');
    const addr = word(off + 4);
    if (entry >= addr && entry < addr + size) loaded = true;
    off += 8 + size;
  }
  throw new Error('missing DSP terminator');
}

export function parseBoardVersion(raw) {
  const s = String(raw || '').trim().replace(/^v/i, '');
  if (!/^\d{2}-\d{2}$/.test(s)) {
    throw new Error(`Invalid board version "${raw}" (expected VV-RR, e.g. 02-05)`);
  }
  const major = Number(s.slice(0, 2));
  const minor = Number(s.slice(3, 5));
  return { major, minor, canonical: s };
}

export function compareBoardVersions(a, b) {
  const pa = parseBoardVersion(a);
  const pb = parseBoardVersion(b);
  if (pa.major !== pb.major) return pa.major < pb.major ? -1 : 1;
  if (pa.minor !== pb.minor) return pa.minor < pb.minor ? -1 : 1;
  return 0;
}

export function checkBoardDowngrade(target, installedVersion, { imageVersion = '', imageSha256 = '' } = {}) {
  const pubVer = PUBLIC_BOARD_VERSIONS[target];
  if (!pubVer) throw new Error(`Unknown target "${target}"`);
  let effectiveImage = pubVer;
  if (String(imageVersion || '').trim() !== '') {
    const parsedImg = parseBoardVersion(imageVersion);
    if (target !== 'dsp' && parsedImg.canonical !== pubVer) {
      throw new Error(`Image version V${parsedImg.canonical} does not match supported ${target.toUpperCase()} version V${pubVer}`);
    }
    effectiveImage = parsedImg.canonical;
  }
  const sha = String(imageSha256 || '').toLowerCase();
  if (target === 'dsp' && sha && KNOWN_DSP_V0205_SHA256[sha] && compareBoardVersions(effectiveImage, '02-05') > 0) {
    throw new Error(`Refusing DSP image version V${effectiveImage}: supplied file matches ${KNOWN_DSP_V0205_SHA256[sha]}, which is V02-05`);
  }
  if (String(installedVersion || '').trim() === '') return;
  const installed = parseBoardVersion(installedVersion).canonical;
  if (compareBoardVersions(installed, effectiveImage) > 0) {
    if (target === 'dsp') {
      throw new Error(
        `Refusing DSP downgrade: installed DSP V${installed} is newer than the V${effectiveImage} image. ` +
        `Flashing DSP V02-05 onto a radio with newer factory DSP (such as V02-08) locks front-panel buttons, VFO, S-meter, and RX/TX ` +
        `until Yaesu Technical Support supplies a matching newer DSP image. Standard MAIN and PANEL mods never touch DSP.`,
      );
    }
    throw new Error(`Refusing ${target.toUpperCase()} downgrade: installed firmware V${installed} is newer than the target V${effectiveImage} image`);
  }
}

// Snapshot the final composition before any asynchronous work. The bytes we
// hash are the same private copy sent to the writer and compared on readback.
export async function prepareImage(target, opts) {
  const { firmware, expected = '', dryRun, readback, installedVersion = '', imageVersion = '' } = opts;
  const ui = makeUI(opts.ui);
  if (readback && (dryRun || target === 'dsp'))
    throw new Error('Readback requires a real MAIN or PANEL write');
  if (!firmware) {
    if (!dryRun || expected !== '') throw new Error('Firmware required for image verification');
    if (installedVersion || imageVersion) checkBoardDowngrade(target, installedVersion, { imageVersion });
    ui.log('Handshake only: no image supplied or checked.', 'dim');
    return;
  }
  // Constructing a view over an ArrayBuffer would let the caller mutate
  // the image after the digest check. Only accept byte arrays and copy them.
  if (!(firmware instanceof Uint8Array)) throw new Error('Firmware must be a Uint8Array');
  const image = new Uint8Array(firmware);
  if (target === 'dsp') validateDSP(image);
  else validateImage(image, target);
  const digest = await sha256hex(image);
  if (installedVersion || imageVersion) checkBoardDowngrade(target, installedVersion, { imageVersion, imageSha256: digest });
  const actual = target + ':' + digest;
  if (expected !== '' && expected.toLowerCase() !== actual)
    throw new Error('Target or SHA-256 mismatch: got ' + actual + '; expected BOARD:SHA256 for the final image');
  ui.log(expected ? 'Prepared image matches trusted SHA-256: ' + actual :
    'Prepared image ' + actual + ' (no trusted digest supplied)', expected ? 'ok' : 'dim');
  return image;
}

function makeUI(ui = {}) {
  return {
    log: ui.log || (() => {}),
    progress: ui.progress || (() => {}),
  };
}

async function expectAck(t, ctx, timeoutMs = 500) {
  const r = await t.readExactly(1, timeoutMs);
  if (!r) throw new Error(`${ctx}: timeout waiting for ACK`);
  if (r[0] !== 0x06) throw new Error(`${ctx}: expected 0x06, got 0x${hex(r[0])}`);
}

// ---- MAIN / PANEL steps ----------------------------------------------------

async function step0Sync(t, target, ui) {
  ui.log('Step 0: sync at 19200 baud', 'dim');
  t.clearInput();
  let got = false;
  for (let i = 0; i < 20; i++) {
    await t.send([0x00]);
    const r = await t.readExactly(1, 20);
    if (r) { t.clearInput(); got = true; break; }
  }
  if (!got)
    throw new Error(`no response at 19200 — radio not in a fresh programming state. ` +
      `Power-cycle: supply OFF ~10 s, then ${ENTRY[target]}, then retry`);
  await sleep(100);
  await t.send([0x55]);
  const r = await t.readExactly(1, 1000);
  const got2 = r ? `0x${hex(r[0])}` : 'timeout';
  if (!r || r[0] !== 0xe6)
    throw new Error(`sync failed: expected 0xE6, got ${got2}. Power-cycle and retry`);
  ui.log('  sync OK (0xE6)', 'ok');
}

async function step1ModelId(t, ui) {
  await sleep(10); await t.send([0x20]); await sleep(2);
  const r = await t.readExactly(18, 500);
  if (!r) throw new Error('model ID query: timeout');
  checkReply(r, 0x30, 'model ID');
  const n = r[3];
  if (n > r.length - 5) throw new Error('invalid model ID length');
  const code = r.slice(4, 4 + n);
  for (let i = 0; i < 4; i++)
    if (code[i] !== MODEL_ID[i])
      throw new Error('model ID mismatch: ' + hexSpace(code.slice(0, 4)) + ' (want 34 43 30 33)');
  ui.log(`  device: ${String.fromCharCode(...code)}  (FT-891 '4C03' confirmed)`, 'ok');
}

async function step2Readiness(t, ui) {
  await sleep(10); await t.send([0x27]); await sleep(2);
  const r = await t.readExactly(5, 500);
  if (!r) throw new Error('readiness query: timeout');
  checkReply(r, 0x37, 'readiness');
  if (r[2] !== 0x00 || r[3] !== 0x80) throw new Error('readiness check failed: ' + hexSpace(r));
  ui.log('  ready', 'ok');
}

async function sendPacketAck(t, packet, ctx, ui) {
  await sleep(10); await t.send(packet); await sleep(2);
  await expectAck(t, ctx);
  ui.log(`  ${ctx} ACK`, 'ok');
}

async function step6BaudSwitch(t, target, ui) {
  const baud = PROGRAM_BAUD[target];
  ui.log(`Step 6: switch to ${baud} baud`, 'dim');
  await t.reopen(baud);
  await sleep(50);
  await t.send([0x06]); await sleep(2);
  await expectAck(t, 'baud-rate echo');
  ui.log(`  now at ${baud} baud`, 'ok');
}

// REJ09B0413-0200, Table 29.14: 9 s maximum for 384 KiB at 25 C, plus relay margin.
const ERASE_TIMEOUT_MS = 15000;

async function step7Erase(t, ui) {
  ui.log('Step 7: erase flash (waiting up to 15 s for ACK; keep power on) ...', 'dim');
  const uncertain = (reason, cause) => new Error('Erase completion unknown (' + reason + '). ' +
    "Keep power on; do not retry while erase may be active. Once idle, follow Yaesu's recovery procedure for this board.", { cause });
  let r;
  try {
    await t.send([0x40]); await sleep(2);
    r = await t.readExactly(1, ERASE_TIMEOUT_MS);
  } catch (err) {
    throw uncertain('serial I/O failure', err);
  }
  if (!r) throw uncertain('ACK timeout');
  if (r[0] === 0xc0)
    throw new Error("Radio reported an erase error (0xC0); once idle, follow Yaesu's recovery procedure for this board.");
  if (r[0] === 0x15 || r[0] === 0x80) throw new Error('Erase command rejected (0x' + hex(r[0]) + ')');
  if (r[0] !== 0x06) throw uncertain('unexpected reply 0x' + hex(r[0]));
  ui.log('  erase OK', 'ok');
}

async function pollStatus(t, label, ui) {
  await sleep(10); await t.send([0x4f]); await sleep(2);
  const r = await t.readExactly(5, 500);
  if (!r) throw new Error(`status poll ${label}: timeout`);
  checkReply(r, 0x5f, 'status poll ' + label);
  if (r[3] !== 0x00) throw new Error(`status poll ${label}: error code 0x${hex(r[3])}`);
  ui.log(`  status ${label} OK (${hexSpace(r)})`, 'ok');
}

async function redirectable(t, cmd, redirect, ctx, ui) {
  await sleep(10); await t.send([cmd]); await sleep(2);
  const r = await t.readExactly(1, 500);
  if (!r) throw new Error(`${ctx}: timeout`);
  if (r[0] === redirect) {
    const sub = await t.readExactly(1, 100);
    throw new Error(`${ctx}: redirect 0x${hex(redirect)} n=0x${sub ? hex(sub[0]) : '??'}`);
  }
  if (r[0] !== 0x06) throw new Error(`${ctx}: unexpected 0x${hex(r[0])}`);
  ui.log(`  ${ctx} ACK`, 'ok');
}

async function transfer(t, firmware, ui) {
  const total = Math.floor(firmware.length / BLOCK_SIZE);
  ui.log(`Step 12: data transfer — ${total} × ${BLOCK_SIZE} B blocks`, 'dim');
  for (let i = 0; i < total; i++) {
    const addr = i * BLOCK_SIZE;
    const body = new Uint8Array(5 + BLOCK_SIZE);
    body[0] = XFER_CMD;
    body[1] = (addr >>> 24) & 0xff; body[2] = (addr >>> 16) & 0xff;
    body[3] = (addr >>> 8) & 0xff;  body[4] = addr & 0xff;
    body.set(firmware.subarray(addr, addr + BLOCK_SIZE), 5);
    const pkt = new Uint8Array(body.length + 1);
    pkt.set(body); pkt[pkt.length - 1] = checksum(body);
    await t.send(pkt);

    const r = await t.readExactly(1, 10000);
    if (!r || r[0] !== XFER_ACK) {
      const got = r ? `0x${hex(r[0])}` : 'timeout';
      const tail = await t.drainTail(16, 200);
      const hint = tail.length ? `; late bytes: ${hexSpace(tail)}` : '; nothing further';
      throw new Error(`block ${i + 1}/${total} (addr 0x${addr.toString(16).toUpperCase().padStart(5, '0')}): no ACK (${got})${hint}`);
    }
    if ((i + 1) % 32 === 0 || i === total - 1)
      ui.progress((i + 1) / total, `addr 0x${(addr + BLOCK_SIZE).toString(16).toUpperCase().padStart(5, '0')}`);
  }

  // End-of-transfer marker: address 0xFFFFFFFF, no data.
  const end = [XFER_CMD, 0xff, 0xff, 0xff, 0xff];
  await t.send([...end, checksum(end)]);
  await expectAck(t, 'end-of-transfer', 10000);
}

async function completion(t, ui, expected) {
  await sleep(10); await t.send([0x4b]); await sleep(2);
  const r = await t.readExactly(7, 500);
  if (!r) throw new Error('completion poll: timeout');
  checkReply(r, 0x5b, 'User MAT sum check');
  // The 0x4B reply packs two 16-bit fields: the high half is the final write
  // address >> 8 (0x0600 for a 0x60000-byte MAIN image), the low half is the
  // User-MAT checksum = sum of all programmed bytes mod 0x10000. Only the low
  // half is the checksum; the device never reports the full 32-bit byte-sum.
  const field = new DataView(r.buffer, r.byteOffset, r.byteLength).getUint32(2);
  const reportedSum = field & 0xffff;
  const endAddr = (field >>> 16) << 8;
  const wantSum = expected & 0xffff;
  const detail = `reported 0x${reportedSum.toString(16).padStart(4, '0')}, ` +
    `expected 0x${wantSum.toString(16).padStart(4, '0')} ` +
    `(end addr 0x${endAddr.toString(16).padStart(6, '0')})`;
  if (reportedSum !== wantSum) throw new Error('User MAT sum mismatch: ' + detail);
  ui.log('  Radio User MAT sum check: ' + detail, 'ok');
}

// REJ09B0413-0200 p. 1095. Same-session verification only, never a
// standalone read: entering the programming state would erase the image.
async function verifyReadback(t, firmware, ui) {
  const size = 1024;
  ui.log('Experimental User MAT readback; keep power on until complete.', 'dim');
  for (let addr = 0; addr < FIRMWARE_SIZE; addr += size) {
    const request = Uint8Array.of(0x52, 9, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0);
    const view = new DataView(request.buffer);
    view.setUint32(3, addr);
    view.setUint32(7, size);
    request[11] = checksum(request);
    try {
      await t.send(request);
      // Share one timeout across all parts. A 1 KiB reply at 19200 baud
      // takes about 0.6 s. Never use the received count for allocation.
      const deadline = performance.now() + 3000;
      const read = async (n) => {
        const remaining = deadline - performance.now();
        const bytes = remaining > 0 && await t.readExactly(n, remaining);
        if (!bytes || bytes.length !== n) throw new Error('timeout or truncated read reply');
        return bytes;
      };
      const marker = await read(1);
      if (marker[0] !== 0x52) throw new Error('memory read rejected or unsupported (0x' + hex(marker[0]) + ')');
      const count = await read(4);
      if (new DataView(count.buffer, count.byteOffset, 4).getUint32(0) !== size)
        throw new Error('invalid read count');
      const body = await read(size + 1);
      if ((checksum(marker) + checksum(count) + checksum(body)) & 0xff)
        throw new Error('bad read reply checksum');
      for (let i = 0; i < size; i++)
        if (body[i] !== firmware[addr + i]) throw new Error('flash data mismatch');
    } catch (err) {
      throw new Error('Programmed and checksum matched, but readback failed at 0x' +
        addr.toString(16) + ': ' + err.message, { cause: err });
    }
    ui.progress((addr + size) / FIRMWARE_SIZE, 'readback: ' + (addr + size) + ' bytes');
  }
  ui.log('User MAT readback matched all 384 KiB byte for byte.', 'ok');
}

/**
 * Flash MAIN or PANEL firmware.
 * @param {import('./transport.js').WebSerialTransport} t
 * @param {{target:'main'|'panel', firmware?:Uint8Array, dryRun?:boolean, expected?:string, readback?:boolean, ui?:object}} opts
 */
export async function flashFirmware(t, opts) {
  const { target, dryRun = false, readback = false } = opts;
  if (target !== 'main' && target !== 'panel') throw new Error('Expected MAIN or PANEL');
  const ui = makeUI(opts.ui);
  const firmware = await prepareImage(target, opts);
  ui.log(`FT-891 ${target.toUpperCase()} firmware writer${dryRun ? '  (DRY RUN: read-only handshake)' : ''}`);

  await t.open(19200);
  await step0Sync(t, target, ui);
  await step1ModelId(t, ui);
  await step2Readiness(t, ui);

  if (dryRun) {
    ui.log('DRY RUN OK — handshake complete. No erase, write or readback sent.', 'ok');
    return;
  }

  await sendPacketAck(t, PKT_ECHO_MODEL, 'Step 3: echo model', ui);
  await sendPacketAck(t, PKT_SEGMENT_SEL, 'Step 4: segment select', ui);
  await sendPacketAck(t, PKT_CONFIG[target], 'Step 5: config', ui);
  await step6BaudSwitch(t, target, ui);
  await step7Erase(t, ui);
  await pollStatus(t, '#1', ui);
  await pollStatus(t, '#2', ui);
  await redirectable(t, 0x4c, 0xcc, 'Step 9: sector write', ui);
  await redirectable(t, 0x4d, 0xcd, 'Step 10: page finalise', ui);
  await pollStatus(t, '#3', ui);
  await sendPacketAck(t, [0x43], 'Step 11: write confirm', ui);
  await transfer(t, firmware, ui);
  await completion(t, ui, byteSum(firmware));
  if (readback) await verifyReadback(t, firmware, ui);
  else ui.log('User MAT checksum only; flash contents were not read back.', 'dim');

  ui.log('Firmware written successfully.', 'ok');
  ui.log('Power OFF' + (target === 'main' ? ', slide the rear PGM switch back RIGHT,' : ',') +
    ' disconnect USB, then power-cycle normally.', 'dim');
}

// ---- DSP path --------------------------------------------------------------

async function dspSync(t, ui) {
  ui.log(`Step 0: DSP sync at ${DSP_BAUD} baud`, 'dim');
  await t.open(DSP_BAUD);
  t.clearInput();
  let got = 'timeout';
  for (let attempt = 0; attempt < 3; attempt++) {
    await t.send([DSP_SYNC]);
    const r = await t.readExactly(1, 3000);
    if (r && r[0] === DSP_ACK) { ui.log('  DSP sync OK (0x06)', 'ok'); return; }
    got = r ? `0x${hex(r[0])}` : 'timeout';
    if (attempt < 2) { ui.log(`  retry (${got}) ...`, 'dim'); t.clearInput(); }
  }
  throw new Error(`DSP sync failed: sent 0x07, expected 0x06, got ${got}. Enter DSP WRITE MODE and retry`);
}

async function dspTransfer(t, data, ui) {
  let padded = data;
  const pad = ((-data.length) % DSP_BLOCK + DSP_BLOCK) % DSP_BLOCK;
  if (pad) { padded = new Uint8Array(data.length + pad); padded.set(data); }
  const total = padded.length / DSP_BLOCK;
  ui.log(`Step 1: DSP data transfer — ${total} × ${DSP_BLOCK} B blocks`, 'dim');
  for (let i = 0; i < total; i++) {
    await t.send(padded.subarray(i * DSP_BLOCK, (i + 1) * DSP_BLOCK));
    const r = await t.readExactly(1, 3000);
    if (!r || r[0] !== DSP_ACK) {
      const got = r ? `0x${hex(r[0])}` : 'timeout';
      const tail = await t.drainTail(16, 200);
      const hint = tail.length ? `; late bytes: ${hexSpace(tail)}` : '; nothing further';
      throw new Error(`block ${i + 1}/${total}: no ACK (${got})${hint}`);
    }
    if ((i + 1) % 8 === 0 || i === total - 1) ui.progress((i + 1) / total, `block ${i + 1}/${total}`);
  }
}

/**
 * Flash DSP firmware (raw .dat).
 * @param {import('./transport.js').WebSerialTransport} t
 * @param {{firmware?:Uint8Array, dryRun?:boolean, expected?:string, ui?:object}} opts
 */
export async function flashDsp(t, opts) {
  const { dryRun = false } = opts;
  const ui = makeUI(opts.ui);
  const firmware = await prepareImage('dsp', opts);
  ui.log(`FT-891 DSP firmware writer${dryRun ? '  (DRY RUN: sync only)' : ''}`);

  await dspSync(t, ui);
  if (dryRun) {
    ui.log('DRY RUN OK — radio answered the DSP sync (0x07 → 0x06). No data written.', 'ok');
    return;
  }
  await dspTransfer(t, firmware, ui);
  ui.log('DSP firmware written successfully.', 'ok');
  ui.log('Power OFF, disconnect USB, power-cycle, confirm via Menu 18-02 [DSP VERSION].', 'dim');
}
