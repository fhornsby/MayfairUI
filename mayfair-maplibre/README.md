# Mayfair MapView

`MapView` embeds MapLibre Native in a Linux Mayfair window. The widget pans by dragging and
zooms around the pointer with the wheel or a double-click. With keyboard focus, the arrow keys
pan and Plus and Minus zoom. Its camera, loading state, errors and source attribution are
observable Mayfair properties.

Add `mayfairui:mayfair-maplibre` to your DUB dependencies and import `mayfair.maplibre`.

```d
import mayfair;
import mayfair.maplibre;

void main()
{
    auto app = new App("Map");
    auto map = new MapView("https://demotiles.maplibre.org/style.json");
    map.setCamera(MapCamera(51.5072, -0.1276, 4));
    app.scene = new Scene(map);
    app.run();
}
```

Supply a [MapLibre style](https://maplibre.org/maplibre-style-spec/) with `loadStyle(url)` or
`loadStyleJSON(json)`. The style determines the vector or raster sources, sprites and glyphs.
Resources in inline styles should use absolute URLs. Use a tile provider appropriate for your app
and display its required attribution. `attributionProperty` reports the credits declared by the
sources, which can include HTML links.

Use `setCamera` for a latitude, longitude, zoom, bearing and pitch, or `panBy` and `zoomBy` for
relative changes. Call these methods on the Mayfair UI thread. The widget starts its renderer
when laid out and releases it when removed from a window. Its style and camera are used again
on reattachment. The style and tile cache is in memory.

## Build and run

Install the [Mayfair dependencies](../README.md) and a C++20 compiler. The renderer uses OpenGL
ES 3 through EGL and works with Wayland and X11 Mayfair windows. Install these additional
development packages on Debian and Ubuntu.

```sh
sudo apt install libegl-dev libopengl-dev libcurl4-openssl-dev \
  libuv1-dev libpng-dev libicu-dev libjpeg-dev libwebp-dev zlib1g-dev
```

The first build fetches and compiles a pinned MapLibre Native revision with CMake and Ninja.
DUB copies the renderer's shared library and upstream license notices next to the application.
Include both when shipping an app built with this package.

```sh
cd mayfair-maplibre/example
dub run --compiler=ldc2
dub run --compiler=ldc2 -- https://demotiles.maplibre.org/style.json
```

The default example uses MapLibre's demo tiles. Other styles can be tried by passing their
URL to the example.
