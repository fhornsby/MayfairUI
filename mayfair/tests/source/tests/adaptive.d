module tests.adaptive;

import std.format : format;
import harness;
import mayfair;
import sdl;

// Resizes the main window to `w` x `h` and waits for the scene to have heard: SDL_SetWindowSize
// is only a request on X11, and the size comes in an event a little later
void resizeTo(Driver d, int w, int h)
{
    import core.thread : Thread;
    import core.time : msecs;
    float before;
    d.ui({
        before = App.current.window.scene.width;
        SDL_SetWindowSize(App.current.window.nativeWindow, w, h);
    });
    foreach (_; 0 .. 40)
    {
        d.settle();
        bool moved;
        d.ui({ moved = App.current.window.scene.width != before; });
        if (moved)
            break;
        Thread.sleep(50.msecs);
    }
    d.settle();
}

/*
    Breadcrumbs fitting the room they're given: all of them while they fit; then the first, a "…"
    and as many from the end as fit; then the "…" and the last alone. The "…" lists what it
    stands for, nearest first, and choosing one, or clicking a crumb, says which.
*/
void breadcrumbs()
{
    Row holder;
    Breadcrumbs trail;
    size_t[] chosen;
    run("breadcrumbs: fitting the room", {
        auto root = new Column().padding(20);
        holder = new Row();
        trail = new Breadcrumbs();
        trail.onSelected = (size_t i) { chosen ~= i; };
        trail.add("Home", "user-home-symbolic").add("Projects").add("Mayfair")
             .add("source").add("widgets").add("Breadcrumbs");
        holder.add(trail);
        root.add(holder);
        return cast(Widget) root;
    }, (Driver d) {
        float natural = 0;
        d.ui({
            natural = trail.boundsInScene.width;
            foreach (i; 0 .. trail.length)
                d.check(trail.crumbShown(i), format!"crumb %s shows, with room for all"(i));
            d.check(!trail.overflowButton.visible, "no \"…\" while they all fit");
        });

        // Room for some: the first, the "…", and the last few
        d.ui({ holder.setMaxWidth(natural * 0.6f); });
        d.settle();
        d.ui({
            d.check(trail.overflowButton.visible, "a \"…\", short of room");
            d.check(trail.crumbShown(0), "the first stays");
            d.check(trail.crumbShown(trail.length - 1), "the last stays");
            d.check(!trail.crumbShown(1), "the second goes into the \"…\"");
            const b = trail.boundsInScene;
            d.check(b.width <= natural * 0.6f + 1, format!"no wider than it's let be: %s of %s"(b.width, natural * 0.6f));
            foreach (i; 0 .. trail.length)
                if (trail.crumbShown(i))
                {
                    const c = trail.crumb(i).boundsInScene;
                    d.check(c.minX >= b.minX - 0.5f && c.maxX <= b.maxX + 0.5f,
                            format!"crumb %s inside the trail: %s in %s"(i, c, b));
                }
        });

        // Clicking one that shows
        d.click(trail.crumb(trail.length - 1));
        d.ui({ d.expect(chosen, [trail.length - 1], "clicking the last says so"); });

        // The "…" menu: what it stands for, nearest first
        d.click(trail.overflowButton);
        d.settle();
        string[] items;
        MenuItem nearest;
        d.ui({
            auto menu = trail.overflowButton.menu;
            d.check(menu.showing, "the \"…\" opens its menu");
            foreach (w; menu.items)
                if (auto m = cast(MenuItem) w)
                {
                    items ~= m.text;
                    if (!nearest)
                        nearest = m;
                }
        });
        d.check(items.length >= 1 && items[$ - 1] == "Projects",
                format!"it lists the hidden ones, the second last: %s"(items));
        if (nearest)
        {
            d.click(nearest);
            d.settle();
            d.ui({
                d.check(chosen.length == 2, format!"choosing one says so: %s"(chosen));
                if (chosen.length == 2)
                    d.check(!trail.crumbShown(chosen[1]) && chosen[1] > 0,
                            format!"the one chosen, %s, is one it stood for"(chosen[1]));
            });
        }

        // Hardly any room: the "…" and the last
        d.ui({ holder.setMaxWidth(10); });
        d.settle();
        d.ui({
            d.check(!trail.crumbShown(0), "the first goes too, with no room for it");
            d.check(trail.crumbShown(trail.length - 1), "the last stays, whatever");
            foreach (i; 1 .. trail.length - 1)
                d.check(!trail.crumbShown(i), format!"crumb %s in the \"…\""(i));
        });

        // And all of them again, given the room
        d.ui({ holder.setMaxWidth(float.nan); });
        d.settle();
        d.ui({
            foreach (i; 0 .. trail.length)
                d.check(trail.crumbShown(i), format!"crumb %s back, with room again"(i));
            d.check(!trail.overflowButton.visible, "and the \"…\" gone");
        });
    });
}

/*
    A title bar too narrow for what's in its middle: that's squeezed, a field down to its least,
    and what still doesn't fit cut off at the middle's edges rather than drawn over the buttons
    either side; and the window can't be made narrower than the bar's ends and the least of its
    middle.
*/
void squeezedTitleBar()
{
    Column root;
    TitleBar bar;
    Button back, menu;
    TextField field;
    run("title bar: squeezed", {
        root = new Column().padding(20);
        root.add(new Label("Content"));
        return cast(Widget) root;
    }, (Driver d) {
        d.ui({
            back = new Button("Back");
            menu = new Button("Menu");
            field = new TextField();
            field.setPrefWidth(float.nan);
            field.setMaxWidth(420);
            bar = new TitleBar("Documents").addStart(back).addEnd(menu);
            bar.setTitleWidget(field);
            root.scene.titleBar(bar);
            App.current.window.setMinSize(0, 0);
        });
        resizeTo(d, 1000, 300);
        float wide = 0;
        d.ui({ wide = field.boundsInScene.width; });
        d.check(wide >= Theme.text_field_width - 1, format!"the field its own width with room: %s"(wide));

        // Narrower than the start, the end and the field's own width
        float ends = 0;
        d.ui({ ends = back.boundsInScene.width + menu.boundsInScene.width; });
        resizeTo(d, cast(int)(ends + Theme.text_field_width / 2 + 120), 300);
        d.ui({
            const f = field.boundsInScene;
            d.check(f.width < wide, format!"the field squeezed: %s from %s"(f.width, wide));
            d.check(f.width >= Theme.text_field_min_width - 0.5f, format!"but no narrower than its least: %s"(f.width));
            d.check(f.minX >= back.boundsInScene.maxX, format!"clear of the start: %s after %s"(f.minX, back.boundsInScene.maxX));
            d.check(f.maxX <= menu.boundsInScene.minX, format!"clear of the end: %s before %s"(f.maxX, menu.boundsInScene.minX));
            int mw, mh, w, h;
            auto win = App.current.window.nativeWindow;
            SDL_GetWindowMinimumSize(win, &mw, &mh);
            SDL_GetWindowSize(win, &w, &h);
            d.check(mw >= bar.leastWidth, format!"the window kept as wide as the bar can go: %s, for %s"(mw, bar.leastWidth));
            d.check(bar.leastWidth >= back.boundsInScene.width + menu.boundsInScene.width + Theme.text_field_min_width,
                    format!"which is the ends and the field at its least: %s"(bar.leastWidth));
        });
    });
}

/*
    @media (max-width) and (min-width): rules that apply only while the window's that wide, coming
    and going as it's resized; and Scene.width, which code can watch, following it.
*/
void mediaWidth()
{
    Column root;
    Label probe;
    float[] widths;
    run("styling: by the window's width", {
        root = new Column().padding(20);
        probe = new Label("Probe");
        probe.styleClass.add("probe");
        root.add(probe);
        return cast(Widget) root;
    }, (Driver d) {
        d.ui({
            root.scene.stylesheets.add(Stylesheet.parse(`
                .probe { padding: 1; }
                @media (max-width: 600px) { .probe { padding: 7; } }
                @media (min-width: 601) and (max-width: 900) { .probe { padding: 3; } }
            `));
            root.scene.widthProperty.addListener((float was, float now) { widths ~= now; });
            App.current.window.setMinSize(0, 0);
        });
        resizeTo(d, 1000, 400);
        void expectAt(int width, float padding, string what)
        {
            resizeTo(d, width, 400);
            d.ui({
                d.expect(probe.padding.left, padding, format!"%s (at %s)"(what, root.scene.width));
                d.check(root.scene.width > 0, "the scene knows its width");
            });
        }
        expectAt(1000, 1, "wide: neither @media rule");
        expectAt(500, 7, "narrow: the max-width rule");
        expectAt(800, 3, "between: the min-width and max-width one");
        expectAt(1000, 1, "and wide again: neither");
        d.check(widths.length >= 3, format!"Scene.width heard changing: %s"(widths));
    });
}

/*
    A DynamicSidebar: side by side with room; collapsed below it, the sidebar tucked away and its
    button in the title bar; slid out over the page by the button, and away again by a press
    outside it (which does nothing else), by choosing something in it, and by Escape; and side by
    side again with room. The title bar's start follows the sidebar's edge, and the edge's gone
    while it's collapsed.
*/
void dynamicSidebar()
{
    import core.thread : Thread;
    import core.time : msecs;
    DynamicSidebar split;
    Column side, page;
    Button place, pageButton, back;
    TitleBar bar;
    int placeChosen, pagePressed;
    bool[] heard;
    run("dynamic sidebar: tucked away and slid out", {
        side = new Column().prefWidth(200).minWidth(200).maxWidth(200);
        side.styleClass.add("sidebar");
        place = new Button("Documents").onAction({ placeChosen++; });
        side.add(new Label("Places")).add(place);
        page = new Column().padding(20).alignment(Pos.topRight); // its button clear of the sidebar, out over it
        pageButton = new Button("On the page").onAction({ pagePressed++; });
        page.add(pageButton);
        split = new DynamicSidebar(side, page);
        split.collapsedProperty.addListener((bool was, bool now) { heard ~= now; });
        return cast(Widget) split;
    }, (Driver d) {
        d.ui({
            back = new Button("Back");
            bar = new TitleBar("Places").addStart(split.toggleButton).addStart(back);
            bar.setSidebar(side);
            bar.setStartAfterSidebar(true);
            split.scene.titleBar(bar);
            App.current.window.setMinSize(0, 0);
        });
        resizeTo(d, 1000, 400);
        d.ui({
            d.check(!split.collapsed, "side by side, with room");
            d.check(side.visible && page.boundsInScene.minX >= side.boundsInScene.maxX - 0.5f,
                    format!"the page beside the sidebar: %s, %s"(page.boundsInScene, side.boundsInScene));
            d.check(!split.toggleButton.visible, "no button to show it, while it shows");
            d.check(back.boundsInScene.minX >= side.boundsInScene.maxX - 10,
                    format!"the bar's start after the sidebar: %s"(back.boundsInScene.minX));
        });

        // Too narrow for both: the sidebar glides away, so it's looked at once it's gone
        resizeTo(d, 480, 400);
        Thread.sleep(400.msecs);
        d.settle();
        d.ui({
            d.check(split.collapsed, "collapsed, too narrow for both");
            d.check(!side.visible, "the sidebar tucked away");
            d.check(page.boundsInScene.minX <= split.boundsInScene.minX + 0.5f, "the page the whole width");
            d.check(split.toggleButton.visible, "the button to show it");
            d.check(back.boundsInScene.minX < 120, format!"the bar's start at its edge again: %s"(back.boundsInScene.minX));
            int mw, mh;
            SDL_GetWindowMinimumSize(App.current.window.nativeWindow, &mw, &mh);
            d.check(mw < 480, format!"and the window can stay this narrow: at least %s"(mw));
        });
        d.check(heard == [true], format!"collapsed heard: %s"(heard));

        void slideOut()
        {
            d.click(split.toggleButton);
            Thread.sleep(400.msecs);
            d.settle();
        }
        void waitAway()
        {
            Thread.sleep(400.msecs);
            d.settle();
        }

        // Out over the page
        slideOut();
        d.ui({
            d.check(split.sidebarShown && side.visible, "the button slides it out");
            d.check(side.boundsInScene.minX <= split.boundsInScene.minX + 0.5f,
                    format!"over the page, from the left: %s"(side.boundsInScene));
            d.check(split.toggleButton.selected, "the button in while it's out");
        });

        // A press outside it puts it away, and does nothing else
        d.ui({ d.check(pageButton.boundsInScene.minX > side.boundsInScene.maxX, "the page's button clear of it"); });
        d.click(pageButton);
        waitAway();
        d.ui({
            d.check(!split.sidebarShown && !side.visible, "a press outside it puts it away");
            d.expect(pagePressed, 0, "and the press does nothing else");
        });

        // Choosing something in it
        slideOut();
        d.click(place);
        waitAway();
        d.ui({
            d.expect(placeChosen, 1, "a place in it chosen");
            d.check(!split.sidebarShown && !side.visible, "puts it away");
        });

        // Escape
        slideOut();
        d.ui({ pageButton.requestFocus(); });
        d.key(SDL_Keycode.SDLK_ESCAPE);
        waitAway();
        d.ui({ d.check(!split.sidebarShown, "Escape puts it away"); });

        // Room again
        resizeTo(d, 1000, 400);
        d.ui({
            d.check(!split.collapsed && side.visible, "side by side again, with room");
            d.check(!split.toggleButton.visible, "and the button gone");
            d.check(page.boundsInScene.minX >= side.boundsInScene.maxX - 0.5f, "the page beside it");
        });
        d.check(heard == [true, false], format!"and that heard: %s"(heard));

        // Put away by choice, with room for both: the page the whole width, and back again
        bool[] out_;
        d.ui({
            split.sidebarOutProperty.addListener((bool was, bool now) { out_ ~= now; });
            split.hideSidebar();
        });
        waitAway();
        d.ui({
            d.check(split.sidebarHidden && !split.collapsed, "hidden, with room");
            d.check(!side.visible && !split.sidebarShown, "the sidebar away");
            d.check(page.boundsInScene.minX <= split.boundsInScene.minX + 0.5f, "the page the whole width");
            split.showSidebar();
        });
        waitAway();
        d.ui({
            d.check(!split.sidebarHidden && side.visible, "shown again");
            d.check(page.boundsInScene.minX >= side.boundsInScene.maxX - 0.5f, "the page beside it again");
            d.check(out_ == [false, true], format!"sidebarOut heard: %s"(out_));
        });

        // Hidden, it stays hidden through a narrow window and back
        d.ui({ split.setSidebarHidden(true); });
        waitAway();
        resizeTo(d, 480, 400);
        waitAway();
        resizeTo(d, 1000, 400);
        waitAway();
        d.ui({ d.check(!split.collapsed && !side.visible && split.sidebarHidden, "still hidden with room again"); });

        // Sliding over the page: it keeps its width while the sidebar comes out over it, takes the
        // narrower one once it's out, and the whole width again as soon as it starts to go
        d.ui({
            split.setSlidesOverContent(true);
            split.showSidebar();
        });
        Thread.sleep(60.msecs);
        d.ui({
            d.check(side.visible && page.boundsInScene.minX <= split.boundsInScene.minX + 0.5f,
                    format!"sliding over the page, it keeps the whole width as the sidebar comes: %s"(page.boundsInScene));
        });
        waitAway();
        d.ui({
            d.check(page.boundsInScene.minX >= side.boundsInScene.maxX - 0.5f,
                    format!"and is beside it once it's out: %s, %s"(page.boundsInScene, side.boundsInScene));
            split.hideSidebar();
        });
        Thread.sleep(60.msecs);
        d.ui({
            d.check(page.boundsInScene.minX <= split.boundsInScene.minX + 0.5f,
                    format!"the whole width again as soon as it goes: %s"(page.boundsInScene));
        });
        waitAway();
        d.ui({ d.check(!side.visible && split.sidebarHidden, "and it's gone"); });
    });
}
