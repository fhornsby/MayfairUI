module mayfair.dragout;

import mayfair.clipboard : ClipboardContent, Offer;
import mayfair.widgets.input : TransferMode;

/*
    Dragging out of the app, to another app or the desktop: what each platform has to do, behind
    one interface.

    A drag and drop starts in the app (see Widget.startDragAndDrop), and stays there while it's
    over the window, where Mayfair draws it and its widgets decide where it can go. If it's taken
    out of the window, and what's dragged is in a format another app could take, the window hands
    it to the desktop's own drag and drop, through its backend's DragOut:

      Wayland   wl_data_device.start_drag, with the press the drag started from, a surface for
                the picture of it, and its data written to whoever drops it, on a thread of its
                own (mayfair.windowing.wayland.dragout)
      Windows   OLE's DoDragDrop, with an IDataObject of its formats and the shell's drag image
                (mayfair.windowing.windows.dragout)
      macOS     an NSDraggingSession, an item for each file and one for the rest, with the
                picture (mayfair.windowing.macos.dragout)

    X11 has none yet: there a drag can't leave the window, as before.

    From then on the desktop runs it. Dropped on another app, the app it came from hears done with
    what that app did -- move, and it's to take away what was dragged. Dragged back over the
    window, it's the app's again, and dropped there as though it had never left.
*/
interface DragOut
{
    /*
        Hands the drag that's going on in `window` (SDL's) to the desktop: what's dragged, `offer`,
        what a drop may do with it, `modes`, and its picture, `image`, which may be empty. Calls
        `finished` on the UI thread once it's over, with what the drop did -- none if nothing
        took it. False if it couldn't be started, and then nothing's called.
    */
    bool start(void* window, Offer offer, const(TransferMode)[] modes, DragImage image,
               void delegate(TransferMode) finished);

    /// Whether one it started is still going on.
    bool active() nothrow @nogc;
}

/*
    The picture of what's dragged, for the desktop to show by the pointer: `width` by `height`
    pixels, each 0xAARRGGBB with the colour premultiplied by the alpha, top row first. The pointer
    is `hotX`, `hotY` pixels into it; `scale` is pixels a point, for a high-density screen.
*/
struct DragImage
{
    uint[] pixels;
    uint width, height;
    float hotX = 0, hotY = 0;
    float scale = 1;

    bool empty() const nothrow @nogc { return !width || !height || pixels.length < width * height; }

    /// The pixels as bytes in the order B, G, R, A, premultiplied: what a little-endian
    /// ARGB8888 buffer holds, as Wayland's wl_shm and Windows' bitmaps take them.
    const(ubyte)[] bgra() const nothrow @nogc { return cast(const(ubyte)[]) pixels; }

    /// The pixels as R, G, B, A bytes, premultiplied, as macOS's bitmaps take them.
    ubyte[] rgba() const
    {
        auto out_ = new ubyte[pixels.length * 4];
        foreach (i, p; pixels)
        {
            out_[i * 4 + 0] = cast(ubyte)(p >> 16);
            out_[i * 4 + 1] = cast(ubyte)(p >> 8);
            out_[i * 4 + 2] = cast(ubyte) p;
            out_[i * 4 + 3] = cast(ubyte)(p >> 24);
        }
        return out_;
    }
}

/// The desktop's actions for a drag's modes: copy, move and link, as bit flags, in the order
/// `bits` gives for each. A helper for each platform's own numbering.
uint actionsOf(const(TransferMode)[] modes, uint copy, uint move, uint link) pure nothrow @nogc @safe
{
    uint actions;
    foreach (m; modes)
        actions |= m == TransferMode.copy ? copy : m == TransferMode.move ? move : m == TransferMode.link ? link : 0;
    return actions;
}

unittest
{
    assert(actionsOf([TransferMode.copy, TransferMode.move], 1, 2, 4) == 3);
    DragImage i = DragImage([0x80FF0000], 1, 1);
    assert(i.rgba == [0xFF, 0, 0, 0x80]);
    assert(!i.empty && DragImage.init.empty);
}
