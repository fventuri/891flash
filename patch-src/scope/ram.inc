# Private MAIN RAM only. Keep these allocations in sync with docs/ram_main.tsv.
	.equ PEEKFLAG,   0xff9100
	.equ CAPCNT,     0xff9101
	.equ EXPLEN,     0xff9102
	.equ TMP,        0xff9104
	.equ CHUNKPEND,  0xff9111
	.equ CHUNKST,    0xff9112
	.equ CHUNKCNT,   0xff9113
	.equ COMPLETE,   0xff9116
	.equ FRAMECNT,   0xff9117
	.equ CKSUM,      0xff9118
	.equ IDX,        0xff9119
	.equ SCOPEARM,   0xff911a
	.equ CAPBUF,     0xff9120
	.equ SPECRAM,    0xff9140
	.equ FRONT,      0xff9340
	.equ FRONT_FC,   0xff9540
	.equ MASK32,     0xff9544
