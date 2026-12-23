	;; FT-891 shared front-panel key-hook chain (MAIN 01-10).
	;; Owns the single process_keys detour at 0xCE82 and lets up to two
	;; cooperating patches (e.g. Band Up/Down and the RX EQ panel UI) each run
	;; their own key logic on every scan WITHOUT fighting over the hook.
	;;
	;; Stock 0xCE82 is `jsr @0xD014` (debounce) immediately followed by
	;; `jsr @0xD0BC` (edge/keycode) at 0xCE86, then the dispatcher continues at
	;; 0xCE8A.  This head replays those two calls ONCE, then calls each registered
	;; handler (a pointer table a feature patch fills in), then either returns to
	;; stock at 0xCE8A or suppresses it -- stock runs only if NO handler asked to
	;; suppress it.
	;;
	;; Handler contract (each handler is `jsr`-ed and ends in `rts`):
	;;   - it must NOT replay 0xD014/0xD0BC (the head already did);
	;;   - to SUPPRESS stock for this scan it sets its own flag byte below to 1;
	;;     to PASS it leaves the flag at 0 (the head pre-clears both to 0).
	;;   Slot 0 flag = SUP_BU (0xFF8F06), slot 1 flag = SUP_EQ (0xFF8F07).
	;; A feature registers by writing the 32-bit address of its handler into its
	;; TABLE slot (an in-place edit); an unused slot stays 0xFFFFFFFF (erased) and
	;; is skipped.  With no handler registered the head is a transparent passthrough.
	.h8300sx
	.text
	.globl	_keyhook_chain

	.equ	SUP_BU, 0xff8f06	; slot 0 suppress flag
	.equ	SUP_EQ, 0xff8f07	; slot 1 suppress flag
	.equ	TABLE,  0x2f7f0		; 2 x 32-bit handler pointers (0xFFFFFFFF = empty)

_keyhook_chain:
	jsr	@0xd014:24		; stock debounce (once)
	jsr	@0xd0bc:24		; stock edge/keycode (once)
	sub.b	r0l,r0l
	mov.b	r0l,@SUP_BU:32		; pre-clear both flags -> default PASS
	mov.b	r0l,@SUP_EQ:32
	;; slot 0
	mov.l	@TABLE:32,er0
	mov.l	#0xffffffff,er1
	cmp.l	er1,er0
	beq	.Lslot1
	jsr	@er0			; call handler 0 (sets SUP_BU if it suppresses)
.Lslot1:
	mov.l	@TABLE+4:32,er0
	mov.l	#0xffffffff,er1
	cmp.l	er1,er0
	beq	.Ldecide
	jsr	@er0			; call handler 1 (sets SUP_EQ if it suppresses)
.Ldecide:
	mov.b	@SUP_BU:32,r0l
	mov.b	@SUP_EQ:32,r0h
	or.b	r0h,r0l
	bne	.Lsuppress		; either handler asked to suppress stock
	jmp	@0xce8a:24		; otherwise continue stock key processing
.Lsuppress:
	rts
