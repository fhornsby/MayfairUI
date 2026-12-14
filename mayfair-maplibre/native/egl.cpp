#include <mbgl/gl/headless_backend.hpp>

#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <stdexcept>

namespace {

struct Display {
    EGLDisplay handle = EGL_NO_DISPLAY;
    EGLConfig config = nullptr;

    Display() {
        const auto platformDisplay = reinterpret_cast<PFNEGLGETPLATFORMDISPLAYEXTPROC>(
            eglGetProcAddress("eglGetPlatformDisplayEXT"));
        if (!platformDisplay)
            throw std::runtime_error("MapLibre requires an EGL platform display.");

        // Mesa can open a display with no native window system. EGL device displays also work
        // with drivers that expose the device platform instead.
        handle = platformDisplay(EGL_PLATFORM_SURFACELESS_MESA, EGL_DEFAULT_DISPLAY, nullptr);
        if (handle == EGL_NO_DISPLAY || !eglInitialize(handle, nullptr, nullptr)) {
            const auto queryDevices = reinterpret_cast<PFNEGLQUERYDEVICESEXTPROC>(
                eglGetProcAddress("eglQueryDevicesEXT"));
            EGLDeviceEXT devices[16];
            EGLint count = 0;
            handle = EGL_NO_DISPLAY;
            if (queryDevices && queryDevices(16, devices, &count)) {
                for (EGLint i = 0; i < count; ++i) {
                    const EGLDisplay candidate = platformDisplay(EGL_PLATFORM_DEVICE_EXT, devices[i], nullptr);
                    if (candidate != EGL_NO_DISPLAY && eglInitialize(candidate, nullptr, nullptr)) {
                        handle = candidate;
                        break;
                    }
                }
            }
        }
        if (handle == EGL_NO_DISPLAY)
            throw std::runtime_error("MapLibre could not initialize an offscreen EGL display.");

        const EGLint attributes[] = {EGL_RENDERABLE_TYPE, EGL_OPENGL_ES3_BIT,
                                    EGL_SURFACE_TYPE, EGL_PBUFFER_BIT, EGL_NONE};
        EGLint count = 0;
        if (!eglChooseConfig(handle, attributes, &config, 1, &count) || !count) {
            eglTerminate(handle);
            throw std::runtime_error("MapLibre requires an EGL configuration with OpenGL ES 3.");
        }
    }

    ~Display() { eglTerminate(handle); }
};

class OffscreenContext final : public mbgl::gl::HeadlessBackend::Impl {
public:
    OffscreenContext() {
        static const Display sharedDisplay;
        display = sharedDisplay.handle;
        if (!eglBindAPI(EGL_OPENGL_ES_API))
            throw std::runtime_error("MapLibre could not bind OpenGL ES.");

        const EGLint contextAttributes[] = {EGL_CONTEXT_CLIENT_VERSION, 3, EGL_NONE};
        context = eglCreateContext(display, sharedDisplay.config, EGL_NO_CONTEXT, contextAttributes);
        if (context == EGL_NO_CONTEXT)
            throw std::runtime_error("MapLibre could not create an EGL context.");

        const EGLint surfaceAttributes[] = {EGL_WIDTH, 1, EGL_HEIGHT, 1, EGL_NONE};
        surface = eglCreatePbufferSurface(display, sharedDisplay.config, surfaceAttributes);
        if (surface == EGL_NO_SURFACE) {
            eglDestroyContext(display, context);
            throw std::runtime_error("MapLibre could not create an offscreen EGL surface.");
        }
    }

    ~OffscreenContext() override {
        eglDestroySurface(display, surface);
        eglDestroyContext(display, context);
    }

    mbgl::gl::ProcAddress getExtensionFunctionPointer(const char *name) override {
        return eglGetProcAddress(name);
    }

    void activateContext() override {
        if (!eglMakeCurrent(display, surface, surface, context))
            throw std::runtime_error("MapLibre could not activate the offscreen EGL context.");
    }

    void deactivateContext() override {
        eglMakeCurrent(display, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
    }

private:
    EGLDisplay display;
    EGLContext context;
    EGLSurface surface;
};

} // namespace

// Supply the platform implementation for the pinned MapLibre Native build. The static library's
// default EGL implementation uses EGL_DEFAULT_DISPLAY, which depends on the host window system.
void mbgl::gl::HeadlessBackend::createImpl() {
    impl = std::make_unique<OffscreenContext>();
}
