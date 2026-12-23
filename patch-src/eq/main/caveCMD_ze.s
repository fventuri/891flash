	.h8300sx
	.text
# ZE new-verb parser pre-check, load @0x2FA00. Hooked at 0x192da (replaces jsr @0x19208).
# Adds the brand-new 2-letter CAT verb "ZE" (DSP poke) WITHOUT hijacking any stock command.
# On "ZE": reproduce the stock handler-entry frame (as caveCMD does for ZS) then jmp @0x2FE00.
	jsr	@0x19208:24          ; displaced original call
	mov.b	@0xff81c8:32,r3h     ; verb char 0
	mov.b	@0xff81c9:32,r3l     ; verb char 1
	bclr	#7,r3h               ; match parser name-compare (ignores bit7 of char0)
	cmp.b	#0x5a,r3h            ; 'Z'
	bne	.pass
	cmp.b	#0x45,r3l            ; 'E'
	bne	.pass
	mov.l	@er7+,er0            ; discard our hook return (0x192de)
	bset	#6,@0xff2034:32      ; stock dispatch sets this at 0x1933a
	mov.b	@0xff8204:32,r3l     ; 0x193a0 side effect (harmless)
	bclr	#0,@0xff2034:32      ; 0x193a0 clears this
	mov.l	#0x19346,er0
	mov.l	er0,@-er7            ; handler reply-tail rts -> stock CAT cleanup @0x19346
	jmp	@0x2FE00:24
.pass:
	rts
