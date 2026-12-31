#include "../common/screen.h"
#include "../common/strbuf.h"
#include "../common/term.h"
#include "../common/theme.h"
#include "../common/tmux_api.h"
#include "../common/ui.h"
#include "../notify/notify.h"
#include "../persist/persist.h"
#include "../picker/picker.h"

#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int g_passed = 0;

#define RUN_TEST(fn) do { fn(); g_passed++; printf("  PASS %s\n", #fn); } while (0)

static void test_theme_contrast_dark_light_black(void) {
    struct { const char *name; const char *bg; const char *fg; bool expect_dark; } cases[] = {
        { "dark_master", "#1c2433", "#eaeaea", true  },
        { "pure_black",  "#000000", "#ffffff", true  },
        { "solar_light", "#fdf6e3", "#1e1e1e", false },
    };
    for (int i = 0; i < 3; i++) {
        Theme t;
        theme_init(&t, cases[i].bg, cases[i].fg, false);
        assert(t.truecolor);
        assert(t.is_dark == cases[i].expect_dark);

        /* Muted and secondary text must pass WCAG AA / AAA */
        double c_sub = theme_contrast_ratio(t.fg_sub, t.bg);
        double c_mut = theme_contrast_ratio(t.fg_muted, t.bg);
        assert(c_sub >= 7.0);
        assert(c_mut >= 4.5);

        /* Accent, success, warn, danger chips must all have high-contrast text */
        for (int s = 1; s <= 4; s++) {
            Rgb cfg = theme_contrast_fg(&t, t.ansi[s]);
            double cr = theme_contrast_ratio(cfg, t.ansi[s]);
            assert(cr >= 5.0);
        }

        /* Muted ephemeral chip (surface_chip) and subtle chip (surface_chip_dim) must be readable */
        double c_eph_act = theme_contrast_ratio(t.fg, t.surface_chip);
        double c_eph_dim = theme_contrast_ratio(t.fg_sub, t.surface_chip_dim);
        assert(c_eph_act >= 6.5);
        assert(c_eph_dim >= 5.5);
    }
}

static void test_session_sorting_and_grace_rank(void) {
    SessionList sl;
    session_list_init(&sl);
    sl.cap = 8;
    sl.items = calloc(8, sizeof(TmuxSession));
    sl.count = 6;

    /* Deliberately scrambled insertion order */
    snprintf(sl.items[0].name, 65, "old_eph");
    sl.items[0].kind = SESS_EPHEMERAL; sl.items[0].attached = 0; sl.items[0].detached_at = 100;

    snprintf(sl.items[1].name, 65, "work");
    sl.items[1].kind = SESS_PERSISTED; sl.items[1].attached = 0; sl.items[1].activity = 500;

    snprintf(sl.items[2].name, 65, "active_eph");
    sl.items[2].kind = SESS_EPHEMERAL; sl.items[2].attached = 1; sl.items[2].activity = 400;

    snprintf(sl.items[3].name, 65, "home");
    sl.items[3].kind = SESS_PRIMARY; sl.items[3].attached = 1; sl.items[3].activity = 10;

    snprintf(sl.items[4].name, 65, "new_eph");
    sl.items[4].kind = SESS_EPHEMERAL; sl.items[4].attached = 0; sl.items[4].detached_at = 900;

    snprintf(sl.items[5].name, 65, "api");
    sl.items[5].kind = SESS_PERSISTED; sl.items[5].attached = 1; sl.items[5].activity = 800;

    session_list_sort_and_rank(&sl);

    /* Expected: home -> api (800) -> work (500) -> active_eph -> new_eph (grace 1) -> old_eph (grace 2) */
    assert(strcmp(sl.items[0].name, "home") == 0);
    assert(strcmp(sl.items[1].name, "api") == 0);
    assert(strcmp(sl.items[2].name, "work") == 0);
    assert(strcmp(sl.items[3].name, "active_eph") == 0);
    assert(strcmp(sl.items[4].name, "new_eph") == 0);
    assert(strcmp(sl.items[5].name, "old_eph") == 0);

    assert(sl.items[4].grace_rank == 1);
    assert(sl.items[5].grace_rank == 2);
    assert(sl.items[3].grace_rank == 0);
    assert(sl.n_persisted == 3);
    assert(sl.n_ephemeral == 3);
    assert(sl.n_grace == 2);
    assert(sl.n_active == 3);

    session_list_free(&sl);
}

static void test_fuzzy_scoring(void) {
    assert(picker_fuzzy_score("", "anything") == 0);
    assert(picker_fuzzy_score("xyz", "home") == -1);
    int s_prefix = picker_fuzzy_score("dot", "dotfiles");
    int s_subseq = picker_fuzzy_score("dot", "d-o-t");
    assert(s_prefix > 0);
    assert(s_subseq > 0);
    assert(s_prefix > s_subseq);
    assert(picker_fuzzy_score("ad", "api-dev") > picker_fuzzy_score("ad", "badger"));
}

static void test_sgr_mouse_and_hits(void) {
    int btn = 0, mx = 0, my = 0;
    char fin = 0;
    assert(term_parse_sgr_mouse("<0;15;8M", &btn, &mx, &my, &fin));
    assert(btn == 0 && mx == 15 && my == 8 && fin == 'M');

    assert(term_parse_sgr_mouse("<2;42;19M", &btn, &mx, &my, &fin));
    assert(btn == 2 && mx == 42 && my == 19 && fin == 'M'); /* right-click */

    assert(term_parse_sgr_mouse("<35;10;20m", &btn, &mx, &my, &fin));
    assert(btn == 35 && mx == 10 && my == 20 && fin == 'm'); /* hover motion */

    assert(!term_parse_sgr_mouse("bad", &btn, &mx, &my, &fin));

    /* Overlay precedence in hit testing */
    HitList hl;
    ui_hits_clear(&hl);
    ui_hits_add(&hl, 1, 1, 50, 20, 1, 10, 0);
    ui_hits_add(&hl, 10, 5, 20, 8, 99, 42, 7); /* context menu on top */
    const HitRegion *h = ui_hits_find(&hl, 15, 7);
    assert(h && h->kind == 99 && h->id == 42 && h->aux == 7);
    h = ui_hits_find(&hl, 2, 2);
    assert(h && h->kind == 1 && h->id == 10);
}

static void test_persist_validation(void) {
    SessionList sl;
    session_list_init(&sl);
    sl.cap = 4;
    sl.items = calloc(4, sizeof(TmuxSession));
    sl.count = 2;
    snprintf(sl.items[0].name, 65, "home");
    sl.items[0].kind = SESS_PRIMARY;
    snprintf(sl.items[1].name, 65, "work");
    sl.items[1].kind = SESS_PERSISTED;

    char msg[128];
    assert(persist_validate_name("", "veca", SESS_EPHEMERAL, "home", &sl, msg, sizeof(msg)) == PVAL_EMPTY);
    assert(persist_validate_name("home", "veca", SESS_EPHEMERAL, "home", &sl, msg, sizeof(msg)) == PVAL_RESERVED_PRIMARY);
    assert(persist_validate_name("work", "veca", SESS_EPHEMERAL, "home", &sl, msg, sizeof(msg)) == PVAL_EXISTS);
    assert(persist_validate_name("-bad", "veca", SESS_EPHEMERAL, "home", &sl, msg, sizeof(msg)) == PVAL_INVALID_CHARS);
    assert(persist_validate_name("work", "work", SESS_PERSISTED, "home", &sl, msg, sizeof(msg)) == PVAL_UNCHANGED);
    assert(persist_validate_name("api-dev", "veca", SESS_EPHEMERAL, "home", &sl, msg, sizeof(msg)) == PVAL_OK);
    assert(persist_validate_name("veca", "veca", SESS_EPHEMERAL, "home", &sl, msg, sizeof(msg)) == PVAL_OK);

    session_list_free(&sl);
}

static void test_age_and_ansi_clip(void) {
    char buf[32];
    ui_format_age(10, buf, sizeof(buf));   assert(strcmp(buf, "now") == 0);
    ui_format_age(300, buf, sizeof(buf));  assert(strcmp(buf, "5m") == 0);
    ui_format_age(7200, buf, sizeof(buf)); assert(strcmp(buf, "2h") == 0);
    ui_format_age(259200, buf, sizeof(buf)); assert(strcmp(buf, "3d") == 0);

    StrBuf sb;
    sb_init(&sb, 128);
    ansi_clip_line("\x1b[32mhello\x1b[0m world\x1b[2Jextra", 8, "\x1b[48;2;20;24;32m", &sb);
    assert(strstr(sb.data, "\x1b[32mhello") != NULL);
    assert(strstr(sb.data, "\x1b[0m\x1b[48;2;20;24;32m wo") != NULL);
    assert(strstr(sb.data, "\x1b[2J") == NULL); /* dangerous erase stripped */
    assert(utf8_str_width(sb.data) == 8);
    sb_free(&sb);
}

static void test_screen_diff_zero_flicker(void) {
    Theme t;
    theme_init(&t, "#1c2433", "#eaeaea", false);
    Screen sc;
    screen_init(&sc);
    screen_resize(&sc, 40, 10);

    StrBuf out;
    sb_init(&out, 1024);

    screen_clear(&sc, style_default());
    screen_put_str(&sc, 2, 2, 20, "Hello World", style_default());
    int n1 = screen_present(&sc, &t, &out);
    assert(n1 > 0 && out.len > 0);

    /* Identical second frame must emit ZERO bytes (zero flicker at idle) */
    screen_clear(&sc, style_default());
    screen_put_str(&sc, 2, 2, 20, "Hello World", style_default());
    int n2 = screen_present(&sc, &t, &out);
    assert(n2 == 0 && out.len == 0);

    /* Changing 1 character must update ONLY that 1 cell */
    screen_clear(&sc, style_default());
    screen_put_str(&sc, 2, 2, 20, "Hello WorlX", style_default());
    int n3 = screen_present(&sc, &t, &out);
    assert(n3 == 1);

    sb_free(&out);
    screen_free(&sc);
}

static void test_kitty_unicode_placeholder_preservation(void) {
    Theme t;
    theme_init(&t, "#1c2433", "#eaeaea", false);
    Screen sc;
    screen_init(&sc);
    screen_resize(&sc, 40, 5);
    screen_clear(&sc, style_default());

    /* Kitty Unicode Placeholder: image id 182 (38;5;182), U+10EEEE + row diacritic U+05AF + col diacritic U+0305 */
    const char *kitty_line = "\x1b[38;5;182m\xf4\x8e\xbb\xae\xd6\xaf\xcc\x85\xf4\x8e\xbb\xae\x1b[39m";
    screen_put_ansi(&sc, 2, 2, 30, kitty_line, style_default());

    StrBuf out;
    sb_init(&out, 512);
    int n = screen_present(&sc, &t, &out);
    assert(n > 0);
    /* Must preserve exact 256-color index 182 (image ID) and exact combining bytes on U+10EEEE */
    assert(strstr(out.data, ";38;5;182m") != NULL);
    assert(strstr(out.data, "\xf4\x8e\xbb\xae\xd6\xaf\xcc\x85\xf4\x8e\xbb\xae") != NULL);

    sb_free(&out);
    screen_free(&sc);
}

static void test_notify_card_layout_and_hits(void) {
    Theme t;
    theme_init(&t, "#1c2433", "#c6d0f5", false);

    NotifyOpts opts;
    memset(&opts, 0, sizeof(opts));
    opts.level = NOTIFY_INFO;
    opts.icon = "󰊠";
    opts.title = "No recently closed sessions";
    opts.body = "Your grace pool is currently empty";
    opts.action_key = "^s";
    opts.action_label = "Sessions";
    opts.action_cmd = "true";

    int w = 0, h = 0;
    notify_card_size(&opts, &w, &h);
    assert(w >= 44 && w <= 56 && h == 8);

    Screen sc;
    screen_init(&sc);
    screen_resize(&sc, w, h);
    HitList hits;
    ui_hits_clear(&hits);

    notify_draw_card(&sc, &t, &hits, &opts, w, h, false, 0, 0, 3);

    /* Close button and action pill hit regions must both be registered */
    bool found_close = false, found_action = false;
    for (int i = 0; i < hits.count; i++) {
        if (hits.items[i].kind == NHIT_CLOSE)  found_close = true;
        if (hits.items[i].kind == NHIT_ACTION) found_action = true;
    }
    assert(found_close && found_action);

    StrBuf out;
    sb_init(&out, 4096);
    int n = screen_present(&sc, &t, &out);
    assert(n > 0);
    assert(strstr(out.data, "No recently closed sessions") != NULL);
    assert(strstr(out.data, "Sessions") != NULL);
    assert(strstr(out.data, "3s") != NULL);

    /* Verify long body wraps cleanly onto 2 lines (height increases by 1) */
    NotifyOpts wrap_opts = opts;
    wrap_opts.body = "SSH connection timed out while deploying container to prod-eu-west-01";
    wrap_opts.action_label = NULL;
    wrap_opts.action_cmd = NULL;
    int ww = 0, wh = 0;
    notify_card_size(&wrap_opts, &ww, &wh);
    assert(wh == 7);

    sb_free(&out);
    screen_free(&sc);
}

int main(void) {
    printf("Running tmux-tui unit tests...\n");
    RUN_TEST(test_theme_contrast_dark_light_black);
    RUN_TEST(test_session_sorting_and_grace_rank);
    RUN_TEST(test_fuzzy_scoring);
    RUN_TEST(test_sgr_mouse_and_hits);
    RUN_TEST(test_persist_validation);
    RUN_TEST(test_age_and_ansi_clip);
    RUN_TEST(test_screen_diff_zero_flicker);
    RUN_TEST(test_kitty_unicode_placeholder_preservation);
    RUN_TEST(test_notify_card_layout_and_hits);
    printf("All %d unit tests passed.\n", g_passed);
    return 0;
}
