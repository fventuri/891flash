// sfl.js — decode a Yaesu FT-891 .SFL firmware file into a raw 0x60000 image.
//
// Port of decode_sfl.py. The web flasher writes the decoded .bin directly over
// serial, so only decoding is needed here (no SFL encoder).
//
// Algorithm (from YFSW023.exe): lines starting "VS" are encoded S0 records
// (drop "VS", prepend "S0"); every line after the first "VS" is decoded too.
// Stream cipher: plain = (encoded - table[ctr]) & 0xFF, ctr cycles 0..42 across
// all decoded characters. The payload is then parsed as Motorola S-records.

export const IMAGE_SIZE = 0x60000; // 384 KB address space, 0xFF = erased

// 43-byte decode table (VA 0x496c28 in YFSW023.exe).
const DECODE_TABLE = [
  0x1e, 0x27, 0x1b, 0x12, 0x11, 0x16, 0x19, 0x17,
  0x24, 0x25, 0x29, 0x1c, 0x0d, 0x0b, 0x06, 0x04,
  0x03, 0x01, 0x02, 0x05, 0x07, 0x0c, 0x0e, 0x0f,
  0x18, 0x1d, 0x20, 0x22, 0x2a, 0x2b, 0x08, 0x09,
  0x0a, 0x10, 0x13, 0x14, 0x15, 0x1a, 0x1f, 0x21,
  0x28, 0x23, 0x26,
];

// Keep encrypted bytes intact: decoding the entire file as text can change
// values above 0x7f. Only the unencrypted comment header is ASCII.
function* lines(bytes) {
  let start = 0;
  while (start < bytes.length) {
    let end = bytes.indexOf(10, start);
    if (end < 0) end = bytes.length;
    yield bytes.subarray(start, bytes[end - 1] === 13 ? end - 1 : end);
    start = end + 1;
  }
}

function parseSrec(rec) {
  if (!/^S[0123789](?:[0-9a-fA-F]{2})+$/.test(rec)) throw new Error('invalid S-record');
  const type = rec[1];
  const width = { 0: 2, 1: 2, 2: 3, 3: 4, 7: 4, 8: 3, 9: 2 }[type];
  const raw = new Uint8Array((rec.length - 2) / 2);
  for (let i = 0; i < raw.length; i++) raw[i] = parseInt(rec.slice(2 + i * 2, 4 + i * 2), 16);
  if (raw.length !== raw[0] + 1 || raw.length < width + 2) throw new Error('invalid S-record count');
  if ((raw.reduce((sum, b) => sum + b, 0) & 0xff) !== 0xff) throw new Error('bad S-record checksum');
  if (type === '0') return null;
  const data = raw.subarray(1 + width, -1);
  if (type >= '7') {
    if (data.length) throw new Error('invalid S-record terminator');
    return 'END';
  }
  const addr = raw.subarray(1, 1 + width).reduce((a, b) => a * 256 + b, 0);
  if (addr >= IMAGE_SIZE || addr + data.length > IMAGE_SIZE) throw new Error('S-record outside image');
  return { addr, data };
}

export function decodeSFL(fileBytes) {
  const image = new Uint8Array(IMAGE_SIZE).fill(0xff);
  const ascii = new TextDecoder('ascii');
  let counter = 0, records = 0, bytesWritten = 0;
  let vsSeen = false, ended = false, expected = null;
  for (const line of lines(fileBytes)) {
    if (!vsSeen && !(line[0] === 0x56 && line[1] === 0x53)) {
      const header = ascii.decode(line);
      if (header.includes('[CHECK SUM]')) {
        const match = header.match(/\[CHECK SUM\]\s*([0-9a-fA-F]{8})\(/);
        if (!match || expected !== null) throw new Error('invalid SFL [CHECK SUM] header');
        expected = parseInt(match[1], 16);
      }
      continue;
    }
    if (!line.length || line[0] === 0x3b) continue;
    if (ended) throw new Error('unexpected data after SFL end record');
    let rec = vsSeen ? '' : 'S0';
    for (const byte of vsSeen ? line : line.subarray(2)) {
      rec += String.fromCharCode((byte - DECODE_TABLE[counter]) & 0xff);
      counter = (counter + 1) % DECODE_TABLE.length;
    }
    vsSeen = true;
    const r = parseSrec(rec);
    if (!r) continue;
    if (r === 'END') { ended = true; continue; }
    image.set(r.data, r.addr);
    bytesWritten += r.data.length;
    records++;
  }
  if (!vsSeen || !bytesWritten || !ended) throw new Error('incomplete SFL: need VS, data and end record');
  const checksum = image.reduce((sum, b) => sum + b, 0) >>> 0;
  if (expected !== checksum) throw new Error('missing or mismatched SFL [CHECK SUM]');
  return { image, records, bytesWritten, checksum, expected };
}
