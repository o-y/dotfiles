#ifndef TMUX_TUI_PURGATORY_H
#define TMUX_TUI_PURGATORY_H

#include "../common/tmux_api.h"
#include <stdbool.h>

/* Ensures the singleton per-server Purgatory TTL reaper is running (or wakes it via SIGUSR1).
 * The reaper sleeps until the exact earliest expiry across `__purgatory` windows and detached
 * ephemeral sessions, kills expired items, and exits cleanly when purgatory becomes empty. */
int purgatory_reap_run(const TmuxCfg *cfg, int ttl_secs, bool once_only);

#endif /* TMUX_TUI_PURGATORY_H */
