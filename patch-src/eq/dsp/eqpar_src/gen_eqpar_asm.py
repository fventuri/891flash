#!/usr/bin/env python3
"""Generate eqpar.asm : HAND-WRITTEN C6x assembly for the 3-band serial peaking-biquad cascade.

Why hand-asm:  cl6x MISCOMPILES the unrolled serial-biquad IIR feedback whenever the feedback
state y1,y2 is carried in scalar registers across the 32x unroll -- at EVERY opt level, for ANY
non-zero feedback coeff (HW 2026-12-19: notch -> NaN silence even at -1 dB; identity OK because
its feedback coeffs are 0).  The float32 sim proves the math is stable to Q>=5, so it is purely a
codegen bug.  The memory-backed C fix is correct but too big to fit beside eq16u.  The proven
single-biquad HAND-ASM (eq_biquad_unrolled.py) keeps x1,x2,y1,y2 in registers A10..A13 across the
unroll and ran clean on HW -- the compiler's allocator/scheduler is the bug, not register state.

Structure: BAND-SEQUENTIAL.  Deinterleave is fused into the end bands via a float scratch `sig`:
  band 0 : buf (int32, stride 8 = L samples) --INTSP--> filter --> sig (float, stride 4)
  band 1 : sig (float) --> filter --> sig (float, in place)
  band 2 : sig (float) --> filter --SPTRUNC--> buf (int32, stride 8)
Each band reloads its 5 coeffs + 4 state into the SAME proven register set, so every band is a
copy of the cycle-verified single-biquad body.  Straight-line (only the final return branch) so
the audio ISR never re-fetches L1P mid-loop (loop-hang rule).

ABI (matches eq_eqdual_cave.py par_setup):  A4=buf, B4=c (COEF base, band b @ +b*20),
A6=st (STATE base, band b @ +b*16), return via B3.  Leaf: clobbers only scratch (A0-A28,B4,B5);
preserves B3/B14/B15.  sig scratch at a fixed free cave address (SIG_ADDR).

Register map (per band, identical to the proven single biquad, all datapath-1):
  A4  buf base (preserved)      B4 coeff base (preserved)     A6 state base (preserved)
  B5  sig base (loaded once)    A5 working in-ptr             A7 working out-ptr
  A16..A20 b0,b1,b2,na1,na2     A10..A13 x1,x2,y1,y2
  A0 int-in   A2 float x        A21..A25 products   A26,A27 accum   A28 int-out
"""
import os
NB, NS = 3, 32
SIG_ADDR = 0x1183E780          # MUST match eq_eqdual_cave.py SIG_ADDR
STRIDE_INT, STRIDE_FLT = 8, 4  # buf L samples every 8 B; sig floats every 4 B

# --- FEEDBACK-READ LATENCY MARGIN (2026-12-20 HW fix for the 12.5% deep-notch NaN) -------------
# HW evidence: even race-free (coeffs fully settled, state cleared, then engage) a deep low-freq
# notch (na1~1.87) diverges ~12.5% of cold starts -- band0's y-history overflows to NaN (x stays
# finite), then cascades downstream via `sig`.  Math is unconditionally stable (float32 sim: pole
# r=0.937, finite for every input), so it's a real-silicon feedback-read hazard the cycle-exact
# c6xsim can't see -- the SAME class that forced the y de-rotation (sim says y landed; HW reads it
# stale).  The tightest surviving coupling: next sample's na1*y1 (MPYSP P2, ~c2) reads Y1R only ~2
# cycles after the MV YNEW->Y1R that ends the prior sample.  FB_MARGIN inserts a multi-cycle NOP
# (ONE instruction word, so cheap) right after the Y-shift MVs, widening that gap to FB_MARGIN+2
# cycles so the feedback regs are unambiguously settled before the next sample reads them.  NOPs
# never change float results -> stays BIT-EXACT vs eqpar_golden (verify_eqpar still passes).
FB_MARGIN = int(os.environ.get("EQPAR_FB_MARGIN", "0"))   # extra NEW NOP word after Y MVs (0=off; proved
#   INEFFECTIVE on HW 2026-12-20: feedback regs were already settling fine -> the stale value is NOT a Y read)
# ACC_MARGIN widens the EXISTING accumulation-chain NOPs (s1->s3->y reuse A26, each read "just in time" at
#   ready+4).  A `NOP n` is ONE instruction word for any n, so enlarging them adds silicon margin for FREE
#   (zero code-size cost, bit-exact -- NOPs never change float results).  If the HW bug is a stale-accumulator
#   read (s3/y reading A26 one cycle early -> injects a large resonance-era value -> runaway to NaN), this cures
#   it.  Cycle budget is huge (block=333us ~152k cycles; a few NOPs/sample is nothing).
ACC_MARGIN = int(os.environ.get("EQPAR_ACC_MARGIN", "0"))  # +cycles on each chain gap (HW: NO effect -> 0)

# --- BLOCK-ENTRY NaN SCRUB (2026-12-20 GUARANTEED fix) ----------------------------------------
# Three schedule-margin theories (write-order, feedback-read, accumulator-read) all FAILED on HW:
# the race-free NaN rate stayed ~10-15% no matter the margin, and it's input-dependent so not even
# cleanly measurable across time.  Root cause stays unknown (math is unconditionally stable; sim is
# bit-exact so blind to it), but the SYMPTOM is well-defined: band0's y-history overflows to a STICKY
# nan (0x7FFFFFFF) that na*nan keeps alive forever -> permanent silence until MODE=0 or a state clear.
# SCRUB makes it SELF-HEALING: at each band's entry, after loading {x1,x2,y1,y2} from state, if any is
# inf/nan (exponent field == 0xFF) zero it.  A divergence then costs at most ONE 0.33ms block (a faint
# click) instead of permanent silence, and CANNOT persist.  Cheap (~3 words/reg) and bit-exact for
# finite state (the scrub is a no-op on normal values, so flat/golden are unchanged).  EXPMASK reg (A9)
# holds 0x7F800000, loaded once at kernel entry; A3 is scratch.
SCRUB = os.environ.get("EQPAR_SCRUB", "0") == "1"   # LEGACY block-entry inf/nan self-heal. DEFAULT-OFF as of
#   2026-12-23: now DEAD CODE given EQPAR_COEF_GUARD. The runaway (the only inf/nan source) is prevented at
#   the source by the guard; torn O(1) b-coeffs can't overflow to inf; state is zero-initialized -> nothing
#   produces inf/nan anymore. HW-proven: guard-only (scrub OFF + clamp OFF) = 0/90 sustained runaways. Kept
#   as an optional belt-and-suspenders knob only; not built into the ship image. (Old proven scrub image was
#   AH065_V0205_eqdual_scrub.dat 0x00ba06e3.)  EXPMASK reg (A9)=0x7F800000 loaded at entry; A3 scratch.
EXPMASK_REG = "A9"          # holds 0x7F800000 across all bands (untouched by the per-sample body)

# --- PER-SAMPLE RUNAWAY CLAMP (2026-12-20 the real cure) --------------------------------------
# HW with the block-entry scrub: no permanent silence, BUT per-sample dumps showed band y
# transiently EXPLODING geometrically (x1.87/sample) to 1e20..1e37 over a few blocks before the
# scrub caught the inf/nan -- i.e. an intermittent effective-pole>1 runaway (root cause still
# unknown; math pole=0.937, sim bit-exact so blind).  Those bursts = audible clicks.  CLAMP kills
# the runaway AT THE SAMPLE: right after y is computed, if |y| exceeds ~2^25 (4x full-scale, far
# above any legit peaking-filter output, which only attenuates) zero it -- so a runaway can grow at
# most one sample before being reset, and BOTH the stored history and the audio output see the
# clamped value.  No inf, no nan, no multi-block burst -> no click.  Bit-exact for normal audio
# (the clamp is a no-op on |y|<=2^25).  Needs two const regs: A9=0x7F800000 (exp mask) and
# A8=limit exponent; A1 is the scratch/predicate (A1 is a valid C6x predicate reg, A3 is not).
CLAMP = os.environ.get("EQPAR_CLAMP", "0") == "1"   # DEFAULT-OFF: per-sample clamp PREVENTS runaway (Option B,
#   the click-free fix) BUT at stride>1 cannot HEAL a lodged nan (ping-pong between y1/y2 -> only stride 1
#   heals), and per-sample all-3-bands overflows the 16KB window by ~768B so it needs the PARAM/GAINTAB
#   relocation.  Stride-4 build AH065_V0205_eqdual_clamp.dat (0x00ba52da) STUCK nan on HW -> do NOT ship alone.
#   When doing Option B: EQPAR_CLAMP=1 EQPAR_CLAMP_STRIDE=1 (+ relocation), and LOWER the threshold to ~2^31.
CLAMP_LIMBITS = "A8"        # holds the exponent-field threshold; CMPGTU(expfield, this) catches |y|>=2^CLAMP_EXP.
# EQPAR_CLAMP_EXP = K: trigger when |y| >= 2^K.  LIMBITS = ((K-1+127) << 23) is the biased-exponent field of
#   2^(K-1); CMPGTU(field_of_y, LIMBITS) is true exactly when y's exponent field > that, i.e. |y| >= 2^K.
# Option B default K=31 (~2.1e9): Franco's demod-audio buffer is int32 but post-AF-gain samples sit far below
#   int32 full-scale (24-bit CS4270 DAC => legit |sample| <~ 2^23; +31 dB max boost => <~ 2^28), so 2^31 keeps
#   ~8x headroom above the loudest legit output yet is FAR below any runaway (HW-observed 1e19..1e37 = 2^63+;
#   a -6 dB runaway plateaued ~2^37 under the old 2^40 threshold, so lowering to 2^31 catches it earlier =>
#   shorter tick).  Raise K (e.g. 33) if a loud boosted signal ever clicks; lower it for a tighter catch.
CLAMP_EXP = int(os.environ.get("EQPAR_CLAMP_EXP", "31"))
CLAMP_LIMVAL = ((CLAMP_EXP - 1 + 127) & 0xFF) << 23   # exponent-field of 2^(K-1)
# CLAMP_STRIDE: check every Nth sample (not every one) so all 3 bands' clamps fit the code window
# DSP-only (no data relocation).  Runaway grows x1.87/sample, so stride 4 still catches it at <=2^27
# (nowhere near inf) -> no NaN ever; the only cost is a slightly longer worst-case tick.  1 = every
# sample (needs the relocation build).  Clamp fires on samples where i % stride == stride-1, which
# includes sample NS-1 so the SAVED state is always clamped.
CLAMP_STRIDE = int(os.environ.get("EQPAR_CLAMP_STRIDE", "4"))
# CLAMP_PASSTHRU (2026-12-21): on a runaway, substitute the band's DRY input (cx) for y instead of 0.
# A sustained instability then degrades the band to clean unity passthrough (temporary loss of its notch)
# rather than a zero-gate sawtooth or a railed buzz.  Default ON for the per-sample (Option B) build.
CLAMP_PASSTHRU = os.environ.get("EQPAR_CLAMP_PASSTHRU", "1") == "1"

# --- PER-SAMPLE DEBUG CAPTURE (2026-12-23 diagnostic build; see PARAMETRIC_EQ_STABILITY.md 7) ---
# Instruments BAND 0 only.  Each sample, after y is final, store {y, na1*y1, na2*y2} (the whole
# feedback path) to a capture buffer in free L2 (0x1183FE60.., ZED-readable, above the vars record).
# A FREEZE latch holds the FIRST block whose |y| crosses 2^DBG_EXP (the runaway onset) so it can be
# ZED-dumped after the fact.  Offline (analyze_capture.py) recomputes na1*y[i-1], na2*y[i-2] from the
# logged y[] and compares to the logged HW products -> the first mismatch is where HW arithmetic
# deviates from na*y, and y there is the amplitude threshold.  Default OFF -> production is untouched
# and stays bit-exact to golden (verify_eqpar.py still passes with EQPAR_DEBUG=1, all bands real).
# Capture stores never alter a filter register (own buffer, own regs B7/A2/A3) -> no math change.
# --- COEFFICIENT-UPDATE TORN-WRITE GUARD (2026-12-23 THE FIX; see PARAMETRIC_EQ_STABILITY.md 0) ----
# HW-proven root cause of the MODE=2 runaway: a band's 5 coeffs land in live COEF memory non-atomically
# (the in-DSP mailbox designer for a knob/ZE4 edit, or a raw ZE7 poke) while the DSP reloads them EVERY
# block, so a block boundary can read a torn set
# {na1_new, na2_old}.  When na2_old ~ 0 (from a flat/identity prior) and na1 > 1 (every peaking cut),
# that transient is a first-order section with pole na1 > 1 -> geometric divergence for that block.
# GUARD: each block, per band, after loading {b0,b1,b2,na1,na2}, test the denominator z^2 - na1 z - na2
# for stability (Jury):  |na2| < 1  AND  |na1| < 1 - na2 .  If it FAILS (a torn/unstable set), zero na1
# and na2 for THIS block -> FIR -> unconditionally stable; the next block reads the fully-landed set.
# Bit-exact to golden whenever coeffs are valid (guard passes -> na1,na2 unchanged), so verify_eqpar
# still passes; robust to ANY writer; costs ~1 inaudible block during a coefficient change.  Default ON.
COEF_GUARD = os.environ.get("EQPAR_COEF_GUARD", "1") == "1"

DEBUG   = os.environ.get("EQPAR_DEBUG") == "1"
DBG_EXP = int(os.environ.get("EQPAR_DBG_EXP", "23"))      # freeze when band0 |y| >= 2^DBG_EXP (~8.4e6)
DBG_LIMVAL = ((DBG_EXP - 1 + 127) & 0xFF) << 23           # exponent-field of 2^(DBG_EXP-1), for CMPGTU
CAP_FROZEN = 0x1183FE60     # 1 word: 0=still capturing, 1=frozen (buffer holds the onset block)
CAP_BLKCTR = 0x1183FE64     # 1 word: band-0 invocation counter (liveness / block id)
CAP_DATA   = 0x1183FE68     # 32 * {y, na1*y1, na2*y2} f32 = 384 B -> ends 0x1183FFE8 (< 0x11840000)
DBG_THRREG = "A8"           # holds DBG_LIMVAL across bands (CLAMP is off in a debug build, so A8 free)

# Rotating register banks for the x/y history -- 3 slots each, indexed by sample number mod 3.
# This REPLACES the 4 per-sample state-shift MVs (x2=x1,x1=x,y2=y1,y1=y) with implicit rotation:
# sample i loads x[i] into XR[i%3] and writes y[i] into YR[i%3]; it reads x1=XR[(i-1)%3],
# x2=XR[(i-2)%3], y1=YR[(i-1)%3], y2=YR[(i-2)%3].  A slot is only reused 3 samples later, after its
# value is dead -> no MV, no clobber.  Saves 4 instruction words/sample (checked bit-exact vs golden).
XR = ("A10", "A11", "A14")             # x-history: ROTATED. x is written EARLY (INTSP/LDW) and read early
#   next sample -> a full sample of margin, so the rotation never races; and it is FEEDFORWARD (FIR), so
#   even a wrong x1/x2 stays bounded.  Keeping it rotated saves 2 MV/sample.
Y1R, Y2R, YNEW = "A12", "A13", "A15"   # y-history: DE-ROTATED fixed regs + explicit MV shift.  y is written
#   LATE (final ADDSP, 4-cycle latency) yet read EARLY next sample (P2/P3 feedback) -> the || tightening
#   shrank that gap below the ADDSP latency, so rotating y read a STALE value on HW (sim modelled it as
#   landed -> bit-exact in sim but UNSTABLE feedback on HW: NaN silence for resonant poles).  Fixed regs
#   written by 1-cycle MVs settle immediately, so next sample's feedback reads the correct y1,y2.

def band_body(b):
    """Emit the 32-sample unrolled biquad for band b.  in/out sources picked by band position.

    DELAY-SLOT-TIGHTENED + REGISTER-ROTATED schedule (fits the kernel in-window).  Correctness
    guard: every change is checked BIT-EXACT vs eqpar_golden.asm by eqpar_src/verify_eqpar.py
    (same C6x sim) -- the accumulation ORDER is kept identical to golden so float rounding matches.

    Per-sample critical path: x -> b0*x -> s1 -> s3 -> y, with the 4 feedback products folded into
    its delay slots.  Accumulation (MUST match golden): s1=b0x+b1x1 ; s2=b2x2+na1y1 ; s3=s1+s2 ;
    y=s3+na2y2.  State history is rotated through XR[]/YR[] (no MVs); the final ADDSP writes y
    straight into YR[i%3], and LDW/INTSP writes x straight into XR[i%3].  Pointers auto-advance via
    post-increment addressing (no ADDs).  Functional units per packet kept distinct (M1 mult; L1/S1
    adds+INTSP/SPTRUNC; D1 load/store) -- cl6x rejects any resource conflict.
    Regs: A0 int-in, A16..A20 b0,b1,b2,na1,na2, A21..A25 products, A26/A27 accum, A28 int-out,
          A5 in-ptr, A7 out-ptr, XR/YR history banks.
    """
    o4 = b * 5            # coeff word index (b*20 / 4)
    s4 = b * 4            # state word index (b*16 / 4)
    int_in  = (b == 0)
    int_out = (b == NB - 1)
    L = [f"; ---- band {b} ----"]
    # load coeffs -> A16..A20 ; state {x1,x2,y1,y2} -> the slots sample 0 will read as history:
    #   x1 = XR[(0-1)%3]=XR[2], x2 = XR[(0-2)%3]=XR[1], y1 = YR[2], y2 = YR[1]  (XR[0]/YR[0] fresh).
    for i, r in enumerate(("A16","A17","A18","A19","A20")):
        L.append(f"\tLDW\t.D2T1\t*+B4({(o4+i)*4}), {r}")
    for i, r in enumerate((XR[2], XR[1], Y1R, Y2R)):         # x1,x2 -> rotated slots; y1,y2 -> fixed regs
        L.append(f"\tLDW\t.D1T1\t*+A6({(s4+i)*4}), {r}")
    L.append("\tNOP\t4")
    if SCRUB:
        # self-heal: zero any state reg that came back inf/nan (exp field all ones), before sample 0
        # reads it.  AND isolates the exponent, CMPEQ tests ==0x7F800000, predicated MVK zeros it.
        for r in (XR[2], XR[1], Y1R, Y2R):                   # x1,x2,y1,y2
            L += [f"\tAND\t.L1\t{r}, {EXPMASK_REG}, A1",      # A1 = exponent bits of r (A1 = valid predicate reg)
                  f"\tCMPEQ\t.L1\tA1, {EXPMASK_REG}, A1",     # A1 = (exp all ones -> inf/nan)
                  f"\t[A1]\tMVK\t.S1\t0, {r}"]                # zero r iff it was inf/nan
        L.append("\tNOP\t1")                                 # let the last scrub settle before sample 0
    if COEF_GUARD:
        # torn-coefficient guard: stable iff |na2|<1 AND |na1| < 1-na2 ; else zero na1,na2 (FIR) this block.
        # consts: A1=0x3F800000 (=1.0 float, also the bit-threshold for |x|<1); A2=0x7FFFFFFF (abs mask);
        # A3=0x80000000 (sign bit).  Scratch A0/A5/A7/A8 are free here (set as pointers only AFTER this).
        L += ["\tMVKL\t.S1\t0x3F800000, A1", "\tMVKH\t.S1\t0x3F800000, A1",
              "\tMVKL\t.S1\t0x7FFFFFFF, A2", "\tMVKH\t.S1\t0x7FFFFFFF, A2",
              "\tMVKL\t.S1\t0x00000000, A3", "\tMVKH\t.S1\t0x80000000, A3",
              "\tXOR\t.L1\tA20, A3, A5",                       # A5 = -na2 (flip sign bit)
              "\tADDSP\t.L1\tA1, A5, A5",                      # A5 = 1.0 + (-na2) = 1 - na2 = lim  (+4)
              "\tAND\t.L1\tA19, A2, A7",                       # A7 = |na1| bits
              "\tAND\t.L1\tA20, A2, A3",                       # A3 = |na2| bits (reuse A3; NOT A8 which is DBG_THRREG)
              "\tNOP\t3",                                      # lim (A5) settles (ADDSP 4-cyc)
              "\tCMPGTU\t.L1\tA1, A3, A0",                     # A0 = (|na2| < 1.0)
              "\tCMPGTU\t.L1\tA5, A7, A1",                     # A1 = (|na1| < lim)
              "\tAND\t.L1\tA0, A1, A0",                        # A0 = stable (both hold)
              "\t[!A0]\tMVK\t.S1\t0, A19",                     # torn/unstable -> na1 = 0
              "\t[!A0]\tMVK\t.S1\t0, A20",                     #               -> na2 = 0 (FIR, stable)
              "\tNOP\t1"]                                      # let na1/na2 settle before sample 0
    # working pointers (post-increment from here)
    if int_in:            # in = buf (A4), out = sig (B5)
        L += ["\tMV\t.L1\tA4, A5", "\tMV\t.L1X\tB5, A7"]
    elif int_out:         # in = sig (B5), out = buf (A4)
        L += ["\tMV\t.L1X\tB5, A5", "\tMV\t.L1\tA4, A7"]
    else:                 # in = out = sig (B5)
        L += ["\tMV\t.L1X\tB5, A5", "\tMV\t.L1X\tB5, A7"]
    nin  = (STRIDE_INT if int_in  else STRIDE_FLT) // 4       # LDW post-increment, words
    nout = (STRIDE_INT if int_out else STRIDE_FLT) // 4       # STW post-increment, words

    if DEBUG and b == 0:
        # capture init: blkctr++ (liveness) ; A2 = (not frozen = capture enabled) ; B7 = capture ptr ;
        # A3 = per-block trigger accumulator (OR of |y|>=2^DBG_EXP).  A8=threshold, A9=exp mask (set @entry).
        L += [f"\tMVKL\t.S1\t{CAP_BLKCTR:#010x}, A3", f"\tMVKH\t.S1\t{CAP_BLKCTR:#010x}, A3",
              "\tLDW\t.D1T1\t*A3, A1", "\tNOP\t4",
              "\tADD\t.L1\t1, A1, A1",
              "\tSTW\t.D1T1\tA1, *A3",
              f"\tMVKL\t.S1\t{CAP_FROZEN:#010x}, A3", f"\tMVKH\t.S1\t{CAP_FROZEN:#010x}, A3",
              "\tLDW\t.D1T1\t*A3, A1", "\tNOP\t4",
              "\tCMPEQ\t.L1\t0, A1, A2",                                   # A2 = capture-enabled (FROZEN==0)
              f"\tMVKL\t.S2\t{CAP_DATA:#010x}, B7", f"\tMVKH\t.S2\t{CAP_DATA:#010x}, B7",
              "\tMVK\t.S1\t0, A3"]                                         # A3 = trigger accumulator

    for i in range(NS):
        cx, x1, x2 = XR[i % 3], XR[(i-1) % 3], XR[(i-2) % 3]
        y1, y2 = Y1R, Y2R                       # de-rotated: feedback always from the fixed state regs
        ld = "A0" if int_in else cx             # int-in loads A0 (INTSP->cx); float-in loads cx direct
        # --- load x (D1, post-inc) || the 4 feedback products (M1), which need only history regs ---
        L += [f"\tLDW\t.D1T1\t*A5++[{nin}], {ld}",  # P0  load x[i]                 (readable +5)
              f"||\tMPYSP\t.M1\tA17, {x1}, A22"]     #      b1*x1
        L += [f"\tMPYSP\t.M1\tA18, {x2}, A23"]      # P1  b2*x2
        L += [f"\tMPYSP\t.M1\tA19, {y1}, A24"]      # P2  na1*y1
        L += [f"\tMPYSP\t.M1\tA20, {y2}, A25"]      # P3  na2*y2
        if int_in:
            # band0: int A0 (ready +5) -> float cx (INTSP); b0*x waits for cx float (ready +4).
            L += ["\tNOP\t1",                            # P4
                  f"\tINTSP\t.L1\tA0, {cx}",             # P5  x float               (readable +4)
                  "\tADDSP\t.S1\tA23, A24, A27",         # P6  s2 = b2x2 + na1y1
                  f"\tNOP\t{2+ACC_MARGIN}",              # P7  (widened: margin on A21 read by s1)
                  f"\tMPYSP\t.M1\tA16, {cx}, A21",       # P8  b0*x                  (readable +4)
                  f"\tNOP\t{3+ACC_MARGIN}"]              # P9  wait for A21 (widened)
        else:
            # band1/2: cx already float (ready +5); b0*x once it lands.
            L += ["\tNOP\t1",                            # P4
                  f"\tMPYSP\t.M1\tA16, {cx}, A21",       # P5  b0*x                  (readable +4)
                  "\tADDSP\t.S1\tA23, A24, A27",         # P6  s2 = b2x2 + na1y1
                  f"\tNOP\t{2+ACC_MARGIN}"]              # P7  wait for A21 (widened)
        # --- accumulate in GOLDEN order; the final ADDSP writes y straight into YR[i%3] (no MV) ---
        L += ["\tADDSP\t.L1\tA21, A22, A26",     # s1 = b0x + b1x1
              f"\tNOP\t{3+ACC_MARGIN}",          # s3 reads A26 (widened: stale-accumulator guard)
              "\tADDSP\t.L1\tA26, A27, A26",     # s3 = s1 + s2
              f"\tNOP\t{3+ACC_MARGIN}",          # y reads A26 (widened)
              f"\tADDSP\t.L1\tA26, A25, {YNEW}", # y  = s3 + na2y2 -> YNEW temp       (readable +4)
              f"\tNOP\t{3+ACC_MARGIN}"]          # output reads YNEW (widened)
        if CLAMP and (i % CLAMP_STRIDE == CLAMP_STRIDE - 1):
            # runaway guard: if |y| >= 2^CLAMP_EXP, replace y BEFORE it is stored to history or output.
            # 2026-12-21 HW finding: the runaway is a SUSTAINED input-driven instability that PLATEAUS at
            # ~2^31 (int/float saturation), NOT a one-time lodged nan -- so (a) the threshold must sit BELOW
            # that plateau to engage at all (2^31 missed it -> railed buzz), and (b) zeroing y only yields a
            # loud sawtooth because the unstable pole re-pumps it every sample.  PASSTHRU replaces y with the
            # DRY band input (cx) instead of 0, so a runaway band cleanly degrades to unity passthrough (loses
            # its notch for that sample, no buzz/gate) rather than railing.  Scrub still heals any true inf/nan.
            action = (f"\t[A1]\tMV\t.S1\t{cx}, {YNEW}" if CLAMP_PASSTHRU   # y <- dry input (clean bypass)
                      else f"\t[A1]\tMVK\t.S1\t0, {YNEW}")                 # y <- 0 (gate)
            L += [f"\tAND\t.L1\t{YNEW}, {EXPMASK_REG}, A1",      # A1 = exponent field of y
                  f"\tCMPGTU\t.L1\tA1, {CLAMP_LIMBITS}, A1",     # A1 = (|y| >= 2^CLAMP_EXP)
                  action]                                        # replace y iff runaway (no-op on real audio)
        # --- output (out-ptr auto-advances); YNEW holds y[i] ---
        if int_out:
            L += [f"\tSPTRUNC\t.L1\t{YNEW}, A28", # float y -> int                   (readable +4)
                  f"\tNOP\t{3+ACC_MARGIN}",
                  f"\tSTW\t.D1T1\tA28, *A7++[{nout}]"]
        else:
            L += [f"\tSTW\t.D1T1\t{YNEW}, *A7++[{nout}]"]  # store float y to sig
        # --- explicit Y-state shift (fixed regs): y2 <- old y1 ; y1 <- y[i].  Two 1-cycle MVs; the first
        #     reads Y1R BEFORE the second overwrites it.  YNEW is already landed (consumed by the output
        #     above).  Next sample's feedback reads these settled regs -> no cross-sample ADDSP race. ---
        if DEBUG and b == 0:
            # v3 capture: log {y, na1-register (A19), na2-register (A20)} -- the actual coefficient
            # register contents at the feedback multiply.  If A20==0 the fault is the na2 LOAD/register;
            # if A20==memory-na2 but na2*y2 was 0 the fault is the MPYSP.  (y2 was proven correct in v2.)
            L += [f"\t[A2]\tSTW\t.D2T1\t{YNEW}, *B7++[1]",       # y[i]
                  "\t[A2]\tSTW\t.D2T1\tA19, *B7++[1]",           # na1 coefficient register (expect mem na1)
                  "\t[A2]\tSTW\t.D2T1\tA20, *B7++[1]",           # na2 coefficient register (expect mem na2)
                  f"\tAND\t.L1\t{YNEW}, {EXPMASK_REG}, A1",      # A1 = exp field of y
                  f"\tCMPGTU\t.L1\tA1, {DBG_THRREG}, A1",        # A1 = (|y| >= 2^DBG_EXP)
                  "\tOR\t.L1\tA3, A1, A3"]                       # accumulate trigger
        L += [f"\tMV\t.S1\t{Y1R}, {Y2R}",
              f"\tMV\t.S1\t{YNEW}, {Y1R}"]
        if FB_MARGIN and i != NS - 1:        # settle Y1R/Y2R before next sample's P2/P3 feedback reads
            L.append(f"\tNOP\t{FB_MARGIN}")   # (not after sample 31 -- state is stored next, no read)
    if DEBUG and b == 0:
        # freeze the capture buffer on the FIRST block that triggered (A3 != 0); idempotent if already
        # frozen (buffer was preserved because A2 gated the stores off).  Latches the runaway onset.
        L += ["\tCMPEQ\t.L1\t0, A3, A1",                                  # A1 = no-trigger-this-block
              f"\tMVKL\t.S1\t{CAP_FROZEN:#010x}, A3", f"\tMVKH\t.S1\t{CAP_FROZEN:#010x}, A3",
              "\t[!A1]\tMVK\t.S1\t1, A0",
              "\t[!A1]\tSTW\t.D1T1\tA0, *A3"]
    # store state back: x1=x[31]=XR[31%3], x2=x[30]=XR[30%3]; y1=y[31]=Y1R, y2=y[30]=Y2R (after sample-31 MVs)
    for i, r in enumerate((XR[31 % 3], XR[30 % 3], Y1R, Y2R)):  # x1,x2,y1,y2
        L.append(f"\tSTW\t.D1T1\t{r}, *+A6({(s4+i)*4})")
    L.append("\tNOP\t4")
    return L

def passthru_body(b):
    """DIAGNOSTIC: same 3-band plumbing (buf<->sig, INTSP/SPTRUNC, strides, SIG_ADDR) but NO
    biquad arithmetic -- just copy the sample through.  Identity coeffs would make the real
    kernel do exactly this, so if THIS plays and the real kernel doesn't, the bug is the math.
    Fully unrolled (no backward branch -> L1P-safe), like the real kernel.
    Regs used: A0 int-in, A2 float, A28 int-out, A5 in-ptr, A7 out-ptr, B5 sig base."""
    int_in, int_out = (b == 0), (b == NB - 1)
    L = [f"; ---- band {b} PASSTHROUGH ----"]
    if int_in:            L += ["\tMV\t.L1\tA4, A5",  "\tMV\t.L1X\tB5, A7"]   # buf -> sig
    elif int_out:         L += ["\tMV\t.L1X\tB5, A5", "\tMV\t.L1\tA4, A7"]    # sig -> buf
    else:                 L += ["\tMV\t.L1X\tB5, A5", "\tMV\t.L1X\tB5, A7"]   # sig -> sig
    nin  = (STRIDE_INT if int_in  else STRIDE_FLT) // 4
    nout = (STRIDE_INT if int_out else STRIDE_FLT) // 4
    for i in range(NS):
        if int_in:
            L += [f"\tLDW\t.D1T1\t*A5++[{nin}], A0", "\tNOP\t4",
                  "\tINTSP\t.L1\tA0, A2", "\tNOP\t3"]
            src = "A2"
        else:
            L += [f"\tLDW\t.D1T1\t*A5++[{nin}], A2", "\tNOP\t4"]
            src = "A2"
        if int_out:
            L += [f"\tSPTRUNC\t.L1\t{src}, A28", "\tNOP\t3",
                  f"\tSTW\t.D1T1\tA28, *A7++[{nout}]"]
        else:
            L += [f"\tSTW\t.D1T1\t{src}, *A7++[{nout}]"]
    return L

def asm():
    # EQPAR_PASSTHRU=1          -> all bands passthrough (plumbing test).
    # EQPAR_REAL_BANDS="0"      -> only band 0 does the real biquad, others passthrough (bisection).
    #   (e.g. "0", "0,1", "0,1,2"); default (unset, no PASSTHRU) = all bands real (production).
    passthru = os.environ.get("EQPAR_PASSTHRU") == "1"
    rb = os.environ.get("EQPAR_REAL_BANDS")
    if passthru:                 real = set()
    elif rb is not None:         real = {int(x) for x in rb.split(",") if x != ""}
    else:                        real = set(range(NB))
    L = ["\t.global\teqpar", "\t.sect\t\".text\"", "eqpar:",
         f"\tMVKL\t.S2\t{SIG_ADDR:#010x}, B5", f"\tMVKH\t.S2\t{SIG_ADDR:#010x}, B5", "\tNOP\t1"]
    if SCRUB or CLAMP or DEBUG:                 # EXPMASK = 0x7F800000 (held in A9 across all bands)
        L += [f"\tMVKL\t.S1\t0x7F800000, {EXPMASK_REG}", f"\tMVKH\t.S1\t0x7F800000, {EXPMASK_REG}", "\tNOP\t1"]
    if CLAMP:                                   # CLAMP_LIMBITS held in A8 = exponent-field threshold for 2^CLAMP_EXP
        L += [f"\tMVKL\t.S1\t{CLAMP_LIMVAL:#010x}, {CLAMP_LIMBITS}", f"\tMVKH\t.S1\t{CLAMP_LIMVAL:#010x}, {CLAMP_LIMBITS}", "\tNOP\t1"]
    if DEBUG and not CLAMP:                     # DBG threshold held in A8 (exponent-field of 2^(DBG_EXP-1))
        L += [f"\tMVKL\t.S1\t{DBG_LIMVAL:#010x}, {DBG_THRREG}", f"\tMVKH\t.S1\t{DBG_LIMVAL:#010x}, {DBG_THRREG}", "\tNOP\t1"]
    if real != set(range(NB)):
        L.insert(1, "; *** DIAGNOSTIC build: real biquad bands = %s (others passthrough) ***" % sorted(real))
    for b in range(NB):
        L += band_body(b) if b in real else passthru_body(b)
    L += ["\tB\t.S2\tB3", "\tNOP\t5"]
    return "\n".join(L) + "\n"

out = os.path.join(os.path.dirname(os.path.abspath(__file__)), "eqpar.asm")
open(out, "w").write(asm())
print("wrote", out)
