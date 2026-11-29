module mayfair.renderers.cpu;

import mayfair.renderers.renderer;
import mayfair.log;
import mayfair.renderers.thorvg;
import mayfair.trace;
import sdl;
import sdl.cpuinfo;
import sdl.surface;
import sdl.error;


/*
    Draws with ThorVG's CPU engine straight into the window's own buffer (SDL_GetWindowSurface).

    On Wayland this resizes far more smoothly than a GPU surface. Wayland says a window's size is the
    size of the buffer it hands the compositor, so a Vulkan surface has to throw away its swapchain of
    3-4 images and build a new one on every size change, which measured 3-5 ms here. A CPU buffer is
    just reallocated. GTK falls back the same way (GSK_RENDERER=cairo), as does iced (tiny-skia).

    A window can have either a surface or an SDL_Renderer, not both. Mayfair uses no SDL_Renderer.
*/
class CpuRenderer : Renderer
{
@nogc nothrow:
private:
    SDL_Window* window;
    Tvg_Canvas _canvas;
    uint* pixels;
    uint stride; // in pixels, not bytes
    uint width, height;
    uint targetWidth, targetHeight; // what ThorVG was last told the buffer's size is
    bool fresh = true;  // the buffer's new to ThorVG: nothing of the last frame's in it
    bool whole = true;  // the window's to be handed all of the next frame, not only what changed
    Tvg_Colorspace colourSpace;
    uint[] checkCopy;   // MAYFAIR_DAMAGE_CHECK's: the frame as drawn in part, to compare with it drawn whole
    version (Posix) {
        import mayfair.windowing.wayland.shm : ShmPresenter;
        ShmPresenter wayland; // on Wayland, the frames put on the window by Mayfair, not SDL
        bool onWayland;
    }

    /*
        Points ThorVG at the window's current buffer. SDL hands out a new one when the window is
        resized, and may swap buffers between frames, so this runs before every frame as well.
    */
    bool useWindowBuffer(){
        version (Posix) if (onWayland) {
            if (!wayland.resize(width, height))
                return false;
            return useBuffer(wayland.pixels, width, TVG_COLORSPACE_ARGB8888);
        }
        auto surface = cast(SDL_SurfaceFields*) SDL_GetWindowSurface(window);
        if (!surface) {
            logWarning("SDL_GetWindowSurface failed: %s", SDL_GetError());
            return false;
        }
        if (surface.w != width || surface.h != height) {
            // Also catches the mirrored struct below not matching SDL's, rather than drawing through a
            // wrong pointer
            logWarning("Window buffer is %dx%d, expected %ux%u", surface.w, surface.h, width, height);
            return false;
        }
        if (surface.flags & SDL_SURFACE_LOCK_NEEDED) {
            logWarning("Window buffer needs locking, which isn't supported yet");
            return false;
        }

        Tvg_Colorspace cs;
        switch (surface.format) {
            case SDL_PixelFormat.SDL_PIXELFORMAT_XRGB8888:
            case SDL_PixelFormat.SDL_PIXELFORMAT_ARGB8888:
                cs = TVG_COLORSPACE_ARGB8888;
                break;
            case SDL_PixelFormat.SDL_PIXELFORMAT_XBGR8888:
            case SDL_PixelFormat.SDL_PIXELFORMAT_ABGR8888:
                cs = TVG_COLORSPACE_ABGR8888;
                break;
            default:
                logWarning("Unsupported window buffer format 0x%08x", surface.format);
                return false;
        }
        return useBuffer(cast(uint*) surface.pixels, surface.pitch / 4, cs);
    }

    bool useBuffer(uint* at, uint rowPixels, Tvg_Colorspace cs){
        // Only tell ThorVG when something actually changed; it resets the canvas each time. The
        // size too: a new buffer can be at the old one's address, with the same stride -- a menu's
        // window, made shorter for the next menu -- and drawing the old height into it overruns it.
        if (pixels is at && stride == rowPixels && colourSpace == cs
            && targetWidth == width && targetHeight == height)
            return true;
        pixels = at;
        stride = rowPixels;
        colourSpace = cs;
        targetWidth = width;
        targetHeight = height;
        fresh = whole = true;
        if (tvg_swcanvas_set_target(_canvas, pixels, stride, width, height, colourSpace) != TVG_RESULT_SUCCESS) {
            logWarning("tvg_swcanvas_set_target failed for %ux%u", width, height);
            return false;
        }
        return true;
    }

public:
    /// SDL_GetWindowSurface works on a plain window
    SDL_WindowFlags windowFlags(){
        return cast(SDL_WindowFlags) 0;
    }

    bool initialise(SDL_Window* window){
        this.window = window;
        /*
            On X11, the window's own buffer, put to the window with XShm, a rectangle at a time:
            only what changed goes. Left to itself SDL makes the buffer a texture, drawn whole
            through OpenGL every frame. Asked before the first window's buffer is made, unless
            the user's set it themselves.
        */
        import core.stdc.string : strcmp;
        import sdl.hints : SDL_GetHint, SDL_SetHint, SDL_HINT_FRAMEBUFFER_ACCELERATION;
        const driver = SDL_GetCurrentVideoDriver();
        if (driver && strcmp(driver, "x11") == 0 && !SDL_GetHint(SDL_HINT_FRAMEBUFFER_ACCELERATION))
            SDL_SetHint(SDL_HINT_FRAMEBUFFER_ACCELERATION, "0");
        // On Wayland, buffers of Mayfair's own (see mayfair.windowing.wayland.shm), unless
        // MAYFAIR_WAYLAND_SHM=0 leaves it to SDL
        version (Posix) {
            import core.stdc.stdlib : getenv;
            const shm = getenv("MAYFAIR_WAYLAND_SHM");
            onWayland = !(shm && strcmp(shm, "0") == 0) && wayland.open(window);
        }
        if (tvg_engine_init(SDL_GetNumLogicalCPUCores()) != TVG_RESULT_SUCCESS) {
            logWarning("tvg_engine_init failed");
            return false;
        }
        _canvas = tvg_swcanvas_create(TVG_ENGINE_OPTION_DEFAULT);
        if (!_canvas) {
            logWarning("tvg_swcanvas_create failed");
            return false;
        }
        return true;
    }

    void release(){
        version (Posix) {
            wayland.close();
            onWayland = false;
        }
        if (_canvas) {
            tvg_canvas_destroy(_canvas);
            tvg_engine_term();
        }
        _canvas = null;
        pixels = null;
    }

    Tvg_Canvas canvas(){
        return _canvas;
    }

    bool resize(uint w, uint h){
        if (w == width && h == height)
            return true;
        width = w;
        height = h;
        const start = traceNow();
        // SDL throws the old buffer away and makes one of the new size
        const ok = useWindowBuffer();
        trace("cpu   resize to %ux%u  %.2f ms", w, h, traceMs(start, traceNow()));
        return ok;
    }

    /*
        Only what changed is drawn again. The buffer keeps the last frame, and ThorVG's CPU engine
        keeps track of what each paint covered when it was last drawn: it clears and redraws only
        where something changed, and says where that was, so only that's handed to the window.
    */
    void present(){
        if (!useWindowBuffer())
            return;
        const start = traceNow();
        tvg_canvas_update(_canvas);
        tvg_canvas_draw(_canvas, fresh); // cleared only when there's nothing of the last frame to keep
        fresh = false;
        const afterDraw = traceNow();
        // ThorVG rasterises on its worker threads, so this is where the drawing actually gets waited on
        tvg_canvas_sync(_canvas);
        const afterSync = traceNow();

        enum maxRects = 32;
        int[maxRects * 4] xywh;
        int count = -1;
        tvg_canvas_get_damage(_canvas, xywh.ptr, maxRects, &count);
        if (count >= 0 && damageCheck)
            checkDamage(xywh[0 .. count * 4]);
        if (whole)
            count = -1;
        whole = false;
        SDL_Rect[maxRects] rects;
        long area;
        foreach (i; 0 .. count > 0 ? count : 0) {
            rects[i] = SDL_Rect(xywh[i * 4], xywh[i * 4 + 1], xywh[i * 4 + 2], xywh[i * 4 + 3]);
            area += cast(long) rects[i].w * rects[i].h;
        }
        version (Posix) if (onWayland) {
            static assert(ShmPresenter.Rect.sizeof == SDL_Rect.sizeof);
            wayland.present(cast(ShmPresenter.Rect[]) rects[0 .. count > 0 ? count : 0], count < 0);
        }
        if (count < 0 && !waylandOwn)
            SDL_UpdateWindowSurface(window);
        else if (count > 0 && !waylandOwn)
            SDL_UpdateWindowSurfaceRects(window, rects.ptr, count);
        if (count != 0)
            snapshot(pixels, stride, width, height);
        trace("cpu   present  update+draw %.2f  sync %.2f  update window %.2f ms  changed %d rects, %.1f%%",
              traceMs(start, afterDraw), traceMs(afterDraw, afterSync), traceMs(afterSync, traceNow()),
              count, count < 0 ? 100.0 : 100.0 * area / (cast(double) width * height));
    }

    /*
        A developer's check, with MAYFAIR_DAMAGE_CHECK set: each frame drawn in part is drawn again
        whole, into the same buffer, and the two compared. Where they differ, something changed
        that ThorVG wasn't told of, or a paint drew outside where it said it would. Says so, with
        where, on stderr. Slow: it's for running the tests with.
    */
    void checkDamage(const(int)[] xywh) {
        import core.stdc.stdlib : realloc;
        const n = width * height;
        if (checkCopy.length < n) {
            auto p = cast(uint*) realloc(checkCopy.ptr, n * uint.sizeof);
            if (!p)
                return;
            checkCopy = p[0 .. n];
        }
        foreach (y; 0 .. height)
            checkCopy[y * width .. (y + 1) * width] = pixels[y * stride .. y * stride + width];
        // Pointed at the same buffer afresh, ThorVG draws all of it
        tvg_swcanvas_set_target(_canvas, pixels, stride, width, height, colourSpace);
        tvg_canvas_update(_canvas);
        tvg_canvas_draw(_canvas, true);
        tvg_canvas_sync(_canvas);
        compareFrames(checkCopy.ptr, width, pixels, stride, width, height, xywh);
    }

    // Whether the frames go on the window through ShmPresenter, not SDL
    bool waylandOwn(){
        version (Posix) return onWayland;
        else return false;
    }

    void exposed(){
        whole = true;
    }

    /// Its rasteriser is a scanline one with full 8-bit coverage, so there is nothing to buy back.
    float renderScale(){
        return 1.0f;
    }

    /// SDL_UpdateWindowSurface hands the frame over at once: the loop's timer paces it.
    bool pacedByDisplay(){
        return false;
    }

    /// Nothing outlasts a present to the window: SDL's done with it as it returns. But what's shown
    /// once it's back is all of the next frame.
    void suspend(){
        whole = true;
    }

    const(char)* name(){
        return "cpu";
    }
}

/*
    SDL3's SDL_Surface is a public struct (SDL3/SDL_surface.h), but sdl-d declares it opaque, so its
    layout is mirrored here. useWindowBuffer() checks the size it reads back against the size we asked
    for, so a mismatched layout is caught rather than being drawn through.
*/
private struct SDL_SurfaceFields
{
    SDL_SurfaceFlags flags;
    SDL_PixelFormat format;
    int w, h;
    int pitch;
    void* pixels;
    int refcount;
    void* reserved;
}

/*
    A developer's tool: with MAYFAIR_SNAPSHOT set to a file name, every frame drawn is also written
    there as a PNG, alpha and all -- what the window hands the compositor, shadow included, which a
    screenshot of the desktop can't show on Wayland. Uncompressed, so it needs nothing but stdio.
    The WebGPU renderer writes its frames through this too, read back from the GPU.
*/
package(mayfair) void snapshot(const(uint)* pixels, uint stride, uint w, uint h) nothrow @nogc
{
    import core.stdc.stdlib : getenv;
    snapshotTo(getenv("MAYFAIR_SNAPSHOT"), pixels, stride, w, h);
}

/*
    MAYFAIR_DAMAGE_CHECK's comparison (see CpuRenderer.checkDamage): `part`, a frame drawn in part,
    against `whole`, the same drawn whole. Where they differ by more than rounding, and in more
    than a pixel on its own (see below), says so on stderr, with what was said to have changed, `xywh`; MAYFAIR_DAMAGE_CHECK=dir also writes both
    there, as N-part.png and N-whole.png.
*/
package(mayfair) void compareFrames(const(uint)* part, uint partStride, const(uint)* whole, uint wholeStride,
                                    uint width, uint height, const(int)[] xywh) nothrow @nogc
{
    import core.stdc.stdio : fprintf, snprintf, stderr;
    import core.stdc.stdlib : calloc, free, getenv;

    // How far apart two pixels are, in their most different channel
    static int apart(uint a, uint b) nothrow @nogc {
        int d;
        foreach (shift; 0 .. 4) {
            shift *= 8;
            const da = cast(int)((a >> shift) & 0xFF) - cast(int)((b >> shift) & 0xFF);
            d = d > (da < 0 ? -da : da) ? d : (da < 0 ? -da : da);
        }
        return d;
    }
    // Differing by more than rounding in what's blended, or an edge sample either side (see below)
    auto differs = cast(ubyte*) calloc(cast(size_t) width * height, 1);
    if (!differs)
        return;
    scope (exit) free(differs);
    foreach (int y; 0 .. cast(int) height)
        foreach (int x; 0 .. cast(int) width)
            differs[y * width + x] = apart(part[y * partStride + x], whole[y * wholeStride + x]) > 2;

    /*
        Drawing into a target the size of what changed, the GPU's arithmetic for where an edge
        falls is a little different, and now and then a sample lands the other side of it: a
        pixel on its own, or a faint edge's row of them two levels out. Harmless, and nothing to do
        with what was or wasn't drawn again. Something missed, or drawn where it shouldn't be, is
        more than either -- a shape's or a letter's worth, and plainly different.
    */
    int differ, minX = int.max, minY = int.max, maxX = -1, maxY = -1, most;
    foreach (int y; 0 .. cast(int) height)
        foreach (int x; 0 .. cast(int) width) {
            if (!differs[y * width + x])
                continue;
            bool alone = true;
            foreach (dy; -1 .. 2)
                foreach (dx; -1 .. 2) {
                    const nx = x + dx, ny = y + dy;
                    if ((dx || dy) && nx >= 0 && ny >= 0 && nx < width && ny < height && differs[ny * width + nx])
                        alone = false;
                }
            if (alone)
                continue;
            const d = apart(part[y * partStride + x], whole[y * wholeStride + x]);
            ++differ;
            most = most > d ? most : d;
            minX = x < minX ? x : minX;
            minY = y < minY ? y : minY;
            maxX = x > maxX ? x : maxX;
            maxY = y > maxY ? y : maxY;
        }
    if (!differ)
        return;
    mismatches++;
    __gshared int shown;
    version (Posix) {
        import core.sys.posix.sys.stat : stat, stat_t, S_IFDIR, S_IFMT;
        const dir = getenv("MAYFAIR_DAMAGE_CHECK");
        stat_t st;
        if (stat(dir, &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR) {
            char[512] path;
            snprintf(path.ptr, path.length, "%s/%d-part.png", dir, shown);
            snapshotTo(path.ptr, part, partStride, width, height);
            snprintf(path.ptr, path.length, "%s/%d-whole.png", dir, shown);
            snapshotTo(path.ptr, whole, wholeStride, width, height);
        }
    }
    fprintf(stderr, "MAYFAIR_DAMAGE_CHECK %d: %d pixels differ, by up to %d, in %d,%d to %d,%d; changed was",
            shown++, differ, most, minX, minY, maxX, maxY);
    for (size_t i = 0; i + 3 < xywh.length; i += 4)
        fprintf(stderr, " %d,%d %dx%d", xywh[i], xywh[i + 1], xywh[i + 2], xywh[i + 3]);
    fprintf(stderr, "\n");
}

private __gshared size_t mismatches;

/// How many frames drawn in part MAYFAIR_DAMAGE_CHECK has found differ from them drawn whole, so far.
/// The end-to-end tests fail a test that adds to it.
size_t damageMismatches() nothrow @nogc { return mismatches; }

/// Whether MAYFAIR_DAMAGE_CHECK is set.
package(mayfair) bool damageCheck() nothrow @nogc {
    import core.stdc.stdlib : getenv;
    __gshared int checking = -1;
    if (checking < 0)
        checking = getenv("MAYFAIR_DAMAGE_CHECK") !is null;
    return checking == 1;
}

/// The same, to `path`.
package(mayfair) void snapshotTo(const(char)* path, const(uint)* pixels, uint stride, uint w, uint h) nothrow @nogc
{
    import core.stdc.stdio : FILE, fclose, fopen, fwrite;
    if (!path || !*path || !pixels || !w || !h)
        return;
    auto f = fopen(path, "wb");
    if (!f)
        return;
    scope (exit) fclose(f);

    static uint[256] table;
    static bool tabled;
    if (!tabled)
    {
        foreach (uint n; 0 .. 256)
        {
            uint c = n;
            foreach (k; 0 .. 8)
                c = c & 1 ? 0xEDB88320 ^ (c >> 1) : c >> 1;
            table[n] = c;
        }
        tabled = true;
    }
    static uint crc(uint c, const(ubyte)[] data) { foreach (b; data) c = table[(c ^ b) & 0xFF] ^ (c >> 8); return c; }
    static void be32(ubyte* p, uint v) { p[0] = cast(ubyte)(v >> 24); p[1] = cast(ubyte)(v >> 16); p[2] = cast(ubyte)(v >> 8); p[3] = cast(ubyte) v; }

    // A chunk is written in pieces, the CRC running over its type and data as they go
    uint running;
    void begin(string type, uint length)
    {
        ubyte[8] head;
        be32(head.ptr, length);
        head[4 .. 8] = cast(const(ubyte)[]) type;
        fwrite(head.ptr, 1, 8, f);
        running = crc(0xFFFFFFFF, head[4 .. 8]);
    }
    void data(const(ubyte)[] bytes)
    {
        fwrite(bytes.ptr, 1, bytes.length, f);
        running = crc(running, bytes);
    }
    void end()
    {
        ubyte[4] tail;
        be32(tail.ptr, running ^ 0xFFFFFFFF);
        fwrite(tail.ptr, 1, 4, f);
    }

    static immutable ubyte[8] signature = [0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A];
    fwrite(signature.ptr, 1, 8, f);
    ubyte[13] ihdr;
    be32(ihdr.ptr, w);
    be32(ihdr.ptr + 4, h);
    ihdr[8] = 8;  // bits
    ihdr[9] = 6;  // RGBA
    begin("IHDR", 13);
    data(ihdr[]);
    end();

    // Stored (uncompressed) deflate blocks: each row is a filter byte and its pixels, one block a row
    const rowBytes = 1 + w * 4;
    const blocks = h;
    const length = 2 + blocks * (5 + rowBytes) + 4;
    begin("IDAT", cast(uint) length);
    static immutable ubyte[2] zlibHeader = [0x78, 0x01];
    data(zlibHeader[]);
    uint a = 1, b = 0; // adler-32
    ubyte[4096 * 4 + 1] row;
    if (rowBytes > row.length)
        return;
    foreach (y; 0 .. h)
    {
        ubyte[5] block;
        block[0] = y + 1 == h ? 1 : 0;
        block[1] = cast(ubyte) rowBytes;
        block[2] = cast(ubyte)(rowBytes >> 8);
        block[3] = cast(ubyte) ~rowBytes;
        block[4] = cast(ubyte)(~rowBytes >> 8);
        data(block[]);
        row[0] = 0;
        foreach (x; 0 .. w)
        {
            const p = pixels[y * stride + x];
            const al = p >> 24;
            // Premultiplied, as ThorVG draws, to straight, as PNG keeps it
            uint un(uint c) { return al ? (c * 255 + al / 2) / al : 0; }
            row[1 + x * 4] = cast(ubyte) un((p >> 16) & 0xFF);
            row[2 + x * 4] = cast(ubyte) un((p >> 8) & 0xFF);
            row[3 + x * 4] = cast(ubyte) un(p & 0xFF);
            row[4 + x * 4] = cast(ubyte) al;
        }
        data(row[0 .. rowBytes]);
        foreach (v; row[0 .. rowBytes])
        {
            a = (a + v) % 65521;
            b = (b + a) % 65521;
        }
    }
    ubyte[4] adler;
    be32(adler.ptr, (b << 16) | a);
    data(adler[]);
    end();
    begin("IEND", 0);
    end();
}
