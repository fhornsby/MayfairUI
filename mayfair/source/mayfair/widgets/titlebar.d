module mayfair.widgets.titlebar;

import std.algorithm : canFind, splitter;
import std.string : indexOf, strip;
import mayfair.accessibility;
import mayfair.layout;
import mayfair.properties;
import mayfair.widgets.button;
import mayfair.widgets.dynamicsidebar : DynamicSidebar;
import mayfair.widgets.buttonbase;
import mayfair.widgets.icon;
import mayfair.widgets.input;
import mayfair.widgets.label;
import mayfair.widgets.layouts;
import mayfair.widgets.scene;
import mayfair.widgets.styling;
import mayfair.widgets.widget;

/*
    The bar along the top of a window, drawn by the app rather than the desktop: its title, the
    window's buttons, and whatever the app puts in it -- as the Candle apps put a toolbar there,
    and GNOME's put buttons and tabs in a header bar.

        auto bar = new TitleBar("Documents")
            .addStart(new Button().graphic(new Icon("document-open-symbolic")).tooltip("Open"))
            .addEnd(new MenuButton().graphic(new Icon("open-menu-symbolic")).menu(appMenu));
        scene.titleBar(bar);

    Given one, a window draws its own decorations whatever the desktop is. Without one, the desktop
    draws them where it will, and Mayfair draws a plain one where it won't (see
    mayfair.windowing.backend).

    The title is in the middle of the window, as GNOME's is, whatever's at either end -- moved
    aside only if they'd cover it. titleWidget puts something else there: a search field, or tabs.
    Dragging the bar anywhere that isn't a control moves the window, double clicking it maximises
    or restores it, and a secondary click shows the window's own menu. The minimise, maximise and
    close buttons are where the desktop's settings put them (GNOME's button-layout), at the end
    unless they say otherwise.

    Its style class is "title-bar", with :backdrop while the window doesn't have focus, as GNOME
    fades its title bars.

    Given the window's `sidebar`, it can run the sidebar up to the top of the window, as the
    Candle apps do: the first `sidebar-layers` layers of its background are drawn over the sidebar only, and
    the rest beside it, following the sidebar as it's resized, hidden and shown. So a theme can
    give the bar the sidebar's colour where it's over the sidebar, and its frosted glass too, with
    backdrop-blur, which blurs behind those layers only:

        .title-bar {
            background-colour: var(--sidebar), var(--page);
            sidebar-layers: 1;
            backdrop-blur: true;
        }

    Its parts are `.fixed-start` (see addFixedStart), `.start`, `.end` and `.title`, and the
    window buttons are `.window-button`s, each `.minimise`, `.maximise` or `.close` too.
*/
class TitleBar : CustomLayout
{
public:
    this(string title = null)
    {
        styleClass.add("title-bar");
        _fixedStart = new Row();
        _fixedStart.styleClass.add("fixed-start");
        _fixedStart.setAlignment(Pos.centreLeft);
        _start = new Row();
        _start.styleClass.add("start");
        _start.setAlignment(Pos.centreLeft);
        _end = new Row();
        _end.styleClass.add("end");
        _end.setAlignment(Pos.centreRight);
        _titleLabel = new Label(title);
        _titleLabel.styleClass.add("title");
        _centre = new Centre();
        _centre.add(_titleLabel);
        adopt(_fixedStart);
        adopt(_start);
        adopt(_centre);
        adopt(_end);
        _title = title;
        addWindowButtons();
    }

    /// What it says in the middle: the window's title, unless titleWidget says otherwise.
    mixin(declareProperty!(string, "title", "null", q{ _titleLabel.setText(_title); }));

    /// Something in the middle in the title's place: a search field, a set of tabs. Null for the title.
    mixin(declareProperty!(Widget, "titleWidget", "null", q{ showTitleWidget(); }));

    /*
        The window's sidebar, down its left side, which the first sidebar-layers of the bar's
        background follow (see above). Null for none, or while there isn't one: the whole bar's
        background is then the layers after those.
    */
    mixin(declareProperty!(Widget, "sidebar", "null", q{ invalidate(); }));

    /*
        Whether what's at its start starts where the sidebar ends, rather than at the window's
        edge: back and forward buttons over the page they're for, as Finder and GNOME Files have
        them. They follow the sidebar as it's resized, hidden and shown, and as a DynamicSidebar
        tucks it away, when they move to the edge.
    */
    mixin(declareProperty!(bool, "startAfterSidebar", "false", q{ childLayoutChanged(); }));

    /// How many of its background's layers, from the first, are drawn over the sidebar: 0 for none.
    mixin(declareStyleableProperty!(float, "sidebarLayers", "sidebar-layers", "0", q{ invalidate(); }));

    /*
        Its background's layers, as drawn: those over the sidebar to its right edge, and the rest
        from there on -- when it has a sidebar, and sidebar-layers says which. Those after it are
        inset from the sidebar's edge rather than the bar's, so a page of columns can carry each on
        up into the bar, following the sidebar as it's hidden and shown: a list 320 wide beside
        the sidebar, then a line, then what's open,

            background-colour: var(--sidebar), var(--page), var(--divider), var(--conversation);
            background-insets: 0, 0, 0 0 0 319, 0 0 0 320;
    */
    override Insets backgroundInsets(size_t layer, float width) const nothrow @nogc
    {
        auto ins = super.backgroundInsets(layer, width);
        if (!_sidebar || _sidebarLayers < 1)
            return ins;
        if (layer < cast(size_t) _sidebarLayers)
        {
            const right = width - sidebarEdge;
            if (right > ins.right)
                ins.right = right;
        }
        else
            ins.left += sidebarEdge;
        return ins;
    }

    /// Whether it shows the minimise, maximise and close buttons.
    mixin(declareProperty!(bool, "showWindowButtons", "true", q{
        foreach (b; _windowButtons)
            b.setVisible(_showWindowButtons && b._wanted);
    }));

    /*
        What goes at its start, and at its end, as a view says it: one widget each, a Row of
        buttons, say, put there as addStart() and addEnd() put them, and taken away again if
        another's set.

            <TitleBar title="Notes">
                <atStart><Button iconName="sidebar-show-symbolic"/></atStart>
                <atEnd><Row><Button text="Share"/></Row></atEnd>
            </TitleBar>
    */
    mixin(declareProperty!(Widget, "atStart", "null", q{ replace(_start, shownAtStart, _atStart, true); }));

    /// ditto
    mixin(declareProperty!(Widget, "atEnd", "null", q{ replace(_end, shownAtEnd, _atEnd, false); }));

    /// Adds `w` at the start, after what's there. Returns this, so calls chain.
    final TitleBar addStart(Widget w)
    {
        _start.add(w);
        if (_startButtonsFirst)
        {
            // The window buttons that go at the start stay first
            foreach (b; _windowButtons)
                if (b.parent is _start)
                {
                    _start.remove(b);
                    _start.add(b);
                }
        }
        return this;
    }

    /*
        Adds `w` at the very start, after what's there, where it stays as the sidebar's hidden and
        shown, even with startAfterSidebar: the sidebar's own button, say, so the pointer's still
        on it to click it again. What addStart() puts there comes after it.
    */
    final TitleBar addFixedStart(Widget w)
    {
        _fixedStart.add(w);
        return this;
    }

    /// Adds `w` at the end, before the window buttons that go there.
    final TitleBar addEnd(Widget w)
    {
        _end.add(w);
        foreach (b; _windowButtons)
            if (b.parent is _end)
            {
                _end.remove(b);
                _end.add(b);
            }
        return this;
    }

private:
    float sidebarEdge = 0;
    Widget shownAtStart, shownAtEnd; // what atStart and atEnd last put there

    void replace(Row row, ref Widget shown, Widget now, bool start)
    {
        if (shown is now)
            return;
        if (shown && shown.parent is row)
            row.remove(shown);
        shown = now;
        if (now)
        {
            if (start)
                addStart(now);
            else
                addEnd(now);
        }
    }

protected:
    override bool takesChildren() const nothrow @nogc { return false; }

    // Where the sidebar ends, from its left: drawn again when that moves, or the sidebar goes
    override void beforeArranging(float x, float y, float w, float h) nothrow @nogc
    {
        float edge = 0;
        // A DynamicSidebar's, tucked away or out over the page, isn't beside the bar
        auto dynamic = _sidebar ? cast(DynamicSidebar) _sidebar.parent : null;
        if (_sidebar && _sidebar.visible && !(dynamic && dynamic.collapsed))
        {
            const b = _sidebar.boundsInScene;
            if (b.width > 0)
                edge = b.maxX - x;
        }
        edge = edge < 0 ? 0 : edge > w ? w : edge;
        if (edge != sidebarEdge)
        {
            sidebarEdge = edge;
            invalidate();
            if (_startAfterSidebar)
                arrangeNeeded = true; // the start moves with it
        }
    }

    override void placeChild(Widget child) nothrow @nogc
    {
        setCell(child, false, true, Pos.centreLeft);
    }

    override void measureContent(float width, float height, out float w, out float h) nothrow @nogc
    {
        float fw, fh, sw, sh, cw, ch, ew, eh;
        measureCell(_fixedStart, float.nan, fw, fh);
        measureCell(_start, float.nan, sw, sh);
        measureCell(_centre, float.nan, cw, ch);
        measureCell(_end, float.nan, ew, eh);
        w = fixedRoom(fw) + sw + cw + ew + 2 * gap;
        h = sh > ch ? sh : ch;
        if (eh > h) h = eh;
        if (fh > h) h = fh;
    }

    /*
        The least it can be squeezed to, in points, padding and all: both ends, and the middle as
        narrow as what's in it goes. The window's kept at least this wide (see Window), so the ends
        never meet, whatever's put in them.
    */
    public final float leastWidth() const nothrow @nogc { return _leastWidth; }

    /*
        The same, less the sidebar, when the start's after it: what it needs beside the sidebar.
        For a DynamicSidebar, which tucks the sidebar away below the width it needs both.
    */
    public final float leastWidthBeside() const nothrow @nogc { return _leastWidthBeside; }

    override void arrange(float width, float height) nothrow @nogc
    {
        float fw, fh, sw, sh, cw, ch, ew, eh;
        measureCell(_fixedStart, float.nan, fw, fh);
        measureCell(_start, float.nan, sw, sh);
        measureCell(_end, float.nan, ew, eh);
        // After the sidebar, if it says so, as far in from its edge as it otherwise is from the
        // window's: the bar's left padding. (Right on the edge, the first button touched it.)
        // Never over what stays at the very start.
        const padLeft = YGNodeLayoutGetPadding(node, YGEdgeLeft);
        const fixed = fixedRoom(fw);
        float offset = _startAfterSidebar && sidebarEdge > fixed ? sidebarEdge : fixed;
        _leastWidthBeside = sw + ew + 2 * gap + minCellWidth(_centre)
                          + padLeft + YGNodeLayoutGetPadding(node, YGEdgeRight);
        // A sidebar that can't be tucked away is always beside it, and the window can't go narrower
        auto dynamic = _sidebar ? cast(DynamicSidebar) _sidebar.parent : null;
        _leastWidth = _leastWidthBeside + (dynamic ? fixed : offset);
        measureCell(_centre, float.nan, cw, ch);
        layoutCell(_fixedStart, 0, 0, fw, height);
        layoutCell(_start, offset, 0, sw, height);
        sw += offset;
        layoutCell(_end, width - ew, 0, ew, height);
        // In the middle of the whole bar, unless that would cover either end
        const left = sw + gap, right = width - ew - gap;
        const room = right - left;
        if (cw > room)
            cw = room > 0 ? room : 0;
        float x = (width - cw) / 2;
        if (x < left) x = left;
        if (x + cw > right) x = right - cw;
        layoutCell(_centre, x, 0, cw, height);
    }

    override void handleMouse(ref MouseEvent event)
    {
        auto controls = scene ? scene.windowControls : null;
        if (!controls)
            return;
        // A drag from a press on the bar moves the window, once it's gone further than a hand
        // shakes during a double click (GTK's drag threshold)
        if (event.type == MouseEventType.dragged && _movePending)
        {
            enum threshold = 8;
            const dx = event.sceneX - _pressX, dy = event.sceneY - _pressY;
            if (dx * dx + dy * dy >= threshold * threshold)
            {
                _movePending = false;
                controls.beginMove();
            }
            event.consume();
            return;
        }
        if (event.type == MouseEventType.released)
            _movePending = false;

        // A press anywhere that isn't a control is the window's: its menu for the secondary
        // button, and maximising on a double click of the primary one. A single press of it
        // might be the start of a move -- or, where the window system takes the press to move
        // the window, has already been one
        if (event.type != MouseEventType.pressed || !isDragArea(event.target))
            return;
        if (event.button == MouseButton.secondary)
        {
            controls.showMenu(event.sceneX, event.sceneY);
            event.consume();
        }
        else if (event.button == MouseButton.primary && event.clickCount == 2)
        {
            _movePending = false;
            controls.toggleMaximised();
            event.consume();
        }
        else if (event.button == MouseButton.primary && controls.movesByDrag())
        {
            _movePending = true;
            _pressX = event.sceneX;
            _pressY = event.sceneY;
            event.consume();
        }
    }

package(mayfair):
    /// Whether a press at `x`, `y`, in the window, is on the bar where there's no control:
    /// somewhere to drag the window by.
    bool dragsWindowAt(float x, float y) nothrow @nogc
    {
        auto hit = pick(x, y);
        return hit && isDragArea(hit);
    }

    /// Whether a press at `w` -- what's under the pointer -- is on the bar itself rather than a
    /// control in it: somewhere to drag the window by.
    bool isDragArea(Widget w) nothrow @nogc
    {
        for (auto a = w; a && a !is this; a = a.parent)
            if (a.focusTraversable || cast(ButtonBase) a || a.acceptsTextInput)
                return false;
        return true;
    }

    /// The window was maximised or restored: the button says which it does now.
    void windowMaximised(bool on)
    {
        foreach (b; _windowButtons)
            if (b._kind == WindowButton.Kind.maximise)
                b.showMaximised(on);
    }

    /// The window gained or lost focus.
    void windowFocused(bool on)
    {
        pseudoClassStateChanged(pseudo!"backdrop", !on);
    }

private:
    enum gap = 12; // points kept between the title and either end
    Row _fixedStart, _start, _end;
    Stack _centre;
    float _leastWidth = 0, _leastWidthBeside = 0;
    Label _titleLabel;
    Widget _shownTitleWidget;
    WindowButton[] _windowButtons;
    bool _startButtonsFirst;
    bool _movePending;     // the primary button went down on the bar, and a drag would move the window
    float _pressX, _pressY; // where, in the window

    // The room what stays at the start takes, with the start's own gap after it: none if it's empty
    float fixedRoom(float width) const nothrow @nogc
    {
        if (width <= 0)
            return 0;
        const between = _start.spacing;
        return width + (between > 0 ? between : 0);
    }

    void showTitleWidget()
    {
        if (_shownTitleWidget)
            _centre.remove(_shownTitleWidget);
        _shownTitleWidget = _titleWidget;
        _titleLabel.setVisible(_titleWidget is null);
        if (_titleWidget)
            _centre.add(_titleWidget);
    }

    // The desktop's button layout: "minimize,maximize:close" and the like -- what's before the
    // colon at the start, after it at the end
    void addWindowButtons()
    {
        const layout = buttonLayout();
        const colon = layout.indexOf(':');
        const startPart = colon >= 0 ? layout[0 .. colon] : "";
        const endPart = colon >= 0 ? layout[colon + 1 .. $] : layout;
        addButtons(startPart, _start);
        addButtons(endPart, _end);
    }

    void addButtons(const(char)[] part, Row box)
    {
        foreach (name; part.splitter(','))
        {
            WindowButton.Kind kind;
            switch (name.strip)
            {
                case "minimize": kind = WindowButton.Kind.minimise; break;
                case "maximize": kind = WindowButton.Kind.maximise; break;
                case "close":    kind = WindowButton.Kind.close; break;
                default: continue; // appmenu, icon, spacer: not buttons of the window's
            }
            auto b = new WindowButton(kind);
            _windowButtons ~= b;
            box.add(b);
            if (box is _start)
                _startButtonsFirst = true;
        }
    }
}

/// One of the window's own buttons in a title bar.
final class WindowButton : Button
{
public:
    enum Kind { minimise, maximise, close }

    this(Kind kind)
    {
        _kind = kind;
        styleClass.remove("button");
        styleClass.add("window-button");
        static immutable kinds = ["minimise", "maximise", "close"];
        styleClass.add(kinds[kind]); // for a theme to tell them apart: Candle's traffic lights, say
        setFocusTraversable(false);
        static immutable icons = ["window-minimize-symbolic", "window-maximize-symbolic", "window-close-symbolic"];
        static immutable names = ["Minimise", "Maximise", "Close"];
        setGraphic(new Icon(icons[kind]));
        setAccessibleText(names[kind]);
        setTooltip(names[kind]);
    }

    override void fire()
    {
        auto controls = scene ? scene.windowControls : null;
        if (controls)
            final switch (_kind)
            {
                case Kind.minimise: controls.minimise(); break;
                case Kind.maximise: controls.toggleMaximised(); break;
                case Kind.close:    controls.close(); break;
            }
        super.fire();
    }

package:
    Kind _kind;
    bool _wanted = true;

    void showMaximised(bool on)
    {
        (cast(Icon) graphic).setIconName(on ? "window-restore-symbolic" : "window-maximize-symbolic");
        setAccessibleText(on ? "Restore" : "Maximise");
        setTooltip(on ? "Restore" : "Maximise");
    }
}

/*
    Which window buttons the desktop puts where, as mayfair.desktop finds it: GNOME's
    button-layout, today. Minimise, maximise and close at the end if nothing says, which is where
    they always are on Candle. Read once, as the icon theme is.
*/
private string buttonLayout()
{
    import mayfair.desktop : Desktop;
    static string layout;
    if (!layout.length)
        layout = Desktop.settings.buttonLayout;
    return layout;
}

/*
    The middle of the bar, clipped to itself: given less room than what's in it wants, that's
    squeezed if it can be, and cut off if it can't, rather than drawn over the buttons either side.
*/
private final class Centre : Stack
{
    override void mounted() nothrow { clipChildren(); }
}
