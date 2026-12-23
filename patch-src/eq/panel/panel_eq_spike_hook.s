	;; panel_eq_spike_hook.s — mode-gated entry trampoline (PHASE-2 transport spike).
	;; Installed at the SCP bar-loop site 0x43ec (jmp @0x0C800). The 4 bytes it
	;; overwrites are: f0 97 (mov.b #0x97,r0h) + 7a 06 (start of mov.l #0xff259a,er6).
	;;
	;; If the scope block mode byte 0xFF2B8F[0] == 3 (our EQ sentinel, set by MAIN):
	;;   draw our bipolar EQ from the live block, then rejoin the stock tail at 0x4644
	;;   (skips the carrier-cursor + bottom-label draw 0x4496..0x4643; runs only
	;;   0x34c6 + LCD flush 0x5a72/watchdog + rts) -> no vertical cursor over the EQ.
	;; Else (native scope modes 0/1/2): reproduce the two displaced instructions and
	;;   jump back to 0x43f4 to run the stock spectrum bar loop unchanged.
	.h8300sx
	.section .text.hook,"ax"
	.global _eq_hook
	.extern _eq_render

_eq_hook:
	mov.b	@0xff2b8f:32,r0l	; scope block mode byte
	cmp.b	#0x3,r0l
	bne	.Lstock
	jsr	@_eq_render:24		; EQ: draw bipolar bars from live block
	jmp	@0x4644:24		; rejoin stock tail, SKIP cursor/labels (flush/watchdog) -> rts
.Lstock:
	mov.b	#0x97,r0h		; displaced 0x43ec
	mov.l	#0xff259a,er6		; displaced 0x43ee
	jmp	@0x43f4:24		; continue stock spectrum bar loop
