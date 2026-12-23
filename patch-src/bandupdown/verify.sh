#!/usr/bin/env bash
# verify.sh — build the band up/down code-cave routine from band_updown.s in this
# folder and confirm it is byte-for-byte the cave region distributed in
# ../../patches/ft891_bandupdown.patch.json.
#
# This proves the published patch is exactly this source and contains no Yaesu
# firmware. No firmware is needed to build or verify (only to *apply* the patch;
# you supply your own official image).
#
# Requires an H8/300H (H8SX) cross toolchain:
#   binutils-h8300-linux-gnu  (h8300-linux-gnu-as / -ld / -objcopy)
set -euo pipefail
cd "$(dirname "$0")"

PATCH=../../patches/ft891_bandupdown.patch.json
AS=h8300-linux-gnu-as
LD=h8300-linux-gnu-ld
OC=h8300-linux-gnu-objcopy

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# The cave routine is position-dependent: pass its placement address as CAVE_BASE
# so absolute references (jumps into shared firmware, &rodata) resolve correctly.
build() {  # $1=source  $2=cave base
  $AS -mach=h8300sx "$1" -o "$TMP/$1.o"
  $LD -m h8300sxelf -T cave.x --defsym "CAVE_BASE=$2" "$TMP/$1.o" -o "$TMP/$1.elf" 2>/dev/null || true
  $OC -O binary "$TMP/$1.elf" "$TMP/$1.bin"
}
build band_updown.s 0x2f480

python3 - "$PATCH" "$TMP" <<'PY'
import json, sys, os, binascii
p = json.load(open(sys.argv[1])); tmp = sys.argv[2]
# ft891patch make fragments a cave wherever a built byte equals the erased 0xFF base,
# so reconstruct the cave span from all regions that fall inside it before comparing.
regs = [(int(r['offset'], 16), binascii.unhexlify(r['hex'])) for r in p['targets']['main']['regions']]
ok = True
accounted = [False] * len(regs)
CAVE = 0x2f480
built = open(os.path.join(tmp, 'band_updown.s.bin'), 'rb').read()
recon = bytearray(b'\xff' * len(built))
for i, (off, data) in enumerate(regs):
    if CAVE <= off and off + len(data) <= CAVE + len(built):
        recon[off - CAVE:off - CAVE + len(data)] = data; accounted[i] = True
m = bytes(recon) == built; ok &= m
print("band_updown.s @0x%05x: built %3d B  matches patch: %s" % (CAVE, len(built), m))
# the one registration edit: TABLE[0] @0x2F7F0 = &_bandkeys (0x2F480), big-endian
TABLE0 = 0x2f7f0
exp = bytes([0x00, 0x02, 0xf4, 0x80])
for i, (off, data) in enumerate(regs):
    if off == TABLE0:
        g = data == exp; ok &= g; accounted[i] = True
        print("  TABLE[0] @0x%05x -> %s  %s" % (off, binascii.hexlify(data).decode(),
              "OK (&_bandkeys)" if g else "FAIL"))
bad = [hex(regs[i][0]) for i in range(len(regs)) if not accounted[i]]
if bad:
    print("  !! UNEXPECTED regions:", bad); ok = False
sys.exit(0 if ok else 1)
PY

echo "OK: the patch is byte-for-byte band_updown.s in this folder plus the chain-table edit."
