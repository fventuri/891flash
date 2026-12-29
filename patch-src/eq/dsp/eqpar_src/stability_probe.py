#!/usr/bin/env python3
"""FT-891 parametric-EQ STABILITY PROBE (recreated 2026-12-23; scratchpad originals were lost).

Engages parametric band configs over CAT and polls the DSP DF-I feedback state to detect/measure the
input-triggered runaway (see ../PARAMETRIC_EQ_STABILITY.md).  State PSTATE @0x1183E67C, band b @ +b*16,
{x1,x2,y1,y2} float32; y1,y2 are the feedback that runs away (normal ~1e6, runaway plateaus ~2.1e9,
clamped builds cap near 2^25=3.35e7).

Modes:
  sweep                 reproduce the §2 table: a Q/depth grid at 1 kHz on band 0, ~DWELL s each
  soak    Q GAIN SECS   hold one 1 kHz config on band 0 and report the running max/elevated/railed
  monitor F0 Q GAIN S   same as soak but you pass f0 too
All leave the radio at MODE=0 bypass + bands identity when done.  CAT /dev/ttyUSB0 @ 38400.

  python3 eqpar_src/stability_probe.py sweep
  python3 eqpar_src/stability_probe.py soak 0.7 -6 30
  python3 eqpar_src/stability_probe.py monitor 1000 2 -24 60 --allbands
"""
import argparse, os, sys, time, struct
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.dirname(HERE))          # so we can import eqpar_host
import eqpar_host as H
try: import serial
except ImportError: sys.exit("pip install pyserial")

PSTATE = 0x1183E67C
ELEV   = 1e7       # |state| above this = a runaway in progress (normal ~1.3e6)
RAIL   = 1e9       # |state| above this = railed to ~int32 saturation (the old un-clamped buzz)

def _zed(ser, addr, n):
    """One ZED peek on an already-open serial port; returns n bytes or None."""
    ser.reset_input_buffer()
    ser.write(("ZED%08X%02X;" % (addr, n)).encode())
    time.sleep(0.03)
    r = ser.read(128).decode("latin1", "replace")
    i = r.find("ZED"); j = r.find(";", i)
    if i < 0 or j < 0: return None
    try:
        b = bytes.fromhex(r[i+3:j])
        return b if len(b) == n else None
    except ValueError:
        return None

def read_state(ser, allbands=False):
    """Return list of float32 state values (band0 {x1,x2,y1,y2}, or all 3 bands if allbands)."""
    vals = []
    nbytes = 48 if allbands else 16
    off = 0
    while off < nbytes:
        n = min(16, nbytes - off)
        b = None
        for _ in range(4):
            b = _zed(ser, PSTATE + off, n)
            if b: break
        if not b: return None
        vals += list(struct.unpack("<%df" % (n // 4), b))
        off += n
    return vals

def monitor(ser, label, secs):
    t0 = time.time(); mx = 0.0; elev = 0; rail = 0; bad = 0; reads = 0; last = 0
    while time.time() - t0 < secs:
        v = read_state(ser, allbands=False)
        reads += 1
        if v:
            for x in v:
                a = abs(x)
                if x != x or a == float("inf"): bad += 1
                else:
                    if a > mx: mx = a
                    if a > RAIL: rail += 1
            if max(abs(x) for x in v if x == x) > ELEV: elev += 1
        if time.time() - last > 10:
            ser.reset_input_buffer(); ser.write(b"SM0;"); time.sleep(0.12)
            sm = ser.read(16).decode("latin1", "replace").strip()
            print("   t=%2.0fs max|st|=%.2e elev=%d railed=%d nonfin=%d SM=%s"
                  % (time.time()-t0, mx, elev, rail, bad, sm), flush=True)
            last = time.time()
        time.sleep(0.03)
    pct = 100.0 * elev / max(reads, 1)
    verdict = ("STABLE" if (mx < 5e6 and bad == 0) else
               ("RAILED" if rail else ("UNSTABLE" if mx > ELEV else "marginal")))
    print("   => %-18s max|st|=%.3e  elev=%4.0f%%  railed=%d  nonfin=%d  %s"
          % (label, mx, pct, rail, bad, verdict), flush=True)
    return verdict

def engage(port, baud, n, f0, Q, g):
    H.set_band(port, baud, n, f0, float(Q), float(g), native=True)   # ZE4, auto MODE=2

def reset(port, baud):
    for n in range(3): H.set_band(port, baud, n, 1000, 1.0, 0.0, native=True)
    H.set_mode(port, baud, 0, native=True)                            # bypass

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", default="/dev/ttyUSB0"); ap.add_argument("--baud", type=int, default=38400)
    ap.add_argument("--dwell", type=float, default=12.0, help="seconds per sweep point")
    ap.add_argument("--allbands", action="store_true", help="poll all 3 bands' state (slower)")
    sub = ap.add_subparsers(dest="cmd", required=True)
    sub.add_parser("sweep")
    p = sub.add_parser("soak");    p.add_argument("Q", type=float); p.add_argument("gain", type=float); p.add_argument("secs", type=float)
    p = sub.add_parser("monitor"); p.add_argument("f0", type=float); p.add_argument("Q", type=float); p.add_argument("gain", type=float); p.add_argument("secs", type=float)
    a = ap.parse_args()
    H.set_mode(a.port, a.baud, 2, native=True)        # parametric
    for n in range(3): H.set_band(a.port, a.baud, n, 1000, 1.0, 0.0, native=True)
    ser = serial.Serial(a.port, a.baud, timeout=0.6)
    try:
        if a.cmd == "sweep":
            print("1 kHz Q/depth sweep on band 0 (dwell %.0fs each). Normal state ~1.3e6; runaway caps near 2^25.\n"
                  % a.dwell, flush=True)
            grid = [(0.7,-6),(0.7,-12),(0.7,-24),(1.0,-6),(1.0,-12),(1.0,-24),(2.0,-12),(2.0,-24),(4.0,-24)]
            for Q, g in grid:
                engage(a.port, a.baud, 0, 1000, Q, g); time.sleep(0.3)
                monitor(ser, "1kHz Q%g %+gdB" % (Q, g), a.dwell)
                H.set_band(a.port, a.baud, 0, 1000, 1.0, 0.0, native=True); time.sleep(0.2)
        elif a.cmd == "soak":
            engage(a.port, a.baud, 0, 1000, a.Q, a.gain); time.sleep(0.3)
            monitor(ser, "1kHz Q%g %+gdB" % (a.Q, a.gain), a.secs)
        elif a.cmd == "monitor":
            engage(a.port, a.baud, 0, a.f0, a.Q, a.gain); time.sleep(0.3)
            monitor(ser, "%gHz Q%g %+gdB" % (a.f0, a.Q, a.gain), a.secs)
    finally:
        ser.close(); reset(a.port, a.baud)
        print("reset: bands identity, MODE=0 bypass (clean audio).", flush=True)

if __name__ == "__main__":
    main()
