#include "tmux_api.h"
#include "strbuf.h"

#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static bool run_exec_capture(char *const argv[], StrBuf *out, int *exit_code) {
    int pipefd[2];
    if (pipe(pipefd) != 0) return false;

    pid_t pid = fork();
    if (pid < 0) {
        close(pipefd[0]);
        close(pipefd[1]);
        return false;
    }

    if (pid == 0) {
        close(pipefd[0]);
        dup2(pipefd[1], STDOUT_FILENO);
        int devnull = open("/dev/null", O_WRONLY);
        if (devnull >= 0) {
            dup2(devnull, STDERR_FILENO);
            close(devnull);
        }
        close(pipefd[1]);
        execvp(argv[0], argv);
        _exit(127);
    }

    close(pipefd[1]);
    if (out) {
        char buf[4096];
        for (;;) {
            ssize_t n = read(pipefd[0], buf, sizeof(buf));
            if (n < 0) {
                if (errno == EINTR) continue;
                break;
            }
            if (n == 0) break;
            sb_append(out, buf, (size_t)n);
        }
    }
    close(pipefd[0]);

    int status = 0;
    while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {}
    int code = WIFEXITED(status) ? WEXITSTATUS(status) : 1;
    if (exit_code) *exit_code = code;
    return code == 0;
}

static int build_tmux_prefix(const TmuxCfg *cfg, char *argv[], int max_args) {
    int n = 0;
    if (n < max_args) argv[n++] = (char *)(cfg->tmux_bin && cfg->tmux_bin[0] ? cfg->tmux_bin : "tmux");
    if (cfg->socket && cfg->socket[0] && n + 2 <= max_args) {
        argv[n++] = (char *)"-L";
        argv[n++] = (char *)cfg->socket;
    }
    return n;
}

void session_list_init(SessionList *sl) {
    memset(sl, 0, sizeof(*sl));
}

void session_list_free(SessionList *sl) {
    if (!sl) return;
    for (int i = 0; i < sl->count; i++) {
        free(sl->items[i].windows);
    }
    free(sl->items);
    memset(sl, 0, sizeof(*sl));
}

static TmuxSession *session_list_push(SessionList *sl) {
    if (sl->count >= sl->cap) {
        int ncap = sl->cap ? sl->cap * 2 : 16;
        TmuxSession *p = realloc(sl->items, (size_t)ncap * sizeof(TmuxSession));
        if (!p) abort();
        sl->items = p;
        sl->cap = ncap;
    }
    TmuxSession *s = &sl->items[sl->count++];
    memset(s, 0, sizeof(*s));
    return s;
}

static void session_add_window(TmuxSession *s, const TmuxWindow *w) {
    if (s->n_windows >= s->cap_windows) {
        int ncap = s->cap_windows ? s->cap_windows * 2 : 4;
        TmuxWindow *p = realloc(s->windows, (size_t)ncap * sizeof(TmuxWindow));
        if (!p) abort();
        s->windows = p;
        s->cap_windows = ncap;
    }
    s->windows[s->n_windows++] = *w;
}

static bool is_purg_sess(const TmuxSession *s) {
    return s->kind == SESS_PURGATORY_PANE ||
           s->kind == SESS_PURGATORY_TAB ||
           (s->attached == 0 && s->expires_at > 0);
}

static int cmp_session(const void *va, const void *vb) {
    const TmuxSession *a = (const TmuxSession *)va;
    const TmuxSession *b = (const TmuxSession *)vb;

    /* Group order:
     * 0 = HOME, 1 = PERSISTED, 2 = EPHEMERAL active, 3 = EPHEMERAL grace, 4 = PURGATORY */
    int ga = is_purg_sess(a) ? 4
           : (a->kind == SESS_PRIMARY) ? 0
           : (a->kind == SESS_PERSISTED) ? 1
           : (a->attached > 0 ? 2 : 3);
    int gb = is_purg_sess(b) ? 4
           : (b->kind == SESS_PRIMARY) ? 0
           : (b->kind == SESS_PERSISTED) ? 1
           : (b->attached > 0 ? 2 : 3);
    if (ga != gb) return ga - gb;

    int64_t ta = ((ga == 3 || ga == 4) && a->detached_at > 0) ? a->detached_at : a->activity;
    int64_t tb = ((gb == 3 || gb == 4) && b->detached_at > 0) ? b->detached_at : b->activity;
    if (ta != tb) return (tb > ta) ? 1 : -1;
    return strcmp(a->name, b->name);
}

void session_list_sort_and_rank(SessionList *sl) {
    if (sl->count > 1) {
        qsort(sl->items, (size_t)sl->count, sizeof(TmuxSession), cmp_session);
    }
    sl->n_persisted = 0;
    sl->n_ephemeral = 0;
    sl->n_active = 0;
    sl->n_grace = 0;
    sl->n_purgatory = 0;
    int grace_idx = 0;
    for (int i = 0; i < sl->count; i++) {
        TmuxSession *s = &sl->items[i];
        s->grace_rank = 0;
        if (is_purg_sess(s)) {
            sl->n_purgatory++;
            continue;
        }
        if (s->attached > 0) sl->n_active++;
        if (s->kind == SESS_EPHEMERAL) {
            sl->n_ephemeral++;
            if (s->attached == 0) {
                s->grace_rank = ++grace_idx;
                sl->n_grace++;
            }
        } else {
            sl->n_persisted++;
        }
    }
}

static char *next_tab(char **cursor) {
    if (!*cursor) return (char *)"";
    char *start = *cursor;
    char *tab = strchr(start, '\t');
    if (tab) {
        *tab = '\0';
        *cursor = tab + 1;
    } else {
        *cursor = NULL;
    }
    return start;
}

bool tmux_load_all(const TmuxCfg *cfg, SessionList *sl) {
    session_list_free(sl);
    session_list_init(sl);

    StrBuf out;
    sb_init(&out, 4096);

    char *argv[16];
    int n = build_tmux_prefix(cfg, argv, 16);
    argv[n++] = (char *)"list-sessions";
    argv[n++] = (char *)"-F";
    argv[n++] = (char *)"#{session_name}\t#{@session_kind}\t#{session_created}\t#{session_activity}\t#{@session_detached_at}\t#{@purgatory_expires_at}\t#{session_attached}\t#{session_windows}\t#{session_path}";
    argv[n] = NULL;

    int rc = 0;
    if (!run_exec_capture(argv, &out, &rc)) {
        sb_free(&out);
        return false;
    }

    const char *primary = (cfg->primary && cfg->primary[0]) ? cfg->primary : "home";
    char *line = out.data;
    while (line && *line) {
        char *nl = strchr(line, '\n');
        if (nl) *nl = '\0';
        if (*line) {
            char *cur = line;
            char *f_name = next_tab(&cur);
            char *f_kind = next_tab(&cur);
            char *f_created = next_tab(&cur);
            char *f_activity = next_tab(&cur);
            char *f_detached = next_tab(&cur);
            char *f_expires = next_tab(&cur);
            char *f_attached = next_tab(&cur);
            char *f_wins = next_tab(&cur);
            char *f_path = next_tab(&cur);

            if (f_name[0] &&
                strcmp(f_kind, "internal") != 0 &&
                strncmp(f_name, "__", 2) != 0) {
                TmuxSession *s = session_list_push(sl);
                snprintf(s->name, sizeof(s->name), "%s", f_name);
                if (strcmp(f_kind, "primary") == 0)        s->kind = SESS_PRIMARY;
                else if (strcmp(f_kind, "ephemeral") == 0) s->kind = SESS_EPHEMERAL;
                else if (strcmp(f_kind, "persisted") == 0) s->kind = SESS_PERSISTED;
                else s->kind = (strcmp(f_name, primary) == 0) ? SESS_PRIMARY : SESS_PERSISTED;

                s->created      = strtoll(f_created, NULL, 10);
                s->activity     = strtoll(f_activity, NULL, 10);
                s->detached_at  = strtoll(f_detached, NULL, 10);
                s->expires_at   = (s->kind == SESS_PRIMARY) ? 0 : strtoll(f_expires, NULL, 10);
                s->attached     = (int)strtol(f_attached, NULL, 10);
                s->window_count = (int)strtol(f_wins, NULL, 10);
                snprintf(s->path, sizeof(s->path), "%s", f_path);
            }
        }
        line = nl ? nl + 1 : NULL;
    }

    /* Batch-load all windows across all sessions in one call */
    sb_clear(&out);
    n = build_tmux_prefix(cfg, argv, 16);
    argv[n++] = (char *)"list-windows";
    argv[n++] = (char *)"-a";
    argv[n++] = (char *)"-F";
    argv[n++] = (char *)"#{session_name}\t#{window_index}\t#{window_name}\t#{window_active}\t#{window_panes}\t#{pane_current_command}\t#{pane_current_path}";
    argv[n] = NULL;

    if (run_exec_capture(argv, &out, &rc)) {
        line = out.data;
        while (line && *line) {
            char *nl = strchr(line, '\n');
            if (nl) *nl = '\0';
            if (*line) {
                char *cur = line;
                char *f_sess = next_tab(&cur);
                char *f_idx  = next_tab(&cur);
                char *f_name = next_tab(&cur);
                char *f_act  = next_tab(&cur);
                char *f_pns  = next_tab(&cur);
                char *f_cmd  = next_tab(&cur);
                char *f_path = next_tab(&cur);

                for (int i = 0; i < sl->count; i++) {
                    if (strcmp(sl->items[i].name, f_sess) == 0) {
                        TmuxWindow w;
                        memset(&w, 0, sizeof(w));
                        w.index  = (int)strtol(f_idx, NULL, 10);
                        w.active = (f_act[0] == '1');
                        w.panes  = (int)strtol(f_pns, NULL, 10);
                        if (w.panes < 1) w.panes = 1;
                        snprintf(w.name, sizeof(w.name), "%s", f_name);
                        snprintf(w.cmd,  sizeof(w.cmd),  "%s", f_cmd);
                        snprintf(w.path, sizeof(w.path), "%s", f_path);
                        session_add_window(&sl->items[i], &w);
                        if (w.active && w.path[0]) {
                            snprintf(sl->items[i].path, sizeof(sl->items[i].path), "%s", w.path);
                        }
                        break;
                    }
                }
            }
            line = nl ? nl + 1 : NULL;
        }
    }

    /* Load live unexpired stashed panes & tabs from hidden __purgatory session */
    sb_clear(&out);
    n = build_tmux_prefix(cfg, argv, 16);
    argv[n++] = (char *)"list-windows";
    argv[n++] = (char *)"-t";
    argv[n++] = (char *)"=__purgatory";
    argv[n++] = (char *)"-F";
    argv[n++] = (char *)"#{window_id}\t#{@purgatory_kind}\t#{@purgatory_session}\t#{@purgatory_label}\t#{@purgatory_panes}\t#{@purgatory_closed_at}\t#{@purgatory_expires_at}\t#{pane_current_command}\t#{pane_current_path}";
    argv[n] = NULL;

    if (run_exec_capture(argv, &out, &rc) && out.len > 0) {
        int64_t now_s = (int64_t)time(NULL);
        line = out.data;
        while (line && *line) {
            char *nl = strchr(line, '\n');
            if (nl) *nl = '\0';
            if (*line) {
                char *cur = line;
                char *f_wid    = next_tab(&cur);
                char *f_pkind  = next_tab(&cur);
                char *f_psess  = next_tab(&cur);
                char *f_label  = next_tab(&cur);
                char *f_panes  = next_tab(&cur);
                char *f_closed = next_tab(&cur);
                char *f_exp    = next_tab(&cur);
                char *f_cmd    = next_tab(&cur);
                char *f_path   = next_tab(&cur);

                int64_t closed_at = strtoll(f_closed, NULL, 10);
                int64_t exp_at    = strtoll(f_exp, NULL, 10);
                if (exp_at <= 0 && closed_at > 0) exp_at = closed_at + 60;

                if (f_wid[0] && (exp_at <= 0 || now_s < exp_at)) {
                    TmuxSession *s = session_list_push(sl);
                    s->kind = (strcmp(f_pkind, "pane") == 0) ? SESS_PURGATORY_PANE : SESS_PURGATORY_TAB;
                    const char *disp = f_label[0] ? f_label : (f_cmd[0] ? f_cmd : "tab");
                    snprintf(s->name, sizeof(s->name), "%s", disp);
                    snprintf(s->purg_wid, sizeof(s->purg_wid), "%s", f_wid);
                    snprintf(s->purg_origin, sizeof(s->purg_origin), "%s", f_psess);
                    snprintf(s->path, sizeof(s->path), "%s", f_path);
                    s->detached_at  = closed_at;
                    s->activity     = closed_at;
                    s->expires_at   = exp_at;
                    s->attached     = 0;
                    s->window_count = (int)strtol(f_panes, NULL, 10);
                    if (s->window_count < 1) s->window_count = 1;

                    TmuxWindow w;
                    memset(&w, 0, sizeof(w));
                    w.index  = 1;
                    w.active = true;
                    w.panes  = s->window_count;
                    snprintf(w.name, sizeof(w.name), "%s", disp);
                    snprintf(w.cmd,  sizeof(w.cmd),  "%s", f_cmd[0] ? f_cmd : disp);
                    snprintf(w.path, sizeof(w.path), "%s", f_path);
                    session_add_window(s, &w);
                }
            }
            line = nl ? nl + 1 : NULL;
        }
    }

    sb_free(&out);
    session_list_sort_and_rank(sl);
    return true;
}

bool tmux_query_theme_vars(const TmuxCfg *cfg, char *bg_out, size_t bg_sz, char *fg_out, size_t fg_sz) {
    if (bg_out && bg_sz) bg_out[0] = '\0';
    if (fg_out && fg_sz) fg_out[0] = '\0';

    StrBuf out;
    sb_init(&out, 128);
    char *argv[12];
    int n = build_tmux_prefix(cfg, argv, 12);
    argv[n++] = (char *)"display-message";
    argv[n++] = (char *)"-p";
    argv[n++] = (char *)"#{@terminal_background}\t#{@terminal_foreground}";
    argv[n] = NULL;

    int rc = 0;
    bool ok = run_exec_capture(argv, &out, &rc);
    if (ok && out.len > 0) {
        char *nl = strchr(out.data, '\n');
        if (nl) *nl = '\0';
        char *cur = out.data;
        char *bg = next_tab(&cur);
        char *fg = next_tab(&cur);
        if (bg_out && bg_sz && bg[0]) snprintf(bg_out, bg_sz, "%s", bg);
        if (fg_out && fg_sz && fg[0]) snprintf(fg_out, fg_sz, "%s", fg);
    }
    sb_free(&out);
    return ok;
}

void preview_buf_free(PreviewBuf *pb) {
    if (!pb) return;
    for (int i = 0; i < pb->count; i++) free(pb->lines[i]);
    free(pb->lines);
    pb->lines = NULL;
    pb->count = 0;
}

bool tmux_capture_preview(const TmuxCfg *cfg, const char *session, int win_idx, int max_lines, PreviewBuf *out) {
    preview_buf_free(out);
    if (!session || !session[0]) return false;

    char target[96];
    if (session[0] == '@') snprintf(target, sizeof(target), "%s", session);
    else if (win_idx >= 0) snprintf(target, sizeof(target), "=%s:%d", session, win_idx);
    else                   snprintf(target, sizeof(target), "=%s:", session);

    char start_arg[32];
    snprintf(start_arg, sizeof(start_arg), "-%d", max_lines > 0 ? max_lines * 2 : 60);

    StrBuf raw;
    sb_init(&raw, 4096);

    char *argv[16];
    int n = build_tmux_prefix(cfg, argv, 16);
    argv[n++] = (char *)"capture-pane";
    argv[n++] = (char *)"-ep";
    argv[n++] = (char *)"-J";
    argv[n++] = (char *)"-t";
    argv[n++] = target;
    argv[n++] = (char *)"-S";
    argv[n++] = start_arg;
    argv[n] = NULL;

    int rc = 0;
    if (!run_exec_capture(argv, &raw, &rc)) {
        sb_free(&raw);
        return false;
    }

    /* Split lines */
    int cap = 64;
    out->lines = malloc((size_t)cap * sizeof(char *));
    out->count = 0;

    char *p = raw.data;
    while (p) {
        char *nl = strchr(p, '\n');
        if (nl) *nl = '\0';
        if (out->count >= cap) {
            cap *= 2;
            out->lines = realloc(out->lines, (size_t)cap * sizeof(char *));
        }
        out->lines[out->count++] = strdup(p);
        p = nl ? nl + 1 : NULL;
    }

    /* Trim trailing blank lines */
    while (out->count > 0) {
        const char *l = out->lines[out->count - 1];
        bool blank = true;
        for (const char *c = l; *c; c++) {
            if (*c == '\x1b' && c[1] == '[') {
                c += 2;
                while (*c && !(*c >= 0x40 && *c <= 0x7e)) c++;
                if (!*c) break;
                continue;
            }
            if (*c != ' ' && *c != '\t' && *c != '\r') { blank = false; break; }
        }
        if (!blank) break;
        free(out->lines[--out->count]);
    }

    sb_free(&raw);
    return true;
}

bool tmux_switch_or_attach(const TmuxCfg *cfg, const char *session, int win_idx) {
    if (!session || !session[0]) return false;

    /* Clear @session_detached_at on the target */
    char opt_target[80];
    snprintf(opt_target, sizeof(opt_target), "=%s:", session);
    char *uargv[22];
    int un = build_tmux_prefix(cfg, uargv, 22);
    uargv[un++] = (char *)"set-option";
    uargv[un++] = (char *)"-t";
    uargv[un++] = opt_target;
    uargv[un++] = (char *)"-u";
    uargv[un++] = (char *)"@session_detached_at";
    uargv[un++] = (char *)";";
    uargv[un++] = (char *)"set-option";
    uargv[un++] = (char *)"-t";
    uargv[un++] = opt_target;
    uargv[un++] = (char *)"-u";
    uargv[un++] = (char *)"@purgatory_expires_at";
    uargv[un] = NULL;
    run_exec_capture(uargv, NULL, NULL);

    char target[96];
    if (win_idx >= 0) snprintf(target, sizeof(target), "=%s:%d", session, win_idx);
    else              snprintf(target, sizeof(target), "=%s", session);

    char *argv[16];
    int n = build_tmux_prefix(cfg, argv, 16);
    if (cfg->attach_mode) {
        /* Select window first if specified, then exec tmux attach-session */
        if (win_idx >= 0) {
            char *wargv[14];
            int wn = build_tmux_prefix(cfg, wargv, 14);
            wargv[wn++] = (char *)"select-window";
            wargv[wn++] = (char *)"-t";
            wargv[wn++] = target;
            wargv[wn] = NULL;
            run_exec_capture(wargv, NULL, NULL);
        }
        char starget[80];
        snprintf(starget, sizeof(starget), "=%s", session);
        argv[n++] = (char *)"attach-session";
        argv[n++] = (char *)"-t";
        argv[n++] = starget;
        argv[n] = NULL;
        execvp(argv[0], argv);
        return false;
    }

    argv[n++] = (char *)"switch-client";
    if (cfg->client_tty && cfg->client_tty[0]) {
        argv[n++] = (char *)"-c";
        argv[n++] = (char *)cfg->client_tty;
    }
    argv[n++] = (char *)"-t";
    argv[n++] = target;
    argv[n] = NULL;

    int rc = 0;
    bool ok = run_exec_capture(argv, NULL, &rc);
    if (ok) {
        /* Refresh status bar */
        char *rargv[10];
        int rn = build_tmux_prefix(cfg, rargv, 10);
        rargv[rn++] = (char *)"refresh-client";
        rargv[rn++] = (char *)"-S";
        rargv[rn] = NULL;
        run_exec_capture(rargv, NULL, NULL);
    }
    return ok;
}

bool tmux_new_persisted(const TmuxCfg *cfg, const char *name) {
    if (!name || !name[0]) return false;
    char *argv[12];
    int n = build_tmux_prefix(cfg, argv, 12);
    argv[n++] = (char *)"new-session";
    argv[n++] = (char *)"-d";
    argv[n++] = (char *)"-s";
    argv[n++] = (char *)name;
    argv[n] = NULL;
    if (!run_exec_capture(argv, NULL, NULL)) return false;

    const char *primary = (cfg->primary && cfg->primary[0]) ? cfg->primary : "home";
    const char *kind = (strcmp(name, primary) == 0) ? "primary" : "persisted";
    char target[80];
    snprintf(target, sizeof(target), "=%s:", name);
    n = build_tmux_prefix(cfg, argv, 12);
    argv[n++] = (char *)"set-option";
    argv[n++] = (char *)"-t";
    argv[n++] = target;
    argv[n++] = (char *)"@session_kind";
    argv[n++] = (char *)kind;
    argv[n] = NULL;
    run_exec_capture(argv, NULL, NULL);
    return true;
}

static bool run_ctl(const TmuxCfg *cfg, const char *subcmd, const char *arg1, const char *arg2, StrBuf *out) {
    if (!cfg->ctl_script || !cfg->ctl_script[0]) return false;
    if (cfg->socket && cfg->socket[0]) setenv("TMUX_SESSION_SOCKET", cfg->socket, 1);
    if (cfg->primary && cfg->primary[0]) setenv("TMUX_PRIMARY_SESSION", cfg->primary, 1);
    char gbuf[16];
    snprintf(gbuf, sizeof(gbuf), "%d", cfg->grace_limit);
    setenv("TMUX_EPHEMERAL_GRACE_LIMIT", gbuf, 1);

    char *argv[8];
    int n = 0;
    argv[n++] = (char *)"zsh";
    argv[n++] = (char *)"-f";
    argv[n++] = (char *)cfg->ctl_script;
    argv[n++] = (char *)subcmd;
    if (arg1) argv[n++] = (char *)arg1;
    if (arg2) argv[n++] = (char *)arg2;
    argv[n] = NULL;
    return run_exec_capture(argv, out, NULL);
}

bool tmux_ctl(const TmuxCfg *cfg, const char *subcmd, const char *arg1, const char *arg2) {
    return run_ctl(cfg, subcmd, arg1, arg2, NULL);
}

bool tmux_persist_session(const TmuxCfg *cfg, const char *current, const char *new_name) {
    if (!current || !current[0] || !new_name || !new_name[0]) return false;

    /* Direct zero-shell tmux calls (~4ms total, zero zsh spawn overhead) */
    if (strcmp(current, new_name) != 0) {
        char st[80];
        snprintf(st, sizeof(st), "=%s", current);
        char *argv[12];
        int n = build_tmux_prefix(cfg, argv, 12);
        argv[n++] = (char *)"rename-session";
        argv[n++] = (char *)"-t";
        argv[n++] = st;
        argv[n++] = (char *)new_name;
        argv[n] = NULL;
        if (!run_exec_capture(argv, NULL, NULL)) return false;
    }

    char ot[80];
    snprintf(ot, sizeof(ot), "=%s:", new_name);
    char *argv[28];
    int n = build_tmux_prefix(cfg, argv, 28);
    argv[n++] = (char *)"set-option";
    argv[n++] = (char *)"-t";
    argv[n++] = ot;
    argv[n++] = (char *)"@session_kind";
    argv[n++] = (char *)"persisted";
    argv[n++] = (char *)";";
    argv[n++] = (char *)"set-option";
    argv[n++] = (char *)"-t";
    argv[n++] = ot;
    argv[n++] = (char *)"-u";
    argv[n++] = (char *)"@session_detached_at";
    argv[n++] = (char *)";";
    argv[n++] = (char *)"set-option";
    argv[n++] = (char *)"-t";
    argv[n++] = ot;
    argv[n++] = (char *)"-u";
    argv[n++] = (char *)"@purgatory_expires_at";
    argv[n++] = (char *)";";
    argv[n++] = (char *)"refresh-client";
    argv[n++] = (char *)"-S";
    argv[n] = NULL;
    return run_exec_capture(argv, NULL, NULL);
}

bool tmux_demote_session(const TmuxCfg *cfg, const char *target) {
    if (!target || !target[0]) return false;

    char ot[80];
    snprintf(ot, sizeof(ot), "=%s:", target);
    char *argv[12];
    int n = build_tmux_prefix(cfg, argv, 12);
    argv[n++] = (char *)"set-option";
    argv[n++] = (char *)"-t";
    argv[n++] = ot;
    argv[n++] = (char *)"@session_kind";
    argv[n++] = (char *)"ephemeral";
    argv[n] = NULL;
    if (!run_exec_capture(argv, NULL, NULL)) return false;

    /* Stamp detach time if currently unattached */
    StrBuf out;
    sb_init(&out, 32);
    n = build_tmux_prefix(cfg, argv, 12);
    argv[n++] = (char *)"display-message";
    argv[n++] = (char *)"-t";
    argv[n++] = ot;
    argv[n++] = (char *)"-p";
    argv[n++] = (char *)"#{session_attached}";
    argv[n] = NULL;
    if (run_exec_capture(argv, &out, NULL) && strtol(out.data, NULL, 10) == 0) {
        char ts[32];
        snprintf(ts, sizeof(ts), "%lld", (long long)time(NULL));
        n = build_tmux_prefix(cfg, argv, 12);
        argv[n++] = (char *)"set-option";
        argv[n++] = (char *)"-t";
        argv[n++] = ot;
        argv[n++] = (char *)"@session_detached_at";
        argv[n++] = ts;
        argv[n] = NULL;
        run_exec_capture(argv, NULL, NULL);
    }
    sb_free(&out);

    char *rargv[10];
    int rn = build_tmux_prefix(cfg, rargv, 10);
    rargv[rn++] = (char *)"refresh-client";
    rargv[rn++] = (char *)"-S";
    rargv[rn] = NULL;
    run_exec_capture(rargv, NULL, NULL);
    return true;
}

bool tmux_kill_session(const TmuxCfg *cfg, const char *target) {
    if (!target || !target[0]) return false;
    char st[80];
    snprintf(st, sizeof(st), "=%s", target);
    char *argv[12];
    int n = build_tmux_prefix(cfg, argv, 12);
    argv[n++] = (char *)"kill-session";
    argv[n++] = (char *)"-t";
    argv[n++] = st;
    argv[n] = NULL;
    return run_exec_capture(argv, NULL, NULL);
}

bool tmux_kill_window(const TmuxCfg *cfg, const char *session, int win_idx) {
    if (!session || !session[0] || win_idx < 0) return false;
    char wt[96];
    snprintf(wt, sizeof(wt), "=%s:%d", session, win_idx);
    char *argv[12];
    int n = build_tmux_prefix(cfg, argv, 12);
    argv[n++] = (char *)"kill-window";
    argv[n++] = (char *)"-t";
    argv[n++] = wt;
    argv[n] = NULL;
    return run_exec_capture(argv, NULL, NULL);
}

bool tmux_new_window(const TmuxCfg *cfg, const char *session) {
    if (!session || !session[0]) return false;
    char st[80];
    snprintf(st, sizeof(st), "=%s:", session);
    char *argv[12];
    int n = build_tmux_prefix(cfg, argv, 12);
    argv[n++] = (char *)"new-window";
    argv[n++] = (char *)"-d";
    argv[n++] = (char *)"-t";
    argv[n++] = st;
    argv[n] = NULL;
    return run_exec_capture(argv, NULL, NULL);
}

bool tmux_reopen_ephemeral(const TmuxCfg *cfg, const char *current) {
    return run_ctl(cfg, "reopen", current ? current : "", cfg->client_tty ? cfg->client_tty : "", NULL);
}

bool tmux_resurrect_purgatory_item(const TmuxCfg *cfg, const char *purg_wid) {
    if (!purg_wid || !purg_wid[0] || !cfg->ctl_script || !cfg->ctl_script[0]) return false;
    if (cfg->socket && cfg->socket[0]) setenv("TMUX_SESSION_SOCKET", cfg->socket, 1);
    if (cfg->primary && cfg->primary[0]) setenv("TMUX_PRIMARY_SESSION", cfg->primary, 1);
    char gbuf[16];
    snprintf(gbuf, sizeof(gbuf), "%d", cfg->grace_limit);
    setenv("TMUX_EPHEMERAL_GRACE_LIMIT", gbuf, 1);

    char *argv[10];
    int n = 0;
    argv[n++] = (char *)"zsh";
    argv[n++] = (char *)"-f";
    argv[n++] = (char *)cfg->ctl_script;
    argv[n++] = (char *)"reopen-id";
    argv[n++] = (char *)purg_wid;
    argv[n++] = (char *)(cfg->current ? cfg->current : "");
    argv[n++] = (char *)(cfg->client_tty ? cfg->client_tty : "");
    argv[n] = NULL;
    return run_exec_capture(argv, NULL, NULL);
}

bool tmux_kill_purgatory_item(const TmuxCfg *cfg, const char *purg_wid) {
    if (!purg_wid || !purg_wid[0]) return false;
    char *argv[12];
    int n = build_tmux_prefix(cfg, argv, 12);
    argv[n++] = (char *)"kill-window";
    argv[n++] = (char *)"-t";
    argv[n++] = (char *)purg_wid;
    argv[n] = NULL;
    return run_exec_capture(argv, NULL, NULL);
}

int tmux_prune_ephemerals(const TmuxCfg *cfg) {
    StrBuf out;
    sb_init(&out, 32);
    int killed = 0;
    if (run_ctl(cfg, "reap", "--all", NULL, &out)) {
        killed = (int)strtol(out.data, NULL, 10);
    }
    sb_free(&out);
    return killed;
}

void tmux_display_message(const TmuxCfg *cfg, const char *msg) {
    if (!msg || !msg[0] || cfg->attach_mode) return;
    char *argv[12];
    int n = build_tmux_prefix(cfg, argv, 12);
    argv[n++] = (char *)"display-message";
    if (cfg->client_tty && cfg->client_tty[0]) {
        argv[n++] = (char *)"-c";
        argv[n++] = (char *)cfg->client_tty;
    }
    argv[n++] = (char *)msg;
    argv[n] = NULL;
    run_exec_capture(argv, NULL, NULL);
}

static void sb_append_sh_quoted(StrBuf *sb, const char *s) {
    sb_putc(sb, '\'');
    if (s) {
        for (const char *p = s; *p; p++) {
            if (*p == '\'') sb_puts(sb, "'\\''");
            else sb_putc(sb, *p);
        }
    }
    sb_putc(sb, '\'');
}

static void sb_append_sh_arg(StrBuf *sb, const char *s) {
    if (sb->len > 0) sb_putc(sb, ' ');
    sb_append_sh_quoted(sb, s);
}

bool tmux_open_picker_popup(const TmuxCfg *cfg) {
    if (!cfg || cfg->attach_mode) return false;
    if ((!cfg->self_bin || !cfg->self_bin[0]) && (!cfg->ctl_script || !cfg->ctl_script[0])) {
        return false;
    }

    StrBuf cmd;
    sb_init(&cmd, 512);
    if (cfg->self_bin && cfg->self_bin[0]) {
        char gbuf[16];
        snprintf(gbuf, sizeof(gbuf), "%d", cfg->grace_limit);
        sb_append_sh_arg(&cmd, cfg->self_bin);
        sb_append_sh_arg(&cmd, "pick");
        sb_append_sh_arg(&cmd, "--tmux");
        sb_append_sh_arg(&cmd, (cfg->tmux_bin && cfg->tmux_bin[0]) ? cfg->tmux_bin : "tmux");
        sb_append_sh_arg(&cmd, "--primary");
        sb_append_sh_arg(&cmd, (cfg->primary && cfg->primary[0]) ? cfg->primary : "home");
        sb_append_sh_arg(&cmd, "--grace");
        sb_append_sh_arg(&cmd, gbuf);
        if (cfg->ctl_script && cfg->ctl_script[0]) {
            sb_append_sh_arg(&cmd, "--ctl");
            sb_append_sh_arg(&cmd, cfg->ctl_script);
        }
        if (cfg->socket && cfg->socket[0]) {
            sb_append_sh_arg(&cmd, "--socket");
            sb_append_sh_arg(&cmd, cfg->socket);
        }
        if (cfg->current && cfg->current[0]) {
            sb_append_sh_arg(&cmd, "--current");
            sb_append_sh_arg(&cmd, cfg->current);
        }
        if (cfg->client_tty && cfg->client_tty[0]) {
            sb_append_sh_arg(&cmd, "--client");
            sb_append_sh_arg(&cmd, cfg->client_tty);
        }
    } else {
        sb_append_sh_arg(&cmd, "zsh");
        sb_append_sh_arg(&cmd, "-f");
        sb_append_sh_arg(&cmd, cfg->ctl_script);
        sb_append_sh_arg(&cmd, "pick-popup");
        if (cfg->current && cfg->current[0]) sb_append_sh_arg(&cmd, cfg->current);
        if (cfg->client_tty && cfg->client_tty[0]) sb_append_sh_arg(&cmd, cfg->client_tty);
    }

    /* Atomically close the current popup and open the Session Picker popup on the same client.
     * Ignore SIGHUP so closing our own popup PTY cannot abort the chained tmux client command. */
    signal(SIGHUP, SIG_IGN);

    char *argv[32];
    int n = build_tmux_prefix(cfg, argv, 32);
    argv[n++] = (char *)"display-popup";
    if (cfg->client_tty && cfg->client_tty[0]) {
        argv[n++] = (char *)"-c";
        argv[n++] = (char *)cfg->client_tty;
    }
    argv[n++] = (char *)"-C";
    argv[n++] = (char *)";";
    argv[n++] = (char *)"display-popup";
    if (cfg->client_tty && cfg->client_tty[0]) {
        argv[n++] = (char *)"-c";
        argv[n++] = (char *)cfg->client_tty;
    }
    argv[n++] = (char *)"-E";
    argv[n++] = (char *)"-w";
    argv[n++] = (char *)"88%";
    argv[n++] = (char *)"-h";
    argv[n++] = (char *)"80%";
    argv[n++] = (char *)"-b";
    argv[n++] = (char *)"rounded";
    argv[n++] = (char *)"-S";
    argv[n++] = (char *)"fg=blue,bg=terminal";
    argv[n++] = (char *)"-s";
    argv[n++] = (char *)"fg=terminal,bg=terminal";
    argv[n++] = (char *)"-T";
    argv[n++] = (char *)"#[align=centre] SESSIONS ";
    argv[n++] = cmd.data;
    argv[n] = NULL;

    execvp(argv[0], argv);
    sb_free(&cmd);
    return false;
}

bool tmux_valid_session_name(const char *name, int max_len) {
    if (!name || !name[0]) return false;
    size_t len = strlen(name);
    if ((int)len > max_len) return false;
    if (!((name[0] >= 'a' && name[0] <= 'z') || (name[0] >= '0' && name[0] <= '9'))) return false;
    for (size_t i = 0; i < len; i++) {
        char c = name[i];
        bool ok = (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '-' || c == '_';
        if (!ok) return false;
    }
    return true;
}
