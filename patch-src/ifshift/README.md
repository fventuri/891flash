# FT-891 IF-SHIFT / WIDTH preserve across a band change

Keep your **IF SHIFT** and **IF WIDTH** settings from resetting to defaults every
time you change band. Requested by Peter, **HB9PJT**.

On the stock FT-891 the band-stack recall re-initialises the DSP filter block to the
mode's factory defaults on **every** band change, so any IF-SHIFT / WIDTH you dialled
in is wiped the moment you step to another band. This patch carries them across — and
each band keeps its **own** width/shift, restored when you step back to it.

> ✅ **Confirmed working on hardware** (2026-12-06): set WIDTH 3.0 kHz / SHIFT +500 Hz
> in USB, then change band via the front-panel `[BAND]` step and via CAT `BU`/`BD` —
> width and shift both **survive**, and the `SFT` / `WDH` highlight boxes in FUNCTION-1
> stay lit. Changing **mode** still shows that mode's own width/shift, exactly as stock,
> and the values survive a power cycle unchanged.

## What it does (and doesn't) touch

- Acts at the DSP-filter **reset** routine itself, so it covers **every** band-change
  path — front-panel `[BAND]`, CAT `BU`/`BD`/`BS`, and the
  [Band Up/Down](../bandupdown/) patch — with a single hook pair.
- Preserves the active DSP filter record `0xFF207B–0xFF2085`: the WIDTH code
  (`0xFF2081`), the IF-SHIFT word (`0xFF2082/83`), and the `SFT`/`WDH` "engaged" flag
  byte (`0xFF207B`).
- A **mode** change does not run the reset body, so it is unaffected and still shows
  that mode's own settings. Cold boot restores from NVM independently of the reset, so
  it is unaffected too.
- Uses an 11-byte snapshot buffer (`0xFF8F20–0xFF8F2A`) in otherwise-unused RAM. No
  Yaesu firmware bytes are copied.

## How it works

A band/VFO recall calls the DSP-filter **reset** routine `0x324a` (→ `0x3290`), which
rewrites the working filter block back to factory mode-defaults — the root cause of the
lost settings. A whole-firmware search shows `0x324a` has **exactly two callers**,
`0x3202` and `0x323c`, both inside the shared VFO-apply routine `0x3156`.

The patch redirects both of those `jsr 0x324a` calls to a small cave routine,
`_ifs_keep`:

1. **snapshot** the active filter record `0xFF207B–0xFF2085` (11 bytes: flags + WIDTH +
   SHIFT) into scratch RAM;
2. run the **stock reset** `0x324a` unchanged;
3. **copy the snapshot back**, restoring WIDTH / SHIFT and their highlight flags.

The stock apply code that runs immediately after the reset then pushes the restored
record to the DSP, so the display, the FUNCTION-1 highlight and the receive passband
all follow. Because the recall loads the *incoming* band's own record before `0x324a`,
each band keeps its own width/shift.

> Earlier revisions of this patch (pre-3.0) tried to "arm" the restore from a band-detect
> hook and failed on hardware: the band apply is entered from many call sites that
> bypassed the hook, so the restore never fired. Acting at `0x324a` itself — the single
> choke point, with both callers covered — is what makes v3.1 robust.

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
- **result sha256** `a2a8eef589f82fef146c597b5b6ffa21664de75f30d755acbba9a43a19f96e62`
- changes only 3 regions: two 4-byte `jsr` redirects at `0x3202` / `0x323c`, and the
  86-byte cave at `0x2F540`.

## Flashing

MAIN image only. Apply with the `891flash` web app (tick it in the patch list) or
`ft891patch` on the command line. The tools verify the base SHA-256 first and refuse
the wrong firmware version.

### Stacking with the other mods

This patch is **stackable** with the Supply-Voltage, QUICK DIAL Fine Steps, WAIT-defer,
Band Up/Down and Per-Mode Soft Keys mods: its in-place edits (`0x3202`, `0x323c`) and
cave (`0x2F540–0x2F596`) don't overlap any of theirs. Tick several together in the web
app, or chain `ft891patch patch` per patch.

Requested by Peter HB9PJT. Contains only the mod author's code — no Yaesu firmware
bytes are copied. Apply to your own official firmware image.
