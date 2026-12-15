/*
    WPE WebKit in a Mayfair widget, through WebKit's WPEPlatform API.

    WebKit's web process draws each frame of a page with OpenGL into a buffer it allocates, and
    hands it to this process. Mayfair's display (MayfairDisplay below) tells WebKit which GPU and
    which DMA-BUF formats and modifiers Mayfair's Vulkan device can import, so the buffers come as
    GPU memory that Mayfair samples where it is: no copy, no trip through the CPU. WebKit renders
    the next frame only once Mayfair has shown the last one (mw_frame_shown), so its pace is the
    display's. Where the device can't import DMA-BUFs, or Mayfair draws without WebGPU, WebKit
    falls back to buffers in shared memory, which Mayfair copies from, only where they changed.

    WebKit and its IPC run on GLib's default main context, which this file owns on the UI thread.
    A thread of its own waits on the context's file descriptors and wakes the UI thread's loop
    (mw_set_wake) the moment there's something to do, rather than the loop polling on a timer.
*/
#define _GNU_SOURCE // pipe2
#include "web.h"

#include <SDL3/SDL_keyboard.h>
#include <drm_fourcc.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <pthread.h>
#include <stdatomic.h>
#include <string.h>
#include <sys/sysmacros.h>
#include <time.h>
#include <unistd.h>
#include <wpe/webkit.h>
#include <wpe/wpe-platform.h>
#include <xf86drm.h>

// Page icons, favicons, as pixels: the WebKitImage API, new in WebKit 2.54
#if WEBKIT_CHECK_VERSION(2, 54, 0)
#define MW_PAGE_ICONS 1
#endif

#ifdef MW_DMABUF
// Mayfair's wgpu-native, as built from source with vendor/patches/wgpu-native
#include <webgpu.h>
#include <wgpu.h>
#endif

/* ---- Frames ----------------------------------------------------------------------------- */

struct MWView {
    WebKitWebView *web;
    WPEView *wpe; // the web view's
    unsigned buttons; // WPE_MODIFIER_POINTER_BUTTON* held
    bool over;        // the pointer's over the page
    double scale;
    char *error, *cursor;

    // The newest buffer, from render_buffer, and the one on the screen before it
    WPEBuffer *latest, *shown;
    bool latest_shown, latest_released, shown_released;
    uint64_t serial;
    WPERectangle damage;
    GArray *retired; // Retired: replaced on the screen, handed back once the GPU's done with them
    uint64_t ticket;

    GQueue new_windows; // NewWindow: links the page asked to open in a new window, oldest first
    char *find_text;    // what mw_find() last looked for, NULL once it's stopped
    int find_matches;

#ifdef MW_PAGE_ICONS
    WebKitImage *icon;  // the page icon mw_icon() gives
    WebKitImage *snapshot; // the picture of the page mw_snapshot_image() gives
    GCancellable *snapshotting; // while one's being taken
#endif
    unsigned icon_serial, snapshot_serial;

    GQueue requests;      // Pending: what the page asked of the app, oldest first
    unsigned last_request;
    GQueue opened;        // Opened: views the page opened, for the app to take
    bool close_requested;
    bool fullscreen;      // the page wants it
    bool fullscreen_shown; // the app's given it
    GTlsCertificate *bad_certificate; // the one the last page failed with, and where
    char *bad_uri;
    unsigned certificate_errors;
    int press_x, press_y; // where the last button went down: where a context menu goes
    uint32_t page_colour;   // the page's background, 0xAARRGGBB, once it's known
    GCancellable *colouring; // while it's being read
    bool unfiltered;        // its page is on a site content blocking makes an exception of
    bool watching_logins;   // the password script's in its pages
    GCancellable *keyring;  // what it's asked of the keyring: cancelled when it goes

    // Typing (see MayfairInputMethodContext)
    const char *key_text;   // the text the key being sent typed, while mw_key_text() sends it
    bool text_input;        // focus is in something that takes text
    unsigned edges;         // MW_EDGE_*: where the page's scrolled to, as its script last said
    char *preedit;          // what an input method's composing, NULL if nothing
    unsigned preedit_cursor;
    int caret_x, caret_y, caret_width, caret_height;
};

typedef struct {
    MWView *view;
    char *uri;
} Opened;

typedef struct {
    char *uri;
    bool background;
} NewWindow;

typedef struct {
    WPEBuffer *buffer;
    uint64_t ticket;
} Retired;

static unsigned views;
static GList *live_views; // every view there is, for what's changed for all of them
static void poke(void);
static void disarm(void);
static void arm(void);

/* A DMA-BUF imported as a WGPUTexture, kept on its WPEBuffer for as long as WebKit uses it */
typedef struct {
    void *texture;
} Imported;

static void *gpu_device; // the WGPUDevice given to mw_init, if it can import DMA-BUFs

static void imported_free(void *data)
{
    Imported *imported = data;
#ifdef MW_DMABUF
    if (imported->texture)
        wgpuTextureRelease(imported->texture);
#endif
    g_free(imported);
}

static Imported *import_buffer(WPEBuffer *buffer, GError **error)
{
    Imported *imported = wpe_buffer_get_user_data(buffer);
    if (imported)
        return imported;
#ifdef MW_DMABUF
    WPEBufferDMABuf *dmabuf = WPE_BUFFER_DMA_BUF(buffer);
    if (wpe_buffer_dma_buf_get_n_planes(dmabuf) != 1 || wpe_buffer_dma_buf_get_format(dmabuf) != DRM_FORMAT_ARGB8888) {
        g_set_error_literal(error, WPE_VIEW_ERROR, WPE_VIEW_ERROR_RENDER_FAILED,
                            "WebKit drew into a buffer of a format Mayfair didn't ask for");
        return NULL;
    }
    WGPUDmaBufPlane plane = {
        .fd = wpe_buffer_dma_buf_get_fd(dmabuf, 0),
        .offset = wpe_buffer_dma_buf_get_offset(dmabuf, 0),
        .stride = wpe_buffer_dma_buf_get_stride(dmabuf, 0)
    };
    WGPUDmaBufTextureDescriptor descriptor = {
        .label = { "Web page", WGPU_STRLEN },
        .usage = WGPUTextureUsage_TextureBinding,
        .width = (uint32_t) wpe_buffer_get_width(buffer),
        .height = (uint32_t) wpe_buffer_get_height(buffer),
        .drmFormat = DRM_FORMAT_ARGB8888,
        .drmModifier = wpe_buffer_dma_buf_get_modifier(dmabuf),
        .planeCount = 1,
        .planes = &plane
    };
    WGPUTexture texture = wgpuDeviceImportDmaBuf(gpu_device, &descriptor);
    if (!texture) {
        g_set_error_literal(error, WPE_VIEW_ERROR, WPE_VIEW_ERROR_RENDER_FAILED,
                            "Mayfair's GPU device couldn't import WebKit's buffer");
        return NULL;
    }
    imported = g_new0(Imported, 1);
    imported->texture = texture;
    wpe_buffer_set_user_data(buffer, imported, imported_free);
    return imported;
#else
    (void) buffer;
    g_set_error_literal(error, WPE_VIEW_ERROR, WPE_VIEW_ERROR_RENDER_FAILED,
                        "Mayfair was built without DMA-BUF import");
    return NULL;
#endif
}

static void release(MWView *view, WPEBuffer *buffer)
{
    if (view->wpe)
        wpe_view_buffer_released(view->wpe, buffer);
    g_object_unref(buffer);
}

uint64_t mw_frame_shown(MWView *view)
{
    if (!view->latest || view->latest_shown)
        return view->ticket;
    if (view->shown && view->shown != view->latest) {
        if (view->shown_released) {
            g_object_unref(view->shown);
        } else {
            // The GPU work that last drew it may still be running: handed back once it's done
            Retired retired = { view->shown, ++view->ticket };
            g_array_append_val(view->retired, retired);
        }
    } else if (view->shown) {
        g_object_unref(view->shown);
    }
    view->shown = view->latest;
    view->shown_released = view->latest_released;
    view->latest = g_object_ref(view->latest);
    view->latest_shown = true;
    if (view->wpe)
        wpe_view_buffer_rendered(view->wpe, view->shown); // WebKit can start on the next frame
    poke();
    return view->ticket;
}

void mw_frame_done(MWView *view, uint64_t ticket)
{
    unsigned kept = 0;
    for (unsigned i = 0; i < view->retired->len; ++i) {
        Retired retired = g_array_index(view->retired, Retired, i);
        if (retired.ticket <= ticket)
            release(view, retired.buffer);
        else
            g_array_index(view->retired, Retired, kept++) = retired;
    }
    g_array_set_size(view->retired, kept);
    poke();
}

static gboolean waited_long_enough(gpointer data)
{
    *(bool *) data = true;
    return G_SOURCE_REMOVE;
}

bool mw_wait_for_frame(MWView *view, unsigned timeout_us)
{
    const uint64_t serial = view->serial;
    if (view->latest && !view->latest_shown)
        mw_frame_shown(view);
    // The UI thread's running WebKit's work itself meanwhile, so the watcher doesn't
    disarm();
    bool timed_out = false;
    GSource *timer = g_timeout_source_new(MAX(1u, (timeout_us + 999) / 1000));
    g_source_set_callback(timer, waited_long_enough, &timed_out, NULL);
    g_source_attach(timer, NULL);
    const gint64 deadline = g_get_monotonic_time() + timeout_us;
    while (view->serial == serial && !timed_out && g_get_monotonic_time() < deadline)
        g_main_context_iteration(NULL, TRUE);
    g_source_destroy(timer);
    g_source_unref(timer);
    arm();
    return view->serial != serial;
}

void mw_frame_copied(MWView *view)
{
    if (!view->latest || view->latest_released || !WPE_IS_BUFFER_SHM(view->latest))
        return;
    view->latest_released = true;
    if (view->wpe)
        wpe_view_buffer_released(view->wpe, view->latest);
    if (view->shown == view->latest)
        view->shown_released = true;
    poke();
}

MWFrame mw_frame(MWView *view)
{
    MWFrame frame = { .serial = view->serial };
    WPEBuffer *buffer = view->latest;
    if (!buffer)
        return frame;
    frame.width = (unsigned) wpe_buffer_get_width(buffer);
    frame.height = (unsigned) wpe_buffer_get_height(buffer);
    frame.damage_x = (unsigned) view->damage.x;
    frame.damage_y = (unsigned) view->damage.y;
    frame.damage_width = (unsigned) view->damage.width;
    frame.damage_height = (unsigned) view->damage.height;
    if (WPE_IS_BUFFER_SHM(buffer)) {
        if (!view->latest_released) {
            frame.pixels = g_bytes_get_data(wpe_buffer_shm_get_data(WPE_BUFFER_SHM(buffer)), NULL);
            frame.stride = wpe_buffer_shm_get_stride(WPE_BUFFER_SHM(buffer));
        }
    } else {
        Imported *imported = wpe_buffer_get_user_data(buffer);
        frame.texture = imported ? imported->texture : NULL;
    }
    return frame;
}

/* ---- The platform's view, toplevel, screen and display ------------------------------------ */

#define MAYFAIR_TYPE_VIEW (mayfair_view_get_type())
G_DECLARE_FINAL_TYPE(MayfairView, mayfair_view, MAYFAIR, VIEW, WPEView)
struct _MayfairView {
    WPEView parent;
    MWView *owner;
    GWeakRef input_method; // its MayfairInputMethodContext, once WebKit's made it
};
G_DEFINE_FINAL_TYPE(MayfairView, mayfair_view, WPE_TYPE_VIEW)

static gboolean view_render_buffer(WPEView *wpe, WPEBuffer *buffer, const WPERectangle *damage,
                                   guint n_damage, GError **error)
{
    MWView *view = MAYFAIR_VIEW(wpe)->owner;
    if (!view) {
        g_set_error_literal(error, WPE_VIEW_ERROR, WPE_VIEW_ERROR_RENDER_FAILED, "The view was closed");
        return FALSE;
    }
    if (WPE_IS_BUFFER_DMA_BUF(buffer) && !import_buffer(buffer, error)) {
        g_free(view->error);
        view->error = g_strdup(error && *error ? (*error)->message : "Couldn't show WebKit's frame");
        return FALSE;
    }
    if (!WPE_IS_BUFFER_DMA_BUF(buffer) && !WPE_IS_BUFFER_SHM(buffer)) {
        g_set_error_literal(error, WPE_VIEW_ERROR, WPE_VIEW_ERROR_RENDER_FAILED, "Unsupported buffer");
        return FALSE;
    }

    // WebKit waits for the last frame to be shown before sending another, so this only happens if
    // it gave up waiting: the last one is treated as shown
    if (view->latest && !view->latest_shown)
        mw_frame_shown(view);
    WPEBuffer *previous = view->latest;
    view->latest = g_object_ref(buffer);
    if (previous)
        g_object_unref(previous);
    view->latest_shown = false;
    view->latest_released = false;
    ++view->serial;

    // What changed since the last frame, as one rectangle, in the buffer's pixels
    int width = wpe_buffer_get_width(buffer), height = wpe_buffer_get_height(buffer);
    int left = width, top = height, right = 0, bottom = 0;
    for (guint i = 0; i < n_damage; ++i) {
        left = MIN(left, MAX(0, damage[i].x));
        top = MIN(top, MAX(0, damage[i].y));
        right = MAX(right, MIN(width, damage[i].x + damage[i].width));
        bottom = MAX(bottom, MIN(height, damage[i].y + damage[i].height));
    }
    if (!n_damage || right <= left || bottom <= top)
        view->damage = (WPERectangle) { 0, 0, width, height };
    else
        view->damage = (WPERectangle) { left, top, right - left, bottom - top };
    return TRUE;
}

static void view_set_cursor_from_name(WPEView *wpe, const char *name)
{
    MWView *view = MAYFAIR_VIEW(wpe)->owner;
    if (!view)
        return;
    g_free(view->cursor);
    view->cursor = g_strdup(name);
}

static gboolean view_can_be_mapped(WPEView *wpe)
{
    (void) wpe;
    return TRUE;
}

static void view_finalize(GObject *object);

static void mayfair_view_class_init(MayfairViewClass *klass)
{
    WPEViewClass *view_class = WPE_VIEW_CLASS(klass);
    view_class->render_buffer = view_render_buffer;
    view_class->set_cursor_from_name = view_set_cursor_from_name;
    view_class->can_be_mapped = view_can_be_mapped;
    G_OBJECT_CLASS(klass)->finalize = view_finalize;
}

static void mayfair_view_init(MayfairView *view) { g_weak_ref_init(&view->input_method, NULL); }

static void view_finalize(GObject *object)
{
    g_weak_ref_clear(&MAYFAIR_VIEW(object)->input_method);
    G_OBJECT_CLASS(mayfair_view_parent_class)->finalize(object);
}

/*
    The screen, for requestAnimationFrame's pace: a sync observer ticking at the display's refresh
    rate on a thread of its own, as WebKit's DRM one ticks on vblank. Without one WebKit falls back
    to 60 Hz, whatever the display.
*/
#define MAYFAIR_TYPE_SYNC_OBSERVER (mayfair_sync_observer_get_type())
G_DECLARE_FINAL_TYPE(MayfairSyncObserver, mayfair_sync_observer, MAYFAIR, SYNC_OBSERVER, WPEScreenSyncObserver)
struct _MayfairSyncObserver {
    WPEScreenSyncObserver parent;
    WPEScreen *screen; // not a reference: the screen owns the observer
    pthread_t thread;
    atomic_bool running;
    bool started;
    // A tick asked for now, by kick_sync(), and the ticks to go on from then
    pthread_mutex_t lock;
    pthread_cond_t kicked_cond;
    bool kicked;
};
G_DEFINE_FINAL_TYPE(MayfairSyncObserver, mayfair_sync_observer, WPE_TYPE_SCREEN_SYNC_OBSERVER)

static void *ticks(void *data)
{
    MayfairSyncObserver *observer = data;
    struct timespec next;
    clock_gettime(CLOCK_MONOTONIC, &next);
    pthread_mutex_lock(&observer->lock);
    while (atomic_load(&observer->running)) {
        int rate = wpe_screen_get_refresh_rate(observer->screen); // millihertz
        long period = rate > 0 ? (long) (1000000000000LL / rate) : 16666667;
        next.tv_nsec += period;
        while (next.tv_nsec >= 1000000000L) {
            next.tv_nsec -= 1000000000L;
            ++next.tv_sec;
        }
        struct timespec now;
        clock_gettime(CLOCK_MONOTONIC, &now);
        if (now.tv_sec > next.tv_sec + 1)
            next = now; // fell far behind, after a suspend say: start again from now
        int waited = 0;
        while (!observer->kicked && atomic_load(&observer->running) && waited != ETIMEDOUT)
            waited = pthread_cond_timedwait(&observer->kicked_cond, &observer->lock, &next);
        if (observer->kicked) {
            // Now, and every period from now: in step with what kicked it
            observer->kicked = false;
            clock_gettime(CLOCK_MONOTONIC, &next);
        }
        if (atomic_load(&observer->running)) {
            pthread_mutex_unlock(&observer->lock);
            WPE_SCREEN_SYNC_OBSERVER_GET_CLASS(observer)->sync(WPE_SCREEN_SYNC_OBSERVER(observer));
            pthread_mutex_lock(&observer->lock);
        }
    }
    pthread_mutex_unlock(&observer->lock);
    return NULL;
}

/*
    A tick now, rather than at the next period: after a view's resized, so WebKit starts on a frame
    of its new size straight away instead of up to a period later, and that frame's there for
    mw_wait_for_frame() as soon as it can be. The ticks go on a period apart from this one.
*/
static void kick_sync(WPEScreenSyncObserver *base)
{
    MayfairSyncObserver *observer = MAYFAIR_SYNC_OBSERVER(base);
    if (!observer->started)
        return;
    pthread_mutex_lock(&observer->lock);
    observer->kicked = true;
    pthread_cond_signal(&observer->kicked_cond);
    pthread_mutex_unlock(&observer->lock);
}

static void observer_start(WPEScreenSyncObserver *base)
{
    MayfairSyncObserver *observer = MAYFAIR_SYNC_OBSERVER(base);
    if (observer->started)
        return;
    atomic_store(&observer->running, true);
    observer->started = pthread_create(&observer->thread, NULL, ticks, observer) == 0;
}

static void observer_stop(WPEScreenSyncObserver *base)
{
    MayfairSyncObserver *observer = MAYFAIR_SYNC_OBSERVER(base);
    if (!observer->started)
        return;
    pthread_mutex_lock(&observer->lock);
    atomic_store(&observer->running, false);
    pthread_cond_signal(&observer->kicked_cond);
    pthread_mutex_unlock(&observer->lock);
    pthread_join(observer->thread, NULL);
    observer->started = false;
}

static void observer_dispose(GObject *object)
{
    observer_stop(WPE_SCREEN_SYNC_OBSERVER(object));
    G_OBJECT_CLASS(mayfair_sync_observer_parent_class)->dispose(object);
}

static void observer_finalize(GObject *object)
{
    MayfairSyncObserver *observer = MAYFAIR_SYNC_OBSERVER(object);
    pthread_cond_destroy(&observer->kicked_cond);
    pthread_mutex_destroy(&observer->lock);
    G_OBJECT_CLASS(mayfair_sync_observer_parent_class)->finalize(object);
}

static void mayfair_sync_observer_class_init(MayfairSyncObserverClass *klass)
{
    G_OBJECT_CLASS(klass)->dispose = observer_dispose;
    G_OBJECT_CLASS(klass)->finalize = observer_finalize;
    WPE_SCREEN_SYNC_OBSERVER_CLASS(klass)->start = observer_start;
    WPE_SCREEN_SYNC_OBSERVER_CLASS(klass)->stop = observer_stop;
}

static void mayfair_sync_observer_init(MayfairSyncObserver *observer)
{
    pthread_mutex_init(&observer->lock, NULL);
    pthread_condattr_t attributes;
    pthread_condattr_init(&attributes);
    pthread_condattr_setclock(&attributes, CLOCK_MONOTONIC); // as the ticks are timed
    pthread_cond_init(&observer->kicked_cond, &attributes);
    pthread_condattr_destroy(&attributes);
}

#define MAYFAIR_TYPE_SCREEN (mayfair_screen_get_type())
G_DECLARE_FINAL_TYPE(MayfairScreen, mayfair_screen, MAYFAIR, SCREEN, WPEScreen)
struct _MayfairScreen {
    WPEScreen parent;
    WPEScreenSyncObserver *observer;
};
G_DEFINE_FINAL_TYPE(MayfairScreen, mayfair_screen, WPE_TYPE_SCREEN)

static WPEScreenSyncObserver *screen_get_sync_observer(WPEScreen *base)
{
    MayfairScreen *screen = MAYFAIR_SCREEN(base);
    if (!screen->observer) {
        MayfairSyncObserver *observer = g_object_new(MAYFAIR_TYPE_SYNC_OBSERVER, NULL);
        observer->screen = base;
        screen->observer = WPE_SCREEN_SYNC_OBSERVER(observer);
    }
    return screen->observer;
}

static void screen_dispose(GObject *object)
{
    g_clear_object(&MAYFAIR_SCREEN(object)->observer);
    G_OBJECT_CLASS(mayfair_screen_parent_class)->dispose(object);
}

static void mayfair_screen_class_init(MayfairScreenClass *klass)
{
    G_OBJECT_CLASS(klass)->dispose = screen_dispose;
    WPE_SCREEN_CLASS(klass)->get_sync_observer = screen_get_sync_observer;
}

static void mayfair_screen_init(MayfairScreen *screen) { (void) screen; }

#define MAYFAIR_TYPE_DISPLAY (mayfair_display_get_type())
G_DECLARE_FINAL_TYPE(MayfairDisplay, mayfair_display, MAYFAIR, DISPLAY, WPEDisplay)
struct _MayfairDisplay {
    WPEDisplay parent;
    WPEDRMDevice *drm;         // the GPU Mayfair draws with, when it can import DMA-BUFs
    WPEBufferFormats *formats; // what it can import
    WPEScreen *screen;
    WPEClipboard *clipboard;
};
G_DEFINE_FINAL_TYPE(MayfairDisplay, mayfair_display, WPE_TYPE_DISPLAY)

/*
    The clipboard pages copy to and paste from: the desktop's, through the app. What a page copies
    is the app's to put on the desktop's clipboard (mw_clipboard_serial() changes), and what's on
    the desktop's from elsewhere the app says (mw_clipboard_external()), and reads for WebKit when
    a page pastes it (mw_set_clipboard_reader()).
*/
#define MAYFAIR_TYPE_CLIPBOARD (mayfair_clipboard_get_type())
G_DECLARE_FINAL_TYPE(MayfairClipboard, mayfair_clipboard, MAYFAIR, CLIPBOARD, WPEClipboard)
struct _MayfairClipboard {
    WPEClipboard parent;
};
G_DEFINE_FINAL_TYPE(MayfairClipboard, mayfair_clipboard, WPE_TYPE_CLIPBOARD)

static unsigned clipboard_serial;
static bool clipboard_local;
static char *app_name, *app_version;
static void (*clipboard_reader)(const char *format, void *sink, void *data);
static void *clipboard_reader_data;

static void clipboard_changed(WPEClipboard *clipboard, GPtrArray *formats, gboolean is_local,
                              WPEClipboardContent *content)
{
    WPE_CLIPBOARD_CLASS(mayfair_clipboard_parent_class)->changed(clipboard, formats, is_local, content);
    clipboard_local = is_local; // what's on it is what a page copied
    if (is_local) {
        ++clipboard_serial;
        poke();
    }
}

static GBytes *clipboard_read(WPEClipboard *clipboard, const char *format)
{
    (void) clipboard;
    if (!clipboard_reader)
        return NULL;
    GByteArray *sink = g_byte_array_new();
    clipboard_reader(format, sink, clipboard_reader_data);
    // Nothing put is nothing there: an empty array, a NULL
    if (!sink->len) {
        g_byte_array_unref(sink);
        return NULL;
    }
    return g_byte_array_free_to_bytes(sink);
}

static void mayfair_clipboard_class_init(MayfairClipboardClass *klass)
{
    WPE_CLIPBOARD_CLASS(klass)->changed = clipboard_changed;
    WPE_CLIPBOARD_CLASS(klass)->read = clipboard_read;
}

static void mayfair_clipboard_init(MayfairClipboard *clipboard) { (void) clipboard; }

#define MAYFAIR_TYPE_TOPLEVEL (mayfair_toplevel_get_type())
G_DECLARE_FINAL_TYPE(MayfairToplevel, mayfair_toplevel, MAYFAIR, TOPLEVEL, WPEToplevel)
struct _MayfairToplevel {
    WPEToplevel parent;
};
G_DEFINE_FINAL_TYPE(MayfairToplevel, mayfair_toplevel, WPE_TYPE_TOPLEVEL)

static WPEScreen *toplevel_get_screen(WPEToplevel *toplevel)
{
    return MAYFAIR_DISPLAY(wpe_toplevel_get_display(toplevel))->screen;
}

static gboolean toplevel_resize(WPEToplevel *toplevel, int width, int height)
{
    // A page asking for its window to change size: the widget's size is the layout's
    (void) toplevel;
    (void) width;
    (void) height;
    return FALSE;
}

static gboolean set_view_fullscreen(WPEToplevel *toplevel, WPEView *wpe, gpointer data)
{
    (void) toplevel;
    MWView *view = MAYFAIR_IS_VIEW(wpe) ? MAYFAIR_VIEW(wpe)->owner : NULL;
    if (view)
        view->fullscreen = GPOINTER_TO_INT(data);
    return FALSE;
}

/*
    A page asking for the whole screen, for a video say, or to leave it: the app's asked (see
    MWState.fullscreen), and says when it's done with mw_fullscreen(), which tells WebKit.
*/
static gboolean toplevel_set_fullscreen(WPEToplevel *toplevel, gboolean fullscreen)
{
    wpe_toplevel_foreach_view(toplevel, set_view_fullscreen, GINT_TO_POINTER(fullscreen ? 1 : 0));
    poke();
    return TRUE;
}

static void mayfair_toplevel_class_init(MayfairToplevelClass *klass)
{
    WPE_TOPLEVEL_CLASS(klass)->get_screen = toplevel_get_screen;
    WPE_TOPLEVEL_CLASS(klass)->resize = toplevel_resize;
    WPE_TOPLEVEL_CLASS(klass)->set_fullscreen = toplevel_set_fullscreen;
}

static void mayfair_toplevel_init(MayfairToplevel *toplevel) { (void) toplevel; }

static gboolean display_connect(WPEDisplay *display, GError **error)
{
    (void) display;
    (void) error;
    return TRUE;
}

static WPEView *display_create_view(WPEDisplay *display)
{
    WPEView *view = g_object_new(MAYFAIR_TYPE_VIEW, "display", display, NULL);
    WPEToplevel *toplevel = g_object_new(MAYFAIR_TYPE_TOPLEVEL, "display", display, "max-views", 1u, NULL);
    wpe_view_set_toplevel(view, toplevel);
    g_object_unref(toplevel);
    return view;
}

static WPEToplevel *display_create_toplevel(WPEDisplay *display, guint max_views)
{
    return g_object_new(MAYFAIR_TYPE_TOPLEVEL, "display", display, "max-views", max_views, NULL);
}

static WPEDRMDevice *display_get_drm_device(WPEDisplay *display)
{
    return MAYFAIR_DISPLAY(display)->drm;
}

static WPEBufferFormats *display_get_preferred_buffer_formats(WPEDisplay *display)
{
    return MAYFAIR_DISPLAY(display)->formats;
}

// Transfer none: the display keeps it
static WPEClipboard *display_get_clipboard(WPEDisplay *display)
{
    MayfairDisplay *mayfair = MAYFAIR_DISPLAY(display);
    if (!mayfair->clipboard)
        mayfair->clipboard = g_object_new(MAYFAIR_TYPE_CLIPBOARD, "display", display, NULL);
    return mayfair->clipboard;
}

static guint display_get_n_screens(WPEDisplay *display)
{
    return MAYFAIR_DISPLAY(display)->screen ? 1 : 0;
}

static WPEScreen *display_get_screen(WPEDisplay *display, guint index)
{
    return index == 0 ? MAYFAIR_DISPLAY(display)->screen : NULL;
}

/*
    Input methods. WebKit asks the display for a context for each view, for its text to come
    through: what Mayfair's window was typed, as SDL's text input -- the desktop's input method's,
    for every script, and emoji -- not WebKit's own reading of the keys, which is the US keymap's
    letters at best. A key with text is "filtered" with its text committed there and then, which
    WebKit takes as that key typing that text, so the page still has its keydown; text with no key
    is committed outside a key, which WebKit takes as an input method's; and composing text is the
    preedit, which WebKit shows in the page, underlined.
*/
#define MAYFAIR_TYPE_INPUT_METHOD_CONTEXT (mayfair_input_method_context_get_type())
G_DECLARE_FINAL_TYPE(MayfairInputMethodContext, mayfair_input_method_context, MAYFAIR, INPUT_METHOD_CONTEXT,
                     WPEInputMethodContext)
struct _MayfairInputMethodContext {
    WPEInputMethodContext parent;
};
G_DEFINE_FINAL_TYPE(MayfairInputMethodContext, mayfair_input_method_context, WPE_TYPE_INPUT_METHOD_CONTEXT)

static MWView *context_view(WPEInputMethodContext *context)
{
    WPEView *wpe = wpe_input_method_context_get_view(context);
    return wpe && MAYFAIR_IS_VIEW(wpe) ? MAYFAIR_VIEW(wpe)->owner : NULL;
}

static void im_get_preedit_string(WPEInputMethodContext *context, gchar **text, GList **underlines, guint *cursor)
{
    MWView *view = context_view(context);
    const char *preedit = view && view->preedit ? view->preedit : "";
    if (text)
        *text = g_strdup(preedit);
    if (underlines) {
        // All of it underlined, as composing text is
        const glong length = g_utf8_strlen(preedit, -1);
        *underlines = length ? g_list_append(NULL, wpe_input_method_underline_new(0, (guint) length)) : NULL;
    }
    if (cursor)
        *cursor = view ? view->preedit_cursor : 0;
}

static gboolean im_filter_key_event(WPEInputMethodContext *context, WPEEvent *event)
{
    MWView *view = context_view(context);
    if (!view || !view->key_text || wpe_event_get_event_type(event) != WPE_EVENT_KEYBOARD_KEY_DOWN)
        return FALSE;
    // Taken: the key typed this, now, for WebKit to give the page with its keydown
    g_signal_emit_by_name(context, "committed", view->key_text);
    return TRUE;
}

static void im_focus_in(WPEInputMethodContext *context)
{
    MWView *view = context_view(context);
    if (view && !view->text_input) {
        view->text_input = true;
        poke();
    }
}

static void im_focus_out(WPEInputMethodContext *context)
{
    MWView *view = context_view(context);
    if (view && view->text_input) {
        view->text_input = false;
        g_clear_pointer(&view->preedit, g_free);
        poke();
    }
}

static void im_set_cursor_area(WPEInputMethodContext *context, int x, int y, int width, int height)
{
    MWView *view = context_view(context);
    if (!view || (view->caret_x == x && view->caret_y == y && view->caret_width == width && view->caret_height == height))
        return;
    view->caret_x = x;
    view->caret_y = y;
    view->caret_width = width;
    view->caret_height = height;
    poke();
}

static void im_reset(WPEInputMethodContext *context)
{
    MWView *view = context_view(context);
    if (view)
        g_clear_pointer(&view->preedit, g_free);
}

static void mayfair_input_method_context_class_init(MayfairInputMethodContextClass *klass)
{
    WPEInputMethodContextClass *context_class = WPE_INPUT_METHOD_CONTEXT_CLASS(klass);
    context_class->get_preedit_string = im_get_preedit_string;
    context_class->filter_key_event = im_filter_key_event;
    context_class->focus_in = im_focus_in;
    context_class->focus_out = im_focus_out;
    context_class->set_cursor_area = im_set_cursor_area;
    context_class->reset = im_reset;
}

static void mayfair_input_method_context_init(MayfairInputMethodContext *context)
{
    (void) context;
}

static WPEInputMethodContext *display_create_input_method_context(WPEDisplay *display, WPEView *wpe)
{
    (void) display;
    WPEInputMethodContext *context = g_object_new(MAYFAIR_TYPE_INPUT_METHOD_CONTEXT, "view", wpe, NULL);
    if (MAYFAIR_IS_VIEW(wpe))
        g_weak_ref_set(&MAYFAIR_VIEW(wpe)->input_method, context);
    return context;
}

static void display_dispose(GObject *object)
{
    MayfairDisplay *display = MAYFAIR_DISPLAY(object);
    g_clear_pointer(&display->drm, wpe_drm_device_unref);
    g_clear_object(&display->formats);
    g_clear_object(&display->screen);
    g_clear_object(&display->clipboard);
    G_OBJECT_CLASS(mayfair_display_parent_class)->dispose(object);
}

static void mayfair_display_class_init(MayfairDisplayClass *klass)
{
    G_OBJECT_CLASS(klass)->dispose = display_dispose;
    WPEDisplayClass *display_class = WPE_DISPLAY_CLASS(klass);
    display_class->connect = display_connect;
    display_class->create_view = display_create_view;
    display_class->create_toplevel = display_create_toplevel;
    display_class->get_drm_device = display_get_drm_device;
    display_class->get_preferred_buffer_formats = display_get_preferred_buffer_formats;
    display_class->get_n_screens = display_get_n_screens;
    display_class->get_clipboard = display_get_clipboard;
    display_class->get_screen = display_get_screen;
    display_class->create_input_method_context = display_create_input_method_context;
}

static void mayfair_display_init(MayfairDisplay *display) { (void) display; }

static MayfairDisplay *display;

#ifdef MW_DMABUF
/*
    The GPU and the formats Mayfair's device can import, for WebKit to allocate its buffers with.
    Only ARGB8888: premultiplied BGRA, which ThorVG draws as it is (TVG_COLORSPACE_ARGB8888).
*/
static bool use_device(void *device)
{
    int64_t major, minor;
    if (!device || !wgpuDeviceGetDrmRenderNode(device, &major, &minor))
        return false;

    uint64_t modifiers[64];
    size_t count = wgpuDeviceGetDmaBufModifiers(device, DRM_FORMAT_ARGB8888, WGPUTextureUsage_TextureBinding,
                                                modifiers, G_N_ELEMENTS(modifiers));
    if (!count)
        return false;
    count = MIN(count, G_N_ELEMENTS(modifiers));

    drmDevicePtr drm = NULL;
    if (drmGetDeviceFromDevId(makedev((unsigned) major, (unsigned) minor), 0, &drm) != 0)
        return false;
    const char *render = (drm->available_nodes & (1 << DRM_NODE_RENDER)) ? drm->nodes[DRM_NODE_RENDER] : NULL;
    const char *primary = (drm->available_nodes & (1 << DRM_NODE_PRIMARY)) ? drm->nodes[DRM_NODE_PRIMARY] : render;
    if (!render || !primary) {
        drmFreeDevice(&drm);
        return false;
    }
    display->drm = wpe_drm_device_new(primary, render);
    drmFreeDevice(&drm);

    WPEBufferFormatsBuilder *builder = wpe_buffer_formats_builder_new(display->drm);
    wpe_buffer_formats_builder_append_group(builder, display->drm, WPE_BUFFER_FORMAT_USAGE_RENDERING);
    for (size_t i = 0; i < count; ++i)
        wpe_buffer_formats_builder_append_format(builder, DRM_FORMAT_ARGB8888, modifiers[i]);
    display->formats = wpe_buffer_formats_builder_end(builder);
    gpu_device = device;
    return true;
}
#endif

/* ---- GLib's main context, watched from a thread --------------------------------------------- */

static struct {
    pthread_mutex_t lock;
    pthread_cond_t changed;
    pthread_t thread;
    int interrupt[2];   // written to to stop a poll
    GPollFD *fds;
    int n, capacity, timeout;
    bool armed, polling;
    void (*wake)(void *);
    void *data;
} watch = { .lock = PTHREAD_MUTEX_INITIALIZER, .changed = PTHREAD_COND_INITIALIZER, .interrupt = { -1, -1 } };

static void *watcher(void *unused)
{
    (void) unused;
    struct pollfd *fds = NULL;
    int capacity = 0;
    pthread_mutex_lock(&watch.lock);
    for (;;) {
        while (!watch.armed)
            pthread_cond_wait(&watch.changed, &watch.lock);
        if (watch.n + 1 > capacity) {
            capacity = watch.n + 1;
            fds = g_renew(struct pollfd, fds, capacity);
        }
        for (int i = 0; i < watch.n; ++i)
            fds[i] = (struct pollfd) { watch.fds[i].fd, (short) watch.fds[i].events, 0 };
        fds[watch.n] = (struct pollfd) { watch.interrupt[0], POLLIN, 0 };
        int n = watch.n, timeout = watch.timeout;
        watch.polling = true;
        pthread_mutex_unlock(&watch.lock);

        int ready;
        do {
            ready = poll(fds, (nfds_t) n + 1, timeout);
        } while (ready < 0 && errno == EINTR);

        pthread_mutex_lock(&watch.lock);
        bool interrupted = fds[n].revents != 0;
        if (interrupted) {
            char drain[16];
            while (read(watch.interrupt[0], drain, sizeof drain) > 0) {}
        }
        watch.polling = false;
        watch.armed = false;
        pthread_cond_broadcast(&watch.changed);
        if (!interrupted && watch.wake) {
            void (*wake)(void *) = watch.wake;
            void *data = watch.data;
            pthread_mutex_unlock(&watch.lock);
            wake(data);
            pthread_mutex_lock(&watch.lock);
        }
    }
    return NULL;
}

/// Stops the watcher waiting, before the UI thread touches the context itself.
static void disarm(void)
{
    pthread_mutex_lock(&watch.lock);
    if (watch.armed && watch.polling) {
        char one = 1;
        (void) !write(watch.interrupt[1], &one, 1);
        while (watch.polling)
            pthread_cond_wait(&watch.changed, &watch.lock);
    }
    watch.armed = false;
    pthread_mutex_unlock(&watch.lock);
}

/// Has the watcher wait for whatever the context waits for next.
static void arm(void)
{
    GMainContext *context = g_main_context_default();
    gint priority;
    gboolean ready = g_main_context_prepare(context, &priority);
    gint timeout;
    pthread_mutex_lock(&watch.lock);
    for (;;) {
        int n = g_main_context_query(context, priority, &timeout, watch.fds, watch.capacity);
        if (n <= watch.capacity) {
            watch.n = n;
            break;
        }
        watch.capacity = n;
        watch.fds = g_renew(GPollFD, watch.fds, n);
    }
    watch.timeout = ready ? 0 : timeout;
    watch.armed = true;
    pthread_cond_broadcast(&watch.changed);
    pthread_mutex_unlock(&watch.lock);
}

void mw_set_wake(void (*wake)(void *data), void *data)
{
    pthread_mutex_lock(&watch.lock);
    watch.wake = wake;
    watch.data = data;
    pthread_mutex_unlock(&watch.lock);
}

/// Asks for a pump soon: after the UI thread gives WebKit something, which GLib doesn't wake for
static void poke(void)
{
    pthread_mutex_lock(&watch.lock);
    void (*wake)(void *) = watch.wake;
    void *data = watch.data;
    pthread_mutex_unlock(&watch.lock);
    if (wake)
        wake(data);
}

bool mw_pump(void)
{
    disarm();
    // Bounded, so a busy page can't hold up Mayfair's input and painting
    for (unsigned i = 0; i < 32 && g_main_context_iteration(NULL, FALSE); ++i) {}
    arm();
    return views != 0;
}

/* ---- Setting up ------------------------------------------------------------------------------ */

bool mw_init(void *wgpu_device)
{
    if (display)
        return true;
    // The UI thread owns the default context for good, so prepare and query can be called on it
    // between iterations
    if (!g_main_context_acquire(g_main_context_default()))
        return false;
    if (pipe2(watch.interrupt, O_CLOEXEC | O_NONBLOCK) != 0)
        return false;

    display = g_object_new(MAYFAIR_TYPE_DISPLAY, NULL);
#ifdef MW_DMABUF
    if (!use_device(wgpu_device))
        g_clear_pointer(&display->drm, wpe_drm_device_unref);
#else
    (void) wgpu_device;
#endif
    display->screen = g_object_new(MAYFAIR_TYPE_SCREEN, "id", 1u, NULL);
    wpe_screen_set_refresh_rate(display->screen, 60000);

    GError *error = NULL;
    if (!wpe_display_connect(WPE_DISPLAY(display), &error)) {
        g_warning("Couldn't set up WPE's platform: %s", error->message);
        g_error_free(error);
        g_clear_object(&display);
        return false;
    }
    wpe_display_set_primary(WPE_DISPLAY(display));

    if (pthread_create(&watch.thread, NULL, watcher, NULL) != 0) {
        g_clear_object(&display);
        return false;
    }
    pthread_detach(watch.thread);
    return true;
}

void mw_set_application(const char *name, const char *version)
{
    g_free(app_name);
    g_free(app_version);
    app_name = g_strdup(name);
    app_version = g_strdup(version);
}

/* ---- The clipboard, continued ---------------------------------------------------------------- */

static GBytes *clipboard_got; // what mw_clipboard_get() gave last

static WPEClipboard *the_clipboard(void)
{
    return display ? wpe_display_get_clipboard(WPE_DISPLAY(display)) : NULL;
}

unsigned mw_clipboard_serial(void) { return clipboard_serial; }

const char *const *mw_clipboard_formats(void)
{
    WPEClipboard *clipboard = the_clipboard();
    return clipboard && clipboard_local ? wpe_clipboard_get_formats(clipboard) : NULL;
}

bool mw_clipboard_get(const char *format, const void **data, size_t *size)
{
    g_clear_pointer(&clipboard_got, g_bytes_unref);
    WPEClipboard *clipboard = the_clipboard();
    if (!clipboard || !clipboard_local || !format || !*format)
        return false;
    clipboard_got = wpe_clipboard_read_bytes(clipboard, format);
    if (!clipboard_got)
        return false;
    gsize length = 0;
    *data = g_bytes_get_data(clipboard_got, &length);
    *size = length;
    return true;
}

void mw_clipboard_external(const char *const *formats)
{
    WPEClipboard *clipboard = the_clipboard();
    if (!clipboard)
        return;
    GPtrArray *list = NULL;
    if (formats && *formats) {
        list = g_ptr_array_new_null_terminated(4, NULL, TRUE);
        for (const char *const *f = formats; *f; ++f)
            g_ptr_array_add(list, (gpointer) g_intern_string(*f));
    }
    WPE_CLIPBOARD_GET_CLASS(clipboard)->changed(clipboard, list, FALSE, NULL);
    if (list)
        g_ptr_array_unref(list);
}

void mw_set_clipboard_reader(void (*read)(const char *format, void *sink, void *data), void *data)
{
    clipboard_reader = read;
    clipboard_reader_data = data;
}

void mw_clipboard_put(void *sink, const void *data, size_t size)
{
    if (sink && data && size)
        g_byte_array_append(sink, data, (guint) size);
}

bool mw_zero_copy(void)
{
    return display && display->drm;
}

void mw_screen(int width, int height, double scale, int refresh_mhz)
{
    if (!display)
        return;
    WPEScreen *screen = display->screen;
    if (width > 0 && height > 0)
        wpe_screen_set_size(screen, width, height);
    if (scale > 0)
        wpe_screen_set_scale(screen, scale);
    if (refresh_mhz > 0)
        wpe_screen_set_refresh_rate(screen, refresh_mhz);
}

/* ---- Views ----------------------------------------------------------------------------------- */

/*
    The page's background colour, from what CSS says for its root, or its body if that's
    transparent, or the canvas's for its colour scheme if both are -- in a world of its own, where
    the page's scripts can't get in the way.
*/
static const char page_colour_script[] =
    "(function () {"
    "  function clear(c) { return !c || c === 'transparent' || /^rgba\\(.*,\\s*0\\)$/.test(c); }"
    "  var c = getComputedStyle(document.documentElement).backgroundColor;"
    "  if (clear(c) && document.body) c = getComputedStyle(document.body).backgroundColor;"
    "  if (clear(c)) {"
    "    var scheme = getComputedStyle(document.documentElement).colorScheme;"
    "    var dark = /dark/.test(scheme)"
    "               && (!/light/.test(scheme) || matchMedia('(prefers-color-scheme: dark)').matches);"
    "    c = dark ? 'rgb(18, 18, 18)' : 'rgb(255, 255, 255)';"
    "  }"
    "  return c;"
    "})()";

static int colour_channel(const char **c)
{
    while (**c && (**c < '0' || **c > '9') && **c != '.')
        ++*c;
    char *end = NULL;
    const double v = g_ascii_strtod(*c, &end);
    if (end == *c)
        return -1;
    *c = end;
    return (int) CLAMP(v, 0, 255);
}

// "rgb(r, g, b)" or "rgba(r, g, b, a)", as getComputedStyle gives a colour, to 0xAARRGGBB; 0 if not
static uint32_t parse_colour(const char *css)
{
    if (!css || (strncmp(css, "rgb(", 4) != 0 && strncmp(css, "rgba(", 5) != 0))
        return 0;
    const char *c = strchr(css, '(') + 1;
    const int r = colour_channel(&c), g = colour_channel(&c), b = colour_channel(&c);
    if (r < 0 || g < 0 || b < 0)
        return 0;
    // An alpha, if there is one, is 0 to 1; a page's partly see-through background is shown opaque
    return 0xff000000u | (uint32_t) r << 16 | (uint32_t) g << 8 | (uint32_t) b;
}

// Called whether it was read or not. Cancelled means the view's gone: it isn't touched
static void colour_read(GObject *source, GAsyncResult *result, gpointer data)
{
    GError *error = NULL;
    JSCValue *value = webkit_web_view_evaluate_javascript_finish(WEBKIT_WEB_VIEW(source), result, &error);
    if (g_error_matches(error, G_IO_ERROR, G_IO_ERROR_CANCELLED)) {
        g_error_free(error);
        return;
    }
    MWView *view = data;
    g_clear_object(&view->colouring);
    if (value) {
        if (jsc_value_is_string(value)) {
            char *css = jsc_value_to_string(value);
            const uint32_t colour = parse_colour(css);
            if (colour)
                view->page_colour = colour;
            g_free(css);
        }
        g_object_unref(value);
    }
    if (error)
        g_error_free(error);
    poke();
}

static void read_page_colour(MWView *view)
{
    if (view->colouring)
        g_cancellable_cancel(view->colouring); // a new page's is wanted, not the last one's
    g_clear_object(&view->colouring);
    view->colouring = g_cancellable_new();
    webkit_web_view_evaluate_javascript(view->web, page_colour_script, -1, "mayfair", NULL,
                                        view->colouring, colour_read, view);
}

static void filter_for(MWView *view, const char *uri);

/*
    Where the page is scrolled to across: whether it can go further left or right. In every
    top-level page, in a world of its own; for a swipe across the touchpad, which goes back or
    forward only from the page's edge -- WPE WebKit doesn't say when the page didn't scroll.
*/
static const char edges_script[] =
    "(function () {\n"
    "  const handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.mayfairEdges;\n"
    "  if (window !== window.top || !handler || window.__mayfairEdges) return;\n"
    "  window.__mayfairEdges = true;\n"
    "  let sent = -1, waiting = false;\n"
    "  function say() {\n"
    "    waiting = false;\n"
    "    const e = document.scrollingElement || document.documentElement;\n"
    "    if (!e) return;\n"
    "    const left = e.scrollLeft <= 0 ? 1 : 0;\n"
    "    const right = e.scrollLeft + e.clientWidth >= e.scrollWidth - 1 ? 2 : 0;\n"
    "    if ((left | right) !== sent) handler.postMessage(sent = left | right);\n"
    "  }\n"
    "  function soon() { if (!waiting) { waiting = true; requestAnimationFrame(say); } }\n"
    "  addEventListener('scroll', soon, { passive: true });\n"
    "  addEventListener('resize', soon, { passive: true });\n"
    "  addEventListener('load', soon);\n"
    "  say();\n"
    "})();\n";

static WebKitUserScript *edges_user_script;

static void edges_message(WebKitUserContentManager *content, JSCValue *message, MWView *view)
{
    (void) content;
    if (!jsc_value_is_number(message))
        return;
    const unsigned edges = (unsigned) jsc_value_to_int32(message) & (MW_EDGE_LEFT | MW_EDGE_RIGHT);
    if (edges != view->edges) {
        view->edges = edges;
        poke();
    }
}

static void watch_edges(MWView *view)
{
    WebKitUserContentManager *content = webkit_web_view_get_user_content_manager(view->web);
    if (!edges_user_script)
        edges_user_script = webkit_user_script_new_for_world(edges_script, WEBKIT_USER_CONTENT_INJECT_TOP_FRAME,
                                                             WEBKIT_USER_SCRIPT_INJECT_AT_DOCUMENT_END,
                                                             "mayfair", NULL, NULL);
    view->edges = MW_EDGE_LEFT | MW_EDGE_RIGHT;
    g_signal_connect(content, "script-message-received::mayfairEdges", G_CALLBACK(edges_message), view);
    webkit_user_content_manager_register_script_message_handler(content, "mayfairEdges", "mayfair");
    webkit_user_content_manager_add_script(content, edges_user_script);
}

unsigned mw_page_edges(MWView *view) { return view->edges; }

static void started(WebKitWebView *web, WebKitLoadEvent event, MWView *view)
{
    if (event == WEBKIT_LOAD_STARTED || event == WEBKIT_LOAD_REDIRECTED)
        filter_for(view, webkit_web_view_get_uri(web)); // before what's on the page is asked for
    if (event == WEBKIT_LOAD_STARTED) {
        view->edges = MW_EDGE_LEFT | MW_EDGE_RIGHT; // until the new page says
        g_clear_pointer(&view->error, g_free);
        view->certificate_errors = 0;
    } else if (event == WEBKIT_LOAD_COMMITTED || event == WEBKIT_LOAD_FINISHED)
        read_page_colour(view); // as soon as there's a page, and again once its styles are all in
}

static gboolean failed(WebKitWebView *web, WebKitLoadEvent event, const char *uri, GError *error, MWView *view)
{
    (void) web;
    (void) event;
    (void) uri;
    if (!g_error_matches(error, WEBKIT_NETWORK_ERROR, WEBKIT_NETWORK_ERROR_CANCELLED) &&
        !g_error_matches(error, WEBKIT_POLICY_ERROR, WEBKIT_POLICY_ERROR_FRAME_LOAD_INTERRUPTED_BY_POLICY_CHANGE)) {
        g_free(view->error);
        view->error = g_strdup(error->message);
    }
    return TRUE;
}

static void terminated(WebKitWebView *web, WebKitWebProcessTerminationReason reason, MWView *view)
{
    (void) web;
    (void) reason;
    g_free(view->error);
    view->error = g_strdup("The web page process stopped.");
}

/* ---- Sessions and downloads ------------------------------------------------------------------ */

static char *storage_data, *storage_cache, *download_folder;
static WebKitNetworkSession *stored; // every view's that's kept in storage
static bool tracking_prevention;     // WebKit's: see mw_set_tracking_prevention

typedef struct {
    uint64_t id;
    WebKitDownload *download;
    char *uri, *path, *error;
    MWDownloadStatus status;
} Download;

static GPtrArray *downloads; // Download, oldest first
static uint64_t downloads_serial, last_download_id;

void mw_set_storage(const char *data_dir, const char *cache_dir)
{
    if (g_strcmp0(data_dir, storage_data) == 0 && g_strcmp0(cache_dir, storage_cache) == 0)
        return;
    g_free(storage_data);
    g_free(storage_cache);
    storage_data = g_strdup(data_dir);
    storage_cache = g_strdup(cache_dir);
    // Views already open keep the session they have
    g_clear_object(&stored);
}

void mw_set_download_folder(const char *folder)
{
    g_free(download_folder);
    download_folder = g_strdup(folder);
}

uint64_t mw_downloads_changed(void) { return downloads_serial; }
unsigned mw_download_count(void) { return downloads ? downloads->len : 0; }

MWDownload mw_download(unsigned index)
{
    if (!downloads || index >= downloads->len)
        return (MWDownload) { 0 };
    Download *d = g_ptr_array_index(downloads, index);
    return (MWDownload) {
        d->id, d->uri, d->path, d->error,
        d->status == MW_DOWNLOAD_FINISHED ? 1 : webkit_download_get_estimated_progress(d->download),
        webkit_download_get_received_data_length(d->download),
        d->status
    };
}

static Download *find_download(uint64_t id, unsigned *index)
{
    for (unsigned i = 0; downloads && i < downloads->len; ++i) {
        Download *d = g_ptr_array_index(downloads, i);
        if (d->id == id) {
            if (index)
                *index = i;
            return d;
        }
    }
    return NULL;
}

void mw_download_cancel(uint64_t id)
{
    Download *d = find_download(id, NULL);
    if (d && d->status == MW_DOWNLOAD_RUNNING)
        webkit_download_cancel(d->download);
    poke();
}

static void free_download(void *data)
{
    Download *d = data;
    g_signal_handlers_disconnect_by_data(d->download, d);
    g_object_unref(d->download);
    g_free(d->uri);
    g_free(d->path);
    g_free(d->error);
    g_free(d);
}

void mw_download_forget(uint64_t id)
{
    unsigned i;
    Download *d = find_download(id, &i);
    if (!d || d->status == MW_DOWNLOAD_RUNNING)
        return;
    g_ptr_array_remove_index(downloads, i);
    ++downloads_serial;
}

/// `name`, as a page suggested it, made safe to save in the downloads folder: no folders, no dot names.
static char *file_name(const char *name)
{
    char *base = name && *name ? g_path_get_basename(name) : NULL;
    if (!base || !*base || strcmp(base, ".") == 0 || strcmp(base, "..") == 0 || strcmp(base, G_DIR_SEPARATOR_S) == 0) {
        g_free(base);
        return g_strdup("download");
    }
    return base;
}

/// A path in `folder` for `name` that's not taken: "name.pdf", or "name (2).pdf" and so on.
static char *free_path(const char *folder, const char *name)
{
    char *path = g_build_filename(folder, name, NULL);
    const char *dot = strrchr(name, '.');
    if (!dot || dot == name)
        dot = name + strlen(name);
    for (unsigned n = 2; g_file_test(path, G_FILE_TEST_EXISTS) && n < 10000; ++n) {
        g_free(path);
        char *numbered = g_strdup_printf("%.*s (%u)%s", (int) (dot - name), name, n, dot);
        path = g_build_filename(folder, numbered, NULL);
        g_free(numbered);
    }
    return path;
}

static gboolean download_destination(WebKitDownload *download, char *suggested, Download *d)
{
    if (!download_folder) {
        webkit_download_cancel(download);
        return TRUE;
    }
    g_mkdir_with_parents(download_folder, 0755);
    char *name = file_name(suggested);
    g_free(d->path);
    d->path = free_path(download_folder, name);
    g_free(name);
    webkit_download_set_destination(download, d->path);
    ++downloads_serial;
    return TRUE;
}

static void download_progress(WebKitDownload *download, guint64 length, Download *d)
{
    (void) download;
    (void) length;
    (void) d;
    ++downloads_serial;
}

static void download_failed(WebKitDownload *download, GError *error, Download *d)
{
    (void) download;
    if (g_error_matches(error, WEBKIT_DOWNLOAD_ERROR, WEBKIT_DOWNLOAD_ERROR_CANCELLED_BY_USER)) {
        d->status = MW_DOWNLOAD_CANCELLED;
    } else {
        d->status = MW_DOWNLOAD_FAILED;
        g_free(d->error);
        d->error = g_strdup(error->message);
    }
    ++downloads_serial;
}

static void download_finished(WebKitDownload *download, Download *d)
{
    (void) download;
    // Emitted after "failed" too: only a download that didn't fail has finished
    if (d->status == MW_DOWNLOAD_RUNNING)
        d->status = MW_DOWNLOAD_FINISHED;
    ++downloads_serial;
}

static void download_started(WebKitNetworkSession *session, WebKitDownload *download, void *data)
{
    (void) session;
    (void) data;
    if (!download_folder) {
        webkit_download_cancel(download);
        return;
    }
    if (!downloads)
        downloads = g_ptr_array_new_with_free_func(free_download);
    Download *d = g_new0(Download, 1);
    d->id = ++last_download_id;
    d->download = g_object_ref(download);
    WebKitURIRequest *request = webkit_download_get_request(download);
    d->uri = g_strdup(request ? webkit_uri_request_get_uri(request) : NULL);
    d->status = MW_DOWNLOAD_RUNNING;
    webkit_download_set_allow_overwrite(download, FALSE);
    g_signal_connect(download, "decide-destination", G_CALLBACK(download_destination), d);
    g_signal_connect(download, "received-data", G_CALLBACK(download_progress), d);
    g_signal_connect(download, "failed", G_CALLBACK(download_failed), d);
    g_signal_connect(download, "finished", G_CALLBACK(download_finished), d);
    g_ptr_array_add(downloads, d);
    ++downloads_serial;
}

// Page icons kept by a session -- in memory for an ephemeral one, beside its data otherwise --
// so its views can say theirs (see page_icons_changed)
static void keep_icons(WebKitNetworkSession *session)
{
#ifdef MW_PAGE_ICONS
    webkit_website_data_manager_set_favicons_enabled(webkit_network_session_get_website_data_manager(session), TRUE);
#else
    (void) session;
#endif
}

/// A session for a new view: the one kept in storage, or, if ephemeral or there's none, its own.
static WebKitNetworkSession *session_for(bool ephemeral)
{
    if (ephemeral || !storage_data) {
        WebKitNetworkSession *session = webkit_network_session_new_ephemeral();
        g_signal_connect(session, "download-started", G_CALLBACK(download_started), NULL);
        keep_icons(session);
        webkit_network_session_set_itp_enabled(session, tracking_prevention);
        return session;
    }
    if (!stored) {
        g_mkdir_with_parents(storage_data, 0700);
        if (storage_cache)
            g_mkdir_with_parents(storage_cache, 0700);
        stored = webkit_network_session_new(storage_data, storage_cache);
        // Cookies, and so logins, are kept too: they're the one thing a session keeps in memory by default
        char *cookies = g_build_filename(storage_data, "cookies.sqlite", NULL);
        webkit_cookie_manager_set_persistent_storage(webkit_network_session_get_cookie_manager(stored), cookies,
                                                     WEBKIT_COOKIE_PERSISTENT_STORAGE_SQLITE);
        g_free(cookies);
        g_signal_connect(stored, "download-started", G_CALLBACK(download_started), NULL);
        keep_icons(stored);
        webkit_network_session_set_itp_enabled(stored, tracking_prevention);
    }
    return g_object_ref(stored);
}

void mw_set_tracking_prevention(bool on)
{
    tracking_prevention = on;
    if (stored)
        webkit_network_session_set_itp_enabled(stored, on);
}

/* ---- Content blocking ------------------------------------------------------------------------ */

/*
    Lists of rules for what pages may load, in WebKit's content blocker format, each fetched from a
    URL and compiled into the filter store once, then loaded from there until it's older than the
    age given, when it's fetched again -- and in the meantime, the one compiled before is used.
*/
typedef struct {
    char *url, *id;                  // id: the URL's checksum, for the store
    WebKitUserContentFilter *filter; // once it's loaded or fetched
    GCancellable *cancel;            // everything it's doing: cancelled when it's dropped
    bool busy;
    char *error;                     // why the last fetch failed
} FilterList;

static WebKitUserContentFilterStore *filter_store;
static char *filter_folder;
static GPtrArray *filter_lists;       // FilterList
static unsigned filter_max_age;       // seconds
static GHashTable *filter_exceptions; // hosts whose pages aren't filtered, and their subdomains'
static SoupSession *filter_session;
static unsigned filters_serial;

static void apply_filters(MWView *view)
{
    WebKitUserContentManager *content = webkit_web_view_get_user_content_manager(view->web);
    webkit_user_content_manager_remove_all_filters(content);
    if (view->unfiltered || !filter_lists)
        return;
    for (unsigned i = 0; i < filter_lists->len; ++i) {
        FilterList *list = g_ptr_array_index(filter_lists, i);
        if (list->filter)
            webkit_user_content_manager_add_filter(content, list->filter);
    }
}

static void filters_changed(void)
{
    for (GList *l = live_views; l; l = l->next)
        apply_filters(l->data);
    ++filters_serial;
    poke();
}

// Whether `uri`'s host, or a domain it's in, is one content blocking leaves alone
static bool excepted(const char *uri)
{
    if (!filter_exceptions || !uri)
        return false;
    GUri *parsed = g_uri_parse(uri, G_URI_FLAGS_NONE, NULL);
    const char *host = parsed ? g_uri_get_host(parsed) : NULL;
    bool found = false;
    for (const char *h = host; h && *h && !found; h = strchr(h, '.') ? strchr(h, '.') + 1 : NULL)
        found = g_hash_table_contains(filter_exceptions, h);
    if (parsed)
        g_uri_unref(parsed);
    return found;
}

// A page's starting: filtered, or not if its site's an exception
static void filter_for(MWView *view, const char *uri)
{
    const bool unfiltered = excepted(uri);
    if (unfiltered != view->unfiltered) {
        view->unfiltered = unfiltered;
        apply_filters(view);
    }
}

static void free_filter_list(void *data)
{
    FilterList *list = data;
    g_cancellable_cancel(list->cancel);
    g_object_unref(list->cancel);
    g_clear_object(&list->filter);
    g_free(list->url);
    g_free(list->id);
    g_free(list->error);
    g_free(list);
}

// When each list was last fetched, and from where, beside the compiled ones
static char *fetched_path(void) { return g_build_filename(filter_folder, "fetched.ini", NULL); }

static gint64 fetched_at(const char *id)
{
    GKeyFile *file = g_key_file_new();
    char *path = fetched_path();
    gint64 at = 0;
    if (g_key_file_load_from_file(file, path, G_KEY_FILE_NONE, NULL))
        at = g_key_file_get_int64(file, id, "fetched", NULL);
    g_free(path);
    g_key_file_free(file);
    return at;
}

static void note_fetched(FilterList *list)
{
    GKeyFile *file = g_key_file_new();
    char *path = fetched_path();
    g_key_file_load_from_file(file, path, G_KEY_FILE_KEEP_COMMENTS, NULL);
    g_key_file_set_string(file, list->id, "url", list->url);
    g_key_file_set_int64(file, list->id, "fetched", g_get_real_time() / G_USEC_PER_SEC);
    g_key_file_save_to_file(file, path, NULL);
    g_free(path);
    g_key_file_free(file);
}

static void list_failed(FilterList *list, const char *why)
{
    g_free(list->error);
    list->error = g_strdup(why ? why : "It couldn't be fetched");
    list->busy = false;
    ++filters_serial;
    poke();
}

static void install(FilterList *list, WebKitUserContentFilter *filter)
{
    g_clear_object(&list->filter);
    list->filter = filter;
    g_clear_pointer(&list->error, g_free);
    filters_changed();
}

static void list_saved(GObject *source, GAsyncResult *result, gpointer data)
{
    GError *error = NULL;
    WebKitUserContentFilter *filter =
        webkit_user_content_filter_store_save_finish(WEBKIT_USER_CONTENT_FILTER_STORE(source), result, &error);
    if (g_error_matches(error, G_IO_ERROR, G_IO_ERROR_CANCELLED)) {
        g_error_free(error);
        return; // and the list's gone
    }
    FilterList *list = data;
    if (filter) {
        note_fetched(list);
        install(list, filter);
        list->busy = false;
    } else
        list_failed(list, error ? error->message : NULL); // not rules WebKit can read
    if (error)
        g_error_free(error);
}

static void list_fetched(GObject *source, GAsyncResult *result, gpointer data)
{
    GError *error = NULL;
    GBytes *body = soup_session_send_and_read_finish(SOUP_SESSION(source), result, &error);
    if (g_error_matches(error, G_IO_ERROR, G_IO_ERROR_CANCELLED)) {
        g_error_free(error);
        if (body)
            g_bytes_unref(body);
        return;
    }
    FilterList *list = data;
    SoupMessage *message = soup_session_get_async_result_message(SOUP_SESSION(source), result);
    const guint status = message ? soup_message_get_status(message) : 0;
    if (body && SOUP_STATUS_IS_SUCCESSFUL(status) && g_bytes_get_size(body))
        webkit_user_content_filter_store_save(filter_store, list->id, body, list->cancel, list_saved, list);
    else if (error)
        list_failed(list, error->message);
    else {
        char *why = g_strdup_printf("The server answered %u %s", status,
                                    message && soup_message_get_reason_phrase(message) ? soup_message_get_reason_phrase(message) : "");
        list_failed(list, why);
        g_free(why);
    }
    if (body)
        g_bytes_unref(body);
    if (error)
        g_error_free(error);
}

static void fetch_list(FilterList *list)
{
    list->busy = true;
    if (!filter_session)
        filter_session = soup_session_new_with_options("timeout", 120, NULL);
    SoupMessage *message = soup_message_new(SOUP_METHOD_GET, list->url);
    if (!message) {
        list_failed(list, "That isn't a web address");
        return;
    }
    soup_session_send_and_read_async(filter_session, message, G_PRIORITY_LOW, list->cancel, list_fetched, list);
    g_object_unref(message);
    ++filters_serial;
    poke();
}

static void list_loaded(GObject *source, GAsyncResult *result, gpointer data)
{
    GError *error = NULL;
    WebKitUserContentFilter *filter =
        webkit_user_content_filter_store_load_finish(WEBKIT_USER_CONTENT_FILTER_STORE(source), result, &error);
    if (g_error_matches(error, G_IO_ERROR, G_IO_ERROR_CANCELLED)) {
        g_error_free(error);
        return;
    }
    if (error)
        g_error_free(error);
    FilterList *list = data;
    if (filter)
        install(list, filter); // used while a newer one's fetched, if it's due
    const gint64 age = g_get_real_time() / G_USEC_PER_SEC - fetched_at(list->id);
    if (!filter || age < 0 || age >= (gint64) filter_max_age)
        fetch_list(list);
    else {
        list->busy = false;
        ++filters_serial;
        poke();
    }
}

void mw_content_filters(const char *folder, const char *const *urls, unsigned max_age_seconds)
{
    g_clear_pointer(&filter_lists, g_ptr_array_unref);
    filter_max_age = max_age_seconds;
    if (folder && g_strcmp0(folder, filter_folder) != 0) {
        g_free(filter_folder);
        filter_folder = g_strdup(folder);
        g_mkdir_with_parents(folder, 0700);
        g_clear_object(&filter_store);
        filter_store = webkit_user_content_filter_store_new(folder);
    }
    if (urls && *urls && filter_store) {
        filter_lists = g_ptr_array_new_with_free_func(free_filter_list);
        for (const char *const *url = urls; *url; ++url) {
            FilterList *list = g_new0(FilterList, 1);
            list->url = g_strdup(*url);
            list->id = g_compute_checksum_for_string(G_CHECKSUM_SHA256, *url, -1);
            list->cancel = g_cancellable_new();
            list->busy = true;
            g_ptr_array_add(filter_lists, list);
            webkit_user_content_filter_store_load(filter_store, list->id, list->cancel, list_loaded, list);
        }
    }
    filters_changed();
}

void mw_content_filters_update(void)
{
    for (unsigned i = 0; filter_lists && i < filter_lists->len; ++i) {
        FilterList *list = g_ptr_array_index(filter_lists, i);
        if (!list->busy)
            fetch_list(list);
    }
}

MWFilters mw_content_filters_state(void)
{
    MWFilters state = { .serial = filters_serial };
    for (unsigned i = 0; filter_lists && i < filter_lists->len; ++i) {
        FilterList *list = g_ptr_array_index(filter_lists, i);
        ++state.lists;
        state.ready += list->filter != NULL;
        state.busy += list->busy;
        const gint64 at = fetched_at(list->id);
        if (at > state.updated)
            state.updated = at;
        if (list->error && !state.error)
            state.error = list->error;
    }
    if (!state.error)
        state.error = "";
    return state;
}

void mw_content_filter_exceptions(const char *const *hosts)
{
    g_clear_pointer(&filter_exceptions, g_hash_table_unref);
    if (hosts && *hosts) {
        filter_exceptions = g_hash_table_new_full(g_str_hash, g_str_equal, g_free, NULL);
        for (const char *const *host = hosts; *host; ++host)
            if (**host)
                g_hash_table_add(filter_exceptions, g_ascii_strdown(*host, -1));
    }
    for (GList *l = live_views; l; l = l->next) {
        MWView *view = l->data;
        filter_for(view, webkit_web_view_get_uri(view->web));
    }
    poke();
}

/* ---- Spelling -------------------------------------------------------------------------------- */

void mw_set_spell_checking(bool on, const char *const *languages)
{
    WebKitWebContext *context = webkit_web_context_get_default();
    if (on) {
        // The desktop's languages, as Enchant names its dictionaries -- en_GB, not en_GB.UTF-8
        GPtrArray *wanted = g_ptr_array_new_with_free_func(g_free);
        const char *const *names = languages && *languages ? languages : g_get_language_names();
        for (const char *const *name = names; *name; ++name) {
            if (!strcmp(*name, "C") || !strcmp(*name, "POSIX") || strchr(*name, '.') || strchr(*name, '@'))
                continue;
            g_ptr_array_add(wanted, g_strdup(*name));
        }
        g_ptr_array_add(wanted, NULL);
        webkit_web_context_set_spell_checking_languages(context, (const char *const *) wanted->pdata);
        g_ptr_array_unref(wanted);
    }
    webkit_web_context_set_spell_checking_enabled(context, on);
}

/* ---- Page icons ------------------------------------------------------------------------------ */

#ifdef MW_PAGE_ICONS
/*
    The page's icons changed: the one kept is the one nearest 32 pixels across, a bigger one before
    a smaller -- shown at 16 points, that's sharp on a screen at twice the scale, and scales down
    well on one that isn't.
*/
static void page_icons_changed(WebKitWebView *web, GParamSpec *pspec, MWView *view)
{
    (void) pspec;
    WebKitImageList *icons = webkit_web_view_get_page_icons(web);
    const gsize count = icons ? webkit_image_list_get_length(icons) : 0;
    WebKitImage *best = NULL;
    int best_score = INT_MAX;
    for (gsize i = 0; i < count; ++i) {
        WebKitImage *image = webkit_image_list_get(icons, i);
        const int width = webkit_image_get_width(image);
        if (width <= 0 || webkit_image_get_height(image) <= 0)
            continue;
        const int score = width >= 32 ? width - 32 : (32 - width) * 4;
        if (score < best_score) {
            best = image;
            best_score = score;
        }
    }
    if (best == view->icon)
        return;
    g_clear_object(&view->icon);
    view->icon = best ? g_object_ref(best) : NULL;
    ++view->icon_serial;
}
#endif

#ifdef MW_PAGE_ICONS
static MWIcon image_pixels(WebKitImage *image)
{
    if (image) {
        GBytes *bytes = webkit_image_as_bytes(image);
        const unsigned width = (unsigned) webkit_image_get_width(image);
        const unsigned height = (unsigned) webkit_image_get_height(image);
        const unsigned stride = webkit_image_get_stride(image);
        gsize size = 0;
        const void *pixels = bytes ? g_bytes_get_data(bytes, &size) : NULL;
        if (pixels && size >= (gsize) stride * height)
            return (MWIcon) { pixels, width, height, stride };
    }
    return (MWIcon) { NULL, 0, 0, 0 };
}
#endif

MWIcon mw_icon(MWView *view)
{
#ifdef MW_PAGE_ICONS
    return image_pixels(view->icon);
#else
    (void) view;
    return (MWIcon) { NULL, 0, 0, 0 };
#endif
}

/* ---- Snapshots ------------------------------------------------------------------------------- */

#ifdef MW_PAGE_ICONS
// Called whether the picture was taken or not. Cancelled means the view's gone: it isn't touched
static void snapshot_taken(GObject *source, GAsyncResult *result, gpointer data)
{
    GError *error = NULL;
    WebKitImage *image = webkit_web_view_get_snapshot_finish(WEBKIT_WEB_VIEW(source), result, &error);
    if (g_error_matches(error, G_IO_ERROR, G_IO_ERROR_CANCELLED)) {
        g_error_free(error);
        g_clear_object(&image);
        return;
    }
    g_clear_error(&error);
    MWView *view = data;
    g_clear_object(&view->snapshotting);
    if (image) {
        g_clear_object(&view->snapshot);
        view->snapshot = image;
        ++view->snapshot_serial;
    }
    poke();
}
#endif

void mw_snapshot(MWView *view)
{
#ifdef MW_PAGE_ICONS
    if (view->snapshotting)
        return;
    view->snapshotting = g_cancellable_new();
    webkit_web_view_get_snapshot(view->web, WEBKIT_SNAPSHOT_REGION_VISIBLE, WEBKIT_SNAPSHOT_OPTIONS_NONE,
                                 view->snapshotting, snapshot_taken, view);
    poke();
#else
    (void) view;
#endif
}

MWIcon mw_snapshot_image(MWView *view)
{
#ifdef MW_PAGE_ICONS
    return image_pixels(view->snapshot);
#else
    (void) view;
    return (MWIcon) { NULL, 0, 0, 0 };
#endif
}

/* ---- Views, continued ------------------------------------------------------------------------ */

static void ask_for_window(MWView *view, const char *uri, bool background)
{
    if (!uri || !*uri)
        return;
    NewWindow *w = g_new(NewWindow, 1);
    w->uri = g_strdup(uri);
    w->background = background;
    g_queue_push_tail(&view->new_windows, w);
}

static gboolean decide_policy(WebKitWebView *web, WebKitPolicyDecision *decision,
                              WebKitPolicyDecisionType type, MWView *view)
{
    (void) web;
    if (type == WEBKIT_POLICY_DECISION_TYPE_RESPONSE) {
        // What WebKit can't show, it ignores, unless it's told to download it: for the top of a
        // page, a download it is. (An attachment WebKit downloads already.)
        WebKitResponsePolicyDecision *response = WEBKIT_RESPONSE_POLICY_DECISION(decision);
        if (!webkit_response_policy_decision_is_main_frame_main_resource(response)
            || webkit_response_policy_decision_is_mime_type_supported(response))
            return FALSE;
        if (download_folder)
            webkit_policy_decision_download(decision);
        else
            webkit_policy_decision_ignore(decision);
        return TRUE;
    }

    WebKitNavigationAction *action =
        webkit_navigation_policy_decision_get_navigation_action(WEBKIT_NAVIGATION_POLICY_DECISION(decision));
    // A link clicked with the middle button, or Ctrl, is for a new tab behind this one
    const bool link = webkit_navigation_action_get_navigation_type(action) == WEBKIT_NAVIGATION_TYPE_LINK_CLICKED;
    const guint button = webkit_navigation_action_get_mouse_button(action);
    const guint mods = webkit_navigation_action_get_modifiers(action);
    const bool behind = link && (button == 2 || (button == 1 && (mods & WPE_MODIFIER_KEYBOARD_CONTROL)));
    // Any other new window is WebKit's to open, as a view linked to this one (see create)
    if (!behind)
        return FALSE;
    // A link for a new tab behind: the app opens it as it sees fit, with no link to this page
    WebKitURIRequest *request = webkit_navigation_action_get_request(action);
    ask_for_window(view, request ? webkit_uri_request_get_uri(request) : NULL, behind);
    webkit_policy_decision_ignore(decision);
    return TRUE;
}

static void found_text(WebKitFindController *find, guint matches, MWView *view)
{
    (void) find;
    view->find_matches = matches > INT_MAX ? INT_MAX : (int) matches;
}

static void found_no_text(WebKitFindController *find, MWView *view)
{
    (void) find;
    view->find_matches = 0;
}

/* ---- What a page asks of the app ------------------------------------------------------------- */

typedef struct {
    char *label;
    unsigned flags;
    MWMenuAction action;
    GAction *gaction; // a context menu item's, and what it's activated with
    GVariant *target;
} Item;

typedef struct {
    unsigned id;
    MWRequestKind kind;
    unsigned flags;
    char *message, *text, *uri, *image_uri, *media_uri;
    int x, y, width, height;
    GArray *items; // Item
    unsigned withdrawn;
    bool taken;
    // What WebKit's waiting on, one of them, by kind, with a reference held
    WebKitScriptDialog *dialog;
    GObject *object;
    gulong handler; // the object's signal that the request's gone, connected while it's waiting
    void *data;     // what a request of mayfair-web's own holds, freed with it
    GDestroyNotify free_data;
} Pending;

static void clear_item(void *data)
{
    Item *item = data;
    g_free(item->label);
    g_clear_object(&item->gaction);
    g_clear_pointer(&item->target, g_variant_unref);
}

static void free_pending(Pending *p)
{
    if (p->handler)
        g_signal_handler_disconnect(p->object, p->handler);
    if (p->dialog)
        webkit_script_dialog_unref(p->dialog);
    g_clear_object(&p->object);
    if (p->free_data)
        p->free_data(p->data);
    if (p->items)
        g_array_free(p->items, TRUE);
    g_free(p->message);
    g_free(p->text);
    g_free(p->uri);
    g_free(p->image_uri);
    g_free(p->media_uri);
    g_free(p);
}

static void store_login(void *candidate);

static Pending *ask(MWView *view, MWRequestKind kind)
{
    Pending *p = g_new0(Pending, 1);
    p->id = ++view->last_request;
    p->kind = kind;
    g_queue_push_tail(&view->requests, p);
    poke();
    return p;
}

static void add_item(Pending *p, const char *label, unsigned flags, MWMenuAction action)
{
    if (!p->items) {
        p->items = g_array_new(FALSE, TRUE, sizeof(Item));
        g_array_set_clear_func(p->items, clear_item);
    }
    Item item = { g_strdup(label ? label : ""), flags, action, NULL, NULL };
    g_array_append_val(p->items, item);
}

static Pending *find_request(MWView *view, unsigned id)
{
    for (GList *l = view->requests.head; l; l = l->next)
        if (((Pending *) l->data)->id == id)
            return l->data;
    return NULL;
}

/*
    WebKit's taken back what it asked: unless the app hasn't seen it yet, it's told, so it can
    take down what it shows for it.
*/
static void withdraw(MWView *view, Pending *p)
{
    if (p->handler) {
        g_signal_handler_disconnect(p->object, p->handler);
        p->handler = 0;
    }
    g_queue_remove(&view->requests, p);
    const bool taken = p->taken;
    const unsigned id = p->id;
    free_pending(p);
    if (taken)
        ask(view, MW_REQUEST_WITHDRAWN)->withdrawn = id;
}

static void withdraw_object(GObject *object, MWView *view)
{
    for (GList *l = view->requests.head; l; l = l->next) {
        Pending *p = l->data;
        if (p->object == object) {
            withdraw(view, p);
            return;
        }
    }
}

static gboolean script_dialog(WebKitWebView *web, WebKitScriptDialog *dialog, MWView *view)
{
    (void) web;
    MWRequestKind kind;
    switch (webkit_script_dialog_get_dialog_type(dialog)) {
    case WEBKIT_SCRIPT_DIALOG_ALERT: kind = MW_REQUEST_ALERT; break;
    case WEBKIT_SCRIPT_DIALOG_CONFIRM: kind = MW_REQUEST_CONFIRM; break;
    case WEBKIT_SCRIPT_DIALOG_PROMPT: kind = MW_REQUEST_PROMPT; break;
    default: kind = MW_REQUEST_LEAVE; break;
    }
    Pending *p = ask(view, kind);
    p->message = g_strdup(webkit_script_dialog_get_message(dialog));
    if (kind == MW_REQUEST_PROMPT)
        p->text = g_strdup(webkit_script_dialog_prompt_get_default_text(dialog));
    p->dialog = webkit_script_dialog_ref(dialog);
    return TRUE;
}

static void option_menu_closed(WebKitOptionMenu *menu, MWView *view)
{
    withdraw_object(G_OBJECT(menu), view);
}

static gboolean show_option_menu(WebKitWebView *web, WebKitOptionMenu *menu, WebKitRectangle *rect, MWView *view)
{
    (void) web;
    Pending *p = ask(view, MW_REQUEST_CHOICE);
    if (rect) {
        p->x = rect->x;
        p->y = rect->y;
        p->width = rect->width;
        p->height = rect->height;
    }
    const guint count = webkit_option_menu_get_n_items(menu);
    for (guint i = 0; i < count; ++i) {
        WebKitOptionMenuItem *item = webkit_option_menu_get_item(menu, i);
        unsigned flags = 0;
        if (webkit_option_menu_item_is_enabled(item))
            flags |= MW_ITEM_ENABLED;
        if (webkit_option_menu_item_is_selected(item))
            flags |= MW_ITEM_SELECTED;
        if (webkit_option_menu_item_is_group_label(item))
            flags |= MW_ITEM_GROUP_LABEL;
        if (webkit_option_menu_item_is_group_child(item))
            flags |= MW_ITEM_GROUP_CHILD;
        add_item(p, webkit_option_menu_item_get_label(item), flags, MW_MENU_OTHER);
    }
    p->object = g_object_ref(G_OBJECT(menu));
    p->handler = g_signal_connect(menu, "close", G_CALLBACK(option_menu_closed), view);
    return TRUE;
}

static gboolean run_file_chooser(WebKitWebView *web, WebKitFileChooserRequest *request, MWView *view)
{
    (void) web;
    Pending *p = ask(view, MW_REQUEST_FILES);
    if (webkit_file_chooser_request_get_select_multiple(request))
        p->flags |= MW_REQUEST_MULTIPLE;
    const char *const *types = webkit_file_chooser_request_get_mime_types(request);
    for (; types && *types; ++types)
        add_item(p, *types, MW_ITEM_ENABLED, MW_MENU_OTHER);
    p->object = g_object_ref(G_OBJECT(request));
    return TRUE;
}

static void authentication_cancelled(WebKitAuthenticationRequest *request, MWView *view)
{
    withdraw_object(G_OBJECT(request), view);
}

static gboolean authenticate(WebKitWebView *web, WebKitAuthenticationRequest *request, MWView *view)
{
    (void) web;
    switch (webkit_authentication_request_get_scheme(request)) {
    case WEBKIT_AUTHENTICATION_SCHEME_CLIENT_CERTIFICATE_REQUESTED:
    case WEBKIT_AUTHENTICATION_SCHEME_SERVER_TRUST_EVALUATION_REQUESTED:
    case WEBKIT_AUTHENTICATION_SCHEME_CLIENT_CERTIFICATE_PIN_REQUESTED:
        // Certificates of the user's own aren't something the app can give
        webkit_authentication_request_cancel(request);
        return TRUE;
    default:
        break;
    }
    Pending *p = ask(view, MW_REQUEST_LOGIN);
    if (webkit_authentication_request_is_retry(request))
        p->flags |= MW_REQUEST_RETRY;
    if (webkit_authentication_request_is_for_proxy(request))
        p->flags |= MW_REQUEST_PROXY;
    const char *host = webkit_authentication_request_get_host(request);
    const guint port = webkit_authentication_request_get_port(request);
    p->uri = port && port != 80 && port != 443 ? g_strdup_printf("%s:%u", host ? host : "", port) : g_strdup(host);
    p->message = g_strdup(webkit_authentication_request_get_realm(request));
    WebKitCredential *proposed = webkit_authentication_request_get_proposed_credential(request);
    if (proposed) {
        p->text = g_strdup(webkit_credential_get_username(proposed));
        webkit_credential_free(proposed);
    }
    p->object = g_object_ref(G_OBJECT(request));
    p->handler = g_signal_connect(request, "cancelled", G_CALLBACK(authentication_cancelled), view);
    return TRUE;
}

static gboolean permission_request(WebKitWebView *web, WebKitPermissionRequest *request, MWView *view)
{
    (void) web;
    unsigned wants = 0;
    char *domain = NULL;
    if (WEBKIT_IS_USER_MEDIA_PERMISSION_REQUEST(request)) {
        WebKitUserMediaPermissionRequest *media = WEBKIT_USER_MEDIA_PERMISSION_REQUEST(request);
        if (webkit_user_media_permission_is_for_display_device(media))
            wants |= MW_PERMISSION_SCREEN;
        if (webkit_user_media_permission_is_for_video_device(media))
            wants |= MW_PERMISSION_CAMERA;
        if (webkit_user_media_permission_is_for_audio_device(media))
            wants |= MW_PERMISSION_MICROPHONE;
    } else if (WEBKIT_IS_GEOLOCATION_PERMISSION_REQUEST(request))
        wants = MW_PERMISSION_LOCATION;
    else if (WEBKIT_IS_NOTIFICATION_PERMISSION_REQUEST(request))
        wants = MW_PERMISSION_NOTIFICATIONS;
    else if (WEBKIT_IS_POINTER_LOCK_PERMISSION_REQUEST(request))
        wants = MW_PERMISSION_POINTER_LOCK;
    else if (WEBKIT_IS_DEVICE_INFO_PERMISSION_REQUEST(request))
        wants = MW_PERMISSION_DEVICES;
    else if (WEBKIT_IS_MEDIA_KEY_SYSTEM_PERMISSION_REQUEST(request))
        wants = MW_PERMISSION_MEDIA_KEYS;
    else if (WEBKIT_IS_WEBSITE_DATA_ACCESS_PERMISSION_REQUEST(request)) {
        wants = MW_PERMISSION_STORAGE;
        domain = g_strdup(webkit_website_data_access_permission_request_get_requesting_domain(
            WEBKIT_WEBSITE_DATA_ACCESS_PERMISSION_REQUEST(request)));
    }
    if (!wants)
        wants = MW_PERMISSION_OTHER;
    Pending *p = ask(view, MW_REQUEST_PERMISSION);
    p->flags = wants;
    p->uri = domain;
    p->object = g_object_ref(G_OBJECT(request));
    return TRUE;
}

static void notification_closed(WebKitNotification *notification, MWView *view)
{
    withdraw_object(G_OBJECT(notification), view);
}

static gboolean show_notification(WebKitWebView *web, WebKitNotification *notification, MWView *view)
{
    (void) web;
    Pending *p = ask(view, MW_REQUEST_NOTIFY);
    p->message = g_strdup(webkit_notification_get_title(notification));
    p->text = g_strdup(webkit_notification_get_body(notification));
    p->object = g_object_ref(G_OBJECT(notification));
    p->handler = g_signal_connect(notification, "closed", G_CALLBACK(notification_closed), view);
    return TRUE;
}

static MWMenuAction menu_action(WebKitContextMenuAction stock)
{
    switch (stock) {
    case WEBKIT_CONTEXT_MENU_ACTION_OPEN_LINK: return MW_MENU_OPEN_LINK;
    case WEBKIT_CONTEXT_MENU_ACTION_OPEN_LINK_IN_NEW_WINDOW: return MW_MENU_OPEN_LINK_IN_NEW_WINDOW;
    case WEBKIT_CONTEXT_MENU_ACTION_OPEN_IMAGE_IN_NEW_WINDOW: return MW_MENU_OPEN_IMAGE_IN_NEW_WINDOW;
    case WEBKIT_CONTEXT_MENU_ACTION_OPEN_VIDEO_IN_NEW_WINDOW:
    case WEBKIT_CONTEXT_MENU_ACTION_OPEN_AUDIO_IN_NEW_WINDOW: return MW_MENU_OPEN_MEDIA_IN_NEW_WINDOW;
    case WEBKIT_CONTEXT_MENU_ACTION_OPEN_FRAME_IN_NEW_WINDOW: return MW_MENU_OPEN_FRAME_IN_NEW_WINDOW;
    case WEBKIT_CONTEXT_MENU_ACTION_GO_BACK: return MW_MENU_BACK;
    case WEBKIT_CONTEXT_MENU_ACTION_GO_FORWARD: return MW_MENU_FORWARD;
    case WEBKIT_CONTEXT_MENU_ACTION_STOP: return MW_MENU_STOP;
    case WEBKIT_CONTEXT_MENU_ACTION_RELOAD: return MW_MENU_RELOAD;
    case WEBKIT_CONTEXT_MENU_ACTION_INSPECT_ELEMENT: return MW_MENU_INSPECT;
    default: return MW_MENU_OTHER;
    }
}

// "_Copy Link" to "Copy Link": the underscores are GTK's mnemonics, and a doubled one a real one
static char *without_mnemonics(const char *title)
{
    GString *out = g_string_new(NULL);
    for (const char *c = title ? title : ""; *c; ++c) {
        if (*c == '_') {
            if (c[1] != '_')
                continue;
            ++c;
        }
        g_string_append_c(out, *c);
    }
    return g_string_free(out, FALSE);
}

/*
    The page's context menu: WebKit's items are handed to the app, which shows its own menu with
    what of them it likes. WebKit gives the items' actions the page once this returns, and empties
    the menu: the actions are kept here, for mw_answer() to activate.
*/
static gboolean context_menu(WebKitWebView *web, WebKitContextMenu *menu, WebKitHitTestResult *hit, MWView *view)
{
    (void) web;
    Pending *p = ask(view, MW_REQUEST_MENU);
    p->x = view->press_x;
    p->y = view->press_y;
    if (hit) {
        if (webkit_hit_test_result_context_is_link(hit))
            p->flags |= MW_HIT_LINK;
        if (webkit_hit_test_result_context_is_image(hit))
            p->flags |= MW_HIT_IMAGE;
        if (webkit_hit_test_result_context_is_media(hit))
            p->flags |= MW_HIT_MEDIA;
        if (webkit_hit_test_result_context_is_editable(hit))
            p->flags |= MW_HIT_EDITABLE;
        if (webkit_hit_test_result_context_is_selection(hit))
            p->flags |= MW_HIT_SELECTION;
        p->uri = g_strdup(webkit_hit_test_result_get_link_uri(hit));
        p->message = g_strdup(webkit_hit_test_result_get_link_label(hit));
        p->image_uri = g_strdup(webkit_hit_test_result_get_image_uri(hit));
        p->media_uri = g_strdup(webkit_hit_test_result_get_media_uri(hit));
    }
    for (GList *l = webkit_context_menu_get_items(menu); l; l = l->next) {
        WebKitContextMenuItem *item = l->data;
        if (webkit_context_menu_item_is_separator(item)) {
            add_item(p, "", MW_ITEM_SEPARATOR, MW_MENU_OTHER);
            continue;
        }
        if (webkit_context_menu_item_get_submenu(item))
            continue; // spelling's guesses, fonts: not in a menu of one level
        GAction *action = webkit_context_menu_item_get_gaction(item);
        unsigned flags = 0;
        if (action && g_action_get_enabled(action))
            flags |= MW_ITEM_ENABLED;
        GVariant *state = action ? g_action_get_state(action) : NULL;
        if (state) {
            if (g_variant_is_of_type(state, G_VARIANT_TYPE_BOOLEAN) && g_variant_get_boolean(state))
                flags |= MW_ITEM_SELECTED;
            g_variant_unref(state);
        }
        char *label = without_mnemonics(webkit_context_menu_item_get_title(item));
        add_item(p, label, flags, menu_action(webkit_context_menu_item_get_stock_action(item)));
        g_free(label);
        Item *added = &g_array_index(p->items, Item, p->items->len - 1);
        added->gaction = action ? g_object_ref(action) : NULL;
        GVariant *target = webkit_context_menu_item_get_gaction_target(item);
        added->target = target ? g_variant_ref(target) : NULL;
    }
    // Trailing and doubled separators, as items left out leave them
    while (p->items && p->items->len
           && (g_array_index(p->items, Item, p->items->len - 1).flags & MW_ITEM_SEPARATOR))
        g_array_remove_index(p->items, p->items->len - 1);
    for (guint i = 1; p->items && i < p->items->len;) {
        if ((g_array_index(p->items, Item, i).flags & MW_ITEM_SEPARATOR)
            && (g_array_index(p->items, Item, i - 1).flags & MW_ITEM_SEPARATOR))
            g_array_remove_index(p->items, i);
        else
            ++i;
    }
    if (p->items && p->items->len && (g_array_index(p->items, Item, 0).flags & MW_ITEM_SEPARATOR))
        g_array_remove_index(p->items, 0);
    return TRUE;
}

bool mw_take_request(MWView *view, MWRequest *request)
{
    for (GList *l = view->requests.head; l; l = l->next) {
        Pending *p = l->data;
        if (p->taken)
            continue;
        p->taken = true;
        *request = (MWRequest) {
            p->id, p->kind, p->flags,
            p->message ? p->message : "", p->text ? p->text : "", p->uri ? p->uri : "",
            p->image_uri ? p->image_uri : "", p->media_uri ? p->media_uri : "",
            p->x, p->y, p->width, p->height,
            p->items ? p->items->len : 0,
            p->withdrawn
        };
        // Word that one's withdrawn needs no answer
        if (p->kind == MW_REQUEST_WITHDRAWN) {
            g_queue_delete_link(&view->requests, l);
            free_pending(p);
            request->message = request->text = request->uri = request->image_uri = request->media_uri = "";
        }
        return true;
    }
    return false;
}

MWItem mw_request_item(MWView *view, unsigned id, unsigned index)
{
    Pending *p = find_request(view, id);
    if (!p || !p->items || index >= p->items->len)
        return (MWItem) { "", 0, MW_MENU_OTHER };
    Item *item = &g_array_index(p->items, Item, index);
    return (MWItem) { item->label, item->flags, item->action };
}

void mw_answer(MWView *view, unsigned id, bool ok, unsigned index, const char *text, const char *text2)
{
    Pending *p = find_request(view, id);
    if (!p)
        return;
    g_queue_remove(&view->requests, p);
    if (p->handler) {
        g_signal_handler_disconnect(p->object, p->handler);
        p->handler = 0;
    }
    switch (p->kind) {
    case MW_REQUEST_ALERT:
    case MW_REQUEST_CONFIRM:
    case MW_REQUEST_PROMPT:
    case MW_REQUEST_LEAVE:
        // A prompt turned down answers null: its text unset
        if (p->kind == MW_REQUEST_PROMPT) {
            if (ok)
                webkit_script_dialog_prompt_set_text(p->dialog, text ? text : "");
        } else if (p->kind != MW_REQUEST_ALERT)
            webkit_script_dialog_confirm_set_confirmed(p->dialog, ok);
        webkit_script_dialog_close(p->dialog);
        break;
    case MW_REQUEST_CHOICE: {
        WebKitOptionMenu *menu = WEBKIT_OPTION_MENU(p->object);
        if (ok && index < webkit_option_menu_get_n_items(menu))
            webkit_option_menu_activate_item(menu, index);
        webkit_option_menu_close(menu);
        break;
    }
    case MW_REQUEST_FILES: {
        WebKitFileChooserRequest *request = WEBKIT_FILE_CHOOSER_REQUEST(p->object);
        char **paths = ok && text && *text ? g_strsplit(text, "\n", -1) : NULL;
        if (paths && *paths) {
            // Only the first, if the page takes one
            if (!(p->flags & MW_REQUEST_MULTIPLE) && paths[1]) {
                g_free(paths[1]);
                paths[1] = NULL;
            }
            webkit_file_chooser_request_select_files(request, (const char *const *) paths);
        } else
            webkit_file_chooser_request_cancel(request);
        g_strfreev(paths);
        break;
    }
    case MW_REQUEST_LOGIN: {
        WebKitAuthenticationRequest *request = WEBKIT_AUTHENTICATION_REQUEST(p->object);
        if (ok) {
            WebKitCredential *credential = webkit_credential_new(text ? text : "", text2 ? text2 : "",
                                                                 WEBKIT_CREDENTIAL_PERSISTENCE_FOR_SESSION);
            webkit_authentication_request_authenticate(request, credential);
            webkit_credential_free(credential);
        } else
            webkit_authentication_request_cancel(request);
        break;
    }
    case MW_REQUEST_PERMISSION:
        if (ok)
            webkit_permission_request_allow(WEBKIT_PERMISSION_REQUEST(p->object));
        else
            webkit_permission_request_deny(WEBKIT_PERMISSION_REQUEST(p->object));
        break;
    case MW_REQUEST_MENU:
        if (ok && p->items && index < p->items->len) {
            Item *item = &g_array_index(p->items, Item, index);
            if (item->gaction && g_action_get_enabled(item->gaction))
                g_action_activate(item->gaction, item->target);
        }
        g_signal_emit_by_name(view->web, "context-menu-dismissed");
        break;
    case MW_REQUEST_NOTIFY:
        if (ok)
            webkit_notification_clicked(WEBKIT_NOTIFICATION(p->object));
        else
            webkit_notification_close(WEBKIT_NOTIFICATION(p->object));
        break;
    case MW_REQUEST_SAVE_PASSWORD:
        if (ok)
            store_login(p->data);
        break;
    case MW_REQUEST_WITHDRAWN:
        break;
    }
    free_pending(p);
    poke();
}

// The view's going: what it asked and wasn't answered is turned down
static void turn_down_requests(MWView *view)
{
    Pending *p;
    while ((p = g_queue_peek_head(&view->requests)))
        mw_answer(view, p->id, false, 0, NULL, NULL);
}

/* ---- Views the page opens, and its other wishes ---------------------------------------------- */

static void connect_view(MWView *view);
static bool password_manager;
static void watch_logins(MWView *view, bool on);

static void apply_settings(WebKitWebView *web)
{
    WebKitSettings *settings = webkit_web_view_get_settings(web);
    webkit_settings_set_enable_media_stream(settings, TRUE);
    webkit_settings_set_enable_webrtc(settings, TRUE);
    webkit_settings_set_enable_encrypted_media(settings, TRUE);
    webkit_settings_set_enable_media_capabilities(settings, TRUE);
    webkit_settings_set_javascript_can_access_clipboard(settings, TRUE);
    if (app_name)
        webkit_settings_set_user_agent_with_application_details(settings, app_name, app_version);
}

static MWView *new_view(void)
{
    MWView *view = g_new0(MWView, 1);
    view->scale = 1;
    view->retired = g_array_new(FALSE, FALSE, sizeof(Retired));
    view->find_matches = -1;
    g_queue_init(&view->new_windows);
    g_queue_init(&view->requests);
    g_queue_init(&view->opened);
    return view;
}

// The view's own WPEView is Mayfair's, or it can't be shown here
static bool adopt_web_view(MWView *view)
{
    view->wpe = webkit_web_view_get_wpe_view(view->web);
    if (!MAYFAIR_IS_VIEW(view->wpe)) {
        g_object_unref(view->web);
        g_array_free(view->retired, TRUE);
        g_free(view);
        return false;
    }
    MAYFAIR_VIEW(view->wpe)->owner = view;
    apply_settings(view->web);
    connect_view(view);
    live_views = g_list_prepend(live_views, view);
    apply_filters(view);
    watch_edges(view);
    view->keyring = g_cancellable_new();
    if (password_manager)
        watch_logins(view, true);
    ++views;
    poke();
    return true;
}

/*
    The page opened a window -- a target="_blank" link, window.open() -- which is a view of its own,
    linked to this one, waiting for the app to take it (mw_take_opened).
*/
static WebKitWebView *create(WebKitWebView *web, WebKitNavigationAction *action, MWView *view)
{
    MWView *opened = new_view();
    // Its display and session are the page's
    // and its user content -- the filters, the password script -- its own
    WebKitUserContentManager *content = webkit_user_content_manager_new();
    opened->web = g_object_new(WEBKIT_TYPE_WEB_VIEW, "related-view", web, "user-content-manager", content, NULL);
    g_object_unref(content);
    WebKitWebView *made = opened->web;
    if (!adopt_web_view(opened))
        return NULL;
    Opened *o = g_new(Opened, 1);
    o->view = opened;
    WebKitURIRequest *request = action ? webkit_navigation_action_get_request(action) : NULL;
    o->uri = request ? g_strdup(webkit_uri_request_get_uri(request)) : NULL;
    g_queue_push_tail(&view->opened, o);
    // WebKit loads in it once this returns, and leaves the reference to it with the app's view
    return made;
}

MWView *mw_take_opened(MWView *view, char **uri)
{
    Opened *o = g_queue_pop_head(&view->opened);
    if (!o) {
        if (uri)
            *uri = NULL;
        return NULL;
    }
    MWView *opened = o->view;
    if (uri)
        *uri = o->uri;
    else
        g_free(o->uri);
    g_free(o);
    return opened;
}

static void close_requested(WebKitWebView *web, MWView *view)
{
    (void) web;
    view->close_requested = true;
    poke();
}

static gboolean tls_failed(WebKitWebView *web, const char *uri, GTlsCertificate *certificate,
                           GTlsCertificateFlags errors, MWView *view)
{
    (void) web;
    g_set_object(&view->bad_certificate, certificate);
    g_free(view->bad_uri);
    view->bad_uri = g_strdup(uri);
    view->certificate_errors = errors ? errors : G_TLS_CERTIFICATE_GENERIC_ERROR;
    // load-failed says the rest
    return FALSE;
}

void mw_allow_certificate(MWView *view)
{
    if (!view->bad_certificate || !view->bad_uri)
        return;
    GUri *uri = g_uri_parse(view->bad_uri, G_URI_FLAGS_NONE, NULL);
    const char *host = uri ? g_uri_get_host(uri) : NULL;
    if (host) {
        webkit_network_session_allow_tls_certificate_for_host(webkit_web_view_get_network_session(view->web),
                                                              view->bad_certificate, host);
        webkit_web_view_load_uri(view->web, view->bad_uri);
    }
    if (uri)
        g_uri_unref(uri);
    poke();
}

void mw_fullscreen(MWView *view, bool on)
{
    view->fullscreen_shown = on;
    if (!on)
        view->fullscreen = false;
    WPEToplevel *toplevel = view->wpe ? wpe_view_get_toplevel(view->wpe) : NULL;
    if (toplevel) {
        WPEToplevelState state = wpe_toplevel_get_state(toplevel);
        WPEToplevelState wanted = on ? (state | WPE_TOPLEVEL_STATE_FULLSCREEN) : (state & ~WPE_TOPLEVEL_STATE_FULLSCREEN);
        if (wanted != state)
            wpe_toplevel_state_changed(toplevel, wanted);
    }
    poke();
}

static void connect_view(MWView *view)
{
    g_signal_connect(view->web, "load-changed", G_CALLBACK(started), view);
    g_signal_connect(view->web, "load-failed", G_CALLBACK(failed), view);
    g_signal_connect(view->web, "load-failed-with-tls-errors", G_CALLBACK(tls_failed), view);
    g_signal_connect(view->web, "web-process-terminated", G_CALLBACK(terminated), view);
    g_signal_connect(view->web, "decide-policy", G_CALLBACK(decide_policy), view);
    g_signal_connect(view->web, "create", G_CALLBACK(create), view);
    g_signal_connect(view->web, "close", G_CALLBACK(close_requested), view);
    g_signal_connect(view->web, "script-dialog", G_CALLBACK(script_dialog), view);
    g_signal_connect(view->web, "show-option-menu", G_CALLBACK(show_option_menu), view);
    g_signal_connect(view->web, "run-file-chooser", G_CALLBACK(run_file_chooser), view);
    g_signal_connect(view->web, "authenticate", G_CALLBACK(authenticate), view);
    g_signal_connect(view->web, "permission-request", G_CALLBACK(permission_request), view);
    g_signal_connect(view->web, "show-notification", G_CALLBACK(show_notification), view);
    g_signal_connect(view->web, "context-menu", G_CALLBACK(context_menu), view);
#ifdef MW_PAGE_ICONS
    g_signal_connect(view->web, "notify::page-icons", G_CALLBACK(page_icons_changed), view);
#endif
    WebKitFindController *find = webkit_web_view_get_find_controller(view->web);
    g_signal_connect(find, "found-text", G_CALLBACK(found_text), view);
    g_signal_connect(find, "failed-to-find-text", G_CALLBACK(found_no_text), view);
}

MWView *mw_create(bool ephemeral)
{
    if (!display)
        return NULL;
    MWView *view = new_view();
    WebKitNetworkSession *session = session_for(ephemeral);
    WebKitUserContentManager *content = webkit_user_content_manager_new(); // filters and scripts, its own
    view->web = g_object_new(WEBKIT_TYPE_WEB_VIEW, "display", display, "network-session", session,
                             "user-content-manager", content, NULL);
    g_object_unref(content);
    g_object_unref(session);
    return adopt_web_view(view) ? view : NULL;
}

static void free_opened(void *data)
{
    Opened *o = data;
    mw_destroy(o->view);
    g_free(o->uri);
    g_free(o);
}

static void free_new_window(void *data)
{
    NewWindow *w = data;
    g_free(w->uri);
    g_free(w);
}

void mw_destroy(MWView *view)
{
    turn_down_requests(view);
    g_queue_clear_full(&view->opened, free_opened);
    MAYFAIR_VIEW(view->wpe)->owner = NULL;
    g_signal_handlers_disconnect_by_data(view->web, view);
    // Nothing's handed back: the buffers go with the page
    for (unsigned i = 0; i < view->retired->len; ++i)
        g_object_unref(g_array_index(view->retired, Retired, i).buffer);
    g_array_free(view->retired, TRUE);
    g_clear_object(&view->latest);
    g_clear_object(&view->shown);
    view->wpe = NULL;
    g_signal_handlers_disconnect_by_data(webkit_web_view_get_find_controller(view->web), view);
    g_object_unref(view->web);
    g_queue_clear_full(&view->new_windows, free_new_window);
    g_free(view->find_text);
#ifdef MW_PAGE_ICONS
    g_clear_object(&view->icon);
    if (view->snapshotting) {
        g_cancellable_cancel(view->snapshotting);
        g_clear_object(&view->snapshotting);
    }
    g_clear_object(&view->snapshot);
#endif
    if (view->colouring) {
        g_cancellable_cancel(view->colouring);
        g_clear_object(&view->colouring);
    }
    if (view->keyring) {
        g_cancellable_cancel(view->keyring);
        g_clear_object(&view->keyring);
    }
    g_clear_object(&view->bad_certificate);
    g_free(view->bad_uri);
    g_free(view->error);
    g_free(view->cursor);
    g_free(view->preedit);
    if (view->watching_logins)
        watch_logins(view, false);
    g_signal_handlers_disconnect_by_func(webkit_web_view_get_user_content_manager(view->web),
                                         G_CALLBACK(edges_message), view);
    live_views = g_list_remove(live_views, view);
    g_free(view);
    --views;
    poke();
}

static gboolean destroy_on_ui(void *data)
{
    mw_destroy(data);
    return G_SOURCE_REMOVE;
}

void mw_destroy_later(MWView *view)
{
    g_idle_add_full(G_PRIORITY_DEFAULT, destroy_on_ui, view, NULL);
}

void mw_viewport(MWView *view, unsigned width, unsigned height, float scale)
{
    WPEToplevel *toplevel = wpe_view_get_toplevel(view->wpe);
    if (toplevel && scale != view->scale) {
        view->scale = scale;
        wpe_toplevel_scale_changed(toplevel, scale);
    }
    if (toplevel)
        wpe_toplevel_resized(toplevel, (int) width, (int) height);
    wpe_view_resized(view->wpe, (int) width, (int) height);
    MayfairScreen *screen = display ? MAYFAIR_SCREEN(display->screen) : NULL;
    if (screen && screen->observer)
        kick_sync(screen->observer);
    poke();
}

void mw_activity(MWView *view, bool visible, bool focused)
{
    WPEToplevel *toplevel = wpe_view_get_toplevel(view->wpe);
    if (visible && !wpe_view_get_mapped(view->wpe))
        wpe_view_map(view->wpe);
    else if (!visible && wpe_view_get_mapped(view->wpe))
        wpe_view_unmap(view->wpe);
    if (toplevel) {
        WPEToplevelState state = (visible ? WPE_TOPLEVEL_STATE_ACTIVE : WPE_TOPLEVEL_STATE_NONE)
                                 | (wpe_toplevel_get_state(toplevel) & WPE_TOPLEVEL_STATE_FULLSCREEN);
        if (wpe_toplevel_get_state(toplevel) != state)
            wpe_toplevel_state_changed(toplevel, state);
    }
    if (visible && focused && !wpe_view_get_has_focus(view->wpe))
        wpe_view_focus_in(view->wpe);
    else if (!(visible && focused) && wpe_view_get_has_focus(view->wpe))
        wpe_view_focus_out(view->wpe);
    if (!(visible && focused))
        view->buttons = 0;
    poke();
}

MWState mw_state(MWView *view)
{
    WebKitWebView *web = view->web;
    return (MWState) {
        webkit_web_view_get_uri(web),
        webkit_web_view_get_title(web),
        view->error,
        view->cursor,
        webkit_web_view_get_estimated_load_progress(web),
        webkit_web_view_is_loading(web),
        webkit_web_view_can_go_back(web),
        webkit_web_view_can_go_forward(web),
        view->find_matches,
        view->icon_serial,
        view->snapshot_serial,
        view->close_requested,
        view->fullscreen,
        view->certificate_errors,
        view->page_colour
    };
}

void mw_load(MWView *view, const char *uri) { webkit_web_view_load_uri(view->web, uri); poke(); }
void mw_load_html(MWView *view, const char *html, const char *base_uri)
{
    webkit_web_view_load_html(view->web, html, base_uri);
    poke();
}
void mw_back(MWView *view) { webkit_web_view_go_back(view->web); poke(); }
void mw_forward(MWView *view) { webkit_web_view_go_forward(view->web); poke(); }
void mw_reload(MWView *view) { webkit_web_view_reload(view->web); poke(); }
void mw_stop(MWView *view) { webkit_web_view_stop_loading(view->web); poke(); }
void mw_zoom(MWView *view, double level) { webkit_web_view_set_zoom_level(view->web, level); poke(); }

void mw_find(MWView *view, const char *text, bool backwards)
{
    WebKitFindController *find = webkit_web_view_get_find_controller(view->web);
    if (!text || !*text) {
        if (view->find_text)
            webkit_find_controller_search_finish(find);
        g_clear_pointer(&view->find_text, g_free);
        view->find_matches = -1;
    } else if (view->find_text && strcmp(view->find_text, text) == 0) {
        if (backwards)
            webkit_find_controller_search_previous(find);
        else
            webkit_find_controller_search_next(find);
    } else {
        g_free(view->find_text);
        view->find_text = g_strdup(text);
        guint32 options = WEBKIT_FIND_OPTIONS_CASE_INSENSITIVE | WEBKIT_FIND_OPTIONS_WRAP_AROUND;
        if (backwards)
            options |= WEBKIT_FIND_OPTIONS_BACKWARDS;
        webkit_find_controller_search(find, text, options, G_MAXUINT);
    }
    poke();
}

char *mw_take_new_window(MWView *view, bool *background)
{
    NewWindow *w = g_queue_pop_head(&view->new_windows);
    if (!w)
        return NULL;
    char *uri = w->uri;
    if (background)
        *background = w->background;
    g_free(w);
    return uri;
}

void mw_free(void *data) { g_free(data); }

/* ---- Passwords ------------------------------------------------------------------------------- */

/*
    libsecret, opened at run time, as much of it as is used; and the schema GNOME Web keeps its
    logins under, so each finds the other's. Its types are libsecret's own, which haven't changed
    since they were made.
*/
typedef struct {
    const char *name;
    int type; // SECRET_SCHEMA_ATTRIBUTE_STRING, 0
} SecretSchemaAttribute;
typedef struct {
    const char *name;
    int flags;
    SecretSchemaAttribute attributes[32];
    int reserved;
    void *reserved1, *reserved2, *reserved3, *reserved4, *reserved5, *reserved6, *reserved7;
} SecretSchema;
enum { SECRET_SEARCH_ALL = 1 << 1, SECRET_SEARCH_UNLOCK = 1 << 2, SECRET_SEARCH_LOAD_SECRETS = 1 << 3 };

static const SecretSchema login_schema = {
    "org.epiphany.FormPassword", 0,
    { { "id", 0 }, { "uri", 0 }, { "target_origin", 0 }, { "form_username", 0 }, { "form_password", 0 },
      { "username", 0 }, { "server_time_modified", 0 }, { NULL, 0 } },
    0, NULL, NULL, NULL, NULL, NULL, NULL, NULL
};

static struct {
    void (*storev)(const SecretSchema *, GHashTable *, const char *, const char *, const char *,
                   GCancellable *, GAsyncReadyCallback, gpointer);
    gboolean (*store_finish)(GAsyncResult *, GError **);
    void (*searchv)(const SecretSchema *, GHashTable *, int, GCancellable *, GAsyncReadyCallback, gpointer);
    GList *(*search_finish)(GAsyncResult *, GError **);
    void (*clearv)(const SecretSchema *, GHashTable *, GCancellable *, GAsyncReadyCallback, gpointer);
    gboolean (*clear_finish)(GAsyncResult *, GError **);
    GHashTable *(*get_attributes)(gpointer);
    guint64 (*get_modified)(gpointer);
    void (*retrieve)(gpointer, GCancellable *, GAsyncReadyCallback, gpointer);
    gpointer (*retrieve_finish)(gpointer, GAsyncResult *, GError **);
    const char *(*value_text)(gpointer);
    void (*value_unref)(gpointer);
} secret;
static int secret_opened; // 0 not yet tried, 1 open, -1 not there

bool mw_passwords_available(void)
{
    if (secret_opened)
        return secret_opened > 0;
    secret_opened = -1;
    void *lib = dlopen("libsecret-1.so.0", RTLD_NOW | RTLD_LOCAL);
    if (!lib)
        return false;
    struct { void **to; const char *name; } wanted[] = {
        { (void **) &secret.storev, "secret_password_storev" },
        { (void **) &secret.store_finish, "secret_password_store_finish" },
        { (void **) &secret.searchv, "secret_password_searchv" },
        { (void **) &secret.search_finish, "secret_password_search_finish" },
        { (void **) &secret.clearv, "secret_password_clearv" },
        { (void **) &secret.clear_finish, "secret_password_clear_finish" },
        { (void **) &secret.get_attributes, "secret_retrievable_get_attributes" },
        { (void **) &secret.get_modified, "secret_retrievable_get_modified" },
        { (void **) &secret.retrieve, "secret_retrievable_retrieve_secret" },
        { (void **) &secret.retrieve_finish, "secret_retrievable_retrieve_secret_finish" },
        { (void **) &secret.value_text, "secret_value_get_text" },
        { (void **) &secret.value_unref, "secret_value_unref" },
    };
    for (size_t i = 0; i < G_N_ELEMENTS(wanted); ++i)
        if (!(*wanted[i].to = dlsym(lib, wanted[i].name))) {
            dlclose(lib); // older than 0.19
            return false;
        }
    secret_opened = 1;
    return true;
}

// A password out of memory: written over before it's freed
static void wipe(char *text)
{
    if (!text)
        return;
    volatile char *p = text;
    while (*p)
        *p++ = 0;
    g_free(text);
}

static GHashTable *new_attributes(void)
{
    return g_hash_table_new_full(g_str_hash, g_str_equal, NULL, g_free);
}

/*
    In every top-level page of a view watching logins, in a world of its own, out of the page's
    scripts' reach: says where a sign-in form is, so it can be filled, and what it's sent with.
    A form for a new password -- a second password field to repeat it -- is neither.
*/
static const char login_script[] =
    "(function () {\n"
    "  'use strict';\n"
    "  const handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.mayfairPasswords;\n"
    "  if (window !== window.top || !handler || window.__mayfairLogins) return;\n"
    "  window.__mayfairLogins = true;\n"
    "  const textual = e => ['text', 'email', 'tel'].includes(e.type);\n"
    "  const usable = e => !e.disabled && !e.readOnly && !!(e.offsetWidth || e.offsetHeight || e.getClientRects().length);\n"
    "  function find(scope) {\n"
    "    const inputs = Array.from(scope.querySelectorAll('input'));\n"
    "    const passwords = inputs.filter(e => e.type === 'password' && usable(e));\n"
    "    if (passwords.length !== 1) return null;\n"
    "    const password = passwords[0];\n"
    "    let user = null;\n"
    "    for (let i = inputs.indexOf(password) - 1; i >= 0 && !user; i--)\n"
    "      if (textual(inputs[i]) && usable(inputs[i])) user = inputs[i];\n"
    "    return { user, password };\n"
    "  }\n"
    "  function userName(scope, found) {\n"
    "    if (found.user && found.user.value) return found.user.value;\n"
    "    const named = scope.querySelector('input[autocomplete~=username]');\n"
    "    return named ? named.value : '';\n"
    "  }\n"
    "  const scopes = new Set();\n"
    "  function look() {\n"
    "    for (const field of document.querySelectorAll('input[type=password]')) {\n"
    "      const scope = field.form || document;\n"
    "      if (scopes.has(scope)) continue;\n"
    "      const found = find(scope);\n"
    "      if (!found) continue;\n"
    "      scopes.add(scope);\n"
    "      handler.postMessage({ kind: 'form', secure: window.isSecureContext, username: userName(scope, found) });\n"
    "    }\n"
    "  }\n"
    "  function put(field, value) {\n"
    "    Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').set.call(field, value);\n"
    "    field.dispatchEvent(new Event('input', { bubbles: true }));\n"
    "    field.dispatchEvent(new Event('change', { bubbles: true }));\n"
    "  }\n"
    "  window.__mayfairFill = function (username, password) {\n"
    "    for (const scope of scopes) {\n"
    "      const found = find(scope);\n"
    "      if (!found || (found.user && found.user.value && found.user.value !== username)) continue;\n"
    "      if (found.user && !found.user.value && username) put(found.user, username);\n"
    "      if (!found.password.value) put(found.password, password);\n"
    "    }\n"
    "  };\n"
    "  let sent = '';\n"
    "  function signIn(scope) {\n"
    "    const found = find(scope);\n"
    "    if (!found || !found.password.value) return;\n"
    "    const username = userName(scope, found);\n"
    "    if (sent === username + '\\n' + found.password.value) return;\n"
    "    sent = username + '\\n' + found.password.value;\n"
    "    let target = location.origin;\n"
    "    try { if (scope.action) target = new URL(scope.action, location.href).origin; } catch (e) {}\n"
    "    handler.postMessage({ kind: 'submit', target, username, password: found.password.value,\n"
    "                          usernameField: found.user ? (found.user.name || found.user.id) : '',\n"
    "                          passwordField: found.password.name || found.password.id });\n"
    "  }\n"
    "  document.addEventListener('submit', e => signIn(e.target), true);\n"
    "  document.addEventListener('click', e => {\n"
    "    const button = e.target.closest && e.target.closest('button, input[type=submit], [role=button]');\n"
    "    if (!button || (button.form && button.type !== 'submit')) return;\n"
    "    signIn(button.form || button.closest('form') || document);\n"
    "  }, true);\n"
    "  document.addEventListener('keydown', e => {\n"
    "    if (e.key === 'Enter' && e.target && e.target.tagName === 'INPUT') signIn(e.target.form || document);\n"
    "  }, true);\n"
    "  let waiting = 0;\n"
    "  new MutationObserver(() => {\n"
    "    if (!waiting) waiting = setTimeout(() => { waiting = 0; look(); }, 400);\n"
    "  }).observe(document.documentElement, { childList: true, subtree: true });\n"
    "  look();\n"
    "})();\n";

static WebKitUserScript *login_user_script;

static char *js_property(JSCValue *value, const char *name)
{
    JSCValue *v = jsc_value_object_get_property(value, name);
    char *text = v && jsc_value_is_string(v) ? jsc_value_to_string(v) : NULL;
    if (v)
        g_object_unref(v);
    return text;
}

// `text` as a JavaScript string literal, appended
static void js_string(GString *out, const char *text)
{
    g_string_append_c(out, '"');
    for (const unsigned char *c = (const unsigned char *) (text ? text : ""); *c; ++c) {
        if (*c == '"' || *c == '\\')
            g_string_append_printf(out, "\\%c", *c);
        else if (*c < 0x20)
            g_string_append_printf(out, "\\u%04x", *c);
        else if (c[0] == 0xe2 && c[1] == 0x80 && (c[2] == 0xa8 || c[2] == 0xa9)) {
            g_string_append_printf(out, "\\u%s", c[2] == 0xa8 ? "2028" : "2029"); // line breaks to JavaScript
            c += 2;
        } else
            g_string_append_c(out, (char) *c);
    }
    g_string_append_c(out, '"');
}

// The view's page's origin, https://example.com: what its logins are kept under
static char *page_origin(MWView *view)
{
    const char *uri = webkit_web_view_get_uri(view->web);
    if (!uri)
        return NULL;
    WebKitSecurityOrigin *origin = webkit_security_origin_new_for_uri(uri);
    char *text = origin ? webkit_security_origin_to_string(origin) : NULL;
    if (origin)
        webkit_security_origin_unref(origin);
    return text;
}

typedef struct {
    MWView *view;
    char *origin, *username; // the page's, and the name typed in its form, if one was
} Fill;

static void free_fill(Fill *fill)
{
    g_free(fill->origin);
    g_free(fill->username);
    g_free(fill);
}

static void fill_retrieved(GObject *source, GAsyncResult *result, gpointer data)
{
    GError *error = NULL;
    gpointer value = secret.retrieve_finish(source, result, &error);
    Fill *fill = data;
    if (g_error_matches(error, G_IO_ERROR, G_IO_ERROR_CANCELLED) || !value) {
        if (error)
            g_error_free(error);
        free_fill(fill);
        return; // the view's gone, or the keyring wouldn't say
    }
    // Still the page it was asked for
    char *origin = page_origin(fill->view);
    const char *password = secret.value_text(value);
    if (password && !g_strcmp0(origin, fill->origin)) {
        GHashTable *attributes = secret.get_attributes(source);
        GString *call = g_string_new("window.__mayfairFill && window.__mayfairFill(");
        js_string(call, g_hash_table_lookup(attributes, "username"));
        g_string_append_c(call, ',');
        js_string(call, password);
        g_string_append(call, ")");
        webkit_web_view_evaluate_javascript(fill->view->web, call->str, (gssize) call->len, "mayfair", NULL,
                                            NULL, NULL, NULL);
        memset(call->str, 0, call->len);
        g_string_free(call, TRUE);
        g_hash_table_unref(attributes);
    }
    g_free(origin);
    secret.value_unref(value);
    free_fill(fill);
}

/*
    The logins kept for the page's site: the one for the name typed, if one was, or else the one
    used last, is filled in.
*/
static void fill_found(GObject *source, GAsyncResult *result, gpointer data)
{
    (void) source;
    GError *error = NULL;
    GList *found = secret.search_finish(result, &error);
    Fill *fill = data;
    if (g_error_matches(error, G_IO_ERROR, G_IO_ERROR_CANCELLED) || !found) {
        if (error)
            g_error_free(error);
        free_fill(fill);
        return;
    }
    gpointer best = NULL;
    guint64 newest = 0;
    for (GList *l = found; l; l = l->next) {
        GHashTable *attributes = secret.get_attributes(l->data);
        const bool named = fill->username && *fill->username
                           && !g_strcmp0(g_hash_table_lookup(attributes, "username"), fill->username);
        const guint64 modified = secret.get_modified(l->data);
        if (named || (!(fill->username && *fill->username) && (!best || modified > newest))) {
            best = l->data;
            newest = modified;
        }
        g_hash_table_unref(attributes);
        if (named)
            break;
    }
    if (best)
        secret.retrieve(best, fill->view->keyring, fill_retrieved, fill);
    else
        free_fill(fill);
    g_list_free_full(found, g_object_unref);
}

typedef struct {
    MWView *view;
    char *origin, *target, *username, *password, *username_field, *password_field;
    char *id; // the login it replaces, if there's one for that name
} Candidate;

static void free_candidate(void *data)
{
    Candidate *c = data;
    g_free(c->origin);
    g_free(c->target);
    g_free(c->username);
    wipe(c->password);
    g_free(c->username_field);
    g_free(c->password_field);
    g_free(c->id);
    g_free(c);
}

static void login_stored(GObject *source, GAsyncResult *result, gpointer data)
{
    (void) source;
    (void) data;
    GError *error = NULL;
    if (!secret.store_finish(result, &error) && error) {
        g_warning("mayfair-web: the password couldn't be kept: %s", error->message);
        g_error_free(error);
    }
}

// Kept in the keyring, as the app said it should be
static void store_login(void *data)
{
    Candidate *c = data;
    if (!c || !mw_passwords_available())
        return;
    GHashTable *attributes = new_attributes();
    char *uuid = c->id ? NULL : g_uuid_string_random();
    g_hash_table_insert(attributes, "id", c->id ? g_strdup(c->id) : g_strdup_printf("{%s}", uuid));
    g_free(uuid);
    g_hash_table_insert(attributes, "uri", g_strdup(c->origin));
    g_hash_table_insert(attributes, "target_origin", g_strdup(c->target ? c->target : c->origin));
    if (c->username && *c->username)
        g_hash_table_insert(attributes, "username", g_strdup(c->username));
    if (c->username_field && *c->username_field)
        g_hash_table_insert(attributes, "form_username", g_strdup(c->username_field));
    if (c->password_field && *c->password_field)
        g_hash_table_insert(attributes, "form_password", g_strdup(c->password_field));
    char *label = c->username && *c->username
                  ? g_strdup_printf("Password for %s in a form in %s", c->username, c->origin)
                  : g_strdup_printf("Password in a form in %s", c->origin);
    secret.storev(&login_schema, attributes, NULL, label, c->password, NULL, login_stored, NULL);
    g_free(label);
    g_hash_table_unref(attributes);
}

static void ask_to_keep(Candidate *c, bool replacing);

static void candidate_compared(GObject *source, GAsyncResult *result, gpointer data)
{
    GError *error = NULL;
    gpointer value = secret.retrieve_finish(source, result, &error);
    Candidate *c = data;
    if (g_error_matches(error, G_IO_ERROR, G_IO_ERROR_CANCELLED)) {
        g_error_free(error);
        free_candidate(c);
        return;
    }
    if (error)
        g_error_free(error);
    const bool same = value && !g_strcmp0(secret.value_text(value), c->password);
    if (value)
        secret.value_unref(value);
    if (same)
        free_candidate(c); // kept already, as it is
    else
        ask_to_keep(c, true);
}

// Whether there's a login kept for that name already, and if so whether it's this password
static void candidate_checked(GObject *source, GAsyncResult *result, gpointer data)
{
    (void) source;
    GError *error = NULL;
    GList *found = secret.search_finish(result, &error);
    Candidate *c = data;
    if (error) {
        // Cancelled, the view gone; or there's no keyring to keep it in, so it isn't asked
        g_error_free(error);
        g_list_free_full(found, g_object_unref);
        free_candidate(c);
        return;
    }
    if (!found) {
        ask_to_keep(c, false);
        return;
    }
    // One's kept for that name: replaced, if the password's another, keeping its id
    GHashTable *attributes = secret.get_attributes(found->data);
    c->id = g_strdup(g_hash_table_lookup(attributes, "id"));
    g_hash_table_unref(attributes);
    secret.retrieve(found->data, c->view->keyring, candidate_compared, c);
    g_list_free_full(found, g_object_unref);
}

static void ask_to_keep(Candidate *c, bool replacing)
{
    MWView *view = c->view;
    // One question a site and name: the last sign-in's replaces one not yet answered
    for (GList *l = view->requests.head; l; l = l->next) {
        Pending *p = l->data;
        if (p->kind == MW_REQUEST_SAVE_PASSWORD && !p->taken && !g_strcmp0(p->uri, c->origin)
            && !g_strcmp0(p->text, c->username)) {
            p->free_data(p->data);
            p->data = c;
            return;
        }
    }
    Pending *p = ask(view, MW_REQUEST_SAVE_PASSWORD);
    p->uri = g_strdup(c->origin);
    p->text = g_strdup(c->username);
    p->flags = replacing ? MW_REQUEST_RETRY : 0;
    p->data = c;
    p->free_data = free_candidate;
}

// What the script in the page says: a sign-in form's there, or one's been sent
static void login_message(WebKitUserContentManager *content, JSCValue *message, MWView *view)
{
    (void) content;
    if (!jsc_value_is_object(message) || !mw_passwords_available())
        return;
    char *kind = js_property(message, "kind");
    char *origin = page_origin(view); // the page's own, whatever it says
    if (!kind || !origin) {
        g_free(kind);
        g_free(origin);
        return;
    }
    if (!strcmp(kind, "form")) {
        JSCValue *secure = jsc_value_object_get_property(message, "secure");
        const bool fill_it = secure && jsc_value_to_boolean(secure);
        if (secure)
            g_object_unref(secure);
        if (fill_it) {
            Fill *fill = g_new0(Fill, 1);
            fill->view = view;
            fill->origin = g_strdup(origin);
            fill->username = js_property(message, "username");
            GHashTable *attributes = new_attributes();
            g_hash_table_insert(attributes, "uri", g_strdup(origin));
            secret.searchv(&login_schema, attributes, SECRET_SEARCH_ALL | SECRET_SEARCH_UNLOCK | SECRET_SEARCH_LOAD_SECRETS,
                           view->keyring, fill_found, fill);
            g_hash_table_unref(attributes);
        }
    } else if (!strcmp(kind, "submit")
               && !webkit_network_session_is_ephemeral(webkit_web_view_get_network_session(view->web))) {
        Candidate *c = g_new0(Candidate, 1);
        c->view = view;
        c->origin = g_strdup(origin);
        c->target = js_property(message, "target");
        c->username = js_property(message, "username");
        c->password = js_property(message, "password");
        c->username_field = js_property(message, "usernameField");
        c->password_field = js_property(message, "passwordField");
        if (!c->username)
            c->username = g_strdup("");
        if (!c->password || !*c->password) {
            free_candidate(c);
        } else {
            GHashTable *attributes = new_attributes();
            g_hash_table_insert(attributes, "uri", g_strdup(origin));
            g_hash_table_insert(attributes, "username", g_strdup(c->username));
            secret.searchv(&login_schema, attributes, SECRET_SEARCH_ALL | SECRET_SEARCH_UNLOCK | SECRET_SEARCH_LOAD_SECRETS,
                           view->keyring, candidate_checked, c);
            g_hash_table_unref(attributes);
        }
    }
    g_free(kind);
    g_free(origin);
}

static void watch_logins(MWView *view, bool on)
{
    if (on == view->watching_logins || (on && !mw_passwords_available()))
        return;
    view->watching_logins = on;
    WebKitUserContentManager *content = webkit_web_view_get_user_content_manager(view->web);
    if (on) {
        if (!login_user_script)
            login_user_script = webkit_user_script_new_for_world(login_script, WEBKIT_USER_CONTENT_INJECT_TOP_FRAME,
                                                                 WEBKIT_USER_SCRIPT_INJECT_AT_DOCUMENT_END,
                                                                 "mayfair", NULL, NULL);
        g_signal_connect(content, "script-message-received::mayfairPasswords", G_CALLBACK(login_message), view);
        webkit_user_content_manager_register_script_message_handler(content, "mayfairPasswords", "mayfair");
        webkit_user_content_manager_add_script(content, login_user_script);
    } else {
        webkit_user_content_manager_remove_script(content, login_user_script);
        webkit_user_content_manager_unregister_script_message_handler(content, "mayfairPasswords", "mayfair");
        g_signal_handlers_disconnect_by_func(content, G_CALLBACK(login_message), view);
    }
}

void mw_set_password_manager(bool on)
{
    password_manager = on;
    for (GList *l = live_views; l; l = l->next)
        watch_logins(l->data, on);
}

/* The saved logins, for a list of them */

typedef struct {
    char *origin, *username, *password, *id;
    gint64 modified;
} Login;

static GPtrArray *logins;       // Login, while they're read
static GCancellable *logins_reading;
static unsigned logins_serial, logins_waiting;
static char *logins_error;

static void free_login(void *data)
{
    Login *login = data;
    g_free(login->origin);
    g_free(login->username);
    wipe(login->password);
    g_free(login->id);
    g_free(login);
}

static int by_site(gconstpointer a, gconstpointer b)
{
    const Login *x = *(Login *const *) a, *y = *(Login *const *) b;
    const int site = g_strcmp0(x->origin, y->origin);
    return site ? site : g_strcmp0(x->username, y->username);
}

static void logins_in(void)
{
    g_ptr_array_sort(logins, by_site);
    ++logins_serial;
    poke();
}

typedef struct {
    Login *login;
} Reading;

static void login_retrieved(GObject *source, GAsyncResult *result, gpointer data)
{
    GError *error = NULL;
    gpointer value = secret.retrieve_finish(source, result, &error);
    if (g_error_matches(error, G_IO_ERROR, G_IO_ERROR_CANCELLED)) {
        g_error_free(error);
        return; // read again, or let go: the login's gone
    }
    if (error)
        g_error_free(error);
    Login *login = data;
    if (value) {
        login->password = g_strdup(secret.value_text(value));
        secret.value_unref(value);
    }
    if (!--logins_waiting)
        logins_in();
}

static void logins_found(GObject *source, GAsyncResult *result, gpointer data)
{
    (void) source;
    (void) data;
    GError *error = NULL;
    GList *found = secret.search_finish(result, &error);
    if (g_error_matches(error, G_IO_ERROR, G_IO_ERROR_CANCELLED)) {
        g_error_free(error);
        return;
    }
    if (error) {
        g_free(logins_error);
        logins_error = g_strdup(error->message);
        g_error_free(error);
    }
    logins_waiting = g_list_length(found);
    for (GList *l = found; l; l = l->next) {
        GHashTable *attributes = secret.get_attributes(l->data);
        Login *login = g_new0(Login, 1);
        login->origin = g_strdup(g_hash_table_lookup(attributes, "uri"));
        login->username = g_strdup(g_hash_table_lookup(attributes, "username"));
        login->id = g_strdup(g_hash_table_lookup(attributes, "id"));
        login->modified = (gint64) secret.get_modified(l->data);
        g_hash_table_unref(attributes);
        g_ptr_array_add(logins, login);
        secret.retrieve(l->data, logins_reading, login_retrieved, login);
    }
    g_list_free_full(found, g_object_unref);
    if (!logins_waiting)
        logins_in();
}

void mw_passwords_let_go(void)
{
    if (logins_reading) {
        g_cancellable_cancel(logins_reading);
        g_clear_object(&logins_reading);
    }
    g_clear_pointer(&logins, g_ptr_array_unref);
    g_clear_pointer(&logins_error, g_free);
    logins_waiting = 0;
}

void mw_passwords_read(void)
{
    mw_passwords_let_go();
    logins = g_ptr_array_new_with_free_func(free_login);
    if (!mw_passwords_available()) {
        logins_error = g_strdup("There's no libsecret to read the keyring with");
        logins_in();
        return;
    }
    logins_reading = g_cancellable_new();
    logins_waiting = 1; // the search itself
    GHashTable *attributes = new_attributes();
    secret.searchv(&login_schema, attributes, SECRET_SEARCH_ALL | SECRET_SEARCH_UNLOCK | SECRET_SEARCH_LOAD_SECRETS,
                   logins_reading, logins_found, NULL);
    g_hash_table_unref(attributes);
}

MWLogins mw_logins(void)
{
    return (MWLogins) { logins_serial, logins ? logins->len : 0, logins_waiting > 0, logins_error ? logins_error : "" };
}

MWLogin mw_login(unsigned index)
{
    if (!logins || index >= logins->len)
        return (MWLogin) { "", "", "", 0 };
    Login *login = g_ptr_array_index(logins, index);
    return (MWLogin) { login->origin ? login->origin : "", login->username ? login->username : "",
                       login->password ? login->password : "", login->modified };
}

static void login_cleared(GObject *source, GAsyncResult *result, gpointer data)
{
    (void) source;
    (void) data;
    GError *error = NULL;
    if (!secret.clear_finish(result, &error) && error) {
        g_warning("mayfair-web: the password couldn't be deleted: %s", error->message);
        g_error_free(error);
    }
    if (logins)
        mw_passwords_read(); // as it is now
}

void mw_login_forget(unsigned index)
{
    if (!logins || index >= logins->len || !mw_passwords_available())
        return;
    Login *login = g_ptr_array_index(logins, index);
    GHashTable *attributes = new_attributes();
    if (login->id)
        g_hash_table_insert(attributes, "id", g_strdup(login->id));
    else {
        g_hash_table_insert(attributes, "uri", g_strdup(login->origin ? login->origin : ""));
        if (login->username)
            g_hash_table_insert(attributes, "username", g_strdup(login->username));
    }
    secret.clearv(&login_schema, attributes, NULL, login_cleared, NULL);
    g_hash_table_unref(attributes);
}

/* ---- Input ----------------------------------------------------------------------------------- */

static guint32 event_time(void)
{
    return (guint32) (g_get_monotonic_time() / 1000);
}

static WPEModifiers modifiers(MWView *view, unsigned mods)
{
    unsigned wpe = 0;
    if (mods & MW_CONTROL) wpe |= WPE_MODIFIER_KEYBOARD_CONTROL;
    if (mods & MW_SHIFT) wpe |= WPE_MODIFIER_KEYBOARD_SHIFT;
    if (mods & MW_ALT) wpe |= WPE_MODIFIER_KEYBOARD_ALT;
    if (mods & MW_META) wpe |= WPE_MODIFIER_KEYBOARD_META;
    if (SDL_GetModState() & SDL_KMOD_CAPS) wpe |= WPE_MODIFIER_KEYBOARD_CAPS_LOCK;
    return (WPEModifiers) (wpe | view->buttons);
}

static void send(MWView *view, WPEEvent *event)
{
    wpe_view_event(view->wpe, event);
    wpe_event_unref(event);
    poke();
}

static guint key_symbol(SDL_Keycode key, unsigned mods)
{
    switch (key) {
        case SDLK_BACKSPACE: return WPE_KEY_BackSpace;
        case SDLK_TAB: return mods & MW_SHIFT ? WPE_KEY_ISO_Left_Tab : WPE_KEY_Tab;
        case SDLK_RETURN: return WPE_KEY_Return;
        case SDLK_KP_ENTER: return WPE_KEY_KP_Enter;
        case SDLK_ESCAPE: return WPE_KEY_Escape;
        case SDLK_DELETE: return WPE_KEY_Delete;
        case SDLK_INSERT: return WPE_KEY_Insert;
        case SDLK_HOME: return WPE_KEY_Home;
        case SDLK_END: return WPE_KEY_End;
        case SDLK_PAGEUP: return WPE_KEY_Page_Up;
        case SDLK_PAGEDOWN: return WPE_KEY_Page_Down;
        case SDLK_LEFT: return WPE_KEY_Left;
        case SDLK_RIGHT: return WPE_KEY_Right;
        case SDLK_UP: return WPE_KEY_Up;
        case SDLK_DOWN: return WPE_KEY_Down;
        case SDLK_LSHIFT: return WPE_KEY_Shift_L;
        case SDLK_RSHIFT: return WPE_KEY_Shift_R;
        case SDLK_LCTRL: return WPE_KEY_Control_L;
        case SDLK_RCTRL: return WPE_KEY_Control_R;
        case SDLK_LALT: return WPE_KEY_Alt_L;
        case SDLK_RALT: return WPE_KEY_Alt_R;
        case SDLK_LGUI: return WPE_KEY_Super_L;
        case SDLK_RGUI: return WPE_KEY_Super_R;
        case SDLK_CAPSLOCK: return WPE_KEY_Caps_Lock;
        case SDLK_APPLICATION:
        case SDLK_MENU: return WPE_KEY_Menu;
        default:
            if (key >= SDLK_F1 && key <= SDLK_F12)
                return WPE_KEY_F1 + (key - SDLK_F1);
            if (key >= 0x20 && key <= 0x10ffff)
                return wpe_unicode_to_keyval(key);
            return 0;
    }
}

/*
    The physical key's code, as the default (US) XKB keymap has it: what KeyboardEvent.code is
    made from, and how WebKit tells a held key's repeats from a new key. Looked up from the key
    the unshifted layout gives the scancode.
*/
static guint hardware_keycode(MWView *view, SDL_Scancode scan)
{
    if (scan == SDL_SCANCODE_UNKNOWN)
        return 0;
    guint keyval = key_symbol(SDL_GetKeyFromScancode(scan, SDL_KMOD_NONE, false), 0);
    WPEKeymap *keymap = wpe_display_get_keymap(wpe_view_get_display(view->wpe));
    WPEKeymapEntry *entries = NULL;
    guint n = 0;
    guint keycode = 0;
    if (keyval && keymap && wpe_keymap_get_entries_for_keyval(keymap, keyval, &entries, &n) && n)
        keycode = entries[0].keycode;
    g_free(entries);
    // Otherwise one per scancode, so that repeats are still told apart
    return keycode ? keycode : 0x10000 + (guint) scan;
}

bool mw_key(MWView *view, uint32_t key, bool pressed, unsigned mods)
{
    SDL_Scancode scan = SDL_GetScancodeFromKey(key, NULL);
    guint symbol = key_symbol(key, mods);
    if (!symbol)
        return false;

    if (key >= 0x20 && key <= 0x10ffff && key != SDLK_DELETE && scan != SDL_SCANCODE_UNKNOWN) {
        SDL_Keymod layout_mods = SDL_GetModState() & (SDL_KMOD_CAPS | SDL_KMOD_NUM | SDL_KMOD_MODE);
        if (mods & MW_SHIFT)
            layout_mods |= SDL_KMOD_SHIFT;
        const guint translated = key_symbol(SDL_GetKeyFromScancode(scan, layout_mods, false), mods);
        if (translated)
            symbol = translated;
    }
    send(view, wpe_event_keyboard_new(pressed ? WPE_EVENT_KEYBOARD_KEY_DOWN : WPE_EVENT_KEYBOARD_KEY_UP,
                                      view->wpe, WPE_INPUT_SOURCE_KEYBOARD, event_time(),
                                      modifiers(view, mods), hardware_keycode(view, scan), symbol));
    return true;
}

bool mw_key_text(MWView *view, uint32_t key, unsigned mods, const char *text)
{
    view->key_text = text && *text ? text : NULL;
    const bool sent = mw_key(view, key, true, mods);
    view->key_text = NULL;
    return sent;
}

// The view's input method context, if WebKit's made it and focus is in something that takes text
static WPEInputMethodContext *typing_into(MWView *view)
{
    if (!view->text_input)
        return NULL;
    WPEInputMethodContext *context = g_weak_ref_get(&MAYFAIR_VIEW(view->wpe)->input_method);
    if (context)
        g_object_unref(context); // WebKit holds it while the view's there
    return context;
}

void mw_preedit(MWView *view, const char *text, unsigned cursor)
{
    WPEInputMethodContext *context = typing_into(view);
    if (!context)
        return;
    const bool was = view->preedit != NULL, is = text && *text;
    if (!was && !is)
        return;
    g_free(view->preedit);
    view->preedit = is ? g_strdup(text) : NULL;
    view->preedit_cursor = is ? MIN(cursor, (unsigned) g_utf8_strlen(text, -1)) : 0;
    if (!was)
        g_signal_emit_by_name(context, "preedit-started");
    g_signal_emit_by_name(context, "preedit-changed");
    if (!is)
        g_signal_emit_by_name(context, "preedit-finished");
    poke();
}

void mw_commit(MWView *view, const char *text)
{
    WPEInputMethodContext *context = typing_into(view);
    if (!context || !text || !*text)
        return;
    if (view->preedit) {
        // What was composing becomes what's committed
        g_clear_pointer(&view->preedit, g_free);
        view->preedit_cursor = 0;
        g_signal_emit_by_name(context, "preedit-changed");
        g_signal_emit_by_name(context, "preedit-finished");
    }
    g_signal_emit_by_name(context, "committed", text);
    poke();
}

MWTextInput mw_text_input(MWView *view)
{
    return (MWTextInput) { view->text_input && typing_into(view), view->caret_x, view->caret_y,
                           view->caret_width, view->caret_height };
}

void mw_mouse(MWView *view, enum MWMouseEvent type, enum MWButton button, float x, float y, unsigned mods)
{
    guint32 time = event_time();
    if (type == MW_MOUSE_LEAVE) {
        if (view->over)
            send(view, wpe_event_pointer_move_new(WPE_EVENT_POINTER_LEAVE, view->wpe, WPE_INPUT_SOURCE_MOUSE,
                                                  time, modifiers(view, mods), -1, -1, 0, 0));
        view->over = false;
        return;
    }
    if (!view->over) {
        view->over = true;
        send(view, wpe_event_pointer_move_new(WPE_EVENT_POINTER_ENTER, view->wpe, WPE_INPUT_SOURCE_MOUSE,
                                              time, modifiers(view, mods), x, y, 0, 0));
    }
    if (type == MW_MOUSE_MOVE) {
        send(view, wpe_event_pointer_move_new(WPE_EVENT_POINTER_MOVE, view->wpe, WPE_INPUT_SOURCE_MOUSE,
                                              time, modifiers(view, mods), x, y, 0, 0));
        return;
    }

    // WPE numbers buttons as evdev's order does: left, middle, right
    guint number = button == MW_BUTTON_PRIMARY ? 1 : button == MW_BUTTON_MIDDLE ? 2 : button == MW_BUTTON_SECONDARY ? 3 : 0;
    if (!number)
        return;
    unsigned mask = WPE_MODIFIER_POINTER_BUTTON1 << (number - 1);
    if (type == MW_MOUSE_DOWN) {
        guint presses = wpe_view_compute_press_count(view->wpe, x, y, number, time);
        // The modifiers are those before the press, as on Wayland
        WPEEvent *event = wpe_event_pointer_button_new(WPE_EVENT_POINTER_DOWN, view->wpe, WPE_INPUT_SOURCE_MOUSE,
                                                       time, modifiers(view, mods), number, x, y, presses);
        view->buttons |= mask;
        view->press_x = (int) x;
        view->press_y = (int) y;
        send(view, event);
    } else {
        if (!(view->buttons & mask))
            return;
        view->buttons &= ~mask;
        send(view, wpe_event_pointer_button_new(WPE_EVENT_POINTER_UP, view->wpe, WPE_INPUT_SOURCE_MOUSE,
                                                time, modifiers(view, mods), number, x, y, 0));
    }
}

void mw_scroll(MWView *view, enum MWScroll kind, float x, float y, float dx, float dy, unsigned mods)
{
    bool precise = kind != MW_SCROLL_WHEEL;
    send(view, wpe_event_scroll_new(view->wpe, precise ? WPE_INPUT_SOURCE_TOUCHPAD : WPE_INPUT_SOURCE_MOUSE,
                                    event_time(), modifiers(view, mods),
                                    kind == MW_SCROLL_STOP ? 0 : dx, kind == MW_SCROLL_STOP ? 0 : dy,
                                    precise, kind == MW_SCROLL_STOP, x, y));
}
