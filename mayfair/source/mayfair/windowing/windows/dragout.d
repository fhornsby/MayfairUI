module mayfair.windowing.windows.dragout;

version (Windows):

import core.sys.windows.com;
import core.sys.windows.ole2;
import core.sys.windows.objidl;
import core.sys.windows.oleidl;
import core.sys.windows.shlobj;
import core.sys.windows.uuid;
import core.sys.windows.windows;
import core.sys.windows.wtypes : DVASPECT;
import mayfair.clipboard : Offer;
import mayfair.dragout;
import mayfair.widgets.input : TransferMode;
import mayfair.windowing.platform : Platform;

pragma(lib, "ole32");
pragma(lib, "shell32");
pragma(lib, "gdi32");
pragma(lib, "user32");

/*
    Dragging out of the window on Windows: OLE's DoDragDrop, as every Windows app does it. What's
    dragged is an IDataObject with each of its formats as Windows names them -- Unicode text, a
    file list (CF_HDROP) that Explorer takes, the "HTML Format" word processors read, a PNG -- and
    anything else under its media type, registered as a clipboard format of its own. The shell's
    drag image helper shows the picture by the pointer.

    DoDragDrop runs until the drag's over, handling the window system's messages itself; so the
    app's own loop waits, and what the drop did is told once it's back in it.
*/
final class OleDragOut : DragOut
{
    bool start(void* window, Offer offer, const(TransferMode)[] modes, DragImage image,
               void delegate(TransferMode) finished)
    {
        if (busy)
            return false;
        OleInitialize(null); // the thread's, if SDL hasn't: once is enough, more's harmless
        auto data = new DataObject(offer);
        if (!data.formats.length)
            return false;
        auto source = new DropSource;
        data.AddRef();
        source.AddRef();
        scope (exit)
        {
            data.Release();
            source.Release();
        }
        showImage(data, image);

        busy = true;
        DWORD effect;
        const allowed = actionsOf(modes, DROPEFFECT.DROPEFFECT_COPY, DROPEFFECT.DROPEFFECT_MOVE, DROPEFFECT.DROPEFFECT_LINK);
        const result = DoDragDrop(data, source, allowed, &effect);
        busy = false;
        const done = result != DRAGDROP_S_DROP ? TransferMode.none
                   : effect & DROPEFFECT.DROPEFFECT_MOVE ? TransferMode.move
                   : effect & DROPEFFECT.DROPEFFECT_COPY ? TransferMode.copy
                   : effect & DROPEFFECT.DROPEFFECT_LINK ? TransferMode.link : TransferMode.none;
        // Told from the loop: the scene's still in the middle of handing the drag out
        Platform.runLater({ finished(done); });
        return true;
    }

    bool active() nothrow @nogc { return busy; }

private:
    bool busy;

    // The shell's picture of what's dragged, from the drag's own: premultiplied BGRA, top row first
    static void showImage(DataObject data, DragImage image)
    {
        if (image.empty)
            return;
        IDragSourceHelper helper;
        if (CoCreateInstance(&CLSID_DragDropHelper, null, CLSCTX_INPROC_SERVER, &IID_IDragSourceHelper,
                             cast(void**) &helper) != S_OK || !helper)
            return;
        scope (exit) helper.Release();
        BITMAPINFO info;
        info.bmiHeader.biSize = BITMAPINFOHEADER.sizeof;
        info.bmiHeader.biWidth = image.width;
        info.bmiHeader.biHeight = -cast(int) image.height; // top row first
        info.bmiHeader.biPlanes = 1;
        info.bmiHeader.biBitCount = 32;
        info.bmiHeader.biCompression = BI_RGB;
        void* bits;
        auto screen = GetDC(null);
        auto bitmap = CreateDIBSection(screen, &info, DIB_RGB_COLORS, &bits, null, 0);
        ReleaseDC(null, screen);
        if (!bitmap || !bits)
            return;
        (cast(ubyte*) bits)[0 .. image.width * image.height * 4] = image.bgra[0 .. image.width * image.height * 4];
        SHDRAGIMAGE drag;
        drag.sizeDragImage = SIZE(image.width, image.height);
        drag.ptOffset = POINT(cast(int) image.hotX, cast(int) image.hotY);
        drag.hbmpDragImage = bitmap;
        drag.crColorKey = 0xFFFFFFFF; // CLR_NONE: its alpha says what's see-through
        if (helper.InitializeFromBitmap(&drag, data) != S_OK)
            DeleteObject(bitmap); // the helper's, if it took it
    }
}

/*
    What's dragged, for OLE: each format as Windows has it, made into global memory as it's asked
    for. Formats the shell's drag image helper sets are kept too, as it needs them back.
*/
final class DataObject : ComObject, IDataObject
{
    FORMATETC[] formats;
    const(ubyte)[][] contents;

    this(Offer offer)
    {
        foreach (i, type; offer.types)
        {
            const bytes = offer.bytes[i];
            switch (type)
            {
                case "text/plain;charset=utf-8":
                    add(CF_UNICODETEXT, wide(cast(string) bytes));
                    break;
                case "text/uri-list":
                    add(CF_HDROP, dropFiles(offer.content.files));
                    break;
                case "text/html":
                    add(registered("HTML Format"), cfHtml(cast(string) bytes));
                    break;
                case "image/png":
                    add(registered("PNG"), bytes);
                    add(registered("image/png"), bytes);
                    break;
                // The other names X11 knows text and files by, and GNOME's, which mean nothing here
                case "text/plain", "UTF8_STRING", "TEXT", "STRING", "x-special/gnome-copied-files":
                    break;
                default:
                    add(registered(type), bytes);
                    break;
            }
        }
    }

extern (Windows):
    override HRESULT QueryInterface(const(IID)* riid, void** ppv)
    {
        if (*riid == IID_IDataObject)
        {
            *ppv = cast(void*) cast(IDataObject) this;
            AddRef();
            return S_OK;
        }
        return super.QueryInterface(riid, ppv);
    }

    HRESULT GetData(FORMATETC* wanted, STGMEDIUM* medium)
    {
        const i = find(wanted);
        if (i < 0)
            return DV_E_FORMATETC;
        auto global = GlobalAlloc(GMEM_MOVEABLE, contents[i].length ? contents[i].length : 1);
        if (!global)
            return E_OUTOFMEMORY;
        auto p = cast(ubyte*) GlobalLock(global);
        p[0 .. contents[i].length] = contents[i][];
        GlobalUnlock(global);
        medium.tymed = TYMED.TYMED_HGLOBAL;
        medium.hGlobal = global;
        medium.pUnkForRelease = null;
        return S_OK;
    }

    HRESULT GetDataHere(FORMATETC*, STGMEDIUM*) { return E_NOTIMPL; }

    HRESULT QueryGetData(FORMATETC* wanted) { return find(wanted) >= 0 ? S_OK : DV_E_FORMATETC; }

    HRESULT GetCanonicalFormatEtc(FORMATETC*, FORMATETC* out_)
    {
        if (out_)
            out_.ptd = null;
        return E_NOTIMPL;
    }

    // The drag image helper's own formats, kept as it sets them
    HRESULT SetData(FORMATETC* format, STGMEDIUM* medium, BOOL release)
    {
        if (!format || !medium || medium.tymed != TYMED.TYMED_HGLOBAL)
            return E_NOTIMPL;
        auto p = cast(ubyte*) GlobalLock(medium.hGlobal);
        const size = GlobalSize(medium.hGlobal);
        const(ubyte)[] copy = p ? p[0 .. size].idup : null;
        GlobalUnlock(medium.hGlobal);
        if (release)
            ReleaseStgMedium(medium);
        FORMATETC f = *format;
        f.ptd = null;
        const i = find(&f);
        if (i >= 0)
            contents[i] = copy;
        else
        {
            formats ~= f;
            contents ~= copy;
        }
        return S_OK;
    }

    HRESULT EnumFormatEtc(DWORD direction, IEnumFORMATETC* enumerator)
    {
        if (direction != DATADIR.DATADIR_GET)
            return E_NOTIMPL;
        return SHCreateStdEnumFmtEtc(cast(UINT) formats.length, formats.ptr, enumerator);
    }

    HRESULT DAdvise(FORMATETC*, DWORD, IAdviseSink, PDWORD) { return OLE_E_ADVISENOTSUPPORTED; }
    HRESULT DUnadvise(DWORD) { return OLE_E_ADVISENOTSUPPORTED; }
    HRESULT EnumDAdvise(IEnumSTATDATA*) { return OLE_E_ADVISENOTSUPPORTED; }

extern (D):
private:
    void add(CLIPFORMAT format, const(ubyte)[] bytes)
    {
        if (!format)
            return;
        FORMATETC f;
        f.cfFormat = format;
        f.ptd = null;
        f.dwAspect = DVASPECT.DVASPECT_CONTENT;
        f.lindex = -1;
        f.tymed = TYMED.TYMED_HGLOBAL;
        formats ~= f;
        contents ~= bytes;
    }

    ptrdiff_t find(const(FORMATETC)* wanted) nothrow @nogc
    {
        if (!wanted)
            return -1;
        foreach (i, ref f; formats)
            if (f.cfFormat == wanted.cfFormat && (wanted.tymed & TYMED.TYMED_HGLOBAL)
                && f.dwAspect == wanted.dwAspect)
                return i;
        return -1;
    }

    static CLIPFORMAT registered(string name)
    {
        import std.utf : toUTF16z;
        return cast(CLIPFORMAT) RegisterClipboardFormatW(name.toUTF16z);
    }

    // UTF-16, with its 0 on the end, and \r\n between lines, as Windows' text has
    static const(ubyte)[] wide(string text)
    {
        import std.array : replace;
        import std.utf : toUTF16;
        auto w = toUTF16(text.replace("\r\n", "\n").replace("\n", "\r\n")) ~ '\0';
        return cast(const(ubyte)[]) w;
    }

    // A DROPFILES and the paths after it, each with its 0, and one more at the end
    static const(ubyte)[] dropFiles(const(string)[] paths)
    {
        import std.utf : toUTF16;
        DROPFILES header;
        header.pFiles = DROPFILES.sizeof;
        header.fWide = TRUE;
        wstring list;
        foreach (p; paths)
            list ~= toUTF16(p) ~ '\0';
        list ~= '\0';
        return (cast(const(ubyte)*) &header)[0 .. DROPFILES.sizeof] ~ cast(const(ubyte)[]) list;
    }

    // HTML as the clipboard's "HTML Format" has it: a header saying where the HTML and the
    // fragment in it start and end, in bytes from the start
    static const(ubyte)[] cfHtml(string html)
    {
        import std.format : format;
        enum header = "Version:0.9\r\nStartHTML:%010d\r\nEndHTML:%010d\r\nStartFragment:%010d\r\nEndFragment:%010d\r\n";
        enum before = "<html><body>\r\n<!--StartFragment-->", after = "<!--EndFragment-->\r\n</body></html>";
        const headerLength = format!header(0, 0, 0, 0).length;
        const startHtml = headerLength, startFragment = startHtml + before.length;
        const endFragment = startFragment + html.length, endHtml = endFragment + after.length;
        return cast(const(ubyte)[]) (format!header(startHtml, endHtml, startFragment, endFragment) ~ before ~ html ~ after);
    }
}

// What's dragged, from its source's side: dropped when the button's let go, gone on Escape
final class DropSource : ComObject, IDropSource
{
extern (Windows):
    override HRESULT QueryInterface(const(IID)* riid, void** ppv)
    {
        if (*riid == IID_IDropSource)
        {
            *ppv = cast(void*) cast(IDropSource) this;
            AddRef();
            return S_OK;
        }
        return super.QueryInterface(riid, ppv);
    }

    HRESULT QueryContinueDrag(BOOL escapePressed, DWORD keys)
    {
        if (escapePressed)
            return DRAGDROP_S_CANCEL;
        if (!(keys & MK_LBUTTON))
            return DRAGDROP_S_DROP;
        return S_OK;
    }

    HRESULT GiveFeedback(DWORD) { return DRAGDROP_S_USEDEFAULTCURSORS; }
}

private extern (Windows) HRESULT SHCreateStdEnumFmtEtc(UINT count, const(FORMATETC)* formats, IEnumFORMATETC* enumerator) nothrow @nogc;
