	;; modekeys.s — FT-891 PER-MODE soft keys ([A]/[B]/[C] change with mode).
	;;
	;; Requested by Tim N9PUZ (2026-11-28): let the three programmable soft
	;; keys carry a DIFFERENT function set per operating mode, switching
	;; automatically with the mode.  See HANDOFF_modekeys_20261128.md.
	;;
	;;   4 mode classes, each with its own [A]/[B]/[C] triple:
	;;     class 0 = SSB       (USB, LSB)        mode nibble 0,1
	;;     class 1 = CW        (CW, CW-R)        mode nibble 2,3
	;;     class 2 = DATA/RTTY (RTTY-L/U,DATA-*) mode nibble 6,7,8,9
	;;     class 3 = FM-AM     (FM, AM)          mode nibble 4,5
	;;   (operating mode = 0xFF2070 & 0x0F, confirmed via CAT MD handler 0x1B2C8.)
	;;
	;; Both the key dispatch AND the on-screen soft-key labels read the three
	;; RAM bytes 0xFF8CEE/EF/F0, so swapping those three bytes switches the
	;; whole bar (labels + behaviour) with ZERO per-function code.
	;;
	;; HOOK (stacks with band_updown @0xCE82 and ifshift_preserve @0x3202/0x323c):
	;; the MAIN TASK LOOP (0x15B6..0x15F6) calls, every pass, unconditionally:
	;;     ... 0xB51E (display) ; 0xCE82 (process_keys) ; 0x2935A (task_mode_change)
	;;     ; 0x17BBA (freq_tx) ; loop.
	;; We redirect the `jsr 0x2935A` at 0x15EE (bytes 5e 02 93 5a) to `jsr
	;; _modekeys`; _modekeys re-issues the displaced `jsr 0x2935A` first, then
	;; polls the operating mode and swaps the class if it changed.  Because this
	;; runs EVERY loop pass, it catches a mode change from ANY source (front
	;; panel, CAT MD, memory/band recall) within one pass -- long before any key
	;; press -- and the next display pass repaints the swapped labels.
	;; (v0.9 hooked the band/VFO apply path 0x3206/0x3240; HW test 2026-11-29
	;; showed that path does NOT run on a front-panel mode change -- the live
	;; bytes 0xFF8CEE/EF/F0 never swapped -- so the hook moved to the task loop.)
	;;
	;; EDITABLE IN-MODE WITH STOCK UI: the stock hold-key+MULTI reassign keeps
	;; writing 0xFF8CEE/EF/F0 as always; we snapshot them into the OLD class's
	;; slot on the next class change, so whatever you set in CW stays in CW.
	;; No change to the reassign path.
	;;
	;; PERSISTENCE: 4 x 3-byte class table in free FRAM, base 0x5602, plus a
	;; seed-magic byte 'M' (0x4D) at FRAM 0x5600.  First power-up after flashing
	;; seeds all 4 slots from your current (global) assignments, so nothing is
	;; lost; they diverge only as you edit per mode.  FRAM = MB85RS256A, no wear
	;; concern.  Drivers: readN 0x379C / writeN 0x387C (addr r1, count r2, buf er3).
	;;
	;; RAM scratch (free window 0xFF8F03..0xFF8F1D; band_updown=0xFF8F02,
	;; waitdefer=0xFF8F00/01, ifshift=0xFF8F1E..47):
	;;     0xFF8F08 = lastclass (0..3, or 0xFF = invalid/not-yet-loaded)
	;;     0xFF8F0A/0B = per-power-up RAM-init magic WORD (0xA55A once initialised).
	;;        2-byte signature (even-aligned) so uninitialised RAM is ~1/65536 to
	;;        false-match on a cold boot, vs 1/256 for the old 1-byte magic; a false
	;;        match could let the first mode change mis-save one class slot.
	;;     0xFF8F0C = scratch for the FRAM seed-magic read
	;;     0xFF8F0D = this call's class C (held across FRAM calls, which clobber regs)
	;;     0xFF8F10..12 = shadow of the live EE/EF/F0 as last loaded/saved for the
	;;        current class (v1.1 fix, see .Lsame)
	;;
	;; Author's own code; no Yaesu firmware bytes copied.  Apply to your own
	;; official AH065_M_V0110 image.
	.h8300s
	.text
	.globl	_modekeys
_modekeys:
	jsr	@0x2935a:24		; re-issue the displaced call (what 0x15EE did: task_mode_change)
	mov.l	er0, @-er7
	mov.l	er1, @-er7
	mov.l	er2, @-er7
	mov.l	er3, @-er7

	;; ---- cold-boot self-init (RAM magic word 0xFF8F0A/0B == 0xA55A) ----
	;; NOTE: .Lrun is >127 bytes ahead (past the seed block), out of Bcc disp8
	;; range, so we branch-over-jmp: invert the test with a short bne and reach
	;; .Lrun with an absolute `jmp @:24`.  (GAS silently emits a WRONG wrapped
	;; disp8 for an out-of-range beq instead of relaxing — do not use a far Bcc.)
	mov.w	@0xff8f0a:32, r0	; r0 = RAM-init magic word (even addr)
	cmp.w	#0xa55a, r0
	bne	.Lcold
	jmp	@.Lrun:24		; already initialised this power-up
.Lcold:
	mov.w	#0xa55a, r0
	mov.w	r0, @0xff8f0a:32	; mark RAM initialised for this power-up
	mov.b	#0xff, r0l
	mov.b	r0l, @0xff8f08:32	; lastclass = invalid -> first transition LOADs
	;; FRAM already seeded?  read magic @0x5600
	mov.w	#0x5600, r1
	mov.w	#1, r2
	mov.l	#0xff8f0c, er3
	jsr	@0x379c:24
	mov.b	@0xff8f0c:32, r0l
	cmp.b	#0x4d, r0l		; 'M'
	bne	.Lseed
	jmp	@.Lrun:24		; FRAM already seeded
.Lseed:
	;; seed all 4 class slots from the live (global) EE/EF/F0
	mov.w	#0x5602, r1
	mov.w	#3, r2
	mov.l	#0xff8cee, er3
	jsr	@0x387c:24
	mov.w	#0x5605, r1
	mov.w	#3, r2
	mov.l	#0xff8cee, er3
	jsr	@0x387c:24
	mov.w	#0x5608, r1
	mov.w	#3, r2
	mov.l	#0xff8cee, er3
	jsr	@0x387c:24
	mov.w	#0x560b, r1
	mov.w	#3, r2
	mov.l	#0xff8cee, er3
	jsr	@0x387c:24
	;; set FRAM seed magic 0x5600 = 'M'
	mov.b	#0x4d, r0l
	mov.b	r0l, @0xff8f0c:32
	mov.w	#0x5600, r1
	mov.w	#1, r2
	mov.l	#0xff8f0c, er3
	jsr	@0x387c:24

.Lrun:
	;; ---- classify current operating mode (0xFF2070 & 0x0F) ----
	mov.b	@0xff2070:32, r0l
	and.b	#0x0f, r0l
	mov.b	#0, r2l			; default class 0 (SSB)
	cmp.b	#2, r0l
	bcs	.Lhave			; 0,1 -> SSB(0)
	mov.b	#1, r2l
	cmp.b	#4, r0l
	bcs	.Lhave			; 2,3 -> CW(1)
	mov.b	#3, r2l
	cmp.b	#6, r0l
	bcs	.Lhave			; 4,5 -> FM-AM(3)
	mov.b	#2, r2l
	cmp.b	#10, r0l
	bcs	.Lhave			; 6..9 -> DATA/RTTY(2)
	mov.b	#0, r2l			; 10+ (unused) -> SSB(0)
.Lhave:
	mov.b	r2l, @0xff8f0d:32	; stash C (FRAM calls clobber r2)
	mov.b	@0xff8f08:32, r0l	; r0l = lastclass L
	cmp.b	r2l, r0l
	beq	.Lsame			; class unchanged -> only persist an in-mode edit

	;; ---- transition: save OLD class (if valid), load NEW ----
	cmp.b	#4, r0l
	bcc	.Lload			; L >= 4 -> invalid, skip save
	bsr	.Lslot:16		; r0l = L -> r1 = 0x5602 + L*3  (v1.1: >127 B away now,
					;  so force disp16: GAS wraps an out-of-range disp8 silently)
	mov.w	#3, r2
	mov.l	#0xff8cee, er3
	jsr	@0x387c:24		; writeN: live EE/EF/F0 -> table[L]
.Lload:
	mov.b	@0xff8f0d:32, r0l	; C
	bsr	.Lslot			; r1 = 0x5602 + C*3
	mov.w	#3, r2
	mov.l	#0xff8cee, er3
	jsr	@0x379c:24		; readN: table[C] -> EE/EF/F0 (labels+dispatch follow)
	bsr	.Lsnap			; shadow = what we just loaded
	mov.b	@0xff8f0d:32, r0l	; C
	mov.b	r0l, @0xff8f08:32	; lastclass = C
	bra	.Ldone

	;; ---- class unchanged: persist an in-mode edit straight away (v1.1 fix) ----
	;; v1.0 saved the live bytes to the class slot only on the NEXT class change,
	;; so an edit followed by power-off without a mode-class change was lost: the
	;; cold-boot LOAD put the stale slot back over stock's own saved assignment.
	;; Now: whenever the live EE/EF/F0 differ from the shadow, write them to
	;; table[C] at once (3-byte FRAM write, no wear concern) and update the shadow.
.Lsame:
	mov.b	@0xff8cee:32, r0l
	mov.b	@0xff8f10:32, r0h
	cmp.b	r0h, r0l
	bne	.Lsave
	mov.b	@0xff8cef:32, r0l
	mov.b	@0xff8f11:32, r0h
	cmp.b	r0h, r0l
	bne	.Lsave
	mov.b	@0xff8cf0:32, r0l
	mov.b	@0xff8f12:32, r0h
	cmp.b	r0h, r0l
	beq	.Ldone			; no edit -> no work
.Lsave:
	mov.b	@0xff8f0d:32, r0l	; C
	bsr	.Lslot			; r1 = 0x5602 + C*3
	mov.w	#3, r2
	mov.l	#0xff8cee, er3
	jsr	@0x387c:24		; writeN: live EE/EF/F0 -> table[C]
	bsr	.Lsnap

.Ldone:
	mov.l	@er7+, er3
	mov.l	@er7+, er2
	mov.l	@er7+, er1
	mov.l	@er7+, er0
	rts

	;; r0l = class (0..3)  ->  r1 (word) = 0x5602 + class*3  (clobbers r0,r1)
.Lslot:
	extu.w	r0			; r0 = class (zero-extend r0l)
	mov.w	r0, r1
	add.w	r1, r1			; 2*class
	add.w	r0, r1			; 3*class
	add.w	#0x5602, r1		; + table base
	rts

	;; shadow (0xFF8F10..12) = live EE/EF/F0  (clobbers r0l)
.Lsnap:
	mov.b	@0xff8cee:32, r0l
	mov.b	r0l, @0xff8f10:32
	mov.b	@0xff8cef:32, r0l
	mov.b	r0l, @0xff8f11:32
	mov.b	@0xff8cf0:32, r0l
	mov.b	r0l, @0xff8f12:32
	rts
