module mayfair.windowing.wayland.dragout;

import core.atomic : atomicLoad, atomicStore;
import core.stdc.string : strcmp;
import core.thread : Thread;
import mayfair.clipboard : Offer;
import mayfair.dragout;
import mayfair.trace;
import mayfair.widgets.input : TransferMode;
import mayfair.windowing.platform : Platform;
import mayfair.windowing.wayland.toplevel : WindowMover;
import sdl : SDL_Event, SDL_EventType, SDL_PushEvent;

/*
    Dragging out of the window on Wayland: wl_data_device.start_drag, on SDL's connection, as GTK
    and Qt do it. SDL has its own data device, for drops coming in and the clipboard, but doesn't
    start drags, so this has one of its own on the seat the window's pointer is (WindowMover's).

    start_drag wants the serial of the press the drag's from, still held -- which WindowMover hears
    -- the window's surface, and a surface for the picture by the pointer, which is drawn from the
    drag's own picture into shared memory. The compositor then has the pointer until it's let go.

    What's dragged is offered by a wl_data_source, in every format it has (see Offer), and written
    to whichever app takes the drop as it asks for one. Those requests are heard on an event queue
    of the source's own, on a thread of its own: the app taking the drop can be this one -- the
    drag brought back over the window -- and then SDL, on the UI thread, waits on the very pipe
    it's to be written to. The thread lasts as long as the drag does.
*/
final class WaylandDragOut : DragOut
{
    this(WindowMover* seat) nothrow { this.seat = seat; }

    bool start(void* window, Offer offer, const(TransferMode)[] modes, DragImage image,
               void delegate(TransferMode) finished)
    {
        import sdl : SDL_GetPointerProperty, SDL_GetWindowProperties, SDL_GetWindowID, SDL_PROP_WINDOW_WAYLAND_SURFACE_POINTER, SDL_Window;
        auto s = seat;
        if (atomicLoad(running) || !s.available || !s.dataDeviceManager || !offer.types.length)
            return false;
        auto f = &s.fn;
        if (f.proxy_get_version(s.dataDeviceManager) < 3)
            return false; // no actions: there'd be no telling a move from a copy
        auto origin = SDL_GetPointerProperty(SDL_GetWindowProperties(cast(SDL_Window*) window),
                                             SDL_PROP_WINDOW_WAYLAND_SURFACE_POINTER, null);
        s.dispatch(); // the press, as the compositor last said
        if (!origin || !s.held)
            return false;
        /*
            A data device for this drag, let go of once it's over. While it's there, a compositor
            may give drags to it rather than SDL's -- Weston and Mutter give them to one device of
            a client's only -- so the drag brought back over the window is heard here, and handed
            on as SDL would (see onEnter). Let go of any sooner, and the compositor's next offer
            to it, of objects the client never made, would end the connection.
        */
        enum getDataDevice = 1;
        device = f.proxy_marshal_flags(s.dataDeviceManager, getDataDevice, s.interfaces.data_device,
                                       f.proxy_get_version(s.dataDeviceManager), 0, null, s.seat);
        if (!device)
            return false;
        f.proxy_add_listener(device, &deviceListener, cast(void*) this);
        windowSurface = origin;
        windowId = SDL_GetWindowID(cast(SDL_Window*) window);

        // The source, on a queue of its own: see above
        sourceQueue = f.display_create_queue(s.display);
        auto wrapper = f.proxy_create_wrapper(s.dataDeviceManager);
        if (!sourceQueue || !wrapper)
        {
            if (wrapper) f.proxy_wrapper_destroy(wrapper);
            if (sourceQueue) f.event_queue_destroy(sourceQueue);
            sourceQueue = null;
            return false;
        }
        f.proxy_set_queue(wrapper, sourceQueue);
        enum createDataSource = 0;
        source = f.proxy_marshal_flags(wrapper, createDataSource, s.interfaces.data_source,
                                       f.proxy_get_version(s.dataDeviceManager), 0, null);
        f.proxy_wrapper_destroy(wrapper);
        if (!source)
        {
            f.event_queue_destroy(sourceQueue);
            sourceQueue = null;
            return false;
        }
        this.offer = offer;
        this.finished = finished;
        {
            import std.string : toStringz;
            acceptType = offer.types[0].toStringz;
        }
        action = 0;
        atomicStore(ended, false);
        f.proxy_add_listener(source, &sourceListener, cast(void*) this);
        enum offerType = 0, setActions = 2;
        foreach (t; offer.types)
        {
            import std.string : toStringz;
            f.proxy_marshal_flags(source, offerType, null, 3, 0, t.toStringz);
        }
        f.proxy_marshal_flags(source, setActions, null, 3, 0, actionsOf(modes, copy, move, 0));

        makeIcon(image);
        enum startDrag = 0;
        f.proxy_marshal_flags(device, startDrag, null, f.proxy_get_version(device), 0, source, origin, icon, s.pressSerial);
        showIcon(image); // once it's the drag's icon: committed before, it isn't shown
        f.display_flush(s.display);
        s.held = false; // the compositor has the pointer now
        atomicStore(running, true);
        listener = new Thread(&listen);
        listener.isDaemon = true;
        listener.start();
        trace("drag  out: %d formats, %s a picture", cast(int) offer.types.length, icon ? "with".ptr : "without".ptr);
        return true;
    }

    bool active() nothrow @nogc { return atomicLoad(running); }

private:
    WindowMover* seat;
    void* device;              // the data device of this drag's, on the seat's queue
    void* windowSurface;       // the window's own surface
    uint windowId;             // and SDL's id for it
    void*[] offers;            // what the device's been offered, let go of when the drag's over
    void* dragOffer;           // the drag's offer, while it's over the window
    const(char)* acceptType;   // what it's accepted as there
    void* sourceQueue, source; // this drag's
    void* icon, iconBuffer, iconPool; // its picture's surface, and what's drawn on it
    Offer offer;
    void delegate(TransferMode) finished;
    Thread listener;
    uint action;               // what the compositor last said the drop would do
    shared bool running, ended;

    enum uint copy = 1, move = 2; // wl_data_device_manager.dnd_action

    // On the source's thread: its events, until the drag's over
    void listen()
    {
        auto f = &seat.fn;
        while (!atomicLoad(ended))
            if (f.display_dispatch_queue(seat.display, sourceQueue) < 0)
            {
                atomicStore(ended, true); // the connection's gone
                action = 0;
            }
        const done = action == move ? TransferMode.move : action == copy ? TransferMode.copy : TransferMode.none;
        enum destroy = 1, destroyFlag = 1;
        f.proxy_marshal_flags(source, destroy, null, f.proxy_get_version(source), destroyFlag);
        f.event_queue_destroy(sourceQueue);
        source = sourceQueue = null;
        Platform.runLater({
            // On the UI thread: the picture and the device go, and the app's told
            dropIcon();
            dropDevice();
            listener = null;
            atomicStore(running, false);
            trace("drag  out: over, %s", done == TransferMode.move ? "moved".ptr : done == TransferMode.copy ? "copied".ptr : "not taken".ptr);
            if (finished)
                finished(done);
        });
    }

    // The picture by the pointer: a surface of shared memory, the pointer `hot` points into it
    void makeIcon(DragImage image)
    {
      version (Posix)
      {
        import core.sys.posix.sys.mman : mmap, munmap, MAP_FAILED, MAP_SHARED, PROT_READ, PROT_WRITE;
        import core.sys.posix.unistd : close, ftruncate;
        auto s = seat;
        auto f = &s.fn;
        if (image.empty || !s.compositor || !s.shm)
            return;
        const scale = image.scale >= 2 && image.scale == cast(int) image.scale ? cast(int) image.scale : 1;
        const stride = image.width * 4, size = stride * image.height;
        const fd = memfd_create("mayfair-drag", 1 /* MFD_CLOEXEC */);
        if (fd < 0)
            return;
        scope (exit) close(fd);
        if (ftruncate(fd, size) != 0)
            return;
        auto map = mmap(null, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
        if (map == MAP_FAILED)
            return;
        (cast(ubyte*) map)[0 .. size] = image.bgra[0 .. size];
        munmap(map, size);

        enum createPool = 0, createBuffer = 0, createSurface = 0;
        iconPool = f.proxy_marshal_flags(s.shm, createPool, s.interfaces.shm_pool, 1, 0, null, fd, size);
        if (!iconPool)
            return;
        enum argb8888 = 0;
        iconBuffer = f.proxy_marshal_flags(iconPool, createBuffer, s.interfaces.buffer, 1, 0, null, 0,
                                           image.width, image.height, stride, argb8888);
        icon = f.proxy_marshal_flags(s.compositor, createSurface, s.interfaces.surface,
                                     f.proxy_get_version(s.compositor), 0, null);
        if (!iconBuffer || !icon)
            dropIcon();
      }
    }

    // The picture drawn on the drag's icon, its top left `hot` from the pointer
    void showIcon(DragImage image)
    {
        auto f = &seat.fn;
        if (!icon)
            return;
        const scale = image.scale >= 2 && image.scale == cast(int) image.scale ? cast(int) image.scale : 1;
        enum attach = 1, damage = 2, commit = 6, setBufferScale = 8;
        if (f.proxy_get_version(icon) >= 3)
            f.proxy_marshal_flags(icon, setBufferScale, null, f.proxy_get_version(icon), 0, scale);
        // Placed by where it's attached: its top left, from the pointer, in the surface's points
        f.proxy_marshal_flags(icon, attach, null, f.proxy_get_version(icon), 0, iconBuffer,
                              -cast(int)(image.hotX / scale), -cast(int)(image.hotY / scale));
        f.proxy_marshal_flags(icon, damage, null, f.proxy_get_version(icon), 0, 0, 0, int.max, int.max);
        f.proxy_marshal_flags(icon, commit, null, f.proxy_get_version(icon), 0);
    }

    void dropIcon()
    {
        auto f = &seat.fn;
        enum destroy = 0;
        enum destroyPool = 1;
        enum destroyFlag = 1; // WL_MARSHAL_FLAG_DESTROY
        if (icon) f.proxy_marshal_flags(icon, destroy, null, f.proxy_get_version(icon), destroyFlag);
        if (iconBuffer) f.proxy_marshal_flags(iconBuffer, destroy, null, 1, destroyFlag);
        if (iconPool) f.proxy_marshal_flags(iconPool, destroyPool, null, 1, destroyFlag);
        icon = iconBuffer = iconPool = null;
    }

    void dropDevice()
    {
        auto f = &seat.fn;
        enum destroyOffer = 2, release = 2, destroyFlag = 1;
        foreach (o; offers)
            f.proxy_marshal_flags(o, destroyOffer, null, f.proxy_get_version(o), destroyFlag);
        offers = null;
        dragOffer = null;
        if (device)
            f.proxy_marshal_flags(device, release, null, f.proxy_get_version(device), destroyFlag);
        device = null;
    }

    /*
        wl_data_device's events, on the UI thread. Offers are kept till the drag's over, as letting
        go of the one for a drag in progress would cancel it, but the clipboard's, which aren't
        wanted, go at once. The drag over the window is the app's own, brought back: handed on
        as the drop events SDL would send, for the window to give the scene (see
        Scene.dragMoved), and accepted, so the compositor drops it here if it's let go here.
    */
    struct DeviceListener
    {
        extern (C) nothrow:
        void function(void*, void*, void*) dataOffer;
        void function(void*, void*, uint, void*, int, int, void*) enter;
        void function(void*, void*) leave;
        void function(void*, void*, uint, int, int) motion;
        void function(void*, void*) drop;
        void function(void*, void*, void*) selection;
    }
    static immutable deviceListener = DeviceListener(&onDataOffer, &onEnter, &onLeave, &onMotion, &onDrop, &onSelection);

    static extern (C) void onDataOffer(void* data, void*, void* offer) nothrow
    {
        auto self = cast(WaylandDragOut) data;
        if (offer)
            self.offers ~= offer;
    }

    static extern (C) void onSelection(void* data, void*, void* offer) nothrow
    {
        auto self = cast(WaylandDragOut) data;
        if (!offer)
            return;
        foreach (i, o; self.offers)
            if (o is offer)
            {
                self.offers = self.offers[0 .. i] ~ self.offers[i + 1 .. $];
                break;
            }
        enum destroyOffer = 2, destroyFlag = 1;
        self.seat.fn.proxy_marshal_flags(offer, destroyOffer, null, self.seat.fn.proxy_get_version(offer), destroyFlag);
    }

    static extern (C) void onEnter(void* data, void*, uint serial, void* surface, int x, int y, void* offer) nothrow
    {
        auto self = cast(WaylandDragOut) data;
        if (!offer || surface !is self.windowSurface)
            return; // another of the app's windows: not taken there
        self.dragOffer = offer;
        auto f = &self.seat.fn;
        enum accept = 0, setActions = 4;
        f.proxy_marshal_flags(offer, accept, null, f.proxy_get_version(offer), 0, serial, self.acceptType);
        f.proxy_marshal_flags(offer, setActions, null, f.proxy_get_version(offer), 0, copy | move, move);
        self.post(SDL_EventType.SDL_EVENT_DROP_BEGIN, 0, 0);
        self.post(SDL_EventType.SDL_EVENT_DROP_POSITION, x / 256.0f, y / 256.0f);
    }

    static extern (C) void onMotion(void* data, void*, uint, int x, int y) nothrow
    {
        auto self = cast(WaylandDragOut) data;
        if (self.dragOffer)
            self.post(SDL_EventType.SDL_EVENT_DROP_POSITION, x / 256.0f, y / 256.0f);
    }

    static extern (C) void onLeave(void* data, void*) nothrow
    {
        auto self = cast(WaylandDragOut) data;
        if (!self.dragOffer)
            return;
        self.dragOffer = null;
        self.post(SDL_EventType.SDL_EVENT_DROP_COMPLETE, 0, 0); // gone again, nothing dropped
    }

    static extern (C) void onDrop(void* data, void*) nothrow
    {
        // Dropped on the window: the scene has what's dragged already, so it's said that
        // something was, and the compositor's told it's done with, which ends the drag
        auto self = cast(WaylandDragOut) data;
        auto offer = self.dragOffer;
        if (!offer)
            return;
        self.dragOffer = null;
        self.post(SDL_EventType.SDL_EVENT_DROP_TEXT, 0, 0, "\x01".ptr);
        self.post(SDL_EventType.SDL_EVENT_DROP_COMPLETE, 0, 0);
        enum finish = 3;
        self.seat.fn.proxy_marshal_flags(offer, finish, null, self.seat.fn.proxy_get_version(offer), 0);
    }

    void post(SDL_EventType type, float x, float y, const(char)* text = null) nothrow
    {
        SDL_Event e;
        e.type = type;
        e.drop.windowID = windowId;
        e.drop.x = x;
        e.drop.y = y;
        e.drop.data = text;
        SDL_PushEvent(&e);
    }

    // wl_data_source's events
    struct SourceListener
    {
        extern (C) nothrow:
        void function(void*, void*, const(char)*) target;
        void function(void*, void*, const(char)*, int) send;
        void function(void*, void*) cancelled;
        void function(void*, void*) dropPerformed;
        void function(void*, void*) dndFinished;
        void function(void*, void*, uint) action;
    }
    static immutable sourceListener = SourceListener(&onTarget, &onSend, &onCancelled, &onDropPerformed, &onFinished, &onAction);

    static extern (C) void onTarget(void*, void*, const(char)*) nothrow {}
    static extern (C) void onDropPerformed(void*, void*) nothrow {}

    // Whoever took the drop wants it as `mimeType`: written to `fd`, all of it, and closed
    static extern (C) void onSend(void* data, void*, const(char)* mimeType, int fd) nothrow
    {
      version (Posix)
      {
        import core.stdc.errno : errno, EINTR;
        import core.sys.posix.unistd : close, write;
        import std.string : fromStringz;
        auto self = cast(WaylandDragOut) data;
        const bytes = self.offer.data(fromStringz(mimeType));
        size_t at;
        while (at < bytes.length)
        {
            const n = write(fd, bytes.ptr + at, bytes.length - at);
            if (n < 0 && errno == EINTR)
                continue;
            if (n <= 0)
                break; // they stopped reading
            at += n;
        }
        close(fd);
      }
    }

    static extern (C) void onAction(void* data, void*, uint action) nothrow
    {
        (cast(WaylandDragOut) data).action = action;
    }

    static extern (C) void onFinished(void* data, void*) nothrow
    {
        atomicStore((cast(WaylandDragOut) data).ended, true);
    }

    static extern (C) void onCancelled(void* data, void*) nothrow
    {
        auto self = cast(WaylandDragOut) data;
        self.action = 0;
        atomicStore(self.ended, true);
    }
}

private extern (C) int memfd_create(const(char)* name, uint flags) nothrow @nogc;
