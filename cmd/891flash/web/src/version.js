// version.js — Normal-mode CAT version check (ID; / VERAH065H;) and board
// downgrade guard logic for the bundled 891flash browser UI.

import {
  PUBLIC_BOARD_VERSIONS,
  parseBoardVersion,
  compareBoardVersions,
  checkBoardDowngrade,
} from './flash.js';

export {
  PUBLIC_BOARD_VERSIONS,
  parseBoardVersion,
  compareBoardVersions,
  checkBoardDowngrade,
};

export const CAT_PROBE_BAUDS = Object.freeze([38400, 19200, 9600, 4800]);

const ASCII_SEMI = 0x3b;
const CAT_ID_EXPECTED = 'ID0650;';

/**
 * Parse a stock FT-891 `VERAH065H;` reply:
 *   `VER MV01-10 DSP02-05 LCD01-01;`
 * Returns `{ main, dsp, panel, raw }` or `null` if invalid.
 */
export function parseVerReply(rawLine) {
  const s = String(rawLine || '').trim();
  const m = /^VER\s+MV(\d{2}-\d{2})\s+DSP(\d{2}-\d{2})\s+LCD(\d{2}-\d{2});?$/i.exec(s);
  if (!m) return null;
  return {
    main: m[1],
    dsp: m[2],
    panel: m[3],
    raw: s.endsWith(';') ? s : `${s};`,
  };
}

/**
 * Read a `;`-terminated ASCII CAT reply from any transport implementing
 * `readExactly(n, timeoutMs)`. Returns the ASCII string or `null` on timeout.
 */
export async function readCatReply(transport, timeoutMs = 600, maxBytes = 128) {
  const deadline = performance.now() + timeoutMs;
  const bytes = [];
  while (bytes.length < maxBytes) {
    const rem = deadline - performance.now();
    if (rem <= 0) return null;
    const b = await transport.readExactly(1, rem);
    if (!b || b.length === 0) return null;
    bytes.push(b[0]);
    if (b[0] === ASCII_SEMI) return String.fromCharCode(...bytes);
  }
  throw new Error(`CAT reply exceeded ${maxBytes} bytes without ";"`);
}

/**
 * Query FT-891 board versions over normal-mode CAT (`ID;` + `VERAH065H;`).
 * Read-only; closes the transport after each attempt.
 *
 * @param {() => {open(baud:number):Promise<void>, clearInput():void, send(bytes:Uint8Array):Promise<void>, readExactly(n:number, timeoutMs:number):Promise<Uint8Array|null>, close():Promise<void>}} makeTransport
 * @param {{bauds?: readonly number[], timeoutMs?: number}} [opts]
 */
export async function queryCatVersions(makeTransport, { bauds = CAT_PROBE_BAUDS, timeoutMs = 600 } = {}) {
  const enc = new TextEncoder();
  let lastErr = 'no response';
  for (const baud of bauds) {
    const tr = makeTransport();
    try {
      await tr.open(baud);
      tr.clearInput();
      await tr.send(enc.encode('ID;'));
      const idReply = ((await readCatReply(tr, timeoutMs)) || '').trim();
      if (idReply !== CAT_ID_EXPECTED) {
        lastErr = `${baud} baud: ${idReply ? `unexpected ID reply "${idReply}"` : 'timeout waiting for ID;'}`;
        continue;
      }
      tr.clearInput();
      await tr.send(enc.encode('VERAH065H;'));
      const verReply = (await readCatReply(tr, timeoutMs)) || '';
      const versions = parseVerReply(verReply);
      if (!versions) {
        lastErr = `${baud} baud: ${verReply ? `unexpected VER reply "${verReply.trim()}"` : 'timeout waiting for VERAH065H;'}`;
        continue;
      }
      return { baud, versions };
    } catch (err) {
      lastErr = `${baud} baud: ${err && err.message ? err.message : err}`;
    } finally {
      try { await tr.close(); } catch (_) {}
    }
  }
  throw new Error(
    `No FT-891 normal-mode CAT reply (${lastErr}). ` +
    'Power the radio ON normally (not in programming mode), connect the Enhanced CAT USB port, close other CAT software, or choose the Menu 05-01 CAT baud rate.',
  );
}

/**
 * Evaluate board-downgrade and DSP-confirmation gates for the web flasher UI.
 * Pure function so all gating rules can be unit-tested without a browser DOM.
 */
export function evaluateFlashGuard({
  target,
  dryRun = true,
  radioVersions = null,
  dspConfirmed = false,
  imageVersion = '',
} = {}) {
  if (!target || !PUBLIC_BOARD_VERSIONS[target]) {
    return {
      canFlash: false,
      downgradeBlocked: false,
      needsDspConfirm: false,
      installedVersion: '',
      targetVersion: '',
      severity: 'none',
      message: '',
    };
  }

  const targetVersion = imageVersion ? parseBoardVersion(imageVersion).canonical : PUBLIC_BOARD_VERSIONS[target];
  const rawInstalled = radioVersions && radioVersions[target] ? String(radioVersions[target]).trim() : '';
  const installedVersion = rawInstalled ? parseBoardVersion(rawInstalled).canonical : '';

  if (installedVersion && compareBoardVersions(installedVersion, targetVersion) > 0) {
    const label = target.toUpperCase();
    const message = target === 'dsp'
      ? `DOWNGRADE BLOCKED — Your radio reports factory DSP V${installedVersion}, which is newer than Yaesu's public V${targetVersion} image. ` +
        `Flashing V${targetVersion} onto a radio with newer factory DSP (such as V02-08) locks front-panel buttons, VFO dial, S-meter, and RX/TX ` +
        `until Yaesu Technical Support supplies V${installedVersion} (or newer). Re-flashing Yaesu's December 2022 package reproduces the same lockup. ` +
        'Standard MAIN and PANEL mods never touch DSP.'
      : `DOWNGRADE BLOCKED — Your radio reports installed ${label} V${installedVersion}, which is newer than the target V${targetVersion} image. Live writes are blocked to prevent a board downgrade.`;
    return {
      canFlash: false,
      downgradeBlocked: true,
      needsDspConfirm: false,
      installedVersion,
      targetVersion,
      severity: 'danger',
      message,
    };
  }

  if (target === 'dsp') {
    if (installedVersion) {
      return {
        canFlash: true,
        downgradeBlocked: false,
        needsDspConfirm: false,
        installedVersion,
        targetVersion,
        severity: 'ok',
        message: `CAT confirmed installed DSP V${installedVersion} (compatible with V${targetVersion}). Standard MAIN and PANEL mods never require flashing DSP.`,
      };
    }
    return {
      canFlash: Boolean(dryRun || dspConfirmed),
      downgradeBlocked: false,
      needsDspConfirm: true,
      installedVersion: '',
      targetVersion,
      severity: 'warn',
      message:
        `DSP safety check required — Late-production FT-891 radios can ship with factory DSP newer than V02-05 (such as V02-08). ` +
        `Flashing V${targetVersion} onto a newer factory DSP locks front-panel buttons, VFO dial, S-meter, and RX/TX until Yaesu Technical Support ` +
        `supplies a matching newer DSP image (and Yaesu's December 2022 updater reproduces the same lockup). ` +
        `Standard MAIN and PANEL mods never touch DSP. Run "Check installed versions (normal CAT)" above or check Menu 18-02 [DSP VERSION] before writing DSP.`,
    };
  }

  return {
    canFlash: true,
    downgradeBlocked: false,
    needsDspConfirm: false,
    installedVersion,
    targetVersion,
    severity: 'none',
    message: '',
  };
}
