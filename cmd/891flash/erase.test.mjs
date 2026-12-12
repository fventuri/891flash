import assert from 'node:assert/strict';
import test from 'node:test';
import { blockMap } from './boot-fixture.mjs';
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
    const commands = [], blocks = blockMap();
    let offset = 0;
    const radio = {
      open() {}, clearInput() {}, reopen() {},
      send(bytes) { commands.push(bytes[0]); },
      readExactly(n, timeout) {
        switch (commands.at(-1)) {
          case 0: return [0];
          case 0x55: return [0xe6];
          case 0x26: return blocks.slice(offset, offset += n);
          case 0x20: return packet(0x30, 15, 1, 13, ...Buffer.from('4C03R5F61653R'));
          case 0x25: return packet(0x35, 9, 1, 0, 0, 0, 0, 0, 5, 255, 255);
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
    let report;
    const run = flashFirmware(radio, { target: 'main', firmware, dryRun: !expected, readback: Boolean(expected),
      ui: { diagnostics: d => { report = d; } } });
    if (expected) await assert.rejects(run, expected);
    else await run;
    const want = [0, 0x55, 0x20, 0x27, 0x25, 0x26];
    if (expected) want.push(0x10, 0x11, 0x3f, 6, 0x40);
    if (response === 6 && delay <= 10000) want.push(0x4f);
    assert.deepEqual(commands, want);
    assert.equal(report.eraseAttempted, Boolean(expected));
    assert.equal(report.eraseAck, want.includes(0x4f));
    assert.equal(report.blockAcks, 0);
  });
}

test('disconnect during baud switch retires the session even if the port reappears', async () => {
  const port = new EventTarget();
  let opens = 0;
  port.open = async () => { opens++; };
  port.writable = new WritableStream();
  port.readable = new ReadableStream();
  port.close = async () => { port.dispatchEvent(new Event('disconnect')); };
  const tr = new WebSerialTransport(port);
  await tr.open(19200);
  await assert.rejects(tr.reopen(57600), /disconnected/);
  await assert.rejects(tr.send([6]), /disconnected/);
  assert.equal(opens, 1);
  await tr.close();
});

test('a disconnected WebSerial reader wakes a pending read', async () => {
  const tr = new WebSerialTransport({});
  tr._pumping = true;
  tr._reader = { read: async () => ({ done: true }) };
  const pending = tr.readExactly(1, 100);
  await tr._pump();
  await assert.rejects(pending, /closed/);
});
