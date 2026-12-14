#include "map.h"

#include <mbgl/gfx/backend_scope.hpp>
#include <mbgl/gfx/headless_frontend.hpp>
#include <mbgl/map/map.hpp>
#include <mbgl/style/style.hpp>
#include <mbgl/util/async_task.hpp>
#include <mbgl/util/thread.hpp>

#include <bit>
#include <cmath>
#include <exception>
#include <memory>
#include <mutex>
#include <set>
#include <string>
#include <utility>

namespace {

struct Snapshot : MFMapSnapshot {
    mbgl::PremultipliedImage frame;
    std::string errorText, attributionText;
};

struct Output {
    Output(MFMapNotify signal, void *data, MFMapCamera initial)
        : notify(signal), context(data), camera(initial) {}

    template<typename Change> void publish(Change change) {
        {
            std::lock_guard lock(mutex);
            change();
            dirty = true;
        }
        notify(context);
    }

    void failed(const char *message) {
        publish([&] {
            loading = false;
            error = message;
        });
    }

    MFMapSnapshot *take() {
        std::lock_guard lock(mutex);
        if (!dirty)
            return nullptr;
        auto result = std::make_unique<Snapshot>();
        result->errorText = error;
        result->attributionText = attribution;
        result->frame = std::move(frame);
        result->pixels = reinterpret_cast<const uint32_t *>(result->frame.data.get());
        result->width = result->frame.size.width;
        result->height = result->frame.size.height;
        result->camera = camera;
        result->loading = loading;
        result->error = result->errorText.c_str();
        result->attribution = result->attributionText.c_str();
        dirty = false;
        return result.release();
    }

    MFMapNotify notify;
    void *context;
    std::mutex mutex;
    MFMapCamera camera;
    mbgl::PremultipliedImage frame;
    std::string error, attribution;
    bool dirty = false;
    bool loading = false;
};

class Frontend final : public mbgl::HeadlessFrontend {
public:
    Frontend(mbgl::Size dimensions, float scale, Output &sink)
        : HeadlessFrontend(dimensions, scale, mbgl::gfx::HeadlessBackend::SwapBehaviour::NoFlush,
                           mbgl::gfx::ContextMode::Unique, std::nullopt, false),
          output(sink), redraw([this] { draw(); }) {}

    void update(std::shared_ptr<mbgl::UpdateParameters> parameters) override {
        HeadlessFrontend::update(std::move(parameters));
        redraw.send();
    }

private:
    Output &output;
    mbgl::util::AsyncTask redraw;

    void draw() {
        try {
            mbgl::gfx::BackendScope scope(*getBackend());
            renderFrame();
            auto image = readStillImage();
            if constexpr (std::endian::native == std::endian::big) {
                // Keep ABGR as the numeric pixel word, regardless of byte order.
                for (std::size_t i = 0; i < image.bytes(); i += 4) {
                    std::swap(image.data[i], image.data[i + 3]);
                    std::swap(image.data[i + 1], image.data[i + 2]);
                }
            }
            output.publish([&] { output.frame = std::move(image); });
        } catch (const std::exception &error) {
            output.failed(error.what());
        }
    }
};

class Engine final : public mbgl::MapObserver {
public:
    Engine(Output *sink, MFMapCamera initial) : output(*sink), camera(initial) {}

    void resize(unsigned width, unsigned height, float ratio) {
        const mbgl::Size size{width, height};
        if (map && ratio == scale) {
            frontend->setSize(size);
            map->setSize(size);
            return;
        }

        // Pixel ratio is fixed when creating a MapLibre renderer. Recreate it on monitor changes
        // while preserving the map position and the style selected by the app.
        map.reset();
        frontend.reset();
        scale = ratio;
        auto next = std::make_unique<Frontend>(size, ratio, output);
        {
            mbgl::gfx::BackendScope scope(*next->getBackend());
            next->getBackend()->getContext();
        }
        mbgl::MapOptions options;
        options.withMapMode(mbgl::MapMode::Continuous).withSize(size).withPixelRatio(ratio);
        auto nextMap = std::make_unique<mbgl::Map>(*next, *this, options,
            mbgl::ResourceOptions::Default().withCachePath(":memory:"));
        frontend = std::move(next);
        map = std::move(nextMap);
        jump(camera);
        loadStyle();
    }

    void style(std::string data, bool json) {
        styleData = std::move(data);
        inlineStyle = json;
        loadStyle();
    }

    void jump(MFMapCamera target) {
        camera = target;
        if (map) {
            map->jumpTo(mbgl::CameraOptions().withCenter(mbgl::LatLng(target.latitude, target.longitude))
                .withZoom(target.zoom).withBearing(target.bearing).withPitch(target.pitch));
            readCamera();
        }
    }

    void pan(double dx, double dy) {
        if (map)
            map->moveBy({dx, dy});
    }

    void zoom(double levels, double x, double y) {
        if (map)
            map->scaleBy(std::exp2(levels), mbgl::ScreenCoordinate{x, y});
    }

    template<typename Method, typename... Args> void run(Method method, Args... args) {
        try {
            (this->*method)(std::move(args)...);
        } catch (const std::exception &error) {
            output.failed(error.what());
        }
    }

private:
    Output &output;
    MFMapCamera camera;
    std::string styleData;
    bool inlineStyle = false;
    float scale = 1;
    std::unique_ptr<Frontend> frontend;
    std::unique_ptr<mbgl::Map> map;

    void loadStyle() {
        if (!map || styleData.empty())
            return;

        output.publish([&] {
            output.error.clear();
            output.attribution.clear();
            output.loading = true;
        });
        if (inlineStyle)
            map->getStyle().loadJSON(styleData);
        else
            map->getStyle().loadURL(styleData);
    }

    void readCamera() {
        if (!map)
            return;
        const auto options = map->getCameraOptions();
        const auto centre = options.center.value_or(mbgl::LatLng(0, 0));
        camera = {centre.latitude(), centre.longitude(), options.zoom.value_or(0),
                  options.bearing.value_or(0), options.pitch.value_or(0)};
        output.publish([&] { output.camera = camera; });
    }

    void readAttribution() {
        if (!map)
            return;
        std::set<std::string> credits;
        for (const auto *source : map->getStyle().getSources()) {
            if (auto text = source->getAttribution(); text && !text->empty())
                credits.insert(std::move(*text));
        }

        std::string joined;
        for (const auto &credit : credits) {
            if (!joined.empty())
                joined += '\n';
            joined += credit;
        }
        output.publish([&] { output.attribution = std::move(joined); });
    }

    void onCameraDidChange(CameraChangeMode) override { readCamera(); }
    void onSourceChanged(mbgl::style::Source &) override { readAttribution(); }
    void onDidFinishLoadingStyle() override { readAttribution(); }

    void onDidFinishLoadingMap() override {
        output.publish([&] { output.loading = false; });
    }

    void onDidFailLoadingMap(mbgl::MapLoadError, const std::string &error) override {
        output.failed(error.c_str());
    }
};

} // namespace

struct MFMap {
    MFMap(MFMapNotify signal, void *context, MFMapCamera camera)
        : output(signal, context, camera), worker("mayfair-map", &output, camera) {}

    template <typename Method, typename... Args> void send(Method method, Args... args) {
        worker.actor().invoke(&Engine::run<Method, Args...>, method, std::move(args)...);
    }

    Output output;
    mbgl::util::Thread<Engine> worker;
};

MFMap *mf_map_create(MFMapNotify signal, void *context, MFMapCamera camera) {
    try {
        return new MFMap(signal, context, camera);
    } catch (const std::exception &) {
        return nullptr;
    }
}

void mf_map_destroy(MFMap *map) { delete map; }

void mf_map_resize(MFMap *map, unsigned width, unsigned height, float scale) {
    map->send(&Engine::resize, width, height, scale);
}

void mf_map_style(MFMap *map, const char *style, bool json) {
    map->send(&Engine::style, std::string(style), json);
}

void mf_map_camera(MFMap *map, MFMapCamera camera) { map->send(&Engine::jump, camera); }
void mf_map_pan(MFMap *map, double dx, double dy) { map->send(&Engine::pan, dx, dy); }
void mf_map_zoom(MFMap *map, double levels, double x, double y) { map->send(&Engine::zoom, levels, x, y); }

MFMapSnapshot *mf_map_take(MFMap *map) { return map->output.take(); }
void mf_map_release(MFMapSnapshot *snapshot) { delete static_cast<Snapshot *>(snapshot); }
