module mayfair.widgets.icon;

import core.stdc.math : roundf;
import core.stdc.stdlib : free, realloc;
import core.stdc.string : memset;
import std.algorithm : endsWith;
import std.math : ceil;
import mayfair.clipboard : ClipboardContent;
import mayfair.images;
import mayfair.properties;
import mayfair.renderers.thorvg;
import mayfair.text.raster : Behind, liftLightInk, replacePicture;
import mayfair.theme;
import mayfair.widgets.imageview;
import mayfair.widgets.widget;

/*
    A small picture that stands for something -- on a button, beside a label, in a toolbar -- drawn
    in the colour of the text around it. From the desktop's icon theme by name, or from the app's
    own image:

        new Button("Copy").graphic(new Icon("edit-copy-symbolic"))
        new Icon(Image.fromData(import("brand.svg"), "brand.svg"))

    A named icon is the desktop's, so the app looks like the rest of it: Adwaita's on GNOME, Yaru's
    on Ubuntu. See IconTheme for how the name is found.

    Symbolic icons -- the monochrome outlines GNOME uses on its buttons, named "...-symbolic" --
    are drawn in `iconColour`, as GTK draws them in the text colour. That's what keeps an icon
    legible on a dark theme, on a default button's accent, and faded with its disabled button. An
    icon of the app's own is taken to be one of those, as an icon on a control nearly always is; a
    full-colour one, as a named one without "-symbolic" is, keeps its colours. `symbolic` says
    which, either way.

    It's square, `iconSize` on each side -- 16, as GNOME's are -- and a picture of another shape is
    fitted inside and centred, so icons of different shapes still line up. Size and colour are the
    stylesheet's, as icon-size and icon-colour, and the theme colours an icon as its button's or
    label's text. Its style class is "icon".

    Recolouring an SVG changes the colour of each shape in it, so it costs nothing to draw. A bitmap
    has no shapes to recolour, so a symbolic PNG is drawn through ThorVG's fill effect instead: the
    same result, rendered off-screen first.

    An SVG is drawn on the CPU, by ThorVG's software renderer, into a bitmap at exactly the pixels
    it covers, which is what's shown: an icon is thin strokes a pixel or two across, like a glyph,
    and the GPU's antialiasing gives an edge too few shades of coverage to draw them cleanly (see
    mayfair.text.raster). It's drawn again only when its size, colour or picture changes.
*/
class Icon : ImageView
{
public:
    /// The desktop theme's icon called `iconName`: "document-save-symbolic", say.
    this(string iconName)
    {
        styleClass.add("icon");
        setPreserveRatio(true);
        _symbolic = iconName.endsWith("-symbolic");
        _iconName = iconName;
        applySize();
    }

    /// The app's own icon, drawn in `iconColour`.
    this(Image image)
    {
        super(image);
        styleClass.add("icon");
        setPreserveRatio(true);
        _symbolic = true;
        applySize();
    }

    /// The name of the desktop theme's icon it shows; null for one that shows its own image.
    mixin(declareProperty!(string, "iconName", "null", q{ lookUp(); }));

    /// How big it is, in points, both ways.
    mixin(declareStyleableProperty!(float, "iconSize", "icon-size", "16", q{ applySize(); }));

    /// The colour a symbolic icon is drawn in: the text's, as the theme has it.
    mixin(declareStyleableProperty!(Colour, "iconColour", "icon-colour", "Theme.text_colour", q{ recolour(); }));

    /// Whether it's drawn in iconColour, rather than its own colours. See above.
    mixin(declareProperty!(bool, "symbolic", "false", q{ reload(); }));

protected:
    override void mounted() nothrow
    {
        try
            lookUp(); // for this screen's scale, now that there is one
        catch (Exception) {}
        super.mounted();
    }

    override void preferredSize(out float w, out float h) nothrow @nogc
    {
        w = h = _iconSize;
    }

    override void loaded() nothrow
    {
        recolour();
    }

    // Dragged: nothing of its own to give, as the theme's file isn't what anyone means by it --
    // but a picture of it, for an app's setDraggable(content) to show
    override ClipboardContent dragContent() { return null; }

    override Widget makeDragView(float pressX, float pressY, out float x, out float y)
    {
        float w, h, s;
        if (!_iconName.length || !dragSize(w, h, s))
            return null;
        auto view = new Icon(_iconName);
        view.setIconSize(_iconSize * s);
        view.setSymbolic(_symbolic);
        view.setIconColour(_iconColour);
        holdAt(pressX, pressY, w, h, s, x, y);
        return view;
    }

    override void unmounted()
    {
        super.unmounted();
        // The bitmap's picture went with the holder; the rasteriser is ThorVG's, and ThorVG's
        // engine may stop before it's back in a window
        _bitmap = null;
        if (_rasteriser)
            tvg_canvas_destroy(_rasteriser);
        _rasteriser = null;
        free(_pixels);
        _pixels = null;
        _pixelCount = 0;
        _drawnWidth = _drawnHeight = 0;
    }

    override void paint(float x, float y, float w, float h) nothrow @nogc
    {
        super.paint(x, y, w, h);
        drawBitmap();
    }

private:
    string _lookedUpName;              // what the named icon was last found for
    int _lookedUpSize, _lookedUpScale;

    // The SVG, drawn on the CPU (see above)
    Tvg_Canvas _rasteriser;
    Tvg_Paint _bitmap;                 // the picture showing it, in the holder beside the vector one
    uint* _pixels;
    size_t _pixelCount;
    int _drawnWidth, _drawnHeight;     // what it was drawn at, in pixels
    bool _stale = true;                // its colour or picture changed since
    Behind _drawnOver;                 // what it was drawn over, for a symbolic one

    /*
        Shows the SVG as a bitmap of exactly the pixels it covers, on the pixel grid, drawn again
        if they or it changed. Anything else -- a PNG, which is a bitmap already -- is drawn as it is.
    */
    void drawBitmap() nothrow @nogc
    {
        auto vector = picture;
        if (!vector || !scene || !image || image.format != ImageFormat.svg)
        {
            if (_bitmap)
                tvg_paint_set_visible(_bitmap, false);
            if (vector)
                tvg_paint_set_visible(vector, true);
            return;
        }
        const s = scene.pixelScale;
        const at = placed;
        const px = roundf(at.minX * s), py = roundf(at.minY * s);
        const pw = cast(int) roundf(at.width * s), ph = cast(int) roundf(at.height * s);
        if (pw <= 0 || ph <= 0 || naturalWidth <= 0 || naturalHeight <= 0)
            return;
        // What it's over, for a symbolic one's edges (see render): drawn again as that changes
        const ground = _symbolic ? behind() : Behind.init;
        if (_stale || pw != _drawnWidth || ph != _drawnHeight || ground != _drawnOver)
        {
            if (!render(vector, pw, ph, ground))
                return;
            _stale = false;
            _drawnOver = ground;
            _drawnWidth = pw;
            _drawnHeight = ph;
        }
        tvg_picture_set_size(_bitmap, pw / s, ph / s);
        tvg_paint_translate(_bitmap, px / s, py / s);
        tvg_paint_set_visible(vector, false);
        tvg_paint_set_visible(_bitmap, true);
    }

    // Draws a copy of `vector`, recoloured as it is, `w` by `h` pixels, into the bitmap
    bool render(Tvg_Paint vector, int w, int h, Behind ground) nothrow @nogc
    {
        const count = cast(size_t) w * h;
        if (count > _pixelCount)
        {
            auto grown = cast(uint*) realloc(_pixels, count * uint.sizeof);
            if (!grown)
                return false;
            _pixels = grown;
            _pixelCount = count;
        }
        if (!_rasteriser)
            _rasteriser = tvg_swcanvas_create(TVG_ENGINE_OPTION_NONE);
        if (!_rasteriser)
            return false;
        tvg_swcanvas_set_target(_rasteriser, _pixels, w, w, h, TVG_COLORSPACE_ARGB8888);
        // A small symbolic icon on the pixel grid: a stroke a pixel wide that lands between two
        // pixels is drawn as two at half strength, which looks faint -- and fainter light on
        // dark. So it's tried half a pixel either way, across and down, and drawn where it comes
        // out sharpest: a cheap hinting, as fonts are hinted, done only as it's drawn again.
        float dx = 0, dy = 0;
        if (_symbolic && w <= 48 && h <= 48)
        {
            static immutable float[3] shifts = [0, -0.5f, 0.5f];
            ulong best = 0;
            foreach (sy; shifts)
                foreach (sx; shifts)
                {
                    draw(vector, w, h, sx, sy);
                    const score = sharpness(count);
                    // Where it is first; moved only for a clear gain, so a sharp one stays put
                    if ((sx == 0 && sy == 0) || score > best + best / 50)
                    {
                        best = score;
                        dx = sx;
                        dy = sy;
                    }
                }
        }
        draw(vector, w, h, dx, dy);
        // A symbolic icon is all in iconColour, so its edges can be blended as light mixes, where
        // it's lighter than what it's over, and stand up as well light on dark as dark on light
        // (see mayfair.text.raster)
        if (_symbolic)
            liftLightInk(_pixels, count, _iconColour, ground);
        _bitmap = replacePicture(holder, _bitmap, _pixels, w, h);
        return true;
    }

    // Draws a copy of `vector` into the bitmap, `w` by `h` pixels, moved `dx`, `dy` pixels
    void draw(Tvg_Paint vector, int w, int h, float dx, float dy) nothrow @nogc
    {
        memset(_pixels, 0, cast(size_t) w * h * uint.sizeof);
        auto copy = tvg_paint_duplicate(vector);
        tvg_paint_set_visible(copy, true); // the vector's hidden, and the copy with it
        auto m = Tvg_Matrix(w / naturalWidth, 0, dx, 0, h / naturalHeight, dy, 0, 0, 1);
        tvg_paint_set_transform(copy, &m);
        tvg_canvas_add(_rasteriser, copy);
        tvg_canvas_update(_rasteriser);
        tvg_canvas_draw(_rasteriser, false);
        tvg_canvas_sync(_rasteriser);
        tvg_canvas_remove(_rasteriser, null); // and frees the copy
    }

    // How sharp what's drawn is: each pixel's coverage, squared, summed -- a line a pixel wide
    // whole in one column scores twice what it does split half and half across two
    ulong sharpness(size_t count) const nothrow @nogc
    {
        ulong sum;
        foreach (p; _pixels[0 .. count])
        {
            const a = p >> 24;
            sum += a * a;
        }
        return sum;
    }

    void applySize()
    {
        setFitWidth(_iconSize);
        setFitHeight(_iconSize);
        lookUp(); // a theme may have a better one for the new size
    }

    /// Finds the named icon for this size and screen, and shows it if it's a different file.
    void lookUp()
    {
        if (!_iconName.length)
        {
            if (_lookedUpName.length) // it was named, and isn't any more: nothing to show
            {
                _lookedUpName = null;
                setImage(null);
            }
            return;
        }
        if (!scene)
            return;
        const size = cast(int) ceil(_iconSize);
        const scale = cast(int) ceil(scene.scale);
        if (_iconName == _lookedUpName && size == _lookedUpSize && scale == _lookedUpScale)
            return;
        _lookedUpName = _iconName;
        _lookedUpSize = size;
        _lookedUpScale = scale;
        try
        {
            const path = IconTheme.lookup(_iconName, size, scale);
            if (image && path.length && image.name == path)
                return;
            setImage(path.length ? Image.cached(path) : null); // read and decoded once, however many show it
        }
        catch (Exception)
            setImage(null);
    }

    /*
        Draws it in iconColour, if it's symbolic. A shape keeps its alpha -- a symbolic icon's
        fainter parts are drawn with less of it -- and the colour's own alpha goes on the picture
        as a whole, so recolouring again, to another colour, starts from the same place.
    */
    void recolour() nothrow
    {
        auto p = picture;
        if (!p)
            return;
        tvg_scene_clear_effects(holder);
        _stale = true; // the bitmap's in the old colours
        invalidate();
        if (!_symbolic)
            return; // in its own colours, as it was loaded
        auto accessor = tvg_accessor_new();
        Recolouring r = Recolouring(_iconColour);
        tvg_accessor_set(accessor, p, &recolourShape, &r);
        tvg_accessor_del(accessor);
        tvg_paint_set_opacity(p, _iconColour.a);
        if (!r.shapes) // a bitmap: nothing to recolour but the pixels themselves
            tvg_scene_add_effect_fill(holder, _iconColour.r, _iconColour.g, _iconColour.b, 255);
        invalidate();
    }
}

private:

struct Recolouring
{
    Colour colour;
    size_t shapes; // how many shapes were painted with something
}

// For each paint in the picture, depth first: a shape with a fill or a stroke has it in the colour
extern(C) bool recolourShape(Tvg_Paint p, void* data) nothrow @nogc
{
    auto r = cast(Recolouring*) data;
    Tvg_Type type;
    if (tvg_paint_get_type(p, &type) != TVG_RESULT_SUCCESS || type != TVG_TYPE_SHAPE)
        return true;
    ubyte red, green, blue, alpha;
    Tvg_Gradient gradient;
    bool painted;
    if (tvg_shape_get_gradient(p, &gradient) == TVG_RESULT_SUCCESS && gradient)
    {
        tvg_shape_set_fill_color(p, r.colour.r, r.colour.g, r.colour.b, 255);
        painted = true;
    }
    else if (tvg_shape_get_fill_color(p, &red, &green, &blue, &alpha) == TVG_RESULT_SUCCESS && alpha)
    {
        tvg_shape_set_fill_color(p, r.colour.r, r.colour.g, r.colour.b, alpha);
        painted = true;
    }
    float width = 0;
    if (tvg_shape_get_stroke_width(p, &width) == TVG_RESULT_SUCCESS && width > 0)
    {
        Tvg_Gradient strokeGradient;
        if (tvg_shape_get_stroke_gradient(p, &strokeGradient) == TVG_RESULT_SUCCESS && strokeGradient)
        {
            tvg_shape_set_stroke_color(p, r.colour.r, r.colour.g, r.colour.b, 255);
            painted = true;
        }
        else if (tvg_shape_get_stroke_color(p, &red, &green, &blue, &alpha) == TVG_RESULT_SUCCESS && alpha)
        {
            tvg_shape_set_stroke_color(p, r.colour.r, r.colour.g, r.colour.b, alpha);
            painted = true;
        }
    }
    if (painted)
        r.shapes++;
    return true;
}
