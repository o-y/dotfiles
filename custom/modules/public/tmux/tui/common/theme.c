#include "theme.h"
#include "term.h"

#include <ctype.h>
#include <math.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static int hex_val(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return 10 + (c - 'a');
    if (c >= 'A' && c <= 'F') return 10 + (c - 'A');
    return -1;
}

bool theme_parse_hex(const char *hex, Rgb *out) {
    if (!hex || !out) return false;
    if (*hex == '#') hex++;
    if (strlen(hex) != 6) return false;
    int v[6];
    for (int i = 0; i < 6; i++) {
        v[i] = hex_val(hex[i]);
        if (v[i] < 0) return false;
    }
    out->r = (uint8_t)((v[0] << 4) | v[1]);
    out->g = (uint8_t)((v[2] << 4) | v[3]);
    out->b = (uint8_t)((v[4] << 4) | v[5]);
    out->valid = true;
    return true;
}

static uint8_t parse_osc_chan(const char *s, size_t len) {
    unsigned int val = 0;
    for (size_t i = 0; i < len; i++) {
        int hv = hex_val(s[i]);
        if (hv < 0) return 0;
        val = (val << 4) | (unsigned int)hv;
    }
    if (len == 1) return (uint8_t)(val * 17);
    if (len == 2) return (uint8_t)val;
    if (len == 3) return (uint8_t)(val >> 4);
    return (uint8_t)(val >> 8);
}

static bool parse_osc_rgb(const char *rgb_str, Rgb *out) {
    if (strncmp(rgb_str, "rgb:", 4) != 0) return false;
    const char *p = rgb_str + 4;
    const char *s1 = strchr(p, '/');
    if (!s1) return false;
    const char *s2 = strchr(s1 + 1, '/');
    if (!s2) return false;
    const char *end = s2 + 1;
    while (*end && isxdigit((unsigned char)*end)) end++;
    if (s1 == p || s2 == s1 + 1 || end == s2 + 1) return false;

    out->r = parse_osc_chan(p, (size_t)(s1 - p));
    out->g = parse_osc_chan(s1 + 1, (size_t)(s2 - (s1 + 1)));
    out->b = parse_osc_chan(s2 + 1, (size_t)(end - (s2 + 1)));
    out->valid = true;
    return true;
}

static double linearize(uint8_t c) {
    double s = (double)c / 255.0;
    return (s <= 0.04045) ? (s / 12.92) : pow((s + 0.055) / 1.055, 2.4);
}

double theme_luminance(Rgb c) {
    return 0.2126 * linearize(c.r) + 0.7152 * linearize(c.g) + 0.0722 * linearize(c.b);
}

double theme_contrast_ratio(Rgb a, Rgb b) {
    double la = theme_luminance(a);
    double lb = theme_luminance(b);
    if (la < lb) { double tmp = la; la = lb; lb = tmp; }
    return (la + 0.05) / (lb + 0.05);
}

Rgb theme_mix(Rgb a, Rgb b, double ratio) {
    if (ratio < 0.0) ratio = 0.0;
    if (ratio > 1.0) ratio = 1.0;
    Rgb out;
    out.r = (uint8_t)(a.r + (b.r - a.r) * ratio + 0.5);
    out.g = (uint8_t)(a.g + (b.g - a.g) * ratio + 0.5);
    out.b = (uint8_t)(a.b + (b.b - a.b) * ratio + 0.5);
    out.valid = true;
    return out;
}

Rgb theme_contrast_fg(const Theme *t, Rgb bg_col) {
    Rgb dark_opt = t->is_dark ? t->bg : t->fg;
    Rgb light_opt = t->is_dark ? t->fg : t->bg;
    Rgb pure_black = { 0, 0, 0, true };
    Rgb pure_white = { 255, 255, 255, true };

    double c_dark  = theme_contrast_ratio(bg_col, dark_opt);
    double c_light = theme_contrast_ratio(bg_col, light_opt);
    if (c_dark >= c_light) {
        return (c_dark >= 5.5) ? dark_opt : pure_black;
    }
    return (c_light >= 5.5) ? light_opt : pure_white;
}

/* Guarantee a minimum contrast ratio for text colour against bg by pulling toward fg */
static Rgb ensure_contrast(Rgb text, Rgb bg, Rgb fg, double min_ratio) {
    if (theme_contrast_ratio(text, bg) >= min_ratio) return text;
    for (int step = 1; step <= 20; step++) {
        Rgb cand = theme_mix(text, fg, (double)step / 20.0);
        if (theme_contrast_ratio(cand, bg) >= min_ratio) return cand;
    }
    return fg;
}

void theme_build_from_rgb(Theme *t, Rgb bg, Rgb fg, const Rgb ansi_in[8]) {
    memset(t, 0, sizeof(*t));
    t->truecolor = bg.valid && fg.valid;
    t->bg = bg;
    t->fg = fg;
    t->is_dark = bg.valid ? (theme_luminance(bg) < 0.35) : true;

    /* Default sensible accents if terminal did not answer OSC 4 */
    static const Rgb def_dark[8] = {
        { 24,  28,  38, true },  /* 0 black */
        { 255, 110, 111, true }, /* 1 red */
        { 90,  170, 88, true },  /* 2 green */
        { 243, 245, 157, true }, /* 3 yellow */
        { 202, 170, 254, true }, /* 4 blue/accent */
        { 255, 146, 207, true }, /* 5 magenta */
        { 154, 230, 240, true }, /* 6 cyan */
        { 199, 199, 199, true }  /* 7 white */
    };
    static const Rgb def_light[8] = {
        { 30,  34,  44, true },
        { 185, 35,  45, true },
        { 22,  118, 52, true },
        { 148, 96,  8,  true },
        { 55,  82,  195, true },
        { 158, 45,  138, true },
        { 15,  118, 138, true },
        { 110, 115, 125, true }
    };

    for (int i = 0; i < 8; i++) {
        if (ansi_in && ansi_in[i].valid) {
            t->ansi[i] = ansi_in[i];
        } else {
            t->ansi[i] = t->is_dark ? def_dark[i] : def_light[i];
        }
    }

    if (!t->truecolor) return;

    Rgb black = { 0, 0, 0, true };
    t->surface_chip     = theme_mix(bg, fg, t->is_dark ? 0.11 : 0.09);
    t->surface_chip_dim = theme_mix(bg, fg, t->is_dark ? 0.065 : 0.055);
    t->surface_hover    = theme_mix(bg, fg, t->is_dark ? 0.14 : 0.11);
    t->surface_sel      = theme_mix(bg, t->ansi[4], t->is_dark ? 0.19 : 0.16);
    t->surface_menu     = theme_mix(bg, fg, t->is_dark ? 0.095 : 0.07);
    t->surface_well     = t->is_dark ? theme_mix(bg, black, 0.24) : theme_mix(bg, fg, 0.045);
    t->surface_pressed  = theme_mix(bg, t->ansi[4], t->is_dark ? 0.34 : 0.28);
    t->border_dim       = theme_mix(bg, fg, t->is_dark ? 0.27 : 0.25);

    t->fg_sub   = ensure_contrast(theme_mix(bg, fg, 0.80), bg, fg, 7.0);
    t->fg_muted = ensure_contrast(theme_mix(bg, fg, 0.58), bg, fg, 4.8);
}

static void probe_osc_colors(Rgb *bg, Rgb *fg, Rgb ansi[8]) {
    int fd = term_tty_fd();
    if (fd < 0) return;

    /* Query default bg (11), default fg (10), and ANSI slots 1..6 */
    static const char query[] =
        "\x1b]11;?\a\x1b]10;?\a"
        "\x1b]4;1;?\a\x1b]4;2;?\a\x1b]4;3;?\a"
        "\x1b]4;4;?\a\x1b]4;5;?\a\x1b]4;6;?\a";
    term_write_raw(query, sizeof(query) - 1);

    char buf[1024];
    size_t len = 0;
    int64_t deadline = term_now_ms() + 35;

    while (term_now_ms() < deadline && len < sizeof(buf) - 1) {
        int rem = (int)(deadline - term_now_ms());
        if (rem <= 0) break;
        struct pollfd pfd = { .fd = fd, .events = POLLIN, .revents = 0 };
        int rc = poll(&pfd, 1, rem > 10 ? 10 : rem);
        if (rc <= 0) {
            if (len > 0) break; /* terminal finished replying */
            continue;
        }
        ssize_t n = read(fd, buf + len, sizeof(buf) - 1 - len);
        if (n <= 0) break;
        len += (size_t)n;
        buf[len] = '\0';
        if (strstr(buf, "]4;6;rgb:")) break;
    }

    if (len == 0) return;

    const char *p = buf;
    while ((p = strstr(p, "\x1b]")) != NULL) {
        p += 2;
        if (strncmp(p, "11;", 3) == 0) {
            parse_osc_rgb(p + 3, bg);
        } else if (strncmp(p, "10;", 3) == 0) {
            parse_osc_rgb(p + 3, fg);
        } else if (strncmp(p, "4;", 2) == 0 && p[2] >= '0' && p[2] <= '7' && p[3] == ';') {
            int slot = p[2] - '0';
            parse_osc_rgb(p + 4, &ansi[slot]);
        }
    }
}

void theme_init(Theme *t, const char *fallback_bg_hex, const char *fallback_fg_hex, bool probe_osc) {
    Rgb bg = {0}, fg = {0};
    Rgb ansi[8];
    memset(ansi, 0, sizeof(ansi));

    if (probe_osc) {
        probe_osc_colors(&bg, &fg, ansi);
    }
    if (!bg.valid && fallback_bg_hex && fallback_bg_hex[0]) {
        theme_parse_hex(fallback_bg_hex, &bg);
    }
    if (!fg.valid && fallback_fg_hex && fallback_fg_hex[0]) {
        theme_parse_hex(fallback_fg_hex, &fg);
    }

    theme_build_from_rgb(t, bg, fg, ansi);
}

void theme_fg(StrBuf *sb, const Theme *t, Rgb c, int ansi_fallback) {
    if (t->truecolor && c.valid) {
        sb_printf(sb, "\x1b[38;2;%u;%u;%um", c.r, c.g, c.b);
    } else {
        sb_printf(sb, "\x1b[%dm", ansi_fallback);
    }
}

void theme_bg(StrBuf *sb, const Theme *t, Rgb c, int ansi_fallback) {
    if (t->truecolor && c.valid) {
        sb_printf(sb, "\x1b[48;2;%u;%u;%um", c.r, c.g, c.b);
    } else {
        sb_printf(sb, "\x1b[%dm", ansi_fallback);
    }
}

void theme_fg_default(StrBuf *sb) { sb_puts(sb, "\x1b[39m"); }
void theme_bg_default(StrBuf *sb) { sb_puts(sb, "\x1b[49m"); }
