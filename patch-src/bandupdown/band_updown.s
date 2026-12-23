	;; Band Up/Down for FT-891 MAIN 01-10. Keep the stock BAND press,
	;; 200 x 5 ms countdown, MODE SELECT and final release. Only a short
	;; release becomes UP. A FAST chord before expiry takes priority.
	.h8300s
	.text
	.globl	_bandkeys

	.equ	MATRIX, 0xff2411	; debounced BAND bit 3, FAST bit 4
	.equ	KEY,    0xff2408	; dispatch state : active key (big endian)
	.equ	TIMER,  0xff240b
	.equ	EVENT,  0xff200f	; bit 0 suppresses stock release actions
	.equ	PHASE,  0xff8f02	; 0 stock, 1 FAST, 2 chord, 0x10 spent FAST
	.equ	SUP_BU, 0xff8f06	; key-hook chain: slot-0 suppress flag

	;; This is a HANDLER for the shared key-hook chain (keyhook_chain.s), not a
	;; standalone 0xCE82 detour.  The chain head has already run `jsr 0xD014;
	;; jsr 0xD0BC` and pre-cleared SUP_BU to 0, then `jsr`s here.  We return by
	;; `rts`; to make stock skip the band press/release we set SUP_BU = 1, and to
	;; let stock run we leave SUP_BU at 0.  (No replay / no jmp @0xCE8A here.)
_bandkeys:
	mov.b	@MATRIX:32, r0l
	and.b	#0x18, r0l
	mov.l	#PHASE, er3
	mov.b	@er3, r1l
	cmp.b	#2, r1l
	beq	.Lpending:16
	cmp.b	#0, r1l
	bne	.Lfast

	;; Leave other active keys (including Shift) to the dispatcher.
	mov.w	@KEY:32, r2
	cmp.b	#0, r2h
	beq	.Lidle
	cmp.w	#0x010b, r2		; single key, BAND
	bne	.Lstock
	mov.b	@TIMER:32, r2l
	beq	.Lstock			; already long: FAST cannot reclaim it
	mov.b	@EVENT:32, r2l
	btst	#0, r2l
	bne	.Lstock			; respect stock press guards
	cmp.b	#0x18, r0l
	beq	.Lconsume
	btst	#2, r2l			; all keys released?
	beq	.Lstock
.Lconsume:
	bset	#0, @EVENT:32		; skip BAND SELECT, keep teardown
	cmp.b	#0x18, r0l
	beq	.Lchord
	jsr	@0x2eeb4:24		; stock TX/hardware-ready gate
	bne	.Lstock
	bclr	#2, @0xff2016:32	; UP
	bra	.Lstep
.Lstock:
	mov.b	@PHASE:32, r0l
	bne	.Lwait			; FAST still held after DOWN
	rts				; pass: let stock run (SUP_BU stays 0)

.Lidle:
	btst	#4, r0l
	beq	.Lstock			; includes BAND alone
	mov.b	#1, r1l
.Lfast:
	btst	#4, r0l
	beq	.Lfast_up
	btst	#3, r0l
	beq	.Lsave
.Lchord:
	mov.b	#2, r1l
.Lsave:
	mov.b	r1l, @er3
.Lwait:
	mov.b	#1, r0l
	mov.b	r0l, @SUP_BU:32		; suppress: FAST held / chord pending
	rts
.Lfast_up:
	mov.b	#0, r2l
	mov.b	r2l, @er3
	cmp.b	#1, r1l
	bne	.Lstock
	jsr	@0x7004:24		; FAST alone
	bra	.Lstock

.Lpending:
	btst	#3, r0l
	bne	.Lwait			; even if FAST released first
	mov.b	r0l, @er3		; 0 or spent FAST: allow another BAND, no toggle
	jsr	@0x2eeb4:24
	bne	.Lstock
	bset	#2, @0xff2016:32	; DOWN
.Lstep:
	mov.b	#1, r0l
	jsr	@0xab9a:24		; same band-stack worker as CAT BU/BD
	bra	.Lstock
