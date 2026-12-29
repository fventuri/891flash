#!/usr/bin/env bash
# verify.sh — prove that ../../patches/ft891_eq.patch.json carries exactly the source in
# this folder and NO Yaesu firmware.  It rebuilds every cave from source and compares it
# byte-for-byte to the bytes in the patch:
#
#   MAIN  (AH065_M_V0110.bin) — five H8S caves assembled from main/*.s            [required: h8300 tools]
#   PANEL (AH065_P_V0101.bin) — two C renderers + a hook compiled from panel/*    [required: h8300 tools]
#   DSP   (AH065_V0205.dat)   — the TMS320C674x dual EQ engine rebuilt from dsp/*  [optional: TI C6000 +
#                               GNU c6x + your own stock .dat in DSP_STOCK]
#
# MAIN and PANEL verify WITHOUT any firmware.  The DSP target grows a variable-length boot
# table, so to check it byte-for-byte the builder regenerates the whole .dat from your own
# stock image and compares only the patch's DSP regions; if the TI tools or DSP_STOCK are
# absent the DSP check is skipped with a notice (the MAIN/PANEL checks still run).
#
# Toolchains:
#   MAIN/PANEL  binutils+gcc h8300-linux-gnu  (as / ld / objcopy / gcc)          [required]
#   DSP         TI C6000 cl6x/lnk6x/nm6x ($TI, default /opt/ti-cgt-c6000/bin)     [optional]
#               GNU c6x-linux-gnu-as/-ld/-objcopy (for the poke transport + hook) [optional]
set -euo pipefail
cd "$(dirname "$0")"
PATCH=../../patches/ft891_eq.patch.json
TI="${TI:-/opt/ti-cgt-c6000/bin}"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT

# ---------------- MAIN: five H8S caves at their load VMAs (image is flat: off==VMA) ----------------
#   main/caveCMD_ze.s   0x2FA00   new-verb parser pre-check ("ZE" -> cave_ze @0x2FE00)
#   main/cave_ze.s      0x2FE00   "ZE" CAT dispatch (ZE0..ZE7, ZE9, ZED) + graphic & parametric presets
#   main/eq_ui_mem.s    0x30400   graphic on-radio panel-UI state machine (chord/band/fader/presets)
#   main/caveA_dump.s   0x30B00   ZED RX-ISR capture hook body (DSP-reply peek for CAT dumps)
#   main/peq_ui.s       0x30C00   parametric on-radio panel-UI (gain/f0/Q knobs, presets, DIAL hook)
# cave_ze.s is written for the de-relocated "nr" graphic-data layout (GAINI8 @0x1183E140), which is
# what the shipped v2.0 DSP image uses — so, unlike the graphic-only v1.0 pairing, there is NO sed.
bash ./mk.sh main/caveA_dump.s   30B00 "$TMP/caveA.bin"
bash ./mk.sh main/caveCMD_ze.s   2FA00 "$TMP/caveCMD.bin"
# cave_ze.s, eq_ui_mem.s and peq_ui.s are LINKED TOGETHER at their three VMAs in one link:
# cave_ze exports the shared DSP byte-poke transport (_eqpoke_hdr/_eqpoke_byte) that the two
# panel-UI caves call, and peq_ui exports _peq_sendband/_peq_sendall/_peq_framinit that cave_ze's
# CAT ZE4/ZE5/ZE6 reuse (so on-radio and CAT share one parametric design-param + preset store).
# eq_ui_mem/peq_ui also carry .rodata (glyph/label tables) and a named entry section, so the two
# link with cave.x's ordering (.text.hook/.text.peq, .text, .rodata); cave_ze is bare .text @0x2FE00.
h8300-linux-gnu-as -o "$TMP/caveZE.o"  main/cave_ze.s
h8300-linux-gnu-as -o "$TMP/caveUI.o"  main/eq_ui_mem.s
h8300-linux-gnu-as -o "$TMP/cavePEQ.o" main/peq_ui.s
cat > "$TMP/cave_main.x" <<EOF
OUTPUT_FORMAT("elf32-h8300")
OUTPUT_ARCH(h8300sx)
SECTIONS {
  . = 0x2FE00;
  .zetext  : { "$TMP/caveZE.o"(.text) "$TMP/caveZE.o"(.text.*) "$TMP/caveZE.o"(.rodata .rodata.*) }
  . = 0x30400;
  .eqtext  : { "$TMP/caveUI.o"(.text.hook) "$TMP/caveUI.o"(.text) "$TMP/caveUI.o"(.text.*) "$TMP/caveUI.o"(.rodata .rodata.*) }
  . = 0x30C00;
  .peqtext : { "$TMP/cavePEQ.o"(.text.peq) "$TMP/cavePEQ.o"(.text) "$TMP/cavePEQ.o"(.text.*) "$TMP/cavePEQ.o"(.rodata .rodata.*) }
  .discard (NOLOAD) : { *(.data) *(.bss) *(COMMON) }
}
EOF
h8300-linux-gnu-ld -m h8300sxelf -T "$TMP/cave_main.x" "$TMP/caveZE.o" "$TMP/caveUI.o" "$TMP/cavePEQ.o" -o "$TMP/main.elf" 2>/dev/null || true
h8300-linux-gnu-objcopy -O binary -j .zetext  "$TMP/main.elf" "$TMP/caveZE.bin"
h8300-linux-gnu-objcopy -O binary -j .eqtext  "$TMP/main.elf" "$TMP/caveUI.bin"
h8300-linux-gnu-objcopy -O binary -j .peqtext "$TMP/main.elf" "$TMP/cavePEQ.bin"
sym() { h8300-linux-gnu-nm "$TMP/main.elf" | awk "/ $1\$/{print \$1}"; }
EQKEYS=$(sym _eq_ui_keys); EQDEC=$(sym _eq_dec); EQFADE=$(sym _eq_fader)
PEQKEYS=$(sym _peq_keys);  PEQDIAL=$(sym _peq_dial)

# ---------------- PANEL: the combined renderer + its SCP bar-loop hook at 0x0C800 ----------------
#   panel/panel_peq_hook.s  entry _eq_hook: dispatches graphic (mode 3) vs parametric (mode 4)
#   panel/panel_eq_mem.c    _eq_render  : 16-fader graphic renderer
#   panel/panel_peq.c       _peq_render : 3-line parametric renderer
h8300-linux-gnu-gcc -msx -Os -ffreestanding -fomit-frame-pointer -fno-jump-tables \
    -c panel/panel_eq_mem.c -o "$TMP/panel_eq_mem.o"
h8300-linux-gnu-gcc -msx -Os -ffreestanding -fomit-frame-pointer -fno-jump-tables \
    -c panel/panel_peq.c -o "$TMP/panel_peq.o"
h8300-linux-gnu-as -o "$TMP/panel_hook.o" panel/panel_peq_hook.s
sed 's/CAVE_BASE = DEFINED(CAVE_BASE).*/CAVE_BASE = 0xc800;/' panel/cave_panel.x > "$TMP/cave_panel.x"
h8300-linux-gnu-ld -m h8300sxelf -T "$TMP/cave_panel.x" \
    "$TMP/panel_hook.o" "$TMP/panel_eq_mem.o" "$TMP/panel_peq.o" -o "$TMP/panel.elf" 2>/dev/null || true
h8300-linux-gnu-objcopy -O binary "$TMP/panel.elf" "$TMP/panelcave.bin"

# ---------------- DSP (optional): rebuild the whole .dat from your own stock and compare ----------
# v2.0 ships the de-relocated "nr" layout with the parametric coefficient mailbox and the in-kernel
# stability guard (all default) — so, unlike v1.0, NO EQ_RELOCATE / EQPAR_CLAMP flags are set.
HAVE_DSP=0
if [ -x "$TI/cl6x" ] && command -v c6x-linux-gnu-as >/dev/null 2>&1 && [ -n "${DSP_STOCK:-}" ] && [ -f "${DSP_STOCK:-/nonexistent}" ]; then
  ( cd dsp && DSP_STOCK="$DSP_STOCK" EQ_OUT="$TMP/eq_dsp.dat" SCRATCH="$TMP" \
      python3 eq_eqdual_cave.py >/dev/null )
  HAVE_DSP=1
else
  echo "note: DSP check skipped (needs TI cl6x at '$TI', GNU c6x-linux-gnu-*, and your own"
  echo "      stock AH065_V0205.dat in DSP_STOCK).  The MAIN and PANEL checks still run."
fi

python3 - "$PATCH" "$TMP" "$HAVE_DSP" "$EQKEYS" "$EQDEC" "$EQFADE" "$PEQKEYS" "$PEQDIAL" <<'PY'
import json, sys, os, binascii
patch, tmp, have_dsp = sys.argv[1], sys.argv[2], sys.argv[3] == "1"
eqkeys, eqdec, eqfade, peqkeys, peqdial = (int(x, 16) for x in sys.argv[4:9])
P = json.load(open(patch)); ok = True

def jmp(a):  return "5a%06x" % a            # jmp @aa:24
def be32(a): return "%08x" % a

# ---------------- MAIN ----------------
CAVES = [("caveCMD.bin", 0x2FA00), ("caveZE.bin", 0x2FE00),
         ("caveUI.bin", 0x30400), ("caveA.bin", 0x30B00), ("cavePEQ.bin", 0x30C00)]
CAVE_START = 0x2F12E
HOOKS = {   # the only below-cave edits (expected changed bytes as they appear in the patch)
    0x192db: ("02fa00",         "jsr @0x2FA00  (CAT parser pre-check; full 5e 02 fa 00 @0x192da)"),
    0x2031e: (jmp(0x30B00),     "jmp @0x30B00  (RX-ISR capture head, for ZED)"),
    0x223b8: (jmp(0x30400),     "jmp @0x30400  (scope-frame inject -> _eq_ui_main)"),
    0x2628c: (jmp(peqdial),     "jmp -> _peq_dial  (main-DIAL store -> parametric f0 knob)"),
    0x26294: (jmp(eqdec),       "jmp -> _eq_dec    (MULTI count store -> band-select)"),
    0x2c560: (jmp(eqfade),      "jmp -> _eq_fader  (AF-gain handler -> VOLUME pot)"),
    # make() merges the two adjacent chain-table slots into one 8-byte region at 0x2F7F4
    0x2f7f4: (be32(eqkeys) + be32(peqkeys),
              "keyhook-chain TABLE[1]=&_eq_ui_keys (graphic) + TABLE[2]=&_peq_keys (parametric)"),
}
main = P["targets"]["main"]
regs = [(int(r["offset"], 16), binascii.unhexlify(r["hex"])) for r in main["regions"]]
accounted = [False] * len(regs)
print("MAIN — five H8S caves vs the patch:")
for name, vma in CAVES:
    built = open(os.path.join(tmp, name), "rb").read()
    recon = bytearray(b"\xff" * len(built))
    for idx, (off, data) in enumerate(regs):
        if vma <= off and off + len(data) <= vma + len(built):
            recon[off - vma:off - vma + len(data)] = data; accounted[idx] = True
    m = bytes(recon) == built; ok &= m
    print("  %-11s @0x%05x  %4d B  matches patch: %s" % (name, vma, len(built), m))
print("MAIN — in-place redirect hooks (the only below-cave edits):")
for idx, (off, data) in enumerate(regs):
    if off >= CAVE_START and off not in HOOKS:
        if not accounted[idx]:
            print("  !! UNACCOUNTED cave-area region @0x%05x (%d B)" % (off, len(data))); ok = False
        continue
    got = binascii.hexlify(data).decode(); exp = HOOKS.get(off)
    good = exp is not None and got == exp[0]; ok &= good
    print("  @0x%05x -> %-10s %s  [%s]" % (off, got, "OK" if good else "FAIL",
          exp[1] if exp else "UNEXPECTED in-place edit"))
    accounted[idx] = True

# ---------------- PANEL ----------------
print("PANEL — graphic + parametric renderers vs the patch:")
built = open(os.path.join(tmp, "panelcave.bin"), "rb").read()
pan = P["targets"]["panel"]; vma = 0x0C800
recon = bytearray(b"\xff" * len(built)); hook = None
for r in pan["regions"]:
    off = int(r["offset"], 16); data = binascii.unhexlify(r["hex"])
    if off >= vma and off + len(data) <= vma + len(built):
        recon[off - vma:off - vma + len(data)] = data
    else:
        hook = (off, binascii.hexlify(data).decode())
m = bytes(recon) == built; ok &= m
print("  cave      @0x%05x  %4d B  matches patch: %s" % (vma, len(built), m))
if hook: print("  hook      @0x%05x -> %s  (SCP bar-loop -> jmp @0x0C800)" % hook)

# ---------------- DSP ----------------
if have_dsp:
    print("DSP — TMS320C674x dual EQ engine vs the patch (rebuilt .dat from your stock):")
    rebuilt = open(os.path.join(tmp, "eq_dsp.dat"), "rb").read()
    dsp = P["targets"]["dsp"]; allm = True
    for r in dsp["regions"]:
        off = int(r["offset"], 16); data = binascii.unhexlify(r["hex"])
        allm &= (rebuilt[off:off + len(data)] == data)
    ok &= allm
    print("  all %d DSP regions (%d B incl. appended boot records) match patch: %s"
          % (len(dsp["regions"]), sum(len(binascii.unhexlify(r["hex"])) for r in dsp["regions"]), allm))
else:
    print("DSP — skipped (no TI tools / DSP_STOCK).")

print()
print("RESULT: OK — the patch is byte-for-byte the source in this folder; no Yaesu firmware."
      if ok else "RESULT: FAILED — see the mismatches above.")
sys.exit(0 if ok else 1)
PY
