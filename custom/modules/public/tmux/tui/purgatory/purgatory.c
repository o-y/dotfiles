#include "purgatory.h"
#include "../common/strbuf.h"

#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static volatile sig_atomic_t g_wakeup = 0;

static void on_wakeup(int sig) {
    (void)sig;
    g_wakeup = 1;
}

static bool run_tmux(const TmuxCfg *cfg, char *const extra[], int n_extra, StrBuf *out) {
    char *argv[24];
    int n = 0;
    argv[n++] = (char *)((cfg->tmux_bin && cfg->tmux_bin[0]) ? cfg->tmux_bin : "tmux");
    if (cfg->socket && cfg->socket[0]) {
        argv[n++] = (char *)"-L";
        argv[n++] = (char *)cfg->socket;
    }
    for (int i = 0; i < n_extra && n < 22; i++) {
        argv[n++] = extra[i];
    }
    argv[n] = NULL;

    int pipefd[2] = { -1, -1 };
    if (out && pipe(pipefd) != 0) return false;

    pid_t pid = fork();
    if (pid < 0) {
        if (pipefd[0] >= 0) { close(pipefd[0]); close(pipefd[1]); }
        return false;
    }
    if (pid == 0) {
        int devnull = open("/dev/null", O_RDWR);
        if (devnull >= 0) {
            dup2(devnull, STDIN_FILENO);
            if (!out) dup2(devnull, STDOUT_FILENO);
            dup2(devnull, STDERR_FILENO);
            if (devnull > 2) close(devnull);
        }
        if (out) {
            close(pipefd[0]);
            dup2(pipefd[1], STDOUT_FILENO);
            close(pipefd[1]);
        }
        execvp(argv[0], argv);
        _exit(127);
    }

    if (out) {
        close(pipefd[1]);
        char buf[512];
        ssize_t r;
        while ((r = read(pipefd[0], buf, sizeof(buf))) > 0) {
            sb_append(out, buf, (size_t)r);
        }
        close(pipefd[0]);
    }
    int st = 0;
    while (waitpid(pid, &st, 0) < 0 && errno == EINTR) {}
    return WIFEXITED(st) && WEXITSTATUS(st) == 0;
}

static void query_opt(const TmuxCfg *cfg, const char *opt, char *out, size_t out_sz) {
    out[0] = '\0';
    StrBuf sb;
    sb_init(&sb, 64);
    char *args[] = { (char *)"show-options", (char *)"-gqv", (char *)opt };
    if (run_tmux(cfg, args, 3, &sb) && sb.len > 0) {
        size_t n = sb.len;
        while (n > 0 && (sb.data[n - 1] == '\n' || sb.data[n - 1] == '\r')) n--;
        if (n >= out_sz) n = out_sz - 1;
        memcpy(out, sb.data, n);
        out[n] = '\0';
    }
    sb_free(&sb);
}

/* Performs one reap sweep across `__purgatory` windows and detached ephemeral sessions.
 * Returns the earliest upcoming expiry epoch (> 0) if any purgatory items remain,
 * or 0 if purgatory is now completely empty (or tmux server exited). */
static int64_t reap_pass(const TmuxCfg *cfg, int ttl_secs) {
    int64_t now = (int64_t)time(NULL);
    int64_t next_exp = 0;

    /* 1. Reap expired windows (stashed panes & tabs) inside `__purgatory` */
    StrBuf wout;
    sb_init(&wout, 512);
    char *wargs[] = {
        (char *)"list-windows", (char *)"-t", (char *)"=__purgatory",
        (char *)"-F", (char *)"#{window_id}\t#{@purgatory_expires_at}\t#{@purgatory_closed_at}"
    };
    if (run_tmux(cfg, wargs, 5, &wout) && wout.len > 0) {
        char *p = wout.data;
        while (*p) {
            char *nl = strchr(p, '\n');
            if (nl) *nl = '\0';
            if (*p) {
                char *t1 = strchr(p, '\t');
                char *t2 = t1 ? strchr(t1 + 1, '\t') : NULL;
                if (t1) *t1 = '\0';
                if (t2) *t2 = '\0';
                const char *wid = p;
                int64_t exp = (t1 && t1[1]) ? (int64_t)strtoll(t1 + 1, NULL, 10) : 0;
                int64_t closed = (t2 && t2[1]) ? (int64_t)strtoll(t2 + 1, NULL, 10) : 0;
                if (exp <= 0 && closed > 0) exp = closed + ttl_secs;

                if (exp > 0 && now >= exp) {
                    char *kargs[] = { (char *)"kill-window", (char *)"-t", (char *)wid };
                    run_tmux(cfg, kargs, 3, NULL);
                } else if (exp > 0) {
                    if (next_exp == 0 || exp < next_exp) next_exp = exp;
                }
            }
            if (!nl) break;
            p = nl + 1;
        }
    }
    sb_free(&wout);

    /* 2. Reap expired detached sessions explicitly placed in 60s Purgatory
     * (via Ctrl+W on last ephemeral pane or Ctrl+Q on any session).
     * Sessions detached via Cmd+W/Ctrl+D have NO @purgatory_expires_at and
     * remain in the 5-slot LRU grace pool untouched by this timed reaper. */
    StrBuf sout;
    sb_init(&sout, 1024);
    char *sargs[] = {
        (char *)"list-sessions", (char *)"-F",
        (char *)"#{session_name}\t#{@session_kind}\t#{session_attached}\t#{@purgatory_expires_at}"
    };
    if (!run_tmux(cfg, sargs, 3, &sout)) {
        sb_free(&sout);
        return 0; /* tmux server gone */
    }

    const char *primary = (cfg->primary && cfg->primary[0]) ? cfg->primary : "home";
    char *p = sout.data;
    while (*p) {
        char *nl = strchr(p, '\n');
        if (nl) *nl = '\0';
        if (*p) {
            char *t1 = strchr(p, '\t');
            char *t2 = t1 ? strchr(t1 + 1, '\t') : NULL;
            char *t3 = t2 ? strchr(t2 + 1, '\t') : NULL;
            if (t1) *t1 = '\0';
            if (t2) *t2 = '\0';
            if (t3) *t3 = '\0';
            const char *name = p;
            const char *kind = (t1 && t1[1]) ? (t1 + 1) : "";
            int attached = (t2 && t2[1]) ? (int)strtol(t2 + 1, NULL, 10) : 0;
            int64_t exp  = (t3 && t3[1]) ? (int64_t)strtoll(t3 + 1, NULL, 10) : 0;

            /* Primary session (`home`) is never reaped by Purgatory */
            if (strcmp(kind, "primary") == 0 || strcmp(name, primary) == 0) {
                if (!nl) break;
                p = nl + 1;
                continue;
            }

            if (attached == 0 && exp > 0) {
                if (now >= exp) {
                    char target[80];
                    snprintf(target, sizeof(target), "=%s", name);
                    char *kargs[] = { (char *)"kill-session", (char *)"-t", target };
                    run_tmux(cfg, kargs, 3, NULL);
                } else {
                    if (next_exp == 0 || exp < next_exp) next_exp = exp;
                }
            }
        }
        if (!nl) break;
        p = nl + 1;
    }
    sb_free(&sout);
    return next_exp;
}

static void reaper_daemon_loop(const TmuxCfg *cfg, int ttl_secs) {
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = on_wakeup;
    sigaction(SIGUSR1, &sa, NULL);

    char my_pid_s[32];
    snprintf(my_pid_s, sizeof(my_pid_s), "%ld", (long)getpid());
    char *reg[] = { (char *)"set-option", (char *)"-gq", (char *)"@purgatory_reaper_pid", my_pid_s };
    run_tmux(cfg, reg, 4, NULL);

    for (;;) {
        g_wakeup = 0;
        int64_t next_exp = reap_pass(cfg, ttl_secs);
        if (next_exp <= 0) break;

        int64_t now = (int64_t)time(NULL);
        int64_t wait_s = next_exp - now;
        if (wait_s < 1) wait_s = 1;
        if (wait_s > 60) wait_s = 60;

        struct timespec ts;
        ts.tv_sec = (time_t)wait_s;
        ts.tv_nsec = 150000000L; /* +150ms margin past integer second boundary */
        while (nanosleep(&ts, &ts) == -1 && errno == EINTR) {
            if (g_wakeup) break;
        }
    }

    char cur_pid_s[32];
    query_opt(cfg, "@purgatory_reaper_pid", cur_pid_s, sizeof(cur_pid_s));
    if (strcmp(cur_pid_s, my_pid_s) == 0) {
        char *clr[] = { (char *)"set-option", (char *)"-gq", (char *)"@purgatory_reaper_pid", (char *)"" };
        run_tmux(cfg, clr, 4, NULL);
    }
}

int purgatory_reap_run(const TmuxCfg *cfg, int ttl_secs, bool once_only) {
    if (!cfg) return 1;
    if (ttl_secs <= 0) ttl_secs = 60;

    if (once_only) {
        reap_pass(cfg, ttl_secs);
        return 0;
    }

    /* If a reaper daemon is already alive for this tmux server, just wake it */
    char pid_s[32];
    query_opt(cfg, "@purgatory_reaper_pid", pid_s, sizeof(pid_s));
    pid_t pid = (pid_t)strtol(pid_s, NULL, 10);
    if (pid > 1 && kill(pid, 0) == 0) {
        kill(pid, SIGUSR1);
        return 0;
    }

    /* Double-fork singleton daemon so caller returns in <1ms and zero zombies remain */
    pid_t f1 = fork();
    if (f1 < 0) return 1;
    if (f1 > 0) {
        int st = 0;
        waitpid(f1, &st, 0);
        return 0;
    }
    setsid();
    pid_t f2 = fork();
    if (f2 != 0) _exit(0);

    int devnull = open("/dev/null", O_RDWR);
    if (devnull >= 0) {
        dup2(devnull, STDIN_FILENO);
        dup2(devnull, STDOUT_FILENO);
        dup2(devnull, STDERR_FILENO);
        if (devnull > 2) close(devnull);
    }

    reaper_daemon_loop(cfg, ttl_secs);
    _exit(0);
}
