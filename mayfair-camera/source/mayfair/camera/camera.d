module mayfair.camera.camera;

import core.atomic : atomicLoad, atomicStore;
import core.thread : Thread;
import core.time : Duration, msecs, nsecs, seconds;
import sdl;
import sdl.surface : SDL_Surface, SDL_ConvertSurface, SDL_DestroySurface;
import sdl.error : SDL_GetError;
import mayfair.media.backend : FrameMailbox, VideoFrame;
import mayfair.media.source;
import mayfair.properties;

/*
    A camera, capturing: a VideoSource, so a MediaView shows it (or a CameraView, which makes one
    for you), and anything else that wants its frames -- a recorder, a QR-code reader, an OpenCV
    pipeline -- watches it the same way, as many at once as like. Captured with SDL3, which asks
    V4L2 or PipeWire on Linux, AVFoundation on macOS and Media Foundation on Windows.

        auto camera = new Camera();                   // the first there is
        auto view = new MediaView(camera).mirrored(true);
        camera.start();
        ...
        camera.dispose();

        foreach (device; Camera.devices())            // or a particular one
            writeln(device.name, device.position, device.formats);
        auto back = new Camera(Camera.devices()[1], CameraFormat(1280, 720, 30));

    Making one opens nothing: start() does, and nothing waits. The camera's opened, and frames are
    taken from it, on a thread of the camera's own, and each is handed to the UI thread as it
    comes: a frame the UI thread was too busy for is dropped for the newer one, so a slow window
    never makes the video lag behind. `status` says how it's going -- `starting`, then `running`
    once there's been a frame, or `denied` if the person said no (some systems ask them the first
    time), or `failed` with `error` saying why.

    It goes on capturing until stop() or dispose(), whatever's showing it: a CameraView taken out
    of the window doesn't stop it. A camera that's stopped can be started again; one disposed of
    can't. dispose() has to be called -- a camera nothing refers to is still capturing, with its
    light on -- and returns at once, the closing done on the camera's thread.

    Frames are 32-bit 0xAARRGGBB, opaque, as VideoFrame has them, converted from whatever the
    camera gives by SDL as they're taken, with the camera's clock as their timestamp.
*/
final class Camera : VideoSource
{
public:
    /// The cameras there are, as SDL finds them now.
    static CameraDevice[] devices()
    {
        if (!initialise())
            return null;
        int count;
        auto ids = SDL_GetCameras(&count);
        if (!ids)
            return null;
        scope (exit) SDL_free(ids);
        CameraDevice[] list;
        foreach (id; ids[0 .. count])
            list ~= describe(id);
        return list;
    }

    /// A camera of `device`, or the first there is; capturing `format` -- or as near as it can --
    /// or the camera's own choice. Opens nothing until start().
    this(CameraDevice device = CameraDevice.init, CameraFormat format = CameraFormat.init)
    {
        _device = device;
        _wanted = format;
        mailbox = new FrameMailbox(&delivered, &releaseCaptured);
    }

    /// Which camera it is: the one asked for, or once it's started, the one it found.
    final CameraDevice device() nothrow @nogc { return _device; }

    /// How it's going.
    mixin(declareReadOnlyProperty!(CameraStatus, "status", "CameraStatus.stopped"));

    /// Why it failed, when it has.
    mixin(declareReadOnlyProperty!(string, "error", "null"));

    /// The format it's capturing, once it's started: the camera's, which may not be what was asked.
    mixin(declareReadOnlyProperty!(CameraFormat, "format", "CameraFormat.init"));

    /// Starts capturing, if it isn't. Returns at once: see status.
    void start()
    {
        if (_status == CameraStatus.disposed || thread)
            return;
        _setError(null);
        if (!initialise())
        {
            fail("Cameras can't be used here: " ~ sdlError());
            return;
        }
        if (!_device.id)
        {
            auto all = devices();
            if (!all.length)
            {
                fail("There's no camera");
                return;
            }
            _device = all[0];
        }
        _setStatus(CameraStatus.starting);
        generation++;
        atomicStore(stopping, false);
        const id = _device.id, wanted = _wanted, g = generation;
        thread = new Thread({ capture(id, wanted, g); });
        thread.isDaemon = true;
        thread.start();
    }

    /// Stops capturing, keeping the last frame. Returns at once.
    void stop()
    {
        if (!thread)
            return;
        atomicStore(stopping, true);
        thread = null; // it closes the camera and ends on its own
        generation++;  // and nothing it sends from now on is shown
        mailbox.clear();
        if (_status != CameraStatus.disposed)
            _setStatus(CameraStatus.stopped);
    }

    /// Stops it for good, and lets go of the frame it was showing.
    void dispose()
    {
        if (_status == CameraStatus.disposed)
            return;
        stop();
        mailbox.close();
        _setStatus(CameraStatus.disposed);
        if (frame)
        {
            frame.release();
            frame = null;
            watchers.tell();
        }
    }

    /// Called when it fails or is refused, with why.
    Camera onError(void delegate(string) handler) { _onError = handler; return this; }

    VideoFrame currentFrame() nothrow @nogc { return frame; }
    void watch(FrameWatcher watcher) { watchers.add(watcher); }
    void unwatch(FrameWatcher watcher) { watchers.remove(watcher); }

private:
    CameraDevice _device;
    CameraFormat _wanted;
    FrameMailbox mailbox;
    Thread thread;
    shared bool stopping;
    uint generation;   // which start() the camera thread's news is for
    VideoFrame frame;
    Watchers watchers;
    void delegate(string) _onError;

    void fail(string why)
    {
        _setError(why);
        _setStatus(CameraStatus.failed);
        if (_onError)
            _onError(why);
    }

    // The camera thread's news, on the UI thread
    void heard(uint g, CameraStatus s, string why, CameraFormat f)
    {
        if (g != generation || _status == CameraStatus.disposed)
            return;
        if (s == CameraStatus.failed || s == CameraStatus.denied)
            thread = null; // it's ended: start() can try again
        if (f.width)
            _setFormat(f);
        if (s == CameraStatus.failed || s == CameraStatus.denied)
        {
            _setError(why);
            _setStatus(s);
            if (_onError)
                _onError(why);
        }
        else
            _setStatus(s);
    }

    // A frame from the camera thread, on the UI thread
    void delivered(void* captured, uint g)
    {
        if (g != generation || _status == CameraStatus.disposed)
        {
            releaseCaptured(captured);
            return;
        }
        if (frame)
            frame.release();
        frame = new SurfaceFrame(cast(Captured*) captured);
        if (_status == CameraStatus.starting)
            _setStatus(CameraStatus.running);
        watchers.tell();
    }

    // ---- The camera's own thread: opens it, takes its frames, and closes it

    void capture(SDL_CameraID id, CameraFormat wanted, uint g)
    {
        import mayfair.windowing.platform : Platform;
        void tell(CameraStatus s, string why = null, CameraFormat f = CameraFormat.init)
        {
            Platform.runLater({ heard(g, s, why, f); });
        }

        SDL_CameraSpec spec;
        SDL_CameraSpec* asked = null;
        if (wanted.width)
        {
            spec = nearest(id, wanted);
            asked = &spec;
        }
        auto camera = SDL_OpenCamera(id, asked);
        if (!camera)
        {
            tell(CameraStatus.failed, "The camera wouldn't open: " ~ sdlError());
            return;
        }
        scope (exit) SDL_CloseCamera(camera);

        bool approved;
        auto checked = Duration.zero;
        while (!atomicLoad(stopping))
        {
            if (!approved)
            {
                const state = SDL_GetCameraPermissionState(camera);
                if (state < 0)
                {
                    tell(CameraStatus.denied, "Using the camera wasn't allowed");
                    return;
                }
                if (state == 0)
                {
                    Thread.sleep(50.msecs); // waiting for them to say: it can be a while
                    continue;
                }
                approved = true;
                SDL_CameraSpec got;
                if (SDL_GetCameraFormat(camera, &got))
                    tell(CameraStatus.starting, null, CameraFormat(got));
            }
            ulong timestamp;
            auto taken = SDL_AcquireCameraFrame(camera, &timestamp);
            if (!taken)
            {
                Thread.sleep(4.msecs);
                // Every second or so, whether it's still there: unplugged, it sends nothing more
                checked += 4.msecs;
                if (checked >= 1.seconds)
                {
                    checked = Duration.zero;
                    if (!present(id))
                    {
                        tell(CameraStatus.failed, "The camera was disconnected");
                        return;
                    }
                }
                continue;
            }
            // A copy in the format VideoFrame has, so the camera has its buffer back at once
            auto copy = SDL_ConvertSurface(taken, SDL_PixelFormat.SDL_PIXELFORMAT_ARGB8888);
            SDL_ReleaseCameraFrame(camera, taken);
            if (!copy)
                continue;
            mailbox.post(new Captured(copy, timestamp), g);
        }
    }

    static bool present(SDL_CameraID id)
    {
        int count;
        auto ids = SDL_GetCameras(&count);
        if (!ids)
            return false;
        scope (exit) SDL_free(ids);
        foreach (x; ids[0 .. count])
            if (x == id)
                return true;
        return false;
    }

    // The format the camera has that's nearest `wanted`: its size first, then its rate
    static SDL_CameraSpec nearest(SDL_CameraID id, CameraFormat wanted)
    {
        import std.math : abs;
        SDL_CameraSpec best;
        double bestScore = double.infinity;
        int count;
        auto specs = SDL_GetCameraSupportedFormats(id, &count);
        if (specs)
        {
            scope (exit) SDL_free(specs);
            foreach (s; specs[0 .. count])
            {
                const f = CameraFormat(*s);
                const score = abs(f.width * f.height - wanted.width * wanted.height) * 1000.0
                            + (wanted.framesPerSecond > 0 ? abs(f.framesPerSecond - wanted.framesPerSecond) : 0);
                if (score < bestScore)
                {
                    bestScore = score;
                    best = *s;
                }
            }
        }
        if (!best.width)
        {
            best.width = wanted.width;
            best.height = wanted.height;
            if (wanted.framesPerSecond > 0)
            {
                best.framerate_numerator = cast(int)(wanted.framesPerSecond * 1000);
                best.framerate_denominator = 1000;
            }
        }
        return best;
    }

    static CameraDevice describe(SDL_CameraID id)
    {
        import std.string : fromStringz;
        CameraDevice d;
        d.id = id;
        d.name = fromStringz(SDL_GetCameraName(id)).idup;
        switch (SDL_GetCameraPosition(id))
        {
            case SDL_CameraPosition.SDL_CAMERA_POSITION_FRONT_FACING: d.position = CameraPosition.front; break;
            case SDL_CameraPosition.SDL_CAMERA_POSITION_BACK_FACING: d.position = CameraPosition.back; break;
            default: d.position = CameraPosition.unknown; break;
        }
        int count;
        auto specs = SDL_GetCameraSupportedFormats(id, &count);
        if (specs)
        {
            scope (exit) SDL_free(specs);
            foreach (s; specs[0 .. count])
            {
                const f = CameraFormat(*s);
                bool seen;
                foreach (x; d.formats)
                    seen |= x == f;
                if (!seen)
                    d.formats ~= f;
            }
        }
        return d;
    }

    // SDL's camera subsystem, started once, on the thread that asks first: the UI thread
    static bool initialise()
    {
        __gshared bool started;
        if (!started)
            started = SDL_InitSubSystem(SDL_INIT_CAMERA);
        return started;
    }

    static string sdlError()
    {
        import std.string : fromStringz;
        return fromStringz(SDL_GetError()).idup;
    }
}

/// What a camera's doing.
enum CameraStatus
{
    stopped,   /// Not capturing: not started yet, or stopped
    starting,  /// Opened, and waiting for its first frame -- or for the person to allow it
    running,   /// Capturing
    denied,    /// The person, or the system, didn't allow it
    failed,    /// It couldn't go on: see error
    disposed,  /// dispose() was called
}

/// Which way a camera faces, where the system knows: a phone's or a tablet's.
enum CameraPosition { unknown, front, back }

/// One of the cameras there are: see Camera.devices().
struct CameraDevice
{
    uint id;                  /// SDL's, for as long as it's plugged in; 0 for none
    string name;
    CameraPosition position;
    CameraFormat[] formats;   /// The sizes and rates it can capture
}

/// A size and rate a camera captures at.
struct CameraFormat
{
    int width, height;
    double framesPerSecond = 0;  /// 0 for whatever the camera does

    this(int width, int height, double framesPerSecond = 0) nothrow @nogc
    {
        this.width = width;
        this.height = height;
        this.framesPerSecond = framesPerSecond;
    }

    this(ref const SDL_CameraSpec s) nothrow @nogc
    {
        width = s.width;
        height = s.height;
        framesPerSecond = s.framerate_denominator ? cast(double) s.framerate_numerator / s.framerate_denominator : 0;
    }

    string toString() const
    {
        import std.format : format;
        return framesPerSecond > 0 ? format!"%dx%d@%g"(width, height, framesPerSecond) : format!"%dx%d"(width, height);
    }
}

private:

/*
    SDL_Surface's fields, as SDL 3's public header lays them out: the D binding has the struct as
    opaque, and a frame needs its pixels. SDL keeps this layout as part of its ABI.
*/
struct SurfaceFields
{
    uint flags;
    uint format;
    int w, h;
    int pitch;
    void* pixels;
    int refcount;
    void* reserved;
}

// A frame as the camera thread took it, until the UI thread makes it a SurfaceFrame: the surface
// SDL converted it into, and when the camera took it
struct Captured
{
    SDL_Surface* surface;
    ulong timestamp;
}

void releaseCaptured(void* p) nothrow @nogc
{
    auto c = cast(Captured*) p;
    if (c.surface)
        SDL_DestroySurface(c.surface);
    c.surface = null;
}

/// A frame of a camera's: a surface SDL converted it into, which it owns.
final class SurfaceFrame : VideoFrame
{
    this(Captured* c)
    {
        const f = cast(const(SurfaceFields)*) c.surface;
        super(f.w, f.h, 1, c.timestamp.nsecs);
        surface = c.surface;
        c.surface = null; // the frame's now
    }

    override const(ubyte)[] map(out size_t stride) nothrow @nogc
    {
        if (!surface)
            return null;
        const f = cast(const(SurfaceFields)*) surface;
        stride = f.pitch;
        return (cast(const(ubyte)*) f.pixels)[0 .. cast(size_t) f.pitch * f.h];
    }

    override void unmap() nothrow @nogc {}

    override void release() nothrow @nogc
    {
        if (surface)
            SDL_DestroySurface(surface);
        surface = null;
    }

private:
    SDL_Surface* surface;
}

unittest
{
    // SurfaceFields read against a surface SDL made: its size, pitch and pixels where SDL put them
    import sdl.pixels : SDL_PixelFormat;
    import sdl.surface : SDL_CreateSurface;
    auto s = SDL_CreateSurface(3, 2, SDL_PixelFormat.SDL_PIXELFORMAT_ARGB8888);
    assert(s);
    auto f = cast(SurfaceFields*) s;
    assert(f.w == 3 && f.h == 2 && f.pitch >= 12 && f.pixels);
    foreach (y; 0 .. 2)
        foreach (x; 0 .. 3)
            (cast(uint*)(cast(ubyte*) f.pixels + y * f.pitch))[x] = 0xFF000000 | (y << 8) | x;
    auto frame = new SurfaceFrame(new Captured(s, 1_000_000));
    assert(frame.width == 3 && frame.height == 2 && frame.timestamp == 1.msecs);
    size_t stride;
    auto bytes = frame.map(stride);
    assert(stride == f.pitch && bytes.length == stride * 2);
    assert((cast(const(uint)*)(bytes.ptr + stride))[2] == 0xFF000102, "the second row's third pixel");
    frame.release();
    assert(frame.map(stride) is null, "released, the surface is gone");
}
