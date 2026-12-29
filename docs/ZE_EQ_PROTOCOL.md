# FT-891 RX Audio Equalizer — the `ZE` CAT command

A reference for client authors: how to drive the FT-891's **receive-audio equalizer** over CAT,
how the 16 graphic bands and their gains are encoded, how presets are stored, and what the
on-radio panel UI does with the same state.

This describes the firmware published as **`patches/ft891_eq.patch.json`** (MAIN + PANEL + DSP
targets). The equalizer can be driven two ways that share one set of state:

- **Over CAT** with the new **`ZE`** verb (this document), e.g. from a shack PC.
- **On the radio**, with no PC, from a panel overlay — `FAST`+`A/B` for the graphic EQ and
  `FAST`+`V>M` for the parametric EQ — see [the on-radio UI](#8-the-on-radio-ui).

> **Receive only.** The EQ sits in the DSP's receive-audio path. It does **not** touch
> transmit audio, and it does **not** change the IF/roofing filters or the demodulator. With
> the EQ bypassed (the power-on default) the audio is bit-exact stock.

> **Installing — this patch owns the DSP.** It has a **DSP (`.dat`) target** that grows the
> boot table, so apply/flash it with a build of **`891flash` / `ft891patch` that supports DSP
> (`.dat`) patches** (v1.1.0 or newer). It **cannot be combined with the `ZS` scope patch** —
> both rewrite the DSP, and on MAIN they share the same CAT-parser and RX-ISR hooks. On MAIN it
> **requires the `keyhook_chain` patch** (a shared `0xCE82` dispatcher — it uses chain slots 1 and
> 2) **and the `bandupdown` patch** (chain slot 0): band-up/down's "silent-band" key hold is what
> lets the `BAND`+`A/B` / `BAND`+`V>M` quick-recall chords fire without also stepping the band.
> It stacks cleanly with `voltmeter`, `quickdial` and other MAIN-only mods. The tools enforce this
> (`"requires": ["keyhook-chain", "bandupdown"]`, `"conflicts": ["scope"]`).

> ⚠️ **Check Menu `18-02 [DSP VERSION]` before flashing DSP.** Like the scope patch, this must
> be flashed only on a radio with **`DSP VERSION` at `V02-05` or older**. Do **not** flash it on
> late-production radios whose factory DSP is newer (e.g. `V02-08`); see the repository README.

> Set the radio's **CAT RATE to 38400** for the reference helper (§1).

---

## 1. Transport

- Ordinary ASCII CAT lines terminated by `;`, 8N1. The reference helper `eq16_gains.py` uses
  **38400 baud** on the Enhanced/CAT USB port (CP210x); any CAT rate works for `ZE` since the
  replies are tiny, but match whatever the radio's menu is set to.
- `ZE` is a **brand-new** 2-letter verb added with a parser pre-check; it does **not** hijack any
  stock command. An un-patched radio rejects `ZE…` with the usual `?;`.
- Every `ZE` command replies with a short ASCII echo `ZE<subchar>;` on success, or `?;` on a
  rejected request (see each command). Unlike the scope's `ZS7`, **no `ZE` reply is binary**.
- MAIN buffers each CAT command in a **60-byte** slot, so a single command carries at most ~56
  hex digits = 28 data bytes. `ZE1` (32 hex = 16 bytes), `ZE4` (8 hex = 4 bytes) and `ZE7` (40
  hex = 20 bytes) all fit.

## 2. Commands

| Command | Form | Reply | Purpose |
|---------|------|-------|---------|
| **`ZE0`** | `ZE0<m>;` | `ZE0;` | **Mode select.** `m` = `0` bypass (default) · `1` graphic · `2` parametric. `ZE00;` is the clean/safe bypass. |
| **`ZE1`** | `ZE1<32 hex>;` | `ZE1;` | **Set the 16 graphic-band gains** (16 signed `int8`, see §3). Auto-engages mode = graphic. |
| **`ZE2`** | `ZE2<slot 0-9>;` | `ZE2;` / `?;` | **Save** the live graphic gains to FRAM preset `slot`. Rejected (`?;`) unless mode = graphic. |
| **`ZE3`** | `ZE3<slot 0-9>;` | `ZE3;` | **Recall** FRAM graphic preset `slot` → live gains (and push to the DSP). Auto-engages graphic. |
| **`ZE4`** | `ZE4<n><8 hex>;` | `ZE4;` | Set **parametric** band `n` (0–2) **design params** `{f0, Q-index, gain}` (§7); the radio designs the RBJ biquad. Auto-engages mode = parametric. |
| **`ZE5`** | `ZE5<slot 0-9>;` | `ZE5;` / `?;` | **Save** the live parametric params to a parametric FRAM slot (the **same** store the on-radio UI uses). Rejected (`?;`) unless mode = parametric. |
| **`ZE6`** | `ZE6<slot 0-9>;` | `ZE6;` | **Recall** a parametric FRAM slot → params (and design on the DSP). Auto-engages parametric. |
| `ZE7` | `ZE7<n><40 hex>;` | `ZE7;` | *(experimental)* **Raw-coeff live poke**: band `n` (0–2) 20-byte RBJ coefficients straight to the DSP (§7). Write-only (not saved). For DSP validation. |
| `ZE9` | `ZE9<8 hex addr><2 hex len><data…>;` | `ZE9;` | *(debug)* Raw write to a DSP L2 address. Not needed for an EQ client. |
| `ZED` | `ZED<8 hex addr><2 hex len>;` | `ZED<hex>;` | *(debug)* Dump `len` (1–24) bytes of DSP L2 as hex (§9). Lets a client read back filter state. |

A graphic-EQ client only needs **`ZE0`**, **`ZE1`**, **`ZE2`** and **`ZE3`**.

### Typical session

```
ZE00;                      bypass (bit-exact stock audio)
ZE1 0000...0000 ;          set 16 gains  -> engages graphic, you hear the curve
ZE2 2 ;                    save the live curve into preset slot 2
...
ZE3 2 ;                    later: recall preset slot 2
ZE00;                      back to bypass
```

- **Power-on state is bypass** (mode 0), with flat gains and identity parametric coeffs baked
  into the DSP — so a fresh boot is transparent and safe, and nothing is engaged until you ask.
- MAIN keeps a RAM **shadow** of the live gains and a shadow of the DSP mode (the DSP poke
  channel is write-only, so MAIN tracks what it last sent). `ZE2` gates on that mode shadow.

## 3. Graphic-band layout and gain encoding

The graphic EQ is **16 constant-Q bandpass filters** (`Q ≈ 2.07`, about ⅓-octave) summed onto
the dry signal: `y = x + Σ_b gain[b]·BP_b(x)`, so **all-zero gains = flat** (and bit-exact when
bypassed). Sample rate is pinned at **Fs = 96 kHz**. The 16 centers are log-spaced 100 Hz →
3.6 kHz (ratio `r = 36^(1/15) ≈ 1.270`):

| Band | 0 | 1 | 2 | 3 | 4 | 5 | 6 | 7 | 8 | 9 | 10 | 11 | 12 | 13 | 14 | 15 |
|------|---|---|---|---|---|---|---|---|---|---|----|----|----|----|----|----|
| Hz | 100 | 127 | 161 | 205 | 260 | 330 | 419 | 532 | 676 | 859 | 1090 | 1384 | 1758 | 2233 | 2835 | 3600 |

(The useful RX span is set by the mode's roofing filter — roughly ±2.4–3 kHz for SSB/CW and
wider for AM — so the top bands mostly shape the high end of whatever audio the filter passes.)

**`ZE1` payload = 32 hex = 16 bytes, one signed `int8` per band, band 0 first.** Each code is

```
code = round(dB × 4)        # 0.25 dB per step, signed
dB   = code × 0.25
```

So `0x00` = flat, `0x14` (+20) = +5 dB, `0xEC` (−20, two's-complement) = −5 dB. The range is
`−128…+127` = **−32.0 … +31.75 dB**. (The DSP converts each `int8` to a float gain once per ISR
through a 256-entry lookup table — the host just sends the codes.)

Example — a gentle "voice" curve (cut lows, lift presence), dB per band 0–15
`−9 −6 −5 −3 −2 −1 0 0 +2 +3 +5 +6 +8 +8 +6 +5`:

```
ZE1 dce8ecf4f8fc0000080c141820201814 ;
```

- A **uniform** code on every band is a clean broadband gain/cut (e.g. all `0xE0` = −8 dB flat);
  per-band differences shape the response. The graphic path has no instability — any
  combination of codes is safe.

## 4. Presets (FRAM)

Ten graphic presets persist across power-off in the radio's FRAM:

- `ZE2<slot>;` saves the live gains into slot `0`–`9`; `ZE3<slot>;` recalls one.
- A slot that was never written reads back as **flat** (the store is seeded on first use), so
  recalling an empty slot is transparent, not silent.
- These are the **same** ten slots the on-radio UI's SAV/RCL use (§8) and the same ones
  `eq16_gains.py save`/`recall` use — set a preset over CAT and recall it in the field, or vice
  versa.

## 5. Reading state back

`ZE` replies are just acks; to read the live gains or DSP filter state, use `ZED` (§9) to peek
the DSP, or keep your own shadow of what you sent. A client that owns the radio can simply track
the last `ZE1`/`ZE3` it issued.

## 6. (reserved)

## 7. Parametric mode

The DSP image also carries a **3-band parametric** equalizer — three cascaded RBJ peaking
biquads — selected with `ZE02;` and configured per band with `ZE4`. Like graphic mode it is
**off at power-on** (mode 0, identity coeffs) and receive-only. `ZE4` carries the band's
**design parameters** `{f0, Q, gain}`; the radio (DSP) designs the biquad itself, so CAT and the
panel knobs drive **one** set of live params and **one** preset store — just like graphic mode.

> **Stability.** Earlier builds could enter a brief, self-recovering instability on some signals.
> v2.0 adds an **in-kernel coefficient stability guard** (a per-block Jury test that falls back to
> FIR on a torn coefficient set), which removes the sustained buzz; the residual is at most a rare
> one-block transient. `ZE00;` always returns to clean bypass.

- `ZE4<n><8 hex>;` — band `n` (0,1,2), 4 bytes = the band's **design params** in the on-radio
  `BANDST` layout `{f0_hi, f0_lo, qi, gi}`: `f0` a big-endian `u16` center frequency in Hz
  (clamped 100…3600 on the panel), `qi` the **Q index** 0…6 into the radio's fixed Q table, `gi`
  the **gain step** 0…80 = −20…+20 dB in 0.5 dB steps (`gi = 40` = 0 dB = identity/bypassed).
  MAIN writes these to the DSP coefficient **mailbox** and the DSP designs/loads the RBJ peaking
  biquad in-block — the **same path the panel knobs use**, so CAT and the knobs stay in lock-step.
  (A host that thinks in real `Q`/`dB` quantizes to the nearest `qi`/`gi` before sending.)
- `ZE5<slot>;` / `ZE6<slot>;` — save/recall the three bands to/from the **10 parametric FRAM
  slots** (12 bytes each). `ZE5` is rejected (`?;`) unless mode = parametric; unsaved slots seed
  to a flat default (transparent). **These are the same slots the on-radio parametric SAV/RCL
  use** (§8): a preset saved over CAT recalls on the radio and vice-versa — exactly like the
  graphic presets. CAT and the panel share one `{f0, qi, gi}` format and one store.
- `ZE7<n><40 hex>;` — *(experimental)* raw-coefficient live poke: 20 bytes = five `float32`
  **little-endian** `{b0, b1, b2, na1, na2}` (`na1,na2` **pre-negated**, the kernel adds them;
  build with `patch-src/eq/dsp/eqpar_src/rbj.py` `ze7_payload`/`coeffs_le`) written straight to
  the DSP's live coefficient memory. **Write-only:** it does *not* update the design-param shadow,
  so it is not saved by `ZE5` and is overwritten by the next `ZE4`/knob edit on that band. It
  exists so DSP-validation tools can push arbitrary (even deliberately unstable) coefficients to
  exercise the stability guard; ordinary clients use `ZE4`.

## 8. The on-radio UI

The MAIN + PANEL targets add field-usable panel editors for **both** EQ engines (no PC). All
gestures are **chords** — hold the first key, then tap the second — and they render on the **SCP**
screen (the panel switches to SCP automatically).

**Graphic overlay — `FAST`+`A/B`** (tap `A/B` again or `[C]` to close):

- **MULTI** selects the band; the **VOLUME** knob is the fader for the selected band (absolute
  position with MIDI-style pickup, so it grabs the current value rather than jumping).
- **`[A]` = SAV**, **`[B]` = RCL** enter save/recall submodes; **MULTI** picks the slot (0–9) and
  **pressing MULTI** commits (`[C]` cancels). These are the §4 FRAM presets, shared with `ZE2`/`ZE3`.

**Parametric overlay — `FAST`+`V>M`** (tap `V>M` again or `[C]` to close), 3-band editor:

- **VOLUME** = band **gain** (absolute + pickup), **DIAL** = **center frequency**, **MULTI** rotate
  = **Q**, **pressing MULTI** = next band. The panel shows three lines, one per band.
- **`[A]` = SAV**, **`[B]` = RCL** work like the graphic overlay, on the parametric preset store
  (`{f0, qi, gi}` per band — the **same** 10 FRAM slots the CAT `ZE5`/`ZE6` use, see §7);
  **MULTI** picks the slot, **MULTI-press** commits, `[C]` cancels.

**Quick-recall (no overlay):**

- **`BAND`+`A/B`** steps to the next saved **graphic** preset and engages graphic mode.
- **`BAND`+`V>M`** steps to the next saved **parametric** preset and engages parametric mode.

These chords ride on the `bandupdown` patch's silent-band key hold, which is why `ft891_eq`
requires it: while `BAND` is held the band step is suppressed, so the soft-key tap only recalls.

A lone `A/B`, `V>M`, `[A]`, `[B]`, `[C]`, `FAST` or `BAND` press outside a chord behaves exactly as
its own patch defines (stock, or band-up/down for a lone `BAND`). Opening an overlay forces its
mode and restores the previous mode on exit. Live `ZE1`/`ZE4` edits over CAT and the knob edits
drive the same shadows, so the panel and a PC client stay consistent.

## 9. `ZED` — DSP memory dump (diagnostic)

`ZED<8 hex addr><2 hex len>;` reads `len` (clamped 1…24) bytes of DSP L2 at `addr` and replies
`ZED<2·len hex>;`. It routes the request through the poke channel and captures the DSP's reply in
an RX-ISR hook, so there is a short round-trip — pace successive `ZED` reads with a few ms gap.
It is meant for inspecting filter state/coefficients while debugging; an EQ client never needs it.

## 10. Reference host helper

**`eq16_gains.py`** (in the project working tree; not a separate example client here) wraps the
graphic verbs: `flat`, `set <band> <dB>`, a full 16-value `raw`, and `save`/`recall <slot>`. If
you are writing your own client, those few `ZE0`/`ZE1`/`ZE2`/`ZE3` lines are the whole protocol —
build the 32-hex payload from §3 and send it.

For the parametric verbs, **`eqpar_host.py`** wraps `ZE4`/`ZE5`/`ZE6` (and `ZED`): `ZE4` now sends
each band's 4-byte `{f0, qi, gi}` design params (quantizing real `Q`/`dB` to the radio's
`qi`/`gi` grid) and the radio designs the biquad; `ZE5`/`ZE6` save/recall the shared preset slots.
The raw-coefficient path (`{b0,b1,b2,na1,na2}` from `rbj.py`) now goes to **`ZE7`**, for DSP
validation only. *(If you maintain a local `eqpar_host.py` from before v2.0, update its `set_band`
to emit design-param `ZE4` and move any raw-coeff poke to `ZE7` — the old 20-byte `ZE4` payload no
longer parses.)*
