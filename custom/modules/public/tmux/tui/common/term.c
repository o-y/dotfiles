#include "term.h"

#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>

static int            g_tty_fd = -1;
static bool           g_tty_owned = false;
static bool           g_active = false;
static bool           g_alt_screen = false;
static bool           g_mouse_on = false;
static struct termios g_orig_tio;
static volatile sig_atomic_t g_resized = 0;

/* Double-click state */
static int64_t g_last_click_ms = 0;
static int     g_last_click_x = -1;
static int     g_last_click_y = -1;

/* Small read-ahead ring for escape/OSC sequences */
static unsigned char g_inbuf[1024];
static size_t        g_inlen = 0;

static void on_sigwinch(int sig) {
    (void)sig;
    g_resized = 1;
}

static void on_fatal_sig(int sig) {
    term_shutdown();
    signal(sig, SIG_DFL);
    raise(sig);
}

int64_t term_now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

int term_tty_fd(void) {
    return g_tty_fd;
}

void term_write_raw(const char *data, size_t len) {
    int fd = (g_tty_fd >= 0) ? g_tty_fd : STDOUT_FILENO;
    size_t off = 0;
    while (off < len) {
        ssize_t n = write(fd, data + off, len - off);
        if (n < 0) {
            if (errno == EINTR) continue;
            break;
        }
        off += (size_t)n;
    }
}

bool term_init(bool alt_screen, bool enable_mouse) {
    if (g_active) return true;

    if (isatty(STDIN_FILENO)) {
        g_tty_fd = STDIN_FILENO;
        g_tty_owned = false;
    } else {
        g_tty_fd = open("/dev/tty", O_RDWR);
        if (g_tty_fd < 0) return false;
        g_tty_owned = true;
    }

    if (tcgetattr(g_tty_fd, &g_orig_tio) != 0) return false;

    struct termios raw = g_orig_tio;
    raw.c_iflag &= ~(unsigned long)(IGNBRK | BRKINT | PARMRK | ISTRIP | INLCR | IGNCR | ICRNL | IXON);
    raw.c_oflag &= ~(unsigned long)(OPOST);
    raw.c_lflag &= ~(unsigned long)(ECHO | ECHONL | ICANON | ISIG | IEXTEN);
    raw.c_cflag &= ~(unsigned long)(CSIZE | PARENB);
    raw.c_cflag |= CS8;
    raw.c_cc[VMIN] = 0;
    raw.c_cc[VTIME] = 0;

    if (tcsetattr(g_tty_fd, TCSAFLUSH, &raw) != 0) return false;

    g_active = true;
    g_alt_screen = alt_screen;
    g_mouse_on = enable_mouse;
    g_inlen = 0;

    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = on_sigwinch;
    sigaction(SIGWINCH, &sa, NULL);

    sa.sa_handler = on_fatal_sig;
    sigaction(SIGINT, &sa, NULL);
    sigaction(SIGTERM, &sa, NULL);
    sigaction(SIGHUP, &sa, NULL);
    atexit(term_shutdown);

    StrBuf init_seq;
    sb_init(&init_seq, 256);
    if (alt_screen) sb_puts(&init_seq, "\x1b[?1049h");
    sb_puts(&init_seq, "\x1b[?25l\x1b[2J\x1b[H");
    if (enable_mouse) {
        /* 1003 = any-event motion tracking (hover), 1006 = SGR extended coordinates */
        sb_puts(&init_seq, "\x1b[?1003h\x1b[?1006h");
    }
    term_write_raw(init_seq.data, init_seq.len);
    sb_free(&init_seq);
    return true;
}

void term_shutdown(void) {
    if (!g_active) return;
    g_active = false;

    const char *seq = g_mouse_on
        ? (g_alt_screen ? "\x1b[?1006l\x1b[?1003l\x1b[0m\x1b[?25h\x1b[?1049l"
                        : "\x1b[?1006l\x1b[?1003l\x1b[0m\x1b[?25h")
        : (g_alt_screen ? "\x1b[0m\x1b[?25h\x1b[?1049l"
                        : "\x1b[0m\x1b[?25h");
    term_write_raw(seq, strlen(seq));
    tcsetattr(g_tty_fd, TCSAFLUSH, &g_orig_tio);

    if (g_tty_owned && g_tty_fd >= 0) {
        close(g_tty_fd);
    }
    g_tty_fd = -1;
    g_tty_owned = false;
}

void term_get_size(int *cols, int *rows) {
    struct winsize ws;
    int fd = (g_tty_fd >= 0) ? g_tty_fd : STDOUT_FILENO;
    if (ioctl(fd, TIOCGWINSZ, &ws) == 0 && ws.ws_col > 0 && ws.ws_row > 0) {
        *cols = ws.ws_col;
        *rows = ws.ws_row;
        return;
    }
    *cols = 80;
    *rows = 24;
}

void term_flush_frame(const StrBuf *sb) {
    if (!sb || sb->len == 0) return;
    /* Wrap single-write flush in DEC 2026 synchronized output for zero tearing */
    static const char sync_on[]  = "\x1b[?2026h";
    static const char sync_off[] = "\x1b[?2026l";
    term_write_raw(sync_on, sizeof(sync_on) - 1);
    term_write_raw(sb->data, sb->len);
    term_write_raw(sync_off, sizeof(sync_off) - 1);
}

static void inbuf_consume(size_t n) {
    if (n >= g_inlen) {
        g_inlen = 0;
        return;
    }
    memmove(g_inbuf, g_inbuf + n, g_inlen - n);
    g_inlen -= n;
}

static int read_more_ex(int timeout_ms, int extra_fd, bool *extra_ready) {
    if (extra_ready) *extra_ready = false;
    if (g_inlen >= sizeof(g_inbuf) - 1) return 1;

    struct pollfd pfds[2];
    nfds_t nfds = 1;
    pfds[0].fd = (g_tty_fd >= 0) ? g_tty_fd : STDIN_FILENO;
    pfds[0].events = POLLIN;
    pfds[0].revents = 0;

    if (extra_fd >= 0) {
        pfds[1].fd = extra_fd;
        pfds[1].events = POLLIN;
        pfds[1].revents = 0;
        nfds = 2;
    }

    int rc = poll(pfds, nfds, timeout_ms);
    if (rc < 0) return (errno == EINTR) ? 0 : -1;
    if (rc == 0) return 0;

    if (nfds == 2 && (pfds[1].revents & POLLIN)) {
        if (extra_ready) *extra_ready = true;
    }

    if (pfds[0].revents & (POLLHUP | POLLERR | POLLNVAL)) return -1;
    if (!(pfds[0].revents & POLLIN)) return 0;

    ssize_t n = read(pfds[0].fd, g_inbuf + g_inlen, sizeof(g_inbuf) - 1 - g_inlen);
    if (n <= 0) return (n == 0) ? -1 : 0;
    g_inlen += (size_t)n;
    return (int)n;
}

static int read_more(int timeout_ms) {
    return read_more_ex(timeout_ms, -1, NULL);
}

bool term_parse_sgr_mouse(const char *seq, int *btn_code, int *mx, int *my, char *final_ch) {
    if (!seq || seq[0] != '<') return false;
    int b = 0, x = 0, y = 0;
    const char *p = seq + 1;
    if (*p < '0' || *p > '9') return false;
    while (*p >= '0' && *p <= '9') { b = b * 10 + (*p++ - '0'); }
    if (*p++ != ';') return false;
    if (*p < '0' || *p > '9') return false;
    while (*p >= '0' && *p <= '9') { x = x * 10 + (*p++ - '0'); }
    if (*p++ != ';') return false;
    if (*p < '0' || *p > '9') return false;
    while (*p >= '0' && *p <= '9') { y = y * 10 + (*p++ - '0'); }
    if (*p != 'M' && *p != 'm') return false;
    *btn_code = b;
    *mx = x;
    *my = y;
    *final_ch = *p;
    return true;
}

static void set_event_raw(InputEvent *ev, const unsigned char *src, size_t len) {
    if (len > sizeof(ev->raw)) len = sizeof(ev->raw);
    memcpy(ev->raw, src, len);
    ev->raw_len = (uint8_t)len;
}

static void format_tmux_mod_key(int mod, const char *base, char *dst, size_t dst_sz) {
    if (!base || !base[0]) { dst[0] = '\0'; return; }
    int bits = (mod > 1) ? (mod - 1) : 0;
    snprintf(dst, dst_sz, "%s%s%s%s",
             (bits & 4) ? "C-" : "",
             (bits & 2) ? "M-" : "",
             (bits & 1) ? "S-" : "",
             base);
}

static const char *csi_tilde_key_name(int code, KeyKind *out_kind) {
    switch (code) {
        case 1:  if (out_kind) *out_kind = KEY_HOME;   return "Home";
        case 3:  if (out_kind) *out_kind = KEY_DELETE; return "DC";
        case 4:  if (out_kind) *out_kind = KEY_END;    return "End";
        case 5:  if (out_kind) *out_kind = KEY_PGUP;   return "PPage";
        case 6:  if (out_kind) *out_kind = KEY_PGDN;   return "NPage";
        case 15: return "F5";
        case 17: return "F6";
        case 18: return "F7";
        case 19: return "F8";
        case 20: return "F9";
        case 21: return "F10";
        case 23: return "F11";
        case 24: return "F12";
        default: return NULL;
    }
}

static const char *csi_letter_key_name(char fin, KeyKind *out_kind) {
    switch (fin) {
        case 'A': if (out_kind) *out_kind = KEY_UP;    return "Up";
        case 'B': if (out_kind) *out_kind = KEY_DOWN;  return "Down";
        case 'C': if (out_kind) *out_kind = KEY_RIGHT; return "Right";
        case 'D': if (out_kind) *out_kind = KEY_LEFT;  return "Left";
        case 'H': if (out_kind) *out_kind = KEY_HOME;  return "Home";
        case 'F': if (out_kind) *out_kind = KEY_END;   return "End";
        case 'P': return "F1";
        case 'Q': return "F2";
        case 'R': return "F3";
        case 'S': return "F4";
        default:  return NULL;
    }
}

static bool decode_event(InputEvent *ev) {
    memset(ev, 0, sizeof(*ev));
    if (g_inlen == 0) return false;

    unsigned char c = g_inbuf[0];

    /* Escape / CSI / OSC sequence */
    if (c == 0x1b) {
        if (g_inlen == 1) {
            /* Brief peek to distinguish bare Esc from escape sequence */
            read_more(18);
        }
        if (g_inlen == 1) {
            set_event_raw(ev, g_inbuf, 1);
            inbuf_consume(1);
            ev->type = EV_KEY;
            ev->key = KEY_ESC;
            snprintf(ev->tmux_key, sizeof(ev->tmux_key), "Escape");
            return true;
        }
        /* Skip stray OSC responses if any arrived late */
        if (g_inbuf[1] == ']') {
            size_t i = 2;
            while (i < g_inlen) {
                if (g_inbuf[i] == '\a') { inbuf_consume(i + 1); return false; }
                if (g_inbuf[i] == 0x1b && i + 1 < g_inlen && g_inbuf[i + 1] == '\\') {
                    inbuf_consume(i + 2);
                    return false;
                }
                i++;
            }
            if (read_more(10) <= 0) { inbuf_consume(g_inlen); return false; }
            return decode_event(ev);
        }
        /* SS3 sequences (\eOA .. \eOS) */
        if (g_inbuf[1] == 'O' && g_inlen >= 3) {
            unsigned char k = g_inbuf[2];
            set_event_raw(ev, g_inbuf, 3);
            inbuf_consume(3);
            ev->type = EV_KEY;
            KeyKind kk = KEY_OTHER;
            const char *name = csi_letter_key_name((char)k, &kk);
            if (!name) return false;
            ev->key = kk;
            snprintf(ev->tmux_key, sizeof(ev->tmux_key), "%s", name);
            return true;
        }
        /* CSI sequences (\e[...) */
        if (g_inbuf[1] == '[') {
            /* Find final byte in 0x40..0x7E */
            size_t end = 2;
            while (end < g_inlen && !(g_inbuf[end] >= 0x40 && g_inbuf[end] <= 0x7e)) {
                end++;
            }
            if (end >= g_inlen) {
                if (read_more(15) > 0) {
                    while (end < g_inlen && !(g_inbuf[end] >= 0x40 && g_inbuf[end] <= 0x7e)) end++;
                }
            }
            if (end >= g_inlen) {
                inbuf_consume(g_inlen);
                return false;
            }

            char body[64];
            size_t blen = end - 2 + 1;
            if (blen >= sizeof(body)) blen = sizeof(body) - 1;
            memcpy(body, g_inbuf + 2, blen);
            body[blen] = '\0';
            set_event_raw(ev, g_inbuf, end + 1);
            inbuf_consume(end + 1);

            /* SGR mouse: \e[<btn;x;yM or m */
            if (body[0] == '<') {
                int b = 0, mx = 0, my = 0;
                char fin = 0;
                if (!term_parse_sgr_mouse(body, &b, &mx, &my, &fin)) return false;

                ev->type = EV_MOUSE;
                ev->mx = mx;
                ev->my = my;

                if (b & 64) {
                    ev->button = ((b & 3) == 0) ? MOUSE_WHEEL_UP : MOUSE_WHEEL_DOWN;
                    ev->mouse_act = MOUSE_ACT_DOWN;
                    return true;
                }
                bool is_motion = (b & 32) != 0;
                int low = b & 3;
                if (is_motion) {
                    ev->mouse_act = MOUSE_ACT_MOVE;
                    ev->button = (low == 0) ? MOUSE_LEFT : (low == 2) ? MOUSE_RIGHT : MOUSE_NONE;
                    return true;
                }
                ev->button = (low == 0) ? MOUSE_LEFT : (low == 1) ? MOUSE_MIDDLE : (low == 2) ? MOUSE_RIGHT : MOUSE_NONE;
                ev->mouse_act = (fin == 'M') ? MOUSE_ACT_DOWN : MOUSE_ACT_UP;

                if (ev->button == MOUSE_LEFT && ev->mouse_act == MOUSE_ACT_DOWN) {
                    int64_t now = term_now_ms();
                    if (now - g_last_click_ms <= 360 && mx == g_last_click_x && my == g_last_click_y) {
                        ev->double_click = true;
                        g_last_click_ms = 0;
                    } else {
                        g_last_click_ms = now;
                        g_last_click_x = mx;
                        g_last_click_y = my;
                    }
                }
                return true;
            }

            ev->type = EV_KEY;
            if (strcmp(body, "Z") == 0) {
                ev->key = KEY_BACKTAB;
                snprintf(ev->tmux_key, sizeof(ev->tmux_key), "BTab");
                return true;
            }
            /* Unmodified single-letter CSI (A/B/C/D/H/F/P/Q/R/S) */
            if (blen == 1) {
                KeyKind kk = KEY_OTHER;
                const char *name = csi_letter_key_name(body[0], &kk);
                if (name) {
                    ev->key = kk;
                    snprintf(ev->tmux_key, sizeof(ev->tmux_key), "%s", name);
                    return true;
                }
            }
            /* Modified CSI letter: \e[1;<mod><fin> (e.g. 1;5D = C-Left, 1;5C = C-Right) */
            int p1 = 0, p2 = 0;
            char fin = 0;
            if (sscanf(body, "%d;%d%c", &p1, &p2, &fin) == 3 && body[blen - 1] == fin) {
                if (fin == '~') {
                    const char *base = csi_tilde_key_name(p1, NULL);
                    if (base) {
                        ev->key = KEY_OTHER;
                        format_tmux_mod_key(p2, base, ev->tmux_key, sizeof(ev->tmux_key));
                        return true;
                    }
                } else {
                    const char *base = csi_letter_key_name(fin, NULL);
                    if (base) {
                        ev->key = KEY_OTHER;
                        format_tmux_mod_key(p2, base, ev->tmux_key, sizeof(ev->tmux_key));
                        return true;
                    }
                }
            }
            /* Unmodified tilde CSI: \e[<code>~ (e.g. 3~ = DC, 5~ = PPage, 24~ = F12) */
            if (sscanf(body, "%d%c", &p1, &fin) == 2 && fin == '~' && body[blen - 1] == '~') {
                KeyKind kk = KEY_OTHER;
                const char *base = csi_tilde_key_name(p1, &kk);
                if (base) {
                    ev->key = kk;
                    snprintf(ev->tmux_key, sizeof(ev->tmux_key), "%s", base);
                    return true;
                }
            }
            /* Unknown CSI: still preserve raw bytes as KEY_OTHER for transparent forwarding */
            ev->key = KEY_OTHER;
            return true;
        }

        /* Alt+key (\e<byte>) -> preserve as KEY_OTHER with M-<key> and exact raw bytes */
        unsigned char alt = g_inbuf[1];
        set_event_raw(ev, g_inbuf, 2);
        inbuf_consume(2);
        ev->type = EV_KEY;
        ev->key = KEY_OTHER;
        if (alt == 0x7f || alt == 0x08) {
            snprintf(ev->tmux_key, sizeof(ev->tmux_key), "M-BSpace");
        } else if (alt >= 0x20 && alt < 0x7f) {
            snprintf(ev->tmux_key, sizeof(ev->tmux_key), "M-%c", (char)alt);
        }
        return true;
    }

    set_event_raw(ev, g_inbuf, 1);
    inbuf_consume(1);
    ev->type = EV_KEY;

    if (c == '\r' || c == '\n') {
        ev->key = KEY_ENTER;
        snprintf(ev->tmux_key, sizeof(ev->tmux_key), "Enter");
        return true;
    }
    if (c == '\t') {
        ev->key = KEY_TAB;
        snprintf(ev->tmux_key, sizeof(ev->tmux_key), "Tab");
        return true;
    }
    if (c == 0x7f || c == 0x08) {
        ev->key = KEY_BACKSPACE;
        snprintf(ev->tmux_key, sizeof(ev->tmux_key), "BSpace");
        return true;
    }
    if (c >= 1 && c <= 26) {
        ev->key = KEY_CTRL;
        ev->ch = (char)('a' + (c - 1));
        snprintf(ev->tmux_key, sizeof(ev->tmux_key), "C-%c", ev->ch);
        return true;
    }
    if (c >= 0x20 && c < 0x7f) {
        ev->key = KEY_CHAR;
        ev->ch = (char)c;
        ev->utf8[0] = (char)c;
        ev->utf8[1] = '\0';
        ev->tmux_key[0] = (char)c;
        ev->tmux_key[1] = '\0';
        return true;
    }

    /* Multi-byte UTF-8 */
    if (c >= 0xc0) {
        size_t need = (c >= 0xf0) ? 3 : (c >= 0xe0) ? 2 : 1;
        if (g_inlen < need) read_more(10);
        if (g_inlen >= need) {
            ev->key = KEY_CHAR;
            ev->utf8[0] = (char)c;
            memcpy(ev->utf8 + 1, g_inbuf, need);
            ev->utf8[1 + need] = '\0';
            ev->raw[0] = c;
            memcpy(ev->raw + 1, g_inbuf, need);
            ev->raw_len = (uint8_t)(1 + need);
            snprintf(ev->tmux_key, sizeof(ev->tmux_key), "%s", ev->utf8);
            inbuf_consume(need);
            return true;
        }
    }
    return false;
}

bool term_poll_event_ex(int timeout_ms, InputEvent *ev, int extra_fd, bool *extra_ready) {
    if (extra_ready) *extra_ready = false;

    if (g_resized) {
        g_resized = 0;
        memset(ev, 0, sizeof(*ev));
        ev->type = EV_RESIZE;
        return true;
    }

    if (g_inlen > 0) {
        if (decode_event(ev)) return true;
    }

    int rc = read_more_ex(timeout_ms, extra_fd, extra_ready);
    if (g_resized) {
        g_resized = 0;
        memset(ev, 0, sizeof(*ev));
        ev->type = EV_RESIZE;
        return true;
    }
    if (rc < 0) {
        memset(ev, 0, sizeof(*ev));
        ev->type = EV_EOF;
        return true;
    }
    if (rc == 0 && g_inlen == 0) {
        memset(ev, 0, sizeof(*ev));
        ev->type = EV_NONE;
        return false;
    }
    while (g_inlen > 0) {
        if (decode_event(ev)) return true;
    }
    memset(ev, 0, sizeof(*ev));
    ev->type = EV_NONE;
    return false;
}

bool term_poll_event(int timeout_ms, InputEvent *ev) {
    return term_poll_event_ex(timeout_ms, ev, -1, NULL);
}

/* --- UTF-8 & ANSI width helpers --- */

static uint32_t utf8_next(const char **p) {
    const unsigned char *s = (const unsigned char *)(*p);
    if (*s == 0) return 0;
    if (*s < 0x80) { *p += 1; return *s; }
    uint32_t cp = 0;
    int extra = 0;
    if ((*s & 0xe0) == 0xc0)      { cp = *s & 0x1f; extra = 1; }
    else if ((*s & 0xf0) == 0xe0) { cp = *s & 0x0f; extra = 2; }
    else if ((*s & 0xf8) == 0xf0) { cp = *s & 0x07; extra = 3; }
    else { *p += 1; return 0xfffd; }

    *p += 1;
    for (int i = 0; i < extra; i++) {
        if (((unsigned char)**p & 0xc0) != 0x80) return 0xfffd;
        cp = (cp << 6) | ((unsigned char)**p & 0x3f);
        *p += 1;
    }
    return cp;
}

static int cp_width(uint32_t cp) {
    if (cp == 0) return 0;
    if (cp < 0x20 || (cp >= 0x7f && cp < 0xa0)) return 0;
    /* Combining marks */
    if ((cp >= 0x0300 && cp <= 0x036f) || (cp >= 0x1ab0 && cp <= 0x1aff) ||
        (cp >= 0x20d0 && cp <= 0x20ff) || (cp >= 0xfe00 && cp <= 0xfe0f)) {
        return 0;
    }
    /* CJK & fullwidth emoji */
    if ((cp >= 0x1100 && cp <= 0x115f) ||
        (cp >= 0x2e80 && cp <= 0xa4cf) ||
        (cp >= 0xac00 && cp <= 0xd7a3) ||
        (cp >= 0xf900 && cp <= 0xfaff) ||
        (cp >= 0xfe10 && cp <= 0xfe6f) ||
        (cp >= 0xff01 && cp <= 0xff60) ||
        (cp >= 0x1f300 && cp <= 0x1faff)) {
        return 2;
    }
    /* Powerline, box drawing, Nerd Font PUA -> 1 cell (terminals expand PUA into trailing space) */
    return 1;
}

int utf8_str_width(const char *s) {
    if (!s) return 0;
    int w = 0;
    const char *p = s;
    while (*p) {
        if (*p == '\x1b' && p[1] == '[') {
            p += 2;
            while (*p && !(*p >= 0x40 && *p <= 0x7e)) p++;
            if (*p) p++;
            continue;
        }
        uint32_t cp = utf8_next(&p);
        w += cp_width(cp);
    }
    return w;
}

void utf8_truncate(const char *src, int max_cols, char *dst, size_t dst_sz) {
    if (!dst || dst_sz == 0) return;
    dst[0] = '\0';
    if (!src || max_cols <= 0) return;

    int total = utf8_str_width(src);
    if (total <= max_cols) {
        snprintf(dst, dst_sz, "%s", src);
        return;
    }

    int budget = (max_cols > 1) ? max_cols - 1 : max_cols;
    int used = 0;
    size_t out_len = 0;
    const char *p = src;
    while (*p) {
        const char *prev = p;
        uint32_t cp = utf8_next(&p);
        int cw = cp_width(cp);
        if (used + cw > budget) break;
        size_t clen = (size_t)(p - prev);
        if (out_len + clen + 4 >= dst_sz) break;
        memcpy(dst + out_len, prev, clen);
        out_len += clen;
        used += cw;
    }
    if (max_cols > 1 && out_len + 4 <= dst_sz) {
        memcpy(dst + out_len, "\xe2\x80\xa6", 3); /* … */
        out_len += 3;
    }
    dst[out_len] = '\0';
}

void ansi_clip_line(const char *src, int max_cols, const char *reapply_bg, StrBuf *out) {
    if (!src || max_cols <= 0) return;
    int cols = 0;
    const char *p = src;
    while (*p && cols < max_cols) {
        if (*p == '\x1b') {
            if (p[1] == '[') {
                const char *start = p;
                p += 2;
                while (*p && !(*p >= 0x40 && *p <= 0x7e)) p++;
                if (*p) {
                    char fin = *p++;
                    /* Only preserve SGR ('m') styling; strip cursor/erase controls */
                    if (fin == 'm') {
                        size_t seq_len = (size_t)(p - start);
                        sb_append(out, start, seq_len);
                        /* Reapply recessed well bg after SGR reset (\e[m, \e[0m, \e[49m) */
                        if (reapply_bg && reapply_bg[0]) {
                            bool is_reset = (seq_len == 3) || /* \e[m */
                                            (seq_len == 4 && start[2] == '0') || /* \e[0m */
                                            (seq_len == 5 && start[2] == '4' && start[3] == '9');
                            if (is_reset) sb_puts(out, reapply_bg);
                        }
                    }
                }
                continue;
            }
            if (p[1] == ']') {
                p += 2;
                while (*p && *p != '\a' && !(*p == '\x1b' && p[1] == '\\')) p++;
                if (*p == '\a') p++;
                else if (*p == '\x1b' && p[1] == '\\') p += 2;
                continue;
            }
            p++;
            continue;
        }
        if (*p == '\r' || *p == '\n') break;
        if (*p == '\t') {
            int spaces = 4 - (cols % 4);
            if (cols + spaces > max_cols) spaces = max_cols - cols;
            sb_repeat(out, " ", spaces);
            cols += spaces;
            p++;
            continue;
        }
        const char *prev = p;
        uint32_t cp = utf8_next(&p);
        int cw = cp_width(cp);
        if (cw == 0 && cp < 0x20) continue;
        if (cols + cw > max_cols) break;
        sb_append(out, prev, (size_t)(p - prev));
        cols += cw;
    }
}
