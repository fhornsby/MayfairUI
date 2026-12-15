# Mayfair

Mayfair is a desktop UI toolkit for the D programming language. It features retained-mode widgets laid out in a tree, styled with CSS, optionally described in XML, and drawn on the GPU with vector graphics.

![Screenshot of the gallery app with avaliable widgets listed](resources/GalleryScreenshot.png)

> **Mayfair is at v0.1.** It's usable, and I am building personal and toy apps with it, but the API is still heavily in development and will have breaking changes. Mayfair is not ready for anything more than simple prototyping and playing with, and definitely not ready for production.
>
> It's also a side project, so updates may be slow and irregular, and it could be dropped
> altogether.

```d
import mayfair;

void main()
{
    auto app = new App("Hello");
    auto greeting = new Label("Hello, world");

    auto column = new Column;
    column.setSpacing(12);
    column.setAlignment(Pos.centre);
    column.add(greeting);
    column.add(new Button("Say hello").onAction({ greeting.setText("Hello from Mayfair"); }));

    app.scene = new Scene(column);
    app.run();
}
```

The same window can be written as a view, with its layout in XML and its behaviour in a class:

```xml
<!-- resources/views/main.xml -->
<Column spacing="12" alignment="centre">
    <Label id="greeting" text="Hello, world"/>
    <Button text="Say hello" onAction="sayHello"/>
</Column>
```

```d
import mayfair;

@View("main.xml")
class Main
{
    @xml Label greeting;

    private void sayHello() { greeting.setText("Hello from Mayfair"); }
}

void main()
{
    auto app = new App("Hello");
    app.scene = new Scene(View.load(new Main));
    app.run();
}
```

The XML is read and compiled into a widget tree at compile time, so a mistake in a view (a misspelt widget, a handler that
doesn't exist) is a compile error, not a crash.

## What's in it

Mayfair builds on other people's libraries for drawing, layout and text (see [Thanks](#thanks)),
and adds the toolkit around them.

- **Widgets:** buttons, check boxes, toggles, switches, text fields and areas, password fields,
  sliders, progress bars, combo boxes, a calendar and a date picker, a colour chooser and picker,
  menus, dialogs, tabs, list, tree and table views (virtualised, so they scale to large data), a
  navigation sidebar, a scroll pane, a split pane, a canvas, images, icons, Lottie animations, and
  LiteWebView for simple HTML.
- **Narrow windows:** `DynamicSidebar` keeps a sidebar beside the page while there's room, and
  below that tucks it away behind a button for the title bar, sliding it out over the page and
  away again at a press outside it, Escape, or a place chosen in it. `Breadcrumbs` shows a path
  as buttons, as many as fit, with the rest behind a "…" menu. What's in the title bar is
  squeezed rather than drawn over its buttons, and the window can't be made narrower than the
  bar needs.
- **GPU views:** `GpuView` is drawn by the app itself, with WebGPU: a 3D view, a CAD model, a
  game. It draws into a texture on the window's own GPU, which goes in the window in its place
  among the other widgets, under what's laid over it, without being copied.
- **Layout:** rows, columns, grids, docks and flexbox (Yoga), and constraints between edges,
  solved with Cassowary (amoeba).
- **Styling:** CSS, with variables, and `@media` rules by colour scheme and by window width
  (`min-width`, `max-width`), which come and go as the window's resized. The default theme follows
  the desktop's light or dark mode, its icon theme, where it puts the title-bar buttons, and how
  it smooths text.
- **Properties:** observable properties that can be listened to, mapped and bound to each other.
- **Actions:** what an app can do -- Save, Undo, Zoom In -- as `Action`s, each with its name, icon,
  shortcut and whether it can be done now. Menu items, buttons and the keyboard share one, so
  greying it out greys out all of them, and its shortcut works in the window, or only in the
  widget it's added to. Toggle actions keep their toggle buttons and check items in step. In a
  view, `action="$save"`.
- **Shortcuts:** a `Shortcut` is a key and its modifiers. There are three ways to make one:
  - typed: `Shortcut(KeyCode.s, Modifier.shortcut)`;
  - written, and checked as it's compiled: `shortcut!"Shortcut+S"`, where a typo is a compile
    error, as it is in a view's `accelerator="..."`;
  - the platform's own: `StandardShortcut.redo` is Ctrl+Shift+Z on Linux, Ctrl+Y on Windows.

  `Shortcut` as a modifier is Ctrl, or Command on macOS, and each shortcut writes itself as the
  platform does in menus.
- **Text:** full Unicode: shaping (HarfBuzz), bidirectional text, line breaking, and
  selectable, copyable labels. A label's text can be styled in parts, as JavaFX's TextFlow's
  can: bold, italic, monospaced, coloured, on a tint, underlined, struck through, or links to
  click (`Label.setStyledText`, with the `TextTag`s a `TextView` uses).
- **Text editing:** `TextView` and `TextBuffer`, as GTK has them. It scales to files of
  hundreds of thousands of lines.
  - Undo and redo.
  - Marks, and tags for colouring and underlining ranges.
  - A gutter of line numbers.
  - Auto-indentation and bracket matching.
  - Find and replace.
  - Soft wrapping (`wrapText`). Lines break between words, as a `Label`'s do, and rows after the
    first are indented as the line is. Only the lines near the view are wrapped exactly, so a
    wrapped file of 100,000 lines opens as quickly as an unwrapped one.
  - Moving and commenting out lines.
  - Input methods.
- **Translation:** an app's strings in `strings.xml`, one entry per language.
- **Drag and drop**, handled as in JavaFX:
  - Within an app: a widget starts a drag in `onDragDetected`, with what's dragged and a picture
    of it that follows the pointer.
  - Or, without a handler, `setDraggable`: off for every widget until the app turns it on.
    `setDraggable(true)` drags what the widget has to give (an `ImageView` its picture and the
    file it came from), and `setDraggable(() => content)` drags whatever the app says. A smaller
    picture of an `ImageView` or `Icon` follows the pointer.
  - The widgets it goes over see what it is, and accept it or not, in `onDragOver`.
  - Where it's dropped hears `onDragDropped`, and the source hears `onDragDone`, saying whether
    it was moved or copied. Ctrl copies; Escape abandons it.
  - Files and text dragged in from other apps are dropped the same way.
  - Out to other apps and the desktop: dragged out of the window, a drag is handed to the
    desktop's own drag and drop, with its picture, behind one interface (`mayfair.dragout`):
    - Wayland, through the compositor's data device: tried on Weston;
    - Windows, through OLE's `DoDragDrop`;
    - macOS, through an `NSDraggingSession`.

    Brought back over the window, it's the app's own again.
  - Built in: tabs dragged into another order (`tabDragPolicy`), and text dragged within and
    between `TextView`s.
- **Clipboard:** text, HTML, files, pictures and an app's own formats, several at once
  (`ClipboardContent`), shared with other apps. Copied files paste in GNOME's and KDE's file
  managers. Cut files paste there too, to be moved (`putFiles(paths, true)`), and
  `Clipboard.filesCut` says whether pasted files were cut. `Image.fromPixels` makes a PNG of
  pixels to copy.
- **Accessibility:** screen readers are told about every widget, through AccessKit.
- **Notifications:** desktop notifications, with buttons, through the freedesktop.org
  notification service (or the desktop portal, in a Flatpak) on Linux and the BSDs.
- **Rendering:** ThorVG on WebGPU (Vulkan or Metal underneath), falling back to OpenGL and then
  to the CPU where the GPU can't. Only what changed is drawn again: a button's hover redraws the
  button, not the window, and only that part goes to the screen -- on Wayland, the compositor's
  told just that part changed (the CPU renderer puts its frames on the window itself there).
  `MAYFAIR_DAMAGE_CHECK=1` draws each such frame whole as well and says where the two differ;
  the end-to-end tests run with it on, and fail a test whose frames differ.
- **Memory:** garbage's collected between frames, so a collection doesn't make a frame late. After
  10 seconds with no input, the app hands back what it's no longer using -- the GC's and malloc's
  free memory -- once, until it's used again: `app.setIdleCleanUp(false)` turns that off, and
  `app.setIdleCleanUp(true, 30.seconds)` waits longer.
- **Themes:** Mayfair's own, and the Candle desktop's (`mayfair.theme.candle`): its palette, its
  traffic lights, and frosted-glass sidebars that run up behind the app's own title bar, which
  follows the sidebar as it's resized, hidden and shown (`TitleBar.sidebar`).
- **Wayland first:** client-side decorations, fractional scaling, and frame pacing to the
  compositor; a touchpad's scrolls told from a wheel's, with a glide once the fingers lift, and its
  pinches and swipes as `GestureEvent`s (`onGesture`).

In packages of their own:

- **Video and audio:** [`mayfair-media`](mayfair-media) has `Media`, `MediaPlayer` and
  `MediaView`, as JavaFX has them, with the controls left to the app to build from Mayfair's
  widgets. [`mayfair-gstreamer`](mayfair-gstreamer) plays them with the system's GStreamer, which
  is LGPL: see its README for what it needs and its licences. A `MediaView` shows any
  `VideoSource`: a player, a camera, or a `VideoFeed` of frames the app makes itself.
- **Cameras:** [`mayfair-camera`](mayfair-camera) has `Camera`, captured with SDL3, and
  `CameraView`. No computer vision: the frames are the app's to do what it likes with.
- **PDFs:** [`mayfair-pdf`](mayfair-pdf) has `PdfDocument`, and `PdfView` to read one in: zoom,
  search, selecting and copying text, links, and a sidebar of thumbnails and contents. Documents
  can be edited and saved: pages rotated, moved, deleted, inserted and cropped; annotations made
  with the view's markup tools; forms filled in; every change undoable. They're read with PDFium
  (BSD), which the package downloads prebuilt as it's built and puts beside the app: one
  dependency, nothing to set up.
- **Code editing:** [`mayfair-code`](mayfair-code) highlights a `TextView` in 25 languages, LaTeX
  among them, as it's edited. It connects the view to language servers (pyright, clangd, rust-analyzer, gopls,
  serve-d, texlab and others), which give errors underlined as you type, completions, hovers, and going
  to a definition. It has no libraries: the servers are separate programs, found on `PATH`.
- **Embedded browser:** [`mayfair-web`](mayfair-web) provides `WebView` on Linux, using
  WPE WebKit for web pages, JavaScript and forms. Depend on `mayfairui:mayfair-web`.
- **Interactive maps:** [`mayfair-maplibre`](mayfair-maplibre) provides `MapView` on Linux,
  using MapLibre Native with a style and tile source chosen by the app. Depend on
  `mayfairui:mayfair-maplibre`.
- **A terminal:** [`mayfair-terminal`](mayfair-terminal), on alacritty_terminal: depend on `mayfairui:mayfair-terminal`.

## Platforms

| Platform | |
|---|---|
| Linux (Wayland and X11) | The main target: developed and tested on (Ubuntu 26.04, GNOME) |
| FreeBSD | A primary intended target, but untested for now |
| macOS and Windows | Not supported, as I can't test on them |

I won't be supporting macOS or Windows directly, but I'm happy to take fixes that get Mayfair
running there. Some parts only work on Linux and the BSDs for now: screen readers are spoken to
through AT-SPI, and the file chooser is the desktop portal's.

An experimental browser build (WebAssembly, through Emscripten) is in [`mayfair/web`](mayfair/web):
[`hello-web`](examples/hello-web) runs in it. It draws on the CPU, and has no LiteWebView,
accessibility, file dialogs, notifications or drag and drop.

What it builds is a folder of static files to serve: `index.html`, `index.js` and `index.wasm`.
The app fills its page, so an `<iframe>` of that page puts it in another site's page, at the
iframe's size. That's a live example in documentation, say:

```html
<iframe src="/examples/hello/index.html" width="760" height="420" loading="lazy"></iframe>
```

- **Size:** each example is about 2.8 MB of WebAssembly gzipped (7.8 MB as it is), so serve it
  compressed. `loading="lazy"` keeps a page of several from fetching those out of sight.
- **Serving:** the files want the `application/wasm` type, which Rack, nginx and most servers
  give `.wasm` already.
- **Browsers:** Chrome 137 and Firefox 131 on, for WebAssembly's newer exceptions.

## Building

Mayfair currently needs LDC 1.41 or later, dub, SDL3, CMake, Meson and a C/C++ compiler; Rust's
cargo too, for `mayfair-terminal`, and for Mayfair itself anywhere but Linux x86_64. DMD 2.111 or
later may work instead of LDC, but is untested, and its code is slower, as its optimiser isn't as
good. GDC can't build Mayfair: its ImportC doesn't run the C preprocessor, so it can't read the
headers the C bindings include. On Ubuntu 26.04 or FreeBSD 14, `setup.sh` installs all of it
and builds the gallery:

```sh
git clone --recurse-submodules https://github.com/fhornsby/MayfairUI.git
cd MayfairUI
./setup.sh
cd examples/gallery && dub run
```

To use Mayfair in an app, depend on it in the app's `dub.json`. The libraries are subpackages
of the `mayfairui` package at the top of the checkout, so name them through it and point at that,
not at their own folders:

```json
"dependencies": {
    "mayfairui:mayfair": { "path": "../MayfairUI" }
}
```

Or fetch it from git, with no checkout of your own:

```json
"dependencies": {
    "mayfairui:mayfair": { "repository": "git+https://github.com/fhornsby/MayfairUI.git", "version": "<commit>" }
}
```

The others (`mayfairui:mayfair-pdf`, `mayfairui:mayfair-media`, `mayfairui:mayfair-gstreamer`,
`mayfairui:mayfair-camera`, `mayfairui:mayfair-code`, `mayfairui:mayfair-terminal`,
`mayfairui:mayfair-web`, `mayfairui:mayfair-maplibre`) are named the same way.

The first build compiles its C and C++ dependencies (`mayfair/vendor/build.sh`), which takes a
few minutes; after that they're only rebuilt when they change.

### Prebuilt native libraries

Each released version of Mayfair (a `v` tag, such as `v0.2.0`) has its native libraries prebuilt
by CI and attached to its GitHub release, for Linux on x86-64 and ARM64 so far. When dub builds a
released version, it downloads the archive for its platform instead of building them, checks it
against the release's `SHA256SUMS`, and unpacks it; then only LDC, dub and SDL3 are needed. A git
checkout, like the one above, builds them from source as before, and so does a release whose
download fails. To choose for yourself:

| | |
|---|---|
| `MAYFAIR_NATIVE=build` | build them from source, whatever the version |
| `MAYFAIR_NATIVE=path/to/archive.zip` | unpack an archive you've downloaded already, offline say |
| `MAYFAIR_NATIVE_URL=https://...` | download from a mirror of the releases |

## Examples

| | |
|---|---|
| [`gallery`](examples/gallery) | Every widget, a page each |
| [`hello-xml`](examples/hello-xml) | Hello world, its window written in XML, with widgets of its own |
| [`hello-web`](examples/hello-web) | The same, in a browser |
| [`markdown-editor`](examples/markdown-editor) | A Markdown editor: a folder's files, a tab per document, and a live preview |
| [`latex-editor`](examples/latex-editor) | OverBrief, a LaTeX editor in the manner of Overleaf: a project's files, the source and the PDF side by side, compiled with latexmk, SyncTeX both ways. Laid out in XML, a view and a module for each part |
| [`code-editor`](examples/code-editor) | A code editor in the Candle theme: a folder's files, a tab per file, highlighting, and language servers for errors, completions and definitions |
| [`pdf-viewer`](examples/pdf-viewer) | A PDF viewer and editor in the Candle theme: markup, signatures, forms, page editing, export and printing |
| [`camera`](examples/camera) | A camera, as a photo booth is: what it sees, mirrored, and a shutter that saves photos to Pictures. Built with `mayfair-camera` |
| [`gpu-cube`](examples/gpu-cube) | A `GpuView`: a lit cube drawn with WebGPU, spinning, and turned by dragging it |
| [`appwrite-todo`](examples/appwrite-todo) | A to-do list stored in Appwrite, with sign-in |
| [`candle-hello`](examples/candle-hello) | An app for the Candle desktop environment (currently unreleased), with a frosted-glass sidebar |

## To do

What's still to be done, that I know of:

**Text**
- Plurals in `strings.xml`, so "1 file" and "3 files" can each be translated. Most languages
  don't count the way English does: French treats 0 as singular, Russian and Polish have three or
  four forms, and Arabic has six.
- Read the display's subpixel layout (RGB, BGR or vertical) from Wayland's `wl_output`, rather
  than assuming RGB.
- At 14px, lowercase letters come out a pixel taller than Zed's, as the hinting rounds their
  height up.
- Choose a default font. IBM Plex Sans is bundled for now, so Mayfair can be compared side by
  side with Zed.
- Justified text: `TextAlignment.justify` lines text up on the left for now.

**Text editing**
- Home and End by wrapped rows. With `wrapText` on, they go to the line's start and end.
- More than one caret, and column selections.
- Right-to-left and mixed-direction lines in `TextView`. They're shaped, but the caret and
  selection only approximate where they should be.
- Screen readers: a `TextView` gives them its text, but not yet line by line, as large texts need.
- Tree-sitter grammars, for highlighting that knows the language's grammar.
- More of the Language Server Protocol: renaming, formatting, quick fixes, signature help, and
  finding references.
- Typing into popups on X11 without a window manager (Xvfb), where they don't get the keyboard.
  Dialogs are used for now.

**GPU views**
- Drawing on a thread of its own, so a heavy scene doesn't hold up the rest of the window.
- In the browser, with its WebGPU, and on the OpenGL renderer without a copy through the CPU:
  there, for now, what's drawn is read back and shown as an image.
- Getting the device back after it's lost (a driver reset, say).

**Video and audio**
- Show frames from a GPU texture shared with the backend, rather than copying each one into an
  image.
- An FFmpeg backend, `mayfair-ffmpeg`, with SDL3 playing the sound.
- Gapless looping, for short clips, with GStreamer's segment seeks.
- Choosing audio and subtitle tracks, the playback rate, and subtitles drawn by Mayfair.
- Loading ahead for a feed: players for the items just off screen, ready before they're scrolled to.
- Test network streams and their buffering, other formats, and macOS and Windows.

**Cameras**
- Recording, to a file, once there's an FFmpeg package to encode with.
- Hearing cameras plugged in and taken out as SDL's events say, rather than looking every second.
- Frames on the GPU, from cameras that give them there, without a copy through the CPU.

**PDFs**
- Redacting, and text boxes edited on the page, in fonts with more than Latin-1.
- Search options: matching case and whole words.
- Printing on Windows, and a print preview.
- Uploading tiles straight to the GPU, rather than through an image.
- Test on macOS, Windows and ARM64, and with PDFs and annotations from more producers.

**Drag and drop**
- Dragging out on Windows and macOS: written and type-checked, but not yet tried on either.
- Dragging out on X11, which needs XDND. A drag there stays in the window.
- Dropped on another Mayfair app (or any SDL one), a drag is always copied, even when the
  widget it's dropped on took it as a move: SDL's side of a drop only ever takes copies.
- Knowing what's dragged in from another app before it's dropped, so a widget can refuse it
  while it's dragged over: SDL only gives the files or text once they're dropped.
- Dragging text in `TextField` and `TextArea`, as `TextView` does.
- Rows dragged into another order in `ListView` and `TreeView`, built in. Apps do it with their
  own cells for now, as the LaTeX editor's file tree does.
- Scrolling a `ScrollPane` when something's dragged near its edge. `TextView` does it.

**Rendering**
- Telling the compositor which part of a frame changed, on the OpenGL and WebGPU renderers: they
  draw only that, but hand over the whole window, as SDL's swap and wgpu's present take no damage.
- WebGPU and OpenGL redraw the whole window, as they always did, while a scene with effects (a
  popup's shadow, a blur) is on screen: effects read round each pixel.
- A change at each end of the window redraws all between them on WebGPU and OpenGL: it's kept as
  one rectangle, where the CPU renderer keeps a list.

**Desktop**
- A settings source for to replace GSettings, reducing dependency on GNOME.

**Platforms**
- Test on FreeBSD, a primary target that's untested so far.
- Give the browser build more than the CPU renderer, and build it in CI, so it can't break
  unnoticed again.
- Notifications on macOS and Windows, which have none yet.

**Building**
- Try building with DMD, which is allowed but untested, and with D front ends older than 2.111
  (LDC 1.41's), to find what really works. 2.106 (LDC 1.36) can't: its ImportC has no
  `#pragma attribute`.

**Before 1.0**
- Audit the code by hand, once a few apps have been built with it (see below).

## Licence

Mayfair is under the [MIT licence](LICENSE), and everything it depends on is under a permissive
licence too: nothing is copyleft, so an app built with it can be statically linked and closed
source.

Static linking does mean an app built with Mayfair has to ship its dependencies' notices:
[`mayfair/THIRD_PARTY_NOTICES.md`](mayfair/THIRD_PARTY_NOTICES.md) has all of them, and
[`mayfair-terminal/THIRD_PARTY_NOTICES.md`](mayfair-terminal/THIRD_PARTY_NOTICES.md) has the
terminal's.

## Thanks

Mayfair stands on a lot of other people's work.

**The libraries it's built on:** [ThorVG](https://www.thorvg.org) draws everything,
[wgpu](https://wgpu.rs) puts it on the GPU, [Yoga](https://yogalayout.dev) lays it out,
[FreeType](https://freetype.org) and [HarfBuzz](https://harfbuzz.github.io) set its text,
[SheenBidi](https://github.com/Tehreer/SheenBidi) and
[libunibreak](https://github.com/adah1972/libunibreak) handle right-to-left text and line breaks,
[amoeba](https://github.com/starwing/amoeba) solves layout constraints,
[litehtml](https://github.com/litehtml/litehtml) lays out HTML, [AccessKit](https://accesskit.dev)
speaks to screen readers, [SDL](https://libsdl.org) opens the windows,
[alacritty_terminal](https://github.com/alacritty/alacritty) runs the terminal, and
[IBM Plex](https://www.ibm.com/plex/) and [DejaVu](https://dejavu-fonts.github.io) are its current default fonts.
And [D](https://dlang.org) and [LDC](https://github.com/ldc-developers/ldc), which it's written in.

**The toolkits it learnt from:** [JavaFX](https://openjfx.io) above all: the scene and its tree
of widgets, styling with CSS, views written in markup, and observable properties are all its
ideas, respelt. [GNOME](https://www.gnome.org) and GTK, for how a Linux app should look and
behave: the default theme, overlay scroll bars, client-side decorations and the icon theme follow
them. [Flutter](https://flutter.dev), for how layout and painting are split. And
[Spring](https://spring.io), for `@autowired`.

## About its development

Mayfair is written with the help of AI (Claude, by Anthropic), and the commits it helped with
say so. Further breaking changes are expected. Once a few apps have been made (to a reasonable production standard), and any bugs or oddities have been worked out, I intend to audit the code by hand. From then on, changes made with AI help are kept small and reviewed one at a time.
