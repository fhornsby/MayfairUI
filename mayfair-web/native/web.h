#ifndef MAYFAIR_WEB_H
#define MAYFAIR_WEB_H

#include <stdbool.h>
#include <stddef.h>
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
    int find_matches; // of the text mw_find() looks for: -1 while it isn't, 0 if there are none
    unsigned icon_serial; // changes whenever mw_icon() would give another picture
    unsigned snapshot_serial; // changes whenever mw_snapshot_image() would
    bool close_requested; // the page asked to close its window: window.close()
    bool fullscreen;      // the page wants the whole screen, a video say; see mw_fullscreen()
    /*
        Why the certificate of the page that couldn't be loaded wasn't trusted, as GLib's
        GTlsCertificateFlags: 0 unless that's why it failed. mw_allow_certificate() lets it in.
    */
    unsigned certificate_errors;
    /*
        The page's background, as 0xAARRGGBB, read once it's loaded: what's beside a frame drawn
        for a smaller size while the view's being made bigger, until WebKit catches up. 0 until
        it's known.
    */
    uint32_t page_colour;
} MWState;

/*
    The page's icon, its favicon, as mw_icon() gives it: width by height pixels of premultiplied
    BGRA, rows stride bytes apart, good until MWState.icon_serial changes or the view goes. pixels
    is NULL while the page has none, and always with WebKit older than 2.54, which can't say.
*/
typedef struct {
    const void *pixels;
    unsigned width, height, stride;
} MWIcon;

typedef enum {
    MW_DOWNLOAD_RUNNING,
    MW_DOWNLOAD_FINISHED,
    MW_DOWNLOAD_FAILED,
    MW_DOWNLOAD_CANCELLED
} MWDownloadStatus;

/*
    A download, as mw_download() gives it. The strings are the download's own, good until the
    next mw_pump() or until it's forgotten. path is NULL until WebKit has asked where to save it.
*/
typedef struct {
    uint64_t id;
    const char *uri, *path, *error;
    double progress; // estimated, between 0 and 1
    uint64_t received;
    MWDownloadStatus status;
} MWDownload;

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

/*
    Where views created from now on keep cookies, logins, caches and what else sites store: in
    data_dir and cache_dir, made if need be, one session shared by every view kept there. NULL, as
    it starts, gives each view a session of its own, in memory, gone once the view is.
*/
void mw_set_storage(const char *data_dir, const char *cache_dir);
/// The folder downloads are saved in, made if need be. NULL, as it starts, turns them down.
void mw_set_download_folder(const char *folder);

/// The app's name and version, after WebKit's own in the user agent every view sends from now on.
void mw_set_application(const char *name, const char *version);

/// A view, in the storage mw_set_storage() set, or with a session of its own if ephemeral.
MWView *mw_create(bool ephemeral);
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
/*
    Runs WebKit's work for up to `timeout_us` microseconds, until it hands over a new frame: true
    if it did. The frame before, if it hasn't been shown, is said to be -- it's being waited past
    -- so WebKit can start on the next. For a widget that's just been resized, to draw WebKit's
    frame of its new size in the same frame of its own, rather than one of the old size.
*/
bool mw_wait_for_frame(MWView *, unsigned timeout_us);

/* ---- Passwords ---- */

/*
    Saving the passwords pages' sign-in forms are sent with, in the desktop's keyring (the Secret
    Service, by way of libsecret, opened when it's first wanted), and filling them in when the page
    is shown again -- on secure pages only. Kept as GNOME Web keeps them, so each finds the other's.
    Views made while it's on, or there when it's switched on, watch their pages' forms; saving is
    asked of the app (MW_REQUEST_SAVE_PASSWORD), and never done in an ephemeral view.
*/
void mw_set_password_manager(bool on);
/// Whether libsecret's there to keep passwords with. A keyring that won't open shows as an error reading them.
bool mw_passwords_available(void);

/*
    The saved logins, read into memory -- the passwords too -- for a list of them; mw_logins()
    says once they're in. mw_passwords_let_go() wipes them from memory again.
*/
void mw_passwords_read(void);
void mw_passwords_let_go(void);
typedef struct {
    unsigned serial;   // changes when they've been read, or failed to be
    unsigned count;
    bool reading;
    const char *error; // why they couldn't be read: no keyring, say; "" if they could
} MWLogins;
MWLogins mw_logins(void);
typedef struct {
    const char *origin, *username, *password;
    int64_t modified; // seconds since 1970
} MWLogin;
/// The login at `index`, by site then user name: its strings good until it's read again or let go.
MWLogin mw_login(unsigned index);
/// Deletes the login at `index` from the keyring, then reads them again.
void mw_login_forget(unsigned index);

/* ---- Content blocking, tracking prevention, spelling: for every view ---- */

/*
    Blocks what pages load as the lists of rules at `urls` say, in WebKit's content blocker format
    (JSON), until it's called again; none, or NULL, for nothing blocked. Each list's fetched and
    compiled into `folder` once, loaded from there after, and fetched again once it's older than
    `max_age_seconds` -- the one there was used in the meantime. A view's new page is blocked from
    as soon as it starts.
*/
void mw_content_filters(const char *folder, const char *const *urls, unsigned max_age_seconds);
/// Fetches every list again now.
void mw_content_filters_update(void);

typedef struct {
    unsigned serial;  // changes as any of the rest does
    unsigned lists, ready, busy; // ready: in use; busy: being loaded or fetched
    int64_t updated;  // when the newest was fetched, in seconds since 1970; 0 if none's been
    const char *error; // why a fetch failed, "" if none has; good until the next call
} MWFilters;
MWFilters mw_content_filters_state(void);

/// Sites whose pages aren't blocked, as hosts -- example.com takes in www.example.com. NULL-terminated.
void mw_content_filter_exceptions(const char *const *hosts);

/// WebKit's Intelligent Tracking Prevention: cookies from sites that only track, kept apart and cleared.
void mw_set_tracking_prevention(bool on);

/// Checks spelling in what's typed into pages, in `languages` -- en_GB, fr -- or the desktop's if NULL.
void mw_set_spell_checking(bool on, const char *const *languages);

MWState mw_state(MWView *);
MWIcon mw_icon(MWView *);
/*
    Asks WebKit for a picture of what the page shows, as it would be on the screen; once it's taken,
    MWState.snapshot_serial changes and mw_snapshot_image() gives it, in the same form as mw_icon()'s
    picture, good until the serial changes again or the view goes. One at a time: asking while one's
    being taken does nothing. With WebKit older than 2.54 there's never one.
*/
void mw_snapshot(MWView *);
MWIcon mw_snapshot_image(MWView *);
void mw_load(MWView *, const char *uri);
void mw_load_html(MWView *, const char *html, const char *base_uri);
void mw_back(MWView *);
void mw_forward(MWView *);
void mw_reload(MWView *);
void mw_stop(MWView *);
/// Zooms the page, text and pictures alike: 1 is 100%.
void mw_zoom(MWView *, double level);
/*
    Finds text on the page, ignoring case and wrapping round, and highlights it. The same text again
    goes on to the next match, or the one before if backwards. NULL or "" stops looking.
    MWState.find_matches counts the matches.
*/
void mw_find(MWView *, const char *text, bool backwards);
/*
    A link the page asked to open in a new window -- target="_blank", window.open(), or a link
    clicked with the middle button or Ctrl -- for the app to open as it sees fit, oldest first, or
    NULL when there are none waiting. background is whether the click asked for it to open behind
    (a middle or Ctrl click). Free it with mw_free().
*/
char *mw_take_new_window(MWView *, bool *background);
void mw_free(void *);
/*
    The views the page opened -- a target="_blank" link, window.open() -- each already loading
    and still linked to the page that opened it (window.opener), oldest first, or NULL for none:
    the app's own from now on, to show or mw_destroy(). *uri is where it's going, or NULL; free it
    with mw_free().
*/
MWView *mw_take_opened(MWView *, char **uri);

/*
    The page wants the whole screen (MWState.fullscreen), or to leave it: once the app has given it
    the screen, or taken it back, it says so here. Saying false while the page has it takes it back:
    Escape, say.
*/
void mw_fullscreen(MWView *, bool on);

/// Trusts the certificate the last page couldn't be loaded with, for its host, for the session.
void mw_allow_certificate(MWView *);

/* ---- What a page asks of the app ----------------------------------------------------------- */

typedef enum {
    MW_REQUEST_ALERT,      // alert(): message
    MW_REQUEST_CONFIRM,    // confirm(): message. ok is the answer
    MW_REQUEST_PROMPT,     // prompt(): message, and text the answer it suggests. ok and text
    MW_REQUEST_LEAVE,      // leaving a page that asked to be asked first. ok to leave
    MW_REQUEST_CHOICE,     // a <select>'s list: the items, under x, y, width, height. ok and index
    MW_REQUEST_FILES,      // <input type="file">: the items are the media types it takes, and
                           // MW_REQUEST_MULTIPLE says if it takes several. ok and text, a path a line
    MW_REQUEST_LOGIN,      // a site wants a user name and password: uri is the host, message the
                           // realm, text a user name to suggest. ok, text and text2 the password
    MW_REQUEST_PERMISSION, // flags are what it wants, MWPermission's; uri the domain wanting it for a
                           // storage request. ok to allow it
    MW_REQUEST_MENU,       // the secondary button, at x, y: the items WebKit offers, and flags,
                           // MWHit's, say what's there -- uri a link, image_uri, media_uri. ok and index
    MW_REQUEST_NOTIFY,     // a notification: message is its title, text its body. ok if it was
                           // clicked, not if it was dismissed
    MW_REQUEST_WITHDRAWN,  // request `withdrawn` isn't wanted any more: a <select> closed by the
                           // page, a notification it took back. It isn't answered
    MW_REQUEST_SAVE_PASSWORD // a page was signed in to with a password not in the keyring: uri is
                           // the site, text the user name, and MW_REQUEST_RETRY says one's there
                           // for that name already, to be replaced. ok to keep it. The password
                           // itself isn't given: it only goes from the page to the keyring
} MWRequestKind;

enum {
    MW_REQUEST_MULTIPLE = 1 << 0, // files: several may be chosen
    MW_REQUEST_RETRY = 1 << 1,    // login: the last one was wrong
    MW_REQUEST_PROXY = 1 << 2     // login: for a proxy
};

typedef enum {
    MW_PERMISSION_CAMERA = 1 << 0,
    MW_PERMISSION_MICROPHONE = 1 << 1,
    MW_PERMISSION_SCREEN = 1 << 2,        // sharing the screen
    MW_PERMISSION_LOCATION = 1 << 3,
    MW_PERMISSION_NOTIFICATIONS = 1 << 4,
    MW_PERMISSION_POINTER_LOCK = 1 << 5,
    MW_PERMISSION_DEVICES = 1 << 6,       // the names of cameras and microphones
    MW_PERMISSION_CLIPBOARD = 1 << 7,     // reading what's been copied, from a script (GTK's only, so far)
    MW_PERMISSION_STORAGE = 1 << 8,       // its cookies, when it's inside another site's page
    MW_PERMISSION_MEDIA_KEYS = 1 << 9,    // DRM
    MW_PERMISSION_OTHER = 1 << 10
} MWPermission;

typedef enum {
    MW_HIT_LINK = 1 << 0,
    MW_HIT_IMAGE = 1 << 1,
    MW_HIT_MEDIA = 1 << 2,
    MW_HIT_EDITABLE = 1 << 3,
    MW_HIT_SELECTION = 1 << 4
} MWHit;

/*
    What a request is, as mw_take_request() gives it. Its strings are good until it's answered, or
    the view goes; a NULL is "".
*/
typedef struct {
    unsigned id;
    MWRequestKind kind;
    unsigned flags;
    const char *message, *text, *uri, *image_uri, *media_uri;
    int x, y, width, height;
    unsigned n_items;
    unsigned withdrawn;
} MWRequest;

enum {
    MW_ITEM_ENABLED = 1 << 0,
    MW_ITEM_SELECTED = 1 << 1,    // the <select>'s choice; a menu item that's on
    MW_ITEM_GROUP_LABEL = 1 << 2, // an <optgroup>'s
    MW_ITEM_GROUP_CHILD = 1 << 3, // in an <optgroup>
    MW_ITEM_SEPARATOR = 1 << 4
};

/// What a menu item WebKit offers does, where an app might do it its own way; most are other.
typedef enum {
    MW_MENU_OTHER,
    MW_MENU_OPEN_LINK,
    MW_MENU_OPEN_LINK_IN_NEW_WINDOW,
    MW_MENU_OPEN_IMAGE_IN_NEW_WINDOW,
    MW_MENU_OPEN_MEDIA_IN_NEW_WINDOW,
    MW_MENU_OPEN_FRAME_IN_NEW_WINDOW,
    MW_MENU_BACK,
    MW_MENU_FORWARD,
    MW_MENU_STOP,
    MW_MENU_RELOAD,
    MW_MENU_INSPECT
} MWMenuAction;

typedef struct {
    const char *label;
    unsigned flags;
    MWMenuAction action;
} MWItem;

/// The oldest request not yet taken, into *request, or false for none.
bool mw_take_request(MWView *, MWRequest *request);
/// Item `index` of a request taken and not answered.
MWItem mw_request_item(MWView *, unsigned id, unsigned index);
/*
    Answers request `id`, as its kind says what ok, index, text and text2 are. Each is answered
    once; one that isn't by the time the view goes is turned down then.
*/
void mw_answer(MWView *, unsigned id, bool ok, unsigned index, const char *text, const char *text2);

/* ---- The clipboard ---------------------------------------------------------------------------- */

/// Changes when a page has copied something: what, in each of mw_clipboard_formats().
unsigned mw_clipboard_serial(void);
/// The media types what a page copied is in, NULL-terminated; NULL for nothing.
const char *const *mw_clipboard_formats(void);
/// What a page copied, as `format`: good until the next call. False if it isn't in that format.
bool mw_clipboard_get(const char *format, const void **data, size_t *size);
/*
    The desktop's clipboard has something else on it, in these formats (NULL-terminated), for a
    page to paste: WebKit asks `read` for it in a format, synchronously, on the UI thread, and it
    answers by calling mw_clipboard_put() with `sink`.
*/
void mw_clipboard_external(const char *const *formats);
void mw_set_clipboard_reader(void (*read)(const char *format, void *sink, void *data), void *data);
void mw_clipboard_put(void *sink, const void *data, size_t size);

/// Changes whenever a download starts, moves on or ends: for the app to look again after mw_pump().
uint64_t mw_downloads_changed(void);
/// Downloads, oldest first: those running and those ended, until they're forgotten.
unsigned mw_download_count(void);
MWDownload mw_download(unsigned index);
void mw_download_cancel(uint64_t id);
/// Takes an ended download off the list. The file stays.
void mw_download_forget(uint64_t id);

bool mw_key(MWView *, uint32_t key, bool pressed, unsigned mods);

/*
    Typed text, for pages to take as an input method's: so that text in any script, emoji, and
    words an input method commits whole all reach the page as the desktop typed them.

    mw_key_text() is a key press and the text it typed, together: the page has a keydown with that
    text, as for a key typed in its own keymap. mw_commit() is text typed without a key -- an input
    method's word, an emoji chosen -- and mw_preedit() what an input method's composing, shown
    underlined in the page until it's committed or abandoned (empty).
*/
bool mw_key_text(MWView *, uint32_t key, unsigned mods, const char *text);
void mw_commit(MWView *, const char *text);
/// cursor: where the input method's cursor is in `text`, in characters.
void mw_preedit(MWView *, const char *text, unsigned cursor);

typedef struct {
    bool on;              // something in the page that takes text has focus
    int x, y, width, height; // the caret, in logical pixels from the page's top left; 0 by 0 if unknown
} MWTextInput;
MWTextInput mw_text_input(MWView *);

/// Where the page's scrolled to across, as it last said: at its left edge, its right, or both if it's no wider.
enum { MW_EDGE_LEFT = 1, MW_EDGE_RIGHT = 2 };
unsigned mw_page_edges(MWView *);
/// x and y are in logical pixels from the page's top left.
void mw_mouse(MWView *, enum MWMouseEvent, enum MWButton, float x, float y, unsigned mods);
void mw_scroll(MWView *, enum MWScroll, float x, float y, float dx, float dy, unsigned mods);

#endif
