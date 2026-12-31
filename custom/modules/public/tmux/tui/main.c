#include "common/tmux_api.h"
#include "home/home.h"
#include "notify/notify.h"
#include "persist/persist.h"
#include "picker/picker.h"
#include "purgatory/purgatory.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void usage(void) {
    fprintf(stderr,
            "usage: tmux-tui <pick|persist|notify|home|purgatory-reap> [--tmux BIN] [--socket SOCK] "
            "[--primary NAME] [--grace N] [--ctl SCRIPT] [--current SESS] "
            "[--client TTY] [--attach]\n");
}

int main(int argc, char **argv) {
    if (argc < 2) {
        usage();
        return 1;
    }

    const char *subcmd = argv[1];
    TmuxCfg cfg;
    memset(&cfg, 0, sizeof(cfg));
    cfg.self_bin = argv[0];
    cfg.tmux_bin = getenv("TMUX_SESSION_BIN");
    if (!cfg.tmux_bin || !cfg.tmux_bin[0]) cfg.tmux_bin = "tmux";
    cfg.socket = getenv("TMUX_SESSION_SOCKET");
    cfg.primary = getenv("TMUX_PRIMARY_SESSION");
    if (!cfg.primary || !cfg.primary[0]) cfg.primary = "home";
    const char *env_grace = getenv("TMUX_EPHEMERAL_GRACE_LIMIT");
    cfg.grace_limit = (env_grace && env_grace[0]) ? (int)strtol(env_grace, NULL, 10) : 5;
    if (cfg.grace_limit < 0) cfg.grace_limit = 0;

    NotifyOpts nopts;
    memset(&nopts, 0, sizeof(nopts));
    nopts.level = NOTIFY_INFO;
    nopts.duration_ms = 2800;

    int purgatory_ttl = 60;
    const char *env_ttl = getenv("TMUX_PURGATORY_TTL");
    if (env_ttl && env_ttl[0]) purgatory_ttl = (int)strtol(env_ttl, NULL, 10);
    if (purgatory_ttl <= 0) purgatory_ttl = 60;
    bool reap_once = false;

    for (int i = 2; i < argc; i++) {
        if (strcmp(argv[i], "--tmux") == 0 && i + 1 < argc) {
            cfg.tmux_bin = argv[++i];
        } else if ((strcmp(argv[i], "--socket") == 0 || strcmp(argv[i], "-s") == 0) && i + 1 < argc) {
            cfg.socket = argv[++i];
        } else if ((strcmp(argv[i], "--primary") == 0 || strcmp(argv[i], "-p") == 0) && i + 1 < argc) {
            cfg.primary = argv[++i];
        } else if ((strcmp(argv[i], "--grace") == 0 || strcmp(argv[i], "-g") == 0) && i + 1 < argc) {
            cfg.grace_limit = (int)strtol(argv[++i], NULL, 10);
            if (cfg.grace_limit < 0) cfg.grace_limit = 0;
        } else if (strcmp(argv[i], "--ttl") == 0 && i + 1 < argc) {
            purgatory_ttl = (int)strtol(argv[++i], NULL, 10);
            if (purgatory_ttl <= 0) purgatory_ttl = 60;
        } else if (strcmp(argv[i], "--once") == 0) {
            reap_once = true;
        } else if (strcmp(argv[i], "--ctl") == 0 && i + 1 < argc) {
            cfg.ctl_script = argv[++i];
        } else if ((strcmp(argv[i], "--current") == 0 || strcmp(argv[i], "-c") == 0) && i + 1 < argc) {
            cfg.current = argv[++i];
        } else if (strcmp(argv[i], "--client") == 0 && i + 1 < argc) {
            cfg.client_tty = argv[++i];
        } else if (strcmp(argv[i], "--attach") == 0) {
            cfg.attach_mode = true;
        } else if ((strcmp(argv[i], "--level") == 0 || strcmp(argv[i], "-l") == 0) && i + 1 < argc) {
            const char *lv = argv[++i];
            if (strcmp(lv, "success") == 0 || strcmp(lv, "ok") == 0) nopts.level = NOTIFY_SUCCESS;
            else if (strcmp(lv, "warn") == 0 || strcmp(lv, "warning") == 0) nopts.level = NOTIFY_WARN;
            else if (strcmp(lv, "error") == 0 || strcmp(lv, "err") == 0) nopts.level = NOTIFY_ERROR;
            else nopts.level = NOTIFY_INFO;
        } else if ((strcmp(argv[i], "--icon") == 0 || strcmp(argv[i], "-i") == 0) && i + 1 < argc) {
            nopts.icon = argv[++i];
        } else if ((strcmp(argv[i], "--title") == 0 || strcmp(argv[i], "-t") == 0) && i + 1 < argc) {
            nopts.title = argv[++i];
        } else if ((strcmp(argv[i], "--body") == 0 || strcmp(argv[i], "-b") == 0) && i + 1 < argc) {
            nopts.body = argv[++i];
        } else if (strcmp(argv[i], "--action-key") == 0 && i + 1 < argc) {
            nopts.action_key = argv[++i];
        } else if (strcmp(argv[i], "--action-label") == 0 && i + 1 < argc) {
            nopts.action_label = argv[++i];
        } else if (strcmp(argv[i], "--action-hint") == 0 && i + 1 < argc) {
            nopts.action_hint = argv[++i];
        } else if (strcmp(argv[i], "--action-cmd") == 0 && i + 1 < argc) {
            nopts.action_cmd = argv[++i];
        } else if (strcmp(argv[i], "--pane") == 0 && i + 1 < argc) {
            nopts.pane_id = argv[++i];
        } else if (strcmp(argv[i], "--context") == 0 && i + 1 < argc) {
            nopts.context = argv[++i];
        } else if ((strcmp(argv[i], "--duration") == 0 || strcmp(argv[i], "-d") == 0) && i + 1 < argc) {
            nopts.duration_ms = (int)strtol(argv[++i], NULL, 10);
        } else if (strcmp(argv[i], "--popup-inner") == 0) {
            nopts.popup_inner = true;
        } else if (strcmp(argv[i], "--sync") == 0) {
            nopts.sync_mode = true;
        } else if (strcmp(argv[i], "--dismiss") == 0) {
            nopts.dismiss_mode = true;
        } else if (strcmp(subcmd, "notify") == 0 && argv[i][0] != '-' && !nopts.title) {
            nopts.title = argv[i];
        }
    }

    if (strcmp(subcmd, "pick") == 0) {
        return picker_run(&cfg);
    }
    if (strcmp(subcmd, "persist") == 0) {
        return persist_run(&cfg);
    }
    if (strcmp(subcmd, "notify") == 0) {
        return notify_run(&cfg, &nopts);
    }
    if (strcmp(subcmd, "home") == 0) {
        return home_run(&cfg);
    }
    if (strcmp(subcmd, "purgatory-reap") == 0) {
        return purgatory_reap_run(&cfg, purgatory_ttl, reap_once);
    }

    usage();
    return 1;
}
