module mayfair.windowing.wayland.shm;

import mayfair.windowing.wayland.toplevel : WindowMover;

/*
    The CPU renderer's frames, put on a Wayland window by Mayfair rather than SDL: shared memory
    buffers attached to SDL's own wl_surface, and the compositor told which parts of each frame
    changed.

    SDL has no plain buffer for a window on Wayland. Asked for one, it makes a texture of an
    SDL_Renderer, uploads the frame into it, draws all of it to the window through the GPU and
    tells the compositor the whole window changed -- every frame, for a cursor's blink. Here the
    frame's drawn into memory of Mayfair's own, which keeps the last frame, and copied only where
    it changed into a buffer the compositor isn't reading, with the compositor told just that.
    GTK does the same, with cairo.

    A compositor reads a buffer until it lets it go, and may hold one for a frame or two after the
    next arrives, so there are a few: each remembers what's changed since it was last shown, and
    has that copied into it, with what's changed now, when it's next used.

    libwayland-client is opened at run time, as SDL opens it. Everything is on the UI thread, as
    SDL's own use of the connection is; the buffers' release events come on a queue of their own.
*/
package(mayfair) struct ShmPresenter
{
nothrow @nogc:

    /// Sets up for `window`, SDL's, if it's on Wayland and the compositor offers shared memory.
    bool open(void* window)
    {
        version (Posix)
        {
            import core.stdc.string : strcmp;
            import sdl : SDL_GetCurrentVideoDriver, SDL_GetPointerProperty, SDL_GetWindowProperties,
                SDL_PROP_WINDOW_WAYLAND_DISPLAY_POINTER, SDL_PROP_WINDOW_WAYLAND_SURFACE_POINTER, SDL_Window;
            const driver = SDL_GetCurrentVideoDriver();
            if (!driver || strcmp(driver, "wayland") != 0)
                return false;
            const props = SDL_GetWindowProperties(cast(SDL_Window*) window);
            auto display = SDL_GetPointerProperty(props, SDL_PROP_WINDOW_WAYLAND_DISPLAY_POINTER, null);
            surface = SDL_GetPointerProperty(props, SDL_PROP_WINDOW_WAYLAND_SURFACE_POINTER, null);
            if (!display || !surface || !connection.open(display))
                return false;
            c = &connection;
            return true;
        }
        else
            return false;
    }

    void close()
    {
        dropBuffers();
        import core.stdc.stdlib : free;
        free(back);
        this = ShmPresenter.init;
    }

    /// The frame, `width` pixels a row: drawn into, it's kept from one frame to the next.
    uint* pixels() { return back; }

    /// Makes the frame `w` by `h` pixels. Nothing of the last is kept.
    bool resize(uint w, uint h)
    {
        import core.stdc.stdlib : calloc, free;
        if (w == width && h == height && back)
            return true;
        dropBuffers();
        free(back);
        back = cast(uint*) calloc(cast(size_t) w * h, uint.sizeof);
        width = back ? w : 0;
        height = back ? h : 0;
        return back !is null;
    }

    /*
        Puts the frame on the window. `rects` is what changed since the last, in pixels: all of it
        if `all`, none of it if empty -- then there's nothing to do.
    */
    void present(const(Rect)[] rects, bool all)
    {
        version (Posix)
        {
            if (!c || !back || (!all && !rects.length))
                return;
            auto f = &c.fn;
            f.display_dispatch_queue_pending(c.display, c.queue); // buffers let go of
            auto b = freeBuffer();
            if (!b)
                return;

            // Into it, what's changed since it was last shown, and what's changed now
            if (all || b.owedAll)
                copy(b, Rect(0, 0, width, height));
            else
            {
                foreach (r; b.owed[0 .. b.owedCount])
                    copy(b, r);
                foreach (r; rects)
                    copy(b, r);
            }
            b.owedAll = false;
            b.owedCount = 0;
            foreach (ref other; buffers[0 .. count])
                if (&other !is b)
                    other.owe(rects, all);

            enum attach = 1, damage = 2, commit = 6, damageBuffer = 9;
            const v = f.proxy_get_version(surface);
            f.proxy_marshal_flags(surface, attach, null, v, 0, b.buffer, 0, 0);
            if (v >= 4 && !all)
                foreach (r; rects)
                    f.proxy_marshal_flags(surface, damageBuffer, null, v, 0, r.x, r.y, r.w, r.h);
            else // the whole surface, in its own coordinates
                f.proxy_marshal_flags(surface, damage, null, v, 0, 0, 0, int.max, int.max);
            f.proxy_marshal_flags(surface, commit, null, v, 0);
            b.busy = true;
            f.display_flush(c.display);
        }
    }

    /// A rectangle of the frame, in pixels.
    static struct Rect
    {
        int x, y, w, h;
    }

private:
    enum maxBuffers = 4;
    enum maxOwed = 16;

    static struct Buffer
    {
        void* buffer, pool;
        uint* map;
        size_t size;
        bool busy;                // the compositor's still reading it
        Rect[maxOwed] owed;       // what's changed since it was last shown
        int owedCount;
        bool owedAll = true;      // made just now, there's nothing in it

        void owe(const(Rect)[] rects, bool all) nothrow @nogc
        {
            if (owedAll)
                return;
            if (all || owedCount + rects.length > maxOwed)
            {
                owedAll = true;
                return;
            }
            foreach (r; rects)
                owed[owedCount++] = r;
        }
    }

    Connection* c;
    void* surface;
    uint* back;
    uint width, height;
    Buffer[maxBuffers] buffers;
    int count;

    // One the compositor isn't reading: an old one, a new one, or once it lets one go
    Buffer* freeBuffer()
    {
        foreach (ref b; buffers[0 .. count])
            if (!b.busy)
                return &b;
        if (count < maxBuffers && makeBuffer(buffers[count]))
            return &buffers[count++];
        // All of them held: the compositor lets one go once it's shown the next. A round trip
        // or two to hear of it, rather than waiting on what might not come -- a window hidden
        foreach (attempt; 0 .. 3)
        {
            if (c.fn.display_roundtrip_queue(c.display, c.queue) < 0)
                return null;
            foreach (ref b; buffers[0 .. count])
                if (!b.busy)
                    return &b;
        }
        return null;
    }

    bool makeBuffer(ref Buffer b)
    {
        version (Posix)
        {
            import core.sys.posix.sys.mman : mmap, MAP_FAILED, MAP_SHARED, PROT_READ, PROT_WRITE;
            import core.sys.posix.unistd : close, ftruncate;
            auto f = &c.fn;
            const size = cast(size_t) width * height * 4;
            const fd = memfd_create("mayfair-frame", 1 /* MFD_CLOEXEC */);
            if (fd < 0)
                return false;
            scope (exit) close(fd);
            if (ftruncate(fd, size) != 0)
                return false;
            auto map = mmap(null, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
            if (map == MAP_FAILED)
                return false;
            enum createPool = 0, createBuffer = 0, argb8888 = 0;
            b = Buffer.init;
            b.map = cast(uint*) map;
            b.size = size;
            b.pool = f.proxy_marshal_flags(c.shm, createPool, c.shmPoolInterface, 1, 0, null, fd, cast(int) size);
            if (b.pool)
                b.buffer = f.proxy_marshal_flags(b.pool, createBuffer, c.bufferInterface, 1, 0, null, 0,
                                                 cast(int) width, cast(int) height, cast(int) width * 4, argb8888);
            if (!b.buffer)
            {
                destroy(b);
                return false;
            }
            f.proxy_add_listener(b.buffer, &bufferListener, &b);
            return true;
        }
        else
            return false;
    }

    void destroy(ref Buffer b)
    {
        version (Posix)
        {
            import core.sys.posix.sys.mman : munmap;
            auto f = &c.fn;
            enum destroyBuffer = 0, destroyPool = 1, destroyFlag = 1; // WL_MARSHAL_FLAG_DESTROY
            if (b.buffer) f.proxy_marshal_flags(b.buffer, destroyBuffer, null, 1, destroyFlag);
            if (b.pool) f.proxy_marshal_flags(b.pool, destroyPool, null, 1, destroyFlag);
            if (b.map) munmap(b.map, b.size);
            b = Buffer.init;
        }
    }

    // All of them: they're the old size. One the compositor's still reading it keeps a copy of.
    void dropBuffers()
    {
        if (c)
            foreach (ref b; buffers[0 .. count])
                destroy(b);
        count = 0;
    }

    void copy(Buffer* b, Rect r)
    {
        const x0 = r.x < 0 ? 0 : r.x, y0 = r.y < 0 ? 0 : r.y;
        const x1 = r.x + r.w > width ? width : r.x + r.w, y1 = r.y + r.h > height ? height : r.y + r.h;
        if (x1 <= x0 || y1 <= y0)
            return;
        foreach (y; y0 .. y1)
            b.map[y * width + x0 .. y * width + x1] = back[y * width + x0 .. y * width + x1];
    }

    static struct BufferListener
    {
        extern (C) void function(void*, void*) nothrow @nogc release;
    }
    static immutable bufferListener = BufferListener(&released);
    static extern (C) void released(void* data, void*) nothrow @nogc
    {
        (cast(Buffer*) data).busy = false;
    }
}

private:

/*
    libwayland-client, and wl_shm bound on a queue of Mayfair's own: one for the app, on SDL's
    connection to the display, which there's one of.
*/
__gshared Connection connection;

struct Connection
{
nothrow @nogc:
    WindowMover.Functions fn;
    void* lib, display, queue, registry, shm;
    const(void)* registryInterface, shmInterface, shmPoolInterface, bufferInterface;
    bool tried;

    bool open(void* display)
    {
        version (Posix)
        {
            import core.sys.posix.dlfcn : dlopen, dlsym, RTLD_LOCAL, RTLD_NOW;
            if (tried)
                return shm !is null && this.display is display;
            tried = true;
            lib = dlopen("libwayland-client.so.0", RTLD_NOW | RTLD_LOCAL);
            if (!lib)
                return false;
            bool found = true;
            static foreach (name; __traits(allMembers, WindowMover.Functions))
            {{
                auto f = dlsym(lib, "wl_" ~ name);
                found &= f !is null;
                mixin("fn." ~ name ~ " = cast(typeof(fn." ~ name ~ ")) f;");
            }}
            registryInterface = dlsym(lib, "wl_registry_interface");
            shmInterface = dlsym(lib, "wl_shm_interface");
            shmPoolInterface = dlsym(lib, "wl_shm_pool_interface");
            bufferInterface = dlsym(lib, "wl_buffer_interface");
            if (!found || !registryInterface || !shmInterface || !shmPoolInterface || !bufferInterface)
                return false;
            this.display = display;
            queue = fn.display_create_queue(display);
            auto wrapper = fn.proxy_create_wrapper(display);
            if (!queue || !wrapper)
            {
                if (wrapper) fn.proxy_wrapper_destroy(wrapper);
                return false;
            }
            fn.proxy_set_queue(wrapper, queue);
            enum getRegistry = 1;
            registry = fn.proxy_marshal_flags(wrapper, getRegistry, registryInterface, fn.proxy_get_version(wrapper), 0, null);
            fn.proxy_wrapper_destroy(wrapper);
            if (!registry)
                return false;
            fn.proxy_add_listener(registry, &registryListener, &this);
            fn.display_roundtrip_queue(display, queue);
            return shm !is null;
        }
        else
            return false;
    }

    static struct RegistryListener
    {
        extern (C) void function(void*, void*, uint, const(char)*, uint) nothrow @nogc global;
        extern (C) void function(void*, void*, uint) nothrow @nogc globalRemove;
    }
    static immutable registryListener = RegistryListener(&global, &globalRemove);

    static extern (C) void global(void* data, void* registry, uint name, const(char)* iface, uint) nothrow @nogc
    {
        import core.stdc.string : strcmp;
        auto self = cast(Connection*) data;
        enum bind = 0;
        if (!self.shm && strcmp(iface, "wl_shm") == 0)
            self.shm = self.fn.proxy_marshal_flags(registry, bind, self.shmInterface, 1, 0, name, iface, 1, null);
    }
    static extern (C) void globalRemove(void*, void*, uint) nothrow @nogc {}
}

extern (C) int memfd_create(const(char)* name, uint flags) nothrow @nogc;
