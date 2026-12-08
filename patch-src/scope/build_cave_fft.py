#!/usr/bin/env python3
# Reconstructed DSP-cave builder: lift LE words from the asm6x .lst, pack at their
# offsets, pad through the var region, emit the rec8 blob for load @0x1183f000.
import re, sys, struct

LST = sys.argv[1] if len(sys.argv) > 1 else "dsp_cave_fft.lst"
OUT = sys.argv[2] if len(sys.argv) > 2 else "fft_cave.bin"
BLOBEND = int(sys.argv[3], 0) if len(sys.argv) > 3 else 0xB28  # record size (ends 0x1183fb28)

lst = open(LST).read().splitlines()
# .lst line: <lineno> <addr8hex(lower)> <word8HEX(upper)> <asm...>
pat = re.compile(r'^\s*\d+\s+([0-9a-f]{8})\s+([0-9A-F]{8})\s')
words = {}
for ln in lst:
    m = pat.match(ln)
    if m:
        a = int(m.group(1), 16); w = int(m.group(2), 16)
        words[a] = w
maxa = max(words)
codelen = maxa + 4
code = bytearray(max(codelen, BLOBEND))
for a, w in words.items():
    struct.pack_into('<I', code, a, w)   # little-endian word
assert code[0:4] == bytes([0xF6, 0x54, 0xBC, 0x01]), "selftest word changed: " + code[0:4].hex()
blob = bytearray(code[:BLOBEND]) if len(code) >= BLOBEND else code + bytes(BLOBEND - len(code))
while len(blob) % 4:
    blob.append(0)
open(OUT, "wb").write(blob)
print(f"code end 0x{codelen:x} ({codelen}B); blob 0x{len(blob):x} ({len(blob)}B) -> {OUT}")
print("first word LE:", code[0:4].hex())
