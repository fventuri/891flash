# Examples

Reference client code for the community firmware patches.

## `ft891_scope.py`

A live **~24 kHz DSP-FFT panadapter + waterfall** for the FT-891, read entirely over CAT —
a working reference client for the **`ZS`** verb added by
[`../patches/ft891_scope.patch.json`](../patches/ft891_scope.patch.json).

```sh
pip install pyserial numpy kivy
python3 ft891_scope.py --port /dev/ttyUSB0      # 38400 8N1; radio in RX
```

Keys: `+`/`-` amplitude span · `0`–`4` temporal averaging (×2ᵏ) · `r` reset.

The entire wire protocol it uses is the two functions `scope_set()` (arm, `ZS3`) and
`scope_read_raw()` (read a frame, `ZS7`) near the top of the file — everything else is just
drawing. If you're writing your own client in another language, start there and with
[`../docs/ZS_SCOPE_PROTOCOL.md`](../docs/ZS_SCOPE_PROTOCOL.md).

Requires the radio to be running the DSP-FFT Scope firmware (both the MAIN and DSP targets of
`ft891_scope.patch.json`). This script only **reads** a spectrum; it never transmits or
changes settings (beyond arming/disarming the scope and polling the mode with `MD0;`).
