module tests.actions;

import std.format : format;
import harness;
import mayfair;

/// Actions and their shortcuts: where they work, what comes first, and what follows them.
void actions()
{
    Column root, editorBox;
    TextField field;
    TextView editor;
    Button saveButton;
    ToggleButton filesButton;
    CheckMenuItem filesItem;
    Action save, copyAll, find, windowFind, compile, files;
    int saves, copies, finds, windowFinds, compiles;
    run("actions: shortcuts, where they work, and what follows them", {
        save = new Action("Save", StandardShortcut.save, { saves++; });
        copyAll = new Action("Copy All", StandardShortcut.copy, { copies++; });
        windowFind = new Action("Find in Window", StandardShortcut.find, { windowFinds++; });
        find = new Action("Find", StandardShortcut.find, { finds++; });
        compile = new Action("Compile", shortcut!"Shortcut+Enter", { compiles++; });
        files = new Action("Files", shortcut!"F9");
        files.setToggle(true);

        field = new TextField("hello");
        editor = new TextView(new TextBuffer("one\ntwo")).prefSize(300, 120);
        editorBox = new Column();
        editorBox.add(editor);
        editorBox.addAction(find); // Ctrl+F means Find while in the editor
        saveButton = new Button().action(save);
        filesButton = new ToggleButton().action(files);
        filesItem = new CheckMenuItem().action(files);
        root = new Column().spacing(8).padding(16);
        root.add(field).add(editorBox).add(saveButton).add(filesButton).add(filesItem);
        root.addAction(save).addAction(copyAll).addAction(windowFind).addAction(compile).addAction(files);
        return cast(Widget) root;
    }, (Driver d) {
        enum ctrl = SDL_Keymod.KMOD_LCTRL;

        // The window's action, from a text field, which doesn't use Ctrl+S
        d.ui({ field.requestFocus(); });
        d.key(SDL_Keycode.SDLK_S, ctrl);
        d.ui({ d.expect(saves, 1, "Ctrl+S in a text field: the window's Save"); });

        // Disabled: nothing, and the button greyed out with it
        d.ui({ save.setDisable(true); });
        d.key(SDL_Keycode.SDLK_S, ctrl);
        d.ui({
            d.expect(saves, 1, "a disabled action's shortcut does nothing");
            d.check(saveButton.disable, "and its button's disabled");
            save.setDisable(false);
        });

        // What has focus hears first: the field copies its own selection, the window's Ctrl+C waits
        d.ui({ field.selectAll(); });
        d.key(SDL_Keycode.SDLK_C, ctrl);
        d.ui({ d.expect(copies, 0, "a text field keeps Ctrl+C for itself"); });

        // Nearest the focus first: in the editor, its Find; elsewhere, the window's
        d.ui({ editor.requestFocus(); });
        d.key(SDL_Keycode.SDLK_F, ctrl);
        d.ui({ d.expect(finds, 1); d.expect(windowFinds, 0, "the editor's own Ctrl+F, not the window's"); field.requestFocus(); });
        d.key(SDL_Keycode.SDLK_F, ctrl);
        d.ui({ d.expect(windowFinds, 1, "outside it, the window's"); d.expect(finds, 1); });

        // Ctrl+Enter in a text view: the action, not a new line
        d.ui({ editor.requestFocus(); });
        d.key(SDL_Keycode.SDLK_RETURN, ctrl);
        d.ui({
            d.expect(compiles, 1, "Ctrl+Enter: Compile");
            d.expect(editor.buffer.lineCount, 2, "and no new line in the editor");
        });

        // A toggle action: its button, its menu item and its shortcut all in step
        d.key(SDL_Keycode.SDLK_F9);
        d.ui({ d.check(files.selected && filesButton.selected && filesItem.selected, "F9: on, and both show it"); });
        d.click(filesButton);
        d.ui({ d.check(!files.selected && !filesButton.selected && !filesItem.selected, "the button: off, everywhere"); });

        // A modal dialog keeps the window's shortcuts from going on behind it
        d.ui({ new Dialog("Sure?").addButton("OK", null, ButtonKind.default_).show(root); });
        d.settle();
        d.key(SDL_Keycode.SDLK_S, ctrl);
        d.ui({ d.expect(saves, 1, "behind a modal dialog: not the window's Save"); });
        d.key(SDL_Keycode.SDLK_ESCAPE);
        d.settle();
        d.ui({ field.requestFocus(); });
        d.key(SDL_Keycode.SDLK_S, ctrl);
        d.ui({ d.expect(saves, 2, "the dialog gone: Save again"); });
    });
}
