	;; ifshift_preserve.s — keep IF SHIFT & IF WIDTH across a band change (FT-891 MAIN).
	;;
	;; Peter HB9PJT: "IF SHIFT and IF WIDTH get reset after every band switch."
	;;
	;; ROOT CAUSE (hardware-traced 2026-12-06): a band/VFO recall re-initialises
	;; the DSP-filter records in RAM via routine 0x324a (-> 0x3290), which writes
	;; mode-default CONSTANTS over the working filter block 0xFF2072..0xFF20B1.
	;; The user-visible state lives in the active record 0xFF207B..0xFF2085:
	;;     0xFF2081      = IF WIDTH code      (e.g. 0x0D=2.4k default, 0x13=3.0k)
	;;     0xFF2082/2083 = IF SHIFT, Hz, big-endian word (e.g. 0x01F4 = +500)
	;;     0xFF207B      = active/highlight flags (SFT/WDH "engaged" indicators)
	;; 0x324a is reached ONLY from two call sites, both inside the VFO-apply 0x3156:
	;;     0x3202  and  0x323c   (whole-firmware search: no other caller)
	;; A plain MODE change does NOT run 0x324a's reset body (verified: the record
	;; is untouched across USB<->CW<->DATA), and width/shift survive a power cycle
	;; (restored from NVM independently of 0x324a) — so wrapping 0x324a is safe at
	;; boot and inert on mode changes.
	;;
	;; THE PATCH (v3.1): wrap BOTH jsr 0x324a sites. _ifs_keep snapshots the active
	;; record 0xFF207B..0xFF2085 (11 B: flags + width + shift) BEFORE the reset,
	;; runs the stock reset, then copies the snapshot back. The following stock
	;; apply (0x3aa6/0x8816) pushes the restored record to the DSP. Net effect:
	;; the band recall no longer wipes width/shift (nor their SFT/WDH highlight);
	;; because the recall loads the incoming band's own record before 0x324a, each
	;; band keeps its OWN width/shift (per-band memory), and returning to a band
	;; restores what you set there. Mode changes and cold boot are unaffected.
	;;
	;; WHY v1.0/v1.1/v2.0 FAILED (all hardware-disproven):
	;;   v1.0 hooked 0xAB9A (the CAT band worker) + v1.1 added 0xCC94/0xCE5C — none
	;;   on the resetting path. v2.0 "armed" at 0x3b88 then restored at the 0x324a
	;;   wraps, but 0x3b88 is called from only 3 sites while its continuation 0x3b8c
	;;   is entered DIRECTLY from 12 sites (bypassing the arm), so on the real band
	;;   path the arm token was never set and the restore never fired. Acting at
	;;   0x324a itself (2 call sites, both covered) removes the arming problem.
	;;
	;; Scratch: snapshot buffer 0xFF8F20..0xFF8F2A (11 B), unused by stock and by
	;; the other cave patches (band-updown 0xFF8F02, waitdefer 0xFF8F00/01,
	;; modekeys 0xFF8F08..0D). Standalone; stacks with those + voltmeter.
	;; Author's own code; apply to your own official firmware image.
	;;
	;; Hook bytes (applied by the patch JSON, not here):
	;;   0x3202: `5e 00 32 4a` (jsr 0x324a) -> `jsr _ifs_keep` (5e 02 f5 40)
	;;   0x323c: `5e 00 32 4a` (jsr 0x324a) -> `jsr _ifs_keep` (5e 02 f5 40)
	.h8300s
	.text
	.globl	_ifs_keep
	;; ---- wrap of `jsr 0x324a`: snapshot active record, reset, restore ----
_ifs_keep:
	mov.l	er1, @-er7
	mov.l	er2, @-er7
	mov.l	er3, @-er7
	mov.l	er4, @-er7
	mov.l	#0xff207b, er1		; src = live active filter record
	mov.l	#0xff8f20, er2		; dst = scratch snapshot
	mov.b	#11, r3l
.Lsnap:
	mov.b	@er1+, r4l
	mov.b	r4l, @er2
	inc.l	#1, er2
	dec.b	r3l
	bne	.Lsnap
	jsr	@0x324a:24		; stock DSP-filter reset (writes mode defaults)
	mov.l	#0xff8f20, er1		; src = snapshot
	mov.l	#0xff207b, er2		; dst = live active filter record
	mov.b	#11, r3l
.Lrest:
	mov.b	@er1+, r4l
	mov.b	r4l, @er2
	inc.l	#1, er2
	dec.b	r3l
	bne	.Lrest
	mov.l	@er7+, er4
	mov.l	@er7+, er3
	mov.l	@er7+, er2
	mov.l	@er7+, er1
	rts
