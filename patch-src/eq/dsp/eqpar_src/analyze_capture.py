#!/usr/bin/env python3
"""Pairs with the DEBUG DSP image AH065_V0205_eqdual_dbg.dat (EQPAR_DEBUG=1 build).

That image instruments BAND 0: each sample it logs {y, na1*y1, na2*y2} to a capture buffer in free
L2, and FREEZES the buffer on the first block whose |y| crosses 2^DBG_EXP (the runaway onset).
This tool engages a band-0 config over CAT, waits for the freeze, ZED-dumps the buffer, and checks
each logged HW feedback product against the IEEE-single recompute of na*y (using y1[i]=y[i-1],
y2[i]=y[i-2] from the logged y[] itself).  The FIRST sample where HW != na*y is where real-silicon
arithmetic deviates from the math -- and y there is the amplitude threshold.  (See PARAMETRIC_EQ_STABILITY.md 7.)

  python3 eqpar_src/analyze_capture.py 1000 1.0 -12          # engage 1kHz Q1 -12dB on band0, wait, analyze
  python3 eqpar_src/analyze_capture.py 1000 1.0 -12 --wait 60 --exp 23
  python3 eqpar_src/analyze_capture.py --dump-only           # just dump+analyze whatever is frozen now
  python3 eqpar_src/analyze_capture.py --rearm               # clear the freeze latch, keep running
"""
import argparse, os, sys, time, struct
import numpy as np
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.dirname(HERE))
import eqpar_host as H
import rbj
try: import serial
except ImportError: sys.exit("pip install pyserial")

CAP_FROZEN = 0x1183FE60
CAP_BLKCTR = 0x1183FE64
CAP_DATA   = 0x1183FE68          # 32 * {y, na1y1, na2y2} f32
PSTATE     = 0x1183E67C
NS = 32
F32 = np.float32

def zed(ser, addr, n):
    for _ in range(6):
        ser.reset_input_buffer()
        ser.write(("ZED%08X%02X;" % (addr, n)).encode()); time.sleep(0.03)
        r = ser.read(128).decode("latin1", "replace")
        i = r.find("ZED"); j = r.find(";", i)
        if i >= 0 and j >= 0:
            try:
                b = bytes.fromhex(r[i+3:j])
                if len(b) == n: return b
            except ValueError: pass
        time.sleep(0.03)
    return None

def read_u32(ser, addr):
    b = zed(ser, addr, 4);  return struct.unpack("<I", b)[0] if b else None

def dump_block(ser, addr, total):
    out = bytearray(); off = 0
    while off < total:
        n = min(24, total - off); b = zed(ser, addr + off, n)
        if b is None: return None
        out += b; off += n
    return bytes(out)

def analyze(cap_bytes, na1, na2, exp_k):
    """cap_bytes = 96 f32 (32 samples x {y, na1-register A19, na2-register A20}).  Shows the actual
    coefficient-register contents at the feedback multiply vs the COEF-memory values."""
    w = struct.unpack("<96f", cap_bytes)
    y    = [w[3*i+0] for i in range(NS)]
    na1r = [w[3*i+1] for i in range(NS)]   # A19 (na1 register) as seen each sample
    na2r = [w[3*i+2] for i in range(NS)]   # A20 (na2 register) as seen each sample
    print("  COEF-mem na1=%.8g  na2=%.8g   freeze thresh=2^%d=%.3e" % (na1, na2, exp_k, 2.0**exp_k))
    print("  %-3s %-15s %-15s %-15s %s" % ("i","y[i]","na1 reg (A19)","na2 reg (A20)","flags"))
    na1_bad = na2_bad = 0
    for i in range(NS):
        fl = ""
        if na1r[i] != F32(na1): fl += "na1! "; na1_bad += 1
        if na2r[i] != F32(na2): fl += "na2! "; na2_bad += 1
        if na2r[i] == 0.0:      fl += "na2=0 "
        print("  %-3d %-+15.6e %-+15.8f %-+15.8f %s" % (i, y[i], na1r[i], na2r[i], fl or "."))
    print()
    print("  samples where na1 register != COEF memory: %d/%d" % (na1_bad, NS))
    print("  samples where na2 register != COEF memory: %d/%d" % (na2_bad, NS))
    na2vals = sorted(set(round(v,6) for v in na2r))
    print("  distinct na2-register values seen: %s" % na2vals)
    if na2_bad and not na1_bad:
        if all(v == 0.0 for v in na2r):
            print("  => the na2 REGISTER (A20) holds 0 for the whole block while memory=%.6f and na1 is fine." % na2)
            print("     The na2 coefficient LOAD is dropping -- the last coeff LDW (*+B4(16),A20) is the fault,")
            print("     or A20 is being clobbered before the feedback multiply.  (NOT the MPYSP, NOT y2, NOT na1.)")
        else:
            print("  => the na2 REGISTER (A20) holds a WRONG non-zero value -- stale coefficient read.")
    elif not na2_bad:
        print("  => na2 register MATCHES memory here -- if na2*y2 was still 0, suspect the MPYSP; else this")
        print("     block did not drop the term.")
    else:
        print("  => both na1 and na2 registers deviate -- broad coefficient-load problem.")

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("f0", nargs="?", type=float, default=1000.0)
    ap.add_argument("Q",  nargs="?", type=float, default=1.0)
    ap.add_argument("gain", nargs="?", type=float, default=-12.0)
    ap.add_argument("--port", default="/dev/ttyUSB0"); ap.add_argument("--baud", type=int, default=38400)
    ap.add_argument("--wait", type=float, default=45.0, help="seconds to wait for the freeze")
    ap.add_argument("--exp", type=int, default=23, help="DBG_EXP the image was built with (for the printout)")
    ap.add_argument("--dump-only", action="store_true", help="don't engage; dump+analyze current frozen buffer")
    ap.add_argument("--rearm", action="store_true", help="clear the freeze latch and exit")
    a = ap.parse_args()

    if a.rearm:
        H.raw_poke(a.port, a.baud, CAP_FROZEN, b"\x00\x00\x00\x00")
        print("freeze latch cleared (CAP_FROZEN=0); capture re-armed."); return

    ser = serial.Serial(a.port, a.baud, timeout=0.6)
    try:
        na1 = na2 = None
        if not a.dump_only:
            H.raw_poke(a.port, a.baud, CAP_FROZEN, b"\x00\x00\x00\x00")   # re-arm
            time.sleep(0.2)
            b0,b1,b2,na1m,na2m = struct.unpack("<5f", rbj.coeffs_le(a.f0, a.Q, a.gain))
            na1, na2 = na1m, na2m
            H.set_mode(a.port, a.baud, 2, native=True)
            H.set_band(a.port, a.baud, 0, a.f0, a.Q, a.gain, native=True)  # ZE4, engages MODE=2
            print("engaged band0 %gHz Q%g %+gdB; waiting up to %.0fs for runaway onset..."
                  % (a.f0, a.Q, a.gain, a.wait))
            t0 = time.time(); last = 0
            while time.time() - t0 < a.wait:
                fr = read_u32(ser, CAP_FROZEN)
                if fr: print("  FROZEN at t=%.0fs (onset block captured)" % (time.time()-t0)); break
                if time.time() - last > 3:
                    bc = read_u32(ser, CAP_BLKCTR)
                    st = dump_block(ser, PSTATE, 16)
                    mx = max(abs(v) for v in struct.unpack("<4f", st)) if st else -1
                    print("  t=%2.0fs blkctr=%s max|state|=%.2e (not yet frozen)" % (time.time()-t0, bc, mx))
                    last = time.time()
                time.sleep(0.05)
            else:
                print("  did NOT freeze within %.0fs -- the runaway didn't fire (try a different config/"
                      "stronger signal, or lower --exp in a rebuild)." % a.wait)
        if na1 is None:   # dump-only: recover coeffs from the live COEF table (band 0)
            cb = dump_block(ser, 0x1183E640, 20)
            _,_,_,na1,na2 = struct.unpack("<5f", cb)
        cap = dump_block(ser, CAP_DATA, 96*4)
        if cap is None: print("capture dump FAILED"); return
        print("\n--- captured onset block (band 0) ---")
        analyze(cap, na1, na2, a.exp)
    finally:
        ser.close()

if __name__ == "__main__":
    main()
