# FT-891 Band Up/Down (one-press `[BAND]` / `[FAST]`+`[BAND]`)

TS-480-style one-press band changing. Requested by Indy, **VK2XB**: the stock
"tap `[BAND]`, then spin the main dial within a timeout" band change is hard to use
by feel while driving.

| Gesture | Action |
|---------|--------|
| **tap `[BAND]`** | band **UP** one band (wraps, exactly as CAT `BU`) |
| **hold `[BAND]` alone (~1 s)** | open stock MODE SELECT while held; release and turn the main dial to choose a mode |
| **hold `[FAST]` + press `[BAND]`** | band **DOWN** one band (exactly as CAT `BD`) |
| **`[FAST]` alone** | unchanged — still toggles fast-step |
| any other key | unchanged |

> ✅ **Confirmed working on hardware** (2026-12-14, FT-891 MAIN `V0110` + this
> revision): holding `[BAND]` opens MODE SELECT, a tap steps up, `[FAST]`+`[BAND]`
> steps down, `[FAST]` alone still toggles fast-step, and repeated taps step up each
> time with no stray fast-step. (In 1.0 even a two-second hold stepped up on release
> instead of opening MODE SELECT — fixed in 1.1.)

## What it does (and doesn't) touch

- Replaces only the *entry* of the key-processing routine. Every key other than
  `[BAND]`/`[FAST]` falls straight through to the stock handler, unchanged.
- The band step reuses the **stock** band worker `0xAB9A` — the same routine CAT
  `BU`/`BD` call — behind the stock TX/hardware-ready gate `0x2EEB4`, so it **cannot
  change band while transmitting** and does the full band-stack recall + PLL retune +
  display refresh.
- Claims one byte of RAM (`0xFF8F02`) for state.

## How it works

The hook at `0xCE82` runs debounce and edge scan once, then reads BAND (bit 3)
and FAST (bit 4) from the debounced matrix byte at `0xFF2411`. The matrix
matters because the scanner doesn't supply a single keycode for a chord.

- BAND alone goes through the stock dispatcher at `0xCE8A`. Its 200 five-ms ticks
  drive MODE SELECT. Once the timer expires, even a late FAST press cannot
  turn that hold into a band step.
- For a short, unsuppressed BAND release, skip stock BAND SELECT but leave
  release cleanup to the dispatcher. Step up via the stock band worker.
- If FAST overlaps BAND before expiry, remember the chord until BAND comes
  up, even if FAST comes up first. Step down once. Keeping FAST down allows
  more BAND taps without toggling fast-step. Only an unpaired FAST release
  calls the stock FAST handler (`0x7004`).

## Build / verify

Cave source: `band_updown.s`. `./verify.sh` reassembles + relinks it and confirms it
reproduces the cave region byte-for-byte:

```
h8300-linux-gnu-as  -mach=h8300sx band_updown.s -o band_updown.o
h8300-linux-gnu-ld  -m h8300sxelf -T cave.x --defsym CAVE_BASE=0x2f480 band_updown.o -o band_updown.elf
h8300-linux-gnu-objcopy -O binary band_updown.elf band_updown.bin   # == the cave region hex
```

The patch (`../../patches/ft891_bandupdown.patch.json`):
- base: official `AH065_M_V0110.bin` (sha256 `ce63d7…`)
- **result sha256** `f2faa90639a435171476a80b8ea7029c13d05b4c3abfdff276cd1a873ece827c`
- changes only 2 regions: the 8-byte hook at `0xCE82` and the 178-byte cave at
  `0x2F480`.

## Flashing

MAIN image only. Apply with the `891flash` web app (tick it in the patch list) or
`ft891patch` on the command line. Start from the matching stock image.

### Stacking with the other mods

This patch is **stackable** with the Supply-Voltage, QUICK DIAL Fine Steps, and
WAIT-defer mods: its in-place edit (`0xCE82`) and cave (`0x2F480–0x2F532`) don't
overlap any of theirs (all cave allocations are ≤ `0x2F340`). Tick several together
in the web app, or [repeat `-patch` in one CLI invocation](../../docs/CREATING_A_PATCH.md#stacking).

Requested by Indy VK2XB. Apply to your own official firmware image.
