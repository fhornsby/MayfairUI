module mayfair.widgets.input;

import mayfair.widgets.widget;
import mayfair.clipboard : ClipboardContent, DataFormat;
import mayfair.images.image : Image;

/// What happened to the mouse. JavaFX's MouseEvent types.
enum MouseEventType
{
    pressed,  /// A button went down
    released, /// A button came up. Goes to the widget it went down on, wherever the pointer is now.
    clicked,  /// A button went down and came up again. Goes to the deepest widget under both.
    entered,  /// The pointer moved onto a widget. Doesn't bubble: each widget it's now over hears it.
    exited,   /// The pointer moved off a widget. Doesn't bubble either.
    moved,    /// The pointer moved with no button down
    dragged,  /// The pointer moved with a button down. Goes to the widget it went down on.
    /// The pointer's moved far enough with the primary button down for it to be a drag: the
    /// moment to start a drag and drop, with Widget.startDragAndDrop. JavaFX's DRAG_DETECTED.
    /// Goes to the widget it went down on, and bubbles; once per press.
    dragDetected,
}

/// JavaFX's MouseButton.
enum MouseButton { none, primary, middle, secondary, back, forward }

/*
    One thing the mouse did, on its way through the widgets it concerns.

    Most events bubble: the widget under the pointer hears first, then its parent, and so on up
    to the root, until one of them consumes it. That's JavaFX's order, and it's what lets a click
    on a button's label count as a click on the button.
*/
struct MouseEvent
{
    MouseEventType type;
    MouseButton button;   /// The button that changed, for pressed, released and clicked
    int clickCount;       /// 1 for a single click, 2 for the second press of a double click, ...
    float sceneX = 0, sceneY = 0; /// Where the pointer is, in points from the window's top left
    float x = 0, y = 0;   /// The same, from the top left of the widget hearing the event
    Widget target;        /// The widget the event is about, which it bubbles up from
    bool shift, control, alt, meta; /// The modifier keys held down at the time
    bool consumed;

    /// Stops the event going any further up the tree.
    void consume() nothrow @nogc { consumed = true; }
}

/// What a widget calls when it hears about a mouse event.
alias MouseHandler = void delegate(ref MouseEvent event);

/*
    The wheel turned, or fingers moved on a touchpad: JavaFX's ScrollEvent. It goes to the
    widget under the pointer and bubbles up from there, like a mouse event, so the nearest thing
    that scrolls -- a ScrollPane, say -- takes it, and one inside another scrolls first.

    The deltas are in points, and say which way the content should move: deltaY is positive when
    the wheel turns away from the user, which scrolls up and brings the top into view, as in
    JavaFX. A notch of a wheel is Theme.scroll_step points, JavaFX's 40. A touchpad follows the
    fingers, and the desktop's natural scrolling setting is already applied to both.

    Which of the two it was matters to how it's shown: a wheel's notch is eased into, and a
    touchpad's movement carries on after the fingers lift (see ScrollPane) -- if `glides` says it
    should: not where the system does that itself, as macOS and Windows do with more scroll
    events, nor for a TrackPoint. Where the window system says when the fingers lift, as Wayland's
    compositors do, `liftSaid` is set, and an event with `fingersLifted` and no movement comes when
    they have; elsewhere a moment with no movement is taken to mean they have. `time` is when it
    happened, in seconds on a clock of its own, for working out how fast the fingers were going.
*/
struct ScrollEvent
{
    float deltaX = 0, deltaY = 0; /// How far, in points: see above
    float sceneX = 0, sceneY = 0; /// Where the pointer is, in points from the window's top left
    float x = 0, y = 0;           /// The same, from the top left of the widget hearing the event
    Widget target;                /// The widget under the pointer, which it bubbles up from
    ScrollDevice device;          /// What it came from
    bool glides = true;           /// A touchpad's: whether it carries on after the fingers lift
    bool liftSaid;                /// A touchpad's: whether an event with fingersLifted will say they have
    bool fingersLifted;           /// The fingers lifted: no movement, the moment to glide
    double time = 0;              /// When, in seconds: only the differences between events mean anything
    bool shift, control, alt, meta;
    bool consumed;

    void consume() nothrow @nogc { consumed = true; }
}

/*
    Fingers on a touchpad pinching or swiping, as the window system says: on Wayland, where the
    compositor has pointer gestures, which every current one does. A pinch is two fingers or more
    moving apart or together, to zoom; a swipe, three or more moving together (two fingers moving
    together are a scroll). Each goes began, then changed as they move, then ended -- or cancelled,
    if the compositor took the gesture for itself. They go to the widget under the pointer as it
    began, and bubble up from it, as long as the gesture lasts.
*/
struct GestureEvent
{
    GestureType type;
    GesturePhase phase;
    uint fingers;
    float scale = 1;              /// A pinch's: how far apart the fingers are, against how far they began
    float deltaX = 0, deltaY = 0; /// How far the fingers' middle moved since the last event, in points
    float sceneX = 0, sceneY = 0; /// Where the pointer is, in points from the window's top left
    float x = 0, y = 0;           /// The same, from the top left of the widget hearing the event
    Widget target;                /// The widget under the pointer as it began, which it bubbles up from
    bool cancelled;               /// An ended one's: the compositor took it, so it's undone, not done
    double time = 0;              /// When, in seconds: only the differences between events mean anything
    bool shift, control, alt, meta;
    bool consumed;

    void consume() nothrow @nogc { consumed = true; }
}

/// What a gesture is. See GestureEvent.
enum GestureType
{
    pinch,
    swipe,
}

/// How far into a gesture an event is.
enum GesturePhase
{
    began,
    changed,
    ended,
}

/// What a widget calls when it hears about a gesture.
alias GestureHandler = void delegate(ref GestureEvent event);

/// What a scroll came from.
enum ScrollDevice
{
    wheel,    /// A mouse wheel, in notches
    touchpad, /// Fingers on a touchpad, following them
}

/// What a widget calls when it hears about a scroll.
alias ScrollHandler = void delegate(ref ScrollEvent event);

/// What a drag and drop is doing over a widget. JavaFX's DragEvent types.
enum DragEventType
{
    entered,  /// A drag came over a widget. Doesn't bubble: each widget it's now over hears it.
    exited,   /// A drag left a widget, or was dropped or abandoned. Doesn't bubble either.
    over,     /// A drag is over a widget, which says whether it'd take a drop with acceptTransferModes()
    dropped,  /// It was dropped on a widget that accepted it: the dragboard has what was dragged
    /// To the widget a drag started from, once it's over: transferMode says what the drop did
    /// -- move, say, and it's to take away what it dragged -- or none, if nothing took it.
    done,
}

/// What a drop would do with what's dragged. JavaFX's TransferMode.
enum TransferMode
{
    none,
    copy, /// Take a copy, leaving the original where it was: what a drop from another app does
    move, /// Take it, and it goes from where it was
    link, /// Refer to it where it is
}

/*
    What's being dragged: JavaFX's Dragboard. What the clipboard can hold -- text, HTML, files, a
    picture, an app's own format, several at once (see ClipboardContent) -- and how it's shown
    while it's dragged.

    A drag that starts in the app is given its content where it starts (see
    Widget.startDragAndDrop), so the widgets it goes over know what it is, and can accept it or
    not by that. One dragged in from another app -- a file off the desktop -- is only known once
    it's dropped: until then the dragboard is empty, and a widget decides whether to accept it by
    where it is, rather than what it is. (SDL, which Mayfair hears those through, only says what's
    dragged when it's dropped.) Text dropped from another app has its lines joined with \n; SDL
    leaves out any empty lines.
*/
final class Dragboard
{
    /// What's dragged, in every format it's there as.
    const(ClipboardContent) content() const nothrow @nogc { return _content; }

    /// Sets what's dragged, as the drag starts: in as many formats as suit it.
    void setContent(ClipboardContent content) nothrow @nogc { _content = content ? content : _content; }

    /// Whether it's there as `format`, and its bytes as that: see ClipboardContent.
    bool has(DataFormat format) const nothrow { return _content.has(format); }
    const(ubyte)[] get(DataFormat format) const nothrow { return _content.get(format); } /// ditto

    /// What's dragged as files, text, HTML or a picture: see ClipboardContent.
    string[] files() const { return _content.files; }
    bool hasFiles() const { return _content.hasFiles; }          /// ditto
    string text() const { return _content.text; }                /// ditto
    bool hasText() const { return _content.hasText; }            /// ditto
    string html() const { return _content.html; }                /// ditto
    Image image() const { return _content.image; }               /// ditto
    bool hasImage() const { return _content.hasImage; }          /// ditto

    /// What the drag's source lets a drop do with it: copy it, move it, link to it.
    const(TransferMode)[] transferModes() const nothrow @nogc { return _modes; }

    /*
        What follows the pointer while it's dragged: a picture of it, with the pointer `x`, `y`
        points into it -- where it was pressed, for something picked up -- or any widget, such as
        a label with what's dragged. Nothing, by default.
    */
    void setDragView(Image image, float x = 0, float y = 0)
    {
        import mayfair.widgets.imageview : ImageView;
        setDragView(image ? new ImageView(image) : null, x, y);
    }

    /// ditto
    void setDragView(Widget view, float x = 0, float y = 0) nothrow @nogc
    {
        _view = view;
        _viewX = x;
        _viewY = y;
    }

package(mayfair):
    ClipboardContent _content;
    TransferMode[] _modes = [TransferMode.copy, TransferMode.move, TransferMode.link];
    Widget _view;
    float _viewX = 0, _viewY = 0;
    string[] _dropFiles;  // dropped from another app, a file at a time
    string _dropText;

    this() { _content = new ClipboardContent; }

    // From another app: a file, or some text, more of what was dropped
    void dropFile(string path)
    {
        _dropFiles ~= path;
        _content.putFiles(_dropFiles);
    }

    void dropText(string text)
    {
        _dropText = _dropText is null ? text : _dropText ~ "\n" ~ text;
        _content.putText(_dropText);
    }
}

/*
    A drag and drop, as it comes over the widgets: JavaFX's DragEvent. Something dragged in from
    another app -- files off the desktop, text from an editor -- comes over a widget (entered),
    moves over it (over), and is dropped on it (dropped), or leaves it (exited).

        dropZone.onDragOver((ref DragEvent e) {
            e.acceptTransferModes(TransferMode.copy);   // this would take a drop here
            e.consume();
        });
        dropZone.onDragDropped((ref DragEvent e) {
            foreach (path; e.dragboard.files)
                open(path);
            e.setDropCompleted(true);
            e.consume();
        });

    over and dropped bubble, as a mouse event does: the widget under the pointer hears first, then
    its parent and so on up, until one consumes it. A drop goes only where a drag over that place
    was accepted: a widget that never accepts hears entered, over and exited, but no drop.
*/
struct DragEvent
{
    DragEventType type;
    float sceneX = 0, sceneY = 0; /// Where the pointer is, in points from the window's top left
    float x = 0, y = 0;           /// The same, from the top left of the widget hearing the event
    Widget target;                /// The widget under the pointer, which it bubbles up from
    /// The widget the drag started from, or null for one from another app. To tell a drag in
    /// the app from one from outside, and to find what was dragged: a tab, a row.
    Widget gestureSource;
    Dragboard dragboard;          /// What's dragged: see Dragboard for when it's known
    TransferMode acceptedTransferMode; /// What an over handler accepted, or none
    bool dropCompleted;           /// Whether a dropped handler said it took the drop
    bool shift, control, alt, meta; /// The modifier keys held down
    bool consumed;

    /*
        For an over handler: this widget would take a drop here, in the first of `modes` the drag
        allows (see Dragboard.transferModes). Called with both copy and move, a drag allowing
        both is moved -- unless Ctrl's held, as file managers do, and then it's copied.
    */
    void acceptTransferModes(TransferMode[] modes...) nothrow @nogc
    {
        acceptedTransferMode = TransferMode.none;
        const allowed = dragboard ? dragboard._modes : null;
        bool allows(TransferMode m)
        {
            if (!allowed.length)
                return true;
            foreach (a; allowed)
                if (a == m)
                    return true;
            return false;
        }
        bool offered(TransferMode m)
        {
            foreach (o; modes)
                if (o == m)
                    return true;
            return false;
        }
        if (control && offered(TransferMode.copy) && allows(TransferMode.copy))
        {
            acceptedTransferMode = TransferMode.copy;
            return;
        }
        foreach (m; modes)
            if (allows(m))
            {
                acceptedTransferMode = m;
                return;
            }
    }

    /// What a drop does, or did: what was accepted where it is, or, for done, what the drop did.
    TransferMode transferMode() const nothrow @nogc { return acceptedTransferMode; }

    /// Whether a drop here was accepted.
    bool isAccepted() const nothrow @nogc { return acceptedTransferMode != TransferMode.none; }

    /// For a dropped handler: whether it took what was dropped.
    void setDropCompleted(bool completed) nothrow @nogc { dropCompleted = completed; }

    /// Stops the event going any further up the tree.
    void consume() nothrow @nogc { consumed = true; }
}

/// What a widget calls when it hears about a drag and drop.
alias DragHandler = void delegate(ref DragEvent event);

/// What happened on the keyboard. JavaFX's KeyEvent types.
enum KeyEventType
{
    pressed,  /// A key went down, or auto-repeated while held
    released, /// A key came up
    typed,    /// Text was typed. Only arrives while a widget that accepts text input has focus.
}

/*
    Which key, by what it means on the user's layout rather than where it is on the keyboard:
    JavaFX's KeyCode. The values are SDL's keycodes, so a key without a name here still arrives
    with its own value, and a letter key's value is its lower-case character.
*/
enum KeyCode : uint
{
    undefined = 0x0,
    backspace = 0x8,
    tab = 0x9,
    enter = 0xd,
    escape = 0x1b,
    space = 0x20,
    delete_ = 0x7f,   // `delete` is a D keyword
    insert = 0x40000049,
    home = 0x4000004a,
    pageUp = 0x4000004b,
    end = 0x4000004d,
    pageDown = 0x4000004e,
    right = 0x4000004f,
    left = 0x40000050,
    down = 0x40000051,
    up = 0x40000052,
    numpadEnter = 0x40000058,

    digit0 = 0x30,
    digit1 = 0x31,
    digit2 = 0x32,
    digit3 = 0x33,
    digit4 = 0x34,
    digit5 = 0x35,
    digit6 = 0x36,
    digit7 = 0x37,
    digit8 = 0x38,
    digit9 = 0x39,

    a = 0x61,
    b = 0x62,
    c = 0x63,
    d = 0x64,
    e = 0x65,
    f = 0x66,
    g = 0x67,
    h = 0x68,
    i = 0x69,
    j = 0x6a,
    k = 0x6b,
    l = 0x6c,
    m = 0x6d,
    n = 0x6e,
    o = 0x6f,
    p = 0x70,
    q = 0x71,
    r = 0x72,
    s = 0x73,
    t = 0x74,
    u = 0x75,
    v = 0x76,
    w = 0x77,
    x = 0x78,
    y = 0x79,
    z = 0x7a,

    f1 = 0x4000003a,
    f2 = 0x4000003b,
    f3 = 0x4000003c,
    f4 = 0x4000003d,
    f5 = 0x4000003e,
    f6 = 0x4000003f,
    f7 = 0x40000040,
    f8 = 0x40000041,
    f9 = 0x40000042,
    f10 = 0x40000043,
    f11 = 0x40000044,
    f12 = 0x40000045,
    application = 0x40000065, /// The Menu key, between the right Windows key and Ctrl
    menu = 0x40000076,        /// A Menu key, on the keyboards that have one by that name
}

/*
    One key going down or up. It goes to the widget with focus -- or the root, if nothing has it
    -- and bubbles up from there like a mouse event. What nothing consumes, the scene has a use for:
    Tab moves focus on, and then every widget gets a chance at it as a shortcut (see
    Widget.handleShortcut), which is how Enter reaches a default button that doesn't have focus.
*/
struct KeyEvent
{
    KeyEventType type;
    KeyCode code;
    bool shift, control, alt, meta; /// The modifiers held down with it. Meta is the Windows or Command key.
    bool repeat;                    /// A key held down, sending pressed again
    string character;               /// For typed: the text, which an input method may commit a word of at once
    Widget target;
    bool consumed;

    void consume() nothrow @nogc { consumed = true; }
}

/// What a widget calls when it hears about a key event.
alias KeyHandler = void delegate(ref KeyEvent event);

/*
    An input method composing text: pinyin being typed out before it's turned into characters, or
    a dead key waiting for its letter. What's composed isn't text yet, just something to show where
    it will go; when the user commits it, it arrives as a typed KeyEvent, and this is sent again
    with nothing composed. JavaFX's InputMethodEvent.
*/
struct InputMethodEvent
{
    string composed;      /// The text being composed. Empty once it's committed or abandoned.
    int caret = -1;       /// Where in `composed` the input method's cursor is, in characters, or -1
    int selectionLength = -1; /// How many characters from the caret it has selected, or -1
    Widget target;
    bool consumed;

    void consume() nothrow @nogc { consumed = true; }
}

/// What a widget calls when an input method's composition changes.
alias InputMethodHandler = void delegate(ref InputMethodEvent event);

/// The mouse pointer's shape over a widget. JavaFX's Cursor.
enum Cursor
{
    inherit,     /// Whatever the widget it's in shows: the default for every widget
    default_,    /// The ordinary arrow. (`default` is a D keyword.)
    text,        /// The I-beam, for text that can be selected or typed into
    hand,        /// A pointing hand, for a link
    crosshair,
    wait,
    move,
    notAllowed,
    resizeHorizontal,
    resizeVertical,
}

/// A link clicked: in a LiteWebView, or a Label's styled text.
struct LinkEvent
{
    string url;       /// As the page has it: "other.html#part", "#part", "https://..."
    string location;  /// Where it leads: the file's path, or the URL itself if it's not a file
    bool consumed;

    /// Stops the link being followed.
    void consume() nothrow @nogc { consumed = true; }
}

/// What a LiteWebView or a Label calls when a link's clicked.
alias LinkHandler = void delegate(ref LinkEvent event);
