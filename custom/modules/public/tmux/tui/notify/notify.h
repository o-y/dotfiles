#ifndef TMUX_TUI_NOTIFY_H
#define TMUX_TUI_NOTIFY_H

#include "../common/screen.h"
#include "../common/theme.h"
#include "../common/tmux_api.h"
#include "../common/ui.h"
#include <stdbool.h>

typedef enum {
    NOTIFY_INFO = 0,
    NOTIFY_SUCCESS,
    NOTIFY_WARN,
    NOTIFY_ERROR
} NotifyLevel;

typedef struct {
    NotifyLevel level;
    const char *icon;         /* optional override; NULL = level default */
    const char *title;
    const char *body;         /* optional calm subtitle */
    const char *action_key;   /* optional short key/icon prefix inside action button */
    const char *action_label; /* optional clickable action button label */
    const char *action_hint;  /* optional faint hint beside action button (e.g. "or Ctrl+Shift+T") */
    const char *action_cmd;   /* optional shell command executed when action clicked */
    const char *pane_id;      /* optional target pane_id for transparent key-passthrough */
    const char *context;      /* optional label mounted in the card's top border (e.g. session name) */
    int         duration_ms;  /* auto-dismiss timeout in ms (default 2800) */
    bool        popup_inner;  /* internal: true when running inside display-popup */
    bool        sync_mode;    /* true = wait for launcher */
    bool        dismiss_mode; /* true = dismiss any live toast on this client and exit */
} NotifyOpts;

/* Hit region IDs for the floating notification card */
enum {
    NHIT_CARD   = 1,
    NHIT_CLOSE  = 2,
    NHIT_ACTION = 3
};

/* Computes ideal card dimensions for the given notification content. */
void notify_card_size(const NotifyOpts *opts, int *out_w, int *out_h);

/* Pure renderer into Screen back-buffer (unit-testable without TTY/tmux).
 * `secs_left` is remaining whole seconds (> 0 renders recessed `Ns` in bottom-right border). */
void notify_draw_card(Screen *sc, const Theme *t, HitList *hits,
                      const NotifyOpts *opts, int w, int h,
                      bool card_hovered, int hov_kind, int press_kind,
                      int secs_left);

/* Computes deterministic per-client Unix socket path for flicker-free live toast updates. */
void notify_socket_path(const TmuxCfg *cfg, char *dst, size_t dst_sz);

/* Parses one line of `tmux list-keys -T root` into `(key, tmux_cmd)` (pure, unit-testable). */
bool notify_parse_root_key_line(const char *line, char *out_key, size_t key_sz,
                                char *out_cmd, size_t cmd_sz);

/* Subcommand entrypoint (`tmux-tui notify ...`) */
int notify_run(const TmuxCfg *cfg, const NotifyOpts *opts);

#endif /* TMUX_TUI_NOTIFY_H */
