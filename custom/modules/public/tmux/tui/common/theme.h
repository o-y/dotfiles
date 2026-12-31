#ifndef TMUX_TUI_THEME_H
#define TMUX_TUI_THEME_H

#include "strbuf.h"
#include <stdbool.h>
#include <stdint.h>

typedef struct {
    uint8_t r;
    uint8_t g;
    uint8_t b;
    bool    valid;
} Rgb;

typedef struct {
    bool truecolor;
    bool is_dark;

    /* Base terminal palette */
    Rgb bg;
    Rgb fg;
    Rgb ansi[8]; /* 0=black 1=red 2=green 3=yellow 4=blue 5=magenta 6=cyan 7=white */

    /* Derived perceptually harmonious surfaces */
    Rgb surface_chip;      /* Active ephemeral / subtle elevated pill */
    Rgb surface_chip_dim;  /* Closed ephemeral / placeholder pill */
    Rgb surface_hover;     /* Hover row / button highlight */
    Rgb surface_sel;       /* Selected row tinted highlight */
    Rgb surface_menu;      /* Right-click context menu panel */
    Rgb surface_well;      /* Recessed pane preview well */
    Rgb surface_pressed;   /* Tactile mouse-down press feedback */
    Rgb border_dim;        /* Inner dividers & inactive boxes */

    /* WCAG-verified foreground hierarchy */
    Rgb fg_sub;            /* Secondary body text (>= 8:1) */
    Rgb fg_muted;          /* Metadata / placeholders (>= 4.8:1) */
} Theme;

void   theme_init(Theme *t, const char *fallback_bg_hex, const char *fallback_fg_hex, bool probe_osc);
void   theme_build_from_rgb(Theme *t, Rgb bg, Rgb fg, const Rgb ansi[8]);
bool   theme_parse_hex(const char *hex, Rgb *out);
double theme_luminance(Rgb c);
double theme_contrast_ratio(Rgb a, Rgb b);
Rgb    theme_mix(Rgb a, Rgb b, double ratio);
Rgb    theme_contrast_fg(const Theme *t, Rgb bg_col);

/* SGR emitters (gracefully degrade to ANSI 16 if !t->truecolor) */
void   theme_fg(StrBuf *sb, const Theme *t, Rgb c, int ansi_fallback);
void   theme_bg(StrBuf *sb, const Theme *t, Rgb c, int ansi_fallback);
void   theme_fg_default(StrBuf *sb);
void   theme_bg_default(StrBuf *sb);

#endif /* TMUX_TUI_THEME_H */
