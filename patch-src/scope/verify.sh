#!/usr/bin/env bash
# verify.sh — prove that ../../patches/ft891_scope.patch.json carries exactly the
# source in this folder and NO Yaesu firmware. It assembles the five H8S MAIN
# caves and the TMS320C674x DSP cave from source and compares them byte-for-byte
# to the bytes in the patch. No firmware is needed to verify — only to *apply* the
# patch (you supply your own official image).
#
# Toolchains:
#   MAIN  binutils-h8300-linux-gnu  (h8300-linux-gnu-as / -ld / -objcopy)   [required]
#   DSP   TI C6000 asm6x  ($ASM6X, default /opt/ti-cgt-c6000/bin/asm6x)      [optional:
#         if absent, the DSP cave check is skipped with a notice]
set -euo pipefail
cd "$(dirname "$0")"
PATCH=../../patches/ft891_scope.patch.json
ASM6X="${ASM6X:-/opt/ti-cgt-c6000/bin/asm6x}"

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT

# ---- MAIN: assemble the five caves at their load VMAs (image is flat: off==VMA) ----
#   caveSCOPE.s        0x2F860   cooperative [FF][B0] poll sender
#   caveCMD.s          0x2FA00   new-verb parser pre-check ("ZS" -> caveB @0x2FE00)
#   caveCHUNK_chunk.s  0x2FB00   CHUNKCAP spectrum-frame capture (double-buffered)
#   caveA_live.s       0x2FD00   RX-ISR hook body (routes capture / peek / stock)
#   caveB_scope.s      0x2FE00   "ZS" CAT dispatch (ZS1 peek / ZS2 ramread / ZS3 arm / ZS7 read)
# (caveA/caveB moved up from 0x2F200/0x2F300 so the whole scope sits above every other
#  patch's cave -- it STACKS with quickdial/waitdefer/bandupdown/ifshift/voltmeter.)
bash ./mk.sh caveSCOPE.s       2F860 "$TMP/caveSCOPE.bin"
bash ./mk.sh caveCMD.s         2FA00 "$TMP/caveCMD.bin"
bash ./mk.sh caveCHUNK_chunk.s 2FB00 "$TMP/caveCHUNK_chunk.bin"
bash ./mk.sh caveA_live.s      2FD00 "$TMP/caveA_live.bin"
bash ./mk.sh caveB_scope.s     2FE00 "$TMP/caveB_scope.bin"

# ---- DSP: assemble the cave and pack the rec8 blob (needs asm6x) ----
HAVE_DSP=0
if [ -x "$ASM6X" ]; then
  cp dsp_cave_fft.asm "$TMP/"
  ( cd "$TMP" && "$ASM6X" -mv6740 --asm_listing dsp_cave_fft.asm >/dev/null )
  python3 ./build_cave_fft.py "$TMP/dsp_cave_fft.lst" "$TMP/fft_rec8.bin" 0xe88 >/dev/null
  HAVE_DSP=1
else
  echo "note: asm6x not found at '$ASM6X' — skipping the DSP cave check (set ASM6X=... to include it)"
fi

python3 - "$PATCH" "$TMP" "$HAVE_DSP" <<'PY'
import json, sys, os, struct, binascii
patch, tmp, have_dsp = sys.argv[1], sys.argv[2], sys.argv[3] == "1"
P = json.load(open(patch))
ok = True

# ---------------- MAIN ----------------
CAVES = [("caveSCOPE.bin", 0x2F860), ("caveCMD.bin", 0x2FA00),
         ("caveCHUNK_chunk.bin", 0x2FB00),
         ("caveA_live.bin", 0x2FD00), ("caveB_scope.bin", 0x2FE00)]
CAVE_START = 0x2F12E   # start of the free 0xFF arena; below it = in-place redirects
# the three in-place redirect hooks, as they appear in the patch (changed bytes only):
HOOKS = {
    0x192db: ("02fa00",   "jsr @0x2FA00  (full 5e 02 fa 00 @0x192da; was jsr @0x19208)"),
    0x1ef57: ("02f860",   "jsr @0x2F860  (full 5e 02 f8 60 @0x1ef56; was jsr @0x1f05c)"),
    0x2031e: ("5a02fd00", "jmp @0x2FD00  (RX-ISR head)"),
}

main = P["targets"]["main"]
regs = [(int(r["offset"], 16), binascii.unhexlify(r["hex"])) for r in main["regions"]]
accounted = [False] * len(regs)

print("MAIN — five H8S caves vs the patch:")
for name, vma in CAVES:
    built = open(os.path.join(tmp, name), "rb").read()
    recon = bytearray(b"\xff" * len(built))        # cave gaps are erased 0xFF in the image
    for idx, (off, data) in enumerate(regs):
        if vma <= off and off + len(data) <= vma + len(built):
            recon[off - vma:off - vma + len(data)] = data
            accounted[idx] = True
    m = bytes(recon) == built
    ok &= m
    print("  %-20s @0x%05x  %4d B  matches patch: %s" % (name, vma, len(built), m))

print("MAIN — in-place redirect hooks (the only below-cave edits):")
for idx, (off, data) in enumerate(regs):
    if off >= CAVE_START:
        if not accounted[idx]:
            print("  !! UNACCOUNTED cave-area region @0x%05x (%d B)" % (off, len(data)))
            ok = False
        continue
    got = binascii.hexlify(data).decode()
    exp = HOOKS.get(off)
    good = exp is not None and got == exp[0]
    ok &= good
    desc = exp[1] if exp else "UNEXPECTED in-place edit"
    print("  @0x%05x -> %-10s %s  [%s]" % (off, got, "OK" if good else "FAIL", desc))
    accounted[idx] = True

# ---------------- DSP ----------------
if have_dsp:
    print("DSP — TMS320C674x cave vs the patch:")
    blob = open(os.path.join(tmp, "fft_rec8.bin"), "rb").read()
    dsp = P["targets"]["dsp"]
    app = [r for r in dsp["regions"] if "expect" not in r]
    assert len(app) == 1, "expected exactly one append (cave) region"
    appb = binascii.unhexlify(app[0]["hex"])
    load = struct.unpack_from("<I", appb, 0)[0]
    mblob = appb[4:4 + len(blob)] == blob
    mload = load == 0x1183F000
    mterm = appb[4 + len(blob):] == b"\x00\x00\x00\x00"
    ok &= mblob and mload and mterm
    print("  cave blob (%d B) matches patch: %s" % (len(blob), mblob))
    print("  rec8 load addr 0x%08x: %s    terminator zero: %s" % (load, mload, mterm))
    print("  in-place header/hook bytes (length+checksum are auto, plus one code hook):")
    for r in dsp["regions"]:
        if "expect" in r:
            note = {0x0: "boot-table total length",
                    0x4: "boot-table checksum",
                    0xcb40: "DSP code hook -> cave",
                    0x1e560: "rec8 size field"}.get(int(r["offset"], 16), "")
            print("    @%-8s %s -> %-8s  %s" % (r["offset"], r["expect"], r["hex"], note))
else:
    print("DSP — skipped (no asm6x).")

print()
if ok:
    print("RESULT: OK — the patch is byte-for-byte the source in this folder; no Yaesu firmware.")
else:
    print("RESULT: FAILED — see the mismatches above.")
sys.exit(0 if ok else 1)
PY
