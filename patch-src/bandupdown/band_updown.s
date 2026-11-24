	;; band_updown.s — one-press band change for the FT-891 ([BAND]/[FAST]+[BAND]).
	;;
	;;   tap [BAND]            -> band UP   (one band, via stock worker 0xAB9A)
	;;   [FAST]+[BAND] chord   -> band DOWN
	;;
	;; Requested by Indy VK2XB: the stock "tap [BAND] then spin the dial within a
	;; timeout" band change is unusable by feel while driving; this gives TS-480-
	;; style one-press stepping.
	;;
	;; Hook: process_keys @0xCE82 (jsr-called once from the main task loop @0x15EA)
	;; normally does  jsr 0xD014 (debounce) ; jsr 0xD0BC (edge/keycode) ; <state
	;; machine on 0xFF2408> ; jmp 0xD23C (dispatch).  We replace the first 8 bytes
	;; (the two jsr) with  jmp here ; this routine runs those two jsr itself, then a
	;; small RELEASE-TRIGGERED state machine over the stable key-matrix byte1
	;; (0xFF2411): BAND = bit3, FAST = bit4 (verified on hardware 2026-11-24, see
	;; KEY_MATRIX_MAP.md).  While BAND (or FAST) is held we SUPPRESS the stock key
	;; handling (rts from process_keys) so neither the stock BAND band-select nor a
	;; stray FAST toggle fires; the up/down decision is taken on BAND RELEASE from a
	;; "was FAST held during this press" flag, so it is robust to press order. FAST
	;; used ALONE still toggles fast-step normally (replayed via the stock handler
	;; 0x7004 on its release).  When no BAND/FAST bit is set we fall through to the
	;; stock state machine at 0xCE8A so every other key behaves exactly as stock.
	;;
	;; Band step copies the stock CAT BU/BD handlers exactly: TX/hw-ready gate
	;; 0x2EEB4 (so it can't switch band mid-transmit), direction = bit2 of 0xFF2016
	;; (bclr=up / bset=down), r0l=1, then jsr 0xAB9A (band-stack recall + PLL retune
	;; + display).  Wrap-around and band set follow stock BU/BD.
	;;
	;; State byte F = 0xFF8F02 (unused RAM; used RAM ends ~0xff8e37, stack top
	;; 0xffc000 grows down): bit0 = BAND was down last pass, bit1 = FAST was down
	;; last pass, bit2 = a chord (both down) occurred during this press episode.
	;; Contains only the mod author's code; no Yaesu firmware bytes copied.
	.h8300s
	.text
	.globl	_bandkeys
_bandkeys:
	jsr	@0xd014:24		; stock debounce (raw -> stable 0xFF2410..13)
	jsr	@0xd0bc:24		; stock edge/keycode
	mov.b	@0xff2411:32, r0l	; r0l = stable key-matrix byte1
	mov.b	@0xff8f02:32, r1l	; r1l = state flags F
	mov.b	#0x00, r3l		; r3l = action: 0 none / 1 up / 2 down / 3 fast

	;; chord seen? (both BAND and FAST down now)
	btst	#3, r0l
	beq	.Lc
	btst	#4, r0l
	beq	.Lc
	bset	#2, r1l			; chord = 1
.Lc:
	;; BAND release edge?  old-band(F.0)=1 and band(r0.3)=0
	btst	#0, r1l
	beq	.Lb
	btst	#3, r0l
	bne	.Lb
	btst	#2, r1l			; chord during this press?
	beq	.Lbup
	mov.b	#2, r3l			; -> DOWN
	bra	.Lb
.Lbup:
	mov.b	#1, r3l			; -> UP
.Lb:
	;; FAST release edge?  old-fast(F.1)=1 and fast(r0.4)=0
	btst	#1, r1l
	beq	.Lf
	btst	#4, r0l
	bne	.Lf
	btst	#2, r1l			; part of a chord?
	bne	.Lf			; yes -> FAST did nothing (suppressed)
	mov.b	#3, r3l			; FAST alone -> toggle fast-step
.Lf:
	;; clear chord flag once both keys are up
	btst	#3, r0l
	bne	.Lsave
	btst	#4, r0l
	bne	.Lsave
	bclr	#2, r1l
.Lsave:
	;; refresh old-band/old-fast (F.0/F.1) from current r0l bits 3/4
	bclr	#0, r1l
	btst	#3, r0l
	beq	.Lsf
	bset	#0, r1l
.Lsf:
	bclr	#1, r1l
	btst	#4, r0l
	beq	.Lst
	bset	#1, r1l
.Lst:
	mov.b	r1l, @0xff8f02:32	; save flags (before action clobbers regs)

	;; perform the selected action
	cmp.b	#1, r3l
	beq	.Lup
	cmp.b	#2, r3l
	beq	.Ldown
	cmp.b	#3, r3l
	beq	.Lfast
	bra	.Lfin
.Lup:
	jsr	@0x2eeb4:24		; TX/hw-ready gate
	bne	.Lfin
	mov.b	#1, r0l
	bclr	#2, @0xff2016:32	; direction = UP
	jsr	@0xab9a:24
	bra	.Lfin
.Ldown:
	jsr	@0x2eeb4:24
	bne	.Lfin
	mov.b	#1, r0l
	bset	#2, @0xff2016:32	; direction = DOWN
	jsr	@0xab9a:24
	bra	.Lfin
.Lfast:
	jsr	@0x7004:24		; stock FAST key handler (toggle + apply + refresh)
.Lfin:
	;; suppress stock while BAND or FAST is physically down; else run stock
	mov.b	@0xff2411:32, r0l	; re-read (unchanged by band step)
	btst	#3, r0l
	bne	.Lsup
	btst	#4, r0l
	bne	.Lsup
	jmp	@0xce8a:24		; no BAND/FAST -> stock key processing (other keys)
.Lsup:
	rts				; BAND/FAST involved -> suppress stock
