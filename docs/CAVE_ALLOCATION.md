# FT-891 Code-Cave Allocation & Patch Compatibility

How the free flash region (the "cave") is shared between firmware patches, and how
to tell whether two patches can be **stacked**. Companion to the apply-time checks
in the tools (`ft891patch` and the web app) and to
[`CREATING_A_PATCH.md`](CREATING_A_PATCH.md).

---

## The cave

Both the MAIN and PANEL images are full 384 KB flash dumps (0x60000 B) with a large
contiguous **erased (`0xFF`) region at the top** — free space we append new code and
data into ("the cave"). Measured from the official V0110/V0101 images:

| Target | Cave (free `0xFF`) | Size |
|--------|--------------------|------|
| MAIN  `AH065_M_V0110.bin` | `[0x2F12E, 0x60000)` | 200402 B (~196 KB) |
| PANEL `AH065_P_V0101.bin` | `[0x0C637, 0x60000)` | 342473 B (~334 KB) |

These bounds are the `FULL CAVE` rows in the ledgers below.

## The compatibility rule

A firmware patch touches two *kinds* of bytes:

- **cave allocations** — new routines / tables **appended into the free region**
  (offset ≥ the cave start above). This is the shared arena every additive patch
  draws from.
- **in-place edits** — bytes that **overwrite existing firmware**: JSR/branch
  detours and redirect vectors wired to the new code, version bytes, the power-on
  logo bitmap, etc. (offset *below* the cave start).

**Different caves are necessary for independent cave writes, not sufficient
for compatibility.** Two routines can occupy separate gaps but redirect the
same instruction, use the same scratch byte or change the same assumption.

Check **both** in-place edits and cave writes. Apply the full set together
so the tools can compare ranges, byte preconditions and declared dependencies
[on each board](CREATING_A_PATCH.md#stacking). Then check [RAM and FRAM](#shared-scratch-ram-and-fram)
and test the combination. A successful file build says nothing about RF or
other runtime behavior.

---

## The ledgers

`cave_main.tsv` and `cave_panel.tsv` — one per image, tab-separated:

```
from_hex   to_hex   size_bytes   patch   notes
```

- `from_hex` / `to_hex` — a **half-open** range `[from, to)`: `from` is the first byte
  the entry occupies, `to` is **one past the last** (`to` itself is *not* occupied);
  `size_bytes = to − from`. This mirrors the region math in `patch.js`
  (`[off, off+len)`), so one entry butts against the next when `prev.to == next.from`.
- `patch` — a descriptive label (not a dependency ID or guaranteed JSON name), or
  the special all-caps **`FULL CAVE`** for the arena-bounds reference row.
- Only **cave allocations** are listed (offset ≥ the cave start). In-place edits are
  *not* in these files — they don't consume the shared arena. (E.g. a custom boot
  logo overwrites the existing bitmap at panel `0x09AE8`, below the cave start, so it
  uses **zero** cave and appears in no ledger.)

The `FULL CAVE` row is the whole initial free region *before any patch*. Every other
row is a claim against it; the un-claimed gaps are where a new patch can go.

### Adding a patch

1. Open the ledger for each target the patch modifies.
2. Find a gap in `FULL CAVE` not covered by any existing (non-`FULL CAVE`) row that's
   big enough for your routine/table.
3. Place your cave region there; add a row `from  to  size  <patch name>  <note>`.
   Keep rows sorted by `from_hex`.
4. Check region preconditions, dependencies and shared state for the
   combinations you intend to support. Record the results.

### Finding free gaps

Run from this directory with Python 3. Change the filename for PANEL.

```python
# free cave gaps for one target, from its TSV
import csv
rows=[r for r in csv.DictReader(open('cave_main.tsv'),delimiter='\t')]
full=next(r for r in rows if r['patch']=='FULL CAVE')
lo,hi=int(full['from_hex'],16),int(full['to_hex'],16)
used=sorted((int(r['from_hex'],16),int(r['to_hex'],16)) for r in rows if r['patch']!='FULL CAVE')
cur=lo
for a,b in used:                       # half-open [a, b)
    if a>cur: print(f'free [0x{cur:05X}, 0x{a:05X}) ({a-cur} B)')
    cur=max(cur,b)
if cur<hi: print(f'free [0x{cur:05X}, 0x{hi:05X}) ({hi-cur} B)')
```

---

## Large features live high in the cave

The scope patch illustrates why placement matters. Its five MAIN caves
span `[0x2F860, 0x300D6)`. Two initially overlapped smaller patches;
moving them to `0x2FD00` and `0x2FE00` removed those file collisions. See
also the [reported runtime conflict](https://github.com/fventuri/891flash/issues/7).
Check the whole ledger before using a high address: other projects reserve
space here too.

## The DSP image (`.dat`)

The DSP board is **not** a 0x60000 flash arena — it is a TI boot-table `.dat`
(`AH065_V0205.dat`), a header followed by load records terminated by a zero record. There
is no erased-`0xFF` cave; instead a DSP patch **appends a new record** (the cave, load
address `0x1183F000`) and the file **grows**. The patch format handles this with a `"dat"`
target (see [`CREATING_A_PATCH.md`](CREATING_A_PATCH.md)):

- the new boot-table **length + checksum** header bytes (offsets `0x00`/`0x04`) are carried
  as ordinary regions, so the author must compute them, not the patch tool;
- the appended cave is a single region at `offset == base_size`.

Two DSP patches exist today — the scope's `dsp` target and the RX audio equalizer's — and
they are **mutually exclusive**: each appends its own records and rewrites the shared
length/checksum header, so only one can own the DSP at a time. The EQ patch declares
`"conflicts": ["scope", …]` and the tools reject the pair. Because every append region has
no `expect`, apply a DSP patch to clean stock, never on top of another DSP modification.
A second load address alone would not resolve overlapping header or append writes; compose
and validate the boot table as a whole. There is still no DSP cave ledger.

## Shared scratch RAM and FRAM

Apply-time collision checks catch overlapping **flash** regions, but two stacked
patches can still corrupt each other at runtime if they claim the same scratch
RAM bytes or external SPI FRAM addresses. Two companion ledgers use the same
half-open `[from_hex, to_hex)` TSV format to track non-flash state:

- [`ram_main.tsv`](ram_main.tsv) — MAIN RAM claimed by patches (notably
  the scratch window starting at `0xFF8F00`, the DSP-FFT Scope buffers at
  `0xFF9100`–`0xFF9138` and `0xFF9140`–`0xFF9548`, and external patch caches
  above scope starting at `0xFF9548`).
- [`fram.tsv`](fram.tsv) — external FRAM (`MB85RS256A`, 32 KB) claimed by
  patches for persistent settings, including Per-Mode Soft Keys and the
  external patches below.

When authoring a patch that uses scratch RAM or FRAM, check these ledgers before
picking addresses and add your claimed ranges alongside your cave entry.
For shared services, record the whole callback table or workspace once under
its provider. An erased callback slot is reserved even when no client uses it.
Clients still need entries for their own code and private state.

## Current allocations

Use the ledgers directly: [MAIN flash](cave_main.tsv), [PANEL flash](cave_panel.tsv),
[MAIN RAM](ram_main.tsv) and [external FRAM](fram.tsv). They include reservations
for [external patches](https://github.com/rwjblue/ft-891-patches/tree/main/patches),
not necessarily bundled JSON. Check the actual patch versions, too: the ledgers
may lag a new change and can't prove that stock firmware leaves a range unused.
