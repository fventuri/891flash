	.h8300sx
	.text
# ============================================================================
# CAVE CMD: new-CAT-verb pre-check, load @0x2FA00.
# Hooked at 0x192da (replaces the parser's `jsr @0x19208`). Lets us add a brand-new
# 2-letter CAT verb "ZS" (the DSP scope) WITHOUT hijacking any stock command -- KM keeps
# its stock keyer-memory handler.
#
# On entry the received CAT line sits at 0xff81c8.. : [verb0][verb1][subdigit][args...].
# We first run the displaced call (0x19208), then test the verb:
#   verb == "ZS"  -> reproduce the EXACT state the stock dispatcher hands a command handler
#                    (bit6 of 0xff2034 set + bit0 cleared, as 0x1933a/0x193a0 do; stack top =
#                    0x19346 so the scope cave's reply-tail `rts` lands in stock CAT cleanup),
#                    then jmp into the scope cave @0x2FE00 (it emits its own reply).
#   otherwise      -> rts back to 0x192de so the stock parser handles the command normally
#                    (its 121-entry name-table search + handler dispatch is untouched).
#
# Why this is stack-clean: stock path is  caller -> 0x192c0 -> jsr 0x193a0(push 0x19346)
# -> jsr 0x2a6aa(pops its own ret) -> jmp handler; handler's final rts pops 0x19346 -> cleanup
# -> rts -> caller. We arrive via jsr @0x2FA00 (push 0x192de); on a match we swap that for
# 0x19346, giving the scope cave the identical frame it gets today under the KM hijack.
# ============================================================================
	jsr	@0x19208:24          ; displaced original call
	mov.b	@0xff81c8:32,r3h     ; verb char 0
	mov.b	@0xff81c9:32,r3l     ; verb char 1
	bclr	#7,r3h               ; match the parser's name-compare (ignores bit7 of char0)
	cmp.b	#0x5a,r3h            ; 'Z'
	bne	.pass
	cmp.b	#0x53,r3l            ; 'S'
	bne	.pass
	# --- "ZS" matched: build the stock handler-entry frame, then enter the scope cave ---
	mov.l	@er7+,er0            ; discard our hook return (0x192de)
	bset	#6,@0xff2034:32      ; stock dispatch sets this at 0x1933a
	mov.b	@0xff8204:32,r3l     ; 0x193a0 side effect (harmless; cave reloads r3)
	bclr	#0,@0xff2034:32      ; 0x193a0 clears this
	mov.l	#0x19346,er0
	mov.l	er0,@-er7            ; scope cave's reply-tail rts -> stock CAT cleanup @0x19346
	jmp	@0x2FE00:24
.pass:
	rts                          ; not ours -> let the stock parser continue at 0x192de
