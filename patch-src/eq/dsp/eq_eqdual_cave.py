#!/usr/bin/env python3
"""
FT-891 DUAL RX-AUDIO EQ: one DSP image holding BOTH a 16-band graphic EQ and a 3-band
parametric (RBJ peaking cascade) EQ, selected at runtime by a MODE byte the MCU sets.

  MODE @0x1183D680 (1 byte, poked by MCU via ZE0/verb):
     0 = EQ DISABLED  (clean bypass, bit-exact passthrough)   <-- baked default
     1 = GRAPHIC  (16-band, kernel eq16u, PARAM @0x1183E000, gains ZE1)
     2 = PARAMETRIC (3-band, kernel eqpar,  COEF @0x1183D600, coeffs ZE0/ZE4)
  Any other value -> bypass (safe).

DSP image = stock +
  - audio-ISR hook @0x11804580 -> dispatcher @0x1183A000 (reads MODE, branches)
  - dispatcher + eq16u + eqpar + shared tail, all in 0x1183A000..~0x1183D130
  - GAINTAB @0x1183D200 (moved up from 0x1183D000 to make room for both kernels)
  - parametric COEF/STATE/MODE @0x1183D600 ; graphic PARAM @0x1183E000 (unchanged)
  - poke transport @0x1183F000 + cmd-proc hook @0x1180eb24 ; vars @0x1183FE00 (unchanged)

Both kernels are 32-sample UNROLLED (no backward branch -> no L1P re-fetch hang).  MODE=0
default + all-flat PARAM + identity COEF => boot is transparent and safe.  Recovery image:
AH065_V0205_scopeoptF.dat or stock AH065_V0205.dat.
"""
import os, struct, subprocess, sys
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "eq16_src"))
sys.path.insert(0, os.path.join(HERE, "eqpar_src"))
import design_eq16 as D                          # FS, NB, rows[(b0,b1,b2,na1,na2)], gain_table()
import eq_poke_transport as T                     # SRC, CAVE, VARS_ADDR, VARS_LEN, HOOK, HOOKWORD, gnu_build

TI   = "/opt/ti-cgt-c6000/bin"
CL6X, LNK6X = TI+"/cl6x", TI+"/lnk6x"
GOC  = "c6x-linux-gnu-objcopy"
GAS, GLD = "c6x-linux-gnu-as", "c6x-linux-gnu-ld"

# Your own official Yaesu DSP image (AH065_V0205.dat).  Give its path in DSP_STOCK.
# No firmware is vendored here; verify.sh passes this through. HERE/.. is only a fallback.
STOCK     = os.environ.get("DSP_STOCK",
            os.path.join(HERE, "..", "..", "..", "..", "AH065_V0205.dat"))
CAVE_LOAD = 0x1183A000      # dispatcher entry = audio-ISR hook target
HOOK_ADDR = 0x11804580
RET_ADDR  = 0x118045A0
# dispatcher + eq16u(graphic, ~8 KB) + eqpar(parametric, ~6.9 KB) + tail all live IN-WINDOW in
# 0x1183A000..0x1183E000 (code ends ~0x1183DB80, ~1.1 KB spare).  The small data blocks live ABOVE
# the PARAM block, in the gap before the transport cave.  PARAM (0x1183E000) + transport (0x1183F000)
# stay fixed, and ALL eqpar data addrs below are UNCHANGED, so the flashed dual MAIN stays valid.
PCOEF     = 0x1183E640      # parametric COEF (band-major 3*5 f32)  <- ZE0/ZE4 target (FIXED both layouts)
PSTATE    = 0x1183E67C      # parametric cascade DF-I state (3*4 f32); STarr trails COEFarr (0x1183E640+60=0x1183E67C, NOT 0x680). band b @ +b*16. Any MANUAL CAT state-clear must use THIS addr.
MODE_ADDR = 0x1183E700      # MODE byte  <- MCU (FIXED both layouts)
SIG_ADDR  = 0x1183E780      # eqpar inter-band scratch (32 f32) -- MUST match gen_eqpar_asm.py SIG_ADDR
# --- LAYOUT: default (legacy, scrub) keeps PARAM/GAINTAB low (code window 0x1183A000..PARAM=16 KB).
#   EQ_RELOCATE=1 (Option B, per-sample clamp) moves the two GRAPHIC data blocks ABOVE the eqpar
#   SIG scratch, into the free L2 gap 0x1183E800..transport(0x1183F000), freeing 0x1183E000..PCOEF
#   for ~1.6 KB more code so the stride-1 clamp (all 3 bands, +1152 B) fits.  PCOEF/PSTATE/MODE/SIG
#   are UNCHANGED either way -> MAIN's ZE4/ZE5/ZE6 targets never move; only GAINI8 (=PARAM+0x140,
#   the ZE1/ZE3 graphic-gains target) moves, so the relocated DSP pairs with a relocated MAIN. ---
RELOC = os.environ.get("EQ_RELOCATE") == "1"
if RELOC:
    PARAM   = 0x1183E800    # graphic PARAM/STATE (GAINI8 @PARAM+0x140=0x1183E940) -- moved above SIG
    GAINTAB = 0x1183EA08    # graphic int8->float (after PARAM's 0x208-byte block); ends 0x1183EE08 < transport
    CODE_TOP = PCOEF        # 0x1183E640 -- code may now run up to the (fixed) parametric COEF block
    GAINTAB_TOP = 0x1183F000  # GAINTAB sits in the free gap below the transport cave
    OUT = os.environ.get("EQ_OUT", "AH065_V0205_eqdual_optB.dat")
else:
    PARAM   = 0x1183E000    # graphic PARAM/STATE block (GAINI8 @PARAM+0x140=0x1183E140)
    GAINTAB = 0x1183E220    # graphic int8->float (after PARAM's 0x208-byte block)
    CODE_TOP = PARAM        # legacy: code must end below the low PARAM block
    GAINTAB_TOP = PCOEF
    OUT = os.environ.get("EQ_OUT", "AH065_V0205_eqdual_guardonly_nr_mbx.dat")

# --- MAIN->DSP parametric-DESIGN mailbox (non-reloc only: lives in the free L2 gap above SIG,
#   0x1183E800..transport(0x1183F000)).  eqpar_poll (eqpar_cave.c) + eqpar_design (eqpar_design.c)
#   are compiled C placed as code at EQDESIGN_ADDR; the 420 B Q/gain LUT blob and the 8-byte mailbox
#   sit above them.  MAIN pushes (band,f0,qi,gi)+flag; the dispatcher polls once/block and designs
#   COEF[band] in-block (atomic coeff swap).  RELOC has no free gap, so the feature is non-reloc only.
DESIGN = not RELOC
EQDESIGN_ADDR = 0x1183E800   # eqpar_poll + eqpar_design code (must end before EQLUT_ADDR)
EQLUT_ADDR    = 0x1183EC00   # baked LUT blob: INV2Q +0, AMP +28, AMPINV +352 (676 B)  <- eqpar_cave.c
MBX_ADDR      = 0x1183EF00   # 8-byte mailbox {flag,band,f0lo,f0hi,qi,gi}             <- eqpar_cave.c
# The HAND-ASM eqpar (true serial RBJ cascade) was 9 KB and did not fit beside the 8 KB graphic
# kernel; a below-cave RELOCATION ran but was NOT robust to concurrent H8S->DSP pokes (sticky
# silence on any ZE4/ZE5 during MODE=2, 2026-12-19).  gen_eqpar_asm.py is now delay-slot-tightened
# (|| packets, post-increment addressing) + REGISTER-ROTATED (no per-sample state MVs) = 6880 B,
# verified BIT-EXACT vs eqpar_golden.asm by eqpar_src/verify_eqpar.py -- so eqpar fits IN-WINDOW,
# where graphic + transport + live pokes already coexist.  It is linked into .cave below.
SCR   = os.environ.get("SCRATCH", "/tmp/claude-1000/s/776173949702/scratchpad") + "/eqdual"
os.makedirs(SCR, exist_ok=True)

def run(cmd, **kw):
    r = subprocess.run(cmd, capture_output=True, text=True, **kw)
    if r.returncode != 0:
        sys.stderr.write(" ".join(map(str,cmd))+"\n"+r.stdout+r.stderr+"\n")
        raise SystemExit("failed: "+str(cmd[0]))
    return r.stdout

def fbits(x): return struct.unpack("<I", struct.pack("<f", x))[0]
def warr(label, vals):
    body = f"{label}:\n"
    for i in range(0, len(vals), 8):
        body += "\t.word " + ", ".join("0x%08x"%fbits(v) for v in vals[i:i+8]) + "\n"
    return body

# ---- 1) regenerate both kernel sources; patch graphic GAINTAB addr to the moved location ----
run([sys.executable, os.path.join(HERE,"eq16_src","gen_eq16u.py")])
run([sys.executable, os.path.join(HERE,"eqpar_src","gen_eqpar_asm.py")])
g = open(os.path.join(HERE,"eq16_src","eq16u.c")).read()
g2 = g.replace("0x1183d000UL", "0x%08xUL" % GAINTAB)
assert g2 != g, "GAINTAB constant not found in eq16u.c"
open(os.path.join(SCR,"eq16u.c"),"w").write(g2)
import shutil; shutil.copy(os.path.join(HERE,"eqpar_src","eqpar.asm"), os.path.join(SCR,"eqpar.asm"))

# ---- 2) baked data: graphic PARAM (flat), parametric COEF (identity), MODE=0 ----
b0=[r[0] for r in D.rows]; b1=[r[1] for r in D.rows]; b2=[r[2] for r in D.rows]
na1=[r[3] for r in D.rows]; na2=[r[4] for r in D.rows]; z16=[0.0]*16
pcoef = [1.0,0.0,0.0,0.0,0.0]*3      # 3x identity {b0,b1,b2,na1,na2}
pstate = [0.0]*12                    # DF-I state: 3 bands x {x1,x2,y1,y2}

# ---- 3) unified shim: dispatcher + arg-setups + shared tail + data ----
shim = r"""	.ref	eq16u
	.ref	eqpar
	.ref	RET
	.global	cave_entry
	.sect	".caveentry"
cave_entry:
	MVKL	.S1	MODEb, A0
	MVKH	.S1	MODEb, A0
	LDB	.D1T1	*A0, A1
	MVKL	.S2	ret_eq, B3
	MVKH	.S2	ret_eq, B3
	NOP	2
	CMPEQ	.L1	1, A1, A2
   [A2]	B	.S2	grph_setup
	NOP	5
	CMPEQ	.L1	2, A1, A2
   [A2]	B	.S2	par_setup
	NOP	5
	B	.S2	ret_eq
	NOP	5
par_setup:
	LDW	.D2T1	*+B14(44), A4
	MVKL	.S2	COEFarr, B4
	MVKH	.S2	COEFarr, B4
	MVKL	.S1	STarr, A6
	MVKH	.S1	STarr, A6
	B	.S2	eqpar
	NOP	5
grph_setup:
	LDW	.D2T1	*+B14(44), A4
	MVKL	.S2	B0arr, B4
	MVKH	.S2	B0arr, B4
	MVKL	.S1	B1arr, A6
	MVKH	.S1	B1arr, A6
	MVKL	.S2	B2arr, B6
	MVKH	.S2	B2arr, B6
	MVKL	.S1	NA1arr, A8
	MVKH	.S1	NA1arr, A8
	MVKL	.S2	NA2arr, B8
	MVKH	.S2	NA2arr, B8
	MVKL	.S1	Garr, A10
	MVKH	.S1	Garr, A10
	MVKL	.S2	Y1arr, B10
	MVKH	.S2	Y1arr, B10
	MVKL	.S1	Y2arr, A12
	MVKH	.S1	Y2arr, A12
	MVKL	.S2	XHarr, B12
	MVKH	.S2	XHarr, B12
	B	.S2	eq16u
	NOP	5
	.sect	".cavetail"
	.global	ret_eq
ret_eq:
	LDW	.D2T1	*+B15(8), A0
	LDW	.D2T2	*+B15(16), B0
	LDW	.D2T2	*+B15(20), B3
	LDDW	.D2T1	*+B15(32), A3:A2
	LDDW	.D2T1	*+B15(48), A7:A6
	LDDW	.D2T1	*+B15(56), A9:A8
	LDDW	.D2T1	*+B15(64), A11:A10
	LDDW	.D2T1	*+B15(72), A13:A12
	B	.S2	RET
	NOP	5
	.sect	".parcoef"
	.align	8
	.global	COEFarr, STarr
""" + warr("COEFarr", pcoef) + warr("STarr", pstate) + r"""	.sect	".modebyte"
	.global	MODEb
MODEb:
	.byte	0
	.sect	".eqparam"
	.align	8
	.global	B0arr,B1arr,B2arr,NA1arr,NA2arr,Garr,Y1arr,Y2arr,XHarr
""" + warr("B0arr",b0)+warr("B1arr",b1)+warr("B2arr",b2)+warr("NA1arr",na1) \
    + warr("NA2arr",na2)+warr("Garr",z16)+warr("Y1arr",z16)+warr("Y2arr",z16) \
    + "XHarr:\n\t.word 0x00000000, 0x00000000\n\t.end\n"
if DESIGN:
    # poll the design mailbox (C: eqpar_poll) at the very top of cave_entry, before the MODE branch.
    # Same clobber set as the existing eq16u call (ret_eq restores the stock-saved regs), so safe.
    POLL = ("\tMVKL\t.S2\tcep_ret, B3\n\tMVKH\t.S2\tcep_ret, B3\n"
            "\tB\t.S2\teqpar_poll\n\tNOP\t5\ncep_ret:\n")
    shim = shim.replace("\t.ref\tRET\n", "\t.ref\tRET\n\t.ref\teqpar_poll\n", 1)
    shim = shim.replace("cave_entry:\n\tMVKL\t.S1\tMODEb, A0",
                        "cave_entry:\n" + POLL + "\tMVKL\t.S1\tMODEb, A0", 1)
    assert "eqpar_poll" in shim and "cep_ret:" in shim, "poll glue not injected"
open(os.path.join(SCR,"shim.asm"),"w").write(shim)

# ---- 4) compile ----
run([CL6X,"-mv6740","-O3","-mi100000","--symdebug:none","-c","eq16u.c"], cwd=SCR)
# eqpar is HAND-WRITTEN C6x asm (gen_eqpar_asm.py): the true serial RBJ peaking cascade, band by
# band through a volatile fixed-address scratch (SIG_ADDR), state history in rotating register banks
# (XR/YR, no per-sample MVs), pointers post-incremented, delay slots || packed.  This sidesteps the
# cl6x feedback MISCOMPILE entirely (every opt level of the C diverged to NaN at high Q).  It is
# verified BIT-EXACT vs eqpar_golden.asm by eqpar_src/verify_eqpar.py (same C6x sim) before every
# flash, and is 6880 B so it links IN-WINDOW into .cave (below).  cl6x just assembles it.
run([CL6X,"-mv6740","-c","eqpar.asm"], cwd=SCR)
# DESIGN mailbox C units: eqpar_design (pointer-arg LUTs, no static data) + eqpar_poll (fixed L2 addrs).
# --mem_model:data=far = absolute data addressing (insurance vs any compiler .const; DP-independent).
if DESIGN:
    defh = run([sys.executable, os.path.join(HERE,"eqpar_src","eqpar_design.py"), "--emit-defines"])
    open(os.path.join(SCR,"eqpar_design_def.h"),"w").write(defh)
    shutil.copy(os.path.join(HERE,"eqpar_src","eqpar_design.c"), os.path.join(SCR,"eqpar_design.c"))
    shutil.copy(os.path.join(HERE,"eqpar_src","eqpar_cave.c"),   os.path.join(SCR,"eqpar_cave.c"))
    TI_INC = os.path.dirname(TI)+"/include"   # for c6x.h (_rcpsp intrinsic)
    run([CL6X,"-mv6740","-O2","-DEQP_CAVE","--include_path="+TI_INC,"--mem_model:data=far","--symdebug:none","-c","eqpar_design.c"], cwd=SCR)
    run([CL6X,"-mv6740","-O2","-DEQP_CAVE","--include_path="+TI_INC,"--mem_model:data=far","--symdebug:none","-c","eqpar_cave.c"], cwd=SCR)
    lutbin = os.path.join(SCR,"eqpar_lut.bin")
    run([sys.executable, os.path.join(HERE,"eqpar_src","eqpar_design.py"), "--emit-bin", lutbin])
    lutblob = open(lutbin,"rb").read()
    assert len(lutblob)==676, "LUT blob size %d != 676" % len(lutblob)
run([CL6X,"-mv6740","-c","shim.asm"], cwd=SCR)

# ---- 5) link: code @CAVE_LOAD ; data sections at fixed addrs ----
# eqpar is now linked IN-WINDOW, right after eq16u and before the shared tail (ret_eq), so the
# dispatcher's `B eqpar` and eqpar's `B B3`->ret_eq are both FORWARD branches inside the cave
# (L1P-safe; no backward re-fetch).  The delay-slot-tightened + register-rotated hand-asm (6880 B,
# verify_eqpar.py bit-exact vs golden) fits beside the 8 KB graphic kernel in the 16 KB window.
design_sec = ""
design_objs = []
if DESIGN:
    # design code (eqpar_poll + eqpar_design, with any .const) placed in the free gap at EQDESIGN_ADDR
    design_sec = ("  .eqdesign 0x%08X : { eqpar_cave.obj(.text) eqpar_design.obj(.text) }\n"
                  % EQDESIGN_ADDR)
    design_objs = ["eqpar_cave.obj","eqpar_design.obj"]
cave_cmd = (
    ("RET = 0x%08X;\n-e cave_entry\nSECTIONS\n{\n"
     "  .cave   0x%08X : { shim.obj(.caveentry) eq16u.obj(.text) eqpar.obj(.text) shim.obj(.cavetail) }\n"
     % (RET_ADDR, CAVE_LOAD))
    + design_sec
    + ("  .parcoef 0x%08X : { shim.obj(.parcoef) }\n"
       "  .modebyte 0x%08X : { shim.obj(.modebyte) }\n"
       "  .eqparam 0x%08X : { shim.obj(.eqparam) }\n}\n"
       % (PCOEF, MODE_ADDR, PARAM)))
open(os.path.join(SCR,"cave.cmd"),"w").write(cave_cmd)
run([LNK6X,"-q","--rom_model","shim.obj","eq16u.obj","eqpar.obj"]+design_objs+["cave.cmd","-o","cave.elf"], cwd=SCR)

# ---- 6) verify key symbol placements ----
syms = run([TI+"/nm6x", os.path.join(SCR,"cave.elf")])
def sym(name): return [int(l.split()[0],16) for l in syms.splitlines() if l.strip().endswith(" "+name)][0]
assert sym("COEFarr")==PCOEF,      "COEFarr @0x%x != 0x%x" % (sym("COEFarr"), PCOEF)
assert sym("STarr")==PSTATE,       "STarr @0x%x != PSTATE 0x%x (update PSTATE for manual state-clears)" % (sym("STarr"), PSTATE)
assert sym("MODEb")==MODE_ADDR,    "MODEb @0x%x != 0x%x" % (sym("MODEb"), MODE_ADDR)
assert sym("Garr")==PARAM+0x140,   "Garr @0x%x != 0x%x" % (sym("Garr"), PARAM+0x140)
print("COEFarr @0x%x  STarr @0x%x  MODEb @0x%x  Garr @0x%x  OK"
      % (sym("COEFarr"), sym("STarr"), sym("MODEb"), sym("Garr")))
if DESIGN:
    assert sym("eqpar_poll") >= EQDESIGN_ADDR and sym("eqpar_design") >= EQDESIGN_ADDR, \
        "design code not in gap: eqpar_poll @0x%x eqpar_design @0x%x" % (sym("eqpar_poll"), sym("eqpar_design"))
    print("eqpar_poll @0x%x  eqpar_design @0x%x  (design mailbox)" % (sym("eqpar_poll"), sym("eqpar_design")))

# ---- 7) extract section binaries ----
def extract(sec, fn):
    run([GOC,"-O","binary","--only-section=."+sec, os.path.join(SCR,"cave.elf"), os.path.join(SCR,fn)])
    return open(os.path.join(SCR,fn),"rb").read()
kernel = extract("cave","kernel.bin")   # shim(caveentry) + eq16u + eqpar + shim(cavetail), contiguous
parcoef= extract("parcoef","parcoef.bin")
modeb  = extract("modebyte","modebyte.bin")
param  = extract("eqparam","param.bin")
print("cave code %d B @0x%x..0x%x  (shim+eq16u+eqpar+tail, in-window)"
      % (len(kernel),CAVE_LOAD,CAVE_LOAD+len(kernel)))
assert CAVE_LOAD+len(kernel) <= CODE_TOP, "cave code 0x%x overruns CODE_TOP (0x%x)" % (CAVE_LOAD+len(kernel), CODE_TOP)
assert PARAM+len(param)   <= GAINTAB,    "PARAM overruns GAINTAB"
assert PCOEF+len(parcoef) <= MODE_ADDR,  "parcoef overruns MODE"
assert MODE_ADDR+1 <= SIG_ADDR,          "MODE overruns eqpar SIG scratch"
assert SIG_ADDR+32*4 <= (PARAM if RELOC else T.CAVE), "eqpar SIG scratch overruns %s" % ("PARAM" if RELOC else "transport")
assert len(modeb)==1 and modeb[0]==0,    "MODE default must be 0"
if DESIGN:
    eqdesign = extract("eqdesign","eqdesign.bin")
    mbx = b"\x00"*8     # mailbox boots idle (flag=0) so no spurious design at power-on
    print("design code %d B @0x%x..0x%x ; LUT %d B @0x%x ; mailbox @0x%x"
          % (len(eqdesign), EQDESIGN_ADDR, EQDESIGN_ADDR+len(eqdesign), len(lutblob), EQLUT_ADDR, MBX_ADDR))
    assert SIG_ADDR+32*4 <= EQDESIGN_ADDR,            "SIG scratch overruns design code"
    assert EQDESIGN_ADDR+len(eqdesign) <= EQLUT_ADDR, "design code 0x%x overruns LUT (0x%x)" % (EQDESIGN_ADDR+len(eqdesign), EQLUT_ADDR)
    assert EQLUT_ADDR+len(lutblob)     <= MBX_ADDR,   "LUT overruns mailbox"
    assert MBX_ADDR+len(mbx)           <= T.CAVE,     "mailbox overruns transport"

# ---- 8) baked GAINTAB (256 float32) ----
gaintab = b"".join(struct.pack("<f", v) for v in D.gain_table())
assert len(gaintab)==1024 and GAINTAB+len(gaintab) <= GAINTAB_TOP, "gaintab size/overlap (0x%x > 0x%x)" % (GAINTAB+1024, GAINTAB_TOP)

# ---- 9) transport (GNU) + hooks ----
transport = T.gnu_build(T.SRC, T.CAVE)
assert T.CAVE+len(transport) < 0x1183fd00
def gnu_hook(target, vma):
    sp=os.path.join(SCR,"h.s")
    open(sp,"w").write("\t.text\n\t.globl HOOK\nHOOK:\n\tb .S2 cave\n\tnop 5\n"+"\tnop\n"*6)
    lp=os.path.join(SCR,"h.ld")
    open(lp,"w").write("OUTPUT_ARCH(tic6x)\nSECTIONS {\n"
        "  . = 0x%x; .text : { *(.text) }\n  . = 0x%x; .s0 : { *(.s0) }\n}\n"%(vma,target))
    with open(sp,"a") as f: f.write('\t.section .s0,"ax"\n\t.globl cave\ncave:\n\tnop\n')
    o,e,b=(os.path.join(SCR,x) for x in ("h.o","h.elf","h.bin"))
    run([GAS,"-o",o,sp]); run([GLD,"-T",lp,"-o",e,o]); run([GOC,"-O","binary","--only-section=.text",e,b])
    return open(b,"rb").read()
audio_hook = gnu_hook(CAVE_LOAD, HOOK_ADDR); assert len(audio_hook)==32

# ---- 10) assemble the .dat ----
blobs = [("kernel.bin",kernel,CAVE_LOAD),
         ("gaintab.bin",gaintab,GAINTAB),
         ("parcoef.bin",parcoef,PCOEF),
         ("modebyte.bin",modeb,MODE_ADDR),
         ("param.bin",param,PARAM),
         ("transport.bin",transport,T.CAVE),
         ("vars.bin",b"\x00"*T.VARS_LEN,T.VARS_ADDR)]
if DESIGN:
    blobs += [("eqdesign.bin",eqdesign,EQDESIGN_ADDR),
              ("eqlut.bin",lutblob,EQLUT_ADDR),
              ("mbx.bin",mbx,MBX_ADDR)]
for name,data,_ in blobs: open(os.path.join(HERE,"eqdual_"+name),"wb").write(data)
cur = STOCK
for i,(name,data,addr) in enumerate(blobs):
    nxt = os.path.join(SCR,"s%d.dat"%i)
    run([sys.executable,"dsp_dat_tool.py","addrec",cur,nxt,"--addr","0x%x"%addr,"--file","eqdual_"+name], cwd=HERE)
    cur = nxt
t2 = os.path.join(SCR,"s_audiohook.dat")
run([sys.executable,"dsp_dat_tool.py","patch",cur,t2,"--addr","0x%x"%HOOK_ADDR,"--bytes",audio_hook.hex()], cwd=HERE)
run([sys.executable,"dsp_dat_tool.py","patch",t2,OUT,"--addr","0x%x"%T.HOOK,"--bytes",T.HOOKWORD], cwd=HERE)
print("WROTE", OUT)
for l in run([sys.executable,"dsp_dat_tool.py","info",OUT], cwd=HERE).splitlines():
    if "cksum" in l.lower() or "rec" in l.lower(): print(l)
