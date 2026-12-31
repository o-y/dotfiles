#ifndef TMUX_TUI_TERM_H
#define TMUX_TUI_TERM_H

#include "strbuf.h"
#include <stdbool.h>
#include <stdint.h>

typedef enum {
    EV_NONE = 0,
    EV_RESIZE,
    EV_KEY,
    EV_MOUSE,
    EV_EOF
} EventType;

typedef enum {
    KEY_NONE = 0,
    KEY_CHAR,
    KEY_ENTER,
    KEY_ESC,
    KEY_TAB,
    KEY_BACKTAB,
    KEY_BACKSPACE,
    KEY_DELETE,
    KEY_UP,
    KEY_DOWN,
    KEY_LEFT,
    KEY_RIGHT,
    KEY_HOME,
    KEY_END,
    KEY_PGUP,
    KEY_PGDN,
    KEY_CTRL,
    KEY_OTHER
} KeyKind;

typedef enum {
    MOUSE_NONE = 0,
    MOUSE_LEFT,
    MOUSE_MIDDLE,
    MOUSE_RIGHT,
    MOUSE_WHEEL_UP,
    MOUSE_WHEEL_DOWN
} MouseButton;

typedef enum {
    MOUSE_ACT_NONE = 0,
    MOUSE_ACT_DOWN,
    MOUSE_ACT_UP,
    MOUSE_ACT_MOVE
} MouseAction;

typedef struct {
    EventType   type;
    KeyKind     key;
    char        ch;           /* ASCII char for KEY_CHAR or 'a'-'z' for KEY_CTRL */
    char        utf8[8];      /* UTF-8 bytes for KEY_CHAR */
    char        tmux_key[24]; /* Canonical tmux key name (e.g. "C-t", "C-Left", "F12", "M-b") */
    uint8_t     raw[16];      /* Exact original terminal bytes for transparent forwarding */
    uint8_t     raw_len;
    int         mx;           /* 1-based column */
    int         my;           /* 1-based row */
    MouseButton button;
    MouseAction mouse_act;
    bool        double_click;
} InputEvent;

bool     term_init(bool alt_screen, bool enable_mouse);
void     term_shutdown(void);
void     term_get_size(int *cols, int *rows);
void     term_flush_frame(const StrBuf *sb);
void     term_write_raw(const char *data, size_t len);
int64_t  term_now_ms(void);
int      term_tty_fd(void);

/* Polls for next input event up to timeout_ms (-1 = block). Returns true if event filled. */
bool     term_poll_event(int timeout_ms, InputEvent *ev);

/* Polls for input OR readability on an auxiliary fd (e.g. IPC socket).
 * Sets *extra_ready = true when extra_fd is readable. Returns true if an InputEvent was filled. */
bool     term_poll_event_ex(int timeout_ms, InputEvent *ev, int extra_fd, bool *extra_ready);

/* Pure parsers exposed for unit testing */
bool     term_parse_sgr_mouse(const char *seq, int *btn_code, int *mx, int *my, char *final_ch);

/* UTF-8 & ANSI display helpers */
int      utf8_str_width(const char *s);
void     utf8_truncate(const char *src, int max_cols, char *dst, size_t dst_sz);
void     ansi_clip_line(const char *src, int max_cols, const char *reapply_bg, StrBuf *out);

#endif /* TMUX_TUI_TERM_H */
