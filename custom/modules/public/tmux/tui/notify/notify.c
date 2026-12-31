#include "notify.h"
#include "../common/strbuf.h"
#include "../common/term.h"

#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <unistd.h>

static bool has_body(const NotifyOpts *opts) {
    return opts && opts->body && opts->body[0] != '\0';
}

static bool has_action(const NotifyOpts *opts) {
    return opts && opts->action_label && opts->action_label[0] != '\0' &&
           opts->action_cmd && opts->action_cmd[0] != '\0';
}

static const char *default_icon_for_level(NotifyLevel level) {
    switch (level) {
        case NOTIFY_SUCCESS: return "󰄬";
        case NOTIFY_WARN:    return "󰀪";
        case NOTIFY_ERROR:   return "󰅚";
        case NOTIFY_INFO:
        default:             return "󰋼";
    }
}

static Rgb level_accent_rgb(const Theme *t, NotifyLevel level, int *out_ansi) {
    switch (level) {
        case NOTIFY_SUCCESS: if (out_ansi) *out_ansi = 32; return t->ansi[2];
        case NOTIFY_WARN:    if (out_ansi) *out_ansi = 33; return t->ansi[3];
        case NOTIFY_ERROR:   if (out_ansi) *out_ansi = 31; return t->ansi[1];
        case NOTIFY_INFO:
        default:             if (out_ansi) *out_ansi = 34; return t->ansi[4];
    }
}

/* Word-wraps `src` into up to 2 lines of at most `max_cols` visible cells.
 * Returns number of lines written (0, 1, or 2). */
static int wrap_two_lines(const char *src, int max_cols,
                          char *l1, size_t l1_sz,
                          char *l2, size_t l2_sz) {
    l1[0] = '\0';
    l2[0] = '\0';
    if (!src || !src[0] || max_cols <= 2) return 0;

    int total_w = utf8_str_width(src);
    if (total_w <= max_cols) {
        snprintf(l1, l1_sz, "%s", src);
        return 1;
    }

    /* Find the rightmost space within max_cols */
    const char *p = src;
    const char *best_break = NULL;
    const char *hard_break = src;
    int col = 0;

    while (*p) {
        const char *char_start = p;
        unsigned char c = (unsigned char)*p;
        int clen = 1;
        if ((c & 0xe0) == 0xc0) clen = 2;
        else if ((c & 0xf0) == 0xe0) clen = 3;
        else if ((c & 0xf8) == 0xf0) clen = 4;
        char tmp[8] = {0};
        for (int i = 0; i < clen && p[i]; i++) tmp[i] = p[i];
        int cw = utf8_str_width(tmp);
        if (col + cw > max_cols) break;
        col += cw;
        p += strlen(tmp);
        hard_break = p;
        if (*char_start == ' ') best_break = char_start;
    }

    const char *split = (best_break && best_break > src) ? best_break : hard_break;
    size_t n1 = (size_t)(split - src);
    if (n1 >= l1_sz) n1 = l1_sz - 1;
    memcpy(l1, src, n1);
    l1[n1] = '\0';
    while (n1 > 0 && l1[n1 - 1] == ' ') l1[--n1] = '\0';

    const char *rest = split;
    while (*rest == ' ') rest++;
    if (!*rest) return 1;

    utf8_truncate(rest, max_cols, l2, l2_sz);
    return 2;
}

void notify_card_size(const NotifyOpts *opts, int *out_w, int *out_h) {
    int title_w = (opts && opts->title) ? utf8_str_width(opts->title) : 0;
    int body_w  = has_body(opts) ? utf8_str_width(opts->body) : 0;

    /* Left pad + icon (6) + right pad (3) = 9 cols chrome; plus breathing room */
    int need = title_w + 13;
    if (body_w > 0) {
        int bneed = (body_w <= 43 ? body_w : 43) + 11;
        if (bneed > need) need = bneed;
    }
    if (has_action(opts)) {
        int aw = 2 + utf8_str_width(opts->action_label);
        if (opts->action_key && opts->action_key[0]) aw += utf8_str_width(opts->action_key) + 1;
        if (opts->action_hint && opts->action_hint[0]) aw += 2 + utf8_str_width(opts->action_hint);
        if (aw + 11 > need) need = aw + 11;
    }

    int w = need;
    if (w < 50) w = 50;
    if (w > 54) w = 54;

    int body_lines = 0;
    if (has_body(opts)) {
        char b1[96], b2[96];
        int body_max = w - 10;
        if (body_max < 12) body_max = 12;
        body_lines = wrap_two_lines(opts->body, body_max, b1, sizeof(b1), b2, sizeof(b2));
    }

    int h = 5; /* top border + top pad + title + bottom pad + bottom border */
    h += body_lines;
    if (has_action(opts)) h += 2; /* blank breathing gap + action pill row */

    if (out_w) *out_w = w;
    if (out_h) *out_h = h;
}

/* Draws a color-harmonized rounded pill button whose key hint matches the notification accent */
static int draw_harmonized_action(Screen *sc, const Theme *t, HitList *hl,
                                  int x, int y,
                                  const char *key_hint, const char *label,
                                  Rgb accent, int acc_ansi,
                                  bool hovered, bool pressed,
                                  int hit_kind) {
    Rgb outer_bg = {0};
    Rgb bg, fg, key_fg;
    int bg_ansi = 40, cap_ansi = 30, fg_ansi = 37, key_ansi = acc_ansi;
    uint8_t attrs = ATTR_NONE;

    if (pressed) {
        bg = accent;
        fg = theme_contrast_fg(t, bg);
        key_fg = fg;
        bg_ansi = acc_ansi + 10;
        cap_ansi = acc_ansi;
        fg_ansi = 30;
        key_ansi = 30;
        attrs = ATTR_BOLD;
    } else if (hovered) {
        bg = t->surface_hover;
        fg = t->fg;
        key_fg = accent;
        bg_ansi = 100;
        cap_ansi = 90;
        fg_ansi = 97;
    } else {
        bg = t->surface_chip;
        fg = t->fg_sub;
        key_fg = accent;
    }

    CellStyle cap_st  = style_make(t, bg, cap_ansi, outer_bg, 49, ATTR_NONE);
    CellStyle body_st = style_make(t, fg, fg_ansi, bg, bg_ansi, attrs);
    CellStyle key_st  = style_make(t, key_fg, key_ansi, bg, bg_ansi, (uint8_t)(attrs | ATTR_BOLD));

    int cx = x;
    screen_set_cell(sc, cx++, y, "", 3, 1, cap_st);
    if (key_hint && key_hint[0]) {
        cx += screen_put_str(sc, cx, y, 10, key_hint, key_st);
        screen_set_cell(sc, cx++, y, " ", 1, 1, body_st);
    }
    if (label && label[0]) {
        cx += screen_put_str(sc, cx, y, 24, label, body_st);
    }
    screen_set_cell(sc, cx++, y, "", 3, 1, cap_st);

    int total = cx - x;
    if (hl && hit_kind != 0) ui_hits_add(hl, x, y, total, 1, hit_kind, 0, 0);
    return total;
}

void notify_draw_card(Screen *sc, const Theme *t, HitList *hits,
                      const NotifyOpts *opts, int w, int h,
                      bool card_hovered, int hov_kind, int press_kind,
                      int secs_left) {
    ui_hits_clear(hits);

    int acc_ansi = 34;
    Rgb acc = level_accent_rgb(t, opts->level, &acc_ansi);
    Rgb bg = (Rgb){0}; /* clean native terminal background — zero border seam */
    CellStyle empty_st = style_default();

    screen_clear(sc, empty_st);
    ui_hits_add(hits, 1, 1, w, h, NHIT_CARD, 0, 0);

    /* Specular glass-edge rounded border:
     * Luminous semantic accent along the left edge & top-left/bottom-left corners,
     * smoothly fading into calm border_dim toward the right edge (brightens on hover). */
    double peak = card_hovered ? 0.92 : 0.78;
    double bot_peak = card_hovered ? 0.76 : 0.60;
    double base_tint = card_hovered ? 0.28 : 0.14;
    Rgb top_left_col = theme_mix(t->border_dim, acc, peak);
    Rgb bot_left_col = theme_mix(t->border_dim, acc, bot_peak);
    Rgb right_col    = theme_mix(t->border_dim, acc, base_tint);

    /* Corners */
    screen_set_cell(sc, 1, 1, "╭", 3, 1, style_make(t, top_left_col, acc_ansi, bg, 49, ATTR_NONE));
    screen_set_cell(sc, w, 1, "╮", 3, 1, style_make(t, right_col, 90, bg, 49, ATTR_NONE));
    screen_set_cell(sc, 1, h, "╰", 3, 1, style_make(t, bot_left_col, acc_ansi, bg, 49, ATTR_NONE));
    screen_set_cell(sc, w, h, "╯", 3, 1, style_make(t, right_col, 90, bg, 49, ATTR_NONE));

    /* Top & bottom horizontal borders with smooth specular fade left -> right */
    int grad_span = (w > 18) ? 20 : (w - 2);
    for (int x = 2; x <= w - 1; x++) {
        double frac = (double)(x - 1) / (double)(grad_span > 1 ? grad_span : 1);
        if (frac > 1.0) frac = 1.0;
        double ease = frac * (2.0 - frac);
        Rgb tc = theme_mix(t->border_dim, acc, peak + (base_tint - peak) * ease);
        Rgb bc = theme_mix(t->border_dim, acc, bot_peak + (base_tint - bot_peak) * ease);
        screen_set_cell(sc, x, 1, "─", 3, 1,
                        style_make(t, tc, frac < 0.45 ? acc_ansi : 90, bg, 49, ATTR_NONE));
        screen_set_cell(sc, x, h, "─", 3, 1,
                        style_make(t, bc, frac < 0.35 ? acc_ansi : 90, bg, 49, ATTR_NONE));
    }

    /* Left & right vertical edges */
    for (int y = 2; y <= h - 1; y++) {
        double vfrac = (h > 2) ? (double)(y - 1) / (double)(h - 1) : 0.0;
        double lmix = peak + (bot_peak - peak) * vfrac;
        Rgb lc = theme_mix(t->border_dim, acc, lmix);
        screen_set_cell(sc, 1, y, "│", 3, 1, style_make(t, lc, acc_ansi, bg, 49, ATTR_NONE));
        screen_set_cell(sc, w, y, "│", 3, 1, style_make(t, right_col, 90, bg, 49, ATTR_NONE));
    }

    /* Border-mounted top-right circle close button (`╭──────── 󰅙 ╮`) */
    bool close_hov = (hov_kind == NHIT_CLOSE);
    bool close_prs = (press_kind == NHIT_CLOSE);
    int close_x = w - 3;
    if (close_x > 6) {
        Rgb close_fg = (close_hov || close_prs) ? t->ansi[1] : t->fg_muted;
        CellStyle gap_st   = style_make(t, t->fg_muted, 90, bg, 49, ATTR_NONE);
        CellStyle close_st = style_make(t, close_fg, (close_hov || close_prs) ? 31 : 90,
                                        bg, 49, (close_hov || close_prs) ? ATTR_BOLD : ATTR_NONE);
        screen_set_cell(sc, close_x - 1, 1, " ", 1, 1, gap_st);
        screen_put_str(sc, close_x, 1, 2, "󰅙", close_st);
        screen_set_cell(sc, close_x + 1, 1, " ", 1, 1, gap_st);
        ui_hits_add(hits, close_x - 1, 1, 4, 2, NHIT_CLOSE, 0, 0);
    }

    /* Border-mounted top-left context label (`╭─ 󰃜 home ───── 󰅙 ─╮`), e.g. the originating session */
    if (opts->context && opts->context[0]) {
        int lx = 3;
        int lmax = (close_x - 3) - (lx + 1);
        if (lmax >= 4) {
            char lbuf[96];
            utf8_truncate(opts->context, lmax, lbuf, sizeof(lbuf));
            Rgb lcol = theme_mix(t->fg_muted, acc, card_hovered ? 0.85 : 0.65);
            CellStyle gap_st = style_make(t, t->fg_muted, 90, bg, 49, ATTR_NONE);
            CellStyle lab_st = style_make(t, lcol, acc_ansi, bg, 49, ATTR_BOLD);
            screen_set_cell(sc, lx, 1, " ", 1, 1, gap_st);
            int lw = screen_put_str(sc, lx + 1, 1, lmax, lbuf, lab_st);
            screen_set_cell(sc, lx + 1 + lw, 1, " ", 1, 1, gap_st);
        }
    }

    /* Border-mounted bottom-right countdown (`╰──────── 3s ─╯`), mirroring `󰅙` above */
    if (secs_left > 0) {
        char tstr[12];
        snprintf(tstr, sizeof(tstr), "%ds", secs_left);
        int tlen = (int)strlen(tstr);
        int tx = (w - 2) - tlen; /* ends cleanly before ` ─╯`, matching ` 󰅙 ─╮` above */
        if (tx > 4) {
            Rgb tcol = card_hovered ? theme_mix(t->fg_muted, acc, 0.70) : t->fg_muted;
            CellStyle gap_st = style_make(t, t->fg_muted, 90, bg, 49, ATTR_NONE);
            CellStyle tim_st = style_make(t, tcol, card_hovered ? acc_ansi : 90, bg, 49, ATTR_NONE);
            screen_set_cell(sc, tx - 1, h, " ", 1, 1, gap_st);
            screen_put_str(sc, tx, h, tlen, tstr, tim_st);
            screen_set_cell(sc, tx + tlen, h, " ", 1, 1, gap_st);
        }
    }

    /* Clean interior typography (no redundant vertical bar; generous breathing room) */
    int icon_x  = 4;
    int text_x  = 7;
    int title_y = 3;

    const char *icon = (opts->icon && opts->icon[0]) ? opts->icon : default_icon_for_level(opts->level);
    screen_put_str(sc, icon_x, title_y, 2, icon,
                   style_make(t, acc, acc_ansi, bg, 49, ATTR_BOLD));

    int text_max = (w - 3) - text_x;
    if (text_max < 8) text_max = 8;
    char tbuf[96];
    utf8_truncate(opts->title ? opts->title : "", text_max, tbuf, sizeof(tbuf));
    screen_put_str(sc, text_x, title_y, text_max, tbuf,
                   style_make(t, t->fg, 39, bg, 49, ATTR_BOLD));

    int next_y = title_y + 1;
    if (has_body(opts)) {
        char b1[96], b2[96];
        int nlines = wrap_two_lines(opts->body, text_max, b1, sizeof(b1), b2, sizeof(b2));
        CellStyle body_st = style_make(t, t->fg_sub, 37, bg, 49, ATTR_NONE);
        if (nlines >= 1 && next_y <= h - 2) {
            screen_put_str(sc, text_x, next_y++, text_max, b1, body_st);
        }
        if (nlines >= 2 && next_y <= h - 2) {
            screen_put_str(sc, text_x, next_y++, text_max, b2, body_st);
        }
    }

    /* Color-harmonized rounded pill action button + optional faint hint beside it */
    if (has_action(opts) && next_y + 1 <= h - 2) {
        int act_y = next_y + 1;
        const char *akey = (opts->action_key && opts->action_key[0]) ? opts->action_key : NULL;
        int btn_w = draw_harmonized_action(sc, t, hits, text_x, act_y, akey, opts->action_label,
                                           acc, acc_ansi,
                                           hov_kind == NHIT_ACTION, press_kind == NHIT_ACTION,
                                           NHIT_ACTION);
        if (opts->action_hint && opts->action_hint[0]) {
            int hx = text_x + btn_w + 2;
            int hmax = (w - 3) - hx;
            if (hmax >= 4) {
                char hbuf[64];
                utf8_truncate(opts->action_hint, hmax, hbuf, sizeof(hbuf));
                screen_put_str(sc, hx, act_y, hmax, hbuf,
                               style_make(t, t->fg_muted, 90, bg, 49, ATTR_NONE));
            }
        }
    }
}

/* --- Helpers for launching / live key passthrough / running actions --- */

static void sb_append_sh_quoted(StrBuf *sb, const char *s) {
    sb_putc(sb, '\'');
    if (s) {
        for (const char *p = s; *p; p++) {
            if (*p == '\'') sb_puts(sb, "'\\''");
            else sb_putc(sb, *p);
        }
    }
    sb_putc(sb, '\'');
}

static void sb_append_sh_arg(StrBuf *sb, const char *s) {
    if (sb->len > 0) sb_putc(sb, ' ');
    sb_append_sh_quoted(sb, s);
}

static const char *level_to_str(NotifyLevel level) {
    switch (level) {
        case NOTIFY_SUCCESS: return "success";
        case NOTIFY_WARN:    return "warn";
        case NOTIFY_ERROR:   return "error";
        case NOTIFY_INFO:
        default:             return "info";
    }
}

static NotifyLevel parse_level_str(const char *lv) {
    if (!lv) return NOTIFY_INFO;
    if (strcmp(lv, "success") == 0 || strcmp(lv, "ok") == 0) return NOTIFY_SUCCESS;
    if (strcmp(lv, "warn") == 0 || strcmp(lv, "warning") == 0) return NOTIFY_WARN;
    if (strcmp(lv, "error") == 0 || strcmp(lv, "err") == 0) return NOTIFY_ERROR;
    return NOTIFY_INFO;
}

/* ============================================================================
 * Per-client Unix Domain Socket IPC for flicker-free live toast updates
 * ============================================================================ */

typedef struct {
    NotifyLevel level;
    int         duration_ms;
    char        icon[32];
    char        title[256];
    char        body[512];
    char        action_key[32];
    char        action_label[128];
    char        action_hint[128];
    char        action_cmd[512];
    char        pane_id[64];
    char        current[128];
    char        context[96];
} NotifyOwned;

static void notify_owned_from_opts(NotifyOwned *dst, const TmuxCfg *cfg, const NotifyOpts *opts) {
    memset(dst, 0, sizeof(*dst));
    dst->level = opts ? opts->level : NOTIFY_INFO;
    dst->duration_ms = (opts && opts->duration_ms > 0) ? opts->duration_ms : 2800;
    if (opts && opts->icon)         snprintf(dst->icon, sizeof(dst->icon), "%s", opts->icon);
    if (opts && opts->title)        snprintf(dst->title, sizeof(dst->title), "%s", opts->title);
    if (opts && opts->body)         snprintf(dst->body, sizeof(dst->body), "%s", opts->body);
    if (opts && opts->action_key)   snprintf(dst->action_key, sizeof(dst->action_key), "%s", opts->action_key);
    if (opts && opts->action_label) snprintf(dst->action_label, sizeof(dst->action_label), "%s", opts->action_label);
    if (opts && opts->action_hint)  snprintf(dst->action_hint, sizeof(dst->action_hint), "%s", opts->action_hint);
    if (opts && opts->action_cmd)   snprintf(dst->action_cmd, sizeof(dst->action_cmd), "%s", opts->action_cmd);
    if (opts && opts->pane_id)      snprintf(dst->pane_id, sizeof(dst->pane_id), "%s", opts->pane_id);
    if (cfg && cfg->current)        snprintf(dst->current, sizeof(dst->current), "%s", cfg->current);
    if (opts && opts->context)      snprintf(dst->context, sizeof(dst->context), "%s", opts->context);
}

static NotifyOpts notify_owned_view(const NotifyOwned *src) {
    NotifyOpts o;
    memset(&o, 0, sizeof(o));
    o.level        = src->level;
    o.duration_ms  = src->duration_ms;
    o.icon         = src->icon[0]         ? src->icon         : NULL;
    o.title        = src->title;
    o.body         = src->body[0]         ? src->body         : NULL;
    o.action_key   = src->action_key[0]   ? src->action_key   : NULL;
    o.action_label = src->action_label[0] ? src->action_label : NULL;
    o.action_hint  = src->action_hint[0]  ? src->action_hint  : NULL;
    o.action_cmd   = src->action_cmd[0]   ? src->action_cmd   : NULL;
    o.pane_id      = src->pane_id[0]      ? src->pane_id      : NULL;
    o.context      = src->context[0]      ? src->context      : NULL;
    return o;
}

static uint64_t fnv1a_update(uint64_t h, const char *s) {
    if (!s) return h;
    for (const unsigned char *p = (const unsigned char *)s; *p; p++) {
        h ^= (uint64_t)(*p);
        h *= 1099511628211ULL;
    }
    return h;
}

void notify_socket_path(const TmuxCfg *cfg, char *dst, size_t dst_sz) {
    uint64_t h = 14695981039346656037ULL;
    const char *sock = (cfg && cfg->socket && cfg->socket[0]) ? cfg->socket : "default";
    const char *tty  = (cfg && cfg->client_tty && cfg->client_tty[0]) ? cfg->client_tty : "default";
    h = fnv1a_update(h, sock);
    h = fnv1a_update(h, "\x1f");
    h = fnv1a_update(h, tty);
    snprintf(dst, dst_sz, "/tmp/tmux-notify-%u-%016llx.sock",
             (unsigned)getuid(), (unsigned long long)h);
}

static void sb_append_wire_field(StrBuf *sb, const char *s) {
    sb_putc(sb, '\x1f');
    if (!s) return;
    for (const char *p = s; *p; p++) {
        if (*p == '\n' || *p == '\r' || *p == '\x1f') sb_putc(sb, ' ');
        else sb_putc(sb, *p);
    }
}

static void encode_update_msg(const TmuxCfg *cfg, const NotifyOpts *opts,
                              int need_w, int need_h, StrBuf *out) {
    sb_clear(out);
    char hdr[96];
    snprintf(hdr, sizeof(hdr), "UPD\x1f%s\x1f%d\x1f%d\x1f%d",
             level_to_str(opts->level),
             opts->duration_ms > 0 ? opts->duration_ms : 2800,
             need_w, need_h);
    sb_puts(out, hdr);
    sb_append_wire_field(out, opts->icon);
    sb_append_wire_field(out, opts->title);
    sb_append_wire_field(out, opts->body);
    sb_append_wire_field(out, opts->action_key);
    sb_append_wire_field(out, opts->action_label);
    sb_append_wire_field(out, opts->action_hint);
    sb_append_wire_field(out, opts->action_cmd);
    sb_append_wire_field(out, opts->pane_id);
    sb_append_wire_field(out, cfg ? cfg->current : NULL);
    sb_append_wire_field(out, opts->context);
    sb_putc(out, '\n');
}

static bool parse_update_msg(char *buf, NotifyOwned *dst, int *out_w, int *out_h) {
    char *nl = strchr(buf, '\n');
    if (nl) *nl = '\0';

    char *fields[15];
    int nf = 0;
    char *p = buf;
    while (nf < 15) {
        fields[nf++] = p;
        char *sep = strchr(p, '\x1f');
        if (!sep) break;
        *sep = '\0';
        p = sep + 1;
    }
    if (nf < 15 || strcmp(fields[0], "UPD") != 0) return false;

    memset(dst, 0, sizeof(*dst));
    dst->level = parse_level_str(fields[1]);
    dst->duration_ms = (int)strtol(fields[2], NULL, 10);
    if (dst->duration_ms <= 0) dst->duration_ms = 2800;
    if (out_w) *out_w = (int)strtol(fields[3], NULL, 10);
    if (out_h) *out_h = (int)strtol(fields[4], NULL, 10);
    snprintf(dst->icon, sizeof(dst->icon), "%s", fields[5]);
    snprintf(dst->title, sizeof(dst->title), "%s", fields[6]);
    snprintf(dst->body, sizeof(dst->body), "%s", fields[7]);
    snprintf(dst->action_key, sizeof(dst->action_key), "%s", fields[8]);
    snprintf(dst->action_label, sizeof(dst->action_label), "%s", fields[9]);
    snprintf(dst->action_hint, sizeof(dst->action_hint), "%s", fields[10]);
    snprintf(dst->action_cmd, sizeof(dst->action_cmd), "%s", fields[11]);
    snprintf(dst->pane_id, sizeof(dst->pane_id), "%s", fields[12]);
    snprintf(dst->current, sizeof(dst->current), "%s", fields[13]);
    snprintf(dst->context, sizeof(dst->context), "%s", fields[14]);
    return dst->title[0] != '\0';
}

static char  g_ipc_sock_path[128] = {0};
static dev_t g_ipc_sock_dev = 0;
static ino_t g_ipc_sock_ino = 0;

static void cleanup_ipc_atexit(void) {
    if (g_ipc_sock_path[0]) {
        struct stat st;
        if (stat(g_ipc_sock_path, &st) == 0 &&
            st.st_dev == g_ipc_sock_dev && st.st_ino == g_ipc_sock_ino) {
            unlink(g_ipc_sock_path);
        }
        g_ipc_sock_path[0] = '\0';
    }
}

static int open_ipc_server(const char *path, dev_t *out_dev, ino_t *out_ino) {
    if (!path || !path[0]) return -1;
    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    if (strlen(path) >= sizeof(addr.sun_path)) return -1;

    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return -1;

    int flags = fcntl(fd, F_GETFL, 0);
    if (flags >= 0) fcntl(fd, F_SETFL, flags | O_NONBLOCK);
    fcntl(fd, F_SETFD, FD_CLOEXEC);

    unlink(path);
    addr.sun_family = AF_UNIX;
    snprintf(addr.sun_path, sizeof(addr.sun_path), "%s", path);
    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        close(fd);
        return -1;
    }
    chmod(path, 0600);
    if (listen(fd, 8) != 0) {
        unlink(path);
        close(fd);
        return -1;
    }
    struct stat st;
    if (stat(path, &st) == 0) {
        if (out_dev) *out_dev = st.st_dev;
        if (out_ino) *out_ino = st.st_ino;
        snprintf(g_ipc_sock_path, sizeof(g_ipc_sock_path), "%s", path);
        g_ipc_sock_dev = st.st_dev;
        g_ipc_sock_ino = st.st_ino;
        atexit(cleanup_ipc_atexit);
    }
    return fd;
}

static void close_ipc_server(int fd, const char *path, dev_t dev, ino_t ino) {
    if (fd >= 0) close(fd);
    if (path && path[0]) {
        struct stat st;
        if (stat(path, &st) == 0 && st.st_dev == dev && st.st_ino == ino) {
            unlink(path);
        }
    }
    g_ipc_sock_path[0] = '\0';
}

static void write_all_nonblock(int fd, const char *data, size_t len) {
    size_t off = 0;
    while (off < len) {
        struct pollfd pfd = { .fd = fd, .events = POLLOUT };
        if (poll(&pfd, 1, 50) <= 0) break;
        ssize_t n = write(fd, data + off, len - off);
        if (n <= 0) {
            if (n < 0 && errno == EINTR) continue;
            break;
        }
        off += (size_t)n;
    }
}

static void handle_ipc_clients(int srv_fd, NotifyOwned *cur, int cols, int rows,
                               bool *out_updated, bool *out_dismiss) {
    if (srv_fd < 0) return;
    for (;;) {
        int cfd = accept(srv_fd, NULL, NULL);
        if (cfd < 0) break;

        int fl = fcntl(cfd, F_GETFL, 0);
        if (fl >= 0) fcntl(cfd, F_SETFL, fl | O_NONBLOCK);
        fcntl(cfd, F_SETFD, FD_CLOEXEC);

        char buf[4096];
        size_t len = 0;
        int64_t deadline = term_now_ms() + 60;
        while (len + 1 < sizeof(buf)) {
            int rem = (int)(deadline - term_now_ms());
            if (rem <= 0) break;
            struct pollfd pfd = { .fd = cfd, .events = POLLIN };
            int rc = poll(&pfd, 1, rem);
            if (rc <= 0) break;
            ssize_t n = read(cfd, buf + len, sizeof(buf) - 1 - len);
            if (n <= 0) break;
            len += (size_t)n;
            buf[len] = '\0';
            if (strchr(buf, '\n')) break;
        }
        buf[len] = '\0';

        if (strncmp(buf, "CLOSE", 5) == 0) {
            write_all_nonblock(cfd, "BYE\n", 4);
            if (out_dismiss) *out_dismiss = true;
        } else if (strncmp(buf, "UPD\x1f", 4) == 0) {
            NotifyOwned next;
            int need_w = 0, need_h = 0;
            if (parse_update_msg(buf, &next, &need_w, &need_h) &&
                need_h == rows && (need_w <= cols || cols >= 48)) {
                /* Preserve previous pane_id/current if the update omitted them */
                if (!next.pane_id[0] && cur->pane_id[0]) {
                    snprintf(next.pane_id, sizeof(next.pane_id), "%s", cur->pane_id);
                }
                if (!next.current[0] && cur->current[0]) {
                    snprintf(next.current, sizeof(next.current), "%s", cur->current);
                }
                *cur = next;
                if (out_updated) *out_updated = true;
                write_all_nonblock(cfd, "OK\n", 3);
            } else {
                write_all_nonblock(cfd, "RESIZE\n", 7);
            }
        }
        close(cfd);
    }
}

static bool send_ipc_message(const char *path, const char *msg, size_t len,
                             char *reply, size_t reply_sz) {
    if (reply && reply_sz > 0) reply[0] = '\0';
    if (!path || !path[0]) return false;

    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    if (strlen(path) >= sizeof(addr.sun_path)) return false;

    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return false;
    int fl = fcntl(fd, F_GETFL, 0);
    if (fl >= 0) fcntl(fd, F_SETFL, fl | O_NONBLOCK);
    fcntl(fd, F_SETFD, FD_CLOEXEC);

    addr.sun_family = AF_UNIX;
    snprintf(addr.sun_path, sizeof(addr.sun_path), "%s", path);
    int rc = connect(fd, (struct sockaddr *)&addr, sizeof(addr));
    if (rc < 0 && errno != EINPROGRESS) {
        if (errno == ECONNREFUSED) unlink(path);
        close(fd);
        return false;
    }
    if (rc < 0) {
        struct pollfd pfd = { .fd = fd, .events = POLLOUT };
        if (poll(&pfd, 1, 60) <= 0) { close(fd); return false; }
        int err = 0;
        socklen_t elen = sizeof(err);
        if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &elen) != 0 || err != 0) {
            close(fd);
            return false;
        }
    }

    write_all_nonblock(fd, msg, len);

    bool got_reply = false;
    if (reply && reply_sz > 1) {
        size_t rlen = 0;
        int64_t deadline = term_now_ms() + 80;
        while (rlen + 1 < reply_sz) {
            int rem = (int)(deadline - term_now_ms());
            if (rem <= 0) break;
            struct pollfd pfd = { .fd = fd, .events = POLLIN };
            if (poll(&pfd, 1, rem) <= 0) break;
            ssize_t n = read(fd, reply + rlen, reply_sz - 1 - rlen);
            if (n <= 0) break;
            rlen += (size_t)n;
            reply[rlen] = '\0';
            if (strchr(reply, '\n')) { got_reply = true; break; }
        }
        if (rlen > 0) got_reply = true;
    }
    close(fd);
    return got_reply;
}

typedef enum {
    QOP_NONE = 0,
    QOP_CLOSE,
    QOP_REOPEN,
    QOP_ACTION
} QueueOpKind;

typedef struct {
    QueueOpKind kind;
    char        action_cmd[512];
} QueueOp;

#define NOTIFY_QUEUE_CAP 24

static pid_t spawn_queued_op(const TmuxCfg *cfg, const NotifyOwned *cur, const QueueOp *op) {
    if (!op || op->kind == QOP_NONE) return -1;
    pid_t pid = fork();
    if (pid < 0) return -1;
    if (pid == 0) {
        signal(SIGHUP, SIG_IGN);
        int devnull = open("/dev/null", O_RDWR);
        if (devnull >= 0) {
            dup2(devnull, STDIN_FILENO);
            dup2(devnull, STDOUT_FILENO);
            dup2(devnull, STDERR_FILENO);
            if (devnull > 2) close(devnull);
        }
        if (cfg->socket && cfg->socket[0]) {
            setenv("TMUX_SESSION_SOCKET", cfg->socket, 1);
        }
        if (op->kind == QOP_ACTION) {
            execl("/bin/sh", "sh", "-c", op->action_cmd, (char *)NULL);
            _exit(127);
        }
        if (!cfg->ctl_script || !cfg->ctl_script[0]) _exit(1);

        const char *sess = (cur && cur->current[0]) ? cur->current
                         : ((cfg->current && cfg->current[0]) ? cfg->current : "");
        const char *tty  = (cfg->client_tty && cfg->client_tty[0]) ? cfg->client_tty : "";
        if (op->kind == QOP_CLOSE) {
            /* Pass empty win_id/pane_id so session-ctl resolves the client's LIVE active tab/pane */
            execlp("zsh", "zsh", "-f", cfg->ctl_script, "close", sess, "", "", tty, (char *)NULL);
        } else if (op->kind == QOP_REOPEN) {
            execlp("zsh", "zsh", "-f", cfg->ctl_script, "reopen", sess, tty, (char *)NULL);
        }
        _exit(127);
    }
    return pid;
}

static bool action_opens_modal(const char *cmd) {
    if (!cmd) return false;
    return strstr(cmd, "pick-popup") != NULL || strstr(cmd, "persist-popup") != NULL ||
           strstr(cmd, "session-ctl.zsh jump") != NULL;
}

/* ============================================================================
 * Live tmux root key-table discovery & universal key routing
 * ============================================================================ */

#define ROOT_KEY_MAX 128

typedef struct {
    char key[32];
    char cmd[512];
} RootBinding;

typedef struct {
    RootBinding items[ROOT_KEY_MAX];
    int         count;
    char        prefix[24];
    char        prefix2[24];
} RootKeyTable;

static bool capture_tmux_stdout(const TmuxCfg *cfg, const char *const *extra, int nextra,
                                StrBuf *out) {
    sb_clear(out);
    int pfd[2];
    if (pipe(pfd) != 0) return false;
    fcntl(pfd[0], F_SETFD, FD_CLOEXEC);
    fcntl(pfd[1], F_SETFD, FD_CLOEXEC);

    char *argv[24];
    int n = 0;
    argv[n++] = (char *)((cfg && cfg->tmux_bin && cfg->tmux_bin[0]) ? cfg->tmux_bin : "tmux");
    if (cfg && cfg->socket && cfg->socket[0]) {
        argv[n++] = (char *)"-L";
        argv[n++] = (char *)cfg->socket;
    }
    for (int i = 0; i < nextra && n < 23; i++) {
        argv[n++] = (char *)extra[i];
    }
    argv[n] = NULL;

    pid_t pid = fork();
    if (pid < 0) {
        close(pfd[0]);
        close(pfd[1]);
        return false;
    }
    if (pid == 0) {
        close(pfd[0]);
        dup2(pfd[1], STDOUT_FILENO);
        close(pfd[1]);
        int devnull = open("/dev/null", O_RDWR);
        if (devnull >= 0) {
            dup2(devnull, STDIN_FILENO);
            dup2(devnull, STDERR_FILENO);
            if (devnull > 2) close(devnull);
        }
        execvp(argv[0], argv);
        _exit(127);
    }
    close(pfd[1]);

    char buf[2048];
    for (;;) {
        ssize_t r = read(pfd[0], buf, sizeof(buf));
        if (r < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (r == 0) break;
        sb_append(out, buf, (size_t)r);
    }
    close(pfd[0]);
    int st = 0;
    while (waitpid(pid, &st, 0) < 0 && errno == EINTR) {}
    return WIFEXITED(st) && WEXITSTATUS(st) == 0;
}

/* Parses one line of `tmux list-keys -T root`, e.g.:
 *   bind-key  -T root C-t   new-window -c "#{pane_current_path}"
 *   bind-key -r -T root C-f copy-mode \; send-keys /
 * Skips mouse/wheel bindings and unescapes `\;` -> `;` for `run-shell -C`. */
bool notify_parse_root_key_line(const char *line, char *out_key, size_t key_sz,
                                char *out_cmd, size_t cmd_sz) {
    if (!line || !out_key || key_sz < 2 || !out_cmd || cmd_sz < 2) return false;
    out_key[0] = '\0';
    out_cmd[0] = '\0';

    const char *p = line;
    while (*p == ' ' || *p == '\t') p++;
    if (strncmp(p, "bind-key", 8) != 0) return false;
    p += 8;

    /* Locate `-T root` */
    const char *tpos = strstr(p, "-T");
    if (!tpos) return false;
    p = tpos + 2;
    while (*p == ' ' || *p == '\t') p++;
    if (strncmp(p, "root", 4) != 0 || (p[4] != ' ' && p[4] != '\t')) return false;
    p += 4;
    while (*p == ' ' || *p == '\t') p++;
    if (!*p) return false;

    /* Parse key token (handling tmux's quoting/escaping in list-keys output) */
    size_t klen = 0;
    if (*p == '\'' || *p == '"') {
        char q = *p++;
        while (*p && *p != q) {
            if (*p == '\\' && q == '"' && p[1]) p++;
            if (klen + 1 < key_sz) out_key[klen++] = *p;
            p++;
        }
        if (*p == q) p++;
    } else {
        while (*p && *p != ' ' && *p != '\t') {
            if (*p == '\\' && p[1]) p++;
            if (klen + 1 < key_sz) out_key[klen++] = *p;
            p++;
        }
    }
    out_key[klen] = '\0';
    if (klen == 0) return false;

    /* Ignore mouse & scroll wheel bindings */
    if (strncmp(out_key, "Mouse", 5) == 0 || strncmp(out_key, "Wheel", 5) == 0 ||
        strstr(out_key, "Mouse") != NULL || strstr(out_key, "Wheel") != NULL) {
        return false;
    }

    while (*p == ' ' || *p == '\t') p++;
    if (!*p) return false;

    /* Copy command while unescaping list-keys command separator `\;` -> `;` */
    size_t clen = 0;
    bool in_sq = false, in_dq = false;
    while (*p && *p != '\r' && *p != '\n') {
        if (*p == '\'' && !in_dq) in_sq = !in_sq;
        else if (*p == '"' && !in_sq) in_dq = !in_dq;
        if (!in_sq && !in_dq && *p == '\\' && p[1] == ';') {
            if (clen + 1 < cmd_sz) out_cmd[clen++] = ';';
            p += 2;
            continue;
        }
        if (clen + 1 < cmd_sz) out_cmd[clen++] = *p;
        p++;
    }
    while (clen > 0 && (out_cmd[clen - 1] == ' ' || out_cmd[clen - 1] == '\t')) clen--;
    out_cmd[clen] = '\0';
    return clen > 0;
}

static void trim_nl(char *s) {
    size_t n = strlen(s);
    while (n > 0 && (s[n - 1] == '\n' || s[n - 1] == '\r' || s[n - 1] == ' ')) s[--n] = '\0';
}

static void load_root_key_table(const TmuxCfg *cfg, RootKeyTable *kt) {
    memset(kt, 0, sizeof(*kt));
    StrBuf buf;
    sb_init(&buf, 8192);

    const char *lk_args[] = { "list-keys", "-T", "root" };
    if (capture_tmux_stdout(cfg, lk_args, 3, &buf) && buf.len > 0) {
        char *p = buf.data;
        while (*p && kt->count < ROOT_KEY_MAX) {
            char *nl = strchr(p, '\n');
            if (nl) *nl = '\0';
            RootBinding *b = &kt->items[kt->count];
            if (notify_parse_root_key_line(p, b->key, sizeof(b->key), b->cmd, sizeof(b->cmd))) {
                kt->count++;
            }
            if (!nl) break;
            p = nl + 1;
        }
    }

    const char *p1_args[] = { "show-options", "-gv", "prefix" };
    if (capture_tmux_stdout(cfg, p1_args, 3, &buf) && buf.len > 0) {
        snprintf(kt->prefix, sizeof(kt->prefix), "%s", buf.data);
        trim_nl(kt->prefix);
        if (strcmp(kt->prefix, "None") == 0) kt->prefix[0] = '\0';
    }
    const char *p2_args[] = { "show-options", "-gv", "prefix2" };
    if (capture_tmux_stdout(cfg, p2_args, 3, &buf) && buf.len > 0) {
        snprintf(kt->prefix2, sizeof(kt->prefix2), "%s", buf.data);
        trim_nl(kt->prefix2);
        if (strcmp(kt->prefix2, "None") == 0) kt->prefix2[0] = '\0';
    }
    sb_free(&buf);
}

static const char *root_table_find(const RootKeyTable *kt, const char *key_name) {
    if (!kt || !key_name || !key_name[0]) return NULL;
    for (int i = 0; i < kt->count; i++) {
        if (strcmp(kt->items[i].key, key_name) == 0) return kt->items[i].cmd;
    }
    return NULL;
}

static bool is_prefix_key(const RootKeyTable *kt, const char *key_name) {
    if (!kt || !key_name || !key_name[0]) return false;
    return (kt->prefix[0] && strcmp(kt->prefix, key_name) == 0) ||
           (kt->prefix2[0] && strcmp(kt->prefix2, key_name) == 0);
}

static bool root_cmd_is_purgatory_close(const char *cmd) {
    return cmd && strstr(cmd, "session-ctl.zsh close ") != NULL;
}

static bool root_cmd_is_purgatory_reopen(const char *cmd) {
    return cmd && strstr(cmd, "session-ctl.zsh reopen ") != NULL;
}

static bool root_cmd_needs_dismiss(const char *cmd) {
    if (!cmd) return false;
    return strstr(cmd, "pick-popup") != NULL ||
           strstr(cmd, "persist-popup") != NULL ||
           strstr(cmd, "quit-session") != NULL ||
           strstr(cmd, "session-ctl.zsh detach") != NULL ||
           strstr(cmd, "copy-mode") != NULL ||
           strstr(cmd, "command-prompt") != NULL ||
           strstr(cmd, "display-popup") != NULL ||
           strstr(cmd, "display-menu") != NULL ||
           strstr(cmd, "choose-") != NULL ||
           strstr(cmd, "switch-client") != NULL ||
           strstr(cmd, "detach-client") != NULL ||
           strstr(cmd, "suspend-client") != NULL ||
           strstr(cmd, "kill-session") != NULL ||
           strstr(cmd, "read-scrollback") != NULL;
}

/* Refreshes `cur->current` and `cur->pane_id` from the client's LIVE active pane so
 * typing immediately after Ctrl+T / Ctrl+N / Ctrl+1..9 lands in the newly focused pane. */
static void refresh_live_target(const TmuxCfg *cfg, NotifyOwned *cur) {
    StrBuf out;
    sb_init(&out, 256);

    if (cfg && cfg->client_tty && cfg->client_tty[0]) {
        const char *lc_args[] = { "list-clients", "-F", "#{client_tty}\t#{session_name}" };
        if (capture_tmux_stdout(cfg, lc_args, 3, &out) && out.len > 0) {
            char *p = out.data;
            while (*p) {
                char *nl = strchr(p, '\n');
                if (nl) *nl = '\0';
                char *tab = strchr(p, '\t');
                if (tab) {
                    *tab = '\0';
                    if (strcmp(p, cfg->client_tty) == 0 && tab[1]) {
                        snprintf(cur->current, sizeof(cur->current), "%s", tab + 1);
                        break;
                    }
                }
                if (!nl) break;
                p = nl + 1;
            }
        }
    }

    char tgt[140];
    if (cur->current[0]) {
        snprintf(tgt, sizeof(tgt), "=%s:", cur->current);
        const char *dm_args[] = { "display-message", "-t", tgt, "-p", "#{pane_id}" };
        if (capture_tmux_stdout(cfg, dm_args, 5, &out) && out.len > 0) {
            trim_nl(out.data);
            if (out.data[0] == '%') {
                snprintf(cur->pane_id, sizeof(cur->pane_id), "%s", out.data);
            }
        }
    }
    sb_free(&out);
}

/* Runs a non-modal bound tmux command (e.g. new-window, select-window, split-window)
 * WITHOUT closing the floating toast card, then refreshes the live target pane. */
static void run_bound_tmux_inplace(const TmuxCfg *cfg, NotifyOwned *cur, const char *tmux_cmd) {
    if (!tmux_cmd || !tmux_cmd[0]) return;
    bool bg = (strstr(tmux_cmd, "run-shell") != NULL);

    char *argv[16];
    int n = 0;
    argv[n++] = (char *)((cfg->tmux_bin && cfg->tmux_bin[0]) ? cfg->tmux_bin : "tmux");
    if (cfg->socket && cfg->socket[0]) {
        argv[n++] = (char *)"-L";
        argv[n++] = (char *)cfg->socket;
    }
    argv[n++] = (char *)"run-shell";
    if (bg) argv[n++] = (char *)"-b";
    argv[n++] = (char *)"-C";
    if (cur && cur->pane_id[0]) {
        argv[n++] = (char *)"-t";
        argv[n++] = (char *)cur->pane_id;
    }
    argv[n++] = (char *)tmux_cmd;
    argv[n] = NULL;

    pid_t pid = fork();
    if (pid < 0) return;
    if (pid == 0) {
        signal(SIGHUP, SIG_IGN);
        int devnull = open("/dev/null", O_RDWR);
        if (devnull >= 0) {
            dup2(devnull, STDIN_FILENO);
            dup2(devnull, STDOUT_FILENO);
            dup2(devnull, STDERR_FILENO);
            if (devnull > 2) close(devnull);
        }
        execvp(argv[0], argv);
        _exit(127);
    }
    int st = 0;
    while (waitpid(pid, &st, 0) < 0 && errno == EINTR) {}
    if (!bg) {
        refresh_live_target(cfg, cur);
    }
}

static size_t encode_key_bytes(const InputEvent *ev, uint8_t *dst, size_t cap) {
    if (!ev || ev->type != EV_KEY || cap == 0) return 0;
    if (ev->raw_len > 0) {
        size_t n = ev->raw_len;
        if (n > cap) n = cap;
        memcpy(dst, ev->raw, n);
        return n;
    }
    if (cap < 8) return 0;
    switch (ev->key) {
        case KEY_CHAR:
            if (ev->utf8[0]) {
                size_t n = strlen(ev->utf8);
                if (n > cap) n = cap;
                memcpy(dst, ev->utf8, n);
                return n;
            }
            if (ev->ch) { dst[0] = (uint8_t)ev->ch; return 1; }
            return 0;
        case KEY_ENTER:     dst[0] = '\r'; return 1;
        case KEY_ESC:       dst[0] = 0x1b; return 1;
        case KEY_TAB:       dst[0] = '\t'; return 1;
        case KEY_BACKSPACE: dst[0] = 0x7f; return 1;
        case KEY_CTRL:
            if (ev->ch >= 'a' && ev->ch <= 'z') {
                dst[0] = (uint8_t)(ev->ch - 'a' + 1);
                return 1;
            }
            return 0;
        case KEY_BACKTAB: memcpy(dst, "\x1b[Z",  3); return 3;
        case KEY_UP:      memcpy(dst, "\x1b[A",  3); return 3;
        case KEY_DOWN:    memcpy(dst, "\x1b[B",  3); return 3;
        case KEY_RIGHT:   memcpy(dst, "\x1b[C",  3); return 3;
        case KEY_LEFT:    memcpy(dst, "\x1b[D",  3); return 3;
        case KEY_HOME:    memcpy(dst, "\x1b[H",  3); return 3;
        case KEY_END:     memcpy(dst, "\x1b[F",  3); return 3;
        case KEY_DELETE:  memcpy(dst, "\x1b[3~", 4); return 4;
        case KEY_PGUP:    memcpy(dst, "\x1b[5~", 4); return 4;
        case KEY_PGDN:    memcpy(dst, "\x1b[6~", 4); return 4;
        default: return 0;
    }
}

/* Synchronously forwards raw keystroke bytes to the underlying pane in strict FIFO order
 * WITHOUT closing the floating notification card. */
static void forward_bytes_to_pane(const TmuxCfg *cfg, const char *pane_id,
                                  const uint8_t *bytes, size_t nbytes) {
    if (!pane_id || !pane_id[0] || !bytes || nbytes == 0) return;
    if (nbytes > 64) nbytes = 64;

    char hex[64][3];
    char *argv[80];
    int n = 0;
    argv[n++] = (char *)((cfg->tmux_bin && cfg->tmux_bin[0]) ? cfg->tmux_bin : "tmux");
    if (cfg->socket && cfg->socket[0]) {
        argv[n++] = (char *)"-L";
        argv[n++] = (char *)cfg->socket;
    }
    argv[n++] = (char *)"send-keys";
    argv[n++] = (char *)"-t";
    argv[n++] = (char *)pane_id;
    argv[n++] = (char *)"-H";
    for (size_t i = 0; i < nbytes; i++) {
        snprintf(hex[i], sizeof(hex[i]), "%02x", bytes[i]);
        argv[n++] = hex[i];
    }
    argv[n] = NULL;

    pid_t pid = fork();
    if (pid < 0) return;
    if (pid == 0) {
        int devnull = open("/dev/null", O_RDWR);
        if (devnull >= 0) {
            dup2(devnull, STDIN_FILENO);
            dup2(devnull, STDOUT_FILENO);
            dup2(devnull, STDERR_FILENO);
            if (devnull > 2) close(devnull);
        }
        execvp(argv[0], argv);
        _exit(127);
    }
    int st = 0;
    while (waitpid(pid, &st, 0) < 0 && errno == EINTR) {}
}

static void exec_action_after_close(const TmuxCfg *cfg, const char *action_cmd) {
    if (!action_cmd || !action_cmd[0]) return;
    signal(SIGHUP, SIG_IGN);

    char *argv[16];
    int n = 0;
    argv[n++] = (char *)((cfg->tmux_bin && cfg->tmux_bin[0]) ? cfg->tmux_bin : "tmux");
    if (cfg->socket && cfg->socket[0]) {
        argv[n++] = (char *)"-L";
        argv[n++] = (char *)cfg->socket;
    }
    argv[n++] = (char *)"display-popup";
    if (cfg->client_tty && cfg->client_tty[0]) {
        argv[n++] = (char *)"-c";
        argv[n++] = (char *)cfg->client_tty;
    }
    argv[n++] = (char *)"-C";
    argv[n++] = (char *)";";
    argv[n++] = (char *)"run-shell";
    argv[n++] = (char *)"-b";
    argv[n++] = (char *)action_cmd;
    argv[n] = NULL;
    execvp(argv[0], argv);
}

static void exec_tmux_cmd_after_close(const TmuxCfg *cfg, const char *pane_id, const char *tmux_cmd) {
    if (!tmux_cmd || !tmux_cmd[0]) return;
    signal(SIGHUP, SIG_IGN);

    char *argv[18];
    int n = 0;
    argv[n++] = (char *)((cfg->tmux_bin && cfg->tmux_bin[0]) ? cfg->tmux_bin : "tmux");
    if (cfg->socket && cfg->socket[0]) {
        argv[n++] = (char *)"-L";
        argv[n++] = (char *)cfg->socket;
    }
    argv[n++] = (char *)"display-popup";
    if (cfg->client_tty && cfg->client_tty[0]) {
        argv[n++] = (char *)"-c";
        argv[n++] = (char *)cfg->client_tty;
    }
    argv[n++] = (char *)"-C";
    argv[n++] = (char *)";";
    argv[n++] = (char *)"run-shell";
    argv[n++] = (char *)"-b";
    argv[n++] = (char *)"-C";
    if (pane_id && pane_id[0]) {
        argv[n++] = (char *)"-t";
        argv[n++] = (char *)pane_id;
    }
    argv[n++] = (char *)tmux_cmd;
    argv[n] = NULL;
    execvp(argv[0], argv);
}

static void exec_prefix_after_close(const TmuxCfg *cfg) {
    signal(SIGHUP, SIG_IGN);

    char *argv[16];
    int n = 0;
    argv[n++] = (char *)((cfg->tmux_bin && cfg->tmux_bin[0]) ? cfg->tmux_bin : "tmux");
    if (cfg->socket && cfg->socket[0]) {
        argv[n++] = (char *)"-L";
        argv[n++] = (char *)cfg->socket;
    }
    argv[n++] = (char *)"display-popup";
    if (cfg->client_tty && cfg->client_tty[0]) {
        argv[n++] = (char *)"-c";
        argv[n++] = (char *)cfg->client_tty;
    }
    argv[n++] = (char *)"-C";
    argv[n++] = (char *)";";
    argv[n++] = (char *)"switch-client";
    if (cfg->client_tty && cfg->client_tty[0]) {
        argv[n++] = (char *)"-c";
        argv[n++] = (char *)cfg->client_tty;
    }
    argv[n++] = (char *)"-T";
    argv[n++] = (char *)"prefix";
    argv[n] = NULL;
    execvp(argv[0], argv);
}

static int run_popup_inner(const TmuxCfg *cfg, const NotifyOpts *opts) {
    signal(SIGPIPE, SIG_IGN);
    if (!term_init(false, true)) return 1;

    char bg_hex[16] = {0}, fg_hex[16] = {0};
    tmux_query_theme_vars(cfg, bg_hex, sizeof(bg_hex), fg_hex, sizeof(fg_hex));
    Theme theme;
    theme_init(&theme, bg_hex, fg_hex, true);

    Screen sc;
    screen_init(&sc);
    StrBuf out;
    sb_init(&out, 4096);
    HitList hits;
    ui_hits_clear(&hits);

    NotifyOwned cur;
    notify_owned_from_opts(&cur, cfg, opts);

    /* Dynamically snapshot the live tmux root key table + prefix key so EVERY
     * global keybind (Ctrl+T, Ctrl+N, Ctrl+1..9, Ctrl+Left/Right, Ctrl+B, etc.)
     * works natively even while a toast is floating over the screen. */
    RootKeyTable kt;
    load_root_key_table(cfg, &kt);

    int def_w = 50, def_h = 6;
    NotifyOpts cur_view = notify_owned_view(&cur);
    notify_card_size(&cur_view, &def_w, &def_h);

    char sock_path[128] = {0};
    dev_t sock_dev = 0;
    ino_t sock_ino = 0;
    notify_socket_path(cfg, sock_path, sizeof(sock_path));
    int srv_fd = open_ipc_server(sock_path, &sock_dev, &sock_ino);

    int64_t remaining_ms = cur.duration_ms;
    int64_t last_tick_ms = term_now_ms();
    int64_t hover_until_ms = 0;

    bool card_hovered = false;
    int hov_kind = 0;
    int press_kind = 0;
    int last_secs = -1;
    bool dirty = true;

    bool do_action = false;
    bool do_prefix = false;
    char post_close_tmux_cmd[512] = {0};

    /* Serialized FIFO queue for non-closing rapid Ctrl+W / Ctrl+Shift+T / Resurrect clicks */
    QueueOp op_q[NOTIFY_QUEUE_CAP];
    int q_head = 0, q_tail = 0, q_count = 0;
    pid_t inflight_pid = -1;

    int cur_cols = def_w, cur_rows = def_h;
    term_get_size(&cur_cols, &cur_rows);

    for (;;) {
        /* Reap completed in-place close/reopen child & launch next queued op */
        if (inflight_pid > 0) {
            int st = 0;
            pid_t done = waitpid(inflight_pid, &st, WNOHANG);
            if (done > 0 || (done < 0 && errno == ECHILD)) {
                inflight_pid = -1;
            }
        }
        if (inflight_pid <= 0 && q_count > 0) {
            QueueOp next_op = op_q[q_head];
            q_head = (q_head + 1) % NOTIFY_QUEUE_CAP;
            q_count--;
            inflight_pid = spawn_queued_op(cfg, &cur, &next_op);
        }

        /* Drain any pending live IPC updates / dismiss commands */
        bool ipc_updated = false, ipc_dismiss = false;
        handle_ipc_clients(srv_fd, &cur, cur_cols, cur_rows, &ipc_updated, &ipc_dismiss);
        if (ipc_dismiss) {
            q_head = q_tail = q_count = 0;
            break;
        }
        if (ipc_updated) {
            cur_view = notify_owned_view(&cur);
            remaining_ms = cur.duration_ms;
            last_tick_ms = term_now_ms();
            last_secs = -1;
            dirty = true;
        }

        int64_t now = term_now_ms();
        if (card_hovered && now >= hover_until_ms) {
            card_hovered = false;
            hov_kind = 0;
            press_kind = 0;
            dirty = true;
        }
        if (!card_hovered && inflight_pid <= 0 && q_count == 0) {
            remaining_ms -= (now - last_tick_ms);
        }
        last_tick_ms = now;
        if (remaining_ms <= 0) break;

        int secs_left = (int)((remaining_ms + 999) / 1000);
        if (secs_left < 1) secs_left = 1;
        if (secs_left != last_secs) {
            last_secs = secs_left;
            dirty = true;
        }

        if (dirty) {
            term_get_size(&cur_cols, &cur_rows);
            screen_resize(&sc, cur_cols, cur_rows);
            cur_view = notify_owned_view(&cur);
            notify_draw_card(&sc, &theme, &hits, &cur_view, cur_cols, cur_rows,
                             card_hovered, hov_kind, press_kind, secs_left);
            if (screen_present(&sc, &theme, &out) > 0) {
                term_flush_frame(&out);
            }
            dirty = false;
        }

        int wait_ms = (inflight_pid > 0 || q_count > 0) ? 25
                    : ((card_hovered || remaining_ms > 80) ? 80 : (int)remaining_ms);
        if (wait_ms < 10) wait_ms = 10;

        InputEvent ev;
        bool ipc_ready = false;
        bool got_ev = term_poll_event_ex(wait_ms, &ev, srv_fd, &ipc_ready);
        if (ipc_ready) {
            bool u = false, d = false;
            handle_ipc_clients(srv_fd, &cur, cur_cols, cur_rows, &u, &d);
            if (d) {
                q_head = q_tail = q_count = 0;
                break;
            }
            if (u) {
                cur_view = notify_owned_view(&cur);
                remaining_ms = cur.duration_ms;
                last_tick_ms = term_now_ms();
                last_secs = -1;
                dirty = true;
            }
        }
        if (!got_ev) continue;
        if (ev.type == EV_EOF) break;
        if (ev.type == EV_RESIZE) { dirty = true; continue; }

        if (ev.type == EV_MOUSE) {
            const HitRegion *h = ui_hits_find(&hits, ev.mx, ev.my);
            int nk = h ? h->kind : 0;
            bool now_hov = (nk != 0);
            if (now_hov) hover_until_ms = term_now_ms() + 2500;
            if (now_hov != card_hovered || nk != hov_kind) {
                card_hovered = now_hov;
                hov_kind = nk;
                dirty = true;
            }
            if (ev.button == MOUSE_LEFT && ev.mouse_act == MOUSE_ACT_DOWN) {
                press_kind = hov_kind;
                dirty = true;
            } else if (ev.button == MOUSE_LEFT && ev.mouse_act == MOUSE_ACT_UP) {
                int act = (press_kind == hov_kind) ? press_kind : 0;
                if (press_kind != 0) { press_kind = 0; dirty = true; }
                cur_view = notify_owned_view(&cur);
                if (act == NHIT_ACTION && has_action(&cur_view)) {
                    if (action_opens_modal(cur.action_cmd)) {
                        do_action = true;
                        break;
                    }
                    /* Execute non-modal actions (e.g. Resurrect) in-place so the card updates cleanly */
                    if (q_count < NOTIFY_QUEUE_CAP) {
                        QueueOp *slot = &op_q[q_tail];
                        slot->kind = QOP_ACTION;
                        snprintf(slot->action_cmd, sizeof(slot->action_cmd), "%s", cur.action_cmd);
                        q_tail = (q_tail + 1) % NOTIFY_QUEUE_CAP;
                        q_count++;
                    }
                } else if (act == NHIT_CLOSE || act == NHIT_CARD || !h) {
                    break;
                }
            }
        } else if (ev.type == EV_KEY) {
            /* 1. Tmux prefix key (e.g. Ctrl+B) -> dismiss toast & enter native prefix key table */
            if (is_prefix_key(&kt, ev.tmux_key)) {
                do_prefix = true;
                break;
            }

            /* 2. Any bound global (`-T root`) tmux shortcut -> execute natively! */
            const char *bound_cmd = root_table_find(&kt, ev.tmux_key);
            if (bound_cmd) {
                if (root_cmd_is_purgatory_close(bound_cmd) && cfg->ctl_script && cfg->ctl_script[0]) {
                    if (q_count < NOTIFY_QUEUE_CAP) {
                        op_q[q_tail].kind = QOP_CLOSE;
                        op_q[q_tail].action_cmd[0] = '\0';
                        q_tail = (q_tail + 1) % NOTIFY_QUEUE_CAP;
                        q_count++;
                    }
                    continue;
                }
                if (root_cmd_is_purgatory_reopen(bound_cmd) && cfg->ctl_script && cfg->ctl_script[0]) {
                    if (q_count < NOTIFY_QUEUE_CAP) {
                        op_q[q_tail].kind = QOP_REOPEN;
                        op_q[q_tail].action_cmd[0] = '\0';
                        q_tail = (q_tail + 1) % NOTIFY_QUEUE_CAP;
                        q_count++;
                    }
                    continue;
                }
                if (root_cmd_needs_dismiss(bound_cmd)) {
                    snprintf(post_close_tmux_cmd, sizeof(post_close_tmux_cmd), "%s", bound_cmd);
                    break;
                }
                run_bound_tmux_inplace(cfg, &cur, bound_cmd);
                continue;
            }

            /* 3. Unbound normal typing -> batch consecutive unbound keys & forward to live pane */
            uint8_t batch[64];
            size_t blen = encode_key_bytes(&ev, batch, sizeof(batch));
            QueueOpKind deferred_op = QOP_NONE;
            const char *deferred_inplace_cmd = NULL;
            while (blen + 16 <= sizeof(batch)) {
                InputEvent next;
                if (!term_poll_event(0, &next)) break;
                if (next.type != EV_KEY) break;
                if (is_prefix_key(&kt, next.tmux_key)) {
                    do_prefix = true;
                    break;
                }
                const char *ncmd = root_table_find(&kt, next.tmux_key);
                if (ncmd) {
                    if (root_cmd_is_purgatory_close(ncmd) && cfg->ctl_script && cfg->ctl_script[0]) {
                        deferred_op = QOP_CLOSE;
                    } else if (root_cmd_is_purgatory_reopen(ncmd) && cfg->ctl_script && cfg->ctl_script[0]) {
                        deferred_op = QOP_REOPEN;
                    } else if (root_cmd_needs_dismiss(ncmd)) {
                        snprintf(post_close_tmux_cmd, sizeof(post_close_tmux_cmd), "%s", ncmd);
                    } else {
                        deferred_inplace_cmd = ncmd;
                    }
                    break;
                }
                blen += encode_key_bytes(&next, batch + blen, sizeof(batch) - blen);
            }
            if (blen > 0) {
                forward_bytes_to_pane(cfg, cur.pane_id, batch, blen);
            }
            if (deferred_op != QOP_NONE && q_count < NOTIFY_QUEUE_CAP) {
                op_q[q_tail].kind = deferred_op;
                op_q[q_tail].action_cmd[0] = '\0';
                q_tail = (q_tail + 1) % NOTIFY_QUEUE_CAP;
                q_count++;
            } else if (deferred_inplace_cmd) {
                run_bound_tmux_inplace(cfg, &cur, deferred_inplace_cmd);
            }
            if (do_prefix || post_close_tmux_cmd[0]) break;
        }
    }

    close_ipc_server(srv_fd, sock_path, sock_dev, sock_ino);
    sb_free(&out);
    screen_free(&sc);
    term_shutdown();

    if (do_prefix) {
        exec_prefix_after_close(cfg);
    } else if (post_close_tmux_cmd[0]) {
        exec_tmux_cmd_after_close(cfg, cur.pane_id, post_close_tmux_cmd);
    } else if (do_action && cur.action_cmd[0]) {
        exec_action_after_close(cfg, cur.action_cmd);
    }
    return 0;
}

static int launch_popup_toast(const TmuxCfg *cfg, const NotifyOpts *opts) {
    signal(SIGPIPE, SIG_IGN);
    if (!cfg->self_bin || !cfg->self_bin[0]) return 1;

    int w = 50, h = 6;
    notify_card_size(opts, &w, &h);

    /* Fast path: if a compatible toast is already visible on this client, update it in-place
     * over its Unix domain socket for 100% flicker-free transitions (zero popup teardown). */
    char sock_path[128] = {0};
    notify_socket_path(cfg, sock_path, sizeof(sock_path));
    StrBuf msg;
    sb_init(&msg, 512);
    encode_update_msg(cfg, opts, w, h, &msg);
    char reply[32] = {0};
    bool sent = send_ipc_message(sock_path, msg.data, msg.len, reply, sizeof(reply));
    sb_free(&msg);
    if (sent && strncmp(reply, "OK", 2) == 0) {
        return 0;
    }

    StrBuf cmd;
    sb_init(&cmd, 512);
    sb_append_sh_arg(&cmd, cfg->self_bin);
    sb_append_sh_arg(&cmd, "notify");
    sb_append_sh_arg(&cmd, "--popup-inner");
    sb_append_sh_arg(&cmd, "--tmux");
    sb_append_sh_arg(&cmd, (cfg->tmux_bin && cfg->tmux_bin[0]) ? cfg->tmux_bin : "tmux");
    sb_append_sh_arg(&cmd, "--primary");
    sb_append_sh_arg(&cmd, (cfg->primary && cfg->primary[0]) ? cfg->primary : "home");
    char gbuf[16];
    snprintf(gbuf, sizeof(gbuf), "%d", cfg->grace_limit);
    sb_append_sh_arg(&cmd, "--grace");
    sb_append_sh_arg(&cmd, gbuf);
    if (cfg->ctl_script && cfg->ctl_script[0]) {
        sb_append_sh_arg(&cmd, "--ctl");
        sb_append_sh_arg(&cmd, cfg->ctl_script);
    }
    if (cfg->socket && cfg->socket[0]) {
        sb_append_sh_arg(&cmd, "--socket");
        sb_append_sh_arg(&cmd, cfg->socket);
    }
    if (cfg->current && cfg->current[0]) {
        sb_append_sh_arg(&cmd, "--current");
        sb_append_sh_arg(&cmd, cfg->current);
    }
    if (cfg->client_tty && cfg->client_tty[0]) {
        sb_append_sh_arg(&cmd, "--client");
        sb_append_sh_arg(&cmd, cfg->client_tty);
    }
    sb_append_sh_arg(&cmd, "--level");
    sb_append_sh_arg(&cmd, level_to_str(opts->level));
    if (opts->icon && opts->icon[0]) {
        sb_append_sh_arg(&cmd, "--icon");
        sb_append_sh_arg(&cmd, opts->icon);
    }
    if (opts->context && opts->context[0]) {
        sb_append_sh_arg(&cmd, "--context");
        sb_append_sh_arg(&cmd, opts->context);
    }
    sb_append_sh_arg(&cmd, "--title");
    sb_append_sh_arg(&cmd, opts->title ? opts->title : "");
    if (has_body(opts)) {
        sb_append_sh_arg(&cmd, "--body");
        sb_append_sh_arg(&cmd, opts->body);
    }
    if (opts->action_key && opts->action_key[0]) {
        sb_append_sh_arg(&cmd, "--action-key");
        sb_append_sh_arg(&cmd, opts->action_key);
    }
    if (has_action(opts)) {
        sb_append_sh_arg(&cmd, "--action-label");
        sb_append_sh_arg(&cmd, opts->action_label);
        if (opts->action_hint && opts->action_hint[0]) {
            sb_append_sh_arg(&cmd, "--action-hint");
            sb_append_sh_arg(&cmd, opts->action_hint);
        }
        sb_append_sh_arg(&cmd, "--action-cmd");
        sb_append_sh_arg(&cmd, opts->action_cmd);
    }
    if (opts->pane_id && opts->pane_id[0]) {
        sb_append_sh_arg(&cmd, "--pane");
        sb_append_sh_arg(&cmd, opts->pane_id);
    }
    char dbuf[16];
    snprintf(dbuf, sizeof(dbuf), "%d", opts->duration_ms > 0 ? opts->duration_ms : 2800);
    sb_append_sh_arg(&cmd, "--duration");
    sb_append_sh_arg(&cmd, dbuf);

    char x_fmt[48], y_fmt[24], w_str[16], h_str[16];
    snprintf(x_fmt, sizeof(x_fmt), "#{e|-:#{client_width},%d}", w + 2);
    snprintf(y_fmt, sizeof(y_fmt), "%d", h + 2);
    snprintf(w_str, sizeof(w_str), "%d", w);
    snprintf(h_str, sizeof(h_str), "%d", h);

    if (!opts->sync_mode) {
        pid_t pid = fork();
        if (pid < 0) { sb_free(&cmd); return 1; }
        if (pid > 0) {
            int st = 0;
            waitpid(pid, &st, 0);
            sb_free(&cmd);
            return 0;
        }
        setsid();
        pid_t pid2 = fork();
        if (pid2 != 0) _exit(0);
        int devnull = open("/dev/null", O_RDWR);
        if (devnull >= 0) {
            dup2(devnull, STDIN_FILENO);
            dup2(devnull, STDOUT_FILENO);
            dup2(devnull, STDERR_FILENO);
            if (devnull > 2) close(devnull);
        }
    }

    char *argv[32];
    int n = 0;
    argv[n++] = (char *)((cfg->tmux_bin && cfg->tmux_bin[0]) ? cfg->tmux_bin : "tmux");
    if (cfg->socket && cfg->socket[0]) {
        argv[n++] = (char *)"-L";
        argv[n++] = (char *)cfg->socket;
    }
    argv[n++] = (char *)"display-popup";
    if (cfg->client_tty && cfg->client_tty[0]) {
        argv[n++] = (char *)"-c";
        argv[n++] = (char *)cfg->client_tty;
    }
    argv[n++] = (char *)"-C";
    argv[n++] = (char *)";";
    argv[n++] = (char *)"display-popup";
    if (cfg->client_tty && cfg->client_tty[0]) {
        argv[n++] = (char *)"-c";
        argv[n++] = (char *)cfg->client_tty;
    }
    argv[n++] = (char *)"-E";
    argv[n++] = (char *)"-B";
    argv[n++] = (char *)"-x";
    argv[n++] = x_fmt;
    argv[n++] = (char *)"-y";
    argv[n++] = y_fmt;
    argv[n++] = (char *)"-w";
    argv[n++] = w_str;
    argv[n++] = (char *)"-h";
    argv[n++] = h_str;
    argv[n++] = (char *)"-s";
    argv[n++] = (char *)"fg=terminal,bg=terminal";
    argv[n++] = cmd.data;
    argv[n] = NULL;

    execvp(argv[0], argv);
    sb_free(&cmd);
    _exit(127);
}

int notify_run(const TmuxCfg *cfg, const NotifyOpts *opts) {
    if (!cfg || !opts) return 1;
    if (opts->dismiss_mode) {
        signal(SIGPIPE, SIG_IGN);
        char sock_path[128] = {0};
        notify_socket_path(cfg, sock_path, sizeof(sock_path));
        char reply[16] = {0};
        send_ipc_message(sock_path, "CLOSE\n", 6, reply, sizeof(reply));
        return 0;
    }
    if (!opts->title || !opts->title[0]) return 1;
    if (opts->popup_inner) {
        return run_popup_inner(cfg, opts);
    }
    return launch_popup_toast(cfg, opts);
}
