#!/usr/bin/env python3
"""Regenerate eq16u.c : 16-band parallel-bandpass EQ with the 32-sample OUTER loop
UNROLLED (so each sample's 16-band inner loop compiles to its own SPLOOP and there is
NO backward branch -> no L1P re-fetch hang in the audio ISR).

Control: the 16 band gains arrive as signed int8 (0.25 dB/step) in gi8[] (poked live via
CAT ZE1).  The kernel converts them ONCE per ISR through a baked 256-entry float table
GAINTAB @0x1183D000:  GAINTAB[c+128] = 10^(c*0.25/20) - 1  (c=0 => 0 => flat).

MASTER-GAIN DECOMPOSITION: the 16 band codes are split into a broadband "master" (their
average) applied to the DRY path, plus per-band DEVIATIONS from that average on the
bandpasses.  meanc = round(avg(gi8)); master m = GAINTAB[meanc+128]+1 = 10^(mean_dB/20);
band gain g[b] = GAINTAB[clamp(gi8[b]-meanc)+128].  Output per sample:
    y = m*x + sum_b g[b]*BP_b(x)
So uniform settings (all bands equal) => every deviation 0 => clean broadband gain m
(all -32 dB = a real -32 dB cut; mute-capable), and the parallel-bandpass sum only ever
carries zero-mean SHAPE, where it is well-behaved.  All codes 0 => m=1, g=0 => flat.
Done entirely DSP-side from the same int8 codes, so MAIN / host / FRAM presets are unchanged.
See eq_project_notes.md "16-BAND EQ KERNEL".
Build: cl6x -mv6740 -O3 -mi100000 --symdebug:none -c eq16u.c  (-mi100000 kills DINT/RINT)."""
import os
NB, NS = 16, 32
GAINTAB = 0x1183d000

hdr = f'''/* 16-band parallel-bandpass EQ, OUTER SAMPLE LOOP UNROLLED. GENERATED. */
#define NB {NB}
#define NS {NS}
void eq16u(int * restrict buf,
           const float * restrict b0, const float * restrict b1,
           const float * restrict b2, const float * restrict na1,
           const float * restrict na2, const signed char * restrict gi8,
           float * restrict y1, float * restrict y2, float * restrict xh)
{{
    const volatile float * gt = (const volatile float *)0x{GAINTAB:08x}UL;
    float g[NB];
'''
# master = average of the 16 int8 codes (dry path); bands carry the deviation from it.
# All UNROLLED / straight-line (no loop, no backward branch -> no L1P re-fetch hang).
conv = (
    "    int gsum = " + "+".join(f"gi8[{b}]" for b in range(NB)) + ";\n"
    "    int meanc = (gsum >= 0) ? (gsum + 8) / 16 : (gsum - 8) / 16;  /* round to nearest code */\n"
    "    float m = gt[meanc + 128] + 1.0f;                            /* 10^(mean_dB/20), dry gain */\n"
)
for b in range(NB):
    conv += (f"    {{ int rc = gi8[{b}] - meanc;"
             f" rc = rc < -128 ? -128 : (rc > 127 ? 127 : rc);"
             f" g[{b}] = gt[rc + 128]; }}\n")

body = "    { float x1 = xh[0], x2 = xh[1];\n"
for n in range(NS):
    body += f'''    {{
        float x = (float)buf[{n}*2];
        float acc = m*x;          /* DRY path scaled by master gain (all codes 0 => m=1 => flat) */
        int b;
        #pragma MUST_ITERATE({NB},{NB},{NB})
        for (b = 0; b < NB; b++) {{
            float bp = b0[b]*x + b1[b]*x1 + b2[b]*x2 + na1[b]*y1[b] + na2[b]*y2[b];
            y2[b] = y1[b]; y1[b] = bp;
            acc += g[b]*bp;
        }}
        x2 = x1; x1 = x;
        buf[{n}*2] = (int)acc;
    }}
'''
body += "    xh[0] = x1; xh[1] = x2; }\n"
ftr = "}\n"
open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "eq16u.c"), "w").write(hdr+conv+body+ftr)
print("wrote eq16u.c")
