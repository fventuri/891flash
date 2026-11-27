	;; ifshift_preserve.s — keep IF SHIFT & IF WIDTH across a band change (FT-891 MAIN).
	;;
	;; Peter HB9PJT: IF SHIFT / IF WIDTH reset on every band switch. Root cause
	;; (hardware-confirmed): the band-stack recall calls the DSP-filter reset
	;; routine 0x324a (-> 0x3290), which clears the per-mode width/shift records
	;; back to factory defaults. That reset lives inside the shared VFO-apply
	;; routine and also runs on mode changes, so we must act ONLY on band changes.
	;;
	;; Band changes (CAT BU/BD, front-panel BAND, and the band up/down patch) ALL
	;; funnel through the band worker 0xAB9A. So:
	;;   - Entry hook on 0xAB9A: snapshot the per-mode filter records
	;;     0xFF207B..0xFF20A2 (40 B) into scratch 0xFF8F20, and arm a magic token.
	;;   - Wrap both `jsr 0x324a` sites (0x3202, 0x323c): run the stock reset, then
	;;     if armed, copy the snapshot back (restoring width/shift) and disarm. The
	;;     stock apply code that runs right after 0x324a then pushes the restored
	;;     values to the DSP.
	;;
	;; Magic token (word @0xFF8F1E = 0xA55A armed) makes a spurious restore from
	;; uninitialized RAM astronomically unlikely at cold boot (1/65536) and self-
	;; clears. Scratch RAM 0xFF8F1E..0xFF8F47 is unused by stock firmware.
	;;
	;; Standalone: hooks 0xAB9A (shared by all band changes) and does NOT modify the
	;; band up/down patch; works whether or not that patch is also installed.
	;;
	;; Hook bytes (applied by the patch JSON, not here):
	;;   0xAB9A: `6d f0 5e 00 3a 52` (push r0; jsr 0x3a52) -> `jmp _ifs_entry` + nop
	;;   0x3202: `jsr 0x324a` -> `jsr _ifs_restore`
	;;   0x323c: `jsr 0x324a` -> `jsr _ifs_restore`
	.h8300s
	.text

	;; ---- entry hook on 0xAB9A: save filter records + arm ----
	.globl	_ifs_entry
_ifs_entry:
	mov.l	er1, @-er7
	mov.l	er2, @-er7
	mov.l	er3, @-er7
	mov.l	er4, @-er7
	mov.l	#0xff207b, er1		; src = per-mode filter records (live)
	mov.l	#0xff8f20, er2		; dst = scratch snapshot
	mov.b	#40, r3l
.Lesave:
	mov.b	@er1+, r4l
	mov.b	r4l, @er2
	inc.l	#1, er2
	dec.b	r3l
	bne	.Lesave
	mov.w	#0xa55a, r3
	mov.w	r3, @0xff8f1e:32	; arm token
	mov.l	@er7+, er4
	mov.l	@er7+, er3
	mov.l	@er7+, er2
	mov.l	@er7+, er1
	;; displaced original 0xAB9A instructions, then resume:
	mov.w	r0, @-er7		; (orig 0xab9a) push r0
	jsr	@0x3a52:24		; (orig 0xab9c)
	jmp	@0xaba0:24		; resume stock body after the jsr

	;; ---- wrap of `jsr 0x324a`: reset, then restore if armed ----
	.globl	_ifs_restore
_ifs_restore:
	jsr	@0x324a:24		; stock DSP-filter reset (defaults)
	mov.l	er3, @-er7
	mov.w	@0xff8f1e:32, r3	; armed?
	cmp.w	#0xa55a, r3
	bne	.Lrdone
	mov.l	er1, @-er7
	mov.l	er2, @-er7
	mov.l	er4, @-er7
	mov.w	#0x0, r3
	mov.w	r3, @0xff8f1e:32	; disarm (one-shot)
	mov.l	#0xff8f20, er1		; src = snapshot
	mov.l	#0xff207b, er2		; dst = per-mode filter records (live)
	mov.b	#40, r3l
.Lrloop:
	mov.b	@er1+, r4l
	mov.b	r4l, @er2
	inc.l	#1, er2
	dec.b	r3l
	bne	.Lrloop
	mov.l	@er7+, er4
	mov.l	@er7+, er2
	mov.l	@er7+, er1
.Lrdone:
	mov.l	@er7+, er3
	rts
