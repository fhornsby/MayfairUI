module mayfair.shortcuts;

import mayfair.widgets.input : KeyCode, KeyEvent;

/*
    A key and the modifiers held with it, as a shortcut: Ctrl+S, Ctrl+Shift+Z, F5. JavaFX's
    KeyCodeCombination, Qt's QKeySequence. What an Action's shortcut is, and what a menu item
    says at its right.

    Made three ways:

        Shortcut(KeyCode.s, Modifier.shortcut)      typed: the key and modifiers by name
        shortcut!"Shortcut+S"                       written, and read as it's compiled: a mistake,
                                                    "Crtl+S", is a compile error saying what's wrong
        StandardShortcut.save                       the platform's own, for what every app does

    and, for one a user's written in a settings file, Shortcut.parse at run time, which throws
    saying what's wrong. A view's attributes are compiled, so accelerator="Shortcut+S" in one is
    checked as shortcut!"..." is.

    `Shortcut`, as a modifier, is the platform's main one: Ctrl on Linux and Windows, Command on
    macOS. An app that says Shortcut+S has the shortcut each platform's users expect, as JavaFX's
    SHORTCUT_DOWN does. Ctrl, Shift, Alt and Super are those keys, wherever it runs.

    What a shortcut matches is just those modifiers: Ctrl+S isn't Ctrl+Shift+S. Its key is the
    key's own, unshifted: a letter's lower case, which it's matched whatever's held.

    Written, a shortcut is modifiers and a key joined by "+", in any case: Ctrl, Control, Shift,
    Alt, Super (or Meta, Cmd, Command) and Shortcut; then a letter, a digit or another character
    ("Ctrl++" is Ctrl and the + key), F1 to F12, or one of Delete, Insert, Home, End, PageUp,
    PageDown, Escape, Enter, Space, Tab, Backspace, Up, Down, Left and Right.
*/
struct Shortcut
{
    KeyCode key;          /// The key, or KeyCode.undefined for none
    Modifier modifiers;   /// What has to be held with it: just those

    /// `key`, with `modifiers` held: Modifier.shortcut, or several, Modifier.shortcut | Modifier.shift.
    this(KeyCode key, uint modifiers = Modifier.none) pure nothrow @nogc @safe
    {
        this.key = key;
        this.modifiers = cast(Modifier) modifiers;
    }

    /// Whether it's the same keys as `other` here: Shortcut+S is Ctrl+S, except on macOS.
    bool opEquals(const Shortcut other) const pure nothrow @nogc @safe
    {
        return key == other.key && resolved == other.resolved;
    }

    /// ditto
    size_t toHash() const pure nothrow @nogc @safe
    {
        return key * 31 + resolved;
    }

    /// Whether there's a shortcut at all: Shortcut.init is none.
    bool opCast(T : bool)() const pure nothrow @nogc @safe { return key != KeyCode.undefined; }

    /// Whether `event` is this shortcut: its key, with just its modifiers held.
    bool matches(ref const KeyEvent event) const pure nothrow @nogc @safe
    {
        if (key == KeyCode.undefined)
            return false;
        const want = resolved;
        if (((want & Modifier.control) != 0) != event.control || ((want & Modifier.shift) != 0) != event.shift
            || ((want & Modifier.alt) != 0) != event.alt || ((want & Modifier.meta) != 0) != event.meta)
            return false;
        return event.code == key || (key == KeyCode.enter && event.code == KeyCode.numpadEnter);
    }

    /// Its modifiers, with Shortcut as the key it is here: Ctrl, or on macOS, Command.
    Modifier resolved() const pure nothrow @nogc @safe
    {
        auto m = cast(Modifier)(modifiers & ~Modifier.shortcut);
        if (modifiers & Modifier.shortcut)
            m |= primary;
        return m;
    }

    /// As a menu shows it, the platform's way: "Ctrl+Shift+S"; on macOS "⇧⌘S". Empty for none.
    string toString() const pure @safe
    {
        if (key == KeyCode.undefined)
            return null;
        const m = resolved;
        string s;
        version (OSX)
        {
            if (m & Modifier.control) s ~= "⌃";
            if (m & Modifier.alt) s ~= "⌥";
            if (m & Modifier.shift) s ~= "⇧";
            if (m & Modifier.meta) s ~= "⌘";
            return s ~ keyName(key);
        }
        else
        {
            if (m & Modifier.control) s ~= "Ctrl+";
            if (m & Modifier.alt) s ~= "Alt+";
            if (m & Modifier.shift) s ~= "Shift+";
            if (m & Modifier.meta) s ~= "Super+";
            return s ~ keyName(key);
        }
    }

    /*
        The shortcut `text` writes, such as "Ctrl+Shift+S", as `value`; and null, or what's wrong
        with it. Works as the program's compiled, which is how shortcut!"..." and a view's
        attributes are checked; and is how a view reads any type that has it.
    */
    static string fromText(string text, out Shortcut value) pure @safe
    {
        import std.ascii : toLower;
        static string lower(string s) pure @safe
        {
            char[] r = s.dup;
            foreach (ref c; r)
                c = toLower(c);
            return r.idup;
        }
        if (!text.length)
            return "a shortcut needs a key: \"Ctrl+S\", \"F5\"";
        string rest = text;
        Modifier m;
        // Modifiers, each followed by a "+"; what's after the last is the key, which can be "+" itself
        while (true)
        {
            size_t plus = size_t.max;
            foreach (i, c; rest)
                if (c == '+' && i > 0)
                {
                    plus = i;
                    break;
                }
            if (plus == size_t.max || plus == rest.length - 1)
                break;
            Modifier one;
            switch (lower(rest[0 .. plus]))
            {
                case "ctrl", "control": one = Modifier.control; break;
                case "shift": one = Modifier.shift; break;
                case "alt", "option": one = Modifier.alt; break;
                case "super", "meta", "cmd", "command", "win": one = Modifier.meta; break;
                case "shortcut", "primary": one = Modifier.shortcut; break;
                default:
                    return "\"" ~ rest[0 .. plus] ~ "\" in \"" ~ text ~ "\" isn't a modifier: "
                         ~ "Ctrl, Shift, Alt, Super or Shortcut";
            }
            if (m & one)
                return "\"" ~ text ~ "\" has " ~ rest[0 .. plus] ~ " twice";
            m |= one;
            rest = rest[plus + 1 .. $];
        }
        KeyCode k;
        const error = keyNamed(rest, k);
        if (error)
            return "\"" ~ rest ~ "\" in \"" ~ text ~ "\" " ~ error;
        value = Shortcut(k, m);
        return null;
    }

    /// The shortcut `text` writes, read at run time: one from a settings file, say. Throws
    /// ShortcutException, saying what's wrong, if it isn't one.
    static Shortcut parse(string text) @safe
    {
        Shortcut s;
        if (const error = fromText(text, s))
            throw new ShortcutException(error);
        return s;
    }
}

/// What has to be held with a shortcut's key, any of them together.
enum Modifier : ubyte
{
    none = 0,
    shift = 1,
    control = 2,
    alt = 4,
    meta = 8,      /// The Super key on Linux, Windows on Windows, Command on macOS
    shortcut = 16, /// The platform's main one: Ctrl, or Command on macOS. What apps mostly want
}

/// The shortcut `text` writes, read as the program's compiled: "Shortcut+S", "Ctrl+Shift+Z", "F5".
/// A mistake in it is a compile error saying what's wrong.
template shortcut(string text)
{
    enum parsed = () { Shortcut s; const e = Shortcut.fromText(text, s); return Parsed(s, e); }();
    static assert(parsed.error is null, "shortcut!\"" ~ text ~ "\": " ~ parsed.error);
    enum Shortcut shortcut = parsed.value;
}

/// A shortcut written wrong, read at run time by Shortcut.parse.
class ShortcutException : Exception
{
    this(string msg, string file = __FILE__, size_t line = __LINE__) pure nothrow @safe
    {
        super(msg, file, line);
    }
}

/*
    The shortcuts for what nearly every app does, as the platform has them: Qt's
    QKeySequence::StandardKey. Most are the same everywhere, Shortcut and a letter; where they
    aren't -- Redo is Ctrl+Shift+Z on Linux and macOS, Ctrl+Y on Windows -- each platform has its own.

        new Action("Undo", StandardShortcut.undo, &undo)
*/
struct StandardShortcut
{
    @disable this(); // a namespace

    enum Shortcut new_ = Shortcut(KeyCode.n, Modifier.shortcut);
    enum Shortcut open = Shortcut(KeyCode.o, Modifier.shortcut);
    enum Shortcut save = Shortcut(KeyCode.s, Modifier.shortcut);
    enum Shortcut saveAs = Shortcut(KeyCode.s, Modifier.shortcut | Modifier.shift);
    enum Shortcut close = Shortcut(KeyCode.w, Modifier.shortcut);
    enum Shortcut quit = Shortcut(KeyCode.q, Modifier.shortcut);
    enum Shortcut print = Shortcut(KeyCode.p, Modifier.shortcut);
    enum Shortcut undo = Shortcut(KeyCode.z, Modifier.shortcut);
    version (Windows)
        enum Shortcut redo = Shortcut(KeyCode.y, Modifier.shortcut);
    else
        enum Shortcut redo = Shortcut(KeyCode.z, Modifier.shortcut | Modifier.shift);
    enum Shortcut cut = Shortcut(KeyCode.x, Modifier.shortcut);
    enum Shortcut copy = Shortcut(KeyCode.c, Modifier.shortcut);
    enum Shortcut paste = Shortcut(KeyCode.v, Modifier.shortcut);
    enum Shortcut selectAll = Shortcut(KeyCode.a, Modifier.shortcut);
    enum Shortcut delete_ = Shortcut(KeyCode.delete_, Modifier.none);
    enum Shortcut find = Shortcut(KeyCode.f, Modifier.shortcut);
    version (OSX)
    {
        enum Shortcut findNext = Shortcut(KeyCode.g, Modifier.shortcut);
        enum Shortcut findPrevious = Shortcut(KeyCode.g, Modifier.shortcut | Modifier.shift);
        enum Shortcut replace = Shortcut(KeyCode.f, Modifier.shortcut | Modifier.alt);
        enum Shortcut preferences = Shortcut(cast(KeyCode) ',', Modifier.shortcut);
        enum Shortcut fullScreen = Shortcut(KeyCode.f, Modifier.shortcut | Modifier.control);
    }
    else
    {
        enum Shortcut findNext = Shortcut(KeyCode.f3, Modifier.none);
        enum Shortcut findPrevious = Shortcut(KeyCode.f3, Modifier.shift);
        enum Shortcut replace = Shortcut(KeyCode.h, Modifier.shortcut);
        enum Shortcut preferences = Shortcut(cast(KeyCode) ',', Modifier.shortcut);
        enum Shortcut fullScreen = Shortcut(KeyCode.f11, Modifier.none);
    }
    enum Shortcut zoomIn = Shortcut(cast(KeyCode) '=', Modifier.shortcut);
    enum Shortcut zoomOut = Shortcut(cast(KeyCode) '-', Modifier.shortcut);
    enum Shortcut zoomReset = Shortcut(KeyCode.digit0, Modifier.shortcut);
    enum Shortcut refresh = Shortcut(KeyCode.f5, Modifier.none);
    enum Shortcut help = Shortcut(KeyCode.f1, Modifier.none);
}

private:

struct Parsed
{
    Shortcut value;
    string error;
}

version (OSX)
    enum Modifier primary = Modifier.meta;
else
    enum Modifier primary = Modifier.control;

// The key `name` names, as a shortcut writes it; null, or what's wrong with it
string keyNamed(string name, out KeyCode key) pure @safe
{
    import std.ascii : isPrintable, toLower;
    if (!name.length)
        return "has no key after its modifiers";
    if (name.length == 1)
    {
        if (!isPrintable(name[0]) || name[0] == ' ')
            return "isn't a key";
        key = cast(KeyCode) toLower(name[0]); // a key's code is its unshifted character
        return null;
    }
    char[] l = name.dup;
    foreach (ref c; l)
        c = toLower(c);
    const lower = l.idup;
    if (lower[0] == 'f' && lower.length <= 3)
    {
        uint n;
        foreach (c; lower[1 .. $])
        {
            if (c < '0' || c > '9')
                return "isn't a key";
            n = n * 10 + (c - '0');
        }
        if (n < 1 || n > 12)
            return "isn't a key: function keys are F1 to F12";
        key = cast(KeyCode)(KeyCode.f1 + n - 1);
        return null;
    }
    switch (lower)
    {
        case "delete", "del": key = KeyCode.delete_; return null;
        case "insert", "ins": key = KeyCode.insert; return null;
        case "home": key = KeyCode.home; return null;
        case "end": key = KeyCode.end; return null;
        case "pageup", "pgup": key = KeyCode.pageUp; return null;
        case "pagedown", "pgdn": key = KeyCode.pageDown; return null;
        case "escape", "esc": key = KeyCode.escape; return null;
        case "enter", "return": key = KeyCode.enter; return null;
        case "space": key = KeyCode.space; return null;
        case "tab": key = KeyCode.tab; return null;
        case "backspace": key = KeyCode.backspace; return null;
        case "up": key = KeyCode.up; return null;
        case "down": key = KeyCode.down; return null;
        case "left": key = KeyCode.left; return null;
        case "right": key = KeyCode.right; return null;
        default:
            return "isn't a key: a character, F1 to F12, or Delete, Insert, Home, End, PageUp, PageDown, "
                 ~ "Escape, Enter, Space, Tab, Backspace, Up, Down, Left or Right";
    }
}

// A key as a menu shows it
string keyName(KeyCode key) pure @safe
{
    import std.ascii : toUpper;
    if (key >= KeyCode.f1 && key <= KeyCode.f12)
    {
        const n = key - KeyCode.f1 + 1;
        return n < 10 ? "F" ~ cast(char)('0' + n) : "F1" ~ cast(char)('0' + n - 10);
    }
    switch (key)
    {
        case KeyCode.delete_: return "Delete";
        case KeyCode.insert: return "Insert";
        case KeyCode.home: return "Home";
        case KeyCode.end: return "End";
        case KeyCode.pageUp: return "Page Up";
        case KeyCode.pageDown: return "Page Down";
        case KeyCode.escape: return "Escape";
        case KeyCode.enter, KeyCode.numpadEnter: return "Enter";
        case KeyCode.space: return "Space";
        case KeyCode.tab: return "Tab";
        case KeyCode.backspace: return "Backspace";
        case KeyCode.up: return "Up";
        case KeyCode.down: return "Down";
        case KeyCode.left: return "Left";
        case KeyCode.right: return "Right";
        default:
            return key < 0x80 ? [toUpper(cast(char) key)] : "?";
    }
}

unittest
{
    import mayfair.widgets.input : KeyEventType;

    // Written, and typed: the same
    static assert(shortcut!"Ctrl+S" == Shortcut(KeyCode.s, Modifier.control));
    static assert(shortcut!"shift+control+z" == Shortcut(KeyCode.z, Modifier.control | Modifier.shift));
    static assert(shortcut!"Shortcut+S" == StandardShortcut.save);
    static assert(shortcut!"Ctrl++".key == cast(KeyCode) '+');
    static assert(shortcut!"F5" == StandardShortcut.refresh);
    static assert(shortcut!"Del".key == KeyCode.delete_);

    // Mistakes are compile errors, saying what's wrong
    static assert(!__traits(compiles, shortcut!"Crtl+S"));
    static assert(!__traits(compiles, shortcut!"Ctrl+Sv"));
    static assert(!__traits(compiles, shortcut!"F15"));
    static assert(!__traits(compiles, shortcut!"Ctrl+Ctrl+S"));
    static assert(!__traits(compiles, shortcut!""));
    Shortcut s;
    assert(Shortcut.fromText("Crtl+S", s) == "\"Crtl\" in \"Crtl+S\" isn't a modifier: Ctrl, Shift, Alt, Super or Shortcut");

    // At run time, a mistake throws
    version (Windows) {} else version (OSX) {} else
        assert(Shortcut.parse("Ctrl+Shift+Z") == StandardShortcut.redo, "the same keys, here, as Shortcut+Shift+Z");
    version (OSX) {} else
        assert(shortcut!"Ctrl+S" == StandardShortcut.save);
    bool threw;
    try
        Shortcut.parse("Hyper+X");
    catch (ShortcutException)
        threw = true;
    assert(threw);

    // Matching: the key, and just its modifiers
    KeyEvent e;
    e.type = KeyEventType.pressed;
    e.code = KeyCode.s;
    version (OSX) e.meta = true; else e.control = true;
    assert(StandardShortcut.save.matches(e), "Shortcut is the platform's main modifier");
    assert(!StandardShortcut.saveAs.matches(e));
    e.shift = true;
    assert(StandardShortcut.saveAs.matches(e) && !StandardShortcut.save.matches(e));
    e = KeyEvent.init;
    e.code = KeyCode.numpadEnter;
    assert(shortcut!"Enter".matches(e), "either Enter");
    assert(!Shortcut.init.matches(e) && !Shortcut.init);

    // Shown the platform's way
    version (OSX) {} else
    {
        assert(shortcut!"Shortcut+Shift+S".toString == "Ctrl+Shift+S");
        assert(shortcut!"Alt+F4".toString == "Alt+F4");
        assert(shortcut!"Ctrl+.".toString == "Ctrl+.");
        assert(StandardShortcut.zoomOut.toString == "Ctrl+-");
        assert(shortcut!"F12".toString == "F12" && shortcut!"PageDown".toString == "Page Down");
    }
    assert(Shortcut.init.toString is null);
}
