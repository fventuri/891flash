	;; eq_ui_mem.s — PHASE-3C-3 MAIN cave for the on-radio graphic-EQ UI (eqdual_optB).
	;; Builds on eq_ui_main.s (3C-1 band-select + 3C-2 fader, both HW-proven 2026-12-21)
	;; and ADDS in-overlay preset SAV/RCL ("memories"). No diagnostics (ID; is stock).
	;;
	;; Four routines, four hooks, one blob at 0x30400:
	;;   _eq_ui_main  (hook 0x223b8, scope-frame send)  — EQ-render injector, gated on
	;;                EQUI_ON: writes mode=3 + selBand + 16 live CURGAINS into the frame,
	;;                PLUS the MEM slot byte (block[4]=0xFF2800) and submode (block[5]=
	;;                0xFF2801) for the panel's "MEM <n>" readout + SAV/RCL box highlight.
	;;   _eq_ui_keys  (hook 0xCE82, process_keys)       — FAST+A/B chord toggles overlay;
	;;                forces DSP graphic mode on entry, restores prior mode on exit. PLUS
	;;                in-overlay soft keys: [A]=save submode, [B]=recall submode, [C]=
	;;                cancel submode / exit overlay, MULTI-press=commit the submode.
	;;   _eq_dec      (hook 0x26294, MULTI decoder store) — MULTI band-select, or slot
	;;                select (0..9) while a SAV/RCL submode is active.
	;;   _eq_fader    (hook 0x2C560, AF-gain handler)   — VOLUME pot = per-band gain fader
	;;                with MIDI pickup; suppresses the normal volume apply while editing.
	;;
	;; ★3C-3 PRESETS (NEW, not yet HW-proven): reuses the dual image's graphic-EQ FRAM
	;; preset format EXACTLY as CAT ZE2/ZE3 do, so on-radio and CAT presets interoperate.
	;;   FRAM: magic 'E'(0x45) @0x5700; slot s (0..9) = 16 gain bytes @0x5702+s*16.
	;;   init-if-needed helper @0x3005e (idempotent); readN @0x379c / writeN @0x387c
	;;   (r1=FRAM addr, r2=count, er3=buf). Save = writeN(CURGAINS 0xFF9100). Recall =
	;;   readN->CURGAINS, push 16 to DSP GAINI8 (_eqpoke_hdr/_eqpoke_byte), re-arm fader pickup.
	;;   UX: [A]->subMode=1 (SAV), [B]->subMode=2 (RCL); MULTI rotate picks slot; MULTI
	;;   press commits + returns to edit; [C] cancels the submode (or, in edit, exits the
	;;   overlay). Soft keys are swallowed only while held + EQUI_ON (band-updown-proven
	;;   suppression), so other keys and the idle key state machine keep running.
	;;
	;; ★3C-1 INPUT MAP (HW-proven): plain MULTI rotation updates **0xFF2422** (decoder
	;; 0x26284, store @0x26294), NOT 0xFF2425 (dead). Main dial = 0xFF241F. Co-opting
	;; 0xFF2422 is free (MULTI has no visible stock effect on plain rotation). We hook
	;; the store, step selBand on the delta vs shadow 0xFF9193, zero the stock delta
	;; (0xFF2421=cur). 0xFF2425 / 0x298A0 / 0x2624e all left STOCK.
	;;
	;; ★3C-2 FADER (HW-proven): VOLUME pot 0xFF2474 (abs 0-255). map(pot)=pot-128 (via
	;; add.b #0x80, mod 256), signed gain code, clamp -128->-127; center=flat, full
	;; CCW=-31.75 dB, CW=+31.75 dB (0.25 dB/code). MIDI pickup: the band's gain does not
	;; move until the pot sweeps through it (re-armed on entry + each band change). On
	;; change: CURGAINS[sel]=map(pot), push 16 gains to DSP (ZE1 path), refresh bars.
	;; AF suppression = jmp 0x2c58a (skips ONLY the volume write/apply; 0x2c58a+ AF/AGC
	;; still runs), so loudness holds while editing. Entry forces DSP MODE=1 (graphic);
	;; exit STAYS graphic (so the edited curve keeps playing) unless the mode before
	;; entry was parametric (2), which is restored. Mode shadow 0xFF9126, prior 0xFF9198.
	;;
	;; EQ-UI RAM (⚠ 0xFF9170..0xFF91AB is the parametric-preset staging buffer = used
	;; only by CAT ZE5/ZE6 in parametric mode, never while the graphic overlay is up,
	;; so 0xFF9190.. aliases it harmlessly; the 16-byte PREVIEW sits CLEAR of it):
	;;   0xFF9190  F        chord flags: b1 oldFAST, b2 chord-in-episode, b3 toggled
	;;   0xFF9191  EQUI_ON  0x5A = overlay ON (sentinel; robust to uninit RAM)
	;;   0xFF9192  selBand  0..15
	;;   0xFF9193  mulShad  our MULTI prev shadow (independent of stock 0xFF2421)
	;;   0xFF9194  potSynced 0 = armed (pickup not caught), 1 = engaged
	;;   0xFF9195  potLast   last mapped pot value (signed, for crossing detect)
	;;   0xFF9198  priorMode DSP mode in effect before overlay entry (restore on exit)
	;;   0xFF9199  subMode   0 = edit, 1 = SAV submode, 2 = RCL submode
	;;   0xFF919A  slot      selected preset slot 0..9 (persists across submodes)
	;;   0xFF919B  keyPrev   previous stable key byte0 (0xFF2410) for soft-key edges
	;;   0xFF919C  weEnteredScp  1 = FAST+A/B auto-switched the panel into SCP display (so
	;;                      exit must switch it back); 0 = SCP was already up / not ours.
	;;   0xFF919D  qrSlot   FAST+V>M quick-recall: last slot recalled (0xFF = none yet)
	;;   0xFF919E  magic    0x4555 once the keys cave has initialised the RAM
	;;   0xFF91B0  curMem   slot 0..9 if the LIVE curve == that saved memory, else 0xFF
	;;                      (drives the edit-mode "MEM n" readout; cleared on any fader
	;;                       edit; set on SAV/RCL commit). 0xFF91B0 is clear of the
	;;                       parametric staging (ends 0xFF91AB).
	;;   0xFF91B1  qrCand   quick-recall scan: current candidate slot (RAM so it survives
	;;   0xFF91B2  qrCount  the FRAM read jsr); remaining tries.
	;;   0xFF91C0..CF PREVIEW  16-byte RCL preview: the scrolled slot read from FRAM,
	;;                      shown in the bars while in RCL submode WITHOUT touching the
	;;                      working CURGAINS (so [C]/cancel restores the edited curve).
	;;                      Also reused as the quick-recall read scratch.
	;;
	;; Refresh: MAIN pushes a scope frame to the panel only on an event (gate
	;; 0xFF2030.1); every EQ-visible change sets it to force one send.
	.h8300sx

	;; ---------------------------------------------------------------- inject
	.section .text.hook,"ax"
	.global _eq_ui_main
_eq_ui_main:
	mov.b	@0xff91d0:32,r0l	; PEQ_ON? (parametric overlay)
	cmp.b	#0xa5,r0l
	bne	.Lnotpeqi
	jmp	@_peq_inject:24		; -> parametric frame (rejoins native send tail)
.Lnotpeqi:
	mov.b	@0xff9191:32,r0l	; EQUI_ON
	cmp.b	#0x5a,r0l
	bne	.Lnative		; overlay off -> leave native scope frame alone
	mov.b	#0x03,r0l
	mov.b	r0l,@0xff27fc:32	; block[0] = mode 3 (EQ sentinel)
	mov.b	@0xff9192:32,r0l	; selBand
	and.b	#0x0f,r0l
	mov.b	r0l,@0xff27fd:32	; block[1] = selBand (marker)
	;; block[5] = submode (0 edit / 1 SAV / 2 RCL); block[4] = MEM readout value
	mov.b	@0xff9199:32,r1l	; subMode
	mov.b	r1l,@0xff2801:32	; block[5]
	mov.b	r1l,r1l
	bne	.Lmemsub		; in a submode -> show the selected slot
	mov.b	@0xff91b0:32,r0l	; edit mode -> show curMem (slot if curve==memory, else 0xFF='-')
	mov.b	r0l,@0xff2800:32	; block[4]
	bra	.Lmemgo
.Lmemsub:
	mov.b	@0xff919a:32,r0l	; slot 0..9 being selected
	mov.b	r0l,@0xff2800:32	; block[4]
.Lmemgo:
	;; gain source: RCL submode (2) shows the PREVIEW buffer; else CURGAINS
	mov.b	@0xff9199:32,r1l
	cmp.b	#0x02,r1l
	beq	.Lsrcprev
	mov.l	#0xff9100,er1		; src = CURGAINS (edit/SAV: the live/about-to-save curve)
	bra	.Lcopygo
.Lsrcprev:
	mov.l	#0xff91c0,er1		; src = PREVIEW (RCL: the slot being browsed)
.Lcopygo:
	mov.l	#0xff280b,er2		; dst = frame gain slots (panel 0xFF2B9E)
	mov.b	#0x10,r0h
.Lcopy:
	mov.b	@er1,r0l
	mov.b	r0l,@er2
	inc.l	#1,er1
	inc.l	#1,er2
	dec.b	r0h
	bne	.Lcopy
.Lnative:
	mov.w	#0x16f,r1		; displaced instr at 0x223b8
	jmp	@0x223bc:24		; back to tx-ptr setup + send

	;; ---------------------------------------------------------------- chord
	.section .text,"ax"
	.global _eq_ui_keys
_eq_ui_keys:
	mov.w	@0xff919e:32,r2
	cmp.w	#0x4557,r2
	beq	.Linited
	sub.b	r0l,r0l
	mov.b	r0l,@0xff9190:32	; F = 0
	mov.b	r0l,@0xff9191:32	; EQUI_ON = off
	mov.b	r0l,@0xff9192:32	; selBand = 0
	mov.b	r0l,@0xff9193:32	; mulShad = 0
	mov.b	r0l,@0xff9194:32	; potSynced = 0
	mov.b	r0l,@0xff9195:32	; potLast = 0
	mov.b	r0l,@0xff9198:32	; priorMode = 0
	mov.b	r0l,@0xff9199:32	; subMode = edit
	mov.b	r0l,@0xff919a:32	; slot = 0
	mov.b	r0l,@0xff919b:32	; keyPrev = 0
	mov.b	r0l,@0xff919c:32	; weEnteredScp = 0
	mov.b	#0xff,r0l
	mov.b	r0l,@0xff91b0:32	; curMem = none
	mov.b	r0l,@0xff919d:32	; qrSlot = none (quick-recall starts at slot 0)
	mov.w	#0x4557,r2
	mov.w	r2,@0xff919e:32		; magic
.Linited:
	;; HANDLER for the shared key-hook chain (keyhook_chain.s): the chain head has
	;; already run `jsr 0xD014; jsr 0xD0BC`, so we do NOT replay them here.  Default
	;; this handler's suppress flag to 1 (most of our exits own the keypad); the one
	;; pass-through exit (.Lfin) clears it to 0 so stock key processing runs.
	mov.b	#1,r0l
	mov.b	r0l,@0xff8f07:32	; SUP_EQ = 1 (suppress by default)
	mov.b	@0xff2411:32,r0l	; stable key byte1
	mov.b	@0xff9190:32,r1l	; state F
	sub.b	r3l,r3l			; action: 0 none / 1 toggle / 2 fast / 3 quick-recall

	;; Chords fire ONLY on a FRESH press of the 2nd key while FAST is ALREADY HELD
	;; (FAST-first, like the stock FAST+BAND band-change). A lone A/B or V>M press is
	;; left ENTIRELY to stock -> normal A/B swap / V>M store are bit-for-bit unchanged.
	;; F bits: b1 oldFAST, b2 chord-happened-this-FAST-hold (gates lone-FAST replay),
	;;         b3 A/B chord active, b5 V>M chord active, b6 oldAB, b7 oldVM.

	;; --- A/B chord (modifier-first): FAST+A/B = toggle overlay (r3l=1),
	;;     BAND+A/B = quick-recall next preset (r3l=3). BAND = byte1 bit3. ---
	btst	#2,r0l			; A/B button down now?
	beq	.Lab_up
	btst	#6,r1l			; A/B was down last pass? -> not a fresh edge
	bne	.Lab_old
	btst	#4,r0l			; FRESH A/B edge: is FAST already held?
	beq	.Lab_band		;   no FAST -> check BAND
	bset	#2,r1l			;   FAST -> chord
	bset	#3,r1l
	mov.b	#1,r3l			; action = toggle overlay
	bra	.Lab_old
.Lab_band:
	btst	#3,r0l			; BAND held? (BAND+A/B = quick-recall)
	beq	.Lab_old		;   neither -> normal A/B press; leave to stock (swap)
	bset	#3,r1l			; mark chord active so .Lfin suppresses stock A/B
	mov.b	#3,r3l			; action = quick-recall
.Lab_old:
	bset	#6,r1l			; oldAB = down
	bra	.Lab_done
.Lab_up:
	bclr	#6,r1l			; oldAB = up
	bclr	#3,r1l			; A/B released -> end chord-suppress
.Lab_done:
	;; --- order-independence (Stage 3 fix): BAND pressed FRESH while [A/B] is ALREADY
	;;     held also fires the graphic quick-recall, so the chord works in EITHER press
	;;     order, not only [A/B]-fresh-while-BAND-held (debounce often settles the soft
	;;     key first on a "together" press, which used to miss). Fires once per BAND hold;
	;;     F.0 = oldBAND. Reuses the A/B-chord-active bit (F.3) so .Lfin suppresses the
	;;     stray stock A/B action for the rest of the episode. ---
	btst	#3,r0l			; BAND down now?
	beq	.Lbd_up
	btst	#0,r1l			; oldBAND? -> not a fresh BAND edge
	bne	.Lbd_old
	btst	#3,r1l			; A/B chord already active this episode?
	bne	.Lbd_old
	btst	#2,r0l			; [A/B] currently held?
	beq	.Lbd_old
	btst	#4,r0l			; FAST also held? -> band-DOWN chord, not a recall
	bne	.Lbd_old
	bset	#3,r1l			; mark chord active (suppress stock A/B in .Lfin)
	mov.b	#3,r3l			; action = graphic quick-recall
.Lbd_old:
	bset	#0,r1l			; oldBAND = down
	bra	.Lbd_done
.Lbd_up:
	bclr	#0,r1l			; oldBAND = up
.Lbd_done:
	;; --- FAST + V>M : owned by the PARAMETRIC cave (overlay toggle). We only track the
	;;     chord bits here so the stock V>M (store-to-memory) is suppressed this episode;
	;;     the graphic quick-recall action now lives on BAND+A/B (Stage 3, -> .LquickRcl). ---
	btst	#0,r0l			; V>M down now?
	beq	.Lvm_up
	btst	#7,r1l			; V>M down last pass? -> not fresh
	bne	.Lvm_old
	btst	#4,r0l			; FRESH V>M edge: FAST already held?
	beq	.Lvm_old		;   no -> normal V>M (store); leave to stock
	bset	#2,r1l			;   yes -> chord
	bset	#5,r1l			; (r3l left unset -> no action; chord bits suppress stock)
.Lvm_old:
	bset	#7,r1l			; oldVM = down
	bra	.Lvm_done
.Lvm_up:
	bclr	#7,r1l			; oldVM = up
	bclr	#5,r1l
.Lvm_done:
	;; lone FAST tapped+released -> replay stock FAST, unless a chord used this FAST hold
	btst	#1,r1l			; oldFAST?
	beq	.Lfdone
	btst	#4,r0l			; FAST still down?
	bne	.Lfdone
	btst	#2,r1l			; a chord happened this FAST hold?
	bne	.Lfdone
	;; If bandupdown is chained in (slot-0 handler registered @0x2F7F0) it OWNS the
	;; lone-FAST fast-step toggle; replaying 0x7004 here too would double-toggle and
	;; cancel out. Only replay when slot 0 is empty (EQ running without bandupdown).
	mov.l	@0x2f7f0:32,er2
	cmp.l	#0xffffffff,er2
	bne	.Lfdone			; slot 0 occupied -> let bandupdown toggle FAST
	mov.b	#2,r3l
.Lfdone:
	;; update oldFAST; when FAST is released clear the chord-happened latch
	btst	#4,r0l
	bne	.Lfdown
	bclr	#1,r1l			; oldFAST = up
	bclr	#2,r1l			; FAST released -> arm next FAST hold
	bra	.Lfsave
.Lfdown:
	bset	#1,r1l			; oldFAST = down
.Lfsave:
	mov.b	r1l,@0xff9190:32
	;; --- byte0 soft-key edge shadow (every pass): r4l = pressed edges, r5l = cur ---
	mov.b	@0xff2410:32,r5l	; cur stable key byte0
	mov.b	@0xff919b:32,r4l	; keyPrev
	mov.b	r5l,@0xff919b:32	; keyPrev = cur
	xor.b	#0xff,r4l		; ~prev
	and.b	r5l,r4l			; r4l = cur & ~prev = fresh presses

	;; --- dispatch. ⚠ GNU as h8300 does NOT promote Bcc/bra to the 16-bit form:
	;; an out-of-range beq/bne/bra silently WRAPS (truncates disp to 8 bits) -> a
	;; mis-targeted branch. So EVERY transfer that could be >~120 B away uses an
	;; absolute `jmp @label:24` (full address, cannot wrap); conditional branches are
	;; only ever a 2-byte skip over one such jmp. (v1 bricked the radio: the EQUI-off
	;; gate `bne .Lfin` and `beq .Lfastrep` had wrapped.)
	cmp.b	#1,r3l			; chord toggle?
	bne	.Lnt
	jmp	@.Ltoggle:24
.Lnt:
	cmp.b	#2,r3l			; chord fast-repeat?
	bne	.Lnf
	jmp	@.Lfastrep:24
.Lnf:
	cmp.b	#3,r3l			; FAST+V>M quick-recall?
	bne	.Lnq
	jmp	@.LquickRcl:24
.Lnq:
	mov.b	@0xff9191:32,r0l	; EQUI_ON?
	cmp.b	#0x5a,r0l
	beq	.Lson
	jmp	@.Lfin:24		; overlay off -> stock key path (unchanged)
.Lson:
	btst	#0,r4l			; MULTI press edge (byte0.0)
	beq	.Lsk1
	jmp	@.LkMulti:24
.Lsk1:
	btst	#2,r4l			; [A] edge (byte0.2)
	beq	.Lsk2
	jmp	@.LkA:24
.Lsk2:
	btst	#3,r4l			; [B] edge (byte0.3)
	beq	.Lsk3
	jmp	@.LkB:24
.Lsk3:
	btst	#5,r4l			; [C] edge (byte0.5)
	beq	.Lsk4
	jmp	@.LkC:24
.Lsk4:
	mov.b	r5l,r0l			; no edge: swallow if any soft key held
	and.b	#0x2d,r0l		; bits 0,2,3,5 = MULTI/A/B/C
	beq	.Lsk5
	jmp	@.Lsup:24
.Lsk5:
	jmp	@.Lfin:24
.Ltoggle:
	mov.b	#0x10,r2l		; bandupdown PHASE = "spent FAST": this FAST hold was
	mov.b	r2l,@0xff8f02:32	;   consumed by a chord, so it must NOT toggle fast-step
	mov.b	@0xff9191:32,r0l
	cmp.b	#0x5a,r0l
	beq	.Loff
	mov.b	#0x5a,r0l		; -> ON
	mov.b	r0l,@0xff9191:32
	mov.b	@0xff2422:32,r0l	; sync MULTI shadow on entry (no spurious step)
	mov.b	r0l,@0xff9193:32
	mov.b	@0xff9126:32,r1l	; priorMode = current DSP mode shadow
	mov.b	r1l,@0xff9198:32
	mov.b	#0x01,r1l		; force graphic EQ so the fader is audible
	jsr	@_eq_setmode:24
	jsr	@_eq_arm:24		; arm pickup for the current band
	jsr	@_eq_enterscp:24	; switch panel into SCP display so the overlay shows
	bset	#1,@0xff2030:32
	bra	.Lfin
.Loff:
	sub.b	r0l,r0l
	mov.b	r0l,@0xff9191:32
	mov.b	@0xff9198:32,r1l	; priorMode
	cmp.b	#0x02,r1l		; was parametric?
	beq	.Loffmode		;   yes -> restore parametric (r1l already 2)
	mov.b	#0x01,r1l		;   no  -> stay in graphic (keep the edited curve live)
.Loffmode:
	jsr	@_eq_setmode:24
	jsr	@_eq_leavescp:24	; restore normal display if we auto-entered SCP
	bset	#1,@0xff2030:32
	bra	.Lfin
.Lfastrep:
	jsr	@0x7004:24
.Lfin:
	mov.b	@0xff2411:32,r0l
	btst	#4,r0l
	bne	.Lsup			; FAST down -> suppress stock
	mov.b	@0xff9190:32,r1l
	btst	#3,r1l			; A/B chord active -> suppress rest of episode
	bne	.Lsup			;   (covers FAST released before A/B)
	btst	#5,r1l			; V>M chord active -> suppress
	bne	.Lsup
	sub.b	r0l,r0l
	mov.b	r0l,@0xff8f07:32	; PASS: SUP_EQ = 0 -> let stock key processing run
	rts
.Lsup:
	rts

	;; --------------------------------------- BAND+A/B quick-recall dispatch (Stage 3)
	;; Recall the next saved GRAPHIC preset directly (no overlay needed). The slot-0
	;; _band_guard reserves the BAND hold so the stock band up/down does not also fire;
	;; the A/B chord bit (F.3) makes .Lfin suppress the stock A/B (VFO swap) action.
.LquickRcl:
	jsr	@_eq_quickrcl:24
	jmp	@.Lfin:24

	;; --------------------------------------- in-overlay soft keys (SAV/RCL presets)
	;; All reached only with EQUI_ON set; each consumes the key and suppresses stock.
	;; (each handler suppresses stock by returning -- .Lsup is itself just `rts`)
.LkA:
	mov.b	#0x01,r0l		; -> SAV submode
	mov.b	r0l,@0xff9199:32
	bset	#1,@0xff2030:32		; refresh (MEM digit + box highlight)
	rts
.LkB:
	mov.b	#0x02,r0l		; -> RCL submode
	mov.b	r0l,@0xff9199:32
	jsr	@_eq_loadprev:24	; load current slot into PREVIEW for the bars
	bset	#1,@0xff2030:32
	rts
.LkC:
	mov.b	@0xff9199:32,r0l	; subMode
	beq	.LkCexit		; edit -> exit overlay
	sub.b	r0l,r0l			; submode -> cancel back to edit
	mov.b	r0l,@0xff9199:32
	bset	#1,@0xff2030:32
	rts
.LkCexit:
	sub.b	r0l,r0l
	mov.b	r0l,@0xff9191:32	; EQUI_ON = off
	mov.b	@0xff9198:32,r1l	; priorMode
	cmp.b	#0x02,r1l		; parametric? restore it, else stay graphic
	beq	.LkCe2
	mov.b	#0x01,r1l
.LkCe2:
	jsr	@_eq_setmode:24
	jsr	@_eq_leavescp:24	; restore normal display if we auto-entered SCP
	bset	#1,@0xff2030:32
	rts
.LkMulti:
	mov.b	@0xff9199:32,r0l	; subMode
	bne	.LkMcommit		; submode -> commit
	rts				; edit -> swallow MULTI press (no quick-dial)
.LkMcommit:
	cmp.b	#0x01,r0l
	beq	.LkSave
	;; subMode == 2 -> recall
	jsr	@0x3005e:24		; ensure FRAM preset header
	jsr	@_eq_slotaddr:24	; r1 = 0x5702 + slot*16
	mov.w	#0x10,r2		; count = 16
	mov.l	#0xff9100,er3		; buf = CURGAINS
	jsr	@0x379c:24		; readN  (FRAM -> CURGAINS)
	mov.l	#0x1183e140,er2		; GAINI8 (DSP)
	mov.b	#0x10,r3l
	jsr	@_eqpoke_hdr:24		; write-cmd header
	mov.l	#0xff9100,er5
	mov.b	#0x10,r4l
.LkRpush:
	mov.b	@er5+,r0l
	jsr	@_eqpoke_byte:24		; stream one gain byte
	dec.b	r4l
	bne	.LkRpush
	jsr	@_eq_arm:24		; gains changed -> re-arm fader pickup
	mov.b	@0xff919a:32,r0l	; curMem = this slot (live curve now == memory)
	mov.b	r0l,@0xff91b0:32
	sub.b	r0l,r0l
	mov.b	r0l,@0xff9199:32	; back to edit
	bset	#1,@0xff2030:32
	rts
.LkSave:
	jsr	@0x3005e:24		; ensure FRAM preset header
	jsr	@_eq_slotaddr:24	; r1 = 0x5702 + slot*16
	mov.w	#0x10,r2		; count = 16
	mov.l	#0xff9100,er3		; buf = CURGAINS
	jsr	@0x387c:24		; writeN (CURGAINS -> FRAM)
	mov.b	@0xff919a:32,r0l	; curMem = this slot (live curve now == saved memory)
	mov.b	r0l,@0xff91b0:32
	sub.b	r0l,r0l
	mov.b	r0l,@0xff9199:32	; back to edit
	bset	#1,@0xff2030:32
	rts

	;; --------------------------------------- FRAM slot address (subroutine)
	;; returns r1 = 0x5702 + slot*16 (slot @0xFF919A, 0..9). Clobbers r0.
	.global _eq_slotaddr
_eq_slotaddr:
	mov.b	@0xff919a:32,r0l	; slot
	extu.w	r0
	sub.l	er1,er1
	mov.w	r0,r1
	shll.w	#2,r1
	shll.w	#2,r1			; r1 = slot*16
	add.w	#0x5702,r1		; r1 = FRAM addr
	rts

	;; --------------------------------------- load slot -> PREVIEW (subroutine)
	;; reads the selected slot's 16 bytes from FRAM into PREVIEW @0xFF91C0 for the
	;; RCL-mode bar display. Ensures the FRAM header first (seeds flat if uninit, so a
	;; never-saved slot previews as flat, not garbage). Clobbers r0-r3, er1, er3.
	.global _eq_loadprev
_eq_loadprev:
	jsr	@0x3005e:24		; ensure FRAM preset header
	jsr	@_eq_slotaddr:24	; r1 = 0x5702 + slot*16
	mov.w	#0x10,r2		; count = 16
	mov.l	#0xff91c0,er3		; buf = PREVIEW
	jsr	@0x379c:24		; readN (FRAM -> PREVIEW)
	rts

	;; --------------------------------------- quick-recall next saved preset (subroutine)
	;; Steps from qrSlot (0xFF919D, last quick-recalled, 0xFF=none) to the NEXT non-empty
	;; (not all-flat) slot, wrapping 0..9, and recalls it: FRAM->CURGAINS, MODE=graphic,
	;; push to DSP. Sets qrSlot + curMem. If all 10 slots are empty, no-op. Uses RAM
	;; temps qrCand 0xFF91B1 / qrCount 0xFF91B2 (survive the FRAM jsr). PREVIEW is reused
	;; as the read scratch. Works with or without the overlay up.
	.global _eq_quickrcl
_eq_quickrcl:
	jsr	@0x3005e:24		; ensure FRAM header (seeds flat if uninit)
	mov.b	@0xff919d:32,r0l	; qrSlot (0..9 or 0xFF)
	inc.b	r0l			; candidate = qrSlot+1 (0xFF -> 0)
	cmp.b	#10,r0l
	blo	.Lqrw0
	add.b	#0xf6,r0l	; -10 (H8 has no sub.b imm)
.Lqrw0:
	mov.b	r0l,@0xff91b1:32	; qrCand
	mov.b	#10,r0l
	mov.b	r0l,@0xff91b2:32	; qrCount = 10 tries
.Lqrloop:
	;; read slot qrCand -> PREVIEW scratch
	mov.b	@0xff91b1:32,r0l
	extu.w	r0
	sub.l	er1,er1
	mov.w	r0,r1
	shll.w	#2,r1
	shll.w	#2,r1			; r1 = cand*16
	add.w	#0x5702,r1		; FRAM addr
	mov.w	#0x10,r2
	mov.l	#0xff91c0,er3		; PREVIEW
	jsr	@0x379c:24		; readN
	;; all-zero (flat/empty) ?
	mov.l	#0xff91c0,er5
	mov.b	#0x10,r4l
	sub.b	r2l,r2l			; acc = 0
.Lqrchk:
	mov.b	@er5+,r0l
	or.b	r0l,r2l
	dec.b	r4l
	bne	.Lqrchk
	mov.b	r2l,r2l
	bne	.Lqrfound		; non-empty -> this one
	;; empty -> advance candidate, decrement count
	mov.b	@0xff91b1:32,r0l
	inc.b	r0l
	cmp.b	#10,r0l
	blo	.Lqrw1
	add.b	#0xf6,r0l	; -10 (H8 has no sub.b imm)
.Lqrw1:
	mov.b	r0l,@0xff91b1:32
	mov.b	@0xff91b2:32,r0l
	dec.b	r0l
	mov.b	r0l,@0xff91b2:32
	bne	.Lqrloop
	rts				; no saved preset found -> no-op
.Lqrfound:
	mov.b	@0xff91b1:32,r0l	; candidate slot
	mov.b	r0l,@0xff919d:32	; qrSlot = candidate
	mov.b	r0l,@0xff91b0:32	; curMem = candidate (live curve == memory)
	;; PREVIEW already holds the slot -> copy to CURGAINS
	mov.l	#0xff91c0,er1
	mov.l	#0xff9100,er2
	mov.b	#0x10,r0h
.Lqrcp:
	mov.b	@er1,r0l
	mov.b	r0l,@er2
	inc.l	#1,er1
	inc.l	#1,er2
	dec.b	r0h
	bne	.Lqrcp
	mov.b	#0x01,r1l		; force MODE = graphic (so the recalled curve is audible)
	jsr	@_eq_setmode:24
	mov.l	#0x1183e140,er2		; push CURGAINS -> DSP GAINI8
	mov.b	#0x10,r3l
	jsr	@_eqpoke_hdr:24
	mov.l	#0xff9100,er5
	mov.b	#0x10,r4l
.Lqrpush:
	mov.b	@er5+,r0l
	jsr	@_eqpoke_byte:24
	dec.b	r4l
	bne	.Lqrpush
	bset	#1,@0xff2030:32		; refresh bars (if overlay up)
	mov.b	@0xff9191:32,r0l	; overlay up? -> re-arm fader pickup (gains changed)
	cmp.b	#0x5a,r0l
	bne	.Lqrdone
	jsr	@_eq_arm:24
.Lqrdone:
	rts

	;; --------------------------------------- MULTI band-select (decoder 0x26284 store)
	;; Hooked at 0x26294, replacing `mov.b r0l,@0xff2422:32` (r0l = fresh MULTI count).
	.global _eq_dec
_eq_dec:
	mov.b	r0l,@0xff2422:32	; replay displaced store
	mov.b	@0xff91d0:32,r1l	; PEQ_ON? (parametric overlay)
	cmp.b	#0xa5,r1l
	bne	.Lnotpeqm
	jmp	@_peq_mul:24		; parametric: MULTI rotate -> Q
.Lnotpeqm:
	mov.b	@0xff9191:32,r1l	; EQUI_ON
	cmp.b	#0x5a,r1l
	beq	.Lm2on			; overlay on -> band/slot select
	jmp	@.Lm2off:24		; overlay off (far: absolute jmp, cannot wrap)
.Lm2on:
	mov.b	@0xff9193:32,r1l	; prev (mulShad)
	mov.b	r0l,@0xff9193:32	; shadow = cur (consume)
	mov.b	r0l,@0xff2421:32	; suppress stock MULTI (prev=cur -> delta 0)
	cmp.b	r1l,r0l
	beq	.Lm2ret			; no change
	sub.b	r1l,r0l			; r0l = delta (cur - prev), signed
	mov.b	@0xff9199:32,r1l	; subMode
	bne	.LmSlot			; SAV/RCL submode -> MULTI picks the slot
	mov.b	@0xff9192:32,r1l	; selBand
	btst	#7,r0l			; delta sign: set=CCW -> band up, clear=CW -> band down
	beq	.Lm2dn
	cmp.b	#0x0f,r1l		; CCW -> band up (clamp 15)
	beq	.Lm2sv
	inc	r1l
	bra	.Lm2sv
.Lm2dn:
	mov.b	r1l,r1l			; CW -> band down (clamp 0)
	beq	.Lm2sv
	dec.b	r1l
.Lm2sv:
	mov.b	r1l,@0xff9192:32	; selBand
	jsr	@_eq_arm:24		; new band -> re-arm pickup (no jump)
	bset	#1,@0xff2030:32		; force a scope frame (move marker live)
.Lm2ret:
	rts
.LmSlot:
	mov.b	@0xff919a:32,r1l	; slot 0..9
	btst	#7,r0l			; CCW -> slot up, CW -> slot down (match band dir)
	beq	.LmSlotDn
	cmp.b	#0x09,r1l		; clamp 9
	beq	.LmSlotSv
	inc	r1l
	bra	.LmSlotSv
.LmSlotDn:
	mov.b	r1l,r1l			; clamp 0
	beq	.LmSlotSv
	dec.b	r1l
.LmSlotSv:
	mov.b	r1l,@0xff919a:32	; slot
	mov.b	@0xff9199:32,r1l	; subMode
	cmp.b	#0x02,r1l		; RCL? -> refresh the PREVIEW bars for the new slot
	bne	.LmSlotrf
	jsr	@_eq_loadprev:24
.LmSlotrf:
	bset	#1,@0xff2030:32		; refresh (MEM digit + preview bars)
	rts
.Lm2off:
	mov.b	r0l,@0xff9193:32	; keep shadow synced while not editing
	rts

	;; --------------------------------------- VOLUME-pot fader (hook 0x2C560)
	;; Replaces the first 4 bytes of `mov.b @0xff2474,r0l` (6a 28 00 ff) with
	;; jmp _eq_fader; the trailing 24 74 is left dead. Runs EVERY main-loop pass.
	.global _eq_fader
_eq_fader:
	mov.b	@0xff91d0:32,r1l	; PEQ_ON? (parametric overlay)
	cmp.b	#0xa5,r1l
	bne	.Lnotpeqf
	jmp	@_peq_fader:24		; parametric: VOLUME pot -> gain
.Lnotpeqf:
	mov.b	@0xff9191:32,r1l	; EQUI_ON?
	cmp.b	#0x5a,r1l
	beq	.Lfeq
	;; --- stock path: replay displaced load, rejoin AF handler at 0x2c566 ---
	mov.b	@0xff2474:32,r0l
	jmp	@0x2c566:24
.Lfeq:
	mov.b	@0xff2474:32,r0l	; pot 0-255
	add.b	#0x80,r0l		; m = pot-128 (signed gain code), mod 256
	cmp.b	#0x80,r0l		; == -128 ?
	bne	.Lfnc
	mov.b	#0x81,r0l		; clamp -128 -> -127
.Lfnc:
	;; r0l = m. prev potLast -> r2l, then store potLast = m.
	mov.b	@0xff9195:32,r2l	; r2l = prev mapped value
	mov.b	r0l,@0xff9195:32	; potLast = m
	;; g = CURGAINS[selBand]
	mov.l	#0xff9100,er1
	mov.b	@0xff9192:32,r3l	; selBand
	add.b	r3l,r1l			; er1 = &CURGAINS[selBand]
	mov.b	@er1,r3l		; r3l = g (signed)
	mov.b	@0xff9194:32,r4l	; potSynced
	bne	.Lfapply		; already engaged
	;; --- armed: catch if g lies within [prev, m] inclusive (signed) ---
	mov.b	r2l,r6l			; hi = prev
	mov.b	r0l,r5l			; lo = m
	cmp.b	r5l,r6l			; prev - m
	bge	.Lford			; prev >= m -> order ok
	mov.b	r0l,r6l			; else swap: hi = m
	mov.b	r2l,r5l			;            lo = prev
.Lford:
	cmp.b	r5l,r3l			; g - lo
	blt	.Lfarm			; g < lo -> not caught yet
	cmp.b	r6l,r3l			; g - hi
	bgt	.Lfarm			; g > hi -> not caught yet
	mov.b	#1,r4l
	mov.b	r4l,@0xff9194:32	; caught -> potSynced = 1
.Lfapply:
	cmp.b	r0l,r3l			; g - m
	beq	.Lfarm			; no change -> skip push
	mov.b	r0l,@er1		; CURGAINS[selBand] = m
	mov.b	#0xff,r0l
	mov.b	r0l,@0xff91b0:32	; curMem = none (live curve edited, no longer a memory)
	mov.l	#0x1183e140,er2		; GAINI8 (DSP)
	mov.b	#0x10,r3l		; count = 16
	jsr	@_eqpoke_hdr:24		; write-cmd header
	mov.l	#0xff9100,er5		; CURGAINS
	mov.b	#0x10,r4l
.Lfpush:
	mov.b	@er5+,r0l
	jsr	@_eqpoke_byte:24		; send one byte
	dec.b	r4l
	bne	.Lfpush
	bset	#1,@0xff2030:32		; refresh bars
.Lfarm:
	jmp	@0x2c58a:24		; continue AF handler (skip volume apply only)

	;; --------------------------------------- arm pickup (subroutine)
	.global _eq_arm
_eq_arm:
	sub.b	r0l,r0l
	mov.b	r0l,@0xff9194:32	; potSynced = 0 (armed)
	mov.b	@0xff2474:32,r0l	; pot
	add.b	#0x80,r0l		; map(pot)
	cmp.b	#0x80,r0l
	bne	.Larm1
	mov.b	#0x81,r0l
.Larm1:
	mov.b	r0l,@0xff9195:32	; potLast = map(pot)
	rts

	;; --------------------------------------- set DSP MODE (mirrors stock ZE0 push)
	;; r1l = mode (0 bypass / 1 graphic / 2 parametric). Updates MAIN shadow
	;; 0xFF9126 and pushes one byte to DSP MODE 0x1183E700.
	.global _eq_setmode
_eq_setmode:
	mov.b	r1l,@0xff9126:32	; MAIN mode shadow
	mov.l	#0x1183e700,er2
	mov.b	#0x01,r3l		; count = 1
	jsr	@_eqpoke_hdr:24		; write-cmd header (r1l preserved)
	mov.b	r1l,r0l
	jsr	@_eqpoke_byte:24		; send the mode byte
	rts

	;; --------------------------------------- SCP display enter/leave (direct overlay entry)
	;; Lets FAST+A/B open the EQ overlay from any screen instead of requiring the user to
	;; first navigate to [SCP]. The bars render only while the panel is in SCP display
	;; (scope-active bit 0xFF202B.1, the gate at 0x2A33E). We drive that with the stock
	;; [SCP] routines so the panel screen-switch + redraw happen exactly as normal:
	;;   0x98C0 = stock [SCP]-ON (validates busy/TX/menu, toggles 0xFF202B.1, display setup);
	;;            it ALWAYS runs the enter path, so only call it when the bit is CLEAR.
	;;   0x99A4 = stock SCP leave-teardown (bclr 0xFF202B.1 + redraw -> normal display), rts.
	;; weEnteredScp (0xFF919C) latches that WE turned SCP on, so we only turn it back off if
	;; the user didn't already leave manually (and we never toggle a scope the user opened).
	.global _eq_enterscp
_eq_enterscp:
	sub.b	r0l,r0l
	mov.b	r0l,@0xff919c:32	; weEnteredScp = 0
	btst	#1,@0xff202b:32
	bne	.Les_done		; already in SCP -> leave it to the user, latch stays 0
	jsr	@0x98c0:24		; stock [SCP] ON (sets 0xFF202B.1 + panel display setup)
	btst	#1,@0xff202b:32		; did it take? (0x98C0 aborts during TX/menu/busy)
	beq	.Les_done		;   no -> latch 0; overlay just won't show, user retries
	mov.b	#1,r0l
	mov.b	r0l,@0xff919c:32	; weEnteredScp = 1
.Les_done:
	rts

	.global _eq_leavescp
_eq_leavescp:
	mov.b	@0xff919c:32,r0l
	beq	.Lls_done		; we didn't auto-enter -> don't touch the display
	btst	#1,@0xff202b:32
	beq	.Lls_clr		; user already left SCP -> just clear the latch
	jsr	@0x99a4:24		; stock SCP leave-teardown -> restores the normal screen
.Lls_clr:
	sub.b	r0l,r0l
	mov.b	r0l,@0xff919c:32	; clear latch
.Lls_done:
	rts
