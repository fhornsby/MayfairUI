module mayfair.maplibre.view;

import std.algorithm.comparison : clamp, max;
import std.math : ceil, isFinite;
import std.string : fromStringz, toStringz;

import mayfair.accessibility : AccessibleRole;
import mayfair.layout;
import mayfair.maplibre.native;
import mayfair.properties;
import mayfair.renderers.thorvg;
import mayfair.widgets.input;
import mayfair.widgets.widget;
import mayfair.windowing.platform : Notifier;
import mayfair_maplibre_c;

/// The map centre in degrees and the MapLibre camera's zoom, bearing and pitch.
struct MapCamera
{
    double latitude = 0, longitude = 0, zoom = 1, bearing = 0, pitch = 0;
}

/// An interactive MapLibre Native map rendered as part of the Mayfair scene.
class MapView : Widget
{
public:
    this(string styleUrl = null)
    {
        styleClass.add("map-view");
        setAccessibleRole(AccessibleRole.image);
        setAccessibleText("Map");
        setFocusTraversable(true);
        setCursor(Cursor.hand);
        setPrefWidth(640);
        setPrefHeight(480);
        _notifier = new Notifier(&requestUpdate);
        if (styleUrl.length)
            loadStyle(styleUrl);
    }

    /// The current camera. Changes requested while attached are reported by the renderer.
    mixin(declareReadOnlyProperty!(MapCamera, "camera", "MapCamera.init"));
    /// Whether the current map style and its initial resources are loading.
    mixin(declareReadOnlyProperty!(bool, "loading", "false"));
    /// The last style or renderer error. Cleared when loading a new style.
    mixin(declareReadOnlyProperty!(string, "loadError", "null"));
    /// Source attribution supplied by the active style, one entry per line. It may contain HTML.
    mixin(declareReadOnlyProperty!(string, "attribution", "null"));

    /// Loads a MapLibre style from an absolute URL. The style supplies tiles, glyphs and sprites.
    final void loadStyle(string url)
    {
        queueStyle(url, false);
    }

    /// Loads a MapLibre style supplied directly as JSON. Resource URLs should be absolute.
    final void loadStyleJSON(string json)
    {
        queueStyle(json, true);
    }

    /// Moves to the given camera. MapLibre applies its usual camera bounds.
    final void setCamera(MapCamera target)
    {
        if (!(isFinite(target.latitude) && isFinite(target.longitude) && isFinite(target.zoom)
              && isFinite(target.bearing) && isFinite(target.pitch)))
            throw new Exception("Map camera values must be finite.");

        target.latitude = clamp(target.latitude, -90.0, 90.0);
        target.zoom = clamp(target.zoom, 0.0, 25.0);
        if (_map)
            _library.camera(_map, nativeCamera(target));
        else
            _setCamera(target);
    }

    /// Pans the map by the given number of widget points.
    final void panBy(double dx, double dy)
    {
        if (_map && isFinite(dx) && isFinite(dy))
            _library.pan(_map, dx, dy);
    }

    /// Zooms about the centre of the map by a number of zoom levels.
    final void zoomBy(double levels)
    {
        if (isFinite(levels))
        {
            if (_map)
                _library.zoom(_map, clamp(levels, -25.0, 25.0), _innerWidth / 2, _innerHeight / 2);
            else
            {
                auto target = _camera;
                target.zoom = clamp(target.zoom + levels, 0.0, 25.0);
                _setCamera(target);
            }
        }
    }

protected:
    override bool takesChildren() const nothrow @nogc { return false; }

    override void mounted() nothrow
    {
        _holder = addPaint(tvg_scene_new());
        _sizeChanged = _styleChanged = true;
        requestUpdate();
    }

    override void unmounted()
    {
        _dragging = false;
        _attempted = false;
        _holder = _picture = null;
        if (_map)
        {
            auto map = _map;
            _map = null;
            // Joining the worker ends the native callbacks before the widget can be collected.
            auto lastCamera = _camera;
            if (auto snapshot = _library.take(map))
            {
                lastCamera = widgetCamera(snapshot.camera);
                _library.release(snapshot);
            }
            _library.destroy(map);
            _setCamera(lastCamera);
            _setLoading(false);
        }
    }

    override void laidOut(float x, float y, float w, float h) nothrow @nogc
    {
        _left = YGNodeLayoutGetPadding(node, YGEdgeLeft);
        _top = YGNodeLayoutGetPadding(node, YGEdgeTop);
        _innerWidth = max(0.0f, w - _left - YGNodeLayoutGetPadding(node, YGEdgeRight));
        _innerHeight = max(0.0f, h - _top - YGNodeLayoutGetPadding(node, YGEdgeBottom));
        const width = cast(uint) ceil(_innerWidth), height = cast(uint) ceil(_innerHeight);
        const scale = scene ? clamp(scene.pixelScale, 1.0f, 4.0f) : 1.0f;
        if (_width != width || _height != height || _scale != scale)
        {
            _width = width;
            _height = height;
            _scale = scale;
            _sizeChanged = true;
            requestUpdate();
        }
    }

    override void update()
    {
        if (!_holder || !_width || !_height)
            return;
        if (!_map && !_attempted && _style.length)
            start();
        if (!_map)
            return;

        if (_sizeChanged)
        {
            _sizeChanged = false;
            _library.resize(_map, _width, _height, _scale);
        }
        if (_styleChanged)
        {
            _styleChanged = false;
            _library.style(_map, toStringz(_style), _inlineStyle);
        }
        if (auto snapshot = _library.take(_map))
        {
            scope (exit) _library.release(snapshot);
            showFrame(*snapshot);
            _setCamera(widgetCamera(snapshot.camera));
            if (!_map) return; // A listener may detach the view.
            const credits = fromStringz(snapshot.attribution);
            if (_attribution != credits)
                _setAttribution(credits.idup);
            if (!_map) return;
            const message = fromStringz(snapshot.error);
            if (_loadError != message)
                _setLoadError(message.idup);
            if (!_map) return;
            _setLoading(snapshot.loading);
        }
    }

    override void paint(float x, float y, float w, float h) nothrow @nogc
    {
        if (_picture)
        {
            auto transform = Tvg_Matrix(_innerWidth / _frameWidth, 0, x + _left,
                                       0, _innerHeight / _frameHeight, y + _top, 0, 0, 1);
            tvg_paint_set_transform(_picture, &transform);
        }
    }

    override void handleMouse(ref MouseEvent event)
    {
        if (!_map)
            return;
        const x = event.x - _left, y = event.y - _top;
        switch (event.type)
        {
            case MouseEventType.pressed:
                if (event.button == MouseButton.primary && inMap(x, y))
                {
                    _dragging = true;
                    _lastX = x;
                    _lastY = y;
                    requestFocus();
                    event.consume();
                }
                break;
            case MouseEventType.dragged:
                if (_dragging)
                {
                    panBy(x - _lastX, y - _lastY);
                    _lastX = x;
                    _lastY = y;
                    event.consume();
                }
                break;
            case MouseEventType.released:
                if (_dragging && event.button == MouseButton.primary)
                {
                    _dragging = false;
                    event.consume();
                }
                break;
            case MouseEventType.clicked:
                if (event.button == MouseButton.primary && event.clickCount == 2 && inMap(x, y))
                {
                    _library.zoom(_map, 1, x, y);
                    event.consume();
                }
                break;
            default:
                break;
        }
    }

    override void handleScroll(ref ScrollEvent event)
    {
        const x = event.x - _left, y = event.y - _top;
        if (!_map || !inMap(x, y) || event.deltaY == 0)
            return;
        _library.zoom(_map, clamp(event.deltaY / 200.0, -4.0, 4.0), x, y);
        event.consume();
    }

    override void handleKey(ref KeyEvent event)
    {
        if (!_map || event.type != KeyEventType.pressed || event.control || event.alt || event.meta)
            return;
        switch (event.code)
        {
            case KeyCode.left: panBy(64, 0); break;
            case KeyCode.right: panBy(-64, 0); break;
            case KeyCode.up: panBy(0, 64); break;
            case KeyCode.down: panBy(0, -64); break;
            case cast(KeyCode) '+':
            case cast(KeyCode) '=': zoomBy(1); break;
            case cast(KeyCode) '-': zoomBy(-1); break;
            default: return;
        }
        event.consume();
    }

private:
    MapLibrary _library;
    MFMap* _map;
    Notifier _notifier;
    string _style;
    bool _inlineStyle, _attempted, _sizeChanged, _styleChanged, _dragging;
    uint _width, _height, _frameWidth, _frameHeight;
    float _scale = 1, _left, _top, _innerWidth, _innerHeight, _lastX, _lastY;
    Tvg_Paint _holder, _picture;

    void queueStyle(string style, bool json)
    {
        if (!style.length)
            throw new Exception("MapView needs a style URL or JSON.");
        _style = style;
        _inlineStyle = json;
        _styleChanged = true;
        _attempted = false;
        requestUpdate();
    }

    void start()
    {
        _attempted = true;
        try
        {
            _library = mapLibrary();
            _map = _library.create(&notifyMap, cast(void*) _notifier, nativeCamera(_camera));
            if (!_map)
                _setLoadError("Could not start the MapLibre renderer.");
        }
        catch (Exception e)
        {
            _setLoadError(e.msg);
        }
    }

    bool inMap(float x, float y) const nothrow @nogc
    {
        return x >= 0 && y >= 0 && x < _innerWidth && y < _innerHeight;
    }

    void showFrame(ref const MFMapSnapshot snapshot) nothrow @nogc
    {
        if (!snapshot.pixels || !_holder || !snapshot.width || !snapshot.height)
            return;
        auto picture = tvg_picture_new();
        // The native worker supplies premultiplied ABGR words. ThorVG keeps its own copy.
        if (tvg_picture_load_raw(picture, snapshot.pixels, snapshot.width, snapshot.height,
                                TVG_COLORSPACE_ABGR8888, true) != TVG_RESULT_SUCCESS)
        {
            tvg_paint_rel(picture);
            return;
        }
        if (_picture)
            tvg_scene_remove(_holder, _picture);
        _picture = picture;
        _frameWidth = snapshot.width;
        _frameHeight = snapshot.height;
        tvg_scene_add(_holder, _picture);
        invalidate();
    }
}

private extern (C) void notifyMap(void* context) nothrow @nogc
{
    (cast(Notifier) context).signal();
}

private MFMapCamera nativeCamera(MapCamera camera) nothrow @nogc
{
    return MFMapCamera(camera.latitude, camera.longitude, camera.zoom, camera.bearing, camera.pitch);
}

private MapCamera widgetCamera(MFMapCamera camera) nothrow @nogc
{
    return MapCamera(camera.latitude, camera.longitude, camera.zoom, camera.bearing, camera.pitch);
}
