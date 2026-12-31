#include "notify.h"
#include "../common/strbuf.h"
#include "../common/term.h"

#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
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
    if (w < 44) w = 44;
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

static size_t encode_key_bytes(const InputEvent *ev, uint8_t *dst, size_t cap) {
    if (!ev || ev->type != EV_KEY || cap < 8) return 0;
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

static int run_popup_inner(const TmuxCfg *cfg, const NotifyOpts *opts) {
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

    int def_w = 48, def_h = 6;
    notify_card_size(opts, &def_w, &def_h);

    int duration = (opts->duration_ms > 0) ? opts->duration_ms : 2800;
    int64_t remaining_ms = duration;
    int64_t last_tick_ms = term_now_ms();
    int64_t hover_until_ms = 0;

    bool card_hovered = false;
    int hov_kind = 0;
    int press_kind = 0;
    int last_secs = -1;
    bool dirty = true;

    bool do_action = false;
    bool do_picker = false;
    bool do_persist = false;
    bool do_reopen = false;
    bool do_close = false;
    bool do_quit = false;

    for (;;) {
        int64_t now = term_now_ms();
        if (card_hovered && now >= hover_until_ms) {
            card_hovered = false;
            hov_kind = 0;
            press_kind = 0;
            dirty = true;
        }
        if (!card_hovered) {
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
            int cols = def_w, rows = def_h;
            term_get_size(&cols, &rows);
            screen_resize(&sc, cols, rows);
            notify_draw_card(&sc, &theme, &hits, opts, cols, rows,
                             card_hovered, hov_kind, press_kind, secs_left);
            if (screen_present(&sc, &theme, &out) > 0) {
                term_flush_frame(&out);
            }
            dirty = false;
        }

        int wait_ms = (card_hovered || remaining_ms > 80) ? 80 : (int)remaining_ms;
        if (wait_ms < 10) wait_ms = 10;

        InputEvent ev;
        if (!term_poll_event(wait_ms, &ev)) continue;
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
                if (act == NHIT_ACTION && has_action(opts)) {
                    do_action = true;
                    break;
                }
                if (act == NHIT_CLOSE || act == NHIT_CARD || !h) {
                    break;
                }
            }
        } else if (ev.type == EV_KEY) {
            if (ev.key == KEY_CTRL && ev.ch == 's') {
                do_picker = true;
                break;
            }
            if (ev.key == KEY_CTRL && ev.ch == 'p') {
                do_persist = true;
                break;
            }
            if (ev.key == KEY_CTRL && ev.ch == 'w') {
                do_close = true;
                break;
            }
            if (ev.key == KEY_CTRL && ev.ch == 'q') {
                do_quit = true;
                break;
            }
            if (ev.key == KEY_CHAR && strcmp(ev.utf8, "\xee\x80\x95") == 0) {
                /* Ghostty Ctrl+Shift+T (U+E015) -> resurrect from purgatory */
                do_reopen = true;
                break;
            }
            uint8_t batch[64];
            size_t blen = encode_key_bytes(&ev, batch, sizeof(batch));
            while (blen + 8 <= sizeof(batch)) {
                InputEvent next;
                if (!term_poll_event(0, &next)) break;
                if (next.type == EV_KEY) {
                    if (next.key == KEY_CTRL && next.ch == 's') { do_picker = true; break; }
                    if (next.key == KEY_CTRL && next.ch == 'p') { do_persist = true; break; }
                    if (next.key == KEY_CTRL && next.ch == 'w') { do_close = true; break; }
                    if (next.key == KEY_CTRL && next.ch == 'q') { do_quit = true; break; }
                    if (next.key == KEY_CHAR && strcmp(next.utf8, "\xee\x80\x95") == 0) {
                        do_reopen = true;
                        break;
                    }
                    blen += encode_key_bytes(&next, batch + blen, sizeof(batch) - blen);
                } else {
                    break;
                }
            }
            if (blen > 0) {
                forward_bytes_to_pane(cfg, opts->pane_id, batch, blen);
            }
            if (do_picker || do_persist || do_reopen || do_close || do_quit) break;
        }
    }

    sb_free(&out);
    screen_free(&sc);
    term_shutdown();

    if (do_picker) {
        tmux_open_picker_popup(cfg);
    } else if (do_persist && cfg->ctl_script && cfg->ctl_script[0]) {
        StrBuf pcmd;
        sb_init(&pcmd, 256);
        if (cfg->socket && cfg->socket[0]) {
            sb_puts(&pcmd, "TMUX_SESSION_SOCKET=");
            sb_append_sh_quoted(&pcmd, cfg->socket);
            sb_putc(&pcmd, ' ');
        }
        sb_append_sh_arg(&pcmd, "zsh");
        sb_append_sh_arg(&pcmd, "-f");
        sb_append_sh_arg(&pcmd, cfg->ctl_script);
        sb_append_sh_arg(&pcmd, "persist-popup");
        if (cfg->current && cfg->current[0]) sb_append_sh_arg(&pcmd, cfg->current);
        if (cfg->client_tty && cfg->client_tty[0]) sb_append_sh_arg(&pcmd, cfg->client_tty);
        exec_action_after_close(cfg, pcmd.data);
        sb_free(&pcmd);
    } else if (do_reopen && cfg->ctl_script && cfg->ctl_script[0]) {
        StrBuf rcmd;
        sb_init(&rcmd, 256);
        if (cfg->socket && cfg->socket[0]) {
            sb_puts(&rcmd, "TMUX_SESSION_SOCKET=");
            sb_append_sh_quoted(&rcmd, cfg->socket);
            sb_putc(&rcmd, ' ');
        }
        sb_append_sh_arg(&rcmd, "zsh");
        sb_append_sh_arg(&rcmd, "-f");
        sb_append_sh_arg(&rcmd, cfg->ctl_script);
        sb_append_sh_arg(&rcmd, "reopen");
        sb_append_sh_arg(&rcmd, (cfg->current && cfg->current[0]) ? cfg->current : "");
        sb_append_sh_arg(&rcmd, (cfg->client_tty && cfg->client_tty[0]) ? cfg->client_tty : "");
        exec_action_after_close(cfg, rcmd.data);
        sb_free(&rcmd);
    } else if (do_close && cfg->ctl_script && cfg->ctl_script[0]) {
        StrBuf ccmd;
        sb_init(&ccmd, 256);
        if (cfg->socket && cfg->socket[0]) {
            sb_puts(&ccmd, "TMUX_SESSION_SOCKET=");
            sb_append_sh_quoted(&ccmd, cfg->socket);
            sb_putc(&ccmd, ' ');
        }
        sb_append_sh_arg(&ccmd, "zsh");
        sb_append_sh_arg(&ccmd, "-f");
        sb_append_sh_arg(&ccmd, cfg->ctl_script);
        sb_append_sh_arg(&ccmd, "close");
        sb_append_sh_arg(&ccmd, (cfg->current && cfg->current[0]) ? cfg->current : "");
        sb_append_sh_arg(&ccmd, "");
        sb_append_sh_arg(&ccmd, (opts->pane_id && opts->pane_id[0]) ? opts->pane_id : "");
        sb_append_sh_arg(&ccmd, (cfg->client_tty && cfg->client_tty[0]) ? cfg->client_tty : "");
        exec_action_after_close(cfg, ccmd.data);
        sb_free(&ccmd);
    } else if (do_quit && cfg->ctl_script && cfg->ctl_script[0]) {
        StrBuf qcmd;
        sb_init(&qcmd, 256);
        if (cfg->socket && cfg->socket[0]) {
            sb_puts(&qcmd, "TMUX_SESSION_SOCKET=");
            sb_append_sh_quoted(&qcmd, cfg->socket);
            sb_putc(&qcmd, ' ');
        }
        sb_append_sh_arg(&qcmd, "zsh");
        sb_append_sh_arg(&qcmd, "-f");
        sb_append_sh_arg(&qcmd, cfg->ctl_script);
        sb_append_sh_arg(&qcmd, "quit-session");
        sb_append_sh_arg(&qcmd, (cfg->current && cfg->current[0]) ? cfg->current : "");
        sb_append_sh_arg(&qcmd, (cfg->client_tty && cfg->client_tty[0]) ? cfg->client_tty : "");
        exec_action_after_close(cfg, qcmd.data);
        sb_free(&qcmd);
    } else if (do_action) {
        exec_action_after_close(cfg, opts->action_cmd);
    }
    return 0;
}

static int launch_popup_toast(const TmuxCfg *cfg, const NotifyOpts *opts) {
    if (!cfg->self_bin || !cfg->self_bin[0]) return 1;

    int w = 48, h = 6;
    notify_card_size(opts, &w, &h);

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
    if (!cfg || !opts || !opts->title || !opts->title[0]) return 1;
    if (opts->popup_inner) {
        return run_popup_inner(cfg, opts);
    }
    return launch_popup_toast(cfg, opts);
}
