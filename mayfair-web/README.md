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
- `onNewWindow((url, background) { ... })` is called for links that ask for a new window: a
  `target="_blank"` link, `window.open`, a middle click, or Ctrl+click (`background` is true for
  the last two). The page itself doesn't navigate, so the app decides where the link opens.

### Downloads

Set `WebDownloads.folder` to save responses the page can't show, such as archives and disc
images. Files go in that folder, renamed `name (2).ext` and so on if the name is taken. With no
folder set, such responses are ignored. `WebDownloads.list` gives each download's URL, path,
progress, bytes received and status. `cancel(id)` stops a download, `forget(id)` removes it from
the list, and `WebDownloads.onChanged` is called when any of them changes.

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

The widget runs in both Wayland and X11 windows. Use Ctrl+Tab or
Ctrl+Shift+Tab to move focus out of the page. The widget
currently handles mouse, wheel, touchpad (with WebKit's own kinetic scrolling where the
window system says when the fingers lift) and physical-key input, and shows the page's
pointer shapes. Native file pickers, downloads,
popup windows, input method composition and the page's accessibility tree are outside the
current integration.
