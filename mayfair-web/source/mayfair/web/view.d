module mayfair.web.view;

import core.atomic : atomicLoad, atomicStore;
import core.memory : GC;
import core.time : Duration, MonoTime, msecs, usecs;
import std.algorithm.comparison : min, max;
import std.math : ceil, fabs, lround;
import std.string : fromStringz, toStringz;

import sdl : SDL_Window, SDL_GetDisplayForWindow, SDL_GetCurrentDisplayMode;
import mayfair.accessibility;
import mayfair.clipboard : Clipboard, ClipboardContent, DataFormat;
import mayfair.animation.animation;
import mayfair.images.image : Image;
import mayfair.layout;
import mayfair.properties;
import mayfair.renderers.thorvg;
import mayfair.renderers.webgpu : sharedDevice;
import mayfair.theme : Theme;
import mayfair.widgets.input;
import mayfair.widgets.widget;
import mayfair.windowing.platform : Notifier, Platform;
import mayfair_web_c;
import webgpu_c;

/*
    A WPE WebKit browser with its own in-memory browsing session. It starts when first laid out
    in a window. Use load() for a URL or loadContent() for HTML supplied by the app.

    Each view has a session of its own, in memory, unless WebView.storage() has said where to keep
    cookies, logins and caches, which every view created after it shares. Downloads are turned down
    unless WebDownloads.folder() has said where to save them. Links the page asks to open in a new
    window -- target="_blank", window.open() -- open as views of their own, still linked to the
    page that opened them, for onOpenView to show; a middle or Ctrl click goes to onNewWindow. What
    else a page asks of the app -- an alert(), a <select>'s list, a file to upload, a login, a
    camera, its context menu -- comes to onRequest, as a PageRequest to answer.

    What a page copies goes on the desktop's clipboard, and what's on that a page can paste.

    On the WebGPU renderer, with Mayfair's wgpu-native built from source (MAYFAIR_RUST_FROM_SOURCE=1)
    on a Vulkan driver that imports DMA-BUFs, the page is drawn straight from the GPU buffer WebKit
    rendered it into: nothing is copied. Otherwise WebKit hands over shared memory, and only the part
    of each frame that changed is uploaded.

    WebKit starts a frame once the one before is on the screen, as a compositor would tell it, so
    requestAnimationFrame runs at the display's rate and the page never gets ahead of what's shown.
*/
class WebView : Widget
{
public:
    this(string url = null)
    {
        styleClass.add("web-view");
        setAccessibleRole(AccessibleRole.document);
        setFocusTraversable(true);
        setPrefWidth(640);
        setPrefHeight(480);
        if (url.length)
            load(url);
    }

    ~this()
    {
        // Finalizers can run away from the UI thread. GLib queues the release for the web loop.
        if (_browser)
            mw_destroy_later(_browser);
        import core.stdc.stdlib : free;
        free(_repacked); // malloc's, so any thread can
    }

    /// The page's current URL, including navigation initiated by the page.
    mixin(declareReadOnlyProperty!(string, "location", "null"));
    /// The title the page reports.
    mixin(declareReadOnlyProperty!(string, "title", "null", q{ invalidateAccessible(); }));
    /// Whether the page is currently loading.
    mixin(declareReadOnlyProperty!(bool, "loading", "false"));
    /// Estimated load progress, between 0 and 1.
    mixin(declareReadOnlyProperty!(double, "progress", "0"));
    /// The last load or web process error, until the next load begins.
    mixin(declareReadOnlyProperty!(string, "loadError", "null"));
    /// Whether the history contains a previous page.
    mixin(declareReadOnlyProperty!(bool, "canGoBack", "false"));
    /// Whether the history contains a forward page.
    mixin(declareReadOnlyProperty!(bool, "canGoForward", "false"));
    /// How many matches find() found: -1 while it isn't looking, 0 if there are none.
    mixin(declareReadOnlyProperty!(int, "findMatches", "-1"));
    /// The page's icon, its favicon, as WebKit found it; null while it has none, and always with
    /// WebKit older than 2.54. Its pixels are its own size, about 32 across where the site has one.
    mixin(declareReadOnlyProperty!(Image, "icon", "null"));
    /// A picture of what the page showed when takeSnapshot() last asked; null until there's one,
    /// and always with WebKit older than 2.54. Its pixels are at most as wide as was asked.
    mixin(declareReadOnlyProperty!(Image, "snapshot", "null"));
    /*
        Whether the page goes on once the view's out of the window -- loading, its title and
        location changing, as a browser's tabs behind the one showing do -- rather than waiting
        until it's back. Loading such a view starts it there and then, once any view has been
        shown in a window, at the size the last one was. It's only let go by close().
    */
    mixin(declareProperty!(bool, "runsHidden", "false"));
    /// Whether the page wants the whole screen -- a video, a game -- for the app to give it, and
    /// say so with showFullscreen(). It's false again once the page's done with it.
    mixin(declareReadOnlyProperty!(bool, "fullscreen", "false"));
    /*
        Why the certificate of the page that couldn't be loaded wasn't trusted, as GLib's
        GTlsCertificateFlags -- 1 an unknown authority, 2 the wrong site, 4 not yet valid, 8
        expired, 16 revoked, 32 insecure, 64 some other reason -- or 0 if that isn't why. It's set
        before loadError is, and cleared with it. allowCertificate() lets the site in regardless.
    */
    mixin(declareReadOnlyProperty!(uint, "certificateErrors", "0"));
    /// The page's zoom, text and pictures alike: 1 is 100%.
    mixin(declareProperty!(double, "zoom", "1", q{ if (_browser) mw_zoom(_browser, _zoom); }));

    /*
        Where views created from now on keep cookies, logins, caches and what else sites store,
        shared by all of them: dataDir and cacheDir, made if need be. Null, as it starts, gives each
        view a session of its own, in memory, gone with the view. A view with setEphemeral(true)
        has its own whatever this says, as a private window's should.
    */
    static void storage(string dataDir, string cacheDir = null)
    {
        mw_set_storage(dataDir.length ? toStringz(dataDir) : null, cacheDir.length ? toStringz(cacheDir) : null);
    }

    /// The app's name and version, sent after WebKit's own in the user agent of views from now on.
    static void application(string name, string version_)
    {
        mw_set_application(toStringz(name), version_.length ? toStringz(version_) : null);
    }

    /// Whether this view has a session of its own, in memory, rather than the one in storage().
    /// Only before it starts: it can't change sessions after.
    final void setEphemeral(bool on)
    {
        if (_browser)
            throw new Exception("A WebView's session is set once it's started");
        _ephemeral = on;
    }
    final bool ephemeral() const nothrow @nogc { return _ephemeral; }

    /*
        Called with a link that was clicked with the middle button or Ctrl, which asks for it in a
        new window behind this one (`background`), and, if there's no onOpenView, with the links the
        page asked to open in a new window, target="_blank" or window.open(). The app opens it as it
        sees fit: in a new tab, say. Without a handler, it isn't opened.
    */
    final This onNewWindow(this This)(void delegate(string url, bool background) handler)
    {
        _onNewWindow = handler;
        return cast(This) this;
    }

    /*
        Called with a view the page opened -- a target="_blank" link, window.open() -- already
        loading `url`, and linked to this page as its window.opener: the app shows it, in a new tab
        say, or close()s it. It starts at the size of the last view shown, and runs hidden if this
        one does. Without a handler, the link goes to onNewWindow instead, with no opener.
    */
    final This onOpenView(this This)(void delegate(WebView view, string url) handler)
    {
        _onOpenView = handler;
        return cast(This) this;
    }

    /// Called once the page has asked to close its window, window.close(): the app close()s it, or not.
    final This onCloseRequested(this This)(void delegate() handler)
    {
        _onCloseRequested = handler;
        return cast(This) this;
    }

    /*
        Called with what the page asks of the app, on the UI thread, for it to answer -- now or
        once the user has -- with the request's answer() or one of its shorthands. Without a
        handler, each is turned down: no to a confirm(), a <select> left as it was, no file, no
        login, no camera, no menu.
    */
    final This onRequest(this This)(void delegate(PageRequest request) handler)
    {
        _onRequest = handler;
        return cast(This) this;
    }

    /*
        The app has given the page the whole screen it asked for (fullscreen), or has taken it
        back: false while the page has it is how the user leaves -- Escape, say.
    */
    final void showFullscreen(bool on)
    {
        if (_browser)
            mw_fullscreen(_browser, on);
        if (!on)
            _setFullscreen(false);
    }

    /*
        Whether the page is scrolled as far left, or right, as it goes, as it last said: true for
        both on a page no wider than the view. For a swipe across the touchpad, to go back or
        forward only from the page's edge, as WebKit doesn't say whether a scroll moved the page.
    */
    final bool atLeftEdge() nothrow @nogc { return !_browser || (mw_page_edges(_browser) & MW_EDGE_LEFT) != 0; }
    final bool atRightEdge() nothrow @nogc { return !_browser || (mw_page_edges(_browser) & MW_EDGE_RIGHT) != 0; } /// ditto

    /// Trusts the certificate the last page couldn't be loaded with (certificateErrors), for its
    /// site, for the session, and loads it again.
    final void allowCertificate()
    {
        if (_browser)
            mw_allow_certificate(_browser);
    }

    /*
        Finds `text` on the page, ignoring case and wrapping round, and highlights the matches: the
        same text again goes on to the next, or the one before if `backwards`. Null or empty stops
        looking. findMatches counts them.
    */
    final void find(string text, bool backwards = false)
    {
        _findText = text;
        if (_browser)
            mw_find(_browser, text.length ? toStringz(text) : null, backwards);
        else if (!text.length)
            _setFindMatches(-1);
    }

    /// Opens an absolute URL, such as "https://example.org/".
    final void load(string url)
    {
        if (!url.length)
            throw new Exception("WebView.load needs a URL");
        queue(Navigation.url, url);
    }

    /// Opens HTML supplied by the app. Relative links and resources use baseUrl when given.
    final void loadContent(string html, string baseUrl = null)
    {
        queue(Navigation.html, html, baseUrl);
    }

    /*
        Asks WebKit for a picture of what the page shows, shrunk to at most maxWidth pixels across;
        snapshot has it once it's taken. Before the view's started, there's nothing to take.
    */
    final void takeSnapshot(uint maxWidth = 480)
    {
        _snapshotWidth = max(1, maxWidth);
        if (_browser)
            mw_snapshot(_browser);
    }

    final void goBack() { if (_browser) mw_back(_browser); }
    final void goForward() { if (_browser) mw_forward(_browser); }
    final void reload() { if (_browser) mw_reload(_browser); }
    final void stop()
    {
        _pending = Navigation.none;
        _content = _baseUrl = null;
        if (_browser)
            mw_stop(_browser);
    }

    /// Permanently releases this browser and its session on the UI thread.
    final void close()
    {
        if (_closed)
            return;
        _closed = true;
        stop();
        if (_browser)
        {
            if (webLoop)
                webLoop.unwatch(this);
            auto browser = _browser;
            _browser = null;
            mw_destroy(browser); // turns down what's unanswered
        }
        auto open = _requests.values;
        _requests = null;
        foreach (request; open)
            request.withdraw();
        _held = null;
        _awaiting = false;
        clearFrame();
        setFocusTraversable(false);
        _setLoading(false);
        _setCanGoBack(false);
        _setCanGoForward(false);
    }

protected:
    override bool takesChildren() const nothrow @nogc { return false; }

    override void mounted() nothrow
    {
        _holder = addPaint(tvg_scene_new());
        // The page, kept inside the widget: a frame for a bigger size than it is now, drawn at its
        // own size while the window's being made smaller, is cut off at its edges
        _clip = tvg_shape_new();
        tvg_paint_set_clip(_holder, _clip); // held by the holder, and freed with it
        // Under the page, in its colour: what's beside a frame for a smaller size, while the view's
        // being made bigger, until WebKit catches up. Unseen until it's needed
        _backdrop = tvg_shape_new();
        tvg_paint_set_opacity(_backdrop, 0);
        tvg_scene_add(_holder, _backdrop);
        _serial = 0;
        requestUpdate();
    }

    override void unmounted()
    {
        const goesOn = _runsHidden && _browser;
        if (_browser)
        {
            mw_activity(_browser, false, false);
            letGoOfFrames();
            if (webLoop && !goesOn)
                webLoop.unwatch(this);
        }
        // Going on, it's still watched, and WebKit keeps the size it had
        _watching = goesOn;
        _active = _overPage = false;
        _width = _height = 0;
        if (!goesOn)
            _sentWidth = _sentHeight = 0;
        // The holder goes with the widget's paints, and the picture in it with the holder
        _holder = _picture = _clip = _backdrop = null;
        forgetPictures();
        releaseTexture();
        import core.stdc.stdlib : free;
        free(_repacked);
        _repacked = null;
        _repackedSize = 0;
    }

    override void laidOut(float x, float y, float w, float h) nothrow @nogc
    {
        _left = YGNodeLayoutGetPadding(node, YGEdgeLeft);
        _top = YGNodeLayoutGetPadding(node, YGEdgeTop);
        _innerWidth = max(0.0f, w - _left - YGNodeLayoutGetPadding(node, YGEdgeRight));
        _innerHeight = max(0.0f, h - _top - YGNodeLayoutGetPadding(node, YGEdgeBottom));
        const width = cast(uint) ceil(_innerWidth), height = cast(uint) ceil(_innerHeight);
        // Render the page at display resolution, even if Mayfair supersamples the scene.
        const scale = scene ? min(5.0f, max(0.05f, scene.scale)) : 1.0f;
        if (width != _width || height != _height || scale != _scale)
        {
            _width = width;
            _height = height;
            _scale = scale;
            // To WebKit now, not at the next update a frame from now: the sooner it's asked, the
            // sooner a frame of the new size comes
            if (_browser && _sentWidth && _holder && !_closed && _width && _height)
                sendSize();
            requestUpdate();
        }
    }

    override void update()
    {
        if (!_holder || _closed)
            return;
        sendHeldKey(); // no text came for it
        if (!_browser && shouldBeActive())
        {
            if (!startPlatform())
            {
                _setLoadError("Could not initialize WPE WebKit's platform");
                return;
            }
            if (!begin())
                return;
        }
        if (!_browser)
            return;
        if (!_watching)
        {
            webLoop.watch(this);
            _watching = true;
        }
        describeScreen();

        if (_width && _height && (_width != _sentWidth || _height != _sentHeight || _scale != _sentScale))
        {
            sendSize();
            if (waitingToStart.length)
            {
                auto waiting = waitingToStart;
                waitingToStart = null;
                foreach (view; waiting)
                    view.startHidden();
            }
        }
        _active = shouldBeActive();
        mw_activity(_browser, _active, focused);
        navigate();
        if (_active)
            showFrame(mw_frame(_browser));
        if (_awaiting)
            webLoop.play(); // to say it's shown -- or, not active, that nothing will paint it, so WebKit isn't left waiting
        refreshState();
    }

    override void paint(float x, float y, float w, float h) nothrow @nogc
    {
        catchUp();
        if (_picture)
        {
            /*
                A frame for this size fills it exactly: it was made for the size rounded up to
                whole points, and is fitted to the fraction. One for another size -- the window's
                being resized, and WebKit hasn't caught up -- is drawn at its own size from the top
                left, the background beside or below it, rather than stretched to fit, which
                squashed the page and then jumped as the right frame came.
            */
            const frameScale = _shownScale > 0 ? _shownScale : 1.0f;
            const fits = fabs(_shownWidth / frameScale - _innerWidth) < 1
                      && fabs(_shownHeight / frameScale - _innerHeight) < 1;
            const sx = fits ? _innerWidth / _shownWidth : 1 / frameScale;
            const sy = fits ? _innerHeight / _shownHeight : 1 / frameScale;
            auto transform = Tvg_Matrix(sx, 0, x + _left, 0, sy, y + _top, 0, 0, 1);
            tvg_paint_set_transform(_picture, &transform);
            /*
                And beside one too small, the page's own background, as WebKit would draw it there,
                not the window's behind it: the page looks to reach the edges at once, and only its
                content catches up. White, as a page is unless it says, until it's known.
            */
            if (_backdrop)
            {
                tvg_shape_reset(_backdrop);
                if (!fits)
                {
                    const colour = _pageColour ? _pageColour : 0xffffffff;
                    tvg_shape_append_rect(_backdrop, x + _left, y + _top, _innerWidth, _innerHeight, 0, 0, true);
                    tvg_shape_set_fill_color(_backdrop, (colour >> 16) & 0xff, (colour >> 8) & 0xff,
                                             colour & 0xff, 255);
                }
                tvg_paint_set_opacity(_backdrop, fits ? 0 : 255);
            }
        }
        else if (_backdrop)
            tvg_paint_set_opacity(_backdrop, 0);
        if (_clip)
        {
            tvg_shape_reset(_clip);
            tvg_shape_append_rect(_clip, x + _left, y + _top, _innerWidth, _innerHeight, 0, 0, true);
        }
        if (_awaiting)
            _painted = true; // presented at the end of this frame: the loop tells WebKit next pulse
    }

    override void describeAccessible(ref AccessibleNode node)
    {
        super.describeAccessible(node);
        if (!accessibleText.length)
            node.label(_title);
    }

    override void focusChanged()
    {
        if (_browser)
            mw_activity(_browser, _active, focused);
    }

    /*
        Keys, and while something in the page takes text, what they type: a key that types goes to
        WebKit with its text, the desktop's, once that's come -- after the key, in the same batch of
        events -- so the page has the right character for any layout or script. Text with no key, an
        input method's word or an emoji, goes as an input method's; and what one's composing, to be
        shown in the page.
    */
    override void handleKey(ref KeyEvent event)
    {
        if (!_active || !_browser)
            return;
        if (event.type == KeyEventType.typed)
        {
            if (!acceptsTextInput)
                return;
            const text = toStringz(event.character);
            if (_heldKey)
            {
                mw_key_text(_browser, _heldKey, _heldMods, text);
                _heldKey = 0;
            }
            else
                mw_commit(_browser, text);
            event.consume();
            return;
        }
        if (event.control && event.code == KeyCode.tab)
            return; // Mayfair traverses out of the browser with Ctrl+Tab.
        sendHeldKey(); // a key that typed nothing
        // Ctrl+V, Shift+Insert: what the page pastes is what's on the desktop's clipboard now
        if (event.type == KeyEventType.pressed)
            syncClipboard();
        const code = cast(uint) event.code;
        if (event.type == KeyEventType.pressed && acceptsTextInput && types(code) && !event.control && !event.alt
            && !event.meta)
        {
            // Until its text comes, or this update, if none does
            _heldKey = code;
            _heldMods = modifiers(event);
            requestUpdate();
            event.consume();
            return;
        }
        if (mw_key(_browser, code, event.type == KeyEventType.pressed, modifiers(event)))
            event.consume();
    }

    override void handleInputMethod(ref InputMethodEvent event)
    {
        if (!_browser || !acceptsTextInput)
            return;
        sendHeldKey();
        import std.utf : count;
        const length = cast(uint) count(event.composed);
        mw_preedit(_browser, toStringz(event.composed), event.caret >= 0 ? min(cast(uint) event.caret, length) : length);
        event.consume();
    }

    /// The caret in the page, for the input method's candidate window, once WebKit's said where.
    override bool textInputBox(out float x, out float y, out float w, out float h) nothrow @nogc
    {
        if (_caretWidth <= 0 && _caretHeight <= 0)
            return false;
        x = _left + _caretX;
        y = _top + _caretY;
        w = _caretWidth > 1 ? _caretWidth : 1;
        h = _caretHeight > 1 ? _caretHeight : 1;
        return true;
    }

    override void handleMouse(ref MouseEvent event)
    {
        if (!_browser || !_active)
            return;
        // WebKit takes logical pixels, which are Mayfair's points, and scales them itself
        const x = event.x - _left, y = event.y - _top;
        const inside = inPage(x, y);
        const mods = modifiers(event);
        final switch (event.type)
        {
            case MouseEventType.pressed:
            case MouseEventType.released:
                const down = event.type == MouseEventType.pressed;
                const button = webButton(event.button);
                if ((down && !inside) || button == MW_BUTTON_NONE)
                    return;
                if (down)
                {
                    requestFocus();
                    if (!_browser || !_active)
                        return;
                }
                mw_mouse(_browser, down ? MW_MOUSE_DOWN : MW_MOUSE_UP, button, x, y, mods);
                event.consume();
                break;
            case MouseEventType.dragged:
                mw_mouse(_browser, MW_MOUSE_MOVE, MW_BUTTON_NONE, x, y, mods);
                _overPage = inside;
                event.consume();
                break;
            case MouseEventType.entered:
            case MouseEventType.moved:
            case MouseEventType.exited:
                const over = inside && event.type != MouseEventType.exited;
                if (over || _overPage)
                    mw_mouse(_browser, over ? MW_MOUSE_MOVE : MW_MOUSE_LEAVE, MW_BUTTON_NONE, x, y, mods);
                _overPage = over;
                if (over)
                    event.consume();
                break;
            case MouseEventType.clicked:
                if (inside && event.button <= MouseButton.secondary)
                    event.consume();
                break;
            case MouseEventType.dragDetected:
                break;
        }
    }

    override void handleScroll(ref ScrollEvent event)
    {
        if (!_browser || !_active)
            return;
        const x = event.x - _left, y = event.y - _top;
        if (event.fingersLifted)
        {
            // WebKit glides on from here itself, as it does in a browser on Wayland
            if (_touchpadScrolling)
                mw_scroll(_browser, MW_SCROLL_STOP, _lastScrollX, _lastScrollY, 0, 0, modifiers(event));
            _touchpadScrolling = false;
            event.consume();
            return;
        }
        if (!inPage(x, y))
            return;
        if (event.device == ScrollDevice.wheel)
        {
            // In notches, which WebKit turns into lines as a browser does
            mw_scroll(_browser, MW_SCROLL_WHEEL, x, y, event.deltaX / Theme.scroll_step,
                      event.deltaY / Theme.scroll_step, modifiers(event));
        }
        else
        {
            // Following the fingers, point for point
            mw_scroll(_browser, MW_SCROLL_TOUCHPAD, x, y, event.deltaX, event.deltaY, modifiers(event));
            _touchpadScrolling = true;
            _lastScrollX = x;
            _lastScrollY = y;
        }
        event.consume();
    }

private:
    enum Navigation { none, url, html }
    Navigation _pending;
    string _content, _baseUrl;
    bool _closed, _active, _overPage, _watching, _touchpadScrolling, _ephemeral;
    void delegate(string url, bool background) _onNewWindow;
    void delegate(WebView view, string url) _onOpenView;
    void delegate() _onCloseRequested;
    void delegate(PageRequest request) _onRequest;
    PageRequest[uint] _requests; // taken and not yet answered, by id
    bool _closeAsked;
    string _findText;
    float _lastScrollX = 0, _lastScrollY = 0;
    MWView* _browser;
    Tvg_Paint _holder, _picture, _clip;
    string _cursorName;
    ulong _serial;
    float _left = 0, _top = 0, _innerWidth = 0, _innerHeight = 0;
    Tvg_Paint _backdrop;  // in the holder, under the picture: the page's colour beside a frame too small
    uint _missed;         // resized frames WebKit didn't have ready in time, in a row: see catchUp()
    bool _cannotCatchUp;  // frames can't be shown from paint(): see presentNow()
    uint _pageColour;     // the page's background, 0xAARRGGBB; 0 until it's known
    float _scale = 1, _sentScale = 1, _shownScale = 1;
    uint _iconSerial, _snapshotSerial, _snapshotWidth = 480;
    uint _width, _height, _sentWidth, _sentHeight, _shownWidth, _shownHeight;

    // A frame handed over and not yet said to be on the screen: see WebLoop
    bool _awaiting, _painted;
    uint _heldKey, _heldMods; // a key that types, until its text comes
    int _caretX, _caretY, _caretWidth, _caretHeight; // in the page, as WebKit last said

    // The key held for its text, without it
    void sendHeldKey()
    {
        if (!_heldKey)
            return;
        if (_browser)
            mw_key(_browser, _heldKey, true, _heldMods);
        _heldKey = 0;
    }

    // Whether a key types: a character's, not an editing key's or a modifier's
    static bool types(uint code) nothrow @nogc
    {
        return code >= 0x20 && code <= 0x10ffff && code != 0x7f;
    }
    MonoTime _handedOver;
    // Frames WebKit drew into that are shown no longer, by mw_frame_shown's ticket, waiting for the
    // GPU work that may still read them: handed back once WebLoop's generation is done
    struct Held { ulong ticket, generation; }
    Held[] _held;

    // The pictures of WebKit's GPU buffers, which it draws into in turn: one each, kept, so showing
    // the next is only swapping which is in the holder
    struct TexturePicture { WGPUTexture texture; Tvg_Paint picture; uint width, height; }
    enum maxPictures = 6;
    TexturePicture[maxPictures] _pictures;

    // On the WebGPU renderer without zero copy: one texture, shared memory frames copied into it
    WGPUTexture _texture;
    WGPUDevice _textureDevice;
    Tvg_Paint _texturePicture;
    // A frame's rows, without the padding ThorVG's raw pictures can't skip: malloc's, so a frame
    // can be copied while painting (see presentNow()), and freed once it's out of the window
    ubyte* _repacked;
    size_t _repackedSize;

    void queue(Navigation kind, string content, string baseUrl = null)
    {
        if (_closed)
            throw new Exception("This WebView is closed");
        _pending = kind;
        _content = content;
        _baseUrl = baseUrl;
        if (!_browser && !_holder && _runsHidden)
        {
            // Out of the window: started now if a view in one has started WebKit, or once one has
            if (webLoop && webLoop.lastWidth)
                startHidden();
            else
                waitingToStart ~= this;
        }
        if (_browser)
            navigate();
        requestUpdate();
    }

    /*
        Resized, the view waits for WebKit's frame of its new size, and draws that, rather than the
        last one at its old size: so the page keeps up with the window as it's dragged bigger or
        smaller, or a sidebar sliding beside it, every frame, as it does in a browser drawing its
        pages itself. WebKit's ticked to start on it as soon as it's told the size (see
        mw_viewport()), so for most pages the wait is a few milliseconds.

        A page that takes longer than catchUpLimit isn't waited for past it: the frame it has is
        shown as it is, and after missing it a few times running, while it's being resized, isn't
        waited for at all until it catches up. Then the page lags behind the resize, as it would
        without waiting, but nothing else in the window does.
    */
    enum catchUpLimit = 34.msecs;  // two frames at 60 Hz
    enum catchUpMisses = 3;        // missed in a row before it's not waited for

    void catchUp() nothrow @nogc
    {
        if (!_browser || !_active || _closed || !_holder || !_width || !_height || _cannotCatchUp
            || _width != _sentWidth || _height != _sentHeight || _scale != _sentScale)
            return;
        if (frameFits(mw_frame(_browser)))
        {
            _missed = 0;
            if (mw_frame(_browser).serial != _serial)
                presentNow(mw_frame(_browser));
            return;
        }
        if (_missed >= catchUpMisses)
            return; // not waited for until it's caught up by itself
        const deadline = MonoTime.currTime + catchUpLimit;
        for (;;)
        {
            const left = deadline - MonoTime.currTime;
            if (left <= Duration.zero)
                break;
            // A few milliseconds at a time, handing back the buffers the GPU's done with between,
            // so WebKit has one to draw into
            const slice = left < 4.msecs ? left : 4.msecs;
            mw_wait_for_frame(_browser, cast(uint) slice.total!"usecs");
            if (webLoop.device)
                wgpuDevicePoll(webLoop.device, false, null);
            handBack(atomicLoad(finishedGeneration));
            if (frameFits(mw_frame(_browser)))
                break;
        }
        auto frame = mw_frame(_browser);
        _missed = frameFits(frame) ? 0 : _missed + 1;
        if (frame.serial != _serial)
            presentNow(frame); // the right size, or the nearest WebKit got to it
    }

    // Whether `frame` was drawn for the size the view is now
    bool frameFits(in MWFrame frame) const nothrow @nogc
    {
        if (!frame.width || !frame.height)
            return false;
        const frameScale = _scale > 0 ? _scale : 1.0f;
        return fabs(frame.width / frameScale - _innerWidth) < 1 && fabs(frame.height / frameScale - _innerHeight) < 1;
    }

    /*
        showFrame() as paint() can do it. One that can't be shown -- a texture the renderer can't
        take, say -- is left for update(), and this view isn't waited for again.
    */
    void presentNow(MWFrame frame) nothrow @nogc
    {
        if (!frame.texture && !frame.pixels)
            return;
        bool shown;
        if (frame.texture)
            shown = showTexture(cast(WGPUTexture) frame.texture, frame.width, frame.height);
        else
        {
            version (LittleEndian)
                shown = uploadFrame(frame, frame.serial == _serial + 1);
            if (!shown)
                shown = copyFrame(frame);
            mw_frame_copied(_browser); // copied, so WebKit can draw into that memory again
        }
        if (!shown)
        {
            _cannotCatchUp = true;
            return;
        }
        _serial = frame.serial;
        _awaiting = true;
        _painted = true; // it's being painted now
        _handedOver = MonoTime.currTime;
        requestUpdate(); // where the loop that says it's shown can be started
    }

    /// Tells WebKit the size the view is now.
    void sendSize() nothrow @nogc
    {
        mw_viewport(_browser, _width, _height, _scale);
        webLoop.lastWidth = _width;
        webLoop.lastHeight = _height;
        webLoop.lastScale = _scale;
        _sentWidth = _width;
        _sentHeight = _height;
        _sentScale = _scale;
    }

    // Views out of a window with somewhere to go, waiting for a view in one to start WebKit
    static WebView[] waitingToStart;

    /// Starts a view that's out of the window, at the size the last view in one was.
    void startHidden()
    {
        if (_browser || _holder || _closed || !begin())
            return;
        mw_viewport(_browser, webLoop.lastWidth, webLoop.lastHeight, webLoop.lastScale);
        _sentWidth = webLoop.lastWidth;
        _sentHeight = webLoop.lastHeight;
        _sentScale = webLoop.lastScale;
        webLoop.watch(this);
        _watching = true;
        navigate();
    }

    /// Makes WebKit's view, once the platform's started.
    bool begin()
    {
        _browser = mw_create(_ephemeral);
        if (!_browser)
        {
            _setLoadError("Could not create a WPE WebKit view");
            return false;
        }
        if (_zoom != 1)
            mw_zoom(_browser, _zoom);
        _iconSerial = _snapshotSerial = 0; // a new view's counts start again
        return true;
    }

    /// A view the page `opener` opened, WebKit's already: watched from now on, out of a window or in.
    this(MWView* opened, WebView opener)
    {
        this();
        _browser = opened;
        _ephemeral = opener._ephemeral;
        _runsHidden = opener._runsHidden;
        if (webLoop.lastWidth)
        {
            mw_viewport(_browser, webLoop.lastWidth, webLoop.lastHeight, webLoop.lastScale);
            _sentWidth = webLoop.lastWidth;
            _sentHeight = webLoop.lastHeight;
            _sentScale = webLoop.lastScale;
        }
        webLoop.watch(this);
        _watching = true;
    }

    void navigate()
    {
        final switch (_pending)
        {
            case Navigation.none: return;
            case Navigation.url:
                mw_load(_browser, toStringz(_content));
                break;
            case Navigation.html:
                mw_load_html(_browser, toStringz(_content), _baseUrl.length ? toStringz(_baseUrl) : null);
                break;
        }
        _pending = Navigation.none;
        _content = _baseUrl = null;
    }

    /// Sets up WebKit's platform with the device this window draws with, once, for every view.
    bool startPlatform()
    {
        if (webLoop)
            return true;
        WGPUInstance instance;
        WGPUAdapter adapter;
        WGPUDevice device;
        WGPUQueue gpuQueue;
        const gpu = scene && sharedDevice(scene.renderer, instance, adapter, device, gpuQueue);
        if (!mw_init(gpu ? cast(void*) device : null))
            return false;
        webLoop = new WebLoop(gpu ? device : null, gpu ? gpuQueue : null);
        return true;
    }

    /// Tells WebKit about the display the window's on, for requestAnimationFrame and media queries.
    void describeScreen() nothrow @nogc
    {
        if (!scene || !scene.nativeWindow)
            return;
        const mode = SDL_GetCurrentDisplayMode(SDL_GetDisplayForWindow(cast(SDL_Window*) scene.nativeWindow));
        if (!mode)
            return;
        const refresh = mode.refresh_rate > 0 ? cast(int) lround(mode.refresh_rate * 1000) : 0;
        if (webLoop.screen(mode.w, mode.h, _scale, refresh))
            mw_screen(mode.w, mode.h, _scale, refresh);
    }

    bool shouldBeActive() nothrow @nogc
    {
        if (!_holder || !_width || !_height)
            return false;
        for (Widget widget = this; widget; widget = widget.parent)
            if (!widget.visible)
                return false;
        return true;
    }

    bool inPage(float x, float y) const nothrow @nogc
    {
        return x >= 0 && x < _innerWidth && y >= 0 && y < _innerHeight;
    }

    /// Puts `picture` in the holder in place of what was there. The holder takes a reference.
    void swapPicture(Tvg_Paint picture, uint width, uint height) nothrow @nogc
    {
        // The same one drawn into again is redrawn as any frame is: invalidate(), then paint()'s
        // transform marks it changed
        if (_picture !is picture)
        {
            if (_picture)
                tvg_scene_remove(_holder, _picture);
            _picture = picture;
            tvg_scene_add(_holder, picture);
        }
        _shownWidth = width;
        _shownHeight = height;
        _shownScale = _sentScale; // the scale WebKit was last asked to draw at: this frame's
    }

    void clearFrame() nothrow @nogc
    {
        if (_picture && _holder)
        {
            tvg_scene_remove(_holder, _picture);
            invalidate();
        }
        _picture = null;
        forgetPictures();
        releaseTexture();
    }

    void forgetPictures() nothrow @nogc
    {
        foreach (ref cached; _pictures)
            if (cached.picture)
            {
                tvg_paint_unref(cached.picture, true);
                wgpuTextureRelease(cached.texture);
                cached = TexturePicture.init;
            }
    }

    void releaseTexture() nothrow @nogc
    {
        if (_texturePicture)
            tvg_paint_unref(_texturePicture, true);
        if (_texture)
            wgpuTextureRelease(_texture);
        _texturePicture = null;
        _texture = null;
        _textureDevice = null;
    }

    void showFrame(MWFrame frame)
    {
        if (_serial == frame.serial || (!frame.texture && !frame.pixels))
            return;
        const consecutive = frame.serial == _serial + 1;
        bool shown;
        if (frame.texture)
            shown = showTexture(cast(WGPUTexture) frame.texture, frame.width, frame.height);
        else
        {
            version (LittleEndian)
                shown = uploadFrame(frame, consecutive);
            if (!shown)
                shown = copyFrame(frame);
            // Copied, so WebKit can draw into that memory again straight away
            mw_frame_copied(_browser);
        }
        _serial = frame.serial;
        if (!shown)
        {
            // Nothing to show it with: said to be shown regardless, or WebKit would wait for good
            _awaiting = true;
            _painted = true;
            webLoop.play();
            return;
        }
        _awaiting = true;
        _painted = false;
        _handedOver = MonoTime.currTime;
        webLoop.play();
        invalidate();
    }

    /// Shows one of WebKit's GPU buffers, as it is: no copy.
    bool showTexture(WGPUTexture texture, uint width, uint height) nothrow @nogc
    {
        size_t slot = maxPictures;
        foreach (i, ref cached; _pictures)
            if (cached.texture is texture && cached.width == width && cached.height == height)
                slot = i;
        if (slot == maxPictures)
        {
            // A buffer not seen before: in place of one not in the holder, a stale size's first
            foreach (i, ref cached; _pictures)
                if (!cached.picture)
                {
                    slot = i;
                    break;
                }
            if (slot == maxPictures)
                foreach (i, ref cached; _pictures)
                    if (cached.picture !is _picture && (slot == maxPictures
                        || (cached.width != width || cached.height != height)))
                        slot = i;
            if (slot == maxPictures)
                return false;

            auto picture = tvg_picture_new();
            if (tvg_picture_load_texture(picture, cast(void*) texture, width, height,
                                         TVG_COLORSPACE_ARGB8888) != TVG_RESULT_SUCCESS)
            {
                tvg_paint_rel(picture);
                return false;
            }
            releaseTexture(); // from shared memory frames before this one
            if (_pictures[slot].picture)
            {
                tvg_paint_unref(_pictures[slot].picture, true);
                wgpuTextureRelease(_pictures[slot].texture);
            }
            // WebKit lets go of its buffer when it likes: the picture keeps the texture it draws
            wgpuTextureAddRef(texture);
            tvg_paint_ref(picture);
            _pictures[slot] = TexturePicture(texture, picture, width, height);
        }
        swapPicture(_pictures[slot].picture, width, height);
        return true;
    }

    /// Copies what changed of a shared memory frame into a texture on the WebGPU renderer's device.
    bool uploadFrame(MWFrame frame, bool consecutive) nothrow @nogc
    {
        WGPUInstance instance;
        WGPUAdapter adapter;
        WGPUDevice device;
        WGPUQueue gpuQueue;
        if (!scene || !sharedDevice(scene.renderer, instance, adapter, device, gpuQueue))
            return false;

        // The damage is what changed since the frame before, which only the texture holds if it
        // was given that frame, the same size
        bool whole = !consecutive;
        if (!_texture || _textureDevice != device || _shownWidth != frame.width || _shownHeight != frame.height
            || _picture !is _texturePicture)
        {
            WGPULimits limits;
            if (wgpuDeviceGetLimits(device, &limits) != WGPUStatus_Success
                || frame.width > limits.maxTextureDimension2D || frame.height > limits.maxTextureDimension2D)
                return false;
            if (!_texture || _textureDevice != device || _shownWidth != frame.width || _shownHeight != frame.height)
            {
                WGPUTextureDescriptor descriptor;
                descriptor.usage = WGPUTextureUsage_CopyDst | WGPUTextureUsage_TextureBinding;
                descriptor.dimension = WGPUTextureDimension_2D;
                descriptor.size = WGPUExtent3D(frame.width, frame.height, 1);
                descriptor.format = WGPUTextureFormat_BGRA8Unorm;
                descriptor.mipLevelCount = 1;
                descriptor.sampleCount = 1;
                auto texture = wgpuDeviceCreateTexture(device, &descriptor);
                if (!texture)
                    return false;

                auto picture = tvg_picture_new();
                if (tvg_picture_load_texture(picture, cast(void*) texture, frame.width, frame.height,
                                             TVG_COLORSPACE_ARGB8888) != TVG_RESULT_SUCCESS)
                {
                    tvg_paint_rel(picture);
                    wgpuTextureRelease(texture);
                    return false;
                }
                if (_picture)
                    tvg_scene_remove(_holder, _picture);
                _picture = null;
                forgetPictures();
                releaseTexture();
                tvg_paint_ref(picture);
                _texture = texture;
                _texturePicture = picture;
                _textureDevice = device;
            }
            swapPicture(_texturePicture, frame.width, frame.height);
            whole = true;
        }
        else
            swapPicture(_texturePicture, frame.width, frame.height);

        uint x = 0, y = 0, w = frame.width, h = frame.height;
        if (!whole)
        {
            x = min(frame.damage_x, frame.width);
            y = min(frame.damage_y, frame.height);
            w = min(frame.damage_width, frame.width - x);
            h = min(frame.damage_height, frame.height - y);
            if (!w || !h)
                return true;
        }
        WGPUTexelCopyTextureInfo target;
        target.texture = _texture;
        target.origin = WGPUOrigin3D(x, y, 0);
        target.aspect = WGPUTextureAspect_All;
        WGPUTexelCopyBufferLayout layout;
        layout.bytesPerRow = frame.stride;
        layout.rowsPerImage = h;
        auto size = WGPUExtent3D(w, h, 1);
        const first = cast(const(ubyte)*) frame.pixels + cast(size_t) y * frame.stride + cast(size_t) x * 4;
        wgpuQueueWriteTexture(gpuQueue, &target, first, cast(size_t) (h - 1) * frame.stride + cast(size_t) w * 4,
                              &layout, &size);
        return true;
    }

    /// Copies a shared memory frame into a picture of ThorVG's own, for the other renderers.
    bool copyFrame(MWFrame frame) nothrow @nogc
    {
        import core.stdc.stdlib : realloc;
        import core.stdc.string : memcpy;
        const(void)* pixels = frame.pixels;
        const row = cast(size_t) frame.width * 4;
        if (frame.stride != row)
        {
            const size = row * frame.height;
            if (size > _repackedSize)
            {
                auto grown = cast(ubyte*) realloc(_repacked, size);
                if (!grown)
                    return false;
                _repacked = grown;
                _repackedSize = size;
            }
            foreach (r; 0 .. frame.height)
                memcpy(_repacked + r * row, cast(const(ubyte)*) frame.pixels + r * frame.stride, row);
            pixels = _repacked;
        }
        auto picture = tvg_picture_new();
        if (tvg_picture_load_raw(picture, cast(uint*) pixels, frame.width, frame.height,
                                 TVG_COLORSPACE_ARGB8888, true) != TVG_RESULT_SUCCESS)
        {
            tvg_paint_rel(picture);
            return false;
        }
        if (_picture)
            tvg_scene_remove(_holder, _picture);
        _picture = null;
        forgetPictures();
        releaseTexture();
        swapPicture(picture, frame.width, frame.height);
        return true;
    }

    /*
        Called by WebLoop every pulse. The frame painted last time round has been presented since:
        WebKit is told, and starts on the next one. Unshown for too long -- the window's hidden, say,
        and nothing's drawn -- it's told all the same, as a compositor tells a hidden window.
    */
    bool acknowledge(MonoTime now, ulong generation) nothrow
    {
        if (!_browser || !_awaiting)
            return false;
        if (!_painted && _active && now - _handedOver < 100.msecs)
            return false;
        _awaiting = _painted = false;
        const ticket = mw_frame_shown(_browser);
        if (_held.length && _held[$ - 1].ticket == ticket)
            _held[$ - 1].generation = generation;
        else
            _held ~= Held(ticket, generation);
        return true;
    }

    /// Hands back the buffers the GPU has finished with: those shown before `finished` was submitted.
    void handBack(ulong finished) nothrow @nogc
    {
        size_t done;
        while (done < _held.length && _held[done].generation <= finished)
            done++;
        if (!done)
            return;
        mw_frame_done(_browser, _held[done - 1].ticket);
        _held = _held[done .. $];
    }

    bool holding() const nothrow @nogc
    {
        return _awaiting || _held.length;
    }

    /// Leaving the window: whatever's shown is done with, once the GPU is.
    void letGoOfFrames()
    {
        if (_awaiting)
        {
            _awaiting = _painted = false;
            mw_frame_shown(_browser);
        }
        if (webLoop)
            webLoop.finishGpuWork();
        _held = null;
        mw_frame_done(_browser, ulong.max);
    }

    void checkForChanges()
    {
        const state = mw_state(_browser);
        if (shouldBeActive() != _active || (_active && mw_frame(_browser).serial != _serial)
            || _location != fromStringz(state.uri) || _title != fromStringz(state.title)
            || _loadError != fromStringz(state.error) || _loading != state.loading
            || _progress != state.progress || _canGoBack != state.can_go_back
            || _canGoForward != state.can_go_forward || _cursorName != fromStringz(state.cursor)
            || _findMatches != state.find_matches || _iconSerial != state.icon_serial
            || _snapshotSerial != state.snapshot_serial || _fullscreen != state.fullscreen
            || _certificateErrors != state.certificate_errors)
        {
            // Out of the window, nothing would update it: what's changed is said now
            if (_holder)
                requestUpdate();
            else
                refreshState();
        }
        if (_closed)
            return;
        // The links the page asked to open in a new window: the app's, after this pump
        bool background;
        while (auto uri = mw_take_new_window(_browser, &background))
        {
            const url = fromStringz(uri).idup;
            const behind = background;
            mw_free(uri);
            if (auto handler = _onNewWindow)
                Platform.runLater({ if (!_closed) handler(url, behind); });
        }
        takeOpenedViews();
        takeRequests();
        if (state.close_requested && !_closeAsked)
        {
            _closeAsked = true;
            if (auto handler = _onCloseRequested)
                Platform.runLater({ if (!_closed) handler(); });
        }
    }

    /// The views the page opened: the app's, after this pump.
    void takeOpenedViews()
    {
        char* uri;
        while (auto opened = mw_take_opened(_browser, &uri))
        {
            const url = uri ? fromStringz(uri).idup : null;
            if (uri)
                mw_free(uri);
            auto view = new WebView(opened, this);
            if (auto handler = _onOpenView)
                Platform.runLater({ if (_closed) view.close(); else handler(view, url); });
            else
            {
                view.close();
                if (auto handler = _onNewWindow)
                    if (url.length)
                        Platform.runLater({ if (!_closed) handler(url, false); });
            }
        }
    }

    /// What the page asks: the app's, after this pump, or turned down if there's no one to ask.
    void takeRequests()
    {
        MWRequest taken;
        while (_browser && mw_take_request(_browser, &taken))
        {
            if (taken.kind == MW_REQUEST_WITHDRAWN)
            {
                if (auto request = taken.withdrawn in _requests)
                {
                    auto gone = *request;
                    _requests.remove(taken.withdrawn);
                    gone.withdraw();
                }
                continue;
            }
            auto request = new PageRequest(this, taken);
            _requests[taken.id] = request;
            if (auto handler = _onRequest)
                Platform.runLater({ if (!_closed && request.waiting) handler(request); });
            else
                request.decline();
        }
    }

    /// The request's answered: WebKit's told.
    void answer(PageRequest request, bool ok, uint index, string text, string text2)
    {
        if (!(request.id in _requests))
            return;
        _requests.remove(request.id);
        if (!_browser)
            return;
        if (request.kind == PageRequest.Kind.menu && ok)
            syncClipboard(); // its Paste pastes what's there now
        mw_answer(_browser, request.id, ok, index, text.length ? toStringz(text) : null,
                  text2.length ? toStringz(text2) : null);
        // Its answer may well change what's shown: a <select>'s choice, a page left
        if (webLoop)
            webLoop.notifier.signal();
    }

    void refreshState()
    {
        // Text input on while something in the page takes text: the input method's, then, and typed text
        const typing = mw_text_input(_browser);
        if (typing.on != acceptsTextInput)
        {
            if (!typing.on)
                sendHeldKey();
            setAcceptsTextInput(typing.on);
        }
        _caretX = typing.x;
        _caretY = typing.y;
        _caretWidth = typing.width;
        _caretHeight = typing.height;

        const state = mw_state(_browser);
        const currentLocation = fromStringz(state.uri);
        const currentTitle = fromStringz(state.title);
        const currentError = fromStringz(state.error);
        const currentCursor = fromStringz(state.cursor);
        if (_cursorName != currentCursor)
        {
            _cursorName = currentCursor.idup;
            setCursor(cursorFor(_cursorName));
        }
        // A property listener can navigate or close the view. Copy changed strings before
        // notifying any listener, since WebKit owns the strings returned by mw_state.
        const nextLocation = _location == currentLocation ? _location : currentLocation.idup;
        const nextTitle = _title == currentTitle ? _title : currentTitle.idup;
        const nextError = _loadError == currentError ? _loadError : currentError.idup;
        _setLocation(nextLocation);
        if (!_closed) _setTitle(nextTitle);
        if (!_closed) _setCertificateErrors(state.certificate_errors);
        if (!_closed) _setLoadError(nextError);
        if (!_closed) _setFullscreen(state.fullscreen);
        if (!_closed) _pageColour = state.page_colour; // only drawn when it's needed: paint() reads it
        if (!_closed) _setProgress(state.progress);
        if (!_closed) _setCanGoBack(state.can_go_back);
        if (!_closed) _setCanGoForward(state.can_go_forward);
        if (!_closed) _setLoading(state.loading);
        if (!_closed) _setFindMatches(_findText.length ? state.find_matches : -1);
        if (!_closed && _iconSerial != state.icon_serial)
        {
            _iconSerial = state.icon_serial;
            _setIcon(webImage(mw_icon(_browser)));
        }
        if (!_closed && _snapshotSerial != state.snapshot_serial)
        {
            _snapshotSerial = state.snapshot_serial;
            _setSnapshot(webImage(mw_snapshot_image(_browser), _snapshotWidth));
        }
    }

    /*
        WebKit's premultiplied BGRA, as an image of straight RGBA, at most maxWidth pixels across:
        each pixel of a smaller one is the average of the box of them it covers.
    */
    static Image webImage(MWIcon image, uint maxWidth = uint.max)
    {
        if (!image.pixels || !image.width || !image.height || image.stride < image.width * 4)
            return null;
        const w = min(image.width, max(1, maxWidth));
        const h = max(1, cast(uint) (cast(ulong) image.height * w / image.width));
        auto rgba = new ubyte[w * h * 4];
        foreach (y; 0 .. h)
        {
            const y0 = cast(uint) (cast(ulong) y * image.height / h);
            const y1 = max(y0 + 1, cast(uint) (cast(ulong) (y + 1) * image.height / h));
            foreach (x; 0 .. w)
            {
                const x0 = cast(uint) (cast(ulong) x * image.width / w);
                const x1 = max(x0 + 1, cast(uint) (cast(ulong) (x + 1) * image.width / w));
                uint b, g, r, a;
                foreach (sy; y0 .. y1)
                {
                    const row = cast(const(ubyte)*) image.pixels + cast(size_t) sy * image.stride;
                    foreach (sx; x0 .. x1)
                    {
                        const p = row + sx * 4;
                        b += p[0];
                        g += p[1];
                        r += p[2];
                        a += p[3];
                    }
                }
                const n = (y1 - y0) * (x1 - x0);
                const alpha = (a + n / 2) / n;
                ubyte unmultiply(uint c)
                {
                    return alpha ? cast(ubyte) min(255, ((c + n / 2) / n * 255 + alpha / 2) / alpha) : 0;
                }
                auto q = rgba.ptr + (y * w + x) * 4;
                q[0] = unmultiply(r);
                q[1] = unmultiply(g);
                q[2] = unmultiply(b);
                q[3] = cast(ubyte) alpha;
            }
        }
        return Image.fromPixels(w, h, rgba);
    }
}

/// The pointer shape for a CSS cursor name, as WebKit gives it, among the shapes Mayfair has.
private Cursor cursorFor(const(char)[] name) pure nothrow @nogc
{
    switch (name)
    {
        case "pointer":
            return Cursor.hand;
        case "text": case "vertical-text":
            return Cursor.text;
        case "crosshair": case "cell":
            return Cursor.crosshair;
        case "wait": case "progress":
            return Cursor.wait;
        case "move": case "all-scroll": case "grab": case "grabbing":
            return Cursor.move;
        case "not-allowed": case "no-drop":
            return Cursor.notAllowed;
        case "ew-resize": case "col-resize": case "e-resize": case "w-resize":
            return Cursor.resizeHorizontal;
        case "ns-resize": case "row-resize": case "n-resize": case "s-resize":
            return Cursor.resizeVertical;
        default:
            return Cursor.default_;
    }
}

private MWButton webButton(MouseButton button) nothrow @nogc
{
    switch (button)
    {
        case MouseButton.primary: return MW_BUTTON_PRIMARY;
        case MouseButton.secondary: return MW_BUTTON_SECONDARY;
        case MouseButton.middle: return MW_BUTTON_MIDDLE;
        default: return MW_BUTTON_NONE;
    }
}

private uint modifiers(E)(ref E event) nothrow @nogc
{
    return (event.control ? MW_CONTROL : 0) | (event.shift ? MW_SHIFT : 0)
         | (event.alt ? MW_ALT : 0) | (event.meta ? MW_META : 0);
}

private WebLoop webLoop;

// What pages copied, as web.c last said (mw_clipboard_serial), and the desktop's clipboard, as
// Mayfair's did (Clipboard.changes): uint.max, so what's there to start with is told
private uint pageClipboard, desktopClipboard = uint.max;

/*
    What a page copied goes on the desktop's clipboard, in every format it's in; something else put
    on that -- by another app, or this one -- is what pages paste from then on, read when they do.
*/
private void syncClipboard()
{
    if (!webLoop)
        return;
    const copied = mw_clipboard_serial();
    if (copied != pageClipboard)
    {
        pageClipboard = copied;
        auto content = new ClipboardContent;
        bool any;
        for (auto formats = mw_clipboard_formats(); formats && *formats; ++formats)
        {
            const(void)* data;
            size_t size;
            if (mw_clipboard_get(*formats, &data, &size))
            {
                content.put(DataFormat(fromStringz(*formats).idup), (cast(const(ubyte)*) data)[0 .. size].dup);
                any = true;
            }
        }
        if (any)
            Clipboard.content(content);
    }
    const changes = Clipboard.changes;
    if (changes != desktopClipboard)
    {
        desktopClipboard = changes;
        const(char)*[] formats;
        foreach (format; Clipboard.formats())
            formats ~= toStringz(format.mediaType);
        formats ~= null;
        mw_clipboard_external(formats.ptr);
    }
}

private alias ClipboardReader = extern (C) void function(const(char)*, void*, void*) nothrow @nogc;

/// web.c asking for what's on the desktop's clipboard as `format`, for a page pasting it.
private extern (C) void mayfairWebReadClipboard(const(char)* format, void* sink, void*) nothrow
{
    try
    {
        const data = Clipboard.get(DataFormat(fromStringz(format).idup));
        if (data.length)
            mw_clipboard_put(sink, data.ptr, data.length);
    }
    catch (Exception) {}
}

/// The GPU work submitted before each generation, done: written by wgpu-native's callback.
private shared ulong finishedGeneration;

private extern (C) void mayfairWebGpuDone(WGPUQueueWorkDoneStatus status, WGPUStringView, void* generation,
                                          void*) nothrow @nogc
{
    // A lost device counts as done: nothing will read the buffers again
    const g = cast(ulong) cast(size_t) generation;
    if (g > atomicLoad(finishedGeneration))
        atomicStore(finishedGeneration, g);
}

/// Has the web loop pump: called on a thread of WebKit's platform glue, or on the UI thread.
private extern (C) void mayfairWebWake(void* notifier) nothrow @nogc
{
    (cast(Notifier) notifier).signal();
}

/*
    Drives every WebView. GLib's work for the UI thread -- WebKit's messages from its web and GPU
    processes, its timers -- is waited for on a thread of web.c's, which signals the Notifier;
    nothing polls. While a frame is on its way to the screen, the animation runs a pulse a frame to
    tell WebKit once it's there, and to hand back the buffers the GPU has stopped reading.
*/
private final class WebLoop : Animation
{
    WebView[] mountedViews;
    Notifier notifier;
    WGPUDevice device;
    WGPUQueue queue;
    ulong generation;
    // The size the last view in a window was given: one started out of a window gets it
    uint lastWidth, lastHeight;
    float lastScale = 1;
    int screenWidth, screenHeight, screenRefresh;
    float screenScale = 0;

    this(WGPUDevice device, WGPUQueue queue)
    {
        this.device = device;
        this.queue = queue;
        cycleDuration(1.msecs);
        cycleCount(Animation.indefinite);
        notifier = new Notifier(&pump);
        // web.c holds the Notifier by a pointer the collector can't see: rooted for the program's life
        GC.addRoot(cast(void*) notifier);
        mw_set_wake(&mayfairWebWake, cast(void*) notifier);
        // It allocates, which ImportC's type for it says it doesn't: it's only called from mw_pump(),
        // on the UI thread, where the collector may run
        mw_set_clipboard_reader(cast(ClipboardReader) &mayfairWebReadClipboard, null);
        notifier.signal();
    }

    void watch(WebView view)
    {
        mountedViews ~= view;
        notifier.signal();
    }

    void unwatch(WebView view) nothrow @nogc
    {
        foreach (i, mounted; mountedViews)
        {
            if (mounted is view)
            {
                mountedViews[i] = mountedViews[$ - 1];
                mountedViews[$ - 1] = null;
                mountedViews = mountedViews[0 .. $ - 1];
                return;
            }
        }
    }

    /// Whether the screen's changed since it was last described to WebKit.
    bool screen(int width, int height, float scale, int refresh) nothrow @nogc
    {
        if (width == screenWidth && height == screenHeight && scale == screenScale && refresh == screenRefresh)
            return false;
        screenWidth = width;
        screenHeight = height;
        screenScale = scale;
        screenRefresh = refresh;
        return true;
    }

    /// Waits for everything submitted to the GPU so far.
    void finishGpuWork() nothrow @nogc
    {
        if (device)
            wgpuDevicePoll(device, true, null);
    }

    /// What WebKit has for the UI thread, then which views have something new to show.
    void pump()
    {
        mw_pump();
        WebDownloads.check();
        WebContentBlocking.check();
        WebPasswords.check();
        syncClipboard();
        // By index: an update a check asks for can't run now, but a listener can close a view
        for (size_t i = 0; i < mountedViews.length; i++)
            mountedViews[i].checkForChanges();
    }

    override void step(double fraction)
    {
        const now = MonoTime.currTime;
        bool shown;
        foreach (view; mountedViews)
            shown |= view.acknowledge(now, generation + 1);
        if (shown)
        {
            generation++;
            if (device)
            {
                // Done once everything submitted so far is: the frames that read the old buffers too
                WGPUQueueWorkDoneCallbackInfo done;
                done.mode = WGPUCallbackMode_AllowProcessEvents;
                done.callback = &mayfairWebGpuDone;
                done.userdata1 = cast(void*) cast(size_t) generation;
                wgpuQueueOnSubmittedWorkDone(queue, done);
            }
            else
                atomicStore(finishedGeneration, generation); // drawn on the CPU: nothing's in flight
        }
        if (device)
            wgpuDevicePoll(device, false, null);
        const finished = atomicLoad(finishedGeneration);
        bool holding;
        foreach (view; mountedViews)
        {
            view.handBack(finished);
            holding |= view.holding();
        }
        if (!holding)
            stop();
    }
}

/*
    Something a page asks of the app, as WebView.onRequest gives it: a dialog, a choice, files,
    a login, a permission, its context menu, a notification. Answered once, with answer() or the
    shorthand for its kind; a page that stops waiting -- a <select> it closed, a notification it
    took back, a view closed -- withdraws it, and onWithdrawn says so, for the app to take down
    what it shows for it.
*/
final class PageRequest
{
    enum Kind
    {
        alert,        /// alert(): message. Answered with accept() once it's been seen
        confirm,      /// confirm(): message. accept() or decline()
        prompt,       /// prompt(): message, and text the answer it suggests. answer(true, 0, text) or decline()
        leave,        /// leaving a page that asked to be asked first. accept() to leave
        choice,       /// a <select>'s list: items, to show at x, y, width, height. choose(index) or decline()
        files,        /// <input type="file">: items are the media types it takes; multiple. chooseFiles(paths)
        login,        /// a site's user name and password: url is its host, message its realm, text a
                      /// user name to suggest; retry and proxy. logIn(user, password) or decline()
        permission,   /// permissions, Permission's, are what it wants; url the site wanting it, for
                      /// storage. accept() or decline()
        menu,         /// the context menu, at x, y: the items WebKit offers, and hit, Hit's, says what's
                      /// there -- url a link and message its text, imageUrl, mediaUrl. choose(index) or decline()
        notification, /// a notification: message its title, text its body. accept() once it's clicked,
                      /// decline() once it's dismissed
        savePassword = MW_REQUEST_SAVE_PASSWORD, /// a password the page was signed in to with, not
                      /// yet kept: url is the site, text the user name, and retry says there's one
                      /// kept for that name already, to be replaced. accept() keeps it in the keyring.
                      /// The password itself isn't given: it goes from the page to the keyring alone
    }

    enum Permission : uint
    {
        camera = MW_PERMISSION_CAMERA,
        microphone = MW_PERMISSION_MICROPHONE,
        screen = MW_PERMISSION_SCREEN,               /// sharing the screen
        location = MW_PERMISSION_LOCATION,
        notifications = MW_PERMISSION_NOTIFICATIONS,
        pointerLock = MW_PERMISSION_POINTER_LOCK,
        devices = MW_PERMISSION_DEVICES,             /// the names of cameras and microphones
        clipboard = MW_PERMISSION_CLIPBOARD,         /// reading what's copied, from a script
        storage = MW_PERMISSION_STORAGE,             /// its cookies, inside another site's page
        mediaKeys = MW_PERMISSION_MEDIA_KEYS,        /// DRM
        other = MW_PERMISSION_OTHER,
    }

    enum Hit : uint
    {
        link = MW_HIT_LINK,
        image = MW_HIT_IMAGE,
        media = MW_HIT_MEDIA,
        editable = MW_HIT_EDITABLE,
        selection = MW_HIT_SELECTION,
    }

    /// What a context menu item WebKit offers does, where an app might do it its own way.
    enum MenuAction
    {
        other = MW_MENU_OTHER,
        openLink = MW_MENU_OPEN_LINK,
        openLinkInNewWindow = MW_MENU_OPEN_LINK_IN_NEW_WINDOW,
        openImageInNewWindow = MW_MENU_OPEN_IMAGE_IN_NEW_WINDOW,
        openMediaInNewWindow = MW_MENU_OPEN_MEDIA_IN_NEW_WINDOW,
        openFrameInNewWindow = MW_MENU_OPEN_FRAME_IN_NEW_WINDOW,
        back = MW_MENU_BACK,
        forward = MW_MENU_FORWARD,
        stop = MW_MENU_STOP,
        reload = MW_MENU_RELOAD,
        inspect = MW_MENU_INSPECT,
    }

    struct Item
    {
        string label;
        bool enabled;
        bool selected;   /// the <select>'s choice; a menu item that's on
        bool groupLabel; /// an <optgroup>'s
        bool groupChild; /// in an <optgroup>
        bool separator;
        MenuAction action;
    }

    WebView view;  /// whose page asked
    Kind kind;
    string message, text, url, imageUrl, mediaUrl;
    Item[] items;
    uint permissions; /// Permission's
    uint hit;         /// Hit's
    bool multiple, retry, proxy;
    /// Where in the view it's about, in its points: a <select>'s box, the context menu's point.
    float x = 0, y = 0, width = 0, height = 0;

    /// Not yet answered, and not withdrawn.
    bool waiting() const nothrow @nogc { return !_answered && !_withdrawn; }
    bool withdrawn() const nothrow @nogc { return _withdrawn; }

    /// Called if the page stops waiting for an answer.
    PageRequest onWithdrawn(void delegate() handler)
    {
        _onWithdrawn = handler;
        return this;
    }

    /// The answer, as its kind says what ok, index, text and text2 are.
    void answer(bool ok, size_t index = 0, string text = null, string text2 = null)
    {
        if (!waiting)
            return;
        _answered = true;
        view.answer(this, ok, cast(uint) min(index, uint.max), text, text2);
    }

    void accept() { answer(true); }   /// ditto
    void decline() { answer(false); } /// ditto
    void choose(size_t index) { answer(true, index); } /// ditto
    void logIn(string user, string password) { answer(true, 0, user, password); } /// ditto
    /// ditto: none is no
    void chooseFiles(const(string)[] paths)
    {
        import std.array : join;
        answer(paths.length > 0, 0, paths.join("\n"));
    }

package:
    uint id;

    this(WebView view, ref const MWRequest r)
    {
        this.view = view;
        id = r.id;
        kind = cast(Kind) r.kind;
        message = fromStringz(r.message).idup;
        text = fromStringz(r.text).idup;
        url = fromStringz(r.uri).idup;
        imageUrl = fromStringz(r.image_uri).idup;
        mediaUrl = fromStringz(r.media_uri).idup;
        if (kind == Kind.permission)
            permissions = r.flags;
        if (kind == Kind.menu)
            hit = r.flags;
        multiple = (r.flags & MW_REQUEST_MULTIPLE) && kind == Kind.files;
        retry = (r.flags & MW_REQUEST_RETRY) && (kind == Kind.login || kind == Kind.savePassword);
        proxy = (r.flags & MW_REQUEST_PROXY) && kind == Kind.login;
        x = r.x + view._left;
        y = r.y + view._top;
        width = r.width;
        height = r.height;
        foreach (i; 0 .. r.n_items)
        {
            const item = mw_request_item(view._browser, r.id, i);
            items ~= Item(fromStringz(item.label).idup, (item.flags & MW_ITEM_ENABLED) != 0,
                          (item.flags & MW_ITEM_SELECTED) != 0, (item.flags & MW_ITEM_GROUP_LABEL) != 0,
                          (item.flags & MW_ITEM_GROUP_CHILD) != 0, (item.flags & MW_ITEM_SEPARATOR) != 0,
                          cast(MenuAction) item.action);
        }
    }

    void withdraw()
    {
        if (!waiting)
            return;
        _withdrawn = true;
        if (auto handler = _onWithdrawn)
            handler();
    }

private:
    bool _answered, _withdrawn;
    void delegate() _onWithdrawn;
}

/// Where a download's got to.
enum DownloadStatus
{
    running,
    finished,
    failed,
    cancelled
}

/// A download, as WebDownloads.list has it.
struct WebDownload
{
    ulong id;
    string url;
    string path;     /// where it's saved, null until WebKit's asked where to put it
    string error;    /// why it failed
    double progress; /// estimated, between 0 and 1
    ulong received;  /// bytes so far
    DownloadStatus status;
}

/*
    Every view's downloads, in the folder() they're saved in: none until it's set, as downloads are
    turned down until then. Anything WebKit can't show at the top of a page is downloaded, as is
    what a site says is an attachment. Call on the UI thread.

        WebDownloads.folder(downloadsFolder);
        WebDownloads.onChanged({ showDownloads(WebDownloads.list); });
*/
final abstract class WebDownloads
{
static:
    /// The folder downloads are saved in, made if need be; null turns them down.
    void folder(string path)
    {
        mw_set_download_folder(path.length ? toStringz(path) : null);
    }

    /// Every download, oldest first: those running and those ended, until they're forgotten.
    WebDownload[] list()
    {
        WebDownload[] all;
        const n = mw_download_count();
        foreach (i; 0 .. n)
        {
            const d = mw_download(i);
            all ~= WebDownload(d.id, fromStringz(d.uri).idup, fromStringz(d.path).idup, fromStringz(d.error).idup,
                               d.progress, d.received, cast(DownloadStatus) d.status);
        }
        return all;
    }

    /// Whether any download is still running.
    bool running()
    {
        foreach (i; 0 .. mw_download_count())
            if (mw_download(i).status == MW_DOWNLOAD_RUNNING)
                return true;
        return false;
    }

    void cancel(ulong id) { mw_download_cancel(id); }

    /// Takes an ended download off the list; its file stays.
    void forget(ulong id)
    {
        mw_download_forget(id);
        check();
    }

    /// Called whenever a download starts, moves on or ends, at most once a pump of the web loop.
    void onChanged(void delegate() handler)
    {
        handlers ~= handler;
    }

private:
    void delegate()[] handlers;
    ulong seen;

    void check()
    {
        const now = mw_downloads_changed();
        if (now == seen)
            return;
        seen = now;
        foreach (h; handlers)
            h();
    }
}

/// Content blocking's state, as WebContentBlocking.state has it.
struct ContentBlockingState
{
    uint lists;   /// how many there are
    uint ready;   /// in use
    uint busy;    /// being loaded or fetched
    long updated; /// when the newest was fetched, in seconds since 1970; 0 if none's been
    string error; /// why a fetch failed
}

/*
    Blocking what pages load -- ads, trackers -- by lists of rules in WebKit's content blocker
    format, for every view; and WebKit's tracking prevention and spell checking, for every view
    too. Call on the UI thread.

        WebContentBlocking.lists(dataFolder ~ "/content-filters", [listUrl], 7.days);
        WebContentBlocking.exceptions(["example.com"]);
*/
final abstract class WebContentBlocking
{
static:
    /*
        Blocks as the lists at `urls` say, until it's called again; none for nothing blocked. Each's
        fetched and compiled into `folder` once, loaded from there after, and fetched again once
        it's older than `maxAge` -- the one there's used in the meantime.
    */
    void lists(string folder, const(string)[] urls, Duration maxAge)
    {
        auto z = zList(urls);
        mw_content_filters(toStringz(folder), z.ptr, cast(uint) min(maxAge.total!"seconds", uint.max));
        check();
    }

    /// Fetches every list again now.
    void update() { mw_content_filters_update(); }

    ContentBlockingState state()
    {
        const f = mw_content_filters_state();
        return ContentBlockingState(f.lists, f.ready, f.busy, f.updated, fromStringz(f.error).idup);
    }

    /// Sites whose pages aren't blocked, as hosts: example.com takes in www.example.com.
    void exceptions(const(string)[] hosts)
    {
        auto z = zList(hosts);
        mw_content_filter_exceptions(z.ptr);
    }

    /// WebKit's intelligent tracking prevention: third-party cookies and storage cut off from trackers.
    void trackingPrevention(bool on) { mw_set_tracking_prevention(on); }

    /// Spell checking what's typed into pages, in `languages` -- en_GB, fr -- or the desktop's if none.
    void spellChecking(bool on, const(string)[] languages = null)
    {
        auto z = zList(languages);
        mw_set_spell_checking(on, languages.length ? z.ptr : null);
    }

    /// Called whenever the state changes, at most once a pump of the web loop.
    void onChanged(void delegate() handler) { handlers ~= handler; }

package:
    void check()
    {
        const now = mw_content_filters_state().serial;
        if (now == seen)
            return;
        seen = now;
        foreach (h; handlers)
            h();
    }

private:
    void delegate()[] handlers;
    uint seen;
}

/// A login kept in the keyring, as WebPasswords.logins has it.
struct WebLogin
{
    string site;     /// its origin: https://example.com
    string username;
    string password;
    long modified;   /// seconds since 1970
}

/*
    The passwords pages are signed in to with, kept in the desktop's keyring (the Secret Service,
    by way of libsecret) as GNOME Web keeps them, and filled in when a secure page with the form
    is shown again. Saving one is asked of the app, a PageRequest.Kind.savePassword; it never is
    in an ephemeral view. Call on the UI thread.
*/
final abstract class WebPasswords
{
static:
    /// Whether there's libsecret to keep them with.
    bool available() { return mw_passwords_available(); }

    /// Whether pages' sign-in forms are watched: filled in, and saving offered.
    void enabled(bool on) { mw_set_password_manager(on); }

    /*
        Reads every login kept, passwords too, for a list of them: onChanged's called once they're
        in, and logins has them. letGo() once they're not shown.
    */
    void read() { mw_passwords_read(); check(); }
    void letGo() { mw_passwords_let_go(); }

    /// Whether they're being read still.
    bool reading() { return mw_logins().reading; }
    /// Why they couldn't be read: no keyring, say.
    string error() { return fromStringz(mw_logins().error).idup; }

    /// Those read, by site then user name.
    WebLogin[] logins()
    {
        WebLogin[] all;
        foreach (i; 0 .. mw_logins().count)
        {
            const l = mw_login(i);
            all ~= WebLogin(fromStringz(l.origin).idup, fromStringz(l.username).idup,
                            fromStringz(l.password).idup, l.modified);
        }
        return all;
    }

    /// Deletes logins[index] from the keyring; they're read again.
    void forget(size_t index) { mw_login_forget(cast(uint) index); }

    /// Called once they've been read, or couldn't be.
    void onChanged(void delegate() handler) { handlers ~= handler; }

package:
    void check()
    {
        const now = mw_logins().serial;
        if (now == seen)
            return;
        seen = now;
        foreach (h; handlers)
            h();
    }

private:
    void delegate()[] handlers;
    uint seen;
}

/// `strings` as C strings, ending with null.
private const(char)*[] zList(const(string)[] strings)
{
    const(char)*[] z;
    foreach (s; strings)
        z ~= toStringz(s);
    z ~= null;
    return z;
}
