module mayfair.widgets.breadcrumbs;

import mayfair.layout;
import mayfair.properties;
import mayfair.widgets.button;
import mayfair.widgets.icon;
import mayfair.widgets.layouts;
import mayfair.widgets.menu;
import mayfair.widgets.widget;

/*
    A trail of places, from the first to the one you're in, each a button that goes back to it: a
    file manager's path, a settings page's way down, a document's outline.

        auto trail = new Breadcrumbs();
        trail.onSelected = (size_t i) { goTo(i); };
        trail.add("Home", "user-home-symbolic").add("Documents").add("Letters");

    It fits itself to the room it's given, as GNOME Files' and Finder's do: where they don't all
    fit, the ones nearest the end stay, as they're what's wanted most, and those before them go
    into a "…" button that lists them in a menu. The first stays too, while there's room for it
    beside the last -- where the trail starts (Home, say) is worth keeping in sight -- unless
    keepFirst says otherwise. The last always shows: it's where you are.

    How narrow it can go is the "…" and the last, so what it's in -- a title bar -- can tell how
    much room it needs.

    It's "breadcrumbs", with each place a ".crumb" button, the last ".crumb.current", the "…" a
    ".crumb.crumb-overflow", and the arrows between them ".crumb-separator" icons.
*/
class Breadcrumbs : CustomLayout
{
public:
    /// Called with the index of the crumb clicked, or chosen from the "…" menu: 0 for the first.
    void delegate(size_t index) onSelected;

    this()
    {
        styleClass.add("breadcrumbs");
        _overflow = new MenuButton("…");
        _overflow.styleClass.add("crumb", "crumb-overflow");
        _overflow.setTooltip("The places before these");
        _overflow.setAccessibleText("Earlier places");
        _overflow.setFocusTraversable(false);
        _overflow.setMenu(new ContextMenu());
        _overflowArrow = arrow();
        adopt(_overflow);
        adopt(_overflowArrow);
        // Shown until the first arrange, so they're measured, and then hidden if there's room
    }

    /// Whether the first crumb stays in sight beside the last, while there's room for both.
    mixin(declareProperty!(bool, "keepFirst", "true", q{ childLayoutChanged(); }));

    /// Adds a crumb at the end, with `icon` before its text if one's named. Returns this, so calls chain.
    final Breadcrumbs add(string text, string icon = null)
    {
        auto b = new Button(text);
        b.styleClass.add("crumb");
        if (icon.length)
            b.setGraphic(new Icon(icon));
        b.setFocusTraversable(false);
        const index = _crumbs.length;
        b.onAction({ if (onSelected) onSelected(index); });
        if (_crumbs.length)
        {
            _crumbs[$ - 1].styleClass.remove("current");
            auto a = arrow();
            _arrows ~= a;
            adopt(a);
        }
        b.styleClass.add("current");
        _crumbs ~= b;
        _widths ~= 0;
        adopt(b); // shown, so it's measured: the next arrange says whether it stays
        _menuStale = true;
        childLayoutChanged();
        return this;
    }

    /// Takes every crumb away.
    final void clear()
    {
        foreach (b; _crumbs)
            remove(b);
        foreach (a; _arrows)
            remove(a);
        _crumbs = null;
        _arrows = null;
        _widths = null;
        _menuStale = true;
        childLayoutChanged();
    }

    /// How many crumbs there are.
    final size_t length() const nothrow @nogc { return _crumbs.length; }

    /// The button for crumb `i`: to give it a tooltip, say.
    final Button crumb(size_t i) nothrow @nogc { return _crumbs[i]; }

    /// Whether crumb `i` is in sight, rather than in the "…" menu.
    final bool crumbShown(size_t i) const nothrow @nogc { return i < _crumbs.length && _crumbs[i].visible; }

    /// The "…" button, while some crumbs don't fit.
    final MenuButton overflowButton() nothrow @nogc { return _overflow; }

protected:
    override bool takesChildren() const nothrow @nogc { return false; } // crumbs are added with add()

    override void mounted() nothrow { clipChildren(); }

    override void placeChild(Widget child) nothrow @nogc
    {
        setCell(child, false, true, Pos.centreLeft);
    }

    override void measureContent(float width, float height, out float w, out float h) nothrow @nogc
    {
        measureAll(h);
        Fit fit;
        fitIn(width == width ? width : float.infinity, fit);
        w = fit.width;
    }

    override void arrange(float width, float height) nothrow @nogc
    {
        float h;
        measureAll(h);
        Fit fit;
        fitIn(width, fit);
        // What doesn't fit goes out of sight to the left, where the clip hides it, until the update
        // hides it properly -- at its own width all the same, so it's still measured
        float x = 0;
        void put(Widget w, float cw)
        {
            layoutCell(w, x, 0, cw, height);
            x += cw;
        }
        void away(Widget w, float cw) { layoutCell(w, -100_000, 0, cw, height); }
        const n = _crumbs.length;
        foreach (i; 0 .. n)
            away(_crumbs[i], _widths[i]);
        foreach (a; _arrows)
            away(a, _arrowWidth);
        away(_overflow, overflowWidth);
        away(_overflowArrow, _arrowWidth);
        if (!fit.overflow)
        {
            foreach (i; 0 .. n)
            {
                if (i)
                    put(_arrows[i - 1], _arrowWidth);
                put(_crumbs[i], _widths[i]);
            }
        }
        else
        {
            if (fit.first)
            {
                put(_crumbs[0], _widths[0]);
                put(_arrows[0], _arrowWidth); // the one before the second, which the "…" holds
            }
            put(_overflow, overflowWidth);
            put(_overflowArrow, _arrowWidth);
            foreach (i; fit.from .. n)
            {
                if (i > fit.from)
                    put(_arrows[i - 1], _arrowWidth);
                put(_crumbs[i], _widths[i]);
            }
        }
        // Whether what's shown has to change: in the update, as hiding isn't for the frame
        bool changed = fit.overflow != _overflow.visible;
        foreach (i; 0 .. n)
            changed |= fit.shows(i) != _crumbs[i].visible;
        if (changed)
        {
            _want = fit;
            requestUpdate();
            invalidate(); // a frame for the update to run in
        }
    }

    // Shows what arrange() found fits and hides the rest, from screen readers and the keyboard as
    // well as the eye: arrange() can't, as it's in the frame
    override void update()
    {
        foreach (i, b; _crumbs)
        {
            const on = _want.shows(i);
            if (b.visible != on)
            {
                b.setVisible(on);
                _menuStale = true;
            }
        }
        // The arrows stay shown, put out of sight by arrange() where they're not wanted
        if (_overflow.visible != _want.overflow)
        {
            _overflow.setVisible(_want.overflow);
            _overflowArrow.setVisible(_want.overflow);
        }
        if (_menuStale)
            fillMenu();
    }

private:
    Button[] _crumbs;
    Icon[] _arrows;          // _arrows[i] is before _crumbs[i + 1]
    MenuButton _overflow;
    Icon _overflowArrow;     // after the "…"
    float[] _widths;         // each crumb's width, as last measured while it showed
    float _arrowWidth = 0, _overflowWidth = 0;
    Fit _want;               // what arrange() found fits, for update() to show
    bool _menuStale = true;

    struct Fit
    {
        bool overflow;      // whether there's a "…"
        bool first = true;  // and if so, whether the first shows before it
        size_t from;        // and the crumbs from which one on show after it
        float width = 0;

        bool shows(size_t i) const nothrow @nogc
        {
            return !overflow || (i == 0 ? first : i >= from);
        }
    }

    Icon arrow()
    {
        auto a = new Icon("go-next-symbolic");
        a.styleClass.add("crumb-separator");
        return a;
    }

    // Until it's been measured: about a button's width with "…" in it
    float overflowWidth() const nothrow @nogc { return _overflowWidth > 0 ? _overflowWidth : 28; }

    // Each part's width, kept for while it's hidden and can't be measured
    void measureAll(out float height) nothrow @nogc
    {
        height = 0;
        float w, h;
        foreach (i, b; _crumbs)
            if (b.visible)
            {
                measureCell(b, float.nan, w, h);
                _widths[i] = w;
                if (h > height) height = h;
            }
        foreach (a; _arrows)
            if (a.visible)
            {
                measureCell(a, float.nan, w, h);
                _arrowWidth = w;
                break;
            }
        if (_overflow.visible)
        {
            measureCell(_overflow, float.nan, w, h);
            _overflowWidth = w;
            if (h > height) height = h;
            measureCell(_overflowArrow, float.nan, w, h);
            _arrowWidth = w;
        }
    }

    // Which crumbs fit in `room`
    void fitIn(float room, out Fit fit) const nothrow @nogc
    {
        const n = _crumbs.length;
        fit = Fit.init;
        if (!n)
            return;
        const s = _arrowWidth;
        float all = 0;
        foreach (i; 0 .. n)
            all += _widths[i] + (i > 0 ? s : 0);
        if (all <= room + 0.5f || n == 1)
        {
            fit.width = all;
            return;
        }
        // The last, with the "…" before it; then the first, if it's wanted and there's room;
        // then as many before the last as fit, leaving one at least for the "…" to stand for
        fit.overflow = true;
        fit.first = false;
        fit.from = n - 1;
        float used = overflowWidth + s + _widths[n - 1];
        if (_keepFirst && n > 2 && used + _widths[0] + s <= room + 0.5f)
        {
            fit.first = true;
            used += _widths[0] + s;
        }
        const lowest = fit.first ? 2 : 1;
        while (fit.from > lowest && used + _widths[fit.from - 1] + s <= room + 0.5f)
        {
            fit.from--;
            used += _widths[fit.from] + s;
        }
        fit.width = used;
    }

    // The "…" menu: the crumbs it stands for, the nearest last, as a back button's list is
    void fillMenu()
    {
        _menuStale = false;
        auto menu = new ContextMenu();
        foreach_reverse (i, b; _crumbs)
            if (!b.visible)
                menu.add(new MenuItem(b.text, choosing(i)));
        _overflow.setMenu(menu);
    }

    // Choosing crumb `index`: made here, as a delegate made in a loop shares its variables
    void delegate() choosing(size_t index)
    {
        return { if (onSelected) onSelected(index); };
    }
}
