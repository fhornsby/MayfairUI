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
};

typedef struct {
    char *uri;
    bool background;
} NewWindow;

typedef struct {
    WPEBuffer *buffer;
    uint64_t ticket;
} Retired;

static unsigned views;
static void poke(void);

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

static void mayfair_view_class_init(MayfairViewClass *klass)
{
    WPEViewClass *view_class = WPE_VIEW_CLASS(klass);
    view_class->render_buffer = view_render_buffer;
    view_class->set_cursor_from_name = view_set_cursor_from_name;
    view_class->can_be_mapped = view_can_be_mapped;
}

static void mayfair_view_init(MayfairView *view) { (void) view; }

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
};
G_DEFINE_FINAL_TYPE(MayfairSyncObserver, mayfair_sync_observer, WPE_TYPE_SCREEN_SYNC_OBSERVER)

static void *ticks(void *data)
{
    MayfairSyncObserver *observer = data;
    struct timespec next;
    clock_gettime(CLOCK_MONOTONIC, &next);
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
        while (clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME, &next, NULL) == EINTR) {}
        if (atomic_load(&observer->running))
            WPE_SCREEN_SYNC_OBSERVER_GET_CLASS(observer)->sync(WPE_SCREEN_SYNC_OBSERVER(observer));
    }
    return NULL;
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
    atomic_store(&observer->running, false);
    pthread_join(observer->thread, NULL);
    observer->started = false;
}

static void observer_dispose(GObject *object)
{
    observer_stop(WPE_SCREEN_SYNC_OBSERVER(object));
    G_OBJECT_CLASS(mayfair_sync_observer_parent_class)->dispose(object);
}

static void mayfair_sync_observer_class_init(MayfairSyncObserverClass *klass)
{
    G_OBJECT_CLASS(klass)->dispose = observer_dispose;
    WPE_SCREEN_SYNC_OBSERVER_CLASS(klass)->start = observer_start;
    WPE_SCREEN_SYNC_OBSERVER_CLASS(klass)->stop = observer_stop;
}

static void mayfair_sync_observer_init(MayfairSyncObserver *observer) { (void) observer; }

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
};
G_DEFINE_FINAL_TYPE(MayfairDisplay, mayfair_display, WPE_TYPE_DISPLAY)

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

static void mayfair_toplevel_class_init(MayfairToplevelClass *klass)
{
    WPE_TOPLEVEL_CLASS(klass)->get_screen = toplevel_get_screen;
    WPE_TOPLEVEL_CLASS(klass)->resize = toplevel_resize;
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

static guint display_get_n_screens(WPEDisplay *display)
{
    return MAYFAIR_DISPLAY(display)->screen ? 1 : 0;
}

static WPEScreen *display_get_screen(WPEDisplay *display, guint index)
{
    return index == 0 ? MAYFAIR_DISPLAY(display)->screen : NULL;
}

static void display_dispose(GObject *object)
{
    MayfairDisplay *display = MAYFAIR_DISPLAY(object);
    g_clear_pointer(&display->drm, wpe_drm_device_unref);
    g_clear_object(&display->formats);
    g_clear_object(&display->screen);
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
    display_class->get_screen = display_get_screen;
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

static void started(WebKitWebView *web, WebKitLoadEvent event, MWView *view)
{
    (void) web;
    if (event == WEBKIT_LOAD_STARTED)
        g_clear_pointer(&view->error, g_free);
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
    }
    return g_object_ref(stored);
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
    if (type == WEBKIT_POLICY_DECISION_TYPE_NAVIGATION_ACTION && !behind)
        return FALSE;
    // A new window, or a link for one: the app opens it as it sees fit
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

MWView *mw_create(bool ephemeral)
{
    if (!display)
        return NULL;
    MWView *view = g_new0(MWView, 1);
    view->scale = 1;
    view->retired = g_array_new(FALSE, FALSE, sizeof(Retired));
    view->find_matches = -1;
    g_queue_init(&view->new_windows);
    WebKitNetworkSession *session = session_for(ephemeral);
    view->web = g_object_new(WEBKIT_TYPE_WEB_VIEW, "display", display, "network-session", session, NULL);
    g_object_unref(session);
    view->wpe = webkit_web_view_get_wpe_view(view->web);
    if (!MAYFAIR_IS_VIEW(view->wpe)) {
        g_object_unref(view->web);
        g_array_free(view->retired, TRUE);
        g_free(view);
        return NULL;
    }
    MAYFAIR_VIEW(view->wpe)->owner = view;
    g_signal_connect(view->web, "load-changed", G_CALLBACK(started), view);
    g_signal_connect(view->web, "load-failed", G_CALLBACK(failed), view);
    g_signal_connect(view->web, "web-process-terminated", G_CALLBACK(terminated), view);
    g_signal_connect(view->web, "decide-policy", G_CALLBACK(decide_policy), view);
#ifdef MW_PAGE_ICONS
    g_signal_connect(view->web, "notify::page-icons", G_CALLBACK(page_icons_changed), view);
#endif
    WebKitFindController *find = webkit_web_view_get_find_controller(view->web);
    g_signal_connect(find, "found-text", G_CALLBACK(found_text), view);
    g_signal_connect(find, "failed-to-find-text", G_CALLBACK(found_no_text), view);
    ++views;
    poke();
    return view;
}

static void free_new_window(void *data)
{
    NewWindow *w = data;
    g_free(w->uri);
    g_free(w);
}

void mw_destroy(MWView *view)
{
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
    g_free(view->error);
    g_free(view->cursor);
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
        WPEToplevelState state = visible ? WPE_TOPLEVEL_STATE_ACTIVE : WPE_TOPLEVEL_STATE_NONE;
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
        view->snapshot_serial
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
