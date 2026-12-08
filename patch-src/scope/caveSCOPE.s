	.h8300sx
	.text
# ============================================================================
# CAVE SCOPE: cooperative [FF][B0] poll sender. Load @0x2F860.
# Hooked at 0x1ef56 (replaces `jsr @0x1f05c`): we call the displaced 0x1f05c first,
# then run the sender. This site is in the comm-service chain (0x1ef38), run every
# main-loop pass once DSP-comm is ready -- the same place the stock meter scheduler runs.
#
# A single [FF][B0] only elicits a DSP chunk ~some of the time, so the sender must RETRY
# fast. Timing is driven by the STOCK reply watchdog @0x1f05c: on each fire we set the
# stock timeout 0xff2e81=0xf (same as the scheduler) and SET gate 0xff202c.5. Then:
#   - success: CHUNKCAP captures our [A5 5A..] reply -> clears CHUNKPEND + frees .5.
#   - miss:    0x1f05c counts 0xff2e81 down (~15ms) and FREES .5 (but not CHUNKPEND).
# Each pass we classify the state and act:
#   SCOPE off                      -> clean up a stuck poll, done.
#   CHUNKPEND=1 & .5 set           -> our poll in flight          -> wait.
#   CHUNKPEND=1 & .5 clear         -> our poll MISSED (0x1f05c)    -> clear CHUNKPEND, re-fire.
#   CHUNKPEND=0 & .5 set           -> a stock meter poll in flight -> wait (meter undisturbed).
#   CHUNKPEND=0 & .5 clear         -> gate idle                    -> fire a scope poll.
# Because the scheduler runs just before us and sends a queued meter poll on a free gate,
# the ~20Hz meter still gets the gate between our (fast-recycling) scope polls.
#
# RAM: SCOPEARM 0xff2eba(4B)  CHUNKPEND 0xff2eb1  CHUNKST 0xff2eb2  (stock) timeout 0xff2e81
# ============================================================================
	jsr	@0x1f05c:24          ; displaced original call (also the stock reply watchdog)
	mov.l	@0xff2eba:32,er0     ; SCOPEARM
	mov.l	#0x5a42b0c0,er1
	cmp.l	er1,er0
	bne	.scoff:16            ; SCOPE off
	mov.b	@0xff2eb1:32,r0l     ; CHUNKPEND
	beq	.chkfire             ; 0 -> no scope poll outstanding
	btst	#5,@0xff202c:32      ; CHUNKPEND=1: still pending?
	bne	.sret:16             ; .5 set -> our poll in flight -> wait
	# CHUNKPEND=1 but .5 clear -> 0x1f05c timed our poll out (miss). Clear + fall to fire.
	sub.b	r0l,r0l
	mov.b	r0l,@0xff2eb1:32     ; CHUNKPEND = 0
	mov.b	r0l,@0xff2eb2:32     ; CHUNKST = 0
.chkfire:
	btst	#5,@0xff202c:32      ; gate busy (meter poll in flight)?
	bne	.sret:16             ; yes -> wait (meter undisturbed)
	# gate idle -> fire a scope poll
	sub.b	r0l,r0l
	mov.b	r0l,@0xff2eb2:32     ; CHUNKST = 0 (fresh A5 5A sync)
	mov.b	#1,r0l
	mov.b	r0l,@0xff2eb1:32     ; CHUNKPEND = 1 (route reply to CHUNKCAP)
	mov.b	#0xff,r0l
	bsr	.ssend:16            ; [FF]
	mov.b	#0xb0,r0l
	bsr	.ssend:16            ; [B0]  (atomic back-to-back; held-FF survival is a DSP-side fix, s12c)
	mov.b	#0x30,r0l
	mov.b	r0l,@0xff2e81:32     ; reply timeout = 0x30 ticks (~48ms): a 34B chunk is ~9ms on the wire +
	                             ; DSP reply latency; 0x0f(~15ms) fired the watchdog mid-chunk -> the miss
	                             ; path reset CHUNKST & re-fired, ABORTING every chunk. 0x1f05c frees .5 on miss.
	bset	#5,@0xff202c:32      ; gate = reply pending
	rts
.scoff:
	mov.b	@0xff2eb1:32,r0l     ; SCOPE off: clean up a stuck outstanding poll
	beq	.sret
	sub.b	r0l,r0l
	mov.b	r0l,@0xff2eb1:32     ; CHUNKPEND = 0
	mov.b	r0l,@0xff2eb2:32     ; CHUNKST = 0
	bclr	#5,@0xff202c:32      ; free poll gate
	bclr	#4,@0xff202c:32
	bclr	#3,@0xff202c:32
.sret:
	rts
# ---- send one byte (r0l) to the DSP via TDR 0xffff63 (polled, BOUNDED) ----
.ssend:
	mov.w	#0x4000,r6
.ssw:
	btst	#7,@0xffff64:32      ; wait TDRE
	bne	.sstx
	dec.w	#1,r6
	bne	.ssw
	rts
.sstx:
	mov.b	r0l,@0xffff63:32     ; TDR
	bclr	#7,@0xffff64:32      ; clear TDRE
	rts
# NOTE (s12b, REVERTED): an inter-byte TEND+gap between [FF] and [B0] was tried to fix the ~60%
# trigger loss -- it made it 0% (lossdiag). The gap guarantees an empty-ring FETCH on the DSP
# between the two bytes, and the DSP's EMPTY handler flushed the held 0xFF before [B0] arrived.
# The real fix is DSP-side: a HOLDGRACE counter that keeps the held 0xFF across empty polls
# (dsp_cave_fft.asm, s12c). Keep the H8S trigger atomic/back-to-back.
