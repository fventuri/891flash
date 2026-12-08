;*** FT-891 DSP FFT peak-bin cave (reloc-free, load @0x1183f000) ***
; Inc-2 of the DSP spectrum-scope project. SUPERSET of the HW-proven Inc-1 peek cave
; (dsp_cave_peek.asm): identical peek/liveness transport PLUS an FFT "virtual register".
;
; TRANSPORT (proven, unchanged): hooks the DSP cmd-processor per-byte fetch
;   @0x1180eb24: callp 0x1180f3f4,b3  ->  callp 0x1183f000,b3
; FETCH (0x1180f3f4) returns the dequeued byte in a4 (or -1). SEND (0x1180f2e0) enqueues
; ONE byte (a4) into the UART0 TX ring. First code word is byte-identical to the peek cave
; (0x01BC54F6 -> F6 54 BC 01) so `ft891_peek.py selftest` still validates the pipe.
;
; PROTOCOL (H8S -> DSP, byte stream):
;   [0xFF][0x03]                        -> liveness: DSP sends 0x5A
;   [0xFF][0x04][a0..a3][len]           -> peek: read `len` bytes at the (LE) address, send them
; Two special forms of the peek (addr assembled little-endian from a0..a3):
;   addr == MAGIC (0x1183FF00)          -> run the FFT, reply [A5][5A][binHi][binLo][m0..m3] (8 B)
;   addr == MAGIC2 (0x1183FF08)         -> capture the known RX frame to DEST, ack "RC"
;   addr bit31 set (0x8000_0000|off)    -> SNAP: block-copy `len` words from 0x11800000|(off&0x3FFFF)
;                                          into DEST, ack [A5][5A]; then peek DEST back (static).
;   addr == MAGIC4 (0x1183FF18)         -> CONTIGCAP: capture `len` contiguous IF halves to DEST
;                                          (Tier B; K=len, but CAT caps len at 24 -> K<=24).
;   addr in 0x1183FF40..0x1183FF7F      -> CONTIGCAP with K = addr & 0x3F (1..32).  K rides the
;                                          ADDRESS (low 18 bits survive the L2 clamp), so it is NOT
;                                          subject to the CAT 24-byte length cap: this reaches the
;                                          full K=32 (1024 samples = exactly the 4 KiB DEST).
; The A5 5A signature lets the PC accept a live reply BY CONTENT (reject stock-collision garbage),
; so live reads are reliable despite the ~57% single-shot trigger rate in a busy SSB stream.
; The FFT is reached THROUGH the peek path as a magic "virtual register": a peek of
; MAGIC = 0x1183FF00 does NOT read memory; instead the cave snapshots the completed raw-RX
; frame (b14(44) ping-pong buffer), zero-pads 32 (re,0) int32 samples into a 512-complex
; buffer, runs the stock cfft(512)+reorder, finds the dominant bin 1..256 (|X|^2=re^2+im^2),
; and returns 6 bytes:  [binHi][binLo][m0][m1][m2][m3]  (bin = u16 big-endian; m0..m3 = the
; peak |X|^2 as a little-endian IEEE-754 float32).  ==> only the DSP image changes for Inc-2;
; the H8S/MAIN peek harness (KM-hijack) is untouched.
;
; RX buffer / FFT facts (static RE 2026-12-02, dsp_scope_project.md "INC-2 STATIC RE COMPLETE"):
;   b14(44) @0x11835D54 = the just-completed, DMA-safe half of 0x11825CA0<->0x11825DA0
;     (0x100 B each = 32 (re,0)-interleaved int32 samples).  cfft @0x11816200: a4=x,
;     b4=twiddles(N=512 ->0x1181E090), a6=N; reorder @0x11816ac0: a4=x, b4=N.  cfft preserves
;     a10+b3, clobbers most else, keeps b15 (we hold no live regs across it).  Scratch 0x1183A000.
;
; STATE (fixed addresses; zero-init via the record image. Moved to 0x1183fA00 in session 6 to make
; code room for the FFTAVG (in-DSP averaging) routine.)
; --- var block relocated to 0x1183fE00 (s8): well above the grown code, so runtime writes
;     never stomp instructions (the old 0xfB00 block put FFTOUT at off 0xB20, just over code,
;     and OUTVALID/SPECMODE at 0xfA13/0xfA15 actually overlapped code — harmless by luck, now fixed).
STATE   .set    0x1183fE00      ; 0 = idle, 1 = collecting peek args
PREV    .set    0x1183fE01      ; previous dequeued byte (for the [FF][xx] sequence)
PIDX    .set    0x1183fE02      ; arg collection index 0..4
PLEN    .set    0x1183fE03      ; peek/reply length
PI      .set    0x1183fE04      ; send loop index
PADDR   .set    0x1183fE08      ; assembled+clamped 32-bit source address (or FFTOUT for staged replies)
PARG0   .set    0x1183fE0c      ; PARG0..PARG0+4 = the 5 collected arg bytes
HOLDFF  .set    0x1183fE12      ; pushback: 1 = a 0xFF is held, pending the next byte
OUTVALID .set   0x1183fE13      ; 1 = OUTBUF holds a byte to hand stock before fetching
OUTBUF  .set    0x1183fE14      ; stashed stock byte (one that followed a non-trigger 0xFF)
KCNT    .set    0x1183fE16      ; FFTAVG: frames remaining in the K-frame accumulation
LASTPTR .set    0x1183fE18      ; FFTAVG: last b14(48) value (wait until it toggles = fresh frame)
FFTOUT  .set    0x1183fE20      ; reply staging (A5 5A sig + up to 6 payload bytes)
; --- chunk/0xB0 live-scope vars (s8) ---
CURSOR  .set    0x1183fE50      ; production chunk cursor 0..7 (zero-init in rec, advanced per [FF][B0])
CHKIDX  .set    0x1183fE52      ; chunk index passed to CHUNKEMIT
CHKRFR  .set    0x1183fE53      ; FFTAVG return hook: 1 = after SPECBUF fill, go to CHUNKEMIT (no ack)
RBCNT   .set    0x1183fE58      ; DIAG (s12): count of [FF][B0] triggers the DSP RECOGNIZED (CHUNKB0
                                ; entered). 32-bit, free-running (zero at flash); PC reads delta over a
                                ; window to partition the frame-loss (vs H8S FIRECNT). Free gap 0xE55..0xE5F.
HOLDCNT .set    0x1183fE5C      ; s12c: empty-ring FETCH count while HOLDFF=1. The held 0xFF of a
                                ; [FF][B0] trigger is flushed only after HOLDCNT exceeds HOLDGRACE, so it
                                ; SURVIVES the ~260us inter-byte gap (prev: flushed on 1st empty = ~40% loss).
                                ; 32-bit, 4B-aligned, zero at flash. Reset to 0 at each fresh hold (IDLE).
HOLDGRACE .set  500             ; max empty FETCHes to keep a held 0xFF -- TUNABLE (must fit MVK s16)
CHUNKBUF .set   0x1183fE60      ; staging for one chunk reply (prefix + idx + 32 B + cksum = 36 B)
;
DEST    .set    0x1183A000      ; FFT I/O buffer: 1024 complex = 2048 float32 = 8 KiB (runtime-zeroed; Phase B)
SPECBUF .set    0x1183C000      ; 512 bytes: 1 log-mag byte per bin 0..511 (moved off 0x1183B000, now inside 8KiB DEST)
ACCUM   .set    0x1183C000      ; FFTAVG: 256 float32 |X|^2 accumulator (1 KiB; free L2, clear of cave)
KFRAMES .set    4               ; FFTAVG: number of frames to average
SPINMAX .set    50000           ; FFTAVG: max spins waiting for b14(48) to toggle (~1-2ms; safety bound)
MAGIC   .set    0x1183FF00      ; peek this address -> run FFT peak-bin, reply [A5 5A binHi binLo m0..m3]
MAGIC3  .set    0x1183FF10      ; peek this address -> hi-res 256-bin spectrum (coherent K16+Hann512) to SPECBUF, ack [A5 5A]
MAGIC2  .set    0x1183FF08      ; peek this address -> capture ONE coherent raw frame (32 int32) to DEST
MAGIC4  .set    0x1183FF18      ; peek -> capture A9 CONTIGUOUS IF halves (A9*32 int32) to DEST, ack [A5 5A] (Tier B)
CCADDR  .set    0x1183FF40      ; peek addr in CCADDR..CCADDR+0x3F -> CONTIGCAP with K = addr & 0x3F (1..32):
                                ; K rides the address (survives L2 clamp), bypassing the CAT 24-byte len cap
CCMASK  .set    0x1183FF40      ; CCADDR with low 6 bits cleared, for the range compare (== CCADDR here)
W512    .set    0x1181E090      ; cfft twiddle table for N=512 (FFTRUN single-bin peak path)
W1024   .set    0x1181D090      ; cfft twiddle table for N=1024 (FFTAVG Phase B hi-res path; de-risked)
CFFT    .set    0x11816200      ; stock radix-4 cfft
REORDER .set    0x11816AC0      ; stock digit-reverse / natural-order pass
RXPTR   .set    0x11835D58      ; b14(48): completed RX IF half (0x118260A0/0x118262A0), 24kHz IF.
                                ; (was 0x11835D54=b14(44)=TX/demod-audio-out — wrong source; fixed s6)
;
FETCH   .set    0x1180f3f4
SEND    .set    0x1180f2e0

        .global CAVE
        .text
        .align  32
CAVE:
        STW.D2T2   B3,*B15--[2]         ; save stock return (0x1180eb28)
; ---- pushback FIFO: if a byte is stashed (OUTVALID), hand it to stock WITHOUT fetching ----
        MVKL.S1    OUTVALID,A0
        MVKH.S1    OUTVALID,A0
        LDBU.D1T1  *A0,A5
        NOP        4
        CMPEQ.L1   0,A5,A1             ; A1 = (OUTVALID == 0)
   [A1] B.S1       DOFETCH
        NOP        5
        ZERO.L1    A5
        STB.D1T1   A5,*A0               ; OUTVALID = 0
        MVKL.S1    OUTBUF,A0
        MVKH.S1    OUTBUF,A0
        LDBU.D1T1  *A0,A4               ; A4 = stashed byte
        NOP        4
        STW.D2T1   A4,*B15--[2]         ; push as the "fetch result" so PASS delivers it
        B.S1       PASS
        NOP        5
DOFETCH:
; ---- call FETCH (position-independent: ADDKPC in the branch delay) ----
        MVKL.S2    FETCH,B4
        MVKH.S2    FETCH,B4
        B.S2       B4
        ADDKPC.S2  RF,B3,4              ; B3 = &RF (pc-relative); pad remaining delay slots
RF:
        STW.D2T1   A4,*B15--[2]         ; save fetch result (pass-through value)
        CMPGT.L1   0,A4,A1             ; A1 = (a4 < 0)
   [A1] B.S1       EMPTY                ; ring empty -> flush a held 0xFF or pass -1
        NOP        5
        EXTU.S1    A4,24,24,A6          ; A6 = byte = a4 & 0xFF
; ---- pushback: if a 0xFF is held, decide this byte now ----
        MVKL.S1    HOLDFF,A0
        MVKH.S1    HOLDFF,A0
        LDBU.D1T1  *A0,A5               ; A5 = HOLDFF
        NOP        4
        CMPEQ.L1   0,A5,A1             ; A1 = (HOLDFF == 0)
   [A1] B.S1       SKIPH                ; not holding -> normal STATE dispatch
        NOP        5
        ZERO.L1    A5
        STB.D1T1   A5,*A0               ; HOLDFF = 0 (consume the hold)
        CMPEQ.L1   4,A6,A1             ; byte == 0x04 (peek trigger)?
   [A1] B.S1       STARTCOL             ; our trigger -> swallow both
        NOP        5
        CMPEQ.L1   3,A6,A1             ; byte == 0x03 (liveness)?
   [A1] B.S1       SENDLIVE
        NOP        5
        MVK.S1     0xB0,A3             ; byte == 0xB0 (live-scope chunk request)?
        CMPEQ.L1   A3,A6,A1
   [A1] B.S1       CHUNKB0             ; [FF][B0] -> emit the next spectrum chunk (swallow both)
        NOP        5
; (s12c: removed the dead bench opcodes B2/B3/B4 + CHUNKGEN -- the s10 wire-length cliff
;  mapping is done; the freed ~168B makes room for the HOLDGRACE code.)
; consecutive 0xFF: the OLDER (held) 0xFF was stock's; replay it but KEEP HOLDING the new 0xFF
; (so the last 0xFF before our opcode is always the one tested -> trigger survives stock 0xFF runs).
        MVK.S1     0xFF,A1
        CMPEQ.L1   A1,A6,A1            ; byte == 0xFF ?
   [A1] MVK.S1     1,A5
   [A1] STB.D1T1   A5,*A0               ; HOLDFF = 1 (A0 still = &HOLDFF); re-hold the new 0xFF
   [A1] B.S1       RETFF                ; replay the older 0xFF to stock
        NOP        5
; not our opcode (and not 0xFF): the held 0xFF was stock's. Replay it, stash this byte for next call.
        MVKL.S1    OUTBUF,A0
        MVKH.S1    OUTBUF,A0
        STB.D1T1   A6,*A0               ; OUTBUF = this byte
        MVKL.S1    OUTVALID,A0
        MVKH.S1    OUTVALID,A0
        MVK.S1     1,A5
        STB.D1T1   A5,*A0               ; OUTVALID = 1
        B.S1       RETFF                ; hand the held 0xFF to stock this call
        NOP        5
SKIPH:
; ---- dispatch on STATE ----
        MVKL.S1    STATE,A0
        MVKH.S1    STATE,A0
        LDBU.D1T1  *A0,A5               ; A5 = STATE
        NOP        4
        CMPEQ.L1   1,A5,A1              ; collecting?
   [!A1] B.S1      IDLE
        NOP        5
; ================= COLLECT: store byte into PARG[PIDX], PIDX++ =================
        MVKL.S1    PIDX,A0
        MVKH.S1    PIDX,A0
        LDBU.D1T1  *A0,A5               ; A5 = PIDX
        NOP        4
        MVKL.S1    PARG0,A7
        MVKH.S1    PARG0,A7
        ADD.L1     A7,A5,A8             ; A8 = &PARG0 + PIDX
        STB.D1T1   A6,*A8               ; PARG[PIDX] = byte
        ADD.L1     1,A5,A5              ; PIDX+1
        STB.D1T1   A5,*A0               ; store PIDX  (A0 still = &PIDX)
        CMPEQ.L1   5,A5,A1              ; got all 5 args?
   [!A1] B.S1      SWALLOW
        NOP        5
; ---- all args in: STATE=0, PIDX=0, then do the peek ----
        MVKL.S1    STATE,A0
        MVKH.S1    STATE,A0
        ZERO.L1    A5
        STB.D1T1   A5,*A0               ; STATE = 0
        MVKL.S1    PIDX,A0
        MVKH.S1    PIDX,A0
        STB.D1T1   A5,*A0               ; PIDX = 0  (A5=0)
; ---- assemble addr = PARG0 | PARG1<<8 | PARG2<<16 | PARG3<<24 ----
        MVKL.S1    PARG0,A7
        MVKH.S1    PARG0,A7
        LDBU.D1T1  *A7++,A0             ; PARG0 -> A0
        NOP        4
        LDBU.D1T1  *A7++,A1             ; PARG1
        NOP        4
        LDBU.D1T1  *A7++,A2             ; PARG2
        NOP        4
        LDBU.D1T1  *A7++,A3             ; PARG3
        NOP        4
        LDBU.D1T1  *A7++,A9             ; PARG4 = len
        NOP        4
        SHL.S1     A1,8,A1
        SHL.S1     A2,16,A2
        SHL.S1     A3,24,A3
        OR.L1      A0,A1,A0
        OR.L1      A0,A2,A0
        OR.L1      A0,A3,A0             ; A0 = raw 32-bit addr
; ---- snapshot command: raw addr bit31 set -> coherent block-copy to DEST (A9=count) ----
        SHRU.S1    A0,31,A1            ; A1 = bit31 (1 = snapshot, 0 = peek/magic)
   [A1] B.S1       SNAP                 ; A0=raw addr (SNAP masks it), A9=count
        NOP        5
; ---- signatured bulk read: raw addr bit30 set (bit31 clear) -> SIGREAD (A9=len) ----
;      Reply = [A5][5A][data(len)][cksum]; the H8S Cave A syncs on A5 5A (rejecting stock
;      meter traffic) and Cave B verifies cksum + retries. This is the reliable live path.
        SHRU.S1    A0,30,A1            ; A1 = bits[31:30]; == 1 means bit30 set, bit31 clear
        CMPEQ.L1   1,A1,A2
   [A2] B.S1       SIGREAD              ; A0 = raw addr (SIGREAD masks it), A9 = len
        NOP        5
; ---- clamp addr into L2: addr = 0x11800000 | (addr & 0x3FFFF) ----
        EXTU.S1    A0,14,14,A0          ; A0 = addr & 0x3FFFF
        MVKL.S1    0x11800000,A1
        MVKH.S1    0x11800000,A1
        OR.L1      A0,A1,A0             ; A0 = clamped addr
        MVKL.S1    PADDR,A2
        MVKH.S1    PADDR,A2
        STW.D1T1   A0,*A2               ; PADDR = addr
; ---- FFT virtual register: if addr == MAGIC, run the FFT instead of reading memory ----
        MVKL.S1    MAGIC,A1
        MVKH.S1    MAGIC,A1
        CMPEQ.L1   A1,A0,A2             ; A2 = (addr == MAGIC)
   [A2] B.S1       FFTRUN
        NOP        5
        MVKL.S1    MAGIC3,A1
        MVKH.S1    MAGIC3,A1
        CMPEQ.L1   A1,A0,A2             ; A2 = (addr == MAGIC3)  -> hi-res full spectrum (K16+Hann)
   [A2] B.S1       FFTAVG
        NOP        5
        MVKL.S1    MAGIC2,A1
        MVKH.S1    MAGIC2,A1
        CMPEQ.L1   A1,A0,A2             ; A2 = (addr == MAGIC2)
   [A2] B.S1       RAWCAP
        NOP        5
        MVKL.S1    MAGIC4,A1
        MVKH.S1    MAGIC4,A1
        CMPEQ.L1   A1,A0,A2             ; A2 = (addr == MAGIC4) -> contiguous multi-half capture
   [A2] B.S1       CONTIGCAP            ; A9 = K halves (still intact from PARG4; CAT caps len<=24)
        NOP        5
; ---- K-from-ADDRESS contiguous capture: addr in CCADDR..CCADDR+0x3F -> K = addr & 0x3F ----
;      The CAT path caps the peek LENGTH field at 24, so K>24 (incl. full-DEST K=32) cannot ride
;      the length byte.  Here K rides the low 6 bits of the address, which survive the L2 clamp,
;      so K reaches 1..32.  CONTIGCAP clamps 1..32; K=32 => 1024 words = exactly the 4 KiB DEST.
        CLR.S1     A0,0,5,A4            ; A4 = addr with low 6 bits cleared (addr & 0xFFFFFFC0)
        MVKL.S1    CCMASK,A1
        MVKH.S1    CCMASK,A1
        CMPEQ.L1   A1,A4,A2             ; A2 = (addr in CCADDR..CCADDR+0x3F)
   [A2] EXTU.S1    A0,26,26,A9          ; A9 = K = addr & 0x3F   (only when matched)
   [A2] B.S1       CONTIGCAP            ; CONTIGCAP clamps K to 1..32
        NOP        5
; ---- clamp len: 0..64, and so addr+len <= 0x11840000 ----
        MVK.S1     64,A1
        CMPGT.L1   A9,A1,A2             ; A2 = (len > 64)
   [A2] MV.S1      A1,A9                ; len = 64
        MVKL.S1    0x11840000,A1
        MVKH.S1    0x11840000,A1
        SUB.L1     A1,A0,A1             ; avail = 0x11840000 - addr
        CMPGT.L1   A9,A1,A2             ; A2 = (len > avail)
   [A2] MV.S1      A1,A9                ; len = avail
        MVKL.S1    PLEN,A2
        MVKH.S1    PLEN,A2
        STB.D1T1   A9,*A2               ; PLEN = len
        MVKL.S1    PI,A2
        MVKH.S1    PI,A2
        ZERO.L1    A0
        STB.D1T1   A0,*A2               ; PI = 0
; ================= SEND LOOP: send PLEN bytes from PADDR =================
PLOOP:
        MVKL.S1    PI,A2
        MVKH.S1    PI,A2
        LDBU.D1T1  *A2,A0               ; A0 = PI
        MVKL.S1    PLEN,A3
        MVKH.S1    PLEN,A3
        LDBU.D1T1  *A3,A1               ; A1 = PLEN
        NOP        4
        CMPGT.L1   A1,A0,A2             ; A2 = (PLEN > PI)  i.e. PI < PLEN
   [!A2] B.S1      SWALLOW              ; done sending
        NOP        5
        MVKL.S1    PADDR,A2
        MVKH.S1    PADDR,A2
        LDW.D1T1   *A2,A3               ; A3 = addr
        NOP        4
        ADD.L1     A3,A0,A3             ; A3 = addr + PI
        LDBU.D1T1  *A3,A4               ; A4 = byte to send (SEND arg)
        NOP        4
; ---- call SEND(a4) ----
        MVKL.S2    SEND,B4
        MVKH.S2    SEND,B4
        B.S2       B4
        ADDKPC.S2  RS,B3,4
RS:
; ---- PI++ (scratch regs clobbered by SEND -> reload from memory) ----
; NOTE: no per-byte PACE. Pacing was tried (s6) and made reliability WORSE, not better: the real
; loss was the H8S capturing ambient stock meter replies (00 00 06 00 00), not TX-ring overflow.
; The A5 5A signature-sync capture (Cave A) + checksum/retry (Cave B) fix that at the right layer.
        MVKL.S1    PI,A2
        MVKH.S1    PI,A2
        LDBU.D1T1  *A2,A0               ; A0 = PI
        NOP        4
        ADD.L1     1,A0,A0
        STB.D1T1   A0,*A2               ; PI++
        B.S1       PLOOP
        NOP        5
; ================= IDLE (STATE==0): a 0xFF arms the pushback hold; else pass through =================
; (Stock DOES send 0xFF to the DSP, e.g. in SSB. We never blanket-swallow it: we HOLD it one byte
;  via HOLDFF, then either consume our trigger ([FF][04]/[FF][03]) or replay the 0xFF to stock.)
IDLE:
        MVK.S1     0xFF,A3
        CMPEQ.L1   A3,A6,A1             ; A1 = (byte == 0xFF)
   [!A1] B.S1      PASS                 ; ordinary byte -> pass through to stock
        NOP        5
        MVKL.S1    HOLDFF,A0
        MVKH.S1    HOLDFF,A0
        MVK.S1     1,A5
        STB.D1T1   A5,*A0               ; HOLDFF = 1 (hold this 0xFF; decide on next byte)
        MVKL.S1    HOLDCNT,A0           ; s12c: reset grace counter on a fresh hold
        MVKH.S1    HOLDCNT,A0
        ZERO.L1    A5
        STW.D1T1   A5,*A0               ; HOLDCNT = 0
        B.S1       SWALLOW              ; swallow 0xFF for now (replayed later if not our trigger)
        NOP        5
STARTCOL:
        MVKL.S1    STATE,A0
        MVKH.S1    STATE,A0
        MVK.S1     1,A5
        STB.D1T1   A5,*A0               ; STATE = 1
        MVKL.S1    PIDX,A0
        MVKH.S1    PIDX,A0
        ZERO.L1    A5
        STB.D1T1   A5,*A0               ; PIDX = 0
        B.S1       SWALLOW
        NOP        5
SENDLIVE:
        MVK.S1     0x5A,A4
        MVKL.S2    SEND,B4
        MVKH.S2    SEND,B4
        B.S2       B4
        ADDKPC.S2  RL,B3,4
RL:
        B.S1       SWALLOW
        NOP        5
; ================= exits =================
SWALLOW:                                ; consume our protocol byte: return a4 = -1
        LDW.D2T1   *++B15[2],A4         ; pop saved fetch result (stack balance)
        NOP        4
        MVK.S1     -1,A4                ; a4 = -1 (stock sees "no byte")
        B.S1       RET
        NOP        5
PASS:                                   ; pass the byte through unchanged
        LDW.D2T1   *++B15[2],A4         ; restore saved fetch result
        NOP        4
RET:
        LDW.D2T2   *++B15[2],B3         ; restore stock return
        NOP        4
        BNOP.S2    B3,5                 ; return to 0x1180eb28
RETFF:                                  ; deliver a held 0xFF to stock (pushback replay)
        LDW.D2T1   *++B15[2],A4         ; pop saved fetch result (stack balance)
        NOP        4
        MVK.S1     0xFF,A4              ; a4 = 0xFF
        B.S1       RET
        NOP        5
EMPTY:                                  ; FETCH returned -1 (ring empty)
        MVKL.S1    HOLDFF,A0
        MVKH.S1    HOLDFF,A0
        LDBU.D1T1  *A0,A5
        NOP        4
        CMPEQ.L1   0,A5,A1             ; A1 = (HOLDFF == 0)
   [A1] B.S1       PASS                 ; nothing held -> pass the -1 through
        NOP        5
; HOLDFF==1: s12c grace -- keep the held 0xFF across empty polls to bridge [FF]..[B0].
        MVKL.S1    HOLDCNT,A2
        MVKH.S1    HOLDCNT,A2
        LDW.D1T1   *A2,A3               ; A3 = HOLDCNT
        NOP        4
        ADD.L1     1,A3,A3              ; HOLDCNT + 1
        STW.D1T1   A3,*A2               ; HOLDCNT = HOLDCNT + 1
        MVK.S1     HOLDGRACE,A1
        CMPGT.L1   A3,A1,A1             ; A1 = (HOLDCNT > HOLDGRACE)
   [!A1] B.S1      PASS                 ; within grace -> keep holding, pass the -1 (HOLDFF stays 1)
        NOP        5
; grace exceeded -> flush the held 0xFF to stock (original behaviour)
        ZERO.L1    A3
        STW.D1T1   A3,*A2               ; HOLDCNT = 0
        ZERO.L1    A5
        STB.D1T1   A5,*A0               ; HOLDFF = 0  (A0 still = &HOLDFF)
        B.S1       RETFF                ; flush the held 0xFF to stock
        NOP        5
;
; ================= FFTRUN: snapshot -> zero-pad -> cfft(512) -> argmax -> 6-byte reply =================
; Reached from the peek path (A2 set) when the requested addr == MAGIC. Stack already holds
; [fetch-result][stock-B3]; cfft/reorder preserve b15 and we hold no live regs across them, so
; we reload everything from constants. Ends by pointing the send loop at FFTOUT and B PLOOP
; (which sends 6 bytes then B SWALLOW -> clean a4=-1 return, balanced stack).
FFTRUN:
; ---- A) zero the DEST buffer (1024 words) ----
        MVKL.S1    DEST,A2
        MVKH.S1    DEST,A2
        MVK.S1     1024,A1              ; word count
        ZERO.L1    A0
ZLOOP:
        STW.D1T1   A0,*A2++
        SUB.L1     A1,1,A1
   [A1] B.S1       ZLOOP
        NOP        5
; ---- B) snapshot RX ptr, copy 32 real samples (int32 -> float) into DEST real slots ----
        MVKL.S1    RXPTR,A3
        MVKH.S1    RXPTR,A3
        LDW.D1T1   *A3,A5               ; A5 = completed RX half ptr (e.g. 0x11825DA0)
        NOP        4
        MVKL.S1    DEST,A2
        MVKH.S1    DEST,A2               ; A2 = dest base
        MVK.S1     32,A1                ; 32 samples = the valid IF frame (words 0..63 of the half; the
                                        ; rest of the 0x200 half is non-IF float buffers = garbage).
                                        ; 8-byte stride = L/IF channel. Finer res needs FRAME ACCUM, not more here.
        ZERO.L1    A11                  ; A11 = integer sample sum (for DC removal)
FFILL:
        LDW.D1T1   *A5,A0               ; int32 re  (src 8-byte stride)
        NOP        4
        ADD.L1     A0,A11,A11           ; sum += re (integer; |sum| < 2^28, fits)
        INTSP.L1   A0,A0                ; (float)re
        NOP        4
        STW.D1T1   A0,*A2               ; dest real slot (imag slot stays 0)
        ADD.L1     A5,8,A5              ; src += 8
        ADD.L1     A2,8,A2              ; dest += 8
        SUB.L1     A1,1,A1
   [A1] B.S1       FFILL
        NOP        5
; ---- B2) DC REMOVAL: mean = sum/32, subtract from every real slot ----
; A large ADC bias otherwise dominates bin 0 and its sinc skirt, burying the carrier.
        SHR.S1     A11,5,A11            ; mean_int = sum >> 5 (signed /32)
        INTSP.L1   A11,A11              ; A11 = mean (float)
        NOP        4
        MVKL.S1    DEST,A2
        MVKH.S1    DEST,A2
        MVK.S1     32,A1
DCSUB:
        LDW.D1T1   *A2,A0               ; float re
        NOP        4
        SUBSP.L1   A0,A11,A0            ; re - mean
        NOP        4
        STW.D1T1   A0,*A2
        ADD.L1     A2,8,A2              ; next real slot
        SUB.L1     A1,1,A1
   [A1] B.S1       DCSUB
        NOP        5
; ---- C) cfft(a4=DEST, b4=W512, a6=512) ----
        MVKL.S1    DEST,A4
        MVKH.S1    DEST,A4
        MVKL.S2    W512,B4
        MVKH.S2    W512,B4
        MVK.S1     512,A6
        MVKL.S2    CFFT,B5
        MVKH.S2    CFFT,B5
        B.S2       B5
        ADDKPC.S2  RC,B3,4
RC:
; ---- D) reorder(a4=DEST, b4=512) ----
        MVKL.S1    DEST,A4
        MVKH.S1    DEST,A4
        MVK.S2     512,B4
        MVKL.S2    REORDER,B5
        MVKH.S2    REORDER,B5
        B.S2       B5
        ADDKPC.S2  RR,B3,4
RR:
; ---- E) argmax |X|^2 over bins 1..256 (A8=best bin, A10=best |X|^2 float) ----
        MVKL.S1    DEST,A7
        MVKH.S1    DEST,A7
        ADD.L1     A7,8,A7              ; &bin1 (skip DC)
        MVK.S1     256,A1               ; 256 bins to scan (1..256)
        MVK.S1     1,A9                 ; current bin index
        MVK.S1     1,A8                 ; best bin (init 1)
        ZERO.L1    A10                  ; best |X|^2 (float 0.0)
MLOOP:
        LDW.D1T1   *A7,A0               ; re
        LDW.D1T1   *+A7(4),A3           ; im
        NOP        4
        MPYSP.M1   A0,A0,A0             ; re^2
        MPYSP.M1   A3,A3,A3             ; im^2
        NOP        4
        ADDSP.L1   A0,A3,A0             ; p = re^2 + im^2
        NOP        4
        CMPGTSP.S1 A0,A10,A2            ; A2 = (p > best)
        NOP        4
   [A2] MV.L1      A0,A10               ; best = p
   [A2] MV.S1      A9,A8                ; best bin = bin
        ADD.L1     A7,8,A7              ; next bin
        ADD.L1     A9,1,A9              ; bin++
        SUB.L1     A1,1,A1
   [A1] B.S1       MLOOP
        NOP        5
; ---- F) stage 8-byte result: FFTOUT = [0xA5][0x5A][binHi][binLo][m0..m3 LE] ----
        MVKL.S1    FFTOUT,A2
        MVKH.S1    FFTOUT,A2
        MVK.S1     0xA5,A0
        STB.D1T1   A0,*A2++             ; sig0
        MVK.S1     0x5A,A0
        STB.D1T1   A0,*A2++             ; sig1
        SHRU.S1    A8,8,A0
        STB.D1T1   A0,*A2++             ; binHi
        STB.D1T1   A8,*A2++             ; binLo
        STB.D1T1   A10,*A2++            ; m0 (low byte of float)
        SHRU.S1    A10,8,A0
        STB.D1T1   A0,*A2++             ; m1
        SHRU.S1    A10,16,A0
        STB.D1T1   A0,*A2++             ; m2
        SHRU.S1    A10,24,A0
        STB.D1T1   A0,*A2++             ; m3
; ---- G) point the send loop at FFTOUT, send 8 bytes ----
        MVKL.S1    FFTOUT,A0
        MVKH.S1    FFTOUT,A0
        MVKL.S1    PADDR,A2
        MVKH.S1    PADDR,A2
        STW.D1T1   A0,*A2               ; PADDR = FFTOUT
        MVKL.S1    PLEN,A2
        MVKH.S1    PLEN,A2
        MVK.S1     8,A0
        STB.D1T1   A0,*A2               ; PLEN = 8
        MVKL.S1    PI,A2
        MVKH.S1    PI,A2
        ZERO.L1    A0
        STB.D1T1   A0,*A2               ; PI = 0
        B.S1       PLOOP
        NOP        5
;
; ================= RAWCAP: copy one coherent raw frame (32 int32) to DEST, no FFT =================
; Lets us read the actual time samples back with ordinary peeks (DEST is written once then stable).
; Packs the 32 int32 real parts (src 8-byte stride) into DEST contiguously (4-byte stride) = 128 B.
RAWCAP:
        MVKL.S1    RXPTR,A3
        MVKH.S1    RXPTR,A3
        LDW.D1T1   *A3,A5               ; A5 = completed RX half ptr
        NOP        4
        MVKL.S1    DEST,A2
        MVKH.S1    DEST,A2
        MVK.S1     32,A1
RCL:
        LDW.D1T1   *A5,A0               ; raw int32 re
        NOP        4
        STW.D1T1   A0,*A2               ; store packed
        ADD.L1     A5,8,A5              ; src += 8 (skip imag)
        ADD.L1     A2,4,A2              ; dest += 4 (packed)
        SUB.L1     A1,1,A1
   [A1] B.S1       RCL
        NOP        5
; ---- ack "RC" (2 bytes) via the send loop ----
        MVKL.S1    FFTOUT,A2
        MVKH.S1    FFTOUT,A2
        MVK.S1     0x52,A0
        STB.D1T1   A0,*A2++             ; 'R'
        MVK.S1     0x43,A0
        STB.D1T1   A0,*A2               ; 'C'
        MVKL.S1    FFTOUT,A0
        MVKH.S1    FFTOUT,A0
        MVKL.S1    PADDR,A2
        MVKH.S1    PADDR,A2
        STW.D1T1   A0,*A2               ; PADDR = FFTOUT
        MVKL.S1    PLEN,A2
        MVKH.S1    PLEN,A2
        MVK.S1     2,A0
        STB.D1T1   A0,*A2               ; PLEN = 2
        MVKL.S1    PI,A2
        MVKH.S1    PI,A2
        ZERO.L1    A0
        STB.D1T1   A0,*A2               ; PI = 0
        B.S1       PLOOP
        NOP        5
;
; ================= SNAP: coherent block-copy `count` words from an arbitrary L2 addr =================
; Reached from the peek path when the raw assembled addr has bit31 set (PC sends
; addr = 0x80000000 | (target & 0x3FFFF), len = count).  Copies `count` consecutive 32-bit words
; from target into DEST (contiguous), then acks [0xA5][0x5A].  The PC retries until it sees the
; sig (confirming a FRESH coherent snapshot), then reads DEST back with ordinary (static) peeks.
; A0 = raw addr (bit31 set), A9 = count.
SNAP:
        EXTU.S1    A0,14,14,A0          ; A0 = target offset (low 18 bits; clears the flag)
        MVKL.S1    0x11800000,A1
        MVKH.S1    0x11800000,A1
        OR.L1      A0,A1,A5             ; A5 = target L2 addr
; ---- clamp count to 1..64 ----
        MVK.S1     64,A1
        CMPGT.L1   A9,A1,A2             ; A2 = (count > 64)
   [A2] MV.S1      A1,A9                ; count = 64
        CMPEQ.L1   0,A9,A2             ; A2 = (count == 0)
   [A2] MVK.S1     1,A9                 ; floor to 1 (guard the loop counter)
        MV.L1      A9,A1                ; A1 = count (loop counter)
        MVKL.S1    DEST,A2
        MVKH.S1    DEST,A2              ; A2 = dest base
SNAPL:
        LDW.D1T1   *A5,A0               ; src word
        NOP        4
        STW.D1T1   A0,*A2               ; dest word
        ADD.L1     A5,4,A5              ; src += 4 (contiguous)
        ADD.L1     A2,4,A2              ; dest += 4
        SUB.L1     A1,1,A1
   [A1] B.S1       SNAPL
        NOP        5
; ---- ack [0xA5][0x5A] via the send loop ----
        MVKL.S1    FFTOUT,A2
        MVKH.S1    FFTOUT,A2
        MVK.S1     0xA5,A0
        STB.D1T1   A0,*A2++             ; sig0
        MVK.S1     0x5A,A0
        STB.D1T1   A0,*A2               ; sig1
        MVKL.S1    FFTOUT,A0
        MVKH.S1    FFTOUT,A0
        MVKL.S1    PADDR,A2
        MVKH.S1    PADDR,A2
        STW.D1T1   A0,*A2               ; PADDR = FFTOUT
        MVKL.S1    PLEN,A2
        MVKH.S1    PLEN,A2
        MVK.S1     2,A0
        STB.D1T1   A0,*A2               ; PLEN = 2
        MVKL.S1    PI,A2
        MVKH.S1    PI,A2
        ZERO.L1    A0
        STB.D1T1   A0,*A2               ; PI = 0
        B.S1       PLOOP
        NOP        5
;======================================================================================
; SIGREAD - signatured bulk read (reached when raw assembled addr has bit30 set, bit31 clear).
; Reads A9 (=len, 1..32) bytes from the clamped L2 addr and stages a FRAMED reply in DEST:
;     [0xA5][0x5A][data(len)][cksum]      cksum = (sum of the len data bytes) & 0xFF
; Then points the send loop at DEST (PLEN = len+3) and B PLOOP. The H8S Cave A syncs its capture
; on the A5 5A prefix (so stock meter replies are discarded, not miscaptured), and Cave B verifies
; the checksum and retries internally until good -> one CAT transaction returns a reliable block.
; DEST (the FFT I/O buffer) is idle during a plain read, so it doubles as the staging area here.
; A0 = raw addr (bit30 set), A9 = len.
;======================================================================================
SIGREAD:
        EXTU.S1    A0,14,14,A0          ; A0 = addr & 0x3FFFF (clears the flag bits)
        MVKL.S1    0x11800000,A1
        MVKH.S1    0x11800000,A1
        OR.L1      A0,A1,A0             ; A0 = source L2 addr
; ---- clamp len 1..32 ----
        MVK.S1     32,A1
        CMPGT.L1   A9,A1,A2             ; A2 = (len > 32)
   [A2] MV.S1      A1,A9                ; len = 32
        CMPEQ.L1   0,A9,A2             ; A2 = (len == 0)
   [A2] MVK.S1     1,A9                 ; floor to 1
; ---- stage [A5][5A] into DEST ----
        MVKL.S1    DEST,A2
        MVKH.S1    DEST,A2
        MVK.S1     0xA5,A1
        STB.D1T1   A1,*A2++             ; sig0
        MVK.S1     0x5A,A1
        STB.D1T1   A1,*A2++             ; sig1
        MV.L2X     A9,B0                ; B0 = byte count (valid predicate reg)
        ZERO.L1    A11                  ; A11 = running checksum
SIGLP:
        LDBU.D1T1  *A0++,A1             ; data byte from source
        NOP        4
        STB.D1T1   A1,*A2++             ; -> DEST
        ADD.L1     A1,A11,A11           ; cksum += byte
        SUB.L2     B0,1,B0
   [B0] B.S1       SIGLP
        NOP        5
        EXTU.S1    A11,24,24,A11        ; cksum & 0xFF
        STB.D1T1   A11,*A2              ; append checksum byte
; ---- point the send loop at DEST, send len+3 bytes ----
        MVKL.S1    DEST,A0
        MVKH.S1    DEST,A0
        MVKL.S1    PADDR,A2
        MVKH.S1    PADDR,A2
        STW.D1T1   A0,*A2               ; PADDR = DEST
        ADD.L1     A9,3,A0              ; PLEN = len + 3 (sig2 + data + cksum)
        MVKL.S1    PLEN,A2
        MVKH.S1    PLEN,A2
        STB.D1T1   A0,*A2
        MVKL.S1    PI,A2
        MVKH.S1    PI,A2
        ZERO.L1    A0
        STB.D1T1   A0,*A2               ; PI = 0
        B.S1       PLOOP
        NOP        5
;======================================================================================
; FFTAVG - Phase A high-res SPECBUF fill (MAGIC3 and the live CHUNKB0 idx==0 refresh).
; Replaces the old 4-frame incoherent 32-sample average.  Now: capture K16=16 CONTIGUOUS
; IF halves (512 COHERENT samples) into DEST real slots as float, DC-remove over all 512,
; apply a Hann-512 window (generated on the fly by a float32 cosine recurrence -- no table),
; run the stock cfft(512)+reorder, then quantize |X|^2 of bins 0..255 -> SPECBUF (256 B) and
; ack [A5 5A] (or hop to CHUNKEMIT when CHKRFR is set, exactly as before).  512 real samples
; => TRUE 187.5 Hz/bin (16x the old 32-sample native res) and the Hann kills leakage/scalloping.
; The bin axis is UNCHANGED (still a 512-pt FFT: carrier at bin 128, 256 bins to SPECBUF), so the
; whole 9-chunk transport + host display drop in untouched.  Capture blocks the cmd-proc
; ~16*333us ~= 5.3 ms (audio/meter run in ISRs, undisturbed; proven for CONTIGCAP K<=32).
; State across the stock cfft/reorder clobbers lives in memory (LASTPTR); the capture/window
; loops hold no live regs across any stock call.
; Hann recurrence:  c[n]=2cos(th)*c[n-1]-c[n-2]=cos(n*th), th=2pi/511 (== np.hanning(512));
;   seeds cm1=cos(th)=c[-1], cm2=cos(2th)=c[-2]; w[n]=0.5-0.5*c[n].
;   f32 err vs np.hanning(512) < 2.2e-4 (de-risked in Python before flashing).
;======================================================================================
FFTAVG:
; ---- A) zero DEST (2048 words = 1024 complex; clears all imag slots + any tail) ----
        MVKL.S1    DEST,A2
        MVKH.S1    DEST,A2
        MVK.S1     2048,A1
        ZERO.L1    A0
ZACC:
        STW.D1T1   A0,*A2++
        SUB.L1     A1,1,A1
   [A1] B.S1       ZACC
        NOP        5
; ---- B) coherent capture: LASTPTR = current *RXPTR ; A10 = DEST real-slot write cursor ----
        MVKL.S1    RXPTR,A3
        MVKH.S1    RXPTR,A3
        LDW.D1T1   *A3,A0
        NOP        4
        MVKL.S1    LASTPTR,A4
        MVKH.S1    LASTPTR,A4
        STW.D1T1   A0,*A4               ; LASTPTR = cur (first toggle = first fresh half)
        MVKL.S1    DEST,A10
        MVKH.S1    DEST,A10             ; A10 = dest cursor (real slots, +8 each)
        ZERO.L1    A11                  ; A11 = integer DC sum over all 1024 samples
        MVK.S2     32,B2                ; B2 = K32 = halves remaining
AVGLOOP:
; ---- wait for *RXPTR != LASTPTR (a fresh completed half), bounded by SPINMAX ----
        MVKL.S1    RXPTR,A3
        MVKH.S1    RXPTR,A3
        MVKL.S1    LASTPTR,A4
        MVKH.S1    LASTPTR,A4
        LDW.D1T1   *A4,A5               ; A5 = LASTPTR
        NOP        4
        MVKL.S2    SPINMAX,B0
        MVKH.S2    SPINMAX,B0
WAITTOG:
        LDW.D1T1   *A3,A0               ; cur = *RXPTR
        NOP        4
        CMPEQ.L1   A0,A5,A1
        NOP
   [!A1] B.S1      DIDTOG               ; toggled -> capture this half
        NOP        5
        SUB.L2     B0,1,B0
   [B0] B.S1       WAITTOG
        NOP        5
DIDTOG:
        LDW.D1T1   *A3,A5               ; A5 = fresh half ptr (reload past branch)
        NOP        4
        STW.D1T1   A5,*A4               ; LASTPTR = fresh
; ---- copy this half's 32 samples: int32 (8B stride) -> float into DEST real slots (8B), sum ----
        MVK.S1     32,A1
FFILLA:
        LDW.D1T1   *A5,A0               ; int32 re
        NOP        4
        ADD.L1     A0,A11,A11           ; DC sum += re (int; |sum| < 1024*1.1e5 < 2^31)
        INTSP.L1   A0,A0                ; (float)re
        NOP        4
        STW.D1T1   A0,*A10              ; dest real slot (imag slot already 0)
        ADD.L1     A5,8,A5              ; src += 8 (skip imag)
        ADD.L1     A10,8,A10            ; dest += 8 (next real slot)
        SUB.L1     A1,1,A1
   [A1] B.S1       FFILLA
        NOP        5
        SUB.L2     B2,1,B2              ; halves--
   [B2] B.S1       AVGLOOP
        NOP        5
; ---- B2) DC removal: mean = sum/1024, subtract from every real slot ----
        SHR.S1     A11,10,A11           ; mean_int = sum >> 10  (signed /1024)
        INTSP.L1   A11,A11
        NOP        4
        MVKL.S1    DEST,A2
        MVKH.S1    DEST,A2
        MVK.S1     1024,A1
DCSUBA:
        LDW.D1T1   *A2,A0
        NOP        4
        SUBSP.L1   A0,A11,A0            ; re - mean
        NOP        4
        STW.D1T1   A0,*A2
        ADD.L1     A2,8,A2              ; next real slot
        SUB.L1     A1,1,A1
   [A1] B.S1       DCSUBA
        NOP        5
; ---- (B2c TIME-DOMAIN de-comb REMOVED 2026-12-07.) A fixed-amplitude template cannot cancel
;      the comb: HW A/B across a single power cycle showed the per-half transient's amplitude
;      swings ~2.8x per power-on (2.57x -> 0.92x vs the baked template, same 520 kHz, phase
;      stable at lag 0). De-comb is now done in the FREQUENCY domain after the FFT (DECOMBF,
;      in section E) which is amplitude- and phase-agnostic. TPL data block also removed. ----
; ---- B3) Hann-1024 window: fused generate+apply over the 1024 real slots ----
;      A12=TWOK(2cos th), A13=HALF, A14=cm1(c[n-1]), A15=cm2(c[n-2]); A0=c, A3=w, A4=x
;      th=2pi/1023 (== np.hanning(1024)); f32 recurrence err vs np.hanning <1.7e-3 (de-risked).
        MVKL.S1    0x3ffffec4,A12       ; 2*cos(2pi/1023) = 1.99996233 (f32)
        MVKH.S1    0x3ffffec4,A12
        MVKL.S1    0x3f000000,A13       ; 0.5 (f32)
        MVKH.S1    0x3f000000,A13
        MVKL.S1    0x3f7ffec4,A14       ; cm1 = cos(2pi/1023)  = c[-1] (f32)
        MVKH.S1    0x3f7ffec4,A14
        MVKL.S1    0x3f7ffb0e,A15       ; cm2 = cos(4pi/1023)  = c[-2] (f32)
        MVKH.S1    0x3f7ffb0e,A15
        MVKL.S1    DEST,A2
        MVKH.S1    DEST,A2
        MVK.S1     1024,A1
WINLP:
        MPYSP.M1   A12,A14,A0           ; TWOK*cm1
        NOP        3
        SUBSP.L1   A0,A15,A0            ; c = TWOK*cm1 - cm2  = cos(n*th)
        NOP        3
        MPYSP.M1   A13,A0,A3            ; HALF*c
        NOP        3
        SUBSP.L1   A13,A3,A3            ; w = HALF - HALF*c
        NOP        3
        LDW.D1T1   *A2,A4               ; real sample
        NOP        4
        MPYSP.M1   A4,A3,A4             ; x * w
        NOP        3
        STW.D1T1   A4,*A2               ; windowed sample stored back
        MV.L1      A14,A15              ; cm2 = cm1  (old c[n-1])
        MV.L1      A0,A14               ; cm1 = c    (new c[n])
        ADD.L1     A2,8,A2              ; next real slot
        SUB.L1     A1,1,A1
   [A1] B.S1       WINLP
        NOP        5
; ---- C) cfft(a4=DEST, b4=W1024, a6=1024) ----
        MVKL.S1    DEST,A4
        MVKH.S1    DEST,A4
        MVKL.S2    W1024,B4
        MVKH.S2    W1024,B4
        MVK.S1     1024,A6
        MVKL.S2    CFFT,B5
        MVKH.S2    CFFT,B5
        B.S2       B5
        ADDKPC.S2  RCA,B3,4
RCA:
; ---- D) reorder(a4=DEST, b4=1024) ----
        MVKL.S1    DEST,A4
        MVKH.S1    DEST,A4
        MVK.S2     1024,B4
        MVKL.S2    REORDER,B5
        MVKH.S2    REORDER,B5
        B.S2       B5
        ADDKPC.S2  RRA,B3,4
RRA:
; ---- E) quantize |X|^2 of bins 0..511 (DEST re/im interleaved) -> SPECBUF (single frame) ----
        MVKL.S1    DEST,A4
        MVKH.S1    DEST,A4
        MVKL.S1    SPECBUF,A6
        MVKH.S1    SPECBUF,A6
        MVK.S1     512,A1
ACCLP:
        LDW.D1T1   *A4++,A0             ; re
        LDW.D1T1   *A4++,A2             ; im
        NOP        4
        MPYSP.M1   A0,A0,A0             ; re^2
        MPYSP.M1   A2,A2,A2             ; im^2
        NOP        3
        ADDSP.L1   A0,A2,A0             ; p = re^2 + im^2  (float |X|^2)
        NOP        4
        SHRU.S1    A0,20,A0             ; exp*8 + top3 mantissa (~0.375 dB/count)
        MVK.S1     1200,A3              ; base (TUNABLE: single Hann-1024 frame; Phase A 512 was 1184)
        SUB.L1     A0,A3,A0
        MVK.S1     255,A3
        CMPGT.L1   A0,A3,A2
   [A2] MV.S1      A3,A0                ; clamp high -> 255
        ZERO.L1    A3
        CMPGT.L1   A3,A0,A2
   [A2] ZERO.L1    A0                   ; clamp low -> 0
        STB.D1T1   A0,*A6++             ; SPECBUF[k]
        SUB.L1     A1,1,A1
   [A1] B.S1       ACCLP
        NOP        5
; ---- F) FREQUENCY-DOMAIN de-comb (DECOMBF): SPECBUF carries a residual spike at every comb
;      bin k*32 (k=1..15 in the 0..511 output; comb spacing = Fs/32 = 3 kHz, HW-measured). For
;      each such bin (EXCEPT the carrier bin 256 = k=8, which we spare) replace the +/-1-bin
;      cluster with linear interpolation between clean anchors at b-4 and b+4. No template, no
;      calibration -> immune to the comb's ~2.8x per-power-on amplitude swing that defeated the
;      old time-domain template. Interp is in the log-mag SPECBUF byte domain (1 count ~=
;      0.375 dB) = a local baseline restore. diff*3/8 and diff*5/8 use arithmetic SHR (floor).
;      Runs once per SPECBUF fill, so both the MAGIC3 ack path and the live CHUNK path get
;      cleaned bytes. Validated on real 1410 data: comb +4.1 dB -> +0.6 dB, carrier untouched.
        MVKL.S1    SPECBUF,A7
        MVKH.S1    SPECBUF,A7           ; A7 = &SPECBUF[0]
        MVK.S1     1,A8                 ; A8 = k (comb index 1..15)
DCFK:
        CMPEQ.L1   A8,8,A1              ; k == 8 ? (carrier bin 256)
   [A1] B.S1       DCFNEXT              ; spare the carrier -> skip interpolation
        NOP        5
        SHL.S1     A8,5,A9              ; b = k*32
        ADD.L1     A7,A9,A2             ; A2 = &SPECBUF[b]
        LDBU.D1T1  *-A2[4],A0           ; lo = SPECBUF[b-4]  (clean anchor)
        LDBU.D1T1  *A2[4],A3            ; hi = SPECBUF[b+4]  (clean anchor)
        NOP        4
        SUB.L1     A3,A0,A3             ; diff = hi - lo  (signed)
; center bin b = lo + diff/2
        SHR.S1     A3,1,A4
        ADD.L1     A0,A4,A4
        STB.D1T1   A4,*A2               ; SPECBUF[b]
; bin b-1 = lo + diff*3/8
        ADD.L1     A3,A3,A4             ; 2*diff
        ADD.L1     A4,A3,A4             ; 3*diff
        SHR.S1     A4,3,A4              ; /8
        ADD.L1     A0,A4,A4
        STB.D1T1   A4,*-A2[1]           ; SPECBUF[b-1]
; bin b+1 = lo + diff*5/8
        SHL.S1     A3,2,A4              ; 4*diff
        ADD.L1     A4,A3,A4             ; 5*diff
        SHR.S1     A4,3,A4              ; /8
        ADD.L1     A0,A4,A4
        STB.D1T1   A4,*A2[1]            ; SPECBUF[b+1]
DCFNEXT:
        ADD.L1     A8,1,A8              ; k++
        MVK.S1     16,A1
        CMPGT.L1   A1,A8,A0             ; A0 = (16 > k)  -> loop while k <= 15
   [A0] B.S1       DCFK
        NOP        5
; ---- chunk refresh hook (s8): if CHKRFR set, SPECBUF is fresh -> emit chunk 0, skip the ack ----
        MVKL.S1    CHKRFR,A2
        MVKH.S1    CHKRFR,A2
        LDBU.D1T1  *A2,A1
        NOP        4
        CMPEQ.L1   0,A1,A1              ; A1 = (CHKRFR == 0)
   [A1] B.S1       FFTAVGACK
        NOP        5
        ZERO.L1    A0
        STB.D1T1   A0,*A2               ; CHKRFR = 0
        B.S1       CHUNKEMIT            ; CHKIDX=0 already set by CHUNKB0
        NOP        5
; ================= ack [A5][5A] via the send loop (PLEN=2) =================
FFTAVGACK:
        MVKL.S1    FFTOUT,A2
        MVKH.S1    FFTOUT,A2
        MVK.S1     0xA5,A0
        STB.D1T1   A0,*A2++
        MVK.S1     0x5A,A0
        STB.D1T1   A0,*A2
        MVKL.S1    FFTOUT,A0
        MVKH.S1    FFTOUT,A0
        MVKL.S1    PADDR,A2
        MVKH.S1    PADDR,A2
        STW.D1T1   A0,*A2               ; PADDR = FFTOUT
        MVKL.S1    PLEN,A2
        MVKH.S1    PLEN,A2
        MVK.S1     2,A0
        STB.D1T1   A0,*A2               ; PLEN = 2
        MVKL.S1    PI,A2
        MVKH.S1    PI,A2
        ZERO.L1    A0
        STB.D1T1   A0,*A2               ; PI = 0
        B.S1       PLOOP
        NOP        5
;======================================================================================
; CHUNK live-scope routines (s8). Three entries, all at cave stack depth 2 (B3 + fetch-result
; pushed), all exit via CHUNKEMIT -> B PLOOP -> SWALLOW (balanced pop):
;   CHUNKB0  - production: [FF][B0] trigger. idx = CURSOR&7; if idx==0 refresh SPECBUF via FFTAVG
;              (CHKRFR=1 returns here to CHUNKEMIT); CURSOR advances; reply prefix = A5 5A.
;   CHUNKEMIT- stage [prefix][idx][SPECBUF[idx*32..+32]][cksum] into CHUNKBUF, then B PLOOP.
;              cksum = (idx + the 32 data bytes) & 0xFF.
;======================================================================================
CHUNKB0:
        MVKL.S1    RBCNT,A3             ; DIAG: RBCNT++ (triggers recognized) -- A3/A6 free here
        MVKH.S1    RBCNT,A3
        LDW.D1T1   *A3,A6
        NOP        4
        ADD.L1     A6,1,A6
        STW.D1T1   A6,*A3
        MVKL.S1    CURSOR,A0
        MVKH.S1    CURSOR,A0
        LDBU.D1T1  *A0,A5               ; A5 = CURSOR = idx (0..8; maintained below, no pow2 mask)
        NOP        4
        MVKL.S1    CHKIDX,A2
        MVKH.S1    CHKIDX,A2
        STB.D1T1   A5,*A2               ; CHKIDX = idx
        ADD.L1     A5,1,A4              ; next = idx+1
        MVK.S1     18,A2               ; wrap at 18 chunks (immediate >15 can't ride CMPEQ)
        CMPEQ.L1   A2,A4,A1             ; next == 18 (past the 18th chunk; 512B/30=18 chunks)
   [A1] ZERO.L1    A4                   ; wrap 9 -> 0
        STB.D1T1   A4,*A0               ; CURSOR = next (0..8 ; 9 chunks/frame, D=30)
        CMPEQ.L1   0,A5,A1              ; A1 = (idx == 0) -> refresh frame
   [!A1] B.S1      CHUNKEMIT
        NOP        5
        MVKL.S1    CHKRFR,A2
        MVKH.S1    CHKRFR,A2
        MVK.S1     1,A4
        STB.D1T1   A4,*A2               ; CHKRFR = 1 (FFTAVG will return to CHUNKEMIT)
        B.S1       FFTAVG
        NOP        5
;======================================================================================
; CHUNK length-test opcodes (s10c cliff mapping). Each [FF][Bx] builds a burst in the REAL
; scope framing [A5][5A][idx=00][D data 01..][cksum] (cksum=(idx+Σdata)&0xFF) for a different D,
; then sends via CHUNKSEND. With the H8S KM8 raw-sniff this maps exactly where the s10b TX
; corruption (byte[k] <- byte[k+32], k>=2) begins. Wire length N = D + 4; predicted clean N<=34,
; first hit at N=35 (byte[2]).  B2: D=28 (N=32)   B3: D=30 (N=34)   B4: D=31 (N=35).
; CHUNKGEN does the build; each stub just sets the data count D in A1 and branches in.
;======================================================================================
; (s12c: CHUNKB2/B3/B4 + CHUNKGEN removed here -- see dispatch note above.)
CHUNKEMIT:
        MVKL.S1    CHKIDX,A0
        MVKH.S1    CHKIDX,A0
        LDBU.D1T1  *A0,A5               ; A5 = idx
        NOP        4
        MVKL.S1    SPECBUF,A7
        MVKH.S1    SPECBUF,A7
        SHL.S1     A5,5,A6              ; idx*32
        SHL.S1     A5,1,A8              ; idx*2
        SUB.L1     A6,A8,A6             ; A6 = idx*30  (D=30, wire 34 = verified clean ceiling)
        ADD.L1     A7,A6,A7             ; A7 = &SPECBUF[idx*30] (chunk source)
        MVKL.S1    CHUNKBUF,A2
        MVKH.S1    CHUNKBUF,A2          ; A2 = &CHUNKBUF (write ptr)
        MVK.S1     0xA5,A0
        STB.D1T1   A0,*A2++             ; prefix byte 0 = A5 (H8S Cave A syncs capture on A5 5A)
        MVK.S1     0x5A,A0
        STB.D1T1   A0,*A2++             ; prefix byte 1 = 5A
        STB.D1T1   A5,*A2++             ; idx
        MV.L1      A5,A11               ; cksum = idx
; ---- realcount = min(30, 256 - idx*30): the last chunk (idx 8) has only 16 real bytes ----
        MVK.S1     512,A9
        SUB.L1     A9,A6,A9             ; remaining = 256 - idx*30  (A6 = idx*30)
        MVK.S1     30,A1                ; default D = 30
        CMPGT.L1   A1,A9,A0             ; (30 > remaining)?  -> partial last chunk
   [A0] MV.L1      A9,A1                ; realcount = remaining (16 for idx 8)
        MVK.S1     30,A0
        SUB.L1     A0,A1,A10            ; A10 = zerocount = 30 - realcount (14 for idx 8)
CHKLP:                                   ; copy `realcount` real SPECBUF bytes
        LDBU.D1T1  *A7++,A0
        NOP        4
        STB.D1T1   A0,*A2++
        ADD.L1     A0,A11,A11           ; cksum += byte
        SUB.L1     A1,1,A1
   [A1] B.S1       CHKLP
        NOP        5
ZEROLP:                                  ; zero-pad the rest so every chunk is exactly 30 data bytes
        CMPGT.L1   A10,0,A0             ; zerocount > 0 ?
   [!A0] B.S1      ZDONE
        NOP        5
        ZERO.L1    A0
        STB.D1T1   A0,*A2++             ; 0 (cksum unchanged; +0)
        SUB.L1     A10,1,A10
        B.S1       ZEROLP
        NOP        5
ZDONE:
        EXTU.S1    A11,24,24,A11        ; cksum & 0xFF  (over idx + 30 data; pad zeros add nothing)
        STB.D1T1   A11,*A2++            ; append cksum (reply = [A5 5A idx 30data cksum] = 34 B)
; ---- production: length = A2 - CHUNKBUF ; point the send loop at CHUNKBUF ----
CHUNKSEND:
        MVKL.S1    CHUNKBUF,A0
        MVKH.S1    CHUNKBUF,A0
        SUB.L1     A2,A0,A3             ; reply length (prefix + idx + 32 + cksum)
        MVKL.S1    PLEN,A2
        MVKH.S1    PLEN,A2
        STB.D1T1   A3,*A2               ; PLEN = length
        MVKL.S1    PADDR,A2
        MVKH.S1    PADDR,A2
        STW.D1T1   A0,*A2               ; PADDR = CHUNKBUF
        MVKL.S1    PI,A2
        MVKH.S1    PI,A2
        ZERO.L1    A0
        STB.D1T1   A0,*A2               ; PI = 0
        B.S1       PLOOP
        NOP        5
;======================================================================================
; CONTIGCAP (Tier B): capture K CONTIGUOUS IF halves (K*32 int32) into DEST, packed.
; Reached two ways, both with A9 = K (number of halves):
;   peek addr == MAGIC4 (0x1183FF18)      -> K = len field (CAT caps len<=24, so K<=24)
;   peek addr in 0x1183FF40..0x1183FF7F   -> K = addr & 0x3F (1..32), bypasses the len cap
; The 24 kHz IF ping-pongs halves every ~333 us (32 samples/half). We snapshot the b14(48)
; completed-half ptr, then on EACH toggle copy that fresh half's 32 samples (src 8-byte stride)
; into DEST (packed 4-byte stride) back-to-back -> a GAP-FREE K*32-sample coherent record the PC
; reads and FFTs at full resolution (Fs/(K*32); K=16 -> 512 samples -> 187.5 Hz/bin).
; DEST = 4 KiB = 1024 words => K clamped 1..32.  Capture time ~= K*333 us (DSP cmd-proc blocked
; that long: K=8 ~2.7 ms, K=16 ~5.3 ms).  Ack [A5][5A] via the send loop when done.
;======================================================================================
CONTIGCAP:
; ---- clamp K to 1..32 ----
        MVK.S1     32,A1
        CMPGT.L1   A9,A1,A2             ; K > 32 ?
   [A2] MV.S1      A1,A9                ; K = 32
        MVK.S1     1,A1
        CMPGT.L1   A1,A9,A2             ; 1 > K ?
   [A2] MV.S1      A1,A9                ; K = 1
        MV.L2X     A9,B2                ; B2 = halves remaining
; ---- A10 = DEST write cursor (packed, 4-byte stride) ----
        MVKL.S1    DEST,A10
        MVKH.S1    DEST,A10
; ---- LASTPTR = current *RXPTR (first toggle = first fresh half) ----
        MVKL.S1    RXPTR,A3
        MVKH.S1    RXPTR,A3
        LDW.D1T1   *A3,A0
        NOP        4
        MVKL.S1    LASTPTR,A4
        MVKH.S1    LASTPTR,A4
        STW.D1T1   A0,*A4               ; LASTPTR = cur
CCLOOP:
; ---- wait for *RXPTR != LASTPTR (bounded by SPINMAX) ----
        MVKL.S1    RXPTR,A3
        MVKH.S1    RXPTR,A3
        MVKL.S1    LASTPTR,A4
        MVKH.S1    LASTPTR,A4
        LDW.D1T1   *A4,A5               ; A5 = LASTPTR
        NOP        4
        MVKL.S2    SPINMAX,B0
        MVKH.S2    SPINMAX,B0
CCWAIT:
        LDW.D1T1   *A3,A0               ; cur = *RXPTR
        NOP        4
        CMPEQ.L1   A0,A5,A1
        NOP
   [!A1] B.S1      CCGOT
        NOP        5
        SUB.L2     B0,1,B0
   [B0] B.S1       CCWAIT
        NOP        5
CCGOT:
        LDW.D1T1   *A3,A5               ; A5 = fresh half ptr (reload past branch)
        NOP        4
        STW.D1T1   A5,*A4               ; LASTPTR = fresh
; ---- copy 32 samples: src A5 (8-byte stride) -> dest A10 (packed 4-byte stride) ----
        MVK.S1     32,A1
CCCOPY:
        LDW.D1T1   *A5,A0
        NOP        4
        STW.D1T1   A0,*A10
        ADD.L1     A5,8,A5
        ADD.L1     A10,4,A10
        SUB.L1     A1,1,A1
   [A1] B.S1       CCCOPY
        NOP        5
; ---- halves-- ; next ----
        SUB.L2     B2,1,B2
   [B2] B.S1       CCLOOP
        NOP        5
; ---- ack [A5][5A] via the send loop (PLEN=2) ----
        MVKL.S1    FFTOUT,A2
        MVKH.S1    FFTOUT,A2
        MVK.S1     0xA5,A0
        STB.D1T1   A0,*A2++
        MVK.S1     0x5A,A0
        STB.D1T1   A0,*A2
        MVKL.S1    FFTOUT,A0
        MVKH.S1    FFTOUT,A0
        MVKL.S1    PADDR,A2
        MVKH.S1    PADDR,A2
        STW.D1T1   A0,*A2               ; PADDR = FFTOUT
        MVKL.S1    PLEN,A2
        MVKH.S1    PLEN,A2
        MVK.S1     2,A0
        STB.D1T1   A0,*A2               ; PLEN = 2
        MVKL.S1    PI,A2
        MVKH.S1    PI,A2
        ZERO.L1    A0
        STB.D1T1   A0,*A2               ; PI = 0
        B.S1       PLOOP
        NOP        5

; ======================================================================================
; (DE-COMB TEMPLATE data REMOVED 2026-12-07 together with the B2c time-domain de-comb.
;  The comb is now cancelled in the frequency domain in section E; see DECOMBF. No TPL,
;  no TPLABS, no calibration needed.)
; ======================================================================================
