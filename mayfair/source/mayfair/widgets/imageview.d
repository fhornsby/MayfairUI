module mayfair.widgets.imageview;

import mayfair.accessibility;
import mayfair.clipboard : ClipboardContent;
import mayfair.images;
import mayfair.layout;
import mayfair.properties;
import mayfair.renderers.thorvg;
import mayfair.widgets.widget;

/*
    Shows an Image. JavaFX's ImageView.

        new ImageView(new Image("photo.jpg")).fitWidth(200).preserveRatio(true)

    It's as big as its image, unless fitWidth or fitHeight say otherwise, and preserveRatio keeps
    the image's shape while fitting it -- JavaFX's rules exactly, down to preserveRatio with both
    fits taking the largest size that fits inside the two. Given more room than that by the
    layout, as by a pref size in a stylesheet, it draws the image to fill it, or with preserveRatio
    as big as fits and centred. Its padding goes round the image, as a Region's would.

    An SVG is drawn as the vectors it is, so it's sharp at any size and on any screen; a PNG, JPEG
    or WebP is scaled, smoothly unless `smooth` is off, which is what pixel art wants. A Lottie
    image shows its first frame: LottieView plays one.

    Its style class is "image-view". To a screen reader it's an image, named by its accessibleText,
    which is where its alt text goes; one that's only decoration wants accessibleHidden instead.
*/
class ImageView : Widget
{
public:
    this(Image image = null)
    {
        _image = image;
        styleClass.add("image-view");
        setAccessibleRole(AccessibleRole.image);
        YGNodeSetContext(node, cast(void*) this);
        YGNodeSetMeasureFunc(node, &measureImageView);
    }

    /// What it shows.
    mixin(declareProperty!(Image, "image", "null", q{ reload(); }));

    /// The width to fit the image to, in points; 0 for the image's own. JavaFX's fitWidth.
    mixin(declareProperty!(float, "fitWidth", "0", q{ remeasure(); }));

    /// The height to fit the image to, in points; 0 for the image's own. JavaFX's fitHeight.
    mixin(declareProperty!(float, "fitHeight", "0", q{ remeasure(); }));

    /// Whether fitting keeps the image's shape. JavaFX's preserveRatio.
    mixin(declareProperty!(bool, "preserveRatio", "false", q{ remeasure(); }));

    /// Whether a scaled bitmap is smoothed, or its pixels kept square. JavaFX's smooth.
    mixin(declareProperty!(bool, "smooth", "true", q{ applyFilter(); }));

protected:
    override bool takesChildren() const nothrow @nogc { return false; } // Yoga measures it, as a leaf

    // As big as its image and no bigger, as JavaFX's is: see Widget.maxWidth
    override float computeMaxWidth() const nothrow @nogc { return usePrefSize; }
    override float computeMaxHeight() const nothrow @nogc { return usePrefSize; }

    override void mounted() nothrow
    {
        // The picture sits in a scene of its own: paintTree gives each of a widget's paints its
        // opacity and scale as a transform, and the picture needs a transform of its own to be
        // placed and sized, which inside the scene it can have
        _holder = addPaint(tvg_scene_new());
        load();
    }

    override void unmounted()
    {
        // The holder went with the widget's other paints, and took the picture with it
        const had = _picture !is null;
        _picture = null;
        _holder = null;
        if (had)
            released();
        letGoOfDecoding();
    }

    override void paint(float x, float y, float w, float h) nothrow @nogc
    {
        if (!_picture || _naturalWidth <= 0 || _naturalHeight <= 0)
            return;
        // Inside the padding, as the layout worked it out
        const l = YGNodeLayoutGetPadding(node, YGEdgeLeft), t = YGNodeLayoutGetPadding(node, YGEdgeTop);
        const cw = w - l - YGNodeLayoutGetPadding(node, YGEdgeRight);
        const ch = h - t - YGNodeLayoutGetPadding(node, YGEdgeBottom);
        if (cw <= 0 || ch <= 0)
            return;
        float sx = cw / _naturalWidth, sy = ch / _naturalHeight;
        float ox = x + l, oy = y + t;
        if (_preserveRatio)
        {
            const s = sx < sy ? sx : sy;
            ox += (cw - _naturalWidth * s) / 2;
            oy += (ch - _naturalHeight * s) / 2;
            sx = sy = s;
        }
        auto m = Tvg_Matrix(sx, 0, ox, 0, sy, oy, 0, 0, 1);
        tvg_paint_set_transform(_picture, &m);
        _placed = Bounds(ox, oy, _naturalWidth * sx, _naturalHeight * sy);
        _placedX = ox - x;
        _placedY = oy - y;
    }

    /// Where paint() last put the picture, in points: for a subclass drawing it some other way.
    final Bounds placed() const nothrow @nogc { return _placed; }

    // Dragged (see Widget.setDraggable): its picture, and the file it was read from, if it was,
    // which is what a file manager or a mail takes
    override ClipboardContent dragContent()
    {
        import std.file : exists, isFile;
        if (!_image || _image.error)
            return null;
        auto content = new ClipboardContent;
        try
        {
            const from = _image.name;
            if (from.length && exists(from) && isFile(from))
                content.putFiles([from]);
        }
        catch (Exception) {}
        content.putImage(_image);
        return content.formats.length ? content : null;
    }

    // A copy of the picture, no bigger than a big icon, held where it was picked up
    override Widget makeDragView(float pressX, float pressY, out float x, out float y)
    {
        if (!_image || _image.error)
            return null;
        float w, h, s;
        if (!dragSize(w, h, s))
            return null;
        auto view = new ImageView(_image);
        view.setFitWidth(w * s);
        view.setFitHeight(h * s);
        holdAt(pressX, pressY, w, h, s, x, y);
        return view;
    }

    // How big the picture's drawn, and the scale that brings it to a drag's size
    final bool dragSize(out float w, out float h, out float s) const nothrow @nogc
    {
        enum float most = 128;
        w = _placed.width;
        h = _placed.height;
        if (!(w > 0 && h > 0))
            return false;
        const longest = w > h ? w : h;
        s = longest > most ? most / longest : 1;
        return true;
    }

    // Where a press at `pressX`, `pressY` is in the picture, shrunk by `s`
    final void holdAt(float pressX, float pressY, float w, float h, float s, out float x, out float y) const nothrow @nogc
    {
        float clamp(float v, float hi) { return v < 0 ? 0 : v > hi ? hi : v; }
        x = clamp(pressX - _placedX, w) * s;
        y = clamp(pressY - _placedY, h) * s;
    }

    /*
        The size it asks the layout for, before padding: JavaFX's ImageView's. With nothing to fit
        to, the image's own; fitting one way with preserveRatio, the other follows; fitting both
        ways, the largest that fits in both.
    */
    void preferredSize(out float w, out float h) nothrow @nogc
    {
        w = _naturalWidth;
        h = _naturalHeight;
        if (_preserveRatio && w > 0 && h > 0 && (_fitWidth > 0 || _fitHeight > 0))
        {
            float s = float.infinity;
            if (_fitWidth > 0)
                s = _fitWidth / w;
            if (_fitHeight > 0 && _fitHeight / h < s)
                s = _fitHeight / h;
            w *= s;
            h *= s;
            return;
        }
        if (_fitWidth > 0)
            w = _fitWidth;
        if (_fitHeight > 0)
            h = _fitHeight;
    }

    /// Makes the picture for `image`, ready to be drawn, or null if it can't be: a subclass that
    /// draws it some other way, as LottieView plays it, overrides this and released().
    Tvg_Paint createPicture(Image image) nothrow
    {
        auto p = tvg_picture_new();
        if (tvg_picture_load_data(p, image.dataPointer, image.dataLength, image.mimeType, image.resourcePath,
                                  image.copyOnLoad)
            != TVG_RESULT_SUCCESS)
        {
            tvg_paint_rel(p);
            return null;
        }
        return p;
    }

    /// The picture createPicture() made has been taken out of the scene. ThorVG has freed it,
    /// unless something else still holds it.
    void released() nothrow {}

    /// The picture's loaded and in the scene: for a subclass that does something to it, as an
    /// Icon recolours it.
    void loaded() nothrow {}

    /// The picture being drawn, while there is one; null otherwise.
    final Tvg_Paint picture() nothrow @nogc { return _picture; }

    /// The scene the picture's in, for effects on it as a whole. Null while it isn't mounted.
    final Tvg_Paint holder() nothrow @nogc { return _holder; }

    /// The image's own size, once its picture's loaded.
    final float naturalWidth() const nothrow @nogc { return _naturalWidth; }
    final float naturalHeight() const nothrow @nogc { return _naturalHeight; } /// ditto

    /// The image changed, or needs loading again: out with any picture there is, and in with the
    /// new one if it's mounted.
    final void reload() nothrow
    {
        if (_picture)
        {
            tvg_scene_remove(_holder, _picture);
            _picture = null;
            released();
        }
        letGoOfDecoding();
        if (_holder)
            load();
        else
            remeasure();
    }

    final void remeasure() nothrow @nogc
    {
        YGNodeMarkDirty(node);
        invalidate();
    }

private:
    Tvg_Paint _holder, _picture;
    float _naturalWidth = 0, _naturalHeight = 0;
    Bounds _placed;
    float _placedX = 0, _placedY = 0; // where it is in the widget
    Image _kept; // the image whose decoding this view keeps, while it's loaded: see keepDecoding

    void letGoOfDecoding() nothrow
    {
        if (_kept)
            letGo(_kept);
        _kept = null;
    }

    void load() nothrow
    {
        _naturalWidth = _naturalHeight = 0;
        if (_image && !_image.error)
        {
            // Kept first, so the decoding's own shapes are the keeper's, and every view has a copy
            if (!_image.copyOnLoad)
            {
                keepDecoding(_image);
                _kept = _image;
            }
            auto p = createPicture(_image);
            float w = 0, h = 0;
            if (p)
                tvg_picture_get_size(p, &w, &h);
            _image.decoded(p !is null, w, h);
            if (p)
            {
                _picture = p;
                _naturalWidth = w;
                _naturalHeight = h;
                tvg_scene_add(_holder, p);
                applyFilter();
                loaded();
            }
        }
        remeasure();
    }

    void applyFilter() nothrow @nogc
    {
        if (_picture)
            tvg_picture_set_filter(_picture, _smooth ? TVG_FILTER_METHOD_BILINEAR : TVG_FILTER_METHOD_NEAREST);
        invalidate();
    }
}

/*
    Decodings kept while they're shown, and Image.cached()'s for good. ThorVG shares one decoding
    between every picture made from the same bytes, and frees it with the last of them. The first
    picture to ask about it is given its own shapes, and the rest copies; a window's renderer leaves
    its data on the shapes it draws, and holds on to them, and itself, through them. So were a view
    to have the decoding's own, that renderer would outlive its window: closed, the shapes would go
    back to the decoding still holding it, and the next picture given them -- in a new window --
    would be drawn with it, and let it go there. An OpenGL renderer going in another window's draw
    took that window's textures with it (see vendor/patches/thorvg/0011): Athena's Settings, opened
    a second time, drew as one of its icons stretched over the window. A picture of each decoding
    that's never drawn takes its shapes first, while any view shows it, so no view has them.

    Image.cached()'s are kept after their last view too, so the icon a scrolled list's rows all
    stopped showing isn't decoded again when one comes back to it.

    They're ThorVG's, so they go before its engine does, when the App that started it closes; the
    next App decodes each again the first time it's shown.
*/
private struct Keeper
{
    Tvg_Paint picture;
    uint views; // loaded, and showing the decoding
}
private Keeper[const Image] keptDecodings;

private void keepDecoding(Image image) nothrow
{
    if (auto kept = image in keptDecodings)
    {
        kept.views++;
        return;
    }
    auto keeper = tvg_picture_new();
    if (tvg_picture_load_data(keeper, image.dataPointer, image.dataLength, image.mimeType, image.resourcePath,
                              image.copyOnLoad) == TVG_RESULT_SUCCESS)
    {
        // A picture takes the decoding's shapes when it's first asked about, not as it loads: so
        // the keeper's asked now, before any view's picture is
        float w = 0, h = 0;
        tvg_picture_get_size(keeper, &w, &h);
        keptDecodings[image] = Keeper(keeper, 1);
    }
    else
        tvg_paint_rel(keeper);
}

/// A view of `image` is done with it: its decoding goes with its last view, unless it's cached()'s.
private void letGo(Image image) nothrow
{
    auto kept = image in keptDecodings;
    if (!kept)
        return;
    if (kept.views > 0)
        kept.views--;
    if (kept.views == 0 && !image.keepsDecoding)
    {
        tvg_paint_rel(kept.picture);
        keptDecodings.remove(image);
    }
}

/// Lets go of the kept decodings: before ThorVG's engine stops.
package(mayfair) void releaseKeptDecodings()
{
    foreach (keeper; keptDecodings)
        tvg_paint_rel(keeper.picture);
    keptDecodings = null;
}

/// Yoga measuring an image view: its preferred size, whatever room there is.
private extern(C) YGSize measureImageView(YGNodeConstRef node, float width, YGMeasureMode widthMode,
                                          float height, YGMeasureMode heightMode) nothrow @nogc
{
    auto self = cast(ImageView) YGNodeGetContext(node);
    if (!self)
        return YGSize(0, 0);
    float w, h;
    self.preferredSize(w, h);
    return YGSize(w, h);
}
