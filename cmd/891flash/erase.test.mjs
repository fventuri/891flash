import assert from 'node:assert/strict';
import test from 'node:test';
import { flashFirmware, FIRMWARE_SIZE } from './web/src/flash.js';
import { WebSerialTransport } from './web/src/transport.js';

function packet(...body) {
  return Uint8Array.of(...body, -body.reduce((sum, b) => sum + b, 0));
}

// Stop at the first status poll. Model ACK latency against the writer's
// deadline so even the lost-ACK case needs no real 15-second wait.
for (const [name, delay, response, expected] of [
  ['late ACK', 6500, 6, /status poll/], ['margin', 10000, 6, /status poll/],
  ['NAK', 0, 0x15, /rejected/], ['erase error', 0, 0xc0, /erase error/],
  ['lost ACK', 60000, 6, /unknown.*timeout.*Keep power on/],
  ['disconnect', 0, null, /unknown.*serial.*Keep power on/],
  ['unexpected', 0, 0xff, /unknown.*Keep power on/], ['dry', 0, null, null],
]) {
  test('erase: ' + name, async () => {
    const commands = [];
    const radio = {
      open() {}, clearInput() {}, reopen() {},
      send(bytes) { commands.push(bytes[0]); },
      readExactly(n, timeout) {
        switch (commands.at(-1)) {
          case 0x55: return [0xe6];
          case 0x20: return packet(0x30, 15, 1, 13, 52, 67, 48, 51, ...new Array(9).fill(0));
          case 0x27: return packet(0x37, 2, 0, 128);
          case 0x40:
            if (response === null) throw new Error('disconnected');
            return timeout >= delay ? [response] : null;
          case 0x4f: throw new Error('reached status poll');
          default: return [6];
        }
      },
    };
    const firmware = new Uint8Array(FIRMWARE_SIZE);
    new DataView(firmware.buffer).setUint32(0, 0x7c8);
    const run = flashFirmware(radio, { target: 'main', firmware, dryRun: !expected });
    if (expected) await assert.rejects(run, expected);
    else await run;
    const want = [0, 0x55, 0x20, 0x27];
    if (expected) want.push(0x10, 0x11, 0x3f, 6, 0x40);
    if (response === 6 && delay <= 10000) want.push(0x4f);
    assert.deepEqual(commands, want);
  });
}

test('a disconnected WebSerial reader wakes a pending read', async () => {
  const tr = new WebSerialTransport({});
  tr._pumping = true;
  tr._reader = { read: async () => ({ done: true }) };
  const pending = tr.readExactly(1, 100);
  await tr._pump();
  await assert.rejects(pending, /closed/);
});
