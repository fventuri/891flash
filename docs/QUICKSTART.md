# 891flash — Quick Start

**Leave the radio disconnected while you prepare files.** The browser app
and `ft891patch` can both work on local files. Only connect when you're
ready to test communication. A successful handshake doesn't verify the
file. Writing the wrong board or interrupting a write can leave the radio
inoperable.

## Prepare the files

1. Download the ZIP for your OS and processor and `SHA256SUMS.txt` from the
   [same release](https://github.com/fventuri/891flash/releases). Hash the one
   archive you downloaded. Compare the full digest with its row **before**
   extracting it. Stop on a mismatch.

   ```sh
   sha256sum 891flash-*.zip          # Linux
   shasum -a 256 891flash-*.zip     # macOS
   ```

   On Windows use `Get-FileHash .\891flash-*.zip -Algorithm SHA256` in PowerShell.
   This checks the tool download, not your radio or firmware.
2. Extract the tools, keeping `patches/` beside the executables. Get Yaesu's
   **FT-891 update and matching upgrade manual** separately. Unzip that update
   to a clean private folder. Don't mix versions or leave old patched files
   there. Store outputs elsewhere.
3. Pick the board(s) deliberately. No patch is required for stock firmware.
   For a mod, check [the catalog](https://github.com/fventuri/891flash/blob/main/patches/README.md)
   or the included `patches/README.md` for **all** required boards. For example,
   the voltmeter needs both MAIN and PANEL. Each is a separate operation.

| Board | Example official file | What the CLI writer takes |
| --- | --- | --- |
| MAIN | `AH065_M_V0110.SFL` | decoded MAIN `.bin` (393,216 bytes) |
| PANEL (LCD) | `AH065_P_V0101.SFL` | decoded PANEL `.bin` (393,216 bytes) |
| DSP | `AH065_V0205.dat` | the boot table `.dat`, not a decoded memory dump |

**MAIN and PANEL have the same size.** Identify each file by its source
and hash. Keep the originals and record the versions. Back up settings
separately because reinstalling firmware won’t restore them. Check [open issues](https://github.com/fventuri/891flash/issues)
for your version, including target checks, erase timeouts and readback.

### Check installed versions before flashing DSP

Late-production FT-891 radios can ship with factory DSP firmware newer than
Yaesu's latest public December 2022 download (`AH065_V0205.dat`, `V02-05`) —
for example, factory **DSP `V02-08`** alongside `MAIN V01-10` and `LCD V01-01`.
**Never flash `DSP V02-05` onto a radio with factory DSP newer than `V02-05`:**
the radio will boot to the operating screen with front-panel buttons, VFO dial,
S-meter, and RX/TX locked (and re-flashing Yaesu's December 2022 package
reproduces the same lockup because it also writes `V02-05`; recovery requires
obtaining the matching newer DSP file from Yaesu Technical Support).

Standard MAIN and PANEL mods never touch DSP. Check Menu `18-01` (MAIN),
`18-02` (DSP), and `18-03` (LCD) on the radio — or run the normal-mode CAT
version check in the browser UI or `ft891flash --check-versions PORT` — before
entering programming mode.

## Option A — browser

1. Run `891flash.exe` on Windows or `./891flash` on macOS/Linux. The launcher
   serves the app at `http://localhost:8891/`. Keep it running. For serial
   access use a desktop browser with Web Serial, such as Chrome or Edge.
2. **Firmware folder** → **Choose folder…** Select the clean Yaesu folder and
   check each filename shown. A `.bin` takes precedence over a matching
   `.SFL`. The app can decode SFL on demand or download a BIN for later.
3. **Patches** is optional. Bundled patches load automatically. **Add a
   folder…** adds other JSON files; previously loaded filenames win. Tick
   the desired set together and review the targets. If a patch doesn't
   target a board it won't modify that board. Check the patch count for
   your selected target; zero means stock only if you started with stock.
4. Stop here to explore offline. To test communication, follow the
   [connection checklist](#connecting-a-radio). Choose **Select port…**, and
   while the radio is still powered on in normal mode, optionally click
   **Check installed versions (normal CAT)** to read `MAIN`, `PANEL`, and `DSP`
   versions before entering programming mode. Any board reporting a version
   newer than Yaesu's December 2022 package (such as factory `DSP V02-08`) is
   hard-blocked from live writes. Live DSP writes also require either that CAT
   check or explicitly confirming Menu `18-02 [DSP VERSION]` is `V02-05` or
   older. Then enter programming mode, select the matching **Flash** target,
   and leave **Dry run** checked before clicking **Connect & Flash**.

Launcher options: `-port 9000` changes the port, `-no-open` suppresses automatic
browser launch, and `-patches DIR` specifies the local patch directory.

## Option B — command line

From the extracted tool directory, set `FW` to your private input directory
and `OUT` to a **different**, empty private directory. This example prepares
one MAIN-only mod. For stock, stop after decode. For DSP, skip decode entirely.

```sh
./ft891patch decode -in "$FW/AH065_M_V0110.SFL" -out "$OUT/main.bin"
./ft891patch patch -in "$OUT/main.bin" -patch patches/ft891_bandupdown.patch.json \
  -out "$OUT/main-bandupdown.bin"
./ft891flash --main --readback PORT "$OUT/main-bandupdown.bin"
```

For a stack, repeat `-patch` in **one invocation per board**, with a patch
for that board first. Don't chain output files. Patching an SFL directly
produces another SFL even if you name it `.bin`. Decode before using the CLI
writer. Review the input, applied/skipped patches and output hash each time.

Both flashers check the reset vector for MAIN 01-10 or PANEL 01-01 before
opening the port. Unknown vectors are rejected. This checks the selected
image, not which board you actually put in programming mode. DSP uses a
separate boot-table length, checksum and entry-point check.

For patching, use a full 393,216-byte MAIN/PANEL BIN or an SFL. Both
patchers require region offsets in `0x`-prefixed hex, as generated by
`ft891patch make`. An unprefixed offset could select different bytes in
the CLI and browser.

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

### MAIN and PANEL checks

**Experimental — only the MAIN inquiries have been checked on hardware with this tool.** See
[study #190](https://github.com/rwjblue/ft-891-firmware-study/issues/190).
On both dry runs and writes, the MCU handshake requires product
`4C03R5F61653R`, a 128-byte programming unit, one User MAT area from 0
through 0x05FFFF, and the documented 14 erase blocks. Dry runs stop before
selection. These checks identify compatible silicon, **not** a particular
radio, the MAIN vs PANEL board, or checksum coverage. Check the actual
radio and Enhanced interface and disconnect unrelated radios first.

Both MCU writers require `--readback` (automatic in the browser) and the
December 2022 YFSW023 PC total: sum the 393,216 unsigned image bytes,
then add 0x01FE0000. The updater takes this path for MAIN and PANEL.
No extra bytes are sent or read. This is not a measured PANEL reply:
its sum and readback through MAIN's relay still need bench qualification.
At 19,200 baud the PANEL readback alone takes at least 3½ minutes.
Missing ACKs and invalid completion packets stop verification. A valid but
unexpected total still allows all 384 one-KiB comparisons in the
same session. A different total, a failed read or any differing byte is a
stop, not a retry or permission to advance boards. DSP uses neither check.

For a separate local report use `--report NEWFILE.json` before PORT or
**Download last MCU diagnostics** after an attempt. The JSON retains
validated geometry, candidate digest, timing, ACKs, totals, comparison
progress and stop phase as available. It excludes paths, port identity,
firmware, raw replies and exception text. Review before sharing. If an erase
was attempted, a missing ACK cannot establish that nothing was erased.

For an inquiry-only tool, build `go build ./cmd/ft891inspect` and use
`./ft891inspect PORT` in a fresh boot session. It takes no firmware and
has no selection, flash-content read, erase or programming path.

**Not a backup:** programming erases flash before readback.

## Connecting a radio

Follow the applicable Yaesu instructions for stable power, cabling, switch
changes and resets. Close other CAT software. Identify the **Enhanced**
CP210x USB serial port. It may not be the first port listed. Turn the supply
off and disconnect DC before moving PGM in either direction. Check that the
entry indication, the selected file and the target in the app all match the
board you intend to update.

| Board | Programming entry |
| --- | --- |
| MAIN | Rear PGM switch LEFT; apply DC without pressing POWER. Display stays blank. |
| PANEL | PGM RIGHT; hold [PWR/LOCK]+[BAND]+[FAST] at power-on. TX/BUSY LED orange. |
| DSP | PGM RIGHT; hold [PWR/LOCK]+[F]+[C] at power-on. Look for DSP WRITE MODE. |

### If MAIN or PANEL erase does not acknowledge

Both writers wait up to 15 seconds for erase to finish. A timeout or lost
connection does **not** mean erasure stopped. Keep power on and do not
retry while erase may be active. Neither writer retries or sends firmware
without the ACK. Once the radio is idle, follow Yaesu's update recovery
procedure for the affected board.

---

For a CLI handshake only, replace the example port and use the flag for the
board in programming mode. Listing ports and probing the radio are separate
commands. The CLI does **not** default to a dry run.

```sh
./ft891flash --list
./ft891flash --check-versions /dev/ttyUSB0        # normal mode (read-only CAT)
./ft891flash --main --dry-run /dev/ttyUSB0        # programming mode handshake
```

**Before a real write**, confirm the dry run succeeded, recheck the board,
file and port, and repeat the correct entry procedure.
Unchecking **Dry run** and clicking **Connect & Flash** authorizes a real
write. The CLI equivalent for the example is
`./ft891flash --main /dev/ttyUSB0 "$OUT/main-bandupdown.bin"`.
For PANEL use `--panel PORT panel.bin`. For a live DSP write, pass
`--installed-version` with the value read from Menu `18-02` or
`--check-versions` — for example
`./ft891flash --dsp --installed-version 02-05 PORT firmware.dat`. Passing
`--installed-version` on `--main` or `--panel` also blocks board downgrades.
Only if Yaesu Technical Support supplied a newer recovery `.dat` for a factory
`V02-08` (or other `> V02-05`) radio, also pass `--image-version VV-RR`. Never
interrupt power or USB during a write.

On a timeout or unexpected response after a write starts, assume the board
state is unknown. Don't retry blindly or proceed to the next board. Preserve
the log privately and consult the applicable recovery/service guidance.
After a successful pass follow the board's shutdown procedure, then recheck
entry and port for the next board. Return PGM to normal with power removed
and verify normal startup and versions when finished.
