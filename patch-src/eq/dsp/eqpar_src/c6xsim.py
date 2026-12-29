#!/usr/bin/env python3
"""Minimal straight-line C6x simulator for the eqpar hand-asm (verify offline, no HW flash).

Models ONLY the instruction subset eqpar uses, with correct functional-unit DELAY SLOTS so that
a read-before-result-ready scheduling bug is reproduced exactly (the point: catch mis-scheduling
before flashing).  Straight-line only (the single trailing `B B3` ends the run).

Latencies (result readable this many cycles after issue):
  LDW 5 (4 delay slots) ; MPYSP/ADDSP/INTSP/SPTRUNC 4 (3 delay slots) ; MV/ADD/MVKL/MVKH 1.
`||` puts an instruction in the same execute packet (same issue cycle) as the previous line.
`NOP n` consumes n cycles.
"""
import struct, re

def f2b(x):
    x = float(x)
    try:
        return struct.unpack("<I", struct.pack("<f", x))[0]
    except OverflowError:            # beyond float32 max -> IEEE saturates to +/-inf (as C6x MPYSP/ADDSP do)
        return 0x7F800000 if x > 0 else 0xFF800000
def b2f(b): return struct.unpack("<f", struct.pack("<I", b & 0xFFFFFFFF))[0]
def s32(b):
    b &= 0xFFFFFFFF
    return b - 0x100000000 if b & 0x80000000 else b
def to_i32(x):                       # SPTRUNC: float -> signed 32 (truncate toward zero, sat)
    import math
    if x != x: return 0              # NaN -> 0 (C6x gives 0 for NaN in SPTRUNC)
    if x == float('inf'):  return 0x7FFFFFFF
    if x == float('-inf'): return 0x80000000
    t = math.trunc(x)
    if t > 0x7FFFFFFF: t = 0x7FFFFFFF
    if t < -0x80000000: t = -0x80000000
    return t & 0xFFFFFFFF

LAT = {"LDW":5,"LDDW":5,"MPYSP":4,"ADDSP":4,"SUBSP":4,"INTSP":4,"SPTRUNC":4,
       "MV":1,"ADD":1,"SUB":1,"MVKL":1,"MVKH":1,"MVK":1,"STW":1,"NOP":0,"B":1,
       "AND":1,"OR":1,"XOR":1,"CMPEQ":1,"CMPGTU":1}

def parse(asm):
    """-> list of execute packets; each packet is a list of (op, unit, args, pred).
    pred is None, or ('A1', True/False) meaning execute iff reg != 0 / reg == 0 ([A1]/[!A1])."""
    packets = []
    for raw in asm.splitlines():
        line = raw.split(";")[0].rstrip()
        if not line.strip() or line.strip().endswith(":"): continue
        par = line.lstrip().startswith("||")
        line = line.lstrip()[2:].strip() if par else line.strip()
        if line.startswith("."): continue           # assembler directive (.global/.sect/.word/...)
        pred = None
        if line.startswith("["):                     # [A1]/[!A1] conditional-execute prefix
            pr, line = line[1:].split("]", 1)
            line = line.strip(); pr = pr.strip()
            neg = pr.startswith("!")
            pred = (pr[1:].strip() if neg else pr, not neg)   # (reg, exec_if_nonzero)
        toks = line.split(None, 1)
        op = toks[0].upper()
        rest = toks[1] if len(toks) > 1 else ""
        unit = ""
        m = re.match(r"(\.\S+)\s*(.*)", rest)
        if m: unit, rest = m.group(1), m.group(2)
        args = [a.strip() for a in rest.split(",")] if rest else []
        inst = (op, unit, args, pred)
        if par and packets: packets[-1].append(inst)
        else: packets.append([inst])
    return packets

def run(asm, mem, reg):
    """mem: dict addr->uint32.  reg: dict name->uint32 (A4/B4/A6 preset).  Mutates both."""
    commit = {}                                   # pending writes: list of (cycle, reg, val)
    pend = []
    T = 0
    def rd(r):
        if r.lstrip("-").isdigit(): return int(r) & 0xFFFFFFFF
        if r.startswith("0x"): return int(r, 16) & 0xFFFFFFFF
        return reg.get(r, 0)
    def apply_upto(cyc):
        for c, rr, vv in sorted([p for p in pend if p[0] <= cyc]):
            reg[rr] = vv & 0xFFFFFFFF
        pend[:] = [p for p in pend if p[0] > cyc]
    def addr_of(a):                               # *A5 / *+A6(12) / *+B4(8) / *A5++[2] (post-inc)
        m = re.match(r"\*(\+)?([AB]\d+)(\+\+|--)?(?:\[(\d+)\])?(?:\((-?\d+)\))?", a)
        base = m.group(2); baseval = reg.get(base, 0)
        off = int(m.group(5) or 0)
        eff = (baseval + off) & 0xFFFFFFFF      # effective addr = pre-increment base (+ const offset)
        if m.group(3):                           # post-increment: use addr, THEN advance base (words)
            step = int(m.group(4) or 1) * 4
            reg[base] = (baseval + (step if m.group(3) == "++" else -step)) & 0xFFFFFFFF
        return eff
    for pkt in parse(asm):
        apply_upto(T)                             # results that have committed are readable now
        writes = []
        maxlat = 1
        for op, unit, args, pred in pkt:
            if op == "NOP":
                maxlat = max(maxlat, 0);
                continue
            if pred is not None:                  # conditional execute: skip entirely if cond false
                preg, want_nz = pred
                if (reg.get(preg, 0) != 0) != want_nz:
                    continue
            if op == "B":                         # return
                apply_upto(T + 10); return
            if op in ("MVKL","MVKH"):
                dst = args[1]; full = int(args[0], 16) & 0xFFFFFFFF
                cur = reg.get(dst, 0)
                if op == "MVKL":                   # load const[15:0] into dst[15:0]
                    val = (cur & 0xFFFF0000) | (full & 0xFFFF)
                else:                              # MVKH: load const[31:16] into dst[31:16]
                    val = (cur & 0x0000FFFF) | (full & 0xFFFF0000)
                writes.append((dst, val)); continue
            if op == "MVK":                       # 16-bit sign-extended immediate -> dst
                imm = int(args[0], 0) & 0xFFFF
                val = imm - 0x10000 if imm & 0x8000 else imm
                writes.append((args[1], val & 0xFFFFFFFF)); continue
            if op == "LDW":
                writes.append((args[1], mem.get(addr_of(args[0]), 0))); maxlat = max(maxlat, LAT[op]); continue
            if op == "STW":
                mem[addr_of(args[1])] = rd(args[0]) & 0xFFFFFFFF; continue
            if op == "MV":
                writes.append((args[1], rd(args[0]))); continue
            if op == "ADD":
                writes.append((args[2], (s32(rd(args[0])) + s32(rd(args[1]))) & 0xFFFFFFFF)); continue
            if op in ("AND","OR","XOR"):
                a, b = rd(args[0]) & 0xFFFFFFFF, rd(args[1]) & 0xFFFFFFFF
                r = a & b if op=="AND" else (a | b if op=="OR" else a ^ b)
                writes.append((args[2], r)); continue
            if op == "CMPEQ":
                writes.append((args[2], 1 if (rd(args[0]) & 0xFFFFFFFF) == (rd(args[1]) & 0xFFFFFFFF) else 0)); continue
            if op == "CMPGTU":                    # unsigned args[0] > args[1]
                writes.append((args[2], 1 if (rd(args[0]) & 0xFFFFFFFF) > (rd(args[1]) & 0xFFFFFFFF) else 0)); continue
            if op == "INTSP":
                writes.append((args[1], f2b(float(s32(rd(args[0])))))); maxlat = max(maxlat, 4); continue
            if op == "SPTRUNC":
                writes.append((args[1], to_i32(b2f(rd(args[0]))))); maxlat = max(maxlat, 4); continue
            if op in ("MPYSP","ADDSP","SUBSP"):
                a, b = b2f(rd(args[0])), b2f(rd(args[1]))
                r = a*b if op=="MPYSP" else (a+b if op=="ADDSP" else b-a)
                writes.append((args[2], f2b(r))); maxlat = max(maxlat, 4); continue
            raise ValueError("unhandled op "+op)
        for dst, val in writes:
            pend.append((T + _lat(dst, pkt, writes), dst, val))
        # advance: NOP n consumes n cycles; otherwise the packet is 1 cycle
        nop = [i for i in pkt if i[0] == "NOP"]
        T += int(nop[0][2][0]) if (nop and nop[0][2]) else 1

def _lat(dst, pkt, writes):
    # latency = the op that produced dst
    for op, unit, args, pred in pkt:
        d = args[-1] if args else None
        if d == dst: return LAT.get(op,1)
    return 1
