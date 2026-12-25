# Creating a patch

A patch is a small JSON file that the tools apply to **your own** official FT-891
firmware. It describes replacements, offsets and hashes, and can include
short original-byte checks (`expect`). Generating a diff does **not** make
it safe to publish. Keep images and image-derived output private; review
permissions and every field before sharing anything. Run the examples with
the tools on PATH in a private working directory, never in the source tree.

The examples are schematic JSON with comments. Actual files must be valid
JSON. Check the tool version: the dependency rules below describe current
source, not the v1.1.0 binaries.

## The patch format

```jsonc
{
  "id": "something-mod",            // optional stable slug (defaults to normalized filename stem)
  "name": "FT-891 Something Mod",
  "version": "1.0",
  "note": "What it does and how it was tested.",
  "requires": ["shared-bus"],       // optional patch IDs that must also be applied to this target
  "conflicts": ["other-mod"],       // optional patch IDs mutually exclusive with this patch
  "targets": {
    "main": {                       // a board: "main", "panel", or "dsp"
      "base_name": "AH065_M_V0110.bin",
      "base_size": 393216,
      "base_sha256": "…",           // SHA-256 of the exact official image this targets
      "result_sha256": "…",         // optional: SHA-256 after patching (single-patch check)
      "regions": [
        { "offset": "0x2f130", "expect": "ff…", "hex": "5e02…" }
      ]
    }
  }
}
```

The default target is a **flat** 0x60000 MAIN/PANEL image. A stackable DSP target uses `"format": "dat-l2"`:

```jsonc
"dsp": {
  "format": "dat-l2",               // L2-addressed TI boot table (AH065_V0205.dat)
  "base_name": "AH065_V0205.dat",
  "base_size": 124260,              // the stock .dat length
  "base_sha256": "…",
  "result_sha256": "…",             // optional: SHA-256 of the standalone patched .dat
  "sections": [                     // new 4-byte-aligned L2 load records
    { "address": "0x1183e000", "hex": "…" }
  ],
  "regions": [                      // in-place edits inside stock sections, by L2 VA
    { "offset": "0x11815170", "expect": "…", "hex": "…" }
  ]
}
```

Legacy single-image DSP targets use `"format": "dat"` (raw file offsets + `result_size`); see *DSP targets* below.

A **region** writes `hex` (the replacement bytes) at file `offset` (or L2 virtual address for `"dat-l2"`). `expect` (the
original bytes it overwrites) is optional but recommended — see *Stacking* below.

### Two kinds of region

- **In-place edits** overwrite existing firmware: a jump/branch that redirects the
  stock code into your new routine, a changed constant, a replaced bitmap. Offset
  is *below* the used/free boundary (or inside an existing stock section for DSP).
- **Cave allocations** are new code or data appended into the erased (`0xFF`) free
  region at the top of the image — "the cave" — or appended as new L2 `sections`
  in a DSP boot table. This is shared space, so you must place yours where no
  other patch has claimed. See
  [`CAVE_ALLOCATION.md`](CAVE_ALLOCATION.md) and the ledgers
  [`cave_main.tsv`](cave_main.tsv), [`cave_panel.tsv`](cave_panel.tsv) and [`cave_dsp.tsv`](cave_dsp.tsv).

### DSP (`dat-l2` and legacy `dat`) targets

The DSP board is a variable-length TI boot-table `.dat` (`AH065_V0205.dat`), not a fixed
0x60000 flash image. Both `ft891patch` and the web app compose DSP patches in **DSP L2
address space** (`[0x11800000, 0x11840000)`) and re-synthesize the 12-byte boot-table header
(`length`, `checksum`, `entry`) and `0x00000000` terminator automatically:

- **`"format": "dat-l2"` (recommended for new DSP patches):**
  - `regions` specify in-place edits by **L2 virtual address** (`offset`), mapped into the
    containing stock section, with `expect` bytes checked against the running image.
  - `sections` specify new loadable L2 records (`address` and payload length both 4-byte
    aligned, within `[0x11802000, 0x11840000)` — never overlapping reserved `l2_unloaded_low`
    `[0x11800000, 0x11802000)` for the SBL/reset stub — disjoint from stock sections and from
    every other stacked patch's sections).
  - Older binaries that do not understand `"dat-l2"` fail closed with an unknown-format error.
  - Build a `dat-l2` patch with `ft891patch make -format dat-l2`.
- **Legacy `"format": "dat"` (e.g. `patches/ft891_scope.patch.json`, `patches/ft891_eq.patch.json`):**
  - Carries raw file-offset edits (including header length/checksum bytes at `0x00`/`0x04`)
    and appended record(s) with `result_size`.
  - When applied or stacked, the tools **transparently lift** a legacy `"dat"` target against
    the pristine stock `.dat` into L2 in-place edits + appended L2 sections, preserving its
    `expect` preconditions so it can stack cleanly with `"dat-l2"` patches in either order.
- **192 KiB (3-sector) hardware-proven ceiling:**
  - Stock `AH065_V0205.dat` is 124,260 bytes (`0x1E564`). `ft891patch`, `ft891flash`, and the
    WebSerial app enforce a default ceiling of **196,608 bytes (`0x30000`, three 64 KiB SPI NOR
    sectors)** on DSP `.dat` images — matching the 3-sector envelope hardware-verified by
    `ft891_eq` v1.0 (144,628 bytes) while stopping images before unproven higher NOR sectors.
    `-allow-oversize-dsp` / `--allow-oversize-dsp` overrides this check only for explicit bench
    testing.

### What the tools check

- **Target selection.** With no `-target`, the CLI chooses the board by the
  decoded input hash and **first patch**. Other patches lacking that board
  are skipped. The browser uses the selected board; `-target` also bypasses
  automatic selection. Neither is a substitute for checking your inputs.
- **`base_sha256` and `expect`.** Every applicable target must match the
  original input's `base_sha256` and `base_size`. After the first patch, every
  in-place region must carry `expect` bytes verified against the running image
  (new DSP `sections` are disjoint L2 allocations and need no `expect`). A
  supplied `expect` is checked even on the first patch.
- **`result_sha256`** is optional. The CLI checks it when given one `-patch`;
  the browser checks it when one selected patch applies to that board.
  A standalone result hash is **not** a checksum of a combined stack.
- **Collisions.** Overlapping in-place writes or overlapping DSP L2 sections
  in the same invocation are rejected.
- **`requires` / `conflicts`** (optional) — when stacking, every ID in `requires` must
  be present among the patches targeting that board, and any pair where either patch
  lists the other in `conflicts` is rejected before writing. A patch's ID is its
  explicit `id` field when set, or its normalized filename stem (stripping
  `.patch.json`/`.json` and an optional `ft891_`/`ft891-` prefix, with `_` normalized
  to `-`).

## Authoring a patch

### The easy path: diff two images with `ft891patch make`

For MAIN and PANEL, compare **decoded BIN files** (unlike `patch`,
`make` does not decode SFL wrappers). For DSP, use the two DAT files.
The tool computes the changed regions. It records original bytes in `expect` where available:

```sh
ft891patch make -base AH065_M_V0110.bin -mod AH065_M_V0110_mymod.bin \
    -patch mymod.patch.json -label main -base-name AH065_M_V0110.bin
```

Run it again with a different `-label`/`-mod` to add another board to the same
patch file. Reusing a label replaces that target. Back up the JSON first:
an unreadable or malformed existing patch can be replaced rather than merged.
Keep the standalone result hash; the stack path doesn't require its removal.

### Boot logos: `ft891customlogo`

A boot-logo patch needs no firmware at all — draw a 92×16 PNG and generate the JSON
directly (the offset, base hash, and original logo bytes are built in):

```sh
ft891customlogo decode --out logo.png          # stock logo as a template
ft891customlogo patch  --png logo.png --out mylogo.patch.json --name "My Call"
```

### Writing new code (the cave)

1. Write your routine (H8SX asm/C for MAIN/PANEL) and a small in-place redirect
   (usually a `jmp`/`jsr`) from the stock code into it. See `../patch-src/voltmeter/`
   for a complete worked example (asm + C + linker scripts + `verify.sh`).
2. Pick a free cave offset from the ledger. The free-gap finder in
   [`CAVE_ALLOCATION.md`](CAVE_ALLOCATION.md) lists the gaps; link your blob there.
3. Build the blob, splice it into a copy of your own firmware, and diff with
   `ft891patch make` (above) to produce the JSON.
4. **Record your cave allocation** in `cave_main.tsv` / `cave_panel.tsv` (a new row
   `from  to  size  <your patch name>  <note>`, half-open `[from, to)`), so the next
   author doesn't overlap you.

## Stacking

Use one invocation per board. Put a patch matching the stock image first.
Repeat `-patch` in application order; `requires` checks presence, not order,
and never downloads dependencies. Check that every later region has `expect`
if its base hash won't match the running image. Even with separate caves, check for shared hooks, RAM and FRAM.
Test the behavior of the whole stack.

Apply a stack:

```sh
# command line — repeat -patch (applied in order)
ft891patch patch -in AH065_M_V0110.bin -patch a.patch.json -patch b.patch.json -out out.bin
```

Or select the whole set in the web app. **Dry run skips patch application.**
To inspect a stack without a radio, prepare a local file with `ft891patch`.

## Checklist before publishing

- [ ] Review rights and contents, including `expect`, names, notes and images. Never share a firmware image or an unreviewed generated diff.
- [ ] `base_sha256` and `base_size` match the actual input (393,216 bytes for a flat image; use the actual file length for DSP).
- [ ] Check preconditions on overwritten bytes and document any missing `expect` (e.g. an appended DSP record).
- [ ] Any cave, scratch RAM, or FRAM use is recorded in the ledgers (`cave_main.tsv`, `cave_panel.tsv`, `cave_dsp.tsv`, `ram_main.tsv`, `ram_dsp.tsv`, `fram.tsv`) and doesn't overlap an existing entry.
- [ ] Source for any new code is included under `patch-src/<name>/` with a way to
      rebuild and verify it matches the JSON (see the voltmeter's `verify.sh`).
- [ ] Add the catalog row in `patches/README.md` and run `go test ./...` from the source root.
- [ ] Document the exact combinations tested. Separate file checks, simulator observations and physical results.
