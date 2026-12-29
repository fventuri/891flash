/* eqpar_design.c -- FT-891 on-DSP PARAMETRIC-EQ coefficient design.
 *
 * Runs OFF the audio path (on a UI knob change), not per-sample.  Given a CONTINUOUS f0 (Hz) and the
 * stepped Q index and gain step, it computes the RBJ peaking biquad and writes the 5 float32
 * coefficients {b0,b1,b2,na1,na2} (na = -a; the kernel's Direct-Form-I convention) to coef[0..4].
 *
 * cos/sin of w0 are computed with 3-term small-angle polynomials -- w0 = 2*pi*f0/Fs stays <=0.236 rad
 * over the audio band, so NO range reduction is needed (max cos err ~2.9e-7).  The gain term
 * A=10^(g/40) and 1/(2Q) are the only LUTs; they are passed IN as pointers (inv2q[EQP_NQ],
 * amp[EQP_NG], ampinv[EQP_NG]) so this unit has NO static data -- same cave-safe pattern eq16u uses
 * (all tables via args; no DP-relative data).  Host build passes the arrays from eqpar_design_lut.h;
 * the cave passes the baked-blob absolute addresses.
 * Verified vs rbj.py over a dense continuous-f0 sweep: max |coef err| 7.4e-7, every point Jury-stable
 * so the kernel guard never trips.  Reference/spec + verifier: eqpar_src/eqpar_design.py.
 */
#include "eqpar_design_def.h"   /* EQP_NQ/NG/GZERO/W0K/F0MIN/F0MAX + prototype; NO arrays */

/* Reciprocal 1/a.  The cave has no RTS, so float '/' (which cl6x lowers to __c6xabi_divf) is
 * unavailable -- use the C674x RCPSP seed + 2 Newton-Raphson steps (full single precision, ~1 ULP).
 * The host build uses plain '/' (bit-exact vs the Python model). */
#ifdef EQP_CAVE
#include <c6x.h>
static float eqp_recip(float a) {
    float x = _rcpsp(a);
    x = x * (2.0f - a * x);
    x = x * (2.0f - a * x);
    return x;
}
#define EQP_RECIP(a) eqp_recip(a)
#else
#define EQP_RECIP(a) (1.0f / (a))
#endif

static float cpoly(float x) {          /* cos, small angle: 1 - x^2/2 + x^4/24 */
    float x2 = x * x;
    return 1.0f - x2 * 0.5f + (x2 * x2) * (1.0f / 24.0f);
}
static float spoly(float x) {          /* sin, small angle: x - x^3/6 + x^5/120 */
    float x2 = x * x, x3 = x2 * x, x5 = x3 * x2;
    return x - x3 * (1.0f / 6.0f) + x5 * (1.0f / 120.0f);
}

/* Write {b0,b1,b2,na1,na2} for (f0_hz, qi, gi) into coef[0..4].
 * f0_hz continuous (UI clamps to [EQP_F0MIN,EQP_F0MAX]); 0<=qi<EQP_NQ; 0<=gi<EQP_NG (caller clamps). */
void eqpar_design(int f0_hz, int qi, int gi, float *coef,
                  const float *inv2q, const float *amp, const float *ampinv)
{
    if (gi == EQP_GZERO) {                 /* 0 dB -> literal identity: instant bit-exact passthrough */
        coef[0] = 1.0f; coef[1] = 0.0f; coef[2] = 0.0f; coef[3] = 0.0f; coef[4] = 0.0f;
        return;
    }
    float w0    = (float)f0_hz * EQP_W0K;
    float cw    = cpoly(w0);
    float sw    = spoly(w0);
    float alpha = sw * inv2q[qi];
    float aA    = alpha * amp[gi];
    float aiA   = alpha * ampinv[gi];
    float b0    = 1.0f + aA;
    float b2    = 1.0f - aA;
    float a0    = 1.0f + aiA;
    float a2    = 1.0f - aiA;
    float m2cw  = -2.0f * cw;              /* = b1 = a1 (pre-normalize) */
    float inv   = EQP_RECIP(a0);
    float B1    = m2cw * inv;
    coef[0] = b0 * inv;                    /* b0  */
    coef[1] = B1;                          /* b1  */
    coef[2] = b2 * inv;                    /* b2  */
    coef[3] = -B1;                         /* na1 = -a1/a0 = -B1 */
    coef[4] = -(a2 * inv);                 /* na2 = -a2/a0 */
}
