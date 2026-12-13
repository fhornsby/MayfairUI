#ifndef MAYFAIR_WEB_H
#define MAYFAIR_WEB_H

#include <stdbool.h>
#include <stdint.h>

typedef struct MWView MWView;

/*
    A page's newest frame, as WebKit's UI process handed it over. Exactly one of texture and
    pixels is set:

    texture  A WGPUTexture on the device given to mw_init: the GPU buffer WebKit drew the page into,
             imported with no copy (BGRA8Unorm or RGBA8Unorm, premultiplied). The view keeps it, one
             per buffer WebKit draws into in turn; add a reference to keep it longer.
    pixels   Premultiplied BGRA (little-endian ARGB8888) in shared memory, `stride` bytes a row.
             Borrowed until mw_frame_copied() or the next mw_pump().

    damage is the part that changed since the frame before, in the frame's pixels; the whole
    frame if WebKit didn't say. Both stay the same until a new frame arrives, when serial changes.
*/
typedef struct {
    uint64_t serial;
    unsigned width, height;
    void *texture;
    const void *pixels;
    unsigned stride;
    unsigned damage_x, damage_y, damage_width, damage_height;
    bool rgba; // the texture's channels are RGBA rather than BGRA
} MWFrame;

typedef struct {
    const char *uri, *title, *error, *cursor;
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

enum MWScroll {
    MW_SCROLL_WHEEL,    // notches of a mouse wheel
    MW_SCROLL_TOUCHPAD, // pixels, following fingers
    MW_SCROLL_STOP      // the fingers lifted: a glide can start
};

/*
    Sets up WPE WebKit's platform for Mayfair, once, before the first mw_create(). wgpu_device is
    the WGPUDevice Mayfair draws with, or NULL for a renderer other than WebGPU. Where that device
    can import DMA-BUFs (Mayfair's wgpu-native, built from source, on a Vulkan driver that can),
    pages arrive as GPU buffers drawn with no copy; otherwise in shared memory. False if WebKit's
    platform library couldn't be set up.
*/
bool mw_init(void *wgpu_device);
/// Whether pages arrive as GPU buffers.
bool mw_zero_copy(void);
/// The display's refresh rate in millihertz, and its size in logical pixels and scale, for
/// requestAnimationFrame's pace and CSS media queries.
void mw_screen(int width, int height, double scale, int refresh_mhz);
/*
    Called when WebKit has work for the UI thread, which should then call mw_pump() soon: from a
    thread of mw_init's own, or on the UI thread itself after a call that gave WebKit something to
    do. It should only ask for the pump, never pump there and then.
*/
void mw_set_wake(void (*wake)(void *data), void *data);

MWView *mw_create(void);
void mw_destroy(MWView *);
void mw_destroy_later(MWView *);
/// Does what WebKit has waiting on the UI thread. False once there are no views left.
bool mw_pump(void);
void mw_viewport(MWView *, unsigned width, unsigned height, float scale);
void mw_activity(MWView *, bool visible, bool focused);

MWFrame mw_frame(MWView *);
/// The shared-memory frame's pixels have been copied: WebKit may draw into its buffer again.
void mw_frame_copied(MWView *);
/*
    The newest frame is on the screen: WebKit may start on the next one. Returns a ticket for the
    GPU work submitted so far, after which the frames it replaced are no longer read; pass it to
    mw_frame_done() once that work has finished, which hands their buffers back to WebKit.
*/
uint64_t mw_frame_shown(MWView *);
void mw_frame_done(MWView *, uint64_t ticket);

MWState mw_state(MWView *);
void mw_load(MWView *, const char *uri);
void mw_load_html(MWView *, const char *html, const char *base_uri);
void mw_back(MWView *);
void mw_forward(MWView *);
void mw_reload(MWView *);
void mw_stop(MWView *);
bool mw_key(MWView *, uint32_t key, bool pressed, unsigned mods);
/// x and y are in logical pixels from the page's top left.
void mw_mouse(MWView *, enum MWMouseEvent, enum MWButton, float x, float y, unsigned mods);
void mw_scroll(MWView *, enum MWScroll, float x, float y, float dx, float dy, unsigned mods);

#endif
