#ifndef TMUX_TUI_STRBUF_H
#define TMUX_TUI_STRBUF_H

#include <stddef.h>

typedef struct {
    char  *data;
    size_t len;
    size_t cap;
} StrBuf;

void sb_init(StrBuf *sb, size_t initial_cap);
void sb_free(StrBuf *sb);
void sb_clear(StrBuf *sb);
void sb_append(StrBuf *sb, const char *s, size_t n);
void sb_puts(StrBuf *sb, const char *s);
void sb_putc(StrBuf *sb, char c);
void sb_printf(StrBuf *sb, const char *fmt, ...) __attribute__((format(printf, 2, 3)));
void sb_repeat(StrBuf *sb, const char *s, int count);
void sb_move(StrBuf *sb, int row, int col);
void sb_reset(StrBuf *sb);

#endif /* TMUX_TUI_STRBUF_H */
