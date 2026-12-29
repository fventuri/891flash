// Run with Node 22.7+ (ES module syntax detection), no browser or radio.
import test from 'node:test';
import assert from 'node:assert/strict';
import { applyPatches, sha256hex, validatePatchDeps } from './web/src/patch.js';

function makeTarget(base, hash, offset, hex, expect, extra = {}) {
  return {
    base_name: 'base.bin',
    base_size: base.length,
    base_sha256: hash,
    regions: [{ offset, hex, expect }],
    ...extra,
  };
}

test('per-target requires allows dual-MCU patch with MAIN-only deps on standalone PANEL', async () => {
  const mainBase = Uint8Array.of(0x00, 0x01, 0x02, 0x03);
  const panelBase = Uint8Array.of(0x10, 0x11, 0x12, 0x13);
  const mainHash = await sha256hex(mainBase);
  const panelHash = await sha256hex(panelBase);

  const keyBus = {
    id: 'key-bus',
    name: 'Key Bus',
    targets: {
      main: makeTarget(mainBase, mainHash, '0x0', 'aa', '00'),
    },
  };

  const ecoDim = {
    id: 'eco-dim',
    name: 'Eco Dim',
    requires: ['key-bus'],
    targets: {
      main: makeTarget(mainBase, mainHash, '0x1', 'bb', '01', { requires: ['key-bus'] }),
      panel: makeTarget(panelBase, panelHash, '0x0', 'cc', '10', { requires: [] }),
    },
  };

  // Standalone PANEL application succeeds because targets.panel.requires is [].
  const panelRes = await applyPatches(panelBase, [{ patch: ecoDim, target: 'panel' }]);
  assert.deepEqual(panelRes.image, Uint8Array.of(0xcc, 0x11, 0x12, 0x13));
  assert.equal(panelRes.applied.length, 1);

  // PANEL application also succeeds when MAIN-only dependency is passed and filtered out.
  const panelFiltered = await applyPatches(panelBase, [
    { patch: keyBus, target: 'panel' },
    { patch: ecoDim, target: 'panel' },
  ]);
  assert.deepEqual(panelFiltered.image, Uint8Array.of(0xcc, 0x11, 0x12, 0x13));
  assert.equal(panelFiltered.applied.length, 1);

  // MAIN still enforces key-bus.
  await assert.rejects(
    applyPatches(mainBase, [{ patch: ecoDim, target: 'main' }]),
    /requires patch "key-bus"/,
  );

  // MAIN succeeds when key-bus is present.
  const mainRes = await applyPatches(mainBase, [
    { patch: keyBus, target: 'main' },
    { patch: ecoDim, target: 'main' },
  ]);
  assert.deepEqual(mainRes.image, Uint8Array.of(0xaa, 0xbb, 0x02, 0x03));
  assert.equal(mainRes.applied.length, 2);
});

test('omitted per-target requires falls back to top-level patch.requires', async () => {
  const panelBase = Uint8Array.of(0x10, 0x11);
  const panelHash = await sha256hex(panelBase);

  const legacyDual = {
    id: 'legacy-dual',
    name: 'Legacy Dual',
    requires: ['key-bus'],
    targets: {
      panel: makeTarget(panelBase, panelHash, '0x0', 'cc', '10'),
    },
  };

  await assert.rejects(
    applyPatches(panelBase, [{ patch: legacyDual, target: 'panel' }]),
    /requires patch "key-bus"/,
  );

  // Direct validatePatchDeps calls without `target` still validate top-level requires.
  assert.throws(
    () => validatePatchDeps([{ patch: legacyDual }]),
    /requires patch "key-bus"/,
  );
});

test('non-empty per-target requires is enforced and non-array target.requires is rejected', async () => {
  const panelBase = Uint8Array.of(0x10, 0x11);
  const panelHash = await sha256hex(panelBase);

  const panelBus = {
    id: 'panel-bus',
    name: 'Panel Bus',
    targets: {
      panel: makeTarget(panelBase, panelHash, '0x0', 'dd', '10'),
    },
  };

  const panelDep = {
    id: 'panel-dep',
    name: 'Panel Dep',
    requires: ['key-bus', 'panel-bus'],
    targets: {
      panel: makeTarget(panelBase, panelHash, '0x1', 'ee', '11', { requires: ['panel-bus'] }),
    },
  };

  await assert.rejects(
    applyPatches(panelBase, [{ patch: panelDep, target: 'panel' }]),
    /requires patch "panel-bus"/,
  );

  const ok = await applyPatches(panelBase, [
    { patch: panelBus, target: 'panel' },
    { patch: panelDep, target: 'panel' },
  ]);
  assert.deepEqual(ok.image, Uint8Array.of(0xdd, 0xee));

  const badTargetRequires = {
    id: 'bad-target-req',
    name: 'Bad Target Req',
    targets: {
      panel: makeTarget(panelBase, panelHash, '0x0', 'ff', '10', { requires: 'panel-bus' }),
    },
  };
  await assert.rejects(
    applyPatches(panelBase, [{ patch: badTargetRequires, target: 'panel' }]),
    /requires must be an array/,
  );
});

test('skipped non-target prerequisite satisfies top-level requires in applyPatches', async () => {
  const mainBase = Uint8Array.of(0x00, 0x01);
  const panelBase = Uint8Array.of(0x10, 0x11);
  const mainHash = await sha256hex(mainBase);
  const panelHash = await sha256hex(panelBase);

  const keyhookChain = {
    id: 'keyhook-chain',
    name: 'Key Hook Chain',
    targets: {
      main: makeTarget(mainBase, mainHash, '0x0', 'aa', '00'),
    },
  };

  const eq = {
    id: 'eq',
    name: 'RX Audio EQ',
    requires: ['keyhook-chain'],
    targets: {
      main: makeTarget(mainBase, mainHash, '0x1', 'bb', '01'),
      panel: makeTarget(panelBase, panelHash, '0x0', 'cc', '10'),
    },
  };

  // Passing the MAIN-only prerequisite alongside the multi-board patch satisfies
  // top-level `requires` when building PANEL (matching ft891patch CLI behavior).
  const ok = await applyPatches(panelBase, [
    { patch: keyhookChain, target: 'panel' },
    { patch: eq, target: 'panel' },
  ]);
  assert.deepEqual(ok.image, Uint8Array.of(0xcc, 0x11));
  assert.equal(ok.applied.length, 1);

  // Omitting the prerequisite when target.requires is not set still fails.
  await assert.rejects(
    applyPatches(panelBase, [{ patch: eq, target: 'panel' }]),
    /requires patch "keyhook-chain"/,
  );
});
