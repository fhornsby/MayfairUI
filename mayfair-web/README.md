# Mayfair WebView

`WebView` embeds a WPE WebKit page in a Linux Mayfair app. It supports network navigation,
JavaScript, HTML forms, and browser history. The app supplies any controls outside the page,
such as an address bar or a loading indicator. `LiteWebView` is available from Mayfair itself
for lightweight HTML documents.

Add the `mayfairui:mayfair-web` DUB subpackage and import `mayfair.web` alongside `mayfair`.

```d
import mayfair;
import mayfair.web;

void main()
{
    auto app = new App("Embedded browser");
    auto browser = new WebView("https://example.org/");
    app.scene = new Scene(browser);
    app.run();
    browser.close();
}
```

Use `load(url)` to navigate and `loadContent(html, baseUrl)` for app-supplied HTML.
`locationProperty`, `titleProperty`, `loadingProperty`, `progressProperty`,
`loadErrorProperty`, `canGoBackProperty`, and `canGoForwardProperty` can drive app controls.
`goBack()`, `goForward()`, `reload()`, and `stop()` control navigation.

Call widget methods on the Mayfair UI thread. The browser starts when laid out in a window
and retains its page and history if detached and reattached, for example when switching tabs.
Use `close()` to release the browser promptly when the app is done with it.

### Sessions and storage

By default each widget uses an ephemeral session: web storage and cookies are discarded when it
closes. To keep them, call `WebView.storage(dataDir, cacheDir)` before the first widget starts.
Every widget then shares one persistent session, with cookies in `dataDir/cookies.sqlite`. Call
`setEphemeral(true)` before a widget starts to give it a session of its own that keeps nothing,
for example in a private window.

### Browser features

- `zoom` scales the page; 1 is actual size.
- `find(text, backwards)` highlights matches and moves to the next or previous one. `findMatches`
  is the match count, or -1 when nothing is searched. `find(null)` clears the search.
- `icon` is the page's favicon as an `Image`, about 32 pixels across where the site has one, or
  null. It needs WebKit 2.54 or newer; with an older WebKit it's always null.
- `takeSnapshot(maxWidth)` asks WebKit for a picture of what the page shows, and `snapshot` has
  it, as an `Image` at most `maxWidth` pixels across, once it's taken. It needs WebKit 2.54 too.
- `setRunsHidden(true)` keeps a page going while the view is out of the window: a browser's tabs
  behind the one showing keep loading, and their titles and icons update. Such a view also starts
  as soon as it's given somewhere to go, once any view in a window has started WebKit. It's only
  released by `close()`.
- `onOpenView((view, url) { ... })` is called with a new `WebView` when the page opens a window:
  a `target="_blank"` link or `window.open`. The view is already loading `url`, and the page that
  opened it is its `window.opener`, so sign-in popups and the like work. Show it (in a new tab,
  say) or `close()` it.
- `onNewWindow((url, background) { ... })` is called for a link clicked with the middle button or
  Ctrl (`background` is true), and for pages' new windows when there's no `onOpenView`. The page
  itself doesn't navigate, so the app decides where the link opens.
- `onCloseRequested({ ... })` is called when the page calls `window.close()`.
- `fullscreen` is true while the page wants the whole screen (a video, a game). The app gives it
  the screen and calls `showFullscreen(true)`; `showFullscreen(false)` takes it back (Escape).
- `certificateErrors` says why a site's certificate wasn't trusted (GLib's `GTlsCertificateFlags`),
  set just before `loadError`. `allowCertificate()` trusts it for that site for the session, and
  loads it again.
- `WebView.application(name, version)` adds the app's name to the user agent.

### What a page asks

`onRequest((request) { ... })` is called with a `PageRequest` for everything a page needs the
app for. `request.kind` says what it is, and the request is answered once, with `answer()` or a
shorthand:

| Kind | What it is | Answer |
| --- | --- | --- |
| `alert`, `confirm`, `prompt` | the page's dialogs: `message`, and `text` for a prompt's suggestion | `accept()`, `decline()`, `answer(true, 0, text)` |
| `leave` | leaving a page that asked to be asked first | `accept()` to leave |
| `choice` | a `<select>`'s list: `items`, under `x`, `y`, `width`, `height` | `choose(index)` |
| `files` | `<input type="file">`: `items` are the media types it takes; `multiple` | `chooseFiles(paths)` |
| `login` | HTTP authentication: `url` is the host, `message` the realm, `text` a user name | `logIn(user, password)` |
| `permission` | `permissions`: camera, microphone, screen, location, notifications... | `accept()` or `decline()` |
| `menu` | the context menu at `x`, `y`: WebKit's `items`; `hit` says if there's a link (`url`), image or video | `choose(index)` |
| `notification` | a notification: `message` and `text` | `accept()` when it's clicked, `decline()` when it's dismissed |
| `savePassword` | a sign-in with a password not yet kept: `url` is the site, `text` the user name; `retry` if one's kept for the name already | `accept()` keeps it |

`decline()` turns any of them down. Without a handler, every request is turned down. A request
the page stops waiting for (a `<select>` it closes, a notification it takes back) calls
`onWithdrawn`.

### Typing

While something in the page takes text, the view takes text input, so the desktop's input method
works in it. A key that types reaches the page with the text the desktop typed, in any layout or
script, and still as a keydown. Text typed without a key, such as an input method's word or an
emoji, is inserted as an input method's, and what an input method is composing is shown in the page,
underlined, until it's committed. The candidate window goes by the caret.

### Gestures

A touchpad pinch reaches the view's `onGesture` handler for the app to zoom by, as Candle Browser
does. `atLeftEdge` and `atRightEdge` say whether the page is scrolled as far as it goes either way,
as the page last reported, so a two-finger swipe across can go back or forward from the page's
edge: WPE WebKit doesn't say when a scroll didn't move the page.

### The clipboard

What a page copies goes on the desktop's clipboard, in every format it's in. What another app
copies is what a page pastes. Mayfair's `Clipboard.changes` tells the view when that happens.

### Downloads

Set `WebDownloads.folder` to save responses the page can't show, such as archives and disc
images. Files go in that folder, renamed `name (2).ext` and so on if the name is taken. With no
folder set, such responses are ignored. `WebDownloads.list` gives each download's URL, path,
progress, bytes received and status. `cancel(id)` stops a download, `forget(id)` removes it from
the list, and `WebDownloads.onChanged` is called when any of them changes.

### Blocking, tracking and spelling

`WebContentBlocking.lists(folder, urls, maxAge)` blocks what pages load by lists of rules in
WebKit's content blocker format (JSON), such as the uBlock Origin lists converted at
[bnema/ublock-webkit-filters](https://github.com/bnema/ublock-webkit-filters), which GNOME Web
uses too. Each list is fetched and compiled into `folder` once, loaded from there after, and
fetched again once it's older than `maxAge`. WebKit takes up to 150,000 rules in a list.
`exceptions(hosts)` lets sites through, `state` says how the lists are getting on, and
`onChanged` is called when that changes. `trackingPrevention(true)` turns on WebKit's tracking
prevention, and `spellChecking(true, languages)` checks spelling (with Enchant's dictionaries,
in the desktop's languages unless others are given).

PDFs open in the view, in WebKit's built-in PDF.js viewer.

### Passwords

`WebPasswords.enabled(true)` watches pages' sign-in forms. A secure page's form is filled in from
the desktop keyring (the Secret Service, by way of libsecret, loaded when it's first needed), and
a password a page is signed in to with is offered for keeping as a `savePassword` request. They're
kept as GNOME Web keeps them, so each browser fills in what the other saved. Passwords go between
the page and the keyring only; the app is told the site and user name. Ephemeral views never save.
`WebPasswords.read()` reads every saved login for a list of them, `logins` has them once
`onChanged` is called, `forget(index)` deletes one, and `letGo()` clears them from memory.

## Build and run

Install the [Mayfair build dependencies](../README.md), including DUB and LDC 1.41 or later.

### Ubuntu 26.04

Ubuntu 26.04's standard repositories lack WPE WebKit. From the repository root, install the
supporting development packages from Ubuntu and build and run the example in your desktop
session. Building Mayfair's wgpu-native from source also needs Rust: install it with
[rustup](https://rustup.rs) if `cargo` isn't on your `PATH`.

```sh
./mayfair-web/native/ubuntu-wpe.sh --install-deps
./mayfair-web/native/ubuntu-wpe.sh
```

The dependency step needs `sudo` and Ubuntu's `universe` repository. The build step runs as
your user. It downloads and verifies the [upstream source releases](https://wpewebkit.org/about/get-wpe.html)
and installs WPE WebKit 2.54.4 with its WPEPlatform API, including WebKit's subprocesses,
under `mayfair-web/native/build/ubuntu-wpe/prefix`. Keep the prefix in place so WebKit can find
its subprocesses. The first build takes time and needs several gigabytes of free disk space.
It uses two build jobs by default. Set `CMAKE_BUILD_PARALLEL_LEVEL` to adjust that for your RAM.

Run the script again to reuse the build. Pass a URL to open it at startup. If you are already
in `mayfair-web/example`, use `../native/ubuntu-wpe.sh`.

For another Mayfair app, run the script with `--build-only` and configure your shell before
running DUB. From the Mayfair repository root, use these paths.

```sh
wpe_prefix="$PWD/mayfair-web/native/build/ubuntu-wpe/prefix"
export PKG_CONFIG_PATH="$wpe_prefix/lib/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
export LIBRARY_PATH="$wpe_prefix/lib${LIBRARY_PATH:+:$LIBRARY_PATH}"
export LD_LIBRARY_PATH="$wpe_prefix/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
export MAYFAIR_RUST_FROM_SOURCE=1
```

### With distribution-provided WPE libraries

The widget needs `wpe-webkit-2.0` and `wpe-platform-2.0` (2.50 or newer, built with
`ENABLE_WPE_PLATFORM`), `libdrm`, and `sdl3` via pkg-config. Distributions that build WPE
WebKit with only the legacy libwpe API can't be used. Set `MAYFAIR_RUST_FROM_SOURCE=1` for
the GPU path described below.

```sh
cd mayfair-web/example
MAYFAIR_RUST_FROM_SOURCE=1 dub run --compiler=ldc2
MAYFAIR_RUST_FROM_SOURCE=1 dub run --compiler=ldc2 -- https://webkit.org/
```

## How pages reach the screen

Mayfair is WebKit's platform (`WPEDisplay`, `WPEView`, `WPEScreen`): WebKit renders each frame
in its GPU process with OpenGL ES and hands Mayfair the buffer, which Mayfair draws as part of
its own frame.

- **GPU buffers, no copy.** On the WebGPU renderer, with wgpu-native built from source
  (`MAYFAIR_RUST_FROM_SOURCE=1`, which applies `mayfair/vendor/patches/wgpu-native`) and a
  Vulkan driver with `VK_EXT_image_drm_format_modifier` and DMA-BUF import (current Mesa
  drivers have both), Mayfair tells WebKit which GPU it draws with and which buffer
  layouts it can import. WebKit renders into DMA-BUFs on that GPU and Mayfair imports them as
  textures: the page is never copied or read back by the CPU.
- **Shared memory.** Otherwise WebKit hands over pixels in shared memory, and Mayfair uploads
  only the part of each frame that changed.

Either way WebKit starts a frame only once the one before is on the screen, and is told the
display's refresh rate, so `requestAnimationFrame` and CSS animations run at the display's
rate without getting ahead of it. Mayfair hands each buffer back once the GPU has finished
reading it. No timer polls: WebKit's work for the UI thread wakes Mayfair's loop. Open
`webkit://gpu` in the widget to see what WebKit's GPU process is using.

While the widget is resized -- the window dragged bigger, a sidebar sliding beside it -- it keeps
the page in step, frame by frame. WebKit is told the new size as soon as layout knows it, and its
display tick is brought forward so it starts on a frame of that size straight away. The widget
then waits for that frame while painting, running WebKit's work meanwhile, and draws it in the
same frame as everything else, as a browser drawing its pages itself would. A page that takes
longer than two frames at 60 Hz isn't waited for past that; one that keeps missing isn't waited
for until it catches up, and until then its last frame is drawn at its own size, with the page's
background colour (read from its CSS after each load) beside it rather than the window's.

The widget runs in both Wayland and X11 windows. Use Ctrl+Tab or
Ctrl+Shift+Tab to move focus out of the page. The widget
currently handles mouse, wheel, touchpad (with WebKit's own kinetic scrolling where the
window system says when the fingers lift) and physical-key input, and shows the page's
pointer shapes. Input method composition and the page's accessibility tree are outside the
current integration.
