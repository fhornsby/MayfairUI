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

Install the [Mayfair build dependencies](../README.md) and the development packages providing
`wpe-webkit-2.0` (WPE WebKit 2.40 or newer), `wpebackend-fdo-1.0` (1.10 or newer),
`wayland-server`, and `sdl3` via pkg-config. The WPE WebKit runtime supplies the web and
network subprocesses.

On Debian 13, install the development packages with apt. Use LDC 1.41 or later for Mayfair.

```sh
sudo apt install libwpewebkit-2.0-dev libwpebackend-fdo-1.0-dev libwayland-dev libsdl3-dev
```

Ubuntu 26.04's standard repositories lack WPE WebKit and WPEBackend-fdo. For a quick
test, use a Debian 13 desktop environment with the packages above. For an Ubuntu-native build,
install libwpe, WPEBackend-fdo and WPE WebKit from upstream into a prefix that your compiler,
pkg-config and runtime linker can find. The widget uses the libwpe backend API. Keep
`ENABLE_WPE_LEGACY_API=ON` when building WPE WebKit 2.54.

[Upstream source and release downloads](https://wpewebkit.org/about/get-wpe.html)

```sh
cd mayfair-web/example
dub run --compiler=ldc2
dub run --compiler=ldc2 -- https://webkit.org/
```

The shared-memory backend supplies frames to Mayfair for compositing. It works in both Wayland
and X11 windows. Use Ctrl+Tab or Ctrl+Shift+Tab to move focus out of the page. The widget
currently handles mouse, wheel and physical-key input. Native file pickers, downloads,
popup windows, input method composition and the page's accessibility tree are outside the
current integration.
