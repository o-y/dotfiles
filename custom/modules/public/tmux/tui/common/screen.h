#ifndef TMUX_TUI_SCREEN_H
#define TMUX_TUI_SCREEN_H

#include "strbuf.h"
#include "theme.h"
#include <stdbool.h>
#include <stdint.h>

enum {
    ATTR_NONE      = 0,
    ATTR_BOLD      = 1 << 0,
    ATTR_DIM       = 1 << 1,
    ATTR_ITALIC    = 1 << 2,
    ATTR_UNDERLINE = 1 << 3,
    ATTR_REVERSE   = 1 << 4
};

/* Cell UTF-8 cluster buffer: holds base codepoint + combining diacritics (incl. Kitty U+10EEEE placeholders) */
#define CELL_UTF8_CAP 24

typedef struct {
    char    utf8[CELL_UTF8_CAP];
    uint8_t utf8_len;
    uint8_t width;      /* 1 = normal, 2 = wide head, 0 = wide continuation */
    Rgb     fg;         /* .valid == true -> 24-bit RGB */
    Rgb     bg;         /* .valid == true -> 24-bit RGB */
    Rgb     ul;         /* .valid == true -> 24-bit underline RGB (Kitty placement id) */
    int16_t fg_256;     /* >= 0 -> exact 256-color index (\e[38;5;Nm), -1 = unused */
    int16_t bg_256;     /* >= 0 -> exact 256-color index (\e[48;5;Nm), -1 = unused */
    int16_t ul_256;     /* >= 0 -> exact 256-color underline index (\e[58;5;Nm), -1 = unused */
    int8_t  fg_ansi;    /* 39 = terminal default, or 30..37 / 90..97 */
    int8_t  bg_ansi;    /* 49 = terminal default, or 40..47 / 100..107 */
    uint8_t attrs;
} Cell;

typedef struct {
    Rgb     fg;
    Rgb     bg;
    Rgb     ul;
    int16_t fg_256;
    int16_t bg_256;
    int16_t ul_256;
    int8_t  fg_ansi;
    int8_t  bg_ansi;
    uint8_t attrs;
} CellStyle;

typedef struct {
    int   cols;
    int   rows;
    Cell *front;
    Cell *back;
    bool  force_full;
} Screen;

void screen_init(Screen *sc);
void screen_free(Screen *sc);
void screen_resize(Screen *sc, int cols, int rows);
void screen_clear(Screen *sc, CellStyle fill_style);

CellStyle style_default(void);
CellStyle style_make(const Theme *t, Rgb fg, int fg_ansi, Rgb bg, int bg_ansi, uint8_t attrs);

/* Drawing primitives into back buffer (1-based coordinates) */
void screen_set_cell(Screen *sc, int x, int y, const char *utf8, uint8_t len, uint8_t width, CellStyle st);
void screen_append_combining(Screen *sc, int x, int y, const char *utf8, uint8_t len);
void screen_fill_rect(Screen *sc, int x, int y, int w, int h, CellStyle st);
int  screen_put_str(Screen *sc, int x, int y, int max_w, const char *s, CellStyle st);
void screen_hline(Screen *sc, int x, int y, int len, const char *glyph, CellStyle st);
void screen_vline(Screen *sc, int x, int y, int len, const char *glyph, CellStyle st);
void screen_box(Screen *sc, int x, int y, int w, int h, CellStyle border_st, CellStyle fill_st, bool fill_interior);

/* Draw ANSI-coloured text (preserving 256-color indices & Kitty U+10EEEE combining diacritics).
 * State variants carry SGR style (including Kitty image IDs) across multi-line captures. */
void screen_put_ansi(Screen *sc, int x, int y, int max_w, const char *s, CellStyle base_st);
void screen_scan_ansi_style(const char *s, CellStyle *cur, CellStyle base_st);
void screen_put_ansi_state(Screen *sc, int x, int y, int max_w, const char *s, CellStyle *cur, CellStyle base_st);

/* Diff back vs front and emit ONLY changed cells into sb, then sync front = back.
 * Returns number of changed cells written (0 = no-op, zero bytes emitted). */
int  screen_present(Screen *sc, const Theme *t, StrBuf *sb);

#endif /* TMUX_TUI_SCREEN_H */
