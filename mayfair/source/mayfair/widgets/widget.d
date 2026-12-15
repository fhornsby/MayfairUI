module mayfair.widgets.widget;

import core.atomic : atomicExchange, atomicLoad, cas;
import mayfair.log;
import mayfair.actions : Action;
import mayfair.accessibility;
import mayfair.properties;
import mayfair.renderers.thorvg;
import mayfair.layout;
import mayfair.css;
import mayfair.widgets.scene;
import mayfair.widgets.popup : Popup;
import mayfair.widgets.input;
import mayfair.clipboard : ClipboardContent;
import mayfair.widgets.region;
import mayfair.widgets.styling;
import mayfair.text.raster : Behind;
import mayfair.trace : tracing, trace;

/// Space around the four sides of something, in points: padding inside a widget, or a margin
/// outside it. JavaFX's Insets, in the same order: top, right, bottom, left.
struct Insets
{
    float top = 0, right = 0, bottom = 0, left = 0;

    /// The same on every side.
    this(float all) nothrow @nogc
    {
        top = right = bottom = left = all;
    }

    this(float top, float right, float bottom, float left) nothrow @nogc
    {
        this.top = top;
        this.right = right;
        this.bottom = bottom;
        this.left = left;
    }

    /// `vertical` above and below, `horizontal` either side.
    this(float vertical, float horizontal) nothrow @nogc
    {
        top = bottom = vertical;
        left = right = horizontal;
    }
}

/// A rectangle, in points. JavaFX's Bounds.
/// How many widgets have backdropBlur on, so a window with none needn't look for them.
package(mayfair) __gshared int backdropBlurCount;

struct Bounds
{
    float minX = 0, minY = 0, width = 0, height = 0;

    float maxX() const nothrow @nogc { return minX + width; }
    float maxY() const nothrow @nogc { return minY + height; }
    float centreX() const nothrow @nogc { return minX + width / 2; }
    float centreY() const nothrow @nogc { return minY + height / 2; }

    bool contains(float x, float y) const nothrow @nogc
    {
        return x >= minX && x < maxX && y >= minY && y < maxY;
    }
}

/*
    A widget is a box in the layout (its Yoga node) and something drawn (its ThorVG shape).

    The node exists from the moment the widget is constructed, so a tree can be built, styled and
    rearranged with no window in sight -- which is what lets user code read as a plain expression and
    never mention a context. The shape can't: ThorVG hands out paints only once its engine is running,
    which needs a renderer, which needs a window. So the shape waits for mount(), which Scene calls on
    the whole tree once there's a canvas, and add() calls on a newcomer if the tree is already live.

    What a widget never sees either way is the scale. One transform on the Scene turns points into
    device pixels and its config carries the factor Yoga rounds layout with, so a widget styles,
    lays out and paints in points throughout.

    Its settings are properties, as in JavaFX: `padding` gets one, `padding(Insets(8))` sets it
    and returns the widget as its own type so calls chain, and `paddingProperty` is the property
    itself, to bind or listen to. State it reports rather than takes -- whether it's hovered, has
    focus, is disabled -- is a read-only property: watched and bound to, never set from outside.

    Layout goes through those properties: sizes, padding, margin and grow here, and spacing and
    alignment on the containers (Row, Column). Underneath is Yoga, a flexbox engine, and `node` is
    its node, for the layout they don't cover -- the escape hatch, as overriding layoutChildren()
    is in JavaFX. Anything set there that a property also sets goes with whichever was set last.
*/
class Widget
{
public:
    YGNodeRef node;    /// Yoga's node: see above. For layout the properties don't reach.
    Tvg_Paint shape;   /// Null until mounted.
    Widget parent;     /// Null for a scene's root, and for a tree not yet added to anything.
    Scene scene;       /// Null until mounted.

    this() nothrow @nogc
    {
        node = YGNodeNew(); // on Yoga's default config; mount() re-points it at the scene's
        // Its accessibility node's id: unique for the life of the process, so a screen reader
        // holding one never finds it has come to mean a different widget
        accessibleId = newAccessibleId();
    }

    /*
        The node is the widget's, so it goes when the widget does. That's at the garbage collector's
        convenience, though, which may be on another thread in the middle of the UI thread using
        Yoga, so the node isn't freed here but retired, and freeRetiredNodes() frees it on the UI
        thread at a safe point.

        Each node goes when its own widget does, in whatever order the collector gets to them.
        That's safe because YGNodeFree cuts a node loose from its parent and its children before
        deleting it, and the others are still there to be cut loose from, their widgets having not
        been freed yet. What would not be safe is freeing a whole tree from its root, as the
        children's widgets would then free theirs again.
    */
    ~this() nothrow @nogc
    {
        if (node)
            retireNode(node);
        // Retired after the node, so freed before it -- the list is last in, first out -- which lets
        // the cell go while the node it holds is still there to be cut loose
        if (cellNode)
            retireNode(cellNode);
    }

    /*
        Actions whose shortcuts work while the keyboard's focus is in this widget, or in anything
        in it: on a window's root, anywhere in the window. The nearest to the focus are tried
        first. See mayfair.actions.
    */
    final This addAction(this This)(Action action)
    {
        _actions ~= action;
        return cast(This) this;
    }

    /// ditto
    final void removeAction(Action action)
    {
        foreach (i, a; _actions)
            if (a is action)
            {
                _actions = _actions[0 .. i] ~ _actions[i + 1 .. $];
                return;
            }
    }

    /// ditto
    final inout(Action)[] actions() inout nothrow @nogc { return _actions; }

    /// The widgets below this one, in order.
    final inout(Widget)[] children() inout nothrow @nogc { return _children; }

    /// Adds `child` below this widget, taking it from wherever it was first. Returns this, so calls chain.
    final Widget add(Widget child)
    {
        if (!takesChildren)
            throw new Exception(typeid(this).name ~ " doesn't take children with add(): "
                                ~ "what it holds is its own, or set through a property of its own, like a ScrollPane's content");
        return adopt(child);
    }

    /// Adds `child` below this widget at `index` among its children (the end, if it's past it),
    /// taking it from wherever it was first: JavaFX's `getChildren().add(index, child)`. Returns this.
    final Widget insert(size_t index, Widget child)
    {
        if (!takesChildren)
            throw new Exception(typeid(this).name ~ " doesn't take children with insert(): "
                                ~ "what it holds is its own, or set through a property of its own, like a ScrollPane's content");
        return adopt(child, index);
    }

    /*
        Adds `child` below this widget at `index` (the end, if it's past it), whether or not add()
        would: for a widget adding its own parts, as a button does its label. Returns this.
    */
    protected final Widget adopt(Widget child, size_t index = size_t.max)
    {
        if (child.parent)
            child.parent.remove(child);
        child.parent = this;
        if (index > _children.length)
            index = _children.length;
        _children = _children[0 .. index] ~ child ~ _children[index .. $];
        if (placesChildren)
        {
            // Not in this one's Yoga tree but in a cell of its own, which this one sizes and places
            child.cellNode = YGNodeNewWithConfig(scene ? scene.config : cast(YGConfigRef) YGConfigGetDefault());
            YGNodeInsertChild(child.cellNode, child.node, 0);
            YGNodeSetContext(child.cellNode, cast(void*) this);
            YGNodeSetDirtiedFunc(child.cellNode, &cellDirtied);
            childLayoutChanged();
        }
        else
            YGNodeInsertChild(node, child.node, index);
        placeChild(child);
        childAdded(child);
        invalidateAccessible(); // its list of children changed
        child.refreshDisabled(); // it's disabled now if this is
        if (scene)
            child.mount(scene, childrensLayer, paintAfter(child)); // this tree is already live, so the newcomer has to catch up
        return this;
    }

    /*
        Moves `child`, one of this widget's, to `index` among them, without taking it out: it
        keeps its shapes, hover, press and focus -- a tab dragged along its strip, still being
        dragged. What's drawn over what doesn't change, which only matters for children that
        overlap.
    */
    package(mayfair) final void moveChild(Widget child, size_t index)
    {
        size_t at = size_t.max;
        foreach (i, c; _children)
            if (c is child)
                at = i;
        if (at == size_t.max)
            return;
        auto rest = _children[0 .. at] ~ _children[at + 1 .. $];
        if (index > rest.length)
            index = rest.length;
        if (index == at)
            return;
        _children = rest[0 .. index] ~ child ~ rest[index .. $];
        if (child.cellNode)
            childLayoutChanged();
        else
        {
            YGNodeRemoveChild(node, child.node);
            YGNodeInsertChild(node, child.node, index);
        }
        invalidateAccessible();
    }

    /*
        Takes `child` out from below this widget, and everything below it with it. It keeps its
        node, its children and its handlers, so it can be added again, here or anywhere else; what
        it loses is its shapes, and any hover, press or focus it had.

        The children array is replaced rather than shuffled in place, so a walk over the tree that's
        part way through it -- a handler removing its own widget, say -- carries on over the old one.
    */
    final Widget remove(Widget child)
    {
        foreach (i, c; _children)
        {
            if (c !is child)
                continue;
            if (scene)
            {
                scene.forget(child);
                child.unmount();
            }
            if (child.cellNode)
            {
                YGNodeRemoveChild(child.cellNode, child.node);
                YGNodeFree(child.cellNode);
                child.cellNode = null;
                child.cellX = child.cellY = 0;
                childLayoutChanged();
            }
            else
                YGNodeRemoveChild(node, child.node);
            _children = _children[0 .. i] ~ _children[i + 1 .. $];
            child.parent = null;
            child.placeInParent(); // on its own again, so nothing of this one's placing applies
            child.refreshDisabled(); // no longer disabled by this
            invalidateAccessible();
            childRemoved(child);
            break;
        }
        return this;
    }

    /*
        Layout, JavaFX's Region properties, over Yoga's flexbox.

        A size left at useComputedSize (the default) is worked out from what's inside: a label's
        text, a row's children. Set, prefWidth and prefHeight are the size it asks for, and the
        min and max bound what a parent can make of it when there's more or less room.

        The computed max is where controls and containers differ, as they do in JavaFX. A control
        -- a button, a label -- is as big as it wants to be and no bigger, so a Column's fillWidth
        leaves it its own width and growing in a Row doesn't widen it. A container, or a plain
        Widget, has no limit, and fills whatever it's given. Either can be changed:

            new Button("OK").maxWidth(float.infinity)    // a button as wide as its column
            new Row().maxHeight(Widget.usePrefSize)      // a row that stays its own height

        A text field is between the two, again as JavaFX's is: it stretches along a line but keeps
        its own height.
    */
    enum float useComputedSize = float.nan;       /// JavaFX's Region.USE_COMPUTED_SIZE
    enum float usePrefSize = -float.infinity;     /// JavaFX's Region.USE_PREF_SIZE, for a min or max

    mixin(declareStyleableProperty!(float, "minWidth", "min-width", "float.nan", q{ placeInParent(); }));
    mixin(declareStyleableProperty!(float, "prefWidth", "width", "float.nan", q{ placeInParent(); }));
    mixin(declareStyleableProperty!(float, "maxWidth", "max-width", "float.nan", q{ placeInParent(); }));
    mixin(declareStyleableProperty!(float, "minHeight", "min-height", "float.nan", q{ placeInParent(); }));
    mixin(declareStyleableProperty!(float, "prefHeight", "height", "float.nan", q{ placeInParent(); }));
    mixin(declareStyleableProperty!(float, "maxHeight", "max-height", "float.nan", q{ placeInParent(); }));

    /// Sets the preferred width and height at once. Returns this, so calls chain.
    final This prefSize(this This)(float width, float height)
    {
        setPrefWidth(width);
        setPrefHeight(height);
        return cast(This) this;
    }

    /// Space inside the widget's edges, around what it holds.
    mixin(declareStyleableProperty!(Insets, "padding", "padding", "Insets.init", q{ applyPadding(); }));

    /// The same padding on every side. Returns this, so calls chain.
    final This padding(this This)(float all)
    {
        setPadding(Insets(all));
        return cast(This) this;
    }

    /// Space outside the widget's edges, between it and its neighbours. JavaFX sets this as a
    /// constraint on the parent (HBox.setMargin); here the widget holds it itself.
    mixin(declareProperty!(Insets, "margin", "Insets.init", q{ applyMargin(); }));

    /*
        How much of the spare room along its parent's main axis this widget takes: none by default,
        and in proportion to the others that grow when it's more than that. JavaFX says the same
        with HBox.setHgrow(node, Priority.ALWAYS), which is 1 here.

        It's CSS's `flex: <grow>`, not `flex-grow` on its own, and the difference is the point.
        flex-grow alone starts each widget at its own content size and shares out only what's left,
        so two widgets that both grow come out different sizes as soon as they hold different
        content, and a row of labelled boxes is visibly uneven. Growing here starts them all from
        nothing, so equal shares are equal. For the other behaviour, set flex-grow on `node`.

        As in JavaFX, it's bounded by the max: a button that grows stays its own width unless its
        maxWidth is raised too.
    */
    mixin(declareProperty!(float, "grow", "0", q{ placeInParent(); }));

    /*
        Style: see mayfair.widgets.styling for how it's worked out.

        A widget is selected by its type (`Button`), its style classes (`.button`, and any an app
        adds), its id (`#save`), and its state (`:hover`, `:focused`, `:disabled`...). Its inline
        style, a string of declarations, beats any stylesheet; its own stylesheets style everything
        below it too, on top of the Scene's.

            save.styleClass.add("primary");
            save.id("save").style("colour: red;");
            sidebar.stylesheets.add(stylesheet!(import("sidebar.css")));
    */
    final StyleClassList styleClass() nothrow
    {
        if (!_styleClass)
            _styleClass = new StyleClassList(this);
        return _styleClass;
    }

    /// Adds style classes. Returns this, so calls chain.
    final This styleClass(this This)(string[] names...)
    {
        styleClass.add(names);
        return cast(This) this;
    }

    /// What `#name` selects it by. JavaFX's id.
    mixin(declareProperty!(string, "id", "null", q{ markCssDirty(this, true); }));

    /// Declarations for this widget alone, as a stylesheet's rule would have them:
    /// `padding: 8; colour: red`. JavaFX's style. They beat any stylesheet.
    mixin(declareProperty!(string, "style", "null", q{ parseInlineStyle(); markCssDirty(this, false); }));

    /// Stylesheets for this widget and everything below it. JavaFX's Parent.getStylesheets().
    final StylesheetList stylesheets()
    {
        if (!ownStylesheets)
            ownStylesheets = new StylesheetList({ markCssDirty(this, true); });
        return ownStylesheets;
    }

    /*
        Input. The Scene works out which widget the mouse is over and hands it the event; see
        MouseEvent for how it travels from there. These set what happens when this widget hears
        one, and are for code using the widget. A widget's own behaviour -- a button arming when
        pressed -- goes in handleMouse() instead, which runs after these and only if they didn't
        consume the event, so the app gets the first say.
    */
    final void setOnMousePressed(MouseHandler handler) nothrow @nogc { on(MouseEventType.pressed, handler); }
    final This onMousePressed(this This)(MouseHandler handler) { on(MouseEventType.pressed, handler); return cast(This) this; }
    final void setOnMouseReleased(MouseHandler handler) nothrow @nogc { on(MouseEventType.released, handler); }
    final This onMouseReleased(this This)(MouseHandler handler) { on(MouseEventType.released, handler); return cast(This) this; }
    final void setOnMouseClicked(MouseHandler handler) nothrow @nogc { on(MouseEventType.clicked, handler); }
    final This onMouseClicked(this This)(MouseHandler handler) { on(MouseEventType.clicked, handler); return cast(This) this; }
    final void setOnMouseEntered(MouseHandler handler) nothrow @nogc { on(MouseEventType.entered, handler); }
    final This onMouseEntered(this This)(MouseHandler handler) { on(MouseEventType.entered, handler); return cast(This) this; }
    final void setOnMouseExited(MouseHandler handler) nothrow @nogc { on(MouseEventType.exited, handler); }
    final This onMouseExited(this This)(MouseHandler handler) { on(MouseEventType.exited, handler); return cast(This) this; }
    final void setOnMouseMoved(MouseHandler handler) nothrow @nogc { on(MouseEventType.moved, handler); }
    final This onMouseMoved(this This)(MouseHandler handler) { on(MouseEventType.moved, handler); return cast(This) this; }
    final void setOnMouseDragged(MouseHandler handler) nothrow @nogc { on(MouseEventType.dragged, handler); }
    final This onMouseDragged(this This)(MouseHandler handler) { on(MouseEventType.dragged, handler); return cast(This) this; }

    /*
        Drag and drop: something dragged in from another app -- files off the desktop, text from an
        editor -- coming over this widget, and dropped on it. JavaFX's setOnDrag... handlers: see
        DragEvent. To take a drop, accept it in onDragOver, then read what was dropped in
        onDragDropped.
    */
    final void setOnDragEntered(DragHandler handler) nothrow @nogc { dragHandlers[DragEventType.entered] = handler; }
    final This onDragEntered(this This)(DragHandler handler) { setOnDragEntered(handler); return cast(This) this; }
    final void setOnDragExited(DragHandler handler) nothrow @nogc { dragHandlers[DragEventType.exited] = handler; }
    final This onDragExited(this This)(DragHandler handler) { setOnDragExited(handler); return cast(This) this; }
    final void setOnDragOver(DragHandler handler) nothrow @nogc { dragHandlers[DragEventType.over] = handler; }
    final This onDragOver(this This)(DragHandler handler) { setOnDragOver(handler); return cast(This) this; }
    final void setOnDragDropped(DragHandler handler) nothrow @nogc { dragHandlers[DragEventType.dropped] = handler; }
    final This onDragDropped(this This)(DragHandler handler) { setOnDragDropped(handler); return cast(This) this; }

    /*
        Dragging from this widget, within the app: JavaFX's. When a press on it moves far enough
        to be a drag, it hears dragDetected; to drag something, start a drag and drop there, and
        put what's dragged on the dragboard it gives. Once it's dropped, or abandoned, it hears
        done, saying what the drop did -- move, say, and it's to take away what was dragged.

            row.onDragDetected((ref MouseEvent e) {
                auto board = row.startDragAndDrop(TransferMode.move);
                board.setContent(new ClipboardContent().putText(item.name));
                board.setDragView(new Label(item.name));
                e.consume();
            });
            row.onDragDone((ref DragEvent e) {
                if (e.transferMode == TransferMode.move)
                    items.remove(item);
            });

        Where it can be dropped is up to the widgets it's dragged over: see setOnDragOver.
    */
    final void setOnDragDetected(MouseHandler handler) nothrow @nogc { on(MouseEventType.dragDetected, handler); }
    final This onDragDetected(this This)(MouseHandler handler) { on(MouseEventType.dragDetected, handler); return cast(This) this; } /// ditto
    final void setOnDragDone(DragHandler handler) nothrow @nogc { dragHandlers[DragEventType.done] = handler; } /// ditto
    final This onDragDone(this This)(DragHandler handler) { setOnDragDone(handler); return cast(This) this; } /// ditto

    /*
        Starts a drag and drop from this widget, letting a drop do any of `modes` with what's
        dragged (all three, given none), and gives the dragboard to put it on. Only while a
        dragDetected is going out -- from an onDragDetected handler, or handleMouse hearing one --
        and only once for it: null otherwise.
    */
    final Dragboard startDragAndDrop(TransferMode[] modes...)
    {
        return scene ? scene.beginDragAndDrop(this, modes) : null;
    }

    /*
        Lets this widget be picked up and dragged -- about the app, and out of it, onto the desktop
        or into another app -- without an onDragDetected of its own. Nothing is until it's asked,
        as what can be taken out of an app is the app's to say: a photo viewer's pictures, say,
        but not a banking app's.

            photo.setDraggable(true);   // an ImageView: its picture, and the file it's from
            card.setDraggable(() => new ClipboardContent().putFiles([path]), TransferMode.copy, TransferMode.move);

        Given true, it drags what it has of its own to give (see dragContent): an ImageView its
        picture. Given a delegate, what that gives, asked as the drag starts. A drop may do any of
        `modes` with it -- copy, if none are said, so what's dragged out stays where it was. A
        picture of it follows the pointer where it can draw one (see makeDragView), and
        onDragDone says what the drop did. False, or null, and it can't be dragged again.

        One under it in the tree that's draggable, or does its own dragging, comes first.
    */
    final void setDraggable(bool on, TransferMode[] modes...)
    {
        _draggable = on;
        _dragWith = null;
        _dragModes = modes.dup;
    }

    /// ditto
    final void setDraggable(ClipboardContent delegate() content, TransferMode[] modes...)
    {
        _draggable = content !is null;
        _dragWith = content;
        _dragModes = modes.dup;
    }

    /// Whether it can be dragged: see setDraggable.
    final bool draggable() const nothrow @nogc { return _draggable; }

    /*
        Appearance: JavaFX's Region background and border, and Node opacity and scale. Mostly set
        by the theme's stylesheet; see Background for what a layered one can do.
    */
    mixin(declareStyleableProperty!(Background, "background",
        "background-colour, background-radius, background-insets", "Background.init", q{ syncRegionPaints(); }));
    mixin(declareStyleableProperty!(Border, "border",
        "border-colour, border-width, border-radius, border-insets", "Border.init", q{ syncRegionPaints(); }));

    /// An SVG path to draw the background and border as, stretched to the widget, in place of a
    /// rectangle: JavaFX's shape. See SvgPath. Empty for a rectangle.
    mixin(declareStyleableProperty!(string, "shapePath", "shape", "null", q{ parseShape(); }));

    /*
        Where layer `layer` of its background is drawn, when it's `width` across: the layer's
        insets. As they're styled, unless a widget draws a layer where something else says -- a
        title bar's, over the window's sidebar (see TitleBar.sidebar). What's drawn, what a widget
        has behind it, and the glass blurred behind it (backdropBlur) all come from here.
    */
    Insets backgroundInsets(size_t layer, float width) const nothrow @nogc
    {
        return _background.fills[layer].insets;
    }

    /// How opaque it is, and everything below it, from 0 to 1.
    mixin(declareStyleableProperty!(float, "opacity", "opacity", "1", q{ invalidate(); }));

    /*
        Whether what's behind the window shows through blurred where this is, as through frosted
        glass: Candle's sidebars. `backdrop-blur: true` in CSS. It shows through only a background
        that's partly transparent, and everything under it in the window has to be too: the root's
        background, and the scene's fill. The blur is the compositor's, asked for over Wayland's
        ext-background-effect-v1 (see mayfair.windowing.wayland.blur), and how much it blurs is up to the
        compositor. One that doesn't do it shows the background just translucent.
    */
    mixin(declareStyleableProperty!(bool, "backdropBlur", "backdrop-blur", "false", q{
        backdropBlurCount += _backdropBlur ? 1 : -1;
        invalidate();
    }));

    /// How much bigger it's drawn than it's laid out, about its centre, with everything below it:
    /// a pressed button shrinking slightly, say. Layout doesn't see it.
    mixin(declareStyleableProperty!(float, "scaleX", "scale-x", "1", q{ invalidate(); }));
    mixin(declareStyleableProperty!(float, "scaleY", "scale-y", "1", q{ invalidate(); })); /// ditto

    /// The pointer's shape while it's over this widget, and anything below it that doesn't say
    /// otherwise. A disabled widget shows the default whatever it says.
    mixin(declareStyleableProperty!(Cursor, "cursor", "cursor", "Cursor.inherit"));

    /// Where this widget is in the window, in points from its top left, as it was last drawn: what
    /// the user sees. Empty until it's been drawn. JavaFX's localToScene(getBoundsInLocal()).
    final Bounds boundsInScene() const nothrow @nogc
    {
        if (painted.x != painted.x)
            return Bounds.init; // NaN: never drawn
        return Bounds(painted.x, painted.y, painted.w, painted.h);
    }

    /// Whether the pointer is over this widget, or over anything below it.
    mixin(declareReadOnlyProperty!(bool, "hover", "false", q{ pseudoClassChanged(this, pseudo!"hover", _hover); }, "package"));

    /// Whether something dragged from another app is over this widget, or over anything below it,
    /// as hover is for the pointer. Styled as :drag-over, for a drop target to show it'll take what's
    /// dragged -- though whether it will is up to its onDragOver.
    mixin(declareReadOnlyProperty!(bool, "draggedOver", "false", q{ pseudoClassChanged(this, pseudo!"drag-over", _draggedOver); }, "package"));

    /// Whether the primary button went down on this widget, or on anything below it, and is still down.
    mixin(declareReadOnlyProperty!(bool, "pressed", "false", q{ pseudoClassChanged(this, pseudo!"pressed", _pressed); }, "package"));

    /// Key events go to the widget with focus and bubble up from it. The same rules as the mouse
    /// handlers above apply: the app's handler first, then the widget's own handleKey().
    final void setOnKeyPressed(KeyHandler handler) nothrow @nogc { on(KeyEventType.pressed, handler); }
    final This onKeyPressed(this This)(KeyHandler handler) { on(KeyEventType.pressed, handler); return cast(This) this; }
    final void setOnKeyReleased(KeyHandler handler) nothrow @nogc { on(KeyEventType.released, handler); }
    final This onKeyReleased(this This)(KeyHandler handler) { on(KeyEventType.released, handler); return cast(This) this; }

    /*
        Text. A widget that takes typed text says so with acceptsTextInput(true), and while it has
        focus the window has text input switched on: typed events arrive, carrying the text in
        `character`, and an input method's composition arrives as InputMethodEvents, with its
        candidate window put by the widget. Typed text is not the same as key presses -- one key
        can type nothing, a dead key and a letter can type one character, and an input method
        commits whole words -- so a text field listens to typed events for what to insert, and to
        pressed ones only for editing keys like Backspace and the arrows.
    */
    final void setOnKeyTyped(KeyHandler handler) nothrow @nogc { on(KeyEventType.typed, handler); }
    final This onKeyTyped(this This)(KeyHandler handler) { on(KeyEventType.typed, handler); return cast(This) this; }

    /// Called as an input method composes text, before it's committed. JavaFX's onInputMethodTextChanged.
    final void setOnInputMethodTextChanged(InputMethodHandler handler) nothrow @nogc { inputMethodHandler = handler; }
    final This onInputMethodTextChanged(this This)(InputMethodHandler handler)
    {
        inputMethodHandler = handler;
        return cast(This) this;
    }

    /// The wheel or a touchpad scrolled with the pointer over this widget, or over anything below
    /// it that didn't consume it. JavaFX's onScroll. See ScrollEvent.
    /// Fingers on a touchpad pinching or swiping over this widget, or over anything below it that
    /// didn't consume it. See GestureEvent.
    final void setOnGesture(GestureHandler handler) nothrow @nogc { gestureHandler = handler; }
    final This onGesture(this This)(GestureHandler handler)
    {
        gestureHandler = handler;
        return cast(This) this;
    }

    final void setOnScroll(ScrollHandler handler) nothrow @nogc { scrollHandler = handler; }
    final This onScroll(this This)(ScrollHandler handler)
    {
        scrollHandler = handler;
        return cast(This) this;
    }

    /// Whether this widget takes typed text. Off by default.
    mixin(declareProperty!(bool, "acceptsTextInput", "false"));

    /*
        Focus. One widget in a scene has it, and hears the keyboard first. Tab and Shift+Tab move it
        through the widgets that are focus traversable, in tree order; clicking a control gives it
        focus too. focused() is only true while the window itself has keyboard focus, as in JavaFX,
        so a control can rely on losing it when the user switches away.
    */
    /// Whether Tab can move focus here. Off by default; widgets that take input switch it on.
    mixin(declareProperty!(bool, "focusTraversable", "false", q{ invalidateAccessible(); }));

    /// Whether this widget has focus, and its window has the keyboard.
    mixin(declareReadOnlyProperty!(bool, "focused", "false", q{ pseudoClassChanged(this, pseudo!"focused", _focused); }, "private"));

    /// Whether this is the widget with focus in its scene, whether or not the window has
    /// keyboard focus right now -- which focused() also asks.
    final bool isFocusOwner() nothrow @nogc { return scene && scene.focusOwnerIs(this); }

    /// Whether the widget has focus and should show it: it got it from the keyboard. A control
    /// draws its focus ring by this rather than focused(), so clicking one doesn't ring it.
    mixin(declareReadOnlyProperty!(bool, "focusVisible", "false", q{ pseudoClassChanged(this, pseudo!"focus-visible", _focusVisible); }, "private"));

    /// Takes focus. Does nothing until the widget is in a live scene, or while it's disabled.
    final void requestFocus()
    {
        if (scene && !disabled)
            scene.setFocus(this, false);
    }

    /// Takes focus as the keyboard gives it, ring and all: for a control that moves focus with
    /// keys of its own, as a radio group does with the arrows.
    protected final void requestFocusFromKeyboard()
    {
        if (scene && !disabled)
            scene.setFocus(this, true);
    }

    /*
        Switches this widget and everything below it off, or back on: JavaFX's disable. A disabled
        widget hears no input and can't have focus, and controls draw themselves faded. Disabling a
        row of buttons disables every button in it. This is whether the widget is switched off
        itself; `disabled` is whether it's off at all, by this or by anything above it.
    */
    mixin(declareProperty!(bool, "disable", "false", q{ refreshDisabled(); }));

    /// Whether this widget is switched off, by its own `disable` or an ancestor's. JavaFX's disabled.
    mixin(declareReadOnlyProperty!(bool, "disabled", "false", q{ pseudoClassChanged(this, pseudo!"disabled", _disabled); }, "private"));

    /// Gives this widget its shape and brings everything below it to life. Called by Scene.
    /*
        Accessibility: what this widget is to a screen reader. See mayfair.accessibility.

        Every widget is a node in the accessibility tree, and the kit fills in what it knows --
        where the widget is, what's below it, whether it's disabled, and that it can take focus if
        it's focus traversable. A widget that means something adds the rest in
        describeAccessible(): its name, its text, what it can do. The properties here let code
        using a widget change what it says without subclassing, as JavaFX's do.
    */
    /// What kind of thing this widget is.
    mixin(declareProperty!(AccessibleRole, "accessibleRole", "AccessibleRole.node", q{ invalidateAccessible(); }));

    /// What a screen reader calls this widget, in place of what it would say itself: "Close" for
    /// a button that shows only an ×. Null to go back to that.
    mixin(declareProperty!(string, "accessibleText", "null", q{ invalidateAccessible(); }));

    /// More about this widget than its name, read after it.
    mixin(declareProperty!(string, "accessibleHelp", "null", q{ invalidateAccessible(); }));

    /*
        Whether it's there at all: shown, laid out, clickable, reachable by Tab and a screen reader.
        Not visible, it takes no room, as GNOME's widgets do -- a dialog without text leaves no gap
        where the text would be. Everything below it goes with it. JavaFX's visible, with managed.
    */
    mixin(declareProperty!(bool, "visible", "true", q{ visibilityChanged(); }));

    /// A short line about it, shown when the pointer rests on it, and read out by a screen reader
    /// as its description if accessibleHelp doesn't say otherwise. JavaFX's tooltip.
    mixin(declareProperty!(string, "tooltip", "null", q{ invalidateAccessible(); }));

    /// A menu for it: shown where it's pressed with the secondary button, or below it by the Menu
    /// key or Shift+F10 while it has focus. What's inside it without a menu of its own has its.
    /// Set on a widget with one of its own -- a text field's -- it takes that one's place.
    mixin(declareProperty!(Popup, "contextMenu", "null"));

    /*
        Leaves this widget out of the accessibility tree, and puts its children where it would have
        been. For a widget that's part of how another is drawn rather than a thing in its own
        right: a button's text is its name, not a label inside it.
    */
    mixin(declareProperty!(bool, "accessibleHidden", "false", q{
        invalidateAccessible();
        if (parent)
            parent.invalidateAccessible(); // its children, as a screen reader sees them, changed
    }));

    /// Marks this widget's accessibility node as needing to be sent again, for when something it
    /// says about itself changed -- new text, say. Where it is and what's below it are noticed without being told.
    final void invalidateAccessible() nothrow @nogc
    {
        accessibleDirty = true;
        if (scene)
            scene.accessibilityChanged = true;
    }

    /*
        Gives this widget its shape and brings everything below it to life. Called by Scene.

        Draw order is tree order -- a parent, then its children, then its next sibling -- and it's
        the order the shapes sit in `layer`: the scene's ThorVG scene, or the layer of the nearest
        widget above that gave its children one (see clipChildren). `before` is the shape the new
        ones go in front of, so that a widget added to a live tree is drawn where it sits in the
        tree rather than over everything; null puts them at the end.
    */
    final void mount(Scene scene, Tvg_Paint layer, Tvg_Paint before = null) nothrow
    {
        this.scene = scene;
        this.layer = layer;
        markCssDirty(this, true); // new to this scene's stylesheets
        YGNodeSetConfig(node, scene.config);
        if (cellNode)
            YGNodeSetConfig(cellNode, scene.config);
        // New to this tree, as far as assistive technology is concerned, even if it's been in it before
        accessibleDirty = true;
        scene.accessibilityChanged = true;
        shape = tvg_shape_new();
        if (before)
            tvg_scene_insert(layer, shape, before);
        else
            tvg_scene_add(layer, shape);
        mountBefore = before;
        syncRegionPaints();
        mounted();
        mountBefore = null;
        // Into this one's layer for them, if it made one, where they're all there is
        foreach (child; _children)
            child.mount(scene, childrensLayer, _childLayer ? null : before);
    }

    /// Marks this widget as needing to be drawn again, for when something other than the layout
    /// changed it -- new text, a new colour. Geometry changes are noticed without being told.
    final void invalidate() nothrow @nogc
    {
        repaint = true;
        if (scene)
            scene.paintRequested = true;
    }

    /// Marks this widget and everything below it as needing to be drawn again.
    final void invalidateTree() nothrow @nogc
    {
        repaint = true;
        foreach (child; _children)
            child.invalidateTree();
    }

    /*
        Paints this widget and everything below it. `px`, `py` is the parent's position in points,
        in its layer: Yoga gives a node its position relative to its parent, so the walk down adds
        them up. `sx`, `sy` is how far the layers it's in are scrolled, so where it's seen in the
        window is that much less.

        A widget whose rectangle is unchanged since it was last painted, and which hasn't been
        invalidated, is left alone. For a rounded rect re-appending the geometry would be free, but a
        line of text is hundreds of Bezier segments decomposed out of FreeType, and any repaint
        anywhere in the window comes through here. The walk still has to continue into the children,
        because a parent can keep its own rectangle while a child moves inside it.

        Nor is one painted that's out of view in a layer clipChildren() made -- scrolled well
        past, in a long list or a long conversation -- however it's moved or changed: it's hidden
        instead, and painted once it comes near the view again, as scrolling brings it (`view` is
        what can be seen of the layer it's in, in the window, and unbounded outside any such
        layer). Otherwise everything in a scroll pane would be drawn again every frame that it
        moved as a whole -- a sidebar sliding away beside it, or the window being resized -- seen
        or not, and the more there was in it, the slower that would be.
    */
    final void paintTree(float px, float py, float sx = 0, float sy = 0,
                         float parentOpacity = 1, ref const Tvg_Matrix parentMatrix = identity,
                         Behind base = Behind.init, ref const float[4] view = unbounded) nothrow @nogc
    {
        const w = YGNodeLayoutGetWidth(node);
        const h = YGNodeLayoutGetHeight(node);
        const x = px + layoutX();
        const y = py + layoutY();
        // Not given a size -- it's never been laid out, being in a pane put away, say -- it's no
        // size to fit to. Its size is NaN then, which equals nothing, not even the NaN it was last
        // time: told it, it'd be told again on every pass, and ask to be painted each time.
        if (w == w && h == h)
            laidOut(x, y, w, h);

        // Opacity and scale are the parent's times its own, for every paint of this widget's. Set
        // only when they change, and before paint(), which can then set its own opacities on top.
        const opacity = _visible ? parentOpacity * clamp01(_opacity) : 0; // not visible: drawn clear
        Tvg_Matrix matrix = parentMatrix;
        if (_scaleX != 1 || _scaleY != 1)
        {
            const cx = x + w / 2, cy = y + h / 2;
            const own = Tvg_Matrix(_scaleX, 0, cx * (1 - _scaleX), 0, _scaleY, cy * (1 - _scaleY), 0, 0, 1);
            matrix = multiply(parentMatrix, own);
        }
        const seen = Rect(x - sx, y - sy, w, h);

        // Out of view, and not about to come into it: drawn clear as it is, till it's near enough
        // to be seen. Painted then if it's moved or changed meanwhile, since `drawn` stays where
        // it was. Its children are looked at all the same, as one can be where its parent isn't.
        // Clear rather than hidden, as ThorVG only redraws where a paint was hidden or shown if it's
        // drawn it before; each paint's own opacity is put back as it was.
        if (farFrom(seen, view, matrix) && ownPaintCount() <= culledOpacity.length)
        {
            if (!culled)
            {
                culled = true;
                culledCount = ownPaintCount();
                size_t i;
                forEachOwnPaint((Tvg_Paint p) nothrow @nogc {
                    tvg_paint_get_opacity(p, &culledOpacity[i++]);
                    tvg_paint_set_opacity(p, 0);
                });
            }
            if ((x != culledAt.x || y != culledAt.y || w != culledAt.w || h != culledAt.h)
                && (x != drawn.x || y != drawn.y || w != drawn.w || h != drawn.h))
                invalidateAccessible(); // its bounds, as a screen reader asks for them
            culledAt = Rect(x, y, w, h);
            painted = seen;
            paintChildren(x, y, sx, sy, opacity, matrix, base, view, seen);
            return;
        }
        if (culled)
        {
            culled = false;
            if (ownPaintCount() == culledCount)
            {
                size_t i;
                forEachOwnPaint((Tvg_Paint p) nothrow @nogc { tvg_paint_set_opacity(p, culledOpacity[i++]); });
            }
            else
                appliedOpacity = float.nan; // its paints changed meanwhile: set afresh, and painted
        }

        if (opacity != appliedOpacity || matrix != appliedMatrix)
        {
            appliedOpacity = opacity;
            appliedMatrix = matrix;
            forEachOwnPaint((Tvg_Paint p) nothrow @nogc {
                tvg_paint_set_opacity(p, cast(ubyte)(opacity * 255 + 0.5f));
                tvg_paint_set_transform(p, &matrix);
            });
            repaint = true;
        }

        // What's behind what it holds, for text drawn over it (see behind()): a widget that asked
        // is drawn again when that changes, as a hovered row's background does under its label
        if (readBehind && behindAt(seen, base) != paintedBehind)
            repaint = true;

        // drawn.x starts as NaN, which compares unequal to anything, so the first pass always paints
        // A size of NaN -- not laid out, as above -- is the same size as the NaN it was drawn at
        // last time: compared as numbers, it'd have moved, and be drawn again on every pass.
        const moved = !drawnYet || !same(x, drawn.x) || !same(y, drawn.y) || !same(w, drawn.w) || !same(h, drawn.h);
        if (repaint || moved)
        {
            if (tracing())
                notePaint(this, Rect(x, y, w, h), !repaint);
            paintRegion(x, y, w, h);
            tvg_shape_reset(shape);
            behindSeen = seen;
            behindBase = base;
            readBehind = false;
            paint(x, y, w, h);
            paintedBehind = readBehind ? _behind : Behind.init;
            if (moved)
            {
                invalidateAccessible(); // its bounds
                if (_childClip)
                {
                    tvg_shape_reset(_childClip);
                    const inside = insidePadding(Rect(x, y, w, h));
                    // Rounded as the background's first layer is, less the padding, if it's asked
                    float r = 0;
                    if (_roundedClip && _background.fills.length)
                    {
                        const pad = inside.x - x < inside.y - y ? inside.x - x : inside.y - y;
                        r = _background.fills[0].radii.topLeft - pad;
                        if (r < 0) r = 0;
                    }
                    tvg_shape_append_rect(_childClip, inside.x, inside.y, inside.w, inside.h, r, r, true);
                }
            }
            drawn = Rect(x, y, w, h);
            drawnYet = true;
            repaint = false;
        }
        painted = seen;
        paintChildren(x, y, sx, sy, opacity, matrix, base, view, seen);
    }

    // The children, in view of what this widget lets be seen of them: inside its padding, if it
    // clips them, as well as whatever its own view is
    private void paintChildren(float x, float y, float sx, float sy, float opacity, ref const Tvg_Matrix matrix,
                               Behind base, ref const float[4] view, Rect seen) nothrow @nogc
    {
        float[4] inner = view;
        if (_childClip)
        {
            const r = insidePadding(seen);
            inner = [view[0] > r.x ? view[0] : r.x, view[1] > r.y ? view[1] : r.y,
                     view[2] < r.x + r.w ? view[2] : r.x + r.w, view[3] < r.y + r.h ? view[3] : r.y + r.h];
        }
        foreach (child; _children)
            child.paintTree(x, y, sx + _childOffsetX, sy + _childOffsetY, opacity, matrix, base, inner);
    }

    // Whether `seen`, where a widget is in the window, is too far from `view` to be drawn: further
    // than half the view's size beyond it, which is painted ahead, so that scrolling a little
    // brings in what's already drawn. Never when it's scaled, as the scale moves what's drawn.
    static bool farFrom(Rect seen, ref const float[4] view, ref const Tvg_Matrix matrix) nothrow @nogc
    {
        if (view[0] == -float.infinity || matrix != identity || seen.x != seen.x)
            return false;
        const ahead = (view[3] - view[1]) / 2, beside = (view[2] - view[0]) / 2;
        return seen.y >= view[3] + ahead || seen.y + seen.h <= view[1] - ahead
            || seen.x >= view[2] + beside || seen.x + seen.w <= view[0] - beside;
    }

    static immutable float[4] unbounded = [-float.infinity, -float.infinity, float.infinity, float.infinity];

    /*
        What's drawn behind this widget's content, as far as it's one solid colour: each layer of
        its ancestors' backgrounds and its own that covers its content, where it is in the window,
        and the window's fill under them all. So a title bar's label over the part of the bar
        that's opaque has that colour behind it, though another part is glass. Not known in a
        translucent window -- under frosted glass, say -- unless something opaque is in between,
        nor in a popup with no opaque background of its own. For paint(), for text drawn with
        subpixel antialiasing, which is mixed with what's behind it as it's drawn (see
        mayfair.text.raster); a widget that asks is painted again whenever it changes.

        Only what's in the widget's ancestry is counted, not a sibling it's stacked over: a guess,
        then, but one that's wrong only at the letters' edges.
    */
    final Behind behind() nothrow @nogc
    {
        readBehind = true;
        _behind = behindAt(behindSeen, behindBase);
        return _behind;
    }

    /// How opaque it's drawn, its ancestors' opacity included, as of the last paint. For a widget
    /// setting a paint's opacity of its own in paint(), to multiply by.
    final float effectiveOpacity() const nothrow @nogc { return appliedOpacity; }

    /*
        Scrolls whatever scrolls around this widget -- a ScrollPane, or several one inside another
        -- so that it's in view, or as much of it as fits. Tab does this for the widget it moves
        focus to, and so does a screen reader asking to see one.
    */
    final void scrollIntoView()
    {
        scrollIntoView(Bounds(0, 0, YGNodeLayoutGetWidth(node), YGNodeLayoutGetHeight(node)));
    }

    /// The same for part of it: `rect`, from its top left. A text area's caret, say.
    final void scrollIntoView(Bounds rect)
    {
        for (auto p = parent; p; p = p.parent)
        {
            if (!p._childLayer)
                continue;
            const at = boundsIn(p);
            p.reveal(Bounds(at.minX + rect.minX, at.minY + rect.minY, rect.width, rect.height));
        }
    }

    /// Where this widget is in the coordinates `ancestor`'s children are laid out in: from its top
    /// left, and not moved by its scrolling, though by any scrolling in between.
    final Bounds boundsIn(Widget ancestor) nothrow @nogc
    {
        float x = 0, y = 0;
        for (Widget w = this; w && w !is ancestor; w = w.parent)
        {
            x += w.layoutX();
            y += w.layoutY();
            if (w.parent && w.parent !is ancestor)
            {
                x -= w.parent._childOffsetX;
                y -= w.parent._childOffsetY;
            }
        }
        const w = YGNodeLayoutGetWidth(node), h = YGNodeLayoutGetHeight(node);
        return Bounds(x, y, w, h);
    }

protected:
    /// Called once, as soon as there's a shape. Where anything about a widget's appearance that
    /// doesn't change goes, such as its fill colour. Styling the node doesn't need to wait for this.
    void mounted() nothrow {}

    /// Draws this widget where the layout put it, in points. The shape has been reset, so this only
    /// appends geometry. A widget that draws nothing, like a row that only groups its children,
    /// leaves this alone: an empty path costs nothing to render.
    void paint(float x, float y, float w, float h) nothrow @nogc {}

    /*
        Whether add() can give it children: a container can, where a control keeps its own -- a
        button's label, a scroll pane's view -- or has none, like a label, which Yoga measures
        itself and wouldn't lay children out in. As JavaFX's controls aren't Panes.
    */
    bool takesChildren() const nothrow @nogc { return true; }

    /*
        Whether this widget places its children itself, rather than leaving them to flexbox: a
        Stack or a Grid, which flexbox has no way to say. See CustomLayout, which is how to write
        one. Each child is then laid out in a Yoga tree of its own, in a cell this widget sizes and
        places, so the child's own layout -- a label's text, a row's children -- is Yoga's as ever.
    */
    bool placesChildren() const nothrow @nogc { return false; }

    /// Called when `child` has been taken out from below this widget.
    void childRemoved(Widget child) {}

    /// Called when `child` has been put below this widget, by add() or adopt(), once it's in place.
    void childAdded(Widget child) {}

    /*
        Something to do in the next update, when it's safe to allocate and change properties: for
        a widget that finds out in paint() -- where it can do neither -- that there's work, as a
        text area does that it's been given a new width to wrap to. update() then runs before the
        next layout.
    */
    final void requestUpdate() nothrow @nogc
    {
        updateRequested = true;
        for (auto p = parent; p && !p.cssChildDirty; p = p.parent)
            p.cssChildDirty = true;
        if (scene)
            scene.cssRequested = true;
    }

    /// What requestUpdate() asked for.
    void update() {}

    /*
        Called each time the style pass has restyled this widget, after its styleable properties
        are set: for a widget that reads the stylesheet some other way, as a LottieView looks up
        the colours for its animation's slots. Its variables may have changed with it, or
        with an ancestor's, or with the colour scheme.
    */
    void restyled() {}

    /// computeMaxWidth() or computeMaxHeight() would say something different now: has the parent
    /// place it again, as it does when its max is set.
    final void maxChanged() nothrow @nogc { placeInParent(); }

    /// Whether Tab stops here, of a focus-traversable widget: all of them do, but a radio group
    /// is one stop, the selected one, and the arrow keys move within it.
    bool isTabStop() { return true; }

    /// The max a widget has while maxWidth and maxHeight are left computed: float.infinity for no
    /// limit, which suits a container, or usePrefSize for a control. JavaFX's computeMaxWidth.
    float computeMaxWidth() const nothrow @nogc { return float.infinity; }
    float computeMaxHeight() const nothrow @nogc { return float.infinity; } /// ditto

    /*
        How this widget places `child` in its layout: how much it grows, and whether it stretches
        across. Called when the child is added and when any of its sizes or its grow change; a
        container calls it again for every child when its own settings change. Place the child
        with child.place().

        By default the child grows as it asks and stretches as Yoga's alignItems says. Row and
        Column hold their children to their max, as JavaFX's HBox and VBox do.
    */
    void placeChild(Widget child) nothrow @nogc
    {
        child.place(child._grow, false, false, YGAlignAuto);
    }

    /*
        Whether this widget still shows itself made narrower than it would like: a label does,
        wrapping its text to more lines or cutting it short with an ellipsis. A row with too little
        room for everything in it squeezes these, as JavaFX's HBox shrinks a label towards its min,
        rather than pushing what's beside them on past its end.
    */
    bool squeezable() const nothrow @nogc { return false; }

    /*
        Another shape for this widget to draw with, for when one isn't enough: text in one colour
        over a background in another, or something clipped separately. Call it from mounted(); it
        goes in draw order after the widget's own shape and any added before it, and before its
        children. Like `shape`, it goes when the widget is unmounted, and paint() has to reset it.
    */
    final Tvg_Paint addPaint(Tvg_Paint p = null) nothrow
    {
        if (!p)
            p = tvg_shape_new();
        if (mountBefore)
            tvg_scene_insert(layer, p, mountBefore);
        else
            tvg_scene_add(layer, p);
        extraPaints ~= p;
        return p;
    }

    /*
        Puts this widget's children in a layer of their own, clipped to the inside of its padding:
        what a scroll pane does, so that what's scrolled out of view isn't seen, and can't be
        clicked. Call it from mounted(). The layer goes where addPaint() would put a paint, so
        paints added after it are drawn over the children.

        The children are drawn where the layout puts them, less whatever scrollChildren() says,
        which moves the whole layer at once: scrolling doesn't redraw them. `rounded` rounds the
        clip's corners as the background's are, its first layer's top left radius: a picture in a
        card with round corners has them too.
    */
    final void clipChildren(bool rounded = false) nothrow
    {
        _roundedClip = rounded;
        auto clip = tvg_scene_new(); // holds the clip, so the one inside can move and it stays put
        _childClipHolder = clip;
        _childClip = tvg_shape_new();
        tvg_paint_set_clip(clip, _childClip);
        _childLayer = tvg_scene_new();
        tvg_scene_add(clip, _childLayer);
        addPaint(clip);
    }

    /// Moves this widget's children by `-x`, `-y` from where the layout puts them, all together:
    /// how far it's scrolled. Only for a widget that's called clipChildren().
    final void scrollChildren(float x, float y) nothrow @nogc
    {
        if (x == _childOffsetX && y == _childOffsetY)
            return;
        _childOffsetX = x;
        _childOffsetY = y;
        if (_childLayer)
            tvg_paint_translate(_childLayer, -x, -y);
        // Everything below has moved, as a screen reader sees it: see buildAccessible()
        foreach (child; _children)
            child.invalidateAccessibleTree();
        invalidateAccessible();
        if (scene)
            scene.paintRequested = true;
    }

    /*
        Called on every paint pass, after layout and before paint(), with where the layout put this
        widget, once it's been put somewhere: not for one that's never been laid out. For a widget whose drawing depends on more than its own rectangle -- a scroll pane's
        bars, on how big its content came out -- which can call invalidate() here to be painted.
    */
    void laidOut(float x, float y, float w, float h) nothrow @nogc {}

    /// Whether the point `x`, `y`, in points from the window's top left, is this widget's even
    /// though a child is drawn there: a scroll pane's bar, over its content. Nothing by default.
    bool claimsPoint(float x, float y) nothrow @nogc { return false; }

    /// Scrolls, if this widget scrolls, so that `rect` shows: a rectangle in its children's
    /// coordinates, as childBounds() gives them. See scrollIntoView().
    void reveal(Bounds rect) {}

    /// Called once the shapes are gone, when the widget is removed from a live tree. Where anything
    /// mid-way -- an animation, a half-finished press -- goes back to rest, ready to be added again.
    void unmounted() {}

    /// The same for scrolling: see ScrollEvent.
    void handleScroll(ref ScrollEvent event) {}

    /// The same for a touchpad gesture.
    void handleGesture(ref GestureEvent event) {}

    /// Puts this widget in state `pc`, or takes it out, for selectors that ask about it: a
    /// checked box's `:selected`, say. JavaFX's pseudoClassStateChanged.
    final void pseudoClassStateChanged(PseudoClass pc, bool on) nothrow @nogc
    {
        pseudoClassChanged(this, pc, on);
    }

    /*
        A button somewhere below this widget fired -- `source`, clicked, or pressed with the
        keyboard -- told to each widget above it in turn: for a container that does something
        about a choice made in it, as a DynamicSidebar slides away once a place in it is chosen.
    */
    void descendantFired(Widget source) {}

    /// Tells this widget that `source` fired (see descendantFired): for ButtonBase.
    package(mayfair) final void tellFired(Widget source) { descendantFired(source); }

    /// A widget's own response to the mouse, FLTK's handle(). Runs after any handler the app set
    /// with onMouse...(), unless that consumed the event. Consume what this uses, so it goes no further.
    void handleMouse(ref MouseEvent event) {}

    /// The same for a drag and drop: a text field taking dropped text, say.
    void handleDrag(ref DragEvent event) {}

    /// What setDraggable(true) drags: nothing, unless the kind of widget has something to give.
    /// An ImageView gives its picture, and the file it was read from.
    ClipboardContent dragContent() { return null; }

    /*
        What follows the pointer as it's dragged, made as setDraggable's drag starts: pressed at
        `pressX`, `pressY` in this widget, with the pointer `x`, `y` into what's made, so it's
        held where it was picked up. Nothing, unless the kind of widget can make a picture of
        itself: an ImageView and an Icon can.
    */
    Widget makeDragView(float pressX, float pressY, out float x, out float y) { return null; }

    /// The same for the keyboard, while this widget or something below it has focus.
    void handleKey(ref KeyEvent event) {}

    /// The same for an input method composing text.
    void handleInputMethod(ref InputMethodEvent event) {}

    /// Where the caret is, in points from the widget's left edge, for an input method to put its
    /// candidate window by. Only asked of a widget that accepts text input.
    float textInputCaret() nothrow @nogc { return 0; }

    /*
        Where the text being typed is, in points from the widget's top left, for the input method
        to put its candidate window by: the whole widget unless it says otherwise, as a web page
        does, whose text field is somewhere in it. Return false to keep the whole widget.
    */
    bool textInputBox(out float x, out float y, out float w, out float h) nothrow @nogc { return false; }

    /*
        A key nothing with focus wanted, offered to every enabled widget in the tree until one
        consumes it: FLTK's FL_SHORTCUT. It's for keys that mean something wherever focus is, like
        Enter for a default button.
    */
    void handleShortcut(ref KeyEvent event) {}

    /// Called when focused() or focusVisible() changes.
    void focusChanged() {}

    /*
        The menu it shows on a right click when the app hasn't given it one with contextMenu: a
        text field's Cut, Copy and Paste, say. Asked each time, so it can be made to suit the
        moment, with what can't be done disabled. Null, as most widgets have, for none -- then a
        right click shows the menu of whatever it's inside.
    */
    Popup defaultContextMenu() { return null; }

    /// Called when disabled() changes, whether it was this widget or an ancestor that was switched.
    void disabledChanged() {}

    /// Adds what only this widget knows to its accessibility node: see AccessibleNode. Call
    /// invalidateAccessible() when any of it changes.
    void describeAccessible(ref AccessibleNode node) {}

    /// Whether `id` is a node this widget added below itself with AccessibleNode.addChild(), so
    /// that actions on it come here.
    bool ownsAccessibleNode(ulong id) { return false; }

    /*
        Does what assistive technology asked: JavaFX's executeAccessibleAction. Returns whether it
        did anything. `data` holds whatever the action needs beyond its name, such as the text for
        setValue. A widget that adds an action in describeAccessible() handles it here, and passes
        anything else on to this, which handles requestFocus.
    */
    bool executeAccessibleAction(AccessibleAction action, ref const AccessibleActionData data)
    {
        if (action == AccessibleAction.requestFocus && _focusTraversable)
        {
            requestFocus();
            return true;
        }
        if (action == AccessibleAction.scrollIntoView)
        {
            scrollIntoView();
            return true;
        }
        return false;
    }

package(mayfair):
    /// Paints the tree from here as the scene's top, over `behind`: the window's background.
    final void paintTreeOver(Behind behind) nothrow @nogc
    {
        paintTree(0, 0, 0, 0, 1, identity, behind);
    }

    /// Where an input method should put its candidate window: this widget's rectangle as last
    /// painted, and the caret within it, in points.
    final void textInputArea(out float x, out float y, out float w, out float h, out float caret) nothrow @nogc
    {
        float bx, by, bw, bh;
        if (textInputBox(bx, by, bw, bh))
        {
            x = painted.x + bx;
            y = painted.y + by;
            w = bw;
            h = bh;
        }
        else
        {
            x = painted.x;
            y = painted.y;
            w = painted.w;
            h = painted.h;
        }
        caret = textInputCaret();
    }

package:

    // Style: see mayfair.widgets.styling
    bool cssDirty = true, cssBelow, cssChildDirty; // to restyle: it, what's below it, something below it
    bool updateRequested;                          // see requestUpdate()
    final void runUpdate() { update(); }
    /// The menu a right click on it shows: the app's, or its own.
    final Popup menuForContext() { return _contextMenu ? _contextMenu : defaultContextMenu(); }
    Widget styleOwner;                 // for a popup: what it's shown for, whose variables it takes
    YGNodeRef cellNode;                // the cell it's in, if its parent places its children
    float cellX = 0, cellY = 0;        // where in its parent that cell is
    bool arrangeNeeded = true;         // for a widget that places its children: they need placing again
    bool placingCells;                 // and it's measuring or placing them itself, right now

    /*
        Something about the children of a widget that places them has changed: measure and place
        again. That's done on the next paint pass, so one's asked for -- but this widget isn't
        drawn again for it: what it draws, its background, hasn't changed, and drawn again it's
        a window's worth of pixels for a root, each time a label's text changes. One whose drawing
        follows where its children are invalidates itself when that changes (see TitleBar).
    */
    final void childLayoutChanged() nothrow @nogc
    {
        arrangeNeeded = true;
        if (YGNodeHasMeasureFunc(node)) // as a CustomLayout's has: Yoga marks no other node dirty by hand
            YGNodeMarkDirty(node);
        if (scene)
            scene.paintRequested = true;
    }
    final void runRestyled() { restyled(); }
    final void unmountTree() { unmount(); } // for a Scene letting go of its canvas: see Scene.detach
    ulong pseudoClasses;          // its states, a PseudoClass bit each
    Declared[] declared;          // the declarations that won, by name
    Declaration[] inlineDeclarations; // `style`, parsed
    StylesheetList ownStylesheets;
    TransitionSpec[] transitionSpecs;          // what its `transition` says
    RunningTransition[] runningTransitions;    // those on their way
    bool styled;                               // since it was last added to a scene

    /// Whether it has style class `name`, without making it a list if it has none.
    final bool hasStyleClass(string name) const nothrow @nogc
    {
        return _styleClass && _styleClass.contains(name);
    }

    final const(string)[] styleClassNames() const nothrow @nogc
    {
        return _styleClass ? _styleClass.names : null;
    }

    /// Whether the widget's max is its preferred size, set or computed, across and down.
    final bool widthHeldToPref() const nothrow @nogc
    {
        return (_maxWidth == _maxWidth ? _maxWidth : computeMaxWidth()) == usePrefSize;
    }

    final bool heightHeldToPref() const nothrow @nogc /// ditto
    {
        return (_maxHeight == _maxHeight ? _maxHeight : computeMaxHeight()) == usePrefSize;
    }

    /// Whether the widget's min across is its preferred size: never to be squeezed narrower.
    final bool widthKeptToPref() const nothrow @nogc { return _minWidth == usePrefSize; }

    /*
        Places this widget in its parent's layout, for placeChild(): growing by `grow` along the
        parent's main axis, and stretching across it if `stretchWidth` or `stretchHeight` says so,
        with `alignSelf` as Yoga's for it. `across` is where a stretched widget sits when its max
        stops it short of the parent's width or height: 0 at the start, 0.5 in the middle, 1 at
        the end. Yoga always puts it at the start, so paintTree() moves it (see shortfall()).

        Flexbox won't stretch a child that has a size of its own across, where JavaFX stretches
        anything whose max allows, so a stretched axis leaves Yoga's size auto and makes the
        preferred size the least it can be instead: the container still sizes to fit it, and it
        still fills the container.

        What that can't do is let it be squeezed: JavaFX sizes a container from its children's
        preferred sizes but will shrink a stretched child to its min when the container's made
        smaller, and flexbox has nothing across that says both, as flex-basis and flex-shrink do
        along. So a stretched widget with a preferred size set stays at least that big, unless it
        has a min set too, which it can be squeezed to: a field 420 wide that'll go to 120 in a
        narrow window. One sized from its content, as controls are, has nothing to stay at, and
        shrinks as JavaFX's does.
    */
    final void place(float grow, bool stretchWidth, bool stretchHeight, YGAlign alignSelf,
                     float across = 0) nothrow @nogc
    {
        _acrossX = stretchWidth ? across : 0;
        _acrossY = stretchHeight ? across : 0;
        YGNodeStyleSetFlexGrow(node, grow);
        YGNodeStyleSetFlexShrink(node, grow > 0 ? 1 : 0);
        if (grow > 0)
            YGNodeStyleSetFlexBasis(node, 0);
        else
            YGNodeStyleSetFlexBasisAuto(node);
        YGNodeStyleSetAlignSelf(node, alignSelf);
        applySize(stretchWidth, stretchHeight);
    }

    ulong accessibleId;
    bool accessibleDirty = true; // a new widget has never been described

    /// Describes this widget as an AccessKit node, which the caller takes ownership of. Nodes the
    /// widget adds below itself go straight into `update`.
    final accesskit_node* buildAccessible(accesskit_tree_update* update)
    {
        auto n = accesskit_node_new(toAccessKit(_accessibleRole));
        /*
            Bounds are where it's seen in the window, scrolling and all. AccessKit could take a
            scroll as a transform on the node that scrolls, leaving the bounds below it alone, but
            it only registers with AT-SPI a node that comes into view when that node itself
            changes -- so a row scrolled into view by its pane's transform alone is one a screen
            reader can't reach. So everything below a scrolling widget is sent again as it scrolls
            (see scrollChildren), and AccessKit hides what's out of view as it goes.
        */
        if (painted.x == painted.x) // not NaN: it's been painted, so it's somewhere
            accesskit_node_set_bounds(n, accesskit_rect(painted.x, painted.y,
                                                        painted.x + painted.w, painted.y + painted.h));
        if (_childClip)
            accesskit_node_set_clips_children(n);
        pushAccessibleChildren(n);
        if (disabled)
            accesskit_node_set_disabled(n);
        else if (_focusTraversable)
            accesskit_node_add_action(n, ACCESSKIT_ACTION_FOCUS);
        for (auto p = parent; p; p = p.parent)
        {
            if (p._childClip)
            {
                accesskit_node_add_action(n, ACCESSKIT_ACTION_SCROLL_INTO_VIEW);
                break;
            }
        }

        auto described = AccessibleNode(n, update, painted.x - drawn.x, painted.y - drawn.y);
        try
            describeAccessible(described);
        catch (Exception e)
        {
            // What the widget managed to say before it threw is still better than nothing, and
            // one widget mustn't cost the rest of the tree its update
            logWarning("%.*s.describeAccessible failed: %.*s", cast(int) typeid(this).name.length,
                    typeid(this).name.ptr, cast(int) e.msg.length, e.msg.ptr);
        }
        // The app's words win over the widget's own
        if (_accessibleText.length)
            described.label(_accessibleText);
        if (_accessibleHelp.length)
            described.description(_accessibleHelp);
        else if (_tooltip.length)
            described.description(_tooltip);
        return n;
    }

    /// Whether `id` is this widget's node, or one it added below itself.
    final bool isAccessibleNode(ulong id)
    {
        return id == accessibleId || ownsAccessibleNode(id);
    }

    /// Runs `action` if this widget can: not while it's disabled.
    final bool performAccessibleAction(AccessibleAction action, ref const AccessibleActionData data)
    {
        return !disabled && executeAccessibleAction(action, data);
    }

    /// Adds the ids of the children a screen reader sees, which are those of hidden ones' children
    /// in their place.
    final void pushAccessibleChildren(accesskit_node* n) nothrow @nogc
    {
        foreach (child; _children)
        {
            if (!child._visible)
                continue;
            if (child._accessibleHidden)
                child.pushAccessibleChildren(n);
            else
                accesskit_node_push_child(n, child.accessibleId);
        }
    }


    /// Sets focused() and focusVisible(), and tells the widget if either changed.
    final void setFocusState(bool focused, bool visible)
    {
        if (focused == this.focused && visible == focusVisible)
            return;
        _setFocused(focused);
        _setFocusVisible(visible);
        focusChanged();
    }

    /// Lets this widget hear `event`, unless it's disabled: the app's handler first, then its own.
    final void deliver(ref KeyEvent event)
    {
        if (disabled)
            return;
        if (auto handler = keyHandlers[event.type])
            handler(event);
        if (!event.consumed)
            handleKey(event);
    }

    /// Lets this widget hear `event`, unless it's disabled: the app's handler first, then its own.
    final void deliver(ref InputMethodEvent event)
    {
        if (disabled)
            return;
        if (inputMethodHandler)
            inputMethodHandler(event);
        if (!event.consumed)
            handleInputMethod(event);
    }

    /// Offers `event` as a shortcut to this widget and everything below it, until one consumes it.
    final void offerShortcut(ref KeyEvent event)
    {
        if (_disable)
            return; // and so is everything below
        handleShortcut(event);
        foreach (child; _children)
        {
            if (event.consumed)
                return;
            child.offerShortcut(event);
        }
    }

    /// Adds this widget and those below it that Tab can move focus to, in tree order.
    final void collectTraversable(ref Widget[] into)
    {
        if (_disable || !_visible)
            return;
        if (_focusTraversable && isTabStop)
            into ~= this;
        foreach (child; _children)
            child.collectTraversable(into);
    }

    /*
        The deepest widget at `x`, `y`, in points from the window's top left, or null. It goes by
        where things were last painted, which is where the user saw them when they clicked. Later
        children are drawn over earlier ones, so they're asked first.
    */
    final Widget pick(float x, float y) nothrow @nogc
    {
        if (!_visible)
            return null;
        // A widget that has never been painted has a NaN rectangle, which contains nothing
        const inside = x >= painted.x && x < painted.x + painted.w && y >= painted.y && y < painted.y + painted.h;
        if (inside && claimsPoint(x, y))
            return this;
        if (!_childClip || insidePadding(painted).contains(x, y)) // clipped children can only be hit inside it
            foreach_reverse (child; _children)
                if (auto hit = child.pick(x, y))
                    return hit;
        return inside ? this : null;
    }

    /// Lets this widget hear `event`, unless it's disabled: the app's handler first, then its own.
    final void deliver(ref ScrollEvent event)
    {
        if (disabled)
            return;
        event.x = event.sceneX - painted.x;
        event.y = event.sceneY - painted.y;
        if (scrollHandler)
            scrollHandler(event);
        if (!event.consumed)
            handleScroll(event);
    }

    /// Lets this widget hear `event`, unless it's disabled: the app's handler first, then its own.
    final void deliver(ref GestureEvent event)
    {
        if (disabled)
            return;
        event.x = event.sceneX - painted.x;
        event.y = event.sceneY - painted.y;
        if (gestureHandler)
            gestureHandler(event);
        if (!event.consumed)
            handleGesture(event);
    }

    /// Lets this widget hear `event`, unless it's disabled: the app's handler first, then its own.
    final void deliver(ref DragEvent event)
    {
        if (disabled)
            return;
        event.x = event.sceneX - painted.x;
        event.y = event.sceneY - painted.y;
        if (auto handler = dragHandlers[event.type])
            handler(event);
        if (!event.consumed)
            handleDrag(event);
    }

    /// Lets this widget hear `event`, unless it's disabled: the app's handler first, then its own.
    final void deliver(ref MouseEvent event)
    {
        if (disabled)
            return;
        event.x = event.sceneX - painted.x;
        event.y = event.sceneY - painted.y;
        if (auto handler = mouseHandlers[event.type])
            handler(event);
        if (!event.consumed)
            handleMouse(event);
        if (!event.consumed && event.type == MouseEventType.dragDetected && _draggable)
            startOwnDrag(event);
    }

    // setDraggable's drag, as a dragDetected comes up to it
    private void startOwnDrag(ref MouseEvent event)
    {
        auto content = _dragWith ? _dragWith() : dragContent();
        if (!content)
            return;
        auto board = startDragAndDrop(_dragModes.length ? _dragModes : [TransferMode.copy]);
        if (!board)
            return;
        board.setContent(content);
        // Held where it was picked up, rather than where the pointer's got to since
        const at = scene.pressedAt;
        float x = 0, y = 0;
        if (auto view = makeDragView(at[0] - painted.x, at[1] - painted.y, x, y))
            board.setDragView(view, x, y);
        event.consume();
    }

private:
    struct Rect
    {
        float x = float.nan, y, w, h;
        bool contains(float px, float py) const nothrow @nogc { return px >= x && px < x + w && py >= y && py < y + h; }
    }

    Widget[] _children;
    Rect drawn;        // the rectangle this widget was last painted at, in its layer
    bool drawnYet;     // and whether it has been, since it was last put in a scene
    bool culled;               // drawn clear for being out of view (see paintTree())...
    ubyte[16] culledOpacity;   // ...and its own paints' opacities then, to put back...
    size_t culledCount;        // ...as long as it still has as many
    Rect culledAt;        // where it was, last it was found out of view
    Behind _behind;        // what's behind its content as it's painted: see behind()
    Behind paintedBehind;  // what was, when it was last painted, if it asked
    bool readBehind;       // whether its last paint() asked
    Rect behindSeen;       // where it is in the window, and what's behind the window, for behind()
    Behind behindBase;

    /*
        What's behind the content of this widget, seen at `seen` in the window, with `base` behind
        the window: each layer of each ancestor's background, then its own, that covers it.

        Only the part of it that can show counts: what's inside every ancestor that clips what's
        in it. Content in a scroll pane -- a long document, a text view's whole file -- reaches far
        past anything's background, but only what's scrolled into view is ever seen.
    */
    Behind behindAt(Rect seen, Behind base) nothrow @nogc
    {
        auto content = insidePadding(seen);
        Widget[64] ancestors;
        size_t n;
        for (auto p = parent; p && n < ancestors.length; p = p.parent)
        {
            ancestors[n++] = p;
            if (p._childClip && p.painted.x == p.painted.x)
                content = clipped(content, p.insidePadding(p.painted));
        }
        auto b = base;
        foreach_reverse (a; ancestors[0 .. n])
            b = a.coveredBy(b, a.painted, content);
        return coveredBy(b, seen, content);
    }

    /// The part of `r` inside `clip`; `r` as it is if none of it is, as then nothing of it shows.
    static Rect clipped(Rect r, Rect clip) nothrow @nogc
    {
        const x0 = r.x > clip.x ? r.x : clip.x, y0 = r.y > clip.y ? r.y : clip.y;
        const x1 = r.x + r.w < clip.x + clip.w ? r.x + r.w : clip.x + clip.w;
        const y1 = r.y + r.h < clip.y + clip.h ? r.y + r.h : clip.y + clip.h;
        return x1 > x0 && y1 > y0 ? Rect(x0, y0, x1 - x0, y1 - y0) : r;
    }

    /// `b`, with each layer of this widget's background, as it's drawn at `at`, that covers `content`.
    Behind coveredBy(Behind b, Rect at, Rect content) nothrow @nogc
    {
        enum slack = 0.5f; // in points: for edges that differ only by rounding
        foreach (i, ref f; _background.fills)
        {
            const ins = backgroundInsets(i, at.w);
            const fx = at.x + ins.left, fy = at.y + ins.top;
            const fw = at.w - ins.left - ins.right, fh = at.h - ins.top - ins.bottom;
            if (content.x >= fx - slack && content.y >= fy - slack && content.x + content.w <= fx + fw + slack
                && content.y + content.h <= fy + fh + slack)
                b = b.covered(f.fill);
        }
        return b;
    }
    Rect painted;      // the same, where it's seen in the window: less any scrolling
    Tvg_Paint layer;   // what its shapes are in: see mount()
    Tvg_Paint _childLayer, _childClip; // from clipChildren()
    bool _roundedClip;                 // see clipChildren
    Tvg_Paint _childClipHolder;        // the scene the clip's on, which isn't this widget's to fade or scale
    StyleClassList _styleClass;
    Tvg_Paint[] regionPaints;          // background fills then border strokes, drawn before `shape`
    SvgPath svgShape;                  // `shapePath`, parsed
    Tvg_Point[] svgScratch;             // its points, placed, as it's drawn

    void parseShape()
    {
        svgShape = SvgPath.init;
        if (_shapePath.length)
        {
            try
                svgShape = SvgPath.parse(_shapePath);
            catch (Exception e)
                logWarning("shape: %.*s", cast(int) e.msg.length, e.msg.ptr);
        }
        svgScratch = new Tvg_Point[svgShape.points.length];
        invalidate();
    }

    // The outline a background or border layer is drawn as: the shape if there is one, else a rounded rectangle
    void appendOutline(Tvg_Paint p, float x, float y, float w, float h, CornerRadii radii) nothrow @nogc
    {
        if (!svgShape.empty)
            svgShape.appendScaled(p, x, y, w, h, svgScratch);
        else
            appendRoundedRect(p, x, y, w, h, radii);
    }
    float appliedOpacity = 1;
    Tvg_Matrix appliedMatrix = identity;

    static immutable Tvg_Matrix identity = Tvg_Matrix(1, 0, 0, 0, 1, 0, 0, 0, 1);

    static Tvg_Matrix multiply(ref const Tvg_Matrix a, ref const Tvg_Matrix b) nothrow @nogc
    {
        return Tvg_Matrix(a.e11 * b.e11 + a.e12 * b.e21, a.e11 * b.e12 + a.e12 * b.e22, a.e11 * b.e13 + a.e12 * b.e23 + a.e13,
                          a.e21 * b.e11 + a.e22 * b.e21, a.e21 * b.e12 + a.e22 * b.e22, a.e21 * b.e13 + a.e22 * b.e23 + a.e23,
                          0, 0, 1);
    }

    static float clamp01(float v) nothrow @nogc { return v < 0 ? 0 : v > 1 ? 1 : v; }

    // How many paints are its own, as forEachOwnPaint goes through them
    size_t ownPaintCount() nothrow @nogc
    {
        size_t n;
        forEachOwnPaint((Tvg_Paint) nothrow @nogc { n++; });
        return n;
    }

    // Every paint that's this widget's own: its region, its shape, and any it added -- not the
    // layer its children are in, if it made one, as they see to their own
    void forEachOwnPaint(scope void delegate(Tvg_Paint) nothrow @nogc action) nothrow @nogc
    {
        if (!shape)
            return;
        foreach (p; regionPaints)
            action(p);
        action(shape);
        foreach (p; extraPaints)
            if (p !is _childClipHolder)
                action(p);
    }

    // As many paints as the background and border have layers, in the layer before `shape`
    void syncRegionPaints() nothrow
    {
        if (!shape)
            return;
        const want = _background.fills.length + _border.strokes.length;
        while (regionPaints.length < want)
        {
            auto p = tvg_shape_new();
            tvg_scene_insert(layer, p, shape);
            tvg_paint_set_opacity(p, cast(ubyte)(appliedOpacity * 255 + 0.5f));
            tvg_paint_set_transform(p, &appliedMatrix);
            regionPaints ~= p;
        }
        while (regionPaints.length > want)
        {
            tvg_scene_remove(layer, regionPaints[$ - 1]);
            regionPaints = regionPaints[0 .. $ - 1];
        }
        invalidate();
    }

    void paintRegion(float x, float y, float w, float h) nothrow @nogc
    {
        foreach (i, ref f; _background.fills)
        {
            auto p = regionPaints[i];
            tvg_shape_reset(p);
            tvg_shape_set_fill_color(p, f.fill.tupleof);
            const ins = backgroundInsets(i, w);
            appendOutline(p, x + ins.left, y + ins.top, w - ins.left - ins.right, h - ins.top - ins.bottom, f.radii);
        }
        foreach (i, ref b; _border.strokes)
        {
            // Inside the edge: the stroke is centred on its path, so the path is half its width in
            auto p = regionPaints[_background.fills.length + i];
            const half = b.width / 2;
            tvg_shape_reset(p);
            tvg_shape_set_fill_color(p, 0, 0, 0, 0);
            tvg_shape_set_stroke_width(p, b.width);
            tvg_shape_set_stroke_color(p, b.colour.tupleof);
            appendOutline(p, x + b.insets.left + half, y + b.insets.top + half,
                          w - b.insets.left - b.insets.right - b.width, h - b.insets.top - b.insets.bottom - b.width,
                          b.radii.less(half));
        }
    }

    void parseInlineStyle()
    {
        inlineDeclarations = null;
        if (!_style.length)
            return;
        try
            inlineDeclarations = parseDeclarations(_style);
        catch (CssException e)
            logWarning("%.*s's style: %.*s", cast(int) typeid(this).name.length, typeid(this).name.ptr,
                    cast(int) e.msg.length, e.msg.ptr);
    }
    float _childOffsetX = 0, _childOffsetY = 0; // from scrollChildren()
    bool repaint;      // set by invalidate(), for changes the rectangle doesn't show
    MouseHandler[MouseEventType.max + 1] mouseHandlers;
    DragHandler[DragEventType.max + 1] dragHandlers;
    bool _draggable;                      // see setDraggable
    ClipboardContent delegate() _dragWith;
    TransferMode[] _dragModes;
    KeyHandler[KeyEventType.max + 1] keyHandlers;
    Action[] _actions;  // see addAction
    InputMethodHandler inputMethodHandler;
    ScrollHandler scrollHandler;
    GestureHandler gestureHandler;
    Tvg_Paint[] extraPaints; // from addPaint(), drawn after `shape` and before the children
    Tvg_Paint mountBefore;   // while mounting, where the shapes go: see mount()
    float _acrossX = 0, _acrossY = 0; // see place()

    /*
        How far to move this widget along one axis from where Yoga put it: `across` of whatever
        its parent's inside has left over beyond it and its margins, rounded to the pixel grid as
        Yoga rounds everything else. Nothing unless it stretches on that axis and falls short.
    */
    float shortfall(float across, float size, YGEdge start, YGEdge end,
                    typeof(&YGNodeLayoutGetWidth) parentSize) nothrow @nogc
    {
        import core.stdc.math : roundf;
        if (across == 0 || !parent)
            return 0;
        // What it's laid out in: its parent's node, or the cell its parent put it in
        auto container = cellNode ? cellNode : parent.node;
        const inside = parentSize(container)
                     - YGNodeLayoutGetPadding(container, start) - YGNodeLayoutGetPadding(container, end)
                     - YGNodeLayoutGetBorder(container, start) - YGNodeLayoutGetBorder(container, end);
        const left = inside - size - YGNodeLayoutGetMargin(node, start) - YGNodeLayoutGetMargin(node, end);
        const scale = scene ? YGConfigGetPointScaleFactor(scene.config) : 1;
        return roundf(left * across * scale) / scale;
    }

    void on(MouseEventType type, MouseHandler handler) nothrow @nogc
    {
        mouseHandlers[type] = handler;
    }

    void on(KeyEventType type, KeyHandler handler) nothrow @nogc
    {
        keyHandlers[type] = handler;
    }

    /// The first shape drawn after everything under `w` in its layer: the next sibling's, or
    /// failing that, the next sibling of the nearest ancestor with one in the same layer. Null if
    /// nothing comes after.
    static Tvg_Paint paintAfter(Widget w) nothrow @nogc
    {
        for (; w.parent; w = w.parent)
        {
            auto siblings = w.parent._children;
            foreach (i, sibling; siblings)
            {
                if (sibling !is w)
                    continue;
                if (i + 1 < siblings.length)
                    return siblings[i + 1].shape; // a widget's own shape comes before its children's
                break;
            }
            if (w.parent._childLayer)
                return null; // the end of the parent's layer, which is all its children have
        }
        return null;
    }

    void invalidateAccessibleTree() nothrow @nogc
    {
        invalidateAccessible();
        foreach (child; _children)
            child.invalidateAccessibleTree();
    }

    /// The layer this widget's children are drawn in.
    Tvg_Paint childrensLayer() nothrow @nogc { return _childLayer ? _childLayer : layer; }

    /// `r` less this widget's padding, as the layout worked it out.
    Rect insidePadding(Rect r) nothrow @nogc
    {
        const l = YGNodeLayoutGetPadding(node, YGEdgeLeft), t = YGNodeLayoutGetPadding(node, YGEdgeTop);
        return Rect(r.x + l, r.y + t, r.w - l - YGNodeLayoutGetPadding(node, YGEdgeRight),
                    r.h - t - YGNodeLayoutGetPadding(node, YGEdgeBottom));
    }

    // Where the layout put this widget in its parent, with any nudge its alignment gives it (see place())
    float layoutX() nothrow @nogc
    {
        return cellX + YGNodeLayoutGetLeft(node) + shortfall(_acrossX, YGNodeLayoutGetWidth(node), YGEdgeLeft,
                                                     YGEdgeRight, &YGNodeLayoutGetWidth);
    }

    package(mayfair) float layoutY() nothrow @nogc
    {
        return cellY + YGNodeLayoutGetTop(node) + shortfall(_acrossY, YGNodeLayoutGetHeight(node), YGEdgeTop,
                                                    YGEdgeBottom, &YGNodeLayoutGetHeight);
    }

    /// Takes the shapes of this widget and everything below it out of the scene.
    void unmount()
    {
        foreach (child; _children)
            child.unmount();
        // Off the scene's config, which the scene frees when it's done while this node lives on
        YGNodeSetConfig(node, cast(YGConfigRef) YGConfigGetDefault());
        if (cellNode)
            YGNodeSetConfig(cellNode, cast(YGConfigRef) YGConfigGetDefault());
        foreach (p; extraPaints)
            tvg_scene_remove(layer, p); // and with a clip, its layer, now empty
        extraPaints = null;
        foreach (p; regionPaints)
            tvg_scene_remove(layer, p);
        regionPaints = null;
        appliedOpacity = 1;
        appliedMatrix = identity;
        culled = false;
        stopTransitions(this);
        styled = false; // styled afresh, with nothing to transition from, if it comes back
        _childLayer = _childClip = _childClipHolder = null;
        tvg_scene_remove(layer, shape); // the layer owned it, so this frees it
        shape = null;
        scene = null;
        layer = null;
        drawnYet = false;
        painted = drawn = Rect.init; // NaN again: nothing to hit, and painted in full if it comes back
        _setHover(false);
        _setDraggedOver(false);
        _setPressed(false);
        _setFocused(false);
        _setFocusVisible(false);
        unmounted();
    }

    /*
        Works out `disabled` again -- this widget's own `disable`, or its parent's `disabled` -- and
        if that changed, tells the widget and goes on down to its children, whose depends on it.
        Called when `disable` is set and when the widget moves to a different parent.
    */
    void visibilityChanged()
    {
        YGNodeStyleSetDisplay(node, _visible ? YGDisplayFlex : YGDisplayNone);
        invalidate();
        invalidateAccessibleTree(); // gone from what a screen reader sees, or back, with all it holds
        if (parent)
        {
            parent.invalidateAccessible();
            // Placed again: Yoga sees a Column's child come and go, but a CustomLayout -- a
            // SplitPane, say -- places its own, and has to be told, or a pane shown again stays
            // where it was put away
            parent.childLayoutChanged();
        }
        if (!_visible && scene)
            scene.forgetFocusWithin(this);
    }

    void refreshDisabled()
    {
        const now = _disable || (parent && parent.disabled);
        if (now == disabled)
            return;
        _setDisabled(now);
        if (now && scene)
            scene.forgetFocusWithin(this); // a disabled widget can't have focus
        invalidateAccessible();
        disabledChanged();
        foreach (child; _children)
            child.refreshDisabled();
    }

    // Asks the parent to place this widget again, or places it on its own if it has none
    void placeInParent() nothrow @nogc
    {
        if (parent)
            parent.placeChild(this);
        else
            place(_grow, false, false, YGAlignAuto);
    }

    /*
        The sizes, passed on to Yoga. NaN means "work it out", which Yoga calls auto for a size and
        undefined for a bound, and so does a bound of no limit, or of the preferred size when that's
        worked out from the content: holding to it is up to the parent (see Row). A stretched axis
        is as place() describes.
    */
    void applySize(bool stretchWidth, bool stretchHeight) nothrow @nogc
    {
        // A scene's root is the window's size, whatever it asks for, as JavaFX's is: it's in
        // percentages, which the scene's layout resolves against the window (see Scene.attach)
        if (scene && !parent && scene.root is this)
        {
            YGNodeStyleSetWidthPercent(node, 100);
            YGNodeStyleSetHeightPercent(node, 100);
            YGNodeStyleSetMinWidth(node, float.nan);
            YGNodeStyleSetMaxWidth(node, float.nan);
            YGNodeStyleSetMinHeight(node, float.nan);
            YGNodeStyleSetMaxHeight(node, float.nan);
            return;
        }
        applyAxis!(YGNodeStyleSetWidth, YGNodeStyleSetWidthAuto, YGNodeStyleSetMinWidth, YGNodeStyleSetMaxWidth)
                  (node, _minWidth, _prefWidth, _maxWidth, stretchWidth);
        applyAxis!(YGNodeStyleSetHeight, YGNodeStyleSetHeightAuto, YGNodeStyleSetMinHeight, YGNodeStyleSetMaxHeight)
                  (node, _minHeight, _prefHeight, _maxHeight, stretchHeight);
    }

    void applyPadding() nothrow @nogc
    {
        YGNodeStyleSetPadding(node, YGEdgeTop, _padding.top);
        YGNodeStyleSetPadding(node, YGEdgeRight, _padding.right);
        YGNodeStyleSetPadding(node, YGEdgeBottom, _padding.bottom);
        YGNodeStyleSetPadding(node, YGEdgeLeft, _padding.left);
    }

    void applyMargin() nothrow @nogc
    {
        YGNodeStyleSetMargin(node, YGEdgeTop, _margin.top);
        YGNodeStyleSetMargin(node, YGEdgeRight, _margin.right);
        YGNodeStyleSetMargin(node, YGEdgeBottom, _margin.bottom);
        YGNodeStyleSetMargin(node, YGEdgeLeft, _margin.left);
    }
}

// One axis of Widget.applySize: the size, and the min and max bounding it
private void applyAxis(alias setSize, alias setAuto, alias setMin, alias setMax)
                      (YGNodeRef node, float min, float pref, float max, bool stretch) nothrow @nogc
{
    import std.math : isFinite;
    if (min == Widget.usePrefSize)
        min = pref; // NaN if the preferred size is worked out, and then a Row's no-shrinking holds it
    if (max == Widget.usePrefSize)
        max = pref;
    if (stretch)
    {
        // Its preferred size the least it can be, as place() says -- unless it has a min of its
        // own, which is how small it can be squeezed
        setAuto(node);
        if (pref == pref && min != min)
            min = pref;
    }
    else if (pref == pref)
        setSize(node, pref);
    else
        setAuto(node);
    setMin(node, min);
    setMax(node, isFinite(max) ? max : float.nan);
}

/// A cell's child changed its layout: its parent, which places it, has to measure and place again.
private extern(C) void cellDirtied(YGNodeConstRef cell) nothrow @nogc
{
    // Unless it's the parent's own doing: sizing a cell to measure or place what's in it changes
    // the cell, and that's not the child changing -- taken for one, it would lay out forever
    if (auto parent = cast(Widget) YGNodeGetContext(cell))
        if (!parent.placingCells)
            parent.childLayoutChanged();
}

/// Puts every node in the tree under `w` back on Yoga's default config, so the scene's can be freed.
package void releaseConfig(Widget w) nothrow @nogc
{
    YGNodeSetConfig(w.node, cast(YGConfigRef) YGConfigGetDefault());
    if (w.cellNode)
        YGNodeSetConfig(w.cellNode, cast(YGConfigRef) YGConfigGetDefault());
    foreach (child; w._children)
        releaseConfig(child);
}

/*
    Nodes whose widgets have been collected, waiting to be freed on the UI thread. A finalizer
    can't allocate, so the list is threaded through the nodes themselves, by their context pointer:
    its widget is gone, so nothing will read it as anything else again. Pushing is a lock-free
    compare-and-swap, because finalizers can run on any thread, and several at once.
*/
private shared size_t retiredNodes; // the first node's address; a plain integer is what atomics swap simply

private void retireNode(YGNodeRef node) nothrow @nogc
{
    size_t head;
    do
    {
        head = atomicLoad(retiredNodes);
        YGNodeSetContext(node, cast(void*) head);
    }
    while (!cas(&retiredNodes, head, cast(size_t) node));
}

/// Frees every retired node. Call on the UI thread, where nothing else is using Yoga at the time.
/// Returns how many it freed.
package(mayfair) size_t freeRetiredNodes() nothrow @nogc
{
    size_t freed;
    auto node = cast(YGNodeRef) atomicExchange(&retiredNodes, cast(size_t) 0);
    while (node)
    {
        auto next = cast(YGNodeRef) YGNodeGetContext(node);
        YGNodeFree(node);
        node = next;
        freed++;
    }
    return freed;
}

unittest
{
    // insert() puts a child where it's told, in the Yoga tree too
    auto parent = new Widget;
    auto a = new Widget, b = new Widget, c = new Widget;
    parent.add(a).add(c).insert(1, b);
    assert(parent.children == [a, b, c]);
    assert(YGNodeGetChild(parent.node, 1) is b.node);
    auto first = new Widget;
    parent.insert(0, first).insert(99, new Widget);
    assert(parent.children[0] is first && parent.children.length == 5);
}

unittest
{
    import core.memory : GC;

    // Made in a function of their own, so no pointer to them is left on this one's stack
    static void makeGarbage()
    {
        foreach (i; 0 .. 100)
        {
            auto parent = new Widget;
            parent.add(new Widget);
        }
    }
    freeRetiredNodes();
    makeGarbage();
    GC.collect();
    GC.collect();
    // The collector is conservative, so a stray word can keep the odd one alive; most must go
    assert(freeRetiredNodes() > 100);
}

/*
    For the trace: the first few widgets drawn again in a frame, and how many were, which
    tracePaints() writes out after the frame's line. What a frame nobody asked for was spent
    on -- a widget that keeps asking to be painted -- is there by name.
*/
// Equal, or both NaN
private bool same(float a, float b) nothrow @nogc pure
{
    return a == b || (a != a && b != b);
}

private struct PaintsNoted
{
    int count;
    Widget[4] widgets;
    Widget.Rect[4] rects;
    bool[4] moved; // drawn again only for having moved or changed size, not having asked
}
private __gshared PaintsNoted paintsNoted;

private void notePaint(Widget w, Widget.Rect r, bool moved) nothrow @nogc
{
    if (paintsNoted.count < paintsNoted.widgets.length)
    {
        paintsNoted.widgets[paintsNoted.count] = w;
        paintsNoted.rects[paintsNoted.count] = r;
        paintsNoted.moved[paintsNoted.count] = moved;
    }
    paintsNoted.count++;
}

/// Writes out which widgets the frame just traced drew again, and forgets them.
package(mayfair) void tracePaints() nothrow @nogc
{
    if (!paintsNoted.count)
        return;
    trace("paint %d widgets drawn again", paintsNoted.count);
    foreach (i; 0 .. paintsNoted.count < paintsNoted.widgets.length ? paintsNoted.count : paintsNoted.widgets.length)
    {
        auto w = paintsNoted.widgets[i];
        const name = typeid(w).name;
        const parent = w.parent ? typeid(w.parent).name : "";
        const id = w.id;
        const r = paintsNoted.rects[i];
        trace("paint   %.*s%s%.*s in %.*s, %.0fx%.0f at %.0f,%.0f, %s", cast(int) name.length, name.ptr,
              id.length ? "#".ptr : "".ptr, cast(int) id.length, id.ptr, cast(int) parent.length, parent.ptr,
              r.w, r.h, r.x, r.y, paintsNoted.moved[i] ? "moved".ptr : "asked".ptr);
        paintsNoted.widgets[i] = null;
    }
    paintsNoted.count = 0;
}
