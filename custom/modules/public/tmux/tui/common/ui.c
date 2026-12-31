#include "ui.h"
#include "term.h"

#include <ctype.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static bool eq_ci(const char *a, const char *b) {
    while (*a && *b) {
        if (tolower((unsigned char)*a) != tolower((unsigned char)*b)) return false;
        a++; b++;
    }
    return *a == '\0' && *b == '\0';
}

void ui_hits_clear(HitList *hl) {
    hl->count = 0;
}

void ui_hits_add(HitList *hl, int x, int y, int w, int h, int kind, int id, int aux) {
    if (!hl || hl->count >= UI_MAX_HITS || w <= 0 || h <= 0) return;
    hl->items[hl->count++] = (HitRegion){
        .x = x, .y = y, .w = w, .h = h,
        .kind = kind, .id = id, .aux = aux
    };
}

const HitRegion *ui_hits_find(const HitList *hl, int mx, int my) {
    if (!hl) return NULL;
    for (int i = hl->count - 1; i >= 0; i--) {
        const HitRegion *r = &hl->items[i];
        if (mx >= r->x && mx < r->x + r->w && my >= r->y && my < r->y + r->h) {
            return r;
        }
    }
    return NULL;
}

int ui_draw_chip(Screen *sc, const Theme *t, int x, int y, ChipStyle style,
                 const char *icon, const char *label, Rgb outer_bg) {
    Rgb chip_bg = {0}, chip_fg = {0};
    int bg_ansi = 100, cap_ansi = 90, fg_ansi = 97;
    uint8_t attrs = ATTR_NONE;

    switch (style) {
        case CHIP_ACCENT:
            chip_bg = t->ansi[4];
            chip_fg = theme_contrast_fg(t, chip_bg);
            bg_ansi = 44; cap_ansi = 34; fg_ansi = 30; attrs = ATTR_BOLD;
            break;
        case CHIP_SUCCESS:
            chip_bg = t->ansi[2];
            chip_fg = theme_contrast_fg(t, chip_bg);
            bg_ansi = 42; cap_ansi = 32; fg_ansi = 30; attrs = ATTR_BOLD;
            break;
        case CHIP_WARN:
            chip_bg = t->ansi[3];
            chip_fg = theme_contrast_fg(t, chip_bg);
            bg_ansi = 43; cap_ansi = 33; fg_ansi = 30; attrs = ATTR_BOLD;
            break;
        case CHIP_DANGER:
            chip_bg = t->ansi[1];
            chip_fg = theme_contrast_fg(t, chip_bg);
            bg_ansi = 41; cap_ansi = 31; fg_ansi = 30; attrs = ATTR_BOLD;
            break;
        case CHIP_SUBTLE:
            chip_bg = t->surface_chip_dim;
            chip_fg = t->fg_sub;
            bg_ansi = 40; cap_ansi = 30; fg_ansi = 37;
            break;
        case CHIP_MUTED:
        default:
            chip_bg = t->surface_chip;
            chip_fg = t->fg;
            bg_ansi = 100; cap_ansi = 90; fg_ansi = 97;
            break;
    }

    CellStyle cap_st  = style_make(t, chip_bg, cap_ansi, outer_bg, 49, ATTR_NONE);
    CellStyle body_st = style_make(t, chip_fg, fg_ansi, chip_bg, bg_ansi, attrs);

    int cx = x;
    screen_set_cell(sc, cx++, y, "", 3, 1, cap_st);
    if (icon && icon[0]) {
        cx += screen_put_str(sc, cx, y, 4, icon, body_st);
        screen_set_cell(sc, cx++, y, " ", 1, 1, body_st);
    }
    if (label && label[0]) {
        cx += screen_put_str(sc, cx, y, 40, label, body_st);
    }
    screen_set_cell(sc, cx++, y, "", 3, 1, cap_st);
    return cx - x;
}

int ui_draw_action(Screen *sc, const Theme *t, HitList *hl, int x, int y,
                   const char *key_hint, const char *icon, const char *label,
                   ButtonStyle style, bool hovered, bool pressed,
                   Rgb outer_bg, int hit_kind, int hit_id) {
    Rgb bg = outer_bg;
    Rgb fg = t->fg_sub;
    Rgb key_fg = t->ansi[4];
    int bg_ansi = 49, cap_ansi = 90, fg_ansi = 37, key_ansi = 35;
    uint8_t attrs = ATTR_NONE;
    bool has_pill = true;

    if (pressed) {
        bg = (style == BTN_DANGER) ? t->ansi[1] : (style == BTN_WARN ? t->ansi[3] : t->ansi[4]);
        fg = theme_contrast_fg(t, bg);
        key_fg = fg;
        bg_ansi = (style == BTN_DANGER) ? 41 : (style == BTN_WARN ? 43 : 44);
        cap_ansi = (style == BTN_DANGER) ? 31 : (style == BTN_WARN ? 33 : 34);
        fg_ansi = 30; key_ansi = 30;
        attrs = ATTR_BOLD;
    } else if (style == BTN_ACCENT) {
        bg = hovered ? theme_mix(t->ansi[4], t->fg, 0.16) : t->ansi[4];
        fg = theme_contrast_fg(t, bg);
        key_fg = fg;
        bg_ansi = 44; cap_ansi = 34;
        fg_ansi = 30; key_ansi = 30;
        attrs = ATTR_BOLD;
    } else if (style == BTN_WARN) {
        if (hovered) {
            bg = t->ansi[3];
            fg = theme_contrast_fg(t, bg);
            key_fg = fg;
            bg_ansi = 43; cap_ansi = 33; fg_ansi = 30; key_ansi = 30;
            attrs = ATTR_BOLD;
        } else {
            bg = theme_mix(t->bg, t->ansi[3], t->is_dark ? 0.16 : 0.14);
            fg = t->ansi[3];
            key_fg = t->ansi[3];
            bg_ansi = 40; cap_ansi = 33; fg_ansi = 33; key_ansi = 33;
        }
    } else if (style == BTN_DANGER) {
        if (hovered) {
            bg = t->ansi[1];
            fg = theme_contrast_fg(t, bg);
            key_fg = fg;
            bg_ansi = 41; cap_ansi = 31; fg_ansi = 30; key_ansi = 30;
            attrs = ATTR_BOLD;
        } else {
            bg = t->surface_chip_dim;
            fg = t->fg_sub;
            key_fg = t->ansi[1];
            bg_ansi = 40; cap_ansi = 30; fg_ansi = 37; key_ansi = 31;
        }
    } else if (style == BTN_GHOST) {
        if (hovered) {
            bg = t->surface_hover;
            fg = t->fg;
            key_fg = t->ansi[4];
            bg_ansi = 100; cap_ansi = 90; fg_ansi = 97; key_ansi = 34;
        } else {
            has_pill = false;
            bg = outer_bg;
            fg = t->fg_muted;
            key_fg = t->ansi[5];
            bg_ansi = 49; fg_ansi = 90; key_ansi = 35;
        }
    } else {
        bg = hovered ? t->surface_hover : t->surface_chip;
        fg = hovered ? t->fg : t->fg_sub;
        key_fg = hovered ? t->ansi[4] : t->ansi[5];
        bg_ansi = hovered ? 100 : 40; cap_ansi = hovered ? 90 : 30;
        fg_ansi = hovered ? 97 : 37; key_ansi = 35;
    }

    CellStyle body_st = style_make(t, fg, fg_ansi, bg, bg_ansi, attrs);
    CellStyle key_st  = style_make(t, key_fg, key_ansi, bg, bg_ansi, (uint8_t)(attrs | ATTR_BOLD));

    int cx = x;
    if (has_pill) {
        CellStyle cap_st = style_make(t, bg, cap_ansi, outer_bg, 49, ATTR_NONE);
        screen_set_cell(sc, cx++, y, "", 3, 1, cap_st);
    } else {
        screen_set_cell(sc, cx++, y, " ", 1, 1, body_st);
    }

    if (key_hint && key_hint[0]) {
        cx += screen_put_str(sc, cx, y, 12, key_hint, key_st);
        screen_set_cell(sc, cx++, y, " ", 1, 1, body_st);
    }
    if (icon && icon[0]) {
        cx += screen_put_str(sc, cx, y, 4, icon, body_st);
        screen_set_cell(sc, cx++, y, " ", 1, 1, body_st);
    }
    if (label && label[0]) {
        cx += screen_put_str(sc, cx, y, 28, label, body_st);
    }

    if (has_pill) {
        CellStyle cap_st = style_make(t, bg, cap_ansi, outer_bg, 49, ATTR_NONE);
        screen_set_cell(sc, cx++, y, "", 3, 1, cap_st);
    } else {
        screen_set_cell(sc, cx++, y, " ", 1, 1, body_st);
    }

    int w = cx - x;
    if (hl && hit_kind >= 0) {
        ui_hits_add(hl, x, y, w, 1, hit_kind, hit_id, 0);
    }
    return w;
}

int ui_draw_filter_tab(Screen *sc, const Theme *t, HitList *hl, int x, int y,
                       const char *label, int count, bool active, bool hovered,
                       int hit_kind) {
    char cbuf[16];
    snprintf(cbuf, sizeof(cbuf), " %d", count);

    CellStyle lbl_st = style_make(
        t,
        active ? t->fg : (hovered ? t->fg_sub : t->fg_muted),
        active ? 39 : (hovered ? 37 : 90),
        (Rgb){0}, 49,
        active ? ATTR_BOLD : ATTR_NONE
    );
    CellStyle cnt_st = style_make(
        t,
        active ? t->ansi[4] : t->fg_muted,
        active ? 34 : 90,
        (Rgb){0}, 49,
        ATTR_NONE
    );

    int cx = x;
    cx += screen_put_str(sc, cx, y, 16, label, lbl_st);
    cx += screen_put_str(sc, cx, y, 8, cbuf, cnt_st);
    int w = cx - x;

    if (active) {
        CellStyle ul = style_make(t, t->ansi[4], 34, (Rgb){0}, 49, ATTR_NONE);
        screen_hline(sc, x, y + 1, w, "━", ul);
    } else if (hovered) {
        CellStyle ul = style_make(t, t->border_dim, 90, (Rgb){0}, 49, ATTR_NONE);
        screen_hline(sc, x, y + 1, w, "─", ul);
    }

    if (hl && hit_kind >= 0) {
        ui_hits_add(hl, x, y, w, 2, hit_kind, 0, 0);
    }
    return w;
}

void ui_format_age(int64_t secs, char *out, size_t out_sz) {
    if (!out || out_sz == 0) return;
    if (secs < 0) secs = 0;
    if (secs < 60) {
        snprintf(out, out_sz, "now");
    } else if (secs < 3600) {
        snprintf(out, out_sz, "%lldm", (long long)(secs / 60));
    } else if (secs < 86400) {
        snprintf(out, out_sz, "%lldh", (long long)(secs / 3600));
    } else if (secs < 86400 * 14) {
        snprintf(out, out_sz, "%lldd", (long long)(secs / 86400));
    } else {
        snprintf(out, out_sz, "%lldw", (long long)(secs / (86400 * 7)));
    }
}

void ui_format_uptime(int64_t secs, char *out, size_t out_sz) {
    if (!out || out_sz == 0) return;
    if (secs < 60) {
        snprintf(out, out_sz, "<1m");
        return;
    }
    ui_format_age(secs, out, out_sz);
}

void ui_shorten_path(const char *path, int max_cols, char *out, size_t out_sz) {
    if (!out || out_sz == 0) return;
    out[0] = '\0';
    if (!path || !path[0]) return;

    char buf[320];
    const char *home = getenv("HOME");
    if (home && home[0]) {
        size_t hlen = strlen(home);
        if (strncmp(path, home, hlen) == 0 && (path[hlen] == '/' || path[hlen] == '\0')) {
            snprintf(buf, sizeof(buf), "~%s", path + hlen);
        } else {
            snprintf(buf, sizeof(buf), "%s", path);
        }
    } else {
        snprintf(buf, sizeof(buf), "%s", path);
    }

    if (utf8_str_width(buf) <= max_cols) {
        snprintf(out, out_sz, "%s", buf);
        return;
    }

    const char *last = strrchr(buf, '/');
    if (last && last[1]) {
        const char *prev = last;
        while (prev > buf && *(prev - 1) != '/') prev--;
        if (prev > buf && *(prev - 1) == '/') {
            const char *two = prev - 1;
            while (two > buf && *(two - 1) != '/') two--;
            if (utf8_str_width(two) <= max_cols) {
                snprintf(out, out_sz, "%s", two);
                return;
            }
        }
        utf8_truncate(last + 1, max_cols, out, out_sz);
        return;
    }
    utf8_truncate(buf, max_cols, out, out_sz);
}

const char *ui_process_icon(const char *cmd) {
    if (!cmd || !cmd[0]) return "";
    if (*cmd == '-') cmd++;
    if (eq_ci(cmd, "nvim") || eq_ci(cmd, "vim") || eq_ci(cmd, "vi") || eq_ci(cmd, "hx") || eq_ci(cmd, "helix")) return "";
    if (eq_ci(cmd, "zsh") || eq_ci(cmd, "bash") || eq_ci(cmd, "fish") || eq_ci(cmd, "sh") || eq_ci(cmd, "nu")) return "";
    if (eq_ci(cmd, "cargo") || eq_ci(cmd, "rustc")) return "";
    if (eq_ci(cmd, "go")) return "";
    if (eq_ci(cmd, "python") || eq_ci(cmd, "python3") || eq_ci(cmd, "pip") || eq_ci(cmd, "ipython")) return "";
    if (eq_ci(cmd, "node") || eq_ci(cmd, "bun") || eq_ci(cmd, "npm") || eq_ci(cmd, "pnpm") || eq_ci(cmd, "deno")) return "";
    if (eq_ci(cmd, "docker") || eq_ci(cmd, "podman")) return "";
    if (eq_ci(cmd, "git") || eq_ci(cmd, "jj") || eq_ci(cmd, "lazygit")) return "";
    if (eq_ci(cmd, "ssh") || eq_ci(cmd, "mosh")) return "󰣀";
    if (eq_ci(cmd, "btop") || eq_ci(cmd, "htop") || eq_ci(cmd, "top")) return "";
    if (eq_ci(cmd, "make") || eq_ci(cmd, "cmake") || eq_ci(cmd, "cc") || eq_ci(cmd, "clang") || eq_ci(cmd, "gcc")) return "";
    if (eq_ci(cmd, "claude") || eq_ci(cmd, "gemini") || eq_ci(cmd, "cli") || eq_ci(cmd, "jetski") || eq_ci(cmd, "codex")) return "󰚩";
    if (eq_ci(cmd, "tmux")) return "";
    return "";
}
