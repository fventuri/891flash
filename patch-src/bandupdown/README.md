# FT-891 Band Up/Down (one-press `[BAND]` / `[FAST]`+`[BAND]`)

TS-480-style one-press band changing. Requested by Indy, **VK2XB**: the stock
"tap `[BAND]`, then spin the main dial within a timeout" band change is hard to use
by feel while driving.

| Gesture | Action |
|---------|--------|
| **tap `[BAND]`** | band **UP** one band (wraps, exactly as CAT `BU`) |
| **hold `[FAST]` + press `[BAND]`** | band **DOWN** one band (exactly as CAT `BD`) |
| **`[FAST]` alone** | unchanged — still toggles fast-step |
| **`[BAND]` + a soft key** | **no band step** (left for another chain handler, e.g. the EQ's `BAND`+`A/B` / `BAND`+`V/M` quick-recall) |
| any other key | unchanged |

> ✅ **Confirmed working on hardware** (2026-12-28, FT-891 MAIN `V0110` + this v3.0
> revision): a tap steps up, `[FAST]`+`[BAND]` steps down, `[FAST]` alone still
> toggles fast-step, and the EQ's `BAND`+ quick-recall chords fire without the band
> also changing.

> **Behaviour change from v2.0:** v3.0 is the **"silent-band"** rewrite. Holding
> `[BAND]` no longer opens the stock **MODE SELECT** popup — stock key processing is
> suppressed the entire time `[BAND]`/`[FAST]` is held. (MODE is still reachable the
> normal way, via the `[MODE]` keys.) The payoff is a wide, forgiving window for
> chord gestures: nothing on the panel flashes or toggles while you line up a chord.

## What it does (and doesn't) touch

- Runs as a handler in the shared [`keyhook_chain`](../keyhook_chain/) dispatcher
  (slot 0); it does **not** own `0xCE82` itself. Every key other than
  `[BAND]`/`[FAST]` falls straight through to the stock handler, unchanged.
- The band step reuses the **stock** band worker `0xAB9A` — the same routine CAT
  `BU`/`BD` call — behind the stock TX/hardware-ready gate `0x2EEB4`, so it **cannot
  change band while transmitting** and does the full band-stack recall + PLL retune +
  display refresh.
- Claims one state byte (`BANDF` @ `0xFF8F03`) and reads/clears the shared
  spent-FAST handshake bit (`0xFF8F02` bit 4) that the EQ sets on an overlay chord.

## How it works

The chain head runs debounce and edge scan once, then this handler reads BAND (bit 3),
FAST (bit 4) and the soft keys (`A/B` bit 2, `V/M` bit 1) from the debounced matrix
byte at `0xFF2411`. The matrix matters because the scanner doesn't supply a single
keycode for a chord.

- **Everything is decided on RELEASE.** While `[BAND]` or `[FAST]` is physically
  down the handler sets its suppress flag (`SUP_BU` @ `0xFF8F06`), so stock key
  processing is skipped and the hold is silent. State is latched in `BANDF`:
  FAST-co-held marks a pending band-**down**, a soft-key-co-held marks "no band step".
- On the `[BAND]` release edge: no soft-key chord → step (down if FAST was co-held,
  else up) via the stock band worker.
- On the `[FAST]` release edge: a lone FAST toggles fast-step (`0x7004`) — **unless**
  it was part of a BAND chord, or the shared spent bit (`0xFF8F02` bit 4) is set
  (an EQ overlay chord consumed this FAST hold), in which case it is cleared and no
  toggle happens.

## Build / verify

Cave source: `silent_band.s`. `./verify.sh` reassembles + relinks it and confirms it
reproduces the cave region byte-for-byte:

```
h8300-linux-gnu-as  -mach=h8300sx silent_band.s -o silent_band.o
h8300-linux-gnu-ld  -m h8300sxelf -T cave.x --defsym CAVE_BASE=0x2f380 silent_band.o -o silent_band.elf
h8300-linux-gnu-objcopy -O binary silent_band.elf silent_band.bin   # == the cave region hex
```

The patch (`../../patches/ft891_bandupdown.patch.json`, **requires `keyhook-chain`**):
- base: official `AH065_M_V0110.bin` (sha256 `ce63d7…`)
- **result sha256** `262843fe7e34bc80af64b6f7437544ea991714592ab0325a5d04bfdc0aa678e6`
  (stock + this patch alone; flash it together with `keyhook_chain`)
- changes only the 212-byte cave at `0x2F380` and the chain-table slot 0 at `0x2F7F0`.

## Flashing

MAIN image only. **Flash `keyhook_chain` as well** (it owns the `0xCE82` hook this
handler registers into). Apply with the `891flash` web app (tick both) or `ft891patch`
on the command line, starting from the matching stock image.

### Stacking with the other mods

Stackable with the Supply-Voltage, QUICK DIAL Fine Steps, WAIT-defer, IF-SHIFT,
per-mode soft keys and EQ mods: the cave (`0x2F380–0x2F454`) and chain slot 0 don't
overlap theirs. Tick several together in the web app, or
[repeat `-patch` in one CLI invocation](../../docs/CREATING_A_PATCH.md#stacking).

Requested by Indy VK2XB. Apply to your own official firmware image.
