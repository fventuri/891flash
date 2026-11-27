# FT-891 IF-SHIFT / WIDTH preserve across a band change

Keep your **IF SHIFT** and **IF WIDTH** settings from resetting to defaults every
time you change band. Requested by Peter, **HB9PJT**.

On the stock FT-891 the band-stack recall re-initialises the DSP filter block to the
mode's factory defaults on **every** band change, so any IF-SHIFT / WIDTH you dialled
in is wiped the moment you step to another band (and it is *not* restored when you
step back — the filter values are not stacked per band). This patch carries them
across.

> ✅ **Confirmed working on hardware** (2026-11-27): set WIDTH 2800 / SHIFT +300 Hz in
> USB, `BU`/`BD` to another band and back — both **survive** (front-panel FUNCTION-1
> and the receive passband follow, not just the CAT read). Changing **mode** still
> shows that mode's own width/shift, exactly as stock.

## What it does (and doesn't) touch

- Acts **only on band changes.** Band changes (CAT `BU`/`BD`, the front-panel
  `[BAND]` step, and the [Band Up/Down](../bandupdown/) patch) all funnel through the
  stock band worker `0xAB9A`; nothing else does. So a **mode** change still resets the
  filter to that mode's defaults, unchanged.
- Preserves the per-mode DSP filter records (`0xFF207B–0xFF20A2`: IF-shift value +
  enable, WIDTH codes, and the contour/notch bytes that live alongside them). IF
  SHIFT and IF WIDTH are the user-facing ones.
- Uses a 2-byte token (`0xFF8F1E`) and a 40-byte snapshot buffer (`0xFF8F20–0xFF8F47`)
  in otherwise-unused RAM. No Yaesu firmware bytes are copied.

## How it works

A band change runs the band-stack recall, which calls the DSP-filter **reset** routine
`0x324a` (→ `0x3290`). That reset clears the IF-shift enable and rewrites every
per-mode WIDTH/SHIFT record back to factory defaults — the root cause of the lost
settings. The reset also runs on mode changes, so it can't simply be removed.

The patch brackets the reset, armed only on the band path:

1. **Entry hook on `0xAB9A`** — replaces the first `push r0; jsr 0x3a52` (6 bytes)
   with a `jmp` to a cave routine that snapshots `0xFF207B–0xFF20A2` into scratch RAM,
   arms a magic token (`0xFF8F1E = 0xA55A`), then re-runs the displaced instructions
   and resumes the stock worker. The token value makes a spurious restore from
   uninitialised RAM at cold boot astronomically unlikely (1 in 65536) and self-clears.
2. **Wrap of both `jsr 0x324a` sites** (`0x3202`, `0x323c`) — run the stock reset, then
   if the token is armed, copy the snapshot back (restoring WIDTH/SHIFT) and disarm.
   The stock apply code that runs immediately after the reset then pushes the restored
   values to the DSP, so the display and passband follow.

Because the arm/restore is bracketed entirely inside `0xAB9A`, only band changes are
affected; mode changes (which reach `0x324a` without passing through `0xAB9A`) see the
token idle and reset normally.

## Build / verify

Cave source: `ifshift_preserve.s`. `./verify.sh` reassembles + relinks it and confirms
it reproduces the cave region byte-for-byte:

```
h8300-linux-gnu-as  -mach=h8300sx ifshift_preserve.s -o ifshift_preserve.o
h8300-linux-gnu-ld  -m h8300sxelf -T cave.x --defsym CAVE_BASE=0x2f540 ifshift_preserve.o -o ifshift_preserve.elf
h8300-linux-gnu-objcopy -O binary ifshift_preserve.elf ifshift_preserve.bin   # == the cave region hex
```

The patch (`../../patches/ft891_ifshift_preserve.patch.json`):
- base: official `AH065_M_V0110.bin` (sha256 `ce63d7…`)
- **result sha256** `e6934d70180f6fcf9c3a20321a179e49be30cfc7cc57627cdd19f439b7670a2d`
- changes only 4 regions: the 6-byte hook at `0xAB9A`, two 4-byte `jsr` redirects at
  `0x3202` / `0x323c`, and the 160-byte cave at `0x2F540`.

## Flashing

MAIN image only. Apply with the `891flash` web app (tick it in the patch list) or
`ft891patch` on the command line. The tools verify the base SHA-256 first and refuse
the wrong firmware version.

### Stacking with the other mods

This patch is **stackable** with the Supply-Voltage, QUICK DIAL Fine Steps, WAIT-defer
and **Band Up/Down** mods: its in-place edits (`0xAB9A`, `0x3202`, `0x323c`) and cave
(`0x2F540–0x2F5E0`) don't overlap any of theirs. It pairs naturally with
[Band Up/Down](../bandupdown/) — tap-`[BAND]` goes through `0xAB9A`, so this patch
preserves IF SHIFT / WIDTH across those one-press band steps too. Tick both together in
the web app, or chain `ft891patch patch` per patch.

Requested by Peter HB9PJT. Contains only the mod author's code — no Yaesu firmware
bytes are copied. Apply to your own official firmware image.
