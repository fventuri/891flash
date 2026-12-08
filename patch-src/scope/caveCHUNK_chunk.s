	.h8300sx
	.text
# ============================================================================
# CHUNKCAP (D=30 build, s10d): 0xB0 live-scope reply capture, load @0x2F700. Reached from CAVE A
# per RX byte when CHUNKPEND(0xff2eb1)!=0. r0l = byte; er0 already pushed by the ISR (we pop er0 +
# rte at .cdone). Reply (34 B on the wire -- the verified clean <=34-byte burst; see s10 cliff map):
#     [0xA5][0x5A][idx][30 data][cksum]        cksum = (idx + 30 data) & 0xFF
# 9 chunks/frame, idx 0..8. idx 8 carries 16 real spectrum bytes + 14 zero pad (DSP-filled), so the
# frame is 8*30 + 16 = 256 bytes. A5 5A sync + cksum = robustness.
#
# Good chunk -> SPECRAM[idx*30 + j] = data[j] for every offset < 256 (the 14 pad bytes of chunk 8
# fall at offset >=256 and are DROPPED = "truncate the spectrum to 256 B on the MCU"); then set bit
# idx in the 16-bit MASK16 @0xff2eb4. When all 9 bits (0x01FF) are set -> FRAMECNT++ and the COMPLETE
# flag @0xff2eb6 = 0xFF; MASK16 is LEFT at 0x01FF as a stable "frame ready" marker until the next
# frame's first chunk arrives (which clears MASK16 and the flag). KM7/the PC read 0xff2eb6 at reply
# offset [4] and treat 0xFF as "complete" -- unchanged from the 8-chunk build.
#
# Any chunk end (good/bad/invalid) -> CHUNKPEND=0 + free the poll gate so the scheduler resumes.
# Vars: CHUNKST 0xff2eb2  CHUNKCNT 0xff2eb3  MASK16 0xff2eb4(w)  COMPLETE 0xff2eb6  FRAMECNT 0xff2eb7
#       CKSUM 0xff2eb8  IDX 0xff2eb9 ; SPECRAM 0xff6000 (256 B).
# ============================================================================
	mov.l	er1,@-er7
	mov.l	er2,@-er7
	mov.l	er3,@-er7
	mov.b	@0xff2eb2:32,r1l     ; CHUNKST
	cmp.b	#0,r1l
	bne	.st1
# --- state 0: want A5 ---
	cmp.b	#0xa5,r0l
	bne	.cdone:16
	mov.b	#1,r1l
	mov.b	r1l,@0xff2eb2:32     ; CHUNKST=1
	bra	.cdone:16
.st1:
	cmp.b	#1,r1l
	bne	.st2
# --- state 1: want 5A ---
	cmp.b	#0x5a,r0l
	beq	.lock
	cmp.b	#0xa5,r0l
	beq	.cdone:16            ; another A5 -> stay state 1
	sub.b	r1l,r1l
	mov.b	r1l,@0xff2eb2:32     ; reset -> state 0
	bra	.cdone:16
.lock:
	mov.b	#2,r1l
	mov.b	r1l,@0xff2eb2:32     ; CHUNKST=2
	sub.b	r1l,r1l
	mov.b	r1l,@0xff2eb3:32     ; CHUNKCNT=0
	mov.b	r1l,@0xff2eb8:32     ; CKSUM=0
	bra	.cdone:16
.st2:
# --- state 2: idx(1) + 30 data + cksum(1) ---
	mov.b	@0xff2eb3:32,r1l     ; CHUNKCNT
	cmp.b	#0,r1l
	bne	.cdat
# idx byte (CHUNKCNT==0)
	cmp.b	#18,r0l
	bcc	.finish:16           ; idx >= 18 -> invalid chunk, abandon (18 chunks 0..17)
	mov.b	r0l,@0xff2eb9:32     ; IDX
	mov.b	r0l,@0xff2eb8:32     ; CKSUM = idx
	mov.b	#1,r1l
	mov.b	r1l,@0xff2eb3:32     ; CHUNKCNT=1
	bra	.cdone:16
.cdat:
	cmp.b	#31,r1l
	bcc	.cksumb              ; CHUNKCNT>=31 -> cksum byte (idx + 30 data captured)
# data byte: dest = SPECRAM + idx*30 + (CHUNKCNT-1). cksum += byte always; store only if offset<256.
	mov.b	@0xff2eb9:32,r2l     ; idx
	extu.w	r2
	extu.l	er2
	mov.l	er2,er3
	shll.l	#5,er2               ; idx*32
	shll.l	#1,er3               ; idx*2
	sub.l	er3,er2              ; idx*30
	mov.b	r1l,r3l              ; CHUNKCNT
	dec.b	r3l                  ; CHUNKCNT-1
	extu.w	r3
	extu.l	er3
	add.l	er3,er2              ; idx*30 + (CHUNKCNT-1) = spectrum offset
	mov.b	@0xff2eb8:32,r3l     ; CKSUM
	add.b	r0l,r3l
	mov.b	r3l,@0xff2eb8:32     ; CKSUM += byte  (over all 30 incl pad; pad bytes add 0)
	cmp.l	#512,er2
	bcc	.nostore             ; offset >= 512 -> truncate (drop chunk-17's 28 pad bytes)
	add.l	#0xff6000,er2
	mov.b	r0l,@er2             ; SPECRAM[offset] = byte
.nostore:
	inc.b	r1l                  ; CHUNKCNT++  (r1l = old count)
	mov.b	r1l,@0xff2eb3:32
	bra	.cdone:16
.cksumb:
# cksum byte: r0l = received cksum
	mov.b	@0xff2eb8:32,r2l     ; computed CKSUM
	cmp.b	r2l,r0l
	bne	.finish:16           ; bad cksum -> drop chunk
# good chunk (Phase B): MASK32 |= (1 << idx), idx 0..17.  MASK is now 32-bit @0xff6404 (18 bits
# won't fit a word); diag counters removed (they collided with the 512 B back buffer @0xff6000).
	mov.l	#1,er2
	mov.b	@0xff2eb9:32,r3l     ; idx
.shb:
	cmp.b	#0,r3l
	beq	.shbd
	shll.l	er2                  ; er2 <<= 1
	dec.b	r3l
	bra	.shb
.shbd:
	mov.l	@0xff6404:32,er3     ; MASK32
	cmp.l	#0x0003ffff,er3
	bne	.noclr
	sub.l	er3,er3              ; stale-complete -> clear MASK32 for the new frame
	mov.b	r3l,@0xff2eb6:32     ; COMPLETE flag = 0 (r3l=0)
.noclr:
	or.l	er2,er3
	and.l	#0x0003ffff,er3      ; keep only the 18 valid chunk bits (clears garbage / idx>17)
	mov.l	er3,@0xff6404:32     ; MASK32 |= (1<<idx)
	cmp.l	#0x0003ffff,er3
	bne	.finish:16           ; frame not yet complete
	mov.b	@0xff2eb7:32,r3l     ; FRAMECNT++
	inc.b	r3l
	mov.b	r3l,@0xff2eb7:32
	mov.b	#0xff,r3l
	mov.b	r3l,@0xff2eb6:32     ; COMPLETE flag = 0xFF (MASK16 kept at 0x01FF)
# s12d DOUBLE-BUFFER: on frame completion copy the back buffer (SPECRAM 0xff6000) -> FRONT buffer
# (0xff6200, 256B) and latch FRONT_FC = FRAMECNT @0xff6110. KM7 serves the FRONT buffer, so every
# read is a WHOLE COMPLETE frame (no mid-assembly "incomplete", no tear). ~64 longword copy runs in
# the RX-ISR once per frame (~11 Hz, ~50us) -- the next chunk is ~7.7ms away, so no RX overrun.
# Clobbers er0 (ISR-saved, restored @.cdone) + er1/er2/r3 (saved @entry). r1l is re-zeroed at .finish.
	mov.l	#0xff6000,er1        ; src = back buffer
	mov.l	#0xff6200,er2        ; dst = front buffer
	mov.w	#128,r3              ; 128 longwords = 512 B
.cpfront:
	mov.l	@er1+,er0
	mov.l	er0,@er2
	adds	#4,er2
	dec.w	#1,r3
	bne	.cpfront
	mov.b	@0xff2eb7:32,r0l     ; FRONT_FC = FRAMECNT (latched with the front frame)
	mov.b	r0l,@0xff6400:32
.finish:
	sub.b	r1l,r1l
	mov.b	r1l,@0xff2eb2:32     ; CHUNKST=0
	mov.b	r1l,@0xff2eb1:32     ; CHUNKPEND=0
	bclr	#5,@0xff202c:32      ; free poll gate (reply pending)
	bclr	#4,@0xff202c:32
	bclr	#3,@0xff202c:32
	mov.b	r1l,@0xff2d43:32     ; reply type = 0
.cdone:
	mov.l	@er7+,er3
	mov.l	@er7+,er2
	mov.l	@er7+,er1
	mov.l	@er7+,er0            ; ISR push
	rte
