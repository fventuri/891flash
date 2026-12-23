#!/usr/bin/env python3
"""
FT-891 EQ -- Flash B: DSP POKE transport. Adds, on top of eqbiqreloc:
  - transport cave @0x1183F000 (cmd-proc hook callp @0x1180eb24 -> 0x1183F000, copied
    from the scope's HW-proven hook word 0x10609c13)
  - zero-init vars record @0x1183FE00 (96 B)
Protocol (H8S->DSP): [0xFF][0x05][addr b0..b3 LE][len][data0..data(len-1)] -> write `len`
bytes to the L2-clamped addr. No reply (MAIN acks the CAT host on its own). Reuses the
scope's proven pushback/hold-FF receiver; poke-only (no FFT/scope/send loop).
The biquad (@0x1183A000) reads COEFF@0x1183FD00 every ISR, so a poke of 0x1183FD00 changes
the filter LIVE.  Base = eqbiqreloc dat. DSP-only. GNU c6x.
"""
import os, struct, subprocess, sys
AS, LD, OC = ("c6x-linux-gnu-as","c6x-linux-gnu-ld","c6x-linux-gnu-objcopy")
BASE="AH065_V0205_eqbiqreloc.dat"
CAVE=0x1183F000; FETCH=0x1180f3f4; SEND=0x1180f2e0
# vars (in the 0x1183FE00 block; zero-init by the vars record)
STATE=0x1183fe00; PIDX=0x1183fe02; PLEN=0x1183fe03; DIDX=0x1183fe04
PADDR=0x1183fe08; PARG0=0x1183fe0c; HOLDFF=0x1183fe12; OUTVALID=0x1183fe13
OUTBUF=0x1183fe14; HOLDCNT=0x1183fe5c
VARS_ADDR=0x1183fe00; VARS_LEN=0x60
HOOK=0x1180eb24; HOOKWORD="139c6010"   # little-endian bytes of 0x10609c13 (scope-proven)
OUT="AH065_V0205_eqpoke.dat"; CBIN="dsp_cave_eqpoke.bin"
SCRATCH=os.environ.get("SCRATCH","/tmp/claude-1000/s/815160819908/scratchpad")+"/eqpoke"

def A(x): return f"0x{x:x}"
SRC=f"""
	.text
	.globl CAVE
CAVE:
	stw .D2T2 B3, *B15--[2]
; --- pushback FIFO: if OUTVALID, deliver OUTBUF without fetching ---
	mvkl .S1 {A(OUTVALID)}, A0
	mvkh .S1 {A(OUTVALID)}, A0
	ldbu .D1T1 *A0, A5
	nop 4
	cmpeq .L1 0, A5, A1
	[A1] b .S1 DOFETCH
	nop 5
	zero .L1 A5
	stb .D1T1 A5, *A0
	mvkl .S1 {A(OUTBUF)}, A0
	mvkh .S1 {A(OUTBUF)}, A0
	ldbu .D1T1 *A0, A4
	nop 4
	stw .D2T1 A4, *B15--[2]
	b .S1 PASS
	nop 5
DOFETCH:
	mvkl .S2 {A(FETCH)}, B4
	mvkh .S2 {A(FETCH)}, B4
	b .S2 B4
	addkpc .S2 RF, B3, 4
RF:
	stw .D2T1 A4, *B15--[2]
	cmpgt .L1 0, A4, A1
	[A1] b .S1 EMPTY
	nop 5
	extu .S1 A4, 24, 24, A6
; --- held 0xFF? ---
	mvkl .S1 {A(HOLDFF)}, A0
	mvkh .S1 {A(HOLDFF)}, A0
	ldbu .D1T1 *A0, A5
	nop 4
	cmpeq .L1 0, A5, A1
	[A1] b .S1 SKIPH
	nop 5
	zero .L1 A5
	stb .D1T1 A5, *A0
	cmpeq .L1 5, A6, A1
	[A1] b .S1 STARTCOL
	nop 5
	cmpeq .L1 4, A6, A1
	[A1] b .S1 STARTPEEK
	nop 5
	mvk .S1 0xFF, A1
	cmpeq .L1 A1, A6, A1
	[A1] mvk .S1 1, A5
	[A1] stb .D1T1 A5, *A0
	[A1] b .S1 RETFF
	nop 5
	mvkl .S1 {A(OUTBUF)}, A0
	mvkh .S1 {A(OUTBUF)}, A0
	stb .D1T1 A6, *A0
	mvkl .S1 {A(OUTVALID)}, A0
	mvkh .S1 {A(OUTVALID)}, A0
	mvk .S1 1, A5
	stb .D1T1 A5, *A0
	b .S1 RETFF
	nop 5
SKIPH:
	mvkl .S1 {A(STATE)}, A0
	mvkh .S1 {A(STATE)}, A0
	ldbu .D1T1 *A0, A5
	nop 4
	cmpeq .L1 1, A5, A1
	[A1] b .S1 COLLECTARGS
	nop 5
	cmpeq .L1 2, A5, A1
	[A1] b .S1 COLLECTDATA
	nop 5
	cmpeq .L1 3, A5, A1
	[A1] b .S1 COLLECTPEEK
	nop 5
; --- IDLE: 0xFF -> hold; else pass ---
	mvk .S1 0xFF, A3
	cmpeq .L1 A3, A6, A1
	[!A1] b .S1 PASS
	nop 5
	mvkl .S1 {A(HOLDFF)}, A0
	mvkh .S1 {A(HOLDFF)}, A0
	mvk .S1 1, A5
	stb .D1T1 A5, *A0
	mvkl .S1 {A(HOLDCNT)}, A0
	mvkh .S1 {A(HOLDCNT)}, A0
	zero .L1 A5
	stw .D1T1 A5, *A0
	b .S1 SWALLOW
	nop 5
STARTCOL:
	mvkl .S1 {A(STATE)}, A0
	mvkh .S1 {A(STATE)}, A0
	mvk .S1 1, A5
	stb .D1T1 A5, *A0
	mvkl .S1 {A(PIDX)}, A0
	mvkh .S1 {A(PIDX)}, A0
	zero .L1 A5
	stb .D1T1 A5, *A0
	b .S1 SWALLOW
	nop 5
STARTPEEK:
	mvkl .S1 {A(STATE)}, A0
	mvkh .S1 {A(STATE)}, A0
	mvk .S1 3, A5
	stb .D1T1 A5, *A0
	mvkl .S1 {A(PIDX)}, A0
	mvkh .S1 {A(PIDX)}, A0
	zero .L1 A5
	stb .D1T1 A5, *A0
	b .S1 SWALLOW
	nop 5
COLLECTARGS:
	mvkl .S1 {A(PIDX)}, A0
	mvkh .S1 {A(PIDX)}, A0
	ldbu .D1T1 *A0, A5
	nop 4
	mvkl .S1 {A(PARG0)}, A7
	mvkh .S1 {A(PARG0)}, A7
	add .L1 A7, A5, A8
	stb .D1T1 A6, *A8
	add .L1 1, A5, A5
	stb .D1T1 A5, *A0
	cmpeq .L1 5, A5, A1
	[!A1] b .S1 SWALLOW
	nop 5
	mvkl .S1 {A(PARG0)}, A7
	mvkh .S1 {A(PARG0)}, A7
	ldbu .D1T1 *A7++, A0
	nop 4
	ldbu .D1T1 *A7++, A1
	nop 4
	ldbu .D1T1 *A7++, A2
	nop 4
	ldbu .D1T1 *A7++, A3
	nop 4
	ldbu .D1T1 *A7++, A9
	nop 4
	shl .S1 A1, 8, A1
	shl .S1 A2, 16, A2
	shl .S1 A3, 24, A3
	or .L1 A0, A1, A0
	or .L1 A0, A2, A0
	or .L1 A0, A3, A0
	extu .S1 A0, 14, 14, A0
	mvkl .S1 0x11800000, A1
	mvkh .S1 0x11800000, A1
	or .L1 A0, A1, A0
	mvkl .S1 {A(PADDR)}, A2
	mvkh .S1 {A(PADDR)}, A2
	stw .D1T1 A0, *A2
	mvk .S1 64, A1
	cmpgt .L1 A9, A1, A2
	[A2] mv .S1 A1, A9
	mvkl .S1 {A(PLEN)}, A2
	mvkh .S1 {A(PLEN)}, A2
	stb .D1T1 A9, *A2
	mvkl .S1 {A(DIDX)}, A2
	mvkh .S1 {A(DIDX)}, A2
	zero .L1 A0
	stb .D1T1 A0, *A2
	cmpeq .L1 0, A9, A1
	mvk .S1 2, A5
	[A1] zero .L1 A5
	mvkl .S1 {A(STATE)}, A0
	mvkh .S1 {A(STATE)}, A0
	stb .D1T1 A5, *A0
	b .S1 SWALLOW
	nop 5
COLLECTDATA:
	mvkl .S1 {A(PADDR)}, A2
	mvkh .S1 {A(PADDR)}, A2
	ldw .D1T1 *A2, A3
	mvkl .S1 {A(DIDX)}, A2
	mvkh .S1 {A(DIDX)}, A2
	ldbu .D1T1 *A2, A5
	nop 4
	add .L1 A3, A5, A3
	stb .D1T1 A6, *A3
	add .L1 1, A5, A5
	stb .D1T1 A5, *A2
	mvkl .S1 {A(PLEN)}, A2
	mvkh .S1 {A(PLEN)}, A2
	ldbu .D1T1 *A2, A1
	nop 4
	cmpeq .L1 A1, A5, A2
	mvkl .S1 {A(STATE)}, A0
	mvkh .S1 {A(STATE)}, A0
	[A2] zero .L1 A5
	[A2] stb .D1T1 A5, *A0
	b .S1 SWALLOW
	nop 5
; ================= COLLECTPEEK: collect 5 args then send PLEN bytes back =================
COLLECTPEEK:
	mvkl .S1 {A(PIDX)}, A0
	mvkh .S1 {A(PIDX)}, A0
	ldbu .D1T1 *A0, A5
	nop 4
	mvkl .S1 {A(PARG0)}, A7
	mvkh .S1 {A(PARG0)}, A7
	add .L1 A7, A5, A8
	stb .D1T1 A6, *A8
	add .L1 1, A5, A5
	stb .D1T1 A5, *A0
	cmpeq .L1 5, A5, A1
	[!A1] b .S1 SWALLOW
	nop 5
; --- all 5 args in: STATE=0, PIDX=0 ---
	mvkl .S1 {A(STATE)}, A0
	mvkh .S1 {A(STATE)}, A0
	zero .L1 A5
	stb .D1T1 A5, *A0
	mvkl .S1 {A(PIDX)}, A0
	mvkh .S1 {A(PIDX)}, A0
	stb .D1T1 A5, *A0
; --- assemble addr = PARG0 | PARG1<<8 | PARG2<<16 | PARG3<<24 ; PARG4 = len ---
	mvkl .S1 {A(PARG0)}, A7
	mvkh .S1 {A(PARG0)}, A7
	ldbu .D1T1 *A7++, A0
	nop 4
	ldbu .D1T1 *A7++, A1
	nop 4
	ldbu .D1T1 *A7++, A2
	nop 4
	ldbu .D1T1 *A7++, A3
	nop 4
	ldbu .D1T1 *A7++, A9
	nop 4
	shl .S1 A1, 8, A1
	shl .S1 A2, 16, A2
	shl .S1 A3, 24, A3
	or .L1 A0, A1, A0
	or .L1 A0, A2, A0
	or .L1 A0, A3, A0
	extu .S1 A0, 14, 14, A0
	mvkl .S1 0x11800000, A1
	mvkh .S1 0x11800000, A1
	or .L1 A0, A1, A0
	mvkl .S1 {A(PADDR)}, A2
	mvkh .S1 {A(PADDR)}, A2
	stw .D1T1 A0, *A2
; --- clamp len 0..64 and addr+len <= 0x11840000 ---
	mvk .S1 64, A1
	cmpgt .L1 A9, A1, A2
	[A2] mv .S1 A1, A9
	mvkl .S1 0x11840000, A1
	mvkh .S1 0x11840000, A1
	sub .L1 A1, A0, A1
	cmpgt .L1 A9, A1, A2
	[A2] mv .S1 A1, A9
	mvkl .S1 {A(PLEN)}, A2
	mvkh .S1 {A(PLEN)}, A2
	stb .D1T1 A9, *A2
; --- peek index reuses DIDX ---
	mvkl .S1 {A(DIDX)}, A2
	mvkh .S1 {A(DIDX)}, A2
	zero .L1 A0
	stb .D1T1 A0, *A2
PKLOOP:
	mvkl .S1 {A(DIDX)}, A2
	mvkh .S1 {A(DIDX)}, A2
	ldbu .D1T1 *A2, A0
	mvkl .S1 {A(PLEN)}, A3
	mvkh .S1 {A(PLEN)}, A3
	ldbu .D1T1 *A3, A1
	nop 4
	cmpgt .L1 A1, A0, A2
	[!A2] b .S1 SWALLOW
	nop 5
	mvkl .S1 {A(PADDR)}, A2
	mvkh .S1 {A(PADDR)}, A2
	ldw .D1T1 *A2, A3
	nop 4
	add .L1 A3, A0, A3
	ldbu .D1T1 *A3, A4
	nop 4
	mvkl .S2 {A(SEND)}, B4
	mvkh .S2 {A(SEND)}, B4
	b .S2 B4
	addkpc .S2 PKRS, B3, 4
PKRS:
	mvkl .S1 {A(DIDX)}, A2
	mvkh .S1 {A(DIDX)}, A2
	ldbu .D1T1 *A2, A0
	nop 4
	add .L1 1, A0, A0
	stb .D1T1 A0, *A2
	b .S1 PKLOOP
	nop 5
SWALLOW:
	ldw .D2T1 *++B15[2], A4
	nop 4
	mvk .S1 -1, A4
	b .S1 RET
	nop 5
PASS:
	ldw .D2T1 *++B15[2], A4
	nop 4
RET:
	ldw .D2T2 *++B15[2], B3
	nop 4
	b .S2 B3
	nop 5
RETFF:
	ldw .D2T1 *++B15[2], A4
	nop 4
	mvk .S1 0xFF, A4
	b .S1 RET
	nop 5
EMPTY:
	mvkl .S1 {A(HOLDFF)}, A0
	mvkh .S1 {A(HOLDFF)}, A0
	ldbu .D1T1 *A0, A5
	nop 4
	cmpeq .L1 0, A5, A1
	[A1] b .S1 PASS
	nop 5
	mvkl .S1 {A(HOLDCNT)}, A2
	mvkh .S1 {A(HOLDCNT)}, A2
	ldw .D1T1 *A2, A3
	nop 4
	add .L1 1, A3, A3
	stw .D1T1 A3, *A2
	mvk .S1 500, A1
	cmpgt .L1 A3, A1, A1
	[!A1] b .S1 PASS
	nop 5
	zero .L1 A3
	stw .D1T1 A3, *A2
	zero .L1 A5
	stb .D1T1 A5, *A0
	b .S1 RETFF
	nop 5
"""

def gnu_build(src, link_vma):
    os.makedirs(SCRATCH,exist_ok=True); sp=os.path.join(SCRATCH,"u.s")
    open(sp,"w").write(src); lp=os.path.join(SCRATCH,"u.ld")
    open(lp,"w").write("OUTPUT_ARCH(tic6x)\nSECTIONS {\n  . = 0x%x; .text : { *(.text) }\n}\n"%link_vma)
    o,e,b=(os.path.join(SCRATCH,x) for x in ("u.o","u.elf","u.bin"))
    subprocess.run([AS,"-o",o,sp],check=True); subprocess.run([LD,"-T",lp,"-o",e,o],check=True)
    subprocess.run([OC,"-O","binary","--only-section=.text",e,b],check=True)
    return open(b,"rb").read()

if __name__ == "__main__":
    cave=gnu_build(SRC,CAVE); open(CBIN,"wb").write(cave)
    print("transport",len(cave),"B @0x%x .. 0x%x"%(CAVE,CAVE+len(cave)))
    assert CAVE+len(cave) < 0x1183fd00, "transport overruns COEFF!"
    vars_blob=b"\x00"*VARS_LEN; open("vars_rec.bin","wb").write(vars_blob)
    tmp=os.path.join(SCRATCH,"b1.dat"); tmp2=os.path.join(SCRATCH,"b2.dat")
    subprocess.run([sys.executable,"dsp_dat_tool.py","addrec",BASE,tmp,"--addr",A(CAVE),"--file",CBIN],check=True)
    subprocess.run([sys.executable,"dsp_dat_tool.py","addrec",tmp,tmp2,"--addr",A(VARS_ADDR),"--file","vars_rec.bin"],check=True)
    subprocess.run([sys.executable,"dsp_dat_tool.py","patch",tmp2,OUT,"--addr",A(HOOK),"--bytes",HOOKWORD],check=True)
    subprocess.run([sys.executable,"dsp_dat_tool.py","info",OUT],check=True)
    print("WROTE",OUT)
