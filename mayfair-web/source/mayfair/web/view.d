module mayfair.web.view;

import core.time : Duration, MonoTime, msecs;
import std.algorithm.comparison : min, max;
import std.math : ceil;
import std.string : fromStringz, toStringz;

import mayfair.accessibility;
import mayfair.animation.animation;
import mayfair.layout;
import mayfair.properties;
import mayfair.renderers.thorvg;
import mayfair.renderers.webgpu : sharedDevice;
import mayfair.widgets.input;
import mayfair.widgets.widget;
import mayfair_web_c;
import webgpu_c;

/// A WPE WebKit browser with its own in-memory browsing session. It starts when first laid out
/// in a window. Use load() for a URL or loadContent() for HTML supplied by the app.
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
            webLoop.unwatch(this);
            auto browser = _browser;
            _browser = null;
            mw_destroy(browser);
        }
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
        _serial = 0;
        requestUpdate();
    }

    override void unmounted()
    {
        if (_browser)
        {
            mw_activity(_browser, false, false);
            webLoop.unwatch(this);
        }
        _watching = _active = _overPage = false;
        _width = _height = 0;
        _sentWidth = _sentHeight = 0;
        _holder = _picture = null;
        releaseTexture();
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
            requestUpdate();
        }
    }

    override void update()
    {
        if (!_holder || _closed)
            return;
        if (!_browser && shouldBeActive())
        {
            _browser = mw_create();
            if (!_browser)
            {
                _setLoadError("Could not initialize WPE WebKit's shared-memory backend.");
                return;
            }
        }
        if (!_browser)
            return;
        if (!_watching)
        {
            if (!webLoop)
                webLoop = new WebLoop;
            webLoop.watch(this);
            _watching = true;
        }

        if (_width && _height && (_width != _sentWidth || _height != _sentHeight || _scale != _sentScale))
        {
            mw_viewport(_browser, _width, _height, _scale);
            _sentWidth = _width;
            _sentHeight = _height;
            _sentScale = _scale;
        }
        _active = shouldBeActive();
        mw_activity(_browser, _active, focused);
        navigate();
        if (_active)
            showFrame(mw_frame(_browser));
        refreshState();
    }

    override void paint(float x, float y, float w, float h) nothrow @nogc
    {
        if (_picture)
        {
            auto transform = Tvg_Matrix(_innerWidth / _shownWidth, 0, x + _left,
                                       0, _innerHeight / _shownHeight, y + _top, 0, 0, 1);
            tvg_paint_set_transform(_picture, &transform);
        }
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

    override void handleKey(ref KeyEvent event)
    {
        if (!_active || !_browser || event.type == KeyEventType.typed)
            return;
        if (event.control && event.code == KeyCode.tab)
            return; // Mayfair traverses out of the browser with Ctrl+Tab.
        if (mw_key(_browser, cast(uint) event.code, event.type == KeyEventType.pressed, modifiers(event)))
            event.consume();
    }

    override void handleMouse(ref MouseEvent event)
    {
        if (!_browser || !_active)
            return;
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
        const x = event.x - _left, y = event.y - _top;
        if (!_browser || !_active || !inPage(x, y))
            return;
        mw_scroll(_browser, x, y, event.deltaX, event.deltaY, modifiers(event));
        event.consume();
    }

private:
    enum Navigation { none, url, html }
    Navigation _pending;
    string _content, _baseUrl;
    bool _closed, _active, _overPage, _watching;
    MWView* _browser;
    Tvg_Paint _holder, _picture;
    WGPUTexture _texture;
    WGPUDevice _textureDevice;
    ulong _serial;
    float _left, _top, _innerWidth, _innerHeight;
    float _scale = 1, _sentScale = 1;
    uint _width, _height, _sentWidth, _sentHeight, _shownWidth, _shownHeight;

    void queue(Navigation kind, string content, string baseUrl = null)
    {
        if (_closed)
            throw new Exception("This WebView is closed");
        _pending = kind;
        _content = content;
        _baseUrl = baseUrl;
        if (_browser)
            navigate();
        requestUpdate();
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

    void clearFrame() nothrow @nogc
    {
        if (_picture)
        {
            tvg_scene_remove(_holder, _picture);
            _picture = null;
            invalidate();
        }
        releaseTexture();
    }

    void releaseTexture() nothrow @nogc
    {
        if (_texture)
            wgpuTextureRelease(_texture);
        _texture = null;
        _textureDevice = null;
    }

    void showFrame(MWFrame frame) nothrow @nogc
    {
        if (_serial == frame.serial || !frame.pixels)
            return;
        version (LittleEndian)
        {
            if (uploadFrame(frame))
            {
                _serial = frame.serial;
                invalidate();
                return;
            }
        }
        // On other renderers, ThorVG copies the pixels before WPE's buffer is reused.
        auto picture = tvg_picture_new();
        if (tvg_picture_load_raw(picture, frame.pixels, frame.width, frame.height,
                                TVG_COLORSPACE_ARGB8888, true) != TVG_RESULT_SUCCESS)
        {
            tvg_paint_rel(picture);
            return;
        }
        clearFrame();
        _picture = picture;
        _serial = frame.serial;
        _shownWidth = frame.width;
        _shownHeight = frame.height;
        tvg_scene_add(_holder, _picture);
        invalidate();
    }

    bool uploadFrame(MWFrame frame) nothrow @nogc
    {
        WGPUInstance instance;
        WGPUAdapter adapter;
        WGPUDevice device;
        WGPUQueue queue;
        if (!sharedDevice(scene.renderer, instance, adapter, device, queue))
            return false;

        auto size = WGPUExtent3D(frame.width, frame.height, 1);
        if (!_texture || _textureDevice != device || _shownWidth != frame.width || _shownHeight != frame.height)
        {
            WGPULimits limits;
            if (wgpuDeviceGetLimits(device, &limits) != WGPUStatus_Success
                || frame.width > limits.maxTextureDimension2D || frame.height > limits.maxTextureDimension2D)
                return false;

            WGPUTextureDescriptor descriptor;
            descriptor.usage = WGPUTextureUsage_CopyDst | WGPUTextureUsage_TextureBinding;
            descriptor.dimension = WGPUTextureDimension_2D;
            descriptor.size = size;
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

            clearFrame();
            _picture = picture;
            _texture = texture;
            _textureDevice = device;
            _shownWidth = frame.width;
            _shownHeight = frame.height;
            tvg_scene_add(_holder, _picture);
        }

        WGPUTexelCopyTextureInfo target;
        target.texture = _texture;
        target.aspect = WGPUTextureAspect_All;
        WGPUTexelCopyBufferLayout layout;
        layout.bytesPerRow = frame.width * 4;
        layout.rowsPerImage = frame.height;
        wgpuQueueWriteTexture(queue, &target, frame.pixels, cast(size_t) layout.bytesPerRow * frame.height,
                              &layout, &size);
        return true;
    }

    void checkForChanges()
    {
        const state = mw_state(_browser);
        if (shouldBeActive() != _active || (_active && mw_frame(_browser).serial != _serial)
            || _location != fromStringz(state.uri) || _title != fromStringz(state.title)
            || _loadError != fromStringz(state.error) || _loading != state.loading
            || _progress != state.progress || _canGoBack != state.can_go_back
            || _canGoForward != state.can_go_forward)
            requestUpdate();
    }

    void refreshState()
    {
        const state = mw_state(_browser);
        const currentLocation = fromStringz(state.uri);
        const currentTitle = fromStringz(state.title);
        const currentError = fromStringz(state.error);
        // A property listener can navigate or close the view. Copy changed strings before
        // notifying any listener, since WebKit owns the strings returned by mw_state.
        const nextLocation = _location == currentLocation ? _location : currentLocation.idup;
        const nextTitle = _title == currentTitle ? _title : currentTitle.idup;
        const nextError = _loadError == currentError ? _loadError : currentError.idup;
        _setLocation(nextLocation);
        if (!_closed) _setTitle(nextTitle);
        if (!_closed) _setLoadError(nextError);
        if (!_closed) _setProgress(state.progress);
        if (!_closed) _setCanGoBack(state.can_go_back);
        if (!_closed) _setCanGoForward(state.can_go_forward);
        if (!_closed) _setLoading(state.loading);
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

private final class WebLoop : Animation
{
    WebView[] mountedViews;
    MonoTime nextPump;

    this()
    {
        cycleDuration(1.msecs);
        cycleCount(Animation.indefinite);
    }

    void watch(WebView view)
    {
        mountedViews ~= view;
        play();
    }

    void unwatch(WebView view)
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

    override Duration untilNextPulse() const nothrow @nogc
    {
        const now = MonoTime.currTime;
        return nextPump > now ? nextPump - now : Duration.zero;
    }

    override void step(double fraction)
    {
        // Count the time spent drawing and presenting toward the next GLib poll.
        // Mayfair still paces its loop to the window's refresh rate.
        nextPump = MonoTime.currTime + 8.msecs;
        if (!mw_pump())
            stop();
        foreach (view; mountedViews)
            view.checkForChanges();
    }
}
