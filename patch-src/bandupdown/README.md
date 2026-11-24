# FT-891 Band Up/Down (one-press `[BAND]` / `[FAST]`+`[BAND]`)

TS-480-style one-press band changing. Requested by Indy, **VK2XB**: the stock
"tap `[BAND]`, then spin the main dial within a timeout" band change is hard to use
by feel while driving.

| Gesture | Action |
|---------|--------|
| **tap `[BAND]`** | band **UP** one band (wraps, exactly as CAT `BU`) |
| **hold `[FAST]` + press `[BAND]`** | band **DOWN** one band (exactly as CAT `BD`) |
| **`[FAST]` alone** | unchanged — still toggles fast-step |
| any other key | unchanged |

> ✅ **Confirmed working on hardware** (2026-11-24): tap `[BAND]` steps up, `[FAST]`+
> `[BAND]` steps down, `[FAST]` alone still toggles fast-step, and the band does not
> change while transmitting.

## What it does (and doesn't) touch

- Replaces only the *entry* of the key-processing routine. Every key other than
  `[BAND]`/`[FAST]` falls straight through to the stock handler, unchanged.
- The band step reuses the **stock** band worker `0xAB9A` — the same routine CAT
  `BU`/`BD` call — behind the stock TX/hardware-ready gate `0x2EEB4`, so it **cannot
  change band while transmitting** and does the full band-stack recall + PLL retune +
  display refresh.
- Uses one byte of unused RAM (`0xFF8F02`) for state. No Yaesu firmware bytes are
  copied.

## How it works

The front panel sends key state to the MAIN MCU; after debounce the stable key
matrix lives at `0xFF2410–2413`. On the FT-891 (mapped and verified live):

```
BAND = 0xFF2477 bit 3      FAST = 0xFF2477 bit 4      chord = 0xFF2477 == 0x18
```

A simultaneous two-key press is **multi-key**, which the stock scanner reports as a
flag with *no* keycode — so the chord has to be read from the matrix bytes directly,
not from the single-key dispatch table.

`process_keys` @ `0xCE82` normally runs `jsr 0xD014` (debounce) → `jsr 0xD0BC`
(edge/keycode) → a state machine → dispatch. The mod replaces those two `jsr`
(8 bytes) with a `jmp` to a cave routine (`0x2F480`) that:

1. runs the same two stock scans itself;
2. runs a small **release-triggered** state machine over `0xFF2477` bit 3 / bit 4:
   - while `[BAND]` or `[FAST]` is held → **suppress** the stock key handling (so
     neither the stock band-select-via-dial nor a stray fast-step toggle fires), while
     remembering whether `[FAST]` was down during the press;
   - on `[BAND]` **release** → step **DOWN** if `[FAST]` was held during the press,
     else **UP**;
   - `[FAST]` used by itself → replay the stock `[FAST]` handler (`0x7004`) on its
     release, so fast-step still toggles normally;
3. for any other key → `jmp 0xCE8A`, back into the stock state machine.

Deciding on **release** rather than press makes it robust to the order the two keys
land in: "hold FAST then press BAND", "BAND then FAST", or a simultaneous squeeze all
produce DOWN, with no spurious UP and no accidental fast-step toggle.

The band step copies the stock CAT `BU`/`BD` handlers exactly:

```
jsr 0x2EEB4            ; TX / hardware-ready gate (bne -> skip: never band-switch mid-TX)
mov.b #1, r0l
bclr #2, @0xFF2016     ; direction = UP   (bset = DOWN)
jsr 0xAB9A             ; stock band-stack step + PLL retune + display
```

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
- **result sha256** `a5c60fd8e2f1eef9c6133c3ac54aa46317ae85c6d4899c2ce5b7e4aa54070a5f`
- changes only 2 regions: the 8-byte hook at `0xCE82` and the 178-byte cave at
  `0x2F480`.

## Flashing

MAIN image only. Apply with the `891flash` web app (tick it in the patch list) or
`ft891patch` on the command line. The tools verify the base SHA-256 first and refuse
the wrong firmware version.

### Stacking with the other mods

This patch is **stackable** with the Supply-Voltage, QUICK DIAL Fine Steps, and
WAIT-defer mods: its in-place edit (`0xCE82`) and cave (`0x2F480–0x2F532`) don't
overlap any of theirs (all cave allocations are ≤ `0x2F340`). Tick several together
in the web app, or chain `ft891patch patch` per patch.

Requested by Indy VK2XB. Contains only the mod author's code — no Yaesu firmware bytes
are copied. Apply to your own official firmware image.
