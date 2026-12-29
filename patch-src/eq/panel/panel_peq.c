/* panel_peq.c — PANEL renderer for the on-radio 3-band PARAMETRIC EQ UI (DSP MODE=2).
 *
 * Sibling to panel_eq_mem.c (the graphic 16-bar renderer). Called by the shared panel hook
 * (panel_peq_hook.s) when the scope-block mode byte 0xFF2B8F[0] == 4 (parametric sentinel set
 * by MAIN's _peq_inject). Draws three text lines, one per band:
 *
 *     >B1 f0=1000 Q=1.0 g=+20.0
 *      B2 f0=300  Q=0.7 g=-12.5
 *      B3 f0=2600 Q=4.0 g=+0.0
 *
 * Lines sit in the UPPER area (rows 8..33, pages 1-3+) so B3 clears the stock SCP
 * bottom chrome (SPN/SWP/LV boxes + span labels, page 5 rows 40..47). The whole
 * overlay band (pages 1-5) is cleared each frame so no native scope artifacts show.
 * Worst-case line ">B1 f0=3600 Q=4.0 g=-20.0" = 146px < 160 panel width.
 *
 * The selected band is marked with '>' (and MAIN also drives it live). f0 is shown in Hz,
 * Q from the fixed 7-value grid, gain in dB (-20.0..+20.0 @0.5). Stock 5x6 panel font, read
 * live from ROM. Framebuffer: base 0xFF24F6, 6 pages x 160 cols, byte(page,col) bit b = pixel
 * row page*8+b (LSB top) — same geometry panel_eq_mem.c documents.
 *
 * Live frame (panel side, = MAIN block +0x393): 0xFF2B8F[0]=mode(4) [1]=selBand;
 * 0xFF2B93 = MEM readout (slot 0..9 in a submode, curMem/0xFF='-' in edit); 0xFF2B94 =
 * subMode (0 edit / 1 SAV / 2 RCL); 0xFF2B9E = 3 x {f0lo, f0hi, qi, gi}.
 *
 * CHROME (mirrors the graphic panel_eq_mem.c so the two EQ UIs match): boxed stock-font
 * soft labels in page 5 -- "SAV" over [A], "RCL" over [B] (always), "EDT" over [C] (only
 * in a submode); the active submode's box is inverted/highlighted. Top-right "MEM <n>"
 * (page 0, replacing the native span) shows the slot during SAV/RCL and curMem/'-' in edit.
 */

typedef volatile unsigned char vu8;

#define FB_BASE   0xFF24F6u
#define BLK       ((vu8 *)0xFF2B8Fu)     /* [0]=mode [1]=selBand */
#define MEMV      (*(vu8 *)0xFF2B93u)    /* MEM readout: slot 0..9, or 0xFF = '-' */
#define SMODE     (*(vu8 *)0xFF2B94u)    /* subMode: 0 edit / 1 SAV / 2 RCL */
#define BAND      ((vu8 *)0xFF2B9Eu)     /* 3 x {f0lo,f0hi,qi,gi} */
#define CHARMAP   ((const unsigned char *)0x5C42u)   /* ascii -> glyph index */
#define FONTBMP   ((const unsigned char *)0x5FE0u)   /* 6 bytes/glyph, 1 byte/col, LSB=top */

#define GLYPH_W   6                      /* 5px glyph + 1px gap */
#define L0_ROW    10                      /* line top rows (upper area, clear of bottom chrome) */
#define L1_ROW    20                      /* dropped 2px off the row-7 separator per HW feedback */
#define L2_ROW    30                      /* B3 spans rows 30..35, above page-5 chrome (40..47) */
#define X0        2                      /* left margin */
#define GAP       5                      /* inter-field gap (px) */

/* page-5 boxed soft-key labels (same geometry as the graphic panel) */
#define BOX_TOP   40
#define BOX_BOT   47
#define BOX_W     24
#define BPITCH    7                      /* bold-glyph cell pitch */
#define SAV_BOX   38                     /* "SAV" box left col (over [A]) */
#define RCL_BOX   70                     /* "RCL" box left col (over [B]) */
#define EDT_BOX  102                     /* "EDT" box left col (over [C]; submode only) */

/* top-right "MEM <n>" (replaces the native span); page-0 rows 1..6, stock font */
#define MEM_CLR_L 130
#define MEM_CLR_R 159
#define MEM_M0_X  131
#define MEM_E_X   137
#define MEM_M1_X  143
#define MEM_VAL_X 150

/* Q * 10 for the 7-value grid {0.5,0.7,1.0,1.4,2.0,2.8,4.0} */
static const unsigned char QTENTH[7] = { 5, 7, 10, 14, 20, 28, 40 };

static void setpx(int col, int row)
{
    vu8 *p = (vu8 *)(FB_BASE + (unsigned)(row >> 3) * 160u + (unsigned)col);
    *p |= (unsigned char)(1u << (row & 7));
}

static void clear_page(int page)
{
    vu8 *p = (vu8 *)(FB_BASE + (unsigned)page * 160u);
    int c;
    for (c = 0; c < 160; c++) p[c] = 0;
}

/* stock 5x6 glyph, read live from panel ROM */
static void sglyph(unsigned char ascii, int x, int toprow)
{
    const unsigned char *g = FONTBMP + (unsigned)CHARMAP[ascii] * 6u;
    int c, row;
    for (c = 0; c < 5; c++) {
        unsigned char bits = g[c];
        for (row = 0; row < 6; row++)
            if (bits & (1u << row)) setpx(x + c, toprow + row);
    }
}

/* BOLD stock glyph (6px wide): col = col OR col-1 (2px strokes), matches SPC [SPN] weight */
static void sglyph_bold(unsigned char ascii, int x, int toprow)
{
    const unsigned char *g = FONTBMP + (unsigned)CHARMAP[ascii] * 6u;
    int c, row;
    for (c = 0; c < 6; c++) {
        unsigned char bits = 0;
        if (c < 5) bits |= g[c];
        if (c > 0) bits |= g[c - 1];
        for (row = 0; row < 6; row++)
            if (bits & (1u << row)) setpx(x + c, toprow + row);
    }
}

/* 3-char bold label inside a solid box (top + left + right sides, open bottom) */
static void box_label(int left, unsigned char a, unsigned char b, unsigned char c)
{
    int i, row;
    for (i = 0; i < BOX_W; i++) setpx(left + i, BOX_TOP);
    for (row = BOX_TOP; row <= BOX_BOT; row++) { setpx(left, row); setpx(left + BOX_W - 1, row); }
    sglyph_bold(a, left + 2,              BOX_TOP + 1);
    sglyph_bold(b, left + 2 + BPITCH,     BOX_TOP + 1);
    sglyph_bold(c, left + 2 + 2 * BPITCH, BOX_TOP + 1);
}

/* invert a box region (XOR rows 40..47) -> highlights the active submode */
static void invert_box(int left)
{
    int i, row;
    for (i = 0; i < BOX_W; i++)
        for (row = BOX_TOP; row <= BOX_BOT; row++) {
            vu8 *p = (vu8 *)(FB_BASE + (unsigned)(row >> 3) * 160u + (unsigned)(left + i));
            *p ^= (unsigned char)(1u << (row & 7));
        }
}

/* unsigned decimal, no leading zeros (>=1 digit); returns the next x */
static int putdec(unsigned v, int x, int toprow)
{
    char t[6]; int m = 0;
    if (v == 0) t[m++] = '0';
    else while (v) { t[m++] = (char)('0' + v % 10); v /= 10; }
    while (m) { sglyph((unsigned char)t[--m], x, toprow); x += GLYPH_W; }
    return x;
}

static void render_line(int idx, int toprow, int sel)
{
    unsigned f0;
    int qt, d10, ai, x = X0;

    /* >B1  (selected band marked with '>') */
    sglyph(sel ? '>' : ' ', x, toprow);           x += GLYPH_W;
    sglyph('B', x, toprow);                        x += GLYPH_W;
    sglyph((unsigned char)('1' + idx), x, toprow); x += GLYPH_W;
    x += GAP;

    /* f0=NNNN (Hz) */
    sglyph('f', x, toprow);                        x += GLYPH_W;
    sglyph('0', x, toprow);                        x += GLYPH_W;
    sglyph('=', x, toprow);                        x += GLYPH_W;
    f0 = (unsigned)BAND[idx * 4] | ((unsigned)BAND[idx * 4 + 1] << 8);
    x = putdec(f0, x, toprow);
    x += GAP;

    /* Q=Q.Q */
    qt = QTENTH[BAND[idx * 4 + 2] <= 6 ? BAND[idx * 4 + 2] : 6];
    sglyph('Q', x, toprow);                        x += GLYPH_W;
    sglyph('=', x, toprow);                        x += GLYPH_W;
    x = putdec((unsigned)(qt / 10), x, toprow);
    sglyph('.', x, toprow);                        x += GLYPH_W;
    x = putdec((unsigned)(qt % 10), x, toprow);
    x += GAP;

    /* g=±NN.N  (gain dB = -20 + 0.5*gi -> tenths d10 = 5*gi - 200) */
    sglyph('g', x, toprow);                        x += GLYPH_W;
    sglyph('=', x, toprow);                        x += GLYPH_W;
    d10 = 5 * (int)BAND[idx * 4 + 3] - 200;
    if (d10 < 0) { sglyph('-', x, toprow); ai = -d10; }
    else         { sglyph('+', x, toprow); ai =  d10; }
    x += GLYPH_W;
    x = putdec((unsigned)(ai / 10), x, toprow);
    sglyph('.', x, toprow);                        x += GLYPH_W;
    x = putdec((unsigned)(ai % 10), x, toprow);
}

/* page-5 soft-key boxes + top-right MEM readout (mirrors the graphic panel) */
static void render_chrome(void)
{
    unsigned char sm = SMODE;
    unsigned char s;
    vu8 *p0 = (vu8 *)FB_BASE;
    int cc;

    /* "SAV" over [A], "RCL" over [B] (always); active submode inverted; "EDT" over
     * [C] only while in a submode (tells the user [C] returns to edit). */
    box_label(SAV_BOX, 'S', 'A', 'V');
    box_label(RCL_BOX, 'R', 'C', 'L');
    if (sm == 1)      invert_box(SAV_BOX);
    else if (sm == 2) invert_box(RCL_BOX);
    if (sm != 0)      box_label(EDT_BOX, 'E', 'D', 'T');

    /* top-right "MEM <n>": clear the native span text (rows 0..6, keep the row-7
     * separator line) and draw MEM + slot/'-'. */
    for (cc = MEM_CLR_L; cc <= MEM_CLR_R; cc++) p0[cc] &= 0x80;
    s = MEMV;
    sglyph('M', MEM_M0_X, 1);
    sglyph('E', MEM_E_X,  1);
    sglyph('M', MEM_M1_X, 1);
    sglyph(s <= 9 ? (unsigned char)('0' + s) : (unsigned char)'-', MEM_VAL_X, 1);
}

void peq_render(void)
{
    int sel = BLK[1];
    /* clear the whole overlay band (pages 1-5, rows 8-47) so no native SCP
     * spectrum/chrome shows through; page 0 (top freq/header) left to stock. */
    clear_page(1); clear_page(2); clear_page(3); clear_page(4); clear_page(5);
    render_line(0, L0_ROW, sel == 0);
    render_line(1, L1_ROW, sel == 1);
    render_line(2, L2_ROW, sel == 2);
    render_chrome();
}
