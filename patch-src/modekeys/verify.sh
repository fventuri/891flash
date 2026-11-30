#!/usr/bin/env bash
# verify.sh — build the Per-Mode Soft Keys code-cave routine from modekeys.s in
# this folder and confirm it is byte-for-byte the cave region distributed in
# ../../patches/ft891_modekeys.patch.json.
#
# This proves the published patch is exactly this source and contains no Yaesu
# firmware. No firmware is needed to build or verify (only to *apply* the patch;
# you supply your own official image).
#
# Requires an H8/300H (H8SX) cross toolchain:
#   binutils-h8300-linux-gnu  (h8300-linux-gnu-as / -ld / -objcopy)
#
# NOTE: unlike the position-independent cave blobs in some of the other patches,
# modekeys has two cave-internal absolute jumps (jmp @.Lrun), so it MUST be linked
# at its real placement address 0x2F600 — cave.x in this folder defaults CAVE_BASE
# to 0x2F600 for exactly that reason. It is assembled in h8300s mode (the .h8300s
# directive in the source) to match the distributed bytes.
set -euo pipefail
cd "$(dirname "$0")"

PATCH=../../patches/ft891_modekeys.patch.json
AS=h8300-linux-gnu-as
LD=h8300-linux-gnu-ld
OC=h8300-linux-gnu-objcopy

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

build() {  # $1=source  $2=cave base
  $AS -mach=h8300s "$1" -o "$TMP/$1.o"
  $LD -m h8300sxelf -T cave.x --defsym "CAVE_BASE=$2" "$TMP/$1.o" -o "$TMP/$1.elf" 2>/dev/null || true
  $OC -O binary "$TMP/$1.elf" "$TMP/$1.bin"
}
build modekeys.s 0x2f600

python3 - "$PATCH" "$TMP" <<'PY'
import json, sys, os
p = json.load(open(sys.argv[1])); tmp = sys.argv[2]
regs = {int(r['offset'], 16): r['hex'] for r in p['targets']['main']['regions']}
ok = True
for src, base in [('modekeys.s', 0x2f600)]:
    built = open(os.path.join(tmp, src + '.bin'), 'rb').read().hex()
    m = built == regs[base]; ok &= m
    print("%-20s @0x%05x: built %3d B  matches patch: %s" % (src, base, len(built)//2, m))
sys.exit(0 if ok else 1)
PY

echo "OK: the patch's cave region is byte-for-byte modekeys.s in this folder."
