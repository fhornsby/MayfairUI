import std.format : format;

import mayfair;
import mayfair.maplibre;

void main(string[] args)
{
    enum demoStyle = "https://demotiles.maplibre.org/style.json";
    const useDemo = args.length == 1;
    auto app = new App("Mayfair MapView");
    auto map = new MapView(useDemo ? demoStyle : args[1]).grow(1);
    const home = MapCamera(15, 8, 1.75);
    map.setCamera(home);

    auto zoomIn = new Button("+").accessibleText("Zoom in").onAction({ map.zoomBy(1); });
    auto zoomOut = new Button("−").accessibleText("Zoom out").onAction({ map.zoomBy(-1); });
    auto reset = new Button("Reset view").onAction({ map.setCamera(home); });
    auto position = new Label().grow(1);
    auto attribution = new Label(useDemo ? "MapLibre demo tiles" : "");
    auto status = new Label().padding(8).visible(false);
    auto bar = new Row().padding(8).spacing(8);
    bar.add(zoomIn);
    bar.add(zoomOut);
    bar.add(reset);
    bar.add(position);
    bar.add(attribution);

    void showPosition(MapCamera camera)
    {
        position.setText(format!"%.2f°, %.2f°   Zoom %.1f"(camera.latitude, camera.longitude, camera.zoom));
    }

    void showStatus()
    {
        const message = map.loadError.length ? map.loadError : map.loading ? "Loading map…" : "";
        status.setText(message);
        status.setVisible(message.length != 0);
    }

    map.cameraProperty.addListener((oldValue, newValue) { showPosition(newValue); });
    map.loadErrorProperty.addListener((oldValue, newValue) { showStatus(); });
    map.loadingProperty.addListener((oldValue, newValue) { showStatus(); });
    map.attributionProperty.addListener((oldValue, newValue) {
        if (!useDemo)
            attribution.setText(newValue);
    });
    showPosition(map.camera);

    auto content = new Column();
    content.add(bar);
    content.add(map);
    content.add(status);
    app.scene = new Scene(content);
    app.run();
}
