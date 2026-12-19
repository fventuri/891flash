# FT-891 Per-Mode Soft Keys (`[A]`/`[B]`/`[C]` follow the operating mode)

Give the three programmable soft keys a **different assignment set per operating
mode**, switching automatically as you change mode. Requested by Tim, **N9PUZ**: in a
perfect world SSB and CW would have different soft-key functions.

Four mode **classes**, each with its own `[A]`/`[B]`/`[C]` triple:

| Class | Modes |
|-------|-------|
| **SSB** | USB, LSB |
| **CW** | CW, CW-R |
| **DATA-RTTY** | RTTY-L/U, DATA-L/U |
| **FM-AM** | FM, AM |

You edit each class with the **stock UI** — hold `[A]`/`[B]`/`[C]`, rotate **MULTI**,
press to save — while you are in that mode. Whatever you set is remembered for that
class only. No new gesture to learn.

> ✅ **Confirmed working on hardware** (2026-11-29): set `[A] = VOX` in CW, switched to
> LSB (`[A]` reverted to the SSB set), switched back to CW (`[A] = VOX` again); the CW
> set persisted across a **power cycle**. The on-screen labels and the key action both
> follow the mode.

## What it does (and doesn't) touch

- The `[A]`/`[B]`/`[C]` live assignments are three RAM bytes (`0xFF8CEE/EF/F0`) that
  **both** the key dispatch and the on-screen labels read. The patch just swaps those
  three bytes when the mode class changes — so labels *and* behaviour follow, with no
  per-function code.
- The **stock reassign path is untouched.** Holding a key + MULTI writes the live bytes
  exactly as before; the patch saves them into the current class's slot as soon as
  they change, and loads the new class's slot when the class changes.
- Per-class sets live in otherwise-unused **FRAM** (`0x5602`, 4×3 bytes, behind a magic
  byte `'M'` at `0x5600`). **The first boot after flashing seeds all four classes from
  your current (global) assignments**, so nothing is lost — they diverge only as you
  edit per mode. Uses a few unused RAM bytes (`0xFF8F08–0xFF8F0D`, `0xFF8F10–0xFF8F12`). No Yaesu firmware
  bytes are copied.

## How it works

The operating mode is the low nibble of `0xFF2070` (confirmed from the CAT `MD`
handler; hardware-verified: USB=0, LSB=1, CW=2, CW-R=3, AM=4, FM=5, RTTY-L/U=6/7,
DATA-L/U=8/9). A tiny classifier maps it to one of the four classes.

The MAIN task loop (`0x15B6–0x15F6`) calls, **every pass**, `0xB51E` (display) →
`0xCE82` (process_keys) → `0x2935A` (task_mode_change) → `0x17BBA` (freq_tx). The patch
redirects the `jsr 0x2935A` at **`0x15EE`** to a cave routine (`0x2F600`) that:

1. re-issues the displaced `jsr 0x2935A` (stock behaviour intact);
2. reads the current mode class and compares it with the last class (a RAM byte);
3. **on a class change:** writes the live `0xFF8CEE/EF/F0` into the *old* class's FRAM
   slot, then loads the *new* class's slot into those three bytes;
4. **with the class unchanged:** compares the live bytes with a shadow copy
   (`0xFF8F10–0xFF8F12`) of what was last loaded or saved, and on a difference (an
   in-mode edit) writes them into the *current* class's slot at once.

Step 4 is new in v1.1. v1.0 saved an edit only at the next class change, so an edit
followed by a power-off in the same mode class was lost: at power-up the stale slot was
loaded over the stock-saved assignment.

Because it runs every loop pass, it catches a mode change from **any** source — front
panel, CAT `MD`, or a band/memory recall that brings in a different mode — within one
pass, before any key press, and the next display pass repaints the swapped labels.

Cold-boot detection (is this the first call since power-up?) uses a 2-byte RAM
signature `0xA55A` at `0xFF8F0A`, so a spurious first-call from uninitialised RAM is ~1
in 65536 and self-heals.

## Build / verify

Cave source: `modekeys.s`. `./verify.sh` reassembles + relinks it and confirms it
reproduces the cave region byte-for-byte:

```
h8300-linux-gnu-as  -mach=h8300s modekeys.s -o modekeys.o
h8300-linux-gnu-ld  -m h8300sxelf -T cave.x --defsym CAVE_BASE=0x2f600 modekeys.o -o modekeys.elf
h8300-linux-gnu-objcopy -O binary modekeys.elf modekeys.bin   # == the cave region hex
```

(`cave.x` here defaults `CAVE_BASE` to `0x2F600`: modekeys has two cave-internal
absolute jumps, so it must be linked at its real placement address, not relocated.)

The patch (`../../patches/ft891_modekeys.patch.json`):
- base: official `AH065_M_V0110.bin` (sha256 `ce63d7…`)
- **result sha256** `3e48aecf0d6f3013a21d17b09fdc77d9ac0a5a077f2292e9d0f9e0186fc8b07e`
- changes only 2 regions: the 4-byte hook at `0x15EE`, and the 436-byte cave at `0x2F600`.

## Flashing

MAIN image only. Apply with the `891flash` web app (tick it in the patch list) or
`ft891patch` on the command line. Start from the matching stock image.

### Stacking with the other mods

**Stackable** with the Supply-Voltage, QUICK DIAL Fine Steps, WAIT-defer, Band Up/Down
and IF-SHIFT/WIDTH-preserve mods: its in-place edit (`0x15EE`), cave (`0x2F600–0x2F7B4`),
FRAM (`0x5600–0x560D`) and RAM (`0xFF8F08–0xFF8F0D`, `0xFF8F10–0xFF8F12`) don't overlap any of theirs. Tick
them together in the web app, or [repeat `-patch` in one CLI invocation](../../docs/CREATING_A_PATCH.md#stacking).

Requested by Tim N9PUZ. Apply to your own official firmware image.
