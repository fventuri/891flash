#!/usr/bin/env python3
# Splice a new rec8 (the DSP cave, load 0x1183f000) into the canonical audio/FFT base
# (AH065_V0205_fftavg.dat), growing rec8 to the blob size. rec8 is the LAST record.
# Produces a valid TI boot-table .dat (header total-length + checksum fixed).
import struct, sys, argparse
REC8_ADDR = 0x1183f000
ap=argparse.ArgumentParser()
ap.add_argument('--base',required=True)   # AH065_V0205_fftavg.dat
ap.add_argument('--blob',required=True)   # rec8 payload from build_cave_fft.py
ap.add_argument('--out',required=True)
ap.add_argument('--verify')
a=ap.parse_args()
d=bytearray(open(a.base,'rb').read())
blob=open(a.blob,'rb').read()
if len(blob)%4: blob=blob+bytes(4-len(blob)%4)
# find rec8
off=0x0C; rec8_off=None
while off+8<=len(d):
    size,la=struct.unpack_from('<II',d,off)
    if size==0: break
    if la==REC8_ADDR: rec8_off=off
    off+=8+size
assert rec8_off is not None, "rec8 (0x1183f000) not found"
# rec8 must be last (terminator right after)
nsz,_=struct.unpack_from('<II',d,rec8_off); 
assert rec8_off+8+nsz==off, "rec8 is not the last record"
out=bytearray(d[:rec8_off])
out+=struct.pack('<II',len(blob),REC8_ADDR)+blob
out+=b'\x00\x00\x00\x00'                       # terminator
struct.pack_into('<I',out,0x00,len(out))       # header total length
struct.pack_into('<I',out,0x04,sum(out[0x08:])&0xFFFFFFFF)  # checksum
open(a.out,'wb').write(out)
print(f'wrote {a.out}: rec8 0x{len(blob):x}B, file 0x{len(out):x}B, cksum 0x{sum(out[0x08:])&0xFFFFFFFF:08x}')
if a.verify:
    ref=open(a.verify,'rb').read()
    print('VERIFY:', 'EXACT' if bytes(out)==ref else f'DIFF ({sum(1 for i in range(min(len(out),len(ref))) if out[i]!=ref[i])} bytes, len {len(out)} vs {len(ref)})')
