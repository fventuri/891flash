// patch.js — apply a JSON firmware patch to a raw 0x60000 image or TI DSP .dat
// boot table, with SHA-256 verification. Port of the apply path in ft891patch.
//
// Patch schema (cave/ft891_voltmeter.patch.json):
//   { id?, name, version, note, requires?: string[], conflicts?: string[],
//     targets: { main: Target, panel: Target, dsp: Target, ... } }
//   Flat Target   = { base_name, base_size, base_sha256, result_sha256?,
//                     regions: [ { offset: "0x1c883", hex: "09...", expect?: "aa..." }, ... ] }
//   DSP dat-l2    = { format: "dat-l2", base_name, base_size, base_sha256, result_sha256?,
//                     sections?: [ { address: "0x1183e000", hex: "..." } ],
//                     regions?:  [ { offset: "0x11815170", hex: "...", expect?: "..." } ] }
//   DSP dat       = legacy raw-offset TI DSP boot table, transparently lifted to L2 space.
// A region carries only the mod author's replacement bytes — no Yaesu code.
//
// Every patch pins the original image hash. Later patches also check each
// region against the running image. No two regions or L2 sections can overlap.

export const DSP_L2_START = 0x11800000;
export const DSP_L2_RESERVED_LOW_END = 0x11802000; // l2_unloaded_low [0x11800000, 0x11802000): SBL/reset-stub low 8 KiB
export const DSP_L2_END = 0x11840000;
export const DSP_SAFE_MAX_BYTES = 0x30000; // 192 KiB (3 x 64 KiB SPI flash sectors; ft891_eq HW-proven at 144,628 B)

/** SHA-256 of a byte array as lowercase hex (Web Crypto; needs a secure context). */
export async function sha256hex(bytes) {
  const digest = await crypto.subtle.digest('SHA-256', bytes);
  return Array.from(new Uint8Array(digest), (b) => b.toString(16).padStart(2, '0')).join('');
}

/** Parse a hex string ("09f14a") into a Uint8Array. */
export function hexToBytes(hex) {
  if (typeof hex !== 'string' || !/^(?:[a-fA-F0-9]{2})+$/.test(hex.trim()))
    throw new Error('expected complete hexadecimal bytes');
  const s = hex.trim();
  const out = new Uint8Array(s.length / 2);
  for (let i = 0; i < out.length; i++) out[i] = parseInt(s.slice(i * 2, i * 2 + 2), 16);
  return out;
}

/**
 * Pick the patch target whose base_sha256 matches the image hash.
 * @returns {{name:string, target:object} | null}
 */
export function selectTarget(patch, baseHash, override) {
  const targets = patch.targets || {};
  if (override) {
    const t = targets[override];
    if (!t) throw new Error(`no target "${override}" in patch (have ${Object.keys(targets).join(', ')})`);
    if (t.base_sha256 !== baseHash)
      throw new Error(`input does not match target "${override}"\n  expected base ${t.base_sha256}\n  got          ${baseHash}`);
    return { name: override, target: t };
  }
  for (const [name, t] of Object.entries(targets))
    if (t.base_sha256 === baseHash) return { name, target: t };
  return null;
}

/**
 * Overwrite `image` in place with each region's bytes.
 * @param {Uint8Array} image
 * @param {Array} regions
 * @param {object} [opts]
 * @param {Array<[number,number]>} [opts.written]  running list of [start,end) byte
 *   ranges already written this session; a new region overlapping one throws
 *   (two patches conflict). Appended in place so callers can chain patches.
 * @param {boolean} [opts.requireExpect]  throw if a region lacks `expect` — used
 *   when stacking onto an already-modified image, where the whole-image base
 *   hash can no longer vouch that the region lands on the right bytes.
 * @param {string} [opts.label]  patch name, for clearer error messages.
 * @returns {Array<[number,number]>} the ranges this call wrote.
 */
export function applyRegions(image, regions, opts = {}) {
  const written = opts.written || [];
  const pre = opts.label ? `${opts.label}: ` : '';
  const mine = [];
  for (const r of regions) {
    if (typeof r.offset !== 'string' || !/^0x[0-9a-f]+$/i.test(r.offset))
      throw new Error(pre + 'region offset must use 0x-prefixed hex');
    const off = parseInt(r.offset, 16);
    const data = hexToBytes(r.hex);
    const end = off + data.length;
    if (!(off >= 0) || end > image.length)
      throw new Error(`${pre}region at ${r.offset} (${data.length} bytes) is out of range`);
    if (r.expect != null) {
      const exp = hexToBytes(r.expect);
      if (exp.length !== data.length)
        throw new Error(`${pre}region at ${r.offset}: expect is ${exp.length} bytes but hex is ${data.length}`);
      for (let i = 0; i < exp.length; i++)
        if (image[off + i] !== exp[i])
          throw new Error(
            `${pre}region at ${r.offset} byte +${i}: image has 0x${image[off + i].toString(16).padStart(2, '0')}, ` +
            `patch expected 0x${exp[i].toString(16).padStart(2, '0')} ` +
            `(wrong firmware version, or a conflicting patch already wrote here)`);
    } else if (opts.requireExpect) {
      throw new Error(
        `${pre}region at ${r.offset} has no "expect" bytes, so it can't be safely ` +
        `stacked onto an already-patched image (apply it alone, or add expect bytes)`);
    }
    for (const [s, e] of written)
      if (off < e && end > s)
        throw new Error(
          `${pre}region at ${r.offset} (…0x${end.toString(16)}) overlaps a range already ` +
          `patched (0x${s.toString(16)}…0x${e.toString(16)}) — these patches conflict`);
    image.set(data, off);
    written.push([off, end]);
    mine.push([off, end]);
  }
  return mine;
}

// Hash and patch the same private bytes, even if the caller changes its
// input while Web Crypto runs. A raw ArrayBuffer would create a shared view.
function copyImage(image) {
  if (!(image instanceof Uint8Array)) throw new Error('Image must be a Uint8Array');
  return new Uint8Array(image);
}

function isDSPFormat(format) {
  return format === 'dat' || format === 'dat-l2';
}

function byteSum(data) {
  let sum = 0;
  for (let i = 0; i < data.length; i++) sum = (sum + data[i]) >>> 0;
  return sum;
}

function parseHexUint32(raw, pre = '') {
  if (typeof raw !== 'string' || !/^0x[0-9a-f]+$/i.test(raw))
    throw new Error(`${pre}address ${JSON.stringify(raw)} must use 0x-prefixed hex`);
  const v = Number(raw);
  if (!Number.isSafeInteger(v) || v < 0 || v > 0xffffffff)
    throw new Error(`${pre}address ${raw} out of 32-bit range`);
  return v;
}

/**
 * Validate and parse a TI boot-table DSP .dat image into its entry point and
 * 4-byte-aligned non-overlapping L2 [0x11800000, 0x11840000) sections.
 */
export function parseDSP(raw) {
  if (!(raw instanceof Uint8Array) || raw.length < 16)
    throw new Error(`invalid DSP .dat length (${raw ? raw.length : 0} bytes)`);
  const view = new DataView(raw.buffer, raw.byteOffset, raw.byteLength);
  const word = (off) => view.getUint32(off, true);
  const totalLen = word(0);
  if (totalLen !== raw.length)
    throw new Error(`invalid DSP .dat length: header says ${totalLen}, file is ${raw.length}`);
  const wantSum = word(4);
  const gotSum = byteSum(raw.subarray(8));
  if (wantSum !== gotSum)
    throw new Error(`DSP .dat checksum mismatch: header 0x${wantSum.toString(16).padStart(8, '0')}, computed 0x${gotSum.toString(16).padStart(8, '0')}`);
  const entry = word(8);
  if (entry === 0 || entry === 0xffffffff)
    throw new Error(`invalid DSP entry point 0x${entry.toString(16).padStart(8, '0')}`);

  const sections = [];
  const occupied = [];
  let entryLoaded = false;
  for (let off = 12; off + 4 <= raw.length;) {
    const size = word(off);
    if (size === 0) {
      if (off + 4 !== raw.length)
        throw new Error(`trailing data after DSP terminator at offset 0x${off.toString(16)}`);
      if (!entryLoaded)
        throw new Error(`DSP entry point 0x${entry.toString(16).padStart(8, '0')} is not inside any loaded section`);
      return { entry, sections };
    }
    if (off + 8 > raw.length || size > raw.length - (off + 8))
      throw new Error(`truncated DSP section at offset 0x${off.toString(16)}`);
    const addr = word(off + 4);
    if ((addr & 3) !== 0 || (size & 3) !== 0)
      throw new Error(`unaligned DSP section at 0x${addr.toString(16).padStart(8, '0')} (size 0x${size.toString(16)})`);
    const end = addr + size;
    if (addr < DSP_L2_START || end > DSP_L2_END)
      throw new Error(`DSP section [0x${addr.toString(16).padStart(8, '0')}, 0x${end.toString(16)}) outside C6746 L2 SRAM [0x11800000, 0x11840000)`);
    if (addr < DSP_L2_RESERVED_LOW_END)
      throw new Error(`DSP section [0x${addr.toString(16).padStart(8, '0')}, 0x${end.toString(16)}) overlaps reserved l2_unloaded_low [0x11800000, 0x11802000) (SBL/reset-stub low 8 KiB)`);
    for (const [pStart, pEnd] of occupied) {
      if (addr < pEnd && end > pStart)
        throw new Error(`overlapping DSP sections [0x${addr.toString(16).padStart(8, '0')}, 0x${end.toString(16)}) and [0x${pStart.toString(16).padStart(8, '0')}, 0x${pEnd.toString(16)})`);
    }
    occupied.push([addr, end]);
    if (entry >= addr && entry < end) entryLoaded = true;
    sections.push({
      addr,
      data: new Uint8Array(raw.subarray(off + 8, off + 8 + size)),
      fileOff: off + 8,
    });
    off += 8 + size;
  }
  throw new Error('missing DSP terminator');
}

/** Serialize an entry point and list of L2 sections into a TI boot-table .dat. */
export function serializeDSP(entry, sections) {
  let totalLen = 12 + 4;
  for (const s of sections) totalLen += 8 + s.data.length;
  const out = new Uint8Array(totalLen);
  const view = new DataView(out.buffer);
  view.setUint32(0, totalLen, true);
  view.setUint32(8, entry >>> 0, true);
  let off = 12;
  for (const s of sections) {
    view.setUint32(off, s.data.length >>> 0, true);
    view.setUint32(off + 4, s.addr >>> 0, true);
    out.set(s.data, off + 8);
    off += 8 + s.data.length;
  }
  view.setUint32(off, 0, true);
  view.setUint32(4, byteSum(out.subarray(8)), true);
  return out;
}

function findContainingSection(sections, addr, len) {
  const end = addr + len;
  for (let i = 0; i < sections.length; i++) {
    const s = sections[i];
    if (addr >= s.addr && end <= s.addr + s.data.length) return i;
  }
  return -1;
}

async function normalizeDSPPatch(stockDat, stock, target, label) {
  const pre = label ? `${label}: ` : '';
  if (target.format === 'dat-l2') {
    const inPlaceEdits = [];
    for (const r of target.regions || []) {
      const addr = parseHexUint32(r.offset, pre);
      const data = hexToBytes(r.hex);
      if (findContainingSection(stock.sections, addr, data.length) < 0) {
        throw new Error(`${pre}region at ${r.offset} (${data.length} bytes) does not fall within a single stock DSP section`);
      }
      let expect = null;
      let hasExpect = false;
      if (r.expect != null) {
        expect = hexToBytes(r.expect);
        if (expect.length !== data.length) {
          throw new Error(`${pre}region at ${r.offset}: expect is ${expect.length} bytes but hex is ${data.length}`);
        }
        hasExpect = true;
      }
      inPlaceEdits.push({ addr, data, expect, hasExpect });
    }
    const newSections = [];
    for (const sec of target.sections || []) {
      const addr = parseHexUint32(sec.address, pre);
      const data = hexToBytes(sec.hex);
      if ((addr & 3) !== 0 || (data.length & 3) !== 0) {
        throw new Error(`${pre}section at ${sec.address} (${data.length} bytes) must be 4-byte aligned`);
      }
      const end = addr + data.length;
      if (addr < DSP_L2_START || end > DSP_L2_END) {
        throw new Error(`${pre}section [0x${addr.toString(16).padStart(8, '0')}, 0x${end.toString(16)}) outside C6746 L2 SRAM [0x11800000, 0x11840000)`);
      }
      if (addr < DSP_L2_RESERVED_LOW_END) {
        throw new Error(`${pre}section [0x${addr.toString(16).padStart(8, '0')}, 0x${end.toString(16)}) overlaps reserved l2_unloaded_low [0x11800000, 0x11802000) (SBL/reset-stub low 8 KiB)`);
      }
      for (const s of stock.sections) {
        const sEnd = s.addr + s.data.length;
        if (addr < sEnd && end > s.addr) {
          throw new Error(`${pre}section [0x${addr.toString(16).padStart(8, '0')}, 0x${end.toString(16)}) overlaps stock DSP section [0x${s.addr.toString(16).padStart(8, '0')}, 0x${sEnd.toString(16)})`);
        }
      }
      newSections.push({ addr, data });
    }
    return { inPlaceEdits, newSections };
  }

  if (target.format === 'dat') {
    const baseSize = stockDat.length;
    const size = target.result_size === 0 ? baseSize : (target.result_size ?? baseSize);
    let buf = new Uint8Array(stockDat);
    if (size !== baseSize) {
      const supplied = (target.regions || []).reduce((n, r) => n + hexToBytes(r.hex).length, 0);
      if (!Number.isSafeInteger(size) || size < baseSize || size - baseSize > supplied)
        throw new Error(`${pre}invalid DSP result size`);
      buf = new Uint8Array(size);
      buf.set(stockDat);
    }
    applyRegions(buf, target.regions || [], { written: [], requireExpect: false, label });
    if (target.result_sha256) {
      const liftedHash = await sha256hex(buf);
      if (target.result_sha256 !== liftedHash) {
        throw new Error(`${pre}post-patch checksum mismatch\n  expected ${target.result_sha256}\n  got      ${liftedHash}`);
      }
    }
    const hasExpectAt = new Uint8Array(baseSize);
    for (const r of target.regions || []) {
      if (r.expect == null) continue;
      const off = parseInt(r.offset, 16);
      const n = hexToBytes(r.hex).length;
      const end = Math.min(off + n, baseSize);
      for (let p = off; p < end; p++) hasExpectAt[p] = 1;
    }
    const mod = parseDSP(buf);
    if (mod.entry !== stock.entry) {
      throw new Error(`${pre}legacy dat patch modifies DSP entry point`);
    }
    if (mod.sections.length < stock.sections.length) {
      throw new Error(`${pre}legacy dat patch removes stock DSP sections`);
    }
    const inPlaceEdits = [];
    for (let k = 0; k < stock.sections.length; k++) {
      const sStock = stock.sections[k];
      const sMod = mod.sections[k];
      if (sMod.addr !== sStock.addr || sMod.data.length !== sStock.data.length) {
        throw new Error(`${pre}legacy dat patch alters stock DSP section ${k} layout`);
      }
      let i = 0;
      while (i < sStock.data.length) {
        if (sStock.data[i] !== sMod.data[i]) {
          const expFlag = hasExpectAt[sStock.fileOff + i] === 1;
          let j = i + 1;
          while (j < sStock.data.length && sStock.data[j] !== sMod.data[j] && (hasExpectAt[sStock.fileOff + j] === 1) === expFlag) {
            j++;
          }
          inPlaceEdits.push({
            addr: sStock.addr + i,
            data: new Uint8Array(sMod.data.subarray(i, j)),
            expect: expFlag ? new Uint8Array(sStock.data.subarray(i, j)) : null,
            hasExpect: expFlag,
          });
          i = j;
        } else {
          i++;
        }
      }
    }
    const newSections = mod.sections.slice(stock.sections.length).map((s) => ({
      addr: s.addr,
      data: new Uint8Array(s.data),
    }));
    return { inPlaceEdits, newSections };
  }

  throw new Error(`${pre}unsupported DSP patch format "${target.format}"`);
}

async function composeDSP(stockDat, items, opts = {}) {
  // Stage 1: Parse pristine stock .dat.
  const stock = parseDSP(stockDat);
  const workingStock = stock.sections.map((s) => ({
    addr: s.addr,
    data: new Uint8Array(s.data),
    fileOff: s.fileOff,
  }));
  const occupiedSections = stock.sections.map((s) => [s.addr, s.addr + s.data.length]);
  const writtenL2 = [];
  const appendedSections = [];
  const applied = [];
  let out = stockDat;

  // Stages 2 & 3: Normalize each patch and compose in L2 address space.
  for (let idx = 0; idx < items.length; idx++) {
    const { target, label } = items[idx];
    const pre = label ? `${label}: ` : '';
    const norm = await normalizeDSPPatch(stockDat, stock, target, label);
    const requireExpect = idx > 0;
    for (const edit of norm.inPlaceEdits) {
      const secIdx = findContainingSection(workingStock, edit.addr, edit.data.length);
      if (secIdx < 0)
        throw new Error(`${pre}L2 region at 0x${edit.addr.toString(16).padStart(8, '0')} (${edit.data.length} bytes) is out of range`);
      const sec = workingStock[secIdx];
      const rel = edit.addr - sec.addr;
      if (edit.hasExpect) {
        for (let b = 0; b < edit.expect.length; b++) {
          if (sec.data[rel + b] !== edit.expect[b]) {
            throw new Error(
              `${pre}L2 region at 0x${edit.addr.toString(16).padStart(8, '0')} byte +${b}: ` +
              `image has 0x${sec.data[rel + b].toString(16).padStart(2, '0')}, ` +
              `patch expected 0x${edit.expect[b].toString(16).padStart(2, '0')} ` +
              `(wrong firmware version, or a conflicting patch already wrote here)`);
          }
        }
      } else if (requireExpect) {
        throw new Error(
          `${pre}L2 region at 0x${edit.addr.toString(16).padStart(8, '0')} has no "expect" bytes, so it can't be safely ` +
          `stacked onto an already-patched image (apply it alone, or add expect bytes)`);
      }
      const start = edit.addr;
      const end = start + edit.data.length;
      for (const [s, e] of writtenL2) {
        if (start < e && end > s) {
          throw new Error(
            `${pre}L2 region at 0x${start.toString(16).padStart(8, '0')} (…0x${end.toString(16).padStart(8, '0')}) ` +
            `overlaps a range already patched (0x${s.toString(16).padStart(8, '0')}…0x${e.toString(16).padStart(8, '0')}) — these patches conflict`);
        }
      }
      writtenL2.push([start, end]);
      sec.data.set(edit.data, rel);
    }
    for (const sec of norm.newSections) {
      const start = sec.addr;
      const end = start + sec.data.length;
      for (const [s, e] of occupiedSections) {
        if (start < e && end > s) {
          throw new Error(
            `${pre}L2 section at 0x${start.toString(16).padStart(8, '0')} (…0x${end.toString(16).padStart(8, '0')}) ` +
            `overlaps an existing DSP section (0x${s.toString(16).padStart(8, '0')}…0x${e.toString(16).padStart(8, '0')}) — these patches conflict`);
        }
      }
      occupiedSections.push([start, end]);
      appendedSections.push(sec);
    }
    out = serializeDSP(stock.entry, [...workingStock, ...appendedSections]);
    const resultHash = await sha256hex(out);
    applied.push({ name: label, resultHash });
  }

  // Stage 4: Safe ceiling check, round-trip validation, single-patch digest check.
  if (out.length > DSP_SAFE_MAX_BYTES && !opts.allowOversizeDsp) {
    throw new Error(
      `DSP output image is ${out.length} bytes (0x${out.length.toString(16)}), exceeding the 192 KiB (0x${DSP_SAFE_MAX_BYTES.toString(16)}, 3-sector) hardware-proven ceiling by ${out.length - DSP_SAFE_MAX_BYTES} bytes`);
  }
  parseDSP(out);
  if (items.length === 1 && items[0].target.result_sha256) {
    const finalHash = applied[0].resultHash;
    if (items[0].target.result_sha256 !== finalHash) {
      throw new Error(
        `${items[0].label}: post-patch checksum mismatch\n` +
        `  expected ${items[0].target.result_sha256}\n  got      ${finalHash}`);
    }
  }
  return { image: out, applied };
}

/** Return true if a patch target carries enough preconditions to be stacked. */
export function isTargetStackable(target) {
  if (!target) return false;
  const regions = target.regions || [];
  if (target.format === 'dat-l2') {
    return regions.every((r) => r.expect != null);
  }
  if (target.format === 'dat') {
    const baseSize = target.base_size;
    if (!Number.isSafeInteger(baseSize) || baseSize <= 0) return false;
    return regions.every((r) => {
      if (r.expect != null) return true;
      if (typeof r.offset !== 'string' || !/^0x[0-9a-f]+$/i.test(r.offset)) return false;
      return parseInt(r.offset, 16) >= baseSize;
    });
  }
  return regions.every((r) => r.expect != null);
}

function validateTargetFormat(target, baseSize) {
  if (target.base_size !== baseSize) throw new Error('patch base size mismatch');
  if (target.format && !isDSPFormat(target.format)) throw new Error(`unknown patch format "${target.format}"`);
}

/**
 * Apply a patch to a copy of `image`, auto-selecting the target by base hash
 * (unless `target` is given) and verifying base_sha256 / result_sha256.
 * @param {Uint8Array} image  the decoded 0x60000 baseline or DSP .dat (not mutated)
 * @param {object} patch      parsed patch JSON
 * @param {{target?:string, allowOversizeDsp?:boolean}} [opts]
 * @returns {Promise<{name:string, image:Uint8Array, baseHash:string, resultHash:string}>}
 */
export async function applyPatch(image, patch, opts = {}) {
  const snapshot = copyImage(image);
  const baseHash = await sha256hex(snapshot);
  const sel = selectTarget(patch, baseHash, opts.target);
  if (!sel)
    throw new Error(
      `image does not match any target in this patch\n  its SHA-256 is ${baseHash}\n` +
      `  patch targets: ${Object.keys(patch.targets || {}).join(', ')}\n` +
      `  (wrong firmware version, or already patched?)`);

  validateTargetFormat(sel.target, snapshot.length);
  if (isDSPFormat(sel.target.format)) {
    const { image: patched, applied } = await composeDSP(
      snapshot,
      [{ target: sel.target, label: patch.name || sel.name }],
      opts,
    );
    return { name: sel.name, image: patched, baseHash, resultHash: applied[0].resultHash };
  }

  applyRegions(snapshot, sel.target.regions || [], { label: patch.name });

  const resultHash = await sha256hex(snapshot);
  if (sel.target.result_sha256 && sel.target.result_sha256 !== resultHash)
    throw new Error(
      `post-patch checksum mismatch for target "${sel.name}"\n` +
      `  expected ${sel.target.result_sha256}\n  got      ${resultHash}`);

  return { name: sel.name, image: snapshot, baseHash, resultHash };
}

/** Canonicalize a patch identifier (lowercase, underscores -> hyphens). */
export function normalizePatchId(raw) {
  return String(raw || '').trim().toLowerCase().replace(/_/g, '-');
}

/**
 * Derive a patch's canonical ID: its explicit `patch.id` if present, else the
 * normalized filename stem (stripping .patch.json/.json and leading ft891_/ft891-).
 */
export function patchId(patch, filename = '') {
  if (patch && typeof patch.id === 'string' && patch.id.trim() !== '') {
    return normalizePatchId(patch.id);
  }
  const base = String(filename).split(/[\\/]/).pop().toLowerCase();
  let stem = base;
  if (stem.endsWith('.patch.json')) stem = stem.slice(0, -'.patch.json'.length);
  else if (stem.endsWith('.json')) stem = stem.slice(0, -'.json'.length);
  if (stem.startsWith('ft891_') || stem.startsWith('ft891-')) stem = stem.slice(6);
  return normalizePatchId(stem);
}

/**
 * Validate declared `requires` and `conflicts` across a set of patches targeting
 * the same board, independent of apply order. Throws on the first violation.
 * @param {Array<{patch:object, name?:string, filename?:string}>} entries
 */
export function validatePatchDeps(entries) {
  const present = new Map();
  const resolved = entries.map((e) => {
    const id = patchId(e.patch, e.filename || e.name || '');
    const label = e.name || (e.patch && e.patch.name) || e.filename || 'patch';
    return { entry: e, id, label };
  });
  for (const r of resolved) {
    if (!r.id) continue;
    if (present.has(r.id)) {
      throw new Error(`duplicate patch id "${r.id}" (${present.get(r.id).label} and ${r.label})`);
    }
    present.set(r.id, r);
  }
  for (const { entry, id, label } of resolved) {
    const requires = (entry.patch && entry.patch.requires) || [];
    const conflicts = (entry.patch && entry.patch.conflicts) || [];
    for (const req of requires) {
      const reqId = normalizePatchId(req);
      if (!reqId) throw new Error(`${label}: empty entry in requires`);
      if (reqId === id) throw new Error(`${label}: patch "${id}" cannot require itself`);
      if (!present.has(reqId)) {
        throw new Error(`${label} requires patch "${req}" (select it together with this patch)`);
      }
    }
    for (const conf of conflicts) {
      const confId = normalizePatchId(conf);
      if (!confId) throw new Error(`${label}: empty entry in conflicts`);
      if (confId === id) throw new Error(`${label}: patch "${id}" cannot conflict with itself`);
      if (present.has(confId)) {
        const other = present.get(confId);
        throw new Error(`${label} conflicts with ${other.label} ("${conf}") — these patches cannot be stacked together`);
      }
    }
  }
}

/**
 * Apply several patches, in order, to ONE target — chaining onto a single
 * running image so independent mods (e.g. voltmeter + custom logo) can stack.
 *
 * Check dependencies and conflicts for this board before applying patches.
 * Every patch must match the original size and hash. After the first patch,
 * require expect bytes against the running image too. Reject overlapping
 * regions and verify result_sha256 when a single applied patch declares it.
 *
 * @param {Uint8Array} image  decoded baseline (not mutated)
 * @param {Array<{patch:object, name?:string, filename?:string, target:string}>} entries  applied in order
 * @returns {Promise<{image:Uint8Array, applied:Array<{name:string,resultHash:string}>}>}
 */
export async function applyPatches(image, entries, opts = {}) {
  const running = copyImage(image);
  const baseSize = running.length;
  const baseHash = await sha256hex(running);
  // keep only patches that actually touch this target, in the given order
  const relevant = entries.filter((e) => ((e.patch.targets || {})[e.target]));
  validatePatchDeps(relevant);
  if (relevant.length === 0) return { image: running, applied: [] };

  const prepared = [];
  let dspCount = 0;
  for (const { patch, name, target } of relevant) {
    const t = patch.targets[target];
    const label = name || patch.name || 'patch';
    selectTarget(patch, baseHash, target);
    validateTargetFormat(t, baseSize);
    if (isDSPFormat(t.format)) dspCount++;
    prepared.push({ target: t, label });
  }
  if (dspCount > 0 && dspCount !== prepared.length) {
    throw new Error('cannot mix flat and DSP patch formats on the same target');
  }
  if (dspCount > 0) {
    return composeDSP(running, prepared, opts);
  }

  const written = [];
  const applied = [];
  for (const { target: t, label } of prepared) {
    const stacked = applied.length > 0;
    applyRegions(running, t.regions || [], { written, requireExpect: stacked, label });
    const resultHash = await sha256hex(running);
    if (prepared.length === 1 && t.result_sha256 && t.result_sha256 !== resultHash)
      throw new Error(
        `${label}: post-patch checksum mismatch\n` +
        `  expected ${t.result_sha256}\n  got      ${resultHash}`);
    applied.push({ name: label, resultHash });
  }
  return { image: running, applied };
}
