#!/usr/bin/env bash
# verify.sh — build the key-hook-chain head from keyhook_chain.s in this folder and
# confirm it is byte-for-byte the cave region distributed in
# ../../patches/ft891_keyhook_chain.patch.json, and that the only below-cave edit
# is the 0xCE82 redirect.
#
# This proves the published patch is exactly this source and contains no Yaesu
# firmware. No firmware is needed to build or verify (only to *apply* the patch;
# you supply your own official image).
#
# Requires an H8/300H (H8SX) cross toolchain:
#   binutils-h8300-linux-gnu  (h8300-linux-gnu-as / -ld / -objcopy)
set -euo pipefail
cd "$(dirname "$0")"

PATCH=../../patches/ft891_keyhook_chain.patch.json
AS=h8300-linux-gnu-as
LD=h8300-linux-gnu-ld
OC=h8300-linux-gnu-objcopy
CAVE=0x2f380

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

$AS -mach=h8300sx keyhook_chain.s -o "$TMP/kh.o"
$LD -m h8300sxelf -T cave.x --defsym "CAVE_BASE=$CAVE" "$TMP/kh.o" -o "$TMP/kh.elf" 2>/dev/null || true
$OC -O binary "$TMP/kh.elf" "$TMP/kh.bin"

python3 - "$PATCH" "$TMP/kh.bin" "$CAVE" <<'PY'
import json, sys, binascii
patch, built_p, cave = sys.argv[1], sys.argv[2], int(sys.argv[3], 16)
P = json.load(open(patch))
# ft891patch make fragments the cave wherever a built byte equals the erased 0xFF
# base (e.g. the 0xFF bytes of `mov.l #0xffffffff,er1`), so reconstruct the head
# span from all regions inside it before comparing.
regs = [(int(r['offset'], 16), binascii.unhexlify(r['hex'])) for r in P['targets']['main']['regions']]
built = open(built_p, 'rb').read()
ok = True
accounted = [False] * len(regs)
recon = bytearray(b'\xff' * len(built))
for i, (off, data) in enumerate(regs):
    if cave <= off and off + len(data) <= cave + len(built):
        recon[off - cave:off - cave + len(data)] = data; accounted[i] = True
m = bytes(recon) == built; ok &= m
print("head   @0x%05x: built %3d B  matches patch: %s" % (cave, len(built), m))
# the one below-cave edit: 0xCE82 -> jmp 0x2F380
HOOK = {0xce82: bytes([0x5a, (cave>>16)&0xff, (cave>>8)&0xff, cave&0xff])}
for i, (off, data) in enumerate(regs):
    if cave <= off < cave + len(built):
        continue
    exp = HOOK.get(off); good = exp is not None and data == exp; ok &= good; accounted[i] = True
    print("  @0x%05x -> %-8s %s" % (off, binascii.hexlify(data).decode(),
          "OK (jmp head)" if good else "FAIL / UNEXPECTED"))
bad = [hex(regs[i][0]) for i in range(len(regs)) if not accounted[i]]
if bad:
    print("  !! UNEXPECTED regions:", bad); ok = False
sys.exit(0 if ok else 1)
PY

echo "OK: the patch is byte-for-byte keyhook_chain.s in this folder plus the 0xCE82 redirect."
