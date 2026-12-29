	;; silent_band.s — FT-891 Band Up/Down v3.0 (SILENT-BAND machine), keyhook-chain SLOT 0.
	;;
	;; Self-contained release-triggered band up/down. Ported from the proven standalone
	;; band_updown.s but MATRIX-only (0xFF2411), with NO dependence on the stock KEY/EVENT
	;; dispatch state, so it can SUPPRESS stock the ENTIRE time BAND/FAST is held -> holding
	;; BAND is completely SILENT (no stock band-select flash, no stray mode toggle). This gives
	;; a wide, forgiving window for a chord (e.g. the EQ's BAND+[A/B] / BAND+[V/M] quick-recall).
	;; Everything is decided on RELEASE:
	;;   lone BAND release      -> band UP
	;;   FAST co-held release   -> band DOWN
	;;   A/B or V/M co-held     -> NO band action (another chain handler, e.g. the EQ, owns it)
	;;   lone FAST release      -> fast-step toggle (0x7004), unless "spent" by an overlay chord
	;;
	;; Registered as keyhook-chain slot 0 (TABLE @0x2F7F0 = &_bandkeys). The chain head has
	;; already run jsr 0xD014 / 0xD0BC and pre-cleared SUP_BU=0; we set SUP_BU=1 to make stock
	;; skip the key, 0 to let it run, and rts. Contains only the mod author's code; no Yaesu bytes.
	;;
	;; STATE byte BANDF=0xFF8F03 (own; clear of chain SUP flags 05/06/07 and modekeys 08+):
	;;   b0 oldBAND, b1 oldFAST, b2 FAST-chord(band-down pending), b3 softkey-chord(no band action).
	;; SPENT handshake 0xFF8F02 bit4 (=0x10): an overlay FAST+softkey chord sets it to say "this
	;; FAST hold was consumed, don't fast-toggle"; honored on FAST release, then cleared.
	;; Clobbers r0l/r1l/r2l/r3l + regs across the stock calls; state is SAVED before any jsr and
	;; MATRIX re-read after, so clobbering is safe (the chain head preserves nothing).
	.h8300sx
	.text
	.globl	_bandkeys
	.equ	BANDF,  0xff8f03
	.equ	SUP_BU, 0xff8f06
_bandkeys:
	mov.b	@0xff2411:32,r0l	; MATRIX: BAND=.3 FAST=.4 A/B=.2 V/M=.1
	mov.b	@BANDF:32,r1l		; state
	sub.b	r3l,r3l			; action: 0 none / 1 up / 2 down / 3 fast-toggle
	;; --- latch chords while BAND is physically down ---
	btst	#3,r0l
	beq	.Lbm_rel		; BAND up -> no latching, go to release/idle logic
	btst	#4,r0l			; FAST co-held?
	beq	.Lbm_sk
	bset	#2,r1l			; FAST chord -> band DOWN pending
.Lbm_sk:
	mov.b	r0l,r2l
	and.b	#0x06,r2l		; A/B(.2) or V/M(.1) co-held?
	beq	.Lbm_rel
	bset	#3,r1l			; softkey chord -> NO band action
.Lbm_rel:
	;; --- BAND release edge?  old(b0)=1 and BAND(.3)=0 ---
	btst	#0,r1l
	beq	.Lbm_fast
	btst	#3,r0l
	bne	.Lbm_fast
	btst	#3,r1l			; softkey chord this hold? -> no band action
	bne	.Lbm_fast
	btst	#2,r1l			; FAST chord? -> down
	beq	.Lbm_up
	mov.b	#2,r3l
	bra	.Lbm_fast
.Lbm_up:
	mov.b	#1,r3l
.Lbm_fast:
	;; --- FAST release edge?  old(b1)=1 and FAST(.4)=0 ---
	btst	#1,r1l
	beq	.Lbm_clr2
	btst	#4,r0l
	bne	.Lbm_clr2
	mov.b	@0xff8f02:32,r2l	; SPENT by an overlay chord?
	btst	#4,r2l
	beq	.Lbm_fnorm
	sub.b	r2l,r2l			; yes -> clear spent, do NOT toggle
	mov.b	r2l,@0xff8f02:32
	bra	.Lbm_clr2
.Lbm_fnorm:
	btst	#2,r1l			; part of a BAND+FAST (band-down) chord? -> no toggle
	bne	.Lbm_clr2
	mov.b	#3,r3l			; lone FAST -> fast-step toggle
.Lbm_clr2:
	;; clear FAST-chord (b2) once BAND and FAST are BOTH up (robust to release order)
	btst	#3,r0l
	bne	.Lbm_oldb
	btst	#4,r0l
	bne	.Lbm_oldb
	bclr	#2,r1l
.Lbm_oldb:
	;; refresh oldBAND (b0); clear softkey-chord (b3) when BAND is up
	bclr	#0,r1l
	btst	#3,r0l
	beq	.Lbm_bup
	bset	#0,r1l
	bra	.Lbm_oldf
.Lbm_bup:
	bclr	#3,r1l
.Lbm_oldf:
	;; refresh oldFAST (b1)
	bclr	#1,r1l
	btst	#4,r0l
	beq	.Lbm_save
	bset	#1,r1l
.Lbm_save:
	mov.b	r1l,@BANDF:32		; save state BEFORE the action clobbers regs
	;; --- perform the selected action ---
	cmp.b	#1,r3l
	beq	.Lbm_do_up
	cmp.b	#2,r3l
	beq	.Lbm_do_dn
	cmp.b	#3,r3l
	beq	.Lbm_do_ft
	bra	.Lbm_fin
.Lbm_do_up:
	jsr	@0x2eeb4:24		; TX/hw-ready gate (can't switch band mid-TX)
	bne	.Lbm_fin
	bclr	#2,@0xff2016:32		; dir = UP
	mov.b	#1,r0l
	jsr	@0xab9a:24		; band-stack recall + retune + display
	bra	.Lbm_fin
.Lbm_do_dn:
	jsr	@0x2eeb4:24
	bne	.Lbm_fin
	bset	#2,@0xff2016:32		; dir = DOWN
	mov.b	#1,r0l
	jsr	@0xab9a:24
	bra	.Lbm_fin
.Lbm_do_ft:
	jsr	@0x7004:24		; stock FAST-step toggle
.Lbm_fin:
	;; --- suppress stock while BAND or FAST is physically down (silent hold) ---
	mov.b	@0xff2411:32,r0l	; re-read (band step clobbered r0l)
	btst	#3,r0l
	bne	.Lbm_sup
	btst	#4,r0l
	bne	.Lbm_sup
	rts				; nothing held -> SUP_BU stays 0 (head pre-cleared) -> stock runs
.Lbm_sup:
	mov.b	#1,r0l
	mov.b	r0l,@SUP_BU:32		; SUP_BU = 1 -> stock key dispatch skipped
	rts
