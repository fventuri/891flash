#!/usr/bin/env python3
"""Verify a candidate eqpar.asm against the GOLDEN eqpar.asm, bit-exactly, via the straight-line
C6x simulator c6xsim.py.  Run after EVERY schedule change to gen_eqpar_asm.py BEFORE building or
flashing -- it proves the tightened kernel produces byte-identical output + end state to the
known-good baseline, catching delay-slot mis-scheduling and feedback-ordering bugs offline.

Golden = eqpar_src/eqpar_golden.asm : the HW-era hand-asm kernel (sim-verified vs a float32 ref
to within a few LSB last session).  We compare candidate-vs-golden through the SAME simulator, so
reference float-rounding fidelity is irrelevant -- only equivalence of the two schedules matters.

ABI (matches eq_eqdual_cave.py par_setup + gen_eqpar_asm.py):
  A4=buf (int32 L samples, stride 8)  B4=coef(band b @+b*20)  A6=state(band b @+b*16)  B3=return.
Coeffs DF-I {b0,b1,b2,na1,na2} (na1=-a1); state {x1,x2,y1,y2}.  Output is INT32 in buf (read s32()).
"""
import os, sys, struct, random, subprocess
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import c6xsim, rbj

NB, NS = 3, 32
BUF, COEF, STATE = 0x20000, 0x10000, 0x18000
GOLDEN = os.path.join(HERE, "eqpar_golden.asm")
CAND   = os.path.join(HERE, "eqpar.asm")

def f2u(x): return struct.unpack("<I", struct.pack("<f", float(x)))[0]
def s32(u):
    u &= 0xFFFFFFFF
    return u - 0x100000000 if u & 0x80000000 else u

def run_block(asm, samples, bands_coef, state_mem):
    """Run one 32-sample block. state_mem = dict band->list[4] float-bits (carried, mutated)."""
    mem, reg = {}, {}
    for i, xi in enumerate(samples):
        mem[(BUF + i*8) & 0xFFFFFFFF] = xi & 0xFFFFFFFF
    for b in range(NB):
        for i, c in enumerate(bands_coef[b]):
            mem[(COEF + b*20 + i*4) & 0xFFFFFFFF] = f2u(c)
        for i in range(4):
            mem[(STATE + b*16 + i*4) & 0xFFFFFFFF] = state_mem[b][i]
    reg["A4"], reg["B4"], reg["A6"] = BUF, COEF, STATE
    c6xsim.run(asm, mem, reg)
    out = [s32(mem.get((BUF + i*8) & 0xFFFFFFFF, 0)) for i in range(NS)]
    for b in range(NB):
        for i in range(4):
            state_mem[b][i] = mem.get((STATE + b*16 + i*4) & 0xFFFFFFFF, 0)
    return out

def main():
    subprocess.run([sys.executable, os.path.join(HERE, "gen_eqpar_asm.py")], check=True)
    gold = open(GOLDEN).read()
    cand = open(CAND).read()
    ng, nc = len(c6xsim.parse(gold)), len(c6xsim.parse(cand))
    print("golden packets=%d  candidate packets=%d  (delta %+d, ~%+d bytes)" % (ng, nc, nc-ng, (nc-ng)*4))

    cases = [
        ("identity",     [(200,0.7,0.0),(1000,1.0,0.0),(2800,0.9,0.0)]),
        ("mid -18 Q1.5", [(200,0.7,0.0),(1000,1.5,-18.0),(2800,0.9,0.0)]),
        ("3-band",       [(200,0.7,6.0),(1000,1.0,-6.0),(2800,0.9,9.0)]),
        ("hi +12 Q2",    [(200,0.7,0.0),(1000,1.0,0.0),(2800,2.0,12.0)]),
        ("lo -24 Q0.7",  [(200,0.7,-24.0),(1000,1.0,0.0),(2800,0.9,0.0)]),
    ]
    random.seed(20261220)
    mism = 0
    for name, spec in cases:
        bc = [rbj.peaking(f,q,g) for (f,q,g) in spec]
        bc = [(c[0],c[1],c[2],-c[3],-c[4]) for c in bc]
        sg = [[0,0,0,0] for _ in range(NB)]
        sc = [[0,0,0,0] for _ in range(NB)]
        case_bad = 0
        for blk in range(60):
            samples = [random.randint(-1000000, 1000000) for _ in range(NS)]
            og = run_block(gold, samples, bc, sg)
            oc = run_block(cand, samples, bc, sc)
            if og != oc:
                case_bad += 1
                if case_bad == 1:
                    j = next(i for i in range(NS) if og[i]!=oc[i])
                    print("  MISMATCH %-13s blk %d samp %d: gold=%d cand=%d" % (name,blk,j,og[j],oc[j]))
        # also require carried state identical after the run
        if sg != sc:
            case_bad += 1
            print("  STATE MISMATCH %-13s gold=%s cand=%s" % (name, sg, sc))
        mism += case_bad
        print("  %-13s %s" % (name, "OK" if case_bad==0 else "FAIL (%d blocks differ)"%case_bad))
    print("RESULT:", "PASS (candidate == golden, bit-exact)" if mism==0 else "FAIL")
    return 0 if mism==0 else 1

if __name__ == "__main__":
    sys.exit(main())
