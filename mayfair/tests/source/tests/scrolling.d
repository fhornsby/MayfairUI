module tests.scrolling;

import std.format : format;
import core.thread : Thread;
import core.time : msecs;
import std.math : abs;
import harness;
import mayfair;

/// A list taller than its pane: the wheel and a touchpad scroll it, what's scrolled out of view
/// can't be clicked, what's scrolled into it can, and the values follow.
void wheel()
{
    ScrollPane pane;
    Column list;
    Button[] items;
    int[] clicked;
    run("scroll pane: wheel, touchpad, clipping", {
        auto root = new Column().fillWidth(false).padding(20);
        list = new Column().spacing(8);
        foreach (i; 0 .. 20)
        {
            auto b = new Button(format!"Item %d"(i));
            // Each its own copy of i: a closure in a loop shares the loop's
            b.setOnAction(((int n) => delegate() { clicked ~= n; })(i));
            items ~= b;
            list.add(b);
        }
        pane = new ScrollPane(list).fitToWidth(true).prefSize(300, 200);
        root.add(pane);
        return cast(Widget) root;
    }, (Driver d) {
        Bounds p, first;
        float yBelow;
        d.ui({
            p = pane.boundsInScene;
            first = items[0].boundsInScene;
            yBelow = items[5].boundsInScene.centreY;
            d.expect(first.minY, p.minY, "the list starts at the top of the pane");
            d.check(yBelow > p.maxY && yBelow < 480, format!"and goes on below it, in the window: %s"(yBelow));
            d.expect(list.boundsInScene.width, p.width, "fitToWidth: the list as wide as the pane");
        });

        // What's behind the list, for its text's subpixel colours, is the pane's background: the
        // list reaches far below the pane, but only what's in view of it shows
        d.ui({
            pane.setStyle("background-colour: #204060;");
        });
        d.settle();
        d.ui({
            const b = list.behind;
            d.check(b.known && b.colour == Colour(0x20, 0x40, 0x60),
                    format!"behind a long list, the pane's colour: %s %s"(b.known, b.colour));
            pane.setStyle("");
        });
        d.settle();

        // Item 5 is drawn below the pane, clipped: a click there doesn't reach it
        d.click(p.minX + 10, yBelow);
        d.ui({ d.expect(clicked.length, 0, "what's scrolled out of view can't be clicked"); });

        // A notch towards the user scrolls down by JavaFX's 40 points
        d.scroll(p.centreX, p.centreY, -1);
        d.ui({
            d.expect(items[0].boundsInScene.minY, first.minY - 40, "a notch is 40 points");
            d.check(pane.vvalue > 0, "and vvalue follows");
        });

        // A touchpad follows the fingers: SDL's 0.3125 of a notch -- 800 256ths of a pixel, over
        // ten, as Wayland and SDL give it -- is 3 points and an eighth
        float before;
        d.ui({ before = items[0].boundsInScene.minY; });
        d.scroll(p.centreX, p.centreY, -0.3125f);
        d.ui({ d.check(abs(items[0].boundsInScene.minY - (before - 3)) <= 0.5, "a touchpad scrolls by its movement"); });

        // As far as it goes, and no further
        d.scroll(p.centreX, p.centreY, -30);
        d.ui({
            d.expect(pane.vvalue, 1f, "all the way down");
            d.expect(items[19].boundsInScene.maxY, p.maxY, "the last item at the bottom");
        });

        // What's in view now can be clicked where it's seen
        d.click(items[19]);
        d.ui({ d.expect(clicked, [19], "the scrolled item clicked where it shows"); });

        d.ui({ pane.setVvalue(0); });
        d.settle();
        d.ui({ d.expect(items[0].boundsInScene.minY, p.minY, "vvalue back to 0 scrolls back to the top"); });
    });
}

/// Tab to something out of view and it's scrolled into view; Page Down pages; and scrollIntoView(),
/// which a screen reader asks for, does the same as Tab.
void keyboard()
{
    ScrollPane pane;
    Button[] items;
    run("scroll pane: focus, page down", {
        auto root = new Column().fillWidth(false).padding(20);
        auto list = new Column().spacing(8);
        foreach (i; 0 .. 20)
        {
            items ~= new Button(format!"Item %d"(i));
            list.add(items[$ - 1]);
        }
        pane = new ScrollPane(list).fitToWidth(true).prefSize(300, 200);
        root.add(pane);
        return cast(Widget) root;
    }, (Driver d) {
        Bounds p;
        d.ui({ p = pane.boundsInScene; });
        foreach (i; 0 .. 8)
            d.key(SDL_Keycode.SDLK_TAB);
        d.ui({
            d.check(items[7].focused, "Tab got to item 7");
            const b = items[7].boundsInScene;
            d.check(b.minY >= p.minY && b.maxY <= p.maxY, format!"and it was scrolled into view: %s in %s"(b, p));
            d.expect(b.maxY, p.maxY, "only as far as it took");
        });
        foreach (i; 0 .. 7)
            d.key(SDL_Keycode.SDLK_TAB, SDL_Keymod.KMOD_LSHIFT);
        d.ui({
            d.check(items[0].focused, "back to item 0");
            d.expect(items[0].boundsInScene.minY, p.minY, "scrolled back up to it");
        });

        float before;
        d.ui({ before = pane.vvalue; });
        d.key(SDL_Keycode.SDLK_PAGEDOWN);
        d.ui({ d.check(pane.vvalue > before, "Page Down, from a button in it, pages down"); });

        d.ui({ items[15].scrollIntoView(); }); // what a screen reader's scroll into view does
        d.settle();
        d.ui({
            const b = items[15].boundsInScene;
            d.check(b.minY >= p.minY && b.maxY <= p.maxY, "scrolled into view on request");
        });
    });
}

/// The overlay bars: a drag on the thumb scrolls, pressing beside it jumps there, and sideways
/// scrolling works on content wider than the pane.
void bars()
{
    ScrollPane pane;
    Widget wide;
    run("scroll pane: bars and sideways", {
        auto root = new Column().fillWidth(false).padding(20);
        wide = new Widget().prefSize(900, 1000);
        pane = new ScrollPane(wide).prefSize(300, 200);
        root.add(pane);
        return cast(Widget) root;
    }, (Driver d) {
        Bounds p;
        d.ui({ p = pane.boundsInScene; });

        // The bars come up when the pointer moves over the pane; then the right edge is the bar's
        d.move(p.centreX, p.centreY);
        d.move(p.centreX + 1, p.centreY);
        const x = p.maxX - 4;
        d.press(x, p.minY + 10);
        d.move(x, p.maxY + 100); // past the end: as far as it goes
        d.release(x, p.maxY + 100);
        d.ui({ d.expect(pane.vvalue, 1f, "dragging the thumb to the bottom"); });

        // Pressing on the bar away from the thumb jumps the thumb's middle to there
        d.move(p.centreX, p.centreY);
        d.press(x, p.centreY);
        d.release(x, p.centreY);
        d.ui({ d.check(abs(pane.vvalue - 0.5) < 0.1, format!"pressing mid-bar jumps to the middle: %s"(pane.vvalue)); });

        // Sideways, and a press on the bar isn't a press on the content
        d.scroll(p.centreX, p.centreY, 0, 1);
        d.ui({
            d.check(pane.hvalue > 0, "scrolling sideways");
            d.expect(wide.boundsInScene.minX, p.minX - 40, "by a notch");
        });
    });
}

/// Smooth scrolling and momentum: a wheel's notch eased into, notches adding up, a touchpad
/// gliding on after the fingers lift and slowing to a stop, and a press catching a glide.
void momentum()
{
    ScrollPane pane;
    Column list;
    run("scroll pane: smooth and momentum", {
        list = new Column();
        foreach (i; 0 .. 200)
            list.add(new Button(format!"Item %d"(i)).maxWidth(float.infinity));
        pane = new ScrollPane(list).fitToWidth(true).prefSize(300, 300);
        return cast(Widget) new Column().padding(20).fillWidth(false).add(pane);
    }, (Driver d) {
        Bounds p;
        float scrolled() { return pane.vvalue * (list.boundsInScene.height - p.height); }
        d.ui({ p = pane.boundsInScene; });

        // A notch: on its way shortly after, there once it's settled
        d.wheel(p.centreX, p.centreY, -1);
        d.ui({});
        float partWay;
        d.ui({ partWay = scrolled; });
        d.check(partWay > 0 && partWay < 39.5f, format!"eased into, not jumped: %s of 40"(partWay));
        Thread.sleep(400.msecs);
        d.ui({ d.check(abs(scrolled - 40) < 0.5f, format!"and there in the end: %s"(scrolled)); });

        // Notches in quick succession add up to where it's heading
        foreach (i; 0 .. 3)
            d.wheel(p.centreX, p.centreY, -1);
        Thread.sleep(400.msecs);
        d.ui({ d.check(abs(scrolled - 160) < 0.5f, format!"three more notches: 160, got %s"(scrolled)); });

        // A swipe: 6 movements of 13 points, 16 ms apart, then lifted (not on a wheel's 120ths)
        float lifted;
        d.ui({ pane.setVvalue(0); });
        d.settle();
        d.swipe(p.centreX, p.centreY, -1.3125f, 6);
        d.ui({ lifted = scrolled; });
        Thread.sleep(600.msecs);
        float glided;
        d.ui({ glided = scrolled; });
        d.check(glided > lifted + 40, format!"it glides on after the fingers lift: %s, then %s"(lifted, glided));
        Thread.sleep(1500.msecs);
        float rest, later;
        d.ui({ rest = scrolled; });
        Thread.sleep(200.msecs);
        d.ui({ later = scrolled; });
        d.check(abs(later - rest) < 0.5f, format!"and comes to a stop: %s, then %s"(rest, later));

        // A press catches a glide on its way
        d.ui({ pane.setVvalue(0); });
        d.settle();
        d.swipe(p.centreX, p.centreY, -1.3125f, 6);
        Thread.sleep(100.msecs);
        d.press(p.maxX - 30, p.centreY);
        d.release(p.maxX - 30, p.centreY);
        float caught, after;
        d.ui({ caught = scrolled; });
        Thread.sleep(300.msecs);
        d.ui({ after = scrolled; });
        d.check(abs(after - caught) < 0.5f, format!"a press stops it where it is: %s, then %s"(caught, after));

        // Where the compositor says when the fingers lift, as Wayland's do: a pause isn't a lift,
        // the lift itself starts the glide, and fingers that rested before lifting don't glide
        import core.time : MonoTime;
        double now() { return (MonoTime.currTime - MonoTime.zero).total!"usecs" / 1e6; }
        void stroke()
        {
            foreach (i; 0 .. 6)
            {
                d.ui({ pane.scene.scrolled(p.centreX, p.centreY, 0, -13, ScrollDevice.touchpad, now(), true, true); });
                Thread.sleep(16.msecs);
            }
        }
        d.ui({ pane.setVvalue(0); });
        d.settle();
        stroke();
        float paused, stillPaused;
        d.ui({ paused = scrolled; });
        Thread.sleep(300.msecs); // fingers resting: no glide, as the lift's said
        d.ui({ stillPaused = scrolled; });
        d.check(abs(stillPaused - paused) < 0.5f, format!"resting, not lifted: no glide: %s, then %s"(paused, stillPaused));
        d.ui({ pane.scene.fingersLifted(now()); });
        Thread.sleep(100.msecs);
        float afterRest;
        d.ui({ afterRest = scrolled; });
        d.check(abs(afterRest - paused) < 0.5f, format!"lifted after resting: no glide: %s, then %s"(paused, afterRest));

        stroke();
        float atLift, glidedAfterLift;
        d.ui({ atLift = scrolled; pane.scene.fingersLifted(now()); });
        Thread.sleep(400.msecs);
        d.ui({ glidedAfterLift = scrolled; });
        d.check(glidedAfterLift > atLift + 40, format!"lifted while moving: it glides: %s, then %s"(atLift, glidedAfterLift));
        Thread.sleep(1500.msecs); // to a stop

        // A high-resolution wheel, spun: 120ths of a notch, not whole eighths (KDE's scroll speed
        // at 70% makes a notch 84). It's a wheel: 40 points a notch, and it stops when it does
        d.ui({ pane.setVvalue(0); });
        d.settle();
        d.swipe(p.centreX, p.centreY, -0.7f, 6);
        Thread.sleep(250.msecs);
        float spun, still;
        d.ui({ spun = scrolled; });
        d.check(abs(spun - 6 * 0.7f * 40) < 0.5f, format!"a high-resolution wheel: 40 points a notch, %s of 168"(spun));
        Thread.sleep(500.msecs);
        d.ui({ still = scrolled; });
        d.check(abs(still - spun) < 0.5f, format!"and no further once it's stopped: %s, then %s"(spun, still));
    });
}

/// A scroll pane put away, in a window that's otherwise still: it isn't drawn again and again for
/// nothing. One that's never been laid out has no size -- NaN, to Yoga -- which is never equal to
/// the size it had, and asking to be painted for that each time it was painted kept the window
/// drawing as fast as it could, forever.
void hiddenAndStill()
{
    PaintPasses passes;
    run("scroll pane: hidden, and still", {
        passes = new PaintPasses();
        // As a sidebar put away has one: in a split pane, which lays out only the panes shown
        auto pane = new ScrollPane(new Label("Out of sight"));
        auto side = new Column();
        side.add(pane);
        side.setVisible(false);
        auto split = new SplitPane().prefSize(400, 200);
        split.add(new Column().add(passes)).add(side);
        return cast(Widget) new Column().padding(20).add(split);
    }, (Driver d) {
        d.settle();
        int before, after;
        d.ui({ before = passes.count; });
        Thread.sleep(400.msecs);
        d.ui({ after = passes.count; });
        d.check(after - before <= 2, format!"painted %s times in 400 ms of doing nothing"(after - before));
    });
}

/*
    A widget in a pane put away isn't drawn again each time something else is: with no size, NaN, it
    was taken to have moved on every pass, which a caret blinking elsewhere made 60 widgets' worth
    of drawing, twice a second.
*/
void hiddenNotDrawnAgain()
{
    Draws hidden;
    Label shown;
    run("hidden pane: not drawn again with what's shown", {
        hidden = new Draws();
        shown = new Label("Shown");
        auto side = new Column();
        side.add(hidden);
        side.setVisible(false);
        auto split = new SplitPane().prefSize(400, 200);
        split.add(new Column().add(shown)).add(side);
        return cast(Widget) new Column().padding(20).add(split);
    }, (Driver d) {
        d.settle();
        int before, after;
        d.ui({ before = hidden.count; });
        foreach (i; 0 .. 5)
        {
            d.ui({ shown.setText(i % 2 ? "Shown" : "Shown again"); });
            d.settle();
        }
        d.ui({ after = hidden.count; });
        d.check(after == before, format!"drawn %s times more, as five changes to what's beside it were"(after - before));
    });
}

// Counts the times it's drawn
private final class Draws : Widget
{
    int count;

    this() { setPrefWidth(10); setPrefHeight(10); }

protected:
    override void paint(float x, float y, float w, float h) nothrow @nogc { count++; }
}

// Counts the paint passes: laidOut() is called on each, for every widget that's shown
private final class PaintPasses : Widget
{
    int count;

    this() { setPrefWidth(10); setPrefHeight(10); }

protected:
    override void laidOut(float x, float y, float w, float h) nothrow @nogc { count++; }
}

/// A touchpad's pinch and swipe, as the window system says them: to what was under the pointer as
/// each began, bubbling up from it, for as long as it lasts -- wherever the pointer goes meanwhile.
void gestures()
{
    Label inner, other;
    Column outer;
    GestureEvent[] heard;
    Widget[] targets;
    bool innerConsumes;
    run("gestures: pinch and swipe", {
        auto root = new Column().padding(20).spacing(10);
        outer = new Column().spacing(10);
        inner = new Label("Pinch me").prefSize(200, 80);
        other = new Label("Not me").prefSize(200, 80);
        outer.add(inner).add(other);
        outer.setOnGesture((ref GestureEvent e) { heard ~= e; targets ~= e.target; });
        inner.setOnGesture((ref GestureEvent e) { if (innerConsumes) e.consume(); });
        root.add(outer);
        return cast(Widget) root;
    }, (Driver d) {
        Bounds a, b;
        d.ui({ a = inner.boundsInScene; b = other.boundsInScene; });
        d.move(a.centreX, a.centreY);
        d.settle();
        d.ui({
            auto s = inner.scene;
            s.gestured(GestureType.pinch, GesturePhase.began, 2, 1, 0, 0);
            s.gestured(GestureType.pinch, GesturePhase.changed, 2, 1.5f, 3, -2);
        });
        d.move(b.centreX, b.centreY); // the pointer moves off it, mid-pinch
        d.settle();
        d.ui({
            inner.scene.gestured(GestureType.pinch, GesturePhase.ended, 2, 1.5f, 0, 0);
            d.expect(heard.length, 3, "a pinch's three events bubble up to the column");
            d.check(targets.length == 3 && targets[0] is inner && targets[2] is inner,
                    "each for what was under the pointer as it began, though it's moved off since");
            d.check(heard[1].scale == 1.5f && heard[1].deltaX == 3 && heard[1].deltaY == -2 && heard[1].fingers == 2,
                    format!"with how far apart the fingers are, and how they moved: %s %s,%s"(heard[1].scale,
                                                                                         heard[1].deltaX, heard[1].deltaY));
            d.check(heard[2].phase == GesturePhase.ended && !heard[2].cancelled, "then it ends");
            d.check(heard[1].x == heard[1].sceneX - outer.boundsInScene.minX, "x is from the hearer's left");

            // A swipe over the other, which the compositor takes for itself
            heard = null;
            targets = null;
            auto s = inner.scene;
            s.gestured(GestureType.swipe, GesturePhase.began, 3, 1, 0, 0);
            s.gestured(GestureType.swipe, GesturePhase.ended, 3, 1, 0, 0, true);
            d.check(heard.length == 2 && targets[0] is other && heard[0].type == GestureType.swipe && heard[1].cancelled,
                    "a swipe goes to what's under the pointer now, and can be cancelled");

            // Consumed below, it goes no further
            heard = null;
            innerConsumes = true;
        });
        d.move(a.centreX, a.centreY);
        d.settle();
        d.ui({
            auto s = inner.scene;
            s.gestured(GestureType.pinch, GesturePhase.began, 2, 1, 0, 0);
            s.gestured(GestureType.pinch, GesturePhase.ended, 2, 1, 0, 0);
            d.expect(heard.length, 0, "consumed by what it's over, the column doesn't hear it");
        });
    });
}
