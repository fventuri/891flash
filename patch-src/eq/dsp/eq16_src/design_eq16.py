#!/usr/bin/env python3
"""Design the 16-band graphic-EQ bandpass filterbank for the FT-891 RX audio EQ.
Fs = 96.000 kHz (pinned). 16 constant-Q RBJ bandpass biquads (0 dB peak gain),
log-spaced centers over the useful comms-audio range. The DSP kernel computes
    y = x + sum_b gain[b] * BP_b(x)
so gain[b]=0 => flat; gain[b] = 10^(dB/20) - 1 for a per-band dB boost/cut.
Emits C/ASM-ready coefficient rows: b0,b1(=0),b2,na1,na2 (a's PRE-NEGATED)."""
import math, json, sys

FS   = 96000.0
NB   = 16
F_LO = 100.0      # Hz, lowest band center
F_HI = 3600.0     # Hz, highest band center (SSB roofing ~2.4-3k; AM ~7.5k)

# log-spaced centers
r = (F_HI / F_LO) ** (1.0 / (NB - 1))
fc = [F_LO * r**i for i in range(NB)]
# constant Q chosen so adjacent bands overlap near their -3 dB skirts:
# BW (octaves) ~ log2(r); RBJ uses Q = fc/BW_hz; pick Q from the geometric spacing.
Q = 1.0 / (r - 1.0/r)     # ~2.07 for r~1.27 (about 1/3-octave)

def bpf(f0, Fs, Q):
    """RBJ constant-0dB-peak bandpass, normalized by a0. Returns (b0,b1,b2,na1,na2)."""
    w0 = 2*math.pi*f0/Fs
    a  = math.sin(w0)/(2*Q)
    cw = math.cos(w0)
    a0 = 1 + a
    b0 =  a/a0
    b1 =  0.0
    b2 = -a/a0
    a1 = -2*cw/a0
    a2 = (1 - a)/a0
    return (b0, b1, b2, -a1, -a2)   # na1,na2 pre-negated for the all-add kernel

rows = [bpf(f, FS, Q) for f in fc]

# --- gain encoding: host sends signed int8 per band = round(dB*4) (0.25 dB/step, +-31.75 dB) ---
GAIN_STEP_DB = 0.25
def gain_table():
    """256 float32: index i (0..255) <- int8+128; value = 10^((i-128)*STEP/20) - 1 (so 0 => flat)."""
    return [10.0**(((i-128)*GAIN_STEP_DB)/20.0) - 1.0 for i in range(256)]

# stability + pole radius check
def poleR(na1, na2):
    a1, a2 = -na1, -na2
    # poles of z^2 + a1 z + a2
    disc = a1*a1 - 4*a2
    if disc >= 0:
        import math as m
        r1 = abs((-a1 + m.sqrt(disc))/2); r2 = abs((-a1 - m.sqrt(disc))/2)
        return max(r1, r2)
    return math.sqrt(a2)   # complex-conjugate magnitude = sqrt(a2)

if __name__ == "__main__":
    print(f"Fs={FS:.0f}  NB={NB}  ratio r={r:.4f} ({math.log2(r):.3f} oct/band)  Q={Q:.3f}")
    print(f"{'band':>4} {'fc(Hz)':>8} {'poleR':>7}   b0            b2            na1           na2")
    for i,(f,row) in enumerate(zip(fc,rows)):
        b0,b1,b2,na1,na2 = row
        print(f"{i:>4} {f:>8.1f} {poleR(na1,na2):>7.5f}   {b0:+.6e} {b2:+.6e} {na1:+.6e} {na2:+.6e}")
    if "--json" in sys.argv:
        json.dump({"fs":FS,"nb":NB,"fc":fc,"Q":Q,"rows":rows},
                  open("eq16_bands.json","w"), indent=1)
        print("wrote eq16_bands.json")
