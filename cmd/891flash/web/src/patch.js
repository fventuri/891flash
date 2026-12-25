// patch.js — apply a JSON firmware patch to a raw 0x60000 image, with SHA-256
// verification. Port of the apply path in ft891patch.
//
// Patch schema (cave/ft891_voltmeter.patch.json):
//   { id?, name, version, note, requires?: string[], conflicts?: string[],
//     targets: { main: Target, panel: Target, ... } }
//   Target = { base_name, base_size, base_sha256, result_sha256,
//              requires?: string[],
//              regions: [ { offset: "0x1c883", hex: "09...", expect?: "aa..." }, ... ] }
// A region carries only the mod author's replacement bytes — no Yaesu code.
//
// Every patch pins the original image hash. Later patches also check each
// region against the running image. No two regions can write the same byte.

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

function prepareImage(image, target, baseSize, stacked) {
  if (target.base_size !== baseSize) throw new Error('patch base size mismatch');
  if (target.format && target.format !== 'dat') throw new Error('unknown patch format');
  if (target.format !== 'dat') return image;
  if (stacked) throw new Error('cannot stack DSP patches');
  const size = target.result_size === 0 ? baseSize : (target.result_size ?? baseSize);
  if (size === baseSize) return image;
  // Never allocate an untrusted result_size without matching region data.
  const supplied = target.regions.reduce((n, r) => n + hexToBytes(r.hex).length, 0);
  if (!Number.isSafeInteger(size) || size < baseSize || size - baseSize > supplied)
    throw new Error('invalid DSP result size');
  const resized = new Uint8Array(size);
  resized.set(image);
  return resized;
}

/**
 * Apply a patch to a copy of `image`, auto-selecting the target by base hash
 * (unless `target` is given) and verifying base_sha256 / result_sha256.
 * @param {Uint8Array} image  the decoded 0x60000 baseline (not mutated)
 * @param {object} patch      parsed patch JSON
 * @param {{target?:string}} [opts]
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

  const patched = prepareImage(snapshot, sel.target, snapshot.length, false);
  applyRegions(patched, sel.target.regions || [], { label: patch.name });

  const resultHash = await sha256hex(patched);
  if (sel.target.result_sha256 && sel.target.result_sha256 !== resultHash)
    throw new Error(
      `post-patch checksum mismatch for target "${sel.name}"\n` +
      `  expected ${sel.target.result_sha256}\n  got      ${resultHash}`);

  return { name: sel.name, image: patched, baseHash, resultHash };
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
 * Entries with `skipped: true` are part of the declared build set (so they can
 * satisfy another patch's `requires` or trigger a `conflicts` error) without
 * having their own `requires`/`conflicts` enforced on this board.
 * @param {Array<{patch:object, name?:string, filename?:string, target?:string, skipped?:boolean}>} entries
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
    if (entry.skipped) continue;
    const targets = entry.patch && entry.patch.targets;
    const targetObj = entry.target && targets && Object.prototype.hasOwnProperty.call(targets, entry.target)
      ? targets[entry.target]
      : null;
    let requires;
    if (targetObj && targetObj.requires != null) {
      if (!Array.isArray(targetObj.requires)) {
        throw new Error(`${label}: target "${entry.target}" requires must be an array`);
      }
      requires = targetObj.requires;
    } else {
      requires = (entry.patch && entry.patch.requires) || [];
    }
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
export async function applyPatches(image, entries) {
  let running = copyImage(image);
  const baseSize = running.length;
  const baseHash = await sha256hex(running);
  const written = [];
  const applied = [];
  // keep only patches that actually touch this target, in the given order,
  // while still passing skipped patches to validatePatchDeps so non-target
  // prerequisites in the declared build set satisfy top-level `requires`.
  const relevant = [];
  const depEntries = entries.map((e) => {
    if ((e.patch.targets || {})[e.target]) {
      relevant.push(e);
      return e;
    }
    return { ...e, skipped: true };
  });
  validatePatchDeps(depEntries);
  for (const { patch, name, target } of relevant) {
    const t = patch.targets[target];
    const label = name || patch.name || 'patch';
    selectTarget(patch, baseHash, target);
    const stacked = applied.length > 0;
    running = prepareImage(running, t, baseSize, stacked);
    applyRegions(running, t.regions || [], { written, requireExpect: stacked, label });
    const resultHash = await sha256hex(running);
    if (relevant.length === 1 && t.result_sha256 && t.result_sha256 !== resultHash)
      throw new Error(
        `${label}: post-patch checksum mismatch\n` +
        `  expected ${t.result_sha256}\n  got      ${resultHash}`);
    applied.push({ name: label, resultHash });
  }
  return { image: running, applied };
}
