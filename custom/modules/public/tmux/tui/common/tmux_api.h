#ifndef TMUX_TUI_TMUX_API_H
#define TMUX_TUI_TMUX_API_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef enum {
    SESS_PRIMARY = 0,
    SESS_PERSISTED,
    SESS_EPHEMERAL,
    SESS_PURGATORY_PANE,
    SESS_PURGATORY_TAB
} SessionKind;

typedef struct {
    int  index;
    char name[64];
    bool active;
    int  panes;
    char cmd[64];
    char path[256];
} TmuxWindow;

typedef struct {
    char        name[65];
    SessionKind kind;
    int64_t     created;
    int64_t     activity;
    int64_t     detached_at;
    int64_t     expires_at; /* purgatory expiry epoch for detached ephemeral sessions */
    int         attached;
    int         window_count;
    char        path[256];
    char        purg_wid[32];    /* window_id in __purgatory (e.g. "@17") for stashed pane/tab */
    char        purg_origin[65]; /* origin session name for stashed pane/tab */
    int         grace_rank; /* 1..N for detached ephemeral (1 = newest closed), 0 otherwise */
    TmuxWindow *windows;
    int         n_windows;
    int         cap_windows;
} TmuxSession;

typedef struct {
    TmuxSession *items;
    int          count;
    int          cap;
    int          n_persisted; /* includes primary */
    int          n_ephemeral;
    int          n_active;
    int          n_grace;     /* detached ephemeral in 5-slot grace pool */
    int          n_purgatory; /* detached sessions in 60s Purgatory */
} SessionList;

typedef struct {
    const char *self_bin;    /* argv[0] path to tmux-tui binary */
    const char *tmux_bin;
    const char *socket;      /* optional -L socket name */
    const char *primary;     /* e.g. "home" */
    int         grace_limit; /* e.g. 5 */
    const char *ctl_script;  /* path to session-ctl.zsh */
    const char *current;     /* current session name (if inside tmux) */
    const char *client_tty;  /* optional client tty */
    bool        attach_mode; /* true when launched outside tmux */
} TmuxCfg;

typedef struct {
    char **lines;
    int    count;
} PreviewBuf;

void session_list_init(SessionList *sl);
void session_list_free(SessionList *sl);
void session_list_sort_and_rank(SessionList *sl);

bool tmux_load_all(const TmuxCfg *cfg, SessionList *sl);
bool tmux_query_theme_vars(const TmuxCfg *cfg, char *bg_out, size_t bg_sz, char *fg_out, size_t fg_sz);
bool tmux_capture_preview(const TmuxCfg *cfg, const char *session, int win_idx, int max_lines, PreviewBuf *out);
void preview_buf_free(PreviewBuf *pb);

/* Runs `session-ctl.zsh <subcmd> [arg1] [arg2]`; true when it exits successfully. */
bool tmux_ctl(const TmuxCfg *cfg, const char *subcmd, const char *arg1, const char *arg2);

/* Actions */
bool tmux_switch_or_attach(const TmuxCfg *cfg, const char *session, int win_idx);
bool tmux_new_persisted(const TmuxCfg *cfg, const char *name);
bool tmux_persist_session(const TmuxCfg *cfg, const char *current, const char *new_name);
bool tmux_demote_session(const TmuxCfg *cfg, const char *target);
bool tmux_kill_session(const TmuxCfg *cfg, const char *target);
bool tmux_kill_window(const TmuxCfg *cfg, const char *session, int win_idx);
bool tmux_new_window(const TmuxCfg *cfg, const char *session);
bool tmux_reopen_ephemeral(const TmuxCfg *cfg, const char *current);
bool tmux_resurrect_purgatory_item(const TmuxCfg *cfg, const char *purg_wid);
bool tmux_kill_purgatory_item(const TmuxCfg *cfg, const char *purg_wid);
int  tmux_prune_ephemerals(const TmuxCfg *cfg);
void tmux_display_message(const TmuxCfg *cfg, const char *msg);
bool tmux_open_picker_popup(const TmuxCfg *cfg);

/* Validation helper */
bool tmux_valid_session_name(const char *name, int max_len);

#endif /* TMUX_TUI_TMUX_API_H */
