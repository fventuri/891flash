# Patches

Each patch is a JSON file that contains **only the mod author's own bytes** — new
code and the few bytes that redirect the stock firmware to it — plus the SHA-256
fingerprints of the official firmware it targets. **No Yaesu firmware is included.**
You apply a patch to your own official image; the tools verify the base hash first
and refuse to touch the wrong firmware version.

Apply a patch with the **`891flash`** web app (bundled patches load automatically —
just tick them) or with **`ft891patch`** on the command line. See the top-level
`README.md` and `docs/QUICKSTART.md`.

## Available patches

| File | Name | Boards | Firmware | What it does |
|------|------|--------|----------|--------------|
| `ft891_voltmeter.patch.json` | FT-891 Live Supply-Voltage Mod | MAIN + PANEL | MAIN `V0110`, PANEL `V0101` | Overlays the live DC supply voltage (`NN.NV`) in the top-right corner of the operating screen, and adds a `RM8;` CAT command that returns the supply voltage in decivolts. Source in `patch-src/voltmeter/`. |
| `ft891_quickdial_fine.patch.json` | FT-891 Quick Dial Fine Steps | MAIN | MAIN `V0110` | Expands Menu 14-01 QUICK DIAL (the MULTI-knob VFO step in SSB/CW/RTTY/DATA) from 50/100/500 kHz to **1 / 5 / 10 / 50 / 100 / 500 kHz**, with full CAT `EX1401` read/write parity. Default becomes 10 kHz. Source in `patch-src/quickdial/`. |
| `ft891_waitdefer.patch.json` | FT-891 WAIT Defer (FC-50 scanning) | MAIN | MAIN `V0110` | Keeps the **`WAIT`** status message from covering the frequency digits **while you turn the main dial** (an FC-50 ATU paints `WAIT` over the VFO the whole time you scan a band). `WAIT` is hidden while the dial moves and reappears once it settles, so the "tuner catching up, don't key up yet" cue still shows before TX. Display-only; Hi-SWR and the ATU/TX-inhibit logic are untouched. **Confirmed working on an FC-50** (M5TEA, 2026-11-19); inert with no tuner. Hold-off timing is at its default and can be tuned. Source in `patch-src/waitdefer/`. |
| `ft891_bandupdown.patch.json` | FT-891 Band Up/Down | MAIN | MAIN `V0110` | TS-480-style one-press band changing: **tap `[BAND]`** steps the band **up** (wraps, as CAT `BU`); **hold `[FAST]` + press `[BAND]`** steps **down** (as `BD`). `[FAST]` alone still toggles fast-step, and every other key is unchanged. Reuses the stock band worker behind the TX-ready gate, so it won't switch band mid-transmit; the up/down choice is made on `[BAND]` release, so it's robust to press order. **Confirmed working on hardware** (VK2XB request, 2026-11-24). Source in `patch-src/bandupdown/`. |
| `ft891_ifshift_preserve.patch.json` | FT-891 IF-SHIFT/WIDTH preserve across band change | MAIN | MAIN `V0110` | Keeps **IF SHIFT** and **IF WIDTH** (and their `SFT`/`WDH` highlight) from resetting to defaults on a band change — the stock firmware re-initialises the DSP filter on every band-stack recall. Works for the front-panel `[BAND]` step **and** CAT `BU`/`BD`/`BS`, by wrapping the filter-reset routine `0x324a` itself (its only two call sites). Each band keeps its own width/shift; **mode** changes still show that mode's own values, unchanged. Pairs naturally with Band Up/Down. **Confirmed working on hardware** (HB9PJT request, 2026-12-06). Source in `patch-src/ifshift/`. |
| `ft891_modekeys.patch.json` | FT-891 Per-Mode Soft Keys | MAIN | MAIN `V0110` | Makes the three programmable soft keys **`[A]`/`[B]`/`[C]`** carry a **different assignment set per operating mode**, switching automatically with the mode. Four classes — **SSB** (USB/LSB), **CW** (CW/CW-R), **DATA-RTTY**, **FM-AM** — each keep their own trio, edited in-mode with the stock hold-key + MULTI UI. First boot seeds all four from your current assignments, so nothing is lost; they diverge as you set them per mode. **Confirmed working on hardware** (N9PUZ request, 2026-11-29). Source in `patch-src/modekeys/`. |

## Stacking

Independent patches can be applied together. In the `891flash` web app, tick more
than one; on the command line, run `ft891patch patch` once per patch, feeding each
output into the next. Two patches are compatible when they don't modify the same
bytes — see `docs/CAVE_ALLOCATION.md` for how shared "code-cave" space is tracked
so additive patches don't collide.

## Verifying a patch is only original code

A patch's cave regions can be rebuilt from source and compared byte-for-byte
against the JSON, so you can confirm it carries exactly the published source and no
Yaesu firmware. See each patch's folder under `patch-src/`.
