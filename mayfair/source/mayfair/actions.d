module mayfair.actions;

import mayfair.properties;
import mayfair.shortcuts;
import mayfair.widgets.input : KeyEvent;

/*
    Something the app can do -- Save, Undo, Zoom In -- as one object that everything which does it
    shares: Qt's QAction, GTK's GAction, Avalonia's commands.

    An app usually lets you do the same thing several ways: a menu item, a button on a toolbar,
    and a shortcut on the keyboard. Each of those is a different widget, and without actions each
    has to be told the same things separately, and kept in step: what it's called, its icon, its
    shortcut, what it does, and -- the part that's easy to get wrong -- whether it can be done just
    now. An action says all of that once, and the menu item, the button and the shortcut follow it:

        auto save = new Action("Save", StandardShortcut.save, { document.save(); }).iconName("document-save-symbolic");
        root.addAction(save);                        // Ctrl+S works anywhere in the window

        menu.add(new MenuItem().action(save));       // "Save   Ctrl+S"
        toolbar.add(new Button().action(save));      // the icon, "Save (Ctrl+S)" as its tooltip

        save.setDisable(!document.modified);         // greys out the item and the button, and
                                                     // Ctrl+S does nothing, all at once

    A shortcut works where its action has been added (Widget.addAction): added to a window's root,
    anywhere in that window; added to a widget, only while the keyboard's focus is in it -- an
    editor's Find, say, that means nothing elsewhere. The nearest to the focus wins, so a widget's
    own Ctrl+F comes before the window's. What has focus hears a key first, as it always does, so
    a text field still has Ctrl+C for itself; an action's shortcut is a key nothing took.

    A toggle action (setToggle(true)) is on or off -- a sidebar shown, bold text -- and its toggle
    buttons and check menu items show which, and turn it on and off.

    In a view, `action="$save"` gives an item or button the controller's field `save`:

        <MenuItem action="$save"/>
        <Button action="$save"/>
*/
final class Action
{
public:
    /*
        An action called `text`, with the shortcut `accelerator` if it has one, that does `handler`
        when it's done. The shortcut's a Shortcut (see mayfair.shortcuts): the platform's own for
        what every app does, StandardShortcut.save, or one written and checked as it's compiled,
        shortcut!"Shortcut+Shift+E".
    */
    this(string text, Shortcut accelerator = Shortcut.init, void delegate() handler = null)
    {
        _text = text;
        _accelerator = accelerator;
        _onAction = handler;
    }

    /// What it's called, as a menu item says it: "Save", "Zoom In".
    mixin(declareProperty!(string, "text", "null"));

    /// Its icon, from the icon theme: a button shows this rather than its text.
    mixin(declareProperty!(string, "iconName", "null"));

    /// Its shortcut: Shortcut.init for none. See mayfair.shortcuts.
    mixin(declareProperty!(Shortcut, "accelerator", "Shortcut.init"));

    /// Whether it can't be done now. Its items and buttons are greyed out, and its shortcut does
    /// nothing: the key goes on to whatever else might want it.
    mixin(declareProperty!(bool, "disable", "false"));

    /// Whether it's on or off, rather than done once: see `selected`.
    mixin(declareProperty!(bool, "toggle", "false"));

    /// For a toggle action, whether it's on. Doing it turns it on or off, as does setting this.
    mixin(declareProperty!(bool, "selected", "false"));

    /// What it does, when it's done.
    final Action onAction(void delegate() handler) { _onAction = handler; return this; }

    /// ditto
    final void setOnAction(void delegate() handler) { _onAction = handler; }

    /*
        Does it, as its menu item, button or shortcut would: a toggle action turns on or off
        first. False, and nothing done, if it's disabled.
    */
    final bool fire()
    {
        if (_disable)
            return false;
        if (_toggle)
            setSelected(!_selected);
        if (_onAction)
            _onAction();
        return true;
    }

    /// Whether `event` is its shortcut.
    final bool matches(ref const KeyEvent event) const
    {
        return _accelerator.matches(event);
    }

    /// What a button's tooltip says: its text, and its shortcut after it, "Save (Ctrl+S)".
    final string description() const
    {
        return _accelerator ? _text ~ " (" ~ _accelerator.toString ~ ")" : _text;
    }

private:
    void delegate() _onAction;
}

unittest
{
    import mayfair.widgets.input : KeyCode;

    int saved;
    auto save = new Action("Save", shortcut!"Ctrl+S", { saved++; });
    KeyEvent e;
    e.code = KeyCode.s;
    e.control = true;
    assert(save.matches(e));
    e.shift = true;
    assert(!save.matches(e), "Ctrl+Shift+S is another shortcut");
    assert(save.fire() && saved == 1);
    save.setDisable(true);
    assert(!save.fire() && saved == 1, "disabled: nothing done");
    assert(save.description == "Save (Ctrl+S)");

    // A toggle turns on and off as it's done
    auto files = new Action("Files", shortcut!"F9").toggle(true);
    files.fire();
    assert(files.selected);
    files.fire();
    assert(!files.selected);
}
