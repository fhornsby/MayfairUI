#ifndef MAYFAIR_WEB_H
#define MAYFAIR_WEB_H

#include <stdbool.h>
#include <stdint.h>

typedef struct MWView MWView;

// Borrowed from the browser until the next call to mw_pump().
typedef struct {
    const uint32_t *pixels;
    unsigned width, height;
    uint64_t serial;
} MWFrame;

typedef struct {
    const char *uri, *title, *error;
    double progress;
    bool loading, can_go_back, can_go_forward;
} MWState;

enum MWModifier {
    MW_CONTROL = 1 << 0,
    MW_SHIFT = 1 << 1,
    MW_ALT = 1 << 2,
    MW_META = 1 << 3
};

enum MWButton {
    MW_BUTTON_NONE,
    MW_BUTTON_PRIMARY,
    MW_BUTTON_SECONDARY,
    MW_BUTTON_MIDDLE
};

enum MWMouseEvent {
    MW_MOUSE_MOVE,
    MW_MOUSE_DOWN,
    MW_MOUSE_UP,
    MW_MOUSE_LEAVE
};

MWView *mw_create(void);
void mw_destroy(MWView *);
void mw_destroy_later(MWView *);
bool mw_pump(void);
void mw_viewport(MWView *, unsigned width, unsigned height, float scale);
void mw_activity(MWView *, bool visible, bool focused);
MWFrame mw_frame(MWView *);
MWState mw_state(MWView *);
void mw_load(MWView *, const char *uri);
void mw_load_html(MWView *, const char *html, const char *base_uri);
void mw_back(MWView *);
void mw_forward(MWView *);
void mw_reload(MWView *);
void mw_stop(MWView *);
bool mw_key(MWView *, uint32_t key, bool pressed, unsigned mods);
void mw_mouse(MWView *, enum MWMouseEvent, enum MWButton, float x, float y, unsigned mods);
void mw_scroll(MWView *, float x, float y, float dx, float dy, unsigned mods);

#endif
