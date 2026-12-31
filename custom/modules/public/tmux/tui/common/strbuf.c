#include "strbuf.h"

#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void sb_grow(StrBuf *sb, size_t extra) {
    if (sb->len + extra + 1 <= sb->cap) return;
    size_t new_cap = sb->cap ? sb->cap * 2 : 1024;
    while (new_cap < sb->len + extra + 1) new_cap *= 2;
    char *p = realloc(sb->data, new_cap);
    if (!p) abort();
    sb->data = p;
    sb->cap = new_cap;
}

void sb_init(StrBuf *sb, size_t initial_cap) {
    sb->data = NULL;
    sb->len = 0;
    sb->cap = 0;
    sb_grow(sb, initial_cap ? initial_cap : 4096);
    sb->data[0] = '\0';
}

void sb_free(StrBuf *sb) {
    free(sb->data);
    sb->data = NULL;
    sb->len = 0;
    sb->cap = 0;
}

void sb_clear(StrBuf *sb) {
    sb->len = 0;
    if (sb->data) sb->data[0] = '\0';
}

void sb_append(StrBuf *sb, const char *s, size_t n) {
    if (!s || n == 0) return;
    sb_grow(sb, n);
    memcpy(sb->data + sb->len, s, n);
    sb->len += n;
    sb->data[sb->len] = '\0';
}

void sb_puts(StrBuf *sb, const char *s) {
    if (!s) return;
    sb_append(sb, s, strlen(s));
}

void sb_putc(StrBuf *sb, char c) {
    sb_grow(sb, 1);
    sb->data[sb->len++] = c;
    sb->data[sb->len] = '\0';
}

void sb_printf(StrBuf *sb, const char *fmt, ...) {
    va_list ap, ap2;
    va_start(ap, fmt);
    va_copy(ap2, ap);
    int needed = vsnprintf(NULL, 0, fmt, ap);
    va_end(ap);
    if (needed > 0) {
        sb_grow(sb, (size_t)needed);
        vsnprintf(sb->data + sb->len, (size_t)needed + 1, fmt, ap2);
        sb->len += (size_t)needed;
    }
    va_end(ap2);
}

void sb_repeat(StrBuf *sb, const char *s, int count) {
    if (!s || count <= 0) return;
    size_t slen = strlen(s);
    if (slen == 0) return;
    sb_grow(sb, slen * (size_t)count);
    for (int i = 0; i < count; i++) {
        memcpy(sb->data + sb->len, s, slen);
        sb->len += slen;
    }
    sb->data[sb->len] = '\0';
}

void sb_move(StrBuf *sb, int row, int col) {
    if (row < 1) row = 1;
    if (col < 1) col = 1;
    sb_printf(sb, "\x1b[%d;%dH", row, col);
}

void sb_reset(StrBuf *sb) {
    sb_puts(sb, "\x1b[0m");
}
