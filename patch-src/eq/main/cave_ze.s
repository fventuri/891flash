	.h8300sx
	.text
# ZE CAT handler, load @0x2FE00.  Reached from caveCMD_ze on verb "ZE".
# Subcommands (char right after "ZE", at 0xff81ca):
#   ZE0 <m> ;                                        = EQ MODE select  m=0 off/1 graphic/2 param
#   ZE1 <16*2hex = 32 hex> ;                         = set the 16 band GAINS (int8, 0.25 dB/step)
#                                                      firmware supplies addr=GAINI8,len=0x10
#   ZE2 <slot 0-9> ;                                 = SAVE live gains -> FRAM graphic preset slot
#   ZE3 <slot 0-9> ;                                 = RECALL FRAM graphic preset -> live gains (+DSP)
#   ZE4 <n> <8hex> ;                                 = set PARAMETRIC band n (0..2) DESIGN PARAMS
#                                                      {f0hi,f0lo,qi,gi} -> BANDST, design via mailbox
#   ZE5 <slot 0-9> ;                                 = SAVE live parametric params -> FRAM slot
#   ZE6 <slot 0-9> ;                                 = RECALL parametric FRAM slot -> params (+DSP)
#   ZE7 <n> <40hex> ;                                = RAW-coeff live poke: band n (0..2) 20 B
#                                                      {b0,b1,b2,a1,a2} f32 LE -> PCOEF (experimental)
#   ZE9 <8hex addr> <2hex len> <len*2 hex data> ;    = RAW write (arbitrary L2 address)
#  (2026-12-28: ZE4 now carries {f0,Q-idx,gain} design params, NOT raw coeffs; the old raw-coeff
#   poke moved to ZE7.  ZE5/ZE6 now share the on-radio parametric preset store -- see below.)
# AUTO-MODE coupling: ZE1/ZE3 auto-engage MODE=1 (graphic); ZE4/ZE6/ZE7 auto-engage MODE=2
#   (parametric); ZE2 SAVES only when MODE==1, ZE5 only when MODE==2, else "?;" (reject).
#   MAIN shadows the DSP MODE in MODESHDW (the poke transport is write-only, no read-back).
#
# PARAMETRIC presets are UNIFIED with the on-radio panel UI (peq_ui.s): both the knobs and the
#   CAT verbs operate on the SAME {f0(u16 BE),qi,gi}-per-band design params in BANDST (0xff91dc)
#   and the SAME 'Q'(0x51) FRAM store @0x5F00 (10 slots x 12 B).  So a preset saved over CAT
#   recalls on the radio and vice-versa, exactly like the graphic presets.  The DSP designs the
#   RBJ biquad itself from {f0,qi,gi} via the coefficient mailbox @0x1183EF00 -- CAT no longer
#   ships coefficients for presets.  (ZE7 keeps a write-only raw-coeff path for DSP validation.)
#   ZE4 -> write BANDST[n], call _peq_sendband(n)   (peq_ui routine; designs that band)
#   ZE5 -> _peq_framinit (seed/stamp 'Q'), writeN BANDST(12 B) -> FRAM[slot]
#   ZE6 -> _peq_framinit, readN FRAM[slot] -> BANDST, _peq_sendall (designs all 3 bands),
#          then request a panel refresh so an open overlay repaints from the recalled BANDST
# ZE9/ZE1/ZE7 relay to the DSP poke: [0xFF][0x05][addr b0..b3 LE][len][data0..data(len-1)].
# ZE1 also STASHES the 16 int8 gains it sends into CURGAINS (RAM shadow) so MAIN always knows
# the live gains; ZE2 writes CURGAINS -> FRAM[slot]; ZE3 reads FRAM[slot] -> CURGAINS then
# relays it to the DSP exactly like ZE1 (so recall updates both the shadow and the live DSP gains).
# All paths ack  "ZE"<subchar>";"  via the stock CAT emit framework @0x1936a.
# GAINS target = GAINI8 in the eq16ze DSP image = 0x1183E140 (PARAM 0x1183E000 + 0x140);
# the DSP kernel converts int8 (0.25 dB) -> float via GAINTAB@0x1183D000 each ISR.
#
# The DSP byte-poke helpers .sendhdr/.send are exported as _eqpoke_hdr/_eqpoke_byte and shared
#   (via the combined cave link) by eq_ui_mem.s and peq_ui.s -- that is why those three caves
#   link together.  cave_ze.s reuses peq_ui.s's _peq_sendband/_peq_sendall/_peq_framinit.
#
# RAM shadow + FRAM scratch (0xff91xx = stock-unused H8S scratch, same block the scope used):
#   CURGAINS 0xff9100 (16 B)  live-gain shadow (int8 codes, == GAINI8 contents)
#   ZSCRATCH 0xff9110 (16 B)  zero buffer used to seed empty graphic FRAM slots
#   MAGBUF   0xff9120 ( 1 B)  1-byte buffer for the FRAM seed-magic read/write
#   BANDST   0xff91dc (12 B)  live parametric design params (peq_ui.s): 3 x {f0hi,f0lo,qi,gi}
#
# FRAM preset store (free block 0x556A-0x7FFF; modekeys owns 0x5600..0x560D):
#   0x5700            graphic seed-magic 'E' (0x45); absent => slots never initialised
#   0x5702..0x57A1    graphic: 10 slots x 16 bytes (slot n @ 0x5702 + n*0x10)
#   0x5F00            parametric seed-magic 'Q' (0x51); seeded/stamped by peq_ui._peq_framinit
#   0x5F02..0x5F79    parametric: 10 slots x 12 bytes (slot n @ 0x5F02 + n*12; BANDST layout)
# FRAM drivers (H8S): readN @0x379C / writeN @0x387C ; r1=addr(word) r2=count(word) er3=RAM buf.
# They clobber er0-er3 (caller-saved) but preserve er4-er6.
#   INITFLAG 0xff9122 (4 B)  per-power-cycle "CURGAINS valid" marker (volatile RAM; 0 at power-on)
#   MODESHDW 0xff9126 (1 B)  shadow of the DSP MODE byte (0/1/2) so ZE2/ZE5 can gate on MODE
	# ======== zero CURGAINS once per power cycle (first ZE command of this power-on) ========
	# RAM is indeterminate at power-on; INITFLAG lets us zero the shadow on first touch so a
	# ZE2 save issued before any ZE1/ZE3 stores flat (matching the baked-flat power-on DSP state),
	# not uninitialised RAM. Cleared automatically on a true power-off (RAM loses the magic).
	mov.l	@0xff9122:32,er0
	cmp.l	#0x45514730,er0      ; 'EQG0'
	beq	.inited
	mov.l	#0xff9100,er5        ; CURGAINS
	mov.b	#0x10,r4l
.cz:
	mov.b	#0,@er5
	inc.l	#1,er5
	dec.b	r4l
	bne	.cz
	mov.b	#0,@0xff9126:32      ; MODESHDW = 0 (bypass, matches the baked DSP MODE at power-on)
	mov.l	#0x45514730,er0
	mov.l	er0,@0xff9122:32     ; mark CURGAINS/MODESHDW initialised for this power cycle
.inited:
	# ======== dispatch on subcommand char @0xff81ca ========
	# ZE0 = MODE select, ZE7 = raw-coeff live poke, ZE9 = RAW write.
	# Each handler reads its operand from 0xff81cb onward, independent of the subchar, so this
	# dispatch is the only place the numbering lives.  Unknown subchar -> ack only (no write).
	mov.b	@0xff81ca:32,r0l
	cmp.b	#0x30,r0l            ; '0' = EQ MODE select (DUAL image)
	bne	.n0
	jmp	@.pmode:24
.n0:
	cmp.b	#0x31,r0l            ; '1' = set gains
	bne	.n1
	jmp	@.gains:24
.n1:
	cmp.b	#0x32,r0l            ; '2' = save preset
	bne	.n2
	jmp	@.save:24
.n2:
	cmp.b	#0x33,r0l            ; '3' = recall preset
	bne	.n3
	jmp	@.recall:24
.n3:
	cmp.b	#0x34,r0l            ; '4' = parametric band DESIGN PARAMS {f0,qi,gi} (DUAL image)
	bne	.n4
	jmp	@.pband:24
.n4:
	cmp.b	#0x35,r0l            ; '5' = SAVE parametric params -> FRAM slot
	bne	.n5
	jmp	@.psave:24
.n5:
	cmp.b	#0x36,r0l            ; '6' = RECALL parametric FRAM slot -> params (+DSP)
	bne	.n6
	jmp	@.precall:24
.n6:
	cmp.b	#0x37,r0l            ; '7' = RAW-coeff live poke (experimental, DSP validation)
	bne	.n7
	jmp	@.praw:24
.n7:
	cmp.b	#0x39,r0l            ; '9' = RAW write (arbitrary L2 address)
	beq	.raw
	cmp.b	#0x44,r0l            ; 'D' = DUMP (peek DSP L2 memory -> CAT reply)
	bne	.nothd
	jmp	@.pdump:24
.nothd:
	jmp	@.ack:24             ; unknown subcommand -> ack only, no write
.raw:
	# ================= ZE9: RAW write =================
	sub.l	er1,er1              ; er1 = 0  -> no CURGAINS stash on the ZE0 path
	# parse 8 hex addr @0xff81cb -> er2
	sub.l	er2,er2
	mov.l	#0xff81cb,er5
	mov.b	#8,r4l
.pa:
	mov.b	@er5,r0l
	add.b	#0xd0,r0l
	cmp.b	#0x0a,r0l
	bcs	.pad
	add.b	#0xf9,r0l
.pad:
	and.b	#0x0f,r0l
	extu.w	r0
	extu.l	er0
	shll.l	#2,er2
	shll.l	#2,er2
	or.l	er0,er2              ; er2 = (er2<<4)|nibble
	inc.l	#1,er5
	dec.b	r4l
	bne	.pa
	# parse 2 hex len @0xff81d3 -> r3l
	sub.b	r3l,r3l
	mov.b	#2,r4l
.pl:
	mov.b	@er5,r0l
	add.b	#0xd0,r0l
	cmp.b	#0x0a,r0l
	bcs	.pld
	add.b	#0xf9,r0l
.pld:
	and.b	#0x0f,r0l
	shll.b	#2,r3l
	shll.b	#2,r3l
	or.b	r0l,r3l              ; r3l = (r3l<<4)|nibble
	inc.l	#1,er5
	dec.b	r4l
	bne	.pl
	# er5 -> 0xff81d5 (data hex); r3l = len
	bra	.frame
	# ================= ZE1: band GAINS =================
.gains:
	mov.b	#1,r1l               ; ZE1 (set gains) implies graphic mode
	bsr	.setmode:16          ; poke DSP MODE=1 + MODESHDW
	mov.l	#0xff9100,er1        ; CURGAINS: stash the 16 int8 gains as we send them
	mov.l	#0x1183e140,er2      ; GAINI8 (16 int8 gains, 0.25 dB/step)
	mov.b	#0x10,r3l            ; 16 bytes
	mov.l	#0xff81cb,er5        ; 32 hex data follow the '1'
.frame:
	bsr	.sendhdr:16          ; [FF][05][addr LE (consumes er2)][len]
	mov.b	r3l,r3h              ; r3h = remaining bytes
.dloop:
	mov.b	r3h,r3h
	beq	.ack
	sub.b	r2l,r2l
	mov.b	#2,r4l
.dp:
	mov.b	@er5,r0l
	add.b	#0xd0,r0l
	cmp.b	#0x0a,r0l
	bcs	.dpd
	add.b	#0xf9,r0l
.dpd:
	and.b	#0x0f,r0l
	shll.b	#2,r2l
	shll.b	#2,r2l
	or.b	r0l,r2l
	inc.l	#1,er5
	dec.b	r4l
	bne	.dp
	mov.b	r2l,r0l
	bsr	.send:16             ; send the decoded byte to the DSP
	mov.l	er1,er1              ; CURGAINS stash enabled?
	beq	.nostash
	mov.b	r2l,@er1             ; yes: record this gain byte
	inc.l	#1,er1
.nostash:
	dec.b	r3h
	bra	.dloop
	# -------- ack "ZE"<subchar>";" (subchar still at 0xff81ca) --------
.ack:
	mov.b	#0x5a,r0l            ; 'Z'
	mov.b	r0l,@0xff81c8:32
	mov.b	#0x45,r0l            ; 'E'
	mov.b	r0l,@0xff81c9:32
	mov.b	#0x3b,r0l            ; ';'
	mov.b	r0l,@0xff81cb:32
	mov.b	#4,r0l               ; reply length "ZE"+subchar+";" = 4
	jmp	@0x1936a:24
	# ---- reject reply "?;" (ZE2 when MODE != graphic) ----
.savefail:
	mov.b	#0x3f,r0l            ; '?'
	mov.b	r0l,@0xff81c8:32
	mov.b	#0x3b,r0l            ; ';'
	mov.b	r0l,@0xff81c9:32
	mov.b	#2,r0l               ; reply length 2
	jmp	@0x1936a:24
	# ======== ZE2: SAVE live gains -> FRAM[slot] (requires MODE==graphic) ========
.save:
	mov.b	@0xff9126:32,r0l     ; MODESHDW -- ZE2 saves graphic gains, only valid in graphic mode
	cmp.b	#1,r0l
	bne	.savefail            ; MODE != 1 -> reject with "?;" (no write)
	bsr	.seed:16             ; initialise FRAM slots on first use
	mov.b	@0xff81cb:32,r0l     ; slot digit
	add.b	#0xd0,r0l            ; '0'.. -> 0..
	cmp.b	#0x0a,r0l
	bcc	.ack                 ; invalid slot -> ack only, no write
	extu.w	r0
	sub.l	er1,er1
	mov.w	r0,r1
	shll.w	#2,r1
	shll.w	#2,r1                ; r1 = slot*16
	add.w	#0x5702,r1           ; FRAM addr = 0x5702 + slot*16
	mov.w	#0x10,r2             ; 16 bytes
	mov.l	#0xff9100,er3        ; src = CURGAINS
	jsr	@0x387c:24           ; writeN
	bra	.ack
	# ======== ZE3: RECALL FRAM[slot] -> live gains (+DSP) ========
.recall:
	mov.b	#1,r1l               ; ZE3 (recall preset) implies graphic mode
	bsr	.setmode:16          ; poke DSP MODE=1 + MODESHDW
	bsr	.seed:16
	mov.b	@0xff81cb:32,r0l
	add.b	#0xd0,r0l
	cmp.b	#0x0a,r0l
	bcc	.ack                 ; invalid slot -> ack only, no change
	extu.w	r0
	sub.l	er1,er1
	mov.w	r0,r1
	shll.w	#2,r1
	shll.w	#2,r1
	add.w	#0x5702,r1
	mov.w	#0x10,r2
	mov.l	#0xff9100,er3        ; dest = CURGAINS
	jsr	@0x379c:24           ; readN FRAM[slot] -> CURGAINS
	# relay CURGAINS to the DSP (same framing as ZE1)
	mov.l	#0x1183e140,er2      ; GAINI8
	mov.b	#0x10,r3l
	bsr	.sendhdr:16
	mov.l	#0xff9100,er5        ; source = CURGAINS bytes (binary, not hex)
	mov.b	#0x10,r3h
.rcs:
	mov.b	r3h,r3h
	bne	.rcs_go              ; .ack is >127 B back: invert + jmp (H8S GAS won't relax a far Bcc)
	jmp	@.ack:24
.rcs_go:
	mov.b	@er5,r0l
	bsr	.send:16
	inc.l	#1,er5
	dec.b	r3h
	bra	.rcs
# ---- set EQ MODE: poke DSP MODE byte @0x1183E700 + update MODESHDW shadow.  r1l = mode (0..2).
#      Clobbers er2/r0l/r6 (via sendhdr/send); preserves r1l, er1 high, er4/er5. ----
.setmode:
	mov.b	r1l,@0xff9126:32     ; MODESHDW = mode (ZE2 gates on this)
	mov.l	#0x1183e700,er2      ; MODE addr
	mov.b	#1,r3l               ; len = 1
	bsr	.sendhdr:16          ; [FF][05][addr LE][len], consumes er2 (r1l preserved)
	mov.b	r1l,r0l              ; mode byte
	bsr	.send:16
	rts
# ---- send [FF][05][er2 addr LE (consumed)][r3l len] ----
# Exported for eq_ui_mem.s / peq_ui.s (shared DSP-poke transport, combined cave link).
	.global	_eqpoke_hdr
_eqpoke_hdr:
.sendhdr:
	mov.b	#0xff,r0l
	bsr	.send:16
	mov.b	#0x05,r0l
	bsr	.send:16
	mov.b	r2l,r0l
	bsr	.send:16
	shlr.l	#8,er2
	mov.b	r2l,r0l
	bsr	.send:16
	shlr.l	#8,er2
	mov.b	r2l,r0l
	bsr	.send:16
	shlr.l	#8,er2
	mov.b	r2l,r0l
	bsr	.send:16
	mov.b	r3l,r0l
	bsr	.send:16
	rts
# ---- send one byte (r0l) to the DSP via TDR 0xffff63 (polled, bounded) ----
	.global	_eqpoke_byte
_eqpoke_byte:
.send:
	mov.w	#0x4000,r6
.sw:
	btst	#7,@0xffff64:32
	bne	.stx
	dec.w	#1,r6
	bne	.sw
	rts
.stx:
	mov.b	r0l,@0xffff63:32
	bclr	#7,@0xffff64:32
	rts
# ---- seed FRAM preset store on first use (magic @0x5700 == 'E') ----
# Leaf-ish: calls FRAM readN/writeN (clobber er0-er3, preserve er4-er6); uses r6l as slot counter.
.seed:
	sub.l	er1,er1
	mov.w	#0x5700,r1
	mov.w	#1,r2
	mov.l	#0xff9120,er3        ; MAGBUF
	jsr	@0x379c:24           ; readN 1 magic byte
	mov.b	@0xff9120:32,r0l
	cmp.b	#0x45,r0l            ; 'E' ?
	bne	.doseed
	rts                          ; already seeded
.doseed:
	# zero ZSCRATCH[16]
	mov.l	#0xff9110,er3
	mov.b	#0x10,r0l
.sz:
	mov.b	#0,@er3
	inc.l	#1,er3
	dec.b	r0l
	bne	.sz
	# write 10 slots of zeros
	sub.b	r6l,r6l              ; slot i = 0 (preserved across the FRAM write)
.slp:
	mov.b	r6l,r0l
	extu.w	r0
	sub.l	er1,er1
	mov.w	r0,r1
	shll.w	#2,r1
	shll.w	#2,r1
	add.w	#0x5702,r1           ; FRAM addr = 0x5702 + i*16
	mov.w	#0x10,r2
	mov.l	#0xff9110,er3        ; ZSCRATCH (all zeros)
	jsr	@0x387c:24           ; writeN
	inc.b	r6l
	cmp.b	#0x0a,r6l
	bne	.slp
	# stamp the magic byte LAST (so a half-done seed is retried next time)
	mov.b	#0x45,r0l
	mov.b	r0l,@0xff9120:32     ; MAGBUF = 'E'
	sub.l	er1,er1
	mov.w	#0x5700,r1
	mov.w	#1,r2
	mov.l	#0xff9120,er3
	jsr	@0x387c:24           ; writeN magic
	rts
# ======== ZE4: set PARAMETRIC band n DESIGN PARAMS {f0,qi,gi} (DUAL image) ========
# ZE4<n><8hex>;  n=0..2 band index; 8 hex = 4 B {f0hi,f0lo,qi,gi} (BANDST per-band layout).
# -> write BANDST[n] then _peq_sendband(n) designs COEF[n] on the DSP via the mailbox (peq_ui.s).
# Shares the live design params with the on-radio knobs; the host sends {f0,Q-idx,gain}, not coeffs.
.pband:
	mov.b	@0xff81cb:32,r0l     ; band digit (right after '4')
	add.b	#0xd0,r0l            ; '0'.. -> 0..
	cmp.b	#0x03,r0l            ; band 0..2 valid
	bcc	.pbbad               ; >=3 -> ack only, no write (no mode change)
	mov.b	#2,r1l               ; ZE4 (parametric band) implies parametric mode
	bsr	.setmode:16          ; poke DSP MODE=2 + MODESHDW
	# decode 4 bytes {f0hi,f0lo,qi,gi} from 8 hex @0xff81cc -> BANDST + n*4
	mov.b	@0xff81cb:32,r0l     ; band digit again (0..2, already validated)
	add.b	#0xd0,r0l
	extu.w	r0
	extu.l	er0
	shll.l	#2,er0               ; n*4
	mov.l	#0xff91dc,er1        ; BANDST
	add.l	er0,er1              ; er1 = BANDST + n*4   (dest, 4 bytes)
	mov.l	#0xff81cc,er5        ; hex data (after band digit)
	mov.b	#4,r3h               ; 4 bytes to decode
.pb_byte:
	sub.b	r2l,r2l
	mov.b	#2,r4l               ; 2 nibbles / byte
.pb_nib:
	mov.b	@er5,r0l
	add.b	#0xd0,r0l
	cmp.b	#0x0a,r0l
	bcs	.pb_nd
	add.b	#0xf9,r0l
.pb_nd:
	and.b	#0x0f,r0l
	shll.b	#2,r2l
	shll.b	#2,r2l
	or.b	r0l,r2l
	inc.l	#1,er5
	dec.b	r4l
	bne	.pb_nib
	mov.b	r2l,@er1             ; store the decoded byte into BANDST[n]
	inc.l	#1,er1
	dec.b	r3h
	bne	.pb_byte
	# design band n via the mailbox (reads BANDST[n], writes 0x1183EF00..)
	mov.b	@0xff81cb:32,r0l     ; band 0..2
	add.b	#0xd0,r0l
	jsr	@_peq_sendband:24
	jmp	@.ack:24
.pbbad:
	jmp	@.ack:24
# ======== ZE0: set EQ MODE byte (DUAL image) ========
# ZE0<m>;  m = 0 disabled(bypass) / 1 graphic / 2 parametric.  -> poke MODE @0x1183E700, 1 byte.
.pmode:
	mov.b	@0xff81cb:32,r0l     ; mode digit
	add.b	#0xd0,r0l            ; '0'.. -> 0..
	cmp.b	#0x03,r0l            ; 0..2 valid
	bcc	.pmbad               ; else ack only, no change
	mov.b	r0l,r1l              ; r1l = mode (0..2)
	bsr	.setmode:16          ; poke DSP MODE + update MODESHDW
.pmbad:
	jmp	@.ack:24
# ======== ZE5: SAVE live parametric params -> FRAM[slot] (requires MODE==parametric) ========
# Writes BANDST (12 B) -> the SHARED 'Q' store @0x5F02+slot*12 (same slots the panel SAV uses).
# _peq_framinit stamps the 'Q' magic + seeds unsaved slots, so a CAT save never leaves the store
# unstamped (which would make the next on-radio open re-seed and wipe it).
.psave:
	mov.b	@0xff9126:32,r0l     ; MODESHDW -- ZE5 saves parametric params, only valid in param mode
	cmp.b	#2,r0l
	bne	.psnm                ; MODE != 2 -> reject with "?;"
	jsr	@_peq_framinit:24    ; ensure 'Q' magic + seed (peq_ui.s)
	mov.b	@0xff81cb:32,r0l     ; slot digit
	add.b	#0xd0,r0l            ; '0'.. -> 0..
	cmp.b	#0x0a,r0l
	bcc	.psbad               ; invalid slot -> ack only, no write
	mov.b	#12,r1l
	mulxu.b	r1l,r0               ; r0 = slot*12 (slot 0..9 -> 0..108)
	sub.l	er1,er1
	mov.w	r0,r1
	add.w	#0x5f02,r1           ; FRAM addr = 0x5F02 + slot*12
	mov.w	#12,r2
	mov.l	#0xff91dc,er3        ; src = BANDST
	jsr	@0x387c:24           ; writeN BANDST -> FRAM[slot]
	jmp	@.ack:24
.psnm:
	jmp	@.savefail:24
.psbad:
	jmp	@.ack:24
# ======== ZE6: RECALL parametric FRAM[slot] -> live params (+DSP) ========
# readN FRAM[slot] -> BANDST, then _peq_sendall designs all 3 bands; auto-engages parametric mode.
.precall:
	mov.b	#2,r1l               ; ZE6 (recall parametric) implies parametric mode
	bsr	.setmode:16          ; poke DSP MODE=2 + MODESHDW
	jsr	@_peq_framinit:24    ; ensure 'Q' magic + seed (peq_ui.s)
	mov.b	@0xff81cb:32,r0l     ; slot digit
	add.b	#0xd0,r0l
	cmp.b	#0x0a,r0l
	bcc	.prbad               ; invalid slot -> ack only, no change
	mov.b	#12,r1l
	mulxu.b	r1l,r0               ; r0 = slot*12
	sub.l	er1,er1
	mov.w	r0,r1
	add.w	#0x5f02,r1           ; FRAM addr = 0x5F02 + slot*12
	mov.w	#12,r2
	mov.l	#0xff91dc,er3        ; dest = BANDST
	jsr	@0x379c:24           ; readN FRAM[slot] -> BANDST
	mov.b	@0xff81cb:32,r0l     ; slot digit -> CURMEM (panel 'MEM n' indicator)
	add.b	#0xd0,r0l
	mov.b	r0l,@0xff91d9:32     ; CURMEM = slot
	jsr	@_peq_sendall:24     ; design all 3 bands via the mailbox
	bset	#1,@0xff2030:32      ; request panel refresh (repaints the overlay if it is up)
	jmp	@.ack:24
.prbad:
	jmp	@.ack:24
# ======== ZE7: RAW-coeff live poke (experimental / DSP validation) ========
# ZE7<n><40hex>;  n=0..2; 40 hex = 20 B {b0,b1,b2,a1,a2} f32 LE -> PCOEF @0x1183E640 + n*20.
# Write-only (no preset shadow): lets host tools push arbitrary (even unstable) coeffs to exercise
# the in-kernel stability guard.  Reuses the .frame hex-relay with no CURGAINS stash (er1=0).
.praw:
	mov.b	@0xff81cb:32,r0l     ; band digit (right after '7')
	add.b	#0xd0,r0l            ; '0'.. -> 0..
	cmp.b	#0x03,r0l            ; band 0..2 valid
	bcc	.prawbad             ; >=3 -> ack only, no write (no mode change)
	mov.b	r0l,r4l              ; stash n (r4l preserved across .setmode)
	mov.b	#2,r1l               ; ZE7 (raw parametric coeffs) implies parametric mode
	bsr	.setmode:16          ; poke DSP MODE=2 + MODESHDW
	mov.b	r4l,r0l              ; restore n
	extu.w	r0
	extu.l	er0                  ; er0 = n
	mov.l	er0,er2
	shll.l	#2,er2               ; 4n
	add.l	er0,er2              ; 5n
	shll.l	#2,er2               ; er2 = 20n
	mov.l	#0x1183e640,er0      ; PCOEF base
	add.l	er0,er2              ; er2 = PCOEF + n*20   (DSP poke dest)
	sub.l	er1,er1              ; er1 = 0 -> no CURGAINS stash on the .frame path
	mov.b	#0x14,r3l            ; len = 20
	mov.l	#0xff81cc,er5        ; hex data (after band digit)
	jmp	@.frame:24
.prawbad:
	jmp	@.ack:24
# ======== ZED: DUMP (peek) DSP L2 memory -> CAT reply ========
# ZED<8hex addr><2hex len>;  -> read `len` bytes (1..24) at the L2-clamped addr via the DSP
# peek transport ([FF][04][addr LE][len]), capture the DSP reply through CAVE A (the DSP-RX-ISR
# capture hook @0x2031e), and emit  ZED<2*len hex>;  .  Lets the host dump filter STATE, the
# audio output buffer, coeffs, etc. live from the eqdual image (no scope/peek reflash needed).
#   PEEKFLAG 0xff2ea0 | CAPCNT 0xff2ea1 | EXPLEN 0xff2ea2 | TMP 0xff2ea4(4,BE) | CAPBUF 0xff2ed0
.pdump:
	# parse 8 hex addr @0xff81cb -> er2
	sub.l	er2,er2
	mov.l	#0xff81cb,er5
	mov.b	#8,r4l
.dqa:
	mov.b	@er5,r0l
	add.b	#0xd0,r0l
	cmp.b	#0x0a,r0l
	bcs	.dqad
	add.b	#0xf9,r0l
.dqad:
	and.b	#0x0f,r0l
	extu.w	r0
	extu.l	er0
	shll.l	#2,er2
	shll.l	#2,er2
	or.l	er0,er2
	inc.l	#1,er5
	dec.b	r4l
	bne	.dqa
	# parse 2 hex len -> r3l
	sub.b	r3l,r3l
	mov.b	#2,r4l
.dql:
	mov.b	@er5,r0l
	add.b	#0xd0,r0l
	cmp.b	#0x0a,r0l
	bcs	.dqld
	add.b	#0xf9,r0l
.dqld:
	and.b	#0x0f,r0l
	shll.b	#2,r3l
	shll.b	#2,r3l
	or.b	r0l,r3l
	inc.l	#1,er5
	dec.b	r4l
	bne	.dql
	# clamp len 1..24 (CAT reply "ZED"+2*len hex+";" <= 60-byte cap)
	mov.b	r3l,r3l
	bne	.dqnz
	mov.b	#1,r3l
.dqnz:
	cmp.b	#24,r3l
	bls	.dqok
	mov.b	#24,r3l
.dqok:
	# arm capture: EXPLEN=len, PEEKFLAG=1, TMP=addr (BE: TMP[0]=MSB..TMP[3]=LSB)
	mov.b	r3l,@0xff2ea2:32     ; EXPLEN
	mov.b	#1,r0l
	mov.b	r0l,@0xff2ea0:32     ; PEEKFLAG = 1 (arm first)
	mov.l	er2,@0xff2ea4:32     ; TMP = addr
	# settle: let any in-flight DSP meter-reply tail land, then discard it
	mov.l	#0x00008000,er6
.dqset:
	dec.l	#1,er6
	bne	.dqset
	mov.b	#0,r0l
	mov.b	r0l,@0xff2ea1:32     ; CAPCNT = 0 (discard pre-trigger contamination)
	# send trigger: FF,04,LSB,b1,b2,MSB,len
	mov.b	#0xff,r0l
	bsr	.send:16
	mov.b	#0x04,r0l
	bsr	.send:16
	mov.b	@0xff2ea7:32,r0l     ; LSB
	bsr	.send:16
	mov.b	@0xff2ea6:32,r0l
	bsr	.send:16
	mov.b	@0xff2ea5:32,r0l
	bsr	.send:16
	mov.b	@0xff2ea4:32,r0l     ; MSB
	bsr	.send:16
	mov.b	r3l,r0l              ; len
	bsr	.send:16
	# wait (bounded) for CAPCNT >= EXPLEN
	mov.l	#0x00080000,er6
.dqwl:
	mov.b	@0xff2ea1:32,r0l     ; CAPCNT
	mov.b	@0xff2ea2:32,r0h     ; EXPLEN
	cmp.b	r0h,r0l
	bcc	.dqwd                ; CAPCNT >= EXPLEN
	dec.l	#1,er6
	bne	.dqwl
.dqwd:
	mov.b	#0,r0l
	mov.b	r0l,@0xff2ea0:32     ; PEEKFLAG = 0
	# format reply "ZED"<hex CAPBUF[0..CAPCNT-1]>";" at 0xff81c8
	mov.b	#0x5a,r0l            ; 'Z'
	mov.b	r0l,@0xff81c8:32
	mov.b	#0x45,r0l            ; 'E'
	mov.b	r0l,@0xff81c9:32
	mov.b	#0x44,r0l            ; 'D'
	mov.b	r0l,@0xff81ca:32
	mov.b	@0xff2ea1:32,r4l     ; r4l = CAPCNT (bytes actually captured)
	mov.l	#0xff2ed0,er5        ; src = CAPBUF
	mov.l	#0xff81cb,er1        ; dst = reply args
.dqf:
	mov.b	r4l,r4l
	beq	.dqfd
	mov.b	@er5,r2l             ; byte
	mov.b	r2l,r0l              ; hi nibble
	shlr.b	#2,r0l
	shlr.b	#2,r0l
	and.b	#0x0f,r0l
	add.b	#0x30,r0l
	cmp.b	#0x3a,r0l
	bcs	.dqfh
	add.b	#0x07,r0l
.dqfh:
	mov.b	r0l,@er1
	inc.l	#1,er1
	mov.b	r2l,r0l              ; lo nibble
	and.b	#0x0f,r0l
	add.b	#0x30,r0l
	cmp.b	#0x3a,r0l
	bcs	.dqfl
	add.b	#0x07,r0l
.dqfl:
	mov.b	r0l,@er1
	inc.l	#1,er1
	inc.l	#1,er5
	dec.b	r4l
	bra	.dqf
.dqfd:
	mov.b	#0x3b,r0l            ; ';'
	mov.b	r0l,@er1
	mov.b	@0xff2ea1:32,r0l     ; CAPCNT
	add.b	r0l,r0l              ; 2*CAPCNT
	add.b	#0x04,r0l            ; + "ZED"(3) + ";"(1)
	jmp	@0x1936a:24          ; CAT reply emit framework
