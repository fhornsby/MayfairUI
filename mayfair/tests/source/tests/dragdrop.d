module tests.dragdrop;

import std.algorithm : canFind;
import std.format : format;
import harness;
import mayfair;

/// Dragging files and text in from another app: entered, over and exited as the drag moves over
/// widgets, and dropped -- with everything dropped -- only where a drag over was accepted.
void dropping()
{
    Label zone, plain;
    Column root;
    string[] happened;   // the zone's events, in order
    string[] files;
    string text;
    int rootOvers, rootDrops;
    run("drag and drop: files and text from another app", {
        root = new Column().padding(16).spacing(16).fillWidth(false);
        zone = new Label("Drop here").prefSize(200, 80);
        plain = new Label("Not here").prefSize(200, 80);
        zone.onDragEntered((ref e) { happened ~= "entered"; })
            .onDragExited((ref e) { happened ~= "exited"; })
            .onDragOver((ref e) {
                happened ~= "over";
                if (e.dragboard.hasFiles || e.dragboard.hasText)
                    e.acceptTransferModes(TransferMode.copy);
                e.consume();
            })
            .onDragDropped((ref e) {
                happened ~= "dropped";
                files = e.dragboard.files.dup;
                text = e.dragboard.text;
                e.setDropCompleted(true);
                e.consume();
            });
        // Bubbled to: hears what the zone doesn't consume
        root.onDragOver((ref e) { rootOvers++; })
            .onDragDropped((ref e) { rootDrops++; });
        root.add(zone).add(plain);
        return cast(Widget) root;
    }, (Driver d) {
        Bounds z, p;
        d.ui({ z = zone.boundsInScene; p = plain.boundsInScene; });

        // Two files, dragged over the zone and dropped on it
        d.dragOver(z.centreX, z.centreY);
        d.ui({
            d.expect(happened, ["entered", "over"], "dragged on");
            d.check(zone.draggedOver, "the zone knows it's dragged over");
            d.expect(rootOvers, 0, "the zone consumed over");
        });
        d.dragOver(z.centreX + 5, z.centreY);
        d.dropFiles(z.centreX + 5, z.centreY, "/home/me/a.txt", "/home/me/b c.png");
        d.ui({
            // over as it's dragged there, again as dropFiles moves it there, and again as it's
            // dropped, to see that it's still accepted
            d.expect(happened, ["entered", "over", "over", "over", "over", "dropped", "exited"], "dropped on");
            d.expect(files, ["/home/me/a.txt", "/home/me/b c.png"], "both files, in one drop");
            d.check(text is null, "no text");
            d.check(!zone.draggedOver && !root.draggedOver, "over nothing after");
            d.expect(rootDrops, 0, "the zone consumed dropped");
        });

        // Far more files than the input queue has room for events: each is one SDL event, but the
        // drop takes one place in the queue
        string[] many;
        foreach (i; 0 .. 200)
            many ~= format!"/home/me/photos/%03d.jpg"(i);
        d.dropFiles(z.centreX, z.centreY, many);
        d.ui({
            d.expect(files.length, 200, "every file of a big drop");
            d.check(files.length == 200 && files[0] == many[0] && files[199] == many[199], "in order");
            d.check(!zone.draggedOver, "over nothing after");
        });

        // Text
        happened = null;
        d.dropText(z.centreX, z.centreY, "some words\r\nand more");
        d.ui({
            d.expect(happened, ["entered", "over", "over", "dropped", "exited"], "text dropped");
            d.expect(text, "some words\nand more", "the text, its lines put back together");
            d.check(files.length == 0, "no files");
        });

        // Dropped somewhere that didn't accept it: the root hears over, bubbled, but nothing's dropped
        happened = null;
        d.dropFiles(p.centreX, p.centreY, "/home/me/a.txt");
        d.ui({
            d.check(happened.length == 0, "the zone heard nothing");
            d.check(rootOvers > 0, "over bubbled to the root");
            d.expect(rootDrops, 0, "nothing accepted it, so nothing's dropped");
        });

        // Over the zone, then off it, then out of the window with nothing dropped
        happened = null;
        d.dragOver(z.centreX, z.centreY);
        d.dragOver(p.centreX, p.centreY);
        d.dragLeave();
        d.ui({
            d.expect(happened, ["entered", "over", "exited"], "dragged across and away");
            d.check(!root.draggedOver, "over nothing after");
        });

        // A disabled widget hears nothing
        happened = null;
        d.ui({ zone.disable(true); });
        d.dropText(z.centreX, z.centreY, "ignored");
        d.ui({
            d.check(happened.length == 0, "disabled");
            zone.disable(false);
        });
    });
}

/*
    A drag and drop in the app: started from a widget once a press moves far enough, its content
    known to what it's dragged over, a picture of it following the pointer, dropped where it's
    accepted, and the source told what the drop did. Ctrl makes a move a copy; Escape abandons it;
    let go where nothing takes it and nothing's dropped.
*/
void inApp()
{
    Label source, zone, refuser;
    Column root;
    string[] happened;      // the zone's events
    string[] refuserHeard;
    TransferMode[] done;    // what the source heard it did, each drag
    string dropped;
    Widget heardSource;
    int clicks, detected;
    run("drag and drop: in the app", {
        root = new Column().padding(16).spacing(16).fillWidth(false);
        source = new Label("apple").prefSize(120, 40);
        zone = new Label("Fruit bowl").prefSize(200, 80);
        refuser = new Label("Not fruit").prefSize(200, 80);
        source.onDragDetected((ref MouseEvent e) {
            detected++;
            auto board = source.startDragAndDrop(TransferMode.move, TransferMode.copy);
            board.setContent(new ClipboardContent().putText("apple").put(DataFormat("application/x-fruit"), "1"));
            board.setDragView(new Label("an apple"), 4, 4);
            e.consume();
        });
        source.onDragDone((ref DragEvent e) { done ~= e.transferMode; });
        source.onMouseClicked((ref MouseEvent e) { clicks++; });
        zone.onDragEntered((ref e) { happened ~= "entered"; })
            .onDragExited((ref e) { happened ~= "exited"; })
            .onDragOver((ref DragEvent e) {
                // Known as it's dragged over, unlike a drag from another app
                happened ~= "over:" ~ e.dragboard.text;
                heardSource = e.gestureSource;
                if (e.dragboard.has(DataFormat("application/x-fruit")))
                    e.acceptTransferModes(TransferMode.move, TransferMode.copy);
                e.consume();
            })
            .onDragDropped((ref DragEvent e) {
                dropped = e.dragboard.text;
                happened ~= "dropped";
                e.setDropCompleted(true);
                e.consume();
            });
        refuser.onDragOver((ref DragEvent e) { refuserHeard ~= "over"; e.consume(); })
               .onDragDropped((ref DragEvent e) { refuserHeard ~= "dropped"; });
        root.add(source).add(zone).add(refuser);
        return cast(Widget) root;
    }, (Driver d) {
        Bounds s, z, r;
        d.ui({ s = source.boundsInScene; z = zone.boundsInScene; r = refuser.boundsInScene; });

        // Pressed and moved a little: not yet a drag
        d.press(s.centreX, s.centreY);
        d.move(s.centreX + 2, s.centreY + 1);
        d.ui({ d.expect(detected, 0, "a small movement isn't a drag"); });
        d.move(s.centreX + 10, s.centreY + 4);
        d.ui({
            d.expect(detected, 1, "far enough: detected");
            d.check(source.scene.draggingInApp, "and dragging");
            const popups = source.scene.showingPopups;
            d.check(popups.length == 1 && (cast(Popup) popups[0]).styleClass.contains("drag-view"), "what's dragged follows the pointer");
        });
        // Over what won't take it, then over what will: known as it's dragged
        d.move(r.centreX, r.centreY);
        d.ui({ d.expect(refuserHeard, ["over"], "the refuser asked"); });
        d.move(z.centreX, z.centreY);
        d.ui({
            d.expect(happened, ["entered", "over:apple"], "over the zone, its content known");
            d.check(heardSource is source, "and where it came from");
            d.check(zone.draggedOver, ":drag-over");
            const v = source.scene.showingPopups[0].boundsInScene;
            d.check(abs(v.minX - (z.centreX - 4)) < 1.5f && abs(v.minY - (z.centreY - 4)) < 1.5f,
                    format!"the picture by the pointer: %s, the pointer at %s, %s"(v, z.centreX, z.centreY));
        });
        d.release(z.centreX, z.centreY);
        d.ui({
            d.expect(dropped, "apple", "dropped");
            d.expect(happened[$ - 3 .. $], ["over:apple", "dropped", "exited"]);
            d.expect(done, [TransferMode.move], "the source told it was moved: the first of the zone's the source allows");
            d.expect(clicks, 0, "dragging isn't clicking");
            d.check(!source.scene.draggingInApp && !source.scene.showingPopups.length, "over, and the picture gone");
            d.check(!zone.draggedOver, "nothing dragged over");
        });

        // With Ctrl held, copied
        d.press(s.centreX, s.centreY);
        d.move(s.centreX + 10, s.centreY);
        d.hold(SDL_Keymod.KMOD_LCTRL);
        d.move(z.centreX, z.centreY);
        d.release(z.centreX, z.centreY);
        d.hold(SDL_Keymod.KMOD_NONE);
        d.ui({ d.expect(done[$ - 1], TransferMode.copy, "Ctrl: copied"); });

        // Let go over what refuses it: nothing dropped, and the source told so
        d.press(s.centreX, s.centreY);
        d.move(s.centreX + 10, s.centreY);
        d.move(r.centreX, r.centreY);
        d.release(r.centreX, r.centreY);
        d.ui({
            d.expect(done[$ - 1], TransferMode.none, "refused: nothing done");
            d.check(refuserHeard.length && refuserHeard[$ - 1] != "dropped", "and nothing dropped there");
        });

        // Escape: abandoned, over the zone or not
        const drops = happened.length;
        d.press(s.centreX, s.centreY);
        d.move(s.centreX + 10, s.centreY);
        d.move(z.centreX, z.centreY);
        d.key(SDL_Keycode.SDLK_ESCAPE);
        d.ui({
            d.expect(done[$ - 1], TransferMode.none, "Escape: abandoned");
            d.check(!source.scene.draggingInApp, "and over");
        });
        d.release(z.centreX, z.centreY);
        d.ui({
            d.check(happened[drops .. $] == ["entered", "over:apple", "exited"], format!"nothing dropped: %s"(happened[drops .. $]));
            d.expect(clicks, 0, "nor clicked");
        });

        // A press that moves on something that doesn't drag is still clicked, as before
        int zoneClicks;
        d.ui({ zone.onMouseClicked((ref MouseEvent e) { zoneClicks++; }); });
        d.press(z.centreX, z.centreY);
        d.move(z.centreX + 20, z.centreY);
        d.release(z.centreX + 20, z.centreY);
        d.ui({ d.expect(zoneClicks, 1, "a drag that isn't a drag and drop: still a click"); });
    });
}

/// setDraggable: nothing's dragged until it's asked, then what the widget has to give, or what
/// the app says, with a picture of it -- and off again.
void draggable()
{
    import std.file : tempDir, write;
    import std.path : buildPath;
    ImageView photo;
    Label note, zone;
    Column root;
    string[] files;
    string text;
    bool hadImage;
    TransferMode[] done;
    const path = buildPath(tempDir, "mayfair-draggable.svg");
    write(path, `<svg xmlns="http://www.w3.org/2000/svg" width="300" height="200"><rect width="300" height="200" fill="red"/></svg>`);
    run("drag and drop: setDraggable", {
        root = new Column().padding(16).spacing(16).fillWidth(false);
        photo = new ImageView(new Image(path));
        note = new Label("a note").prefSize(120, 40);
        zone = new Label("Drop here").prefSize(200, 80);
        zone.onDragOver((ref DragEvent e) {
                e.acceptTransferModes(TransferMode.move, TransferMode.copy);
                e.consume();
            })
            .onDragDropped((ref DragEvent e) {
                files = e.dragboard.files;
                text = e.dragboard.text;
                hadImage = e.dragboard.hasImage;
                e.setDropCompleted(true);
                e.consume();
            });
        photo.onDragDone((ref DragEvent e) { done ~= e.transferMode; });
        root.add(photo).add(note).add(zone);
        return cast(Widget) root;
    }, (Driver d) {
        Bounds p, n, z;
        d.ui({ p = photo.boundsInScene; n = note.boundsInScene; z = zone.boundsInScene; });
        void drag(Bounds from)
        {
            d.press(from.minX + 30, from.minY + 20);
            d.move(from.minX + 45, from.minY + 25);
            d.move(z.centreX, z.centreY);
        }

        // Not asked: not dragged
        drag(p);
        d.ui({ d.check(!photo.scene.draggingInApp && !photo.draggable, "nothing's draggable until it's asked"); });
        d.release(z.centreX, z.centreY);

        // An ImageView: its file and its picture, copied, with a smaller picture by the pointer
        d.ui({ photo.setDraggable(true); });
        drag(p);
        d.ui({
            d.check(photo.scene.draggingInApp, "asked: dragged");
            const popups = photo.scene.showingPopups;
            d.check(popups.length == 1, "its picture follows the pointer");
            if (popups.length)
            {
                const v = popups[0].boundsInScene;
                d.check(v.width <= 129 && v.height <= 129, format!"no bigger than a big icon: %s"(v));
                // Pressed 30, 20 into a 300 by 200 picture, shrunk to 128 wide: held 12.8, 8.5 in
                d.check(abs(v.minX - (z.centreX - 12.8f)) < 2 && abs(v.minY - (z.centreY - 8.53f)) < 2,
                        format!"held where it was picked up: %s, the pointer at %s, %s"(v, z.centreX, z.centreY));
            }
        });
        d.release(z.centreX, z.centreY);
        d.ui({
            d.expect(files, [path], "the file it's from");
            d.check(hadImage, "and the picture");
            d.expect(done, [TransferMode.copy], "copied, as none were said");
        });

        // A Label has nothing of its own to give; given a delegate, it drags what that gives
        d.ui({ note.setDraggable(true); });
        drag(n);
        d.ui({ d.check(!note.scene.draggingInApp, "nothing to give: not dragged"); });
        d.release(z.centreX, z.centreY);
        d.ui({ note.setDraggable(() => new ClipboardContent().putText("hello"), TransferMode.move); });
        drag(n);
        d.release(z.centreX, z.centreY);
        d.ui({ d.expect(text, "hello", "what the delegate gave"); });

        // And off again
        text = null;
        d.ui({ note.setDraggable(null); photo.setDraggable(false); });
        drag(n);
        d.release(z.centreX, z.centreY);
        drag(p);
        d.release(z.centreX, z.centreY);
        d.ui({
            d.check(text is null && done.length == 1, "off: not dragged");
            d.check(!note.draggable && !photo.draggable, "and says so");
        });
    });
}

private float abs(float v) { return v < 0 ? -v : v; }

/*
    A drag taken out of the window: handed to the desktop -- here a stand-in for it -- with what's
    dragged in every format, its modes and its picture, once the pointer leaves the window, and
    the picture in the window gone. Dropped on another app, the source hears what it did; brought
    back over the window, it's the app's own again, and dropped there knowing where it's from. A
    drag with nothing on its dragboard -- a tab's -- isn't handed out at all.
*/
void out_()
{
    final class FakeDesktop : DragOutHost
    {
        Offer offer;
        const(TransferMode)[] modes;
        DragImage image;
        void delegate(TransferMode) finished;
        int started;
        bool startDragOut(Offer offer, const(TransferMode)[] modes, DragImage image, void delegate(TransferMode) finished)
        {
            started++;
            this.offer = offer;
            this.modes = modes;
            this.image = image;
            this.finished = finished;
            return true;
        }
    }
    Label source, zone, private_;
    Column root;
    TransferMode[] done;
    string[] dropped;
    FakeDesktop desktop;
    run("drag and drop: out of the window", {
        root = new Column().padding(16).spacing(16).fillWidth(false);
        source = new Label("apple").prefSize(120, 40);
        private_ = new Label("app only").prefSize(120, 40);
        zone = new Label("Fruit bowl").prefSize(200, 80);
        source.onDragDetected((ref MouseEvent e) {
            auto board = source.startDragAndDrop(TransferMode.move, TransferMode.copy);
            board.setContent(new ClipboardContent().putText("apple"));
            board.setDragView(new Label("an apple"), 4, 4);
            e.consume();
        });
        source.onDragDone((ref DragEvent e) { done ~= e.transferMode; });
        private_.onDragDetected((ref MouseEvent e) {
            private_.startDragAndDrop(TransferMode.move); // nothing on it: the app's alone
            e.consume();
        });
        zone.onDragOver((ref DragEvent e) { e.acceptTransferModes(TransferMode.move, TransferMode.copy); e.consume(); })
            .onDragDropped((ref DragEvent e) {
                dropped ~= (e.gestureSource is source ? "from the source: " : "from elsewhere: ") ~ e.dragboard.text;
                e.setDropCompleted(true);
                e.consume();
            });
        root.add(source).add(private_).add(zone);
        return cast(Widget) root;
    }, (Driver d) {
        Bounds s, z, p, w;
        d.ui({
            desktop = new FakeDesktop;
            source.scene.dragOutHost = desktop;
            s = source.boundsInScene;
            z = zone.boundsInScene;
            p = private_.boundsInScene;
            w = root.boundsInScene;
        });
        // Out of the window: handed out
        d.press(s.centreX, s.centreY);
        d.move(s.centreX + 10, s.centreY);
        d.ui({ d.expect(source.scene.showingPopups.length, 1, "in the window, its picture follows the pointer"); });
        d.move(w.maxX + 50, s.centreY);
        d.ui({
            d.expect(desktop.started, 1, "out of the window: handed to the desktop");
            d.check(desktop.offer && desktop.offer.data("text/plain;charset=utf-8") == cast(const(ubyte)[]) "apple"
                    && desktop.offer.data("UTF8_STRING").length, "what's dragged, in each of its names");
            d.expect(desktop.modes, [TransferMode.move, TransferMode.copy]);
            d.check(!desktop.image.empty && desktop.image.hotX == 4 * desktop.image.scale, format!"its picture, the pointer where the source said: %s"(desktop.image.hotX));
            d.check(desktop.image.pixels[desktop.image.width * (desktop.image.height / 2) + desktop.image.width / 2] >> 24 > 0, "drawn");
            d.expect(source.scene.showingPopups.length, 0, "and the window's own picture gone");
        });
        // The desktop has the pointer now: the release went to it. Dropped on another app, moved
        d.release(w.maxX + 50, s.centreY);
        d.ui({ d.check(!done.length, "not over until the desktop says"); desktop.finished(TransferMode.move); });
        d.settle();
        d.ui({
            d.expect(done, [TransferMode.move], "moved, the desktop said");
            d.check(!source.scene.draggingInApp, "and over");
        });

        // Out, and brought back over the window: the app's own again
        d.press(s.centreX, s.centreY);
        d.move(s.centreX + 10, s.centreY);
        d.move(w.maxX + 50, s.centreY);
        d.release(w.maxX + 50, s.centreY);
        d.ui({ d.expect(desktop.started, 2); });
        d.dropText(z.centreX, z.centreY, "apple");
        d.ui({
            d.expect(dropped, ["from the source: apple"], "dropped back in, as though it had never left");
            d.expect(done[$ - 1], TransferMode.move, "and the source told");
            desktop.finished(TransferMode.copy); // the desktop's late word on it
        });
        d.settle();
        d.ui({ d.expect(done.length, 2, "what the desktop says after doesn't count"); });

        // A drag that's the app's alone stays in the window
        d.press(p.centreX, p.centreY);
        d.move(p.centreX + 10, p.centreY);
        d.move(w.maxX + 50, p.centreY);
        d.ui({
            d.expect(desktop.started, 2, "nothing on its dragboard: not handed out");
            d.check(source.scene.draggingInApp, "still the app's");
        });
        d.release(w.maxX + 50, p.centreY);
        d.ui({ d.check(!source.scene.draggingInApp, "let go: over"); });
    });
}
