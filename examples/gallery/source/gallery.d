module gallery;

import std.format : format;
import mayfair;
import video : videoPage;

/*
    Mayfair's gallery: every widget the kit has, on a page of its own, as other kits' demo apps
    show theirs. The pages are down the left; the switch at the top right goes between light and
    dark, and what's been clicked or changed is reported along the bottom.

    It's built here, apart from the app that shows it, so the end-to-end tests can drive it too.
*/

/// The gallery, starting on the page called `start`, or the first.
Dock buildGallery(string start = null)
{
    auto status = new Label("Ready").padding(Insets(6, 12));
    void report(string what) { status.setText(what); }

    // The pages, in the order the sidebar lists them
    struct Page { string name, icon; Widget content; }
    Page[] pages = [
        Page("Buttons", "input-mouse-symbolic", buttonsPage(&report)),
        Page("Toggles", "object-select-symbolic", togglesPage(&report)),
        Page("Text", "format-text-bold-symbolic", textPage(&report)),
        Page("Sliders & progress", "media-playlist-shuffle-symbolic", rangePage(&report)),
        Page("Pickers", "x-office-calendar-symbolic", pickersPage(&report)),
        Page("Images & icons", "image-x-generic-symbolic", imagesPage()),
        Page("Animation", "media-playback-start-symbolic", animationPage(&report)),
        Page("Canvas", "applications-graphics-symbolic", canvasPage(&report)),
        Page("Web page", "web-browser-symbolic", webPage(&report)),
        Page("Layout", "view-grid-symbolic", layoutPage(&report)),
        Page("Tabs", "view-paged-symbolic", tabsPage(&report)),
        Page("Popups", "view-more-symbolic", popupsPage(&report)),
        Page("Windows", "window-new-symbolic", windowsPage(&report)),
        Page("Notifications", "preferences-system-notifications-symbolic", notificationsPage(&report)),
        Page("Drag & drop", "document-send-symbolic", dragDropPage(&report)),
        Page("Video", "video-x-generic-symbolic", videoPage(&report)),
        Page("Lists & tables", "view-list-symbolic", listsPage(&report)),
        Page("Styling", "applications-graphics-symbolic", stylingPage(&report)),
        Page("Properties", "emblem-system-symbolic", propertiesPage()),
    ];

    // Each page scrolls on its own, down only: fitToWidth keeps it the width of the window
    auto dock = new Dock();
    auto sidebar = new NavigationList();
    sidebar.style("background-colour: var(--field);");
    ScrollPane[] panes;
    foreach (page; pages)
    {
        sidebar.add(page.name, page.icon);
        panes ~= new ScrollPane(page.content).fitToWidth(true);
        if (page.name == start)
            sidebar.setSelectedIndex(cast(int) panes.length - 1);
    }
    dock.setCentre(panes[sidebar.selectedIndex]);
    sidebar.selectedIndexProperty.addListener((int was, int now) { dock.setCentre(panes[now]); });

    // The page, the sidebar and the status bar; the title bar is the window's (see buildTitleBar)
    dock.left(new ScrollPane(sidebar).fitToWidth(true)).bottom(status);
    return dock;
}


alias Report = void delegate(string);

/*
    The gallery's title bar: its name, and the switch between light and dark at the end. Given
    to the scene, it makes the window draw its own decorations, wherever it is.
*/
TitleBar buildTitleBar(Dock gallery)
{
    auto dark = new ToggleButton("Dark").graphic(new Icon("weather-clear-night-symbolic"))
        .tooltip("Switch between light and dark");
    dark.setOnAction({
        gallery.scene.setColourScheme(dark.selected ? ColourScheme.dark : ColourScheme.light);
    });
    return new TitleBar("Mayfair gallery")
        .addStart(new Icon(Image.fromData(import("tick-symbolic.svg"), "mayfair.svg")).iconSize(20))
        .addEnd(dark);
}

/*
    Actions made in a loop are made here, a call each. A delegate made in a loop's body shares
    that body's variables with every other made there, so they'd all see the last iteration's --
    every key reporting the last key. Made in a function of its own, each has its own.
*/
void delegate() reportKey(Report report, string key)
{
    return { report("Key " ~ key); };
}

// A page: a heading, a line on what it shows, and its sections
Column page(string title, string about)
{
    auto c = new Column().spacing(20).padding(24);
    c.add(new Label(title).style("font-size: 24px; font-weight: bold;"));
    c.add(new Label(about).wrapText(true));
    return c;
}

// A section of a page: a smaller heading over what it shows
Column section(string title, Widget content)
{
    auto c = new Column().spacing(10);
    c.add(new Label(title).style("font-size: 15px; font-weight: bold;"));
    c.add(content);
    return c;
}

Row row(Widget[] items...)
{
    auto r = new Row().spacing(12).alignment(Pos.centreLeft).fillHeight(false);
    foreach (item; items)
        r.add(item);
    return r;
}

Widget buttonsPage(Report report)
{
    auto clicks = new Property!int(0);
    auto counter = new Label("Not clicked yet");
    clicks.addListener((int was, int now) { counter.setText(format!"Clicked %d times"(now)); });

    return page("Buttons", "Push buttons run an action when clicked. Enter presses the default button "
                ~ "wherever focus is, and Escape the cancel button.")
        .add(section("Kinds", row(
            new Button("Default").defaultButton(true).onAction({ clicks.set(clicks.get + 1); report("Default pressed"); }),
            new Button("Plain").onAction({ clicks.set(clicks.get + 1); report("Plain pressed"); }),
            new Button("Cancel").cancelButton(true).onAction({ clicks.set(0); report("Cancelled: count reset"); }),
            new Button("Disabled").disable(true),
            counter)))
        .add(section("With icons", row(
            new Button("Save").graphic(new Icon("document-save-symbolic")).onAction({ report("Save"); }),
            new Button("Copy").graphic(new Icon("edit-copy-symbolic")).onAction({ report("Copy"); }),
            new Button("Delete").graphic(new Icon("user-trash-symbolic")).disable(true),
            new Button().graphic(new Icon("edit-find-symbolic")).accessibleText("Search").tooltip("Search")
                .onAction({ report("Search"); }),
            new Button().graphic(new Icon("open-menu-symbolic")).accessibleText("Menu").tooltip("Menu")
                .onAction({ report("Menu"); }))))
        .add(section("Toggle buttons", row(
            new ToggleButton("Bold").graphic(new Icon("format-text-bold-symbolic"))
                .onAction({ report("Bold toggled"); }),
            new ToggleButton("Italic").graphic(new Icon("format-text-italic-symbolic"))
                .onAction({ report("Italic toggled"); }),
            new ToggleButton("Underline").graphic(new Icon("format-text-underline-symbolic"))
                .onAction({ report("Underline toggled"); }))));
}

Widget togglesPage(Report report)
{
    auto size = new ToggleGroup;
    auto small = new RadioButton("Small").toggleGroup(size);
    auto medium = new RadioButton("Medium").toggleGroup(size).selected(true);
    auto large = new RadioButton("Large").toggleGroup(size);
    size.selectedToggleProperty.addListener((ToggleButton was, ToggleButton now) {
        report("Size: " ~ (now ? now.text : "none"));
    });

    return page("Toggles", "Check boxes are on or off, or neither: a check box that allows it cycles through "
                ~ "indeterminate too. Radio buttons in a group allow one choice, and the arrow keys move between them. "
                ~ "A switch is for a setting that takes effect at once.")
        .add(section("Check boxes", new Column().spacing(8)
            .add(new CheckBox("Wrap lines").selected(true).onAction({ report("Wrap lines toggled"); }))
            .add(new CheckBox("Some of these").allowIndeterminate(true).indeterminate(true)
                .onAction({ report("Some of these toggled"); }))
            .add(new CheckBox("Can't change this").selected(true).disable(true))))
        .add(section("Radio buttons", new Column().spacing(8).add(small).add(medium).add(large)))
        .add(section("Switches", new Column().spacing(8).fillWidth(false)
            .add(new Switch("Wi-Fi").selected(true).onAction({ report("Wi-Fi switched"); }))
            .add(new Switch("Do Not Disturb").onAction({ report("Do Not Disturb switched"); }))
            .add(new Switch("Can't change this").selected(true).disable(true))));
}

Widget textPage(Report report)
{
    auto name = new TextField().promptText("Your name").prefWidth(220);
    auto greet = new Button("Greet");
    auto greeting = new Label("");
    // Disabled for as long as the field's empty: one binding, no handlers
    greet.disableProperty.bind(name.textProperty.isEmpty);
    void sayHello() { greeting.setText("Hello, " ~ name.text); report("Greeted " ~ name.text); }
    greet.setOnAction(&sayHello);
    name.setOnAction(&sayHello);

    // An installed family by name. One that isn't installed falls back to the default font.
    auto serif = font("DejaVu Serif", 18);

    return page("Text", "Labels shape their text with HarfBuzz, so ligatures, kerning, right-to-left and "
                ~ "characters from fallback fonts all just work. Text fields and areas edit it, with "
                ~ "undo, selection, the clipboard and input methods, and a right click for Cut, Copy and Paste.")
        .add(section("Labels", new Column().spacing(8)
            .add(new Label("The default font, at the theme's text size"))
            .add(new Label("A serif, by family name: Affinity fjord VAV").font(serif))
            .add(new Label("Ligatures: fi fl ffi · Fallback: 漢字 ∑ ➜ · Mixed: שלום world"))))
        .add(section("Selectable labels", new Column().spacing(8)
            .add(new Label("These can be selected and copied: drag across them, double click a word, triple "
                ~ "click a line, then Ctrl+C or a right click. Selecting also sets the primary selection, so a "
                ~ "middle click pastes it elsewhere.").wrapText(true).selectable(true))
            .add(new Label("Mixed text selects as it reads: hello שלום עולם world").selectable(true))
            .add(new Label("Labels wrap when they're told to, breaking where the text allows: after spaces, "
                ~ "around CJK like 漢字漢字漢字, at hyphens. Mixed text wraps in its own order too, so שלום עולם, "
                ~ "זהו טקסט in the middle of a sentence stays where it belongs. Narrow the window to see it.")
                .wrapText(true).selectable(true))
            .add(new Label("Centred, and wrapped: a line of text laid out in the middle of the width it's given.")
                .wrapText(true).textAlignment(TextAlignment.centre).maxWidth(float.infinity).selectable(true))))
        .add(section("Text field", new Column().spacing(8)
            .add(row(new Label("Name"), name, greet))
            .add(greeting)))
        .add(section("Text area", new TextArea("A text area holds several lines. This one wraps them to its "
            ~ "width, and scrolls when there are more than fit.\n\nEnter starts a new paragraph; Tab types a "
            ~ "tab, and Ctrl+Tab moves on.").wrapText(true).prefRowCount(5)));
}

Widget rangePage(Report report)
{
    auto amount = new Slider(0, 100, 40).prefWidth(280);
    auto progress = new ProgressBar(0.4).prefWidth(280);
    auto value = new Label("40");
    amount.valueProperty.addListener((double was, double now) {
        progress.setProgress(now / 100);
        value.setText(format!"%.0f"(now));
    });
    auto volume = new Slider(0, 10, 7).orientation(Orientation.vertical).prefHeight(140);
    auto snapping = new Slider(0, 100, 50).snapToTicks(true).prefWidth(280);
    snapping.valueProperty.addListener((double was, double now) { report(format!"Snapped to %s"(now)); });

    return page("Sliders & progress", "A slider picks a value by dragging, clicking the track, or the arrow, "
                ~ "Page and Home and End keys. A progress bar shows how far something has got, or slides to and "
                ~ "fro while it doesn't know.")
        .add(section("A slider driving a progress bar", new Column().spacing(12)
            .add(row(amount, value))
            .add(row(progress))))
        .add(section("Snapping to ticks, and vertical", row(snapping, volume)))
        .add(section("Indeterminate", row(new ProgressBar().prefWidth(280))));
}

Widget pickersPage(Report report)
{
    import std.datetime.date : Date;
    import std.datetime.systime : Clock;
    const today = cast(Date) Clock.currTime;
    auto calendar = new Calendar();
    // A dot under the days with something on: here, every Friday of the month showing
    void markFridays(Date first)
    {
        import std.datetime.date : DayOfWeek;
        import core.time : days;
        Date[] fridays;
        for (auto d = first; d.month == first.month; d += 1.days)
            if (d.dayOfWeek == DayOfWeek.fri)
                fridays ~= d;
        calendar.setMarkedDates(fridays);
    }
    markFridays(calendar.shownMonth);
    calendar.shownMonthProperty.addListener((Date was, Date now) { markFridays(now); });
    calendar.dateProperty.addListener((Date was, Date now) { report("Day: " ~ DatePicker.written(now)); });

    auto due = new DatePicker(Date(today.year, 12, 24));
    due.dateProperty.addListener((Date was, Date now) { report("Due: " ~ DatePicker.written(now)); });
    auto iso = new DatePicker().formatter((Date d) => d.toISOExtString);

    auto chooser = new ColourChooser(Colour(0, 122, 255));
    chooser.setSwatches([Colour(255, 59, 48), Colour(255, 149, 0), Colour(255, 204, 0), Colour(52, 199, 89),
                         Colour(0, 122, 255), Colour(175, 82, 222)]);
    chooser.colourProperty.addListener((Colour was, Colour now) { report("Colour: " ~ ColourChooser.hexOf(now)); });
    auto ink = new ColourPicker(Colour(220, 38, 38), "Ink");
    ink.colourProperty.addListener((Colour was, Colour now) { report("Ink: " ~ ColourChooser.hexOf(now)); });
    auto highlight = new ColourPicker(Colour(255, 204, 0, 128), "Highlight");
    highlight.chooser.setShowAlpha(true);

    return page("Pickers", "A calendar shows a month at a time to pick a day from: the arrow keys move a day or a "
                ~ "week, Page Up and Down a month. A date picker drops one down from a field. A colour chooser has "
                ~ "a wheel, brightness and opacity, an eyedropper and swatches kept for later; a colour picker drops "
                ~ "one down from a button.")
        .add(section("Calendar", calendar))
        .add(section("Date pickers", row(new Label("Due"), due, new Label("ISO 8601"), iso)))
        .add(section("Colour chooser", new Row().add(chooser)))
        .add(section("Colour pickers", row(ink, highlight)));
}

Widget imagesPage()
{
    auto hills = Image.fromData(import("hills.svg"), "hills.svg");
    auto pixels = Image.fromData(import("pixels.png"), "pixels.png");
    auto tick = Image.fromData(import("tick-symbolic.svg"), "tick-symbolic.svg");

    return page("Images & icons", "An ImageView shows a PNG, JPEG, WebP or SVG. SVGs are drawn as vectors, "
                ~ "so they're sharp at any size. Icons come from the desktop's icon theme by name, and symbolic "
                ~ "ones are drawn in the colour of the text around them.")
        .add(section("SVG, at its own size and fitted", row(
            new ImageView(hills),
            new ImageView(hills).fitWidth(120).preserveRatio(true),
            new ImageView(hills).fitWidth(60).preserveRatio(true))))
        .add(section("PNG, smoothed and not", row(
            new ImageView(pixels).fitWidth(144).preserveRatio(true),
            new ImageView(pixels).fitWidth(144).preserveRatio(true).smooth(false))))
        .add(section("Icons from the theme", row(
            new Icon("folder").iconSize(48),
            new Icon("user-home").iconSize(48),
            new Icon("user-trash-symbolic").iconSize(32),
            new Icon("dialog-warning-symbolic").iconSize(32),
            new Icon("emblem-favorite-symbolic").iconSize(32))))
        .add(section("An app's own icon, recoloured", row(
            new Icon(tick).iconSize(32),
            new Icon(tick).iconSize(32).style("icon-colour: var(--accent);"),
            new Icon(tick).iconSize(32).style("icon-colour: #16a34a;"),
            new Icon(tick).iconSize(32).style("icon-colour: #dc2626;"))));
}

Widget canvasPage(Report report)
{
    // Somewhere to paint: a white sheet, drawn on by dragging
    auto paper = new Canvas(480, 260);
    auto g = paper.graphicsContext;
    void blank() { g.setFill(Colour(255, 255, 255)).fillRect(0, 0, paper.width, paper.height); }
    blank();
    g.setLineCap(StrokeLineCap.round).setLineJoin(StrokeLineJoin.round).setLineWidth(6).setStroke(Colour(37, 99, 235));
    float lastX = 0, lastY = 0;
    paper.onMousePressed((ref MouseEvent e) {
        lastX = e.x;
        lastY = e.y;
        g.strokeLine(e.x, e.y, e.x, e.y); // a dot, for a click
    });
    paper.onMouseDragged((ref MouseEvent e) {
        g.strokeLine(lastX, lastY, e.x, e.y);
        lastX = e.x;
        lastY = e.y;
    });

    auto colours = new Row().spacing(6);
    foreach (c; [Colour(37, 99, 235), Colour(220, 38, 38), Colour(22, 163, 74), Colour(234, 179, 8), Colour(24, 24, 27)])
        colours.add(swatch(g, c));
    auto brush = new Slider(1, 40, 6).prefWidth(140);
    brush.valueProperty.addListener((double was, double now) { g.setLineWidth(cast(float) now); });
    auto clear = new Button("Clear");
    clear.setOnAction({ blank(); });
    auto save = new Button("Save as PNG…").graphic(new Icon("document-save-symbolic"));
    save.setOnAction({
        new FileChooser().initialFileName("painting.png").addFilter("PNG pictures", "png")
            .showSaveDialog(save, (path) {
                if (!path)
                    return;
                paper.savePng(path);
                report("Saved " ~ path);
            });
    });

    // Drawn once, to show what a GraphicsContext does
    auto shapes = new Canvas(480, 150);
    auto s = shapes.graphicsContext;
    s.setFill(Colour(37, 99, 235)).fillRoundRect(10, 10, 110, 70, 20, 20);
    s.setStroke(Colour(220, 38, 38)).setLineWidth(4).setLineDashes(12, 6).strokeOval(140, 10, 110, 70);
    s.setLineDashes().setStroke(Colour(22, 163, 74)).setLineWidth(3).beginPath().moveTo(270, 80)
        .bezierCurveTo(300, 0, 340, 100, 370, 20).stroke();
    s.setFill(Colour(234, 179, 8)).beginPath().moveTo(425, 45).arc(425, 45, 40, 40, 30, 300).closePath().fill();
    s.save().beginPath().rect(10, 95, 220, 45).clip();
    foreach (i; 0 .. 12)
        s.setFill(i % 2 ? Colour(124, 58, 237) : Colour(236, 72, 153)).fillOval(i * 22, 90, 36, 36);
    s.restore();
    s.setFill(Colour(128, 128, 128)).setFont(defaultFont(22, FontWeight.bold)).setTextBaseline(TextBaseline.centre)
        .fillText("Drawn by a GraphicsContext", 250, 118);

    return page("Canvas", "A Canvas holds pixels, drawn on by its GraphicsContext: shapes, paths, text and images, "
                ~ "with transforms, clips and blending. What's drawn stays until it's drawn over, so it's what "
                ~ "painting wants; it can be read back, and saved as a PNG.")
        .add(section("Paint by dragging", new Column().spacing(10).fillWidth(false)
            .add(paper).add(row(colours, new Label("Brush"), brush, clear, save))))
        .add(section("Shapes, a curve, an arc, a clip and text", shapes));
}

Widget webPage(Report report)
{
    import std.base64 : Base64;

    // A picture from the gallery's own, as a data: URL: there's no file for it to be relative to
    const hills = "data:image/svg+xml;base64," ~ Base64.encode(cast(const(ubyte)[]) import("hills.svg")).idup;
    auto view = new LiteWebView().prefHeight(460);
    view.setOnLinkClicked((ref LinkEvent e) { report("Link: " ~ e.url); });
    view.loadContent(`<!DOCTYPE html>
<html><head><title>A page of HTML</title>
<style>
  body { margin: 16px 20px; line-height: 1.45; }
  h1 { font-size: 1.6em; margin: 0 0 0.4em; }
  .note { padding: 10px 14px; border-radius: 10px; border: 1px solid #0284c7;
          background: linear-gradient(to right, #0284c722, #0284c705); }
  table { border-collapse: collapse; margin: 8px 0; }
  th, td { border: 1px solid #94a3b8; padding: 4px 10px; text-align: left; }
  th { background: #94a3b833; }
  code, pre { font-family: monospace; }
  pre { background: #64748b22; padding: 8px 12px; border-radius: 6px; }
  .float { float: right; margin: 0 0 8px 16px; border-radius: 8px; }
  .boxes div { display: inline-block; width: 60px; height: 40px; margin-right: 8px; border-radius: 6px; }
  a:hover { text-decoration: none; }
</style></head>
<body>
<h1>A page of HTML</h1>
<img class="float" src="` ~ hills ~ `" width="160">
<p>This is a <b>LiteWebView</b>: HTML and CSS laid out by <a href="https://github.com/litehtml/litehtml">litehtml</a>,
drawn with Mayfair's own text and ThorVG. Text is <i>italic</i>, <b>bold</b>, <u>underlined</u>,
<s>struck through</s>, <code>code</code>, H<sub>2</sub>O and E = mc<sup>2</sup>.
Jump down to <a href="#tables">the table</a>.</p>
<p class="note">It's a document viewer rather than a browser: no JavaScript, no forms, and nothing from the network.
Pictures and stylesheets come from files, or data: URLs like the one above.</p>
<h2>Lists</h2>
<ul><li>Discs,</li><li>and <ul><li>circles</li><li>below them</li></ul></li></ul>
<ol><li>Numbered</li><li>in order</li></ol>
<h2>Backgrounds and borders</h2>
<div class="boxes">
  <div style="background: #ef4444"></div>
  <div style="background: linear-gradient(135deg, #f59e0b, #ec4899)"></div>
  <div style="background: radial-gradient(circle, #22c55e, #0ea5e9)"></div>
  <div style="background: conic-gradient(red, yellow, lime, aqua, blue, magenta, red)"></div>
  <div style="border: 4px dashed #8b5cf6"></div>
  <div style="border: 6px double #64748b"></div>
</div>
<h2 id="tables">A table</h2>
<table>
  <tr><th>Widget</th><th>What it shows</th></tr>
  <tr><td>Label</td><td>Text</td></tr>
  <tr><td>Canvas</td><td>Pixels</td></tr>
  <tr><td>LiteWebView</td><td>A page of HTML</td></tr>
</table>
<pre>auto view = new LiteWebView();
view.load("docs/index.html");</pre>
</body></html>`);

    return page("Web page", "A LiteWebView shows a page of HTML and CSS, laid out by litehtml and drawn like "
                ~ "everything else. It follows links to files and to #fragments, and hands the rest to the desktop.")
        .add(view);
}

// A button in `colour` that paints in it, made here so each has its own colour (see reportKey)
Button swatch(GraphicsContext g, Colour colour)
{
    import std.format : format;
    return new Button().prefSize(28, 28).accessibleText(format!"#%02x%02x%02x"(colour.r, colour.g, colour.b))
        .style(format!"--base: #%02x%02x%02x; --hover-base: #%02x%02x%02x;"(colour.r, colour.g, colour.b,
                                                                            colour.r, colour.g, colour.b))
        .onAction({ g.setStroke(colour); });
}

Widget animationPage(Report report)
{
    // The spinner's ring is a colour slot, which the stylesheet sets to the accent, light or dark
    auto spinner = new LottieView(Image.fromData(import("spinner.json"), "spinner.json"))
        .fitWidth(96).preserveRatio(true).style("--lottie-ring: var(--accent);");
    auto plain = new LottieView(Image.fromData(import("spinner.json"), "spinner.json"))
        .fitWidth(96).preserveRatio(true);

    auto pause = new ToggleButton("Pause").graphic(new Icon("media-playback-pause-symbolic"));
    pause.setOnAction({
        if (pause.selected)
            spinner.animation.pause();
        else
            spinner.animation.play();
        report(pause.selected ? "Paused" : "Playing");
    });
    auto reverse = new Button("Reverse").graphic(new Icon("media-seek-backward-symbolic"));
    reverse.setOnAction({
        spinner.animation.rate(-spinner.animation.rate);
        report(spinner.animation.rate < 0 ? "Backwards" : "Forwards");
    });
    auto speed = new Slider(0.25, 3, 1).prefWidth(200);
    speed.valueProperty.addListener((double was, double now) {
        const sign = spinner.animation.rate < 0 ? -1 : 1;
        spinner.animation.rate(sign * now);
    });

    auto hover = new Button("Hover over me");
    hover.style("transition: background-colour 400ms ease-in-out, scale-x 400ms, scale-y 400ms;");

    return page("Animation", "A LottieView plays a Lottie animation, drawn as vectors. Its playback is an "
                ~ "Animation like any other, so it pauses, reverses and changes speed; and a colour the file "
                ~ "makes a slot can come from the stylesheet. CSS transitions animate style changes.")
        .add(section("Lottie: the ring from the stylesheet, and as the file has it", row(spinner, plain)))
        .add(section("Controlling it", row(pause, reverse, new Label("Speed"), speed)))
        .add(section("A CSS transition", row(hover)));
}

Widget layoutPage(Report report)
{
    // Stack: a badge over an icon
    auto badge = new Label("3").style("background-colour: #dc2626; background-radius: 9; padding: 1 6; "
                                      ~ "colour: white; font-size: 11px;");
    auto inbox = new Stack().alignment(Pos.topRight)
        .add(new Icon("mail-unread-symbolic").iconSize(32).margin(Insets(6)))
        .add(badge);
    auto loading = new Stack()
        .add(new Widget().prefSize(200, 80).style("background-colour: var(--field); background-radius: 8;"))
        .add(new Label("Behind a spinner"))
        .add(new ProgressBar().prefWidth(120).maxWidth(Widget.usePrefSize).opacity(0.6).margin(Insets(50, 0, 0, 0)));

    // Dock: the shape of a window, in miniature
    Widget part(string name, string colour)
    {
        auto l = new Label(name).padding(6);
        l.style("background-colour: " ~ colour ~ "; background-radius: 4; colour: #0f172a;");
        return new Stack().add(new Widget().style("background-colour: " ~ colour ~ "; background-radius: 4;")).add(l);
    }
    auto window = new Dock().spacing(4).prefSize(360, 200)
        .top(part("Top", "#bae6fd")).bottom(part("Bottom", "#bae6fd"))
        .left(part("Left", "#fde68a")).right(part("Right", "#fde68a"))
        .centre(part("Centre", "#bbf7d0"));

    // Grid: a form
    auto form = new Grid().columnGap(12).rowGap(10).maxWidth(520);
    form.addRow(0, new Label("Name"), new TextField().promptText("Your name"));
    form.addRow(1, new Label("Email address"), new TextField().promptText("you@example.com"));
    form.addRow(2, new Label("Bio"), new TextArea().prefRowCount(3).wrapText(true));
    form.add(new CheckBox("Send me the newsletter"), 1, 3);
    form.add(new Label("The labels' column is as wide as the widest label; the fields' takes the rest. "
                       ~ "This note spans both, and wraps to them.").wrapText(true), 0, 4, 2);
    form.add(new Button("Save").defaultButton(true).onAction({ report("Saved"); }), 1, 5);
    form.column(1).grow(1);
    form.row(2).alignment(Alignment.start);

    // Grid: a keypad, every key filling its cell
    auto keypad = new Grid().columnGap(6).rowGap(6);
    Button key(string name)
    {
        return new Button(name).maxWidth(float.infinity).onAction(reportKey(report, name));
    }
    foreach (i, name; ["7", "8", "9", "4", "5", "6", "1", "2", "3"])
        keypad.add(key(name), cast(int)(i % 3), cast(int)(i / 3));
    keypad.add(key("0"), 0, 3, 2);
    keypad.add(key("."), 2, 3);
    foreach (c; 0 .. 3)
        keypad.column(c).prefSize(48);

    // ConstraintLayout: a dialog, said as constraints between its parts
    auto dialog = new ConstraintLayout().constraints("width >= 420; height >= 180; save.width == cancel.width @strong");
    dialog.style("background-colour: var(--field); background-radius: 8;");
    auto title = new Label("Save changes?").style("font-weight: bold;");
    title.id = "title";
    auto save = new Button("Save").defaultButton(true).onAction({ report("Saved"); });
    save.id = "save";
    auto cancel = new Button("Cancel").onAction({ report("Cancelled"); });
    cancel.id = "cancel";
    dialog.add(title, "left == 16; top == 16")
          .add(new Label("Each part's edges are tied to the others' and the dialog's: the buttons to its bottom right "
                         ~ "corner, this text between its sides, below the title.").wrapText(true),
               "left == title.left; top == title.bottom + 8; right == parent.right - 16")
          .add(save, "right == parent.right - 16; bottom == parent.bottom - 16")
          .add(cancel, "right == save.left - 8; top == save.top");

    // Row and Column
    auto rows = new Column().spacing(6)
        .add(row(new Button("One"), new Button("Two"), new Button("Three")))
        .add(new Row().spacing(6).add(new Button("Grows").grow(1).maxWidth(float.infinity)).add(new Button("Fixed")));

    return page("Layout", "Row and Column lay their children out along a line, with flexbox underneath. Stack "
                ~ "puts them one on another, Dock round the edges, and Grid in rows and columns that line up. "
                ~ "ConstraintLayout places each where constraints between them say, solved with Cassowary.")
        .add(section("Row and Column", rows))
        .add(section("Stack: a badge on an icon, and a spinner over content", row(inbox, loading)))
        .add(section("Dock", window))
        .add(section("Grid: a form", form))
        .add(section("Grid: spans", keypad))
        .add(section("ConstraintLayout", dialog));
}

Widget tabsPage(Report report)
{
    // A document per tab, each closable, and a button that opens another
    auto documents = new TabPane().prefHeight(220);
    int opened;
    Tab document(string name)
    {
        auto editor = new TextArea("This is " ~ name ~ ". Each tab keeps its own text while another is shown.")
            .wrapText(true);
        editor.margin(Insets(12));
        return new Tab(name, editor).graphic(new Icon("text-x-generic-symbolic")).closable(true)
            .onClosed(reportClosed(report, name));
    }
    documents.add(document("notes.txt")).add(document("todo.txt")).add(document("ideas.txt"));
    auto open = new Button("New tab").graphic(new Icon("tab-new-symbolic")).onAction({
        opened++;
        auto tab = document(format!"untitled %d.txt"(opened));
        documents.add(tab);
        documents.select(tab);
        report("Opened " ~ tab.text);
    });

    // Settings-style tabs: fixed pages, with icons
    auto settings = new TabPane().prefHeight(160);
    settings.add(new Tab("General", new Label("General settings would go here.").padding(16))
                     .graphic(new Icon("preferences-system-symbolic")))
        .add(new Tab("Appearance", new Row().spacing(12).padding(16)
                     .add(new CheckBox("Dark style")).add(new CheckBox("Large text")))
                     .graphic(new Icon("applications-graphics-symbolic")))
        .add(new Tab("About", new Label("Mayfair, a UI kit in D.").padding(16))
                     .graphic(new Icon("help-about-symbolic")));

    return page("Tabs", "A tab pane shows one page at a time, with a tab for each. Click a tab, or from the "
                ~ "keyboard use Left and Right on the tabs, or Ctrl+Page Up and Ctrl+Page Down from anywhere "
                ~ "in the pane. A closable tab closes with its button or Ctrl+W.")
        .add(section("Documents", new Column().spacing(8).add(row(open)).add(documents)))
        .add(section("Settings", settings));
}

void delegate() reportClosed(Report report, string name)
{
    return { report("Closed " ~ name); };
}

Widget popupsPage(Report report)
{
    // A menu from a button, as GNOME's main menus are
    auto wrap = new CheckMenuItem("Word wrap", { report("Word wrap toggled"); }).selected(true);
    auto appMenu = new ContextMenu()
        .add(new MenuItem("New window", { report("New window"); }).accelerator(StandardShortcut.new_))
        .add(new MenuItem("Open…", { report("Open"); }).accelerator(StandardShortcut.open).graphic(new Icon("document-open-symbolic")))
        .add(new MenuItem("Save", { report("Save"); }).accelerator(StandardShortcut.save).graphic(new Icon("document-save-symbolic")))
        .add(new MenuSeparator())
        .add(wrap)
        .add(new MenuItem("Print", { report("Print"); }).disable(true))
        .add(new MenuSeparator())
        .add(new MenuItem("About Mayfair", { report("About"); }));
    auto menuButton = new MenuButton().graphic(new Icon("open-menu-symbolic")).menu(appMenu)
        .accessibleText("Main menu").tooltip("Main menu");
    auto menuWithText = new MenuButton("File").menu(appMenu);

    // A menu bar, with submenus; its accelerators work on this page, menus open or not
    auto menuBar = new MenuBar()
        .add(new Menu("File")
            .add(new MenuItem("New", { report("New"); }).accelerator(StandardShortcut.new_))
            .add(new MenuItem("Open…", { report("Open"); }).accelerator(StandardShortcut.open).graphic(new Icon("document-open-symbolic")))
            .add(new Menu("Open recent")
                .add(new MenuItem("notes.txt", { report("Open notes.txt"); }))
                .add(new MenuItem("todo.txt", { report("Open todo.txt"); }))
                .add(new Menu("Older")
                    .add(new MenuItem("letter.txt", { report("Open letter.txt"); }))))
            .add(new MenuItem("Save", { report("Save"); }).accelerator(StandardShortcut.save).graphic(new Icon("document-save-symbolic")))
            .add(new MenuSeparator())
            .add(new MenuItem("Quit", { report("Quit (not really)"); }).accelerator(StandardShortcut.quit)))
        .add(new Menu("Edit")
            .add(new MenuItem("Undo", { report("Undo"); }).accelerator(StandardShortcut.undo))
            .add(new MenuItem("Redo", { report("Redo"); }).accelerator(StandardShortcut.redo).disable(true))
            .add(new MenuSeparator())
            .add(new MenuItem("Find…", { report("Find"); }).accelerator(StandardShortcut.find)))
        .add(new Menu("View")
            .add(new CheckMenuItem("Show sidebar", { report("Sidebar toggled"); }).selected(true).accelerator(shortcut!"F9"))
            .add(new Menu("Zoom")
                .add(new MenuItem("Zoom in", { report("Zoom in"); }).accelerator(StandardShortcut.zoomIn))
                .add(new MenuItem("Zoom out", { report("Zoom out"); }).accelerator(StandardShortcut.zoomOut))
                .add(new MenuItem("Actual size", { report("Actual size"); }).accelerator(StandardShortcut.zoomReset))));
    menuBar.style("background-colour: var(--field-border), var(--field); background-insets: 0, 1; background-radius: 8, 7;");

    // A right click anywhere in the box
    auto area = new Stack().prefSize(320, 100);
    area.style("background-colour: var(--field-border), var(--field); background-insets: 0, 1; background-radius: 8, 7;");
    area.add(new Label("Right-click here, or focus the button and press the Menu key"));
    area.contextMenu(new ContextMenu()
        .add(new MenuItem("Cut", { report("Cut"); }).accelerator(StandardShortcut.cut))
        .add(new MenuItem("Copy", { report("Copy"); }).accelerator(StandardShortcut.copy).graphic(new Icon("edit-copy-symbolic")))
        .add(new MenuItem("Paste", { report("Paste"); }).accelerator(StandardShortcut.paste).graphic(new Icon("edit-paste-symbolic"))));

    // Drop-downs
    auto size = new ComboBox(["Small", "Medium", "Large", "Extra large"]).selectedIndex(1);
    size.selectedIndexProperty.addListener((int was, int now) { report("Size: " ~ size.value); });
    auto country = new ComboBox(["France", "Germany", "Italy", "Spain", "United Kingdom"]).promptText("Choose a country");
    country.selectedIndexProperty.addListener((int was, int now) { report("Country: " ~ country.value); });

    // Dialogs
    auto confirm = new Button("Delete…").styleClass("danger");
    confirm.setOnAction({
        new Dialog("Delete “notes.txt”?")
            .text("It will be gone for good. This can't be undone.")
            .addButton("Cancel", { report("Kept it"); }, ButtonKind.cancel)
            .addButton("Delete", { report("Deleted (not really)"); }, ButtonKind.default_)
            .show(confirm);
    });
    auto rename = new Button("Rename…");
    rename.setOnAction({
        auto name = new TextField("notes.txt");
        auto d = new Dialog("Rename");
        d.extra(name)
            .addButton("Cancel", null, ButtonKind.cancel)
            .addButton("Rename", { report("Renamed to " ~ name.text); }, ButtonKind.default_)
            .show(rename);
    });
    // The desktop's own file dialogs
    auto openFile = new Button("Open…").graphic(new Icon("document-open-symbolic"));
    openFile.setOnAction({
        new FileChooser().title("Open a picture")
            .addFilter("Pictures", "png", "jpg", "svg")
            .addFilter("All files", "*")
            .showOpenDialog(openFile, (path) { report(path ? "Chose " ~ path : "Chose nothing"); });
    });
    auto openFiles = new Button("Open several…");
    openFiles.setOnAction({
        new FileChooser().showOpenMultipleDialog(openFiles, (paths) {
            import std.conv : to;
            report(paths.length ? "Chose " ~ paths.length.to!string ~ ": " ~ paths.to!string : "Chose nothing");
        });
    });
    auto saveFile = new Button("Save as…").graphic(new Icon("document-save-symbolic"));
    saveFile.setOnAction({
        import std.path : expandTilde;
        new FileChooser().initialDirectory(expandTilde("~")).initialFileName("Untitled.txt")
            .addFilter("Text", "txt")
            .showSaveDialog(saveFile, (path) { report(path ? "Would save to " ~ path : "Didn't save"); });
    });
    auto sheet = stylesheet!(`.danger { --base: #dc2626; --hover-base: #ef4444; --pressed-base: #b91c1c; colour: white; }`);

    auto result = page("Popups", "Menus, drop-downs, tooltips and dialogs show over the window. A menu or "
                       ~ "drop-down goes with a click outside it or Escape; a dialog dims the window until it's "
                       ~ "answered. Rest the pointer on a button with a tooltip to see it.")
        .add(section("A menu bar", menuBar))
        .add(section("Menu buttons", row(menuButton, menuWithText)))
        .add(section("A context menu", area))
        .add(section("Drop-downs", row(new Label("Size"), size, new Label("Country"), country)))
        .add(section("Dialogs", row(confirm, rename)))
        .add(section("File dialogs", row(openFile, openFiles, saveFile)))
        .add(section("Tooltips", row(
            new Button().graphic(new Icon("edit-undo-symbolic")).accessibleText("Undo").tooltip("Undo the last change"),
            new Button().graphic(new Icon("edit-redo-symbolic")).accessibleText("Redo").tooltip("Redo what was undone"),
            new Button().graphic(new Icon("help-about-symbolic")).accessibleText("About")
                .tooltip("A longer tooltip wraps once it's wider than a comfortable line, so it never runs off the window"))));
    result.stylesheets.add(sheet);
    return result;
}

/*
    Windows of the app's own: more of them, a dialog that keeps its owner waiting, one that asks
    before it closes, and menus that reach past the edges of a small window.
*/
Widget windowsPage(Report report)
{
    int made;

    // Each one's own scene, in the colours the gallery's in now
    Scene sceneLike(Widget from, Widget root)
    {
        auto scene = new Scene(root);
        scene.setColourScheme(from.scene.effectiveColourScheme);
        return scene;
    }

    // Another window: its own widgets, menus and all, and a button that closes it
    auto another = new Button("Open a window").graphic(new Icon("window-new-symbolic"));
    another.setOnAction({
        const n = ++made;
        auto close = new Button("Close this window");
        close.setOnAction({ Window.of(close).close(); });
        auto menu = new ContextMenu()
            .add(new MenuItem("Say hello", { report(format!"Hello from window %s"(n)); }))
            .add(new MenuItem("Close", { Window.of(close).close(); }));
        auto content = new Column().spacing(12).padding(24).fillWidth(false)
            .add(new Label(format!"Window %s"(n)).style("font-size: 20px; font-weight: bold;"))
            .add(new Label("Its own scene, with its own focus and menus. Type here:").wrapText(true))
            .add(new TextField().promptText("Something"))
            .add(row(new MenuButton("A menu").menu(menu), new ComboBox(["One", "Two", "Three"]).selectedIndex(0)))
            .add(close);
        auto w = new Window(format!"Window %s"(n)).setSize(420, 320);
        w.scene = sceneLike(another, content);
        w.onClosed({ report(format!"Window %s closed"(n)); }).show();
        report(format!"Opened window %s"(n));
    });

    // A modal one, over the gallery: the gallery takes no input until it's answered
    auto modal = new Button("Open a modal window");
    modal.setOnAction({
        Window dialog;
        auto ok = new Button("OK").defaultButton(true);
        ok.setOnAction({ report("The modal window said OK"); dialog.close(); });
        auto cancel = new Button("Cancel");
        cancel.setOnAction({ report("The modal window was cancelled"); dialog.close(); });
        auto content = new Column().spacing(16).padding(24)
            .add(new Label("A modal window").style("font-size: 18px; font-weight: bold;"))
            .add(new Label("The gallery behind waits until this is closed: clicking it brings this "
                           ~ "back to the front.").wrapText(true))
            .add(row(cancel, ok));
        dialog = new Window("Modal window").setSize(380, 200);
        dialog.scene = sceneLike(modal, content);
        dialog.setOwner(Window.of(modal)).setModal(true).show();
    });

    // One that asks before it closes, as an editor with unsaved changes does
    auto asking = new Button("Open a window that asks before closing");
    asking.setOnAction({
        auto edits = new TextArea().prefHeight(120);
        edits.setText("Change this, then close the window.");
        const original = edits.text;
        auto content = new Column().spacing(12).padding(24)
            .add(new Label("Unsaved changes").style("font-size: 18px; font-weight: bold;"))
            .add(edits);
        auto w = new Window("Unsaved changes").setSize(420, 300);
        w.scene = sceneLike(asking, content);
        w.onCloseRequest({
            if (edits.text == original)
                return true;
            new Dialog("Close without saving?")
                .text("The changes will be lost.")
                .addButton("Keep editing", null, ButtonKind.cancel)
                .addButton("Close anyway", { report("Closed without saving"); w.close(); }, ButtonKind.default_)
                .show(edits);
            return false;
        });
        w.show();
    });

    // Menus longer than the window, or near its edges: they go past them, in windows of their own
    auto long_ = new ContextMenu();
    foreach (i; 1 .. 41)
        long_.add(new MenuItem(format!"Item %s"(i), reportKey(report, format!"item %s"(i))));
    auto longButton = new MenuButton("A long menu").menu(long_);
    string[] places = ["Aberdeen", "Bath", "Belfast", "Birmingham", "Brighton", "Bristol", "Cambridge", "Cardiff",
                       "Carlisle", "Chester", "Durham", "Edinburgh", "Exeter", "Glasgow", "Inverness", "Leeds",
                       "Liverpool", "London", "Manchester", "Newcastle", "Norwich", "Oxford", "Plymouth", "York"];
    auto place = new ComboBox(places).promptText("Choose a city");
    place.selectedIndexProperty.addListener((int was, int now) { report("City: " ~ place.value); });
    auto small = new Button("Make this window small");
    small.setOnAction({
        auto w = Window.of(small);
        if (w && w.nativeWindow)
        {
            import sdl : SDL_RestoreWindow, SDL_SetWindowSize;
            SDL_RestoreWindow(w.nativeWindow);
            SDL_SetWindowSize(w.nativeWindow, 700, 420);
        }
    });

    return page("Windows", "An app can have as many windows as it likes, each with a scene of its own, all run by "
                ~ "the one App. Menus and drop-downs are windows too, over the one they're for, so a long one "
                ~ "isn't cut off at that window's edge.")
        .add(section("More windows", row(another)))
        .add(section("A modal window", row(modal)))
        .add(section("Asking before closing", row(asking)))
        .add(section("Menus past the window's edges",
            new Column().spacing(10).fillWidth(false)
                .add(new Label("Make the window small, scroll so these are near its bottom, and open them.").wrapText(true))
                .add(row(small, longButton, place))));
}

/// A made-up person, for the table.
struct Person
{
    string name, city, email;
    int age;
}

/// A list cell with an icon before the text: what a cell factory makes.
class FileCell : ListCell!string
{
    this()
    {
        add(new Icon("text-x-generic-symbolic"));
    }
}

/*
    Desktop notifications: shown by the desktop, outside the window, in a bubble and its list of
    them. What's done with one -- clicked, a button pressed, dismissed -- comes back to the app, and
    is reported along the bottom.
*/
Widget notificationsPage(Report report)
{
    int shown;

    // One to try: its title and text, how much it matters, and buttons and an icon, or not
    auto title = new TextField("Hello from Mayfair");
    auto text = new TextField("This is a desktop notification.");
    auto urgency = new ComboBox(["Low", "Normal", "Critical"]).selectedIndex(1);
    auto withButtons = new CheckBox("With buttons").selected(true);
    auto withIcon = new CheckBox("With an icon").selected(true);
    auto show = new Button("Show").defaultButton(true).graphic(new Icon("preferences-system-notifications-symbolic"));
    show.setOnAction({
        const n = ++shown;
        auto note = new Notification(title.text).text(text.text).urgency(cast(Urgency) urgency.selectedIndex)
            .onClicked({ report(format!"Notification %s clicked"(n)); })
            .onClosed({ report(format!"Notification %s closed"(n)); });
        if (withButtons.selected)
            note.action("Reply", { report(format!"Reply pressed on notification %s"(n)); })
                .action("Mark as read", { report(format!"Mark as read pressed on notification %s"(n)); });
        if (withIcon.selected)
            note.icon("mail-unread");
        note.show();
        report(format!"Notification %s shown"(n));
    });
    auto form = new Grid().columnGap(12).rowGap(8).maxWidth(520);
    form.add(new Label("Title"), 0, 0);
    form.add(title, 1, 0);
    form.add(new Label("Text"), 0, 1);
    form.add(text, 1, 1);
    form.add(new Label("Urgency"), 0, 2);
    form.add(urgency, 1, 2);
    form.column(1).grow(1);

    // One that's updated where it is, as a copy's progress would be, then taken away by the app
    Notification copying;
    int done;
    auto step = new Button("Start copying");
    auto stop = new Button("Close it").disable(true);
    step.setOnAction({
        // A new one to start with, and once the last is done; otherwise the same one, further on
        if (!copying || done >= 100)
        {
            copying = new Notification("Copying photos").icon("edit-copy").urgency(Urgency.low)
                .onClosed({ report("The copying notification closed"); });
            done = 0;
        }
        else
            done += 25;
        copying.text(done < 100 ? format!"%s%% done"(done) : "All done").show();
        step.setText(done < 100 ? "Next step" : "Start again");
        stop.setDisable(false);
        report(done < 100 ? format!"Copying: %s%%"(done) : "Copying: done");
    });
    stop.setOnAction({
        if (copying)
            copying.close();
        copying = null;
        step.setText("Start copying");
        stop.setDisable(true);
    });

    return page("Notifications", "Shown by the desktop, outside the window, even when you're looking at "
                ~ "something else. On Linux and the BSDs they go to the desktop's notification service over "
                ~ "D-Bus, or to the portal from a Flatpak; there are none on other platforms yet.")
        .add(section("A notification", new Column().spacing(12)
            .add(form)
            .add(row(withButtons, withIcon))
            .add(show)))
        .add(section("Updated in place", new Column().spacing(8)
            .add(new Label("Each step updates the same notification, rather than showing another.").wrapText(true))
            .add(row(step, stop))));
}

/*
    Dropping files and text from other apps: a drop zone that lights up as something's dragged
    over it, and lists what's dropped on it.
*/
Widget dragDropPage(Report report)
{
    auto sheet = stylesheet!(`
        .drop-zone { background-colour: var(--field-border), var(--field); background-insets: 0, 1;
                     background-radius: 12, 11; padding: 24; }
        .drop-zone:drag-over { background-colour: var(--accent), var(--field); background-insets: 0, 2; }
    `);

    auto dropped = new Column().spacing(4);
    auto hint = new Label("Drag files from your file manager, or text from another app, and drop them here");
    auto zone = new Column().spacing(8).alignment(Pos.centre).prefSize(480, 140).styleClass("drop-zone")
        .add(new Icon("document-send-symbolic").iconSize(32)).add(hint);
    zone.onDragEntered((ref e) { hint.setText("Let go to drop it"); })
        .onDragExited((ref e) {
            hint.setText("Drag files from your file manager, or text from another app, and drop them here");
        })
        // What's dragged is only known as it's dropped, so the zone takes anything, as a copy
        .onDragOver((ref e) {
            e.acceptTransferModes(TransferMode.copy);
            e.consume();
        })
        .onDragDropped((ref e) {
            while (dropped.children.length)
                dropped.remove(dropped.children[0]);
            foreach (path; e.dragboard.files)
                dropped.add(row(new Icon("text-x-generic-symbolic"), new Label(path).selectable(true)));
            if (e.dragboard.hasText)
                dropped.add(new Label(e.dragboard.text).wrapText(true).selectable(true));
            report(e.dragboard.hasFiles ? format!"Dropped %s file%s"(e.dragboard.files.length,
                                                                     e.dragboard.files.length == 1 ? "" : "s")
                                        : "Dropped some text");
            e.setDropCompleted(true);
            e.consume();
        });

    auto result = page("Drag & drop", "Any widget can take what's dropped on it, as in JavaFX: onDragOver "
                       ~ "accepts the drag, and onDragDropped is given the files or text. A drop target is "
                       ~ ":drag-over to a stylesheet while something's dragged over it.")
        .add(section("A drop zone", zone))
        .add(section("Dropped", dropped));
    result.stylesheets.add(sheet);
    return result;
}

Widget listsPage(Report report)
{
    // Ten thousand items, of which only those in view are ever made
    string[] files;
    foreach (i; 0 .. 10_000)
        files ~= format!"Document %05d.txt"(i);
    // As a file manager's: Ctrl and Shift select more than one
    auto list = new ListView!string(files).prefSize(300, 260).selectionMode(SelectionMode.multiple);
    list.cellFactory({ return cast(ListCell!string) new FileCell; });
    list.onSelectionChanged({
        const n = list.selectedIndices.length;
        report(n == 1 ? "Selected " ~ list.selectedItem : format!"%d selected"(n));
    });
    list.onActivate((int i) { report("Opened " ~ files[i]); });

    // A table of made-up people, sortable by any column
    static immutable firsts = ["Ada", "Alan", "Grace", "Linus", "Margaret", "Dennis", "Barbara", "Ken", "Frances", "Tim"];
    static immutable lasts = ["Lovelace", "Turing", "Hopper", "Torvalds", "Hamilton", "Ritchie", "Liskov", "Thompson",
                              "Allen", "Berners-Lee"];
    static immutable cities = ["London", "Cambridge", "Leeds", "Edinburgh", "Bath", "York", "Bristol", "Oxford"];
    Person[] people;
    foreach (i; 0 .. 5_000)
    {
        const first = firsts[(i * 7) % firsts.length], last = lasts[(i * 3 + i / 10) % lasts.length];
        people ~= Person(first ~ " " ~ last, cities[(i * 5 + 1) % cities.length],
                         format!"%s.%s%d@example.com"(first, last, i), 18 + (i * 37) % 70);
    }
    auto table = new TableView!Person(people).prefSize(560, 300);
    // Names and emails are the text worth copying a piece of, so those can be selected in
    table.add(new TableColumn!Person("Name", (Person p) => p.name).selectable(true))
         .add(new TableColumn!Person("Age", (Person p) => format!"%d"(p.age)).alignment(Alignment.end))
         .add(new TableColumn!Person("City", (Person p) => p.city))
         .add(new TableColumn!Person("Email", (Person p) => p.email).selectable(true));
    table.selectedIndexProperty.addListener((int was, int now) {
        if (now >= 0)
            report(format!"%s, %d, of %s"(table.selectedItem.name, table.selectedItem.age, table.selectedItem.city));
    });
    table.onActivate((int i) { report("Opened " ~ people[i].name); });

    // A made-up disk as deep as you like: each folder's contents made the first time it's opened
    TreeItem!string folder(string name, int depth)
    {
        return new TreeItem!string(name).icon("folder-symbolic").childrenLoader({
            TreeItem!string[] inside;
            foreach (i; 0 .. 4)
                inside ~= folder(format!"Folder %d.%d"(depth + 1, i + 1), depth + 1);
            foreach (i; 0 .. 12)
                inside ~= new TreeItem!string(format!"File %d.%02d.txt"(depth + 1, i + 1)).icon("text-x-generic-symbolic");
            return inside;
        });
    }
    auto disk = new TreeItem!string("Home").icon("user-home-symbolic")
        .add(folder("Documents", 0), folder("Music", 0), folder("Pictures", 0))
        .add(new TreeItem!string("readme.txt").icon("text-x-generic-symbolic"));
    auto tree = new TreeView!string(disk).prefSize(320, 300).showRoot(false);
    tree.onSelectionChanged({ if (auto item = tree.selectedItem) report("Selected " ~ item.value); });
    tree.onActivate((TreeItem!string item) { if (item.isLeaf) report("Opened " ~ item.value); });

    return page("Lists & tables", "A list or a table makes only the rows in view, however many items it has, "
                ~ "and gives rows that scroll out of view to those scrolling in. Click a table's header to sort "
                ~ "by it, click again for the other way, and drag its right edge to size the column. In the list, "
                ~ "Ctrl+click and Shift+click select more than one, as do Shift and Ctrl with the arrows, and Ctrl+A. "
                ~ "Ctrl+C, or Copy on a right click, copies the selected rows; a table's come out tab-separated, "
                ~ "ready for a spreadsheet. Drag across a name or an email to select and copy just that.")
        .add(section("A list of ten thousand, with a cell of its own, selecting any number", list))
        .add(section("A table of five thousand people", table))
        .add(section("A tree, each folder made the first time it's opened", tree));
}

Widget stylingPage(Report report)
{
    auto sheet = stylesheet!(`
        .danger { --base: #dc2626; --hover-base: #ef4444; --pressed-base: #b91c1c; colour: white; }
        .success { --base: #16a34a; --hover-base: #22c55e; --pressed-base: #15803d; colour: white; }
        .pill { background-radius: 16, 14; padding: 6 18; }
        .card { background-colour: var(--field); background-radius: 12; border-colour: var(--field-border);
                border-width: 1; border-radius: 12; padding: 16; }
        .purple { --accent: #7c3aed; --default-base: #7c3aed; --default-hover-base: #8b5cf6;
                  --default-pressed-base: #6d28d9; }
    `);

    auto themed = new Column().spacing(10).styleClass("card", "purple")
        .add(new Label("Everything in here has its --accent set to purple, from one rule."))
        .add(row(new Button("Default").defaultButton(true), new CheckBox("Checked").selected(true),
                 new Slider(0, 100, 60).prefWidth(160)));

    auto result = page("Styling", "Styles come from stylesheets, compiled into the app, in CSS with names of "
                       ~ "Mayfair's own. The theme's colours are variables, like --accent and --base, so one rule "
                       ~ "recolours everything that uses them. Use the switch at the top for dark.")
        .add(section("Classes that recolour a button", row(
            new Button("Delete").styleClass("danger").graphic(new Icon("user-trash-symbolic"))
                .onAction({ report("Deleted (not really)"); }),
            new Button("Confirm").styleClass("success").onAction({ report("Confirmed"); }),
            new Button("Pill").styleClass("pill"))))
        .add(section("Variables for part of the tree", themed))
        .add(section("An inline style", row(
            new Label("Just this label").style("colour: var(--accent); font-size: 18px; font-style: italic;"))));
    result.stylesheets.add(sheet);
    return result;
}

Widget propertiesPage()
{
    auto first = new TextField("Ada");
    auto last = new TextField("Lovelace");
    auto full = new Label("");
    // A label bound to two fields: it follows them, with no handler anywhere
    full.textProperty.bind(binding(() => first.text ~ " " ~ last.text, first.textProperty, last.textProperty));

    auto slider = new Slider(0, 100, 30).prefWidth(240);
    auto mirror = new Slider(0, 100, 30).prefWidth(240);
    mirror.valueProperty.bindBidirectional(slider.valueProperty);

    auto enable = new CheckBox("Enable the button");
    auto button = new Button("Only when ticked");
    button.disableProperty.bind(enable.selectedProperty.not);

    return page("Properties", "Every setting is a property, which can be listened to and bound. Bound, a "
                ~ "property follows another -- or several, through map and the rest -- and two can be bound "
                ~ "both ways.")
        .add(section("A label following two fields", new Column().spacing(8)
            .add(row(new Label("First"), first, new Label("Last"), last))
            .add(row(new Label("Full name:"), full))))
        .add(section("Two sliders bound both ways", new Column().spacing(8).add(row(slider)).add(row(mirror))))
        .add(section("Disabled while unticked", row(enable, button)));
}
