# FT-891 DSP-FFT Scope — source

Source for **`../../patches/ft891_scope.patch.json`** (MAIN + DSP targets): a live
~24 kHz DSP-FFT panadapter you read over CAT with the new **`ZS`** verb. For the wire
protocol see [`../../docs/ZS_SCOPE_PROTOCOL.md`](../../docs/ZS_SCOPE_PROTOCOL.md); for a
working client see [`../../examples/ft891_scope.py`](../../examples/ft891_scope.py).

As with every patch here, these are **only the mod author's own bytes** — assemble them
yourself and apply the result to your **own** official firmware. No Yaesu firmware is
included, and none is needed to *verify* (only to *apply*).

## What it does

Two cooperating pieces:

- **MAIN** (`AH065_M_V0110.bin`) gains a new 2-letter CAT verb **`ZS`** — arm the scope
  (`ZS301;`) and read a 512-bin spectrum frame (`ZS7;`). It is added via a parser pre-check,
  so **no stock command is hijacked** (`KM` keeps its keyer-memory handler).
- **DSP** (`AH065_V0205.dat`) gains a **1024-pt FFT** spectrum engine (on the 24 kHz 3rd IF)
  with a **3 kHz fixed-comb fix** (a per-capture-buffer transient is removed in the frequency
  domain — comb bins at multiples of Fs/32 are interpolated from their clean neighbours after
  the FFT, carrier bin spared — which is calibration-free and immune to the transient's
  per-power-on amplitude swing).

## Files

| File | Board | Role |
|------|-------|------|
| `caveSCOPE.s` | MAIN @0x2F860 | cooperative `[FF][B0]` poll sender |
| `caveCMD.s` | MAIN @0x2FA00 | new-verb parser pre-check (`"ZS"` → caveB @0x2FE00), hook @0x192da |
| `caveCHUNK_chunk.s` | MAIN @0x2FB00 | `CHUNKCAP` spectrum-frame capture, double-buffered |
| `caveA_live.s` | MAIN @0x2FD00 | RX-ISR hook body (routes spectrum capture / peek / stock) |
| `caveB_scope.s` | MAIN @0x2FE00 | `ZS` dispatch: `ZS1` peek, `ZS2` RAM read, `ZS3` arm, `ZS7` read |
| `dsp_cave_fft.asm` | DSP @0x1183F000 | the FFT spectrum engine + de-comb (TMS320C674x / C6x) |
| `ram.inc` | — | MAIN scratch, capture and spectrum buffers above stock CAT RAM (see [ledger](../../docs/ram_main.tsv)) |
| `mk.sh` | — | assemble one H8S cave `.s` at a load VMA → flat `.bin` |
| `build_cave_fft.py` | — | pack the DSP cave blob (`rec8`) from the `asm6x` listing |
| `splice_main.py` | — | *(reference)* splice the 5 caves + 3 hooks into a stock MAIN `.bin` |
| `splice_dsp.py` | — | *(reference)* splice the DSP cave `rec8` into a stock `.dat`, fix len+checksum |
| `verify.sh` | — | **prove the patch == this source, no Yaesu firmware** |

MAIN in-place redirect hooks (the only below-cave edits): `0x192da` `jsr @0x2FA00`,
`0x1ef56` `jsr @0x2F860`, `0x2031e` `jmp @0x2FD00`.

## Verify (no firmware needed)

```sh
./verify.sh
```

It assembles the five H8S caves and the DSP cave from the source here and confirms they are
**byte-for-byte** the bytes in `ft891_scope.patch.json`, then lists the tiny in-place
redirects. Requires:

- **MAIN:** `binutils-h8300-linux-gnu` (`h8300-linux-gnu-as` / `-ld` / `-objcopy`).
- **DSP:** TI C6000 `asm6x` (`$ASM6X`, default `/opt/ti-cgt-c6000/bin/asm6x`). If it's not
  installed the DSP check is skipped with a notice (the MAIN check still runs).

## Build a flashable image

The supported way is to **apply the patch** to your own official firmware — this is exactly
"stock + this source," with no Yaesu bytes shipped:

```sh
# MAIN (.bin or official .SFL):
ft891patch patch -in AH065_M_V0110.bin  -patch ../../patches/ft891_scope.patch.json -out scope_main.bin
# DSP (.dat):
ft891patch patch -in AH065_V0205.dat    -patch ../../patches/ft891_scope.patch.json -out scope_dsp.dat
```

Then flash `scope_main.bin` to MAIN and `scope_dsp.dat` to DSP (see `../../README.md`).
`splice_main.py` / `splice_dsp.py` do the same splice directly from the caves if you prefer to
drive the assembly yourself (they take explicit `--stock` / `--base` + `--caves`/`--blob` paths).

## Stacking

**This patch stacks.** All five MAIN caves sit in `[0x2F860, 0x300D6)` — above every other
published patch's cave (the highest, IF-SHIFT·WIDTH preserve, ends `0x2F596`) — so it combines
with QUICK DIAL / WAIT Defer / Band Up/Down / IF-SHIFT·WIDTH preserve / voltmeter (confirmed with
the apply-time collision check). `caveA`/`caveB` were originally at `0x2F200`/`0x2F300`, which
overlapped those patches; they were moved up to `0x2FD00`/`0x2FE00` (bytes unchanged) to free the
low region. The relocated MAIN image is a mechanical move of the hardware-verified logic, so a
flash-test is recommended before relying on it; the DSP target is unaffected. See
[`../../docs/CAVE_ALLOCATION.md`](../../docs/CAVE_ALLOCATION.md).
