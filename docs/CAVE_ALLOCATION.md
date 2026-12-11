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

> **Two patches are stackable (compatible) iff none of their written byte ranges
> overlap — cave allocations *or* in-place edits.**

In practice the in-place edits are tiny and land on distinct, mod-specific spots,
so the binding constraint is the cave: **two patches that both add code/data are
compatible iff they occupy different regions of the cave.** That's what these
ledgers track — so when you author a new patch you can pick a free gap nobody else
uses, instead of colliding at flash time.

This bookkeeping is the *design-time* half. The *apply-time* half is enforced
automatically by the tools when applying patches: each region may carry
an `expect` field (the original bytes it overwrites), and stacking two patches whose
regions overlap throws a collision error. The ledger is how you avoid that overlap
in the first place; the `expect`/collision check is the seatbelt if you don't.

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
- `patch` — the patch's `name` (matches the `name` field in its `.patch.json`), or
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
4. Add matching `expect` bytes to the patch's regions so it stays stackable in any
   order (see the flasher notes).

### Finding free gaps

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

Most patches are small and cluster in the low cave just above `0x2F12E`. A large
feature should claim a span **above** them so it stacks freely:

- **FT-891 DSP-FFT Scope (ZS CAT)** is a five-cave feature occupying `[0x2F860, 0x300D6)`
  (MAIN) — entirely above the highest small-patch cave (Per-Mode Soft Keys, ends `0x2F740`). It
  therefore **stacks** with QUICK DIAL, WAIT Defer, Band Up/Down, IF-SHIFT/WIDTH preserve,
  Per-Mode Soft Keys, and the voltmeter (verified with the apply-time collision check). Its `caveA`/`caveB`
  were originally placed at `0x2F200`/`0x2F300` and overlapped the small patches; they were
  **moved up** (to `0x2FD00`/`0x2FE00`, bytes unchanged) specifically to make the scope
  stackable. The relocated MAIN image is a mechanical move of the hardware-verified logic —
  a flash-test is recommended before relying on it. The DSP target is unaffected.

## The DSP image (`.dat`)

The DSP board is **not** a 0x60000 flash arena — it is a TI boot-table `.dat`
(`AH065_V0205.dat`), a header followed by load records terminated by a zero record. There
is no erased-`0xFF` cave; instead a DSP patch **appends a new record** (the cave, load
address `0x1183F000`) and the file **grows**. The patch format handles this with a `"dat"`
target (see [`CREATING_A_PATCH.md`](CREATING_A_PATCH.md)):

- the new boot-table **length + checksum** header bytes (offsets `0x00`/`0x04`) are carried
  as ordinary regions, so the tools need no DSP-checksum logic and ship no Yaesu bytes;
- the appended cave is a single region at `offset == base_size`.

Only one DSP patch exists today (the scope's `dsp` target), so there is no DSP cave ledger;
if a second DSP mod appears, give it a distinct load address and add a `cave_dsp.tsv`.

## Shared scratch RAM and FRAM

Apply-time collision checks catch overlapping **flash** regions, but two stacked
patches can still corrupt each other at runtime if they claim the same scratch
RAM bytes or external SPI FRAM addresses. Two companion ledgers use the same
half-open `[from_hex, to_hex)` TSV format to track non-flash state:

- [`ram_main.tsv`](ram_main.tsv) — unused MAIN RAM claimed by patches (notably
  the scratch window starting at `0xFF8F00` and the DSP-FFT Scope buffers at
  `0xFF2EA0`–`0xFF2EE8` and `0xFF6000`–`0xFF6408`).
- [`fram.tsv`](fram.tsv) — unused external FRAM (`MB85RS256A`, 32 KB) claimed by
  patches for persistent settings (currently `0x5600`–`0x560E` for Per-Mode Soft
  Keys).

When authoring a patch that uses scratch RAM or FRAM, check these ledgers before
picking addresses and add your claimed ranges alongside your cave entry.

## Current allocations (updated 2026-12-11)

- **MAIN:** voltmeter `[0x2F130, 0x2F15A)`; QUICK DIAL `[0x2F160, 0x2F2D8)` (several);
  WAIT Defer `[0x2F2E0, 0x2F340)`; Band Up/Down `[0x2F480, 0x2F532)`; IF-SHIFT/WIDTH
  `[0x2F540, 0x2F596)`; Per-Mode Soft Keys `[0x2F600, 0x2F740)`; **DSP-FFT Scope**
  `[0x2F860, 0x300D6)` (stacks — see above).
- **PANEL:** voltmeter routine `[0x0C640, 0x0C73E)` (254 B); external `dual-tx-meter`
  reserved at `[0x10000, 0x100C8)` (200 B).
- **DSP:** DSP-FFT Scope cave, record at load `0x1183F000` (grows `AH065_V0205.dat`
  124260 → 127988 B).
- **MAIN RAM & FRAM:** see [`ram_main.tsv`](ram_main.tsv) and [`fram.tsv`](fram.tsv).
- **External reservations ([`rwjblue/ft-891-patches`](https://github.com/rwjblue/ft-891-patches)):**
  high-cave, RAM, and FRAM entries in the ledgers for
  [`key-bus`](https://github.com/rwjblue/ft-891-patches/tree/main/patches/key-bus),
  [`menu-favorites`](https://github.com/rwjblue/ft-891-patches/tree/main/patches/menu-favorites),
  [`softkey-pages`](https://github.com/rwjblue/ft-891-patches/tree/main/patches/softkey-pages),
  [`dual-tx-meter`](https://github.com/rwjblue/ft-891-patches/tree/main/patches/dual-tx-meter),
  [`idle-multi`](https://github.com/rwjblue/ft-891-patches/tree/main/patches/idle-multi),
  [`profiles`](https://github.com/rwjblue/ft-891-patches/tree/main/patches/profiles),
  [`quick-tune`](https://github.com/rwjblue/ft-891-patches/tree/main/patches/quick-tune), and
  [`atas-tune`](https://github.com/rwjblue/ft-891-patches/tree/main/patches/atas-tune)
  ([`band-filters`](https://github.com/rwjblue/ft-891-patches/tree/main/patches/band-filters)
  is a 2-byte in-place `rts` at `0x00324A` and
  [`data-wide-default`](https://github.com/rwjblue/ft-891-patches/tree/main/patches/data-wide-default)
  patches five 1-byte immediates in place at `0x001E75`, `0x0033F9`, `0x004867`,
  `0x01CCB7`, and `0x01F62D`; neither uses any cave, RAM, or FRAM).
- A custom boot logo (via `ft891customlogo`) is in-place (panel `0x09AE8`, 184 B) —
  it consumes no cave.

See also: [`CREATING_A_PATCH.md`](CREATING_A_PATCH.md) (the patch format and the
`expect`/collision rules the tools enforce) and the per-patch source under
`../patch-src/`.
