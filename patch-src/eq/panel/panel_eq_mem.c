/* panel_eq_mem.c — PANEL RENDERER for the on-radio graphic-EQ UI (3C-3 presets).
 *
 * Extends panel_eq_spike.c: the top-right "MEM <n>" readout now shows the live slot
 * (block[4], 0xFF2B93: 0..9, or '-' in edit), and the active SAV/RCL box (block[5],
 * 0xFF2B94: 1=SAV, 2=RCL) is inverted/highlighted during a save/recall submode.
 *
 * Driven by the scope block MAIN fills over SSI (mode-3 sentinel). Installed by
 * overwriting the SCP 151-bar draw loop at 0x43ec with jmp @0x0C800; the hook
 * (panel_eq_spike_hook.s) gates on 0xFF2B8F[0]==3, calls eq_render(), then rejoins
 * the stock tail at 0x4644 — which skips the carrier-cursor + end-label draw and
 * runs only 0x34c6 + the LCD flush/watchdog (0x5a72) + rts. We clear pages 1-5 and
 * draw the whole EQ field ourselves, so the native spectrum chrome is gone.
 *
 * Framebuffer (confirmed on HW): base 0xFF24F6, 6 pages x 160 cols; byte(page P,
 * col C) = 0xFF24F6 + P*160 + C; bit b = pixel row P*8+b, LSB = top. Page bases:
 * p0 0xFF24F6 (rows 0-7), p1 0xFF2596 (8-15), p2 0xFF2636 (16-23), p3 0xFF26D6
 * (24-31), p4 0xFF2776 (32-39), p5 0xFF2816 (40-47).
 *
 * SPC-MATCHED CHROME (this revision):
 *   - solid rectangular FRAME around the graph (rows 8..39, cols 0..159), like SPC.
 *   - 12 dotted vertical FREQUENCY lines on the log band axis at 100,200,...,1000,
 *     2000,3000 Hz (behind the bars).
 *   - solid 0-dB center baseline (row 24) + two dotted horizontal lines halfway
 *     up/down at +16 dB (row 16) and -16 dB (row 32).
 *   - "SAV" / "RCL" soft-key labels drawn in the STOCK panel font (5x6, read live
 *     from panel ROM: char map 0x5C42 -> glyph idx -> bitmap 0x5FE0, 6 bytes/glyph,
 *     one byte per column, LSB=top) inside a solid box, matching SPC's [SPN] labels.
 *   - "100Hz" (left) / "3600Hz" (right) corner labels kept in the small 3x5 font.
 *   - the native scope's page-0 row-7 underline (the solid line above the frame) is
 *     erased, so the frame (row 8) is the only top border.
 *   - top-right span "100k" (drawn into page 0 by the native scope setup BEFORE our
 *     hook) is erased and replaced with "MEM <slot>" in the stock font, in place. The
 *     slot shows '-' when the on-screen EQ is not from a saved memory (literal for
 *     now; MAIN will drive it to '0'..'9' later).
 *
 * LAYOUT: 16 bars x 8px wide + 2px gap = 10px pitch; block = cols 1..158. Center
 * 0-dB line at ROW 24; boost fills up toward row 9, cut down toward row 39;
 * +/-15 rows ~ +/-31.75 dB.
 *
 * SELECTED BAND: solid vertical cursor line through the bar area (rows 8-39) at the
 * band's center column, with 3px end-caps.
 *
 * Live data: 0xFF2B8F[0]=mode (gated to 3), [1]=selBand, +15=0xFF2B9E = 16 signed
 * int8 gain codes (quarter-dB, +/-127). h = gain>>3 (arith), clamp +/-15.
 */

typedef volatile unsigned char vu8;

#define FB_BASE   0xFF24F6u
#define CENTER    24          /* 0-dB row */
#define NBANDS    16
#define BARW      8           /* bar width in px  */
#define PITCH     10          /* 8px bar + 2px gap */
#define COL0      1           /* left edge of first bar (block fills 1..158) */
#define BAR_TOP   8
#define BAR_BOT   39
#define FR_TOP    8           /* frame: top edge row */
#define FR_BOT    39          /* frame: bottom edge row (page-5 rows 40..47 = labels) */
#define FR_L      0           /* frame: left edge col */
#define FR_R      159         /* frame: right edge col */
#define DB_HI     16          /* +16 dB dotted line row (halfway up) */
#define DB_LO     32          /* -16 dB dotted line row (halfway down) */
#define LBL_TOP   43          /* top row of the small 3x5 corner labels (rows 43-47) */
#define CPITCH    4           /* small-glyph cell pitch (3px glyph + 1px gap) */
#define F_LO_X    2           /* "100Hz" start col (left end) */
#define F_HI_X    134         /* "3600Hz" start col (right end) */

/* stock-font boxed soft labels (over the [A] and [B] keys); BOLD glyphs (2px strokes),
 * matching the scope's [SPN]/[SWP] labels. */
#define BOX_TOP   40          /* page-5 top row */
#define BOX_BOT   47          /* page-5 bottom row */
#define BOX_W     24          /* 1px border + 1px pad + 3*7-1 bold glyphs + 1px pad + 1px border */
#define BPITCH    7           /* bold-glyph cell pitch (6px bold glyph + 1px gap) */
#define SAV_BOX   38          /* "SAV" box left col  (over [A]) */
#define RCL_BOX   70          /* "RCL" box left col  (centered ~col80, over [B]) */
#define EDT_BOX  102          /* "EDT" box left col  (over [C]; same 32px pitch as A->B).
                               * Only drawn while in a submode: tells the user [C] = back
                               * to edit. ⚠ col is a best guess for [C]'s position; nudge
                               * on HW. 102..125 is clear of the MEM span (>=130). */

/* top-right "MEM <n>" (replaces native "100k" span); page-0 rows 1..6, stock font.
 * Native span is at X=131 so cols 130..159 are clear of the frequency -> safe band.
 * Slot char is '-' when the on-screen EQ is NOT from a saved memory (the current case);
 * MAIN will drive it to '0'..'9' later. Literal '-' for now. */
#define MEM_CLR_L 130         /* erase page-0 span band cols 130..159 (all rows) */
#define MEM_CLR_R 159
#define MEM_M0_X  131         /* "MEM <n>" glyph columns (tweakable) */
#define MEM_E_X   137
#define MEM_M1_X  143
#define MEM_VAL_X 150         /* slot number / '-' (driven live from BLK_MEM) */

#define BLK_MODE  ((vu8 *)0xFF2B8Fu)   /* [0]=mode  [1]=selBand */
#define BLK_GAIN  ((vu8 *)0xFF2B9Eu)   /* block+15: 16 signed gain codes */
#define BLK_MEM   (*(vu8 *)0xFF2B93u)  /* [4]=MEM slot 0..9, or 0xFF = '-' (edit) */
#define BLK_SUB   (*(vu8 *)0xFF2B94u)  /* [5]=submode: 0 edit / 1 SAV / 2 RCL */

/* STOCK panel font in ROM (same glyphs SPC uses for [SPN]/[SWD]/[CV3]) */
#define CHARMAP   ((const unsigned char *)0x5C42u)   /* ascii -> glyph index */
#define FONTBMP   ((const unsigned char *)0x5FE0u)   /* 6 bytes/glyph, 1 byte/col, LSB=top */

/* vertical frequency-grid columns: 100,200,300,400,500,600,700,800,900,1000,2000,3000 Hz
 * on the 16-band log axis (band center col ~= 4.5 + 10*ln(F/100)/ln(36^(1/15))). */
static const unsigned char GRIDCOL[12] =
    { 4, 34, 50, 63, 72, 79, 86, 92, 96, 101, 130, 147 };

/* 3x5 glyphs for the small corner labels; each row's low 3 bits = columns (bit2=left). */
static const unsigned char G_0[5] = {7,5,5,5,7};
static const unsigned char G_1[5] = {2,6,2,2,7};
static const unsigned char G_3[5] = {7,1,7,1,7};
static const unsigned char G_6[5] = {7,4,7,5,7};
static const unsigned char G_H[5] = {5,5,7,5,5};
static const unsigned char G_Z[5] = {7,1,2,4,7};   /* "z" */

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

/* small 3x5 glyph (corner Hz labels) */
static void glyph(const unsigned char *g, int x)
{
    int r, c;
    for (r = 0; r < 5; r++)
        for (c = 0; c < 3; c++)
            if (g[r] & (1u << (2 - c))) setpx(x + c, LBL_TOP + r);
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

/* BOLD stock glyph (6px wide): each output column = col OR col-1 (horizontal embolden,
 * 2px strokes) -- matches the scope's [SPN]/[SWP] label weight. */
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

/* 3-char stock-font label inside a solid box (SPC [SPN]-style) */
static void box_label(int left, unsigned char a, unsigned char b, unsigned char c)
{
    int i, row;
    /* SPC-style: three sides only (top + left + right), open bottom */
    for (i = 0; i < BOX_W; i++) setpx(left + i, BOX_TOP);
    for (row = BOX_TOP; row <= BOX_BOT; row++) { setpx(left, row); setpx(left + BOX_W - 1, row); }
    sglyph_bold(a, left + 2,              BOX_TOP + 1);   /* font rows 41..46 */
    sglyph_bold(b, left + 2 + BPITCH,     BOX_TOP + 1);
    sglyph_bold(c, left + 2 + 2 * BPITCH, BOX_TOP + 1);
}

/* invert a box region (XOR all pixels rows 40..47) -> highlights the active submode:
 * border becomes gaps, interior fills solid, the bold label reads as dark holes. */
static void invert_box(int left)
{
    int i, row;
    for (i = 0; i < BOX_W; i++)
        for (row = BOX_TOP; row <= BOX_BOT; row++) {
            vu8 *p = (vu8 *)(FB_BASE + (unsigned)(row >> 3) * 160u
                             + (unsigned)(left + i));
            *p ^= (unsigned char)(1u << (row & 7));
        }
}

void eq_render(void)
{
    int b, c, row, col0, h;
    unsigned gi;

    clear_page(1); clear_page(2); clear_page(3); clear_page(4); clear_page(5);

    /* solid frame around the graph (SPC-style) */
    for (c = FR_L; c <= FR_R; c++) { setpx(c, FR_TOP); setpx(c, FR_BOT); }
    for (row = FR_TOP; row <= FR_BOT; row++) { setpx(FR_L, row); setpx(FR_R, row); }

    /* log frequency grid: dotted vertical lines through the bar area (behind bars) */
    for (gi = 0; gi < 12; gi++)
        for (row = BAR_TOP; row <= BAR_BOT; row += 2)
            setpx(GRIDCOL[gi], row);

    /* dotted horizontal reference lines at +16 dB and -16 dB (halfway up/down) */
    for (c = COL0; c <= COL0 + (NBANDS - 1) * PITCH + (BARW - 1); c += 2) {
        setpx(c, DB_HI);
        setpx(c, DB_LO);
    }

    /* continuous 0-dB center baseline across the inset, through the gaps */
    for (c = COL0; c <= COL0 + (NBANDS - 1) * PITCH + (BARW - 1); c++)
        setpx(c, CENTER);

    /* 16 bipolar bars from live gain codes: h = gain>>3, clamp +/-15 */
    for (b = 0; b < NBANDS; b++) {
        col0 = COL0 + b * PITCH;
        h = (int)((signed char)BLK_GAIN[b]) >> 3;
        if (h > 15) h = 15; else if (h < -15) h = -15;
        for (c = 0; c < BARW; c++) {
            if (h > 0) {
                for (row = CENTER - h; row < CENTER; row++) setpx(col0 + c, row);
            } else if (h < 0) {
                for (row = CENTER + 1; row <= CENTER - h; row++) setpx(col0 + c, row);
            }
        }
    }

    /* bottom corner labels: "100Hz" (left) and "3600Hz" (right), small 3x5 font */
    glyph(G_1, F_LO_X);      glyph(G_0, F_LO_X + CPITCH);   glyph(G_0, F_LO_X + 2*CPITCH);
    glyph(G_H, F_LO_X + 3*CPITCH); glyph(G_Z, F_LO_X + 4*CPITCH);
    glyph(G_3, F_HI_X);      glyph(G_6, F_HI_X + CPITCH);   glyph(G_0, F_HI_X + 2*CPITCH);
    glyph(G_0, F_HI_X + 3*CPITCH); glyph(G_H, F_HI_X + 4*CPITCH); glyph(G_Z, F_HI_X + 5*CPITCH);

    /* soft-key labels in the STOCK font + box: "SAV" over [A], "RCL" over [B].
     * The active submode's box is inverted (highlighted) so it's obvious which op a
     * MULTI-press will perform. */
    box_label(SAV_BOX, 'S', 'A', 'V');
    box_label(RCL_BOX, 'R', 'C', 'L');
    {
        unsigned char sm = BLK_SUB;
        if (sm == 1) invert_box(SAV_BOX);
        else if (sm == 2) invert_box(RCL_BOX);
        /* in a submode, label [C] as "EDT" so the user knows it returns to edit */
        if (sm != 0) box_label(EDT_BOX, 'E', 'D', 'T');
    }

    /* top row: remove the native page-0 row-7 underline (the solid line above the
     * frame), erase the native "100k" span, and draw "MEM <slot>". */
    {
        vu8 *p0 = (vu8 *)FB_BASE;
        int cc;
        for (cc = 0; cc < 160; cc++) p0[cc] &= 0x7F;            /* drop row-7 line */
        for (cc = MEM_CLR_L; cc <= MEM_CLR_R; cc++) p0[cc] = 0; /* erase "100k" */
        unsigned char s = BLK_MEM;
        sglyph('M', MEM_M0_X, 1);
        sglyph('E', MEM_E_X,  1);
        sglyph('M', MEM_M1_X, 1);
        sglyph(s <= 9 ? (unsigned char)('0' + s) : (unsigned char)'-', MEM_VAL_X, 1);
    }

    /* selected-band cursor: solid vertical line + end-caps (drawn on top) */
    {
        int mcol = COL0 + (BLK_MODE[1] & 0x0F) * PITCH + (BARW / 2);
        for (row = BAR_TOP; row <= BAR_BOT; row++) setpx(mcol, row);
        setpx(mcol - 1, BAR_TOP); setpx(mcol + 1, BAR_TOP);
        setpx(mcol - 1, BAR_BOT); setpx(mcol + 1, BAR_BOT);
    }
}
