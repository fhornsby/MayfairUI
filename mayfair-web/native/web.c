#include "web.h"

#include <SDL3/SDL_keyboard.h>
#include <string.h>
#include <wayland-server.h>
#include <wpe/webkit.h>
#include <wpe/fdo.h>
#include <wpe/unstable/fdo-shm.h>
#include <wpe/wpe.h>

struct MWView {
    WebKitWebView *web;
    struct wpe_view_backend_exportable_fdo *exportable;
    struct wpe_view_backend *backend;
    uint32_t *pixels;
    size_t capacity;
    unsigned width, height;
    uint64_t serial;
    char *error;
    float scale;
    unsigned buttons;
};

static unsigned views;

static void export_shm(void *data, struct wpe_fdo_shm_exported_buffer *exported)
{
    MWView *view = data;
    struct wl_shm_buffer *buffer = wpe_fdo_shm_exported_buffer_get_shm_buffer(exported);
    int width = wl_shm_buffer_get_width(buffer);
    int height = wl_shm_buffer_get_height(buffer);
    int stride = wl_shm_buffer_get_stride(buffer);
    uint32_t format = wl_shm_buffer_get_format(buffer);

    if (width > 0 && height > 0 && stride > 0 && width <= stride / 4 && (size_t) height <= G_MAXSIZE / (unsigned) stride &&
        (format == WL_SHM_FORMAT_ARGB8888 || format == WL_SHM_FORMAT_XRGB8888)) {
        size_t count = (size_t) width * height;
        if (count > view->capacity) {
            view->pixels = g_realloc_n(view->pixels, count, sizeof *view->pixels);
            view->capacity = count;
        }

        wl_shm_buffer_begin_access(buffer);
        const unsigned char *source = wl_shm_buffer_get_data(buffer);
        size_t row_bytes = (size_t) width * sizeof *view->pixels;
        if (row_bytes == (size_t) stride) {
            memcpy(view->pixels, source, count * sizeof *view->pixels);
        } else {
            for (int y = 0; y < height; ++y)
                memcpy(view->pixels + (size_t) y * width, source + (size_t) y * stride, row_bytes);
        }
        wl_shm_buffer_end_access(buffer);
        if (format == WL_SHM_FORMAT_XRGB8888) {
            for (size_t i = 0; i < count; ++i)
                view->pixels[i] |= 0xff000000;
        }
        view->width = width;
        view->height = height;
        ++view->serial;
    }

    wpe_view_backend_exportable_fdo_dispatch_release_shm_exported_buffer(view->exportable, exported);
    wpe_view_backend_exportable_fdo_dispatch_frame_complete(view->exportable);
}

static void discard_buffer(void *data, struct wl_resource *buffer)
{
    MWView *view = data;
    wpe_view_backend_exportable_fdo_dispatch_release_buffer(view->exportable, buffer);
    wpe_view_backend_exportable_fdo_dispatch_frame_complete(view->exportable);
}

static void discard_dmabuf(void *data, struct wpe_view_backend_exportable_fdo_dmabuf_resource *buffer)
{
    discard_buffer(data, buffer->buffer_resource);
}

static void destroy_backend(void *data)
{
    MWView *view = data;
    wpe_view_backend_exportable_fdo_destroy(view->exportable);
    g_free(view->error);
    g_free(view->pixels);
    g_free(view);
    --views;
}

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

static gboolean decide_policy(WebKitWebView *web, WebKitPolicyDecision *decision,
                              WebKitPolicyDecisionType type, void *data)
{
    (void) web;
    (void) data;
    if (type != WEBKIT_POLICY_DECISION_TYPE_NEW_WINDOW_ACTION)
        return FALSE;
    webkit_policy_decision_ignore(decision);
    return TRUE;
}

static void download_started(WebKitNetworkSession *session, WebKitDownload *download, void *data)
{
    (void) session;
    (void) data;
    webkit_download_cancel(download);
}

MWView *mw_create(void)
{
    static bool initialized;
    if (!initialized) {
        if (!wpe_loader_init("libWPEBackend-fdo-1.0.so.1") || !wpe_fdo_initialize_shm())
            return NULL;
        initialized = true;
    }

    static const struct wpe_view_backend_exportable_fdo_client client = {
        .export_buffer_resource = discard_buffer,
        .export_dmabuf_resource = discard_dmabuf,
        .export_shm_buffer = export_shm
    };
    MWView *view = g_new0(MWView, 1);
    view->scale = 1;
    view->exportable = wpe_view_backend_exportable_fdo_create(&client, view, 1, 1);
    if (!view->exportable) {
        g_free(view);
        return NULL;
    }
    view->backend = wpe_view_backend_exportable_fdo_get_view_backend(view->exportable);
    WebKitWebViewBackend *backend = webkit_web_view_backend_new(
        view->backend, destroy_backend, view);
    WebKitNetworkSession *session = webkit_network_session_new_ephemeral();
    g_signal_connect(session, "download-started", G_CALLBACK(download_started), NULL);
    view->web = g_object_new(WEBKIT_TYPE_WEB_VIEW, "backend", backend, "network-session", session, NULL);
    g_object_unref(session);
    g_signal_connect(view->web, "load-changed", G_CALLBACK(started), view);
    g_signal_connect(view->web, "load-failed", G_CALLBACK(failed), view);
    g_signal_connect(view->web, "web-process-terminated", G_CALLBACK(terminated), view);
    g_signal_connect(view->web, "decide-policy", G_CALLBACK(decide_policy), NULL);
    ++views;
    return view;
}

void mw_destroy(MWView *view)
{
    g_signal_handlers_disconnect_by_data(view->web, view);
    g_object_unref(view->web);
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

bool mw_pump(void)
{
    // WebKit and its Wayland server use the default GLib context. Bound the work per pulse so
    // a busy page cannot indefinitely delay Mayfair's input and painting.
    for (unsigned i = 0; i < 32 && g_main_context_iteration(NULL, FALSE); ++i) {}
    return views != 0;
}

void mw_viewport(MWView *view, unsigned width, unsigned height, float scale)
{
    if (scale != view->scale) {
        view->scale = scale;
        wpe_view_backend_dispatch_set_device_scale_factor(view->backend, scale);
    }
    wpe_view_backend_dispatch_set_size(view->backend, width, height);
}

void mw_activity(MWView *view, bool visible, bool focused)
{
    unsigned state = 0;
    if (visible)
        state = wpe_view_activity_state_visible | wpe_view_activity_state_in_window;
    if (visible && focused)
        state |= wpe_view_activity_state_focused;
    else
        view->buttons = 0;
    unsigned previous = wpe_view_backend_get_activity_state(view->backend);
    if (previous & ~state)
        wpe_view_backend_remove_activity_state(view->backend, previous & ~state);
    if (state & ~previous)
        wpe_view_backend_add_activity_state(view->backend, state & ~previous);
}

MWFrame mw_frame(MWView *view)
{
    return (MWFrame) { view->pixels, view->width, view->height, view->serial };
}

MWState mw_state(MWView *view)
{
    WebKitWebView *web = view->web;
    return (MWState) {
        webkit_web_view_get_uri(web),
        webkit_web_view_get_title(web),
        view->error,
        webkit_web_view_get_estimated_load_progress(web),
        webkit_web_view_is_loading(web),
        webkit_web_view_can_go_back(web),
        webkit_web_view_can_go_forward(web)
    };
}

void mw_load(MWView *view, const char *uri) { webkit_web_view_load_uri(view->web, uri); }
void mw_load_html(MWView *view, const char *html, const char *base_uri)
{
    webkit_web_view_load_html(view->web, html, base_uri);
}
void mw_back(MWView *view) { webkit_web_view_go_back(view->web); }
void mw_forward(MWView *view) { webkit_web_view_go_forward(view->web); }
void mw_reload(MWView *view) { webkit_web_view_reload(view->web); }
void mw_stop(MWView *view) { webkit_web_view_stop_loading(view->web); }

static uint32_t key_symbol(SDL_Keycode key, unsigned mods)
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
                return WPE_KEY_F1 + key - SDLK_F1;
            if (key >= 0x20 && key <= 0x10ffff)
                return wpe_unicode_to_key_code(key);
            return 0;
    }
}

static unsigned event_time(void)
{
    return (unsigned) (g_get_monotonic_time() / 1000);
}

bool mw_key(MWView *view, uint32_t key, bool pressed, unsigned mods)
{
    SDL_Scancode scan = SDL_GetScancodeFromKey(key, NULL);
    uint32_t symbol = key_symbol(key, mods);
    if (!symbol)
        return false;

    if (key >= 0x20 && key <= 0x10ffff && key != SDLK_DELETE && scan != SDL_SCANCODE_UNKNOWN) {
        SDL_Keymod layout_mods = SDL_GetModState() & (SDL_KMOD_CAPS | SDL_KMOD_NUM | SDL_KMOD_MODE);
        if (mods & MW_SHIFT)
            layout_mods |= SDL_KMOD_SHIFT;
        const uint32_t translated = key_symbol(SDL_GetKeyFromScancode(scan, layout_mods, false), mods);
        if (translated)
            symbol = translated;
    }
    struct wpe_input_keyboard_event event = {
        .time = event_time(), .key_code = symbol, .pressed = pressed, .modifiers = mods
    };
    wpe_view_backend_dispatch_keyboard_event(view->backend, &event);
    return true;
}

void mw_mouse(MWView *view, enum MWMouseEvent type, enum MWButton button, float x, float y, unsigned mods)
{
    struct wpe_input_pointer_event event = {
        .type = wpe_input_pointer_event_type_motion,
        .time = event_time(), .x = (int) (x * view->scale), .y = (int) (y * view->scale)
    };
    if (type == MW_MOUSE_LEAVE)
        event.x = event.y = -1;
    if (type == MW_MOUSE_DOWN || type == MW_MOUSE_UP) {
        unsigned mask = wpe_input_pointer_modifier_button1 << (button - 1);
        event.type = wpe_input_pointer_event_type_button;
        event.button = button;
        if (type == MW_MOUSE_DOWN) {
            event.state = 1;
            view->buttons |= mask;
        } else {
            if (!(view->buttons & mask))
                return;
            view->buttons &= ~mask;
        }
    } else if (type == MW_MOUSE_MOVE) {
        for (unsigned held = MW_BUTTON_PRIMARY; held <= MW_BUTTON_MIDDLE; ++held) {
            if (view->buttons & (wpe_input_pointer_modifier_button1 << (held - 1))) {
                event.button = held;
                event.state = 1;
                break;
            }
        }
    }
    event.modifiers = mods | view->buttons;
    wpe_view_backend_dispatch_pointer_event(view->backend, &event);
}

void mw_scroll(MWView *view, float x, float y, float dx, float dy, unsigned mods)
{
    struct wpe_input_axis_2d_event event = {
        .base = {
            .type = wpe_input_axis_event_type_motion_smooth | wpe_input_axis_event_type_mask_2d,
            .time = event_time(), .x = (int) (x * view->scale), .y = (int) (y * view->scale),
            .modifiers = mods | view->buttons
        },
        .x_axis = dx * view->scale,
        .y_axis = dy * view->scale
    };
    wpe_view_backend_dispatch_axis_event(view->backend, &event.base);
}
