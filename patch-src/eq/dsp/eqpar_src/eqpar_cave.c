/* eqpar_cave.c -- FT-891 DSP MAIN->DSP design mailbox poll (parametric EQ).
 *
 * eqpar_poll() is called ONCE PER AUDIO BLOCK from the top of the cave dispatcher (cave_entry),
 * before the MODE branch -- i.e. BEFORE the eqpar kernel reads COEF in that same block.  So when a
 * request is pending it designs the biquad and writes all 5 coefficients of COEF[band] in-block,
 * and the kernel then reads a COMPLETE set: the coefficient-update torn-write race is eliminated at
 * the source (the kernel stability guard stays as belt-and-suspenders).  When idle it is a single
 * byte load + branch -- negligible per-block cost.
 *
 * MAILBOX (L2, little-endian), MAIN writes the 5 data bytes first, then sets flag last:
 *   MBX[0] = flag   (0 = idle; nonzero = request pending; eqpar_poll clears it to ack)
 *   MBX[1] = band   (0..2)
 *   MBX[2] = f0 low byte      } f0 in Hz, unsigned 16-bit  (100..3600; caller clamps)
 *   MBX[3] = f0 high byte     }
 *   MBX[4] = qi     (0..EQP_NQ-1 Q index)
 *   MBX[5] = gi     (0..EQP_NG-1 gain step; EQP_GZERO = 0 dB identity)
 * An out-of-range request is dropped (flag still ack'd), never written to COEF.
 *
 * NO static data: the three LUTs and the mailbox/COEF are reached via fixed L2 addresses baked into
 * the image (same cave-safe pattern as eq16u's GAINTAB), so this unit is DP-independent.
 * Addresses MUST match eq_eqdual_cave.py (EQLUT_ADDR / MBX_ADDR / PCOEF) and the baked LUT layout
 * from eqpar_design.py --emit-bin (INV2Q +0, AMP +28, AMPINV +352; NG=81 -> ±20 dB).
 */
#include "eqpar_design_def.h"

#define EQLUT        0x1183EC00u
#define LUT_INV2Q    ((const float *)(EQLUT + 0u))
#define LUT_AMP      ((const float *)(EQLUT + 28u))
#define LUT_AMPINV   ((const float *)(EQLUT + 28u + (unsigned)EQP_NG * 4u))  /* 352 at NG=81 */
#define MBX          ((volatile unsigned char *)0x1183EF00u)
#define COEF         ((volatile float *)0x1183E640u)   /* PCOEF: band-major 5 f32 per band */

void eqpar_poll(void)
{
    if (MBX[0]) {
        int band = MBX[1];
        int f0   = (int)MBX[2] | ((int)MBX[3] << 8);
        int qi   = MBX[4];
        int gi   = MBX[5];
        if (band < 3 && qi < EQP_NQ && gi < EQP_NG) {
            /* design straight into COEF[band] -- in-block, before the kernel reads it */
            eqpar_design(f0, qi, gi, (float *)(COEF + band * 5),
                         LUT_INV2Q, LUT_AMP, LUT_AMPINV);
        }
        MBX[0] = 0;   /* ack */
    }
}
