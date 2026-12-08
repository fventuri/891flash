	.h8300sx
	.text
# ============================================================================
# CAVE B (chunk): "ZS" CAT-command handler, load @0x2FE00.
# Reached via caveCMD (the parser pre-check @0x2FA00): the NEW verb "ZS" routes here WITHOUT
# hijacking any stock command (KM is left to its stock keyer-memory handler). Dispatch on the
# sub-command digit @0xff81ca (the byte right after "ZS"):
#   '1' ZS1 AAAAAAAA LL   -> DSP peek (send [FF][04][addr LE][len], capture via CAVE A)
#   '2' ZS2 AAAAAAAA LL   -> read LL bytes of H8S RAM @addr directly (no DSP) -- reads SPECRAM
#                            (0xff6000, the assembled spectrum) + status (FRAMECNT 0xff2eb7 etc.)
#   '3' ZS3 VV            -> arm/disarm scope: VV!=0 writes SCOPEARM(0xff2eba,4B)=0x5A42B0C0 (magic,
#                            cold-RAM safe), VV==0 writes 0 ; echoes VV back
#   '7' ZS7              -> SCOPE READ: one-shot RAW 264 B front-buffer frame (see .scoperead)
# Hex replies: "ZS" <hex bytes> ";" via the shared .emit formatter (reads CAPCNT 0xff2ea1 /
# CAPBUF 0xff2ed0). RAM reads are local + fast + collision-free (no DSP round-trip).
# ============================================================================
	mov.b	@0xff81ca:32,r0l     ; sub-command digit
	cmp.b	#0x32,r0l            ; '2'
	beq	.ramread:16
	cmp.b	#0x33,r0l            ; '3'
	beq	.scopectl:16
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
	mov.b	r3l,@0xff2ea2:32     ; EXPLEN
	mov.b	#1,r0l
	mov.b	r0l,@0xff2ea0:32     ; PEEKFLAG=1
	mov.l	er2,@0xff2ea4:32     ; TMP = addr
	mov.l	#0x00008000,er6
.settle:
	dec.l	#1,er6
	bne	.settle
	mov.b	#0,r0l
	mov.b	r0l,@0xff2ea1:32     ; CAPCNT=0
	mov.b	#0xff,r0l
	bsr	.send:16
	mov.b	#0x04,r0l
	bsr	.send:16
	mov.b	@0xff2ea7:32,r0l
	bsr	.send:16
	mov.b	@0xff2ea6:32,r0l
	bsr	.send:16
	mov.b	@0xff2ea5:32,r0l
	bsr	.send:16
	mov.b	@0xff2ea4:32,r0l
	bsr	.send:16
	mov.b	r3l,r0l
	bsr	.send:16
	mov.l	#0x00080000,er6
.wl:
	mov.b	@0xff2ea1:32,r0l
	mov.b	@0xff2ea2:32,r0h
	cmp.b	r0h,r0l
	bcc	.wdone
	dec.l	#1,er6
	bne	.wl
.wdone:
	mov.b	#0,r0l
	mov.b	r0l,@0xff2ea0:32     ; PEEKFLAG=0
# ===================== shared reply formatter =====================
.emit:
	mov.b	#0x5a,r0l            ; 'Z'  (new CAT verb "ZS" -- no longer hijacks KM)
	mov.b	r0l,@0xff81c8:32
	mov.b	#0x53,r0l            ; 'S'
	mov.b	r0l,@0xff81c9:32
	mov.b	@0xff2ea1:32,r4l     ; CAPCNT
	mov.l	#0xff2ed0,er5        ; CAPBUF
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
	mov.b	@0xff2ea1:32,r0l     ; CAPCNT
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
	mov.l	#0xff2ed0,er1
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
	mov.b	r3l,@0xff2ea1:32     ; CAPCNT = len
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
	mov.b	r1l,@0xff2ed0:32     ; CAPBUF[0] = value (echo VV)
	mov.b	r1l,r1l              ; VV == 0 ?
	beq	.scopeoff
	sub.l	er2,er2
	mov.l	er2,@0xff6404:32     ; MASK32 = 0        (fresh frame accumulator)
	mov.w	r2,@0xff2eb6:32      ; COMPLETE=0, FRAMECNT=0 (eb6,eb7)
	mov.b	r2l,@0xff2eb2:32     ; CHUNKST = 0 (fresh A5 5A sync)
	mov.l	#0x5a42b0c0,er2
	mov.l	er2,@0xff2eba:32     ; ARM: SCOPEARM = magic
	bra	.scopedone
.scopeoff:
	sub.l	er2,er2
	mov.l	er2,@0xff2eba:32     ; DISARM: SCOPEARM = 0
.scopedone:
	mov.b	#1,r0l
	mov.b	r0l,@0xff2ea1:32     ; CAPCNT = 1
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
#   ON : [A5][5A][00][FRAMECNT][MASK][256 SPECRAM bytes][FRAMECNT][sum16 hi][sum16 lo]  len=264
#   OFF: [A5][5A][EE]                                                                    len=3
# sum16 = unsigned sum of the 256 data bytes (<=65280, no overflow). Dual FRAMECNT = tear guard.
.scoperead:
	mov.l	#0xff5849,er1        ; er1 = TX reply dest
	mov.b	#0xa5,r0l
	mov.b	r0l,@er1
	inc.l	#1,er1
	mov.b	#0x5a,r0l
	mov.b	r0l,@er1
	inc.l	#1,er1
	mov.l	@0xff2eba:32,er2     ; SCOPEARM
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
	mov.b	@0xff6400:32,r0l     ; FRONT_FC (start) — double-buffer: last COMPLETE frame's count
	mov.b	r0l,@er1             ; [3]
	inc.l	#1,er1
	mov.b	#0xff,r0l            ; [4] = COMPLETE: front buffer only ever holds whole frames
	mov.b	r0l,@er1             ; [4]
	inc.l	#1,er1
	mov.l	#0xff6200,er2        ; er2 = FRONT buffer src (stable snapshot, no tear/incomplete)
	mov.w	#512,r4              ; count (Phase B: 512-bin spectrum)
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
	mov.b	@0xff6400:32,r0l     ; FRONT_FC (end) — tear guard (catches a completion landing mid-copy)
	mov.b	r0l,@er1
	inc.l	#1,er1
	mov.b	r5h,r0l
	mov.b	r0l,@er1             ; sum16 hi
	inc.l	#1,er1
	mov.b	r5l,r0l
	mov.b	r0l,@er1             ; sum16 lo
	mov.w	#520,r0
	mov.w	r0,@0xff2ec4:32      ; length = 520 (5 hdr + 512 data + FC + sum16)
	jmp	@0x19384:24
