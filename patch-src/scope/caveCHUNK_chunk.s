	.h8300sx
	.text
	.include "ram.inc"
# ============================================================================
# CHUNKCAP @0x2FB00: cave A routes each pending DSP reply byte here in r0l.
# Each chunk carries sync, index, 30 data bytes and a checksum. Accumulate
# 18 chunks in SPECRAM, dropping the last 28 padding bytes. A complete
# MASK32 publishes the 512-byte frame to FRONT for ZS7.
# ============================================================================
	mov.l	er1,@-er7
	mov.l	er2,@-er7
	mov.l	er3,@-er7
	mov.b	@CHUNKST:32,r1l     ; CHUNKST
	cmp.b	#0,r1l
	bne	.st1
# --- state 0: want A5 ---
	cmp.b	#0xa5,r0l
	bne	.cdone:16
	mov.b	#1,r1l
	mov.b	r1l,@CHUNKST:32     ; CHUNKST=1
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
	mov.b	r1l,@CHUNKST:32     ; reset -> state 0
	bra	.cdone:16
.lock:
	mov.b	#2,r1l
	mov.b	r1l,@CHUNKST:32     ; CHUNKST=2
	sub.b	r1l,r1l
	mov.b	r1l,@CHUNKCNT:32     ; CHUNKCNT=0
	mov.b	r1l,@CKSUM:32     ; CKSUM=0
	bra	.cdone:16
.st2:
# --- state 2: idx(1) + 30 data + cksum(1) ---
	mov.b	@CHUNKCNT:32,r1l     ; CHUNKCNT
	cmp.b	#0,r1l
	bne	.cdat
# idx byte (CHUNKCNT==0)
	cmp.b	#18,r0l
	bcc	.finish:16           ; idx >= 18 -> invalid chunk, abandon (18 chunks 0..17)
	mov.b	r0l,@IDX:32     ; IDX
	mov.b	r0l,@CKSUM:32     ; CKSUM = idx
	mov.b	#1,r1l
	mov.b	r1l,@CHUNKCNT:32     ; CHUNKCNT=1
	bra	.cdone:16
.cdat:
	cmp.b	#31,r1l
	bcc	.cksumb              ; CHUNKCNT>=31 -> cksum byte (idx + 30 data captured)
# data byte: dest = SPECRAM + idx*30 + (CHUNKCNT-1). cksum += byte always; store only if offset<512.
	mov.b	@IDX:32,r2l     ; idx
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
	mov.b	@CKSUM:32,r3l     ; CKSUM
	add.b	r0l,r3l
	mov.b	r3l,@CKSUM:32     ; CKSUM += byte  (over all 30 incl pad; pad bytes add 0)
	cmp.l	#512,er2
	bcc	.nostore             ; offset >= 512 -> truncate (drop chunk-17's 28 pad bytes)
	add.l	#SPECRAM,er2
	mov.b	r0l,@er2             ; SPECRAM[offset] = byte
.nostore:
	inc.b	r1l                  ; CHUNKCNT++  (r1l = old count)
	mov.b	r1l,@CHUNKCNT:32
	bra	.cdone:16
.cksumb:
# cksum byte: r0l = received cksum
	mov.b	@CKSUM:32,r2l     ; computed CKSUM
	cmp.b	r2l,r0l
	bne	.finish:16           ; bad cksum -> drop chunk
# good chunk (Phase B): MASK32 |= (1 << idx), idx 0..17.  MASK is now 32-bit @MASK32 (18 bits
# won't fit a word); diag counters removed (they collided with the 512 B back buffer @SPECRAM).
	mov.l	#1,er2
	mov.b	@IDX:32,r3l     ; idx
.shb:
	cmp.b	#0,r3l
	beq	.shbd
	shll.l	er2                  ; er2 <<= 1
	dec.b	r3l
	bra	.shb
.shbd:
	mov.l	@MASK32:32,er3     ; MASK32
	cmp.l	#0x0003ffff,er3
	bne	.noclr
	sub.l	er3,er3              ; stale-complete -> clear MASK32 for the new frame
	mov.b	r3l,@COMPLETE:32     ; COMPLETE flag = 0 (r3l=0)
.noclr:
	or.l	er2,er3
	and.l	#0x0003ffff,er3      ; keep only the 18 valid chunk bits (clears garbage / idx>17)
	mov.l	er3,@MASK32:32     ; MASK32 |= (1<<idx)
	cmp.l	#0x0003ffff,er3
	bne	.finish:16           ; frame not yet complete
	mov.b	@FRAMECNT:32,r3l     ; FRAMECNT++
	inc.b	r3l
	mov.b	r3l,@FRAMECNT:32
	mov.b	#0xff,r3l
	mov.b	r3l,@COMPLETE:32     ; COMPLETE flag = 0xFF
# Publish all 128 longwords before latching FRONT_FC for the ZS7 tear guard.
# Clobbers er0 (ISR-saved, restored @.cdone) + er1/er2/r3 (saved @entry). r1l is re-zeroed at .finish.
	mov.l	#SPECRAM,er1        ; src = back buffer
	mov.l	#FRONT,er2        ; dst = front buffer
	mov.w	#128,r3              ; 128 longwords = 512 B
.cpfront:
	mov.l	@er1+,er0
	mov.l	er0,@er2
	adds	#4,er2
	dec.w	#1,r3
	bne	.cpfront
	mov.b	@FRAMECNT:32,r0l     ; FRONT_FC = FRAMECNT (latched with the front frame)
	mov.b	r0l,@FRONT_FC:32
.finish:
	sub.b	r1l,r1l
	mov.b	r1l,@CHUNKST:32     ; CHUNKST=0
	mov.b	r1l,@CHUNKPEND:32     ; CHUNKPEND=0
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
