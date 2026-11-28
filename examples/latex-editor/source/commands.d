module commands;

import mayfair;

/*
    What the app can be asked to do, as Actions (see mayfair.actions): each once, with its name,
    its shortcut, its icon if it has one, and whether it can be done just now.

    Everything that does one of them uses the action rather than doing it itself: the title bar's
    buttons and menu (header.xml, as action="$commands.save"), the Recompile button (preview.xml),
    and the keyboard, as the workspace adds them all to the window. So Ctrl+S, Save in the menu
    and anything else that saves are one thing. When the workspace says one can't be done --
    Recompile while it's compiling, Show in PDF before there's a PDF -- its menu item and button
    grey out and its shortcut does nothing, together.

    The Files and PDF actions are toggles: on while the pane's shown. Their buttons show it, and
    so do their menu items, with a tick.

    What each does is the workspace's, which sets their handlers (Workspace.initialise).
*/
final class Commands
{
    Action openFolder, newFile;
    Action save, saveAll, closeTab;
    Action compile, showInPdf;
    Action files, pdf;

    this()
    {
        openFolder = new Action(tr!"open_folder", StandardShortcut.open).iconName("folder-open-symbolic");
        newFile = new Action(tr!"new_file", StandardShortcut.new_).iconName("document-new-symbolic");
        save = new Action(tr!"save", StandardShortcut.save);
        saveAll = new Action(tr!"save_all", shortcut!"Shortcut+Shift+S");
        closeTab = new Action(tr!"close_tab", StandardShortcut.close);
        compile = new Action(tr!"recompile", shortcut!"Shortcut+Enter");
        showInPdf = new Action(tr!"go_to_pdf", shortcut!"Shortcut+.").iconName("go-next-symbolic");
        files = new Action(tr!"files_panel", shortcut!"F9").iconName("sidebar-show-symbolic").toggle(true).selected(true);
        pdf = new Action(tr!"pdf_panel", shortcut!"F10").iconName("x-office-document-symbolic").toggle(true).selected(true);
    }

    /// Every one: for the window to take their shortcuts.
    Action[] all()
    {
        return [openFolder, newFile, save, saveAll, closeTab, compile, showInPdf, files, pdf];
    }
}
