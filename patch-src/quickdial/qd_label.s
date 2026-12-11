	;; The 14-01 formatter has already selected qd_labels. Match the
	;; step selector's 1 kHz fallback for invalid stored values 6 and 7.
	.h8300s
	.text
_qd_label:
	and.b	#7, r0l
	cmp.b	#6, r0l
	blo	.Lvalid
	sub.b	r0l, r0l
.Lvalid:
	jmp	@0x135d0:24
