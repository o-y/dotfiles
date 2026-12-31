#include "scene.h"

#include <math.h>
#include <stdlib.h>
#include <string.h>

/*
 * Citadel of the High Peaks — Silverpoint Braille landscape.
 *
 * Authored in a 390x225 design space and mapped onto the canvas with a single
 * uniform scale so towers stay razor-straight and proportions never stretch.
 * The castle sits nestled beneath taller sweeping alpine peaks with generous
 * open sky above; distant ranges, sky, mist, clouds, and pine valleys extend
 * procedurally to fill arbitrarily wide terminals.
 */

#ifndef M_PI
#define M_PI 3.14159265358979323846
#endif

#define DESIGN_W 390.0
#define DESIGN_H 225.0
#define FIT_W    352.0 /* core citadel + viaduct + eastern ridge fitted into free area */

typedef struct {
    uint8_t *px;
    int      W, H;
    double   ox, oy, s; /* design -> canvas: x = ox + dx * s, y = oy + dy * s */
    double   t;         /* seconds */
    bool     day;
    int      halo;      /* > 0: plot() clears a (2*halo+1)^2 square instead of inking */
} Ctx;

/* ---------------------------------------------------------------------------
 * Maths helpers
 * ------------------------------------------------------------------------- */

static double fract(double v) { return v - floor(v); }

static double hash2(double x, double y) {
    return fract(sin(x * 127.1 + y * 311.7) * 43758.5453123);
}

static double noise1(double x) {
    double i = floor(x), f = x - i;
    double u = f * f * (3.0 - 2.0 * f);
    return hash2(i, 1.0) * (1.0 - u) + hash2(i + 1.0, 1.0) * u;
}

static double smoothstep(double e0, double e1, double x) {
    double k = (x - e0) / (e1 - e0);
    if (k < 0.0) k = 0.0;
    if (k > 1.0) k = 1.0;
    return k * k * (3.0 - 2.0 * k);
}

static double gauss(double x, double c, double w) {
    double d = (x - c) / w;
    return exp(-d * d);
}

static int iround(double v) { return (int)lround(v); }
static int DX(const Ctx *c, double v) { return iround(c->ox + v * c->s); }
static int DY(const Ctx *c, double v) { return iround(c->oy + v * c->s); }

static int SZ(const Ctx *c, double v, int min) {
    int r = iround(v * c->s);
    return r < min ? min : r;
}

/* ---------------------------------------------------------------------------
 * Raster primitives
 * ------------------------------------------------------------------------- */

static void plot(Ctx *c, int x, int y, uint8_t ink) {
    if ((unsigned)x >= (unsigned)c->W || (unsigned)y >= (unsigned)c->H) return;
    if (c->halo > 0) {
        for (int dy = -c->halo; dy <= c->halo; dy++) {
            for (int dx = -c->halo; dx <= c->halo; dx++) {
                int xx = x + dx, yy = y + dy;
                if ((unsigned)xx < (unsigned)c->W && (unsigned)yy < (unsigned)c->H) {
                    c->px[yy * c->W + xx] = INK_NONE;
                }
            }
        }
        return;
    }
    c->px[y * c->W + x] = ink;
}

static void clear_rect(Ctx *c, int x0, int y0, int x1, int y1) {
    if (x0 < 0) x0 = 0;
    if (y0 < 0) y0 = 0;
    if (x1 >= c->W) x1 = c->W - 1;
    if (y1 >= c->H) y1 = c->H - 1;
    for (int y = y0; y <= y1; y++) {
        if (x1 >= x0) memset(&c->px[y * c->W + x0], INK_NONE, (size_t)(x1 - x0 + 1));
    }
}

static void vline(Ctx *c, int x, int y0, int y1, uint8_t ink) {
    if (y0 > y1) { int tmp = y0; y0 = y1; y1 = tmp; }
    for (int y = y0; y <= y1; y++) plot(c, x, y, ink);
}

static void hline(Ctx *c, int x0, int x1, int y, uint8_t ink) {
    if (x0 > x1) { int tmp = x0; x0 = x1; x1 = tmp; }
    for (int x = x0; x <= x1; x++) plot(c, x, y, ink);
}

static void line(Ctx *c, double fx0, double fy0, double fx1, double fy1, uint8_t ink) {
    int x0 = iround(fx0), y0 = iround(fy0), x1 = iround(fx1), y1 = iround(fy1);
    int dx = abs(x1 - x0), sx = x0 < x1 ? 1 : -1;
    int dy = -abs(y1 - y0), sy = y0 < y1 ? 1 : -1;
    int err = dx + dy;
    for (;;) {
        plot(c, x0, y0, ink);
        if (x0 == x1 && y0 == y1) break;
        int e2 = 2 * err;
        if (e2 >= dy) { err += dy; x0 += sx; }
        if (e2 <= dx) { err += dx; y0 += sy; }
    }
}

/* Quadratic Bezier curve in canvas pixels (used for gothic arches & flying buttresses). */
static void quad_curve(Ctx *c, double x0, double y0, double cx, double cy, double x1, double y1, uint8_t ink) {
    int steps = iround(hypot(cx - x0, cy - y0) + hypot(x1 - cx, y1 - cy));
    if (steps < 6) steps = 6;
    int px = iround(x0), py = iround(y0);
    for (int i = 1; i <= steps; i++) {
        double u = (double)i / steps, v = 1.0 - u;
        int nx = iround(v * v * x0 + 2.0 * v * u * cx + u * u * x1);
        int ny = iround(v * v * y0 + 2.0 * v * u * cy + u * u * y1);
        line(c, px, py, nx, ny, ink);
        px = nx;
        py = ny;
    }
}

static void ring(Ctx *c, double cx, double cy, double r, double spacing, double rot, uint8_t ink) {
    int n = (int)(2.0 * M_PI * r / spacing);
    if (n < 8) n = 8;
    for (int i = 0; i < n; i++) {
        double a = rot + (double)i / n * 2.0 * M_PI;
        plot(c, iround(cx + cos(a) * r), iround(cy + sin(a) * r), ink);
    }
}

/* ---------------------------------------------------------------------------
 * Gothic Architecture Primitives (ancient, tiered, opulent, weathered)
 * ------------------------------------------------------------------------- */

typedef struct {
    double dx, dy, h;
    int    seed;
} Lancet;

typedef struct {
    int           depth;      /* 0 = foreground, 1 = mid, 2 = distant mist silhouette */
    bool          concave;
    bool          cornice;
    bool          collar;
    bool          crockets;   /* tiny gothic finial crockets along spire ridges */
    bool          ruined;     /* jagged weathered broken parapet (no spire) */
    bool          domed;      /* ribbed astronomical dome instead of pointed spire */
    bool          bartizan_l; /* cantilevered miniature corner turret on left shoulder */
    bool          bartizan_r; /* cantilevered miniature corner turret on right shoulder */
    double        finial;
    double        flag;
    double        flag_phase;
    const Lancet *lancets;
    int           n_lancets;
} TowerSpec;

static uint8_t window_ink(const Ctx *c, int seed) {
    if (c->day) return INK_MIST;
    return noise1(c->t * 0.16 + seed * 7.31) > 0.08 ? INK_TORCH : INK_MIST;
}

static void lancet_window(Ctx *c, int wx, int wy, int wh, int ww, uint8_t ink, uint8_t cap) {
    for (int i = 0; i < wh; i++) {
        for (int k = 0; k < ww; k++) plot(c, wx + k, wy + i, ink);
    }
    for (int k = 0; k < ww; k++) plot(c, wx + k, wy - 1, cap);
}

/* Lazy, tattered banner fluttering softly in the high mountain wind. */
static void pennant(Ctx *c, int x, int y, int len, double phase) {
    int rows = c->s >= 1.5 ? 3 : 2;
    double amp = 0.75 * (c->s > 1.0 ? c->s : 1.0);
    for (int i = 1; i <= len; i++) {
        double k = (double)i / len;
        int wy = iround(sin(c->t * 0.62 + phase - i * 0.45) * amp * k);
        for (int r = 0; r < rows; r++) {
            /* Swallowtail / frayed ancient tip */
            if (i == len && r == 0 && rows >= 2) continue;
            if (i <= len - r) plot(c, x + i, y + r + wy, INK_FLAG);
        }
    }
}

/* Delicate hanging ivy / ancient moss tendrils drooping from stone ledges or arches. */
static void hanging_vines(Ctx *c, int x0, int x1, int y, int seed, int max_len) {
    if (c->s < 0.72) return;
    int step = SZ(c, 5.5, 3);
    for (int x = x0 + 2; x <= x1 - 2; x += step) {
        double h = hash2(x * 0.7 + seed, y * 0.3);
        if (h < 0.56) continue;
        int len = iround((0.35 + 0.65 * hash2(x, seed + 19)) * max_len);
        if (len < 2) continue;
        for (int dy = 1; dy <= len; dy++) {
            int sway = (dy > 2) ? iround(sin(c->t * 0.35 + x * 0.2 + dy * 0.35) * 0.6) : 0;
            if ((dy & 1) == 1 || dy < 3) plot(c, x + sway, y + dy, dy > len - 2 ? INK_FAINT : INK_PINE);
        }
    }
}

/* Miniature cantilevered bartizan turret corbelled off a keep's upper corner. */
static void bartizan(Ctx *c, int cx, int corbelY, int side, uint8_t hi, uint8_t wall) {
    int hw = SZ(c, 2.3, 1);
    int bh = SZ(c, 6.0, 3);
    int sh = SZ(c, 7.5, 3);
    int topY = corbelY - bh;
    int tipY = topY - sh;
    int L = cx - hw, R = cx + hw;

    clear_rect(c, L, topY, R, corbelY);
    for (int y = tipY; y <= topY; y++) {
        double p = (double)(y - tipY) / (sh > 0 ? sh : 1);
        int w = iround((hw + 1) * pow(p, 1.25));
        hline(c, cx - w, cx + w, y, INK_NONE);
        plot(c, cx - w, y, hi);
        plot(c, cx + w, y, wall);
    }
    vline(c, L, topY, corbelY, hi);
    vline(c, R, topY, corbelY, wall);
    hline(c, L, R, topY, hi);
    /* Stepped stone corbel tapering inward back into the parent wall */
    int cs = SZ(c, 3.0, 2);
    for (int dy = 1; dy <= cs; dy++) {
        int shrink = iround((double)dy / cs * hw * 1.4);
        int xl = side < 0 ? L + shrink : L;
        int xr = side > 0 ? R - shrink : R;
        if (xl <= xr) hline(c, xl, xr, corbelY + dy, INK_MIST);
    }
    /* Finial needle + tiny lantern slit */
    vline(c, cx, tipY - SZ(c, 3.0, 2), tipY, hi);
    if (!c->day && bh >= 4) plot(c, cx, topY + bh / 2, INK_TORCH);
}

/* Curved gothic flying buttress arching outward from a cathedral wall to a pinnacled pier. */
static void flying_buttress(Ctx *c, double dwall_x, double dpier_x, double dtop_y, double dbase_y, uint8_t hi, uint8_t wall) {
    int wx = DX(c, dwall_x), px = DX(c, dpier_x);
    int topY = DY(c, dtop_y), baseY = DY(c, dbase_y);
    int dir = px > wx ? 1 : -1;
    int pw = SZ(c, 1.6, 1);

    /* Outer vertical buttress pier + miniature pinnacle spirelet */
    clear_rect(c, px - pw, topY + SZ(c, 2, 1), px + pw, baseY);
    vline(c, px - pw, topY + SZ(c, 2, 1), baseY, dir < 0 ? hi : wall);
    vline(c, px + pw, topY + SZ(c, 2, 1), baseY, dir > 0 ? wall : hi);
    hline(c, px - pw, px + pw, topY + SZ(c, 2, 1), hi);
    /* Tiny pinnacle atop pier */
    int pinH = SZ(c, 7.0, 3);
    int pinTop = topY + SZ(c, 2, 1) - pinH;
    line(c, px - pw, topY + SZ(c, 2, 1), px, pinTop, hi);
    line(c, px + pw, topY + SZ(c, 2, 1), px, pinTop, wall);
    vline(c, px, pinTop - SZ(c, 2.5, 1), pinTop, hi);

    /* Upper and lower curved gothic flyer ribs */
    double midx = wx + (px - wx) * 0.45;
    int y_a = topY + SZ(c, 3.0, 2);
    int y_b = topY + SZ(c, 11.0, 5);
    quad_curve(c, wx, y_a, midx, y_a + SZ(c, 1.0, 1), px, y_b, hi);
    quad_curve(c, wx, y_a + SZ(c, 2.2, 2), midx, y_a + SZ(c, 3.2, 2), px, y_b + SZ(c, 2.2, 2), wall);
    if (baseY - topY > SZ(c, 18.0, 8)) {
        int y2_a = topY + SZ(c, 12.0, 6);
        int y2_b = topY + SZ(c, 19.0, 9);
        quad_curve(c, wx, y2_a, midx, y2_a + SZ(c, 1.0, 1), px, y2_b, wall);
    }
}

/* Elevated arched sky-walkway connecting two high citadel towers across open air. */
static void sky_walk(Ctx *c, double dx0, double dx1, double dy, int arches, uint8_t hi, uint8_t wall) {
    int x0 = DX(c, dx0), x1 = DX(c, dx1), y = DY(c, dy);
    int h = SZ(c, 4.0, 2);
    if (x1 - x0 < 6) return;
    clear_rect(c, x0, y, x1, y + h);
    hline(c, x0, x1, y, hi);
    hline(c, x0, x1, y + h, wall);
    /* Tiny pointed arcade openings along the covered gallery */
    double span = (double)(x1 - x0) / arches;
    for (int i = 0; i < arches; i++) {
        int gx = iround(x0 + (i + 0.5) * span);
        if (h >= 3) plot(c, gx, y + h / 2, !c->day && (i & 1) == 0 ? INK_TORCH : INK_MIST);
        if (i > 0) vline(c, iround(x0 + i * span), y, y + h, wall);
    }
    /* Graceful supporting arch under the sky-bridge */
    int mid = (x0 + x1) / 2;
    int sag = SZ(c, 5.5, 2);
    quad_curve(c, x0, y + h + sag, mid, y + h - 1, x1, y + h + sag, wall);
}

static void tower(Ctx *c, double dcx, double dbase, double dhalf, double dbody, double dspire, const TowerSpec *o) {
    int cx = DX(c, dcx), baseY = DY(c, dbase);
    int halfW = SZ(c, dhalf, 2);
    int bodyH = SZ(c, dbody, 4);
    int spireH = dspire > 0 ? SZ(c, dspire, 3) : 0;
    int topY = baseY - bodyH;
    int L = cx - halfW, R = cx + halfW;

    uint8_t hi   = o->depth == 2 ? INK_MTN   : (o->depth == 1 ? INK_RIDGE : INK_BRIGHT);
    uint8_t wall = o->depth == 2 ? INK_MIST  : (o->depth == 1 ? INK_MTN   : INK_WALL);
    uint8_t sh   = o->depth == 2 ? INK_FAINT : INK_FAINT;
    int cw = o->cornice ? SZ(c, 2.0, 1) : 0;
    int ch = o->cornice ? SZ(c, 3.0, 2) : 0;

    clear_rect(c, L, topY, R, baseY);

    /* Razor-straight vertical tower walls */
    if (!o->ruined) {
        vline(c, L, topY, baseY, hi);
        vline(c, R, topY, baseY, wall);
        hline(c, L, R, topY, hi);
    } else {
        /* Crumbled ancient bastion: uneven jagged top, broken corner, weathered cracks */
        int drop_r = SZ(c, 5.0, 2);
        vline(c, L, topY, baseY, hi);
        vline(c, R, topY + drop_r, baseY, wall);
        int prev_y = topY;
        for (int x = L; x <= R; x++) {
            double u = (double)(x - L) / (R - L > 0 ? R - L : 1);
            int jag = iround(u * drop_r + (hash2(x * 0.7, dcx) - 0.35) * SZ(c, 4.0, 2));
            if (jag < 0) jag = 0;
            int ry = topY + jag;
            clear_rect(c, x, topY - 2, x, ry - 1);
            line(c, x > L ? x - 1 : x, prev_y, x, ry, u < 0.6 ? hi : wall);
            prev_y = ry;
        }
        /* Diagonal stone crack descending from broken parapet */
        line(c, cx + halfW / 3, topY + drop_r / 2, cx - halfW / 4, topY + bodyH * 2 / 5, INK_MIST);
        hanging_vines(c, L, R, topY + drop_r + 1, iround(dcx), SZ(c, 9.0, 3));
    }

    /* Cantilevered machicolation gallery + corbel teeth */
    if (o->cornice && !o->ruined) {
        clear_rect(c, L - cw, topY - ch, R + cw, topY);
        hline(c, L - cw, R + cw, topY - ch, hi);
        hline(c, L - cw, R + cw, topY, wall);
        vline(c, L - cw, topY - ch, topY, hi);
        vline(c, R + cw, topY - ch, topY, wall);
        for (int x = L - cw + 1; x <= R + cw - 1; x += 2) plot(c, x, topY + 1, INK_MIST);
    }

    /* Cylindrical 3D depth: subtle masonry string-courses + vertical rib + shadowed right flank */
    if (o->depth < 2 && halfW >= 4) {
        int course = SZ(c, 10.0, 5);
        for (int y = topY + course; y < baseY - 3; y += course) {
            for (int x = L + 2; x <= R - 2; x += 3) plot(c, x, y, sh);
        }
        /* Shadowed cylindrical right third — gives authentic 3D stone volume */
        int shade_w = halfW * 2 / 5;
        if (shade_w < 2) shade_w = 2;
        for (int y = topY + 3; y < baseY - 1; y += 2) {
            for (int x = R - shade_w; x < R - 1; x++) {
                if (((x + y / 2) & 1) == 0) plot(c, x, y, sh);
            }
        }
        /* Subtle gothic vertical pilaster strip on wider keeps */
        if (halfW >= 7) {
            for (int y = topY + 3; y < baseY - 2; y += 2) plot(c, cx - halfW / 3, y, INK_MIST);
        }
    }

    /* Roof: ruined (none), domed (astronomical observatory), flat battlements, or concave gothic spire */
    if (o->ruined) {
        /* already drawn */
    } else if (o->domed) {
        int dBase = topY - ch;
        int dW = halfW + cw;
        int dH = spireH > 0 ? spireH : SZ(c, dhalf * 1.15, 3);
        for (int x = cx - dW; x <= cx + dW; x++) {
            double u = (double)(x - cx) / (dW > 0 ? dW : 1);
            int y = dBase - iround(sqrt(fmax(0.0, 1.0 - u * u)) * dH);
            for (int yy = y; yy <= dBase; yy++) plot(c, x, yy, INK_NONE);
            plot(c, x, y, u < 0.2 ? hi : wall);
            if (u > 0.25) {
                for (int yy = y + 2; yy < dBase; yy += 2) {
                    if ((x + yy) % 3 == 0) plot(c, x, yy, sh);
                }
            }
        }
        /* Curved dome meridian ribs + finial needle */
        quad_curve(c, cx - dW / 2, dBase, cx - dW / 3, dBase - dH * 0.7, cx, dBase - dH, INK_MIST);
        quad_curve(c, cx + dW / 2, dBase, cx + dW / 3, dBase - dH * 0.7, cx, dBase - dH, INK_MIST);
        vline(c, cx, dBase - dH - SZ(c, 5.0, 2), dBase - dH, hi);
    } else if (spireH <= 0) {
        int step = SZ(c, 4.0, 3), mw = SZ(c, 2.0, 1), mh = SZ(c, 2.5, 1);
        for (int x = L; x + mw <= R; x += step) {
            vline(c, x, topY - mh, topY, hi);
            hline(c, x, x + mw, topY - mh, hi);
            vline(c, x + mw, topY - mh, topY, wall);
        }
    } else {
        int sBase = topY - ch;
        int sW = halfW + cw;
        int sTip = sBase - spireH;
        int collar1 = sTip + iround(spireH * 0.56);
        int collar2 = sTip + iround(spireH * 0.30);

        for (int y = sTip; y <= sBase; y++) {
            double p = (double)(y - sTip) / spireH;
            int w = iround(sW * (o->concave ? pow(p, 1.36) : p));
            hline(c, cx - w, cx + w, y, INK_NONE);
            plot(c, cx - w, y, hi);
            plot(c, cx + w, y, wall);
            /* Center ridge + sunlit left highlight + shadowed right stipple */
            if (y > sTip + 4 && (y & 1) == 0 && w >= 3) plot(c, cx, y, INK_MIST);
            if (o->depth < 2 && w >= 3) {
                for (int x = cx + 1; x < cx + w; x++) {
                    if ((x + y) % 3 == 0) plot(c, x, y, sh);
                }
            }
            /* Ornate stone collar bands & gothic crocket finials along spire edges */
            if (o->collar && (y == collar1 || (spireH >= 24 && y == collar2))) {
                hline(c, cx - w, cx + w, y, hi);
            }
            if (o->crockets && c->s >= 0.72 && y > sTip + 4 && y < sBase - 2 && (y - sTip) % SZ(c, 5.0, 3) == 0 && w >= 2) {
                plot(c, cx - w - 1, y - 1, hi);
                plot(c, cx + w + 1, y - 1, wall);
            }
        }
        /* Slender needle finial + gothic crosspiece */
        int fin = SZ(c, o->finial > 0 ? o->finial : 4.5, 2);
        vline(c, cx, sTip - fin, sTip, hi);
        if (fin >= 5) {
            plot(c, cx - 1, sTip - fin + 2, hi);
            plot(c, cx + 1, sTip - fin + 2, hi);
        }
        if (o->flag > 0) pennant(c, cx, sTip - fin + 1, SZ(c, o->flag, 3), o->flag_phase);
    }

    /* Glowing gothic lancet windows */
    for (int i = 0; i < o->n_lancets; i++) {
        const Lancet *w = &o->lancets[i];
        int wh = SZ(c, w->h, 2);
        int ww = w->h >= 4.0 ? SZ(c, 1.5, 2) : SZ(c, 1.0, 1);
        int wx = cx + iround(w->dx * c->s) - ww / 2;
        int wy = topY + iround(w->dy * c->s);
        if (wy + wh >= baseY - 1 || wx <= L + 1 || wx + ww - 1 >= R - 1) continue;
        lancet_window(c, wx, wy, wh, ww, o->depth == 2 ? INK_MIST : window_ink(c, w->seed), hi);
    }

    /* Cantilevered corner bartizan turrets (full LOD only so tiny splits stay crisp) */
    int by = topY + SZ(c, 10.5, 4);
    if (c->s >= 0.72 && by < baseY - 5) {
        if (o->bartizan_l) bartizan(c, L - SZ(c, 2.0, 1), by, -1, hi, wall);
        if (o->bartizan_r) bartizan(c, R + SZ(c, 2.0, 1), by, 1, hi, wall);
    }
}

/* Openwork Gothic Belfry Lantern (slender illuminated arcade gallery near top of a keep). */
static void belfry_lantern(Ctx *c, double dcx, double dtop, double dhalf, double dh) {
    int cx = DX(c, dcx), topY = DY(c, dtop);
    int hw = SZ(c, dhalf, 3), h = SZ(c, dh, 4);
    int L = cx - hw, R = cx + hw;
    hline(c, L, R, topY, INK_BRIGHT);
    hline(c, L, R, topY + h, INK_RIDGE);
    int bays = hw >= 6 ? 3 : 2;
    double step = (double)(R - L) / bays;
    uint8_t glow = c->day ? INK_MIST : INK_TORCH;
    for (int i = 0; i < bays; i++) {
        int bx0 = iround(L + i * step) + 1;
        int bx1 = iround(L + (i + 1) * step) - 1;
        int mid = (bx0 + bx1) / 2;
        if (i > 0) vline(c, iround(L + i * step), topY, topY + h, INK_BRIGHT);
        if (bx1 - bx0 >= 2) {
            for (int y = topY + 2; y < topY + h; y++) plot(c, mid, y, glow);
            plot(c, mid, topY + 1, INK_RIDGE);
        }
    }
}

/* Ancient crumbling ruined gothic archway standing alone on the rocky cliff spur. */
static void ruined_arch(Ctx *c, double dcx, double dbase) {
    int cx = DX(c, dcx), baseY = DY(c, dbase);
    int hw = SZ(c, 5.5, 3), h = SZ(c, 13.0, 6);
    int topY = baseY - h;
    int pw = SZ(c, 1.5, 1);

    /* Left weathered stone pier (taller, broken jagged top) */
    vline(c, cx - hw - pw, topY, baseY, INK_RIDGE);
    vline(c, cx - hw, topY + SZ(c, 2, 1), baseY, INK_MTN);
    /* Right pier (shorter, half-collapsed) */
    vline(c, cx + hw, topY + SZ(c, 5, 2), baseY, INK_MTN);
    vline(c, cx + hw + pw, topY + SZ(c, 4, 2), baseY, INK_MIST);
    /* Half-collapsed pointed gothic arch rib reaching into thin air */
    quad_curve(c, cx - hw, topY + SZ(c, 5, 2), cx - hw / 4, topY, cx + hw / 3, topY + SZ(c, 2.5, 1), INK_RIDGE);
    hanging_vines(c, cx - hw, cx + hw / 3, topY + SZ(c, 3, 1), 303, SZ(c, 7.0, 3));
}

/* Ornate Gothic Cathedral Nave: flying buttresses, spoked rose window, lancet arcade, fleche. */
static void cathedral_nave(Ctx *c, double dx0, double dx1, double dbase, double dwall, double droof) {
    int x0 = DX(c, dx0), x1 = DX(c, dx1), baseY = DY(c, dbase);
    int wallH = SZ(c, dwall, 5), roofH = SZ(c, droof, 3);
    int topY = baseY - wallH, ridgeY = topY - roofH;
    int inset = SZ(c, 6.0, 2);

    /* Flying buttresses bracing both cathedral flanks (clean, unobstructed gothic ribs) */
    if (c->s >= 0.65) {
        flying_buttress(c, dx0, dx0 - 10.0, dbase - dwall + 1.0, dbase + 14.0, INK_BRIGHT, INK_WALL);
        flying_buttress(c, dx1, dx1 + 10.0, dbase - dwall + 1.0, dbase + 14.0, INK_WALL, INK_MTN);
    }

    clear_rect(c, x0, topY, x1, baseY);
    for (int y = ridgeY; y <= topY; y++) {
        int in = iround((double)(topY - y) / roofH * inset);
        hline(c, x0 + in, x1 - in, y, INK_NONE);
    }
    /* Crisp walls + pitched gothic roof with subtle slate rib lines */
    vline(c, x0, topY, baseY, INK_BRIGHT);
    vline(c, x1, topY, baseY, INK_WALL);
    hline(c, x0, x1, topY, INK_BRIGHT);
    hline(c, x0 + inset, x1 - inset, ridgeY, INK_BRIGHT);
    line(c, x0, topY, x0 + inset, ridgeY, INK_BRIGHT);
    line(c, x1, topY, x1 - inset, ridgeY, INK_WALL);
    for (int x = x0 + inset + 3; x <= x1 - inset - 3; x += SZ(c, 5.0, 3)) {
        plot(c, x, ridgeY - 1, INK_RIDGE); /* roof ridge fleur-de-lis cresting */
        for (int y = ridgeY + 2; y < topY; y += 2) plot(c, x, y, INK_FAINT);
    }

    /* Clerestory lancet bays divided by vertical stone mullions */
    int span = x1 - x0;
    int n = span / SZ(c, 7.5, 4);
    if (n < 4) n = 4;
    double step = (double)span / (n + 1);
    int wh = (int)(wallH * 0.54);
    if (wh < 3) wh = 3;
    int wy = topY + (int)((wallH - wh) * 0.42);
    int ww = SZ(c, 1.5, 2);
    for (int i = 1; i <= n; i++) {
        int wx = iround(x0 + i * step) - ww / 2;
        if (i < n) vline(c, iround(x0 + (i + 0.5) * step), topY + 2, baseY - 1, INK_MIST);
        lancet_window(c, wx, wy, wh, ww, window_ink(c, 40 + i), INK_BRIGHT);
    }

    /* Slender crocketed cathedral fleche spire rising from the ridge */
    int mid = (x0 + x1) / 2;
    int fh = SZ(c, 16.0, 6);
    vline(c, mid, ridgeY - fh, ridgeY, INK_BRIGHT);
    line(c, mid - SZ(c, 2.5, 1), ridgeY, mid, ridgeY - SZ(c, 12.0, 5), INK_BRIGHT);
    line(c, mid + SZ(c, 2.5, 1), ridgeY, mid, ridgeY - SZ(c, 12.0, 5), INK_WALL);
    plot(c, mid - 1, ridgeY - fh + 2, INK_BRIGHT);
    plot(c, mid + 1, ridgeY - fh + 2, INK_BRIGHT);

    /* Ornate spoked Gothic Rose Window centered in the facade */
    int ry = topY + iround(wallH * 0.44);
    int rr = SZ(c, 5.5, 2);
    if (rr > (int)(wallH * 0.34)) rr = (int)(wallH * 0.34);
    if (rr >= 2) {
        for (int y = ry - rr - 1; y <= ry + rr + 1; y++) {
            for (int x = mid - rr - 1; x <= mid + rr + 1; x++) {
                if (hypot(x - mid, y - ry) <= rr + 0.6) plot(c, x, y, INK_NONE);
            }
        }
        ring(c, mid, ry, rr, 1.0, 0.0, INK_BRIGHT);
        uint8_t rose_col = c->day ? INK_MIST : INK_TORCH;
        if (rr >= 3) {
            ring(c, mid, ry, rr - 2, 1.8, 0.0, rose_col);
            /* 8 delicate tracery spokes */
            for (int k = 0; k < 8; k++) {
                double a = k * M_PI * 0.25;
                plot(c, iround(mid + cos(a) * (rr - 1)), iround(ry + sin(a) * (rr - 1)), INK_RIDGE);
            }
        }
        plot(c, mid, ry, rose_col);
    }
}

/* Inner terraced retaining wall with a gothic pointed blind-arcade (Minas Tirith depth!). */
static void terraced_arcade(Ctx *c, double dx0, double dx1, double dtop, double dbot) {
    int x0 = DX(c, dx0), x1 = DX(c, dx1), topY = DY(c, dtop), botY = DY(c, dbot);
    clear_rect(c, x0, topY, x1, botY);
    hline(c, x0, x1, topY, INK_RIDGE);
    hline(c, x0, x1, topY + SZ(c, 2.0, 1), INK_MIST);
    vline(c, x0, topY, botY, INK_RIDGE);
    vline(c, x1, topY, botY, INK_MTN);

    /* Delicate pointed arcade niches along the upper terrace */
    int bay = SZ(c, 7.0, 4);
    int arch_top = topY + SZ(c, 4.0, 2);
    for (int ax = x0 + 3; ax + bay <= x1 - 2; ax += bay) {
        int mid = ax + bay / 2;
        vline(c, ax, arch_top + 2, botY - 1, INK_MIST);
        line(c, ax, arch_top + 2, mid, arch_top, INK_MIST);
        line(c, mid, arch_top, ax + bay, arch_top + 2, INK_FAINT);
        if (!c->day && hash2(ax, dtop) > 0.65) {
            plot(c, mid, arch_top + SZ(c, 3.0, 2), INK_TORCH);
        }
    }
}

/* Weathered rampart section with chipped battlements, masonry courses, vines & cliff undercroft. */
static void rampart_wing(Ctx *c, double dx0, double dx1, double dtop, double dbot, int seed) {
    int x0 = DX(c, dx0), x1 = DX(c, dx1), topY = DY(c, dtop), botY = DY(c, dbot);
    clear_rect(c, x0, topY, x1, botY);
    hline(c, x0, x1, topY, INK_BRIGHT);
    hline(c, x0, x1, topY + SZ(c, 2.0, 2), INK_MIST);
    hline(c, x0, x1, botY, INK_WALL);
    vline(c, x0, topY, botY, INK_BRIGHT);
    vline(c, x1, topY, botY, INK_WALL);

    int step = SZ(c, 4.5, 3), mw = SZ(c, 2.0, 1), mh = SZ(c, 2.0, 1);
    for (int x = x0; x + mw <= x1; x += step) {
        double wear = hash2(x * 0.37 + seed, dtop);
        if (wear > 0.86) continue; /* missing ancient merlon */
        int cur_mh = wear > 0.70 ? 1 : mh;
        vline(c, x, topY - cur_mh, topY, INK_BRIGHT);
        hline(c, x, x + mw, topY - cur_mh, INK_BRIGHT);
        vline(c, x + mw, topY - cur_mh, topY, INK_WALL);
    }
    for (int y = topY + SZ(c, 5.5, 4); y < botY - 2; y += SZ(c, 5.5, 4)) {
        for (int x = x0 + 3; x < x1 - 3; x += 4) plot(c, x, y, INK_FAINT);
    }
    int bstep = SZ(c, 13.0, 7);
    for (int x = x0 + SZ(c, 8.0, 5); x < x1 - SZ(c, 6.0, 4); x += bstep) {
        vline(c, x, topY + 3, botY, INK_MIST);
        vline(c, x + 1, topY + 4, botY, INK_FAINT);
    }
    hanging_vines(c, x0 + 3, x1 - 3, topY + 2, seed, SZ(c, 8.0, 3));

    /* Vaulted stone undercroft arches anchoring the rampart into the rocky mountain spur */
    int uf_bot = DY(c, dbot + 11.0);
    int uf_span = SZ(c, 13.5, 8);
    for (int ax = x0 + 3; ax + uf_span <= x1 - 3; ax += uf_span) {
        int mid = ax + uf_span / 2;
        int aw = uf_span / 2 - 2;
        if (aw < 2) continue;
        vline(c, ax, botY, uf_bot, INK_MTN);
        vline(c, ax + uf_span, botY, uf_bot, INK_MIST);
        for (int dx = -aw; dx <= aw; dx++) {
            double u = (double)dx / aw;
            int ay = botY + SZ(c, 5.0, 2) - iround(sqrt(fmax(0.0, 1.0 - u * u)) * SZ(c, 4.0, 2));
            plot(c, mid + dx, ay, INK_MTN);
        }
    }
}

/* Staggered three-tier foreground outer bailey + recessed Twin-Turret Barbican Gatehouse. */
static void outer_bailey(Ctx *c, double dbase, double dgate) {
    /* Left elevated cliff rampart, recessed center barbican court, right stepped terrace */
    rampart_wing(c, 38.0, 82.0,  dbase - 19.0, dbase + 2.0, 71);
    rampart_wing(c, 146.0, 184.0, dbase - 17.0, dbase + 4.0, 97);
    rampart_wing(c, 80.0, 148.0, dbase - 12.0, dbase + 6.0, 83);

    int topY = DY(c, dbase - 12.0), botY = DY(c, dbase + 6.0);
    int gx = DX(c, dgate);
    int gw = SZ(c, 6.0, 3);
    int gh = SZ(c, 11.0, 5);
    if (gh > botY - topY - 2) gh = botY - topY - 2;
    int crown = SZ(c, 5.0, 2);

    /* Twin narrow barbican drum-turrets framing the gate arch */
    int t_off = gw + SZ(c, 3.2, 2);
    int t_hw = SZ(c, 2.4, 1);
    int t_top = topY - SZ(c, 7.0, 3);
    if (c->s >= 0.70) for (int side = -1; side <= 1; side += 2) {
        int tx = gx + side * t_off;
        clear_rect(c, tx - t_hw, t_top, tx + t_hw, botY);
        vline(c, tx - t_hw, t_top, botY, INK_BRIGHT);
        vline(c, tx + t_hw, t_top, botY, INK_WALL);
        hline(c, tx - t_hw, tx + t_hw, t_top, INK_BRIGHT);
        int sh = SZ(c, 7.5, 3);
        for (int y = t_top - sh; y <= t_top; y++) {
            double p = (double)(y - (t_top - sh)) / (sh > 0 ? sh : 1);
            int w = iround((t_hw + 1) * pow(p, 1.25));
            hline(c, tx - w, tx + w, y, INK_NONE);
            plot(c, tx - w, y, INK_BRIGHT);
            plot(c, tx + w, y, INK_WALL);
        }
        vline(c, tx, t_top - sh - SZ(c, 3.0, 1), t_top - sh, INK_BRIGHT);
        if (!c->day) plot(c, tx, t_top + SZ(c, 3.5, 2), INK_TORCH);
    }

    /* Pointed gothic gate arch + iron portcullis lattice + flickering twin braziers */
    for (int dy = 0; dy <= gh; dy++) {
        double k = dy < crown ? (double)dy / crown : 1.0;
        int aw = iround(gw * sin(k * M_PI * 0.5));
        int y = botY - gh + dy;
        hline(c, gx - aw, gx + aw, y, INK_NONE);
        plot(c, gx - aw, y, INK_BRIGHT);
        plot(c, gx + aw, y, INK_BRIGHT);
        if (dy > 1 && dy < gh * 3 / 5) {
            for (int x = gx - aw + 2; x <= gx + aw - 2; x += 2) {
                if ((dy & 1) == 0 || x == gx) plot(c, x, y, INK_FAINT);
            }
        }
    }
    uint8_t torch = c->day ? INK_MIST : INK_TORCH;
    plot(c, gx - gw - 1, botY - SZ(c, 4.0, 2), torch);
    plot(c, gx + gw + 1, botY - SZ(c, 4.0, 2), torch);
}

/* Soaring multi-arch gothic viaduct with double-ring archivolts, lanterns, and hanging vines. */
static void viaduct(Ctx *c, double dx0, double dx1, double dtop, double dbot, int arches) {
    int x0 = DX(c, dx0), x1 = DX(c, dx1), topY = DY(c, dtop), botY = DY(c, dbot);
    int deck = SZ(c, 3.0, 2), pw = SZ(c, 1.2, 1);
    double span = (double)(x1 - x0) / arches;

    clear_rect(c, x0, topY, x1, topY + deck);
    hline(c, x0, x1, topY, INK_BRIGHT);
    hline(c, x0, x1, topY + deck, INK_WALL);
    for (int i = 0; i <= arches; i++) {
        int px = iround(x0 + i * span);
        plot(c, px, topY - 1, INK_BRIGHT);
        if (!c->day) plot(c, px, topY - 2, noise1(c->t * 0.18 + i * 3.7) > 0.10 ? INK_TORCH : INK_MIST);
    }

    for (int i = 0; i < arches; i++) {
        int ax0 = iround(x0 + i * span), ax1 = iround(x0 + (i + 1) * span);
        double mid = (ax0 + ax1) * 0.5;
        double rad = (ax1 - ax0) * 0.43;
        int springY = topY + (int)fmin(iround((botY - topY) * 0.52), iround(rad * 1.18));

        for (int side = 0; side < 2; side++) {
            if (side == 1 && i != arches - 1) break;
            int px = side == 0 ? ax0 : ax1;
            clear_rect(c, px - pw, topY + deck, px + pw, botY);
            vline(c, px - pw, topY + deck, botY, INK_WALL);
            vline(c, px + pw, topY + deck, botY, INK_MIST);
        }
        for (int x = ax0 + pw + 1; x <= ax1 - pw - 1; x++) {
            double u = fabs(x - mid) / rad;
            if (u > 1.0) continue;
            int archY = iround(springY - sqrt(1.0 - u * u) * (springY - topY - deck - 1));
            for (int y = topY + deck + 1; y < archY; y++) plot(c, x, y, INK_NONE);
            plot(c, x, archY, INK_BRIGHT);
            if (archY - 2 > topY + deck) plot(c, x, archY - 2, INK_MIST); /* outer archivolt rib */
            /* Delicate trailing vines hanging beneath the ancient stone bridge arches */
            if (c->s >= 0.72 && u < 0.72 && hash2(x * 0.9, i + 17) > 0.87) {
                int vlen = SZ(c, 3.0 + 6.0 * hash2(x, i + 31), 2);
                for (int dy = 1; dy <= vlen; dy++) {
                    if ((dy & 1) == 1) plot(c, x, archY + dy, dy > vlen - 2 ? INK_FAINT : INK_PINE);
                }
            }
        }
    }
}

/* ---------------------------------------------------------------------------
 * Majestic Alpine Landscape & Living Atmosphere
 * ------------------------------------------------------------------------- */

/* Ultra-distant misty high sierra peeking between the main peaks across the full horizon. */
static double sierra_profile(double dx) {
    double nx = dx / DESIGN_W;
    double p = gauss(nx, 0.34, 0.14) * 0.38 +
               gauss(nx, 0.65, 0.13) * 0.48 +
               gauss(nx, 0.92, 0.15) * 0.42 +
               gauss(nx, 1.18, 0.16) * 0.38 +
               gauss(nx, 0.04, 0.14) * 0.36;
    for (int k = 1; k <= 10; k++) {
        p += gauss(nx, -0.18 - 0.28 * k, 0.13) * (0.26 + 0.16 * hash2(k, 11));
        p += gauss(nx, 1.38 + 0.28 * k, 0.13) * (0.26 + 0.16 * hash2(k, 13));
    }
    double crag = (noise1(nx * 28.0 + 5.0) - 0.5) * 0.04 + (noise1(nx * 64.0) - 0.5) * 0.015;
    return DESIGN_H * (0.76 - p - crag);
}

/* Colossal main alpine massif — Matterhorn-like central horn towering HIGHER than the citadel! */
static double main_peak_profile(double dx) {
    double nx = dx / DESIGN_W;
    double p = gauss(nx, 0.52, 0.115) * 0.65 + /* soaring central alpine horn (reaches dy ~ 32!) */
               gauss(nx, 0.74, 0.13)  * 0.39 + /* sweeping eastern massif */
               gauss(nx, 0.06, 0.14)  * 0.46 + /* dramatic western crag framing citadel */
               gauss(nx, 0.33, 0.10)  * 0.26 +
               gauss(nx, 1.12, 0.18)  * 0.26;  /* smooth eastern ridge sweeping past the card */
    for (int k = 1; k <= 10; k++) {
        p += gauss(nx, -0.16 - 0.25 * k + 0.05 * hash2(k, 3), 0.11 + 0.04 * hash2(k, 5)) * (0.22 + 0.22 * hash2(k, 17));
        p += gauss(nx, 1.38 + 0.25 * k + 0.05 * hash2(k, 7), 0.11 + 0.04 * hash2(k, 9)) * (0.20 + 0.18 * hash2(k, 29));
    }
    double crag = (noise1(nx * 22.0) - 0.5) * 0.046 + (noise1(nx * 58.0) - 0.5) * 0.016;
    return DESIGN_H * (0.79 - p - crag);
}

/* Sweeping mid-valley forested foothills cradling the citadel spur and waterfall gorge. */
static double valley_hill_profile(double dx) {
    double nx = dx / DESIGN_W;
    double left_spur  = gauss(nx, 0.27, 0.20) * 0.14;
    double right_bank = gauss(nx, 0.84, 0.18) * 0.13;
    double far_ext = 0.0;
    for (int k = 1; k <= 10; k++) {
        far_ext += gauss(nx, -0.22 - 0.32 * k, 0.18) * (0.08 + 0.06 * hash2(k, 41));
        far_ext += gauss(nx, 1.18 + 0.32 * k, 0.18) * (0.08 + 0.06 * hash2(k, 43));
    }
    return DESIGN_H * (0.85 - left_spur - right_bank - far_ext + sin(nx * 6.4) * 0.015);
}

/* Draws a mountain range with copperplate-style sweeping ridge spurs and airy snow ridges. */
static void mountain_range(Ctx *c, double (*profile)(double), uint8_t ridge, uint8_t snow, uint8_t shade, int seed, bool draw_spurs) {
    int maxDrop = iround(0.32 * DESIGN_H * c->s);
    int prev = DY(c, profile((0 - c->ox) / c->s));
    int prev_slope = 0;

    for (int x = 0; x < c->W; x++) {
        int top = DY(c, profile((x - c->ox) / c->s));
        clear_rect(c, x, top < 0 ? 0 : top, x, c->H - 1);
        line(c, x > 0 ? x - 1 : 0, prev, x, top, ridge);
        int drop = c->H - top < maxDrop ? c->H - top : maxDrop;
        int slope = top - prev;

        /* Crisp engraved snow-crest highlight strictly along sunlit ascending faces */
        if (slope < 0) {
            for (int d = 3; d < drop; d += 4) {
                if ((x + d + seed) % 5 == 0) plot(c, x, top + d, d < drop / 4 ? snow : shade);
            }
        } else if (slope > 0) {
            for (int d = 5; d < drop * 6 / 10; d += 6) {
                if ((x * 2 + d + seed) % 9 == 0) plot(c, x, top + d, shade);
            }
        }

        /* Engraved geological ridge spurs descending diagonally from local summits! */
        if (draw_spurs && prev_slope < 0 && slope >= 0 && top < DY(c, 128)) {
            int spur_len = SZ(c, 36.0 + 18.0 * hash2(x, seed), 10);
            for (int k = 1; k <= spur_len; k++) {
                double drift = sin(k * 0.14 + seed) * 0.7 + 0.55;
                int sx = iround(x + k * drift);
                int sy = top + k;
                if (sy >= c->H) break;
                if ((k & 1) == 0 || k < spur_len / 3) plot(c, sx, sy, k < spur_len / 3 ? ridge : shade);
            }
            /* Subtle counter-ridge on the moonlit western face of the highest peaks */
            if (top < DY(c, 62)) {
                int wlen = spur_len * 2 / 3;
                for (int k = 2; k <= wlen; k += 2) {
                    int sx = iround(x - k * 0.42 + sin(k * 0.18) * 0.6);
                    int sy = top + k;
                    if (sy >= c->H) break;
                    plot(c, sx, sy, k < wlen / 2 ? snow : shade);
                }
            }
        }
        prev_slope = slope;
        prev = top;
    }
}

/* Rocky alpine spur organically anchoring the ancient citadel into the mountain. */
static void citadel_spur(Ctx *c) {
    const double x0 = 24.0, x1 = 192.0, top = 166.0;
    int prev = -1;
    for (int x = DX(c, x0); x <= DX(c, x1); x++) {
        double dx = (x - c->ox) / c->s;
        double u = (dx - x0) / (x1 - x0);
        if (u < 0.0) u = 0.0;
        if (u > 1.0) u = 1.0;
        double depth = 16.0 * pow(sin(u * M_PI), 0.65) + (noise1(dx * 0.14) - 0.5) * 5.0;
        int yt = DY(c, top), yb = DY(c, top + depth);
        if (prev >= 0 && (x & 1) == 0) line(c, x - 1, prev, x, yb, INK_MIST);
        prev = yb;
        /* Sparse diagonal rock strata seams */
        if ((x % 7) == 0) {
            for (int y = yt + 4; y < yb - 1; y += 3) {
                if (noise1(dx * 0.4 + y * 0.08 / c->s) > 0.55) plot(c, x, y, INK_FAINT);
            }
        }
    }
}

static void pine(Ctx *c, double dcx, double dbase, double dh, uint8_t col) {
    int cx = DX(c, dcx), baseY = DY(c, dbase), h = SZ(c, dh, 4);
    int step = SZ(c, 3.0, 2), droop = SZ(c, 2.0, 1);
    vline(c, cx, baseY - h, baseY, col);
    for (int dy = 2; dy < h - 2; dy += step) {
        int w = iround(dy * 0.30);
        if (w < 1) w = 1;
        int y = baseY - h + dy;
        line(c, cx, y - 1, cx - w, y - 1 + droop, col);
        line(c, cx, y - 1, cx + w, y - 1 + droop, col);
    }
}

static void stars(Ctx *c) {
    int n = c->W * c->H / 680;
    if (n > 440) n = 440;
    for (int i = 0; i < n; i++) {
        int sx = (int)(hash2(i, 11) * c->W);
        int sy = (int)(hash2(i, 29) * c->H * 0.56);
        double v = sin(c->t * (0.14 + 0.18 * hash2(i, 7)) + i * 1.9);
        if (v > 0.94) {
            plot(c, sx, sy, INK_BRIGHT);
            plot(c, sx - 1, sy, INK_MIST);
            plot(c, sx + 1, sy, INK_MIST);
            plot(c, sx, sy - 1, INK_MIST);
            plot(c, sx, sy + 1, INK_MIST);
        } else if (v > -0.35) {
            plot(c, sx, sy, i % 7 == 0 ? INK_MAGIC : (i % 3 == 0 ? INK_RIDGE : INK_MIST));
        }
    }
}

static void shooting_star(Ctx *c) {
    const double period = 34.0, dur = 2.2;
    double k = floor(c->t / period);
    double local = c->t - k * period;
    if (local > dur) return;
    double p = local / dur;
    double travel = 90.0 * c->s;
    double x0 = c->W * (0.35 + 0.50 * hash2(k, 3));
    double y0 = c->H * (0.04 + 0.12 * hash2(k, 5));
    double hx = x0 - p * travel, hy = y0 + p * travel * 0.30;
    double life = 1.0 - smoothstep(0.65, 1.0, p);
    int tail = iround(18 * c->s * life);
    for (int i = 0; i <= tail; i++) {
        double q = (double)i / (tail > 0 ? tail : 1);
        if (i > 3 && (i & 1)) continue;
        plot(c, iround(hx + i * 0.95), iround(hy - i * 0.30),
             q < 0.25 ? INK_BRIGHT : (q < 0.6 ? INK_RIDGE : INK_FAINT));
    }
}

/* Computes the upper-right ringed giant's center and radius cleanly clear of the moon. */
static bool planet_geom(const Ctx *c, double *out_x, double *out_y, double *out_r) {
    double r = fmin(c->W * 0.088, c->H * 0.168);
    if (r > 41.0) r = 41.0;
    double mx = DX(c, 272);
    double moon_right = mx + fmax(12.0 * c->s, 5.0) + 12.0 * c->s;
    /* Keep the outer ring (2.45*R) cleanly clear of the crescent moon on narrow screens. */
    double max_r = (c->W - moon_right) / 2.85;
    if (max_r < r) r = max_r;
    if (r < 11.0) return false;

    *out_x = c->W - r * 0.40;
    *out_y = r * 0.86 + 5.0;
    *out_r = r;
    return true;
}

/*
 * Draws one 3D-folded parametric astral ribbon curtain.
 * Because (x(u), y(u)) curves gently in both axes, the curtain forms real
 * overlapping 3D silk folds where optical depth peaks along the twisted curls,
 * rising in coherent slanted gossamer light-shafts rather than scattered noise.
 */
static void aurora_ribbon(Ctx *c, double x_end, double py, double pr,
                          bool has_planet, bool primary_band) {
    /* Step smoothly along parametric ribbon coordinate u in [0, 1] */
    int n_steps = iround(x_end * (primary_band ? 0.56 : 0.40));
    if (n_steps < 48) n_steps = 48;

    double t = c->t;
    double prev_x = -1.0, prev_y = -1.0;

    for (int i = 0; i <= n_steps; i++) {
        double u = (double)i / n_steps;
        double env = smoothstep(0.01, 0.14, u) * smoothstep(1.0, 0.84, u);
        if (env < 0.02) { prev_x = -1.0; continue; }

        double rx, ry, fold, ray_scale;
        if (primary_band) {
            /* Grand serpentine 3D ribbon sweeping from upper-left spires to the ringed planet!
             * Non-monotonic x-curl creates authentic folded Northern-Lights silk bends. */
            double curl = sin(u * 9.8 - t * 0.11 + 0.5) * 16.0 * c->s
                        + sin(u * 17.5 + t * 0.07) * 5.0 * c->s;
            rx = u * x_end + curl * env;

            double s_curve = sin(u * M_PI * 1.65 - 0.55) * 0.068 * c->H
                           + cos(u * M_PI * 3.1 - t * 0.09) * 0.026 * c->H
                           + sin(u * 12.0 + t * 0.06) * 0.010 * c->H;
            /* Dip slightly under top-center header so `host · time` sits in a natural sky pocket */
            double hdr_dip = gauss(u, 0.56, 0.13) * 0.042 * c->H;
            /* Sweeping magnetic pull curving right into the ringed planet's western ring & pole */
            double mag_y = has_planet ? ((py + pr * 0.24) - c->H * 0.25) * pow(u, 2.3) * 0.88 : 0.0;
            ry = c->H * 0.27 - s_curve + hdr_dip + mag_y;

            /* 3D edge-on fold intensity: spikes naturally where the ribbon bends back on itself! */
            double dx_du = 1.0 + 0.42 * cos(u * 9.8 - t * 0.11 + 0.5);
            double edge_on = 1.0 - smoothstep(0.55, 1.42, dx_du);
            double wave_pulse = 0.5 + 0.5 * sin(u * 11.2 - t * 0.14 + 0.7 * sin(u * 4.5 + t * 0.05));
            fold = 0.25 + 0.75 * fmin(1.0, 0.58 * pow(wave_pulse, 1.25) + 0.52 * edge_on);
            ray_scale = 0.085 + 0.135 * fold;
        } else {
            /* Counter-weaving phantom amethyst-rose ribbon floating higher & braiding behind */
            double curl = sin(u * 8.2 + t * 0.08 + 2.1) * 14.0 * c->s;
            rx = u * x_end + curl * env;

            double s_curve = sin(u * M_PI * 1.45 + 0.45) * 0.058 * c->H
                           + sin(u * M_PI * 2.8 + t * 0.07 + 1.3) * 0.024 * c->H;
            double hdr_dip = gauss(u, 0.54, 0.12) * 0.036 * c->H;
            double mag_y = has_planet ? ((py - pr * 0.28) - c->H * 0.20) * pow(u, 2.1) * 0.80 : 0.0;
            ry = c->H * 0.22 - s_curve + hdr_dip + mag_y;

            double wave_pulse = 0.5 + 0.5 * sin(u * 9.4 + t * 0.10 + 1.8);
            fold = 0.22 + 0.78 * pow(wave_pulse, 1.35);
            ray_scale = 0.065 + 0.105 * fold;
        }

        double intens = env * fold;
        int ix = iround(rx), iy = iround(ry);

        /* Luminous braided lower hem along the ribbon's brightest 3D folds */
        if (iy > 4 && iy < iround(c->H * 0.52)) {
            if (primary_band && intens > 0.30) {
                double shimmer = 0.5 + 0.5 * sin(u * 26.0 - t * 0.22);
                uint8_t hem = (intens > 0.62 && shimmer > 0.30) ? INK_AURORA_GLOW : INK_AURORA_TEAL;
                if (prev_x >= 0.0 && hypot(rx - prev_x, ry - prev_y) < 7.0) {
                    if ((i & 1) == 0 || intens > 0.56) line(c, prev_x, prev_y, rx, ry, hem);
                } else {
                    plot(c, ix, iy, hem);
                }
                /* Subtle gossamer lower skirt shimmer on strongest silk folds */
                if (intens > 0.80 && (i % 3) == 0) {
                    plot(c, ix, iy + 2, INK_AURORA_DEEP);
                }
                prev_x = rx;
                prev_y = ry;
            } else if (!primary_band && intens > 0.42) {
                uint8_t hem = intens > 0.68 ? INK_AURORA_ROSE : INK_AURORA_VIOLET;
                if (prev_x >= 0.0 && hypot(rx - prev_x, ry - prev_y) < 7.0 && (i & 1) == 0) {
                    line(c, prev_x, prev_y, rx, ry, hem);
                } else {
                    plot(c, ix, iy, hem);
                }
                prev_x = rx;
                prev_y = ry;
            } else {
                prev_x = -1.0;
            }
        } else {
            prev_x = -1.0;
        }

        if (intens < 0.18) continue;

        /* Coherent slanted gossamer light-curtain shafts rising from the ribbon fold!
         * Each filament is an actual airy streak (irregular spacing, smooth upward taper). */
        double shaft_gate = hash2(i * 1.13, primary_band ? 601.0 : 617.0);
        if (shaft_gate > 0.34 + 0.52 * intens) continue;

        double h_jitter = 0.55 + 0.45 * noise1(u * 30.0 - t * 0.10 + (primary_band ? 0.0 : 11.0));
        int rh = iround(c->H * ray_scale * env * h_jitter);
        if (rh < 5) continue;

        /* Magnetic field lines gently fan & lean toward the ringed planet on the right */
        double lean = -0.14 + 0.38 * u;
        int stride = (intens > 0.76) ? 2 : 3;
        int start_off = 2 + (i & 1);
        for (int dy = start_off; dy < rh; dy += stride) {
            double p = (double)dy / rh;
            /* Keep individual vertical shafts airy & gossamer even inside tight 3D folds */
            if (p < 0.25 && (i & 1) && intens > 0.70) continue;
            if (p > 0.52 && hash2(i * 0.73, dy * 0.41) > (1.12 - p) * 1.32) continue;
            int sx = iround(rx + dy * lean);
            int sy = iround(ry - dy);
            if (sy < 2) break;

            uint8_t ink;
            if (primary_band) {
                if (p < 0.13 && intens > 0.62)       ink = INK_AURORA_GLOW;
                else if (p < 0.38)                   ink = INK_AURORA_TEAL;
                else if (p < 0.66)                   ink = INK_AURORA_VIOLET;
                else if (p < 0.84 && intens > 0.58)  ink = INK_AURORA_ROSE;
                else                                 ink = INK_AURORA_DEEP;
            } else {
                if (p < 0.28 && intens > 0.62)       ink = INK_AURORA_ROSE;
                else if (p < 0.62)                   ink = INK_AURORA_VIOLET;
                else                                 ink = INK_AURORA_DEEP;
            }
            plot(c, sx, sy, ink);
        }
    }
}

/*
 * Astral Night Aurora — twin interwoven 3D-folded magnetic silk curtains
 * bridging the starry vault from the western spires to the ringed planet,
 * trailed by drifting prism-starlight motes along a celestial flux stream.
 */
static void aurora(Ctx *c) {
    if (c->W < 100 || c->H < 56) return;

    double px = c->W * 0.96, py = c->H * 0.18, pr = 24.0;
    bool has_planet = planet_geom(c, &px, &py, &pr);
    double x_end = has_planet ? (px - pr * 0.62) : (c->W * 0.94);
    if (x_end < c->W * 0.45) x_end = c->W * 0.85;

    /* Secondary amethyst-rose veil first, then primary emerald-aqua-violet ribbon */
    aurora_ribbon(c, x_end, py, pr, has_planet, false);
    aurora_ribbon(c, x_end, py, pr, has_planet, true);

    /* Delicate magnetic stardust filaments arcing from the western ring tip into the aurora */
    if (has_planet) {
        double tilt = -0.34;
        double tip_x = px - 2.38 * pr * cos(tilt);
        double tip_y = py - 2.38 * pr * sin(tilt);
        for (int s = 0; s < 2; s++) {
            double ctrl_x = tip_x - (24.0 + s * 14.0) * c->s;
            double ctrl_y = tip_y - (10.0 - s * 16.0) * c->s + sin(c->t * 0.14 + s * 2.0) * 3.0 * c->s;
            double dst_x  = tip_x - (56.0 + s * 18.0) * c->s;
            double dst_y  = tip_y - (4.0  - s * 12.0) * c->s;
            int steps = 28;
            for (int k = 1; k < steps; k++) {
                double u = (double)k / steps, v = 1.0 - u;
                double flow = sin(u * 14.0 - c->t * 0.28 + s * 2.5);
                if (flow < 0.15) continue;
                int fx = iround(v * v * tip_x + 2.0 * v * u * ctrl_x + u * u * dst_x);
                int fy = iround(v * v * tip_y + 2.0 * v * u * ctrl_y + u * u * dst_y);
                plot(c, fx, fy, flow > 0.78 ? INK_AURORA_GLOW : (s == 0 ? INK_AURORA_TEAL : INK_AURORA_ROSE));
            }
        }
    }

    /* Enchanted prism-light motes slowly drifting along the astral stream */
    int n_motes = c->W / 24;
    if (n_motes < 10) n_motes = 10;
    if (n_motes > 24) n_motes = 24;
    for (int i = 0; i < n_motes; i++) {
        double u = fract(hash2(i, 503) + c->t * (0.0035 + 0.0035 * hash2(i, 509)));
        double env = smoothstep(0.04, 0.16, u) * smoothstep(1.0, 0.88, u);
        if (env < 0.3) continue;
        double tw = sin(c->t * (0.28 + 0.22 * hash2(i, 521)) + i * 2.3);
        if (tw < 0.42) continue;
        double mx = u * x_end;
        double s_curve = sin(u * M_PI * 1.65 - 0.55) * 0.068 * c->H;
        double mag_y = has_planet ? ((py + pr * 0.24) - c->H * 0.25) * pow(u, 2.3) * 0.88 : 0.0;
        double my = c->H * 0.25 - s_curve + mag_y - hash2(i, 523) * c->H * 0.12;
        if (my < 4.0) continue;
        plot(c, iround(mx), iround(my),
             tw > 0.86 ? INK_AURORA_GLOW : (i % 2 == 0 ? INK_AURORA_ROSE : INK_MAGIC));
    }
}

/*
 * Draws either the back half (front == false) or front half (front == true)
 * of the colossal planet's tilted Silverpoint crystalline ring system.
 * Uses crisp etched orbital rims + delicate translucent concentric grooves
 * (never solid carpets) so night stars breathe through the icy rings.
 */
static void planet_rings(Ctx *c, double px, double py, double R,
                         double ct, double st, double squash,
                         bool front, bool ghost) {
    /* Precise etched ring tracks (in units of R):
     *   C-ring (gossamer inner veil): 1.24, 1.33
     *   B-ring (luminous main ring):  1.43 (inner rim), 1.54, 1.65, 1.76, 1.87 (outer rim)
     *   Cassini Dark Division:        1.87 .. 2.04 (clean dark space!)
     *   A-ring (delicate outer ring): 2.04 (inner rim), 2.17, 2.30 (outer rim)
     *   F-ring (celestial shepherd):  2.46 (whisper-fine outer filament)
     */
    static const struct { double r; int kind; } tracks[] = {
        { 1.24, 0 }, /* inner C-ring veil */
        { 1.34, 0 },
        { 1.44, 2 }, /* B-ring inner luminous rim */
        { 1.54, 1 }, /* B-ring etched groove */
        { 1.65, 1 }, /* B-ring bright center groove */
        { 1.76, 1 }, /* B-ring etched groove */
        { 1.87, 2 }, /* B-ring outer rim (Cassini inner edge) */
        { 2.04, 2 }, /* A-ring inner rim (Cassini outer edge) */
        { 2.17, 1 }, /* A-ring delicate mid-track */
        { 2.31, 2 }, /* A-ring crisp outer rim */
        { 2.47, 3 }, /* F-ring gossamer astral dust filament */
    };
    enum { NT = sizeof(tracks) / sizeof(tracks[0]) };

    double a0 = front ? 0.0 : M_PI;
    double a1 = front ? M_PI : 2.0 * M_PI;

    /* For the front pass, carve a clean dark mask behind B-ring & A-ring where
     * they sweep across the planet's cloud bands so the 3D overlap reads razor-sharp. */
    if (front && !ghost) {
        static const double clear_spans[][2] = { { 1.40, 1.90 }, { 2.01, 2.35 } };
        for (int sp = 0; sp < 2; sp++) {
            double r0 = clear_spans[sp][0] * R, r1 = clear_spans[sp][1] * R;
            int steps = iround(r1 * M_PI * 1.15);
            if (steps < 48) steps = 48;
            for (double rr = r0; rr <= r1; rr += 1.15) {
                for (int i = 0; i <= steps; i++) {
                    double a = a0 + (a1 - a0) * i / steps;
                    double rx = rr * cos(a), ry = rr * sin(a) * squash;
                    int x = iround(px + rx * ct - ry * st);
                    int y = iround(py + rx * st + ry * ct);
                    if (hypot(x - px, y - py) <= R + 1.5) plot(c, x, y, INK_NONE);
                }
            }
        }
    }

    for (int t_idx = 0; t_idx < NT; t_idx++) {
        double rr = tracks[t_idx].r * R;
        int kind = tracks[t_idx].kind;
        int steps = iround(rr * M_PI * (kind == 2 ? 1.18 : 0.72));
        if (steps < 28) steps = 28;

        for (int i = 0; i <= steps; i++) {
            double a = a0 + (a1 - a0) * i / steps;
            double ca = cos(a), sa = sin(a);
            double rx = rr * ca, ry = rr * sa * squash;
            int x = iround(px + rx * ct - ry * st);
            int y = iround(py + rx * st + ry * ct);
            if ((unsigned)x >= (unsigned)c->W || (unsigned)y >= (unsigned)c->H) continue;

            /* Planet's night-side casts a realistic shadow across the back-right ring arc */
            bool in_shadow = (!front && ca > 0.24);

            if (ghost) {
                if (kind == 2 && (i % 3) == 0) plot(c, x, y, INK_FAINT);
                continue;
            }

            if (kind == 0) {
                /* Inner gossamer C-ring */
                if ((i % 3) == 0 && hash2(i, t_idx * 19.0) > 0.35) {
                    plot(c, x, y, in_shadow ? INK_FAINT : INK_PLANET_DARK);
                }
            } else if (kind == 3) {
                /* Outer F-ring braided astral dust filament */
                if ((i % 4) == 0 && hash2(i, 91.0) > 0.48) {
                    double gl = sin(c->t * 0.28 + a * 9.0);
                    plot(c, x, y, in_shadow ? INK_FAINT : (gl > 0.75 ? INK_AURORA_TEAL : INK_AURORA_DEEP));
                }
            } else if (kind == 2) {
                /* Crisp etched ring rims (inner/outer B & A ring edges) */
                if (in_shadow) {
                    if ((i % 2) == 0) plot(c, x, y, INK_PLANET_DARK);
                } else {
                    /* Slightly finer stipple on back rims so front rims pop into 3D foreground */
                    if (!front && (i % 3) == 2) continue;
                    bool hero_rim = (front && (t_idx == 2 || t_idx == 6));
                    plot(c, x, y, hero_rim ? INK_BRIGHT : INK_PLANET_RING);
                }
            } else {
                /* Airy concentric etched grooves inside B-ring & A-ring */
                if (in_shadow) {
                    if ((i % 4) == 0) plot(c, x, y, INK_FAINT);
                    continue;
                }
                int skip = (t_idx == 4) ? 2 : 3;
                if ((i % skip) != 0) continue;
                double sparkle = sin(c->t * 0.32 + a * 13.0 + t_idx * 2.1);
                if (sparkle > 0.94 && front) {
                    plot(c, x, y, INK_BRIGHT);
                } else {
                    plot(c, x, y, (t_idx == 4 && front) ? INK_PLANET_RING : INK_PLANET_BODY);
                }
            }
        }
    }
}

/*
 * Colossal Ringed Gas Giant looming just at the upper-right horizon —
 * etched crystalline multi-rings, engraved cloud belts, swirling storm eye,
 * polar aurora crown, and tiny orbiting shepherd moonlets.
 */
static void ringed_planet(Ctx *c) {
    double px, py, R;
    if (!planet_geom(c, &px, &py, &R)) return;

    const double tilt = -0.34; /* graceful -19.5 deg slant toward the citadel & aurora */
    const double ct = cos(tilt), st = sin(tilt);
    const double squash = 0.28;
    const bool ghost = c->day;

    /* 1. Back half of the tilted rings (curves cleanly behind the sphere) */
    planet_rings(c, px, py, R, ct, st, squash, false, ghost);

    /* 2. Solid sphere silhouette: occlude stars, aurora, and back rings inside the globe */
    int x0 = iround(px - R - 3), x1 = iround(px + R + 3);
    int y0 = iround(py - R - 3), y1 = iround(py + R + 3);
    if (x0 < 0) x0 = 0;
    if (y0 < 0) y0 = 0;
    if (x1 >= c->W) x1 = c->W - 1;
    if (y1 >= c->H) y1 = c->H - 1;

    /* Starlight illumination from upper-left (consistent with crescent moon) */
    const double lx = -0.72, ly = -0.44, lz = 0.53;

    for (int y = y0; y <= y1; y++) {
        for (int x = x0; x <= x1; x++) {
            double dx = (x - px) / R;
            double dy = (y - py) / R;
            double r2 = dx * dx + dy * dy;

            /* Subtle ethereal atmospheric scatter halo hugging the sunlit western limb */
            if (!ghost && r2 > 1.0 && r2 < 1.19) {
                double rad = sqrt(r2);
                double nx = dx / rad, ny = dy / rad;
                double limb_lit = nx * lx + ny * ly;
                if (limb_lit > 0.30 && hash2(x * 0.7, y * 0.7) < (limb_lit - 0.24) * 0.45) {
                    plot(c, x, y, limb_lit > 0.65 ? INK_AURORA_TEAL : INK_AURORA_VIOLET);
                }
                continue;
            }
            if (r2 > 1.0) continue;

            if (!ghost) plot(c, x, y, INK_NONE);

            double rad = sqrt(r2);
            double nz = sqrt(fmax(0.0, 1.0 - r2));
            double lit = dx * lx + dy * ly + nz * lz;

            /* Crisp planetary limb outline */
            if (rad > 1.0 - 1.35 / R) {
                if (ghost) {
                    if (lit > 0.12 && ((x + y) & 1) == 0) plot(c, x, y, INK_FAINT);
                } else if (lit > 0.20) {
                    plot(c, x, y, lit > 0.54 ? INK_BRIGHT : INK_PLANET_RING);
                } else if (lit > -0.10) {
                    plot(c, x, y, INK_PLANET_BODY);
                } else if (((x + y) % 3) == 0) {
                    plot(c, x, y, INK_PLANET_DARK);
                }
                continue;
            }

            if (ghost) continue;

            /* Planet-axial coordinates (u along equator, v along polar axis) */
            double pu = dx * ct + dy * st;
            double pv = -dx * st + dy * ct;

            /* Soft shadow cast by the front rings onto the lit equatorial cloud decks */
            double ring_sh_y = 0.30 * sqrt(fmax(0.0, 1.0 - pu * pu * 0.45));
            if (pv > ring_sh_y - 0.02 && pv < ring_sh_y + 0.10) continue;

            /* Shimmering polar aurora crown right at the planet's tilted north pole */
            if (pv < -0.76 && fabs(pu) < 0.48) {
                double crown = sin((pu * 7.0) + c->t * 0.22);
                if (crown > 0.18 && ((x + y) & 1) == 0) {
                    plot(c, x, y, crown > 0.68 ? INK_AURORA_GLOW : INK_AURORA_TEAL);
                    continue;
                }
            }

            /* Great swirling atmospheric storm eye tucked in the southern tropical belt */
            double sx = (pu + 0.36) / 0.18;
            double sy = (pv - 0.16) / 0.09;
            double sd = sx * sx + sy * sy;
            if (sd <= 1.0 && lit > 0.08) {
                if (sd > 0.58 || sd < 0.18) {
                    if (((x + y) & 1) == 0 || sd < 0.18) plot(c, x, y, sd < 0.18 ? INK_BRIGHT : INK_PLANET_RING);
                }
                continue;
            }

            /* Airy Silverpoint engraved latitude cloud belts curving with sphere curvature */
            double lat_warp = pv + 0.025 * sin(pu * 5.0 + pv * 4.0 + c->t * 0.03);
            double band_wave = sin(lat_warp * M_PI * 6.5);
            bool on_contour = fabs(band_wave) < 0.22;

            if (lit > 0.10) {
                if (on_contour) {
                    if (((x + y) & 1) == 0) {
                        plot(c, x, y, lit > 0.52 ? INK_PLANET_BODY : INK_PLANET_DARK);
                    }
                } else if (lit > 0.58 && band_wave > 0.68 && ((x * 2 + y) % 5) == 0) {
                    plot(c, x, y, INK_PLANET_RING);
                }
            } else if (lit > -0.20) {
                /* Subtle terminator shading */
                if (on_contour && ((x + y) % 3) == 0) plot(c, x, y, INK_PLANET_DARK);
            }
        }
    }

    /* 3. Front half of the tilted rings (sweeping cleanly across the planet's face) */
    planet_rings(c, px, py, R, ct, st, squash, true, ghost);

    /* 4. Orbiting shepherd moonlets (one outer luminous moonlet, one Cassini gap pearl) */
    if (!ghost && R >= 14.0) {
        /* Outer companion moonlet poised just beyond the western ring tip */
        double ma = M_PI + 0.13 + sin(c->t * 0.022) * 0.05;
        double mr = 2.66 * R;
        double mx = px + (mr * cos(ma) * ct - mr * sin(ma) * squash * st);
        double my = py + (mr * cos(ma) * st + mr * sin(ma) * squash * ct);
        int imx = iround(mx), imy = iround(my);
        if ((unsigned)imx < (unsigned)c->W && (unsigned)imy < (unsigned)c->H) {
            clear_rect(c, imx - 2, imy - 2, imx + 2, imy + 2);
            plot(c, imx, imy, INK_BRIGHT);
            plot(c, imx - 1, imy, INK_PLANET_RING);
            plot(c, imx, imy - 1, INK_PLANET_RING);
            plot(c, imx + 1, imy, INK_PLANET_DARK);
            plot(c, imx, imy + 1, INK_PLANET_DARK);
            if (sin(c->t * 0.25 + 1.1) > 0.15) {
                plot(c, imx - 2, imy, INK_FAINT);
                plot(c, imx, imy - 2, INK_FAINT);
            }
        }

        /* Tiny shepherd pearl gliding imperceptibly slowly through the Cassini division */
        double sa = 0.56 + c->t * 0.016;
        double sr = 1.955 * R;
        double sx = px + (sr * cos(sa) * ct - sr * sin(sa) * squash * st);
        double sy = py + (sr * cos(sa) * st + sr * sin(sa) * squash * ct);
        if (sin(sa) >= 0.0 || hypot(sx - px, sy - py) > R + 1.0) {
            plot(c, iround(sx), iround(sy), INK_MOON);
            plot(c, iround(sx) - 1, iround(sy), INK_PLANET_RING);
        }
    }
}

static void celestial(Ctx *c) {
    /* Serene crescent moon floating in the open sky between the alpine horn and session card */
    double mx = DX(c, 272), my = DY(c, 48);
    double r = 12.0 * c->s;
    if (r < 5.0) r = 5.0;
    if (c->day) {
        ring(c, mx, my, r, 1.0, 0.0, INK_MOON);
        ring(c, mx, my, r * 0.60, 2.0, c->t * 0.012, INK_MOON);
        int rays = 16;
        for (int i = 0; i < rays; i++) {
            double a = c->t * 0.01 + (double)i / rays * 2.0 * M_PI;
            double r0 = r + 3.0 * c->s, r1 = r + (i & 1 ? 5.0 : 8.0) * c->s;
            for (double rr = r0; rr <= r1; rr += 1.5) {
                plot(c, iround(mx + cos(a) * rr), iround(my + sin(a) * rr), INK_MOON);
            }
        }
        return;
    }
    for (int y = iround(my - r - 2); y <= iround(my + r + 2); y++) {
        for (int x = iround(mx - r - 2); x <= iround(mx + r + 2); x++) {
            double d1 = hypot(x - mx, y - my);
            double d2 = hypot(x - (mx + r * 0.44), y - (my - r * 0.14));
            if (d1 <= r && d2 >= r * 0.84 && (d1 > r - 1.3 || d2 < r * 0.84 + 1.3 || (x + y) % 2 == 0)) {
                plot(c, x, y, INK_MOON);
            }
        }
    }
    ring(c, mx, my, r + 5.5 * c->s, 4.5, c->t * 0.008, INK_FAINT);
    ring(c, mx, my, r + 11.0 * c->s, 7.5, -c->t * 0.006, INK_FAINT);
}

/* Meditative slow-drifting cumulus banks parting gently around the alpine peaks. */
static void clouds(Ctx *c) {
    int n = iround(c->W / (135.0 * c->s)) + (c->day ? 2 : 0);
    if (n < 3) n = 3;
    uint8_t rim = c->day ? INK_RIDGE : INK_MIST;
    for (int i = 0; i < n; i++) {
        double width = (46.0 + 28.0 * hash2(i, 13)) * c->s;
        double base = DY(c, (c->day ? 24.0 : 42.0) + 36.0 * hash2(i, 23));
        double spd = (0.22 + 0.18 * hash2(i, 31)) * c->s; /* ultra-calm drift */
        double margin = width;
        double wrap = c->W + 2.0 * margin;
        double x0 = fmod((i + 0.4 * hash2(i, 37)) / n * c->W + c->t * spd + margin, wrap);
        if (x0 < 0) x0 += wrap;
        x0 -= margin + width * 0.5;

        enum { LOBES = 5 };
        double lx[LOBES], lr[LOBES], ly[LOBES];
        for (int k = 0; k < LOBES; k++) {
            double u = (k + 0.5) / LOBES;
            double bulge = sin(u * M_PI);
            lx[k] = x0 + u * width + (hash2(i * 7 + k, 3) - 0.5) * width * 0.08;
            lr[k] = width * (0.11 + 0.10 * bulge + 0.04 * hash2(i * 7 + k, 5));
            ly[k] = base - lr[k] * (0.15 + 0.30 * bulge);
        }

        int left = iround(x0), right = iround(x0 + width);
        int prev_top = -1;
        for (int x = left; x <= right; x++) {
            double top = base;
            for (int k = 0; k < LOBES; k++) {
                double dx = x - lx[k];
                if (fabs(dx) <= lr[k]) {
                    double y = ly[k] - sqrt(lr[k] * lr[k] - dx * dx) * 0.72;
                    if (y < top) top = y;
                }
            }
            int ty = iround(top);
            if (ty >= iround(base)) { prev_top = -1; continue; }
            if (prev_top >= 0) line(c, x - 1, prev_top, x, ty, rim);
            else plot(c, x, ty, rim);
            if ((x + i) % 5 == 0 && ty + 3 < base - 1) plot(c, x, ty + 3, INK_FAINT);
            prev_top = ty;
        }
        for (int x = left + 3; x <= right - 3; x += 3) plot(c, x, iround(base), INK_FAINT);
    }
}

/* Slow drifting gossamer mist bands cradling the valley and waterfall chasm. */
static void valley_mist(Ctx *c) {
    int n = iround(c->W / (76.0 * c->s));
    if (n < 4) n = 4;
    for (int i = 0; i < n; i++) {
        double len = (28.0 + 34.0 * hash2(i, 151)) * c->s;
        double base = DY(c, 134.0 + 34.0 * hash2(i, 157));
        double spd = (0.18 + 0.16 * hash2(i, 163)) * c->s * (i & 1 ? -1.0 : 1.0);
        double wrap = c->W + 2.0 * len;
        double x0 = fmod(hash2(i, 167) * c->W + c->t * spd + len, wrap);
        if (x0 < 0) x0 += wrap;
        x0 -= len;
        for (int k = 0; k < iround(len); k += 2) {
            double u = k / len;
            double fade = sin(u * M_PI);
            if (hash2(i * 97 + k, 173) > fade) continue;
            int y = iround(base + sin(u * 5.0 + i) * 1.5 * c->s);
            plot(c, iround(x0 + k), y, INK_FAINT);
        }
    }
}

static void waterfall(Ctx *c, double dx, double dtop, double dbot, double dhalf) {
    int wx = DX(c, dx), topY = DY(c, dtop), botY = DY(c, dbot), hw = SZ(c, dhalf, 2);
    clear_rect(c, wx - hw, topY, wx + hw, botY);
    /* Curved rocky crest lip where the mountain gorge stream spills over */
    hline(c, wx - hw - 1, wx + hw + 1, topY, INK_RIDGE);
    for (int k = -hw; k <= hw; k++) {
        double speed = (3.4 + 1.8 * hash2(k, 83)) * c->s; /* calm, silky cascade */
        double period = (9.0 + 6.0 * hash2(k, 89)) * c->s;
        double off = c->t * speed + hash2(k, 97) * period;
        bool edge = k == -hw || k == hw;
        for (int y = topY + 1; y <= botY; y++) {
            double ph = fmod(y - off, period);
            if (ph < 0) ph += period;
            if (ph < period * (edge ? 0.35 : 0.58)) plot(c, wx + k, y, edge ? INK_MIST : INK_WATER);
        }
    }
    /* Gentle rising mist spray & luminous plunge pool where waterfall feeds the river */
    for (int i = 0; i < 32; i++) {
        double a = hash2(i, 101) * M_PI;
        double life = fract(c->t * 0.16 + hash2(i, 103));
        double rad = (hw + 2.0 + life * 11.0 * c->s) * (0.6 + 0.4 * hash2(i, 107));
        int px = iround(wx + cos(a) * rad * (i & 1 ? 1 : -1));
        int py = iround(botY - sin(a) * rad * 0.35 * (1.0 - life));
        plot(c, px, py, life < 0.45 ? INK_WATER : (life < 0.72 ? INK_MIST : INK_FAINT));
    }
}

static void river(Ctx *c) {
    int y0 = DY(c, 190), y1 = DY(c, DESIGN_H);
    for (int y = y0; y < y1 && y < c->H; y++) {
        double dy = (y - c->oy) / c->s;
        double p = (dy - 190.0) / (DESIGN_H - 190.0);
        double rx = 224.0 - sin(p * 3.3) * 40.0 - p * 34.0;
        double rw = 7.0 + p * 26.0;
        int l = DX(c, rx - rw), r = DX(c, rx + rw);
        hline(c, l, r, y, INK_NONE);
        plot(c, l, y, INK_MIST);
        plot(c, r, y, INK_MIST);
        if ((y & 1) == 0) {
            for (int g = 0; g < 3; g++) {
                double seed = y * 3.0 + g;
                double tw = sin(c->t * (0.28 + 0.22 * hash2(seed, 5)) + hash2(seed, 7) * 6.283);
                if (tw < 0.50) continue;
                int gx = DX(c, rx + (hash2(seed, 11) * 2.0 - 1.0) * rw * 0.78);
                int gl = SZ(c, 0.8 + 1.6 * hash2(seed, 13), 1);
                hline(c, gx - gl, gx + gl, y, tw > 0.88 ? INK_BRIGHT : INK_WATER);
            }
        }
    }
}

static void lantern_trail(Ctx *c, double dgate, double dbase) {
    for (int i = 0; i < 8; i++) {
        double p = i / 7.0;
        int lx = DX(c, dgate + sin(p * 4.2) * 22.0 + p * 18.0);
        int ly = DY(c, dbase + 11.0 + p * 42.0);
        bool lit = !c->day && noise1(c->t * 0.16 + i * 3.1) > 0.12;
        plot(c, lx, ly, lit ? INK_TORCH : INK_MIST);
        plot(c, lx + 1, ly, INK_FAINT);
    }
}

/* Graceful articulated winged dragon soaring cleanly through open sky. */
static void dragon(Ctx *c, double cx, double cy, double s, int dir, double phase, double amp) {
#define DP(xx, yy) (cx + (xx) * s * dir), (cy + (yy) * s)
    double flap = sin(phase) * amp;
    double sway = sin(c->t * 0.34) * 1.4;

    static const double spine[][3] = {
        { -27, 5, 0.0 }, { -21, 4, 0.8 }, { -15, 2, 1.6 }, { -9, 0.6, 2.8 }, { -4, 0, 3.6 },
        { 1, -0.6, 3.4 }, { 4, -2.2, 2.2 }, { 6.5, -5.0, 1.6 }, { 9.0, -7.4, 1.5 },
    };
    enum { N = sizeof(spine) / sizeof(spine[0]) };
    double px[N], py[N];
    for (int i = 0; i < N; i++) {
        double tail = i < 4 ? (4 - i) / 4.0 : 0.0;
        px[i] = spine[i][0];
        py[i] = spine[i][1] + sway * tail * tail;
    }
    for (int i = 0; i + 1 < N; i++) {
        double h0 = spine[i][2] * 0.5, h1 = spine[i + 1][2] * 0.5;
        line(c, DP(px[i], py[i] - h0), DP(px[i + 1], py[i + 1] - h1), INK_BRIGHT);
        line(c, DP(px[i], py[i] + h0), DP(px[i + 1], py[i + 1] + h1), INK_WALL);
        if (i >= 2 && i <= 6) {
            plot(c, iround(cx + (px[i] + 0.5) * s * dir), iround(cy + (py[i] - h0 - 1.0) * s), INK_RIDGE);
        }
    }
    /* Barbed tail spade */
    line(c, DP(px[0], py[0]), DP(px[0] - 3.0, py[0] - 1.8), INK_BRIGHT);
    line(c, DP(px[0], py[0]), DP(px[0] - 3.0, py[0] + 1.8), INK_BRIGHT);
    line(c, DP(px[0] - 3.0, py[0] - 1.8), DP(px[0] - 1.6, py[0]), INK_RIDGE);
    line(c, DP(px[0] - 3.0, py[0] + 1.8), DP(px[0] - 1.6, py[0]), INK_RIDGE);

    /* Horned head + ember eye */
    line(c, DP(9.0, -8.2), DP(11.5, -9.0), INK_BRIGHT);
    line(c, DP(11.5, -9.0), DP(16.0, -7.8), INK_BRIGHT);
    line(c, DP(9.4, -6.7), DP(15.2, -6.4), INK_WALL);
    line(c, DP(16.0, -7.8), DP(15.2, -6.4), INK_BRIGHT);
    line(c, DP(10.4, -8.8), DP(6.6, -12.2), INK_BRIGHT);
    line(c, DP(11.6, -8.9), DP(8.8, -11.6), INK_RIDGE);
    plot(c, iround(cx + 12.4 * s * dir), iround(cy - 8.0 * s), c->day ? INK_BRIGHT : INK_TORCH);

    /* Tucked talons */
    line(c, DP(-6, 1.2), DP(-4.5, 3.6), INK_WALL);
    line(c, DP(-4.5, 3.6), DP(-2.8, 3.9), INK_WALL);
    line(c, DP(1.2, 0.8), DP(2.6, 2.8), INK_WALL);
    line(c, DP(2.6, 2.8), DP(4.0, 2.9), INK_WALL);

    /* Far wing */
    double fs = sin(phase - 0.4) * amp;
    double fel = -3.5 - 4.5 * fs, ftip = -8.0 - 9.0 * fs;
    line(c, DP(2.0, -2.0), DP(4.5, fel), INK_RIDGE);
    line(c, DP(4.5, fel), DP(-3.0, ftip), INK_RIDGE);
    line(c, DP(-3.0, ftip), DP(-1.0, fel * 0.4 - 1.0), INK_MIST);
    line(c, DP(-1.0, fel * 0.4 - 1.0), DP(0.5, -1.6), INK_MIST);

    /* Near wing with four bat-wing fingers & scalloped membrane */
    double elbow_y = -3.5 - 4.5 * flap;
    double wrist_y = -6.0 - 7.0 * flap;
    double tip_y = -9.0 - 11.0 * flap;
    double ex = -2.5, wx = -7.5;
    double fx[4] = { -21.0, -18.5, -14.5, -9.5 };
    double fy[4] = { tip_y, tip_y * 0.62 + 1.5, tip_y * 0.28 + 2.8, 2.8 };
    line(c, DP(0.0, -1.4), DP(ex, elbow_y), INK_BRIGHT);
    line(c, DP(ex, elbow_y), DP(wx, wrist_y), INK_BRIGHT);
    line(c, DP(wx, wrist_y), DP(fx[0], fy[0]), INK_BRIGHT);
    for (int i = 1; i < 4; i++) line(c, DP(wx, wrist_y), DP(fx[i], fy[i]), INK_WALL);
    double prev_x = fx[0], prev_y = fy[0];
    for (int i = 1; i <= 4; i++) {
        double nx = i < 4 ? fx[i] : -3.0, ny = i < 4 ? fy[i] : 1.2;
        double mx = (prev_x + nx) * 0.5 + (wx - (prev_x + nx) * 0.5) * 0.22;
        double my = (prev_y + ny) * 0.5 + (wrist_y - (prev_y + ny) * 0.5) * 0.22;
        line(c, DP(prev_x, prev_y), DP(mx, my), INK_RIDGE);
        line(c, DP(mx, my), DP(nx, ny), INK_RIDGE);
        prev_x = nx;
        prev_y = ny;
    }
#undef DP
}

static void dragons(Ctx *c) {
    /* Great dragon soaring slowly high across the open starry vault — safely above moon & peaks! */
    double margin = 46.0 * c->s;
    double wrap = c->W + 2.0 * margin;
    double x = fmod(DX(c, 325) - c->t * 1.9 * c->s, wrap);
    if (x < 0) x += wrap;
    x -= margin;
    double glide = smoothstep(-0.25, 0.45, sin(c->t * 0.09));
    double amp = 0.20 + 0.75 * glide;
    double y = DY(c, 19) + sin(c->t * 0.14) * 2.5 * c->s + sin(c->t * 0.05) * 3.0 * c->s;
    if (y < 22.0) y = 22.0; /* stay cleanly below the top header bar */
    double size = 1.22 * c->s, phase = c->t * 0.92;
    c->halo = SZ(c, 1.2, 1);
    dragon(c, x, y, size, -1, phase, amp);
    c->halo = 0;
    dragon(c, x, y, size, -1, phase, amp);

    /* Distant smaller dragon lazily circling the towering central alpine peak */
    if (c->s >= 0.60) {
        double a = c->t * 0.045;
        double wx = DX(c, 206) + cos(a) * 34.0 * c->s;
        double wy = DY(c, 52) + sin(a) * 5.0 * c->s;
        int dir = sin(a) > 0 ? -1 : 1;
        c->halo = 1;
        dragon(c, wx, wy, 0.48 * c->s, dir, c->t * 1.45, 0.72);
        c->halo = 0;
        dragon(c, wx, wy, 0.48 * c->s, dir, c->t * 1.45, 0.72);
    }
}

static void fireflies(Ctx *c) {
    int n = c->W / 24;
    if (n < 10) n = 10;
    int ymin = DY(c, 168), ymax = DY(c, 218);
    for (int i = 0; i < n; i++) {
        double fx = fmod(hash2(i, 41) * c->W + sin(c->t * 0.06 + i * 2.0) * 14.0 * c->s + c->W, (double)c->W);
        double fy = ymin + hash2(i, 53) * (ymax - ymin) + cos(c->t * 0.08 + i) * 4.0 * c->s;
        if (sin(c->t * 0.28 + i * 1.7) > 0.25) {
            plot(c, iround(fx), iround(fy), i % 3 == 0 ? INK_MAGIC : INK_TORCH);
        }
    }
}

static void birds(Ctx *c) {
    for (int i = 0; i < 6; i++) {
        double wrap = c->W + 40.0;
        double bx = fmod(DX(c, 110 + i * 24.0) + c->t * (1.5 + (i % 3) * 0.2) * c->s, wrap) - 20.0;
        double by = DY(c, 26 + (i % 3) * 10.0) + sin(c->t * 0.35 + i) * 2.0 * c->s;
        int flap = sin(c->t * 1.5 + i * 1.3) > 0 ? -1 : 1;
        int ix = iround(bx), iy = iround(by);
        plot(c, ix, iy, INK_BRIGHT);
        plot(c, ix - 1, iy + flap, INK_RIDGE);
        plot(c, ix - 2, iy + flap + (flap > 0 ? 0 : 1), INK_MIST);
        plot(c, ix + 1, iy + flap, INK_RIDGE);
        plot(c, ix + 2, iy + flap + (flap > 0 ? 0 : 1), INK_MIST);
    }
}

/* Lush layered pine valley: faint distant treeline below the cliff + rich foreground conifers. */
static void pine_valley(Ctx *c) {
    /* 1. Faint distant foothill conifers nestled along the lower crag & valley slopes */
    double dmin = (0 - c->ox) / c->s, dmax = (c->W - c->ox) / c->s;
    for (double dx = dmin - 8.0; dx < dmax + 8.0; dx += 9.5) {
        if (dx > 186.0 && dx < 252.0) continue; /* leave river canyon open */
        double h = hash2(floor(dx), 211);
        if (h < 0.35) continue;
        double by = valley_hill_profile(dx) + 8.0 + 7.0 * hash2(floor(dx), 217);
        pine(c, dx + (h - 0.5) * 4.0, by, 7.0 + 6.0 * h, INK_FAINT);
    }

    /* 2. Organic clustered conifer groves (varied heights + natural clearings, never fenceposts) */
    static const double left_grove[][3] = {
        { 5, 217, 29 }, { 13, 220, 21 }, { 22, 215, 25 }, { 34, 214, 16 },
        { 54, 218, 22 }, { 63, 215, 15 }, { 78, 221, 13 },
    };
    for (size_t i = 0; i < sizeof(left_grove) / sizeof(left_grove[0]); i++) {
        pine(c, left_grove[i][0], left_grove[i][1], left_grove[i][2], INK_PINE);
    }

    static const double right_grove[][3] = {
        { 284, 212, 16 }, { 292, 215, 22 }, { 301, 213, 14 },
        { 322, 217, 25 }, { 331, 219, 18 }, { 340, 214, 28 },
        { 364, 218, 21 }, { 374, 220, 27 }, { 384, 215, 17 },
    };
    for (size_t i = 0; i < sizeof(right_grove) / sizeof(right_grove[0]); i++) {
        pine(c, right_grove[i][0], right_grove[i][1], right_grove[i][2], INK_PINE);
    }

    /* Seamless clustered conifer extension on ultrawide displays */
    for (double dx = -9.0; dx > dmin - 24.0; dx -= 14.0) {
        double h = hash2(dx, 61);
        if (h < 0.25) continue;
        pine(c, dx + (h - 0.5) * 5.0, 211.0 + 10.0 * hash2(dx, 67), 14.0 + 16.0 * h, INK_PINE);
    }
    for (double dx = 398.0; dx < dmax + 24.0; dx += 13.5) {
        double h = hash2(dx, 71);
        if (h < 0.22) continue;
        pine(c, dx + (h - 0.5) * 5.0, 210.0 + 11.0 * hash2(dx, 73), 14.0 + 16.0 * h, INK_PINE);
    }
}

/* ---------------------------------------------------------------------------
 * The Ancient, Tiered, Opulent Gothic Citadel
 * ------------------------------------------------------------------------- */

static void citadel(Ctx *c) {
    const double base = 162.0;

    /* --- Layer 1: Distant upper acropolis needles & astral dome (depth = 2) --- */
    tower(c, 84,  base - 40, 4.2, 24, 22, &(TowerSpec){ .depth = 2, .concave = true, .finial = 5 });
    tower(c, 114, base - 42, 6.2, 22, 8,  &(TowerSpec){ .depth = 2, .domed = true, .cornice = true });
    tower(c, 134, base - 42, 4.5, 28, 25, &(TowerSpec){ .depth = 2, .concave = true, .finial = 6, .flag = 5, .flag_phase = 1.1 });
    tower(c, 164, base - 30, 3.8, 22, 18, &(TowerSpec){ .depth = 2, .concave = true, .finial = 4 });

    /* --- Layer 2: Upper Inner Cathedral Nave, Flying Buttresses & High Keep (depth = 1/0) --- */
    cathedral_nave(c, 88, 148, base - 29, 22, 10);

    /* Single high dramatic arched sky-bridge linking the Astronomy Spire & Eastern Owlery cleanly */
    if (c->s >= 0.72) sky_walk(c, 113, 154, base - 50, 5, INK_RIDGE, INK_MTN);

    /* Soaring Central Astronomy Spire (openwork belfry lantern, bartizans, crocketed spire, tattered banner) */
    static const Lancet astro[] = { { -3, 18, 4, 2 }, { 3, 18, 4, 3 }, { 0, 27, 5, 4 } };
    tower(c, 104, base - 42, 8.2, 37, 33, &(TowerSpec){
        .depth = 0, .cornice = true, .concave = true, .collar = true, .crockets = true,
        .bartizan_l = true, .bartizan_r = true, .finial = 8, .flag = 9, .flag_phase = 0.0,
        .lancets = astro, .n_lancets = 3 });
    if (c->s >= 0.72) belfry_lantern(c, 104, base - 77, 7.2, 7.0);

    /* Western Cathedral Bell-Keep */
    static const Lancet bell[] = { { -3, 8, 4.5, 5 }, { 3, 8, 4.5, 6 }, { 0, 20, 5, 7 }, { 0, 32, 4, 8 } };
    tower(c, 66, base - 18, 8.5, 44, 28, &(TowerSpec){
        .depth = 0, .cornice = true, .concave = true, .collar = true, .crockets = true,
        .bartizan_l = true, .finial = 7, .flag = 7, .flag_phase = 1.6,
        .lancets = bell, .n_lancets = 4 });

    /* Inner Eastern Spire Keep */
    static const Lancet inner_e[] = { { 0, 8, 4, 14 }, { 0, 19, 4, 15 } };
    tower(c, 142, base - 25, 5.5, 30, 22, &(TowerSpec){
        .depth = 1, .cornice = true, .concave = true, .finial = 5, .flag = 5, .flag_phase = 0.7,
        .lancets = inner_e, .n_lancets = 2 });

    /* --- Layer 3: Mid-Tier Terraced Arcade & Owlery Tower --- */
    terraced_arcade(c, 52, 170, base - 28, base - 15);

    static const Lancet owl[] = { { 0, 7, 4.5, 11 }, { 0, 18, 4, 12 }, { 0, 29, 4, 13 } };
    tower(c, 162, base - 12, 7.2, 40, 26, &(TowerSpec){
        .depth = 0, .cornice = true, .concave = true, .collar = true, .crockets = true,
        .bartizan_r = true, .finial = 6, .flag = 6, .flag_phase = 2.4,
        .lancets = owl, .n_lancets = 3 });

    static const Lancet west_sub[] = { { 0, 8, 3.5, 9 }, { 0, 18, 3, 10 } };
    tower(c, 48, base - 14, 4.8, 28, 19, &(TowerSpec){
        .depth = 1, .cornice = true, .concave = true, .finial = 5, .lancets = west_sub, .n_lancets = 2 });

    /* --- Layer 4: Staggered 3-Tier Outer Bailey, Crumbled Ruin Wing & Twin-Turret Barbican --- */
    outer_bailey(c, base, 114);

    /* Ancient crumbled ruin archway standing sentinel on the far-left rocky cliff spur */
    if (c->s >= 0.72) ruined_arch(c, 19, base + 6);

    /* Far-left haggard crumbled ancient bastion (centuries of age!) */
    static const Lancet ruin_l[] = { { 0, 10, 3.5, 16 } };
    tower(c, 38, base + 5, 6.0, 27, 0, &(TowerSpec){
        .depth = 0, .ruined = true, .lancets = ruin_l, .n_lancets = 1 });

    /* Right corner bailey turret anchoring the viaduct */
    static const Lancet cr[] = { { 0, 7, 3.5, 17 } };
    tower(c, 182, base + 5, 6.0, 27, 18, &(TowerSpec){
        .depth = 0, .cornice = true, .concave = true, .finial = 5, .lancets = cr, .n_lancets = 1 });

    /* --- Soaring 4-Arch Gothic Viaduct + Eastern Cliff Watch-Spire + Distant Ruin --- */
    viaduct(c, 188, 268, base - 6, base + 30, 4);

    static const Lancet watch[] = { { 0, 8, 4, 18 }, { 0, 18, 4, 19 } };
    tower(c, 274, base + 20, 6.8, 34, 23, &(TowerSpec){
        .depth = 0, .cornice = true, .concave = true, .crockets = true, .bartizan_r = true,
        .finial = 6, .flag = 6, .flag_phase = 3.1, .lancets = watch, .n_lancets = 2 });

    static const Lancet obs[] = { { 0, 6, 3, 20 } };
    tower(c, 308, base + 14, 4.0, 18, 14, &(TowerSpec){
        .depth = 2, .concave = true, .finial = 4, .lancets = obs, .n_lancets = 1 });

    river(c);
    waterfall(c, 224, base + 2, 198, 3.8);
    lantern_trail(c, 114, base);
}

/* ---------------------------------------------------------------------------
 * Public API
 * ------------------------------------------------------------------------- */

void scene_init(Scene *sc) {
    memset(sc, 0, sizeof(*sc));
}

void scene_free(Scene *sc) {
    free(sc->px);
    memset(sc, 0, sizeof(*sc));
}

static Rgb rgb(uint8_t r, uint8_t g, uint8_t b) { return (Rgb){ r, g, b, true }; }

void scene_build_palette(Scene *sc, const Theme *t, bool daytime, double fade) {
    Rgb bg = t->bg.valid ? t->bg : rgb(28, 32, 45);
    Rgb fg = t->fg.valid ? t->fg : rgb(205, 214, 244);
    const Rgb *a = t->ansi;
    Rgb cool = theme_mix(fg, a[4], 0.16);
    double lift = daytime ? 0.05 : 0.0;

    sc->ink[INK_NONE]          = bg;
    sc->ink[INK_FAINT]         = theme_mix(bg, fg, 0.16 + lift);
    sc->ink[INK_AURORA_DEEP]   = theme_mix(bg, theme_mix(a[4], a[5], 0.55), 0.34);
    sc->ink[INK_AURORA_VIOLET] = theme_mix(bg, theme_mix(a[5], a[4], 0.22), 0.62);
    sc->ink[INK_AURORA_ROSE]   = theme_mix(bg, theme_mix(a[5], a[1], 0.34), 0.66);
    sc->ink[INK_AURORA_TEAL]   = theme_mix(bg, theme_mix(a[6], a[2], 0.42), 0.72);
    sc->ink[INK_AURORA_GLOW]   = theme_mix(bg, theme_mix(theme_mix(a[6], a[2], 0.32), fg, 0.38), 0.90);
    sc->ink[INK_MIST]          = theme_mix(bg, cool, 0.29 + lift);
    sc->ink[INK_PLANET_DARK]   = theme_mix(bg, theme_mix(a[5], a[4], 0.45), 0.32 + lift);
    sc->ink[INK_PLANET_BODY]   = theme_mix(bg, theme_mix(fg, theme_mix(a[5], a[3], 0.48), 0.44), 0.60 + lift);
    sc->ink[INK_PLANET_RING]   = theme_mix(bg, theme_mix(fg, a[3], 0.38), 0.80);
    sc->ink[INK_MTN]           = theme_mix(bg, theme_mix(fg, a[4], 0.28), 0.41 + lift);
    sc->ink[INK_PINE]          = theme_mix(bg, theme_mix(fg, a[2], 0.28), 0.37 + lift);
    sc->ink[INK_RIDGE]         = theme_mix(bg, cool, 0.56 + lift);
    sc->ink[INK_WALL]          = theme_mix(bg, cool, 0.64);
    sc->ink[INK_WATER]         = theme_mix(bg, theme_mix(a[4], a[6], 0.55), 0.82);
    sc->ink[INK_DRAGON]        = theme_mix(bg, fg, 0.74);
    sc->ink[INK_BRIGHT]        = theme_mix(bg, fg, 0.90);
    sc->ink[INK_MOON]          = theme_mix(fg, a[3], daytime ? 0.62 : 0.38);
    sc->ink[INK_MAGIC]         = theme_mix(bg, theme_mix(a[4], a[5], 0.35), 0.88);
    sc->ink[INK_FLAG]          = theme_mix(bg, a[1], 0.82);
    sc->ink[INK_TORCH]         = theme_mix(a[3], a[1], 0.30);

    if (fade < 1.0) {
        double f = fade < 0.0 ? 0.0 : fade;
        for (int i = 1; i < INK_COUNT; i++) sc->ink[i] = theme_mix(bg, sc->ink[i], f);
    }

    static const int ansi[INK_COUNT] = {
        [INK_NONE] = 39, [INK_FAINT] = 90,
        [INK_AURORA_DEEP] = 34, [INK_AURORA_VIOLET] = 35, [INK_AURORA_ROSE] = 95,
        [INK_AURORA_TEAL] = 36, [INK_AURORA_GLOW] = 96,
        [INK_MIST] = 90,
        [INK_PLANET_DARK] = 90, [INK_PLANET_BODY] = 35, [INK_PLANET_RING] = 33,
        [INK_MTN] = 90, [INK_PINE] = 32,
        [INK_RIDGE] = 37, [INK_WALL] = 37, [INK_WATER] = 34, [INK_DRAGON] = 37, [INK_BRIGHT] = 97,
        [INK_MOON] = 93, [INK_MAGIC] = 35, [INK_FLAG] = 31, [INK_TORCH] = 33,
    };
    memcpy(sc->ink_ansi, ansi, sizeof(ansi));
}

void scene_render(Scene *sc, const SceneLayout *lay, double t) {
    int W = lay->cols * 2, H = lay->rows * 4;
    if (W <= 0 || H <= 0) return;
    size_t need = (size_t)W * (size_t)H;
    if (need > sc->cap) {
        uint8_t *np = realloc(sc->px, need);
        if (!np) return;
        sc->px = np;
        sc->cap = need;
    }
    sc->W = W;
    sc->H = H;
    memset(sc->px, INK_NONE, need);

    int aw = lay->area_cols * 2, ah = lay->area_rows * 4;
    if (aw <= 0) aw = W;
    if (ah <= 0) ah = H;
    int top_pad = 12; /* leave 3 rows clear at top so header always floats in open sky */
    double s = fmin(aw / FIT_W, (ah - top_pad) / DESIGN_H);
    if (s <= 0.05) return;

    Ctx c = {
        .px = sc->px, .W = W, .H = H, .s = s, .t = t, .day = lay->daytime,
        .ox = floor((aw - FIT_W * s) * 0.5),
        .oy = floor(ah - DESIGN_H * s),
    };

    if (c.day) {
        birds(&c);
    } else {
        stars(&c);
        aurora(&c);
        shooting_star(&c);
    }
    ringed_planet(&c);
    celestial(&c);
    clouds(&c);
    mountain_range(&c, sierra_profile, INK_MIST, INK_FAINT, INK_FAINT, 11, false);
    mountain_range(&c, main_peak_profile, INK_RIDGE, INK_MTN, INK_FAINT, 3, true);
    valley_mist(&c);
    mountain_range(&c, valley_hill_profile, INK_MTN, INK_FAINT, INK_FAINT, 19, false);
    citadel_spur(&c);
    citadel(&c);
    pine_valley(&c);
    dragons(&c);
    if (!c.day) fireflies(&c);

    for (int i = 0; i < lay->n_holes; i++) {
        const SceneHole *h = &lay->holes[i];
        clear_rect(&c, (h->x - 1) * 2, (h->y - 1) * 4, (h->x - 1 + h->w) * 2 - 1, (h->y - 1 + h->h) * 4 - 1);
    }
}

void scene_blit(const Scene *sc, Screen *scr, const Theme *t) {
    if (!sc->px || !scr->back) return;
    static const uint8_t bits[4][2] = { { 0x01, 0x08 }, { 0x02, 0x10 }, { 0x04, 0x20 }, { 0x40, 0x80 } };

    CellStyle styles[INK_COUNT];
    for (int i = 0; i < INK_COUNT; i++) {
        styles[i] = style_make(t, sc->ink[i], sc->ink_ansi[i], (Rgb){ 0 }, 49, ATTR_NONE);
    }

    int cols = sc->W / 2 < scr->cols ? sc->W / 2 : scr->cols;
    int rows = sc->H / 4 < scr->rows ? sc->H / 4 : scr->rows;
    for (int r = 0; r < rows; r++) {
        for (int col = 0; col < cols; col++) {
            uint8_t mask = 0, top = INK_NONE;
            for (int dy = 0; dy < 4; dy++) {
                const uint8_t *row = &sc->px[(r * 4 + dy) * sc->W + col * 2];
                for (int dx = 0; dx < 2; dx++) {
                    uint8_t ink = row[dx];
                    if (!ink) continue;
                    mask |= bits[dy][dx];
                    if (ink > top) top = ink;
                }
            }
            if (!mask) continue;
            char glyph[3] = { (char)0xE2, (char)(0xA0 | (mask >> 6)), (char)(0x80 | (mask & 0x3F)) };
            screen_set_cell(scr, col + 1, r + 1, glyph, 3, 1, styles[top]);
        }
    }
}
