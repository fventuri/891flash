#!/usr/bin/env python3
"""Splice the 5 H8S caves + 3 hooks into stock MAIN -> scope MAIN image.

The MAIN .bin is a FLAT image: file offset == VMA. So each cave is written at
offset == its load address, and the 3 hooks are patched in place.

  cave               VMA      what
  caveSCOPE.bin      0x2F860  cooperative [FF][B0] poll sender
  caveCMD.bin        0x2FA00  new-verb parser pre-check ("ZS" -> 0x2FE00)
  caveCHUNK_chunk.bin0x2FB00  CHUNKCAP (D=30 reply capture, double-buffered)
  caveA_live.bin     0x2FD00  RX-ISR hook body (routes to CHUNKCAP / peek / stock)
  caveB_scope.bin    0x2FE00  "ZS" CAT-command dispatch (ZS1/ZS2/ZS3/ZS7)

  All five caves sit in [0x2F860,0x300D6), ABOVE every other published patch's cave
  (the highest, ifshift, ends at 0x2F596), so the scope STACKS with them. caveA and
  caveB were moved up from 0x2F200/0x2F300 (which overlapped quickdial/waitdefer/
  bandupdown/ifshift) purely to free that low region; their bytes are unchanged.

  hook @0x192da = 5e 02 fa 00   jsr @0x2FA00 (replaces stock jsr @0x19208): "ZS" verb pre-check.
                                KM is NO LONGER hijacked -- its stock handler is left intact.
  hook @0x1ef56 = 5e 02 f8 60   jsr @0x2F860 (replaces stock jsr @0x1f05c)
  hook @0x2031e = 5a 02 fd 00   jmp @0x2FD00 (replaces stock RX-ISR head)
"""
import struct, sys, argparse, os
CAVES = [('caveSCOPE.bin',0x2F860),('caveCMD.bin',0x2FA00),
         ('caveCHUNK_chunk.bin',0x2FB00),
         ('caveA_live.bin',0x2FD00),('caveB_scope.bin',0x2FE00)]
HOOKS = [(0x192da,'5e02fa00'),(0x1ef56,'5e02f860'),(0x2031e,'5a02fd00')]

ap=argparse.ArgumentParser()
ap.add_argument('--stock',required=True)   # AH065_M_V0110.bin
ap.add_argument('--caves',required=True)   # dir holding the 5 .bin
ap.add_argument('--out',required=True)
ap.add_argument('--verify')                # optional reference image to diff
a=ap.parse_args()

img=bytearray(open(a.stock,'rb').read())
for name,vma in CAVES:
    d=open(os.path.join(a.caves,name),'rb').read()
    img[vma:vma+len(d)]=d
    print(f'  {name:22s} @0x{vma:05x}  {len(d)}B')
for vma,hexb in HOOKS:
    b=bytes.fromhex(hexb); img[vma:vma+len(b)]=b
open(a.out,'wb').write(img)
print(f'wrote {a.out} ({len(img)} B)')
if a.verify:
    ref=open(a.verify,'rb').read()
    diffs=[i for i in range(min(len(img),len(ref))) if img[i]!=ref[i]]
    rng=[]
    for i in diffs:
        if rng and i-rng[-1][1]<=16: rng[-1][1]=i+1
        else: rng.append([i,i+1])
    print(f'VERIFY vs {os.path.basename(a.verify)}: {len(diffs)} bytes differ')
    for x,y in rng: print(f'    0x{x:05x}..0x{y:05x} ({y-x}B)')
