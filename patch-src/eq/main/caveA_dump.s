	.h8300sx
	.text
# ============================================================================
# CAVE A (peek): DSP-RX-ISR capture hook, load @0x2F200.
# Entered by replacing the first insn of the RX ISR @0x2031e with jmp @0x2F200:24.
# Replays the 3 displaced insns (push er0; read RDR; clear RDRF).
# If PEEKFLAG(0xff2ea0)!=0 : store the byte into CAPBUF[CAPCNT], bump CAPCNT (<=EXPLEN),
#   and return from interrupt cleanly (pop er0; rte) WITHOUT running the stock state machine.
# Else : jmp @0x20330 (stock meter state machine) -> normal operation untouched.
#   PEEKFLAG 0xff2ea0 | CAPCNT 0xff2ea1 | EXPLEN 0xff2ea2 | CAPBUF 0xff2ed0..
# ============================================================================
	mov.l	er0,@-er7            ; displaced 0x2031e (push er0)
	mov.b	@0xffff65:32,r0l     ; displaced 0x20322 (read RDR -> byte)
	bclr	#6,@0xffff64:32      ; displaced 0x20328 (clear RDRF)
	mov.b	@0xff2ea0:32,r0h     ; PEEKFLAG
	beq	.normal              ; not peeking -> stock ISR
	# --- peek capture ---
	mov.l	er1,@-er7            ; save er1
	mov.b	@0xff2ea1:32,r1l     ; r1l = CAPCNT
	mov.b	@0xff2ea2:32,r1h     ; r1h = EXPLEN
	cmp.b	r1h,r1l              ; CAPCNT - EXPLEN
	bcc	.full                ; CAPCNT >= EXPLEN -> buffer full, skip store
	extu.w	r1                   ; r1 = CAPCNT (clear r1h)
	extu.l	er1                  ; er1 = CAPCNT
	add.l	#0xff2ed0,er1        ; er1 = &CAPBUF[CAPCNT]
	mov.b	r0l,@er1             ; CAPBUF[CAPCNT] = byte
	mov.b	@0xff2ea1:32,r1l     ; CAPCNT++
	inc.b	r1l
	mov.b	r1l,@0xff2ea1:32
.full:
	mov.l	@er7+,er1            ; restore er1
	mov.l	@er7+,er0            ; restore er0 (ISR push)
	rte                          ; clean return from interrupt
.normal:
	jmp	@0x20330:24          ; stock RX state machine
