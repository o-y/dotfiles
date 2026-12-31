#ifndef TMUX_TUI_PERSIST_H
#define TMUX_TUI_PERSIST_H

#include "../common/screen.h"
#include "../common/theme.h"
#include "../common/tmux_api.h"
#include <stdbool.h>

typedef enum {
    PVAL_EMPTY = 0,
    PVAL_OK,
    PVAL_RESERVED_PRIMARY,
    PVAL_INVALID_CHARS,
    PVAL_TOO_LONG,
    PVAL_EXISTS,
    PVAL_UNCHANGED
} PersistValidStatus;

PersistValidStatus persist_validate_name(const char *candidate,
                                         const char *current,
                                         SessionKind current_kind,
                                         const char *primary,
                                         const SessionList *sessions,
                                         char *msg_out,
                                         size_t msg_sz);

/* Standalone CLI entrypoint (`tmux-tui persist`) */
int  persist_run(const TmuxCfg *cfg);

/* Embedded modal callable directly from picker (shares Screen for zero-flicker overlay).
 * Returns true if session was persisted/renamed; writes new name to out_new_name if non-NULL. */
bool persist_run_modal(const TmuxCfg *cfg,
                       const Theme *theme,
                       Screen *sc,
                       const SessionList *sessions,
                       const char *target_session,
                       char *out_new_name,
                       size_t out_sz);

#endif /* TMUX_TUI_PERSIST_H */
