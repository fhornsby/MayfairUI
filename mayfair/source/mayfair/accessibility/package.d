module mayfair.accessibility;

// AccessKit's C API, generated from its header by ImportC (bindings/accesskit_c.c)
public import accesskit_c;

import core.atomic : atomicOp;

/*
    Accessibility: what the widgets are, described for screen readers and other assistive
    technology.

    AccessKit does the platform half -- AT-SPI on Linux, UI Automation on Windows, NSAccessibility
    on macOS -- given a tree of nodes that says what each widget is (a button, a label), what it's
    called, where it is, and what can be done to it. Every widget is a node, so that tree comes
    straight from the widget tree, and the kit keeps it up to date the way it keeps the drawing up
    to date: a widget whose description changes calls invalidateAccessible(), as it would
    invalidate(). See Widget for the rest.

    The names are JavaFX's (AccessibleRole, AccessibleAction, executeAccessibleAction), since
    that's the model the kit follows. The difference is direction: JavaFX asks a node about itself
    when a screen reader wants to know, where AccessKit is told everything up front, so a widget
    describes itself into an AccessibleNode rather than answering queries.
*/

/// What kind of thing a widget is, which decides how a screen reader presents it. JavaFX's AccessibleRole.
enum AccessibleRole
{
    node,              /// Nothing in particular: a container. What a plain Widget is.
    button,
    toggleButton,      /// A button that stays in or out; its state goes in AccessibleNode.toggled
    switch_,           /// On or off, as a light switch is; its state goes in AccessibleNode.toggled (`switch` is D's)
    checkBox,
    radioButton,
    label,             /// Text that doesn't change by itself: its text goes in AccessibleNode.value
    textField,
    passwordField,     /// A text field whose text is a secret: its value is the dots it shows
    textArea,
    image,
    list,
    listItem,
    slider,
    progressIndicator,
    tab,               /// One of a tab list's tabs; whether it's the one shown goes in AccessibleNode.selected
    tabList,           /// The row of a tab pane's tabs
    tabPanel,          /// What the selected tab shows
    listBox,           /// A list to choose from, such as a navigation sidebar
    listBoxOption,     /// One of a list box's choices; whether it's chosen goes in AccessibleNode.selected
    table,             /// Rows and columns of cells, with a header
    row,               /// One of a table's rows
    cell,              /// One of a row's cells
    columnHeader,      /// What a table's column is, at its top
    menu,
    menuBar,           /// A row of menus' titles along the top of a window
    comboBox,          /// A drop-down to choose one of a list from; its choice goes in AccessibleNode.value
    dialog,            /// A dialog over the window, named by its title
    menuItem,
    textRun,           /// A stretch of a text field's text, with its characters laid out: see TextField
    scrollPane,        /// Something that scrolls what's in it; its position goes in AccessibleNode.scroll
    tree,              /// Items in a hierarchy, each opening to show those below it
    treeItem,          /// One of a tree's items; its depth goes in AccessibleNode.level, whether it's open in expanded
    document,          /// A page of formatted text to read, such as a LiteWebView's, named by its title
    terminal,          /// A terminal emulator's screen, its text in AccessibleNode.value
    colourWell,        /// A colour to choose, or the place it's chosen in; the colour goes in AccessibleNode.value
}

/// Something assistive technology can ask a widget to do. JavaFX's AccessibleAction.
enum AccessibleAction
{
    fire,          /// Activate it, as a click would
    requestFocus,
    increment,
    decrement,
    expand,
    collapse,
    showMenu,
    setValue,            /// Replace all of its text with AccessibleActionData.value
    replaceSelectedText, /// Replace the selected text with AccessibleActionData.value
    setTextSelection,    /// Select what AccessibleActionData.anchor and .focus say
    scrollUp,            /// Scroll by a step, or a page if AccessibleActionData.page says so
    scrollDown,          /// ditto
    scrollLeft,          /// ditto
    scrollRight,         /// ditto
    scrollIntoView,      /// Scroll whatever it's in so it shows. Every widget in something that scrolls can.
    setScrollOffset,     /// Scroll to AccessibleActionData.scrollX and .scrollY, in points
}

/// A place in a text field's text, as assistive technology gives it: the text run it's in, by
/// id, and which character of that run.
struct AccessibleTextPosition
{
    ulong node;
    size_t character;
}

/// What an action needs to be done, beyond which action it is: JavaFX's parameters to
/// executeAccessibleAction. Only the fields the action is about are set.
struct AccessibleActionData
{
    string value;                  /// For setValue and replaceSelectedText
    AccessibleTextPosition anchor; /// For setTextSelection: where the selection starts,
    AccessibleTextPosition focus;  /// and where it ends, which is where the caret goes
    bool page;                     /// For scrollUp and the rest: a page rather than a step
    double number = double.nan;    /// For setValue on something numeric, like a slider; NaN if it gave text
    float scrollX = 0, scrollY = 0;  /// For setScrollOffset
}

/// A new node id, for a node a widget adds below itself that isn't a widget of its own -- a text
/// run, say. Unique for the life of the process, like a widget's.
ulong newAccessibleId() nothrow @nogc
{
    return atomicOp!"+="(lastAccessibleId, 1);
}

private shared ulong lastAccessibleId; // 0 is never handed out: it's the window's node

/*
    One widget's node, as it's being described. The kit has already given it the widget's role,
    bounds, children and disabled state, and the focus action if it's focus traversable; a widget
    adds what only it knows. Strings are copied, so they needn't outlive the call.
*/
struct AccessibleNode
{
    /// Its name: what a screen reader calls it. "Save", for a Save button.
    void label(const(char)[] text) nothrow @nogc
    {
        accesskit_node_set_label_with_length(node, text.ptr, text.length);
    }

    /// Its content: a label's text, a text field's contents, a slider's value as words.
    void value(const(char)[] text) nothrow @nogc
    {
        accesskit_node_set_value_with_length(node, text.ptr, text.length);
    }

    /// More about it than its name, read after it. A tooltip, say.
    void description(const(char)[] text) nothrow @nogc
    {
        accesskit_node_set_description_with_length(node, text.ptr, text.length);
    }

    /// Says it can do `action`. Only actions it says it can do are offered to the user.
    void addAction(AccessibleAction action) nothrow @nogc
    {
        accesskit_node_add_action(node, toAccessKit(action));
    }

    /// A number it stands for, and the range it's in: a slider's value, a progress bar's
    /// progress. `step` is how far increment and decrement move it; 0 for none.
    void numeric(double value, double min, double max, double step = 0) nothrow @nogc
    {
        accesskit_node_set_numeric_value(node, value);
        accesskit_node_set_min_numeric_value(node, min);
        accesskit_node_set_max_numeric_value(node, max);
        if (step > 0)
            accesskit_node_set_numeric_value_step(node, step);
    }

    /// That a check box is neither on nor off: some of what it stands for is, and some isn't.
    void mixed() nothrow @nogc
    {
        accesskit_node_set_toggled(node, ACCESSKIT_TOGGLED_MIXED);
    }

    /// Whether a toggle button or check box is on.
    void toggled(bool on) nothrow @nogc
    {
        accesskit_node_set_toggled(node, on ? ACCESSKIT_TOGGLED_TRUE : ACCESSKIT_TOGGLED_FALSE);
    }

    /*
        Where it is among its like: the `position`th of `of`, counting from 1. What lets a screen
        reader say "item 5 of 10,000" of a list whose rows out of view don't exist.
    */
    void positionInSet(size_t position, size_t of) nothrow @nogc
    {
        accesskit_node_set_position_in_set(node, position);
        accesskit_node_set_size_of_set(node, of);
    }

    /// A table's size, or a row's or cell's place in it, counting from 0.
    void rowCount(size_t n) nothrow @nogc { accesskit_node_set_row_count(node, n); }
    void columnCount(size_t n) nothrow @nogc { accesskit_node_set_column_count(node, n); } /// ditto
    void rowIndex(size_t i) nothrow @nogc { accesskit_node_set_row_index(node, i); }        /// ditto
    void columnIndex(size_t i) nothrow @nogc { accesskit_node_set_column_index(node, i); }  /// ditto

    /// Whether what it opens -- a menu button's menu, a drop-down's list -- is showing.
    void expanded(bool on) nothrow @nogc
    {
        accesskit_node_set_expanded(node, on);
    }

    /// How deep a tree's item is: 1 for those at the top.
    void level(size_t depth) nothrow @nogc
    {
        accesskit_node_set_level(node, depth);
    }

    /// That any number of its options can be selected at once: a list's.
    void multiselectable() nothrow @nogc
    {
        accesskit_node_set_multiselectable(node);
    }

    /// That it opens a menu: a menu's title, or an item with a submenu.
    void opensMenu() nothrow @nogc
    {
        accesskit_node_set_has_popup(node, ACCESSKIT_HAS_POPUP_MENU);
    }

    /// Whether a tab, or a list's choice, is the one selected.
    void selected(bool on) nothrow @nogc
    {
        accesskit_node_set_selected(node, on);
    }

    /// What a text field shows when it's empty, as a hint to what goes in it.
    void placeholder(const(char)[] text) nothrow @nogc
    {
        accesskit_node_set_placeholder_with_length(node, text.ptr, text.length);
    }

    /*
        How far it's scrolled, in points: `x` and `y` from the top left of what it holds, and up to
        `maxX` and `maxY` at most. An axis it doesn't scroll along has a max of 0.
    */
    void scroll(float x, float maxX, float y, float maxY) nothrow @nogc
    {
        accesskit_node_set_scroll_x(node, x);
        accesskit_node_set_scroll_x_min(node, 0);
        accesskit_node_set_scroll_x_max(node, maxX);
        accesskit_node_set_scroll_y(node, y);
        accesskit_node_set_scroll_y_min(node, 0);
        accesskit_node_set_scroll_y_max(node, maxY);
    }

    /// That its value can be read and selected but not changed.
    void readOnly() nothrow @nogc
    {
        accesskit_node_set_read_only(node);
    }

    /// Where it is, in the points its widget paints in: what paint() was given, which scrolling
    /// has moved from where it's seen, and this moves back. Widgets get theirs for nothing; this
    /// is for nodes added with addChild().
    void bounds(float x, float y, float w, float h) nothrow @nogc
    {
        x += shiftX;
        y += shiftY;
        accesskit_node_set_bounds(node, accesskit_rect(x, y, x + w, y + h));
    }

    /// Which way its text reads. A text run has to say, or assistive technology can't tell where
    /// its characters are.
    void textDirection(bool rightToLeft) nothrow @nogc
    {
        accesskit_node_set_text_direction(node, rightToLeft ? ACCESSKIT_TEXT_DIRECTION_RIGHT_TO_LEFT
                                                            : ACCESSKIT_TEXT_DIRECTION_LEFT_TO_RIGHT);
    }

    /// The selected text, or just the caret if anchor and focus are the same place.
    void textSelection(AccessibleTextPosition anchor, AccessibleTextPosition focus) nothrow @nogc
    {
        accesskit_node_set_text_selection(node, accesskit_text_selection(
            accesskit_text_position(anchor.node, anchor.character),
            accesskit_text_position(focus.node, focus.character)));
    }

    /*
        A text run's characters: how many bytes of its value each takes, where each starts along
        the run from its left edge, and how wide each is. "Character" means what a reader counts
        as one, which is a grapheme cluster, not a byte or a code point. `wordStarts` lists the
        characters that begin a word. Every array is in characters, and indexed by bytes, which is
        why a run holds at most 255 characters.
    */
    void characters(const(ubyte)[] lengths, const(float)[] positions, const(float)[] widths,
                    const(ubyte)[] wordStarts) nothrow @nogc
    {
        accesskit_node_set_character_lengths(node, lengths.length, lengths.ptr);
        accesskit_node_set_character_positions(node, positions.length, positions.ptr);
        accesskit_node_set_character_widths(node, widths.length, widths.ptr);
        accesskit_node_set_word_starts(node, wordStarts.length, wordStarts.ptr);
    }

    /*
        Adds a node below this one that isn't a widget: part of a widget that assistive technology
        needs to see as a thing of its own, like a stretch of a text field's text. `id` should come
        from newAccessibleId() and stay the same for as long as the part does. `describe` fills the
        new node in; it's sent along with this one.
    */
    void addChild(ulong id, AccessibleRole role, scope void delegate(ref AccessibleNode child) describe)
    {
        auto child = AccessibleNode(accesskit_node_new(toAccessKit(role)), update, shiftX, shiftY);
        describe(child);
        accesskit_tree_update_push_node(update, id, child.node); // which takes it over
        accesskit_node_push_child(node, id);
    }

    /// For a text run: the run after it on the same line, and the one before. A run with none
    /// after it ends its line.
    void nextOnLine(ulong id) nothrow @nogc { accesskit_node_set_next_on_line(node, id); }
    void previousOnLine(ulong id) nothrow @nogc { accesskit_node_set_previous_on_line(node, id); } /// ditto

    /// Its bounds in points from the window's top left, as they're seen: not moved as bounds() moves them.
    void boundsInScene(float x, float y, float w, float h) nothrow @nogc
    {
        accesskit_node_set_bounds(node, accesskit_rect(x, y, x + w, y + h));
    }

    /// AccessKit's own node, for any of its properties without a name here.
    accesskit_node* raw() nothrow @nogc { return node; }

package(mayfair):
    accesskit_node* node;
    accesskit_tree_update* update; // the update it's going out in, which added children go in too
    float shiftX = 0, shiftY = 0;  // from where the widget paints to where it's seen: see bounds()
}

package(mayfair) accesskit_role toAccessKit(AccessibleRole role) nothrow @nogc
{
    final switch (role)
    {
        case AccessibleRole.node:              return ACCESSKIT_ROLE_GENERIC_CONTAINER;
        case AccessibleRole.button:            return ACCESSKIT_ROLE_BUTTON;
        case AccessibleRole.toggleButton:      return ACCESSKIT_ROLE_BUTTON; // a button with a toggled state is one
        case AccessibleRole.switch_:           return ACCESSKIT_ROLE_SWITCH;
        case AccessibleRole.colourWell:        return ACCESSKIT_ROLE_COLOR_WELL;
        case AccessibleRole.checkBox:          return ACCESSKIT_ROLE_CHECK_BOX;
        case AccessibleRole.radioButton:       return ACCESSKIT_ROLE_RADIO_BUTTON;
        case AccessibleRole.label:             return ACCESSKIT_ROLE_LABEL;
        case AccessibleRole.textField:         return ACCESSKIT_ROLE_TEXT_INPUT;
        case AccessibleRole.passwordField:     return ACCESSKIT_ROLE_PASSWORD_INPUT;
        case AccessibleRole.textArea:          return ACCESSKIT_ROLE_MULTILINE_TEXT_INPUT;
        case AccessibleRole.image:             return ACCESSKIT_ROLE_IMAGE;
        case AccessibleRole.list:              return ACCESSKIT_ROLE_LIST;
        case AccessibleRole.listItem:          return ACCESSKIT_ROLE_LIST_ITEM;
        case AccessibleRole.slider:            return ACCESSKIT_ROLE_SLIDER;
        case AccessibleRole.progressIndicator: return ACCESSKIT_ROLE_PROGRESS_INDICATOR;
        case AccessibleRole.tab:               return ACCESSKIT_ROLE_TAB;
        case AccessibleRole.comboBox:          return ACCESSKIT_ROLE_COMBO_BOX;
        case AccessibleRole.table:             return ACCESSKIT_ROLE_TABLE;
        case AccessibleRole.row:               return ACCESSKIT_ROLE_ROW;
        case AccessibleRole.cell:              return ACCESSKIT_ROLE_CELL;
        case AccessibleRole.columnHeader:      return ACCESSKIT_ROLE_COLUMN_HEADER;
        case AccessibleRole.dialog:            return ACCESSKIT_ROLE_DIALOG;
        case AccessibleRole.tabList:           return ACCESSKIT_ROLE_TAB_LIST;
        case AccessibleRole.tabPanel:          return ACCESSKIT_ROLE_TAB_PANEL;
        case AccessibleRole.listBox:           return ACCESSKIT_ROLE_LIST_BOX;
        case AccessibleRole.listBoxOption:     return ACCESSKIT_ROLE_LIST_BOX_OPTION;
        case AccessibleRole.menu:              return ACCESSKIT_ROLE_MENU;
        case AccessibleRole.menuBar:           return ACCESSKIT_ROLE_MENU_BAR;
        case AccessibleRole.menuItem:          return ACCESSKIT_ROLE_MENU_ITEM;
        case AccessibleRole.textRun:           return ACCESSKIT_ROLE_TEXT_RUN;
        case AccessibleRole.scrollPane:        return ACCESSKIT_ROLE_SCROLL_VIEW;
        case AccessibleRole.tree:              return ACCESSKIT_ROLE_TREE;
        case AccessibleRole.treeItem:          return ACCESSKIT_ROLE_TREE_ITEM;
        case AccessibleRole.document:          return ACCESSKIT_ROLE_DOCUMENT;
        case AccessibleRole.terminal:          return ACCESSKIT_ROLE_TERMINAL;
    }
}

package(mayfair) accesskit_action toAccessKit(AccessibleAction action) nothrow @nogc
{
    final switch (action)
    {
        case AccessibleAction.fire:         return ACCESSKIT_ACTION_CLICK;
        case AccessibleAction.requestFocus: return ACCESSKIT_ACTION_FOCUS;
        case AccessibleAction.increment:    return ACCESSKIT_ACTION_INCREMENT;
        case AccessibleAction.decrement:    return ACCESSKIT_ACTION_DECREMENT;
        case AccessibleAction.expand:       return ACCESSKIT_ACTION_EXPAND;
        case AccessibleAction.collapse:     return ACCESSKIT_ACTION_COLLAPSE;
        case AccessibleAction.showMenu:     return ACCESSKIT_ACTION_SHOW_CONTEXT_MENU;
        case AccessibleAction.setValue:     return ACCESSKIT_ACTION_SET_VALUE;
        case AccessibleAction.replaceSelectedText: return ACCESSKIT_ACTION_REPLACE_SELECTED_TEXT;
        case AccessibleAction.setTextSelection:    return ACCESSKIT_ACTION_SET_TEXT_SELECTION;
        case AccessibleAction.scrollUp:            return ACCESSKIT_ACTION_SCROLL_UP;
        case AccessibleAction.scrollDown:          return ACCESSKIT_ACTION_SCROLL_DOWN;
        case AccessibleAction.scrollLeft:          return ACCESSKIT_ACTION_SCROLL_LEFT;
        case AccessibleAction.scrollRight:         return ACCESSKIT_ACTION_SCROLL_RIGHT;
        case AccessibleAction.scrollIntoView:      return ACCESSKIT_ACTION_SCROLL_INTO_VIEW;
        case AccessibleAction.setScrollOffset:     return ACCESSKIT_ACTION_SET_SCROLL_OFFSET;
    }
}

/// The action AccessKit asked for, if it's one the kit has a name for.
package(mayfair) bool fromAccessKit(accesskit_action action, out AccessibleAction result) nothrow @nogc
{
    foreach (a; __traits(allMembers, AccessibleAction))
    {
        enum member = __traits(getMember, AccessibleAction, a);
        if (toAccessKit(member) == action)
        {
            result = member;
            return true;
        }
    }
    return false;
}
