	;; panel_peq_hook.s — mode-gated panel entry trampoline, GRAPHIC + PARAMETRIC.
	;; Installed at the SCP bar-loop site 0x43ec (jmp @0x0C800). Extends panel_eq_spike_hook.s
	;; with a parametric branch:
	;;   0xFF2B8F[0] == 3 -> graphic 16-bar renderer  (_eq_render),   rejoin stock tail 0x4644
	;;   0xFF2B8F[0] == 4 -> parametric 3-line text   (_peq_render),  rejoin stock tail 0x4644
	;;   else (native scope 0/1/2) -> replay displaced insns, continue stock bar loop 0x43f4.
	.h8300sx
	.section .text.hook,"ax"
	.global _eq_hook
	.extern _eq_render
	.extern _peq_render

_eq_hook:
	mov.b	@0xff2b8f:32,r0l	; scope block mode byte
	cmp.b	#0x3,r0l
	bne	.Lc4
	jsr	@_eq_render:24		; graphic: bipolar bars
	jmp	@0x4644:24		; rejoin stock tail (skip cursor/labels) -> rts
.Lc4:
	cmp.b	#0x4,r0l
	bne	.Lstock
	jsr	@_peq_render:24		; parametric: 3-line text
	jmp	@0x4644:24
.Lstock:
	mov.b	#0x97,r0h		; displaced 0x43ec
	mov.l	#0xff259a,er6		; displaced 0x43ee
	jmp	@0x43f4:24		; continue stock spectrum bar loop
