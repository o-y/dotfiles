#ifndef TMUX_TUI_UI_H
#define TMUX_TUI_UI_H

#include "screen.h"
#include "theme.h"
#include <stdbool.h>
#include <stdint.h>

#define UI_MAX_HITS 256
#define UI_ENTER_GLYPH "\xf3\xb0\x98\x8c" /* 󰘌 bold filled return arrow */

typedef struct {
    int x;    /* 1-based column */
    int y;    /* 1-based row */
    int w;
    int h;
    int kind;
    int id;
    int aux;
} HitRegion;

typedef struct {
    HitRegion items[UI_MAX_HITS];
    int       count;
} HitList;

typedef enum {
    CHIP_ACCENT = 0, /* Primary / Persisted (blue accent pill) */
    CHIP_MUTED,      /* Active Ephemeral (elevated surface pill) */
    CHIP_SUBTLE,     /* Closed Ephemeral / Placeholder (quiet surface pill) */
    CHIP_SUCCESS,    /* Green valid pill */
    CHIP_WARN,       /* Yellow warning pill */
    CHIP_DANGER      /* Red error pill */
} ChipStyle;

typedef enum {
    BTN_DEFAULT = 0,
    BTN_ACCENT,
    BTN_WARN,
    BTN_DANGER,
    BTN_GHOST
} ButtonStyle;

void             ui_hits_clear(HitList *hl);
void             ui_hits_add(HitList *hl, int x, int y, int w, int h, int kind, int id, int aux);
const HitRegion *ui_hits_find(const HitList *hl, int mx, int my);

/* Draw a single intentional hero rounded pill (`icon label`) into Screen.
 * Returns total visible cell width written. */
int ui_draw_chip(Screen *sc, const Theme *t, int x, int y, ChipStyle style,
                 const char *icon, const char *label, Rgb outer_bg);

/* Draw a sleek flat tactile button (` key label `) without bulky powerline caps.
 * Registers hit rectangle and returns total visible width written. */
int ui_draw_action(Screen *sc, const Theme *t, HitList *hl, int x, int y,
                   const char *key_hint, const char *icon, const char *label,
                   ButtonStyle style, bool hovered, bool pressed,
                   Rgb outer_bg, int hit_kind, int hit_id);

/* Draw a sleek typographic filter tab with an active underline on row y+1.
 * Returns total visible width written. */
int ui_draw_filter_tab(Screen *sc, const Theme *t, HitList *hl, int x, int y,
                       const char *label, int count, bool active, bool hovered,
                       int hit_kind);

/* Compact relative time: "now", "4m", "2h", "3d", "2w" (uptime uses "<1m" instead of "now") */
void ui_format_age(int64_t secs, char *out, size_t out_sz);
void ui_format_uptime(int64_t secs, char *out, size_t out_sz);

/* Shorten home directory prefix to '~' and keep last path segment if needed */
void ui_shorten_path(const char *path, int max_cols, char *out, size_t out_sz);

/* Nerd Font icon matching process command name */
const char *ui_process_icon(const char *cmd);

#endif /* TMUX_TUI_UI_H */
