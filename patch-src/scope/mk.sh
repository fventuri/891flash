#!/bin/bash
# Assemble ONE H8S cave .s at a load VMA -> flat .bin (position-fixed).
# usage: mk.sh <src.s> <loadaddr-hex-no-0x> <out.bin>
set -e
SRC="$1"; LOAD="$2"; OUT="$3"
D="$(dirname "$OUT")"; mkdir -p "$D"
cat > "$D/link.ld" <<LD
OUTPUT_ARCH(h8300sx)
SECTIONS { . = 0x${LOAD}; .text : { *(.text) } }
LD
h8300-linux-gnu-as      -I "$(dirname "$SRC")" -o "$D/_t.o"   "$SRC"
h8300-linux-gnu-ld      -m h8300sxelf -T "$D/link.ld" -o "$D/_t.elf" "$D/_t.o"
h8300-linux-gnu-objcopy -O binary "$D/_t.elf" "$OUT"
