#include "screen.h"

#include <stdlib.h>
#include <string.h>

static uint32_t decode_utf8(const char **p, uint8_t *out_len) {
    const unsigned char *s = (const unsigned char *)(*p);
    if (*s == 0) { *out_len = 0; return 0; }
    if (*s < 0x80) { *p += 1; *out_len = 1; return *s; }
    uint32_t cp = 0;
    int extra = 0;
    if ((*s & 0xe0) == 0xc0)      { cp = *s & 0x1f; extra = 1; }
    else if ((*s & 0xf0) == 0xe0) { cp = *s & 0x0f; extra = 2; }
    else if ((*s & 0xf8) == 0xf0) { cp = *s & 0x07; extra = 3; }
    else { *p += 1; *out_len = 1; return 0xfffd; }

    const char *start = *p;
    *p += 1;
    for (int i = 0; i < extra; i++) {
        if (((unsigned char)**p & 0xc0) != 0x80) {
            *out_len = (uint8_t)(*p - start);
            return 0xfffd;
        }
        cp = (cp << 6) | ((unsigned char)**p & 0x3f);
        *p += 1;
    }
    *out_len = (uint8_t)(*p - start);
    return cp;
}

/* Recognizes Unicode non-spacing combining marks (including all blocks used by
 * Kitty's Unicode Placeholder diacritics table for rows/cols 0..296). */
static bool is_combining_mark(uint32_t cp) {
    if (cp < 0x0300) return false;
    return (cp >= 0x0300 && cp <= 0x036f) ||
           (cp >= 0x0483 && cp <= 0x0489) ||
           (cp >= 0x0591 && cp <= 0x05bd) || cp == 0x05bf ||
           (cp >= 0x05c1 && cp <= 0x05c2) || (cp >= 0x05c4 && cp <= 0x05c5) || cp == 0x05c7 ||
           (cp >= 0x0610 && cp <= 0x061a) || (cp >= 0x064b && cp <= 0x065f) || cp == 0x0670 ||
           (cp >= 0x06d6 && cp <= 0x06dc) || (cp >= 0x06df && cp <= 0x06e4) ||
           (cp >= 0x06e7 && cp <= 0x06e8) || (cp >= 0x06ea && cp <= 0x06ed) ||
           cp == 0x0711 || (cp >= 0x0730 && cp <= 0x074a) ||
           (cp >= 0x07a6 && cp <= 0x07b0) || (cp >= 0x07eb && cp <= 0x07f3) ||
           (cp >= 0x0816 && cp <= 0x082d) || (cp >= 0x0859 && cp <= 0x085b) ||
           (cp >= 0x0900 && cp <= 0x0902) || cp == 0x093c ||
           (cp >= 0x0941 && cp <= 0x0948) || cp == 0x094d || (cp >= 0x0951 && cp <= 0x0957) ||
           (cp >= 0x0962 && cp <= 0x0963) || (cp >= 0x0981 && cp <= 0x0981) ||
           cp == 0x09bc || (cp >= 0x09c1 && cp <= 0x09c4) || cp == 0x09cd ||
           (cp >= 0x09e2 && cp <= 0x09e3) || (cp >= 0x0a01 && cp <= 0x0a02) ||
           cp == 0x0a3c || (cp >= 0x0a41 && cp <= 0x0a4d) || (cp >= 0x0a70 && cp <= 0x0a75) ||
           (cp >= 0x0b01 && cp <= 0x0e4e && ((cp >= 0x0e31 && cp <= 0x0e3a) || (cp >= 0x0e47 && cp <= 0x0e4e))) ||
           (cp >= 0x0f18 && cp <= 0x0f19) || (cp >= 0x0f35 && cp <= 0x0f39) ||
           (cp >= 0x0f71 && cp <= 0x0f84) || (cp >= 0x0f86 && cp <= 0x0f87) ||
           (cp >= 0x102d && cp <= 0x1030) || (cp >= 0x1032 && cp <= 0x1037) ||
           (cp >= 0x135d && cp <= 0x135f) || (cp >= 0x1712 && cp <= 0x1714) ||
           (cp >= 0x1732 && cp <= 0x1734) || (cp >= 0x1752 && cp <= 0x1753) ||
           (cp >= 0x1772 && cp <= 0x1773) || (cp >= 0x17b4 && cp <= 0x17d3) ||
           (cp >= 0x180b && cp <= 0x180d) || cp == 0x18a9 ||
           (cp >= 0x1920 && cp <= 0x1928) || (cp >= 0x1932 && cp <= 0x193b) ||
           (cp >= 0x1a17 && cp <= 0x1a1b) || (cp >= 0x1a56 && cp <= 0x1a7f) ||
           (cp >= 0x1ab0 && cp <= 0x1aff) || (cp >= 0x1dc0 && cp <= 0x1dff) ||
           (cp >= 0x20d0 && cp <= 0x20ff) || (cp >= 0x2cef && cp <= 0x2cf1) ||
           (cp >= 0x2de0 && cp <= 0x2dff) || (cp >= 0x302a && cp <= 0x302d) ||
           (cp >= 0x3099 && cp <= 0x309a) || (cp >= 0xa66f && cp <= 0xa67f) ||
           (cp >= 0xa69e && cp <= 0xa69f) || (cp >= 0xa6f0 && cp <= 0xa6f1) ||
           (cp >= 0xa802 && cp <= 0xa826 && (cp == 0xa802 || cp == 0xa806 || cp == 0xa80b || cp == 0xa825 || cp == 0xa826)) ||
           (cp >= 0xfe00 && cp <= 0xfe0f) || (cp >= 0xfe20 && cp <= 0xfe2f) ||
           (cp >= 0x1d167 && cp <= 0x1d18b) || (cp >= 0x1d1aa && cp <= 0x1d1ad);
}

static uint8_t codepoint_width(uint32_t cp) {
    if (cp == 0 || cp < 0x20 || (cp >= 0x7f && cp < 0xa0)) return 0;
    if (is_combining_mark(cp)) return 0;
    /* CJK & fullwidth emoji */
    if ((cp >= 0x1100 && cp <= 0x115f) ||
        (cp >= 0x2e80 && cp <= 0xa4cf) ||
        (cp >= 0xac00 && cp <= 0xd7a3) ||
        (cp >= 0xf900 && cp <= 0xfaff) ||
        (cp >= 0xfe10 && cp <= 0xfe6f) ||
        (cp >= 0xff01 && cp <= 0xff60) ||
        (cp >= 0x1f300 && cp <= 0x1faff)) {
        return 2;
    }
    /* Powerline, box drawing, Nerd Font PUA, Kitty placeholder U+10EEEE -> 1 cell */
    return 1;
}

static Cell make_blank_cell(CellStyle st) {
    Cell c;
    memset(&c, 0, sizeof(c));
    c.utf8[0] = ' ';
    c.utf8_len = 1;
    c.width = 1;
    c.fg = st.fg;
    c.bg = st.bg;
    c.ul = st.ul;
    c.fg_256 = st.fg_256;
    c.bg_256 = st.bg_256;
    c.ul_256 = st.ul_256;
    c.fg_ansi = st.fg_ansi;
    c.bg_ansi = st.bg_ansi;
    c.attrs = st.attrs;
    return c;
}

static bool rgb_eq(Rgb a, Rgb b) {
    if (a.valid != b.valid) return false;
    if (!a.valid) return true;
    return a.r == b.r && a.g == b.g && a.b == b.b;
}

static bool cell_style_eq(const Cell *a, const Cell *b) {
    return a->attrs == b->attrs &&
           a->fg_ansi == b->fg_ansi &&
           a->bg_ansi == b->bg_ansi &&
           a->fg_256 == b->fg_256 &&
           a->bg_256 == b->bg_256 &&
           a->ul_256 == b->ul_256 &&
           rgb_eq(a->fg, b->fg) &&
           rgb_eq(a->bg, b->bg) &&
           rgb_eq(a->ul, b->ul);
}

static bool cell_eq(const Cell *a, const Cell *b) {
    if (a->width != b->width || a->utf8_len != b->utf8_len) return false;
    if (!cell_style_eq(a, b)) return false;
    return memcmp(a->utf8, b->utf8, a->utf8_len) == 0;
}

void screen_init(Screen *sc) {
    memset(sc, 0, sizeof(*sc));
    sc->force_full = true;
}

void screen_free(Screen *sc) {
    free(sc->front);
    free(sc->back);
    memset(sc, 0, sizeof(*sc));
}

void screen_resize(Screen *sc, int cols, int rows) {
    if (cols < 1) cols = 1;
    if (rows < 1) rows = 1;
    if (sc->cols == cols && sc->rows == rows && sc->front && sc->back) return;

    size_t n = (size_t)cols * (size_t)rows;
    free(sc->front);
    free(sc->back);
    sc->front = calloc(n, sizeof(Cell));
    sc->back  = calloc(n, sizeof(Cell));
    if (!sc->front || !sc->back) abort();
    sc->cols = cols;
    sc->rows = rows;
    sc->force_full = true;
}

CellStyle style_default(void) {
    return (CellStyle){
        .fg = {0}, .bg = {0}, .ul = {0},
        .fg_256 = -1, .bg_256 = -1, .ul_256 = -1,
        .fg_ansi = 39, .bg_ansi = 49,
        .attrs = ATTR_NONE
    };
}

CellStyle style_make(const Theme *t, Rgb fg, int fg_ansi, Rgb bg, int bg_ansi, uint8_t attrs) {
    CellStyle st = style_default();
    if (t && t->truecolor && fg.valid) st.fg = fg;
    else st.fg_ansi = (int8_t)(fg_ansi ? fg_ansi : 39);
    if (t && t->truecolor && bg.valid) st.bg = bg;
    else st.bg_ansi = (int8_t)(bg_ansi ? bg_ansi : 49);
    st.attrs = attrs;
    return st;
}

void screen_clear(Screen *sc, CellStyle fill_style) {
    if (!sc->back) return;
    Cell blank = make_blank_cell(fill_style);
    size_t n = (size_t)sc->cols * (size_t)sc->rows;
    for (size_t i = 0; i < n; i++) sc->back[i] = blank;
}

void screen_set_cell(Screen *sc, int x, int y, const char *utf8, uint8_t len, uint8_t width, CellStyle st) {
    if (!sc->back || x < 1 || y < 1 || x > sc->cols || y > sc->rows) return;
    if (len == 0 || len >= CELL_UTF8_CAP) return;

    int idx = (y - 1) * sc->cols + (x - 1);
    if (sc->back[idx].width == 0 && x > 1) {
        sc->back[idx - 1] = make_blank_cell(st);
    }
    if (sc->back[idx].width == 2 && width == 1 && x < sc->cols) {
        sc->back[idx + 1] = make_blank_cell(st);
    }

    Cell c;
    memset(&c, 0, sizeof(c));
    memcpy(c.utf8, utf8, len);
    c.utf8_len = len;
    c.width = width;
    c.fg = st.fg;
    c.bg = st.bg;
    c.ul = st.ul;
    c.fg_256 = st.fg_256;
    c.bg_256 = st.bg_256;
    c.ul_256 = st.ul_256;
    c.fg_ansi = st.fg_ansi;
    c.bg_ansi = st.bg_ansi;
    c.attrs = st.attrs;
    sc->back[idx] = c;

    if (width == 2 && x < sc->cols) {
        Cell cont = c;
        cont.utf8[0] = '\0';
        cont.utf8_len = 0;
        cont.width = 0;
        sc->back[idx + 1] = cont;
    }
}

void screen_append_combining(Screen *sc, int x, int y, const char *utf8, uint8_t len) {
    if (!sc->back || x < 1 || y < 1 || x > sc->cols || y > sc->rows || len == 0) return;
    int idx = (y - 1) * sc->cols + (x - 1);
    if (sc->back[idx].width == 0 && x > 1) idx--;
    Cell *c = &sc->back[idx];
    if ((size_t)c->utf8_len + (size_t)len < CELL_UTF8_CAP) {
        memcpy(c->utf8 + c->utf8_len, utf8, len);
        c->utf8_len = (uint8_t)(c->utf8_len + len);
    }
}

void screen_fill_rect(Screen *sc, int x, int y, int w, int h, CellStyle st) {
    if (!sc->back || w <= 0 || h <= 0) return;
    int x0 = x < 1 ? 1 : x;
    int y0 = y < 1 ? 1 : y;
    int x1 = (x + w - 1) > sc->cols ? sc->cols : (x + w - 1);
    int y1 = (y + h - 1) > sc->rows ? sc->rows : (y + h - 1);
    Cell blank = make_blank_cell(st);
    for (int row = y0; row <= y1; row++) {
        Cell *line = &sc->back[(row - 1) * sc->cols];
        for (int col = x0; col <= x1; col++) {
            line[col - 1] = blank;
        }
    }
}

int screen_put_str(Screen *sc, int x, int y, int max_w, const char *s, CellStyle st) {
    if (!sc->back || !s || y < 1 || y > sc->rows || max_w <= 0) return 0;
    int used = 0;
    const char *p = s;
    while (*p && used < max_w) {
        const char *start = p;
        uint8_t clen = 0;
        uint32_t cp = decode_utf8(&p, &clen);
        uint8_t cw = codepoint_width(cp);
        if (cw == 0) {
            if (is_combining_mark(cp) && used > 0) {
                screen_append_combining(sc, x + used - 1, y, start, clen);
            }
            continue;
        }
        if (used + cw > max_w) break;
        if (x + used >= 1 && x + used <= sc->cols) {
            screen_set_cell(sc, x + used, y, start, clen, cw, st);
        }
        used += cw;
    }
    return used;
}

void screen_hline(Screen *sc, int x, int y, int len, const char *glyph, CellStyle st) {
    if (!glyph || len <= 0 || y < 1 || y > sc->rows) return;
    uint8_t glen = (uint8_t)strlen(glyph);
    for (int i = 0; i < len; i++) {
        screen_set_cell(sc, x + i, y, glyph, glen, 1, st);
    }
}

void screen_vline(Screen *sc, int x, int y, int len, const char *glyph, CellStyle st) {
    if (!glyph || len <= 0 || x < 1 || x > sc->cols) return;
    uint8_t glen = (uint8_t)strlen(glyph);
    for (int i = 0; i < len; i++) {
        screen_set_cell(sc, x, y + i, glyph, glen, 1, st);
    }
}

void screen_box(Screen *sc, int x, int y, int w, int h, CellStyle border_st, CellStyle fill_st, bool fill_interior) {
    if (w < 2 || h < 2) return;
    if (fill_interior && w > 2 && h > 2) {
        screen_fill_rect(sc, x + 1, y + 1, w - 2, h - 2, fill_st);
    }
    screen_set_cell(sc, x, y, "╭", 3, 1, border_st);
    screen_hline(sc, x + 1, y, w - 2, "─", border_st);
    screen_set_cell(sc, x + w - 1, y, "╮", 3, 1, border_st);

    screen_vline(sc, x, y + 1, h - 2, "│", border_st);
    screen_vline(sc, x + w - 1, y + 1, h - 2, "│", border_st);

    screen_set_cell(sc, x, y + h - 1, "╰", 3, 1, border_st);
    screen_hline(sc, x + 1, y + h - 1, w - 2, "─", border_st);
    screen_set_cell(sc, x + w - 1, y + h - 1, "╯", 3, 1, border_st);
}

/* Parses both semicolon (38;5;N / 38;2;R;G;B) and ISO colon (38:5:N / 38:2::R:G:B) SGR sequences.
 * Preserves exact 256-color indices (essential for Kitty Unicode Placeholder image IDs!). */
static void apply_sgr_params(const char *seq, size_t len, CellStyle *cur, CellStyle base) {
    if (len == 0) { *cur = base; return; }

    int params[24];
    bool is_colon[24];
    int np = 0;
    size_t i = 0;
    while (i < len && np < 24) {
        int val = 0;
        bool has_digit = false;
        while (i < len && seq[i] >= '0' && seq[i] <= '9') {
            val = val * 10 + (seq[i++] - '0');
            has_digit = true;
        }
        params[np] = has_digit ? val : 0;
        is_colon[np] = (i < len && seq[i] == ':');
        np++;
        if (i < len && (seq[i] == ';' || seq[i] == ':')) i++;
    }

    for (int k = 0; k < np; k++) {
        int p = params[k];
        if (p == 0) {
            *cur = base;
        } else if (p == 1) { cur->attrs |= ATTR_BOLD; }
        else if (p == 2)   { cur->attrs |= ATTR_DIM; }
        else if (p == 3)   { cur->attrs |= ATTR_ITALIC; }
        else if (p == 4)   { cur->attrs |= ATTR_UNDERLINE; }
        else if (p == 7)   { cur->attrs |= ATTR_REVERSE; }
        else if (p == 22)  { cur->attrs &= (uint8_t)~(ATTR_BOLD | ATTR_DIM); }
        else if (p == 23)  { cur->attrs &= (uint8_t)~ATTR_ITALIC; }
        else if (p == 24)  { cur->attrs &= (uint8_t)~ATTR_UNDERLINE; }
        else if (p == 27)  { cur->attrs &= (uint8_t)~ATTR_REVERSE; }
        else if (p == 39)  { cur->fg = base.fg; cur->fg_256 = base.fg_256; cur->fg_ansi = base.fg_ansi; }
        else if (p == 49)  { cur->bg = base.bg; cur->bg_256 = base.bg_256; cur->bg_ansi = base.bg_ansi; }
        else if (p == 59)  { cur->ul = base.ul; cur->ul_256 = base.ul_256; }
        else if ((p >= 30 && p <= 37) || (p >= 90 && p <= 97)) {
            cur->fg.valid = false; cur->fg_256 = -1; cur->fg_ansi = (int8_t)p;
        } else if ((p >= 40 && p <= 47) || (p >= 100 && p <= 107)) {
            cur->bg.valid = false; cur->bg_256 = -1; cur->bg_ansi = (int8_t)p;
        } else if ((p == 38 || p == 48 || p == 58) && k + 1 < np) {
            bool colon_fmt = is_colon[k];
            int mode = params[k + 1];
            if (mode == 5 && k + 2 < np) {
                int16_t idx = (int16_t)params[k + 2];
                if (p == 38)      { cur->fg.valid = false; cur->fg_256 = idx; }
                else if (p == 48) { cur->bg.valid = false; cur->bg_256 = idx; }
                else              { cur->ul.valid = false; cur->ul_256 = idx; }
                k += 2;
            } else if (mode == 2) {
                /* Colon form may have an optional colorspace slot: 38:2::R:G:B (6 params) or 38:2:R:G:B (5 params) */
                int off = (colon_fmt && k + 5 < np && is_colon[k + 2]) ? 3 : 2;
                if (k + off + 2 < np) {
                    Rgb c = { (uint8_t)params[k + off], (uint8_t)params[k + off + 1], (uint8_t)params[k + off + 2], true };
                    if (p == 38)      { cur->fg = c; cur->fg_256 = -1; }
                    else if (p == 48) { cur->bg = c; cur->bg_256 = -1; }
                    else              { cur->ul = c; cur->ul_256 = -1; }
                    k += off + 2;
                }
            }
        }
    }
}

void screen_scan_ansi_style(const char *s, CellStyle *cur, CellStyle base_st) {
    if (!s || !cur) return;
    const char *p = s;
    while (*p) {
        if (*p == '\x1b' && p[1] == '[') {
            p += 2;
            const char *body = p;
            while (*p && !(*p >= 0x40 && *p <= 0x7e)) p++;
            if (*p) {
                char fin = *p++;
                if (fin == 'm') {
                    apply_sgr_params(body, (size_t)((p - 1) - body), cur, base_st);
                }
            }
            continue;
        }
        p++;
    }
}

void screen_put_ansi_state(Screen *sc, int x, int y, int max_w, const char *s, CellStyle *cur, CellStyle base_st) {
    if (!sc->back || !s || !cur || y < 1 || y > sc->rows || max_w <= 0) return;
    int col = 0;
    const char *p = s;

    while (*p) {
        if (*p == '\x1b') {
            if (p[1] == '[') {
                p += 2;
                const char *body = p;
                while (*p && !(*p >= 0x40 && *p <= 0x7e)) p++;
                if (*p) {
                    char fin = *p++;
                    if (fin == 'm') {
                        apply_sgr_params(body, (size_t)((p - 1) - body), cur, base_st);
                    }
                }
                continue;
            }
            if (p[1] == ']') {
                p += 2;
                while (*p && *p != '\a' && !(*p == '\x1b' && p[1] == '\\')) p++;
                if (*p == '\a') p++;
                else if (*p == '\x1b' && p[1] == '\\') p += 2;
                continue;
            }
            p++;
            continue;
        }
        if (*p == '\r' || *p == '\n') break;
        if (*p == '\t') {
            if (col < max_w) {
                int sp = 4 - (col % 4);
                if (col + sp > max_w) sp = max_w - col;
                for (int i = 0; i < sp; i++) {
                    screen_set_cell(sc, x + col + i, y, " ", 1, 1, *cur);
                }
                col += sp;
            }
            p++;
            continue;
        }
        const char *start = p;
        uint8_t clen = 0;
        uint32_t cp = decode_utf8(&p, &clen);
        uint8_t cw = codepoint_width(cp);
        if (cw == 0) {
            if (is_combining_mark(cp) && col > 0 && col <= max_w) {
                screen_append_combining(sc, x + col - 1, y, start, clen);
            }
            continue;
        }
        if (col + cw <= max_w) {
            screen_set_cell(sc, x + col, y, start, clen, cw, *cur);
        }
        col += cw;
    }
}

void screen_put_ansi(Screen *sc, int x, int y, int max_w, const char *s, CellStyle base_st) {
    CellStyle cur = base_st;
    screen_put_ansi_state(sc, x, y, max_w, s, &cur, base_st);
}

static void emit_cell_style(StrBuf *sb, const Theme *t, const Cell *c) {
    sb_puts(sb, "\x1b[0");
    if (c->attrs & ATTR_BOLD)      sb_puts(sb, ";1");
    if (c->attrs & ATTR_DIM)       sb_puts(sb, ";2");
    if (c->attrs & ATTR_ITALIC)    sb_puts(sb, ";3");
    if (c->attrs & ATTR_UNDERLINE) sb_puts(sb, ";4");
    if (c->attrs & ATTR_REVERSE)   sb_puts(sb, ";7");

    /* Preserve exact 256-color indices (required for Kitty Unicode Placeholder image IDs) */
    if (c->fg_256 >= 0) {
        sb_printf(sb, ";38;5;%d", (int)c->fg_256);
    } else if (t && t->truecolor && c->fg.valid) {
        sb_printf(sb, ";38;2;%u;%u;%u", c->fg.r, c->fg.g, c->fg.b);
    } else if (c->fg_ansi && c->fg_ansi != 39) {
        sb_printf(sb, ";%d", c->fg_ansi);
    }

    if (c->bg_256 >= 0) {
        sb_printf(sb, ";48;5;%d", (int)c->bg_256);
    } else if (t && t->truecolor && c->bg.valid) {
        sb_printf(sb, ";48;2;%u;%u;%u", c->bg.r, c->bg.g, c->bg.b);
    } else if (c->bg_ansi && c->bg_ansi != 49) {
        sb_printf(sb, ";%d", c->bg_ansi);
    }

    if (c->ul_256 >= 0) {
        sb_printf(sb, ";58;5;%d", (int)c->ul_256);
    } else if (c->ul.valid) {
        sb_printf(sb, ";58;2;%u;%u;%u", c->ul.r, c->ul.g, c->ul.b);
    }
    sb_putc(sb, 'm');
}

int screen_present(Screen *sc, const Theme *t, StrBuf *sb) {
    if (!sc->back || !sc->front) return 0;
    sb_clear(sb);

    int changed = 0;
    int cur_row = -1, cur_col = -1;
    bool have_style = false;
    Cell last_style;
    memset(&last_style, 0, sizeof(last_style));

    for (int r = 0; r < sc->rows; r++) {
        for (int c = 0; c < sc->cols; c++) {
            int idx = r * sc->cols + c;
            const Cell *nb = &sc->back[idx];
            const Cell *nf = &sc->front[idx];

            if (!sc->force_full && cell_eq(nb, nf)) continue;

            if (nb->width == 0) {
                sc->front[idx] = *nb;
                continue;
            }

            if (cur_row != r + 1 || cur_col != c + 1) {
                sb_move(sb, r + 1, c + 1);
                cur_row = r + 1;
                cur_col = c + 1;
            }
            if (!have_style || !cell_style_eq(nb, &last_style)) {
                emit_cell_style(sb, t, nb);
                last_style = *nb;
                have_style = true;
            }

            sb_append(sb, nb->utf8, nb->utf8_len);
            cur_col += nb->width;
            sc->front[idx] = *nb;
            changed++;
        }
    }

    if (changed > 0) {
        sb_reset(sb);
    }
    sc->force_full = false;
    return changed;
}
