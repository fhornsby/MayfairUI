module mayfair.clipboard;

import std.string : fromStringz, toStringz;
import sdl.clipboard;
import sdl.stdc : SDL_free;
import mayfair.images.image : Image;

/*
    A kind of data, by its media type: JavaFX's DataFormat. What's on the clipboard, or dragged,
    can be there in several at once -- a table copied as plain text and as HTML -- and whoever
    pastes or takes the drop picks the one it understands best.

    The usual ones are here. An app's own is any media type it makes up, conventionally under
    application/x-, for what only it reads:

        enum cards = DataFormat("application/x-solitaire-cards");
*/
struct DataFormat
{
    string mediaType;

    enum DataFormat text = DataFormat("text/plain;charset=utf-8"); /// Plain text, UTF-8
    enum DataFormat html = DataFormat("text/html");                /// Rich text, as HTML
    enum DataFormat files = DataFormat("text/uri-list");           /// Files, by file:// URIs
    enum DataFormat png = DataFormat("image/png");                 /// A picture, as a PNG file
    enum DataFormat jpeg = DataFormat("image/jpeg");               /// ... a JPEG
    enum DataFormat webp = DataFormat("image/webp");               /// ... a WebP
    enum DataFormat svg = DataFormat("image/svg+xml");             /// ... an SVG

    string toString() const pure nothrow @nogc @safe { return mediaType; }
}

/*
    Data to put on the clipboard, or to drag: the same thing in as many formats as suit it.
    JavaFX's ClipboardContent.

        Clipboard.content = new ClipboardContent()
            .putText("Mayfair")
            .putHtml("<b>Mayfair</b>");

    Reading it back, the typed getters work the format out -- files() reads file:// URIs, image()
    whichever picture format there is -- and get() gives the bytes of any.
*/
final class ClipboardContent
{
    /// Text, for anything that takes text.
    ClipboardContent putText(string text) { return put(DataFormat.text, text); }

    /// HTML, for what takes rich text: a word processor, a mail.
    ClipboardContent putHtml(string html) { return put(DataFormat.html, html); }

    /*
        Files, by their paths: for a file manager to paste, or a drop to open. Cut, with `cut`:
        to be moved where they're pasted, rather than copied, as GNOME Files, Nautilus, Dolphin and
        the rest say it to one another (see filesCut).
    */
    ClipboardContent putFiles(const(string)[] paths, bool cut = false)
    {
        string list;
        foreach (p; paths)
            list ~= fileUri(p) ~ "\r\n";
        put(DataFormat.files, list);
        if (cut || has(kdeCut))
            put(kdeCut, cut ? "1" : "0");
        return this;
    }

    /// A picture, as its file: a PNG for one made from pixels (see Image.fromPixels).
    ClipboardContent putImage(Image image)
    {
        if (image && image.mediaType.length && image.data.length)
            put(DataFormat(image.mediaType), image.data);
        return this;
    }

    /// `data`, as format `format`, in place of any there was.
    ClipboardContent put(DataFormat format, const(void)[] data)
    {
        if (format.mediaType !in _data)
            _order ~= format.mediaType;
        _data[format.mediaType] = cast(const(ubyte)[]) data.idup;
        return this;
    }

    /// Whether it's there as `format`, and as what.
    bool has(DataFormat format) const nothrow { return (format.mediaType in _data) !is null; }

    /// ditto, its bytes: null if it isn't
    const(ubyte)[] get(DataFormat format) const nothrow
    {
        if (auto d = format.mediaType in _data)
            return *d;
        return null;
    }

    /// Every format it's in, in the order they were put.
    DataFormat[] formats() const
    {
        DataFormat[] all;
        foreach (m; _order)
            all ~= DataFormat(m);
        return all;
    }

    /// What it is as text, HTML, files or a picture, or null if it isn't. See Clipboard's.
    string text() const { return textFrom(&lookUp); }
    string html() const { return htmlFrom(&lookUp); }                 /// ditto
    string[] files() const { return filesFrom(&lookUp); }             /// ditto
    Image image() const { return imageFrom(&lookUp); }                /// ditto
    bool hasText() const { return textFrom(&lookUp) !is null; }       /// ditto
    bool hasFiles() const { return filesFrom(&lookUp).length > 0; }  /// ditto
    bool hasImage() const { return imageFormat(&lookUp).mediaType !is null; } /// ditto

    /// Whether its files were cut, to be moved where they're pasted: see putFiles.
    bool filesCut() const { return filesCutFrom(&lookUp); }

private:
    const(ubyte)[][string] _data;
    string[] _order;

    const(ubyte)[] lookUp(string mediaType) const
    {
        if (auto d = mediaType in _data)
            return *d;
        return null;
    }
}

/*
    The system clipboard: JavaFX's Clipboard. It's the desktop's own, shared with every other app,
    so what's put here can be pasted anywhere and the other way round.

    Text has its own getter and setter, as it's what's copied most. For anything more -- HTML,
    files, a picture, an app's own format, or several at once -- put a ClipboardContent:

        Clipboard.content = new ClipboardContent().putImage(Image.fromPixels(w, h, pixels));
        if (Clipboard.hasImage)
            show(Clipboard.image);

    Only from the UI thread, as with anything else that talks to the window system.
*/
struct Clipboard
{
    @disable this(); // namespace only

    /*
        Changes whenever what's on the clipboard does, whoever put it there: for something that
        keeps a copy of its own, a web page's, to know when it's out of date.
    */
    static uint changes() nothrow @nogc { return _changes; }
    /// Whether what's on it now was put there by this app.
    static bool ours() nothrow @nogc { return _ours; }

    package static void noteChanged(bool owner) nothrow @nogc
    {
        ++_changes;
        _ours = owner;
    }

    private __gshared uint _changes;
    private __gshared bool _ours;

    /// What's on the clipboard, or null if there's no text on it.
    static string text()
    {
        if (!SDL_HasClipboardText())
            return null;
        auto c = SDL_GetClipboardText();
        scope(exit) SDL_free(c);
        return c ? fromStringz(c).idup : null;
    }

    /// Whether there's text on it, without fetching it: for whether Paste can do anything.
    static bool hasText() nothrow @nogc
    {
        return SDL_HasClipboardText();
    }

    /// Puts `value` on the clipboard, in place of whatever was there.
    static void text(string value)
    {
        SDL_SetClipboardText(value.toStringz);
    }

    /*
        Puts `content` on the clipboard, in every format it has, in place of whatever was there.
        Other apps are given it as they ask for it; until then nothing's copied.
    */
    static void content(ClipboardContent content)
    {
        if (!content || !content.formats.length)
        {
            SDL_ClearClipboardData();
            return;
        }
        auto offer = new Offer(content);
        const(char)*[] types;
        foreach (m; offer.types)
            types ~= m.toStringz;
        // Kept from the GC while SDL has them: until SDL says it's done with one (see cleanUp)
        Offer[] kept;
        foreach (o; offers)
            if (!o.released)
                kept ~= o;
        offers = kept ~ offer;
        if (!SDL_SetClipboardData(&provide, &cleanUp, cast(void*) offer, types.ptr, types.length))
            offer.released = true;
    }

    /// Whether what's on the clipboard is there as `format`.
    static bool has(DataFormat format)
    {
        return SDL_HasClipboardData(format.mediaType.toStringz);
    }

    /// What's on the clipboard as `format`: its bytes, or null if it isn't there as that.
    static const(ubyte)[] get(DataFormat format)
    {
        size_t size;
        auto d = SDL_GetClipboardData(format.mediaType.toStringz, &size);
        if (!d)
            return null;
        scope(exit) SDL_free(d);
        return (cast(const(ubyte)*) d)[0 .. size].idup;
    }

    /// Every format what's on the clipboard is there as.
    static DataFormat[] formats()
    {
        size_t n;
        auto types = SDL_GetClipboardMimeTypes(&n);
        if (!types)
            return null;
        scope(exit) SDL_free(types);
        DataFormat[] all;
        foreach (i; 0 .. n)
            all ~= DataFormat(fromStringz(types[i]).idup);
        return all;
    }

    /// What's on the clipboard as HTML, or null.
    static string html() { return htmlFrom((string m) => systemGet(m)); }

    /// The files on the clipboard, by their paths: copied in a file manager, say. Empty if none.
    static string[] files() { return filesFrom((string m) => systemGet(m)); }

    /// The picture on the clipboard, or null: a PNG, JPEG, WebP or SVG, whichever's there first.
    static Image image() { return imageFrom((string m) => systemGet(m)); }

    /// Whether there's HTML, files or a picture on it.
    static bool hasHtml() { return has(DataFormat.html); }
    static bool hasFiles() { return has(DataFormat.files) || has(gnomeFiles); } /// ditto

    /*
        Whether the files on it were cut -- in a file manager, this or another -- to be moved
        where they're pasted, rather than copied. A file manager pasting them moves them, then
        empties the clipboard, as they've gone from where it says they are.
    */
    static bool filesCut() { return filesCutFrom((string m) => systemGet(m)); }
    static bool hasImage() /// ditto
    {
        foreach (f; imageFormats)
            if (has(f))
                return true;
        return false;
    }

    /// Empties it.
    static void clear()
    {
        SDL_ClearClipboardData();
    }

    /*
        The primary selection: the other clipboard on Linux and the BSDs, which holds whatever
        text was last selected, anywhere, without being copied, and which a middle click pastes.
        Elsewhere there's no such thing, and it's just empty.
    */
    static string primary()
    {
        if (!SDL_HasPrimarySelectionText())
            return null;
        auto c = SDL_GetPrimarySelectionText();
        scope(exit) SDL_free(c);
        return c ? fromStringz(c).idup : null;
    }

    /// Makes `value` the primary selection. A widget does this when the user selects text in it.
    static void primary(string value)
    {
        SDL_SetPrimarySelectionText(value.toStringz);
    }

private:
    static const(ubyte)[] systemGet(string mediaType) { return get(DataFormat(mediaType)); }

    __gshared Offer[] offers;
}

package(mayfair):

/// The text, HTML, files or picture in what `get` gives by media type: Clipboard's and a
/// ClipboardContent's (or a drag's) typed getters, from the same rules.
string textFrom(scope const(ubyte)[] delegate(string) get)
{
    foreach (m; textTypes)
        if (auto d = get(m))
            return cast(string) d.idup;
    return null;
}

/// ditto
string htmlFrom(scope const(ubyte)[] delegate(string) get)
{
    auto d = get(DataFormat.html.mediaType);
    return d ? cast(string) d.idup : null;
}

/// ditto
string[] filesFrom(scope const(ubyte)[] delegate(string) get)
{
    import std.string : lineSplitter, strip;
    string[] paths;
    if (auto list = get(DataFormat.files.mediaType))
    {
        foreach (line; lineSplitter(cast(string) list))
        {
            line = line.strip;
            if (!line.length || line[0] == '#')
                continue;
            if (auto p = pathOf(line))
                paths ~= p;
        }
        return paths;
    }
    // GNOME's own, which Nautilus puts: "copy" or "cut", then a URI a line
    if (auto list = get(gnomeFiles.mediaType))
    {
        bool first = true;
        foreach (line; lineSplitter(cast(string) list))
        {
            if (first)
            {
                first = false;
                continue;
            }
            if (auto p = pathOf(line.strip))
                paths ~= p;
        }
    }
    return paths;
}

/// ditto: whether they were cut, by GNOME's word for it, or KDE's
bool filesCutFrom(scope const(ubyte)[] delegate(string) get)
{
    import std.string : startsWith, strip;
    if (auto kde = get(kdeCut.mediaType))
        return (cast(const(char)[]) kde).strip == "1";
    if (auto gnome = get(gnomeFiles.mediaType))
        return (cast(const(char)[]) gnome).startsWith("cut\n") || (cast(const(char)[]) gnome).strip == "cut";
    return false;
}

/// ditto
Image imageFrom(scope const(ubyte)[] delegate(string) get)
{
    foreach (f; imageFormats)
        if (auto d = get(f.mediaType))
            return Image.fromData(d, f == DataFormat.svg ? "pasted.svg" : null);
    return null;
}

/// Which picture format `get` has, if any.
DataFormat imageFormat(scope const(ubyte)[] delegate(string) get)
{
    foreach (f; imageFormats)
        if (get(f.mediaType))
            return f;
    return DataFormat.init;
}

/// A path as a file:// URI: everything but letters, digits, -._~ and / percent-encoded.
string fileUri(string path)
{
    import std.ascii : isAlphaNum;
    import std.format : format;
    import std.path : absolutePath;
    string uri = "file://";
    foreach (char c; absolutePath(path))
    {
        if (isAlphaNum(c) || c == '-' || c == '.' || c == '_' || c == '~' || c == '/')
            uri ~= c;
        else
            uri ~= format!"%%%02X"(cast(ubyte) c);
    }
    return uri;
}

/// The path a file:// URI is for, or null for any other URI, or one that isn't a URI.
string pathOf(string uri)
{
    import std.algorithm : startsWith;
    import std.uri : decodeComponent;
    if (!uri.startsWith("file://"))
        return null;
    auto rest = uri["file://".length .. $];
    // file://host/path: the host's this one, or it's no file here
    if (rest.length && rest[0] != '/')
    {
        import std.string : indexOf;
        const slash = rest.indexOf('/');
        if (slash < 0 || (rest[0 .. slash] != "localhost"))
            return null;
        rest = rest[slash .. $];
    }
    try
        return decodeComponent(rest);
    catch (Exception)
        return null;
}

private:

enum gnomeFiles = DataFormat("x-special/gnome-copied-files");
enum kdeCut = DataFormat("application/x-kde-cutselection"); // "1" for files cut, KDE's and Qt's way

// Plain text as other apps ask for it: X11's names as well as the media types
immutable string[] textTypes = ["text/plain;charset=utf-8", "text/plain", "UTF8_STRING", "TEXT", "STRING"];

immutable DataFormat[] imageFormats = [DataFormat.png, DataFormat.jpeg, DataFormat.webp, DataFormat.svg];

/*
    What's offered to other apps for one ClipboardContent -- on the clipboard, or dragged out (see
    mayfair.dragout): its formats, plus the other names plain text and files go by, and what each
    of those is. For a DragOut, to give the desktop: `types`, and each one's `bytes`.
*/
public final class Offer
{
    ClipboardContent content;
    string[] types;
    const(ubyte)[][] bytes;   // each type's
    bool released;            // SDL's done with it

    this(ClipboardContent c)
    {
        content = c;
        foreach (f; c.formats)
        {
            const d = c.get(f);
            add(f.mediaType, d);
            if (f == DataFormat.text)
                foreach (t; textTypes[1 .. $])
                    add(t, d);
            if (f == DataFormat.files)
            {
                // For GNOME's file managers, which paste files from their own format
                string gnome = c.filesCut ? "cut" : "copy";
                foreach (p; c.files)
                    gnome ~= "\n" ~ fileUri(p);
                add(gnomeFiles.mediaType, cast(const(ubyte)[]) gnome);
            }
        }
    }

    void add(string type, const(ubyte)[] d)
    {
        foreach (t; types)
            if (t == type)
                return;
        types ~= type;
        bytes ~= d;
    }

    const(ubyte)[] data(const(char)[] type) const nothrow @nogc
    {
        foreach (i, t; types)
            if (t == type)
                return bytes[i];
        return null;
    }
}

extern (C) const(void)* provide(void* userdata, const(char)* mimeType, size_t* size) nothrow @nogc
{
    *size = 0;
    if (!userdata || !mimeType)
        return null;
    auto offer = cast(Offer) userdata;
    const type = fromStringz(mimeType);
    foreach (i, t; offer.types)
        if (t == type)
        {
            auto d = offer.bytes[i];
            *size = d.length;
            // Something non-null for empty data, which is still data
            return d.length ? cast(const(void)*) d.ptr : cast(const(void)*) "".ptr;
        }
    return null;
}

extern (C) void cleanUp(void* userdata) nothrow @nogc
{
    if (userdata)
        (cast(Offer) userdata).released = true;
}

unittest
{
    assert(fileUri("/tmp/a b#c.txt") == "file:///tmp/a%20b%23c.txt");
    assert(pathOf("file:///tmp/a%20b%23c.txt") == "/tmp/a b#c.txt");
    assert(pathOf("file://localhost/etc/hosts") == "/etc/hosts");
    assert(pathOf("file://elsewhere/etc/hosts") is null);
    assert(pathOf("https://example.com/") is null);

    auto c = new ClipboardContent().putText("hello").putFiles(["/tmp/x y", "/etc/hosts"]).putHtml("<b>hi</b>");
    assert(c.text == "hello");
    assert(c.html == "<b>hi</b>");
    assert(c.files == ["/tmp/x y", "/etc/hosts"]);
    assert(c.formats == [DataFormat.text, DataFormat.files, DataFormat.html]);
    assert(!c.hasImage);
    auto offer = new Offer(c);
    assert(offer.data("UTF8_STRING") == cast(const(ubyte)[]) "hello");
    assert(offer.data("x-special/gnome-copied-files") == cast(const(ubyte)[]) "copy\nfile:///tmp/x%20y\nfile:///etc/hosts");
    assert(!c.filesCut && !offer.data("application/x-kde-cutselection"));

    // Cut: said in GNOME's way and KDE's, and read back from either
    auto cut = new ClipboardContent().putFiles(["/tmp/a"], true);
    assert(cut.filesCut && cut.files == ["/tmp/a"]);
    auto cutOffer = new Offer(cut);
    assert(cutOffer.data("x-special/gnome-copied-files") == cast(const(ubyte)[]) "cut\nfile:///tmp/a");
    assert(cutOffer.data("application/x-kde-cutselection") == cast(const(ubyte)[]) "1");
    assert(!cut.putFiles(["/tmp/a"]).filesCut, "put again, copied");
    assert(new ClipboardContent().put(gnomeFiles, "cut\nfile:///tmp/b").filesCut, "Nautilus's");
    assert(new ClipboardContent().put(gnomeFiles, "cut\nfile:///tmp/b").files == ["/tmp/b"]);
}
