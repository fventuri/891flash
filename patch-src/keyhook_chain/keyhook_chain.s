	;; keyhook_chain3.s — 3-SLOT front-panel key-hook chain head (extends the shipped 2-slot
	;; keyhook_chain.s). Loads at 0x2F760 (0xCE82 -> jmp 0x2F760). Adds slot 2 for the on-radio
	;; PARAMETRIC-EQ UI (_peq_keys), with its own suppress flag SUP_PEQ = 0xFF8F05.
	;;
	;; Slot table @0x2F7F0: [0]=bandupdown (SUP_BU 0xFF8F06), [1]=graphic EQ (SUP_EQ 0xFF8F07),
	;; [2]=parametric EQ (SUP_PEQ 0xFF8F05). Head replays 0xD014/0xD0BC once, pre-clears all three
	;; flags to 0 (default PASS), jsr's each non-empty (!=0xFFFFFFFF) handler, then suppresses stock
	;; key processing (returns up a level) iff ANY flag is set, else falls through to 0xCE8A.
	;; Fully backward-compatible: an empty slot 2 behaves exactly like the 2-slot head.
	.h8300sx
	.text
	.globl	_keyhook_chain

	.equ	SUP_PEQ, 0xff8f05	; slot 2 suppress flag (free; 0xFF8F08+ is modekeys)
	.equ	SUP_BU,  0xff8f06	; slot 0
	.equ	SUP_EQ,  0xff8f07	; slot 1
	.equ	TABLE,   0x2f7f0	; 3 x 32-bit handler pointers (0xFFFFFFFF = empty)

_keyhook_chain:
	jsr	@0xd014:24		; stock debounce (once)
	jsr	@0xd0bc:24		; stock edge/keycode (once)
	sub.b	r0l,r0l
	mov.b	r0l,@SUP_BU:32		; pre-clear all three flags -> default PASS
	mov.b	r0l,@SUP_EQ:32
	mov.b	r0l,@SUP_PEQ:32
	;; slot 0
	mov.l	@TABLE:32,er0
	mov.l	#0xffffffff,er1
	cmp.l	er1,er0
	beq	.Lslot1
	jsr	@er0
.Lslot1:
	mov.l	@TABLE+4:32,er0
	mov.l	#0xffffffff,er1
	cmp.l	er1,er0
	beq	.Lslot2
	jsr	@er0
.Lslot2:
	mov.l	@TABLE+8:32,er0
	mov.l	#0xffffffff,er1
	cmp.l	er1,er0
	beq	.Ldecide
	jsr	@er0
.Ldecide:
	mov.b	@SUP_BU:32,r0l
	mov.b	@SUP_EQ:32,r0h
	or.b	r0h,r0l
	mov.b	@SUP_PEQ:32,r0h
	or.b	r0h,r0l
	bne	.Lsuppress		; any handler asked to suppress stock
	jmp	@0xce8a:24		; otherwise continue stock key processing
.Lsuppress:
	rts
