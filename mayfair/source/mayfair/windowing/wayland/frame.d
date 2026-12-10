module mayfair.windowing.wayland.frame;

import core.stdc.string : strcmp;
import sdl;

/*
    Tells the compositor where a window drawing its own frame really is. Mayfair draws the
    window's shadow inside the window, in a transparent margin round what's seen as the window.
    Left at that, the compositor takes the whole of it for the window:

    - The window's edges are the shadow's. Dragged to the top of the screen, the window stops a
      shadow's width short. Tiled, or placed beside another, it does the same.
    - A press on the shadow is the window's. A window underneath, seen through the shadow, can't
      be clicked where it shows.

    So the compositor's told two things, as GTK tells it:

    - The window's geometry: xdg_surface.set_window_geometry, the rectangle inside the margin.
      The compositor places, snaps and sizes the window by that.
    - Its input region: wl_surface.set_input_region. That is what's inside the margin, and the
      band just outside the visible edge that sizes the window. Presses on the rest of the shadow
      go to what's underneath.

    SDL sets the geometry to the whole window itself, where the compositor has no viewporter, as
    the window's size changes. libdecor sets it too, each time the compositor configures the
    window. So it's set again after each of those, before the next frame's committed. Both are
    double-buffered, as Wayland's surface state is: they take effect with the next frame.

    The window's minimum and maximum sizes are the geometry's too, and SDL gives the whole
    window's. They're set again alongside, less the margin. And what the compositor asks the window
    to be is the geometry's size: the margin's added on as it's handed to SDL (see TileWatcher).

    Like WindowMover, this works on SDL's connection through an event queue of its own, with
    libwayland-client opened at run time. The requests go to SDL's own surface and xdg_surface.
*/
struct ShadowFrame
{
    /// Sets up on SDL's `display`. False if it couldn't, when the window's left as SDL has it.
    bool open(void* display) nothrow @nogc
    {
        version (Posix)
        {
            import core.sys.posix.dlfcn : dlopen, dlsym, RTLD_LOCAL, RTLD_NOW;
            if (!display)
                return false;
            lib = dlopen("libwayland-client.so.0", RTLD_NOW | RTLD_LOCAL);
            if (!lib)
                return false;
            bool found = true;
            static foreach (name; __traits(allMembers, Functions))
            {{
                auto f = dlsym(lib, "wl_" ~ name);
                found &= f !is null;
                mixin("fn." ~ name ~ " = cast(typeof(fn." ~ name ~ ")) f;");
            }}
            registryInterface = dlsym(lib, "wl_registry_interface");
            compositorInterface = dlsym(lib, "wl_compositor_interface");
            regionInterface = dlsym(lib, "wl_region_interface");
            if (!found || !registryInterface || !compositorInterface || !regionInterface)
            {
                close();
                return false;
            }

            this.display = display;
            queue = fn.display_create_queue(display);
            auto wrapper = fn.proxy_create_wrapper(display);
            if (!queue || !wrapper)
            {
                if (wrapper) fn.proxy_wrapper_destroy(wrapper);
                close();
                return false;
            }
            fn.proxy_set_queue(wrapper, queue);
            enum getRegistry = 1;
            registry = fn.proxy_marshal_flags(wrapper, getRegistry, registryInterface, fn.proxy_get_version(wrapper), 0, null);
            fn.proxy_wrapper_destroy(wrapper);
            if (!registry)
            {
                close();
                return false;
            }
            fn.proxy_add_listener(registry, &registryListener, &this);
            fn.display_roundtrip_queue(display, queue);
            if (!compositor)
            {
                close();
                return false;
            }
            return true;
        }
        else
            return false;
    }

    void close() nothrow @nogc
    {
        version (Posix)
        {
            import core.sys.posix.dlfcn : dlclose;
            if (compositor) fn.proxy_destroy(compositor);
            if (registry) fn.proxy_destroy(registry);
            if (queue) fn.event_queue_destroy(queue);
            if (lib) dlclose(lib);
        }
        this = ShadowFrame.init;
    }

    bool available() const nothrow @nogc { return compositor !is null; }

    /// How far in the window's geometry is, as the compositor was last told.
    int inset() const nothrow @nogc { return applied; }

    /*
        The window's margin, in its own coordinates: `margin` round the visible window, and
        `inputMargin` round what takes presses. Both 0 when the window fills the margin, being
        maximised, fullscreen or tiled. Set from the next frame.
    */
    void set(SDL_Window* window, int margin, int inputMargin) nothrow @nogc
    {
        this.margin = margin;
        this.inputMargin = inputMargin;
        apply(window);
    }

    /*
        Sets it all again, if SDL may have set its own since: the compositor configured the window
        (`configures` counts the times), or SDL replaced the xdg_surface.
    */
    void refresh(SDL_Window* window, uint configures) nothrow @nogc
    {
        if (!compositor || !window)
            return;
        auto xdgSurface = SDL_GetPointerProperty(SDL_GetWindowProperties(window), SDL_PROP_WINDOW_WAYLAND_XDG_SURFACE_POINTER, null);
        if (configures == lastConfigures && xdgSurface is lastXdgSurface)
            return;
        apply(window);
        lastConfigures = configures;
    }

private:
    void apply(SDL_Window* window) nothrow @nogc
    {
        if (!compositor || !window)
            return;
        auto props = SDL_GetWindowProperties(window);
        auto surface = SDL_GetPointerProperty(props, SDL_PROP_WINDOW_WAYLAND_SURFACE_POINTER, null);
        auto xdgSurface = SDL_GetPointerProperty(props, SDL_PROP_WINDOW_WAYLAND_XDG_SURFACE_POINTER, null);
        auto toplevel = SDL_GetPointerProperty(props, SDL_PROP_WINDOW_WAYLAND_XDG_TOPLEVEL_POINTER, null);
        lastXdgSurface = xdgSurface;
        int w, h;
        SDL_GetWindowSize(window, &w, &h);
        if (!surface || w <= 0 || h <= 0)
            return;

        // Each margin only if what's inside it is still there
        const m = w > 2 * margin && h > 2 * margin ? margin : 0;
        const im = w > 2 * inputMargin && h > 2 * inputMargin ? inputMargin : 0;

        if (xdgSurface)
        {
            applied = m;
            enum setWindowGeometry = 3; // xdg_surface.set_window_geometry(x, y, width, height)
            fn.proxy_marshal_flags(xdgSurface, setWindowGeometry, null, fn.proxy_get_version(xdgSurface), 0,
                                   m, m, w - 2 * m, h - 2 * m);
        }

        // The input region: everything, where there's no margin, as a null region says
        enum setInputRegion = 5; // wl_surface.set_input_region(region)
        if (im > 0)
        {
            enum createRegion = 1, add = 1, destroy = 0, destructor = 1;
            auto region = fn.proxy_marshal_flags(compositor, createRegion, regionInterface,
                                                 fn.proxy_get_version(compositor), 0, null);
            if (region)
            {
                fn.proxy_marshal_flags(region, add, null, fn.proxy_get_version(region), 0,
                                       im, im, w - 2 * im, h - 2 * im);
                fn.proxy_marshal_flags(surface, setInputRegion, null, fn.proxy_get_version(surface), 0, region);
                // The surface copies the region, so it can go straight away
                fn.proxy_marshal_flags(region, destroy, null, fn.proxy_get_version(region), destructor);
            }
        }
        else
            fn.proxy_marshal_flags(surface, setInputRegion, null, fn.proxy_get_version(surface), 0, null);

        // The size limits, as the geometry's, where SDL gave the whole window's. Not while it
        // fills the margin: then SDL's are for what's maximised, fullscreen or tiled, and stand.
        if (toplevel && m > 0)
        {
            int minW, minH, maxW, maxH;
            SDL_GetWindowMinimumSize(window, &minW, &minH);
            SDL_GetWindowMaximumSize(window, &maxW, &maxH);
            static int less(int v, int by) { return v > 2 * by ? v - 2 * by : 0; }
            enum setMaxSize = 7, setMinSize = 8; // xdg_toplevel's, (width, height), 0 for no limit
            fn.proxy_marshal_flags(toplevel, setMaxSize, null, fn.proxy_get_version(toplevel), 0,
                                   less(maxW, m), less(maxH, m));
            fn.proxy_marshal_flags(toplevel, setMinSize, null, fn.proxy_get_version(toplevel), 0,
                                   less(minW, m), less(minH, m));
        }
        fn.display_flush(display);
    }

    // libwayland-client, as it names them less the "wl_"
    struct Functions
    {
        extern (C) nothrow @nogc:
        void* function(void*) display_create_queue;
        void function(void*) event_queue_destroy;
        int function(void*, void*) display_roundtrip_queue;
        int function(void*) display_flush;
        void* function(void*) proxy_create_wrapper;
        void function(void*) proxy_wrapper_destroy;
        void function(void*, void*) proxy_set_queue;
        void* function(void*, uint, const(void)*, uint, uint, ...) proxy_marshal_flags;
        int function(void*, const(void)*, void*) proxy_add_listener;
        uint function(void*) proxy_get_version;
        void function(void*) proxy_destroy;
    }
    Functions fn;
    void* lib;
    const(void)* registryInterface, compositorInterface, regionInterface;
    void* display, queue, registry, compositor;
    int margin, inputMargin;     // as last set
    int applied;                 // the geometry's inset, as the compositor was last told
    uint lastConfigures;         // the compositor's configures, as of the last time it was all set
    const(void)* lastXdgSurface; // and SDL's xdg_surface then

    struct RegistryListener
    {
        extern (C) void function(void*, void*, uint, const(char)*, uint) nothrow @nogc global;
        extern (C) void function(void*, void*, uint) nothrow @nogc globalRemove;
    }
    static immutable registryListener = RegistryListener(&global, &globalRemove);

    static extern (C) void global(void* data, void* registry, uint name, const(char)* iface, uint version_) nothrow @nogc
    {
        auto self = cast(ShadowFrame*) data;
        enum bind = 0;
        if (!self.compositor && strcmp(iface, "wl_compositor") == 0)
            self.compositor = self.fn.proxy_marshal_flags(registry, bind, self.compositorInterface, 1, 0, name,
                                                          "wl_compositor".ptr, 1, null);
    }
    static extern (C) void globalRemove(void*, void*, uint) nothrow @nogc {}
}
