	;; Dedicated 14-01 reset. er1 points to the setting. Clear all three
	;; bits before rejoining the shared default-2 tail. Other menu items
	;; still use their original two-bit mask.
	.h8300s
	.text
_qd_reset:
	mov.b	@er1, r0l
	and.b	#0xf8, r0l
	jmp	@0x12724:24
