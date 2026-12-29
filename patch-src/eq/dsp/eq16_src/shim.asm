;* FT-891 16-band EQ cave: entry shim + baked PARAM/STATE tables.
;* Entry (hook 0x11804580 branches here) loads the ready audio half ptr and the
;* 9 table pointers into the C6x ABI arg regs, calls eq16u, then replicates the
;* 8 displaced ISR restores and returns to the ISR epilogue at RET (0x118045A0).
	.ref	eq16u
	.ref	RET
	.global	cave_entry

	.sect	".caveentry"
cave_entry:
	LDW	.D2T1	*+B14(44), A4		; A4 = ready audio half ptr (buf)
	MVKL	.S2	B0arr, B4
	MVKH	.S2	B0arr, B4		; B4 = &b0[]
	MVKL	.S1	B1arr, A6
	MVKH	.S1	B1arr, A6		; A6 = &b1[]
	MVKL	.S2	B2arr, B6
	MVKH	.S2	B2arr, B6		; B6 = &b2[]
	MVKL	.S1	NA1arr, A8
	MVKH	.S1	NA1arr, A8		; A8 = &na1[]
	MVKL	.S2	NA2arr, B8
	MVKH	.S2	NA2arr, B8		; B8 = &na2[]
	MVKL	.S1	Garr, A10
	MVKH	.S1	Garr, A10		; A10 = &g[]
	MVKL	.S2	Y1arr, B10
	MVKH	.S2	Y1arr, B10		; B10 = &y1[]
	MVKL	.S1	Y2arr, A12
	MVKH	.S1	Y2arr, A12		; A12 = &y2[]
	MVKL	.S2	XHarr, B12
	MVKH	.S2	XHarr, B12		; B12 = &xh[]
	MVKL	.S2	ret_eq, B3
	MVKH	.S2	ret_eq, B3		; B3 = return addr (placed AFTER eq16u => forward)
	B	.S2	eq16u
	NOP	5

;* Return tail: placed AFTER eq16u in the link so eq16u's RET B3 branches FORWARD
;* into it (a BACKWARD branch landing inside the cave would fault L1P -> ISR hang).
	.sect	".cavetail"
	.global	ret_eq
ret_eq:
	; replicate the 8 displaced restores (verbatim from the 0x11804580 packet)
	LDW	.D2T1	*+B15(8), A0
	LDW	.D2T2	*+B15(16), B0
	LDW	.D2T2	*+B15(20), B3
	LDDW	.D2T1	*+B15(32), A3:A2
	LDDW	.D2T1	*+B15(48), A7:A6
	LDDW	.D2T1	*+B15(56), A9:A8
	LDDW	.D2T1	*+B15(64), A11:A10
	LDDW	.D2T1	*+B15(72), A13:A12
	B	.S2	RET			; -> ISR epilogue 0x118045A0
	NOP	5

;* ---- baked parameter + state tables (IDENTITY config for first flash) ----
	.sect	".cavedata"
	.align	8
	.global	B0arr,B1arr,B2arr,NA1arr,NA2arr,Garr,Y1arr,Y2arr,XHarr
B0arr:	.float	1.0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0
B1arr:	.float	0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0
B2arr:	.float	0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0
NA1arr:	.float	0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0
NA2arr:	.float	0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0
Garr:	.float	1.0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0
Y1arr:	.float	0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0
Y2arr:	.float	0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0
XHarr:	.float	0,0
	.end
