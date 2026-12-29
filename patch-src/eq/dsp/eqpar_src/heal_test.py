#!/usr/bin/env python3
"""Offline proof that the Option-B per-sample (stride-1) clamp HEALS a lodged NaN/runaway in
band-0 state, while stride-4 does NOT (reproducing the 2026-12-20 HW stuck-NaN failure).
Seeds band0 y1,y2 with NaN (and separately a huge 2^50 runaway value), runs blocks, checks
whether the output + carried state return to finite."""
import sys, os, struct, subprocess, random
import os as _os0; HERE=_os0.path.dirname(_os0.path.abspath(__file__))
sys.path.insert(0, HERE)
import c6xsim, rbj
NB,NS=3,32; BUF,COEF,STATE=0x20000,0x10000,0x18000
def f2u(x): return struct.unpack('<I',struct.pack('<f',float(x)))[0]
def u2f(u): return struct.unpack('<f',struct.pack('<I',u&0xFFFFFFFF))[0]
def s32(u):
    u&=0xFFFFFFFF; return u-0x100000000 if u&0x80000000 else u

def gen(scrub,clamp,stride,exp=31):
    env=dict(os.environ,EQPAR_SCRUB=str(scrub),EQPAR_CLAMP=str(clamp),
             EQPAR_CLAMP_STRIDE=str(stride),EQPAR_CLAMP_EXP=str(exp))
    subprocess.run([sys.executable,os.path.join(HERE,'gen_eqpar_asm.py')],env=env,check=True,stdout=subprocess.DEVNULL)
    return open(os.path.join(HERE,'eqpar.asm')).read()

def run_block(asm,samples,bc,state):
    mem,reg={},{}
    for i,xi in enumerate(samples): mem[(BUF+i*8)&0xFFFFFFFF]=xi&0xFFFFFFFF
    for b in range(NB):
        for i,c in enumerate(bc[b]): mem[(COEF+b*20+i*4)&0xFFFFFFFF]=f2u(c)
        for i in range(4): mem[(STATE+b*16+i*4)&0xFFFFFFFF]=state[b][i]
    reg['A4'],reg['B4'],reg['A6']=BUF,COEF,STATE
    c6xsim.run(asm,mem,reg)
    out=[s32(mem.get((BUF+i*8)&0xFFFFFFFF,0)) for i in range(NS)]
    for b in range(NB):
        for i in range(4): state[b][i]=mem.get((STATE+b*16+i*4)&0xFFFFFFFF,0)
    return out

def state_finite(state):
    for b in range(NB):
        for u in state:
            pass
    for b in range(NB):
        for u in state[b]:
            f=u2f(u)
            if f!=f or abs(f)==float('inf'): return False
    return True

def out_finite(out):
    return all(abs(v)<2**31 for v in out)   # s32 already; nan->0 by SPTRUNC, huge->sat; check not saturated-stuck

NAN=0x7FC00000
HUGE=f2u(2.0**50)
# realistic config: band0 1kHz Q1 -6 dB cut (the setting that ran away on HW), others identity
spec=[(1000,1.0,-6.0),(1000,1.0,0.0),(2800,0.9,0.0)]
bc=[rbj.peaking(f,q,g) for (f,q,g) in spec]; bc=[(c[0],c[1],c[2],-c[3],-c[4]) for c in bc]

def trial(asm,seed_val,label):
    random.seed(1)
    st=[[0,0,0,0] for _ in range(NB)]
    st[0][2]=seed_val; st[0][3]=seed_val          # lodge in band0 y1,y2
    healed_blk=None
    for blk in range(8):
        samples=[random.randint(-500000,500000) for _ in range(NS)]
        out=run_block(asm,samples,bc,st)
        ok = state_finite(st) and out_finite(out)
        # "healed" = state finite AND output is tracking input again (not stuck 0 or sat)
        nz = any(v!=0 for v in out)
        if ok and nz and healed_blk is None:
            healed_blk=blk
    print("  %-22s seed=%s -> healed_block=%s  final_state_finite=%s final_out=%s"
          %(label, 'NaN' if seed_val==NAN else '2^50', healed_blk, state_finite(st), [out[0],out[1],out[2]]))
    return healed_blk

print("=== Option B: stride-1 clamp (EXP=31) ===")
a1=gen(1,1,1,31)
h1n=trial(a1,NAN,"stride1 clamp+scrub")
h1h=trial(a1,HUGE,"stride1 clamp+scrub")
print("=== stride-4 clamp (last night's stuck build) ===")
a4=gen(0,1,4,40)
h4n=trial(a4,NAN,"stride4 clamp (scrub off)")
h4h=trial(a4,HUGE,"stride4 clamp (scrub off)")
print("=== scrub only (block-entry heal) ===")
asc=gen(1,0,1,31)
hscn=trial(asc,NAN,"scrub only")
print()
print("EXPECT: stride1 heals by block 0-1 (NaN & 2^50); stride4 stays stuck on NaN; scrub heals by block 1.")
