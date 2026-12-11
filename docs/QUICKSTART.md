# 891flash — Quick Start

Everything in this folder is original, open-source code. **No Yaesu firmware is
included.** You supply the official firmware you download from Yaesu; it never
leaves your machine.

> ⚠️ **Flashing firmware can permanently damage a radio.** Read the power-on
> instructions the app shows for each board, and proceed at your own risk.

## What you need

- The official **FT-891 firmware** from Yaesu, unzipped into a folder (it contains
  files such as `AH065_M_V0110.SFL` and `AH065_P_V0101.SFL`).
- The radio's **CAT (Enhanced) USB port** connected to your computer (a Silicon
  Labs **CP210x** adapter).
- For the browser flasher: **Chrome/Edge**, or **Firefox 151+** (WebSerial).

---

## Option A — the browser flasher (recommended)

1. Run **`891flash`**:
   - Windows: double-click `891flash.exe`.
   - macOS/Linux: `./891flash` in a terminal (on macOS you may need to allow it in
     *System Settings → Privacy & Security* the first time).
   Your default browser opens `http://localhost:8891/`.
2. **Firmware** — point the folder picker at your unzipped Yaesu firmware folder.
3. **Patches** — the patches bundled in this release are already listed. Tick any
   you want (independent ones can be combined). This step is optional.
4. **Port** — click *Select port…* and choose the CP210x.
5. **Flash** — pick a target (MAIN / PANEL / DSP), follow the exact power-on
   sequence the app shows, then flash. One board per pass; power-cycle and
   re-select the port between boards.

Flags: `891flash -port 9000` (change port), `-no-open` (don't launch a browser),
`-patches DIR` (use a different patches folder).

---

## Option B — headless / command line (e.g. Raspberry Pi)

No browser required. `ft891flash` writes a raw 384 KB `.bin`, so decode the Yaesu
`.SFL` first (and optionally apply a patch), then flash.

```sh
# 1. decode the official .SFL to a raw .bin
./ft891patch decode -in AH065_M_V0110.SFL -out AH065_M_V0110.bin

# 2. (optional) apply a patch — auto-selects MAIN/PANEL by SHA-256, verifies both hashes
./ft891patch patch -patch patches/ft891_voltmeter.patch.json \
    -in AH065_M_V0110.bin -out AH065_M_V0110_voltmeter.bin

# 3. flash the board (put it in programming mode first — see below)
./ft891flash --main /dev/ttyUSB0 AH065_M_V0110_voltmeter.bin
```

`ft891flash --list` shows serial ports; add `--dry-run` for a read-only handshake.
`ft891flash --dsp PORT firmware.dat` flashes the DSP (raw `.dat`, no decode).
Run each tool with `-h` for full options.

Both flashers check the reset vector for MAIN 01-10 or PANEL 01-01 before
opening the port. Unknown vectors are rejected. This checks the selected
image, not which board you actually put in programming mode. After writing,
the radio's User MAT byte sum must match the image. DSP uses a separate
boot-table length, checksum and entry-point check.

Browser dry runs also decode and apply selected patches in memory. A CLI
dry run checks the image if supplied; omit it for a handshake alone.

### Optional final-image checks

Supply a trusted digest as `main:<64 hex digits>`, `panel:<64 hex digits>` or
`dsp:<64 hex digits>`. Use the SHA-256 of the **final** decoded and patched
image (for DSP, the final unpadded file), not the ZIP, SFL or original base.
Obtain it independently from the build you intend to install. A digest
printed by this tool alone does not establish trust.

In the browser, enter it under **Flash** and use **Check image offline**
or a dry run. On the CLI, for example:

```sh
ft891flash --main --preflight --expect-sha256 "main:$DIGEST" final.bin
ft891flash --main --dry-run --expect-sha256 "main:$DIGEST" PORT final.bin
```

Offline checks never open a port. A dry run with no file checks only the
handshake, not the image or installed flash. Supply the same digest again
when writing. Each run checks the bytes it will send before contacting the
radio. The board tag and vector check the selected target, not the switches.

MAIN/PANEL normally verify only the radio's additive sum. For an experimental
byte comparison, enable readback in the browser or add `--readback` before
`PORT` on a real write. After the sum matches, the writer compares 384
one-KiB replies in the same session. Allow several extra minutes. A rejected,
missing or invalid reply fails verification **after programming**. There is
no automatic retry or fallback to checksum-only success. This has been tested
with simulated transports, not on hardware.

**Not a backup:** entering programming state erases flash first. There is no
standalone read mode. DSP does not use User MAT readback.

### Power-on / programming modes

| Board | How to enter programming mode |
|-------|-------------------------------|
| MAIN  | Rear **PGM** slide switch LEFT, then power on (display stays blank; do NOT press POWER). |
| PANEL | PGM switch RIGHT; hold **[PWR/LOCK]+[BAND]+[FAST]** at power-on (TX/BUSY LED orange). |
| DSP   | PGM switch RIGHT; hold **[PWR/LOCK]+[F]+[C]** at power-on (display reads "DSP WRITE MODE"). |

---

## Verifying your download

A `SHA256SUMS.txt` accompanies the release zips. Check your download with:

```sh
sha256sum -c SHA256SUMS.txt      # Linux
shasum -a 256 -c SHA256SUMS.txt  # macOS
```

## Patches

See `patches/README.md` for what each bundled patch does, and
`docs/CREATING_A_PATCH.md` to make your own. Patches contain only original code
and firmware fingerprints; the tools refuse to apply a patch to the wrong
firmware version.
