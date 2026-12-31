#include "home.h"
#include "scene.h"

#include "../common/screen.h"
#include "../common/strbuf.h"
#include "../common/term.h"
#include "../common/theme.h"
#include "../common/ui.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

/*
 * Homescreen: a calm, animated Silverpoint Braille citadel with an interactive
 * session launchpad card. Opening anything switches the client away; tmux then
 * destroys this internal session (destroy-unattached), which ends the process.
 */

#define FRAME_MS  66
#define RELOAD_MS 1500
#define FADE_MS   900

enum { HIT_ROW = 1, HIT_ACTION, HIT_CLOSE };
enum { ACT_NONE = 0, ACT_OPEN, ACT_NEW, ACT_PICKER, ACT_RESURRECT_ALL, ACT_HOME, ACT_CLOSE };

typedef enum {
    ROW_HEADER = 0,
    ROW_GAP,
    ROW_HOME_VIRTUAL, /* shown whenever `home` does not exist yet on the tmux server */
    ROW_SESSION
} RowKind;

typedef struct {
    RowKind kind;
    int     sess_idx;     /* valid for ROW_SESSION */
    int     group;        /* 0=HOME, 1=PERSISTED, 2=RECENT, 3=PURGATORY */
    char    title[24];    /* section header text */
    char    subtitle[24]; /* right-aligned section metadata */
} ListRow;

typedef struct {
    const TmuxCfg *cfg;
    Theme          theme;
    Screen         screen;
    Scene          scene;
    HitList        hits;
    SessionList    sessions;

    ListRow *rows;
    int      n_rows;
    int      cap_rows;
    int      sel;         /* selected index into rows (always selectable when any exist) */
    int      scroll;
    bool     user_moved;  /* true once user navigates manually */

    int      hover_kind, hover_id;
    int      press_kind, press_id;

    char     host[64];
    int      time_override; /* 0 = local clock, 1 = day, -1 = night */
    double   t0;
    int64_t  start_ms;
    int64_t  last_reload_ms;
    char     note[96];
    int64_t  note_until_ms;
    bool     running;
} Home;

/* ---------------------------------------------------------------------------
 * Session Model & Row Builder (home always pinned at top, clear sections)
 * ------------------------------------------------------------------------- */

static bool in_purgatory(const TmuxSession *s) {
    if (!s || s->kind == SESS_PRIMARY) return false;
    return s->kind == SESS_PURGATORY_PANE || s->kind == SESS_PURGATORY_TAB ||
           (s->attached == 0 && s->expires_at > 0);
}

static int group_of(const TmuxSession *s) {
    if (s->kind == SESS_PRIMARY) return 0;
    if (in_purgatory(s)) return 3;
    if (s->kind == SESS_PERSISTED) return 1;
    return 2;
}

static const char *session_icon(const TmuxSession *s) {
    switch (s->kind) {
        case SESS_PRIMARY:        return "󰋜";
        case SESS_PERSISTED:      return "󰐃";
        case SESS_PURGATORY_PANE: return "󰯌";
        case SESS_PURGATORY_TAB:  return "󰓩";
        default:                  return "󰊠";
    }
}

static bool row_selectable(const Home *h, int idx) {
    if (idx < 0 || idx >= h->n_rows) return false;
    return h->rows[idx].kind == ROW_SESSION || h->rows[idx].kind == ROW_HOME_VIRTUAL;
}

static const TmuxSession *row_session(const Home *h, int idx) {
    if (idx < 0 || idx >= h->n_rows || h->rows[idx].kind != ROW_SESSION) return NULL;
    return &h->sessions.items[h->rows[idx].sess_idx];
}

static void push_row(Home *h, ListRow r) {
    if (h->n_rows == h->cap_rows) {
        int cap = h->cap_rows ? h->cap_rows * 2 : 32;
        ListRow *nr = realloc(h->rows, (size_t)cap * sizeof(ListRow));
        if (!nr) return;
        h->rows = nr;
        h->cap_rows = cap;
    }
    h->rows[h->n_rows++] = r;
}

static void push_header(Home *h, int group, const char *title, const char *sub) {
    ListRow r;
    memset(&r, 0, sizeof(r));
    r.kind = ROW_HEADER;
    r.sess_idx = -1;
    r.group = group;
    snprintf(r.title, sizeof(r.title), "%s", title ? title : "");
    snprintf(r.subtitle, sizeof(r.subtitle), "%s", sub ? sub : "");
    push_row(h, r);
}

static void push_gap(Home *h) {
    ListRow r;
    memset(&r, 0, sizeof(r));
    r.kind = ROW_GAP;
    r.sess_idx = -1;
    push_row(h, r);
}

static int find_default_selection(const Home *h) {
    /* Always prefer `home` whenever it is not already attached in another terminal window. */
    int home_row = -1;
    bool home_active = false;
    for (int i = 0; i < h->n_rows; i++) {
        if (h->rows[i].kind == ROW_HOME_VIRTUAL) {
            return i;
        }
        if (h->rows[i].kind == ROW_SESSION) {
            const TmuxSession *s = &h->sessions.items[h->rows[i].sess_idx];
            if (s->kind == SESS_PRIMARY) {
                home_row = i;
                home_active = (s->attached > 0);
                break;
            }
        }
    }
    if (home_row >= 0 && !home_active) return home_row;

    /* If `home` is already open elsewhere, pick the first unattached non-purgatory session. */
    for (int i = 0; i < h->n_rows; i++) {
        if (h->rows[i].kind != ROW_SESSION) continue;
        const TmuxSession *s = &h->sessions.items[h->rows[i].sess_idx];
        if (s->kind != SESS_PRIMARY && !in_purgatory(s) && s->attached == 0) return i;
    }
    if (home_row >= 0) return home_row;
    for (int i = 0; i < h->n_rows; i++) if (row_selectable(h, i)) return i;
    return -1;
}

static void reload(Home *h) {
    char keep[128] = "";
    if (h->user_moved && h->sel >= 0 && h->sel < h->n_rows) {
        if (h->rows[h->sel].kind == ROW_HOME_VIRTUAL) {
            snprintf(keep, sizeof(keep), "__virtual_home__");
        } else if (h->rows[h->sel].kind == ROW_SESSION) {
            const TmuxSession *cur = &h->sessions.items[h->rows[h->sel].sess_idx];
            snprintf(keep, sizeof(keep), "%s|%s", cur->name, cur->purg_wid);
        }
    }

    tmux_load_all(h->cfg, &h->sessions);
    h->n_rows = 0;

    /* 1. HOME — always first, always available (synthesized if not yet created). */
    int primary_idx = -1;
    for (int i = 0; i < h->sessions.count; i++) {
        if (h->sessions.items[i].kind == SESS_PRIMARY) { primary_idx = i; break; }
    }
    push_header(h, 0, "HOME", "");
    if (primary_idx >= 0) {
        push_row(h, (ListRow){ .kind = ROW_SESSION, .sess_idx = primary_idx, .group = 0 });
    } else {
        push_row(h, (ListRow){ .kind = ROW_HOME_VIRTUAL, .sess_idx = -1, .group = 0 });
    }

    /* 2. PERSISTED */
    int n_pers = 0;
    for (int i = 0; i < h->sessions.count; i++) {
        if (group_of(&h->sessions.items[i]) == 1) n_pers++;
    }
    if (n_pers > 0) {
        push_gap(h);
        push_header(h, 1, "PERSISTED", "");
        for (int i = 0; i < h->sessions.count; i++) {
            if (group_of(&h->sessions.items[i]) == 1) {
                push_row(h, (ListRow){ .kind = ROW_SESSION, .sess_idx = i, .group = 1 });
            }
        }
    }

    /* 3. RECENT (ephemerals in grace pool or active) */
    int n_rec = 0;
    for (int i = 0; i < h->sessions.count; i++) {
        if (group_of(&h->sessions.items[i]) == 2) n_rec++;
    }
    if (n_rec > 0) {
        push_gap(h);
        push_header(h, 2, "RECENT", "");
        for (int i = 0; i < h->sessions.count; i++) {
            if (group_of(&h->sessions.items[i]) == 2) {
                push_row(h, (ListRow){ .kind = ROW_SESSION, .sess_idx = i, .group = 2 });
            }
        }
    }

    /* 4. PURGATORY (closed panes, tabs, and expiring sessions awaiting resurrection) */
    int n_purg = 0;
    for (int i = 0; i < h->sessions.count; i++) {
        if (group_of(&h->sessions.items[i]) == 3) n_purg++;
    }
    if (n_purg > 0) {
        push_gap(h);
        char sub[24];
        snprintf(sub, sizeof(sub), "%d expiring", n_purg);
        push_header(h, 3, "PURGATORY", sub);
        for (int i = 0; i < h->sessions.count; i++) {
            if (group_of(&h->sessions.items[i]) == 3) {
                push_row(h, (ListRow){ .kind = ROW_SESSION, .sess_idx = i, .group = 3 });
            }
        }
    }

    h->sel = -1;
    if (keep[0]) {
        for (int r = 0; r < h->n_rows && h->sel < 0; r++) {
            if (h->rows[r].kind == ROW_HOME_VIRTUAL && strcmp(keep, "__virtual_home__") == 0) {
                h->sel = r;
            } else if (h->rows[r].kind == ROW_SESSION) {
                const TmuxSession *s = &h->sessions.items[h->rows[r].sess_idx];
                char key[128];
                snprintf(key, sizeof(key), "%s|%s", s->name, s->purg_wid);
                if (strcmp(key, keep) == 0) h->sel = r;
            }
        }
    }
    if (h->sel < 0) {
        h->user_moved = false;
        h->sel = find_default_selection(h);
    }
    h->last_reload_ms = term_now_ms();
}

static void move_selection(Home *h, int delta) {
    if (h->sel < 0) return;
    int step = delta > 0 ? 1 : -1;
    int moves = abs(delta);
    int r = h->sel;
    while (moves-- > 0) {
        int n = r + step;
        while (n >= 0 && n < h->n_rows && !row_selectable(h, n)) n += step;
        if (n < 0 || n >= h->n_rows) break;
        r = n;
    }
    if (r != h->sel) h->user_moved = true;
    h->sel = r;
}

static void select_edge(Home *h, bool last) {
    if (h->n_rows == 0) return;
    int r = last ? h->n_rows - 1 : 0;
    while (r >= 0 && r < h->n_rows && !row_selectable(h, r)) r += last ? -1 : 1;
    if (r >= 0 && r < h->n_rows) {
        h->sel = r;
        h->user_moved = true;
    }
}

/* ---------------------------------------------------------------------------
 * Actions
 * ------------------------------------------------------------------------- */

static void set_note(Home *h, const char *msg) {
    snprintf(h->note, sizeof(h->note), "%s", msg);
    h->note_until_ms = term_now_ms() + 2400;
}

static void open_home(Home *h) {
    if (tmux_ctl(h->cfg, "open-home", h->cfg->client_tty ? h->cfg->client_tty : "", NULL)) {
        h->running = false;
    } else {
        set_note(h, "Couldn't open home");
        reload(h);
    }
}

static void open_row(Home *h, int row) {
    if (row < 0 || row >= h->n_rows) return;
    if (h->rows[row].kind == ROW_HOME_VIRTUAL) {
        open_home(h);
        return;
    }
    const TmuxSession *s = row_session(h, row);
    if (!s) return;
    if (s->kind == SESS_PRIMARY) {
        open_home(h);
        return;
    }
    bool ok;
    if (s->kind == SESS_PURGATORY_PANE || s->kind == SESS_PURGATORY_TAB) {
        ok = tmux_resurrect_purgatory_item(h->cfg, s->purg_wid);
    } else {
        ok = tmux_switch_or_attach(h->cfg, s->name, -1);
    }
    if (ok) h->running = false;
    else {
        set_note(h, "Couldn't open that item");
        reload(h);
    }
}

static void new_session(Home *h) {
    if (tmux_ctl(h->cfg, "new-ephemeral", h->cfg->client_tty ? h->cfg->client_tty : "", NULL)) {
        h->running = false;
    } else {
        set_note(h, "Couldn't create a session");
    }
}

static void resurrect_all_purgatory(Home *h) {
    if (h->sessions.n_purgatory <= 0) {
        set_note(h, "Purgatory is empty");
        return;
    }
    if (tmux_ctl(h->cfg, "reopen-all", h->cfg->current ? h->cfg->current : "",
                 h->cfg->client_tty ? h->cfg->client_tty : "")) {
        h->running = false;
    } else {
        set_note(h, "Nothing left to resurrect");
        reload(h);
    }
}

static void open_picker_overlay(Home *h) {
    /* Spawns the floating Session Picker popup on top of this homescreen;
     * pressing Esc returns seamlessly here, picking a session destroys __home. */
    tmux_ctl(h->cfg, "pick-popup", h->cfg->current ? h->cfg->current : "",
             h->cfg->client_tty ? h->cfg->client_tty : "");
    reload(h);
    h->screen.force_full = true;
}

static void run_action(Home *h, int act) {
    switch (act) {
        case ACT_OPEN:          open_row(h, h->sel); break;
        case ACT_NEW:           new_session(h); break;
        case ACT_PICKER:        open_picker_overlay(h); break;
        case ACT_RESURRECT_ALL: resurrect_all_purgatory(h); break;
        case ACT_HOME:          open_home(h); break;
        case ACT_CLOSE:         h->running = false; break;
        default: break;
    }
}

/* ---------------------------------------------------------------------------
 * Layout
 * ------------------------------------------------------------------------- */

typedef struct {
    int  x, y, w, h;        /* session card */
    int  list_y, list_h;
    int  btn_rows;          /* 1 or 2 rows for the tactile pill button dock */
    bool scenery;
    SceneLayout scene;
} Layout;

static int clampi(int v, int lo, int hi) { return v < lo ? lo : (v > hi ? hi : v); }

static bool is_daytime(const Home *h) {
    if (h->time_override) return h->time_override > 0;
    time_t now = time(NULL);
    struct tm lt;
    localtime_r(&now, &lt);
    return lt.tm_hour >= 7 && lt.tm_hour < 19;
}

static void compute_layout(const Home *h, int cols, int rows, Layout *L) {
    memset(L, 0, sizeof(*L));
    int content = h->n_rows > 0 ? h->n_rows : 2;
    bool side = cols >= 112 && rows >= 20;
    bool has_purg = h->sessions.n_purgatory > 0;

    if (side) {
        L->w = clampi(cols * 27 / 100, 48, 56);
    } else {
        L->w = clampi(cols - 4, 32, 58);
    }
    int inner_w = L->w - 4;
    /* All 4 rounded pills fit on 1 row when inner_w >= 46; otherwise wrap cleanly onto 2 rows. */
    L->btn_rows = (has_purg && inner_w < 46) ? 2 : 1;
    /* Overhead: top border(1) + top pad(1) + gap(1) + divider(1) + btn_rows + bottom border(1) */
    int chrome = 5 + L->btn_rows;

    if (side) {
        int max_list = rows - chrome - 8;
        if (max_list < 4) max_list = 4;
        L->list_h = clampi(content, 2, max_list);
        L->h = L->list_h + chrome;
        L->x = cols - L->w - 3;
        L->y = clampi((rows - L->h) / 2 + rows / 16, 4, rows - L->h - 1);
    } else {
        int max_list = rows * 44 / 100 - chrome;
        if (max_list < 3) max_list = 3;
        L->list_h = clampi(content, 2, max_list);
        L->h = L->list_h + chrome;
        L->x = (cols - L->w) / 2 + 1;
        L->y = rows - L->h;
        if (L->y < 3) L->y = 3;
    }
    L->list_y = L->y + 2;

    L->scenery = cols >= 40 && rows >= 12;
    SceneLayout *s = &L->scene;
    s->cols = cols;
    s->rows = rows;
    s->area_cols = side ? L->x - 3 : cols;
    s->area_rows = side ? rows : L->y - 1;
    s->daytime = is_daytime(h);
    s->holes[s->n_holes++] = (SceneHole){ L->x - 2, L->y - 1, L->w + 4, L->h + 2 };
}

/* ---------------------------------------------------------------------------
 * Rendering
 * ------------------------------------------------------------------------- */

static CellStyle fg_style(const Theme *t, Rgb fg, int ansi, uint8_t attrs) {
    return style_make(t, fg, ansi, (Rgb){ 0 }, 49, attrs);
}

static void draw_header(Home *h, int cols, SceneLayout *lay) {
    const Theme *t = &h->theme;
    char clock[16];
    time_t now = time(NULL);
    struct tm lt;
    localtime_r(&now, &lt);
    strftime(clock, sizeof(clock), "%H:%M", &lt);

    int hw = utf8_str_width(h->host), cw = utf8_str_width(clock);
    int total = hw + 5 + cw;
    int x = (cols - total) / 2 + 1;
    int y = 2;
    if (lay->n_holes < SCENE_MAX_HOLES) {
        lay->holes[lay->n_holes++] = (SceneHole){ x - 3, y, total + 6, 1 };
    }

    x += screen_put_str(&h->screen, x, y, hw, h->host, fg_style(t, t->fg_sub, 37, ATTR_NONE));
    x += screen_put_str(&h->screen, x, y, 5, "  ·  ", fg_style(t, t->border_dim, 90, ATTR_NONE));
    screen_put_str(&h->screen, x, y, cw, clock, fg_style(t, t->fg_muted, 90, ATTR_NONE));
}

static void format_meta(const TmuxSession *s, int64_t now, char *out, size_t sz, bool *urgent) {
    char age[16];
    *urgent = false;
    if (in_purgatory(s)) {
        int64_t rem = s->expires_at > 0 ? s->expires_at - now : 0;
        if (rem < 0) rem = 0;
        *urgent = rem <= 15;
        if (rem >= 100) snprintf(out, sz, "\xf3\xb0\x94\x9b %lldm", (long long)((rem + 59) / 60));
        else snprintf(out, sz, "\xf3\xb0\x94\x9b %llds", (long long)rem);
        return;
    }
    if (s->attached > 0) {
        snprintf(out, sz, "● open");
        return;
    }
    if (s->kind == SESS_PRIMARY) {
        if (s->window_count > 1) {
            ui_format_age(now - s->activity, age, sizeof(age));
            snprintf(out, sz, "%dt · %s", s->window_count, age);
        } else {
            snprintf(out, sz, "ready");
        }
        return;
    }
    int64_t ts = (s->kind == SESS_EPHEMERAL && s->detached_at > 0) ? s->detached_at : s->activity;
    ui_format_age(now - ts, age, sizeof(age));
    if (s->window_count > 1) snprintf(out, sz, "%dt · %s", s->window_count, age);
    else snprintf(out, sz, "%s", age);
}

static void draw_row(Home *h, const Layout *L, int idx, int y, int64_t now) {
    if (idx < 0 || idx >= h->n_rows) return;
    const Theme *t = &h->theme;
    const ListRow *lr = &h->rows[idx];
    int x0 = L->x + 2, w = L->w - 4;

    if (lr->kind == ROW_GAP) return;

    if (lr->kind == ROW_HEADER) {
        bool is_purg = (lr->group == 3);
        Rgb lbl_fg = is_purg ? t->ansi[3] : t->fg_muted;
        int lbl_ansi = is_purg ? 33 : 90;
        screen_put_str(&h->screen, x0 + 1, y, w - 2, lr->title,
                       fg_style(t, lbl_fg, lbl_ansi, is_purg ? ATTR_BOLD : ATTR_NONE));
        if (lr->subtitle[0]) {
            int sw = utf8_str_width(lr->subtitle);
            Rgb sub_fg = is_purg ? theme_mix(t->bg, t->ansi[3], 0.68) : t->fg_muted;
            screen_put_str(&h->screen, x0 + w - 1 - sw, y, sw, lr->subtitle,
                           fg_style(t, sub_fg, is_purg ? 33 : 90, ATTR_NONE));
        }
        return;
    }

    bool selected = (idx == h->sel);
    bool pressed  = (h->press_kind == HIT_ROW && h->press_id == idx);
    bool hovered  = (h->hover_kind == HIT_ROW && h->hover_id == idx);
    Rgb bg = { 0 };
    if (pressed)       bg = t->surface_pressed;
    else if (selected) bg = t->surface_sel;
    else if (hovered)  bg = t->surface_hover;
    int bg_ansi = bg.valid ? 100 : 49;

    if (bg.valid) {
        screen_fill_rect(&h->screen, x0, y, w, 1, style_make(t, (Rgb){ 0 }, 39, bg, bg_ansi, ATTR_NONE));
    }

    if (lr->kind == ROW_HOME_VIRTUAL) {
        const char *primary = (h->cfg->primary && h->cfg->primary[0]) ? h->cfg->primary : "home";
        if (selected) {
            screen_put_str(&h->screen, x0, y, 1, "▎", style_make(t, t->ansi[4], 34, bg, bg_ansi, ATTR_NONE));
        }
        screen_put_str(&h->screen, x0 + 2, y, 2, "󰋜", style_make(t, t->ansi[4], 34, bg, bg_ansi, ATTR_NONE));
        screen_put_str(&h->screen, x0 + 5, y, w - 14, primary,
                       style_make(t, t->fg, 97, bg, bg_ansi, selected ? ATTR_BOLD : ATTR_NONE));
        const char *meta = "start";
        int mw = utf8_str_width(meta);
        screen_put_str(&h->screen, x0 + w - 1 - mw, y, mw, meta,
                       style_make(t, t->ansi[4], 34, bg, bg_ansi, ATTR_NONE));
        ui_hits_add(&h->hits, x0, y, w, 1, HIT_ROW, idx, 0);
        return;
    }

    const TmuxSession *s = &h->sessions.items[lr->sess_idx];
    bool purg = in_purgatory(s);
    if (selected) {
        Rgb bar_col = purg ? t->ansi[3] : t->ansi[4];
        screen_put_str(&h->screen, x0, y, 1, "▎",
                       style_make(t, bar_col, purg ? 33 : 34, bg, bg_ansi, ATTR_NONE));
    }

    bool faded = purg || (s->kind == SESS_EPHEMERAL && s->attached == 0);
    Rgb icon_fg = purg ? t->ansi[3] : (s->kind == SESS_EPHEMERAL ? t->fg_muted : t->ansi[4]);
    int icon_ansi = purg ? 33 : (s->kind == SESS_EPHEMERAL ? 90 : 34);
    screen_put_str(&h->screen, x0 + 2, y, 2, session_icon(s),
                   style_make(t, icon_fg, icon_ansi, bg, bg_ansi, ATTR_NONE));

    char meta[32];
    bool urgent = false;
    format_meta(s, now, meta, sizeof(meta), &urgent);
    int mw = utf8_str_width(meta);

    char primary_lbl[72];
    char origin_lbl[48] = "";
    if (s->kind == SESS_PURGATORY_TAB && s->window_count > 1) {
        snprintf(primary_lbl, sizeof(primary_lbl), "%s (%dp)", s->name, s->window_count);
    } else {
        snprintf(primary_lbl, sizeof(primary_lbl), "%s", s->name);
    }
    if (purg && s->purg_origin[0]) {
        snprintf(origin_lbl, sizeof(origin_lbl), " · %s", s->purg_origin);
    }

    int avail = w - 8 - mw;
    if (avail < 4) avail = 4;
    char clipped[72];
    utf8_truncate(primary_lbl, avail, clipped, sizeof(clipped));
    Rgb name_fg = selected ? t->fg : (faded ? t->fg_sub : t->fg);
    int used = screen_put_str(&h->screen, x0 + 5, y, avail, clipped,
                              style_make(t, name_fg, selected ? 97 : 37, bg, bg_ansi,
                                         selected ? ATTR_BOLD : ATTR_NONE));
    if (origin_lbl[0] && used + 3 < avail) {
        char oclip[48];
        utf8_truncate(origin_lbl, avail - used, oclip, sizeof(oclip));
        screen_put_str(&h->screen, x0 + 5 + used, y, avail - used, oclip,
                       style_make(t, t->fg_muted, 90, bg, bg_ansi, ATTR_NONE));
    }

    Rgb meta_fg = purg ? (urgent ? t->ansi[1] : t->ansi[3])
                       : (s->attached > 0 ? t->ansi[2]
                       : (s->kind == SESS_PRIMARY ? t->ansi[4] : t->fg_muted));
    int meta_ansi = purg ? (urgent ? 31 : 33)
                         : (s->attached > 0 ? 32 : (s->kind == SESS_PRIMARY ? 34 : 90));
    screen_put_str(&h->screen, x0 + w - 1 - mw, y, mw, meta,
                   style_make(t, meta_fg, meta_ansi, bg, bg_ansi, ATTR_NONE));

    ui_hits_add(&h->hits, x0, y, w, 1, HIT_ROW, idx, 0);
}

/* Specular rounded card border: softly tinted top-left accent fading cleanly into quiet border_dim. */
static void draw_card_border(Home *h, const Layout *L) {
    const Theme *t = &h->theme;
    Screen *sc = &h->screen;
    Rgb dim_edge = theme_mix(t->bg, t->fg, 0.22);
    Rgb lit_edge = theme_mix(dim_edge, t->ansi[4], 0.45);
    CellStyle dim_st = fg_style(t, dim_edge, 90, ATTR_NONE);

    /* Top & bottom edges with subtle horizontal specular gradient on top */
    for (int col = 1; col < L->w - 1; col++) {
        double u = (double)col / (L->w - 1);
        double glow = u < 0.45 ? (1.0 - u / 0.45) : 0.0;
        CellStyle top_st = fg_style(t, theme_mix(dim_edge, lit_edge, glow), glow > 0.35 ? 34 : 90, ATTR_NONE);
        screen_set_cell(sc, L->x + col, L->y, "─", 3, 1, top_st);
        screen_set_cell(sc, L->x + col, L->y + L->h - 1, "─", 3, 1, dim_st);
    }
    /* Left & right edges with subtle vertical specular fade on top-left */
    for (int row = 1; row < L->h - 1; row++) {
        double v = (double)row / (L->h - 1);
        double glow = v < 0.40 ? (1.0 - v / 0.40) : 0.0;
        CellStyle left_st = fg_style(t, theme_mix(dim_edge, lit_edge, glow), glow > 0.35 ? 34 : 90, ATTR_NONE);
        screen_set_cell(sc, L->x, L->y + row, "│", 3, 1, left_st);
        screen_set_cell(sc, L->x + L->w - 1, L->y + row, "│", 3, 1, dim_st);
    }
    screen_set_cell(sc, L->x, L->y, "╭", 3, 1, fg_style(t, lit_edge, 34, ATTR_NONE));
    screen_set_cell(sc, L->x + L->w - 1, L->y, "╮", 3, 1, dim_st);
    screen_set_cell(sc, L->x, L->y + L->h - 1, "╰", 3, 1, dim_st);
    screen_set_cell(sc, L->x + L->w - 1, L->y + L->h - 1, "╯", 3, 1, dim_st);

    /* Centered uppercase title in the top border (` SESSIONS `) */
    const char *title = " SESSIONS ";
    int tw = utf8_str_width(title);
    int tx = L->x + (L->w - tw) / 2;
    if (tx < L->x + 2) tx = L->x + 2;
    screen_put_str(sc, tx, L->y, tw, title, fg_style(t, t->fg, 97, ATTR_BOLD));

    /* Border-mounted top-right close circle (`󰅙`) matching notification cards */
    int cx = L->x + L->w - 4;
    bool chov = (h->hover_kind == HIT_CLOSE);
    bool cprs = (h->press_kind == HIT_CLOSE);
    Rgb c_fg = (chov || cprs) ? t->ansi[1] : t->fg_muted;
    int c_ansi = (chov || cprs) ? 31 : 90;
    screen_put_str(sc, cx - 1, L->y, 3, " 󰅙 ", fg_style(t, c_fg, c_ansi, ATTR_NONE));
    ui_hits_add(&h->hits, cx - 1, L->y, 3, 1, HIT_CLOSE, ACT_CLOSE, 0);
}

static void draw_card(Home *h, const Layout *L, int64_t now_ms) {
    const Theme *t = &h->theme;
    Screen *sc = &h->screen;

    draw_card_border(h, L);

    int64_t now = (int64_t)time(NULL);
    if (h->sel >= 0) {
        /* Keep section header directly above the selected row visible when scrolling up */
        int top_want = (h->sel > 0 && h->rows[h->sel - 1].kind == ROW_HEADER) ? h->sel - 1 : h->sel;
        if (top_want < h->scroll) h->scroll = top_want;
        if (h->sel >= h->scroll + L->list_h) h->scroll = h->sel - L->list_h + 1;
    }
    int max_scroll = h->n_rows - L->list_h;
    if (max_scroll < 0) max_scroll = 0;
    h->scroll = clampi(h->scroll, 0, max_scroll);

    for (int i = 0; i < L->list_h; i++) {
        draw_row(h, L, h->scroll + i, L->list_y + i, now);
    }

    if (h->n_rows > L->list_h) {
        int track = L->list_h;
        int thumb = clampi(track * L->list_h / h->n_rows, 1, track);
        int pos = max_scroll > 0 ? (track - thumb) * h->scroll / max_scroll : 0;
        CellStyle ts = fg_style(t, t->fg_muted, 90, ATTR_NONE);
        for (int i = 0; i < thumb; i++) {
            screen_put_str(sc, L->x + L->w - 1, L->list_y + pos + i, 1, "┃", ts);
        }
    }

    /* Hairline divider cleanly separating session list from the tactile button dock */
    int div_y = L->y + L->h - 2 - L->btn_rows;
    Rgb hair_col = theme_mix(t->bg, t->fg, 0.14);
    Rgb edge_col = theme_mix(t->bg, t->fg, 0.22);
    screen_set_cell(sc, L->x, div_y, "├", 3, 1, fg_style(t, edge_col, 90, ATTR_NONE));
    screen_hline(sc, L->x + 1, div_y, L->w - 2, "─", fg_style(t, hair_col, 90, ATTR_NONE));
    screen_set_cell(sc, L->x + L->w - 1, div_y, "┤", 3, 1, fg_style(t, edge_col, 90, ATTR_NONE));

    int btn_y = div_y + 1;
    int bx = L->x + 2;
    int room = L->w - 4;

    if (h->note[0] && now_ms < h->note_until_ms) {
        screen_put_str(sc, bx + 1, btn_y, room - 2, h->note, fg_style(t, t->ansi[3], 33, ATTR_NONE));
        return;
    }
    h->note[0] = '\0';

    /* Tactile rounded pill buttons (` key label `) with single-key screensaver hotkeys */
    int x = bx;
    x += ui_draw_action(sc, t, &h->hits, x, btn_y, UI_ENTER_GLYPH, NULL, "open",
                        BTN_ACCENT,
                        h->hover_kind == HIT_ACTION && h->hover_id == ACT_OPEN,
                        h->press_kind == HIT_ACTION && h->press_id == ACT_OPEN,
                        (Rgb){ 0 }, HIT_ACTION, ACT_OPEN) + 1;

    x += ui_draw_action(sc, t, &h->hits, x, btn_y, "n", NULL, "new",
                        BTN_DEFAULT,
                        h->hover_kind == HIT_ACTION && h->hover_id == ACT_NEW,
                        h->press_kind == HIT_ACTION && h->press_id == ACT_NEW,
                        (Rgb){ 0 }, HIT_ACTION, ACT_NEW) + 1;

    x += ui_draw_action(sc, t, &h->hits, x, btn_y, "s", NULL, "picker",
                        BTN_DEFAULT,
                        h->hover_kind == HIT_ACTION && h->hover_id == ACT_PICKER,
                        h->press_kind == HIT_ACTION && h->press_id == ACT_PICKER,
                        (Rgb){ 0 }, HIT_ACTION, ACT_PICKER) + 1;

    if (h->sessions.n_purgatory > 0) {
        char rlbl[28];
        if (h->sessions.n_purgatory > 1) {
            snprintf(rlbl, sizeof(rlbl), "resurrect all");
        } else {
            snprintf(rlbl, sizeof(rlbl), "resurrect");
        }
        int rx = x;
        int ry = btn_y;
        int need = utf8_str_width(rlbl) + 4; /* caps + "r " */
        if (rx + need > L->x + L->w - 2 && L->btn_rows >= 2) {
            rx = bx;
            ry = btn_y + 1;
        } else if (rx + need > L->x + L->w - 2) {
            snprintf(rlbl, sizeof(rlbl), "resurrect");
        }
        ui_draw_action(sc, t, &h->hits, rx, ry, "r", NULL, rlbl,
                       BTN_WARN,
                       h->hover_kind == HIT_ACTION && h->hover_id == ACT_RESURRECT_ALL,
                       h->press_kind == HIT_ACTION && h->press_id == ACT_RESURRECT_ALL,
                       (Rgb){ 0 }, HIT_ACTION, ACT_RESURRECT_ALL);
    }
}

static void render(Home *h, StrBuf *out) {
    int cols = 100, rows = 30;
    term_get_size(&cols, &rows);
    screen_resize(&h->screen, cols, rows);
    screen_clear(&h->screen, style_default());
    ui_hits_clear(&h->hits);

    int64_t now_ms = term_now_ms();
    Layout L;
    compute_layout(h, cols, rows, &L);
    draw_header(h, cols, &L.scene);

    if (L.scenery) {
        double secs = (now_ms - h->start_ms) / 1000.0;
        double fade = (double)(now_ms - h->start_ms) / FADE_MS;
        scene_build_palette(&h->scene, &h->theme, L.scene.daytime,
                            fade > 1.0 ? 1.0 : fade * fade * (3.0 - 2.0 * fade));
        scene_render(&h->scene, &L.scene, secs + h->t0);
        scene_blit(&h->scene, &h->screen, &h->theme);
    }
    draw_card(h, &L, now_ms);

    if (screen_present(&h->screen, &h->theme, out) > 0) term_flush_frame(out);
}

/* ---------------------------------------------------------------------------
 * Input (effortless single-key screensaver shortcuts + full mouse & Ctrl chords)
 * ------------------------------------------------------------------------- */

static void handle_key(Home *h, const InputEvent *ev) {
    switch (ev->key) {
        case KEY_UP:    move_selection(h, -1); return;
        case KEY_DOWN:  move_selection(h, 1); return;
        case KEY_PGUP:  move_selection(h, -8); return;
        case KEY_PGDN:  move_selection(h, 8); return;
        case KEY_HOME:  select_edge(h, false); return;
        case KEY_END:   select_edge(h, true); return;
        case KEY_ENTER:
        case KEY_RIGHT: run_action(h, ACT_OPEN); return;
        case KEY_ESC:   run_action(h, ACT_CLOSE); return;
        case KEY_CTRL:
            switch (ev->ch) {
                case 't': case 'n': run_action(h, ACT_NEW); return;
                case 's':           run_action(h, ACT_PICKER); return;
                case 'r':           reload(h); return;
                case 'd': case 'w': case 'q': run_action(h, ACT_CLOSE); return;
                default: return;
            }
        case KEY_CHAR:
            switch (ev->ch) {
                case 'k':           move_selection(h, -1); return;
                case 'j':           move_selection(h, 1); return;
                case 'g':           select_edge(h, false); return;
                case 'G':           select_edge(h, true); return;
                case 'l': case ' ': run_action(h, ACT_OPEN); return;
                case 'h': case 'H': run_action(h, ACT_HOME); return;
                case 'n': case 'N': run_action(h, ACT_NEW); return;
                case 's': case 'S': run_action(h, ACT_PICKER); return;
                case 'r': case 'R': run_action(h, ACT_RESURRECT_ALL); return;
                case 'q': case 'Q': run_action(h, ACT_CLOSE); return;
                default: return;
            }
        default:
            return;
    }
}

static void handle_mouse(Home *h, const InputEvent *ev) {
    const HitRegion *hit = ui_hits_find(&h->hits, ev->mx, ev->my);
    int kind = hit ? hit->kind : 0;
    int id   = hit ? hit->id : -1;

    if (ev->button == MOUSE_WHEEL_UP)   { move_selection(h, -1); return; }
    if (ev->button == MOUSE_WHEEL_DOWN) { move_selection(h, 1); return; }

    switch (ev->mouse_act) {
        case MOUSE_ACT_MOVE:
            h->hover_kind = kind;
            h->hover_id   = id;
            break;
        case MOUSE_ACT_DOWN:
            if (ev->button != MOUSE_LEFT) break;
            h->press_kind = kind;
            h->press_id   = id;
            if (kind == HIT_ROW && id >= 0) {
                h->sel = id;
                h->user_moved = true;
            }
            break;
        case MOUSE_ACT_UP: {
            int pk = h->press_kind, pid = h->press_id;
            h->press_kind = 0;
            h->press_id   = -1;
            if (kind && kind == pk && id == pid) {
                if (kind == HIT_ROW) {
                    h->sel = id;
                    run_action(h, ACT_OPEN);
                } else if (kind == HIT_ACTION || kind == HIT_CLOSE) {
                    run_action(h, id);
                }
            }
            break;
        }
        default:
            break;
    }
}

/* ---------------------------------------------------------------------------
 * Entry Point
 * ------------------------------------------------------------------------- */

static void resolve_host(char *out, size_t sz) {
    const char *env = getenv("TMUX_HOMESCREEN_HOST");
    if (env && env[0]) {
        snprintf(out, sz, "%s", env);
        return;
    }
    if (gethostname(out, sz) != 0 || !out[0]) snprintf(out, sz, "home");
    out[sz - 1] = '\0';
    char *dot = strchr(out, '.');
    if (dot) *dot = '\0';
}

int home_run(const TmuxCfg *cfg) {
    Home h;
    memset(&h, 0, sizeof(h));
    h.cfg = cfg;
    h.running = true;
    h.sel = -1;
    h.hover_id = h.press_id = -1;
    session_list_init(&h.sessions);
    screen_init(&h.screen);
    scene_init(&h.scene);
    resolve_host(h.host, sizeof(h.host));

    const char *tod = getenv("TMUX_HOMESCREEN_TIME");
    if (tod && strcmp(tod, "day") == 0) h.time_override = 1;
    else if (tod && strcmp(tod, "night") == 0) h.time_override = -1;
    const char *t0 = getenv("TMUX_HOMESCREEN_T0");
    h.t0 = (t0 && t0[0]) ? strtod(t0, NULL) : 34.0;

    if (!term_init(true, true)) {
        fprintf(stderr, "[tmux-tui] failed to initialize terminal.\n");
        return 1;
    }

    char bg_hex[16] = { 0 }, fg_hex[16] = { 0 };
    tmux_query_theme_vars(cfg, bg_hex, sizeof(bg_hex), fg_hex, sizeof(fg_hex));
    theme_init(&h.theme, bg_hex, fg_hex, true);

    reload(&h);
    h.start_ms = term_now_ms();

    StrBuf out;
    sb_init(&out, 65536);
    int64_t next_frame = 0;

    while (h.running) {
        int64_t now = term_now_ms();
        if (now >= next_frame) {
            if (now - h.last_reload_ms >= RELOAD_MS) reload(&h);
            render(&h, &out);
            next_frame = now + FRAME_MS;
        }

        int timeout = (int)(next_frame - term_now_ms());
        InputEvent ev;
        if (!term_poll_event(timeout > 0 ? timeout : 0, &ev)) continue;
        if (ev.type == EV_EOF) break;
        if (ev.type == EV_RESIZE) h.screen.force_full = true;
        else if (ev.type == EV_KEY) handle_key(&h, &ev);
        else if (ev.type == EV_MOUSE) handle_mouse(&h, &ev);
        next_frame = 0;
    }

    sb_free(&out);
    scene_free(&h.scene);
    screen_free(&h.screen);
    term_shutdown();
    free(h.rows);
    session_list_free(&h.sessions);
    return 0;
}
