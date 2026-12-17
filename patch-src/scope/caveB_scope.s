	.h8300sx
	.text
	.include "ram.inc"
# ============================================================================
# CAVE B (chunk): "ZS" CAT-command handler, load @0x2FE00.
# Reached via caveCMD (the parser pre-check @0x2FA00): the NEW verb "ZS" routes here WITHOUT
# hijacking any stock command (KM is left to its stock keyer-memory handler). Dispatch on the
# sub-command digit @0xff81ca (the byte right after "ZS"):
#   '1' ZS1 AAAAAAAA LL   -> DSP peek (send [FF][04][addr LE][len], capture via CAVE A)
#   '2' ZS2 AAAAAAAA LL   -> read LL bytes of H8S RAM @addr directly (no DSP) -- reads SPECRAM
#                            (the spectrum back buffer) + status (FRAMECNT etc.)
#   '3' ZS3 VV            -> arm/disarm scope: VV!=0 writes SCOPEARM(4B)=0x5A42B0C0 (magic,
#                            cold-RAM safe), VV==0 writes 0 ; echoes VV back. Also resets the
#                            transfer window to full (WSTART=0, WCOUNT=512) on every arm.
#   '4' ZS4 SSS CCC      -> set transfer window: WSTART=start bin, WCOUNT=count (3 hex each,
#                            clamped start<=511/count 1..512/start+count<=512); echoes clamped
#                            start,count (see .scopewin). Next ZS7 streams WCOUNT bins @WSTART.
#   '7' ZS7              -> SCOPE READ: one-shot RAW (WCOUNT+8) B front-buffer frame; default
#                            window = full 512 bins = 520 B (see .scoperead)
# Hex replies: "ZS" <hex bytes> ";" via the shared .emit formatter (reads CAPCNT /
# CAPBUF). RAM reads are local + fast + collision-free (no DSP round-trip).
# ============================================================================
	mov.b	@0xff81ca:32,r0l     ; sub-command digit
	cmp.b	#0x32,r0l            ; '2'
	beq	.ramread:16
	cmp.b	#0x33,r0l            ; '3'
	beq	.scopectl:16
	cmp.b	#0x34,r0l            ; '4' = SET TRANSFER WINDOW (ZS4 SSS CCC)
	beq	.scopewin:16
	cmp.b	#0x37,r0l            ; '7' = SCOPE READ (one-shot RAW frame, no hex)
	beq	.scoperead:16
	; else fall through to sub-command '1' = DSP peek
# ===================== KM1: DSP peek (unchanged from caveB_peek) =====================
	sub.l	er2,er2
	mov.l	#0xff81cb,er5
	mov.b	#8,r4l
.pa:
	mov.b	@er5,r0l
	add.b	#0xd0,r0l
	cmp.b	#0x0a,r0l
	bcs	.pad
	add.b	#0xf9,r0l
.pad:
	and.b	#0x0f,r0l
	extu.w	r0
	extu.l	er0
	shll.l	#2,er2
	shll.l	#2,er2
	or.l	er0,er2
	inc.l	#1,er5
	dec.b	r4l
	bne	.pa
	sub.b	r3l,r3l
	mov.b	#2,r4l
.pl:
	mov.b	@er5,r0l
	add.b	#0xd0,r0l
	cmp.b	#0x0a,r0l
	bcs	.pld
	add.b	#0xf9,r0l
.pld:
	and.b	#0x0f,r0l
	shll.b	#2,r3l
	shll.b	#2,r3l
	or.b	r0l,r3l
	inc.l	#1,er5
	dec.b	r4l
	bne	.pl
	mov.b	r3l,r3l
	bne	.lnz
	mov.b	#1,r3l
.lnz:
	cmp.b	#24,r3l
	bls	.lok
	mov.b	#24,r3l
.lok:
	mov.b	r3l,@EXPLEN:32     ; EXPLEN
	mov.b	#1,r0l
	mov.b	r0l,@PEEKFLAG:32     ; PEEKFLAG=1
	mov.l	er2,@TMP:32     ; TMP = addr
	mov.l	#0x00008000,er6
.settle:
	dec.l	#1,er6
	bne	.settle
	mov.b	#0,r0l
	mov.b	r0l,@CAPCNT:32     ; CAPCNT=0
	mov.b	#0xff,r0l
	bsr	.send:16
	mov.b	#0x04,r0l
	bsr	.send:16
	mov.b	@TMP+3:32,r0l
	bsr	.send:16
	mov.b	@TMP+2:32,r0l
	bsr	.send:16
	mov.b	@TMP+1:32,r0l
	bsr	.send:16
	mov.b	@TMP:32,r0l
	bsr	.send:16
	mov.b	r3l,r0l
	bsr	.send:16
	mov.l	#0x00080000,er6
.wl:
	mov.b	@CAPCNT:32,r0l
	mov.b	@EXPLEN:32,r0h
	cmp.b	r0h,r0l
	bcc	.wdone
	dec.l	#1,er6
	bne	.wl
.wdone:
	mov.b	#0,r0l
	mov.b	r0l,@PEEKFLAG:32     ; PEEKFLAG=0
# ===================== shared reply formatter =====================
.emit:
	mov.b	#0x5a,r0l            ; 'Z'  (new CAT verb "ZS" -- no longer hijacks KM)
	mov.b	r0l,@0xff81c8:32
	mov.b	#0x53,r0l            ; 'S'
	mov.b	r0l,@0xff81c9:32
	mov.b	@CAPCNT:32,r4l     ; CAPCNT
	mov.l	#CAPBUF,er5        ; CAPBUF
	mov.l	#0xff81ca,er1        ; reply args
.fmt:
	mov.b	r4l,r4l
	beq	.fdone
	mov.b	@er5,r2l
	mov.b	r2l,r0l
	shlr.b	#2,r0l
	shlr.b	#2,r0l
	and.b	#0x0f,r0l
	add.b	#0x30,r0l
	cmp.b	#0x3a,r0l
	bcs	.fhi
	add.b	#0x07,r0l
.fhi:
	mov.b	r0l,@er1
	inc.l	#1,er1
	mov.b	r2l,r0l
	and.b	#0x0f,r0l
	add.b	#0x30,r0l
	cmp.b	#0x3a,r0l
	bcs	.flo
	add.b	#0x07,r0l
.flo:
	mov.b	r0l,@er1
	inc.l	#1,er1
	inc.l	#1,er5
	dec.b	r4l
	bra	.fmt
.fdone:
	mov.b	#0x3b,r0l            ; ';'
	mov.b	r0l,@er1
	mov.b	@CAPCNT:32,r0l     ; CAPCNT
	add.b	r0l,r0l              ; 2*CAPCNT
	add.b	#0x03,r0l            ; +3
	jmp	@0x1936a:24          ; CAT reply emit framework
# ===================== KM2: read H8S RAM directly (no DSP) =====================
.ramread:
	sub.l	er2,er2
	mov.l	#0xff81cb,er5
	mov.b	#8,r4l
.ra:
	mov.b	@er5,r0l
	add.b	#0xd0,r0l
	cmp.b	#0x0a,r0l
	bcs	.rad
	add.b	#0xf9,r0l
.rad:
	and.b	#0x0f,r0l
	extu.w	r0
	extu.l	er0
	shll.l	#2,er2
	shll.l	#2,er2
	or.l	er0,er2
	inc.l	#1,er5
	dec.b	r4l
	bne	.ra
	sub.b	r3l,r3l
	mov.b	#2,r4l
.rpl:
	mov.b	@er5,r0l
	add.b	#0xd0,r0l
	cmp.b	#0x0a,r0l
	bcs	.rpld
	add.b	#0xf9,r0l
.rpld:
	and.b	#0x0f,r0l
	shll.b	#2,r3l
	shll.b	#2,r3l
	or.b	r0l,r3l
	inc.l	#1,er5
	dec.b	r4l
	bne	.rpl
	mov.b	r3l,r3l
	bne	.rlnz
	mov.b	#1,r3l
.rlnz:
	cmp.b	#24,r3l
	bls	.rlok
	mov.b	#24,r3l
.rlok:
	# copy r3l bytes from @er2 (H8S RAM) into CAPBUF; CAPCNT=r3l
	mov.l	#CAPBUF,er1
	mov.b	r3l,r4l
.rcpy:
	mov.b	r4l,r4l
	beq	.rcdone
	mov.b	@er2,r0l
	mov.b	r0l,@er1
	inc.l	#1,er2
	inc.l	#1,er1
	dec.b	r4l
	bra	.rcpy
.rcdone:
	mov.b	r3l,@CAPCNT:32     ; CAPCNT = len
	bra	.emit:16
# ===================== KM3: scope on/off =====================
.scopectl:
	# parse 2 hex at 0xff81cb -> value
	sub.b	r1l,r1l
	mov.l	#0xff81cb,er5
	mov.b	#2,r4l
.sp:
	mov.b	@er5,r0l
	add.b	#0xd0,r0l
	cmp.b	#0x0a,r0l
	bcs	.spd
	add.b	#0xf9,r0l
.spd:
	and.b	#0x0f,r0l
	shll.b	#2,r1l
	shll.b	#2,r1l
	or.b	r0l,r1l
	inc.l	#1,er5
	dec.b	r4l
	bne	.sp
	mov.b	r1l,@CAPBUF:32     ; CAPBUF[0] = value (echo VV)
	mov.b	r1l,r1l              ; VV == 0 ?
	beq	.scopeoff
	sub.l	er2,er2
	mov.l	er2,@MASK32:32     ; MASK32 = 0        (fresh frame accumulator)
	mov.w	r2,@COMPLETE:32      ; COMPLETE=0, FRAMECNT=0
	mov.b	r2l,@CHUNKST:32     ; CHUNKST = 0 (fresh A5 5A sync)
	mov.w	r2,@WSTART:32       ; window start = 0 (er2 still 0 here)
	mov.w	#0x200,r2
	mov.w	r2,@WCOUNT:32       ; window count = 512 (full frame; reset on every arm)
	mov.l	#0x5a42b0c0,er2
	mov.l	er2,@SCOPEARM:32     ; ARM: SCOPEARM = magic
	bra	.scopedone
.scopeoff:
	sub.l	er2,er2
	mov.l	er2,@SCOPEARM:32     ; DISARM: SCOPEARM = 0
.scopedone:
	mov.b	#1,r0l
	mov.b	r0l,@CAPCNT:32     ; CAPCNT = 1
	bra	.emit:16
# ---- send one byte (r0l) to the DSP via TDR 0xffff63 (polled, BOUNDED) ----
.send:
	mov.w	#0x4000,r6
.sw:
	btst	#7,@0xffff64:32
	bne	.stx
	dec.w	#1,r6
	bne	.sw
	rts
.stx:
	mov.b	r0l,@0xffff63:32
	bclr	#7,@0xffff64:32
	rts
# ===================== KM7: SCOPE READ — one-shot RAW frame reply (s9) =====================
# Builds the reply directly in the CAT TX gap @0xff5849 and starts TX via the stock tail
# @0x19384 (index=0; bset 0xff2034.5; bset TIE 0xfffe92.7; rts) -- bypasses the 60-byte hex
# staging entirely. The TXI ISR @0x1def4 streams LENGTH(0xff2ec4) bytes raw from 0xff5849.
#   ON : [A5][5A][00][FRAMECNT][MASK][512 SPECRAM bytes][FRAMECNT][sum16 hi][sum16 lo]  len=520
#   OFF: [A5][5A][EE]                                                                    len=3
# sum16 = unsigned sum of the 512 data bytes modulo 65536. Dual FRAMECNT = tear guard.
.scoperead:
	mov.l	#0xff5849,er1        ; er1 = TX reply dest
	mov.b	#0xa5,r0l
	mov.b	r0l,@er1
	inc.l	#1,er1
	mov.b	#0x5a,r0l
	mov.b	r0l,@er1
	inc.l	#1,er1
	mov.l	@SCOPEARM:32,er2     ; SCOPEARM
	mov.l	#0x5a42b0c0,er3
	cmp.l	er3,er2
	beq	.srok:16
	# --- OFF: [A5][5A][EE], length 3 ---
	mov.b	#0xee,r0l
	mov.b	r0l,@er1             ; [2] = 0xEE
	mov.w	#3,r0
	mov.w	r0,@0xff2ec4:32      ; length = 3
	jmp	@0x19384:24
.srok:
	sub.b	r0l,r0l
	mov.b	r0l,@er1             ; [2] = 0x00 (status OK)
	inc.l	#1,er1
	mov.b	@FRONT_FC:32,r0l     ; FRONT_FC (start) — double-buffer: last COMPLETE frame's count
	mov.b	r0l,@er1             ; [3]
	inc.l	#1,er1
	mov.b	#0xff,r0l            ; [4] = COMPLETE: front buffer only ever holds whole frames
	mov.b	r0l,@er1             ; [4]
	inc.l	#1,er1
	mov.l	#FRONT,er2        ; er2 = FRONT buffer base (stable snapshot, no tear/incomplete)
	mov.w	@WSTART:32,r0        ; window start bin (default 0; set by ZS4, reset to 0 on arm)
	extu.l	er0
	add.l	er0,er2              ; er2 = FRONT + start
	mov.w	@WCOUNT:32,r4        ; r4 = window count (default 512; set by ZS4)
	sub.w	r5,r5               ; r5 = sum16 = 0
.srcp:
	mov.b	@er2,r0l
	mov.b	r0l,@er1
	extu.w	r0                   ; r0 = byte (r0h=0)
	add.w	r0,r5               ; sum16 += byte
	inc.l	#1,er2
	inc.l	#1,er1
	dec.w	#1,r4
	bne	.srcp
	mov.b	@FRONT_FC:32,r0l     ; FRONT_FC (end) — tear guard (catches a completion landing mid-copy)
	mov.b	r0l,@er1
	inc.l	#1,er1
	mov.b	r5h,r0l
	mov.b	r0l,@er1             ; sum16 hi
	inc.l	#1,er1
	mov.b	r5l,r0l
	mov.b	r0l,@er1             ; sum16 lo
	mov.w	@WCOUNT:32,r0
	add.w	#8,r0                ; length = 5 hdr + COUNT data + FC + 2 sum = COUNT+8
	mov.w	r0,@0xff2ec4:32      ; (default COUNT=512 -> 520, byte-identical to pre-window)
	jmp	@0x19384:24
# ===================== ZS4: set transfer window =====================
# ZS4 <SSS> <CCC> ;  (SSS = start bin, CCC = count, each 3 hex). Stores a clamped
# WSTART/WCOUNT so the next ZS7 streams COUNT bins from FRONT+START. Clamp: start 0..511,
# count 1..512, start+count<=512 (count trimmed). Echoes "ZS"<start:4hex><count:4hex>";".
# A narrower window = fewer CAT bytes = higher frame rate + less contention with AI updates,
# and lets a client pull just the span it wants (bounded by the roofing-filter passband).
.scopewin:
	mov.l	#0xff81cb,er5        ; args right after "ZS4"
	sub.w	r2,r2                ; start accumulator
	mov.b	#3,r4l
.wps:
	mov.b	@er5,r0l
	add.b	#0xd0,r0l
	cmp.b	#0x0a,r0l
	bcs	.wpsd
	add.b	#0xf9,r0l
.wpsd:
	and.b	#0x0f,r0l
	extu.w	r0
	shll.w	#2,r2
	shll.w	#2,r2                ; start <<= 4
	or.w	r0,r2                ; start |= nibble
	inc.l	#1,er5
	dec.b	r4l
	bne	.wps
	sub.w	r3,r3                ; count accumulator
	mov.b	#3,r4l
.wpc:
	mov.b	@er5,r0l
	add.b	#0xd0,r0l
	cmp.b	#0x0a,r0l
	bcs	.wpcd
	add.b	#0xf9,r0l
.wpcd:
	and.b	#0x0f,r0l
	extu.w	r0
	shll.w	#2,r3
	shll.w	#2,r3                ; count <<= 4
	or.w	r0,r3                ; count |= nibble
	inc.l	#1,er5
	dec.b	r4l
	bne	.wpc
	; clamp start to 0..511
	cmp.w	#512,r2
	bcs	.wstok               ; start < 512 -> ok
	mov.w	#511,r2
.wstok:
	; clamp count to 1..512
	mov.w	r3,r3
	bne	.wctnz
	mov.w	#1,r3                ; count 0 -> 1
.wctnz:
	cmp.w	#512,r3
	bls	.wctok               ; count <= 512 -> ok
	mov.w	#512,r3
.wctok:
	; if start+count > 512 -> count = 512 - start
	mov.w	r2,r0
	add.w	r3,r0
	cmp.w	#512,r0
	bls	.wstore
	mov.w	#512,r0
	sub.w	r2,r0
	mov.w	r0,r3
.wstore:
	mov.w	r2,@WSTART:32
	mov.w	r3,@WCOUNT:32
	; echo clamped start/count as 4 bytes -> "ZS"<8 hex>";"
	mov.l	#CAPBUF,er1
	mov.b	r2h,r0l
	mov.b	r0l,@er1
	inc.l	#1,er1
	mov.b	r2l,r0l
	mov.b	r0l,@er1
	inc.l	#1,er1
	mov.b	r3h,r0l
	mov.b	r0l,@er1
	inc.l	#1,er1
	mov.b	r3l,r0l
	mov.b	r0l,@er1
	mov.b	#4,r0l
	mov.b	r0l,@CAPCNT:32
	bra	.emit:16
