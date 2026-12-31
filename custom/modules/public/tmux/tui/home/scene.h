#ifndef TMUX_TUI_HOME_SCENE_H
#define TMUX_TUI_HOME_SCENE_H

#include "../common/screen.h"
#include "../common/theme.h"

#include <stdbool.h>
#include <stdint.h>

/* Ink tones, ordered so a higher value wins when several share one Braille cell. */
typedef enum {
    INK_NONE = 0,
    INK_FAINT,
    INK_AURORA_DEEP,
    INK_AURORA_VIOLET,
    INK_AURORA_ROSE,
    INK_AURORA_TEAL,
    INK_AURORA_GLOW,
    INK_MIST,
    INK_PLANET_DARK,
    INK_PLANET_BODY,
    INK_PLANET_RING,
    INK_MTN,
    INK_PINE,
    INK_RIDGE,
    INK_WALL,
    INK_WATER,
    INK_DRAGON,
    INK_BRIGHT,
    INK_MOON,
    INK_MAGIC,
    INK_FLAG,
    INK_TORCH,
    INK_COUNT
} Ink;

/* 1-based cell rectangle kept free of scenery (header text, session card, ...). */
typedef struct {
    int x, y, w, h;
} SceneHole;

#define SCENE_MAX_HOLES 4

typedef struct {
    int       cols, rows;   /* full cell grid */
    int       area_cols;    /* width (from the left) the citadel is fitted into */
    int       area_rows;    /* height (from the top) the citadel is fitted into */
    bool      daytime;
    SceneHole holes[SCENE_MAX_HOLES];
    int       n_holes;
} SceneLayout;

typedef struct {
    uint8_t *px;            /* W x H Braille sub-pixel canvas of Ink values */
    int      W, H;
    size_t   cap;
    Rgb      ink[INK_COUNT];
    int      ink_ansi[INK_COUNT];
} Scene;

void scene_init(Scene *sc);
void scene_free(Scene *sc);

/* Derives the ink palette from the live terminal theme. `fade` in [0,1] blends from bg to full. */
void scene_build_palette(Scene *sc, const Theme *t, bool daytime, double fade);

/* Paints the whole landscape for time `t` (seconds) into the sub-pixel canvas. */
void scene_render(Scene *sc, const SceneLayout *lay, double t);

/* Packs the canvas into Braille cells of the screen back buffer. */
void scene_blit(const Scene *sc, Screen *scr, const Theme *t);

#endif /* TMUX_TUI_HOME_SCENE_H */
