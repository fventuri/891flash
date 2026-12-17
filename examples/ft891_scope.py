#!/usr/bin/env python3
"""
ft891_scope.py -- live ~24 kHz DSP-FFT panadapter + waterfall for the Yaesu FT-891,
read entirely over the CAT serial port.

This is a WORKING REFERENCE CLIENT for the "ZS" CAT verb added by the FT-891 DSP-FFT
Scope firmware patch (patches/ft891_scope.patch.json).  The complete wire protocol is
documented in docs/ZS_SCOPE_PROTOCOL.md -- and in this file it is just the two short
functions scope_set() / scope_read_raw() below.  Everything else here is only drawing,
so this is a good starting point if you want to write your own client in any language.

  ZS3 01 / ZS3 00   arm / disarm the scope                 (scope_set)
  ZS7              one-shot RAW spectrum frame (count+8 B)  (scope_read_raw)
  ZS4 SSS CCC      (optional) set transfer window           (scope_set_window)

A background thread arms the scope and polls ZS7 (~5-6 complete 512-bin frames/s), handing
the newest frame to a Kivy UI that draws a filled spectrum (top) with a frequency axis
(-24..+24 kHz, carrier at 0) and a dB amplitude scale, plus a scrolling waterfall (bottom,
one line per frame) on the same axis.  Waterfall palette, weak -> strong: black, dark blue,
light blue, green, yellow, orange, red, white.  It also polls MD0; for the operating mode so
the axis is placed correctly per mode (see K_BY_MODE and the protocol doc).

    python3 ft891_scope.py [--port /dev/ttyUSB0] [--baud 38400]

Keys:   +/- amplitude span    0-4 temporal averaging (x2^k)    r reset
Requires:  pyserial, numpy, kivy   (pip install pyserial numpy kivy)

The radio must be running the DSP-FFT Scope firmware (MAIN + DSP targets of
ft891_scope.patch.json) and be in RX.  CAT port = 38400 8N1 (the Enhanced/CAT USB port).
"""
import sys
import time
import re
import threading
import argparse
import numpy as np

import serial

from kivy.app import App                                   # noqa: E402
from kivy.clock import Clock                               # noqa: E402
from kivy.uix.widget import Widget                         # noqa: E402
from kivy.uix.boxlayout import BoxLayout                   # noqa: E402
from kivy.uix.label import Label                           # noqa: E402
from kivy.core.text import Label as CoreLabel              # noqa: E402
from kivy.core.window import Window                        # noqa: E402
from kivy.graphics import Color, Line, Rectangle, Mesh     # noqa: E402
from kivy.graphics.texture import Texture                  # noqa: E402

# ---- CLI (parse before Kivy sees argv, then hide our args from Kivy) --------------------
_ap = argparse.ArgumentParser(add_help=True)
_ap.add_argument("--port", default="/dev/ttyUSB0")
_ap.add_argument("--baud", type=int, default=38400)
_args, _rest = _ap.parse_known_args()
sys.argv = [sys.argv[0]] + _rest          # Kivy parses sys.argv itself; keep it clean


# ======================================================================================
# The ENTIRE "ZS" wire protocol is these two functions -- port them to any language.
# Full specification: docs/ZS_SCOPE_PROTOCOL.md
# ======================================================================================
FS_HZ = 96000.0      # DSP sample rate feeding the 1024-pt FFT (bin spacing = FS/1024 = 93.75 Hz)
CENTER_BIN = 256     # the tuned carrier lands in this bin (= Fs/4 = 24 kHz, the 3rd IF)


def scope_set(ser, on, retries=6):
    """Arm (on=True) or disarm the scope with CAT verb ZS3.  Command is 'ZS3' + two hex
    digits + ';'  (ZS301; = arm, ZS300; = disarm); the radio echoes 'ZS<hh>;' with the new
    state.  Returns True once that echo is seen."""
    val = 1 if on else 0
    for _ in range(retries):
        ser.reset_input_buffer()
        ser.write(("ZS3%02X;" % val).encode()); ser.flush()
        buf = b""; t0 = time.time()
        while b";" not in buf and time.time() - t0 < 1.5:
            c = ser.read(1)
            if c: buf += c
        s = buf.decode("latin1", "replace").strip()
        if s.startswith("ZS") and s.endswith(";"):
            try:
                if bytes.fromhex(s[2:-1]) == bytes([val]):
                    return True
            except ValueError:
                pass
    return False


def scope_set_window(ser, start, count, retries=6):
    """Set the ZS7 transfer window with CAT verb ZS4 (optional; see ZS_SCOPE_PROTOCOL.md 3.1).
    The next ZS7; then streams `count` bins starting at bin `start` instead of all 512 -- a
    narrower window gives a much higher frame rate (e.g. 16 bins ~= 113 fps vs ~7 fps full).
    Command is 'ZS4' + 3 hex start + 3 hex count + ';'; the radio clamps the values
    (start<=511, count 1..512, start+count<=512) and echoes the clamped pair, each 4 hex.
    Returns the (start, count) actually in effect, or None if no valid echo was seen.
    NOTE: every arm (ZS3 01) resets the window to full (0, 512); set the window after arming."""
    for _ in range(retries):
        ser.reset_input_buffer()
        ser.write(("ZS4%03X%03X;" % (start & 0xFFF, count & 0xFFF)).encode()); ser.flush()
        buf = b""; t0 = time.time()
        while b";" not in buf and time.time() - t0 < 1.5:
            c = ser.read(1)
            if c: buf += c
        s = buf.decode("latin1", "replace").strip()
        if s.startswith("ZS") and s.endswith(";"):
            try:
                b = bytes.fromhex(s[2:-1])
                if len(b) == 4:
                    return (b[0] << 8 | b[1], b[2] << 8 | b[3])
            except ValueError:
                pass
    return None


def scope_read_raw(ser, timeout=1.2, count=512):
    """Read one spectrum frame with CAT verb ZS7.  Unlike ordinary CAT replies the answer
    is RAW BINARY (not hex/ASCII), count+8 bytes when the scope is armed (520 for the full
    512-bin default):

        [A5][5A][00][FRAMECNT][MASK][count log-mag bytes][FRAMECNT][sum16_hi][sum16_lo]

    [A5][5A] is the sync preamble; the status byte is 0x00 = ok, 0xEE = scope is OFF.
    MASK == 0xFF means the frame is complete; FRAMECNT is sent twice (a tear guard -- the
    two must match), and sum16 = (sum of the count data bytes) & 0xFFFF.  Each data byte is
    a log-magnitude count (~0.376 dB per count; relative, not absolute dBm); the full 512
    bins span -24..+24 kHz around the dial with the carrier near bin 256.  `count` must match
    the window you set with scope_set_window() (default 512 = the full frame; reset on arm).

    Returns a dict: ok/off/err plus data/framecnt/mask/tear/complete/sum_ok/rx_sum/calc_sum.
    ok is True only when the frame is complete AND not torn AND the checksum matches."""
    ser.reset_input_buffer()
    ser.write(b"ZS7;"); ser.flush()
    t0 = time.time(); state = 0
    while time.time() - t0 < timeout:                 # sync on A5 5A
        c = ser.read(1)
        if not c:
            continue
        v = c[0]
        if state == 0:
            state = 1 if v == 0xA5 else 0
        elif state == 1:
            if v == 0x5A:
                state = 2; break
            state = 1 if v == 0xA5 else 0
    if state != 2:
        return {"ok": False, "err": "no A5 5A sync"}
    c = ser.read(1)
    if not c:
        return {"ok": False, "err": "no status byte"}
    status = c[0]
    if status == 0xEE:
        return {"ok": False, "off": True, "err": "SCOPE is OFF (send ZS3 01 to arm)"}
    if status != 0x00:
        return {"ok": False, "err": "bad status 0x%02x" % status}
    need = 1 + 1 + count + 1 + 2                       # fc, mask, data, fc, sum16
    buf = b""
    while len(buf) < need and time.time() - t0 < timeout:
        c = ser.read(need - len(buf))
        if c:
            buf += c
    if len(buf) < need:
        return {"ok": False, "err": "short frame (%d/%d B)" % (len(buf), need)}
    fc0 = buf[0]; mask = buf[1]; data = buf[2:2 + count]
    fc1 = buf[2 + count]; rx_sum = (buf[3 + count] << 8) | buf[4 + count]
    calc = sum(data) & 0xFFFF
    tear = (fc0 != fc1); complete = (mask == 0xFF); sum_ok = (rx_sum == calc)
    return {"ok": (sum_ok and not tear and complete), "data": data, "framecnt": fc0,
            "mask": mask, "tear": tear, "complete": complete,
            "sum_ok": sum_ok, "rx_sum": rx_sum, "calc_sum": calc}


NBINS = 512                                 # 1024-pt FFT -> 512 transported bins
WF_ROWS = 256                               # waterfall history depth (rows; ~45 s at ~5.5 fps)
FS = FS_HZ
CENTER = CENTER_BIN                          # carrier bin (= NBINS/2 = Fs/4 = 24 kHz)
HZ_PER_BIN = FS / (2 * NBINS)               # FFT is 2*NBINS-point; = 93.75 Hz at 512 bins
# Each ZS log-mag count is one truncated step of the float32 |X|^2 exponent (8 counts =
# |X|^2 x2 = one octave of power = 10*log10(2) = 3.01 dB), so one count ~= 0.376 dB.  The
# amplitude axis is relative dB over the tracked noise floor (no absolute dBm reference).
DB_PER_COUNT = 3.0103 / 8.0                 # = 0.3763 dB per log-mag count
TICKS_KHZ = [-24, -18, -12, -6, 0, 6, 12, 18, 24]

# Per-mode center offset K (Hz), from the law  RF = dial + K - scope_offset.
# MEASURED in the 5-mode RF<->scope calibration: USB/CW-U/AM/CW-L/LSB.
# The others are INFERRED from their sideband (data/RTTY -> parent SSB value;
# FM/AM variants -> 0) -- at worst a ~1.5 kHz axis shift in those modes.
K_BY_MODE = {
    "1": -1500,  # LSB      (measured)
    "2": +1500,  # USB      (measured)
    "3":  +848,  # CW-U     (measured)
    "4":     0,  # FM
    "5":     0,  # AM       (measured, K=0)
    "6": -1500,  # RTTY-LSB (inferred = LSB)
    "7":  -852,  # CW-R / CW-L (measured)
    "8": -1500,  # DATA-LSB (inferred = LSB)
    "9": +1500,  # RTTY-USB (inferred = USB)
    "A":     0,  # DATA-FM  (inferred = FM)
    "B":     0,  # FM-N
    "C": +1500,  # DATA-USB (inferred = USB)
    "D":     0,  # AM-N
}
MODE_NAME = {
    "1": "LSB", "2": "USB", "3": "CW-U", "4": "FM", "5": "AM", "6": "RTTY-L",
    "7": "CW-L", "8": "DATA-L", "9": "RTTY-U", "A": "DATA-FM", "B": "FM-N",
    "C": "DATA-U", "D": "AM-N",
}


# ======================================================================================
# Serial reader thread: arm the scope, stream ZS7 frames, publish the latest one.
# ======================================================================================
class ScopeReader(threading.Thread):
    def __init__(self, port, baud):
        super().__init__(daemon=True)
        self.port, self.baud = port, baud
        self._stop = threading.Event()
        self._lock = threading.Lock()
        self.frame = None          # list[512] of raw log-mag bytes
        self.framecnt = None
        self.fps = 0.0
        self.status = "connecting..."
        self.ser = None
        self.k_hz = 0.0            # per-mode center offset K (Hz); polled from MD0
        self.mode = None           # mode label (e.g. "USB"); None until first poll
        self._last_md = 0.0

    def run(self):
        try:
            self.ser = serial.Serial(self.port, self.baud, timeout=0.4)
        except Exception as e:
            self._set_status("serial open failed: %s" % e)
            return
        if not scope_set(self.ser, True):
            self._set_status("ZS3 arm not acked (scope firmware flashed? on RX?)")
            # keep going anyway -- it may just have missed the echo
        self._set_status("armed; reading ZS7...")
        tprev = time.time()
        ema = None
        while not self._stop.is_set():
            try:
                r = scope_read_raw(self.ser, timeout=1.0)
            except Exception as e:
                self._set_status("read error: %s" % e)
                time.sleep(0.2)
                continue
            now = time.time()
            if r.get("ok"):
                dt = now - tprev
                tprev = now
                if dt > 0:
                    inst = 1.0 / dt
                    ema = inst if ema is None else ema + (inst - ema) * 0.2
                with self._lock:
                    self.frame = list(r["data"])
                    self.framecnt = r["framecnt"]
                    self.fps = ema or 0.0
                    self.status = "live"
            elif r.get("off"):
                self._set_status("scope OFF -- re-arming")
                scope_set(self.ser, True)
            # else: a dropped/teared read -- just try again; frames come ~13/s
            if now - self._last_md > 1.5:        # refresh mode/K (user changes it rarely)
                self._last_md = now
                self._poll_mode()
            time.sleep(0.003)
        # clean shutdown: disarm + close
        try:
            if self.ser:
                scope_set(self.ser, False)
                self.ser.close()
        except Exception:
            pass

    def _set_status(self, s):
        with self._lock:
            self.status = s

    def _poll_mode(self):
        # Ask the radio its operating mode (MD0;) and map it to the center offset K.
        # Runs between ZS7 reads (each of which resets the input buffer first), so a
        # stray [FF][B0] frame or our own reply left over does no harm. Reply = "MD0<d>;".
        try:
            self.ser.reset_input_buffer()
            self.ser.write(b"MD0;"); self.ser.flush()
            buf = b""; t0 = time.time()
            while time.time() - t0 < 0.3:
                c = self.ser.read(16)
                if c:
                    buf += c
                    m = re.search(rb"MD0(.);", buf)
                    if m:
                        d = chr(m.group(1)[0]).upper()
                        with self._lock:
                            self.mode = MODE_NAME.get(d, "?" + d)
                            self.k_hz = float(K_BY_MODE.get(d, 0))
                        return
        except Exception:
            pass

    def snapshot(self):
        with self._lock:
            return (self.frame, self.framecnt, self.fps, self.status,
                    self.k_hz, self.mode)

    def stop(self):
        self._stop.set()


# ======================================================================================
# The panadapter widget.
# ======================================================================================
class ScopeWidget(Widget):
    BG = (0.05, 0.06, 0.08)
    GRID = (0.18, 0.20, 0.24)
    CARRIER = (0.45, 0.30, 0.12)
    FILL = (0.16, 0.17, 0.19, 0.90)      # dark grey fill under the trace
    LINE = (0.25, 1.00, 0.40)            # bright green trace
    PEAK = (1.0, 0.85, 0.25)
    TEXT = (0.75, 0.80, 0.85)

    def __init__(self, reader, **kw):
        super().__init__(**kw)
        self.reader = reader
        self.floor = None          # tracked noise floor (log-mag byte), slow EMA
        self._top = None           # tracked ceiling (fast attack / slow release to fit peaks)
        self.span = 120.0          # fixed reference span above the floor ("ref level")
                                   # wide enough that the (AM/SSB) passband noise sits low
                                   # and real signals have headroom; tune live with +/-
        self.navg = 1              # temporal averaging LENGTH (1=off); = 2**key, keys 0/1/2/3/4
        self.avg = None            # running averaged frame (floats)
        self.last_fc = -1          # last framecnt averaged (avoid re-averaging repeats)
        # waterfall: (WF_ROWS x NBINS x RGB) ring, newest row at the top, one line/second
        self.lut = self._wf_palette()
        self.wf = np.zeros((WF_ROWS, NBINS, 3), np.uint8)
        self.wf_tex = Texture.create(size=(NBINS, WF_ROWS), colorfmt="rgb")
        self.wf_tex.mag_filter = "linear"
        self.wf_tex.min_filter = "linear"
        self.wf_last_fc = -1       # last framecnt pushed to the waterfall (one line/new frame)
        self.bind(size=lambda *a: None, pos=lambda *a: None)
        Window.bind(on_key_down=self._on_key)
        Clock.schedule_interval(self.refresh, 1 / 30.0)

    @staticmethod
    def _wf_palette():
        # 256-entry RGB LUT, weakest -> strongest:
        # black -> dark blue -> light blue -> green -> yellow -> orange -> red -> white
        stops = [(0.00, (0, 0, 0)), (0.14, (0, 0, 120)), (0.29, (0, 130, 255)),
                 (0.43, (0, 200, 70)), (0.57, (235, 235, 0)), (0.71, (255, 140, 0)),
                 (0.86, (235, 0, 0)), (1.00, (255, 255, 255))]
        lut = np.zeros((256, 3), np.uint8)
        for i in range(256):
            t = i / 255.0
            for j in range(len(stops) - 1):
                t0, c0 = stops[j]
                t1, c1 = stops[j + 1]
                if t0 <= t <= t1:
                    f = (t - t0) / (t1 - t0) if t1 > t0 else 0.0
                    lut[i] = [int(round(c0[m] + (c1[m] - c0[m]) * f)) for m in range(3)]
                    break
        return lut

    # --- vertical scale: bottom = tracked noise floor, top = floor + span ---
    #   The floor is a low percentile (not min), so a signal peak can't pull it up, and it
    #   tracks slowly so the baseline is steady.  The top is EXACTLY floor+span (the user's
    #   amplitude zoom via +/-), with no peak auto-expansion -- so +/- is always responsive
    #   and a signal taller than the span simply clips at the top of the spectrum pane.
    def _scale(self, frame):
        s = sorted(frame)
        flo = s[len(s) * 15 // 100]            # 15th-percentile noise floor (robust to peaks)
        if self.floor is None:
            self.floor = float(flo)
        self.floor += (flo - self.floor) * 0.05
        return self.floor, self.floor + self.span

    def _on_key(self, _win, _key, _sc, codepoint, _mods):
        if codepoint in ("+", "="):
            self.span = max(8.0, self.span - 6)    # taller signals (zoom amplitude in)
        elif codepoint in ("-", "_"):
            self.span += 6                          # flatter (zoom amplitude out)
        elif codepoint == "r":
            self.floor, self._top, self.span = None, None, 120.0
            self.wf[:] = 0                          # clear the waterfall too
        elif codepoint in ("0", "1", "2", "3", "4"):
            # key = log2 of the averaging length: 0 -> 1 (off), 1 -> 2, 2 -> 4, 3 -> 8, 4 -> 16
            self.navg = 1 << int(codepoint)

    def _text(self, s, x, y, color, size=13, anchor="left"):
        lbl = CoreLabel(text=s, font_size=size)
        lbl.refresh()
        tex = lbl.texture
        w, h = tex.size
        if anchor == "center":
            x -= w / 2
        elif anchor == "right":
            x -= w
        Color(*color)
        Rectangle(texture=tex, size=(w, h), pos=(x, y))

    def refresh(self, _dt):
        frame, fc, fps, status, k_hz, mode = self.reader.snapshot()
        x0, y0, w, h = self.x, self.y, self.width, self.height
        pad_b, pad_t = 26, 22           # room for freq axis / readout
        gap = 6
        avail = h - pad_b - pad_t                   # total drawable height
        wf_h = max(40, int(avail * 0.45))           # waterfall ~45% (spectrum made shorter)
        spec_h = max(40, avail - wf_h - gap)        # spectrum pane (top)
        wf_y = y0 + pad_b                           # waterfall pane (bottom, above freq labels)
        spec_y = wf_y + wf_h + gap

        # RF axis: the receiver's net conversion is inverting (RF + IF = const), so a bin's
        # RF offset from the dial is  rfoff = K - (bin-CENTER)*HZ_PER_BIN  (law RF=dial+K-scope_off).
        # Plot each bin at its RF offset on a fixed +-24 kHz axis -> RF increases left->right and
        # the per-mode K (SSB/CW) shifts the trace while the kHz grid stays pinned to the dial.
        HALFSPAN = CENTER * HZ_PER_BIN              # = 24000 Hz (bin 0..NBINS span)

        def xoff(rf_hz):
            fr = (rf_hz + HALFSPAN) / (2.0 * HALFSPAN)
            fr = 0.0 if fr < 0.0 else (1.0 if fr > 1.0 else fr)
            return x0 + fr * w

        def rfoff(k):
            return k_hz - (k - CENTER) * HZ_PER_BIN

        def bx(k):
            return xoff(rfoff(k))

        self.canvas.clear()
        with self.canvas:
            # background
            Color(*self.BG)
            Rectangle(pos=(x0, y0), size=(w, h))

            # frequency grid through both panes + labels at the very bottom
            for khz in TICKS_KHZ:
                gx = xoff(khz * 1000.0)
                Color(*(self.CARRIER if khz == 0 else self.GRID))
                Line(points=[gx, wf_y, gx, spec_y + spec_h], width=1)
                self._text("%+d" % khz, gx, y0 + 4, self.TEXT, 12, "center")

            if not frame:
                self._text(status, x0 + w / 2, spec_y + spec_h / 2,
                           self.TEXT, 16, "center")
                return

            # temporal (video) averaging -- EMA with length self.navg, in the log-mag byte
            # domain.  Updated only on a NEW frame (framecnt change) so the 30 Hz redraw of a
            # repeated ~5.5 Hz frame does not over-smooth.  navg=1 -> trace follows the frame
            # exactly (no averaging); 2/4/8/16 progressively steady the display.
            if (self.avg is None or len(self.avg) != len(frame)
                    or self.navg == 1 or fc != self.last_fc):
                if (self.avg is None or len(self.avg) != len(frame)
                        or self.navg == 1):
                    self.avg = [float(v) for v in frame]
                else:
                    a = 1.0 / self.navg
                    av = self.avg
                    for i in range(len(frame)):
                        av[i] += (frame[i] - av[i]) * a
                self.last_fc = fc
            af = self.avg

            vmn, vmx = self._scale(af)
            span = vmx - vmn

            def py(v):
                return spec_y + max(0.0, min(1.0, (v - vmn) / span)) * spec_h

            # amplitude grid: horizontal lines every 10 dB, noise floor = 0 dB reference
            # (counts -> dB via DB_PER_COUNT; axis is relative, not absolute dBm)
            db_top = span * DB_PER_COUNT
            d = 0.0
            while d <= db_top:
                gy = py(vmn + d / DB_PER_COUNT)
                Color(*self.GRID)
                Line(points=[x0, gy, x0 + w, gy], width=1)
                self._text("%d dB" % int(d), x0 + 4, gy + 1, self.TEXT, 10, "left")
                d += 10.0

            # filled spectrum (triangle strip from baseline to trace)
            verts, idx = [], []
            for k in range(NBINS):
                px = bx(k)
                verts += [px, spec_y, 0, 0, px, py(af[k]), 0, 0]
                idx += [2 * k, 2 * k + 1]
            Color(*self.FILL)
            Mesh(vertices=verts, indices=idx, mode="triangle_strip")

            # bright outline
            pts = []
            for k in range(NBINS):
                px = bx(k)
                pts += [px, py(af[k])]
            Color(*self.LINE)
            Line(points=pts, width=0.5)

            # --- waterfall: add a line per NEW frame (~5-6/s, same rate as the spectrum),
            # colour-mapped by the palette.  Gated on framecnt so a repeated frame (the 30 Hz
            # redraw of a ~5.5 Hz source) doesn't push duplicate lines.  Levels use the stable
            # floor/span (not the expanding ceiling) so colours don't breathe on a strong carrier.
            if fc is not None and fc != self.wf_last_fc:
                self.wf_last_fc = fc
                base = self.floor if self.floor is not None else vmn
                rng = self.span if self.span > 1e-6 else 1.0
                nrm = (np.asarray(af, dtype=np.float32) - base) / rng
                ix = np.clip(nrm * 255.0, 0, 255).astype(np.uint8)
                self.wf = np.roll(self.wf, -1, axis=0)   # scroll down; newest -> top row
                self.wf[-1] = self.lut[ix]               # colour row, one RGB per bin
                self.wf_tex.blit_buffer(self.wf.tobytes(), colorfmt="rgb",
                                        bufferfmt="ubyte")

            # draw the waterfall aligned to the spectrum's frequency axis: bins span the full
            # width but RF increases left->right, so the texture is flipped horizontally
            # (bin 0 at the right); the per-mode K shifts the whole pane by dx like the trace.
            dx = (k_hz / (2.0 * HALFSPAN)) * w
            Color(1, 1, 1, 1)
            Rectangle(texture=self.wf_tex, pos=(x0 + dx, wf_y), size=(w, wf_h),
                      tex_coords=[1, 0, 0, 0, 0, 1, 1, 1])
            # faint frequency ticks over the waterfall (so it is still readable)
            for khz in TICKS_KHZ:
                gx = xoff(khz * 1000.0)
                Color(self.GRID[0], self.GRID[1], self.GRID[2], 0.45)
                Line(points=[gx, wf_y, gx, wf_y + wf_h], width=1)

            # peak (used for the text readout only; no on-screen marker)
            pk_bin = max(range(NBINS), key=lambda k: af[k])
            pk_hz = rfoff(pk_bin)                     # RF offset from dial (K-aware)

            # readout (amplitudes in dB over the tracked noise floor)
            scale = "span %.0f dB" % (self.span * DB_PER_COUNT)
            avgstr = "avg %dx" % self.navg if self.navg > 1 else "avg off"
            modestr = "%s K%+d" % (mode, int(k_hz)) if mode else "mode?"
            self._text(
                "FRAME %s   %4.1f fps   %s   peak %+.1f kHz (%+.0f dB)   [%s  %s]   %s"
                % (fc if fc is not None else "-", fps, modestr, pk_hz / 1000.0,
                   (af[pk_bin] - vmn) * DB_PER_COUNT, scale, avgstr, status),
                x0 + 8, y0 + h - pad_t + 3, self.TEXT, 13, "left")
            # key hint (top-right, on the readout line -- off the bottom freq labels)
            self._text("+/- span   0-4 avg   r reset",
                       x0 + w - 8, y0 + h - pad_t + 3, (0.55, 0.60, 0.66), 11, "right")


class ScopeApp(App):
    def __init__(self, port, baud, **kw):
        super().__init__(**kw)
        self.reader = ScopeReader(port, baud)

    def build(self):
        Window.clearcolor = (0.03, 0.03, 0.04, 1)
        root = BoxLayout(orientation="vertical")
        root.add_widget(Label(text="FT-891 DSP-FFT scope  (ZS over CAT)",
                              size_hint_y=None, height=24, color=(0.8, 0.85, 0.9, 1)))
        root.add_widget(ScopeWidget(self.reader))
        self.reader.start()
        return root

    def on_stop(self):
        self.reader.stop()
        self.reader.join(timeout=2.0)


def main():
    ScopeApp(_args.port, _args.baud).run()


if __name__ == "__main__":
    main()
