module mayfair.widgets.scene;

import mayfair.accessibility;
import mayfair.properties;
import mayfair.renderers.thorvg;
import mayfair.trace;
import mayfair.layout;
import mayfair.theme;
import mayfair.css;
import mayfair.widgets.widget;
import mayfair.widgets.input;
import mayfair.widgets.styling;
import mayfair.widgets.popup;
import mayfair.widgets.titlebar : TitleBar;
import mayfair.widgets.label : Label;
import mayfair.widgets.layouts : Alignment;
import mayfair.animation;
import core.time : MonoTime;
import mayfair.widgets.region : CornerRadii;
import mayfair.clipboard : Offer;
import mayfair.dragout : DragImage;

/// A rectangle with rounded corners, for working out a blur region.
private struct RoundedArea
{
    float x = 0, y = 0, w = 0, h = 0;
    CornerRadii radii;

    /// How far in from each side it is along the row of points from `row`, at its narrowest.
    void across(int row, out float left, out float right) const pure nothrow @nogc
    {
        import std.math : sqrt;
        // In from a corner of radius r, d down from its straight edge; at the row's edge nearest
        // the corner, where it's narrowest
        static float inset(float r, float d) pure nothrow @nogc
        {
            if (r <= 0 || d >= r)
                return 0;
            if (d < 0)
                d = 0;
            return r - sqrt(r * r - (r - d) * (r - d));
        }
        const fromTop = row - y, fromBottom = (y + h) - (row + 1);
        left = x + max(inset(radii.topLeft, fromTop), inset(radii.bottomLeft, fromBottom));
        right = x + w - max(inset(radii.topRight, fromTop), inset(radii.bottomRight, fromBottom));
    }

    private static float max(float a, float b) pure nothrow @nogc { return a > b ? a : b; }
}

/*
    `area`, inside `window`, as whole-point rectangles added to `into` from `n`: a row of points at
    a time, those the same width joined into one. Returns how many there are now.
*/
private size_t steps(const RoundedArea area, const RoundedArea window, int[4][] into, size_t n) pure nothrow @nogc
{
    import std.math : ceil, floor;
    alias ceilf = ceil, floorf = floor;
    const top = cast(int) ceilf(area.y > window.y ? area.y : window.y);
    const bottom = cast(int) floorf(area.y + area.h < window.y + window.h ? area.y + area.h : window.y + window.h);
    size_t open = size_t.max; // the rectangle the row before went into, to grow if this one's the same
    foreach (row; top .. bottom)
    {
        float al, ar, wl, wr;
        area.across(row, al, ar);
        window.across(row, wl, wr);
        const l = cast(int) ceilf(al > wl ? al : wl), r = cast(int) floorf(ar < wr ? ar : wr);
        if (r <= l)
        {
            open = size_t.max;
            continue;
        }
        if (open != size_t.max && into[open][0] == l && into[open][2] == r - l)
        {
            into[open][3]++;
            continue;
        }
        if (n == into.length)
            return n;
        into[n] = [l, row, r - l, 1];
        open = n++;
    }
    return n;
}

unittest
{
    int[4][64] rects;
    const window = RoundedArea(10, 10, 300, 200, CornerRadii(12));
    // A square one well inside the window: one rectangle
    assert(steps(RoundedArea(50, 50, 100, 40), window, rects[], 0) == 1);
    assert(rects[0] == [50, 50, 100, 40]);
    // Rounded: narrower at the top and bottom, full width between, symmetrical
    const n = steps(RoundedArea(50, 50, 100, 40, CornerRadii(8)), window, rects[], 0);
    assert(n > 3 && rects[0][1] == 50 && rects[0][0] > 50 && rects[0][0] + rects[0][2] < 150);
    int total;
    foreach (r; rects[0 .. n])
        total += r[3];
    assert(total == 40);
    // Down the window's left side: cut off by its rounded corners at the top and bottom
    const m = steps(RoundedArea(10, 10, 80, 200), window, rects[], 0);
    assert(rects[0][0] > 10 && rects[m - 1][0] > 10 && rects[m / 2][0] == 10);
    // Outside the window: nothing
    assert(steps(RoundedArea(400, 50, 20, 20), window, rects[], 0) == 0);
}

/// Light or dark, as a desktop's preference or a scene's own choice. JavaFX's ColourScheme, and
/// `system` for following the desktop's.
enum ColourScheme { system, light, dark }

/*
    A Scene is what a window shows: one widget, the tree hanging off it, and the colour behind it.

    It isn't a widget, deliberately. It's the join between the window and the tree, which is a
    different job from being a box in a layout: it owns the two things every widget needs to come
    alive (the Yoga config its node is made with, the ThorVG scene its shape is added to), it paints
    the background, and it resizes its root to fill the window. Keeping that out of the widget tree
    is what lets the root be whatever widget the app wrote, rather than something the library
    supplies and the app has to hang its real content off.
*/
class Scene
{
public:
    /// The colour behind everything. JavaFX's Scene.fill.
    mixin(declareProperty!(Colour, "fill", "Theme.background_colour", q{
        if (background)
        {
            tvg_shape_set_fill_color(background, _fill.r, _fill.g, _fill.b, _translucent ? 0 : _fill.a);
            paintRequested = true;
        }
    }));

    this(Widget root) nothrow @nogc
    {
        _root = root;
    }

    /// The widget at the top of the tree.
    inout(Widget) root() inout nothrow @nogc { return _root; }

    /*
        Shows `root` in the window in place of the tree there now: another page of the app, all of
        it, rather than a part of one. JavaFX's Scene.setRoot. The old tree loses its shapes, and
        any hover, press or focus in it, as a removed widget does, but keeps everything else, so it
        can be shown again just as it was.
    */
    final Scene setRoot(Widget root)
    {
        if (root is _root)
            return this;
        if (root.parent)
            throw new Exception("a scene's root can't be below another widget");
        if (paints)
        {
            forget(_root);
            _root.unmountTree();
            releaseConfig(_root);
            YGNodeStyleSetWidthAuto(_root.node);
            YGNodeStyleSetHeightAuto(_root.node);
            _root.styleClass.remove("root");
        }
        if (_translucent)
        {
            pseudoClassChanged(_root, pseudo!"translucent", false);
            pseudoClassChanged(root, pseudo!"translucent", true);
        }
        _root = root;
        if (_titleBar)
            _titleBar.styleOwner = _root;
        if (paints)
        {
            _root.styleClass.add("root");
            // Under the title bar and any popups, as the old one was
            _root.mount(this, paints, _titleBar ? _titleBar.shape : popups.length ? popups[0]._layer : null);
            YGNodeStyleSetWidthPercent(_root.node, 100);
            YGNodeStyleSetHeightPercent(_root.node, 100);
            popupsMoved = windowChildrenChanged = true; // laid out afresh, and a new child for assistive technology
            paintRequested = accessibilityChanged = true;
        }
        return this;
    }

    /// Stylesheets for everything in the scene, over the built-in theme. JavaFX's getStylesheets().
    final StylesheetList stylesheets()
    {
        if (!_stylesheets)
            _stylesheets = new StylesheetList(&restyleAll);
        return _stylesheets;
    }

    /// A theme to use in place of the built-in one. JavaFX's Scene.userAgentStylesheet.
    mixin(declareProperty!(Stylesheet, "userAgentStylesheet", "null", q{ restyleAll(); }));

    /*
        How wide the window is, inside its frame, in points: what stylesheets' @media (min-width)
        and (max-width) rules go by, as a browser's go by its viewport. Set as each update starts,
        before it's styled, so a rule that comes or goes as the window's resized does in the same
        frame. Watch it for what CSS can't follow -- moving a button into a menu, say:

            scene.widthProperty.addListener((float was, float now) {
                if ((was < 700) != (now < 700)) ...
            });

        Width only, as the height seldom decides a layout, and following it would restyle the
        window over and over as it's dragged.
    */
    mixin(declareReadOnlyProperty!(float, "width", "0", q{ widthChanged(); }, "package(mayfair)"));

    /// Whether stylesheets' @media (prefers-colour-scheme) rules see it as light or dark: the
    /// desktop's choice, unless it's given one of its own.
    mixin(declareProperty!(ColourScheme, "colourScheme", "ColourScheme.system", q{ restyleAll(); }));

    /*
        Whether the window's translucent now, with what's behind it showing through blurred: as the
        App asked (see App.setTranslucent), while the compositor blurs, which can start or stop as
        it runs. The fill's left out, and the root's in :translucent for the theme to make its
        background translucent and blurred behind. Watch it for what CSS can't follow:

            scene.translucentProperty.addListener((bool was, bool now) { ... });
    */
    mixin(declareReadOnlyProperty!(bool, "translucent", "false", q{
        if (background)
        {
            tvg_shape_set_fill_color(background, _fill.r, _fill.g, _fill.b, _translucent ? 0 : _fill.a);
            paintRequested = true;
        }
        if (_root)
            pseudoClassChanged(_root, pseudo!"translucent", _translucent);
    }, "package(mayfair)"));

    /// Light or dark, as the scene is styled now.
    ColourScheme effectiveColourScheme() const nothrow @nogc
    {
        return _colourScheme == ColourScheme.system ? platformColourScheme : _colourScheme;
    }

    /*
        Everything below goes in one ThorVG scene so that HiDPI is a single transform on it, and
        painting can work in points and never mention scale. A scene with no effects and full opacity
        needs no intermediate buffer and doesn't coarsen ThorVG's dirty regions: only a fixed-size
        scene (Scene::size(), which the C API doesn't expose) turns per-shape damage tracking off.
    */
    void attach(Tvg_Canvas canvas) nothrow
    {
        // The shadow a window casts when it draws its own frame goes under everything, and the
        // outline round it over everything (see setFrame)
        frameShadow = tvg_scene_new();
        foreach (ref ring; frameShadowRings)
        {
            ring = tvg_shape_new();
            tvg_shape_set_fill_rule(ring, TVG_FILL_RULE_EVEN_ODD); // a ring: the window's own rect is a hole
            tvg_scene_add(frameShadow, ring);
        }
        tvg_canvas_add(canvas, frameShadow);

        paints = tvg_scene_new();
        tvg_canvas_add(canvas, paints);

        frameOutline = tvg_shape_new();
        tvg_canvas_add(canvas, frameOutline);

        // One config for every node in the tree: Yoga reads the point scale factor from each node's
        // own config when it rounds to the pixel grid, and a child doesn't inherit its parent's.
        // setScale() sets the factor on it once there's a window to ask about scale.
        config = YGConfigNew();

        background = tvg_shape_new();
        tvg_shape_set_fill_color(background, _fill.r, _fill.g, _fill.b, _translucent ? 0 : _fill.a);
        tvg_scene_add(paints, background); // added first, so it's drawn behind the tree
        backgroundAt = backgroundAt.init;

        _root.styleClass.add("root"); // what a theme's .root rule, and its variables, are for
        _root.mount(this, paints);
        if (_titleBar)
            mountTitleBar();

        // The root fills the window. It's in percentages so a resize doesn't have to restyle it:
        // layout() passes the window size for them to resolve against.
        YGNodeStyleSetWidthPercent(_root.node, 100);
        YGNodeStyleSetHeightPercent(_root.node, 100);
    }

    /*
        Lets go of the canvas and the config, as the window closes. The tree is unmounted first,
        while the canvas is still there: the canvas frees every paint when it goes, and a widget
        still holding one -- or still playing an animation that draws into one, as a LottieView
        does -- would be left using freed memory. Unmounted, each widget has let go of its paints
        and put anything under way back to rest, and could be shown again in another scene.

        The nodes aren't the scene's to free -- each belongs to its widget, which frees it when it
        goes -- so they're only moved off the config first.
    */
    void detach() nothrow
    {
        try
        {
            while (popups.length)
                hidePopup(popups[$ - 1]);
            if (_titleBar)
                _titleBar.unmountTree();
            _root.unmountTree();
        }
        catch (Exception) {}
        releaseConfig(_root);
        YGConfigFree(config);
        config = null;
        // The canvas frees these with itself: none's to be used again, if the scene's shown again
        paints = frameShadow = frameOutline = frameClip = background = null;
        frameShadowRings[] = null;
    }

    /// Device pixels per point. Widgets work in points and don't need this; text is the exception,
    /// because a glyph has to land on the pixel grid to rasterise the same way twice.
    float scale() const nothrow @nogc { return _scale; }

    /// Pixels the renderer draws per point: the display's scale times any render scale of the
    /// renderer's own (see setScale). What a bitmap is made at to be drawn one texel to a pixel.
    float pixelScale() const nothrow @nogc { return paintScale; }

    /*
        Both halves of HiDPI in one place: what Yoga rounds layout to, and what turns the points
        everything else works in into device pixels.

        `renderScale` is separate, and is the renderer's business rather than the display's: a
        renderer that draws bigger than the window and scales down on the way to the screen asks for
        it here. It multiplies the scene transform and nothing else. Layout still rounds to device
        pixels and text still lands on the device pixel grid, because those are about where things
        sit on the screen being looked at, not how many pixels the renderer drew getting there.
    */
    void setScale(float scale, float renderScale = 1.0f) nothrow @nogc
    {
        _scale = scale;
        YGConfigSetPointScaleFactor(config, scale);
        tvg_paint_scale(paints, scale * renderScale);
        tvg_paint_scale(frameShadow, scale * renderScale);
        tvg_paint_scale(frameOutline, scale * renderScale);
        paintScale = scale * renderScale;
        if (frameClip)
            tvg_paint_scale(frameClip, paintScale);

        // Anything grid-fitted was fitted to the old pixel grid. A widget drawing plain geometry
        // wouldn't care, but hinted glyph outlines are baked for one scale, and paintTree skips a
        // widget whose rectangle hasn't moved -- which in points it may well not have.
        if (_root)
            _root.invalidateTree();
    }

    /// Sizes and positions the whole tree for a window `w` x `h` points.
    void layout(float windowWidth, float windowHeight) nothrow @nogc
    {
        // Inside the frame's margin, where there is one: the window's shadow is round the outside
        const m = frameMargin;
        const w = windowWidth - 2 * m > 0 ? windowWidth - 2 * m : 0;
        const h = windowHeight - 2 * m > 0 ? windowHeight - 2 * m : 0;
        contentWidth = w;
        contentHeight = h;
        // The title bar along the top at its own height, and the root in what's below it: all
        // of it, while the title bar's hidden, as for a video that has the whole screen
        float top = 0;
        if (_titleBar && _titleBar.visible)
        {
            YGNodeCalculateLayout(_titleBar.node, w, float.nan, YGDirectionLTR);
            _titleBar.cellX = m;
            _titleBar.cellY = m;
            top = YGNodeLayoutGetHeight(_titleBar.node);
        }
        _root.cellX = m;
        _root.cellY = m + top;
        YGNodeCalculateLayout(_root.node, w, h - top > 0 ? h - top : 0, YGDirectionLTR);
        // Each popup as big as it asks, but inside the window, with a margin if there's room for
        // one. One in a window of its own goes by the screen instead, where it knows where that is,
        // and otherwise by this window, as near as it can tell, as far as it fits in it.
        foreach (p; popups)
        {
            float room(float window, float own)
            {
                const inside = window > 4 * Theme.popup_margin ? window - 2 * Theme.popup_margin : window;
                return own == own && own < inside ? own : inside;
            }
            float ax = m, ay = m, aw = w, ah = h; // where it's placed
            float rw = w, rh = h;                 // and how big it can be
            if (p._window)
            {
                popupWindows.screenSize(rw, rh);
                if (!popupWindows.screenArea(ax, ay, aw, ah))
                {
                    ax = m;
                    ay = m;
                    aw = w;
                    ah = h;
                }
            }
            YGNodeStyleSetMaxWidth(p.node, room(rw, p.maxWidth));
            const roomHeight = room(rh, p.maxHeight);
            YGNodeStyleSetMaxHeight(p.node, roomHeight);
            YGNodeCalculateLayout(p.node, float.nan, float.nan, YGDirectionLTR);
            // Shorter still, if it asks to be once it knows how tall its parts are
            const limit = p.limitHeight();
            if (limit == limit && limit < YGNodeLayoutGetHeight(p.node))
            {
                YGNodeStyleSetMaxHeight(p.node, limit < roomHeight ? limit : roomHeight);
                YGNodeCalculateLayout(p.node, float.nan, float.nan, YGDirectionLTR);
            }
            p.place(ax, ay, aw, ah);
            if (p._window)
            {
                // Its window round it, with room for its shadow; then wherever the window went
                const e = popupWindowMargin;
                p._window.place(p.cellX - e, p.cellY - e, YGNodeLayoutGetWidth(p.node) + 2 * e,
                                YGNodeLayoutGetHeight(p.node) + 2 * e);
                float ox, oy;
                p._window.origin(ox, oy);
                p.cellX = ox + e;
                p.cellY = oy + e;
            }
        }
        popupsMoved = false;
    }

    /// Whether anything needs laying out again: the tree, a popup, or which popups there are.
    bool layoutNeeded() nothrow @nogc
    {
        if (popupsMoved || YGNodeIsDirty(_root.node) || (_titleBar && YGNodeIsDirty(_titleBar.node)))
            return true;
        foreach (p; popups)
            if (YGNodeIsDirty(p.node))
                return true;
        return false;
    }

    /// Updates every shape to match the layout.
    void paint(float windowWidth, float windowHeight) nothrow @nogc
    {
        const m = frameMargin, r = frameRadius;
        const w = contentWidth, h = contentHeight;
        /*
            The window's shapes only change when it does: one changed is drawn again, wherever it
            is, and the background's under everything. Set again each frame, ThorVG would redraw the
            whole window each frame, though the same.
        */
        if ([m, m, w, h] != backgroundAt)
        {
            backgroundAt = [m, m, w, h];
            tvg_shape_reset(background);
            tvg_shape_append_rect(background, m, m, w, h, 0, 0, true);
        }
        paintFrame(m, r, w, h);
        // The window's fill is what's behind the tree, unless it's translucent, and then what's
        // behind it isn't known: for subpixel text (see Widget.behind)
        import mayfair.text.raster : Behind;
        const behind = _translucent ? Behind.init : Behind.solid(_fill);
        _root.paintTreeOver(behind);
        if (_titleBar)
            _titleBar.paintTreeOver(behind);
        foreach (p; popups)
        {
            if (p._scrim)
            {
                // Over the window's content, where its background is: inside the frame's margin,
                // its shadow, and round at the corners as the window is
                if ([m, m, w, h, r] != p._scrimAt)
                {
                    p._scrimAt = [m, m, w, h, r];
                    tvg_shape_reset(p._scrim);
                    tvg_shape_append_rect(p._scrim, m, m, w, h, r, r, true);
                }
                tvg_paint_set_opacity(p._scrim, cast(ubyte)(p._shownAmount * 255)); // only marked if it's changed
            }
            if (p._window)
            {
                // Its own canvas has no scene scaling it to device pixels, and starts at its window
                import std.math : round;
                float ox, oy;
                p._window.origin(ox, oy);
                auto t = Tvg_Matrix(paintScale, 0, -round(ox * paintScale),
                                    0, paintScale, -round(oy * paintScale),
                                    0, 0, 1);
                if (t != p._layerAt) // set, it's all drawn again, the same or not
                {
                    p._layerAt = t;
                    tvg_paint_set_transform(p._layer, &t);
                }
            }
            p.paintTree(0, 0, 0, 0, p._shownAmount);
        }
    }

    /*
        The bar along the top of the window, drawn by the app: see TitleBar. Given one, the window
        draws its own decorations; without, the desktop draws them where it will, and the App
        gives it a plain one where it won't. The root goes below it.
    */
    final TitleBar titleBar() nothrow @nogc { return _titleBar; }

    /// ditto
    final Scene titleBar(TitleBar bar)
    {
        if (_titleBar && paints)
            _titleBar.unmountTree();
        _titleBar = bar;
        titleBarChosen = bar !is null;
        if (bar)
        {
            bar.styleOwner = _root; // the root's palette, and font
            if (paints)
                mountTitleBar();
        }
        popupsMoved = windowChildrenChanged = true;
        paintRequested = true;
        return this;
    }

    /// The popups showing, from the bottom up: menus, drop-down lists, tooltips, dialogs.
    const(Popup)[] showingPopups() const nothrow @nogc { return popups; }

    /// The widget with focus, whether or not the window has it right now; null for none. JavaFX's focusOwner.
    Widget focusedWidget() nothrow @nogc { return focusOwner; }

package:
    // What a widget needs from its scene, and nothing user code has any business touching.
    YGConfigRef config;
    Tvg_Paint paints;
    bool paintRequested; // set by Widget.invalidate(), so the app knows to paint
    bool accessibilityChanged = true; // set by Widget.invalidateAccessible(), and by focus moving
    bool cssRequested = true; // set by markCssDirty(), for the next style pass

package:
    // What a widget asks of its scene.

    /// Gives `w` focus, or takes it from everything if `w` is null. `shown` is whether it came
    /// from the keyboard, and so should be drawn.
    void setFocus(Widget w, bool shown)
    {
        if (w !is focusOwner)
            accessibilityChanged = true;
        auto previous = focusOwner;
        focusOwner = w;
        focusShown = shown;
        if (previous && previous !is w)
            refreshFocus(previous);
        if (w)
            refreshFocus(w);
        // Tab to something scrolled out of view and it's scrolled into it. A click doesn't, as it
        // would move what's being clicked out from under the pointer.
        if (w && shown && w !is previous)
            w.scrollIntoView();
    }

    bool focusOwnerIs(const Widget w) const nothrow @nogc { return focusOwner is w; }

    /// Takes focus away if it's in the tree under `w`, which is being disabled or removed.
    void forgetFocusWithin(Widget w)
    {
        if (isWithin(focusOwner, w))
            setFocus(null, false);
    }

    /// Lets go of everything the scene knows about the tree under `gone`, which is being removed.
    void forget(Widget gone)
    {
        foreach_reverse (p; popups.dup)
            if (p !is gone && p._showingIn && isWithin(p.owner, gone))
                hidePopup(p);
        forgetFocusWithin(gone);
        if (isWithin(tooltipFor, gone))
        {
            hideTooltip();
            tooltipFor = null;
        }
        if (isWithin(grabbed, gone))
        {
            // The press is over, for the ancestors too: there's nothing left for it to be released on
            for (auto w = grabbed; w; w = w.parent)
                w._setPressed(false);
            grabbed = null;
            buttonsDown = 0;
        }
        if (isWithin(hovered, gone))
        {
            // The pointer is still over the parent, as far as anyone knows until the next repick
            for (auto w = hovered; w !is gone.parent; w = w.parent)
                w._setHover(false);
            hovered = gone.parent;
        }
        if (isWithin(dragHovered, gone))
        {
            // The same for a drag from another app: it's over the parent now
            for (auto w = dragHovered; w !is gone.parent; w = w.parent)
                w._setDraggedOver(false);
            dragHovered = gone.parent;
        }
    }

package(mayfair):
    ColourScheme platformColourScheme = ColourScheme.light; // the desktop's, as the App last heard it

    /*
        What takes the root's variables without being below it -- the title bar, popups -- to be
        restyled: the root's style changed, and so might the variables. So a theme's translucent
        --sidebar reaches the title bar's glass as the window goes translucent.
    */
    void restyleRootsOwn() nothrow @nogc
    {
        if (_titleBar)
            markCssDirty(_titleBar, true);
        foreach (p; popups)
            markCssDirty(p, true);
    }

    /// Everything to be restyled: a stylesheet or the colour scheme changed.
    /*
        The widths that stylesheets' @media rules change at, as styling finds them: the window's
        width crossing one restyles everything (see width), where a width that changes nothing
        restyles nothing. Each min-width is where a rule starts to apply; each max-width just past
        where it stops.
    */
    package(mayfair) void addWidthBreakpoints(const MediaQuery media) nothrow
    {
        void add(float at)
        {
            if (at != at)
                return;
            foreach (b; widthBreakpoints)
                if (b == at)
                    return;
            widthBreakpoints ~= at;
        }
        add(media.minWidth);
        add(media.maxWidth == media.maxWidth ? media.maxWidth + 0.001f : float.nan);
    }

    /*
        Has `watcher` hear of each press in the window, with what it's on, before anything else
        does -- but after a menu open, which takes a press outside it to close itself. True from it
        takes the press, which then does nothing else: how a DynamicSidebar's sidebar, out over the
        page, slides away at a press outside it, as a menu closes.
    */
    package(mayfair) void watchPresses(bool delegate(Widget target) watcher)
    {
        foreach (w; pressWatchers)
            if (w is watcher)
                return;
        pressWatchers ~= watcher;
    }

    /// Stops `watcher` hearing them.
    package(mayfair) void unwatchPresses(bool delegate(Widget target) watcher) nothrow
    {
        foreach (i, w; pressWatchers)
            if (w is watcher)
            {
                pressWatchers = pressWatchers[0 .. i] ~ pressWatchers[i + 1 .. $];
                return;
            }
    }

    void restyleAll() nothrow @nogc
    {
        if (!_root)
            return;
        markCssDirty(_root, true);
        if (_titleBar)
            markCssDirty(_titleBar, true);
        foreach (p; popups)
            markCssDirty(p, true);
        cssRequested = true;
    }

    /*
        The accessibility tree, as AccessKit wants it: every node if `full`, which is what it asks
        for when a screen reader first connects, and otherwise only the widgets that changed since
        the last update. The window is a node of its own, id 0, above the root widget.

        Widgets work in points, and AccessKit wants the window's coordinates, so the window node
        carries a transform from one to the other and every widget's bounds go through it.
        `pointsToWindow` is that factor, and `title` the window's name.
    */
    accesskit_tree_update* buildAccessibilityUpdate(bool full, const(char)[] title, double pointsToWindow)
    {
        auto update = accesskit_tree_update_with_focus(accessibleFocus());
        trace("a11y  %s update, focus %llu", full ? "full".ptr : "partial".ptr, accessibleFocus());
        if (full)
        {
            auto info = accesskit_tree_info_new(windowNodeId);
            enum toolkit = "Mayfair";
            accesskit_tree_info_set_toolkit_name_with_length(info, toolkit.ptr, toolkit.length);
            accesskit_tree_update_set_tree_info(update, info);
        }
        if (full || pointsToWindow != sentPointsToWindow || windowChildrenChanged)
        {
            sentPointsToWindow = pointsToWindow;
            windowChildrenChanged = false;
            auto window = accesskit_node_new(ACCESSKIT_ROLE_WINDOW);
            accesskit_node_set_label_with_length(window, title.ptr, title.length);
            accesskit_node_set_transform(window, accesskit_affine_scale(pointsToWindow));
            foreach (top; topLevel)
            {
                if (top.accessibleHidden)
                    top.pushAccessibleChildren(window);
                else
                    accesskit_node_push_child(window, top.accessibleId);
            }
            accesskit_tree_update_push_node(update, windowNodeId, window);
        }
        foreach (top; topLevel)
            pushChanged(update, top, full);
        accessibilityChanged = false;
        return update;
    }

    /// Whether buildAccessibilityUpdate() would have anything to say.
    bool accessibilityPending(double pointsToWindow) const nothrow @nogc
    {
        return accessibilityChanged || windowChildrenChanged || pointsToWindow != sentPointsToWindow;
    }

    /*
        Does what AccessKit was asked to do to the node with id `target`, if it's still here. A node
        a widget added below itself, like a text run, isn't a widget, so the request goes to the
        widget that added it -- the nearest one above it -- which knows what the node is.
    */
    void performAccessibleAction(ulong target, accesskit_action requested, ref const AccessibleActionData data)
    {
        AccessibleAction action;
        if (!fromAccessKit(requested, action))
            return;
        foreach (top; topLevel)
            if (auto w = findAccessible(top, target))
            {
                w.performAccessibleAction(action, data);
                return;
            }
    }

    /// The pointer shape for where the pointer is: the first widget up from the one it's over
    /// that says what it wants. Disabled widgets get the default.
    Cursor currentCursor() nothrow @nogc
    {
        for (auto w = hovered; w; w = w.parent)
        {
            if (w.disabled)
                return Cursor.default_;
            if (w.cursor != Cursor.inherit)
                return w.cursor;
        }
        return Cursor.default_;
    }

    /// Whether anything has been invalidated since the last time this was asked.
    bool takePaintRequest() nothrow @nogc
    {
        const requested = paintRequested;
        paintRequested = false;
        return requested;
    }

    /*
        The mouse, as the app hears it from the window, in points from the window's top left.

        This is JavaFX's Scene mouse handling in miniature. Whatever the pointer is over has hover
        set on it and every ancestor, and hears entered and exited as that changes. Whatever a
        button goes down on keeps getting the events until every button is up again -- an
        implicit grab -- so a widget that saw a press always sees its release, even if the pointer
        has left the widget, or the window, by then.
    */
    void mouseMoved(float x, float y)
    {
        pointAt(x, y);
        if (dragSource)
        {
            if (!draggedOut)
                dragOverInApp();
            return;
        }
        hoverOver(pickAt(x, y));
        if (grabbed && detectPending && (x - pressX) ^^ 2 + (y - pressY) ^^ 2 >= dragThreshold ^^ 2)
        {
            // Far enough to be a drag: the moment to start a drag and drop, if anything will
            detectPending = false;
            detecting = true;
            bubble(grabbed, MouseEventType.dragDetected, MouseButton.primary, 0);
            detecting = false;
            if (dragSource)
            {
                startedInApp();
                return;
            }
        }
        if (grabbed)
            bubble(grabbed, MouseEventType.dragged, MouseButton.none, 0);
        else if (hovered)
            bubble(hovered, MouseEventType.moved, MouseButton.none, 0);
    }

    void mousePressed(float x, float y, MouseButton button, int clicks)
    {
        pointAt(x, y);
        hoverOver(pickAt(x, y));
        // A press outside the popups that hide on one hides them, and does nothing else. On a popup
        // lower down -- a menu under its submenu -- it hides those over it.
        hideTooltip();
        if (!grabbed && hidePopupsOver(hovered))
            return;
        // And one a widget watching presses takes for itself (see watchPresses)
        if (!grabbed && !buttonsDown)
            foreach (watcher; pressWatchers.dup)
                if (watcher(hovered))
                    return;
        if (!grabbed)
            grabbed = hovered;
        if (!grabbed)
            return;
        if (!buttonsDown)
            dragged = false;
        if (button == MouseButton.primary && !buttonsDown)
        {
            detectPending = true;
            pressX = pointerX;
            pressY = pointerY;
        }
        buttonsDown |= 1 << button;
        if (button == MouseButton.primary)
            for (auto w = grabbed; w; w = w.parent)
                w._setPressed(true);
        bubble(grabbed, MouseEventType.pressed, button, clicks);
        if (button == MouseButton.secondary)
            showContextMenu(hovered, pointerX, pointerY);
    }

    void mouseReleased(float x, float y, MouseButton button, int clicks)
    {
        pointAt(x, y);
        if (button == MouseButton.primary)
            detectPending = false;
        if (dragSource && button == MouseButton.primary && !draggedOut)
            droppedInApp();
        hoverOver(pickAt(x, y));
        if (!grabbed)
            return;
        auto target = grabbed;
        buttonsDown &= ~(1 << button);
        if (!buttonsDown)
            grabbed = null;

        bubble(target, MouseEventType.released, button, clicks);
        if (dragged)
        {
            // What was pressed was dragged and dropped: let go, but not clicked
            if (button == MouseButton.primary)
                for (auto w = target; w; w = w.parent)
                    w._setPressed(false);
            return;
        }
        // A click goes to the deepest widget both the press and the release were over: press on a
        // button's text and let go on its edge, and it's still the button that was clicked
        for (auto w = target; w; w = w.parent)
        {
            if (w.hover)
            {
                bubble(w, MouseEventType.clicked, button, clicks);
                break;
            }
        }
        if (button == MouseButton.primary)
            for (auto w = target; w; w = w.parent)
                w._setPressed(false);
    }

    /// The wheel or a touchpad scrolled by `dx`, `dy` points with the pointer at `x`, `y`. It goes
    /// to what's under the pointer and bubbles up. See ScrollEvent.
    /// Public, as what a window calls as scrolling arrives: for tests, and for embedding a scene.
    public void scrolled(float x, float y, float dx, float dy, ScrollDevice device = ScrollDevice.wheel, double time = 0,
                         bool glides = true, bool liftSaid = false)
    {
        hideTooltip();
        pointAt(x, y);
        hoverOver(pickAt(x, y));
        if (!hovered)
            return;
        auto event = ScrollEvent(dx, dy, pointerX, pointerY);
        event.shift = heldShift;
        event.control = heldControl;
        event.alt = heldAlt;
        event.meta = heldMeta;
        event.target = hovered;
        event.device = device;
        event.glides = glides;
        event.liftSaid = liftSaid;
        event.time = time;
        for (auto w = hovered; w && !event.consumed;)
        {
            auto next = w.parent;
            w.deliver(event);
            w = next;
        }
    }

    /*
        Fingers pinching or swiping on a touchpad, as the window system said: to what was under
        the pointer as the gesture began, bubbling up. See GestureEvent. `dx` and `dy` are in
        points. Public, as scrolled() is.
    */
    public void gestured(GestureType type, GesturePhase phase, uint fingers, float scale, float dx, float dy,
                         bool cancelled = false, double time = 0)
    {
        if (phase == GesturePhase.began)
        {
            hideTooltip();
            gestureTarget = hovered;
        }
        auto target = gestureTarget;
        if (phase == GesturePhase.ended)
            gestureTarget = null;
        if (!target || !isWithin(target, _root) && !(_titleBar && isWithin(target, _titleBar)))
            return; // nothing was under it, or that's gone since
        auto event = GestureEvent(type, phase, fingers, scale, dx, dy, pointerX, pointerY);
        event.target = target;
        event.cancelled = cancelled;
        event.time = time;
        event.shift = heldShift;
        event.control = heldControl;
        event.alt = heldAlt;
        event.meta = heldMeta;
        for (auto w = target; w && !event.consumed;)
        {
            auto next = w.parent;
            w.deliver(event);
            w = next;
        }
    }

    /// Fingers scrolling on a touchpad lifted, as the window system said: to what's under the
    /// pointer, which is what they were scrolling, bubbling up as a scroll does. See ScrollEvent.
    /// Public, as scrolled() is.
    public void fingersLifted(double time = 0)
    {
        if (!hovered)
            return;
        auto event = ScrollEvent(0, 0, pointerX, pointerY);
        event.target = hovered;
        event.device = ScrollDevice.touchpad;
        event.fingersLifted = true;
        event.time = time;
        for (auto w = hovered; w && !event.consumed;)
        {
            auto next = w.parent;
            w.deliver(event);
            w = next;
        }
    }

    /// Which modifier keys are held, for the mouse events that follow to carry.
    void modifiers(bool shift, bool control, bool alt, bool meta) nothrow @nogc
    {
        heldShift = shift;
        heldControl = control;
        heldAlt = alt;
        heldMeta = meta;
    }

    /*
        Drag and drop from another app, as the window hears it: JavaFX's drag-and-drop handling in
        miniature, as the mouse's is above. dragBegan as a drag comes into the window; dragMoved as
        it moves over it; dragFile and dragText for each thing dropped, a file at a time; and
        dragEnded once it's all been dropped, or the drag has left the window.

        Whatever it's over hears entered and exited as that changes, as the mouse's hover does, and
        over as it moves, bubbling. What's dragged is only known as it's dropped (see Dragboard),
        so dropped goes out at dragEnded, with all of it, and only if a drag over where it was
        dropped was accepted, as in JavaFX.
    */
    void dragBegan()
    {
        if (!dragSource) // the app's own drag's over the window already
            dropping = new Dragboard;
    }

    /// ditto
    void dragMoved(float x, float y)
    {
        if (dragSource)
        {
            // The app's own, handed out and brought back over the window: the app's again
            if (draggedOut)
            {
                pointAt(x, y);
                dragOverInApp();
            }
            return;
        }
        if (!dropping)
            dragBegan(); // a platform that says nothing as a drag comes in
        pointAt(x, y);
        dragHoverOver(pickAt(x, y));
        if (dragHovered)
        {
            auto event = dragEvent(DragEventType.over, dropping);
            bubble(dragHovered, event);
        }
    }

    /// ditto
    void dragFile(float x, float y, string path)
    {
        if (draggedOut)
        {
            dropArrived = true;
            return;
        }
        if (!dropping)
            dragBegan();
        dropping.dropFile(path);
        pointAt(x, y);
    }

    /// ditto
    void dragText(float x, float y, string text)
    {
        if (draggedOut)
        {
            dropArrived = true;
            return;
        }
        if (!dropping)
            dragBegan();
        // SDL sends text a line at a time, the line breaks gone: they're put back between them
        dropping.dropText(text);
        pointAt(x, y);
    }

    /// ditto
    void dragEnded()
    {
        if (dragSource)
        {
            // Handed out and brought back: dropped here, if anything was, as though it had
            // never left; or taken away again, out of the window
            if (draggedOut)
            {
                if (dropArrived)
                    droppedInApp();
                else
                    dragHoverOver(null);
                dropArrived = false;
            }
            return;
        }
        auto board = dropping;
        dropping = null;
        if (board && (board._dropFiles.length || board._dropText !is null))
        {
            // Where it was dropped: there, a drag over has to be accepted for it to be dropped
            dragHoverOver(pickAt(pointerX, pointerY));
            if (dragHovered)
            {
                auto over = dragEvent(DragEventType.over, board);
                bubble(dragHovered, over);
                if (over.isAccepted)
                {
                    auto dropped = dragEvent(DragEventType.dropped, board);
                    dropped.acceptedTransferMode = over.acceptedTransferMode;
                    bubble(dragHovered, dropped);
                }
            }
        }
        dragHoverOver(null); // dropped, or gone: it's over nothing now
    }

    /// A drag that's ended without dropping anything here: it's over nothing, and nothing's dropped.
    void dragAbandoned()
    {
        if (dragSource)
        {
            if (draggedOut)
                dragHoverOver(null);
            return;
        }
        dropping = null;
        dragHoverOver(null);
    }

    /*
        A drag and drop in the app: JavaFX's. A press that moves far enough sends dragDetected to
        what was pressed, which can start one with Widget.startDragAndDrop -- this -- and put what's
        dragged on the dragboard it gives. From then until the button's let go, the mouse is the
        drag's: what it's over hears entered, over and exited, as for a drag from another app, but
        knowing what's dragged; where it's let go hears dropped, if it accepted it there; and the
        source hears done, with what the drop did. Escape abandons it.
    */
    package(mayfair) Dragboard beginDragAndDrop(Widget source, const(TransferMode)[] modes)
    {
        if (!detecting || dragSource || !source)
            return null;
        auto board = new Dragboard;
        if (modes.length)
            board._modes = modes.dup;
        dropping = board;
        dragSource = source;
        return board;
    }

    /// Where the primary button last went down, in points from the window's top left: where
    /// something dragged was picked up, which dragDetected comes a little after.
    package(mayfair) float[2] pressedAt() const nothrow @nogc { return [pressX, pressY]; }

    /// Whether a drag and drop started in the app is going on.
    public bool draggingInApp() const nothrow @nogc { return dragSource !is null; }

    // One's started: what was hovered and pressed isn't any more, and what's dragged is shown
    void startedInApp()
    {
        dragged = true;
        hideTooltip();
        hoverOver(null);
        for (auto w = grabbed; w; w = w.parent)
            w._setPressed(false);
        if (dropping._view)
        {
            dragView = new DragViewPopup(dropping._view);
            dragView.showAt(dragSource, pointerX - dropping._viewX, pointerY - dropping._viewY);
        }
        dragOverInApp();
    }

    void dragOverInApp()
    {
        if (!draggedOut && outsideWindow() && handOut())
            return;
        if (dragView)
            dragView.moveTo(pointerX - dropping._viewX, pointerY - dropping._viewY);
        dragHoverOver(pickAt(pointerX, pointerY));
        if (dragHovered)
        {
            auto event = dragEvent(DragEventType.over, dropping);
            bubble(dragHovered, event);
        }
    }

    void droppedInApp()
    {
        // As for one from another app: dropped where a drag over is accepted, and done is what
        // the drop said it did -- nothing, unless it said it completed
        TransferMode done;
        dragHoverOver(pickAt(pointerX, pointerY));
        if (dragHovered)
        {
            auto over = dragEvent(DragEventType.over, dropping);
            bubble(dragHovered, over);
            if (over.isAccepted)
            {
                auto dropped = dragEvent(DragEventType.dropped, dropping);
                dropped.acceptedTransferMode = over.acceptedTransferMode;
                bubble(dragHovered, dropped);
                if (dropped.dropCompleted)
                    done = over.acceptedTransferMode;
            }
        }
        endInApp(done);
    }

    void endInApp(TransferMode done)
    {
        auto source = dragSource, board = dropping;
        if (draggedOut)
        {
            // The press it started from ended out of the app's sight, wherever it was let go
            draggedOut = dropArrived = false;
            grabbed = null;
            buttonsDown = 0;
            detectPending = false;
        }
        dragGeneration++;
        if (dragView)
        {
            dragView.hide();
            dragView = null;
        }
        dragHoverOver(null); // exited, with the dragboard still there to say what it was
        dropping = null;
        auto event = dragEvent(DragEventType.done, board);
        event.gestureSource = source;
        event.acceptedTransferMode = done;
        event.dropCompleted = done != TransferMode.none;
        dragSource = null;
        if (source && source.scene is this)
            bubble(source, event);
        hoverOver(pickAt(pointerX, pointerY));
    }

    // Whether the pointer's off the window's content: past its edge, or on the shadow round it
    bool outsideWindow() const nothrow @nogc
    {
        const m = frameMargin;
        return pointerX < m || pointerY < m || pointerX >= m + contentWidth || pointerY >= m + contentHeight;
    }

    /*
        Taken out of the window: handed to the desktop, if there's a way to, and what's dragged is
        in a format there's any point offering -- a drag with nothing on its dragboard is only for
        the app, as a tab's is. Its picture goes with it, drawn as it was in the window.
    */
    bool handOut()
    {
        if (!dragOutHost || !dropping || !dropping._content.formats.length)
            return false;
        auto image = drawDragView();
        const generation = ++dragGeneration;
        const started = dragOutHost.startDragOut(new Offer(dropping._content), dropping._modes, image, (TransferMode m) {
            if (generation == dragGeneration && draggedOut && dragSource)
                endInApp(m);
        });
        if (!started)
            return false;
        draggedOut = true;
        if (dragView)
        {
            dragView.hide();
            dragView = null;
        }
        dragHoverOver(null);
        return true;
    }

    /// The picture that follows the pointer, in pixels, as it's drawn: for the desktop to show.
    DragImage drawDragView()
    {
        import std.math : ceil;
        if (!dragView || !dragView._layer)
            return DragImage.init;
        const b = dragView.boundsInScene;
        const s = paintScale;
        const w = cast(uint) ceil(b.width * s), h = cast(uint) ceil(b.height * s);
        if (!w || !h)
            return DragImage.init;
        // The pointer where the source asked: the view's kept in the window, which the pointer's left
        auto image = DragImage(new uint[w * h], w, h, dropping._viewX * s, dropping._viewY * s, s);
        auto canvas = tvg_swcanvas_create(TVG_ENGINE_OPTION_NONE);
        if (!canvas)
            return DragImage.init;
        scope (exit) tvg_canvas_destroy(canvas); // and what's in it
        tvg_swcanvas_set_target(canvas, image.pixels.ptr, w, w, h, TVG_COLORSPACE_ARGB8888);
        // A copy of what's drawn, moved to the canvas's corner and scaled to its pixels
        auto holder = tvg_scene_new();
        tvg_scene_add(holder, tvg_paint_duplicate(dragView._layer));
        auto m = Tvg_Matrix(s, 0, -b.minX * s, 0, s, -b.minY * s, 0, 0, 1);
        tvg_paint_set_transform(holder, &m);
        tvg_canvas_add(canvas, holder);
        tvg_canvas_update(canvas);
        tvg_canvas_draw(canvas, true);
        tvg_canvas_sync(canvas);
        return image;
    }

    /// The pointer left the window, so it's over nothing.
    void mouseLeft()
    {
        pointerInside = false;
        if (!dragSource)
            hoverOver(null);
    }

    /*
        Works out again what the pointer is over, for after the layout has moved things. The pointer
        hasn't moved, so nothing else would: resize the window under a still mouse and the button
        that slides out from under it would stay lit. JavaFX does the same on every pulse that laid
        anything out. It has to wait until the new layout has been painted, since picking goes by
        where things were painted.
    */
    void repick()
    {
        // Not through a drag and drop, which hovers nothing -- nor shows the tooltips hovering would
        if (pointerInside && !dragSource)
            hoverOver(pickAt(pointerX, pointerY));
    }

    /*
        The keyboard. A key goes to the widget with focus, or the root if nothing has it, and
        bubbles up. Whatever nothing consumed, the scene has its own uses for: Tab and Shift+Tab
        move focus, and anything else is offered round the tree as a shortcut.
    */
    void keyPressed(KeyEvent event)
    {
        hideTooltip();
        if (dragSource && !draggedOut && event.code == KeyCode.escape)
        {
            endInApp(TransferMode.none); // Escape: the drag's abandoned, and nothing's dropped
            return;
        }
        bubble(event);
        if (event.consumed)
            return;
        if (fireAction(event))
            return;
        if (event.code == KeyCode.application || event.code == KeyCode.menu
            || (event.code == KeyCode.f10 && event.shift))
        {
            if (focusOwner)
            {
                const b = focusOwner.boundsIn(null);
                showContextMenu(focusOwner, b.minX, b.maxY);
            }
            return;
        }
        if (event.code == KeyCode.escape && popups.length && popups[$ - 1].autoHide && !popups[$ - 1].modal)
        {
            hidePopup(popups[$ - 1]);
            return;
        }
        // Ctrl+Tab too, for getting out of something that takes Tab itself, as a text area does
        if (event.code == KeyCode.tab && !event.alt && !event.meta)
        {
            traverse(event.shift ? -1 : 1);
            return;
        }
        offerShortcut(event);
    }

    void keyReleased(KeyEvent event)
    {
        bubble(event);
        if (!event.consumed)
            offerShortcut(event);
    }

    /// Text typed into the widget with focus, bubbling up from it.
    void keyTyped(string text)
    {
        KeyEvent event;
        event.type = KeyEventType.typed;
        event.character = text;
        bubble(event);
    }

    /// An input method's composition changed, which the widget with focus hears first.
    void inputMethodTextChanged(string composed, int caret, int selectionLength)
    {
        auto event = InputMethodEvent(composed, caret, selectionLength);
        bubble(event);
    }

    /// The widget text input is for right now, or null: the focused widget, if it takes text.
    Widget textInputOwner() nothrow @nogc
    {
        if (focusOwner && focusOwner.focused && focusOwner.acceptsTextInput && !focusOwner.disabled)
            return focusOwner;
        return null;
    }

    /// The window gained or lost keyboard focus, and so did whatever widget has focus in it.
    void windowFocus(bool focused)
    {
        windowFocused = focused;
        shadeFrame();
        paintRequested = true;
        if (_titleBar)
            _titleBar.windowFocused(focused);
        if (focusOwner)
            refreshFocus(focusOwner);
    }

package(mayfair):
    /*
        The frame a window draws round itself when it draws its own decorations: its content inset
        by `margin` points, with rounded corners of `radius`, a shadow in the margin -- lighter
        while the window hasn't focus -- and a faint outline, so its edge can be seen against a
        window of the same colour behind it. No margin for a maximised window, which has no edges
        to show. See the App, which says which.
    */
    void setFrame(float margin, float radius) nothrow @nogc
    {
        if (margin == frameMargin && radius == frameRadius)
            return;
        frameMargin = margin;
        frameRadius = radius;
        shadeFrame();
        if (_root)
            _root.invalidateTree();
        if (_titleBar)
            _titleBar.invalidateTree();
        popupsMoved = true; // lays everything out again, in the new content area
        paintRequested = true;
    }

    float frameMargin = 0, frameRadius = 0;
    float contentWidth = 0, contentHeight = 0; // as of the last layout
    float[] widthBreakpoints;                  // see addWidthBreakpoints()
    bool delegate(Widget)[] pressWatchers;     // see watchPresses()
    float styledWidth = 0;                     // the width the styles were last picked for

    // Restyles everything if the width's crossed one of the stylesheets' breakpoints
    void widthChanged() nothrow @nogc
    {
        const was = styledWidth, now = _width;
        styledWidth = now;
        foreach (b; widthBreakpoints)
            if ((was < b) != (now < b))
            {
                restyleAll();
                return;
            }
    }

    /*
        Where the window's background should be blurred, as of the last paint: the widgets with
        backdropBlur on, each its background's rounded rectangle, and inside the window's own
        rounded corners. As rectangles x, y, width, height in the window's points, for a Wayland
        region, which is made of whole ones; the curves go in steps of a point. Fills `into` and
        returns how many, stopping when it's full.
    */
    size_t backdropBlurRegion(int[4][] into) nothrow @nogc
    {
        size_t n;
        if (backdropBlurCount <= 0 || !_root)
            return 0;
        const window = RoundedArea(frameMargin, frameMargin, contentWidth, contentHeight, CornerRadii(frameRadius));
        void gather(Widget w)
        {
            if (!w.visible)
                return;
            if (w.backdropBlur && w.effectiveOpacity > 0)
            {
                const b = w.boundsInScene;
                auto fills = w.background.fills;
                auto area = RoundedArea(b.minX, b.minY, b.width, b.height, fills.length ? fills[0].radii : CornerRadii.init);
                if (fills.length)
                {
                    const i = w.backgroundInsets(0, b.width);
                    area.x += i.left;
                    area.y += i.top;
                    area.w -= i.left + i.right;
                    area.h -= i.top + i.bottom;
                }
                n = steps(area, window, into, n);
            }
            foreach (c; w.children)
                gather(c);
        }
        gather(_root);
        if (_titleBar)
            gather(_titleBar);
        foreach (p; popups)
            if (p._shownAmount > 0 && !p._window)
                gather(p);
        return n;
    }

    WindowControls windowControls; // what the title bar's buttons ask the window to do, from the App
    PopupWindows popupWindows;     // where menus get windows of their own, from the App: see PopupWindows
    /// Where a drag can go out of the window: the App's window sets it. Public, for something
    /// embedding a scene -- or a test -- to take drags out its own way. See DragOutHost.
    public DragOutHost dragOutHost;

    /// How far a popup's window reaches past it on each side, for its shadow, in points.
    static float popupWindowMargin() nothrow @nogc
    {
        import std.math : ceil;
        return ceil(2 * Theme.popup_shadow_blur + Theme.popup_shadow_offset);
    }

    /// A popup's window moved, the window system keeping it on the screen: it's placed again.
    void popupWindowMoved() nothrow @nogc
    {
        popupsMoved = true;
        paintRequested = true;
    }

    /// The popup showing in `w`, if one is.
    Popup popupIn(const PopupWindow w) nothrow @nogc
    {
        foreach (p; popups)
            if (p._window is w)
                return p;
        return null;
    }

    /// Hides the popups in windows of their own: the window went behind another app's, which is
    /// as good as a press outside them.
    void hideWindowedPopups()
    {
        foreach_reverse (p; popups.dup)
            if (p._window && p._showingIn && p.autoHide)
                hidePopup(p);
    }
    void* nativeWindow;            // the SDL_Window it's in, from the App, for what the desktop shows over it
    import mayfair.renderers.renderer : Renderer;
    Renderer renderer;             // what draws the window, while it's open: for a GpuView, its device
    bool titleBarChosen;           // the app gave it its title bar, rather than the App a plain one

    /// The window was maximised or restored, for the title bar's button to say which it does.
    void windowMaximised(bool on)
    {
        if (_titleBar)
            _titleBar.windowMaximised(on);
    }

    void mountTitleBar() nothrow
    {
        _titleBar.mount(this, paints);
        markCssDirty(_titleBar, true);
    }

    Popup[] popups;             // showing, bottom to top
    bool popupsMoved;           // one's been shown or hidden, so layout has to run
    bool windowChildrenChanged; // the window's accessibility node has to list them again

    /// A popup showing has moved: laid out again, and drawn there.
    package(mayfair) void popupMoved() nothrow @nogc
    {
        popupsMoved = true;
        paintRequested = true;
    }

    /// Shows `p`, which Popup.show() has placed and given an owner, over everything else.
    void showPopup(Popup p)
    {
        // A layer of its own, over everything before it: the dimming behind a modal one, then
        // the popup in a scene of its own, which is what casts the shadow
        p._showingIn = this;
        p._layer = tvg_scene_new();
        p._scrimAt = p._scrimAt.init; // put afresh in the new one
        p._layerAt.e11 = float.nan;
        if (p.modal)
        {
            p._scrim = tvg_shape_new();
            tvg_shape_set_fill_color(p._scrim, Theme.popup_scrim.tupleof);
            tvg_scene_add(p._layer, p._scrim);
        }
        auto inner = tvg_scene_new();
        const s = Theme.popup_shadow;
        tvg_scene_add_effect_drop_shadow(inner, s.r, s.g, s.b, s.a, 90, Theme.popup_shadow_offset,
                                         Theme.popup_shadow_blur, 50);
        tvg_scene_add(p._layer, inner);
        // A menu in a window of its own, if it can have one, where nothing in this one cuts it off
        if (popupWindows && p.autoHide && !p.modal)
            p._window = popupWindows.take();
        if (p._window)
            tvg_canvas_add(p._window.canvas, p._layer);
        else
            tvg_scene_add(paints, p._layer);
        popups ~= p;
        p.mount(this, inner);
        markCssDirty(p, true);
        popupsMoved = windowChildrenChanged = true;
        paintRequested = accessibilityChanged = true;
        if (p.takesFocus)
        {
            p._focusBefore = focusOwner;
            p._focusShownBefore = focusShown;
            Widget[] order;
            p.collectTraversable(order);
            setFocus(order.length ? order[0] : p, focusShown);
        }
        p.opened();
    }

    /// Hides `p`, and every popup shown over it since.
    void hidePopup(Popup p)
    {
        ptrdiff_t at = -1;
        foreach (i, q; popups)
            if (q is p)
                at = i;
        if (at < 0)
            return;
        while (popups.length > at + 1)
            hidePopup(popups[$ - 1]);
        const hadFocus = isWithin(focusOwner, p);
        forget(p);
        p.unmountTree();
        if (p._window)
        {
            tvg_canvas_remove(p._window.canvas, p._layer); // and everything in it
            p._window.giveBack();
            p._window = null;
        }
        else
            tvg_scene_remove(paints, p._layer); // and everything in it
        p._layer = p._scrim = null;
        popups = popups[0 .. at] ~ popups[at + 1 .. $];
        p._showingIn = null;
        // Focus back where it was, if it went into the popup and that's still here to have it
        if (hadFocus && p._focusBefore && p._focusBefore.scene is this && !p._focusBefore.disabled)
            setFocus(p._focusBefore, p._focusShownBefore);
        p._focusBefore = null;
        popupsMoved = windowChildrenChanged = true;
        paintRequested = accessibilityChanged = true;
        p.closed();
    }

    /// The root, and each popup: the tops of what's in the window.
    Widget[] topLevel() nothrow
    {
        Widget[] all;
        if (_titleBar)
            all ~= _titleBar;
        all ~= _root;
        foreach (p; popups)
            all ~= p;
        return all;
    }

private:
    float _scale = 1.0f;
    Widget _root;
    TitleBar _titleBar;
    Tvg_Paint frameShadow, frameOutline, frameClip;
    Tvg_Paint[16] frameShadowRings;
    float paintScale = 1; // the scene's scale, device pixels to the point and any render scale

    void paintFrame(float m, float r, float w, float h) nothrow @nogc
    {
        // Only when something about it changed: it's a dozen shapes, the same every frame otherwise
        const dark = effectiveColourScheme == ColourScheme.dark;
        const key = FrameKey(m, r, w, h, windowFocused, dark);
        if (key == paintedFrame)
            return;
        paintedFrame = key;

        tvg_shape_reset(frameOutline);
        foreach (ring; frameShadowRings)
            tvg_shape_reset(ring);
        if (m <= 0)
        {
            if (frameClip)
            {
                tvg_paint_set_mask_method(paints, null, TVG_MASK_METHOD_NONE);
                frameClip = null;
            }
            return;
        }

        /*
            The shadow: rings round the window, each a little bigger than the last and faint, so
            where more of them overlap -- near the window -- it's darker. Each ring's alpha is
            worked out so that, stacked, they follow the edge of a Gaussian blur: half the
            shadow's strength at the window's edge, fading smoothly to nothing three blur widths
            out. A blur's look, for a few flat shapes rather than blurring the window's area every
            frame -- which, under the corners' mask, costs ThorVG's GPU engine 20 ms a frame.
        */
        import std.mathspecial : erfc;
        const s = windowFocused ? Theme.window_shadow : Theme.window_shadow_backdrop;
        const sigma = windowFocused ? Theme.window_shadow_blur : Theme.window_shadow_blur * 0.75f;
        const down = windowFocused ? Theme.window_shadow_offset : Theme.window_shadow_offset / 2;
        enum n = frameShadowRings.length;
        const spread = 3 * sigma;
        // How dark the shadow is at `d` points out from the window's edge
        double shadowAt(double d) { return s.a / 255.0 * 0.5 * erfc(d / (sigma * 1.41421356)); }
        // Band k lies between rings k-1 and k, and is covered by rings k to n. Seen through them it
        // should be as dark as the shadow at its middle, which fixes each ring's alpha in turn.
        foreach (k, ring; frameShadowRings)
        {
            const inner = spread * k / n, outer = spread * (k + 1) / n;
            const here = shadowAt((inner + outer) / 2);
            const next = k + 1 < n ? shadowAt((outer + spread * (k + 2) / n) / 2) : 0.0;
            const alpha = 1 - (1 - here) / (1 - next);
            tvg_shape_append_rect(ring, m - outer, m - outer + down, w + 2 * outer, h + 2 * outer, r + outer, r + outer, true);
            tvg_shape_append_rect(ring, m, m, w, h, r, r, true);
            tvg_shape_set_fill_color(ring, 0, 0, 0, cast(ubyte)(alpha * 255 + 0.5));
        }

        /*
            The content, rounded at the corners: masked by a rounded rectangle, not clipped. A clip
            on the whole scene, with the clips inside it that scroll panes make, takes ThorVG's GPU
            engine over a second a frame; a mask costs it a few milliseconds. The mask is in the
            space of what it's on's parent -- the canvas -- so it's scaled as the scene is.
        */
        if (!frameClip)
        {
            frameClip = tvg_shape_new();
            tvg_paint_scale(frameClip, paintScale);
            tvg_paint_set_mask_method(paints, frameClip, TVG_MASK_METHOD_ALPHA);
        }
        tvg_shape_reset(frameClip);
        tvg_shape_append_rect(frameClip, m, m, w, h, r, r, true);
        tvg_shape_set_fill_color(frameClip, 255, 255, 255, 255); // a mask goes by its pixels' alpha
        // A hairline round it, half a point in, so it's all inside the window
        tvg_shape_append_rect(frameOutline, m + 0.5f, m + 0.5f, w - 1, h - 1, r - 0.5f, r - 0.5f, true);
        const c = dark ? Theme.window_outline_dark : Theme.window_outline;
        tvg_shape_set_fill_color(frameOutline, 0, 0, 0, 0);
        tvg_shape_set_stroke_width(frameOutline, 1);
        tvg_shape_set_stroke_color(frameOutline, c.tupleof);
    }

    /// The shadow's strength follows focus, as GNOME's does: drawn again on the next paint.
    void shadeFrame() nothrow @nogc
    {
        paintedFrame = FrameKey.init;
        paintRequested = true;
    }

    // What the frame was last drawn for
    struct FrameKey
    {
        float margin = -1, radius = 0, width = 0, height = 0;
        bool focused, dark;
    }
    FrameKey paintedFrame;

    StylesheetList _stylesheets;
    Tvg_Paint background;
    float[4] backgroundAt; // where it was last put, x, y, w, h: NaNs, so the first paint puts it

    float pointerX = 0, pointerY = 0;
    bool heldShift, heldControl, heldAlt, heldMeta;
    bool pointerInside;  // whether the pointer is in the window, as far as the last event said
    Widget hovered;      // the deepest widget under the pointer
    Widget gestureTarget; // what was under the pointer as a touchpad gesture began, while it lasts
    Widget dragHovered;  // the deepest widget a drag is over
    Dragboard dropping;  // what's dragged, while a drag is over the window: from the app or another
    Widget grabbed;      // the widget a button went down on, while any button is down
    uint buttonsDown;    // a bit per MouseButton

    // A drag and drop in the app (see beginDragAndDrop)
    enum float dragThreshold = 5; // how far a press moves before it's a drag, in points
    float pressX = 0, pressY = 0; // where the primary button went down
    bool detectPending;  // pressed, and not yet moved far enough to be a drag
    bool detecting;      // dragDetected is going out: a drag and drop can start
    bool dragged;        // a drag and drop happened since the press: the release is no click
    Widget dragSource;   // where one started, while it's going on
    DragViewPopup dragView; // what follows the pointer
    bool draggedOut;     // it's been handed to the desktop, out of the window (see DragOutHost)
    bool dropArrived;    // handed out, it's been brought back and dropped here: what's dropped came in
    uint dragGeneration; // counts drags, so what the desktop says late about one that's over is ignored

    Widget focusOwner;   // the widget with focus, whether or not the window has it right now
    bool focusShown;     // whether focus got there by keyboard, so should be drawn
    bool windowFocused = true;

    MouseEvent mouseEvent(MouseEventType type, MouseButton button, int clicks) nothrow @nogc
    {
        auto event = MouseEvent(type, button, clicks, pointerX, pointerY);
        event.shift = heldShift;
        event.control = heldControl;
        event.alt = heldAlt;
        event.meta = heldMeta;
        return event;
    }

    /*
        What's at `x`, `y`: the topmost popup there, or the tree -- unless a popup that hides on a
        press elsewhere, or a modal one, is showing, when the rest of the window is out of reach.
        A popup the pointer passes through, like a tooltip, is never what's there. What a popup
        keeps within reach -- a menu's menu bar -- is still there, unless a modal one is showing.
    */
    Widget pickAt(float x, float y) nothrow @nogc
    {
        bool blocked, modal;
        foreach_reverse (p; popups)
        {
            if (p.pointerTransparent)
                continue;
            if (auto hit = p.pick(x, y))
                return hit;
            blocked = blocked || p.autoHide || p.modal;
            modal = modal || p.modal;
        }
        Widget hit;
        if (_titleBar)
            hit = _titleBar.pick(x, y);
        if (!hit)
            hit = _root.pick(x, y);
        if (modal || (blocked && !reachable(hit)))
            return null;
        return hit;
    }

    /// Whether `w` is within what a showing popup keeps within reach of the pointer.
    bool reachable(Widget w, const Popup only = null) nothrow @nogc
    {
        foreach (p; popups)
            if (!only || p is only)
                foreach (r; p._reachable)
                    if (isWithin(w, r))
                        return true;
        return false;
    }

    /*
        A press landed on `target`, which may be nothing: hides the popups over it that hide on a
        press outside them, down to a modal one or the one it's in -- or the one that keeps it
        within reach, which leaves it to that to say what the press does. Whether that's all the
        press does: it was outside any popup, so there's nothing for it to go to.
    */
    bool hidePopupsOver(Widget target)
    {
        bool hid;
        for (ptrdiff_t i = cast(ptrdiff_t) popups.length - 1; i >= 0; i--)
        {
            auto p = popups[i];
            if (p.pointerTransparent)
                continue; // a tooltip over a menu doesn't stop the menu going
            if (p.modal || !p.autoHide || isWithin(target, p) || reachable(target, p))
                break;
            hidePopup(p); // and anything over it
            hid = true;
            i = cast(ptrdiff_t) popups.length; // from the top again, as it's shorter now
        }
        return hid && !target;
    }

    /*
        Tooltips. Resting on a widget with one -- or on something inside it without one of its own
        -- shows it after a moment, below it and in the middle. Moving to another soon after one
        was showing shows the next straight away, so running the pointer along a toolbar reads
        each in turn. A press, a key or a scroll puts it away.
    */
    Popup tooltip;
    Label tooltipText;
    Widget tooltipFor;       // what the pointer's resting on that has one
    Timeline tooltipDelay;
    MonoTime tooltipHiddenAt;

    void tooltipHover(Widget leaf)
    {
        Widget w = leaf;
        while (w && !w.tooltip.length)
            w = w.parent;
        if (w is tooltipFor)
            return;
        const wasShowing = tooltip && tooltip.showing;
        hideTooltip();
        tooltipFor = w;
        if (!w || w.disabled)
            return;
        if (!tooltipDelay)
            tooltipDelay = new Timeline(KeyFrame(Theme.tooltip_delay, { showTooltip(); }));
        const recently = wasShowing || MonoTime.currTime - tooltipHiddenAt < Theme.tooltip_browse_time;
        if (recently)
            showTooltip();
        else
            tooltipDelay.playFromStart();
    }

    void showTooltip()
    {
        if (!tooltipFor || tooltipFor.scene !is this || !tooltipFor.tooltip.length)
            return;
        if (!tooltip)
        {
            tooltipText = new Label("").wrapText(true).maxWidth(Theme.tooltip_max_width);
            tooltip = new Popup(tooltipText).autoHide(false).takesFocus(false).pointerTransparent(true);
            tooltip.styleClass.add("tooltip");
            tooltip.setAccessibleHidden(true); // the widget's description says it already
        }
        tooltipText.setText(tooltipFor.tooltip);
        tooltip.show(tooltipFor, Side.below, 6, Alignment.centre);
    }

    void hideTooltip()
    {
        if (tooltipDelay)
            tooltipDelay.stop();
        if (tooltip && tooltip.showing)
        {
            tooltip.hide();
            tooltipHiddenAt = MonoTime.currTime;
        }
    }

    /// Shows the context menu of `w`, or of the nearest widget round it with one, at `x`, `y`.
    void showContextMenu(Widget w, float x, float y)
    {
        Popup menu;
        while (w && (menu = w.menuForContext()) is null)
            w = w.parent;
        if (w && !w.disabled)
            menu.showAt(w, x, y);
    }

    /// Offers a key nothing took as a shortcut: to the popup with focus, or the tree and its title bar.
    void offerShortcut(ref KeyEvent event)
    {
        auto scope_ = focusScope;
        scope_.offerShortcut(event);
        if (!event.consumed && scope_ is _root && _titleBar)
            _titleBar.offerShortcut(event);
    }

    /*
        A key nothing took, as an action's shortcut: those of the widget with focus and each it's
        in, nearest first, then the window's root's -- unless a modal popup has the focus, which
        keeps the window's shortcuts from going behind it. The first enabled action whose
        shortcut it is is done. See mayfair.actions.
    */
    bool fireAction(ref KeyEvent event)
    {
        bool reachedRoot;
        for (Widget w = focusOwner ? focusOwner : _root; w; w = w.parent)
        {
            reachedRoot |= w is _root;
            foreach (a; w.actions)
                if (a.matches(event) && a.fire())
                {
                    event.consume();
                    return true;
                }
        }
        const modal = focusScope !is _root;
        if (!reachedRoot && !modal && _root)
            foreach (a; _root.actions)
                if (a.matches(event) && a.fire())
                {
                    event.consume();
                    return true;
                }
        return false;
    }

    /// Where Tab moves and shortcuts go: the topmost popup that has focus, or the whole tree.
    Widget focusScope() nothrow @nogc
    {
        foreach_reverse (p; popups)
            if (p.modal || (p.takesFocus && isWithin(focusOwner, p)))
                return p;
        return _root;
    }

    void pointAt(float x, float y)
    {
        pointerX = x;
        pointerY = y;
        pointerInside = true;
    }

    /// Moves focus to the next widget Tab can reach, or the previous one if `direction` is -1.
    void traverse(int direction)
    {
        Widget[] order;
        auto scope_ = focusScope;
        if (scope_ is _root && _titleBar)
            _titleBar.collectTraversable(order); // the bar first, as it's first in the window
        scope_.collectTraversable(order);
        if (!order.length)
            return;
        ptrdiff_t at = -1;
        foreach (i, w; order)
            if (w is focusOwner)
                at = i;
        const n = cast(ptrdiff_t) order.length;
        const next = at < 0 ? (direction > 0 ? 0 : n - 1) : (at + direction + n) % n;
        setFocus(order[next], true);
    }

    /// Brings a widget's focused() and focusVisible() up to date, telling it if they changed.
    void refreshFocus(Widget w)
    {
        const focused = w is focusOwner && windowFocused;
        w.setFocusState(focused, focused && focusShown);
    }

    /// Moves a drag's hover to `leaf` and its ancestors, telling whichever widgets it left and reached.
    void dragHoverOver(Widget leaf)
    {
        if (leaf is dragHovered)
            return;
        // Exits first, deepest first; then entries, outermost first, as for the mouse
        for (auto w = dragHovered; w; w = w.parent)
        {
            if (w.draggedOver && !isWithin(leaf, w))
            {
                w._setDraggedOver(false);
                auto event = dragEvent(DragEventType.exited, dropping);
                event.target = w;
                w.deliver(event);
            }
        }
        dragHovered = leaf;
        dragEnter(leaf);
    }

    void dragEnter(Widget w)
    {
        if (!w || w.draggedOver)
            return;
        dragEnter(w.parent);
        w._setDraggedOver(true);
        auto event = dragEvent(DragEventType.entered, dropping);
        event.target = w;
        w.deliver(event);
    }

    DragEvent dragEvent(DragEventType type, Dragboard board)
    {
        DragEvent event;
        event.type = type;
        event.sceneX = pointerX;
        event.sceneY = pointerY;
        event.dragboard = board ? board : new Dragboard;
        event.gestureSource = dragSource;
        event.shift = heldShift;
        event.control = heldControl;
        event.alt = heldAlt;
        event.meta = heldMeta;
        return event;
    }

    /// Delivers a drag event to `from`, then up the tree until something consumes it.
    void bubble(Widget from, ref DragEvent event)
    {
        event.target = from;
        for (auto w = from; w && !event.consumed;)
        {
            auto next = w.parent;
            w.deliver(event);
            w = next;
        }
    }

    /// Moves the hover to `leaf` and its ancestors, telling whichever widgets it left and reached.
    void hoverOver(Widget leaf)
    {
        if (leaf is hovered)
            return;

        // Exits first, deepest first; then entries, outermost first. JavaFX's order.
        for (auto w = hovered; w; w = w.parent)
        {
            if (w.hover && !isWithin(leaf, w))
            {
                w._setHover(false);
                tell(w, MouseEventType.exited);
            }
        }
        hovered = leaf;
        enter(leaf);
        tooltipHover(leaf);
    }

    void enter(Widget w)
    {
        if (!w || w.hover)
            return;
        enter(w.parent);
        w._setHover(true);
        tell(w, MouseEventType.entered);
    }

    /// Delivers an event to one widget only.
    void tell(Widget w, MouseEventType type)
    {
        auto event = mouseEvent(type, MouseButton.none, 0);
        event.target = w;
        w.deliver(event);
    }

    /*
        Delivers an event to `from`, then up the tree until something consumes it. Each parent is
        read before its child hears the event, so a handler that removes its own widget doesn't cut
        the ancestors out: they were on the way when the event started, as in JavaFX.
    */
    void bubble(Widget from, MouseEventType type, MouseButton button, int clicks)
    {
        auto event = mouseEvent(type, button, clicks);
        event.target = from;
        for (auto w = from; w && !event.consumed;)
        {
            auto next = w.parent;
            w.deliver(event);
            w = next;
        }
    }

    void bubble(E)(ref E event) if (is(E == KeyEvent) || is(E == InputMethodEvent))
    {
        auto from = focusOwner ? focusOwner : _root;
        event.target = from;
        for (auto w = from; w && !event.consumed;)
        {
            auto next = w.parent;
            w.deliver(event);
            w = next;
        }
    }

    enum ulong windowNodeId = 0;
    double sentPointsToWindow = 0;

    /// The node with focus, as AccessKit sees it: the focused widget, or the nearest ancestor it
    /// can see if that one's hidden, or the window if nothing has focus.
    ulong accessibleFocus() nothrow @nogc
    {
        for (auto w = focusOwner; w; w = w.parent)
            if (!w.accessibleHidden)
                return w.accessibleId;
        return windowNodeId;
    }

    void pushChanged(accesskit_tree_update* update, Widget w, bool full)
    {
        if (!w.visible)
            return; // nor is anything under it; it'll all be sent again when it's shown
        if ((full || w.accessibleDirty) && !w.accessibleHidden)
        {
            auto n = w.buildAccessible(update);
            const children = accesskit_node_children(n);
            trace("a11y  node %llu role %d, %zu children, first %llu", w.accessibleId, accesskit_node_role(n),
                  children.length, children.length ? children.values[0] : 0);
            accesskit_tree_update_push_node(update, w.accessibleId, n);
        }
        w.accessibleDirty = false;
        foreach (child; w.children)
            pushChanged(update, cast() child, full);
    }

    static Widget findAccessible(Widget w, ulong id)
    {
        if (w.isAccessibleNode(id))
            return w;
        foreach (child; w.children)
            if (auto found = findAccessible(cast() child, id))
                return found;
        return null;
    }

    static bool isWithin(Widget leaf, Widget ancestor) nothrow @nogc
    {
        for (auto w = leaf; w; w = w.parent)
            if (w is ancestor)
                return true;
        return false;
    }
}

/*
    Where a popup that hides on a press outside it -- a menu, a drop-down's list -- can be shown in
    a window of its own, over the window its scene is in: the App's Window is one. The popup's still
    the scene's, and works in the scene's points, as one drawn in the window does; only where it's
    drawn is different, and the window hands the scene the input that arrives on it.
*/
interface PopupWindows
{
    /// A hidden window to show a popup in. Null if there can't be one: the popup's then drawn in
    /// the scene's window.
    PopupWindow take();

    /// How much room a popup has: the screen's usable size, in the scene's points.
    void screenSize(out float width, out float height) nothrow @nogc;

    /// Where on the screen there's room for popups, in the scene's points from its window's top
    /// left, if the window system says where the window is. Wayland's doesn't, and moves a popup
    /// onto the screen itself.
    bool screenArea(out float x, out float y, out float width, out float height) nothrow @nogc;
}

/// ditto
interface PopupWindow
{
    /// Where a popup drawn in it goes.
    Tvg_Canvas canvas() nothrow @nogc;

    /// Shows it at `x`, `y`, `width` by `height` of the scene's points, or moves it there.
    void place(float x, float y, float width, float height) nothrow @nogc;

    /// Where it is, in the scene's points: where it was put, or where the window system moved it
    /// to keep it on the screen.
    void origin(out float x, out float y) nothrow @nogc;

    /// Hides it, to be taken again for another popup.
    void giveBack() nothrow @nogc;
}

/*
    Where a drag and drop in the app can be taken out of its window, to another app or the
    desktop: the App's Window is one, through its backend's DragOut (see mayfair.dragout).
*/
interface DragOutHost
{
    /*
        Hands the drag going on to the desktop: what's dragged, what a drop may do with it, and
        its picture. `finished` hears, on the UI thread, what the drop did. False if it can't.
    */
    bool startDragOut(Offer offer, const(TransferMode)[] modes, DragImage image, void delegate(TransferMode) finished);
}

/// What a window can be asked to do by the title bar Mayfair draws for it. The App is one.
interface WindowControls
{
    void close();
    void minimise();
    void toggleMaximised();
    bool maximised();
    /// Shows the window system's own menu for the window, at `x`, `y` points in it.
    void showMenu(float x, float y);
    /// Whether the title bar hears the press that moves the window, and starts the move itself with
    /// beginMove() once the press is a drag. If not, the window system has taken the press already.
    bool movesByDrag();
    /// Has the window system move the window by the pointer, while the press that's down lasts.
    bool beginMove();
}
