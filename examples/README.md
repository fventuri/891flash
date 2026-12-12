# Examples

Reference client code for the community firmware patches.

## `ft891_scope.py`

A live **±24 kHz DSP-FFT panadapter + waterfall** for the FT-891, read entirely over CAT —
a working reference client for the **`ZS`** verb added by
[`../patches/ft891_scope.patch.json`](../patches/ft891_scope.patch.json).

This is a **live CAT client**, not a simulator or installer. Check [the
scope RAM issue](https://github.com/fventuri/891flash/issues/7) first.
It requires both patched boards. Close other CAT clients, select the Enhanced
port, match the baud rate, and run from this directory in a Python 3 virtual
environment. Replace the example device name with your own.

```sh
python3 -m pip install pyserial numpy kivy
python3 ft891_scope.py --port /dev/ttyUSB0      # 38400 8N1; radio in RX
```

Keys: `+`/`-` amplitude span · `0`–`4` temporal averaging (×2ᵏ) · `r` reset.

The two scope operations are implemented in `scope_set()` (arm, `ZS3`) and
`scope_read_raw()` (read a frame, `ZS7`) near the top of the file — everything else is just
drawing. If you're writing your own client in another language, start there and with
[`../docs/ZS_SCOPE_PROTOCOL.md`](../docs/ZS_SCOPE_PROTOCOL.md).

This script only **reads** a spectrum; it never transmits or
changes settings (beyond arming/disarming the scope and polling the mode with `MD0;`).
