# FT-891 DSP-FFT Scope — source

Source for **`../../patches/ft891_scope.patch.json`** (MAIN + DSP targets): a live
±24 kHz DSP-FFT panadapter you read over CAT with the new **`ZS`** verb. For the wire
protocol see [`../../docs/ZS_SCOPE_PROTOCOL.md`](../../docs/ZS_SCOPE_PROTOCOL.md); for a
working client see [`../../examples/ft891_scope.py`](../../examples/ft891_scope.py).

Rebuild the caves without a firmware image. To apply the patch you need
your own official MAIN and DSP files.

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
| `caveB_scope.s` | MAIN @0x2FE00 | `ZS` dispatch: `ZS1` peek, `ZS2` RAM read, `ZS3` arm, `ZS4` set transfer window, `ZS7` read |
| `dsp_cave_fft.asm` | DSP @0x1183F000 | the FFT spectrum engine + de-comb (TMS320C674x / C6x) |
| `ram.inc` | — | MAIN scratch, capture and spectrum buffers above stock CAT RAM (see [ledger](../../docs/ram_main.tsv)) |
| `mk.sh` | — | assemble one H8S cave `.s` at a load VMA → flat `.bin` |
| `build_cave_fft.py` | — | pack the DSP cave blob (`rec8`) from the `asm6x` listing |
| `splice_main.py` | — | *(reference)* splice the 5 caves + 3 hooks into a stock MAIN `.bin` |
| `splice_dsp.py` | — | *(reference)* splice the DSP cave `rec8` into a stock `.dat`, fix len+checksum |
| `verify.sh` | — | compare the rebuilt caves with the JSON (DSP check needs TI tools) |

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

## Prepare files offline

> ✅ The scope's MAIN RAM was relocated clear of stock CAT RAM
> ([issue #7](https://github.com/fventuri/891flash/issues/7), fixed): all buffers now live
> at `0xFF9100–0xFF9548` (see [`ram.inc`](ram.inc) / [ledger](../../docs/ram_main.tsv)), so
> `AI1;`, long CAT commands and `E8;` clone dumps no longer corrupt the scope.
> **HW-confirmed 2026-12-14**: `SCOPEARM` survives `AI1;`+parameter changes and the scope
> keeps producing frames.

With `ft891patch` on PATH, set `FW` to a private folder containing your
**decoded** MAIN and official DSP inputs, and `OUT` to another private
folder. Run from this source directory. These commands produce files, not
writes to either board:

```sh
ft891patch patch -in "$FW/AH065_M_V0110.bin" -patch ../../patches/ft891_scope.patch.json -out "$OUT/scope_main.bin"
ft891patch patch -in "$FW/AH065_V0205.dat" -patch ../../patches/ft891_scope.patch.json -out "$OUT/scope_dsp.dat"
```

## Stacking

The five MAIN caves span `[0x2F860, 0x300D6)`. Moving `caveA` and `caveB`
to `0x2FD00` and `0x2FE00` cleared earlier flash overlaps. This does not
address shared RAM or prove runtime compatibility. Treat DSP as a separate
single-patch target; see the [allocation guide](../../docs/CAVE_ALLOCATION.md).
