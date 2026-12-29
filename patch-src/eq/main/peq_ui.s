	;; peq_ui.s — STAGE-1 MAIN cave for the on-radio 3-band PARAMETRIC-EQ UI (DSP MODE=2).
	;; Sibling to the graphic cave eq_ui_mem.s; LINKED TOGETHER with it (so it can reuse
	;; _eq_setmode / _eq_enterscp / _eq_leavescp) but placed in its OWN cave region @0x30B00.
	;;
	;; A SEPARATE keyhook-chain slot (slot 2, SUP_PEQ=0xFF8F05) owns the parametric key logic;
	;; the physical MULTI / VOLUME / scope-inject hooks are single-occupancy and already owned
	;; by the graphic cave, so eq_ui_mem.s delegates to _peq_mul / _peq_fader / _peq_inject when
	;; the parametric overlay is up (PEQ_ON). The main-DIAL hook (0x2628c) is NEW and ours alone.
	;;
	;; CONTROLS (overlay up): DIAL -> f0 (continuous log, ~2.93%/detent, clamp 100..3600 Hz);
	;;   MULTI rotate -> Q index (0..6); MULTI press -> next band (wrap 2->0); VOLUME pot -> gain
	;;   step gi (0..80 = -20..+20 dB @0.5, abs + pickup); [A] -> SAV, [B] -> RCL, [C] -> cancel
	;;   submode / exit; MULTI press -> next band (edit) or commit (SAV/RCL); MULTI rotate ->
	;;   Q (edit) or slot select (SAV/RCL). FRAM presets: 10 slots @0x5F00 magic 'Q' (Stage 2).
	;; Each knob change designs COEF[band] on the DSP via the mailbox @0x1183EF00 (data bytes then
	;; flag, using the same 0x30008/0x3003a poke path the graphic GAINI8 push uses).
	;;
	;; ENTRY/EXIT: FAST+V/M toggles the overlay. Entry: snapshot prior DSP MODE, force MODE=2, arm
	;; VOLUME pickup, sync dial shadow, push all 3 bands, enter SCP display. Exit: STAY MODE=2 (keep
	;; the filter live) unless prior mode was graphic (1), restore display, leave VFO freq untouched.
	;;
	;; PARAMETRIC-UI RAM (0xFF91D0.., clear of graphic 0xFF9190..CF; EQ page is scope-exclusive):
	;;   0xFF91D0 PEQ_ON   0xA5 = overlay ON
	;;   0xFF91D1 selBand  0..2
	;;   0xFF91D2 subMode  0 edit / 1 SAV / 2 RCL
	;;   0xFF91D3 slot     0..9
	;;   0xFF91D4 dialShad raw 0xFF241F shadow for f0 detents
	;;   0xFF91D5 potSyncd 0 armed / 1 engaged (VOLUME pickup)
	;;   0xFF91D6 potLast  last mapped pot gi
	;;   0xFF91D7 priorMode DSP mode before entry
	;;   0xFF91D8 keyPrev  prev byte0 key state (soft-key edges)
	;;   0xFF91D9 curMem   slot 0..9 if live state == that saved preset, else 0xFF ('-')
	;;   0xFF91DA chordF   b0 oldVM, b1 oldFAST, b2 chord-happened-this-FAST-hold,
	;;                     b3 oldBAND, b4 quick-recall-active-this-episode (Stage 3 fix)
	;;   0xFF91DB mulShad  parametric MULTI shadow
	;;   0xFF91DC..DF band0 {f0(u16 BE), qi, gi}
	;;   0xFF91E0..E3 band1
	;;   0xFF91E4..E7 band2
	;;   0xFF91E8 magic word 0x5107 ('Q'..) once initialised
	;;   0xFF91EA..F5 PREVIEW 12-byte RCL slot buffer (= one FRAM slot; also the FRAM
	;;                1-byte magic-read scratch). Clear of PMAGIC (E8..E9) + graphic RAM.
	;;   0xFF91F6 qrSlot   STAGE 3 BAND+V/M quick-recall: last slot recalled (0xFF=none)
	;;   0xFF91F7 bandRsv  STAGE 3 band-reserve latch for _band_guard (slot-0 guard): 1 =
	;;                this BAND hold is consumed by a BAND+A/B or BAND+V/M overlay chord,
	;;                so the stock band up/down must NOT fire. Set when BAND+(A/B|V/M) seen,
	;;                cleared when BAND released. Self-initialising (cleared every BAND-up pass).
	;; f0 is stored big-endian (H8 mov.w): byte0=hi, byte1=lo; mailbox/frame want lo,hi.
	;;
	;; STAGE 2 FRAM PRESETS: magic 'Q'(0x51) @0x5F00; 10 slots of 12 B @0x5F02+slot*12
	;;   (each slot = BANDST layout: 3 x {f0hi,f0lo,qi,gi}). readN@0x379c / writeN@0x387c
	;;   (r1=FRAM addr, r2=count, er3=buf). [A]=SAV submode, [B]=RCL submode (loads slot
	;;   into PREVIEW, shown in the 3 lines non-destructively), MULTI rotate picks slot,
	;;   MULTI press commits, [C] cancels submode (or exits overlay in edit). Clear of the
	;;   graphic preset region 0x5700..0x57A1 and per-mode-softkeys 0x5602; persists off.
	.h8300sx

	.equ	PEQ_ON,   0xff91d0
	.equ	SELBAND,  0xff91d1
	.equ	SUBMODE,  0xff91d2
	.equ	SLOT,     0xff91d3
	.equ	DIALSHAD, 0xff91d4
	.equ	POTSYNCD, 0xff91d5
	.equ	POTLAST,  0xff91d6
	.equ	PRIORMD,  0xff91d7
	.equ	KEYPREV,  0xff91d8
	.equ	CURMEM,   0xff91d9
	.equ	CHORDF,   0xff91da
	.equ	MULSHAD,  0xff91db
	.equ	BANDST,   0xff91dc
	.equ	PMAGIC,   0xff91e8
	.equ	PREVIEW,  0xff91ea
	.equ	QRSLOT,   0xff91f6
	.equ	BANDRSV,  0xff91f7
	.equ	SUP_PEQ,  0xff8f05
	.equ	SUP_BU,   0xff8f06

	.global	_peq_keys
	.global	_peq_dial
	.global	_peq_mul
	.global	_peq_fader
	.global	_peq_inject
	.global	_peq_quickrcl

	;; shared with cave_ze.s (CAT ZE4/ZE5/ZE6 reuse these; combined cave link)
	.global	_peq_sendband
	.global	_peq_sendall
	.global	_peq_framinit

	;; externs from eq_ui_mem.s (linked together)
	.global	_eq_setmode
	.global	_eq_enterscp
	.global	_eq_leavescp
	;; externs from cave_ze.s: shared DSP byte-poke transport (_eqpoke_hdr/_eqpoke_byte)

	.section .text.peq,"ax"

	;; ============================================================ chain slot-2 KEY handler
	;; Registered at keyhook-chain TABLE+8 (0x2F7F8). Head pre-clears SUP_PEQ=0 (PASS); we set
	;; it to 1 only on scans we own (FAST+V/M chord window, or an in-overlay soft key held).
_peq_keys:
	;; init RAM once
	mov.w	@PMAGIC:32,r2
	cmp.w	#0x5107,r2
	beq	.Lkinit_done
	sub.b	r0l,r0l
	mov.b	r0l,@PEQ_ON:32
	mov.b	r0l,@SELBAND:32
	mov.b	r0l,@SUBMODE:32
	mov.b	r0l,@SLOT:32
	mov.b	r0l,@DIALSHAD:32
	mov.b	r0l,@POTSYNCD:32
	mov.b	r0l,@POTLAST:32
	mov.b	r0l,@PRIORMD:32
	mov.b	r0l,@KEYPREV:32
	mov.b	r0l,@CHORDF:32
	mov.b	r0l,@MULSHAD:32
	mov.b	#0xff,r0l
	mov.b	r0l,@CURMEM:32		; curMem = none ('-')
	mov.b	r0l,@QRSLOT:32		; quick-recall starts at slot 0 (0xFF -> +1 = 0)
	jsr	@_peq_initbands:24
	mov.w	#0x5107,r2
	mov.w	r2,@PMAGIC:32
.Lkinit_done:
	;; --- V/M chord detect (modifier-first): FAST+V/M = toggle overlay (Stage 1),
	;;     BAND+V/M = quick-recall next preset (Stage 3). V/M=.1 A/B=.2 BAND=.3 FAST=.4 ---
	mov.b	@0xff2411:32,r0l	; stable key byte1
	mov.b	@CHORDF:32,r1l
	sub.b	r3l,r3l			; r3l = action (0 none / 1 toggle / 2 quick-recall)
	btst	#1,r0l			; V/M down now? (HW-verified: [V/M]=code09=0xFF2411.1)
	beq	.Lvm_up
	btst	#0,r1l			; V/M down last pass? -> not fresh
	bne	.Lvm_old
	btst	#4,r0l			; FRESH V/M edge: FAST already held?
	beq	.Lvm_band		;   no FAST -> check BAND
	bset	#2,r1l			;   FAST -> chord happened
	mov.b	#1,r3l			; action = toggle overlay
	bra	.Lvm_old
.Lvm_band:
	btst	#3,r0l			; BAND held? (BAND+V/M = quick-recall)
	beq	.Lvm_old		;   neither -> lone V/M, leave to stock
	bset	#4,r1l			; mark quick-recall active this episode (CHORDF.4)
	mov.b	#2,r3l			; action = quick-recall
.Lvm_old:
	bset	#0,r1l
	bra	.Lvm_done
.Lvm_up:
	bclr	#0,r1l
	bclr	#4,r1l			; [V/M] released -> re-arm quick-recall for next hold
.Lvm_done:
	;; order-independence (Stage 3 fix): BAND pressed FRESH while [V/M] is ALREADY held
	;; also fires the parametric quick-recall, so the chord works in EITHER press order
	;; (debounce often settles [V/M] first on a "together" press). CHORDF.3 = oldBAND,
	;; CHORDF.4 = quick-recall active this episode (fires once per hold).
	btst	#3,r0l			; BAND down now?
	beq	.Lpbd_up
	btst	#3,r1l			; oldBAND? -> not a fresh BAND edge
	bne	.Lpbd_old
	btst	#4,r1l			; quick-recall already active this episode?
	bne	.Lpbd_old
	btst	#1,r0l			; [V/M] currently held?
	beq	.Lpbd_old
	btst	#4,r0l			; FAST also held? -> not a recall
	bne	.Lpbd_old
	bset	#4,r1l			; mark active
	mov.b	#2,r3l			; action = quick-recall
.Lpbd_old:
	bset	#3,r1l			; oldBAND = down
	bra	.Lpbd_done
.Lpbd_up:
	bclr	#3,r1l			; oldBAND = up
.Lpbd_done:
	;; track oldFAST; clear chord-happened latch on FAST release
	btst	#4,r0l
	bne	.Lfdn
	bclr	#1,r1l
	bclr	#2,r1l
	bra	.Lfsv
.Lfdn:
	bset	#1,r1l
.Lfsv:
	mov.b	r1l,@CHORDF:32
	;; dispatch chord action (jsr so we fall through to force suppression -> stock swallowed)
	mov.b	r3l,r3l
	beq	.Lnotog
	cmp.b	#2,r3l
	beq	.Lqr
	jsr	@_peq_toggle:24
	jmp	@.Lsup:24		; chord consumed -> suppress stock
.Lqr:
	jsr	@_peq_quickrcl:24	; BAND+V/M -> recall next preset (overlay need not be open)
	jmp	@.Lsup:24
.Lnotog:
	;; --- in-overlay soft keys (byte0 edges) only when PEQ_ON ---
	mov.b	@PEQ_ON:32,r0l
	cmp.b	#0xa5,r0l
	beq	.Lon
	jmp	@.Lsupchk:24		; overlay off -> just decide suppression (PASS)
.Lon:
	mov.b	@0xff2410:32,r5l	; cur byte0: MULTI=.0, A=.2, B=.3, C=.5
	mov.b	@KEYPREV:32,r4l
	mov.b	r5l,@KEYPREV:32
	xor.b	#0xff,r4l
	and.b	r5l,r4l			; r4l = fresh presses
	btst	#0,r4l			; MULTI press -> commit (submode) / next band (edit)
	beq	.Lsk_a
	jsr	@_peq_kmulti:24
	jmp	@.Lsup:24
.Lsk_a:
	btst	#2,r4l			; [A] -> SAV submode
	beq	.Lsk_b
	jsr	@_peq_ksav:24
	jmp	@.Lsup:24
.Lsk_b:
	btst	#3,r4l			; [B] -> RCL submode
	beq	.Lsk_c
	jsr	@_peq_krcl:24
	jmp	@.Lsup:24
.Lsk_c:
	btst	#5,r4l			; [C] -> cancel submode / exit overlay
	beq	.Lsupchk
	jsr	@_peq_kc:24
	jmp	@.Lsup:24
.Lsupchk:
	;; suppress stock if (FAST held AND V/M held) OR (PEQ_ON AND a soft key held)
	mov.b	@0xff2411:32,r0l
	mov.b	r0l,r1l
	and.b	#0x12,r1l		; FAST(.4)+V/M(.1)
	cmp.b	#0x12,r1l
	beq	.Lsup
	mov.b	@PEQ_ON:32,r0l
	cmp.b	#0xa5,r0l
	bne	.Lpass
	mov.b	@0xff2410:32,r0l
	and.b	#0x2d,r0l		; MULTI/A/B/C held
	bne	.Lsup
.Lpass:
	rts				; leave SUP_PEQ at 0 (head pre-cleared) -> stock runs
.Lsup:
	mov.b	#1,r0l
	mov.b	r0l,@SUP_PEQ:32
	rts

	;; ============================================================ toggle / enter / exit
_peq_toggle:
	mov.b	#0x10,r2l		; bandupdown PHASE = "spent FAST" (this hold used by a chord)
	mov.b	r2l,@0xff8f02:32
	mov.b	@PEQ_ON:32,r0l
	cmp.b	#0xa5,r0l
	beq	_peq_exit
	;; --- ENTER ---
	mov.b	#0xa5,r0l
	mov.b	r0l,@PEQ_ON:32
	sub.b	r0l,r0l
	mov.b	r0l,@0xff9191:32	; mutual-exclude: force graphic overlay OFF
	mov.b	r0l,@SUBMODE:32		; start in edit
	mov.b	@0xff9126:32,r1l	; priorMode = current DSP mode shadow
	mov.b	r1l,@PRIORMD:32
	mov.b	@0xff241f:32,r0l	; sync dial shadow (no spurious f0 jump)
	mov.b	r0l,@DIALSHAD:32
	mov.b	#0x02,r1l		; force parametric
	jsr	@_eq_setmode:24
	jsr	@_peq_sendall:24	; push all 3 bands to the DSP
	jsr	@_peq_arm:24		; arm VOLUME pickup
	jsr	@_eq_enterscp:24	; SCP display on (reuses graphic latch 0xFF919C)
	bset	#1,@0xff2030:32		; force a frame
	rts
_peq_exit:
	sub.b	r0l,r0l
	mov.b	r0l,@PEQ_ON:32
	mov.b	@PRIORMD:32,r1l
	cmp.b	#0x01,r1l		; was graphic? -> restore graphic
	beq	.Lxm
	mov.b	#0x02,r1l		; else STAY parametric (keep filter live)
.Lxm:
	jsr	@_eq_setmode:24
	jsr	@_eq_leavescp:24
	bset	#1,@0xff2030:32
	rts

	;; ---------------------------------------- MULTI press -> next band (wrap 2->0)
_peq_nextband:
	mov.b	@SELBAND:32,r0l
	inc.b	r0l
	cmp.b	#3,r0l
	blo	.Lnb_sv
	sub.b	r0l,r0l
.Lnb_sv:
	mov.b	r0l,@SELBAND:32
	jsr	@_peq_arm:24		; new band -> re-arm VOLUME pickup (no jump)
	bset	#1,@0xff2030:32
	rts

	;; ============================================================ STAGE 2: FRAM SAV/RCL
	;; [A] -> SAV submode (MULTI picks slot, MULTI press writes live BANDST -> FRAM slot).
_peq_ksav:
	mov.b	#1,r0l
	mov.b	r0l,@SUBMODE:32
	bset	#1,@0xff2030:32		; refresh (status line)
	rts
	;; [B] -> RCL submode: load the current slot into PREVIEW; the 3 lines show it
	;; non-destructively (DSP/BANDST untouched until MULTI-press commits).
_peq_krcl:
	mov.b	#2,r0l
	mov.b	r0l,@SUBMODE:32
	jsr	@_peq_loadprev:24
	bset	#1,@0xff2030:32
	rts
	;; [C] -> cancel a submode back to edit; in edit mode exit the overlay.
_peq_kc:
	mov.b	@SUBMODE:32,r0l
	beq	.Lkc_exit
	sub.b	r0l,r0l
	mov.b	r0l,@SUBMODE:32		; submode -> edit (abandon, BANDST unchanged)
	bset	#1,@0xff2030:32
	rts
.Lkc_exit:
	jmp	@_peq_toggle:24		; edit -> exit overlay (tail)
	;; MULTI press: edit -> next band; SAV -> write slot; RCL -> apply slot.
_peq_kmulti:
	mov.b	@SUBMODE:32,r0l
	bne	.Lkm_sub
	jmp	@_peq_nextband:24	; edit -> next band (tail)
.Lkm_sub:
	cmp.b	#1,r0l
	bne	.Lkm_rcl
	;; --- SAVE: live BANDST (12 B) -> FRAM slot ---
	jsr	@_peq_framinit:24
	jsr	@_peq_slotaddr:24	; r1 = FRAM addr
	mov.w	#12,r2
	mov.l	#BANDST,er3
	jsr	@0x387c:24		; writeN
	bra	.Lkm_back
.Lkm_rcl:
	;; --- RECALL: PREVIEW (already loaded) -> BANDST, push 3 bands, re-arm pickup ---
	mov.l	#PREVIEW,er1
	mov.l	#BANDST,er2
	mov.b	#12,r3l
.Lkm_cp:
	mov.b	@er1,r0l
	mov.b	r0l,@er2
	inc.l	#1,er1
	inc.l	#1,er2
	dec.b	r3l
	bne	.Lkm_cp
	jsr	@_peq_sendall:24	; push all 3 recalled bands to the DSP
	jsr	@_peq_arm:24		; gains changed -> re-arm VOLUME pickup
.Lkm_back:
	mov.b	@SLOT:32,r0l
	mov.b	r0l,@CURMEM:32		; live state now == this saved slot
	sub.b	r0l,r0l
	mov.b	r0l,@SUBMODE:32		; back to edit
	bset	#1,@0xff2030:32
	rts

	;; ---------------------------------------- FRAM slot address: r1 = 0x5F02 + slot*12
_peq_slotaddr:
	mov.b	@SLOT:32,r0l
	mov.b	#12,r1l
	mulxu.b	r1l,r0			; r0 = slot*12 (slot 0..9 -> 0..108)
	sub.l	er1,er1
	mov.w	r0,r1
	add.w	#0x5f02,r1
	rts

	;; ---------------------------------------- load selected slot -> PREVIEW (12 B)
_peq_loadprev:
	jsr	@_peq_framinit:24	; ensure header (seeds defaults if uninit)
	jsr	@_peq_slotaddr:24	; r1 = FRAM addr
	mov.w	#12,r2
	mov.l	#PREVIEW,er3
	jsr	@0x379c:24		; readN (FRAM -> PREVIEW)
	rts

	;; ---------------------------------------- ensure FRAM parametric header (idempotent)
	;; magic 'Q'(0x51) @0x5F00; if absent, seed all 10 slots with the default preset
	;; (so a never-saved slot recalls sanely) then stamp the magic. r6l slot-counter
	;; survives writeN (0x387c preserves r4/r5/r6 -- graphic helper 0x3005e relies on this).
_peq_framinit:
	mov.w	#0x5f00,r1
	mov.w	#1,r2
	mov.l	#PREVIEW,er3		; 1-byte magic scratch
	jsr	@0x379c:24
	mov.b	@PREVIEW:32,r0l
	cmp.b	#0x51,r0l		; 'Q'
	beq	.Lfi_done
	sub.b	r6l,r6l			; slot = 0
.Lfi_seed:
	mov.b	r6l,r0l
	mov.b	#12,r1l
	mulxu.b	r1l,r0			; r0 = slot*12
	sub.l	er1,er1
	mov.w	r0,r1
	add.w	#0x5f02,r1		; FRAM addr
	mov.w	#12,r2
	mov.l	#_peq_defslot,er3	; ROM default slot
	jsr	@0x387c:24		; writeN (r6l preserved)
	inc.b	r6l
	cmp.b	#10,r6l
	bne	.Lfi_seed
	mov.b	#0x51,r0l		; stamp magic 'Q'
	mov.b	r0l,@PREVIEW:32
	mov.w	#0x5f00,r1
	mov.w	#1,r2
	mov.l	#PREVIEW,er3
	jsr	@0x387c:24
.Lfi_done:
	rts

	;; ============================================================ STAGE 3: quick-recall
	;; BAND+V/M: advance to the NEXT slot (wrap 0..9), load it straight into BANDST, push all
	;; 3 bands to the DSP, re-arm the VOLUME pickup, and mark it the current MEM. Works with
	;; the overlay open OR closed (silent recall when closed). qrSlot persists across presses.
_peq_quickrcl:
	jsr	@_peq_framinit:24	; ensure slots are seeded
	mov.b	@QRSLOT:32,r0l		; last recalled (0..9 or 0xFF)
	inc.b	r0l			; candidate = +1 (0xFF -> 0)
	cmp.b	#10,r0l
	blo	.Lpqr_sv
	sub.b	r0l,r0l			; wrap to 0
.Lpqr_sv:
	mov.b	r0l,@QRSLOT:32
	mov.b	r0l,@SLOT:32		; _peq_slotaddr reads SLOT
	jsr	@_peq_slotaddr:24	; r1 = FRAM addr of the slot
	mov.w	#12,r2
	mov.l	#BANDST,er3		; load straight into the live band state
	jsr	@0x379c:24		; readN (FRAM -> BANDST)
	mov.b	#0x02,r1l		; force MODE = parametric so the recalled filter is AUDIBLE
	jsr	@_eq_setmode:24		; (mirrors graphic BAND+A/B which forces MODE=1)
	jsr	@_peq_sendall:24	; push all 3 bands to the DSP
	jsr	@_peq_arm:24		; gains changed -> re-arm VOLUME pickup
	mov.b	@QRSLOT:32,r0l
	mov.b	r0l,@CURMEM:32		; live state now == this saved slot
	bset	#1,@0xff2030:32		; refresh panel (if the overlay is up)
	rts

	;; ============================================================ (slot-0 BAND machine moved out)
	;; The release-triggered silent-band machine that used to live here is now the standalone
	;; Band Up/Down v3.0 patch (cave silent_band.s, chain slot 0). The EQ no longer owns the band
	;; gesture; it only sets the SPENT handshake 0xFF8F02 bit4 (=0x10) on a FAST+softkey overlay
	;; toggle so bandupdown skips the lone-FAST step. BAND+softkey quick-recall is fired by the
	;; EQ's own slot1/slot2 handlers (BAND-fresh-while-softkey-held paths); bandupdown independently
	;; suppresses the band step whenever a soft key is co-held, so the two never fight.

	;; ============================================================ DIAL hook (0x2628c)
	;; Replaces `mov.b r0l,@0xff241f` (6a a8 00 ff; trailing 24 1f dead). er1 is the live packet
	;; pointer -> MUST be preserved; continue the decoder at 0x26292. r0l = fresh dial count.
_peq_dial:
	mov.b	r0l,@0xff241f:32	; replay displaced store (stock dial path still needs it)
	;; PEQ_ON test MUST use r2l, NOT r1l: r1l is the low byte of er1, and er1 is the
	;; live packet pointer (0xFF2C1A) the decoder needs at the 0x26292 continuation to
	;; fetch the MULTI byte into 0xFF2422. Clobbering r1l here breaks MULTI in BOTH modes.
	mov.b	@PEQ_ON:32,r2l
	cmp.b	#0xa5,r2l
	bne	.Ldpass
	mov.b	r0l,@0xff241e:32	; freeze stock tune delta (prev=cur; consumer @0xb532 diffs 241f vs 241e)
	mov.l	er1,@-er7		; save packet pointer
	mov.b	@DIALSHAD:32,r1l	; my shadow
	mov.b	r0l,@DIALSHAD:32	; shadow = cur
	cmp.b	r1l,r0l
	beq	.Ldrestore
	sub.b	r1l,r0l			; r0l = delta (cur - prev), signed
	jsr	@_peq_f0step:24
.Ldrestore:
	mov.l	@er7+,er1
.Ldpass:
	jmp	@0x26292:24

	;; ---------------------------------------- apply dial delta to selBand f0 (log step)
	;; r0l = signed delta (detents). Up = ×33728>>15, down = ×31835>>15 (Q15, ~2.93%/detent),
	;; rounded, clamp 100..3600 Hz. f0 stored big-endian in band state.
_peq_f0step:
	mov.b	r0l,r3l			; r3l = delta (SAVE before _peq_bandptr clobbers r0l)
	jsr	@_peq_bandptr:24	; er1 = band base (er1 free: caller saved packet ptr)
	btst	#7,r3l
	beq	.Lf_up
	neg.b	r3l			; |delta|
	mov.w	#31835,r4		; down multiplier
	bra	.Lf_cap
.Lf_up:
	mov.w	#33728,r4		; up multiplier
.Lf_cap:
	cmp.b	#64,r3l			; cap runaway spins
	bls	.Lf_lp
	mov.b	#64,r3l
.Lf_lp:
	mov.b	r3l,r3l
	beq	.Lf_send
	mov.w	@er1,r2			; r2 = f0 (value)
	extu.l	er2
	mulxu.w	r4,er2			; er2 = f0 * M
	add.l	#16384,er2		; + 0.5 (round)
	shlr.l	#8,er2
	shlr.l	#4,er2
	shlr.l	#2,er2
	shlr.l	#1,er2			; >> 15
	;; r2 = new f0. Do NOT copy it into r1: r1 is the LOW half of er1 (the band
	;; pointer 0x00FF91DC), so loading r1 would corrupt er1 and the store below
	;; would land at 0x00FF0135 instead of the band word. Keep the value in r2.
	cmp.w	#100,r2
	bhs	.Lf_hi
	mov.w	#100,r2
.Lf_hi:
	cmp.w	#3600,r2
	bls	.Lf_ok
	mov.w	#3600,r2
.Lf_ok:
	mov.w	r2,@er1			; store f0 (er1 intact)
	dec.b	r3l
	bra	.Lf_lp
.Lf_send:
	mov.b	#0xff,r0l
	mov.b	r0l,@CURMEM:32		; edited -> no longer a saved memory
	mov.b	@SELBAND:32,r0l
	jsr	@_peq_sendband:24
	bset	#1,@0xff2030:32
	rts

	;; ============================================================ MULTI rotate -> Q (from _eq_dec)
	;; Entered (far jmp) from _eq_dec's PEQ branch with r0l = fresh MULTI count. Mirrors the graphic
	;; MULTI band-select: shadow-diff for the delta, suppress stock MULTI (0xFF2421=cur), step Q.
_peq_mul:
	mov.b	@MULSHAD:32,r1l
	mov.b	r0l,@MULSHAD:32		; shadow = cur (consume)
	mov.b	r0l,@0xff2421:32	; suppress stock MULTI (prev=cur -> delta 0)
	cmp.b	r1l,r0l
	beq	.Lmret
	sub.b	r1l,r0l			; r0l = delta signed
	mov.b	@SUBMODE:32,r1l
	bne	.Lm_slot		; SAV/RCL submode -> MULTI picks the slot
	mov.b	r0l,r3l			; SAVE delta before _peq_bandptr clobbers r0l
	jsr	@_peq_bandptr:24	; er1 = band base
	mov.b	@(2,er1),r2l		; qi
	btst	#7,r3l			; CCW (sign set) -> Q up, CW -> Q down
	beq	.Lq_dn
	cmp.b	#6,r2l
	beq	.Lq_sv
	inc.b	r2l
	bra	.Lq_sv
.Lq_dn:
	mov.b	r2l,r2l
	beq	.Lq_sv
	dec.b	r2l
.Lq_sv:
	mov.b	r2l,@(2,er1)
	mov.b	#0xff,r0l
	mov.b	r0l,@CURMEM:32		; edited -> no longer a saved memory
	mov.b	@SELBAND:32,r0l
	jsr	@_peq_sendband:24
	bset	#1,@0xff2030:32
.Lmret:
	rts
	;; MULTI rotate in a submode: pick slot 0..9 (CCW up / CW down, clamp), match band dir.
.Lm_slot:
	mov.b	@SLOT:32,r1l
	btst	#7,r0l
	beq	.Lms_dn
	cmp.b	#9,r1l
	beq	.Lms_sv
	inc.b	r1l
	bra	.Lms_sv
.Lms_dn:
	mov.b	r1l,r1l
	beq	.Lms_sv
	dec.b	r1l
.Lms_sv:
	mov.b	r1l,@SLOT:32
	mov.b	@SUBMODE:32,r1l
	cmp.b	#2,r1l			; RCL -> refresh PREVIEW for the new slot
	bne	.Lms_rf
	jsr	@_peq_loadprev:24
.Lms_rf:
	bset	#1,@0xff2030:32
	rts

	;; ============================================================ VOLUME pot -> gain (from _eq_fader)
	;; Entered (far jmp) from _eq_fader's PEQ branch. gi = (pot*81)>>8 (0..80, pot 128->40=0 dB),
	;; absolute + MIDI pickup (band gain doesn't move until the pot sweeps through it). Exit = the
	;; graphic fader's exit: jmp 0x2c58a (continue AF handler, skip only the volume apply).
_peq_fader:
	jsr	@_peq_potgi:24		; r0l = potgi (0..80)
	mov.b	r0l,r5l			; r5l = potgi (persist; _peq_bandptr won't touch r5)
	mov.b	@POTLAST:32,r2l		; prev mapped value
	mov.b	r5l,@POTLAST:32		; potLast = potgi
	jsr	@_peq_bandptr:24	; er1 = band base (clobbers r0l,er0)
	mov.b	@(3,er1),r3l		; r3l = gi
	mov.b	@POTSYNCD:32,r4l
	bne	.Lfa_apply
	;; armed pickup: hi=max(prev r2l, cur r5l), lo=min; r6l=hi, r0l=lo (unsigned 0..80)
	mov.b	r2l,r6l			; hi = prev
	mov.b	r5l,r0l			; lo = cur
	cmp.b	r0l,r6l			; prev - cur
	bhs	.Lfa_ord		; prev >= cur -> order ok
	mov.b	r5l,r6l			; hi = cur
	mov.b	r2l,r0l			; lo = prev
.Lfa_ord:
	cmp.b	r0l,r3l			; gi - lo
	blo	.Lfa_arm		; gi < lo -> not caught
	cmp.b	r6l,r3l			; gi - hi
	bhi	.Lfa_arm		; gi > hi -> not caught
	mov.b	#1,r4l
	mov.b	r4l,@POTSYNCD:32	; caught
.Lfa_apply:
	cmp.b	r5l,r3l			; gi - potgi
	beq	.Lfa_arm		; unchanged -> skip
	mov.b	r5l,@(3,er1)		; gi = potgi
	mov.b	#0xff,r0l
	mov.b	r0l,@CURMEM:32		; edited -> no longer a saved memory
	mov.b	@SELBAND:32,r0l
	jsr	@_peq_sendband:24
	bset	#1,@0xff2030:32
.Lfa_arm:
	jmp	@0x2c58a:24		; continue AF handler (skip volume apply only)

	;; ---------------------------------------- VOLUME pot -> gi (0..80), subroutine
_peq_potgi:
	mov.b	@0xff2474:32,r0l	; pot 0..255
	mov.b	#81,r1l
	mulxu.b	r1l,r0			; r0 = pot*81 (16-bit)
	mov.b	r0h,r0l			; (pot*81) >> 8  = 0..80
	cmp.b	#80,r0l
	bls	.Lpg_ok
	mov.b	#80,r0l
.Lpg_ok:
	rts

	;; ---------------------------------------- arm VOLUME pickup, subroutine
_peq_arm:
	sub.b	r0l,r0l
	mov.b	r0l,@POTSYNCD:32	; armed
	jsr	@_peq_potgi:24
	mov.b	r0l,@POTLAST:32		; potLast = current pot gi
	rts

	;; ============================================================ scope-frame inject (from _eq_ui_main)
	;; Entered (far jmp) from _eq_ui_main's PEQ branch. Writes the parametric frame into MAIN's
	;; scope block (sentinel 4), then rejoins the native send tail. Panel renderer gates on ==4.
_peq_inject:
	mov.b	#0x04,r0l
	mov.b	r0l,@0xff27fc:32	; block[0] = 4 (parametric sentinel)
	mov.b	@SELBAND:32,r0l
	mov.b	r0l,@0xff27fd:32	; block[1] = selBand
	mov.b	@SUBMODE:32,r0l		; block[4] = MEM readout: submode -> slot, edit -> curMem
	bne	.Lpi_slotmem
	mov.b	@CURMEM:32,r0l
	bra	.Lpi_memwr
.Lpi_slotmem:
	mov.b	@SLOT:32,r0l
.Lpi_memwr:
	mov.b	r0l,@0xff2800:32	; block[4] = MEM value (0..9 or 0xFF='-')
	mov.b	@SUBMODE:32,r0l
	mov.b	r0l,@0xff2801:32	; block[5] = subMode (0 edit / 1 SAV / 2 RCL)
	mov.b	@SUBMODE:32,r0l		; RCL (2) -> show PREVIEW (slot) non-destructively
	cmp.b	#2,r0l
	bne	.Lpi_live
	mov.l	#PREVIEW,er1		; src = previewed slot
	bra	.Lpi_src
.Lpi_live:
	mov.l	#BANDST,er1		; src = live band state
.Lpi_src:
	mov.l	#0xff280b,er2		; dst frame
	mov.b	#3,r3l
.Lpi_b:
	mov.b	@(1,er1),r0l		; f0 lo (BE byte1)
	mov.b	r0l,@er2
	mov.b	@er1,r0l		; f0 hi (BE byte0)
	mov.b	r0l,@(1,er2)
	mov.b	@(2,er1),r0l		; qi
	mov.b	r0l,@(2,er2)
	mov.b	@(3,er1),r0l		; gi
	mov.b	r0l,@(3,er2)
	add.l	#4,er1
	add.l	#4,er2
	dec.b	r3l
	bne	.Lpi_b
	mov.w	#0x16f,r1		; native send: displaced instr at 0x223b8
	jmp	@0x223bc:24

	;; ============================================================ helpers
	;; er1 = &band[selBand] = 0xFF91DC + selBand*4. Clobbers er0.
_peq_bandptr:
	mov.b	@SELBAND:32,r0l
	extu.w	r0
	extu.l	er0
	shll.l	#2,er0
	mov.l	#BANDST,er1
	add.l	er0,er1
	rts

	;; seed default band state: f0 = 300/1000/2600 Hz, qi=2 (Q1.0), gi=40 (0 dB identity -> flat).
_peq_initbands:
	mov.l	#BANDST,er1
	mov.w	#300,r0
	mov.w	r0,@er1
	mov.b	#2,r0l
	mov.b	r0l,@(2,er1)
	mov.b	#40,r0l
	mov.b	r0l,@(3,er1)
	mov.w	#1000,r0
	mov.w	r0,@(4,er1)
	mov.b	#2,r0l
	mov.b	r0l,@(6,er1)
	mov.b	#40,r0l
	mov.b	r0l,@(7,er1)
	mov.w	#2600,r0
	mov.w	r0,@(8,er1)
	mov.b	#2,r0l
	mov.b	r0l,@(10,er1)
	mov.b	#40,r0l
	mov.b	r0l,@(11,er1)
	rts

	;; push all 3 bands to the DSP mailbox, with an inter-band wait so each design is polled
	;; (single-flag mailbox: a back-to-back write would overwrite a not-yet-serviced request).
_peq_sendall:
	sub.b	r0l,r0l
	jsr	@_peq_sendband:24
	jsr	@_peq_wait:24
	mov.b	#1,r0l
	jsr	@_peq_sendband:24
	jsr	@_peq_wait:24
	mov.b	#2,r0l
	jsr	@_peq_sendband:24
	jsr	@_peq_wait:24
	rts

	;; ~2 ms busy wait (lets the DSP poll the mailbox between bands). Clobbers er0.
_peq_wait:
	mov.l	#0x4000,er0
.Lw_lp:
	dec.l	#1,er0
	bne	.Lw_lp
	rts

	;; design COEF[band] on the DSP: write mailbox data bytes [1..5] then flag [0]=1, via the
	;; _eqpoke_hdr (write-cmd header: er2=addr, r3l=count) + _eqpoke_byte (stream one byte) poke
	;; path shared from cave_ze.s.  r0l = band (0..2). f0 stored big-endian -> mailbox wants lo,hi.
_peq_sendband:
	mov.b	r0l,r6l			; r6l = band (survives _eqpoke_hdr; consumed before first byte)
	extu.w	r0
	extu.l	er0
	shll.l	#2,er0
	mov.l	#BANDST,er1
	add.l	er0,er1			; er1 = band base (survives _eqpoke_hdr/_eqpoke_byte)
	mov.l	#0x1183ef01,er2		; mailbox data bytes [1..5]
	mov.b	#5,r3l
	mov.l	er6,@-er7		; band (r6l) must survive: _eqpoke_hdr CLOBBERS er6
	jsr	@_eqpoke_hdr:24		; header: write 5 bytes to 0x1183EF01
	mov.l	@er7+,er6		; restore band
	mov.b	r6l,r0l
	jsr	@_eqpoke_byte:24	; band
	mov.b	@(1,er1),r0l
	jsr	@_eqpoke_byte:24	; f0 lo
	mov.b	@er1,r0l
	jsr	@_eqpoke_byte:24	; f0 hi
	mov.b	@(2,er1),r0l
	jsr	@_eqpoke_byte:24	; qi
	mov.b	@(3,er1),r0l
	jsr	@_eqpoke_byte:24	; gi
	mov.l	#0x1183ef00,er2		; mailbox flag [0]
	mov.b	#1,r3l
	jsr	@_eqpoke_hdr:24		; header: write 1 byte to 0x1183EF00
	mov.b	#1,r0l
	jsr	@_eqpoke_byte:24	; flag = 1 (request)
	rts

	;; default preset seeded into every FRAM slot on first init (BANDST layout,
	;; f0 big-endian): 3 x {f0hi,f0lo,qi=2,gi=40(0 dB)} = 300/1000/2600 Hz, flat.
	.section .rodata
_peq_defslot:
	.byte	0x01,0x2c,0x02,0x28	; band0 f0=300
	.byte	0x03,0xe8,0x02,0x28	; band1 f0=1000
	.byte	0x0a,0x28,0x02,0x28	; band2 f0=2600
