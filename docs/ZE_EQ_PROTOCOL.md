# FT-891 RX Audio Equalizer — the `ZE` CAT command

A reference for client authors: how to drive the FT-891's **receive-audio equalizer** over CAT,
how the 16 graphic bands and their gains are encoded, how presets are stored, and what the
on-radio panel UI does with the same state.

This describes the firmware published as **`patches/ft891_eq.patch.json`** (MAIN + PANEL + DSP
targets). The equalizer can be driven two ways that share one set of state:

- **Over CAT** with the new **`ZE`** verb (this document), e.g. from a shack PC.
- **On the radio**, with no PC, from a panel overlay (`FAST`+`A/B`) — see
  [the on-radio UI](#8-the-on-radio-ui).

> **Receive only.** The EQ sits in the DSP's receive-audio path. It does **not** touch
> transmit audio, and it does **not** change the IF/roofing filters or the demodulator. With
> the EQ bypassed (the power-on default) the audio is bit-exact stock.

> **Installing — this patch owns the DSP.** It has a **DSP (`.dat`) target** that grows the
> boot table, so apply/flash it with a build of **`891flash` / `ft891patch` that supports DSP
> (`.dat`) patches** (v1.1.0 or newer). It **cannot be combined with the `ZS` scope patch** —
> both rewrite the DSP, and on MAIN they share the same CAT-parser and RX-ISR hooks. On MAIN it
> **requires the `keyhook_chain` patch** (a shared `0xCE82` dispatcher) and, through it, coexists
> with `bandupdown` — the two register as separate handlers and no longer fight over the key hook.
> It stacks cleanly with `voltmeter`, `quickdial` and other MAIN-only mods. The tools enforce this
> (`"requires": ["keyhook-chain"]`, `"conflicts": ["scope"]`).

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
  hex digits = 28 data bytes. `ZE1` (32 hex = 16 bytes) and `ZE4` (40 hex = 20 bytes) both fit.

## 2. Commands

| Command | Form | Reply | Purpose |
|---------|------|-------|---------|
| **`ZE0`** | `ZE0<m>;` | `ZE0;` | **Mode select.** `m` = `0` bypass (default) · `1` graphic · `2` parametric. `ZE00;` is the clean/safe bypass. |
| **`ZE1`** | `ZE1<32 hex>;` | `ZE1;` | **Set the 16 graphic-band gains** (16 signed `int8`, see §3). Auto-engages mode = graphic. |
| **`ZE2`** | `ZE2<slot 0-9>;` | `ZE2;` / `?;` | **Save** the live graphic gains to FRAM preset `slot`. Rejected (`?;`) unless mode = graphic. |
| **`ZE3`** | `ZE3<slot 0-9>;` | `ZE3;` | **Recall** FRAM graphic preset `slot` → live gains (and push to the DSP). Auto-engages graphic. |
| `ZE4` | `ZE4<n><40 hex>;` | `ZE4;` | *(experimental)* Set **parametric** band `n` (0–2) RBJ coefficients (§7). Auto-engages parametric. |
| `ZE5` | `ZE5<slot 0-9>;` | `ZE5;` / `?;` | *(experimental)* Save the live parametric coeffs to a parametric FRAM slot. Rejected unless mode = parametric. |
| `ZE6` | `ZE6<slot 0-9>;` | `ZE6;` | *(experimental)* Recall a parametric FRAM slot → coeffs. Auto-engages parametric. |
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

## 7. Parametric mode (experimental — parked)

The DSP image also carries a **3-band parametric** (RBJ peaking) cascade, selected with `ZE02;`
and configured per band with `ZE4`. It is **off by default and experimental**: on some receive
signals it can enter a (safe, recoverable, self-clamped) instability that is audible as a brief
buzz until you set `ZE00;`. It is included because it shares the DSP image, not because it is
finished — **leave it bypassed unless you know what it does.**

- `ZE4<n><40 hex>;` — band `n` (0,1,2), 20 bytes = five `float32` **little-endian**
  `{b0, b1, b2, na1, na2}` where `na1,na2` are the **pre-negated** denominator coefficients (the
  kernel adds rather than subtracts them). Compute them with `patch-src/eq/dsp/eqpar_src/rbj.py`
  (`peaking(f0, Q, gain_db)` at Fs = 96 kHz).
- `ZE5<slot>;` / `ZE6<slot>;` — save/recall the three bands to/from a separate set of 10
  parametric FRAM slots. `ZE5` is rejected (`?;`) unless mode = parametric. Empty slots seed to
  identity (transparent).

## 8. The on-radio UI

The MAIN + PANEL targets add a field-usable panel editor for the **graphic** EQ (no PC):

- **`FAST`+`A/B`** (hold `FAST`, then tap `A/B`) opens a 16-fader overlay on the **SCP** screen
  (it switches the panel to SCP automatically) and closes it again; `[C]` also exits.
- **MULTI** selects the band; the **VOLUME** knob is the fader for the selected band (absolute
  position with MIDI-style pickup, so it grabs the current value rather than jumping).
- **`[A]` = SAV**, **`[B]` = RCL** enter save/recall submodes; **MULTI** picks the slot (0–9) and
  **pressing MULTI** commits. These are the §4 FRAM presets, shared with `ZE2`/`ZE3`.
- **`FAST`+`V>M`** quick-recalls the next saved preset without opening the overlay.

A lone `A/B`, `V>M`, `[A]`, `[B]` or `[C]` press outside the overlay behaves 100% stock. Opening
the overlay forces graphic mode and restores the previous mode on exit. Live `ZE1` edits over CAT
and the knob edits drive the same gain shadow, so the panel bars and a PC client stay consistent.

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
