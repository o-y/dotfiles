#include "persist.h"
#include "../common/strbuf.h"
#include "../common/term.h"
#include "../common/ui.h"

#include <ctype.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define PERSIST_MAX_LEN 32

enum {
    PHIT_CONFIRM = 1,
    PHIT_CANCEL,
    PHIT_CLEAR,
    PHIT_INPUT,
    PHIT_ANY_CLOSE,
    PHIT_PICKER
};

PersistValidStatus persist_validate_name(const char *candidate,
                                         const char *current,
                                         SessionKind current_kind,
                                         const char *primary,
                                         const SessionList *sessions,
                                         char *msg_out,
                                         size_t msg_sz) {
    if (!candidate || !candidate[0]) {
        if (msg_out) snprintf(msg_out, msg_sz, "type a lowercase name (spaces become '-')");
        return PVAL_EMPTY;
    }
    if (primary && strcmp(candidate, primary) == 0) {
        if (msg_out) snprintf(msg_out, msg_sz, "✗ '%s' is reserved for primary", primary);
        return PVAL_RESERVED_PRIMARY;
    }
    if ((int)strlen(candidate) > PERSIST_MAX_LEN) {
        if (msg_out) snprintf(msg_out, msg_sz, "✗ name is too long (max %d chars)", PERSIST_MAX_LEN);
        return PVAL_TOO_LONG;
    }
    if (!tmux_valid_session_name(candidate, PERSIST_MAX_LEN)) {
        if (msg_out) snprintf(msg_out, msg_sz, "✗ start with a-z/0-9; use a-z, 0-9, '-' or '_'");
        return PVAL_INVALID_CHARS;
    }
    if (sessions && (!current || strcmp(candidate, current) != 0)) {
        for (int i = 0; i < sessions->count; i++) {
            if (strcmp(sessions->items[i].name, candidate) == 0) {
                if (msg_out) snprintf(msg_out, msg_sz, "✗ session '%s' already exists", candidate);
                return PVAL_EXISTS;
            }
        }
    }
    if (current_kind == SESS_PERSISTED && current && strcmp(candidate, current) == 0) {
        if (msg_out) snprintf(msg_out, msg_sz, "• already persisted — type a new name");
        return PVAL_UNCHANGED;
    }
    if (msg_out) {
        snprintf(msg_out, msg_sz,
                 current_kind == SESS_PERSISTED ? "✓ ready — press enter to rename"
                                                : "✓ ready — press enter to persist");
    }
    return PVAL_OK;
}

static void draw_primary_card(Screen *sc, const Theme *t, HitList *hits,
                              int ox, int oy, int cw, int ch,
                              const char *name, bool framed, int hov_kind, int press_kind) {
    ui_hits_clear(hits);
    Rgb bg = framed ? t->surface_menu : (Rgb){0};
    CellStyle bg_st = style_make(t, t->fg, 39, bg, 49, ATTR_NONE);

    if (framed) {
        if (t->truecolor) {
            Rgb shadow = theme_mix(t->bg, (Rgb){0, 0, 0, true}, 0.55);
            CellStyle sh_st = style_make(t, t->fg, 39, shadow, 49, ATTR_NONE);
            screen_fill_rect(sc, ox + 1, oy + ch, cw, 1, sh_st);
            screen_fill_rect(sc, ox + cw, oy + 1, 1, ch, sh_st);
        }
        CellStyle bd = style_make(t, t->ansi[4], 34, bg, 49, ATTR_NONE);
        screen_box(sc, ox, oy, cw, ch, bd, bg_st, true);
        const char *ptitle = " PERSIST SESSION ";
        int ptw = utf8_str_width(ptitle);
        screen_put_str(sc, ox + (cw - ptw) / 2, oy, ptw, ptitle,
                       style_make(t, t->fg, 39, bg, 49, ATTR_BOLD));
    } else {
        screen_clear(sc, bg_st);
    }

    int ix = ox + 3;
    int iy = oy + (framed ? 2 : 1);
    int inner_w = cw - 6;

    /* Hero chip + calm status badge */
    int w = ui_draw_chip(sc, t, ix, iy, CHIP_ACCENT, "󰋜", name, bg);
    screen_put_str(sc, ix + w + 2, iy, inner_w - w - 2, "is your primary session",
                   style_make(t, t->fg, 39, bg, 49, ATTR_NONE));

    CellStyle sub = style_make(t, t->fg_sub, 37, bg, 49, ATTR_NONE);
    screen_put_str(sc, ix, iy + 2, inner_w, "Stays alive when you close this window and", sub);
    screen_put_str(sc, ix, iy + 3, inner_w, "resumes automatically next time you open one.", sub);

    /* Primary action pill first, followed by quiet clickable inline close hint */
    int btn_y = iy + 5;
    int bx = ix;
    if (!framed) {
        bx += ui_draw_action(sc, t, hits, bx, btn_y, "^s", NULL, "sessions",
                             BTN_DEFAULT, hov_kind == PHIT_PICKER, press_kind == PHIT_PICKER,
                             bg, PHIT_PICKER, 0) + 2;
    }
    const char *hint = framed ? "press any key to close" : "or press any key to close";
    int hw = utf8_str_width(hint);
    bool h_hot = (hov_kind == PHIT_ANY_CLOSE || press_kind == PHIT_ANY_CLOSE);
    screen_put_str(sc, bx, btn_y, ix + inner_w - bx, hint,
                   style_make(t, h_hot ? t->fg_sub : t->fg_muted, h_hot ? 37 : 90, bg, 49, ATTR_NONE));
    ui_hits_add(hits, bx, btn_y, hw, 1, PHIT_ANY_CLOSE, 0, 0);
}

static void draw_persist_form(Screen *sc, const Theme *t, HitList *hits,
                              int ox, int oy, int cw, int ch,
                              const char *current, SessionKind kind,
                              const char *input, int cursor,
                              PersistValidStatus st, const char *msg,
                              bool framed, int hov_kind, int press_kind) {
    ui_hits_clear(hits);
    Rgb bg = framed ? t->surface_menu : (Rgb){0};
    CellStyle bg_st = style_make(t, t->fg, 39, bg, 49, ATTR_NONE);

    if (framed) {
        if (t->truecolor) {
            Rgb shadow = theme_mix(t->bg, (Rgb){0, 0, 0, true}, 0.55);
            CellStyle sh_st = style_make(t, t->fg, 39, shadow, 49, ATTR_NONE);
            screen_fill_rect(sc, ox + 1, oy + ch, cw, 1, sh_st);
            screen_fill_rect(sc, ox + cw, oy + 1, 1, ch, sh_st);
        }
        CellStyle bd = style_make(t, t->ansi[4], 34, bg, 49, ATTR_NONE);
        screen_box(sc, ox, oy, cw, ch, bd, bg_st, true);
        const char *ptitle = " PERSIST SESSION ";
        int ptw = utf8_str_width(ptitle);
        screen_put_str(sc, ox + (cw - ptw) / 2, oy, ptw, ptitle,
                       style_make(t, t->fg, 39, bg, 49, ATTR_BOLD));
    } else {
        screen_clear(sc, bg_st);
    }

    int ix = ox + 3;
    int iy = oy + (framed ? 2 : 1);
    int inner_w = cw - 6;
    if (inner_w < 30) inner_w = 30;

    /* Subtitle */
    screen_put_str(sc, ix, iy, inner_w,
                   kind == SESS_PERSISTED ? "Rename persisted session" : "Promote ephemeral session",
                   style_make(t, t->fg_sub, 37, bg, 49, ATTR_NONE));

    /* Source -> Target pill chips */
    char dcur[24], dnew[28];
    utf8_truncate(current, 14, dcur, sizeof(dcur));
    utf8_truncate(input[0] ? input : "name", 20, dnew, sizeof(dnew));

    ChipStyle src_st = (kind == SESS_PERSISTED) ? CHIP_ACCENT : CHIP_MUTED;
    ChipStyle dst_st = CHIP_SUBTLE;
    if (input[0]) {
        if (st == PVAL_OK)             dst_st = CHIP_ACCENT;
        else if (st == PVAL_UNCHANGED) dst_st = CHIP_WARN;
        else                           dst_st = CHIP_DANGER;
    }

    int px = ix;
    px += ui_draw_chip(sc, t, px, iy + 1, src_st, kind == SESS_PERSISTED ? "󰐃" : "󰊠", dcur, bg);
    px += screen_put_str(sc, px, iy + 1, 8, "  ──▶  ", style_make(t, t->fg_muted, 90, bg, 49, ATTR_NONE));
    ui_draw_chip(sc, t, px, iy + 1, dst_st, "󰐃", dnew, bg);

    /* Rounded input box with transparent interior (no dark fill) & live status border */
    Rgb bcol = theme_mix(t->border_dim, t->ansi[4], 0.30);
    int bansi = 90;
    if (st == PVAL_OK)                { bcol = t->ansi[2]; bansi = 32; }
    else if (st == PVAL_UNCHANGED)    { bcol = t->ansi[3]; bansi = 33; }
    else if (st != PVAL_EMPTY)        { bcol = t->ansi[1]; bansi = 31; }
    else if (hov_kind == PHIT_INPUT)  { bcol = t->ansi[4]; bansi = 34; }

    int box_y = iy + 3;
    Rgb field_bg = bg; /* transparent — matches modal/terminal background */
    CellStyle bd_st = style_make(t, bcol, bansi, bg, 49, ATTR_NONE);
    CellStyle fl_st = style_make(t, t->fg, 39, field_bg, 49, ATTR_NONE);
    screen_box(sc, ix, box_y, inner_w, 3, bd_st, fl_st, true);
    ui_hits_add(hits, ix, box_y, inner_w, 3, PHIT_INPUT, 0, 0);

    int fx = ix + 2;
    screen_put_str(sc, fx, box_y + 1, 3, "❯ ", style_make(t, t->ansi[4], 34, field_bg, 49, ATTR_BOLD));
    fx += 2;

    int text_budget = inner_w - 6;
    int len = (int)strlen(input);
    if (len == 0) {
        screen_set_cell(sc, fx++, box_y + 1, " ", 1, 1, style_make(t, t->fg, 39, field_bg, 49, ATTR_REVERSE));
        screen_put_str(sc, fx, box_y + 1, text_budget - 1, "session-name",
                       style_make(t, t->fg_muted, 37, field_bg, 49, ATTR_NONE));
    } else {
        CellStyle txt_st = style_make(t, t->fg, 39, field_bg, 49, ATTR_BOLD);
        CellStyle cur_st = style_make(t, t->fg, 39, field_bg, 49, (uint8_t)(ATTR_BOLD | ATTR_REVERSE));
        for (int i = 0; i < len && i < text_budget - 1; i++) {
            char c = input[i];
            screen_set_cell(sc, fx + i, box_y + 1, &c, 1, 1, (i == cursor) ? cur_st : txt_st);
        }
        if (cursor >= len && len < text_budget) {
            screen_set_cell(sc, fx + len, box_y + 1, " ", 1, 1, cur_st);
        }
    }

    /* Validation feedback */
    Rgb mcol = t->fg_muted;
    int mansi = 37;
    if (st == PVAL_OK)             { mcol = t->ansi[2]; mansi = 32; }
    else if (st == PVAL_UNCHANGED) { mcol = t->ansi[3]; mansi = 33; }
    else if (st != PVAL_EMPTY)     { mcol = t->ansi[1]; mansi = 31; }
    char mbuf[80];
    utf8_truncate(msg, inner_w, mbuf, sizeof(mbuf));
    screen_put_str(sc, ix, box_y + 3, inner_w, mbuf, style_make(t, mcol, mansi, bg, 49, ATTR_NONE));

    /* Rounded tactile pill buttons */
    int btn_y = box_y + 5;
    int bx = ix;
    bx += ui_draw_action(sc, t, hits, bx, btn_y, UI_ENTER_GLYPH, NULL, "confirm",
                         st == PVAL_OK ? BTN_ACCENT : BTN_DEFAULT,
                         hov_kind == PHIT_CONFIRM, press_kind == PHIT_CONFIRM,
                         bg, PHIT_CONFIRM, 0) + 2;
    bx += ui_draw_action(sc, t, hits, bx, btn_y, "esc", NULL, "cancel",
                         BTN_DEFAULT, hov_kind == PHIT_CANCEL, press_kind == PHIT_CANCEL,
                         bg, PHIT_CANCEL, 0) + 2;
    bx += ui_draw_action(sc, t, hits, bx, btn_y, "^u", NULL, "clear",
                         BTN_GHOST, hov_kind == PHIT_CLEAR, press_kind == PHIT_CLEAR,
                         bg, PHIT_CLEAR, 0) + 1;
    if (!framed && bx + 13 <= ix + inner_w) {
        ui_draw_action(sc, t, hits, bx, btn_y, "^s", NULL, "sessions",
                       BTN_GHOST, hov_kind == PHIT_PICKER, press_kind == PHIT_PICKER,
                       bg, PHIT_PICKER, 0);
    }
}

static bool run_persist_loop(const TmuxCfg *cfg,
                             const Theme *theme,
                             Screen *sc,
                             const SessionList *sessions,
                             const char *target_session,
                             bool framed,
                             char *out_new_name,
                             size_t out_sz,
                             bool *out_open_picker) {
    if (out_open_picker) *out_open_picker = false;
    const char *primary = (cfg->primary && cfg->primary[0]) ? cfg->primary : "home";
    SessionKind kind = (strcmp(target_session, primary) == 0) ? SESS_PRIMARY : SESS_PERSISTED;
    for (int i = 0; i < sessions->count; i++) {
        if (strcmp(sessions->items[i].name, target_session) == 0) {
            kind = sessions->items[i].kind;
            break;
        }
    }

    StrBuf out;
    sb_init(&out, 4096);
    HitList hits;
    ui_hits_clear(&hits);

    char input[64] = {0};
    int cursor = 0;
    int hov_kind = 0, press_kind = 0;
    bool result = false;
    bool dirty = true;

    for (;;) {
        if (dirty) {
            int cols = 62, rows = 13;
            term_get_size(&cols, &rows);
            screen_resize(sc, cols, rows);

            int cw = framed ? (cols < 58 ? cols - 2 : 56) : cols;
            int ch = framed ? (kind == SESS_PRIMARY ? 10 : 12) : rows;
            int ox = framed ? (cols - cw) / 2 + 1 : 1;
            int oy = framed ? (rows - ch) / 2 + 1 : 1;

            if (kind == SESS_PRIMARY) {
                draw_primary_card(sc, theme, &hits, ox, oy, cw, ch,
                                  target_session, framed, hov_kind, press_kind);
            } else {
                char msg[128];
                PersistValidStatus st = persist_validate_name(input, target_session, kind, primary,
                                                              sessions, msg, sizeof(msg));
                draw_persist_form(sc, theme, &hits, ox, oy, cw, ch,
                                  target_session, kind, input, cursor, st, msg,
                                  framed, hov_kind, press_kind);
            }
            if (screen_present(sc, theme, &out) > 0) {
                term_flush_frame(&out);
            }
            dirty = false;
        }

        InputEvent ev;
        if (!term_poll_event(250, &ev)) continue;
        if (ev.type == EV_EOF) break;
        if (ev.type == EV_RESIZE) { dirty = true; continue; }

        if (kind == SESS_PRIMARY) {
            if (ev.type == EV_KEY) {
                if (ev.key == KEY_CTRL && ev.ch == 's') {
                    if (out_open_picker) *out_open_picker = true;
                }
                break;
            }
            if (ev.type == EV_MOUSE) {
                const HitRegion *h = ui_hits_find(&hits, ev.mx, ev.my);
                int nk = h ? h->kind : 0;
                if (nk != hov_kind) { hov_kind = nk; dirty = true; }
                if (ev.button == MOUSE_LEFT && ev.mouse_act == MOUSE_ACT_DOWN) {
                    press_kind = hov_kind; dirty = true;
                } else if (ev.button == MOUSE_LEFT && ev.mouse_act == MOUSE_ACT_UP) {
                    int prev_press = press_kind;
                    int act = (press_kind == hov_kind) ? press_kind : 0;
                    if (press_kind != 0) { press_kind = 0; dirty = true; }
                    if (act == PHIT_PICKER) {
                        if (out_open_picker) *out_open_picker = true;
                        break;
                    } else if (act == PHIT_ANY_CLOSE || prev_press == 0) {
                        break;
                    }
                }
            }
            continue;
        }

        bool trigger_confirm = false;

        if (ev.type == EV_MOUSE) {
            const HitRegion *h = ui_hits_find(&hits, ev.mx, ev.my);
            int nk = h ? h->kind : 0;
            if (nk != hov_kind) { hov_kind = nk; dirty = true; }
            if (ev.button == MOUSE_LEFT && ev.mouse_act == MOUSE_ACT_DOWN) {
                press_kind = hov_kind; dirty = true;
            } else if (ev.button == MOUSE_LEFT && ev.mouse_act == MOUSE_ACT_UP) {
                int act = (press_kind == hov_kind) ? press_kind : 0;
                if (press_kind != 0) { press_kind = 0; dirty = true; }
                if (act == PHIT_CONFIRM) trigger_confirm = true;
                else if (act == PHIT_CANCEL) break;
                else if (act == PHIT_CLEAR) { input[0] = '\0'; cursor = 0; dirty = true; }
                else if (act == PHIT_PICKER) {
                    if (out_open_picker) *out_open_picker = true;
                    break;
                }
                else if (framed && !h) break;
            }
        } else if (ev.type == EV_KEY) {
            int len = (int)strlen(input);
            dirty = true;
            if (ev.key == KEY_ESC || (ev.key == KEY_CTRL && ev.ch == 'c')) {
                break;
            } else if (ev.key == KEY_CTRL && ev.ch == 's') {
                if (out_open_picker) *out_open_picker = true;
                break;
            } else if (ev.key == KEY_ENTER) {
                trigger_confirm = true;
            } else if (ev.key == KEY_LEFT) {
                if (cursor > 0) cursor--;
            } else if (ev.key == KEY_RIGHT) {
                if (cursor < len) cursor++;
            } else if (ev.key == KEY_HOME || (ev.key == KEY_CTRL && ev.ch == 'a')) {
                cursor = 0;
            } else if (ev.key == KEY_END || (ev.key == KEY_CTRL && ev.ch == 'e')) {
                cursor = len;
            } else if (ev.key == KEY_BACKSPACE) {
                if (cursor > 0) {
                    memmove(input + cursor - 1, input + cursor, (size_t)(len - cursor + 1));
                    cursor--;
                }
            } else if (ev.key == KEY_DELETE) {
                if (cursor < len) {
                    memmove(input + cursor, input + cursor + 1, (size_t)(len - cursor));
                }
            } else if (ev.key == KEY_CTRL && ev.ch == 'u') {
                input[0] = '\0'; cursor = 0;
            } else if (ev.key == KEY_CTRL && ev.ch == 'w') {
                int i = cursor;
                while (i > 0 && (input[i - 1] == '-' || input[i - 1] == '_')) i--;
                while (i > 0 && input[i - 1] != '-' && input[i - 1] != '_') i--;
                memmove(input + i, input + cursor, (size_t)(len - cursor + 1));
                cursor = i;
            } else if (ev.key == KEY_CHAR && ev.ch) {
                char c = ev.ch;
                if (c == ' ') {
                    if (cursor > 0 && len < PERSIST_MAX_LEN && input[cursor - 1] != '-') {
                        memmove(input + cursor + 1, input + cursor, (size_t)(len - cursor + 1));
                        input[cursor++] = '-';
                    }
                } else if (isalnum((unsigned char)c) || c == '-' || c == '_') {
                    if (len < PERSIST_MAX_LEN) {
                        memmove(input + cursor + 1, input + cursor, (size_t)(len - cursor + 1));
                        input[cursor++] = (char)tolower((unsigned char)c);
                    }
                }
            }
        }

        if (trigger_confirm) {
            PersistValidStatus st = persist_validate_name(input, target_session, kind, primary,
                                                          sessions, NULL, 0);
            if (st == PVAL_OK && tmux_persist_session(cfg, target_session, input)) {
                if (out_new_name && out_sz) snprintf(out_new_name, out_sz, "%s", input);
                result = true;
                break;
            }
        }
    }

    sb_free(&out);
    return result;
}

bool persist_run_modal(const TmuxCfg *cfg,
                       const Theme *theme,
                       Screen *sc,
                       const SessionList *sessions,
                       const char *target_session,
                       char *out_new_name,
                       size_t out_sz) {
    return run_persist_loop(cfg, theme, sc, sessions, target_session, true,
                            out_new_name, out_sz, NULL);
}

int persist_run(const TmuxCfg *cfg) {
    SessionList sessions;
    session_list_init(&sessions);
    if (!tmux_load_all(cfg, &sessions) || sessions.count == 0) {
        session_list_free(&sessions);
        return 1;
    }

    const char *target = cfg->current;
    if (!target || !target[0]) target = sessions.items[0].name;

    if (!term_init(false, true)) {
        session_list_free(&sessions);
        return 1;
    }

    char bg_hex[16] = {0}, fg_hex[16] = {0};
    tmux_query_theme_vars(cfg, bg_hex, sizeof(bg_hex), fg_hex, sizeof(fg_hex));
    Theme theme;
    theme_init(&theme, bg_hex, fg_hex, true);

    Screen sc;
    screen_init(&sc);
    bool open_picker = false;
    run_persist_loop(cfg, &theme, &sc, &sessions, target, false, NULL, 0, &open_picker);
    screen_free(&sc);

    term_shutdown();
    session_list_free(&sessions);

    if (open_picker) {
        TmuxCfg pcfg = *cfg;
        pcfg.current = target;
        tmux_open_picker_popup(&pcfg);
    }
    return 0;
}
