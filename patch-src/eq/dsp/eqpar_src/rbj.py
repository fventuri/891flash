#!/usr/bin/env python3
"""RBJ peaking-EQ biquad coefficients for the FT-891 3-band parametric cascade.

Transfer fn H(z) = (b0 + b1 z^-1 + b2 z^-2) / (1 + a1 z^-1 + a2 z^-2), normalized a0=1.
Kernel (transposed DF-II):  y = b0*x + s1; s1 = b1*x - a1*y + s2; s2 = b2*x - a2*y
So the DSP stores a1,a2 with their TRUE sign (the kernel subtracts a1*y, a2*y).

Fs is PINNED = 96.000 kHz (shared CS4270 LRCK, see eq_project_notes.md).
At gain=0 dB we emit identity {1,0,0,0,0} so the band drains to y=x bit-exact (clean flat).
"""
import math, struct

FS = 96000.0

def peaking(f0, Q, gain_db):
    """Return (b0,b1,b2,a1,a2) normalized (a0=1). Identity when |gain|<0.01 dB."""
    if abs(gain_db) < 0.01:
        return (1.0, 0.0, 0.0, 0.0, 0.0)
    A  = 10.0 ** (gain_db / 40.0)
    w0 = 2.0 * math.pi * f0 / FS
    cw = math.cos(w0)
    alpha = math.sin(w0) / (2.0 * Q)
    b0 =  1.0 + alpha * A
    b1 = -2.0 * cw
    b2 =  1.0 - alpha * A
    a0 =  1.0 + alpha / A
    a1 = -2.0 * cw
    a2 =  1.0 - alpha / A
    return (b0/a0, b1/a0, b2/a0, a1/a0, a2/a0)

def coeffs_le(f0, Q, gain_db):
    """20-byte little-endian float32 blob for poking into COEF[n], in the DSP's Direct-Form I
    convention (same as the 16-band eq16u kernel): {b0, b1, b2, na1, na2} where na1=-a1, na2=-a2,
    so the kernel accumulates  y = b0*x + b1*x1 + b2*x2 + na1*y1 + na2*y2  (all adds).
    Identity (0 dB) -> {1,0,0,0,0}."""
    b0, b1, b2, a1, a2 = peaking(f0, Q, gain_db)
    return struct.pack('<5f', b0, b1, b2, -a1, -a2)

def ze7_payload(band, f0, Q, gain_db):
    """ZE7 (raw-coeff live poke) CAT payload: '<band nibble><40 hex>' (no verb/terminator).
    ZE7 is the experimental raw-coefficient channel for DSP validation; the ordinary design-param
    path is ZE4 '<band><f0hi f0lo qi gi>' (the radio designs the RBJ biquad itself)."""
    return ('%X' % band) + coeffs_le(f0, Q, gain_db).hex()

if __name__ == '__main__':
    # Yaesu-style default 3-band layout: Low / Mid / High
    bands = [(200.0, 0.7, 0.0), (1000.0, 1.0, 0.0), (2800.0, 0.9, 0.0)]
    for i,(f,q,g) in enumerate(bands):
        c = peaking(f,q,g)
        print("band %d f0=%6.0f Q=%.2f %+5.1fdB  b0=%+.6f b1=%+.6f b2=%+.6f a1=%+.6f a2=%+.6f"
              % (i, f, q, g, *c))
    print("\nexample boost: band1 1000Hz Q1.0 +6dB ->")
    print("  ZE7 raw-coeff payload:", ze7_payload(1, 1000.0, 1.0, 6.0))
