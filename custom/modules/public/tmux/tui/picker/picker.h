#ifndef TMUX_TUI_PICKER_H
#define TMUX_TUI_PICKER_H

#include "../common/tmux_api.h"

/* Subsequence fuzzy scorer (>= 0 on match, -1 on no match; higher is better).
 * Exposed for unit testing. */
int picker_fuzzy_score(const char *query, const char *candidate);

/* Runs the floating Session Picker TUI. Returns 0 on success. */
int picker_run(const TmuxCfg *cfg);

#endif /* TMUX_TUI_PICKER_H */
