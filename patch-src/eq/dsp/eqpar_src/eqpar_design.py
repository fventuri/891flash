#!/usr/bin/env python3
"""FT-891 PARAMETRIC EQ — on-DSP coefficient DESIGN routine: reference model + verifier + LUT emitter.

Design decision (2026-12-23): **f0 is CONTINUOUS** (computed cos/sin), Q and gain are STEPPED (LUTs).
Because w0 = 2*pi*f0/Fs stays tiny over the audio band (f0<=~3.6 kHz, Fs=96 kHz -> w0<=0.236 rad), a
3-term Taylor gives float32-accurate cos/sin with NO range reduction:
    cos(x) ~ 1 - x^2/2 + x^4/24      (max err ~2.9e-7 over 100-3600 Hz)
    sin(x) ~ x - x^3/6 + x^5/120     (max err ~2.1e-8)
The genuinely transcendental gain term A=10^(g/40) stays a 49-entry LUT (gain is a stepped 0.5 dB knob),
and 1/(2Q) a 7-entry LUT (Q is a short list).  Runtime design:
    w0 = f0 * (2*pi/Fs);  cw = cos(w0);  sw = sin(w0)
    alpha = sw*INV2Q[q];  aA = alpha*AMP[g];  aiA = alpha*AMPINV[g]
    b0=1+aA; b2=1-aA; a0=1+aiA; a2=1-aiA; m2cw=-2*cw (= b1 = a1); inv=1/a0
    COEF = { b0*inv, m2cw*inv, b2*inv, -(m2cw*inv), -(a2*inv) }   # {b0,b1,b2,na1,na2}, na=-a
gain == 0 dB -> literal identity {1,0,0,0,0} (instant bit-exact passthrough, matches rbj.py).

GROUND TRUTH for the DSP C (eqpar_design.c) -- keep in step.  Run to verify vs rbj.py (double) over a
dense continuous-f0 sweep x all Q x all gain, check Jury stability (== kernel guard), and emit the LUTs.
Usage:  python3 eqpar_src/eqpar_design.py [--emit-c]
"""
import math, struct, sys
import rbj   # rbj.peaking(f0,Q,gain)->(b0,b1,b2,a1,a2) double; FS

FS = rbj.FS  # 96000.0
F0MIN, F0MAX = 100.0, 3600.0        # UI clamps f0 to this band (poly valid well past it)
K = 2.0 * math.pi / FS              # w0 = f0 * K

# ---------------- stepped grids for Q and gain (f0 is continuous) ----------------
QS = [0.5, 0.7, 1.0, 1.4, 2.0, 2.8, 4.0]                              # 7 Q values
GMIN, GSTEP, NG = -20.0, 0.5, 81                                      # -20..+20 dB @0.5 dB
GAINS = [GMIN + GSTEP*i for i in range(NG)]                           # index 24 == 0.0 dB (identity)
GZERO = GAINS.index(0.0)

def f32(x):  # round to IEEE single, as the C674x 'float' holds it
    return struct.unpack('<f', struct.pack('<f', float(x)))[0]

# ---------------- LUTs (float32), baked from the exact math ----------------
INV2Q  = [f32(1.0/(2.0*q)) for q in QS]
AMP    = [f32(10.0**(g/40.0)) for g in GAINS]
AMPINV = [f32(10.0**(-g/40.0)) for g in GAINS]
KF32   = f32(K)

def cpoly(x):        # float32 3-term cos, small-angle (no range reduction)
    x2 = f32(x*x)
    return f32(f32(1.0 - f32(x2*0.5)) + f32(f32(x2*x2) * f32(1.0/24.0)))

def spoly(x):        # float32 3-term sin, small-angle
    x2 = f32(x*x); x3 = f32(x2*x); x5 = f32(x3*x2)
    return f32(f32(x - f32(x3*f32(1.0/6.0))) + f32(x5*f32(1.0/120.0)))

def design(f0_hz, qi, gi):
    """Reproduce EXACTLY what the DSP C computes (float32, same op order).
    f0_hz: continuous frequency in Hz.  Returns (b0,b1,b2,na1,na2) float32."""
    if gi == GZERO:
        return (1.0, 0.0, 0.0, 0.0, 0.0)          # literal identity at 0 dB
    w0    = f32(f32(float(f0_hz)) * KF32)
    cw    = cpoly(w0); sw = spoly(w0)
    alpha = f32(sw * INV2Q[qi])
    aA    = f32(alpha * AMP[gi])
    aiA   = f32(alpha * AMPINV[gi])
    b0    = f32(1.0 + aA)
    b2    = f32(1.0 - aA)
    a0    = f32(1.0 + aiA)
    a2    = f32(1.0 - aiA)
    m2cw  = f32(-2.0 * cw)                         # = b1 = a1 (pre-normalize)
    inv   = f32(1.0 / a0)
    B0    = f32(b0   * inv)
    B1    = f32(m2cw * inv)
    B2    = f32(b2   * inv)
    NA1   = f32(-B1)
    NA2   = f32(-f32(a2 * inv))
    return (B0, B1, B2, NA1, NA2)

def jury_stable(na1, na2):
    # denom z^2 - na1 z - na2 : stable iff |na2|<1 AND |na1| < 1-na2  (== kernel EQPAR_COEF_GUARD)
    return (abs(na2) < 1.0) and (abs(na1) < 1.0 - na2)

def verify(f0_step=1.0):
    worst = 0.0; worst_at = None; unstable = 0; n = 0
    f = F0MIN
    while f <= F0MAX + 1e-9:
        for qi in range(len(QS)):
            for gi in range(NG):
                got = design(f, qi, gi)
                if gi == GZERO:
                    ref = (1.0, 0.0, 0.0, 0.0, 0.0)
                else:
                    b0,b1,b2,a1,a2 = rbj.peaking(f, QS[qi], GAINS[gi])
                    ref = (b0, b1, b2, -a1, -a2)
                for cg, cr in zip(got, ref):
                    e = abs(cg - cr)
                    if e > worst: worst, worst_at = e, (f, QS[qi], GAINS[gi])
                if not jury_stable(got[3], got[4]):
                    unstable += 1
                    if unstable <= 5:
                        print("  UNSTABLE @ f=%.1f Q=%.1f g=%+.1f -> na1=%.5f na2=%.5f"
                              % (f, QS[qi], GAINS[gi], got[3], got[4]))
                n += 1
        f += f0_step
    print("dense sweep: f0 %.0f..%.0f Hz @ %.1f Hz x %d Q x %d gain = %d points"
          % (F0MIN, F0MAX, f0_step, len(QS), NG, n))
    print("max |coef error| vs rbj.py (double): %.3e" % worst, end="")
    if worst_at:
        f,q,g = worst_at; print("  @ f=%.1f Q=%.1f g=%+.1f" % (f, q, g))
    print("Jury-unstable points (guard would trip): %d  (MUST be 0)" % unstable)
    print("f0: CONTINUOUS %.0f..%.0f Hz (cos/sin computed, 3-term poly)" % (F0MIN, F0MAX))
    print("Q grid: %s   gain grid: %+.1f..%+.1f @ %.1f dB (0dB=idx %d)" % (QS, GAINS[0], GAINS[-1], GSTEP, GZERO))
    ok = (worst < 1e-6) and (unstable == 0)
    print("\nRESULT: %s" % ("PASS" if ok else "FAIL"))
    return ok

def _flit(v):
    t = "%.9g" % v
    if "." not in t and "e" not in t and "E" not in t: t += ".0"
    return t + "f"

def _defines():
    return ("#define EQP_NQ %d\n#define EQP_NG %d\n#define EQP_GZERO %d\n"
            "#define EQP_F0MIN %.1ff\n#define EQP_F0MAX %.1ff\n"
            "#define EQP_W0K %.9gf   /* 2*pi/Fs : w0 = f0_hz * EQP_W0K */\n"
            % (len(QS), NG, GZERO, F0MIN, F0MAX, KF32))

def emit_c():   # eqpar_design_lut.h -- HOST: defines + the three LUT arrays
    def arr(name, vals, perline=6):
        s = "const float %s[%d] = {\n" % (name, len(vals))
        for i in range(0, len(vals), perline):
            s += "    " + ", ".join(_flit(v) for v in vals[i:i+perline]) + ",\n"
        return s + "};\n"
    print("/* eqpar_design LUTs -- generated by eqpar_design.py --emit-c; Fs=%.0f." % FS)
    print(" * f0 is CONTINUOUS (cos/sin computed in eqpar_design.c); only Q and gain are LUT'd. */")
    print(_defines())
    print(arr("EQP_INV2Q", INV2Q)); print(arr("EQP_AMP", AMP)); print(arr("EQP_AMPINV", AMPINV))

def emit_defines():   # eqpar_design_def.h -- HOST+CAVE: defines + prototype, NO arrays (no static data)
    print("/* eqpar_design constants + prototype -- generated by eqpar_design.py --emit-defines. */")
    print("#ifndef EQPAR_DESIGN_DEF_H\n#define EQPAR_DESIGN_DEF_H")
    print(_defines())
    print("void eqpar_design(int f0_hz, int qi, int gi, float *coef,")
    print("                  const float *inv2q, const float *amp, const float *ampinv);")
    print("#endif")

def emit_bin(path):   # LUT blob to bake in L2: INV2Q[NQ] ++ AMP[NG] ++ AMPINV[NG], float32 LE
    import struct as _s
    blob = b"".join(_s.pack("<f", v) for v in (list(INV2Q)+list(AMP)+list(AMPINV)))
    open(path, "wb").write(blob)
    o_inv2q = 0
    o_amp   = len(INV2Q)*4
    o_ampinv= (len(INV2Q)+len(AMP))*4
    sys.stderr.write("LUT blob %d B -> %s\n" % (len(blob), path))
    sys.stderr.write("  offsets (bytes): INV2Q +%d  AMP +%d  AMPINV +%d  (end +%d)\n"
                     % (o_inv2q, o_amp, o_ampinv, len(blob)))

if __name__ == "__main__":
    if "--emit-c" in sys.argv:
        emit_c()
    elif "--emit-defines" in sys.argv:
        emit_defines()
    elif "--emit-bin" in sys.argv:
        emit_bin(sys.argv[sys.argv.index("--emit-bin")+1])
    else:
        sys.exit(0 if verify() else 1)
