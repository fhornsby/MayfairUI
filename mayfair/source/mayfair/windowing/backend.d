module mayfair.windowing.backend;

import core.stdc.string : strcmp;
import sdl;
import mayfair.widgets.scene : Scene;
import mayfair.dragout : DragOut;

/*
    What a window needs from the desktop that SDL doesn't give it. SDL3 makes windows, reads input,
    sizes, parents and shapes them, and hit tests a title bar Mayfair draws, the same everywhere;
    Window and App do all of that through SDL, and nothing else. What's left differs by desktop,
    and goes through the two interfaces here:

      DesktopBackend  the desktop as a whole: who draws title bars, and what has to be done
                      around SDL starting and making a window for that
      WindowBackend   one window's own: whether it's tiled, moving it by a title bar of ours,
                      and blurring behind it

    Each desktop has its own pair, in a folder of its own -- mayfair.windowing.wayland, for Linux
    and the BSDs, which is the one that matters most -- and the SDL ones below are what a desktop
    gets until it has one: X11, Windows and macOS, for now. There the window manager draws title
    bars, SDL's hit test moves a window by ours, and nothing's tiled or blurred, which is all
    right everywhere and only plainer than it could be.

    Who draws a window's title bar and edges: the desktop should, and Mayfair lets it wherever it
    will. An app can ask for a TitleBar of its own anywhere, to put its own things in it, as Candle's
    apps do; then Mayfair draws the bar whatever the desktop would have done. Where the desktop
    won't draw one -- GNOME's Wayland compositor, which leaves every app to draw its own -- Mayfair
    draws a plain one.
*/
interface DesktopBackend
{
    /// A new window's own part, to be opened once SDL has made the window.
    WindowBackend newWindow() nothrow;

nothrow @nogc:
    /// Its name, for traces.
    const(char)* name();

    /// Whether the desktop draws windows' title bars and edges, where they don't ask to draw their
    /// own. Asked before SDL starts, so it's answered without SDL.
    bool decoratesWindows();

    /// Whether a window can be translucent, what's behind it blurred: if so, one asked to be is
    /// made with alpha, which can't be added once it's made.
    bool mayBlur();

    /*
        Called either side of SDL_Init, and of each SDL_CreateWindow: `ownFrame` says whether
        Mayfair's to draw that window's frame, or, for SDL_Init, the main window's. For what has
        to be in place as SDL sets up.
    */
    void beforeSdl(bool ownFrame);
    void afterSdl(bool ownFrame); /// ditto

}

/*
    One window's part of a desktop's backend. Opened once SDL has made the window and a renderer's
    started in it, closed before SDL destroys it. The loop calls it on the UI thread only.
*/
interface WindowBackend
{
    /// What takes a drag out of the window to another app, here, or null if nothing can: see
    /// mayfair.dragout.
    DragOut dragOut() nothrow;

nothrow @nogc:
    /// Starts on SDL's `window`; `ownFrame` says whether Mayfair draws its frame.
    void open(SDL_Window* window, bool ownFrame);

    /// Lets go of everything, before SDL destroys the window.
    void close();

    /// SDL's about to hide the window, as it closes.
    void hiding();

    /// Once a turn of the loop, after SDL's handled the window system's events: for whatever
    /// arrives other than through SDL.
    void dispatch();

    /// Whether SDL knows where on the screen the window is, for popups to be kept on it. Wayland's
    /// compositors don't say, and keep popups on the screen themselves.
    bool knowsPosition();

    /// Whether the window's tiled: snapped to a side, or against another window, where its
    /// frame wants to be flat as a maximised one's is.
    bool tiled();

    /*
        Where the window is, inside the margin its shadow's drawn in, while Mayfair draws its
        frame: `margin` in from each edge of SDL's window, in SDL's coordinates, and what takes
        presses `inputMargin` in. `flat` when the window fills the margin, being maximised,
        fullscreen or tiled. Told to the window system where it can be told: on Wayland, so it
        places the window by what's seen of it, and presses on the shadow go to what's under it.
    */
    void frame(int margin, int inputMargin, bool flat);

    /*
        Whether SDL's limits on the window's size are to be its inside's, without the margin round
        it while Mayfair draws its frame, rather than the whole of SDL's window. On Wayland: SDL
        gives them to the compositor as they are, which takes them as the window geometry's, and
        holds a tiled window to them -- where there's no margin, so one counting it would be kept
        that much bigger than the space it's snapped into. Elsewhere the window system sizes the
        whole window, margin and all.
    */
    bool limitsInsideMargin();

    /// How far in from the corner of SDL's window the window system measures where popups go:
    /// the margin it was last told of with frame(), where it measures from inside that.
    int popupInset();

    /*
        Whether a press on Mayfair's title bar comes to the app, and the move starts only once
        it's a drag, with beginMove(): then a double click can be told from one. If not, SDL's
        hit test hands the press to the window system, which moves the window from it.
    */
    bool movesByDrag();
    bool beginMove(); /// ditto

    /// Whether what's behind the window can be blurred, as of now: a compositor can start or stop.
    bool blurs();

    /// Blurs behind the parts of the window `scene` was last painted with backdrop-blur on, from
    /// the next frame presented. Asked only while blurs() says it can.
    void blurBehind(Scene scene);

    /*
        What the scrolling that's coming in is from, as the window system says: a wheel, fingers
        on a touchpad, or something continuous, such as a TrackPoint. SDL doesn't pass that on,
        so where the window system can't be asked it's `unknown`, and the window tells from
        SDL's amounts (see mayfair.windowing.window.scrollKind).
    */
    ScrollSource scrollSource();

    /// Whether the fingers scrolling on a touchpad have lifted since it was last asked, as the
    /// window system says: the moment a glide starts. Only where scrollSource() can say `finger`.
    bool takeFingersLifted();

    /// The oldest touchpad gesture over the window not yet taken, as the window system said: false
    /// if there's none, or the window system doesn't say. See TouchpadGesture.
    bool takeGesture(out TouchpadGesture gesture);
}

/// A touchpad's pinch or swipe, as the window system says it: see mayfair.widgets.input.GestureEvent.
struct TouchpadGesture
{
    bool swipe;          /// or a pinch
    ubyte phase;         /// 0 began, 1 changed, 2 ended (GesturePhase's)
    bool cancelled;      /// an ended one's
    uint fingers;
    float scale = 1;     /// a pinch's, against where it began
    float dx = 0, dy = 0; /// the fingers' middle's movement, in the window's coordinates
    double time = 0;     /// in seconds
}

/// What a scroll came from, as the window system says. Wayland's wl_pointer axis_source.
enum ScrollSource
{
    unknown,    /// Not said: told from the amounts
    wheel,      /// A wheel's notches, or a tilted wheel's
    finger,     /// Fingers on a touchpad, which say when they lift
    continuous, /// Continuous, but not fingers: a TrackPoint, or a button held to scroll by the mouse
}

/*
    The backend for the desktop SDL's about to start on, or, once it has, the one it did. Before,
    it's a guess from the environment, for what has to be decided before SDL starts; SDL can
    always try another driver if the first fails, so it's asked again once it's started.
*/
DesktopBackend chooseDesktop(bool sdlStarted) nothrow
{
    import mayfair.windowing.wayland : WaylandDesktop;
    import mayfair.windowing.wayland.decorations : onWayland;
    bool wayland;
    if (sdlStarted)
    {
        const driver = SDL_GetCurrentVideoDriver();
        wayland = driver && strcmp(driver, "wayland") == 0;
    }
    else
        wayland = onWayland();
    if (wayland)
        return new WaylandDesktop;
    return new SdlDesktop;
}

/// What a desktop with no backend of its own gets: SDL's, and the window manager's title bars.
final class SdlDesktop : DesktopBackend
{
    WindowBackend newWindow() nothrow { return new SdlWindow; }

nothrow @nogc:
    const(char)* name() { return "sdl"; }
    bool decoratesWindows() { return true; }
    bool mayBlur() { return false; }
    void beforeSdl(bool) {}
    void afterSdl(bool) {}
}

/// ditto
final class SdlWindow : WindowBackend
{
    // Windows' and macOS's own; X11 has none yet
    DragOut dragOut() nothrow
    {
        version (Windows)
        {
            import mayfair.windowing.windows.dragout : OleDragOut;
            if (!drags)
                drags = new OleDragOut;
        }
        else version (OSX)
        {
            import mayfair.windowing.macos.dragout : CocoaDragOut;
            if (!drags)
                drags = new CocoaDragOut;
        }
        return drags;
    }

    private DragOut drags;

nothrow @nogc:
    void open(SDL_Window*, bool) {}
    void close() {}
    void hiding() {}
    void dispatch() {}
    bool knowsPosition() { return true; }
    bool tiled() { return false; }
    void frame(int, int, bool) {}
    bool limitsInsideMargin() { return false; }
    int popupInset() { return 0; }
    bool movesByDrag() { return false; }
    bool beginMove() { return false; }
    bool blurs() { return false; }
    void blurBehind(Scene) {}
    ScrollSource scrollSource() { return ScrollSource.unknown; }
    bool takeFingersLifted() { return false; }
    bool takeGesture(out TouchpadGesture) { return false; }
}
