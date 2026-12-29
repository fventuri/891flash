// Run with Node 22.7+ (ES module syntax detection), no browser or radio.
import test from 'node:test';
import assert from 'node:assert/strict';
import {
  FIRMWARE_SIZE,
  KNOWN_DSP_V0205_SHA256,
  checkBoardDowngrade,
  compareBoardVersions,
  flashDsp,
  flashFirmware,
  parseBoardVersion,
  prepareImage,
} from './web/src/flash.js';
import {
  CAT_PROBE_BAUDS,
  evaluateFlashGuard,
  parseVerReply,
  queryCatVersions,
} from './web/src/version.js';

function makeDspTable() {
  const data = new Uint8Array(28);
  const put = (off, n) => new DataView(data.buffer).setUint32(off, n, true);
  put(0, 28); put(8, 0x1000); put(12, 4); put(16, 0x1000); put(20, 1);
  put(4, data.subarray(8).reduce((sum, b) => sum + b, 0));
  return data;
}

function makeMainImage(vector = 0x7c8) {
  const data = new Uint8Array(FIRMWARE_SIZE);
  new DataView(data.buffer).setUint32(0, vector);
  data[data.length - 1] = 255;
  return data;
}

test('board version parsing, comparison, and VERAH065H reply parsing', () => {
  assert.deepEqual(parseBoardVersion('02-05'), { major: 2, minor: 5, canonical: '02-05' });
  assert.deepEqual(parseBoardVersion('V02-08'), { major: 2, minor: 8, canonical: '02-08' });
  assert.deepEqual(parseBoardVersion(' v01-10 '), { major: 1, minor: 10, canonical: '01-10' });
  for (const bad of ['', '2-5', '0205', 'V02-0X', '02-05-01']) {
    assert.throws(() => parseBoardVersion(bad), /Invalid board version/);
  }

  assert.equal(compareBoardVersions('02-05', '02-05'), 0);
  assert.equal(compareBoardVersions('02-04', '02-05'), -1);
  assert.equal(compareBoardVersions('02-06', '02-05'), 1);
  assert.equal(compareBoardVersions('02-08', '02-05'), 1);
  assert.equal(compareBoardVersions('03-00', '02-08'), 1);

  assert.deepEqual(parseVerReply('VER MV01-10 DSP02-08 LCD01-01;'), {
    main: '01-10',
    dsp: '02-08',
    panel: '01-01',
    raw: 'VER MV01-10 DSP02-08 LCD01-01;',
  });
  assert.deepEqual(parseVerReply('ver mv01-10 dsp02-05 lcd01-01'), {
    main: '01-10',
    dsp: '02-05',
    panel: '01-01',
    raw: 'ver mv01-10 dsp02-05 lcd01-01;',
  });
  for (const bad of ['?;', '', 'VER MV01-10 DSP02-05;', 'VER MV01-10 BAD02-05 LCD01-01;']) {
    assert.equal(parseVerReply(bad), null);
  }
});

test('checkBoardDowngrade and prepareImage block downgrades before opening serial', async () => {
  const [stockSha, scopeSha, eqV1Sha, eqV2Sha] = Object.keys(KNOWN_DSP_V0205_SHA256);

  checkBoardDowngrade('dsp', '02-05', { imageSha256: stockSha });
  checkBoardDowngrade('dsp', 'V02-04', { imageSha256: stockSha });
  assert.throws(() => checkBoardDowngrade('dsp', '02-06', { imageSha256: stockSha }), /Refusing DSP downgrade/);
  assert.throws(() => checkBoardDowngrade('dsp', '02-08', { imageSha256: stockSha }), /Refusing DSP downgrade/);
  assert.throws(
    () => checkBoardDowngrade('dsp', '02-08', { imageVersion: '02-08', imageSha256: stockSha }),
    /stock AH065_V0205\.dat/,
  );
  assert.throws(
    () => checkBoardDowngrade('dsp', '02-08', { imageVersion: '02-08', imageSha256: scopeSha }),
    /bundled DSP-FFT scope image/,
  );
  assert.throws(
    () => checkBoardDowngrade('dsp', '02-08', { imageVersion: '02-08', imageSha256: eqV1Sha }),
    /bundled RX audio EQ v1\.0 image/,
  );
  assert.throws(
    () => checkBoardDowngrade('dsp', '02-08', { imageVersion: '02-08', imageSha256: eqV2Sha }),
    /bundled RX audio EQ v2\.0 image/,
  );
  // Genuine newer Yaesu recovery image (unknown SHA-256) with explicit imageVersion is allowed.
  checkBoardDowngrade('dsp', '02-08', {
    imageVersion: '02-08',
    imageSha256: '1'.repeat(64),
  });

  // MAIN / PANEL downgrade checks.
  checkBoardDowngrade('main', '01-10');
  checkBoardDowngrade('panel', '01-01');
  assert.throws(() => checkBoardDowngrade('main', '01-11'), /Refusing MAIN downgrade/);
  assert.throws(() => checkBoardDowngrade('panel', '01-02'), /Refusing PANEL downgrade/);

  // Engine functions reject before touching transport ({}).
  await assert.rejects(
    flashDsp({}, { firmware: makeDspTable(), installedVersion: '02-08' }),
    /Refusing DSP downgrade/,
  );
  await assert.rejects(
    flashFirmware({}, { target: 'main', firmware: makeMainImage(0x7c8), installedVersion: '01-11' }),
    /Refusing MAIN downgrade/,
  );
  await assert.rejects(
    flashFirmware({}, { target: 'panel', firmware: makeMainImage(0x10f6), installedVersion: '01-02' }),
    /Refusing PANEL downgrade/,
  );

  // Backward compatibility: omitting installedVersion still prepares images normally.
  assert.ok(await prepareImage('dsp', { firmware: makeDspTable() }));
});

test('queryCatVersions probes bauds, closes every attempt, and parses factory DSP V02-08', async () => {
  const tried = [];
  let closes = 0;
  const makeTransport = () => {
    let curBaud = 0;
    let rx = new Uint8Array(0);
    return {
      async open(baud) { curBaud = baud; tried.push(baud); rx = new Uint8Array(0); },
      clearInput() { rx = new Uint8Array(0); },
      async send(bytes) {
        const cmd = new TextDecoder().decode(bytes);
        if (curBaud !== 4800) return;
        const reply = cmd === 'ID;' ? 'ID0650;' : (cmd === 'VERAH065H;' ? 'VER MV01-10 DSP02-08 LCD01-01;' : '');
        rx = new TextEncoder().encode(reply);
      },
      async readExactly(n) {
        if (rx.length < n) return null;
        const out = rx.subarray(0, n);
        rx = rx.subarray(n);
        return out;
      },
      async close() { closes++; },
    };
  };

  const res = await queryCatVersions(makeTransport, { timeoutMs: 20 });
  assert.equal(res.baud, 4800);
  assert.deepEqual(tried, [...CAT_PROBE_BAUDS]);
  assert.equal(closes, CAT_PROBE_BAUDS.length);
  assert.equal(res.versions.dsp, '02-08');
  assert.equal(res.versions.main, '01-10');
  assert.equal(res.versions.panel, '01-01');

  // Wrong radio ID fails cleanly.
  const wrongId = () => {
    let rx = new Uint8Array(0);
    return {
      async open() {},
      clearInput() { rx = new Uint8Array(0); },
      async send() { rx = new TextEncoder().encode('ID0991;'); },
      async readExactly(n) {
        if (rx.length < n) return null;
        const out = rx.subarray(0, n); rx = rx.subarray(n); return out;
      },
      async close() {},
    };
  };
  await assert.rejects(queryCatVersions(wrongId, { bauds: [38400], timeoutMs: 20 }), /ID0991;/);
});

test('evaluateFlashGuard blocks detected downgrades and gates uninspected live DSP writes', () => {
  const factoryV0208 = { main: '01-10', panel: '01-01', dsp: '02-08' };
  const stockV0205 = { main: '01-10', panel: '01-01', dsp: '02-05' };

  // Factory DSP V02-08 (and V02-06) hard-blocks DSP even if dspConfirmed is true.
  for (const dspVer of ['02-06', '02-08']) {
    const g = evaluateFlashGuard({
      target: 'dsp',
      dryRun: false,
      radioVersions: { ...factoryV0208, dsp: dspVer },
      dspConfirmed: true,
    });
    assert.equal(g.downgradeBlocked, true);
    assert.equal(g.canFlash, false);
    assert.equal(g.needsDspConfirm, false);
    assert.equal(g.severity, 'danger');
    assert.match(g.message, /DOWNGRADE BLOCKED/);
  }

  // Same factory DSP V02-08 radio still allows MAIN and PANEL mods.
  assert.equal(evaluateFlashGuard({ target: 'main', dryRun: false, radioVersions: factoryV0208 }).canFlash, true);
  assert.equal(evaluateFlashGuard({ target: 'panel', dryRun: false, radioVersions: factoryV0208 }).canFlash, true);

  // Newer MAIN or PANEL is also hard-blocked.
  assert.equal(
    evaluateFlashGuard({ target: 'main', dryRun: false, radioVersions: { ...stockV0205, main: '01-11' } }).downgradeBlocked,
    true,
  );
  assert.equal(
    evaluateFlashGuard({ target: 'panel', dryRun: false, radioVersions: { ...stockV0205, panel: '01-02' } }).downgradeBlocked,
    true,
  );

  // Uninspected DSP: dry-run allowed with warning; live write blocked until confirmed.
  const dryUninspected = evaluateFlashGuard({ target: 'dsp', dryRun: true, radioVersions: null, dspConfirmed: false });
  assert.equal(dryUninspected.canFlash, true);
  assert.equal(dryUninspected.needsDspConfirm, true);
  assert.match(dryUninspected.message, /Menu 18-02/);

  const liveUninspected = evaluateFlashGuard({ target: 'dsp', dryRun: false, radioVersions: null, dspConfirmed: false });
  assert.equal(liveUninspected.canFlash, false);
  assert.equal(liveUninspected.needsDspConfirm, true);

  const liveConfirmed = evaluateFlashGuard({ target: 'dsp', dryRun: false, radioVersions: null, dspConfirmed: true });
  assert.equal(liveConfirmed.canFlash, true);
  assert.equal(liveConfirmed.needsDspConfirm, true);

  // CAT-confirmed DSP V02-05 allows live write without manual checkbox.
  const catOk = evaluateFlashGuard({ target: 'dsp', dryRun: false, radioVersions: stockV0205, dspConfirmed: false });
  assert.equal(catOk.canFlash, true);
  assert.equal(catOk.downgradeBlocked, false);
  assert.equal(catOk.needsDspConfirm, false);
  assert.equal(catOk.severity, 'ok');
});
