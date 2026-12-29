# FT-891 RX Audio Equalizer — source

Source for **`../../patches/ft891_eq.patch.json`** (MAIN + PANEL + DSP targets): a receive-audio
equalizer with **two** engines — a 16-band **graphic** EQ and a 3-band **parametric** EQ — each
drivable over CAT with the new **`ZE`** verb or from an on-radio panel overlay. For the wire protocol see
[`../../docs/ZE_EQ_PROTOCOL.md`](../../docs/ZE_EQ_PROTOCOL.md).

Rebuild the caves without a firmware image (MAIN + PANEL). To rebuild the DSP target
byte-for-byte, or to apply the patch to any board, you supply your **own** official FT-891
files.

> **Receive only.** The EQ lives in the DSP's RX-audio path; the TX path, IF/roofing filters
> and demodulator are untouched. Bypassed (the power-on default) the audio is bit-exact stock.

## What it does

Three cooperating pieces that share one set of EQ state:

- **MAIN** (`AH065_M_V0110.bin`) gains the new 2-letter CAT verb **`ZE`** (mode, 16 graphic gains,
  3 parametric bands, two sets of 10 FRAM presets, debug sub-verbs) **and** two on-radio panel-UI
  state machines: graphic (`FAST`+`A/B`: MULTI = band, VOLUME = fader) and parametric (`FAST`+`V/M`:
  VOLUME = gain, DIAL = freq, MULTI = Q, MULTI-press = band), each with `[A]`/`[B]` SAV/RCL and a
  `BAND`+ quick-recall chord. `ZE` is added with a parser pre-check, so no stock command is hijacked.
- **PANEL** (`AH065_P_V0101.bin`) gains a combined renderer on the SCP screen: a **bipolar 16-fader**
  graphic view (0 dB center line, band cursor, frequency grid, SAV/RCL labels) and a **3-line
  parametric** view (per-band f0/Q/gain), dispatched by operating mode.
- **DSP** (`AH065_V0205.dat`) gains **both** engines: the 16-band constant-Q bandpass EQ
  (`y = x + Σ gain_b·BP_b(x)`, Fs = 96 kHz) and the 3-band RBJ parametric cascade (with an
  in-kernel coefficient stability guard), a MODE byte the MCU sets (0 bypass / 1 graphic /
  2 parametric), a coefficient mailbox @0x1183EF00, and the write-only poke channel the `ZE`
  verb relays through.

## Files

| File | Board | Role |
|------|-------|------|
| `main/caveA_dump.s` | MAIN @0x30B00 | `ZED` RX-ISR capture hook body (captures the DSP's reply for CAT dumps); hook @0x2031E |
| `main/caveCMD_ze.s` | MAIN @0x2FA00 | new-verb parser pre-check (`"ZE"` → `cave_ze`), hook @0x192DA |
| `main/cave_ze.s` | MAIN @0x2FE00 | `ZE` CAT dispatch: `ZE0`..`ZE7`, `ZE9`, `ZED` + FRAM presets. Parametric `ZE4`/`ZE5`/`ZE6` share the panel's `{f0,qi,gi}` design params + preset store (reusing `peq_ui`'s `_peq_sendband`/`_peq_sendall`/`_peq_framinit`); `ZE7` is the raw-coeff validation poke. Exports the shared DSP byte-poke transport `_eqpoke_hdr`/`_eqpoke_byte` |
| `main/eq_ui_mem.s` | MAIN @0x30400 | GRAPHIC on-radio panel UI: chord entry, band-select, VOLUME fader, SAV/RCL |
| `main/peq_ui.s` | MAIN @0x30C00 | PARAMETRIC on-radio panel UI: gain/f0/Q knobs, band select, SAV/RCL, DIAL hook; linked with `eq_ui_mem.s` + `cave_ze.s` |
| `main/cave.x` | — | generic single-cave H8S linker-script reference (`.text.hook`/`.text`/`.rodata` ordering); the actual combined link of `cave_ze.s`+`eq_ui_mem.s`+`peq_ui.s` at their three VMAs is in `verify.sh` |
| `panel/panel_peq_hook.s` | PANEL @0x0C800 | SCP bar-loop hook @0x43EC → `_eq_hook`, dispatches graphic (mode 3) vs parametric (mode 4) |
| `panel/panel_eq_mem.c` | PANEL | `_eq_render`: bipolar 16-fader graphic renderer + frame/grid/labels/cursor |
| `panel/panel_peq.c` | PANEL | `_peq_render`: 3-line parametric renderer |
| `panel/cave_panel.x` | — | PANEL linker script |
| `dsp/eq_eqdual_cave.py` | DSP | builds the DSP `.dat` from your stock: engine + data + transport + hooks |
| `dsp/eq16_src/` | DSP | 16-band graphic kernel: `design_eq16.py` (filterbank), `gen_eq16u.py` (kernel C) |
| `dsp/eqpar_src/` | DSP | parametric kernel: `gen_eqpar_asm.py` (hand-scheduled C6x asm + stability guard), `eqpar_design.*` (coeff→biquad), `rbj.py`, and the sim/validation tools used to prove stability |
| `dsp/eq_poke_transport.py` | DSP | the H8S↔DSP poke channel (cmd-proc hook) the `ZE` verb uses |
| `dsp/dsp_dat_tool.py` | — | add a boot record / patch bytes / show info on a TI `.dat` |
| `mk.sh` | — | assemble one H8S cave `.s` at a load VMA → flat `.bin` |
| `verify.sh` | — | rebuild every cave and compare to the JSON (DSP check is optional) |

### In-place redirect hooks (the only below-cave edits)

MAIN: `0x2F7F4`/`0x2F7F8` keyhook-chain TABLE[1]/[2] = `&_eq_ui_keys` / `&_peq_keys` (graphic +
parametric panel-UI keys; the chain owns `0xCE82`, not this patch) · `0x192DA` `jsr @0x2FA00`
(parser pre-check) · `0x2031E` `jmp @0x30B00` (RX-ISR capture, for `ZED`) · `0x223B8` `jmp @0x30400`
(scope-frame inject) · `0x2628C` `jmp → _peq_dial` (main-DIAL store → parametric f0 knob) ·
`0x26294` `jmp → _eq_dec` (MULTI count store → band-select) · `0x2C560` `jmp → _eq_fader`
(AF-gain handler → VOLUME fader).
PANEL: `0x43EC` `jmp @0x0C800` (SCP bar-loop).
DSP: audio-ISR hook `0x11804580` → dispatcher `0x1183A000`; cmd-proc hook `0x1180EB24` (poke).

## Verify (MAIN + PANEL need no firmware)

```sh
./verify.sh                                    # MAIN + PANEL byte-for-byte; DSP skipped
DSP_STOCK=/path/AH065_V0205.dat ./verify.sh    # also rebuild + check the DSP target
```

It assembles the five H8S MAIN caves and the two PANEL renderers from the source here and confirms
they are **byte-for-byte** the bytes in `ft891_eq.patch.json`, then lists the in-place hooks.
With `DSP_STOCK` set to your own official `AH065_V0205.dat` **and** the DSP toolchains present,
it also regenerates the whole DSP `.dat` and checks every DSP region. Requires:

- **MAIN/PANEL:** `binutils`+`gcc` `h8300-linux-gnu` (`as` / `ld` / `objcopy` / `gcc`).
- **DSP (optional):** TI C6000 `cl6x`/`lnk6x`/`nm6x` (`$TI`, default `/opt/ti-cgt-c6000/bin`)
  **and** GNU `c6x-linux-gnu-as`/`-ld`/`-objcopy`. If either is missing, or `DSP_STOCK` is
  unset, the DSP check is skipped with a notice and the MAIN/PANEL checks still run.

The DSP target grows a variable-length boot table, so unlike MAIN/PANEL it is checked by
rebuilding the full `.dat` from your stock image and comparing the patch's DSP regions. v2.0
ships the de-relocated "nr" layout (graphic gains @0x1183E140) with the parametric coefficient
mailbox and the in-kernel stability guard, all defaults — so `verify.sh` builds it with **no**
`EQ_RELOCATE`/`EQPAR_CLAMP` flags.

## Prepare files offline

With `ft891patch` on PATH, set `FW` to a private folder with your **decoded** MAIN/PANEL and
official DSP inputs, and `OUT` to another private folder. These produce files, not writes:

```sh
ft891patch patch -in "$FW/AH065_M_V0110.bin" -patch ../../patches/ft891_eq.patch.json -target main  -out "$OUT/eq_main.bin"
ft891patch patch -in "$FW/AH065_P_V0101.bin" -patch ../../patches/ft891_eq.patch.json -target panel -out "$OUT/eq_panel.bin"
ft891patch patch -in "$FW/AH065_V0205.dat"   -patch ../../patches/ft891_eq.patch.json -target dsp   -out "$OUT/eq_dsp.dat"
```

## Stacking and conflicts

This patch **owns the DSP** and, on MAIN, owns the CAT-parser and RX-ISR hooks the scope also
uses. Its JSON therefore declares `"conflicts": ["scope"]` and the tools reject that combination.
For the front panel it no longer owns `0xCE82` directly: it **requires `keyhook_chain`** and
**`bandupdown`** (`"requires": ["keyhook-chain", "bandupdown"]`) and registers `_eq_ui_keys`
(graphic) and `_peq_keys` (parametric) in the shared dispatcher's TABLE[1]/[2]. `bandupdown`
(TABLE[0]) provides the silent-band key hold that the `BAND`+ quick-recall chords ride on —
flash `keyhook_chain` + `bandupdown` + `eq` together. It also stacks
with `voltmeter` (different MAIN cave + a PANEL cave at `0x0C640`, clear of this one at `0x0C800`),
with `quickdial` (the EQ's `ZED` RX-capture cave was moved from `0x2F200` to `0x30B00` so it no
longer overlaps quickdial's cave), and with other MAIN-only mods that stay clear of the key chain's
caves. Non-overlapping file edits do not by themselves prove runtime compatibility — test the whole
stack. See the [allocation guide](../../docs/CAVE_ALLOCATION.md) and the ledgers.

> ⚠️ **DSP version:** flash the DSP target only on a radio with Menu `18-02 [DSP VERSION]` at
> `V02-05` or older (see the repository README). MAIN and PANEL alone never touch DSP, but this
> feature needs all three boards.
