// In-memory Renesas block map, independent of the writer's address checks.
export function blockMap(width = 2, count = 14) {
  const reply = new Uint8Array(1 + width + 1 + count * 8 + 1);
  reply[0] = 0x36;
  reply[width] = 1 + count * 8;
  reply[width + 1] = count;
  const view = new DataView(reply.buffer);
  for (let i = 0; i < count; i++) {
    const start = i <= 8 ? i * 4096 : (i - 8) * 65536;
    const end = i < 8 ? start + 4095 : (i - 7) * 65536 - 1;
    view.setUint32(width + 2 + 8 * i, start);
    view.setUint32(width + 6 + 8 * i, end);
  }
  reply[reply.length - 1] = -reply.reduce((sum, b) => sum + b, 0);
  return reply;
}
