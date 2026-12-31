#include "picker.h"
#include "../common/screen.h"
#include "../common/strbuf.h"
#include "../common/term.h"
#include "../common/theme.h"
#include "../common/ui.h"
#include "../persist/persist.h"

#include <ctype.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#define HOVER_DEBOUNCE_MS 360
#define TOAST_DURATION_MS 2400

typedef enum {
    FILT_ALL = 0,
    FILT_PERSISTED,
    FILT_EPHEMERAL,
    FILT_PURGATORY
} FilterMode;

typedef enum {
    FOCUS_SIDEBAR = 0,
    FOCUS_ACTIONS,
    FOCUS_TABS
} FocusZone;

typedef enum {
    ACT_SWITCH = 0,
    ACT_PERSIST,
    ACT_DEMOTE,
    ACT_KILL
} InspectorAction;

typedef enum {
    HIT_NONE = 0,
    HIT_SEARCH_BAR,
    HIT_SEARCH_CLEAR,
    HIT_FILTER_ALL,
    HIT_FILTER_PERSISTED,
    HIT_FILTER_EPHEMERAL,
    HIT_FILTER_PURGATORY,
    HIT_SESSION_ROW,
    HIT_TAB_ROW,
    HIT_PREVIEW_PANE,
    HIT_BTN_SWITCH,
    HIT_BTN_PERSIST,
    HIT_BTN_DEMOTE,
    HIT_BTN_KILL,
    HIT_BTN_KILL_CONFIRM,
    HIT_BTN_KILL_CANCEL,
    HIT_BTN_NEW,
    HIT_BTN_REOPEN,
    HIT_BTN_PRUNE,
    HIT_CTX_ITEM,
    HIT_CTX_BACKDROP,
    HIT_NEW_CONFIRM,
    HIT_NEW_CANCEL
} HitKind;

typedef enum {
    CTX_NONE = 0,
    CTX_SESSION,
    CTX_TAB
} CtxMenuKind;

typedef enum {
    CTX_ACT_SWITCH = 1,
    CTX_ACT_PERSIST,
    CTX_ACT_DEMOTE,
    CTX_ACT_NEW_TAB,
    CTX_ACT_KILL_SESS,
    CTX_ACT_JUMP_TAB,
    CTX_ACT_CLOSE_TAB
} CtxAction;

typedef struct {
    const char *icon;
    const char *label;
    const char *shortcut;
    CtxAction   action;
    bool        danger;
    bool        separator_before;
} CtxItem;

typedef struct {
    int sess_idx;
    int score;
} VisibleRow;

typedef struct {
    const TmuxCfg *cfg;
    Theme          theme;
    Screen         screen;
    SessionList    sessions;

    FilterMode  filter;
    FocusZone   focus;
    int         action_idx;
    int         kill_confirm_idx; /* 0 = Confirm, 1 = Cancel */
    char        query[64];
    bool        search_focused;
    VisibleRow *vis;
    int         vis_count;
    int         vis_cap;
    int         selected;
    int         scroll_top;

    /* Hover preview debounce */
    int         hover_cand_idx;
    int64_t     hover_since_ms;
    int         preview_sess_idx;
    int         preview_win_pos;
    int         tab_scroll_top;

    /* Cached pane preview */
    char        prev_cache_sess[65];
    int         prev_cache_win;
    PreviewBuf  prev_buf;
    int         prev_scroll;

    /* Interactive hit / press state */
    HitList     hits;
    int         hov_kind;
    int         hov_id;
    int         press_kind;
    int         press_id;

    char        confirm_kill[65];

    /* Right-click context menu */
    CtxMenuKind ctx_kind;
    int         ctx_x;
    int         ctx_y;
    int         ctx_sess_idx;
    int         ctx_tab_pos;
    int         ctx_sel;
    CtxItem     ctx_items[8];
    int         ctx_count;

    /* Inline "New Session" micro-modal */
    bool        new_modal_open;
    char        new_input[48];

    /* Status toast */
    char        toast[96];
    int64_t     toast_until_ms;
    bool        toast_is_err;

    /* Layout rects for mouse wheel targeting */
    int         left_x, left_y, left_w, left_h;
    int         right_x, right_y, right_w, right_h;
    int         tabs_y0, tabs_y1;

    bool        dirty;
    bool        running;
    bool        do_attach;
    char        attach_sess[65];
    int         attach_win;
} PickerState;

int picker_fuzzy_score(const char *query, const char *candidate) {
    if (!query || !query[0]) return 0;
    if (!candidate || !candidate[0]) return -1;

    int score = 0;
    int consec = 0;
    const char *q = query;
    const char *c = candidate;
    bool prev_boundary = true;

    while (*q && *c) {
        char qc = (char)tolower((unsigned char)*q);
        char cc = (char)tolower((unsigned char)*c);
        if (qc == cc) {
            score += 12;
            if (prev_boundary) score += 14;
            if (c == candidate) score += 24;
            consec++;
            if (consec > 1) score += consec * 10;
            q++;
        } else {
            if (q > query) score -= 1;
            consec = 0;
        }
        prev_boundary = (*c == '-' || *c == '_' || *c == '/' || *c == ' ');
        c++;
    }
    if (*q != '\0') return -1;
    return score < 0 ? 0 : score;
}

static void set_toast(PickerState *st, const char *msg, bool is_err) {
    snprintf(st->toast, sizeof(st->toast), "%s", msg ? msg : "");
    st->toast_is_err = is_err;
    st->toast_until_ms = term_now_ms() + TOAST_DURATION_MS;
    st->dirty = true;
}

static int session_match_score(const TmuxSession *s, const char *query) {
    if (!query || !query[0]) return 0;
    int best = picker_fuzzy_score(query, s->name);
    if (best >= 0) best += 40;
    for (int i = 0; i < s->n_windows; i++) {
        int sc = picker_fuzzy_score(query, s->windows[i].cmd);
        if (sc > best) best = sc;
        int sp = picker_fuzzy_score(query, s->windows[i].path);
        if (sp >= 0 && sp - 10 > best) best = sp - 10;
    }
    return best;
}

static int cmp_vis_by_score(const void *va, const void *vb) {
    const VisibleRow *a = (const VisibleRow *)va;
    const VisibleRow *b = (const VisibleRow *)vb;
    if (a->score != b->score) return b->score - a->score;
    return a->sess_idx - b->sess_idx;
}

static bool is_purg_window(const TmuxSession *s) {
    return s && (s->kind == SESS_PURGATORY_PANE || s->kind == SESS_PURGATORY_TAB);
}

static bool is_in_purgatory(const TmuxSession *s) {
    return s && (is_purg_window(s) || (s->attached == 0 && s->expires_at > 0));
}

static void rebuild_visible(PickerState *st, const char *preserve_name) {
    if (st->filter == FILT_PURGATORY && st->sessions.n_purgatory == 0) {
        st->filter = FILT_ALL;
    }
    st->vis_count = 0;
    if (st->sessions.count > st->vis_cap) {
        st->vis_cap = st->sessions.count + 8;
        st->vis = realloc(st->vis, (size_t)st->vis_cap * sizeof(VisibleRow));
    }

    for (int i = 0; i < st->sessions.count; i++) {
        const TmuxSession *s = &st->sessions.items[i];
        bool purg = is_in_purgatory(s);
        if (st->filter == FILT_PERSISTED && (purg || s->kind == SESS_EPHEMERAL)) continue;
        if (st->filter == FILT_EPHEMERAL && (purg || s->kind != SESS_EPHEMERAL)) continue;
        if (st->filter == FILT_PURGATORY && !purg) continue;

        int sc = session_match_score(s, st->query);
        if (sc < 0 && s->purg_origin[0]) sc = picker_fuzzy_score(st->query, s->purg_origin);
        if (sc < 0) continue;
        st->vis[st->vis_count++] = (VisibleRow){ .sess_idx = i, .score = sc };
    }

    if (st->query[0] && st->vis_count > 1) {
        qsort(st->vis, (size_t)st->vis_count, sizeof(VisibleRow), cmp_vis_by_score);
    }

    int new_sel = 0;
    if (preserve_name && preserve_name[0]) {
        for (int i = 0; i < st->vis_count; i++) {
            if (strcmp(st->sessions.items[st->vis[i].sess_idx].name, preserve_name) == 0) {
                new_sel = i;
                break;
            }
        }
    } else if (st->selected >= 0 && st->selected < st->vis_count) {
        new_sel = st->selected;
    } else if (st->vis_count > 0 && st->selected >= st->vis_count) {
        new_sel = st->vis_count - 1;
    }

    st->selected = (st->vis_count > 0) ? new_sel : -1;
    st->preview_sess_idx = (st->selected >= 0) ? st->vis[st->selected].sess_idx : -1;
    st->preview_win_pos = 0;
    st->tab_scroll_top = 0;
    if (st->preview_sess_idx >= 0) {
        const TmuxSession *ps = &st->sessions.items[st->preview_sess_idx];
        for (int w = 0; w < ps->n_windows; w++) {
            if (ps->windows[w].active) { st->preview_win_pos = w; break; }
        }
    }
    st->hover_cand_idx = -1;
    st->prev_scroll = 0;
    st->dirty = true;
}

static void refresh_preview_cache(PickerState *st, bool force) {
    if (st->preview_sess_idx < 0 || st->preview_sess_idx >= st->sessions.count) {
        preview_buf_free(&st->prev_buf);
        st->prev_cache_sess[0] = '\0';
        return;
    }
    const TmuxSession *s = &st->sessions.items[st->preview_sess_idx];
    const char *cache_key = is_purg_window(s) ? s->purg_wid : s->name;
    int win_idx = -1;
    if (!is_purg_window(s) && s->n_windows > 0) {
        int pos = st->preview_win_pos;
        if (pos < 0 || pos >= s->n_windows) pos = 0;
        win_idx = s->windows[pos].index;
    }

    if (!force && strcmp(st->prev_cache_sess, cache_key) == 0 && st->prev_cache_win == win_idx) {
        return;
    }
    snprintf(st->prev_cache_sess, sizeof(st->prev_cache_sess), "%s", cache_key);
    st->prev_cache_win = win_idx;
    st->prev_scroll = 0;
    tmux_capture_preview(st->cfg, cache_key, win_idx, 60, &st->prev_buf);
    st->dirty = true;
}

static void reload_sessions(PickerState *st, const char *focus_name) {
    char keep[65] = {0};
    if (focus_name && focus_name[0]) {
        snprintf(keep, sizeof(keep), "%s", focus_name);
    } else if (st->selected >= 0 && st->selected < st->vis_count) {
        snprintf(keep, sizeof(keep), "%s", st->sessions.items[st->vis[st->selected].sess_idx].name);
    }
    tmux_load_all(st->cfg, &st->sessions);
    rebuild_visible(st, keep);
    refresh_preview_cache(st, true);
    st->dirty = true;
}

static void select_vis_index(PickerState *st, int idx) {
    if (st->vis_count <= 0) { st->selected = -1; st->dirty = true; return; }
    if (idx < 0) idx = 0;
    if (idx >= st->vis_count) idx = st->vis_count - 1;
    if (st->selected == idx && st->preview_sess_idx == st->vis[idx].sess_idx) return;

    st->selected = idx;
    st->preview_sess_idx = st->vis[idx].sess_idx;
    st->confirm_kill[0] = '\0';
    st->hover_cand_idx = -1;

    const TmuxSession *s = &st->sessions.items[st->preview_sess_idx];
    st->preview_win_pos = 0;
    st->tab_scroll_top = 0;
    for (int w = 0; w < s->n_windows; w++) {
        if (s->windows[w].active) { st->preview_win_pos = w; break; }
    }
    refresh_preview_cache(st, false);
    st->dirty = true;
}

static int get_inspector_actions(const TmuxSession *s, InspectorAction out[4]) {
    int n = 0;
    out[n++] = ACT_SWITCH;
    if (!is_purg_window(s)) {
        if (s->kind != SESS_PRIMARY) out[n++] = ACT_PERSIST;
        if (s->kind == SESS_PERSISTED) out[n++] = ACT_DEMOTE;
    }
    out[n++] = ACT_KILL;
    return n;
}

static void clamp_action_idx(PickerState *st) {
    if (st->preview_sess_idx < 0 || st->preview_sess_idx >= st->sessions.count) {
        st->action_idx = 0;
        return;
    }
    InspectorAction acts[4];
    int n = get_inspector_actions(&st->sessions.items[st->preview_sess_idx], acts);
    if (st->action_idx < 0) st->action_idx = 0;
    if (st->action_idx >= n) st->action_idx = n - 1;
}

static void open_session_ctx_menu(PickerState *st, int mx, int my, int sess_idx) {
    if (sess_idx < 0 || sess_idx >= st->sessions.count) return;
    const TmuxSession *s = &st->sessions.items[sess_idx];
    st->ctx_kind = CTX_SESSION;
    st->ctx_x = mx;
    st->ctx_y = my;
    st->ctx_sess_idx = sess_idx;
    st->ctx_tab_pos = -1;
    st->ctx_sel = 0;
    st->ctx_count = 0;

    if (is_purg_window(s)) {
        st->ctx_items[st->ctx_count++] = (CtxItem){ "󰕌", "Resurrect from purgatory", UI_ENTER_GLYPH, CTX_ACT_SWITCH, false, false };
        st->ctx_items[st->ctx_count++] = (CtxItem){ "×", "Kill permanently now", "x", CTX_ACT_KILL_SESS, true, true };
        st->dirty = true;
        return;
    }

    st->ctx_items[st->ctx_count++] = (CtxItem){ UI_ENTER_GLYPH, is_in_purgatory(s) ? "Resurrect session" : "Switch to session", UI_ENTER_GLYPH, CTX_ACT_SWITCH, false, false };
    if (s->kind == SESS_EPHEMERAL) {
        st->ctx_items[st->ctx_count++] = (CtxItem){ "󰐃", "Persist session…", "p", CTX_ACT_PERSIST, false, false };
    } else if (s->kind == SESS_PERSISTED) {
        st->ctx_items[st->ctx_count++] = (CtxItem){ "󰑕", "Rename session…", "p", CTX_ACT_PERSIST, false, false };
        st->ctx_items[st->ctx_count++] = (CtxItem){ "󰊠", "Demote to ephemeral", "d", CTX_ACT_DEMOTE, false, false };
    }
    st->ctx_items[st->ctx_count++] = (CtxItem){ "+", "New tab in session", "t", CTX_ACT_NEW_TAB, false, true };
    st->ctx_items[st->ctx_count++] = (CtxItem){ "×", "Kill session", "x", CTX_ACT_KILL_SESS, true, false };
    st->dirty = true;
}

static void open_tab_ctx_menu(PickerState *st, int mx, int my, int sess_idx, int tab_pos) {
    if (sess_idx < 0 || sess_idx >= st->sessions.count) return;
    const TmuxSession *s = &st->sessions.items[sess_idx];
    if (tab_pos < 0 || tab_pos >= s->n_windows) return;

    st->ctx_kind = CTX_TAB;
    st->ctx_x = mx;
    st->ctx_y = my;
    st->ctx_sess_idx = sess_idx;
    st->ctx_tab_pos = tab_pos;
    st->ctx_sel = 0;
    st->ctx_count = 0;

    st->ctx_items[st->ctx_count++] = (CtxItem){ UI_ENTER_GLYPH, "Jump to tab", UI_ENTER_GLYPH, CTX_ACT_JUMP_TAB, false, false };
    st->ctx_items[st->ctx_count++] = (CtxItem){ "+", "New tab in session", "t", CTX_ACT_NEW_TAB, false, false };
    st->ctx_items[st->ctx_count++] = (CtxItem){ "×", "Close tab", "x", CTX_ACT_CLOSE_TAB, true, true };
    st->dirty = true;
}

static void trigger_switch(PickerState *st, const char *sess_name, int win_idx) {
    if (!sess_name || !sess_name[0]) return;
    if (st->cfg->attach_mode) {
        st->do_attach = true;
        snprintf(st->attach_sess, sizeof(st->attach_sess), "%s", sess_name);
        st->attach_win = win_idx;
        st->running = false;
    } else {
        tmux_switch_or_attach(st->cfg, sess_name, win_idx);
        st->running = false;
    }
}

static void trigger_select_item(PickerState *st, int sess_idx, int win_idx) {
    if (sess_idx < 0 || sess_idx >= st->sessions.count) return;
    const TmuxSession *s = &st->sessions.items[sess_idx];
    if (is_purg_window(s)) {
        if (tmux_resurrect_purgatory_item(st->cfg, s->purg_wid)) {
            st->running = false;
        } else {
            set_toast(st, "✗ item already expired", true);
            reload_sessions(st, NULL);
        }
        return;
    }
    trigger_switch(st, s->name, win_idx);
}

static void do_kill_session(PickerState *st, int sess_idx, bool force_confirmed) {
    if (sess_idx < 0 || sess_idx >= st->sessions.count) return;
    const TmuxSession *s = &st->sessions.items[sess_idx];
    if (is_purg_window(s)) {
        char wid[32], lbl[65];
        snprintf(wid, sizeof(wid), "%s", s->purg_wid);
        snprintf(lbl, sizeof(lbl), "%s", s->name);
        if (tmux_kill_purgatory_item(st->cfg, wid)) {
            char msg[96];
            snprintf(msg, sizeof(msg), "✓ killed %s", lbl);
            set_toast(st, msg, false);
            reload_sessions(st, NULL);
        } else {
            reload_sessions(st, NULL);
        }
        return;
    }
    if (!force_confirmed && s->kind != SESS_EPHEMERAL && !is_in_purgatory(s)) {
        snprintf(st->confirm_kill, sizeof(st->confirm_kill), "%s", s->name);
        st->kill_confirm_idx = 0;
        st->dirty = true;
        return;
    }
    char killed_name[65];
    snprintf(killed_name, sizeof(killed_name), "%s", s->name);
    st->confirm_kill[0] = '\0';
    if (tmux_kill_session(st->cfg, killed_name)) {
        char msg[96];
        snprintf(msg, sizeof(msg), "✓ killed %s", killed_name);
        set_toast(st, msg, false);
        reload_sessions(st, NULL);
    } else {
        set_toast(st, "✗ failed to kill session", true);
    }
}

static void do_persist_session(PickerState *st, int sess_idx) {
    if (sess_idx < 0 || sess_idx >= st->sessions.count) return;
    if (is_purg_window(&st->sessions.items[sess_idx])) return;
    char target[65];
    snprintf(target, sizeof(target), "%s", st->sessions.items[sess_idx].name);
    char new_name[65] = {0};
    if (persist_run_modal(st->cfg, &st->theme, &st->screen, &st->sessions, target, new_name, sizeof(new_name))) {
        char msg[96];
        snprintf(msg, sizeof(msg), "✓ persisted as %s", new_name);
        set_toast(st, msg, false);
        reload_sessions(st, new_name);
    } else {
        st->dirty = true;
    }
}

static void do_demote_session(PickerState *st, int sess_idx) {
    if (sess_idx < 0 || sess_idx >= st->sessions.count) return;
    const TmuxSession *s = &st->sessions.items[sess_idx];
    if (is_purg_window(s)) return;
    if (s->kind == SESS_PRIMARY) {
        set_toast(st, "primary session cannot be demoted", true);
        return;
    }
    if (s->kind == SESS_EPHEMERAL) return;
    char name[65];
    snprintf(name, sizeof(name), "%s", s->name);
    if (tmux_demote_session(st->cfg, name)) {
        char msg[96];
        snprintf(msg, sizeof(msg), "✓ demoted %s to ephemeral", name);
        set_toast(st, msg, false);
        reload_sessions(st, name);
    } else {
        set_toast(st, "✗ failed to demote session", true);
    }
}

static void execute_ctx_action(PickerState *st, CtxAction act) {
    int sidx = st->ctx_sess_idx;
    int tpos = st->ctx_tab_pos;
    st->ctx_kind = CTX_NONE;
    st->dirty = true;

    if (sidx < 0 || sidx >= st->sessions.count) return;
    const TmuxSession *s = &st->sessions.items[sidx];

    switch (act) {
        case CTX_ACT_SWITCH:
            trigger_select_item(st, sidx, -1);
            break;
        case CTX_ACT_PERSIST:
            do_persist_session(st, sidx);
            break;
        case CTX_ACT_DEMOTE:
            do_demote_session(st, sidx);
            break;
        case CTX_ACT_NEW_TAB: {
            char name[65];
            snprintf(name, sizeof(name), "%s", s->name);
            if (tmux_new_window(st->cfg, name)) {
                set_toast(st, "✓ opened new tab", false);
                reload_sessions(st, name);
            }
            break;
        }
        case CTX_ACT_KILL_SESS:
            do_kill_session(st, sidx, false);
            break;
        case CTX_ACT_JUMP_TAB:
            if (tpos >= 0 && tpos < s->n_windows) {
                trigger_switch(st, s->name, s->windows[tpos].index);
            }
            break;
        case CTX_ACT_CLOSE_TAB:
            if (tpos >= 0 && tpos < s->n_windows) {
                char name[65];
                snprintf(name, sizeof(name), "%s", s->name);
                int widx = s->windows[tpos].index;
                if (tmux_kill_window(st->cfg, name, widx)) {
                    set_toast(st, "✓ closed tab", false);
                    reload_sessions(st, name);
                }
            }
            break;
    }
}

/* ============================================================================
 * Calm, Refined Raycast-Style Rendering into Double-Buffered Screen
 * ============================================================================ */

static ChipStyle hero_chip_style(const TmuxSession *s) {
    if (s->kind == SESS_PRIMARY || s->kind == SESS_PERSISTED) return CHIP_ACCENT;
    return (s->attached > 0) ? CHIP_MUTED : CHIP_SUBTLE;
}

static const char *session_icon(const TmuxSession *s) {
    if (s->kind == SESS_PRIMARY) return "󰋜";
    if (s->kind == SESS_PERSISTED) return "󰐃";
    if (s->kind == SESS_PURGATORY_PANE) return "󰯌";
    if (s->kind == SESS_PURGATORY_TAB) return "󰓩";
    return "󰊠";
}

static void draw_top_bar(Screen *sc, PickerState *st, int cols, int64_t now_ms) {
    const Theme *t = &st->theme;
    bool s_active = st->search_focused || st->query[0] != '\0';

    /* Unified Raycast-style command/search bar on row 1 (no duplicate title!) */
    int sx = 3;
    int sy = 1;
    ui_hits_add(&st->hits, 2, sy, cols - 4, 1, HIT_SEARCH_BAR, 0, 0);

    CellStyle icon_st = style_make(t, s_active ? t->ansi[4] : t->fg_muted, s_active ? 34 : 90, (Rgb){0}, 49, ATTR_NONE);
    screen_put_str(sc, sx, sy, 3, " ", icon_st);

    int qx = sx + 3;
    int right_zone = 30;
    int qmax = cols - qx - right_zone;
    if (qmax < 12) qmax = 12;

    if (st->query[0]) {
        char qbuf[64];
        utf8_truncate(st->query, qmax - 2, qbuf, sizeof(qbuf));
        int qw = screen_put_str(sc, qx, sy, qmax - 2, qbuf,
                                style_make(t, t->fg, 39, (Rgb){0}, 49, ATTR_BOLD));
        if (st->search_focused) {
            screen_set_cell(sc, qx + qw, sy, " ", 1, 1,
                            style_make(t, t->fg, 39, (Rgb){0}, 49, ATTR_REVERSE));
            qw++;
        }
        int cx = qx + qw + 1;
        screen_put_str(sc, cx, sy, 3, " × ",
                       style_make(t, st->hov_kind == HIT_SEARCH_CLEAR ? t->ansi[1] : t->fg_muted,
                                  37, (Rgb){0}, 49, ATTR_NONE));
        ui_hits_add(&st->hits, cx, sy, 3, 1, HIT_SEARCH_CLEAR, 0, 0);
    } else {
        int px = qx;
        if (st->search_focused) {
            screen_set_cell(sc, px++, sy, " ", 1, 1,
                            style_make(t, t->fg, 39, (Rgb){0}, 49, ATTR_REVERSE));
        }
        const char *ph = (qmax >= 36) ? "Search sessions, commands, or paths…"
                       : (qmax >= 18) ? "Search sessions…" : "Search…";
        screen_put_str(sc, px, sy, qmax, ph,
                       style_make(t, t->fg_muted, 90, (Rgb){0}, 49, ATTR_NONE));
    }

    /* Right side of top bar: quiet inline status text (no loud pill banner) */
    if (st->toast[0] && now_ms < st->toast_until_ms) {
        int tw = utf8_str_width(st->toast);
        int tx = cols - tw - 2;
        if (tx > qx + 8) {
            screen_put_str(sc, tx, sy, tw + 1, st->toast,
                           style_make(t, st->toast_is_err ? t->ansi[1] : t->ansi[2],
                                      st->toast_is_err ? 31 : 32, (Rgb){0}, 49, ATTR_NONE));
        }
    } else {
        char sum[64];
        if (st->sessions.n_purgatory > 0) {
            snprintf(sum, sizeof(sum), "%d active · %d/%d grace · %d purgatory",
                     st->sessions.n_active, st->sessions.n_grace, st->cfg->grace_limit,
                     st->sessions.n_purgatory);
        } else {
            snprintf(sum, sizeof(sum), "%d active · %d/%d grace",
                     st->sessions.n_active, st->sessions.n_grace, st->cfg->grace_limit);
        }
        int sw = utf8_str_width(sum);
        if (cols - sw - 3 > qx + 12) {
            screen_put_str(sc, cols - sw - 2, sy, sw + 1, sum,
                           style_make(t, t->fg_muted, 90, (Rgb){0}, 49, ATTR_NONE));
        }
    }

    /* Single whisper-thin horizontal hairline */
    CellStyle hl = style_make(t, t->border_dim, 90, (Rgb){0}, 49, ATTR_NONE);
    screen_hline(sc, 2, 2, cols - 2, "─", hl);
}

static void draw_left_list(Screen *sc, PickerState *st, int x, int y, int w, int h, int64_t now_s) {
    const Theme *t = &st->theme;
    st->left_x = x; st->left_y = y; st->left_w = w; st->left_h = h;

    /* Sleek underlined typographic filter tabs (no filled blobs!) */
    int fx = x + 1;
    int tgap = (st->sessions.n_purgatory > 0) ? 2 : 3;
    fx += ui_draw_filter_tab(sc, t, &st->hits, fx, y, "All", st->sessions.count,
                             st->filter == FILT_ALL, st->hov_kind == HIT_FILTER_ALL,
                             HIT_FILTER_ALL) + tgap;
    if (fx + 10 < x + w) {
        fx += ui_draw_filter_tab(sc, t, &st->hits, fx, y, "Persisted", st->sessions.n_persisted,
                                 st->filter == FILT_PERSISTED, st->hov_kind == HIT_FILTER_PERSISTED,
                                 HIT_FILTER_PERSISTED) + tgap;
    }
    if (fx + 10 <= x + w) {
        fx += ui_draw_filter_tab(sc, t, &st->hits, fx, y, "Ephemeral", st->sessions.n_ephemeral,
                                 st->filter == FILT_EPHEMERAL, st->hov_kind == HIT_FILTER_EPHEMERAL,
                                 HIT_FILTER_EPHEMERAL) + tgap;
    }
    if (st->sessions.n_purgatory > 0 && fx + 6 <= x + w) {
        const char *plbl = (fx + 11 <= x + w) ? "Purgatory" : "Purg";
        ui_draw_filter_tab(sc, t, &st->hits, fx, y, plbl, st->sessions.n_purgatory,
                           st->filter == FILT_PURGATORY, st->hov_kind == HIT_FILTER_PURGATORY,
                           HIT_FILTER_PURGATORY);
    }

    int list_y = y + 3;
    int list_h = h - 3;
    if (list_h < 2) return;

    if (st->vis_count == 0) {
        screen_put_str(sc, x + 2, list_y + 1, w - 4,
                       st->query[0] ? "No matching sessions" : "No active tmux sessions",
                       style_make(t, t->fg_muted, 90, (Rgb){0}, 49, ATTR_NONE));
        return;
    }

    typedef struct {
        bool is_header;
        int  vis_idx;
        int  group; /* -1=spacer, 0=home, 1=persisted, 2=ephemeral */
    } DisplayLine;

    DisplayLine lines[512];
    int nlines = 0;
    int sel_line = 0;
    int last_grp = -1;

    for (int i = 0; i < st->vis_count && nlines < 508; i++) {
        const TmuxSession *s = &st->sessions.items[st->vis[i].sess_idx];
        int grp = is_in_purgatory(s) ? 3
                : (s->kind == SESS_PRIMARY) ? 0
                : (s->kind == SESS_PERSISTED ? 1 : 2);
        if (!st->query[0] && grp != last_grp) {
            if (last_grp != -1 && nlines < 508) {
                lines[nlines++] = (DisplayLine){ .is_header = true, .vis_idx = -1, .group = -1 };
            }
            lines[nlines++] = (DisplayLine){ .is_header = true, .vis_idx = -1, .group = grp };
            last_grp = grp;
        }
        if (i == st->selected) sel_line = nlines;
        lines[nlines++] = (DisplayLine){ .is_header = false, .vis_idx = i, .group = grp };
    }

    if (sel_line < st->scroll_top) st->scroll_top = sel_line;
    if (sel_line >= st->scroll_top + list_h) st->scroll_top = sel_line - list_h + 1;
    if (st->scroll_top > nlines - list_h) st->scroll_top = nlines - list_h;
    if (st->scroll_top < 0) st->scroll_top = 0;

    bool show_sb = (nlines > list_h);
    int row_w = show_sb ? (w - 2) : w;

    for (int r = 0; r < list_h; r++) {
        int li = st->scroll_top + r;
        int ry = list_y + r;
        if (li >= nlines) break;

        DisplayLine dl = lines[li];
        if (dl.is_header) {
            if (dl.group < 0) continue;
            const char *title = (dl.group == 0) ? "HOME"
                              : (dl.group == 1) ? "PERSISTED"
                              : (dl.group == 2) ? "EPHEMERAL" : "PURGATORY";
            CellStyle hst = style_make(t, dl.group == 3 ? t->ansi[3] : t->fg_muted,
                                       dl.group == 3 ? 33 : 90, (Rgb){0}, 49, ATTR_BOLD);
            screen_put_str(sc, x + 2, ry, 14, title, hst);
            if (dl.group == 2) {
                char gtxt[24];
                snprintf(gtxt, sizeof(gtxt), "%d/%d grace", st->sessions.n_grace, st->cfg->grace_limit);
                int gw = utf8_str_width(gtxt);
                if (x + row_w - gw - 1 > x + 13) {
                    screen_put_str(sc, x + row_w - gw - 1, ry, gw + 1, gtxt,
                                   style_make(t, t->fg_muted, 90, (Rgb){0}, 49, ATTR_NONE));
                }
            } else if (dl.group == 3) {
                char ptxt[24];
                snprintf(ptxt, sizeof(ptxt), "%d expiring", st->sessions.n_purgatory);
                int pw = utf8_str_width(ptxt);
                if (x + row_w - pw - 1 > x + 13) {
                    screen_put_str(sc, x + row_w - pw - 1, ry, pw + 1, ptxt,
                                   style_make(t, t->fg_muted, 90, (Rgb){0}, 49, ATTR_NONE));
                }
            }
            continue;
        }

        int vidx = dl.vis_idx;
        int sidx = st->vis[vidx].sess_idx;
        const TmuxSession *s = &st->sessions.items[sidx];

        bool is_sel  = (vidx == st->selected);
        bool is_prev = (sidx == st->preview_sess_idx);
        bool is_hov  = (st->hov_kind == HIT_SESSION_ROW && st->hov_id == vidx);
        bool is_prs  = (st->press_kind == HIT_SESSION_ROW && st->press_id == vidx);
        bool is_cur  = (st->cfg->current && strcmp(st->cfg->current, s->name) == 0);

        Rgb row_bg = {0};
        if (is_prs)      row_bg = t->surface_pressed;
        else if (is_sel) row_bg = (st->focus == FOCUS_SIDEBAR) ? t->surface_sel : t->surface_chip_dim;
        else if (is_hov) row_bg = t->surface_hover;
        else if (is_prev) row_bg = t->surface_chip_dim;

        CellStyle base = style_make(t, t->fg, 39, row_bg, row_bg.valid ? 100 : 49, ATTR_NONE);
        screen_fill_rect(sc, x, ry, row_w, 1, base);

        /* Left accent bar on selected row (dimmed when focus is in right pane) */
        if (is_sel) {
            Rgb bar_col = (st->focus == FOCUS_SIDEBAR) ? t->ansi[4] : t->border_dim;
            screen_set_cell(sc, x, ry, "┃", 3, 1,
                            style_make(t, bar_col, 34, row_bg, 49, ATTR_NONE));
        }

        /* Icon (calm semantic colour — NO solid pill spam!) */
        Rgb icon_col = is_in_purgatory(s) ? t->ansi[3]
                     : (s->kind == SESS_PRIMARY) ? t->ansi[4]
                     : (s->kind == SESS_PERSISTED) ? theme_mix(t->fg_sub, t->ansi[4], 0.55)
                     : (s->attached > 0 ? t->ansi[6] : t->fg_muted);
        int icon_ansi = is_in_purgatory(s) ? 33
                      : (s->kind == SESS_EPHEMERAL) ? (s->attached > 0 ? 36 : 90) : 34;

        screen_put_str(sc, x + 2, ry, 2, session_icon(s),
                       style_make(t, icon_col, icon_ansi, row_bg, 49, ATTR_NONE));

        /* Compact non-redundant right-aligned metadata */
        char act_s[16], meta_plain[40];
        ui_format_age(s->activity > 0 ? (now_s - s->activity) : 0, act_s, sizeof(act_s));
        bool is_purg  = is_in_purgatory(s);
        bool is_grace = (!is_purg && s->kind == SESS_EPHEMERAL && s->attached == 0);
        int64_t ttl_rem = (is_purg && s->expires_at > 0) ? (s->expires_at - now_s) : -1;
        if (is_purg && s->expires_at > 0 && ttl_rem < 0) ttl_rem = 0;
        bool is_reap = (is_purg && ttl_rem >= 0 && ttl_rem <= 15) ||
                       (is_grace && st->cfg->grace_limit > 0 && s->grace_rank >= st->cfg->grace_limit);

        char tab_part[12] = "";
        if (is_purg_window(s)) {
            if (s->window_count > 1) snprintf(tab_part, sizeof(tab_part), "%dp  ", s->window_count);
        } else if (s->window_count > 1) {
            snprintf(tab_part, sizeof(tab_part), "%dt  ", s->window_count);
        }

        if (is_purg) {
            snprintf(meta_plain, sizeof(meta_plain), "%s %llds", tab_part, (long long)ttl_rem);
        } else if (is_grace) {
            snprintf(meta_plain, sizeof(meta_plain), "%s%s %d/%d",
                     tab_part, is_reap ? "󰃢" : "", s->grace_rank, st->cfg->grace_limit);
        } else {
            snprintf(meta_plain, sizeof(meta_plain), "%s%s %s",
                     tab_part, s->attached > 0 ? "●" : "○", act_s);
        }
        int meta_w = utf8_str_width(meta_plain);

        /* Clean, crisp session name */
        int name_x = x + 5;
        int name_budget = row_w - 6 - meta_w - 2;
        if (name_budget < 6) name_budget = 6;
        char dname[48];
        utf8_truncate(s->name, name_budget, dname, sizeof(dname));

        CellStyle name_st = style_make(
            t,
            (is_sel || is_hov || s->attached > 0 || s->kind == SESS_PRIMARY) ? t->fg : t->fg_sub,
            (is_sel || is_hov) ? 39 : 37,
            row_bg, row_bg.valid ? 100 : 49,
            (is_sel || s->kind == SESS_PRIMARY) ? ATTR_BOLD : ATTR_NONE
        );
        int nw = screen_put_str(sc, name_x, ry, name_budget, dname, name_st);
        (void)nw;
        (void)is_cur;

        /* Right-aligned metadata */
        int mx = x + row_w - meta_w - 1;
        if (mx > name_x + 2) {
            int cx = mx;
            if (tab_part[0]) {
                cx += screen_put_str(sc, cx, ry, 8, tab_part,
                                     style_make(t, t->fg_muted, 90, row_bg, 49, ATTR_NONE));
            }
            if (is_purg) {
                char pb[16];
                snprintf(pb, sizeof(pb), " %llds", (long long)ttl_rem);
                screen_put_str(sc, cx, ry, 12, pb,
                               style_make(t, is_reap ? t->ansi[1] : t->ansi[3],
                                          is_reap ? 31 : 33, row_bg, 49, ATTR_NONE));
            } else if (is_grace && is_reap) {
                char rb[16];
                snprintf(rb, sizeof(rb), "󰃢 %d/%d", s->grace_rank, st->cfg->grace_limit);
                screen_put_str(sc, cx, ry, 12, rb, style_make(t, t->ansi[3], 33, row_bg, 49, ATTR_NONE));
            } else if (is_grace) {
                char gb[16];
                snprintf(gb, sizeof(gb), " %d/%d", s->grace_rank, st->cfg->grace_limit);
                screen_put_str(sc, cx, ry, 12, gb, style_make(t, t->fg_muted, 90, row_bg, 49, ATTR_NONE));
            } else if (s->attached > 0) {
                cx += screen_put_str(sc, cx, ry, 3, "● ", style_make(t, t->ansi[2], 32, row_bg, 49, ATTR_NONE));
                screen_put_str(sc, cx, ry, 10, act_s,
                               style_make(t, is_sel ? t->fg_sub : t->fg_muted, 37, row_bg, 49, ATTR_NONE));
            } else {
                char ob[16];
                snprintf(ob, sizeof(ob), "○ %s", act_s);
                screen_put_str(sc, cx, ry, 12, ob, style_make(t, t->fg_muted, 90, row_bg, 49, ATTR_NONE));
            }
        }

        ui_hits_add(&st->hits, x, ry, row_w, 1, HIT_SESSION_ROW, vidx, sidx);
    }

    if (show_sb) {
        int sb_x = x + w - 1;
        int thumb_h = (list_h * list_h) / nlines;
        if (thumb_h < 1) thumb_h = 1;
        int max_scroll = nlines - list_h;
        int thumb_y = (max_scroll > 0) ? (st->scroll_top * (list_h - thumb_h)) / max_scroll : 0;
        for (int r = 0; r < list_h; r++) {
            bool in_thumb = (r >= thumb_y && r < thumb_y + thumb_h);
            screen_set_cell(sc, sb_x, list_y + r, in_thumb ? "┃" : "│", 3, 1,
                            style_make(t, in_thumb ? t->ansi[4] : t->border_dim, in_thumb ? 34 : 90, (Rgb){0}, 49, ATTR_NONE));
        }
    }
}

static void draw_action_bar(Screen *sc, PickerState *st, const TmuxSession *s, int x, int y, int max_w) {
    const Theme *t = &st->theme;
    int bx = x;
    if (st->confirm_kill[0] && strcmp(st->confirm_kill, s->name) == 0) {
        char hname[24], qprompt[44];
        utf8_truncate(s->name, 18, hname, sizeof(hname));
        snprintf(qprompt, sizeof(qprompt), "Kill %s?  ", hname);
        bx += screen_put_str(sc, bx, y, 28, qprompt,
                             style_make(t, t->ansi[1], 31, (Rgb){0}, 49, ATTR_BOLD));
        bool conf_focus = (st->kill_confirm_idx == 0) || (st->hov_kind == HIT_BTN_KILL_CONFIRM);
        bool canc_focus = (st->kill_confirm_idx == 1) || (st->hov_kind == HIT_BTN_KILL_CANCEL);
        bx += ui_draw_action(sc, t, &st->hits, bx, y, "y", NULL, "confirm",
                             BTN_DANGER, conf_focus,
                             st->press_kind == HIT_BTN_KILL_CONFIRM, (Rgb){0}, HIT_BTN_KILL_CONFIRM, 0) + 2;
        ui_draw_action(sc, t, &st->hits, bx, y, "n", NULL, "cancel",
                       BTN_DEFAULT, canc_focus,
                       st->press_kind == HIT_BTN_KILL_CANCEL, (Rgb){0}, HIT_BTN_KILL_CANCEL, 0);
        return;
    }

    InspectorAction acts[4];
    int n_acts = get_inspector_actions(s, acts);
    clamp_action_idx(st);

    for (int ai = 0; ai < n_acts; ai++) {
        InspectorAction a = acts[ai];
        const char *key = "", *lbl = "";
        int hkind = HIT_NONE;
        bool is_danger = false;
        switch (a) {
            case ACT_SWITCH:  key = is_in_purgatory(s) ? "󰕌" : UI_ENTER_GLYPH; lbl = is_in_purgatory(s) ? "resurrect" : "switch"; hkind = HIT_BTN_SWITCH; break;
            case ACT_PERSIST: key = "p"; lbl = (s->kind == SESS_EPHEMERAL) ? "persist" : "rename"; hkind = HIT_BTN_PERSIST; break;
            case ACT_DEMOTE:  key = "d"; lbl = "demote"; hkind = HIT_BTN_DEMOTE; break;
            case ACT_KILL:    key = "x"; lbl = is_in_purgatory(s) ? "kill now" : "kill"; hkind = HIT_BTN_KILL; is_danger = true; break;
        }

        bool is_kbd_foc = (st->focus == FOCUS_ACTIONS && st->action_idx == ai);
        bool is_hov     = (st->hov_kind == hkind);
        bool is_prs     = (st->press_kind == hkind);

        ButtonStyle bstyle = is_danger ? BTN_DANGER
                           : is_kbd_foc ? BTN_ACCENT
                           : BTN_DEFAULT;

        int est_w = 2 + utf8_str_width(key) + 1 + utf8_str_width(lbl);
        if (bx + est_w > x + max_w) break;
        bx += ui_draw_action(sc, t, &st->hits, bx, y, key, NULL, lbl,
                             bstyle, is_hov || (is_danger && is_kbd_foc), is_prs,
                             (Rgb){0}, hkind, 0) + 2;
    }
}

static void draw_right_inspector(Screen *sc, PickerState *st, int x, int y, int w, int h, int64_t now_s) {
    const Theme *t = &st->theme;
    st->right_x = x; st->right_y = y; st->right_w = w; st->right_h = h;
    st->tabs_y0 = 0; st->tabs_y1 = 0;

    if (st->preview_sess_idx < 0 || st->preview_sess_idx >= st->sessions.count) {
        screen_put_str(sc, x + 2, y + h / 2, w - 4, "Select a session to inspect",
                       style_make(t, t->fg_muted, 90, (Rgb){0}, 49, ATTR_NONE));
        return;
    }

    const TmuxSession *s = &st->sessions.items[st->preview_sess_idx];
    int ix = x;
    int iw = w;
    int cy = y;

    /* ========================================================================
     * 1) Clean Session Header + Grouped Rounded Action Row (all flush left!)
     * ======================================================================== */
    char up_s[16], act_s[16], stat_plain[48];
    ui_format_uptime(s->created > 0 ? (now_s - s->created) : 0, up_s, sizeof(up_s));
    ui_format_age(s->activity > 0 ? (now_s - s->activity) : 0, act_s, sizeof(act_s));
    if (s->attached > 0) {
        snprintf(stat_plain, sizeof(stat_plain), "● active · up %s", up_s);
    } else if (is_in_purgatory(s)) {
        int64_t rem = (s->expires_at > 0) ? (s->expires_at - now_s) : 0;
        if (rem < 0) rem = 0;
        if (is_purg_window(s)) {
            snprintf(stat_plain, sizeof(stat_plain), " %llds left in purgatory", (long long)rem);
        } else {
            snprintf(stat_plain, sizeof(stat_plain), " purgatory %llds · up %s", (long long)rem, up_s);
        }
    } else if (s->kind == SESS_EPHEMERAL) {
        bool reap = (st->cfg->grace_limit > 0 && s->grace_rank >= st->cfg->grace_limit);
        snprintf(stat_plain, sizeof(stat_plain), "%s grace %d/%d · up %s",
                 reap ? "󰃢" : "", s->grace_rank, st->cfg->grace_limit, up_s);
    } else if (strcmp(act_s, "now") == 0) {
        snprintf(stat_plain, sizeof(stat_plain), "○ just now · up %s", up_s);
    } else {
        snprintf(stat_plain, sizeof(stat_plain), "○ %s ago · up %s", act_s, up_s);
    }
    int sw = utf8_str_width(stat_plain);

    char hname[36];
    int name_cap = iw - sw - 6;
    if (name_cap < 10) name_cap = 10;
    if (name_cap > 30) name_cap = 30;
    utf8_truncate(s->name, name_cap, hname, sizeof(hname));

    Rgb hdr_icon_col = is_in_purgatory(s) ? t->ansi[3]
                     : (s->kind == SESS_PRIMARY || s->kind == SESS_PERSISTED) ? t->ansi[4]
                     : (s->attached > 0 ? t->ansi[6] : t->fg_muted);
    int cw = screen_put_str(sc, ix, cy, 3, session_icon(s),
                            style_make(t, hdr_icon_col, is_in_purgatory(s) ? 33 : 34, (Rgb){0}, 49, ATTR_NONE));
    cw += screen_put_str(sc, ix + cw, cy, 2, "  ", style_default());
    cw += screen_put_str(sc, ix + cw, cy, name_cap + 1, hname,
                         style_make(t, t->fg, 39, (Rgb){0}, 49, ATTR_BOLD));

    if (ix + cw + 3 + sw <= ix + iw) {
        int sx = ix + iw - sw;
        if (s->attached > 0) {
            int aw = screen_put_str(sc, sx, cy, 10, "● active", style_make(t, t->ansi[2], 32, (Rgb){0}, 49, ATTR_NONE));
            char tail[24];
            snprintf(tail, sizeof(tail), " · up %s", up_s);
            screen_put_str(sc, sx + aw, cy, 20, tail, style_make(t, t->fg_muted, 90, (Rgb){0}, 49, ATTR_NONE));
        } else if (is_in_purgatory(s)) {
            int64_t rem = (s->expires_at > 0) ? (s->expires_at - now_s) : 0;
            bool urgent = (rem <= 15);
            screen_put_str(sc, sx, cy, sw + 1, stat_plain,
                           style_make(t, urgent ? t->ansi[1] : t->ansi[3],
                                      urgent ? 31 : 33, (Rgb){0}, 49, ATTR_NONE));
        } else if (s->kind == SESS_EPHEMERAL && st->cfg->grace_limit > 0 && s->grace_rank >= st->cfg->grace_limit) {
            screen_put_str(sc, sx, cy, sw + 1, stat_plain, style_make(t, t->ansi[3], 33, (Rgb){0}, 49, ATTR_NONE));
        } else {
            screen_put_str(sc, sx, cy, sw + 1, stat_plain, style_make(t, t->fg_muted, 90, (Rgb){0}, 49, ATTR_NONE));
        }
    }
    cy++;

    /* Row 2: origin / working directory cleanly underneath (flush left) */
    int px = ix;
    int pbudget = iw;
    if (is_purg_window(s)) {
        char otag[64];
        if (s->kind == SESS_PURGATORY_PANE) {
            snprintf(otag, sizeof(otag), "Pane from %s", s->purg_origin[0] ? s->purg_origin : "tmux");
        } else if (s->window_count > 1) {
            snprintf(otag, sizeof(otag), "Tab (%d panes) from %s", s->window_count, s->purg_origin[0] ? s->purg_origin : "tmux");
        } else {
            snprintf(otag, sizeof(otag), "Tab from %s", s->purg_origin[0] ? s->purg_origin : "tmux");
        }
        int ow = screen_put_str(sc, px, cy, pbudget, otag,
                                style_make(t, t->ansi[3], 33, (Rgb){0}, 49, ATTR_NONE));
        px += ow;
        pbudget -= ow;
        if (s->path[0] && pbudget > 6) {
            screen_put_str(sc, px, cy, 4, " · ", style_make(t, t->fg_muted, 90, (Rgb){0}, 49, ATTR_NONE));
            px += 3;
            pbudget -= 3;
        }
    } else if (st->cfg->current && strcmp(st->cfg->current, s->name) == 0 && pbudget > 10) {
        int kw = screen_put_str(sc, px, cy, 10, "current",
                                style_make(t, t->ansi[5], 35, (Rgb){0}, 49, ATTR_NONE));
        px += kw;
        pbudget -= kw;
        if (s->path[0] && pbudget > 6) {
            screen_put_str(sc, px, cy, 4, " · ", style_make(t, t->fg_muted, 90, (Rgb){0}, 49, ATTR_NONE));
            px += 3;
            pbudget -= 3;
        }
    }
    if (s->path[0] && pbudget > 4) {
        char spath[128];
        ui_shorten_path(s->path, pbudget, spath, sizeof(spath));
        screen_put_str(sc, px, cy, pbudget, spath, style_make(t, t->fg_muted, 37, (Rgb){0}, 49, ATTR_NONE));
    }
    cy += 2;

    /* Row 4: Grouped rounded action buttons — flush left, generous spacing, zero grid clutter */
    draw_action_bar(sc, st, s, ix, cy, iw);
    cy += 2;

    /* ========================================================================
     * 2) Unified 2-Section Tabbed-Preview Card (scrollable tabs + live pane)
     * ======================================================================== */
    int card_y = cy;
    int card_h = (y + h) - card_y;
    if (card_h < 7) return;

    int max_vis_tabs = (card_h >= 20) ? 5 : (card_h >= 14 ? 4 : 3);
    int vis_tabs = (s->n_windows < max_vis_tabs) ? s->n_windows : max_vis_tabs;
    if (vis_tabs < 1) vis_tabs = 1;
    int prev_inner_h = card_h - 3 - vis_tabs; /* top border + tabs + junction + preview + bottom border */
    if (prev_inner_h < 2) {
        vis_tabs = card_h - 5;
        if (vis_tabs < 1) vis_tabs = 1;
        prev_inner_h = card_h - 3 - vis_tabs;
    }

    /* Keep focused tab inside scrollable viewport */
    if (st->preview_win_pos < 0) st->preview_win_pos = 0;
    if (s->n_windows > 0 && st->preview_win_pos >= s->n_windows) st->preview_win_pos = s->n_windows - 1;
    if (st->preview_win_pos < st->tab_scroll_top) st->tab_scroll_top = st->preview_win_pos;
    if (st->preview_win_pos >= st->tab_scroll_top + vis_tabs) {
        st->tab_scroll_top = st->preview_win_pos - vis_tabs + 1;
    }
    int max_tab_scroll = s->n_windows - vis_tabs;
    if (max_tab_scroll < 0) max_tab_scroll = 0;
    if (st->tab_scroll_top > max_tab_scroll) st->tab_scroll_top = max_tab_scroll;
    if (st->tab_scroll_top < 0) st->tab_scroll_top = 0;

    Rgb frame_col = (st->focus == FOCUS_TABS) ? theme_mix(t->border_dim, t->ansi[4], 0.55) : t->border_dim;
    CellStyle frame_bd = style_make(t, frame_col, st->focus == FOCUS_TABS ? 34 : 90, (Rgb){0}, 49, ATTR_NONE);
    CellStyle inner_hl = style_make(t, t->border_dim, 90, (Rgb){0}, 49, ATTR_NONE);
    CellStyle empty_bg = style_default();
    CellStyle well_bg  = style_default(); /* clean terminal background — zero border seam */

    /* Outer unified rounded card */
    screen_box(sc, ix, card_y, iw, card_h, frame_bd, empty_bg, false);

    if (s->n_windows > 0 && iw > 16) {
        char tlbl[28];
        if (s->n_windows > vis_tabs) {
            snprintf(tlbl, sizeof(tlbl), " %d/%d tabs ", st->preview_win_pos + 1, s->n_windows);
        } else {
            snprintf(tlbl, sizeof(tlbl), " %d %s ", s->n_windows, s->n_windows == 1 ? "tab" : "tabs");
        }
        screen_put_str(sc, ix + 2, card_y, iw - 4, tlbl,
                       style_make(t, st->focus == FOCUS_TABS ? t->ansi[4] : t->fg_muted,
                                  st->focus == FOCUS_TABS ? 34 : 90, (Rgb){0}, 49,
                                  st->focus == FOCUS_TABS ? ATTR_BOLD : ATTR_NONE));
    }

    int inner_x = ix + 1;
    int inner_w = iw - 2;
    int tab_start_y = card_y + 1;
    st->tabs_y0 = tab_start_y;
    st->tabs_y1 = tab_start_y + vis_tabs - 1;

    bool show_tab_sb = (s->n_windows > vis_tabs);
    int trow_w  = show_tab_sb ? (inner_w - 2) : inner_w;

    for (int r = 0; r < vis_tabs; r++) {
        int ti = st->tab_scroll_top + r;
        int ry = tab_start_y + r;
        if (ti >= s->n_windows) break;

        const TmuxWindow *win = &s->windows[ti];
        bool is_sel = (ti == st->preview_win_pos);
        bool is_hov = (st->hov_kind == HIT_TAB_ROW && st->hov_id == ti);
        bool is_prs = (st->press_kind == HIT_TAB_ROW && st->press_id == ti);

        Rgb tbg = {0};
        if (is_prs)                                 tbg = t->surface_pressed;
        else if (is_sel && st->focus == FOCUS_TABS) tbg = t->surface_sel;
        else if (is_hov)                            tbg = t->surface_hover;
        else if (is_sel)                            tbg = t->surface_chip_dim;

        CellStyle row_st = style_make(t, t->fg, 39, tbg, tbg.valid ? 100 : 49, ATTR_NONE);
        screen_fill_rect(sc, inner_x, ry, trow_w, 1, row_st);

        if (is_sel && st->focus == FOCUS_TABS) {
            screen_set_cell(sc, inner_x, ry, "┃", 3, 1, style_make(t, t->ansi[4], 34, tbg, 49, ATTR_NONE));
        } else if (win->active) {
            screen_put_str(sc, inner_x + 1, ry, 2, "▸", style_make(t, t->ansi[4], 34, tbg, 49, ATTR_NONE));
        }

        char idx_s[8];
        snprintf(idx_s, sizeof(idx_s), "%d", win->index);
        screen_put_str(sc, inner_x + 3, ry, 3, idx_s, style_make(t, t->fg_muted, 90, tbg, 49, ATTR_NONE));

        screen_put_str(sc, inner_x + 6, ry, 2, ui_process_icon(win->cmd),
                       style_make(t, is_sel || is_hov ? t->ansi[6] : t->ansi[4], 36, tbg, 49, ATTR_NONE));

        char cmd_d[18];
        utf8_truncate(win->cmd[0] ? win->cmd : win->name, 14, cmd_d, sizeof(cmd_d));
        screen_put_str(sc, inner_x + 9, ry, 14, cmd_d,
                       style_make(t, t->fg, 39, tbg, 49, (is_sel || is_hov) ? ATTR_BOLD : ATTR_NONE));

        int p_rem = trow_w - 28;
        if (p_rem > 6 && win->path[0]) {
            char pshort[64];
            ui_shorten_path(win->path, p_rem, pshort, sizeof(pshort));
            screen_put_str(sc, inner_x + 24, ry, p_rem, pshort,
                           style_make(t, is_sel ? t->fg_sub : t->fg_muted, 37, tbg, 49, ATTR_NONE));
        }
        if (win->panes > 1) {
            char pcnt[12];
            snprintf(pcnt, sizeof(pcnt), "%dp", win->panes);
            screen_put_str(sc, inner_x + trow_w - (int)strlen(pcnt) - 1, ry, 8, pcnt,
                           style_make(t, t->fg_muted, 90, tbg, 49, ATTR_NONE));
        }

        ui_hits_add(&st->hits, inner_x, ry, trow_w, 1, HIT_TAB_ROW, ti, win->index);
    }

    if (show_tab_sb) {
        int sb_x = ix + iw - 2;
        int thumb_h = (vis_tabs * vis_tabs) / s->n_windows;
        if (thumb_h < 1) thumb_h = 1;
        int thumb_y = (max_tab_scroll > 0) ? (st->tab_scroll_top * (vis_tabs - thumb_h)) / max_tab_scroll : 0;
        for (int r = 0; r < vis_tabs; r++) {
            bool in_thumb = (r >= thumb_y && r < thumb_y + thumb_h);
            screen_set_cell(sc, sb_x, tab_start_y + r, in_thumb ? "┃" : "│", 3, 1,
                            style_make(t, in_thumb ? t->ansi[4] : t->border_dim, in_thumb ? 34 : 90, (Rgb){0}, 49, ATTR_NONE));
        }
    }

    int junc_y = tab_start_y + vis_tabs;
    screen_set_cell(sc, ix, junc_y, "├", 3, 1, frame_bd);
    screen_hline(sc, inner_x, junc_y, inner_w, "─", inner_hl);
    screen_set_cell(sc, ix + iw - 1, junc_y, "┤", 3, 1, frame_bd);

    int prev_y = junc_y + 1;
    if (prev_inner_h <= 0 || inner_w <= 2) return;

    screen_fill_rect(sc, inner_x, prev_y, inner_w, prev_inner_h, well_bg);
    ui_hits_add(&st->hits, inner_x, prev_y, inner_w, prev_inner_h, HIT_PREVIEW_PANE, 0, 0);

    int text_w = inner_w - 4;
    if (text_w <= 2) return;

    if (st->prev_buf.count == 0) {
        screen_put_str(sc, inner_x + 2, prev_y + 1, text_w, "(empty pane)",
                       style_make(t, t->fg_muted, 90, (Rgb){0}, 49, ATTR_NONE));
        return;
    }

    int pad_top = (prev_inner_h >= 6) ? 1 : 0;
    int draw_h  = prev_inner_h - pad_top;
    int max_off = st->prev_buf.count - draw_h;
    if (max_off < 0) max_off = 0;
    if (st->prev_scroll > max_off) st->prev_scroll = max_off;
    if (st->prev_scroll < 0) st->prev_scroll = 0;

    int start = max_off - st->prev_scroll;
    CellStyle run_st = well_bg;
    for (int i = 0; i < start && i < st->prev_buf.count; i++) {
        screen_scan_ansi_style(st->prev_buf.lines[i], &run_st, well_bg);
    }
    for (int r = 0; r < draw_h && start + r < st->prev_buf.count; r++) {
        screen_put_ansi_state(sc, inner_x + 2, prev_y + pad_top + r, text_w,
                              st->prev_buf.lines[start + r], &run_st, well_bg);
    }
}

static void draw_context_menu(Screen *sc, PickerState *st, int cols, int rows) {
    if (st->ctx_kind == CTX_NONE || st->ctx_count <= 0) return;
    const Theme *t = &st->theme;

    int mw = 28;
    int extra_seps = 0;
    for (int i = 0; i < st->ctx_count; i++) {
        if (st->ctx_items[i].separator_before) extra_seps++;
    }
    int mh = 4 + st->ctx_count + extra_seps;

    int mx = st->ctx_x;
    int my = st->ctx_y;
    if (mx + mw > cols - 1) mx = cols - mw - 1;
    if (my + mh > rows - 1) my = rows - mh - 1;
    if (mx < 2) mx = 2;
    if (my < 2) my = 2;

    ui_hits_add(&st->hits, 1, 1, cols, rows, HIT_CTX_BACKDROP, 0, 0);

    if (t->truecolor) {
        Rgb shadow = theme_mix(t->bg, (Rgb){0, 0, 0, true}, 0.55);
        CellStyle sh = style_make(t, t->fg, 39, shadow, 49, ATTR_NONE);
        screen_fill_rect(sc, mx + 1, my + mh, mw, 1, sh);
        screen_fill_rect(sc, mx + mw, my + 1, 1, mh, sh);
    }

    CellStyle mbd = style_make(t, t->ansi[4], 34, t->surface_menu, 49, ATTR_NONE);
    CellStyle mbg = style_make(t, t->fg, 39, t->surface_menu, 49, ATTR_NONE);
    screen_box(sc, mx, my, mw, mh, mbd, mbg, true);

    int ry = my + 1;
    if (st->ctx_kind == CTX_SESSION && st->ctx_sess_idx >= 0 && st->ctx_sess_idx < st->sessions.count) {
        const TmuxSession *s = &st->sessions.items[st->ctx_sess_idx];
        char nm[20];
        utf8_truncate(s->name, mw - 9, nm, sizeof(nm));
        ui_draw_chip(sc, t, mx + 2, ry, hero_chip_style(s), session_icon(s), nm, t->surface_menu);
    } else if (st->ctx_kind == CTX_TAB && st->ctx_sess_idx >= 0) {
        const TmuxSession *s = &st->sessions.items[st->ctx_sess_idx];
        if (st->ctx_tab_pos >= 0 && st->ctx_tab_pos < s->n_windows) {
            const TmuxWindow *w = &s->windows[st->ctx_tab_pos];
            char hdr[32];
            snprintf(hdr, sizeof(hdr), "%d: %s", w->index, w->cmd[0] ? w->cmd : w->name);
            screen_put_str(sc, mx + 2, ry, mw - 4, hdr,
                           style_make(t, t->ansi[4], 34, t->surface_menu, 49, ATTR_BOLD));
        }
    }
    ry++;

    screen_hline(sc, mx + 1, ry, mw - 2, "─",
                 style_make(t, t->border_dim, 90, t->surface_menu, 49, ATTR_NONE));
    ry++;

    for (int i = 0; i < st->ctx_count; i++) {
        const CtxItem *it = &st->ctx_items[i];
        if (it->separator_before) {
            screen_hline(sc, mx + 2, ry, mw - 4, "─",
                         style_make(t, t->border_dim, 90, t->surface_menu, 49, ATTR_NONE));
            ry++;
        }

        bool is_sel = (i == st->ctx_sel);
        bool is_prs = (st->press_kind == HIT_CTX_ITEM && st->press_id == i);
        Rgb ibg = is_prs ? (it->danger ? t->ansi[1] : t->surface_pressed)
                : is_sel ? (it->danger ? theme_mix(t->surface_menu, t->ansi[1], 0.25) : t->surface_hover)
                : t->surface_menu;
        Rgb ifg = is_prs ? theme_contrast_fg(t, ibg)
                : it->danger ? t->ansi[1]
                : (is_sel ? t->fg : t->fg_sub);

        CellStyle ist = style_make(t, ifg, it->danger ? 31 : (is_sel ? 39 : 37),
                                   ibg, is_sel ? 100 : 49,
                                   (is_sel || is_prs) ? ATTR_BOLD : ATTR_NONE);
        screen_fill_rect(sc, mx + 1, ry, mw - 2, 1, ist);

        char row_txt[40];
        snprintf(row_txt, sizeof(row_txt), "%s  %s", it->icon, it->label);
        screen_put_str(sc, mx + 2, ry, mw - 7, row_txt, ist);

        if (it->shortcut && it->shortcut[0]) {
            int sw = utf8_str_width(it->shortcut);
            screen_put_str(sc, mx + mw - sw - 2, ry, sw + 1, it->shortcut,
                           style_make(t, is_prs ? ifg : t->fg_muted, 90, ibg, is_sel ? 100 : 49, ATTR_NONE));
        }

        ui_hits_add(&st->hits, mx + 1, ry, mw - 2, 1, HIT_CTX_ITEM, i, (int)it->action);
        ry++;
    }
}

static void draw_new_modal(Screen *sc, PickerState *st, int cols, int rows) {
    if (!st->new_modal_open) return;
    const Theme *t = &st->theme;

    int mw = (cols < 54) ? cols - 4 : 50;
    int mh = 10;
    int mx = (cols - mw) / 2 + 1;
    int my = (rows - mh) / 2 + 1;

    ui_hits_add(&st->hits, 1, 1, cols, rows, HIT_NEW_CANCEL, 0, 0);
    if (t->truecolor) {
        Rgb shadow = theme_mix(t->bg, (Rgb){0, 0, 0, true}, 0.55);
        CellStyle sh = style_make(t, t->fg, 39, shadow, 49, ATTR_NONE);
        screen_fill_rect(sc, mx + 1, my + mh, mw, 1, sh);
        screen_fill_rect(sc, mx + mw, my + 1, 1, mh, sh);
    }

    CellStyle mbd = style_make(t, t->ansi[4], 34, t->surface_menu, 49, ATTR_NONE);
    CellStyle mbg = style_make(t, t->fg, 39, t->surface_menu, 49, ATTR_NONE);
    screen_box(sc, mx, my, mw, mh, mbd, mbg, true);
    screen_put_str(sc, mx + 2, my, mw - 4, " 󰐃 New Persisted Session ",
                   style_make(t, t->fg, 39, t->surface_menu, 49, ATTR_BOLD));

    char msg[96];
    PersistValidStatus vst = persist_validate_name(st->new_input, NULL, SESS_EPHEMERAL,
                                                   st->cfg->primary, &st->sessions, msg, sizeof(msg));

    int ix = mx + 3;
    int iw = mw - 6;
    Rgb bcol = (vst == PVAL_OK) ? t->ansi[2]
             : (vst == PVAL_EMPTY ? theme_mix(t->border_dim, t->ansi[4], 0.30) : t->ansi[1]);
    screen_box(sc, ix, my + 2, iw, 3,
               style_make(t, bcol, 34, t->surface_menu, 49, ATTR_NONE),
               style_make(t, t->fg, 39, t->surface_menu, 49, ATTR_NONE), true);

    screen_put_str(sc, ix + 2, my + 3, 3, "❯ ",
                   style_make(t, t->ansi[4], 34, t->surface_menu, 49, ATTR_BOLD));
    if (st->new_input[0]) {
        int nw = screen_put_str(sc, ix + 4, my + 3, iw - 7, st->new_input,
                                style_make(t, t->fg, 39, t->surface_menu, 49, ATTR_BOLD));
        screen_set_cell(sc, ix + 4 + nw, my + 3, " ", 1, 1,
                        style_make(t, t->fg, 39, t->surface_menu, 49, ATTR_REVERSE));
    } else {
        screen_set_cell(sc, ix + 4, my + 3, " ", 1, 1,
                        style_make(t, t->fg, 39, t->surface_menu, 49, ATTR_REVERSE));
        screen_put_str(sc, ix + 5, my + 3, iw - 8, "new-session-name",
                       style_make(t, t->fg_muted, 37, t->surface_menu, 49, ATTR_NONE));
    }

    char mbuf[64];
    utf8_truncate(msg, iw, mbuf, sizeof(mbuf));
    screen_put_str(sc, ix, my + 5, iw, mbuf,
                   style_make(t, vst == PVAL_OK ? t->ansi[2] : (vst == PVAL_EMPTY ? t->fg_sub : t->ansi[1]),
                              37, t->surface_menu, 49, ATTR_NONE));

    int bx = ix;
    bx += ui_draw_action(sc, t, &st->hits, bx, my + 7, UI_ENTER_GLYPH, NULL, "create & switch",
                         vst == PVAL_OK ? BTN_ACCENT : BTN_DEFAULT,
                         st->hov_kind == HIT_NEW_CONFIRM, st->press_kind == HIT_NEW_CONFIRM,
                         t->surface_menu, HIT_NEW_CONFIRM, 0) + 1;
    ui_draw_action(sc, t, &st->hits, bx, my + 7, "esc", NULL, "cancel",
                   BTN_DEFAULT, st->hov_kind == HIT_NEW_CANCEL, st->press_kind == HIT_NEW_CANCEL,
                   t->surface_menu, HIT_NEW_CANCEL, 0);
}

static void render_picker(PickerState *st, StrBuf *out) {
    int cols = 100, rows = 30;
    term_get_size(&cols, &rows);
    screen_resize(&st->screen, cols, rows);

    const Theme *t = &st->theme;
    Screen *sc = &st->screen;
    int64_t now_s = (int64_t)time(NULL);
    int64_t now_ms = term_now_ms();

    ui_hits_clear(&st->hits);
    screen_clear(sc, style_default());

    draw_top_bar(sc, st, cols, now_ms);

    int body_y = 4;
    int body_h = rows - 6;
    if (body_h < 6) body_h = 6;

    if (cols >= 80) {
        int left_w = (cols * 38) / 100;
        if (left_w < 34) left_w = 34;
        if (left_w > 46) left_w = 46;
        int div_x = 2 + left_w + 1;
        int right_x = div_x + 3;
        int right_w = cols - right_x - 1;

        draw_left_list(sc, st, 2, body_y, left_w, body_h, now_s);

        /* Single sleek vertical hairline divider between panes */
        screen_vline(sc, div_x, body_y, body_h, "│",
                     style_make(t, t->border_dim, 90, (Rgb){0}, 49, ATTR_NONE));

        if (right_w >= 28) {
            draw_right_inspector(sc, st, right_x, body_y, right_w, body_h, now_s);
        }
    } else {
        draw_left_list(sc, st, 2, body_y, cols - 2, body_h, now_s);
    }

    /* Footer hairline + sleek flat quick actions */
    int fh_y = rows - 1;
    screen_hline(sc, 2, fh_y, cols - 2, "─", style_make(t, t->border_dim, 90, (Rgb){0}, 49, ATTR_NONE));

    int fy = rows;
    int fx = 2;
    fx += ui_draw_action(sc, t, &st->hits, fx, fy, "^n", NULL, "new",
                         BTN_GHOST, st->hov_kind == HIT_BTN_NEW, st->press_kind == HIT_BTN_NEW,
                         (Rgb){0}, HIT_BTN_NEW, 0) + 1;
    if ((st->sessions.n_grace > 0 || st->sessions.n_purgatory > 0) && fx + 14 < cols) {
        fx += ui_draw_action(sc, t, &st->hits, fx, fy, "^t", NULL, "reopen",
                             BTN_GHOST, st->hov_kind == HIT_BTN_REOPEN, st->press_kind == HIT_BTN_REOPEN,
                             (Rgb){0}, HIT_BTN_REOPEN, 0) + 1;
        fx += ui_draw_action(sc, t, &st->hits, fx, fy, "^x", NULL, "prune",
                             BTN_GHOST, st->hov_kind == HIT_BTN_PRUNE, st->press_kind == HIT_BTN_PRUNE,
                             (Rgb){0}, HIT_BTN_PRUNE, 0) + 1;
    }

    const char *hint_full = "←→↑↓ move   " UI_ENTER_GLYPH " select   m menu   esc";
    int hw = utf8_str_width(hint_full);
    if (cols - hw - 2 > fx + 2) {
        int hx = cols - hw - 2;
        CellStyle ks = style_make(t, t->ansi[5], 35, (Rgb){0}, 49, ATTR_NONE);
        CellStyle ds = style_make(t, t->fg_muted, 90, (Rgb){0}, 49, ATTR_NONE);
        hx += screen_put_str(sc, hx, fy, 5, "←→↑↓ ", ks);
        hx += screen_put_str(sc, hx, fy, 8, "move   ", ds);
        hx += screen_put_str(sc, hx, fy, 3, UI_ENTER_GLYPH " ", ks);
        hx += screen_put_str(sc, hx, fy, 10, "select   ", ds);
        hx += screen_put_str(sc, hx, fy, 3, "m ", ks);
        hx += screen_put_str(sc, hx, fy, 8, "menu   ", ds);
        screen_put_str(sc, hx, fy, 4, "esc", ks);
    }

    draw_context_menu(sc, st, cols, rows);
    draw_new_modal(sc, st, cols, rows);

    if (screen_present(sc, t, out) > 0) {
        term_flush_frame(out);
    }
    st->dirty = false;
}

/* ============================================================================
 * Event Loop (strict dirty tracking — 0 writes/sec at idle!)
 * ============================================================================ */

static void handle_new_modal_event(PickerState *st, const InputEvent *ev) {
    bool submit = false;
    if (ev->type == EV_MOUSE) {
        const HitRegion *h = ui_hits_find(&st->hits, ev->mx, ev->my);
        int nk = h ? h->kind : HIT_NONE;
        if (nk != st->hov_kind) { st->hov_kind = nk; st->dirty = true; }
        if (ev->button == MOUSE_LEFT && ev->mouse_act == MOUSE_ACT_DOWN) {
            st->press_kind = st->hov_kind; st->dirty = true;
        } else if (ev->button == MOUSE_LEFT && ev->mouse_act == MOUSE_ACT_UP) {
            int act = (st->press_kind == st->hov_kind) ? st->press_kind : HIT_NONE;
            if (st->press_kind != HIT_NONE) { st->press_kind = HIT_NONE; st->dirty = true; }
            if (act == HIT_NEW_CONFIRM) submit = true;
            else if (act == HIT_NEW_CANCEL) { st->new_modal_open = false; st->dirty = true; }
        }
    } else if (ev->type == EV_KEY) {
        int len = (int)strlen(st->new_input);
        st->dirty = true;
        if (ev->key == KEY_ESC || (ev->key == KEY_CTRL && ev->ch == 'c')) {
            st->new_modal_open = false;
        } else if (ev->key == KEY_ENTER) {
            submit = true;
        } else if (ev->key == KEY_BACKSPACE) {
            if (len > 0) st->new_input[len - 1] = '\0';
        } else if (ev->key == KEY_CTRL && ev->ch == 'u') {
            st->new_input[0] = '\0';
        } else if (ev->key == KEY_CHAR && ev->ch) {
            if (ev->ch == ' ') {
                if (len > 0 && len < 32 && st->new_input[len - 1] != '-') {
                    st->new_input[len] = '-';
                    st->new_input[len + 1] = '\0';
                }
            } else if (isalnum((unsigned char)ev->ch) || ev->ch == '-' || ev->ch == '_') {
                if (len < 32) {
                    st->new_input[len] = (char)tolower((unsigned char)ev->ch);
                    st->new_input[len + 1] = '\0';
                }
            }
        }
    }

    if (submit) {
        PersistValidStatus vst = persist_validate_name(st->new_input, NULL, SESS_EPHEMERAL,
                                                       st->cfg->primary, &st->sessions, NULL, 0);
        if (vst == PVAL_OK && tmux_new_persisted(st->cfg, st->new_input)) {
            st->new_modal_open = false;
            trigger_switch(st, st->new_input, -1);
        }
    }
}

static void handle_ctx_event(PickerState *st, const InputEvent *ev) {
    if (ev->type == EV_KEY) {
        st->dirty = true;
        if (ev->key == KEY_ESC || (ev->key == KEY_CTRL && ev->ch == 'c')) {
            st->ctx_kind = CTX_NONE;
        } else if (ev->key == KEY_UP || (ev->key == KEY_CHAR && ev->ch == 'k')) {
            st->ctx_sel = (st->ctx_sel - 1 + st->ctx_count) % st->ctx_count;
        } else if (ev->key == KEY_DOWN || (ev->key == KEY_CHAR && ev->ch == 'j')) {
            st->ctx_sel = (st->ctx_sel + 1) % st->ctx_count;
        } else if (ev->key == KEY_ENTER) {
            execute_ctx_action(st, st->ctx_items[st->ctx_sel].action);
        } else if (ev->key == KEY_CHAR) {
            for (int i = 0; i < st->ctx_count; i++) {
                if (st->ctx_items[i].shortcut && st->ctx_items[i].shortcut[0] == ev->ch) {
                    execute_ctx_action(st, st->ctx_items[i].action);
                    return;
                }
            }
        }
    } else if (ev->type == EV_MOUSE) {
        const HitRegion *h = ui_hits_find(&st->hits, ev->mx, ev->my);
        int nk = (h && h->kind == HIT_CTX_ITEM) ? HIT_CTX_ITEM : HIT_NONE;
        int nid = (h && h->kind == HIT_CTX_ITEM) ? h->id : -1;
        if (nk != st->hov_kind || nid != st->hov_id) {
            st->hov_kind = nk; st->hov_id = nid;
            if (nk == HIT_CTX_ITEM) st->ctx_sel = nid;
            st->dirty = true;
        }
        if (ev->button == MOUSE_LEFT && ev->mouse_act == MOUSE_ACT_DOWN) {
            if (nk == HIT_CTX_ITEM) {
                st->press_kind = HIT_CTX_ITEM; st->press_id = nid; st->dirty = true;
            } else {
                st->ctx_kind = CTX_NONE; st->dirty = true;
            }
        } else if (ev->button == MOUSE_LEFT && ev->mouse_act == MOUSE_ACT_UP) {
            if (nk == HIT_CTX_ITEM && st->press_kind == HIT_CTX_ITEM && st->press_id == nid) {
                st->press_kind = HIT_NONE;
                execute_ctx_action(st, (CtxAction)h->aux);
            } else if (st->press_kind != HIT_NONE) {
                st->press_kind = HIT_NONE; st->dirty = true;
            }
        } else if (ev->button == MOUSE_RIGHT && ev->mouse_act == MOUSE_ACT_DOWN) {
            st->ctx_kind = CTX_NONE; st->dirty = true;
        }
    }
}

static void handle_main_event(PickerState *st, const InputEvent *ev) {
    if (ev->type == EV_MOUSE) {
        const HitRegion *h = ui_hits_find(&st->hits, ev->mx, ev->my);
        int nk = h ? h->kind : HIT_NONE;
        int nid = h ? h->id : -1;

        if (nk != st->hov_kind || nid != st->hov_id) {
            st->hov_kind = nk;
            st->hov_id = nid;
            st->dirty = true;
        }

        if (ev->button == MOUSE_WHEEL_UP || ev->button == MOUSE_WHEEL_DOWN) {
            int dir = (ev->button == MOUSE_WHEEL_UP) ? -1 : 1;
            if (ev->mx >= st->right_x && ev->mx < st->right_x + st->right_w) {
                if (st->tabs_y0 > 0 && ev->my >= st->tabs_y0 && ev->my <= st->tabs_y1) {
                    /* Scroll through all tabs smoothly via mouse wheel */
                    if (st->preview_sess_idx >= 0) {
                        const TmuxSession *s = &st->sessions.items[st->preview_sess_idx];
                        if (s->n_windows > 0) {
                            int np = st->preview_win_pos + dir;
                            if (np < 0) np = 0;
                            if (np >= s->n_windows) np = s->n_windows - 1;
                            if (np != st->preview_win_pos) {
                                st->preview_win_pos = np;
                                refresh_preview_cache(st, false);
                                st->dirty = true;
                            }
                        }
                    }
                } else {
                    int ns = st->prev_scroll - dir * 3;
                    if (ns < 0) ns = 0;
                    if (ns != st->prev_scroll) { st->prev_scroll = ns; st->dirty = true; }
                }
            } else {
                select_vis_index(st, st->selected + dir);
            }
            return;
        }

        if (ev->mouse_act == MOUSE_ACT_MOVE) {
            if (h && h->kind == HIT_SESSION_ROW) {
                if (h->aux != st->preview_sess_idx) {
                    if (st->hover_cand_idx != h->aux) {
                        st->hover_cand_idx = h->aux;
                        st->hover_since_ms = term_now_ms();
                    }
                } else {
                    st->hover_cand_idx = -1;
                }
            } else {
                st->hover_cand_idx = -1;
            }

            if (h && h->kind == HIT_TAB_ROW && st->preview_sess_idx >= 0) {
                if (st->preview_win_pos != h->id) {
                    st->preview_win_pos = h->id;
                    refresh_preview_cache(st, false);
                    st->dirty = true;
                }
            }
            return;
        }

        if (ev->button == MOUSE_RIGHT && ev->mouse_act == MOUSE_ACT_DOWN) {
            if (h && h->kind == HIT_SESSION_ROW) {
                select_vis_index(st, h->id);
                open_session_ctx_menu(st, ev->mx, ev->my, h->aux);
            } else if (h && h->kind == HIT_TAB_ROW && st->preview_sess_idx >= 0) {
                st->preview_win_pos = h->id;
                open_tab_ctx_menu(st, ev->mx, ev->my, st->preview_sess_idx, h->id);
            }
            return;
        }

        if (ev->button == MOUSE_LEFT && ev->mouse_act == MOUSE_ACT_DOWN) {
            st->press_kind = nk;
            st->press_id   = nid;
            st->dirty = true;

            if (h && h->kind == HIT_SESSION_ROW) {
                bool was_selected = (st->focus == FOCUS_SIDEBAR && h->id == st->selected);
                st->focus = FOCUS_SIDEBAR;
                select_vis_index(st, h->id);
                if (ev->double_click || was_selected) {
                    st->press_kind = HIT_NONE;
                    trigger_select_item(st, h->aux, -1);
                }
            }
            return;
        }

        if (ev->button == MOUSE_LEFT && ev->mouse_act == MOUSE_ACT_UP) {
            int act_kind = (st->press_kind == nk && st->press_id == nid) ? st->press_kind : HIT_NONE;
            int act_id   = st->press_id;
            if (st->press_kind != HIT_NONE) { st->press_kind = HIT_NONE; st->press_id = -1; st->dirty = true; }

            switch (act_kind) {
                case HIT_SEARCH_BAR:
                    st->search_focused = true; st->dirty = true;
                    break;
                case HIT_SEARCH_CLEAR:
                    st->query[0] = '\0';
                    rebuild_visible(st, NULL);
                    refresh_preview_cache(st, false);
                    break;
                case HIT_FILTER_ALL:
                    st->filter = FILT_ALL; rebuild_visible(st, NULL); refresh_preview_cache(st, false);
                    break;
                case HIT_FILTER_PERSISTED:
                    st->filter = FILT_PERSISTED; rebuild_visible(st, NULL); refresh_preview_cache(st, false);
                    break;
                case HIT_FILTER_EPHEMERAL:
                    st->filter = FILT_EPHEMERAL; rebuild_visible(st, NULL); refresh_preview_cache(st, false);
                    break;
                case HIT_FILTER_PURGATORY:
                    st->filter = FILT_PURGATORY; rebuild_visible(st, NULL); refresh_preview_cache(st, false);
                    break;
                case HIT_TAB_ROW:
                    if (st->preview_sess_idx >= 0) {
                        const TmuxSession *s = &st->sessions.items[st->preview_sess_idx];
                        if (is_purg_window(s)) {
                            trigger_select_item(st, st->preview_sess_idx, -1);
                        } else if (act_id >= 0 && act_id < s->n_windows) {
                            trigger_switch(st, s->name, s->windows[act_id].index);
                        }
                    }
                    break;
                case HIT_BTN_SWITCH:
                    if (st->preview_sess_idx >= 0) trigger_select_item(st, st->preview_sess_idx, -1);
                    break;
                case HIT_BTN_PERSIST:
                    do_persist_session(st, st->preview_sess_idx);
                    break;
                case HIT_BTN_DEMOTE:
                    do_demote_session(st, st->preview_sess_idx);
                    break;
                case HIT_BTN_KILL:
                    do_kill_session(st, st->preview_sess_idx, false);
                    break;
                case HIT_BTN_KILL_CONFIRM:
                    do_kill_session(st, st->preview_sess_idx, true);
                    break;
                case HIT_BTN_KILL_CANCEL:
                    st->confirm_kill[0] = '\0'; st->dirty = true;
                    break;
                case HIT_BTN_NEW:
                    st->new_modal_open = true; st->new_input[0] = '\0'; st->dirty = true;
                    break;
                case HIT_BTN_REOPEN:
                    if (tmux_reopen_ephemeral(st->cfg, st->cfg->current)) st->running = false;
                    else set_toast(st, "no closed sessions to reopen", true);
                    break;
                case HIT_BTN_PRUNE: {
                    int n = tmux_prune_ephemerals(st->cfg);
                    char msg[64];
                    snprintf(msg, sizeof(msg), n > 0 ? "✓ pruned %d ephemeral session(s)" : "nothing to prune", n);
                    set_toast(st, msg, n == 0);
                    reload_sessions(st, NULL);
                    break;
                }
                default:
                    if (act_kind != HIT_SEARCH_BAR && st->search_focused) {
                        st->search_focused = false; st->dirty = true;
                    }
                    break;
            }
        }
        return;
    }

    if (ev->type != EV_KEY) return;

    if (st->confirm_kill[0]) {
        if (ev->key == KEY_LEFT || ev->key == KEY_RIGHT || ev->key == KEY_TAB ||
            (ev->key == KEY_CHAR && (ev->ch == 'h' || ev->ch == 'l'))) {
            st->kill_confirm_idx = 1 - st->kill_confirm_idx;
            st->dirty = true;
        } else if (ev->key == KEY_ENTER) {
            if (st->kill_confirm_idx == 0) do_kill_session(st, st->preview_sess_idx, true);
            else { st->confirm_kill[0] = '\0'; st->dirty = true; }
        } else if (ev->key == KEY_CHAR && (ev->ch == 'y' || ev->ch == 'Y')) {
            do_kill_session(st, st->preview_sess_idx, true);
        } else if (ev->key == KEY_ESC || (ev->key == KEY_CHAR && (ev->ch == 'n' || ev->ch == 'N'))) {
            st->confirm_kill[0] = '\0'; st->dirty = true;
        }
        return;
    }

    if (st->search_focused) {
        int qlen = (int)strlen(st->query);
        if (ev->key == KEY_ESC) {
            if (qlen > 0) {
                st->query[0] = '\0'; rebuild_visible(st, NULL); refresh_preview_cache(st, false);
            } else {
                st->search_focused = false; st->dirty = true;
            }
            return;
        }
        if (ev->key == KEY_ENTER) {
            if (st->preview_sess_idx >= 0) trigger_select_item(st, st->preview_sess_idx, -1);
            return;
        }
        if (ev->key == KEY_UP || (ev->key == KEY_CTRL && ev->ch == 'k')) { select_vis_index(st, st->selected - 1); return; }
        if (ev->key == KEY_DOWN || (ev->key == KEY_CTRL && ev->ch == 'j')) { select_vis_index(st, st->selected + 1); return; }
        if (ev->key == KEY_BACKSPACE) {
            if (qlen > 0) {
                st->query[qlen - 1] = '\0'; rebuild_visible(st, NULL); refresh_preview_cache(st, false);
            } else {
                st->search_focused = false; st->dirty = true;
            }
            return;
        }
        if (ev->key == KEY_CTRL && ev->ch == 'u') {
            st->query[0] = '\0'; rebuild_visible(st, NULL); refresh_preview_cache(st, false);
            return;
        }
        if (ev->key == KEY_CHAR && ev->ch >= 0x20 && ev->ch < 0x7f && qlen < 48) {
            st->query[qlen] = ev->ch;
            st->query[qlen + 1] = '\0';
            rebuild_visible(st, NULL);
            refresh_preview_cache(st, false);
            return;
        }
    }

    /* Spatial 2D focus navigation: SIDEBAR <-> ACTIONS <-> TABS */
    if (ev->key == KEY_ESC) {
        if (st->focus != FOCUS_SIDEBAR) {
            st->focus = FOCUS_SIDEBAR;
            st->dirty = true;
        } else if (st->query[0]) {
            st->query[0] = '\0'; rebuild_visible(st, NULL); refresh_preview_cache(st, false);
        } else {
            st->running = false;
        }
    } else if (ev->key == KEY_CTRL && ev->ch == 'c') {
        st->running = false;
    } else if (ev->key == KEY_CHAR && ev->ch == 'q') {
        st->running = false;
    } else if (ev->key == KEY_RIGHT || (ev->key == KEY_CHAR && ev->ch == 'l')) {
        if (st->preview_sess_idx >= 0) {
            const TmuxSession *s = &st->sessions.items[st->preview_sess_idx];
            InspectorAction acts[4];
            int n_acts = get_inspector_actions(s, acts);
            if (st->focus == FOCUS_SIDEBAR) {
                st->focus = FOCUS_ACTIONS;
                st->action_idx = 0;
                st->dirty = true;
            } else if (st->focus == FOCUS_ACTIONS && st->action_idx + 1 < n_acts) {
                st->action_idx++;
                st->dirty = true;
            }
        }
    } else if (ev->key == KEY_LEFT || (ev->key == KEY_CHAR && ev->ch == 'h')) {
        if (st->focus == FOCUS_ACTIONS) {
            if (st->action_idx > 0) {
                st->action_idx--;
            } else {
                st->focus = FOCUS_SIDEBAR;
            }
            st->dirty = true;
        } else if (st->focus == FOCUS_TABS) {
            st->focus = FOCUS_SIDEBAR;
            st->dirty = true;
        }
    } else if (ev->key == KEY_DOWN || (ev->key == KEY_CHAR && ev->ch == 'j')) {
        if (st->focus == FOCUS_SIDEBAR) {
            select_vis_index(st, st->selected + 1);
        } else if (st->focus == FOCUS_ACTIONS) {
            if (st->preview_sess_idx >= 0 && st->sessions.items[st->preview_sess_idx].n_windows > 0) {
                st->focus = FOCUS_TABS;
                st->preview_win_pos = 0;
                refresh_preview_cache(st, false);
                st->dirty = true;
            }
        } else if (st->focus == FOCUS_TABS && st->preview_sess_idx >= 0) {
            const TmuxSession *s = &st->sessions.items[st->preview_sess_idx];
            if (s->n_windows > 0) {
                /* Down at bottom tab wraps cleanly to top tab */
                st->preview_win_pos = (st->preview_win_pos + 1) % s->n_windows;
                refresh_preview_cache(st, false);
                st->dirty = true;
            }
        }
    } else if (ev->key == KEY_UP || (ev->key == KEY_CHAR && ev->ch == 'k')) {
        if (st->focus == FOCUS_SIDEBAR) {
            select_vis_index(st, st->selected - 1);
        } else if (st->focus == FOCUS_TABS && st->preview_sess_idx >= 0) {
            if (st->preview_win_pos <= 0) {
                /* Up at top tab returns cleanly to the top action buttons */
                st->focus = FOCUS_ACTIONS;
                st->dirty = true;
            } else {
                st->preview_win_pos--;
                refresh_preview_cache(st, false);
                st->dirty = true;
            }
        }
    } else if (ev->key == KEY_PGUP) {
        st->focus = FOCUS_SIDEBAR;
        select_vis_index(st, st->selected - 8);
    } else if (ev->key == KEY_PGDN) {
        st->focus = FOCUS_SIDEBAR;
        select_vis_index(st, st->selected + 8);
    } else if (ev->key == KEY_HOME || (ev->key == KEY_CHAR && ev->ch == 'g')) {
        st->focus = FOCUS_SIDEBAR;
        select_vis_index(st, 0);
    } else if (ev->key == KEY_END || (ev->key == KEY_CHAR && ev->ch == 'G')) {
        st->focus = FOCUS_SIDEBAR;
        select_vis_index(st, st->vis_count - 1);
    } else if (ev->key == KEY_TAB) {
        if (st->preview_sess_idx >= 0) {
            const TmuxSession *s = &st->sessions.items[st->preview_sess_idx];
            if (s->n_windows > 1) {
                st->preview_win_pos = (st->preview_win_pos + 1) % s->n_windows;
                refresh_preview_cache(st, false);
                st->dirty = true;
            }
        }
    } else if (ev->key == KEY_BACKTAB) {
        if (st->preview_sess_idx >= 0) {
            const TmuxSession *s = &st->sessions.items[st->preview_sess_idx];
            if (s->n_windows > 1) {
                st->preview_win_pos = (st->preview_win_pos - 1 + s->n_windows) % s->n_windows;
                refresh_preview_cache(st, false);
                st->dirty = true;
            }
        }
    } else if (ev->key == KEY_ENTER || (ev->key == KEY_CHAR && ev->ch == ' ' && st->focus == FOCUS_ACTIONS)) {
        if (st->preview_sess_idx >= 0) {
            const TmuxSession *s = &st->sessions.items[st->preview_sess_idx];
            if (st->focus == FOCUS_ACTIONS) {
                InspectorAction acts[4];
                int n_acts = get_inspector_actions(s, acts);
                clamp_action_idx(st);
                if (st->action_idx < n_acts) {
                    switch (acts[st->action_idx]) {
                        case ACT_SWITCH:  trigger_select_item(st, st->preview_sess_idx, -1); break;
                        case ACT_PERSIST: do_persist_session(st, st->preview_sess_idx); break;
                        case ACT_DEMOTE:  do_demote_session(st, st->preview_sess_idx); break;
                        case ACT_KILL:    do_kill_session(st, st->preview_sess_idx, false); break;
                    }
                }
            } else if (st->focus == FOCUS_TABS) {
                int widx = (s->n_windows > 0 && st->preview_win_pos >= 0 && st->preview_win_pos < s->n_windows)
                           ? s->windows[st->preview_win_pos].index : -1;
                trigger_select_item(st, st->preview_sess_idx, widx);
            } else {
                trigger_select_item(st, st->preview_sess_idx, -1);
            }
        }
    } else if ((ev->key == KEY_CHAR && ev->ch == '/') || (ev->key == KEY_CTRL && ev->ch == 'f')) {
        st->search_focused = true; st->dirty = true;
    } else if (ev->key == KEY_CHAR && ev->ch == '1') {
        st->filter = FILT_ALL; rebuild_visible(st, NULL); refresh_preview_cache(st, false);
    } else if (ev->key == KEY_CHAR && ev->ch == '2') {
        st->filter = FILT_PERSISTED; rebuild_visible(st, NULL); refresh_preview_cache(st, false);
    } else if (ev->key == KEY_CHAR && ev->ch == '3') {
        st->filter = FILT_EPHEMERAL; rebuild_visible(st, NULL); refresh_preview_cache(st, false);
    } else if (ev->key == KEY_CHAR && ev->ch == '4' && st->sessions.n_purgatory > 0) {
        st->filter = FILT_PURGATORY; rebuild_visible(st, NULL); refresh_preview_cache(st, false);
    } else if (ev->key == KEY_CHAR && (ev->ch == 'p' || ev->ch == 'r')) {
        do_persist_session(st, st->preview_sess_idx);
    } else if (ev->key == KEY_CHAR && ev->ch == 'd') {
        do_demote_session(st, st->preview_sess_idx);
    } else if ((ev->key == KEY_CHAR && ev->ch == 'x') || (ev->key == KEY_CTRL && ev->ch == 'd')) {
        do_kill_session(st, st->preview_sess_idx, false);
    } else if (ev->key == KEY_CHAR && ev->ch == 'm') {
        if (st->preview_sess_idx >= 0) {
            open_session_ctx_menu(st, st->left_x + 16, st->left_y + 5, st->preview_sess_idx);
        }
    } else if (ev->key == KEY_CHAR && ev->ch == 't') {
        if (st->preview_sess_idx >= 0 && !is_purg_window(&st->sessions.items[st->preview_sess_idx])) {
            char name[65];
            snprintf(name, sizeof(name), "%s", st->sessions.items[st->preview_sess_idx].name);
            if (tmux_new_window(st->cfg, name)) {
                set_toast(st, "✓ opened new tab", false);
                reload_sessions(st, name);
            }
        }
    } else if (ev->key == KEY_CTRL && ev->ch == 'n') {
        st->new_modal_open = true; st->new_input[0] = '\0'; st->dirty = true;
    } else if (ev->key == KEY_CTRL && ev->ch == 't') {
        if (tmux_reopen_ephemeral(st->cfg, st->cfg->current)) st->running = false;
        else set_toast(st, "no closed sessions to reopen", true);
    } else if (ev->key == KEY_CTRL && ev->ch == 'x') {
        int n = tmux_prune_ephemerals(st->cfg);
        char msg[64];
        snprintf(msg, sizeof(msg), n > 0 ? "✓ pruned %d ephemeral session(s)" : "nothing to prune", n);
        set_toast(st, msg, n == 0);
        reload_sessions(st, NULL);
    } else if (ev->key == KEY_CTRL && ev->ch == 'r') {
        reload_sessions(st, NULL);
        set_toast(st, "✓ refreshed", false);
    }
}

int picker_run(const TmuxCfg *cfg) {
    PickerState st;
    memset(&st, 0, sizeof(st));
    st.cfg = cfg;
    st.running = true;
    st.dirty = true;
    st.selected = -1;
    st.preview_sess_idx = -1;
    st.hover_cand_idx = -1;
    st.attach_win = -1;
    session_list_init(&st.sessions);
    screen_init(&st.screen);

    if (!term_init(cfg->attach_mode, true)) {
        fprintf(stderr, "[tmux-tui] failed to initialize terminal.\n");
        return 1;
    }

    char bg_hex[16] = {0}, fg_hex[16] = {0};
    tmux_query_theme_vars(cfg, bg_hex, sizeof(bg_hex), fg_hex, sizeof(fg_hex));
    theme_init(&st.theme, bg_hex, fg_hex, true);

    tmux_load_all(cfg, &st.sessions);
    rebuild_visible(&st, cfg->current);
    refresh_preview_cache(&st, true);

    StrBuf out;
    sb_init(&out, 16384);
    int64_t last_purg_sec = (int64_t)time(NULL);

    while (st.running) {
        int64_t now_ms = term_now_ms();

        /* Live 1s countdown & auto-expiry for Purgatory items (0 idle work when empty) */
        if (st.sessions.n_purgatory > 0) {
            int64_t now_s = (int64_t)time(NULL);
            if (now_s != last_purg_sec) {
                last_purg_sec = now_s;
                bool any_expired = false;
                for (int i = 0; i < st.sessions.count; i++) {
                    const TmuxSession *s = &st.sessions.items[i];
                    if (is_in_purgatory(s) && s->expires_at > 0 && now_s >= s->expires_at) {
                        any_expired = true;
                        break;
                    }
                }
                if (any_expired) reload_sessions(&st, NULL);
                else st.dirty = true;
            }
        }

        /* Clear expired toast cleanly (only marks dirty once on expiry) */
        if (st.toast[0] && now_ms >= st.toast_until_ms) {
            st.toast[0] = '\0';
            st.dirty = true;
        }

        /* Debounced hover preview */
        if (st.ctx_kind == CTX_NONE && !st.new_modal_open && st.hover_cand_idx >= 0) {
            if (now_ms - st.hover_since_ms >= HOVER_DEBOUNCE_MS) {
                st.preview_sess_idx = st.hover_cand_idx;
                st.hover_cand_idx = -1;
                const TmuxSession *ps = &st.sessions.items[st.preview_sess_idx];
                st.preview_win_pos = 0;
                for (int w = 0; w < ps->n_windows; w++) {
                    if (ps->windows[w].active) { st.preview_win_pos = w; break; }
                }
                refresh_preview_cache(&st, false);
                st.dirty = true;
            }
        }

        if (st.dirty) {
            render_picker(&st, &out);
        }

        int timeout = (st.hover_cand_idx >= 0 || st.toast[0]) ? 50 : 250;
        InputEvent ev;
        if (!term_poll_event(timeout, &ev)) continue;
        if (ev.type == EV_EOF) break;
        if (ev.type == EV_RESIZE) { st.dirty = true; continue; }

        if (st.new_modal_open) {
            handle_new_modal_event(&st, &ev);
        } else if (st.ctx_kind != CTX_NONE) {
            handle_ctx_event(&st, &ev);
        } else {
            handle_main_event(&st, &ev);
        }
    }

    sb_free(&out);
    screen_free(&st.screen);
    term_shutdown();
    preview_buf_free(&st.prev_buf);
    free(st.vis);
    session_list_free(&st.sessions);

    if (st.do_attach && st.attach_sess[0]) {
        tmux_switch_or_attach(cfg, st.attach_sess, st.attach_win);
    }
    return 0;
}
