# FT-891 DSP-FFT Scope — the `ZS` CAT command

A reference for client authors (e.g. [891app](https://github.com/)/`ft891app`): how to read a
live ±24 kHz spectrum out of an FT-891 over CAT, how the data is laid out, and how the FFT
frequency axis relates to the dial frequency (including **why it is reversed** and how it
differs by mode).

This describes the firmware published as **`patches/ft891_scope.patch.json`** (MAIN + DSP
targets). The companion reference client is **[`examples/ft891_scope.py`](../examples/ft891_scope.py)** —
its two functions `scope_set()` / `scope_read_raw()` are the entire wire protocol.

> **Scope:** this is a **receive** panadapter around the current VFO. It reads the radio's
> 3rd-IF (the ~24 kHz stream the DSP already works in), so its span is fixed at **±24 kHz**
> about the dial — it is not a wideband bandscope and does not tune the radio.

> **Before use:** Check the [reported stock CAT RAM overlap](https://github.com/fventuri/891flash/issues/7). Reading a spectrum does not establish that the buffers are safe.

> **Installing:** this patch has both a MAIN and a **DSP (`.dat`) target** — the first patch
> to touch the DSP — so you must apply/flash it with a build of **`891flash` / `ft891patch`
> that supports DSP (`.dat`) patches** (v1.1.0 or newer). Older builds predate DSP-patch
> support and will error on the DSP target. Also set the radio's **CAT RATE to 38400** (§1).

---

## 1. Transport

- The reference client uses pySerial defaults (**8N1**) at **38400 baud** on
  the Enhanced/CAT USB port (CP210x). Set the radio's menu **CAT RATE to 38400** — its highest
  setting. The scope's frame rate scales directly with the serial speed, so a slower CAT rate
  just makes the panadapter sluggish; 38400 is required for the ~5–6 frames/s ceiling below.
- Commands are ordinary ASCII CAT lines terminated by `;`.
- **One reply is NOT ASCII:** the frame read (`ZS7`) returns a **raw binary** block (see §3).
  Everything else (`ZS3`, the `ZS1`/`ZS2` debug verbs) replies in the usual `ZS…;` ASCII form.
- `ZS` is a **brand-new** 2-letter verb. The patch adds it with a parser pre-check and does
  **not** hijack any stock command (the keyer-memory `KM` command keeps its stock handler).
  An un-patched radio simply rejects `ZS…` with the usual `?;`.

## 2. Commands

| Command | Form | Reply | Purpose |
|---------|------|-------|---------|
| **`ZS3`** | `ZS3` + 2 hex + `;` | `ZS<hh>;` | **Arm / disarm** the scope. `ZS301;` arms, `ZS300;` disarms; the radio echoes the new state (`ZS01;` / `ZS00;`). |
| **`ZS7`** | `ZS7;` | **raw binary** (§3) | **Read one spectrum frame.** Returns the most recent *complete* frame. |
| **`ZS4`** | `ZS4` + 3 hex `start` + 3 hex `count` + `;` | `ZS<ssss><cccc>;` | **(optional) Set the transfer window.** The next `ZS7;` streams only `count` bins starting at bin `start`, instead of all 512. Values are clamped (`start`≤511, `count` 1…512, `start+count`≤512) and the **clamped** `start`/`count` are echoed back, each as 4 hex. A narrower window means a shorter frame, hence a higher frame rate and less CAT contention (see §3.1). |
| `ZS1` | `ZS1` + 8 hex addr + 2 hex len + `;` | `ZS<hex>;` | *(debug)* DSP memory peek. Not needed for a scope client. |
| `ZS2` | `ZS2` + 8 hex addr + 2 hex len + `;` | `ZS<hex>;` | *(debug)* read H8S RAM directly (e.g. the assembled spectrum / status words). Not needed for a scope client. |

A scope client only needs **`ZS3`** and **`ZS7`**; **`ZS4`** is optional (see §3.1).

### Lifecycle

```
ZS301;                     arm   (DSP starts assembling frames into a double buffer)
loop:
    ZS7;  -> 520-byte frame        (poll as fast as you like; ~5–6 complete frames/s)
    (sleep a few ms between reads)
ZS300;                     disarm (when you close the scope)
```

- Arming sets a magic word in cold-RAM-safe memory, so a stray power blip won't leave the
  scope half-armed. Disarming clears it.
- The DSP keeps assembling frames continuously while armed; `ZS7` just snapshots the latest
  **complete** one. You do not have to keep up with the DSP — slow clients simply skip frames.
- **Pace your reads.** Put a few ms of idle between `ZS7;` writes; hammering the port with
  zero gap can starve the cooperative sender. ~5–6 complete frames/s is the practical ceiling
  over 38400 baud (the limiter is the serial link, not the FFT).

## 3. The `ZS7` frame format

The reply is **raw bytes**, not hex. Sync on the 2-byte preamble `A5 5A`, then read a status
byte:

```
armed  (status 0x00), 520 bytes total:
  ┌──────┬──────┬────────┬──────────┬──────┬───────────────────┬──────────┬────────┬────────┐
  │ 0xA5 │ 0x5A │  0x00  │ FRAMECNT │ MASK │  512 data bytes    │ FRAMECNT │ sum_hi │ sum_lo │
  └──────┴──────┴────────┴──────────┴──────┴───────────────────┴──────────┴────────┴────────┘
     0      1       2         3        4       5 … 516              517       518      519

disarmed (status 0xEE), 3 bytes total:
  ┌──────┬──────┬──────┐
  │ 0xA5 │ 0x5A │ 0xEE │     ("scope is OFF" — send ZS301; to arm)
  └──────┴──────┴──────┘
```

| Field | Bytes | Meaning |
|-------|-------|---------|
| preamble | `A5 5A` | frame sync — scan for this; discard anything before it. |
| status | 1 | `0x00` = frame follows; `0xEE` = scope disarmed (nothing more to read). |
| `FRAMECNT` | 1 (×2) | 8-bit frame counter, sent **before and after** the data. The two copies must be **equal** — if they differ the frame *tore* (a new frame completed mid-send); drop it and re-read. (In practice the firmware serves a stable double-buffered snapshot, so tears are rare.) |
| `MASK` | 1 | `0xFF` = the frame is **complete**. Treat anything else as incomplete and drop it. |
| data | 512 | the spectrum: **one log-magnitude byte per FFT bin**, bin 0 … bin 511. See §4. |
| `sum_hi/lo` | 2 | 16-bit checksum = `(sum of the 512 data bytes) & 0xFFFF`, big-endian. Recompute and compare; drop the frame on mismatch. |

**A frame is good iff** `status==0x00` **and** `MASK==0xFF` **and** the two `FRAMECNT` match
**and** the checksum matches. (`scope_read_raw()` in the reference client does exactly this.)

Reading tips: after writing `ZS7;`, flush the input buffer first, then read until you see
`A5 5A`; a byte-timeout of ~1 s is plenty. If you get `A5 5A EE`, you forgot to arm (or the
radio dropped the arm — just re-send `ZS301;`).

### 3.1 Transfer window (`ZS4`) — faster, narrower reads

By default `ZS7;` streams all **512** bins (the 520-byte frame above). `ZS4` lets a client
ask for only a **slice** of the spectrum, which is useful when you care about a narrow span
(e.g. a CW signal) and want a much higher frame rate.

```
ZS4 <start:3hex> <count:3hex> ;      e.g.  ZS4 100 040 ;   -> start bin 256, 64 bins
     -> echo  ZS<start:4hex><count:4hex>;   (the clamped values actually in effect)
```

After `ZS4`, each `ZS7;` returns the **same frame shape** as §3 but with exactly `count`
data bytes instead of 512:

```
  ┌──────┬──────┬──────┬──────────┬──────┬──────────────────┬──────────┬────────┬────────┐
  │ 0xA5 │ 0x5A │ 0x00 │ FRAMECNT │ MASK │ count data bytes │ FRAMECNT │ sum_hi │ sum_lo │
  └──────┴──────┴──────┴──────────┴──────┴──────────────────┴──────────┴────────┴────────┘
  total length = count + 8;  data[i] is FFT bin (start + i);  sum16 is over the count bytes.
```

Notes:

- **Backward compatible.** The default window is `start=0, count=512`, i.e. the exact 520-byte
  frame in §3. **Every `ZS301;` arm resets the window to full (0, 512)** — so a client that
  just arms and reads always gets the full frame, and a stale window left by another client
  can never surprise a fresh one. A client that wants a window sets it *after* arming.
- **The client owns `count`.** The frame does not re-encode `count`; read exactly the `count`
  bytes you asked for (you set it, and `ZS4` echoed the clamped value). Map `data[i]` to bin
  `start + i`, then to RF with the §5 formula.
- **Why it's faster.** At 38400 baud the frame rate is serial-limited, so fewer bytes ≈
  proportionally more frames per second. Measured on hardware: 512 bins ≈ 6.7 fps, 64 bins
  (±3 kHz) ≈ 44 fps, 16 bins (±750 Hz) ≈ 113 fps. A narrow window also floods the CAT bus far
  less, leaving room for normal polling (frequency, mode, S-meter).
- The DSP still computes the full 512-bin spectrum; `ZS4` only changes how much MAIN streams
  back, so the spectral content and the §4/§5 interpretation are unchanged.

## 4. What the data bytes mean (amplitude)

Each of the 512 bytes is a **log-magnitude count**, not a linear sample and not absolute dBm:

- The DSP computes `|X|²` (power) per bin as float32, then emits a truncated exponent-ish code.
- **8 counts = ×2 in power = 10·log₁₀(2) = 3.01 dB**, so **1 count ≈ 0.376 dB**.
- The scale is **relative** — the zero point is an arbitrary reference baked into the DSP, not
  calibrated to the antenna. Treat the axis as "dB above an arbitrary floor." A good client
  tracks a noise-floor percentile and labels the axis in dB using `0.376 dB/count`.
- Bytes saturate at 255 (≈ 96 dB of range); the noise floor on a quiet band typically sits
  around a few tens of counts.

The published DSP image also removes a fixed **3 kHz comb** artifact (a per-capture-buffer
transient that otherwise put spurious spikes every 3 kHz). The comb is removed in the
**frequency domain**: after the FFT, each comb bin (a multiple of Fs/32) is replaced by linear
interpolation between its clean neighbours, with the carrier bin left untouched. This is
calibration-free and immune to the transient's per-power-on amplitude swing — an earlier
time-domain template subtraction could not track that swing — so the spectrum you read stays
clean across power cycles.

## 5. The frequency axis — RF vs. IF, and why it is reversed

This is the part most worth getting right.

### 5.1 Where the FFT lives

The FT-891 is a **triple-conversion** superhet. On receive the signal is converted
RF → **69.45 MHz** (1st IF) → **450 kHz** (2nd IF) → **≈24 kHz** (3rd IF), and the DSP
(a TMS320C674x) does all demodulation on that last 24 kHz stream. The scope simply runs an
FFT on the **same 3rd-IF stream**:

- Sample rate **Fs = 96 kHz**, **1024-point** FFT → 512 transported bins.
- **Bin spacing = Fs / 1024 = 93.75 Hz.**
- The 3rd-IF carrier sits at **Fs/4 = 24 kHz**, which lands at **bin 256** (the center bin).
- So the 512 bins cover roughly **±24 kHz** about the center: bin `k` is at IF offset
  `(k − 256) × 93.75 Hz` from the 24 kHz carrier.

### 5.2 The axis is inverted (high RF ↔ low bin)

The net conversion chain is **frequency-inverting** (high-side mixing flips the spectrum). So
a signal **above** the dial in real RF appears **below** center in the IF/FFT, and vice-versa.
If you plot the raw bins left-to-right you get a **mirror image** of the band.

Measured relationship (the "RF coordinate" of bin `k`):

```
    RF(k) = dial + K − (k − 256) × 93.75 Hz
                       └───────── IF offset ─────────┘
                       (note the MINUS: the inversion)
```

- The **minus sign** on the IF-offset term is the inversion. To draw a conventional
  panadapter (RF increasing **left → right**), plot bin `k` at horizontal offset
  `K − (k − 256) × 93.75 Hz` — i.e. **flip the bin order** (bin 0 at the right edge, bin 511
  at the left).
- `K` is a small **per-mode** constant (next section). The carrier/dial marker sits at bin 256
  only when `K = 0`; otherwise it is shifted by `K`.

This "inversion" is **not** an FFT artifact and not a bug — it is the receiver's real IF
geometry. A client that forgets to flip will show the band mirror-imaged; one that also
applies `K` puts the dial marker exactly where the radio is tuned.

## 6. Per-mode differences (AM, LSB/USB, CW, DATA)

Every mode shares the **same** 24 kHz 3rd IF, the same 1024-pt FFT, and the same inverted
axis above. They differ **only** in `K` — where the **dial frequency** falls inside the fixed
±24 kHz window — because each mode's DSP demodulator inserts its carrier/BFO at a different spot:

| Mode(s) | CAT `MD` digit | `K` (Hz) | Why |
|---------|----------------|----------|-----|
| **AM**, AM-N | `5`, `D` | **0** | Carrier-based, symmetric: the carrier sits dead-center (bin 256 = 24 kHz). |
| **FM**, FM-N, DATA-FM | `4`, `B`, `A` | **0** | Centered like AM. |
| **USB** | `2` | **+1500** | SSB suppresses the carrier; the dial = the suppressed-carrier edge of the passband, which sits ~1.5 kHz off center. |
| **LSB** | `1` | **−1500** | Mirror of USB (other sideband). |
| **CW** (CW-U) | `3` | **+848** | The dial is offset from the tone by the CW pitch (sidetone ≈ 0.7–0.8 kHz), so the CW signal lands near the pitch offset. |
| **CW-R** (CW-L) | `7` | **−852** | Mirror of CW-U. |
| **DATA-U / RTTY-U** | `C`, `9` | **+1500** | Same geometry as USB (upper-sideband data). |
| **DATA-L / RTTY-L** | `8`, `6` | **−1500** | Same geometry as LSB. |

Notes:

- The USB/CW-U/AM/CW-L/LSB values were **measured** by injecting a known RF offset and reading
  the resulting bin (a 5-mode RF↔bin calibration). The DATA/RTTY values are **inferred** from
  their parent sideband; worst case the dial marker is off by ≈1.5 kHz in those modes.
- Get the current mode from the normal CAT query **`MD0;`** → reply `MD0<d>;` (the digit `d` is
  the "CAT `MD` digit" column). The reference client polls `MD0;` about once a second and sets
  `K` from a table — see `K_BY_MODE` and `_poll_mode()` in `examples/ft891_scope.py`.
- **If you ignore `K`:** the only consequence is that the center/dial marker is horizontally
  off by ≤1.5 kHz; the spectrum data itself is unaffected. A minimal client can treat bin 256
  as "center" and skip the `MD0;` poll entirely.

## 7. Minimal client recipe

```
open serial 38400 8N1
write "ZS301;"            # arm; expect echo "ZS01;"
repeat:
    flush input
    write "ZS7;"
    read until A5 5A
    read status
    if status == 0xEE: re-arm (ZS301;) and continue     # scope was off
    if status != 0x00: continue
    read 1+1+512+1+2 = 517 more bytes
    fc0=byte0, mask=byte1, data=byte[2:514], fc1=byte514, sum=byte515..516
    good = (mask==0xFF) and (fc0==fc1) and (sum == (Σ data)&0xFFFF)
    if good: render data   # bin k at x ∝ K − (k−256)*93.75 Hz ; height ∝ byte*0.376 dB
    sleep ~3 ms
on exit: write "ZS300;"   # disarm
```

Optional: poll `MD0;` ~1×/s to update `K` (and thus the dial marker) per mode.

See **[`examples/ft891_scope.py`](../examples/ft891_scope.py)** for a complete, working
implementation (spectrum + waterfall) you can read top-to-bottom; only `scope_set()` and
`scope_read_raw()` touch the wire.
