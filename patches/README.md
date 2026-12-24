# FT-891 patch catalog

Start with the [Quick Start](https://github.com/fventuri/891flash/blob/main/docs/QUICKSTART.md)
(`README.md` in the extracted release). Use the catalog shipped with your
build. The **stock inputs** below are the files each patch targets **after**
decoding MAIN and PANEL. DSP uses the original `.dat` container. A patch that
lists two files needs both boards; applying it to one does not update the other.

## Choose by feature

| File | Stock inputs | Change and limitations |
| --- | --- | --- |
| `ft891_bandupdown.patch.json` | `AH065_M_V0110.bin` | Tap BAND for the next band, hold FAST and press BAND for the previous one; the direction is selected on release. v3.0 is the **"silent-band"** rewrite: it suppresses the stock key the whole time BAND/FAST is held (so holding BAND no longer opens stock MODE SELECT) and skips the band step if a soft key is co-held — giving a wide window for other mods' chord gestures (e.g. the EQ's BAND+A/B / BAND+V/M quick-recall). **Requires `keyhook_chain`** (registers in slot 0). |
| `ft891_eq.patch.json` | `AH065_M_V0110.bin` + `AH065_P_V0101.bin` + `AH065_V0205.dat` | A **receive-audio** equalizer in the DSP with **two** engines and full on-radio UIs: a **16-band graphic** EQ (100 Hz–3.6 kHz, ±31.75 dB; overlay `FAST`+`A/B`) and a **3-band parametric** EQ (RBJ peaking, with an in-kernel coefficient stability guard; overlay `FAST`+`V/M`: VOLUME = gain, DIAL = freq, MULTI = Q). Each engine has 10 FRAM presets, quick-recall chords (`BAND`+`A/B` graphic, `BAND`+`V/M` parametric), and CAT control via the `ZE` verb. TX untouched; bypass is the power-on default and is bit-exact stock. Needs all three boards and **DSP patch support (v1.1.0 or later)** on a radio with **Menu `18-02 [DSP VERSION]` at `V02-05` or older** — do **not** flash onto late-production radios with factory DSP newer than `V02-05` (such as `V02-08`). **Owns the DSP**, so it cannot be combined with `ft891_scope`. On MAIN it **requires `keyhook_chain`** (slots 1 & 2) **and `bandupdown`** (slot 0, for the `BAND`+ chords); it stacks cleanly with `voltmeter`, `quickdial` and other MAIN-only mods. See [protocol](../docs/ZE_EQ_PROTOCOL.md) and [source](../patch-src/eq/). |
| `ft891_ifshift_preserve.patch.json` | `AH065_M_V0110.bin` | Retain IF SHIFT and WIDTH across band recall, including CAT band changes. This is **not** a change to how filters are recalled on mode changes. |
| `ft891_keyhook_chain.patch.json` | `AH065_M_V0110.bin` | Shared dispatcher for the front-panel key hook (`process_keys` @ 0xCE82), so more than one patch can run key logic on the same scan. v1.1 carries **3 handler slots** (slot 0 `bandupdown`, slots 1 & 2 `ft891_eq`'s graphic and parametric overlays); unused slots are skipped, so it is harmless (transparent passthrough) on its own. Required by `ft891_eq` and `ft891_bandupdown`. See [source](../patch-src/keyhook_chain/). |
| `ft891_modekeys.patch.json` | `AH065_M_V0110.bin` | Store separate A/B/C assignments for SSB, CW, DATA/RTTY and FM/AM. The first run seeds the four sets from the current assignments. Uses persistent settings space. |
| `ft891_quickdial_fine.patch.json` | `AH065_M_V0110.bin` | Add 1, 5 and 10 kHz choices to QUICK DIAL (14-01) alongside 50, 100 and 500 kHz. Default stays 10 kHz, and a menu reset returns there cleanly ([issue #8](https://github.com/fventuri/891flash/issues/8) investigated and closed — not reproducible). |
| `ft891_scope.patch.json` | `AH065_M_V0110.bin` + `AH065_V0205.dat` | Read a 512-bin receive spectrum via CAT `ZS` (roughly ±24 kHz). Requires DSP patch support (v1.1.0 or later) on a radio with **Menu `18-02 [DSP VERSION]` at `V02-05` or older** — do **not** flash onto late-production radios with factory DSP newer than `V02-05` (such as `V02-08`). See [protocol](../docs/ZS_SCOPE_PROTOCOL.md) and [example client](../examples/README.md). |
| `ft891_voltmeter.patch.json` | `AH065_M_V0110.bin` + `AH065_P_V0101.bin` | Show the supply voltage on the operating screen (v1.1 yields to the top-right `PLAY`/`REC`/`TOT`/`APO` status box). Query decivolts with `RM8;`. |
| `ft891_waitdefer.patch.json` | `AH065_M_V0110.bin` | Intended to hide WAIT during FC-50 scanning. [The counter under investigation](https://github.com/fventuri/891flash/issues/6) may keep it hidden even after tuning stops. Don't rely on the overlay to decide when to transmit. |

## Stacking

In the web app tick all desired patches together. On the CLI start with
stock, repeat `-patch` in **one command** and choose a new output path. For
example, with the tools on PATH, from the directory containing `patches/`:

```sh
ft891patch patch -in main.bin -patch patches/ft891_bandupdown.patch.json \
  -patch patches/ft891_ifshift_preserve.patch.json -out main-bands.bin
```

The first patch must match the input for automatic target selection. Later
patches with no such target are skipped. Separate commands lose the shared
collision and dependency checks. Check the [rules](../docs/CREATING_A_PATCH.md#stacking)
and [allocation ledgers](../docs/CAVE_ALLOCATION.md): non-overlapping file
edits do not guarantee compatible runtime behavior. Older releases, including
v1.1.0, predate enforcement of `requires` and `conflicts`.

## Verify or contribute

See the [source folders](https://github.com/fventuri/891flash/tree/main/patch-src)
for per-patch build instructions and historical hardware reports. Rebuilding a
cave verifies the specified bytes, not unrelated edits, the stock input or
operation on a radio. When adding a JSON file, list it above with its target
`base_name` values in board order (MAIN, PANEL, DSP). Run `go test ./...`
from the source root to check the catalog.
