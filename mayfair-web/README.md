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
Each widget uses an ephemeral session. Web storage and cookies are discarded when its session
ends. Use `close()` to release the browser promptly when the app is done with it.

## Build and run

Install the [Mayfair build dependencies](../README.md), including DUB and LDC 1.41 or later.

### Ubuntu 26.04

Ubuntu 26.04's standard repositories lack WPE WebKit and WPEBackend-fdo. From the repository
root, install the supporting development packages from Ubuntu and build and run the example
in your desktop session.

```sh
./mayfair-web/native/ubuntu-wpe.sh --install-deps
./mayfair-web/native/ubuntu-wpe.sh
```

The dependency step needs `sudo` and Ubuntu's `universe` repository. The build step runs as
your user. It downloads and verifies the [upstream source releases](https://wpewebkit.org/about/get-wpe.html)
and installs libwpe, WPEBackend-fdo, and WPE WebKit 2.54.4, including WebKit's subprocesses,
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
```

### With distribution-provided WPE libraries

The widget needs `wpe-webkit-2.0` (2.40 or newer) with the libwpe backend API enabled,
`wpebackend-fdo-1.0` (1.10 or newer), `wayland-server`, and `sdl3` via pkg-config.
On Debian 13 the development packages are available from apt.

```sh
sudo apt install libwpewebkit-2.0-dev libwpebackend-fdo-1.0-dev libwayland-dev libsdl3-dev
cd mayfair-web/example
dub run --compiler=ldc2
dub run --compiler=ldc2 -- https://webkit.org/
```

The shared-memory backend supplies frames to Mayfair for compositing. With WebGPU, Mayfair
uploads frames to a texture that is reused until the frame size changes. This works with the
same WPE WebKit build. The widget runs in both Wayland and X11 windows. Use Ctrl+Tab or
Ctrl+Shift+Tab to move focus out of the page. The widget
currently handles mouse, wheel and physical-key input. Native file pickers, downloads,
popup windows, input method composition and the page's accessibility tree are outside the
current integration.
