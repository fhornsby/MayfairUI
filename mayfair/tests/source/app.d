import core.stdc.stdlib : exit;
import std.format : format;
import std.stdio : writefln;
import harness;
static import tests.buttons, tests.focus, tests.textinput, tests.textfield, tests.properties, tests.scrolling, tests.styling, tests.wrapping, tests.toggles, tests.controls, tests.images, tests.containers, tests.gallery, tests.tabs, tests.popups, tests.lists, tests.titlebar, tests.files, tests.canvas, tests.web, tests.strings, tests.subpixel, tests.windows, tests.notifications, tests.dragdrop, tests.gpuview, tests.textview, tests.splitpane, tests.actions, tests.clipboard, tests.adaptive, tests.pickers, tests.constraints;

/*
    Runs every end-to-end test, one window at a time, and exits non-zero if any failed.

        cd tests && dub run
        MAYFAIR_TESTS=popups dub run       only those whose names start with "popups"
*/
void main(string[] args)
{
    if (args.length > 1 && args[1] == "--accessibility-app")
        return accessibilityApp(); // for accessibility/run.sh, which checks it from outside

    // The window buttons the title bar tests expect, whatever this machine's desktop has: GNOME's
    // own layout, read from gsettings where it's installed, has no maximise button
    import std.process : environment;
    environment["MAYFAIR_BUTTON_LAYOUT"] = ":minimize,maximize,close";
    // Every frame drawn in part checked against it drawn whole: a test whose differ fails
    // (see harness.run). MAYFAIR_DAMAGE_CHECK=dir writes the frames that differ there.
    if (environment.get("MAYFAIR_DAMAGE_CHECK") is null)
        environment["MAYFAIR_DAMAGE_CHECK"] = "1";

    tests.buttons.clicking();
    tests.focus.keyboardDisableRemove();
    tests.textinput.textAndDrawOrder();
    tests.textfield.editing();
    tests.textfield.undoRedo();
    tests.textfield.mouse();
    tests.textfield.rightToLeft();
    tests.textfield.password();
    tests.textfield.contextMenu();
    tests.textfield.selectableLabel();
    tests.textfield.styledLabel();
    tests.properties.bindings();
    tests.properties.textFieldText();
    tests.properties.layout();
    tests.properties.preferredSizes();
    tests.properties.rootAndAdd();
    tests.properties.changingRoot();
    tests.properties.readOnly();
    tests.scrolling.wheel();
    tests.scrolling.keyboard();
    tests.scrolling.bars();
    tests.scrolling.momentum();
    tests.scrolling.gestures();
    tests.scrolling.hiddenAndStill();
    tests.scrolling.hiddenNotDrawnAgain();
    tests.splitpane.splitPane();
    tests.actions.actions();
    tests.styling.cascade();
    tests.styling.states();
    tests.styling.lookups();
    tests.styling.theme();
    tests.styling.transitions();
    tests.styling.colourSchemes();
    tests.wrapping.labels();
    tests.wrapping.besideAButton();
    tests.wrapping.cutShortInARow();
    tests.toggles.checkBoxes();
    tests.toggles.radioGroup();
    tests.toggles.switches();
    tests.pickers.calendar();
    tests.pickers.datePicker();
    tests.pickers.colourChooser();
    tests.constraints.layout();
    tests.constraints.view();
    tests.toggles.toggleButtons();
    tests.controls.sliders();
    tests.controls.progressBars();
    tests.controls.textAreas();
    tests.images.imageViews();
    tests.images.icons();
    tests.images.sharedIcons();
    tests.images.lottie();
    tests.images.lottieSlots();
    tests.canvas.drawing();
    tests.canvas.painting();
    tests.gpuview.drawing();
    tests.web.pages();
    tests.web.files();
    tests.containers.stacks();
    tests.containers.docks();
    tests.containers.grids();
    tests.tabs.tabPanes();
    tests.tabs.navigationLists();
    tests.tabs.reordering();
    tests.popups.placing();
    tests.popups.menus();
    tests.popups.menuBars();
    tests.popups.comboBoxes();
    tests.popups.longMenus();
    tests.popups.dialogs();
    tests.popups.tooltips();
    tests.popups.visibility();
    tests.popups.windowed();
    tests.files.fileChoosers();
    tests.notifications.desktopNotifications();
    tests.dragdrop.dropping();
    tests.dragdrop.inApp();
    tests.dragdrop.draggable();
    tests.dragdrop.out_();
    tests.clipboard.formats();
    tests.lists.listViews();
    tests.lists.listScrolledBeforeLayout();
    tests.lists.tableViews();
    tests.lists.tableCopying();
    tests.lists.listCopying();
    tests.lists.multipleSelection();
    tests.lists.treeViews();
    tests.titlebar.titleBars();
    tests.titlebar.sidebarGlass();
    tests.adaptive.breadcrumbs();
    tests.adaptive.squeezedTitleBar();
    tests.adaptive.mediaWidth();
    tests.adaptive.dynamicSidebar();
    tests.textview.editing();
    tests.textview.pointer();
    tests.textview.finding();
    tests.textview.bigFile();
    tests.textview.wrapping();
    tests.textview.bigWrapped();
    tests.textview.draggingText();
    tests.windows.secondWindow();
    tests.windows.modalWindow();
    tests.windows.minimumSize();
    tests.gallery.navigation();
    tests.strings.translations();
    tests.subpixel.behindText();

    writefln("%s passed, %s failed checks", passedCount, failedChecks);
    exit(failedChecks ? 1 : 0);
}

/// A window for accessibility/check.py to inspect over AT-SPI: stays up until it's killed.
void accessibilityApp()
{
    import mayfair;
    auto root = new Column().padding(16).spacing(12).fillWidth(false);
    auto status = new Label("Not pressed");
    auto button = new Button("Press me");
    button.onAction({ status.setText("Pressed"); });
    auto disabled = new Button("Disabled").disable(true);
    auto rows = new Column();
    foreach (i; 0 .. 15)
        rows.add(new Button(format!"Row %d"(i)));
    auto pane = new ScrollPane(rows).fitToWidth(true).prefSize(200, 120);
    root.add(status).add(button).add(disabled).add(new TextField("abc שלום def")).add(pane)
        .add(new CheckBox("Tick me").selected(true)).add(new RadioButton("Pick me"))
        .add(new TextArea("one\ntwo\nthree").prefRowCount(3)).add(new Slider(0, 100, 30)).add(new ProgressBar(0.5))
        .add(new TabPane().add(new Tab("Alpha", new Label("Alpha's page"))).add(new Tab("Beta", new Label("Beta's page"))))
        .add(new NavigationList().add("Home").add("Away"));
    // A selectable label, which a screen reader reads as text and selects in, and what it says is selected
    auto selectable = new Label("Selectable words\nand a second line").selectable(true);
    auto selected = new Label("Selected: none");
    selectable.selectedTextProperty.addListener((string was, string now) { selected.setText("Selected: " ~ now); });
    root.add(selectable).add(selected);
    auto app = new App("accessibility check");
    app.scene = new Scene(root);
    app.run();
}
