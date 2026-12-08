	.h8300sx
	.text
# ============================================================================
# CAVE A (chunk): DSP-RX-ISR hook, load @0x2FD00. Replaces caveA_peek.
# Entered by jmp @0x2FD00 at the RX ISR @0x2031e (replaces push er0; read RDR; clear RDRF).
# Three paths, decided per received byte (byte in r0l, er0 already pushed):
#   PEEKFLAG(0xff2ea0)!=0  -> legacy peek capture into CAPBUF (unchanged).
#   CHUNKPEND(0xff2eb1)!=0 -> jmp CHUNKCAP @0x2F500 (0xB0 live-scope reply capture).
#   else                   -> jmp stock meter state machine @0x20330.
# ============================================================================
	mov.l	er0,@-er7            ; displaced 0x2031e (push er0)
	mov.b	@0xffff65:32,r0l     ; displaced 0x20322 (read RDR -> byte)
	bclr	#6,@0xffff64:32      ; displaced 0x20328 (clear RDRF)
	mov.b	@0xff2ea0:32,r0h     ; PEEKFLAG
	bne	.peekcap             ; peeking -> legacy capture
	mov.b	@0xff2eb1:32,r0h     ; CHUNKPEND
	beq	.normal              ; neither -> stock ISR
	jmp	@0x2FB00:24          ; CHUNKCAP (D=30 build, relocated 0x2F700->0x2FB00 for size; byte in r0l)
.peekcap:
	mov.l	er1,@-er7            ; save er1
	mov.b	@0xff2ea1:32,r1l     ; CAPCNT
	mov.b	@0xff2ea2:32,r1h     ; EXPLEN
	cmp.b	r1h,r1l
	bcc	.full                ; CAPCNT >= EXPLEN -> full
	extu.w	r1
	extu.l	er1
	add.l	#0xff2ed0,er1        ; &CAPBUF[CAPCNT]
	mov.b	r0l,@er1
	mov.b	@0xff2ea1:32,r1l
	inc.b	r1l
	mov.b	r1l,@0xff2ea1:32     ; CAPCNT++
.full:
	mov.l	@er7+,er1
	mov.l	@er7+,er0
	rte
.normal:
	jmp	@0x20330:24          ; stock RX state machine
