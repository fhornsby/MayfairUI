module mayfair.widgets.dynamicsidebar;

import mayfair.animation;
import mayfair.layout;
import mayfair.properties;
import mayfair.renderers.thorvg;
import mayfair.theme;
import mayfair.widgets.buttonbase;
import mayfair.widgets.icon;
import mayfair.widgets.input;
import mayfair.widgets.layouts;
import mayfair.widgets.menu : MenuButton;
import mayfair.widgets.scene;
import mayfair.widgets.slider : Orientation;
import mayfair.widgets.splitpane : SplitPane;
import mayfair.widgets.styling;
import mayfair.widgets.titlebar;
import mayfair.widgets.toggle;
import mayfair.widgets.widget;

/*
    A sidebar beside the page, as a file manager's or a settings window's is, that gets out of the
    way when the window's too narrow for both:

        auto split = new DynamicSidebar(places, folder);
        bar.addStart(split.toggleButton);   // shows it again, while it's tucked away
        bar.setSidebar(places).setStartAfterSidebar(true);

    With room, the two sit side by side, the sidebar at its own width and the page taking the rest.
    Narrower than `collapseBelow`, it's `collapsed`: the page has the whole width, and the sidebar
    slides in over it, from the left, when toggleButton is pressed, or showSidebar() is called. It
    slides away again with a press anywhere outside it, Escape, the button again, or -- unless
    hidesOnChoice is turned off -- once something in it is chosen: a place clicked, which takes you
    somewhere the sidebar would only be in the way of.

    Left alone, collapseBelow is the sidebar's width and the most of Theme.sidebar_content_min_width,
    the page's own least width -- its minWidth, or for a SplitPane, its panes' -- and what the title
    bar needs beside the sidebar, if it's the title bar's sidebar: below that, the page would be
    squeezed, or the bar's ends would meet.

    The toggle button shows only while it's collapsed, as GNOME's apps do, and is pressed in while
    the sidebar's out. collapsed can be watched, for what else should change with it:

        split.collapsedProperty.addListener((bool was, bool now) { ... });

    It can be put away by choice too, with room for both, as an editor's file tree is -- the page
    taking the whole width -- with sidebarHidden, or hideSidebar() then; showSidebar() brings it
    back. An app's own button for that, which shows at any width, follows sidebarOut:

        files.selectedProperty.addListener((bool was, bool now) { now ? split.showSidebar() : split.hideSidebar(); });
        split.sidebarOutProperty.addListener((bool was, bool now) { files.setSelected(now); });

    It's "dynamic-sidebar", in :collapsed while it is; the sidebar is in :overlay while it's over
    the page, for a theme to give it a background of its own there, and the button is a
    "sidebar-toggle".
*/
class DynamicSidebar : CustomLayout
{
public:
    this(Widget sidebar = null, Widget content = null)
    {
        styleClass.add("dynamic-sidebar");
        _shadow = new EdgeShadow();
        _toggle = new ToggleButton();
        _toggle.setGraphic(new Icon("sidebar-show-symbolic"));
        _toggle.styleClass.add("sidebar-toggle");
        _toggle.setTooltip("Show Sidebar");
        _toggle.setAccessibleText("Sidebar");
        _toggle.setFocusTraversable(false);
        _toggle.setVisible(false); // only while it's collapsed
        _toggle.onAction({ _toggle.selected ? showSidebar() : hideSidebar(); });
        adopt(_shadow);
        if (content)
            setContent(content);
        if (sidebar)
            setSidebar(sidebar);
    }

    /// What goes down the left.
    mixin(declareProperty!(Widget, "sidebar", "null", q{ showPart(_shownSidebar, _sidebar, true); }));

    /// The page beside it, or under it while it's collapsed.
    mixin(declareProperty!(Widget, "content", "null", q{ showPart(_shownContent, _content, false); }));

    /// The width, in points, below which it's collapsed; NaN, the default, for as worked out above.
    mixin(declareStyleableProperty!(float, "collapseBelow", "collapse-below", "float.nan", q{ childLayoutChanged(); }));

    /// Whether choosing something in the sidebar -- a button in it fired -- slides it away, while it's collapsed.
    mixin(declareProperty!(bool, "hidesOnChoice", "true"));

    /// Whether it's too narrow for the two side by side, and the sidebar's tucked away.
    mixin(declareReadOnlyProperty!(bool, "collapsed", "false", q{ collapsedChanged(); }));

    /// Whether it's put away by choice, with room for both: the page has the whole width. While
    /// it's collapsed, it's away anyway, until it's brought out over the page.
    mixin(declareProperty!(bool, "sidebarHidden", "false", q{ hiddenChanged(); }));

    /*
        Whether the sidebar slides over the page as it comes and goes beside it, rather than the
        page's edge sliding with it: the page takes its new width once, as the slide starts when it
        gets wider and as it ends when it gets narrower, under the sidebar either way. For a page
        that's costly to lay out again, a web page say, which would otherwise be laid out every
        frame of the slide and lag behind it.
    */
    mixin(declareProperty!(bool, "slidesOverContent", "false", q{ childLayoutChanged(); }));

    /// Whether the sidebar's in sight: beside the page, or out over it while it's collapsed.
    mixin(declareReadOnlyProperty!(bool, "sidebarOut", "true"));

    /// Whether the sidebar's in sight: see sidebarOut.
    final bool sidebarShown() const nothrow @nogc { return _collapsed ? _sidebarShown : !_sidebarHidden; }

    /// The button that brings the sidebar out, and puts it away: for the title bar's start.
    final ToggleButton toggleButton() nothrow @nogc { return _toggle; }

    /// Slides the sidebar out over the page, while it's collapsed; or back beside it, if it was
    /// put away while it wasn't (see sidebarHidden).
    final void showSidebar()
    {
        if (!_collapsed)
            return setSidebarHidden(false);
        if (_sidebarShown || !_sidebar)
            return;
        _sidebarShown = true;
        _sidebar.setVisible(true);
        _toggle.setSelected(true);
        if (scene)
            scene.watchPresses(&pressed);
        moveSidebar();
    }

    /// Slides it away again: from over the page, or, with room for both, from beside it, giving
    /// the page the whole width (see sidebarHidden).
    final void hideSidebar()
    {
        if (!_collapsed)
            return setSidebarHidden(true);
        if (!_sidebarShown)
            return;
        _sidebarShown = false;
        _toggle.setSelected(false);
        if (scene)
            scene.unwatchPresses(&pressed);
        moveSidebar();
    }

    /// Out if it's away, and away if it's out.
    final void toggleSidebar()
    {
        sidebarShown ? hideSidebar() : showSidebar();
    }

    /*
        The width it collapses below: collapseBelow if it's set, and otherwise worked out from the
        sidebar's width and what's beside it, as above.
    */
    final float collapseWidth() nothrow @nogc
    {
        if (_collapseBelow == _collapseBelow)
            return _collapseBelow;
        float beside = Theme.sidebar_content_min_width;
        if (_content)
        {
            const own = _content.minWidth;
            if (own == own && own > beside)
                beside = own;
            if (auto split = cast(SplitPane) _content)
                if (split.orientation == Orientation.horizontal && split.leastLength > beside)
                    beside = split.leastLength;
        }
        if (auto bar = scene ? scene.titleBar : null)
            if (bar.sidebar is _sidebar && bar.leastWidthBeside > beside)
                beside = bar.leastWidthBeside;
        return _sidebarWidth + beside;
    }

protected:
    override bool takesChildren() const nothrow @nogc { return false; } // its parts are set by name

    override void mounted() nothrow { clipChildren(); } // the sidebar slides in from outside it

    override void placeChild(Widget child) nothrow @nogc
    {
        setCell(child, true, true, Pos.topLeft);
    }

    override void childRemoved(Widget child)
    {
        if (_reordering)
            return; // only being put back in order
        if (child is _shownSidebar)
            _shownSidebar = null;
        if (child is _shownContent)
            _shownContent = null;
    }

    override void measureContent(float width, float height, out float w, out float h) nothrow @nogc
    {
        float sw = 0, sh = 0, cw = 0, ch = 0;
        measureSidebar(sw, sh);
        if (_content)
            measureCell(_content, float.nan, cw, ch);
        w = sw + cw;
        h = sh > ch ? sh : ch;
    }

    override void arrange(float width, float height) nothrow @nogc
    {
        float sw, sh;
        measureSidebar(sw, sh);
        /*
            Tucked away, it comes back only once there's room for what it needed while it was out.
            What's beside it can need less with it tucked away -- an app that moves the sidebar's
            heading into the title bar while it's out, say, and out of it while it's not -- and
            between the two it would be put away and brought back every frame.
        */
        float threshold = collapseWidth();
        if (!_collapsed)
            _neededOut = threshold;
        else if (_neededOut > threshold)
            threshold = _neededOut;
        const collapse = width < threshold;
        if (collapse != _collapsed && collapse != _wantCollapsed)
        {
            // Said in the update, where listeners can run; laid out as it will be from now
            _wantCollapsed = collapse;
            requestUpdate();
            invalidate(); // a frame for the update to run in
        }
        else if (collapse == _collapsed)
            _wantCollapsed = collapse;
        const shadow = Theme.sidebar_shadow_width;
        if (!_positioned)
        {
            _docked = _out = _contentDocked = collapse || _sidebarHidden ? 0 : 1;
            _positioned = true;
        }
        const inset = sw * (_slidesOverContent ? _contentDocked : _docked);
        const x = -(sw + shadow) * (1 - _out);
        if (_content)
            layoutCell(_content, inset, 0, width > inset ? width - inset : 0, height);
        if (_sidebar)
            layoutCell(_sidebar, x, 0, sw, height);
        const strength = _out * (1 - _docked);
        layoutCell(_shadow, strength > 0 ? x + sw : -shadow, 0, shadow, height);
        if (_shadow.strength != strength)
        {
            _shadow.strength = strength;
            _shadow.invalidate();
        }
    }

    // Collapsed, or not, as arrange() found; and the sidebar out or away to match
    override void update()
    {
        if (_wantCollapsed != _collapsed)
            _setCollapsed(_wantCollapsed);
    }

    override void handleKey(ref KeyEvent event)
    {
        if (event.type == KeyEventType.pressed && event.code == KeyCode.escape && _collapsed && _sidebarShown)
        {
            hideSidebar();
            event.consume();
        }
    }

    // Something in the sidebar fired: a place chosen, so out of the way it goes
    override void descendantFired(Widget source)
    {
        if (!_hidesOnChoice || !_collapsed || !_sidebarShown || !within(source, _sidebar))
            return;
        if (cast(MenuButton) source)
            return; // its menu's still to come
        hideSidebar();
    }

    override void unmounted()
    {
        if (_sidebarShown && scene)
            scene.unwatchPresses(&pressed);
        if (_slide) _slide.stop();
        _positioned = false;
    }

private:
    Widget _shownSidebar, _shownContent;
    EdgeShadow _shadow;
    ToggleButton _toggle;
    Transition _slide;
    float _out, _docked; // visible fraction, and fraction of sidebar width reserved beside the page
    float _contentDocked; // the fraction the page is narrowed by, with slidesOverContent: 0 or 1
    bool _positioned;
    float _sidebarWidth = 0;    // as last measured while it showed
    bool _sidebarShown;         // out over the page, while collapsed
    bool _wantCollapsed;        // what arrange() found, for update() to say
    float _neededOut = 0;       // the width it collapsed below, as last worked out while it wasn't
    bool _reordering;           // taking parts out to put them back in draw order

    // Puts `now` in place of `shown`, and everything in draw order: the content, the shadow over
    // it, and the sidebar over both
    void showPart(ref Widget shown, Widget now, bool isSidebar)
    {
        if (shown is now)
            return;
        if (shown)
            remove(shown);
        shown = now;
        _reordering = true;
        scope (exit) _reordering = false;
        foreach (w; [_shownContent, cast(Widget) _shadow, _shownSidebar])
            if (w)
            {
                if (w.parent is this)
                    remove(w);
                adopt(w);
            }
        if (isSidebar && now)
            now.setVisible(sidebarShown);
        childLayoutChanged();
    }

    // The sidebar's width, kept for while it's hidden and can't be measured
    void measureSidebar(out float w, out float h) nothrow @nogc
    {
        w = h = 0;
        if (!_sidebar)
            return;
        if (_sidebar.visible)
        {
            measureCell(_sidebar, float.nan, w, h);
            _sidebarWidth = w;
        }
        else
            w = _sidebarWidth;
    }

    void collapsedChanged()
    {
        pseudoClassStateChanged(pseudo!"collapsed", _collapsed);
        _toggle.setVisible(_collapsed);
        if (_sidebarShown && scene)
            scene.unwatchPresses(&pressed);
        _sidebarShown = false;
        _toggle.setSelected(false);
        if (_sidebar)
        {
            pseudoClassChanged(_sidebar, pseudo!"overlay", _collapsed);
            _sidebar.setVisible(true);
        }
        moveSidebar();
    }

    void hiddenChanged()
    {
        if (!_collapsed)
        {
            if (_sidebar && !_sidebarHidden)
                _sidebar.setVisible(true);
            moveSidebar();
        }
    }

    void moveSidebar()
    {
        _setSidebarOut(sidebarShown);
        if (_slide)
            _slide.stop();
        if (!_positioned)
        {
            // Not laid out yet: there's nowhere to slide from, and the first arrange() puts it
            // where it belongs. (Sliding from the unset NaNs left the page with no width.)
            if (_sidebar) _sidebar.setVisible(sidebarShown);
            childLayoutChanged();
            return;
        }
        const fromOut = _out, fromDock = _docked;
        const toOut = sidebarShown ? 1f : 0f, toDock = _collapsed || _sidebarHidden ? 0f : 1f;
        // Over the page, it's as wide as it'll be from the start if that's wider, under the
        // sidebar on its way out; if narrower, not until the end, the sidebar covering it till then
        const pageNarrows = toDock > _contentDocked;
        if (!pageNarrows)
            _contentDocked = toDock;
        if (fromOut == toOut && fromDock == toDock)
        {
            _contentDocked = toDock;
            if (_sidebar) _sidebar.setVisible(sidebarShown);
            childLayoutChanged();
            return;
        }
        _slide = new Transition(Theme.sidebar_slide_time, (double t) {
            _out = cast(float)(fromOut + (toOut - fromOut) * t);
            _docked = cast(float)(fromDock + (toDock - fromDock) * t);
            childLayoutChanged();
        }).interpolator(Interpolator.easeBoth);
        _slide.onFinished({
            if (_sidebar && !sidebarShown) _sidebar.setVisible(false);
            if (pageNarrows)
            {
                _contentDocked = toDock;
                childLayoutChanged();
            }
        });
        _slide.play();
    }

    // A press anywhere in the window while the sidebar's out: outside it, it slides away, and the
    // press does nothing else
    bool pressed(Widget target)
    {
        if (!_sidebarShown)
            return false;
        if (within(target, _sidebar) || within(target, _toggle))
            return false; // the toggle puts it away itself
        hideSidebar();
        return true;
    }

    static bool within(Widget w, Widget ancestor) nothrow @nogc
    {
        if (!ancestor)
            return false;
        for (auto a = w; a; a = a.parent)
            if (a is ancestor)
                return true;
        return false;
    }
}

// The shadow the sidebar casts on the page while it's over it: dark at its edge, fading out
private final class EdgeShadow : Widget
{
    float strength = 0;

    this()
    {
        styleClass.add("sidebar-shadow");
    }

    override void mounted() nothrow { _strip = addPaint(); }

    override void paint(float x, float y, float w, float h) nothrow @nogc
    {
        if (!_strip)
            return;
        tvg_shape_reset(_strip);
        if (strength <= 0 || w <= 0)
            return;
        tvg_shape_append_rect(_strip, x, y, w, h, 0, 0, true);
        auto g = tvg_linear_gradient_new();
        tvg_linear_gradient_set(g, x, y, x + w, y);
        const a = cast(ubyte)(Theme.sidebar_shadow_alpha * strength);
        Tvg_Color_Stop[3] stops = [Tvg_Color_Stop(0, 0, 0, 0, a), Tvg_Color_Stop(0.35f, 0, 0, 0, cast(ubyte)(a / 3)),
                                   Tvg_Color_Stop(1, 0, 0, 0, 0)];
        tvg_gradient_set_color_stops(g, stops.ptr, 3);
        tvg_shape_set_gradient(_strip, g);
    }

private:
    Tvg_Paint _strip;
}
