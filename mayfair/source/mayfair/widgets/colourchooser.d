module mayfair.widgets.colourchooser;

import std.format : format;
import std.math : atan2, cos, floor, PI, sin, sqrt;
import mayfair.accessibility;
import mayfair.css.value : fromHsb, toHsb;
import mayfair.layout;
import mayfair.properties;
import mayfair.renderers.thorvg;
import mayfair.theme;
import mayfair.widgets.button;
import mayfair.widgets.buttonbase;
import mayfair.widgets.grid;
import mayfair.widgets.icon;
import mayfair.widgets.input;
import mayfair.widgets.label;
import mayfair.widgets.layouts;
import mayfair.widgets.menu;
import mayfair.widgets.popup;
import mayfair.widgets.slider;
import mayfair.widgets.styling;
import mayfair.widgets.textfield;
import mayfair.widgets.widget;

/*
    A colour to choose, as macOS's Colours panel has it: a wheel of every hue and how strong it
    is, a slider for how bright, and another for how opaque if it's asked for; the colour itself,
    an eyedropper to take one from anywhere on the screen, and its hex code to type; and a row of
    swatches kept for later.

        auto chooser = new ColourChooser(Colour(0, 122, 255));
        chooser.colourProperty.addListener((Colour was, Colour now) { fill = now; });

    The colour changes as it's dragged about, not once it's let go of. The hue and strength are
    the wheel's (ColourWheel, which works on its own too), round it from red at the right and out
    from white in the middle; brightness darkens the wheel with it. A grey keeps the hue it had,
    so dragging the brightness down to black and back up comes back to the same colour.

    The swatches are the app's to keep between runs: `swatches` is them, up to twenty, and a click
    on an empty one keeps the colour there; on a kept one, chooses it; and its context menu removes
    it. The eyedropper asks the desktop (see pickScreenColour), and is there on Linux and the BSDs.

    Its style class is "colour-chooser", made of a ColourWheel (".colour-wheel"), ColourSliders for
    the `.brightness` and `.opacity`, a `.colour-well` showing the colour, the `.eyedropper`, the
    `.hex` field, and the `.swatches`, each a `.swatch` (:empty until it's kept one) with a `.chip`
    of its colour in it.
*/
class ColourChooser : Column
{
public:
    /// A chooser on `colour`.
    this(Colour colour = Colour(0, 122, 255))
    {
        styleClass.add("colour-chooser");
        build();
        setColour(colour);
    }

    /// The colour chosen.
    mixin(declareProperty!(Colour, "colour", "Colour.init", q{ colourChanged(); }));

    /// Whether how opaque it is can be chosen too: an opacity slider, and the hex code's alpha.
    mixin(declareProperty!(bool, "showAlpha", "false", q{ alphaShown(); }));

    /// Colours kept for later, at most twenty: the app's, to keep between runs.
    mixin(declareProperty!(Colour[], "swatches", "null", q{ showSwatches(); }));

    /// The colour's hex code: "#007AFF", or "#007AFF80" with its alpha while showAlpha is.
    final string hex() const
    {
        return hexOf(_colour, _showAlpha);
    }

    /// `c` as "#RRGGBB", or "#RRGGBBAA" with `alpha`.
    static string hexOf(Colour c, bool alpha = false)
    {
        return alpha ? format!"#%02X%02X%02X%02X"(c.r, c.g, c.b, c.a) : format!"#%02X%02X%02X"(c.r, c.g, c.b);
    }

    /// The colour a hex code is: "#RGB", "#RRGGBB" or "#RRGGBBAA", the # optional. False if it
    /// isn't one.
    static bool parseHex(string text, out Colour c)
    {
        import std.ascii : isHexDigit;
        import std.conv : to;
        import std.string : strip;
        auto t = text.strip;
        if (t.length && t[0] == '#')
            t = t[1 .. $];
        foreach (ch; t)
            if (!isHexDigit(ch))
                return false;
        ubyte at(size_t i, size_t n) { return cast(ubyte)(n == 1 ? t[i .. i + 1].to!uint(16) * 17 : t[i .. i + 2].to!uint(16)); }
        switch (t.length)
        {
            case 3: c = Colour(at(0, 1), at(1, 1), at(2, 1)); return true;
            case 6: c = Colour(at(0, 2), at(2, 2), at(4, 2)); return true;
            case 8: c = Colour(at(0, 2), at(2, 2), at(4, 2), at(6, 2)); return true;
            default: return false;
        }
    }

    /// The wheel, the sliders and the hex field, for their own settings.
    final ColourWheel wheel() nothrow @nogc { return _wheel; }

private:
    ColourWheel _wheel;
    ColourSlider _brightness, _opacity;
    Widget _well;
    Button _eyedropper;
    TextField _hexField;
    Grid _swatchGrid;
    Swatch[20] _cells;
    double _h = 0, _s = 0, _v = 0; // what the parts show: kept, so a grey keeps its hue
    bool _showing;                  // while the parts are being made to show the colour

    void build()
    {
        _wheel = new ColourWheel();
        _wheel.hueProperty.addListener((double was, double now) { moved(); });
        _wheel.saturationProperty.addListener((double was, double now) { moved(); });
        add(_wheel);

        _brightness = new ColourSlider(0, 1, 1);
        _brightness.styleClass.add("brightness");
        _brightness.setAccessibleText("Brightness");
        _brightness.setBlockIncrement(0.05);
        _brightness.valueProperty.addListener((double was, double now) { moved(); });
        add(_brightness);

        _opacity = new ColourSlider(0, 1, 1);
        _opacity.styleClass.add("opacity");
        _opacity.setAccessibleText("Opacity");
        _opacity.setBlockIncrement(0.05);
        _opacity.setCheckered(true);
        _opacity.valueProperty.addListener((double was, double now) { moved(); });
        add(_opacity);

        auto row = new Row().styleClass("colour-row");
        row.setAlignment(Pos.centreLeft);
        _well = new Widget().styleClass("colour-well");
        _well.setAccessibleRole(AccessibleRole.colourWell);
        _well.setAccessibleText("Colour");
        row.add(_well);
        _eyedropper = new Button().graphic(new Icon("color-select-symbolic")).styleClass("eyedropper");
        _eyedropper.setAccessibleText("Pick a colour from the screen");
        _eyedropper.setTooltip("Pick a colour from the screen");
        _eyedropper.setOnAction({ pickFromScreen(); });
        import mayfair.desktop.colourpick : canPickScreenColour;
        _eyedropper.setVisible(canPickScreenColour);
        row.add(_eyedropper);
        _hexField = new TextField().styleClass("hex");
        _hexField.setAccessibleText("Hex code");
        _hexField.onAction({ typed(); });
        _hexField.focusedProperty.addListener((bool was, bool now) { if (!now) typed(); });
        row.add(new Widget().grow(1).accessibleHidden(true));
        row.add(_hexField);
        add(row);

        _swatchGrid = new Grid().styleClass("swatches");
        foreach (i; 0 .. 20)
        {
            _cells[i] = new Swatch(this, i);
            _swatchGrid.add(_cells[i], i % 10, i / 10);
        }
        add(_swatchGrid);
        alphaShown();
        showSwatches();
    }

    // The colour set from outside: the parts move to it
    void colourChanged()
    {
        if (!_wheel)
            return;
        if (!_showing)
        {
            double h, s, v;
            toHsb(_colour.r / 255.0, _colour.g / 255.0, _colour.b / 255.0, h, s, v);
            // A grey has no hue, and black no strength either: they keep what they had
            if (v > 0 && s > 0)
                _h = h;
            if (v > 0)
                _s = s;
            _v = v;
        }
        show();
    }

    // The wheel or a slider moved: the colour's what they show now
    void moved()
    {
        if (_showing)
            return;
        _h = _wheel.hue;
        _s = _wheel.saturation;
        _v = _brightness.value;
        const a = _showAlpha ? _opacity.value : _colour.a / 255.0;
        _showing = true;
        scope (exit) _showing = false;
        setColour(fromHsb(_h, _s, _v, a));
    }

    void show()
    {
        const was = _showing;
        _showing = true;
        scope (exit) _showing = was;
        _wheel.setHue(_h);
        _wheel.setSaturation(_s);
        _wheel.setBrightness(_v);
        _brightness.setValue(_v);
        _brightness.setStartColour(Colour(0, 0, 0));
        _brightness.setEndColour(fromHsb(_h, _s, 1));
        _opacity.setValue(_colour.a / 255.0);
        auto opaque = _colour;
        opaque.a = 255;
        auto clear = _colour;
        clear.a = 0;
        _opacity.setStartColour(clear);
        _opacity.setEndColour(opaque);
        _well.setStyle("background-colour: " ~ hexOf(_colour, true));
        _well.setAccessibleText("Colour " ~ hex);
        if (!_hexField.focused)
            _hexField.setText(hex);
    }

    void typed()
    {
        Colour c;
        if (parseHex(_hexField.text, c))
        {
            if (!_showAlpha)
                c.a = _colour.a;
            setColour(c);
        }
        _hexField.setText(hex);
    }

    void alphaShown()
    {
        if (!_opacity)
            return;
        _opacity.setVisible(_showAlpha);
        if (!_showAlpha && _colour.a != 255)
        {
            auto c = _colour;
            c.a = 255;
            setColour(c);
        }
        else
            show();
    }

    void showSwatches()
    {
        if (!_swatchGrid)
            return;
        foreach (i, cell; _cells)
            cell.show(i < _swatches.length, i < _swatches.length ? _swatches[i] : Colour.init);
    }

    // A swatch clicked: a kept colour chosen, or the colour kept in an empty one
    void swatchFired(int i)
    {
        if (i < _swatches.length)
            setColour(_swatches[i]);
        else if (_swatches.length < _cells.length)
            setSwatches(_swatches ~ _colour);
    }

    void removeSwatch(int i)
    {
        if (i < _swatches.length)
            setSwatches(_swatches[0 .. i] ~ _swatches[i + 1 .. $]);
    }

    void pickFromScreen()
    {
        import mayfair.desktop.colourpick : pickScreenColour;
        import mayfair.log : logWarning;
        pickScreenColour((Colour c) {
            if (_showAlpha)
                c.a = _colour.a;
            setColour(c);
        }, (string why) {
            if (why)
            {
                logWarning("%.*s", cast(int) why.length, why.ptr);
                _eyedropper.setDisable(true); // the desktop can't: no use offering it again
            }
        });
    }
}

/// One of a ColourChooser's swatches: a colour kept, or a place to keep one.
private final class Swatch : ButtonBase
{
    this(ColourChooser chooser, int index)
    {
        super(null);
        _chooser = chooser;
        _index = index;
        styleClass.add("swatch");
        setAccessibleRole(AccessibleRole.button);
        _chip = new Widget().styleClass("chip").accessibleHidden(true);
        adopt(_chip);
        auto menu = new ContextMenu();
        menu.add(new MenuItem("Remove", { _chooser.removeSwatch(_index); }));
        _menu = menu;
    }

    void show(bool kept, Colour c)
    {
        _kept = kept;
        pseudoClassStateChanged(pseudo!"empty", !kept);
        _chip.setStyle(kept ? "background-colour: " ~ ColourChooser.hexOf(c, true) : null);
        const name = kept ? ColourChooser.hexOf(c, c.a != 255) : null;
        setAccessibleText(kept ? "Swatch " ~ name : "Keep the colour here");
        setTooltip(kept ? name : "Keep the colour here");
        setContextMenu(kept ? _menu : null);
    }

    override void fire()
    {
        _chooser.swatchFired(_index);
        super.fire();
    }

private:
    ColourChooser _chooser;
    Widget _chip;
    Popup _menu;
    int _index;
    bool _kept;
}

/*
    Every hue round a circle, and how strong it is out from the middle: the wheel in macOS's
    Colours panel. Red is at the right, yellow above it, and round through green, cyan, blue and
    magenta; white in the middle, the full colour at the edge. It's drawn at `brightness`, darker
    as that goes down, and a ring marks the colour.

        auto wheel = new ColourWheel().prefSize(200, 200);
        wheel.hueProperty.addListener((double was, double now) { ... });

    A press or a drag puts the colour under the pointer, as far as the edge; the arrow keys move
    the ring a little (with Shift, further). It's round, as big as the smaller of its width and
    height, in the middle of them.

    Its style class is "colour-wheel", and the ring's drawn in white with a shadow, filled with the
    colour. To a screen reader it's a colour well, its value the colour's hue and strength.
*/
class ColourWheel : Widget
{
public:
    this()
    {
        styleClass.add("colour-wheel");
        setAccessibleRole(AccessibleRole.colourWell);
        setAccessibleText("Colour wheel");
        setFocusTraversable(true);
    }

    /// The hue, in degrees round from red at the right: 0 to 360.
    mixin(declareProperty!(double, "hue", "0", q{ invalidate(); invalidateAccessible(); }));

    /// How strong it is, from 0 in the middle to 1 at the edge.
    mixin(declareProperty!(double, "saturation", "0", q{ invalidate(); invalidateAccessible(); }));

    /// How bright the wheel's drawn, from 0, black, to 1.
    mixin(declareProperty!(double, "brightness", "1", q{ shade(); }));

    /// The colour where the ring is.
    final Colour colour() const nothrow @nogc { return fromHsb(_hue, _saturation, _brightness); }

protected:
    override bool takesChildren() const nothrow @nogc { return false; }

    override void mounted() nothrow
    {
        _holder = addPaint(tvg_scene_new());
        _shadow = addPaint();
        _ring = addPaint();
        _picture = null;
        _side = 0;
    }

    override void unmounted()
    {
        _holder = _shadow = _ring = _picture = null;
    }

    override void paint(float x, float y, float w, float h) nothrow @nogc
    {
        if (!_ring)
            return;
        const side = w < h ? w : h;
        const r = side / 2, cx = x + w / 2, cy = y + h / 2;
        _cx = cx;
        _cy = cy;
        _radius = r;
        // Drawn at the display's pixels: again, a frame later, when that's another size
        const scale = scene ? scene.scale : 1;
        const want = cast(int)(side * scale + 0.999f);
        if (want != _side)
        {
            _wanted = want;
            requestUpdate();
        }
        if (_picture && _side > 0)
        {
            auto m = Tvg_Matrix(side / _side, 0, cx - r, 0, side / _side, cy - r, 0, 0, 1);
            tvg_paint_set_transform(_picture, &m);
        }
        // The ring, where the colour is
        const a = _hue * PI / 180, d = _saturation * r;
        const rx = cast(float)(cx + cos(a) * d), ry = cast(float)(cy - sin(a) * d);
        tvg_shape_reset(_shadow);
        tvg_shape_append_circle(_shadow, rx, ry, 9, 9, true);
        tvg_shape_set_fill_color(_shadow, 0, 0, 0, 60);
        tvg_shape_reset(_ring);
        tvg_shape_append_circle(_ring, rx, ry, 7, 7, true);
        const c = colour;
        tvg_shape_set_fill_color(_ring, c.r, c.g, c.b, 255);
        tvg_shape_set_stroke_width(_ring, 2.5f);
        tvg_shape_set_stroke_color(_ring, 255, 255, 255, 255);
    }

    override void update()
    {
        if (_wanted > 0 && _wanted != _side)
            draw(_wanted);
        else if (_shadeDirty)
            shadePixels();
    }

    override void handleMouse(ref MouseEvent event)
    {
        switch (event.type)
        {
            case MouseEventType.pressed:
                if (event.button != MouseButton.primary)
                    break;
                requestFocus();
                _dragging = true;
                goTo(event.sceneX, event.sceneY);
                event.consume();
                break;
            case MouseEventType.dragged:
                if (!_dragging)
                    break;
                goTo(event.sceneX, event.sceneY);
                event.consume();
                break;
            case MouseEventType.released:
                _dragging = false;
                break;
            default:
                break;
        }
    }

    override void handleKey(ref KeyEvent event)
    {
        if (event.type != KeyEventType.pressed)
            return;
        // The ring moved across and down the circle, as it looks, not round and out
        const step = event.shift ? 0.1 : 0.02;
        const a = _hue * PI / 180;
        double ux = cos(a) * _saturation, uy = sin(a) * _saturation;
        switch (event.code)
        {
            case KeyCode.left: ux -= step; break;
            case KeyCode.right: ux += step; break;
            case KeyCode.up: uy += step; break;
            case KeyCode.down: uy -= step; break;
            default: return;
        }
        event.consume();
        setPolar(ux, uy);
    }

    override void describeAccessible(ref AccessibleNode node)
    {
        node.value(format!"Hue %d degrees, saturation %d%%"(cast(int)(_hue + 0.5) % 360, cast(int)(_saturation * 100 + 0.5)));
    }

private:
    Tvg_Paint _holder, _picture, _shadow, _ring;
    int _side, _wanted;        // the pixels across it's drawn at, and wants to be
    float _cx = 0, _cy = 0, _radius = 0;
    uint[] _base, _pixels;     // the wheel at full brightness, and at the brightness it's drawn at
    bool _dragging, _shadeDirty;

    void goTo(float sx, float sy)
    {
        const b = boundsInScene;
        const r = _radius > 0 ? _radius : (b.width < b.height ? b.width : b.height) / 2;
        if (r <= 0)
            return;
        setPolar((sx - b.centreX) / r, -(sy - b.centreY) / r);
    }

    // The colour at `ux`, `uy` across and up the unit circle, kept inside it
    void setPolar(double ux, double uy)
    {
        double d = sqrt(ux * ux + uy * uy);
        if (d > 1)
            d = 1;
        if (d > 1e-6)
        {
            double h = atan2(uy, ux) * 180 / PI;
            if (h < 0)
                h += 360;
            setHue(h);
        }
        setSaturation(d);
    }

    void shade()
    {
        _shadeDirty = true;
        requestUpdate();
        invalidate();
    }

    // The wheel, `n` pixels across, at full brightness
    void draw(int n)
    {
        _side = n;
        _base = new uint[n * n];
        const r = n / 2.0;
        foreach (py; 0 .. n)
            foreach (px; 0 .. n)
            {
                const dx = px + 0.5 - r, dy = r - (py + 0.5);
                const d = sqrt(dx * dx + dy * dy);
                // Its edge antialiased: how much of the pixel's inside the circle
                double cover = r - d + 0.5;
                if (cover <= 0)
                    continue;
                if (cover > 1)
                    cover = 1;
                double h = atan2(dy, dx) * 180 / PI;
                if (h < 0)
                    h += 360;
                const c = fromHsb(h, d >= r ? 1 : d / r, 1);
                const alpha = cast(uint)(cover * 255 + 0.5);
                // Premultiplied, as ThorVG takes it
                _base[py * n + px] = (alpha << 24) | ((c.r * alpha / 255) << 16) | ((c.g * alpha / 255) << 8) | (c.b * alpha / 255);
            }
        shadePixels();
    }

    // The wheel at its brightness, from the one at full
    void shadePixels()
    {
        _shadeDirty = false;
        if (!_holder || !_side)
            return;
        if (_pixels.length != _base.length)
            _pixels = new uint[_base.length];
        const k = cast(uint)((_brightness < 0 ? 0 : _brightness > 1 ? 1 : _brightness) * 256);
        foreach (i, p; _base)
            _pixels[i] = (p & 0xFF000000) | ((((p >> 16) & 0xFF) * k >> 8) << 16)
                       | ((((p >> 8) & 0xFF) * k >> 8) << 8) | ((p & 0xFF) * k >> 8);
        if (_picture)
            tvg_scene_remove(_holder, _picture);
        _picture = tvg_picture_new();
        tvg_picture_load_raw(_picture, _pixels.ptr, _side, _side, TVG_COLORSPACE_ARGB8888, true);
        tvg_scene_add(_holder, _picture);
        invalidate();
    }
}

/*
    A slider along a gradient: from `startColour` at its minimum to `endColour` at its maximum,
    as the brightness and opacity sliders in a ColourChooser are. With `checkered`, a checkerboard
    shows through what's see-through, for an opacity. Otherwise a Slider, with all of its keys.

    Its style class is "colour-slider" as well as "slider"; its track and fill are drawn clear, as
    the gradient's in their place.
*/
class ColourSlider : Slider
{
public:
    this(double min = 0, double max = 1, double value = 0)
    {
        super(min, max, value);
        styleClass.add("colour-slider");
    }

    /// The colours at either end.
    mixin(declareProperty!(Colour, "startColour", "Colour(0, 0, 0)", q{ invalidate(); }));
    mixin(declareProperty!(Colour, "endColour", "Colour(255, 255, 255)", q{ invalidate(); })); /// ditto

    /// Whether a checkerboard shows through: for an opacity.
    mixin(declareProperty!(bool, "checkered", "false", q{ invalidate(); }));

protected:
    override void mounted() nothrow
    {
        _checks = addPaint();
        _darkChecks = addPaint();
        _clip = tvg_shape_new();
        tvg_paint_set_clip(_darkChecks, _clip); // the squares kept inside the strip's rounded ends
        _strip = addPaint();
    }

    override void unmounted()
    {
        _checks = _darkChecks = _clip = _strip = null;
        super.unmounted();
    }

    override void paint(float x, float y, float w, float h) nothrow @nogc
    {
        if (!_strip)
            return;
        // A rounded strip down the middle, a little thinner than the thumb
        const sh = h > 10 ? h - 6 : h;
        const sy = y + (h - sh) / 2, r = sh / 2;
        tvg_shape_reset(_checks);
        tvg_shape_reset(_darkChecks);
        tvg_shape_reset(_clip);
        if (_checkered)
        {
            // Light, with dark squares over it, two to the strip's height
            tvg_shape_append_rect(_checks, x, sy, w, sh, r, r, true);
            tvg_shape_set_fill_color(_checks, 255, 255, 255, 255);
            const sq = sh / 2;
            int col;
            for (float cx = x; cx < x + w; cx += sq, col++)
                tvg_shape_append_rect(_darkChecks, cx, col % 2 ? sy + sq : sy, sq, sq, 0, 0, true);
            tvg_shape_set_fill_color(_darkChecks, 204, 204, 204, 255);
            tvg_shape_append_rect(_clip, x, sy, w, sh, r, r, true);
        }
        tvg_shape_reset(_strip);
        tvg_shape_append_rect(_strip, x, sy, w, sh, r, r, true);
        auto g = tvg_linear_gradient_new();
        tvg_linear_gradient_set(g, x, sy, x + w, sy);
        Tvg_Color_Stop[2] stops = [Tvg_Color_Stop(0, _startColour.r, _startColour.g, _startColour.b, _startColour.a),
                                   Tvg_Color_Stop(1, _endColour.r, _endColour.g, _endColour.b, _endColour.a)];
        tvg_gradient_set_color_stops(g, stops.ptr, 2);
        tvg_shape_set_gradient(_strip, g);
        tvg_shape_set_stroke_width(_strip, 1);
        tvg_shape_set_stroke_color(_strip, 0, 0, 0, 30);
    }

private:
    Tvg_Paint _checks, _darkChecks, _clip, _strip;
}

/*
    A colour, chosen from a ColourChooser that drops down: JavaFX's ColorPicker, the colour
    buttons in GNOME's and macOS's apps.

        auto ink = new ColourPicker(Colour(220, 38, 38));
        ink.colourProperty.addListener((Colour was, Colour now) { pen.colour = now; });

    It's a button with the colour on it -- and its text after, if it's given any. A click, or
    Enter, Space or Alt+Down, drops the chooser down below it, and the colour changes as it's
    chosen there; Escape or a click elsewhere puts it away.

    Its style class is "colour-picker", :showing while the chooser is, with a `.chip` of the
    colour in it, and the drop-down is a popup with the class "colour-picker-popup" round the
    ColourChooser, which `chooser` gives, for showAlpha and the swatches. To a screen reader it's
    a colour well, its value the colour's hex code.
*/
class ColourPicker : ButtonBase
{
public:
    this(Colour colour = Colour(0, 122, 255), string text = null)
    {
        super(text);
        styleClass.add("colour-picker");
        setAccessibleRole(AccessibleRole.colourWell);
        _chip = new Widget().styleClass("chip").accessibleHidden(true);
        adopt(_chip, 0);
        _chooser = new ColourChooser(colour);
        _chooser.colourProperty.addListener((Colour was, Colour now) { setColour(now); });
        setColour(colour);
    }

    /// The colour chosen.
    mixin(declareProperty!(Colour, "colour", "Colour.init", q{
        if (_chooser)
            _chooser.setColour(_colour);
        showColour();
    }));

    /// The chooser that drops down, for its settings.
    final ColourChooser chooser() nothrow @nogc { return _chooser; }

    /// Whether the chooser's showing.
    final bool showing() const nothrow @nogc { return _popup !is null && _popup.showing; }

    /// Drops the chooser down.
    final void show()
    {
        if (!scene || showing)
            return;
        _popup = new Popup(_chooser);
        _popup.styleClass.add("colour-picker-popup");
        _popup.onHidden({
            pseudoClassStateChanged(pseudo!"showing", false);
            _popup.setContent(null); // the chooser's kept, for next time
            _popup = null;
            invalidateAccessible();
        });
        pseudoClassStateChanged(pseudo!"showing", true);
        _popup.show(this, Side.below, 4);
        _chooser.wheel.requestFocus();
        invalidateAccessible();
    }

    /// Puts it away, if it's showing.
    final void hide()
    {
        if (_popup)
            _popup.hide();
    }

    /// Drops the chooser down: what a click does.
    override void fire()
    {
        show();
        super.fire();
    }

protected:
    override void handleKey(ref KeyEvent event)
    {
        if (event.type == KeyEventType.pressed
            && ((event.code == KeyCode.down && event.alt) || event.code == KeyCode.enter
                || event.code == KeyCode.numpadEnter))
        {
            show();
            event.consume();
            return;
        }
        super.handleKey(event);
    }

    override void describeAccessible(ref AccessibleNode node)
    {
        super.describeAccessible(node);
        node.value(ColourChooser.hexOf(_colour, _colour.a != 255));
        node.expanded(showing);
    }

private:
    ColourChooser _chooser;
    Widget _chip;
    Popup _popup;

    void showColour()
    {
        if (!_chip)
            return;
        _chip.setStyle("background-colour: " ~ ColourChooser.hexOf(_colour, true));
        invalidateAccessible();
    }
}

unittest
{
    Colour c;
    assert(ColourChooser.parseHex("#007aff", c) && c == Colour(0, 122, 255));
    assert(ColourChooser.parseHex("f80", c) && c == Colour(255, 136, 0));
    assert(ColourChooser.parseHex(" #00FF0080 ", c) && c == Colour(0, 255, 0, 128));
    assert(!ColourChooser.parseHex("#12345", c) && !ColourChooser.parseHex("#zzzzzz", c));
    assert(ColourChooser.hexOf(Colour(0, 122, 255)) == "#007AFF");
    assert(ColourChooser.hexOf(Colour(0, 122, 255, 128), true) == "#007AFF80");

    auto chooser = new ColourChooser(Colour(255, 0, 0));
    assert(chooser.wheel.hue == 0 && chooser.wheel.saturation == 1 && chooser.hex == "#FF0000");
    // Down to black and back: the hue and strength kept, so it's red again
    chooser.setColour(Colour(0, 0, 0));
    assert(chooser.wheel.saturation == 1);
    chooser.wheel.setHue(120);
    assert(chooser.colour == Colour(0, 0, 0), "black's black, whatever the hue");
    chooser.setColour(Colour(0, 255, 0));
    assert(chooser.wheel.hue == 120);

    // Moving the wheel chooses
    chooser.wheel.setSaturation(0.5);
    assert(chooser.colour == Colour(128, 255, 128));

    // Swatches: an empty one keeps the colour, a kept one chooses it
    chooser.swatchFired(0);
    assert(chooser.swatches == [Colour(128, 255, 128)]);
    chooser.setColour(Colour(1, 2, 3));
    chooser.swatchFired(5);
    assert(chooser.swatches.length == 2, "into the first empty one, wherever it's clicked");
    chooser.swatchFired(0);
    assert(chooser.colour == Colour(128, 255, 128));
    chooser.removeSwatch(0);
    assert(chooser.swatches == [Colour(1, 2, 3)]);

    // Opacity only while it's shown
    chooser.setShowAlpha(true);
    chooser.setColour(Colour(10, 20, 30, 40));
    assert(chooser.hex == "#0A141E28");
    chooser.setShowAlpha(false);
    assert(chooser.colour.a == 255);

    auto picker = new ColourPicker(Colour(220, 38, 38));
    picker.chooser.setColour(Colour(1, 1, 1));
    assert(picker.colour == Colour(1, 1, 1), "the chooser's colour is the picker's, as it's chosen");
    picker.setColour(Colour(2, 2, 2));
    assert(picker.chooser.colour == Colour(2, 2, 2));
}
