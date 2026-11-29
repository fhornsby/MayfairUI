module mayfair.windowing.macos.dragout;

version (OSX):

import mayfair.clipboard : Offer;
import mayfair.dragout;
import mayfair.widgets.input : TransferMode;
import mayfair.windowing.platform : Platform;

/*
    Dragging out of the window on macOS: an NSDraggingSession, begun from the window's content
    view, as AppKit apps do it. Each file dragged is an item of its own, as its file URL, which
    the Finder and every other app take; the rest -- text, HTML, a PNG, an app's own formats -- go
    on one NSPasteboardItem, under the types macOS knows them by. The first item carries the
    picture by the pointer.

    The session runs from AppKit's own event handling, as SDL pumps it, and says what the drop did
    to its source, an object of a class made here at run time that answers as NSDraggingSource.
    The mouse-up that ends a drag goes to the session rather than the window, so one's posted
    after, for SDL to know the button's up.

    It goes through the Objective-C runtime's C functions, which need nothing at build time.
*/
final class CocoaDragOut : DragOut
{
    bool start(void* window, Offer offer, const(TransferMode)[] modes, DragImage image,
               void delegate(TransferMode) finished)
    {
        import sdl : SDL_GetPointerProperty, SDL_GetWindowProperties, SDL_PROP_WINDOW_COCOA_WINDOW_POINTER, SDL_Window;
        if (current)
            return false;
        auto nsWindow = SDL_GetPointerProperty(SDL_GetWindowProperties(cast(SDL_Window*) window),
                                               SDL_PROP_WINDOW_COCOA_WINDOW_POINTER, null);
        auto sourceClass = draggingSourceClass();
        if (!nsWindow || !sourceClass)
            return false;
        auto pool = objc_autoreleasePoolPush();
        scope (exit) objc_autoreleasePoolPop(pool);

        auto view = msg!id(nsWindow, "contentView");
        const where = msg!NSPoint(nsWindow, "mouseLocationOutsideOfEventStream");
        const scale = image.scale > 0 ? image.scale : 1;
        const size = NSSize(image.width / scale, image.height / scale);
        // In the view's points, from its bottom left: the picture's top left hot from the pointer
        const frame = NSRect(NSPoint(where.x - image.hotX / scale, where.y + image.hotY / scale - size.height), size);
        auto picture = image.empty ? null : nsImage(image);

        auto items = msg!id(cls("NSMutableArray"), "array");
        void addItem(id writer)
        {
            auto item = msg!id(msg!id(cls("NSDraggingItem"), "alloc"), "initWithPasteboardWriter:", writer);
            msg!void(item, "setDraggingFrame:contents:", frame, msg!ulong(items, "count") ? null : picture);
            msg!void(items, "addObject:", item);
            msg!void(item, "release");
        }
        foreach (path; offer.content.files)
            addItem(msg!id(cls("NSURL"), "fileURLWithPath:", nsString(path)));
        auto rest = msg!id(msg!id(cls("NSPasteboardItem"), "alloc"), "init");
        bool any;
        foreach (i, t; offer.types)
        {
            const type = pasteboardType(t);
            if (!type.length)
                continue;
            auto data = msg!id(cls("NSData"), "dataWithBytes:length:", offer.bytes[i].ptr, offer.bytes[i].length);
            msg!bool(rest, "setData:forType:", data, nsString(type));
            any = true;
        }
        if (any)
            addItem(rest);
        msg!void(rest, "release");
        if (!msg!ulong(items, "count"))
            return false;

        // The event it's from: a drag, where the pointer is
        enum leftMouseDragged = 6;
        auto event = msg!id(cls("NSEvent"), "mouseEventWithType:location:modifierFlags:timestamp:windowNumber:context:eventNumber:clickCount:pressure:",
                            cast(ulong) leftMouseDragged, where, cast(ulong) 0, msg!double(msg!id(cls("NSProcessInfo"), "processInfo"), "systemUptime"),
                            msg!long(nsWindow, "windowNumber"), cast(id) null, cast(long) 0, cast(long) 1, 1.0f);
        auto source = msg!id(msg!id(sourceClass, "alloc"), "init");
        current = this;
        allowed = cast(uint) actionsOf(modes, operationCopy, operationMove, operationLink);
        this.window = nsWindow;
        this.finished = finished;
        auto session = msg!id(view, "beginDraggingSessionWithItems:event:source:", items, event, source);
        msg!void(source, "release"); // the session keeps it
        if (!session)
        {
            current = null;
            return false;
        }
        return true;
    }

    bool active() nothrow @nogc { return current is this; }

private:
    void* window;
    uint allowed;
    void delegate(TransferMode) finished;

    __gshared CocoaDragOut current; // the drag going on: there's one at a time

    enum uint operationCopy = 1, operationLink = 2, operationGeneric = 4, operationMove = 16; // NSDragOperation

    // The types macOS knows a format by; null for those it has no use for
    static string pasteboardType(string mediaType)
    {
        switch (mediaType)
        {
            case "text/plain;charset=utf-8": return "public.utf8-plain-text";
            case "text/html": return "public.html";
            case "image/png": return "public.png";
            case "image/jpeg": return "public.jpeg";
            case "image/svg+xml": return "public.svg-image";
            // Files are items of their own; the rest are other desktops' names for text
            case "text/uri-list", "text/plain", "UTF8_STRING", "TEXT", "STRING", "x-special/gnome-copied-files":
                return null;
            default:
                return mediaType; // an app's own, under its media type
        }
    }

    // NSDraggingSource, as a class of its own made once: what a drop may do, and what it did
    static Class draggingSourceClass()
    {
        __gshared Class made;
        if (made)
            return made;
        auto c = objc_allocateClassPair(cls("NSObject"), "MayfairDraggingSource", 0);
        if (!c)
            return made = cls("MayfairDraggingSource"); // made already, by another copy of this
        class_addMethod(c, sel("draggingSession:sourceOperationMaskForDraggingContext:"),
                        cast(void*) &operationMask, "Q@:@q");
        class_addMethod(c, sel("draggingSession:endedAtPoint:operation:"),
                        cast(void*) &ended, "v@:@{CGPoint=dd}Q");
        if (auto protocol = objc_getProtocol("NSDraggingSource"))
            class_addProtocol(c, protocol);
        objc_registerClassPair(c);
        return made = c;
    }

    static extern (C) ulong operationMask(id, SEL, id, long) nothrow
    {
        return current ? current.allowed : 0;
    }

    static extern (C) void ended(id, SEL, id, NSPoint at, ulong operation) nothrow
    {
        auto self = current;
        current = null;
        if (!self)
            return;
        const done = operation & operationMove ? TransferMode.move
                   : operation & (operationCopy | operationGeneric) ? TransferMode.copy
                   : operation & operationLink ? TransferMode.link : TransferMode.none;
        // The mouse-up the session had, for SDL, which still thinks the button's down
        enum leftMouseUp = 2;
        auto up = msg!id(cls("NSEvent"), "mouseEventWithType:location:modifierFlags:timestamp:windowNumber:context:eventNumber:clickCount:pressure:",
                         cast(ulong) leftMouseUp, msg!NSPoint(self.window, "mouseLocationOutsideOfEventStream"), cast(ulong) 0,
                         msg!double(msg!id(cls("NSProcessInfo"), "processInfo"), "systemUptime"),
                         msg!long(self.window, "windowNumber"), cast(id) null, cast(long) 0, cast(long) 1, 0.0f);
        msg!void(msg!id(cls("NSApplication"), "sharedApplication"), "postEvent:atStart:", up, false);
        auto finished = self.finished;
        try
            Platform.runLater({ finished(done); });
        catch (Exception) {}
    }

    // The picture, as an NSImage of its pixels: premultiplied RGBA, in points as big as it's drawn
    static id nsImage(DragImage image)
    {
        auto rep = msg!id(msg!id(cls("NSBitmapImageRep"), "alloc"),
                          "initWithBitmapDataPlanes:pixelsWide:pixelsHigh:bitsPerSample:samplesPerPixel:hasAlpha:isPlanar:colorSpaceName:bytesPerRow:bitsPerPixel:",
                          cast(void*) null, cast(long) image.width, cast(long) image.height, cast(long) 8, cast(long) 4,
                          true, false, nsString("NSDeviceRGBColorSpace"), cast(long) image.width * 4, cast(long) 32);
        if (!rep)
            return null;
        auto bytes = cast(ubyte*) msg!(void*)(rep, "bitmapData");
        const rgba = image.rgba;
        bytes[0 .. rgba.length] = rgba[];
        const scale = image.scale > 0 ? image.scale : 1;
        auto picture = msg!id(msg!id(cls("NSImage"), "alloc"), "initWithSize:", NSSize(image.width / scale, image.height / scale));
        msg!void(picture, "addRepresentation:", rep);
        msg!void(rep, "release");
        msg!id(picture, "autorelease");
        return picture;
    }

    static id nsString(string s)
    {
        import std.string : toStringz;
        return msg!id(cls("NSString"), "stringWithUTF8String:", s.toStringz);
    }
}

private:

alias id = void*;
alias SEL = void*;
alias Class = void*;

struct NSPoint { double x = 0, y = 0; }
struct NSSize { double width = 0, height = 0; }
struct NSRect { NSPoint origin; NSSize size; }

extern (C) nothrow @nogc
{
    Class objc_getClass(const(char)* name);
    SEL sel_registerName(const(char)* name);
    void objc_msgSend();
    Class objc_allocateClassPair(Class superclass, const(char)* name, size_t extraBytes);
    void objc_registerClassPair(Class cls);
    bool class_addMethod(Class cls, SEL name, void* imp, const(char)* types);
    void* objc_getProtocol(const(char)* name);
    bool class_addProtocol(Class cls, void* protocol);
    void* objc_autoreleasePoolPush();
    void objc_autoreleasePoolPop(void* pool);
}

Class cls(const(char)* name) nothrow @nogc { return objc_getClass(name); }
SEL sel(const(char)* name) nothrow @nogc { return sel_registerName(name); }

/// Sends `selector` to `receiver` with `args`, through objc_msgSend as the function it stands for.
R msg(R, Args...)(id receiver, const(char)* selector, Args args) nothrow @nogc
{
    alias F = extern (C) R function(id, SEL, Args) nothrow @nogc;
    return (cast(F) &objc_msgSend)(receiver, sel(selector), args);
}
