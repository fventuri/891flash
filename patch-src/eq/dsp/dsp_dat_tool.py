#!/usr/bin/env python3
"""
FT-891 DSP firmware (.dat) tool — parse / patch / repack TI boot-table images.

The .dat (e.g. AH065_V0205.dat) is a TI COFF boot-table image loaded into the
TMS320C6746 L2 SRAM. Layout (all little-endian):

    [0x00] size      (0x0001E564 for AH065_V0205)
    [0x04] checksum  = sum(bytes[0x08:]) & 0xFFFFFFFF
    [0x08] entry     (0x11816F00)
    [0x0C] records:  repeated { [size:4][load_addr:4][data:size] }
                     terminated by a record with size == 0 (its load_addr word
                     is the final 4 bytes of the file).

This tool does NOT change the flash transport (that is ft891_flash.py --dsp);
it only edits the image on disk. After any payload edit it fixes the checksum.

Usage:
    dsp_dat_tool.py info    IN.dat
    dsp_dat_tool.py verify  IN.dat            # zero-change repack == IN, byte-for-byte
    dsp_dat_tool.py patch   IN.dat OUT.dat --addr 0x11817400 --file blob.bin [--offset N]
    dsp_dat_tool.py patch   IN.dat OUT.dat --addr 0x11817400 --bytes DEADBEEF [--offset N]

`patch` overwrites bytes within the record that contains --addr (in place; it
never changes record sizes/addresses), then recomputes the checksum.
"""
import struct, sys, argparse

HDR = 0x0C  # first record offset

def load(path):
    return bytearray(open(path, "rb").read())

def parse_records(d):
    """Return list of (rec_file_off, data_file_off, size, load_addr)."""
    recs = []
    off = HDR
    while off + 8 <= len(d):
        size, la = struct.unpack_from("<II", d, off)
        if size == 0:
            break
        recs.append((off, off + 8, size, la))
        off += 8 + size
    return recs, off  # off points at the terminator

def calc_checksum(d):
    return sum(d[0x08:]) & 0xFFFFFFFF

def fix_checksum(d):
    struct.pack_into("<I", d, 0x04, calc_checksum(d))

def cmd_info(args):
    d = load(args.infile)
    size, cks, entry = struct.unpack_from("<III", d, 0)
    print(f"file length : {len(d)} (0x{len(d):x})")
    print(f"[0x00] size : 0x{size:08x}")
    print(f"[0x04] cksum: 0x{cks:08x}   recompute=0x{calc_checksum(d):08x}  "
          f"{'OK' if cks == calc_checksum(d) else 'MISMATCH'}")
    print(f"[0x08] entry: 0x{entry:08x}")
    recs, term = parse_records(d)
    for i, (ro, do, sz, la) in enumerate(recs):
        print(f"  rec {i:2d}  fileoff 0x{do:06x}  load 0x{la:08x}  size 0x{sz:06x} "
              f"(ends 0x{la+sz:08x})")
    print(f"  terminator @fileoff 0x{term:06x};  records end 0x{term+4:x} of 0x{len(d):x}")

def cmd_verify(args):
    d = load(args.infile)
    d2 = bytearray(d)
    fix_checksum(d2)           # recompute in place with no payload change
    ok = bytes(d2) == bytes(d)
    print(f"zero-change repack identical: {ok}")
    sys.exit(0 if ok else 1)

def find_record(d, addr):
    for ro, do, sz, la in parse_records(d)[0]:
        if la <= addr < la + sz:
            return do, sz, la
    raise SystemExit(f"error: address 0x{addr:08x} is not inside any boot-table record")

def cmd_patch(args):
    d = load(args.infile)
    if args.file:
        blob = open(args.file, "rb").read()
    elif args.bytes:
        blob = bytes.fromhex(args.bytes)
    else:
        raise SystemExit("error: give --file or --bytes")
    addr = args.addr + args.offset
    do, sz, la = find_record(d, addr)
    rel = addr - la
    if rel + len(blob) > sz:
        raise SystemExit(f"error: patch of {len(blob)} B at 0x{addr:08x} overruns record "
                         f"(load 0x{la:08x} size 0x{sz:x})")
    file_pos = do + rel
    old = bytes(d[file_pos:file_pos + len(blob)])
    d[file_pos:file_pos + len(blob)] = blob
    fix_checksum(d)
    open(args.outfile, "wb").write(d)
    print(f"patched {len(blob)} B at load 0x{addr:08x} (record load 0x{la:08x})")
    print(f"  old: {old.hex()}")
    print(f"  new: {blob.hex()}")
    print(f"  new checksum 0x{calc_checksum(d):08x} -> wrote {args.outfile}")

def cmd_addrec(args):
    """Append a new boot-table record [size][load][data] before the terminator.
    Updates header [0x00] (total length) and the checksum."""
    d = load(args.infile)
    blob = open(args.file, "rb").read()
    if len(blob) % 4:
        blob = blob + b"\x00" * (4 - len(blob) % 4)   # word-align the payload
    recs, term = parse_records(d)
    # splice the new record in front of the terminator word at `term`
    newrec = struct.pack("<II", len(blob), args.addr) + blob
    out = bytearray(d[:term]) + newrec + d[term:]
    struct.pack_into("<I", out, 0x00, len(out))        # header size = total length
    fix_checksum(out)
    open(args.outfile, "wb").write(out)
    print(f"appended record: load 0x{args.addr:08x}  size 0x{len(blob):x} ({len(blob)} B)")
    print(f"  file grew 0x{len(d):x} -> 0x{len(out):x};  new checksum 0x{calc_checksum(out):08x}")
    print(f"  wrote {args.outfile}")

def main():
    p = argparse.ArgumentParser(description="FT-891 DSP .dat parse/patch/repack")
    sub = p.add_subparsers(dest="cmd", required=True)
    pi = sub.add_parser("info");   pi.add_argument("infile"); pi.set_defaults(fn=cmd_info)
    pv = sub.add_parser("verify"); pv.add_argument("infile"); pv.set_defaults(fn=cmd_verify)
    pp = sub.add_parser("patch")
    pp.add_argument("infile"); pp.add_argument("outfile")
    pp.add_argument("--addr", required=True, type=lambda x: int(x, 0))
    pp.add_argument("--offset", default=0, type=lambda x: int(x, 0))
    pp.add_argument("--file"); pp.add_argument("--bytes")
    pp.set_defaults(fn=cmd_patch)
    pa = sub.add_parser("addrec")
    pa.add_argument("infile"); pa.add_argument("outfile")
    pa.add_argument("--addr", required=True, type=lambda x: int(x, 0))
    pa.add_argument("--file", required=True)
    pa.set_defaults(fn=cmd_addrec)
    args = p.parse_args()
    args.fn(args)

if __name__ == "__main__":
    main()
