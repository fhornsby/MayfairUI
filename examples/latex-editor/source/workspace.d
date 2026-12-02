module workspace;

import core.time : msecs;
import std.algorithm : filter;
import std.array : array;
import std.file : exists, isDir, readText;
import std.format : format;
import std.path : absolutePath, baseName, buildNormalizedPath, expandTilde;
import std.string : strip;
import mayfair;
import mayfair.code;
import commands;
import compiler;
import documents;
import files;
import header;
import preview;
import project;
import recent;
import synctex;

/*
    The window's content and what it does: the controller of main.xml. It holds the project, the
    files open in it, and the compiler, and connects the three panes -- FilesPane, the editor's
    tabs, PreviewPane -- to them and to each other:

        a file chosen in the tree           opens in a tab
        Ctrl+S, Ctrl+Enter or Recompile     saves what's changed and compiles
        typing, with Auto on                compiles once typing's paused
        a compile finishing                 shows its PDF, and marks its problems in the files
        a problem chosen in the logs        opens its file at its line
        a double click on the PDF           opens the source that made it, at its line
        Show in PDF (Ctrl+.)                scrolls the PDF to the caret's line
        Open Folder, Ctrl+O, a recent       closes the project open, asking about unsaved files,
          project, or a folder dropped        and opens that one in its place
*/
@View("main.xml")
final class Workspace
{
public:
    @xml DynamicSidebar layout; // the files beside the rest: main.xml's root
    @xml SplitPane split;       // the editor and the PDF
    @xml FilesPane files;
    @xml PreviewPane preview;
    @xml Column editorPane;
    @xml TabPane tabs;
    @xml Label problemsLabel, serverLabel, mainLabel, positionLabel;
    Header header;     /// The title bar: made by main(), as it's the window's, not the content's
    Commands commands; /// What it can be asked to do, by its buttons, menus and the keyboard

    this()
    {
        commands = new Commands;
    }

    /// Called once main.xml's built: the panes connected, and the commands too.
    void initialise()
    {
        with (commands)
        {
            openFolder.setOnAction({ chooseProject(); });
            newFile.setOnAction({ this.files.newFile(); });
            save.setOnAction({ this.save(); });
            saveAll.setOnAction({ this.saveAll(); });
            closeTab.setOnAction({ closeCurrent(); });
            compile.setOnAction({ this.compile(); });
            showInPdf.setOnAction({ goToPdf(); });
            // The panes shown while their actions are on: by the buttons, the menu, F9 and F10
            files.selectedProperty.addListener((bool was, bool now) { now ? layout.showSidebar() : layout.hideSidebar(); });
            // And the Files button follows the sidebar, as it's put away by itself in a narrow window
            layout.sidebarOutProperty.addListener((bool was, bool now) { files.setSelected(now); });
            pdf.selectedProperty.addListener((bool was, bool now) { preview.setVisible(now); });
            // Their shortcuts work anywhere in the window: the layout's its whole content
            foreach (a; all)
                layout.addAction(a);
        }
        preview.useCompile(commands.compile);

        files.onOpen = (string path) { open(path); };
        files.onMoved = (string from, string to) { moved(from, to); };
        files.onOpenFolder = { chooseProject(); };
        preview.onAutoChanged = (bool on) { autoCompile = on; };
        preview.onEngineChanged = (Engine e) { compiler.engine = e; compile(); };
        preview.onProblemChosen = (Problem p) { if (p.file.length) open(p.file, p.line); };
        preview.onSourceWanted = (int page, float x, float y) { goToSource(page, x, y); };
        tabs.selectedIndexProperty.addListener((int was, int now) { showStatus(); });
        // Short enough to keep whole: the server's message is the one cut short (main.xml)
        foreach (l; [problemsLabel, positionLabel, mainLabel])
            l.setMinWidth(Widget.usePrefSize);
        // A folder dropped on the window opens as the project; a file opens with its project
        layout.setOnDragOver((ref DragEvent e) {
            if (e.dragboard.hasFiles)
            {
                e.acceptTransferModes(TransferMode.copy);
                e.consume();
            }
        });
        layout.setOnDragDropped((ref DragEvent e) {
            if (e.dragboard.files.length)
            {
                openProject(e.dragboard.files[0]);
                e.setDropCompleted(true);
                e.consume();
            }
        });
        // Compiling as you type: once typing's paused this long
        pause = new Timeline(KeyFrame(1500.msecs, { if (autoCompile) compile(); }));
    }

    /*
        Opens the project in `path` -- a folder, or the one a file's in, with the file open --
        in place of the one that's open: once its unsaved files have been asked about, and its
        tabs closed. A file in the project that's open is opened in it, not as a new project.
    */
    void openProject(string path)
    {
        path = buildNormalizedPath(absolutePath(path));
        if (!exists(path))
            return;
        const folder = isDir(path) ? path : std.path.dirName(path);
        if (project && folder == project.folder)
        {
            if (!isDir(path))
                open(path);
            return;
        }
        closeProject({ load(path, folder); });
    }

    /// Asks for a project's folder, starting beside the one open, and opens it: with the
    /// desktop's folder chooser, or, where it has none, by asking for the folder's path.
    void chooseProject()
    {
        auto chooser = new FileChooser().title(tr!"open_folder");
        if (project)
            chooser.initialDirectory(std.path.dirName(project.folder));
        chooser.onUnavailable((string why) { askForFolder(); });
        chooser.showDirectoryDialog(layout, (string f) { if (f) openProject(f); });
    }

    /// Asks for a project's folder by its path, typed in: where the desktop has no folder chooser.
    void askForFolder()
    {
        auto field = new TextField(project ? std.path.dirName(project.folder) ~ "/" : "~/")
            .prefWidth(420).promptText(tr!"folder_path");
        auto open = () {
            const path = expandTilde(field.text.strip);
            if (path.length && exists(path))
                openProject(path);
            else
                serverLabel.setText(tr!"not_a_folder"(path));
        };
        new Dialog(tr!"open_folder_title")
            .text(tr!"no_dialog")
            .extra(field)
            .addButton(tr!"cancel", null, ButtonKind.cancel)
            .addButton(tr!"open", open, ButtonKind.default_)
            .show(layout);
        Platform.runLater({ field.requestFocus(); });
    }

    /// Closes the project: its unsaved files asked about first, then `then` called -- unless
    /// it's cancelled. Its tabs, PDF, logs and language server go.
    void closeProject(void delegate() then)
    {
        Document[] unsaved;
        foreach (d; documents)
            if (d.buffer.modified)
                unsaved ~= d;
        if (!unsaved.length)
        {
            closeAll();
            then();
            return;
        }
        new Dialog(unsaved.length == 1 ? tr!"unsaved_file"(baseName(unsaved[0].path)) : tr!"unsaved_files"(unsaved.length))
            .text(tr!"lost")
            .addStartButton(tr!"dont_save", { closeAll(); then(); })
            .addButton(tr!"cancel", null, ButtonKind.cancel)
            .addButton(tr!"save_all_button", { if (saveAll()) { closeAll(); then(); } }, ButtonKind.default_)
            .show(layout);
    }

    /// Shows `file`'s tab, opening it first if it isn't open, at line `line` (from 1) if it's given.
    Document open(string file, int line = 0)
    {
        file = buildNormalizedPath(absolutePath(file));
        foreach (d; documents)
            if (d.path == file)
            {
                tabs.select(d.tab);
                d.goToLine(line);
                return d;
            }
        string content;
        try
            content = readText(file);
        catch (Exception e)
        {
            serverLabel.setText(baseName(file) ~ ": " ~ e.msg);
            return null;
        }
        auto d = new Document(file, content);
        add(d);
        d.showProblems(problems);
        d.goToLine(line);
        return d;
    }

    /// The document in the selected tab, or null.
    Document current()
    {
        auto tab = tabs.selectedTab;
        foreach (d; documents)
            if (d.tab is tab)
                return d;
        return null;
    }

    /// Saves the file in the selected tab, then compiles, as Overleaf's Ctrl+S does.
    void save()
    {
        if (auto d = current)
            write(d);
        compile();
    }

    /// Saves every file with changes.
    bool saveAll()
    {
        bool ok = true;
        foreach (d; documents)
            if (d.buffer.modified)
                ok &= write(d);
        return ok;
    }

    /// Saves what's changed, and compiles the project.
    void compile()
    {
        if (!project)
            return;
        saveAll();
        pause.stop();
        preview.compiling();
        compiling = true;
        updateCommands(); // Recompile greyed out, and its shortcut idle, until it's done
        auto compiled = project;
        compiler.compile(project, (CompileResult r) {
            compiling = false;
            updateCommands();
            if (compiled !is project)
                return; // a project since closed: its PDF isn't wanted
            problems = r.problems;
            foreach (d; documents)
                d.showProblems(problems);
            preview.show(r);
            showStatus();
            if (!r.ran && !installed("pdflatex") && !installed("latexmk"))
                serverLabel.setText(tr!"no_tex");
        });
    }

    /// Scrolls the PDF to the place the caret's line made, by SyncTeX.
    void goToPdf()
    {
        auto d = current;
        if (!d || !preview.compiledPdf.length)
            return;
        sourceToPdf(preview.compiledPdf, d.path, d.view.caretPosition.line + 1, (PdfPlace place) {
            preview.scrollTo(place);
        });
    }

    /// Opens the source that made what's at `x`, `y` on page `page` of the PDF, at its line.
    void goToSource(int page, float x, float y)
    {
        if (!preview.compiledPdf.length)
            return;
        pdfToSource(preview.compiledPdf, page, x, y, (SourcePlace place) {
            if (place.file.length && exists(place.file))
                open(place.file, place.line);
        });
    }

    /// Closes the file in the selected tab, asking first if it has changes.
    void closeCurrent()
    {
        if (auto d = current)
            close(d);
    }

    /// Quitting: each file with changes asked about, then the language servers stopped.
    bool quitting()
    {
        foreach (d; documents)
            if (d.buffer.modified)
            {
                askToSave(d, {
                    d.buffer.setModified(false);
                    if (auto w = App.current ? App.current.window : null)
                        w.close();
                });
                return false;
            }
        foreach (s; servers)
            s.stop();
        return true;
    }

private:
    Project project;

    // The project in `folder` opened, with `path` open in it if it's a file, or else its main file
    void load(string path, string folder)
    {
        project = new Project(folder);
        remember(project.folder);
        files.show(project);
        if (header)
        {
            header.setTitle(project.name);
            header.showRecent(recentProjects().filter!(p => p != project.folder).array); // the others
        }
        mainLabel.setText(project.mainFile ? tr!"main_file"(project.relative(project.mainFile)) : "");
        if (!isDir(path))
            open(path);
        else if (project.mainFile)
            open(project.mainFile);
        showStatus();
        if (project.mainFile)
            compile();
    }

    // Every tab closed, the language server stopped, and the PDF and logs cleared
    void closeAll()
    {
        pause.stop();
        foreach (d; documents.dup)
        {
            if (d.lsp)
                d.lsp.close();
            tabs.remove(d.tab);
        }
        documents = null;
        foreach (s; servers)
            s.stop();
        servers = null;
        server = null;
        problems = null;
        project = null;
        preview.clear();
        files.show(null);
        mainLabel.setText("");
        serverLabel.setText("");
        showStatus();
    }
    Compiler compiler = new Compiler;
    Document[] documents;
    Problem[] problems;                 // the last compile's
    LanguageServer server;              // texlab, shared by every file, if it's installed
    LanguageServer[] servers;
    Timeline pause;
    bool autoCompile;
    bool compiling;     // a compile's running

    void add(Document d)
    {
        documents ~= d;
        d.tab.onCloseRequest(() {
            if (!d.buffer.modified)
                return true;
            askToSave(d, { forget(d); tabs.remove(d.tab); });
            return false;
        });
        d.tab.onClosed({ forget(d); });
        d.view.caretPositionProperty.addListener((TextPosition was, TextPosition now) {
            if (d is current)
                showPosition();
        });
        // Typing: compiled once it pauses, with Auto on
        d.buffer.addListener((ref const BufferChange c) { if (autoCompile) pause.playFromStart(); });
        connect(d);
        tabs.add(d.tab);
        tabs.select(d.tab);
        d.view.requestFocus();
        showStatus();
    }

    // texlab, where it's installed: started once, for the project, and shared
    void connect(Document d)
    {
        if (!d.language || d.language.name != "LaTeX")
            return;
        if (!server || server.status == LanguageServer.Status.stopped)
        {
            server = LanguageServer.forLanguage(d.language, project ? project.folder : null);
            if (!server)
                return;
            servers ~= server;
            server.statusProperty.addListener((LanguageServer.Status was, LanguageServer.Status now) { showStatus(); });
        }
        d.lsp = new LspDocument(server, d.buffer, d.path);
        d.lspEditor = new LspEditor(d.lsp, d.view);
        d.lspEditor.onGoToDefinition((Location l) { open(l.path, l.position.line + 1); });
    }

    void forget(Document d)
    {
        if (d.lsp)
            d.lsp.close();
        documents = documents.filter!(o => o !is d).array;
        showStatus();
    }

    void close(Document d)
    {
        if (d.buffer.modified)
            askToSave(d, { forget(d); tabs.remove(d.tab); });
        else
        {
            tabs.remove(d.tab);
            forget(d);
        }
    }

    bool write(Document d)
    {
        string why;
        if (d.save(why))
            return true;
        serverLabel.setText(baseName(d.path) ~ ": " ~ why);
        return false;
    }

    void askToSave(Document d, void delegate() then)
    {
        tabs.select(d.tab);
        new Dialog(tr!"save_changes"(baseName(d.path)))
            .text(tr!"lost")
            .addStartButton(tr!"dont_save", then)
            .addButton(tr!"cancel", null, ButtonKind.cancel)
            .addButton(tr!"save", { if (write(d)) then(); }, ButtonKind.default_)
            .show(layout);
    }

    // A file or folder moved in the tree: what's open from it saves where it is now, and the
    // main file's followed
    void moved(string from, string to)
    {
        import std.algorithm : startsWith;
        string follow(string path)
        {
            if (path == from || path.startsWith(from ~ "/"))
                return to ~ path[from.length .. $];
            return path;
        }
        foreach (d; documents)
        {
            d.path = follow(d.path);
            d.showName();
        }
        if (project && project.mainFile)
        {
            project.mainFile = follow(project.mainFile);
            mainLabel.setText(tr!"main_file"(project.relative(project.mainFile)));
        }
        showStatus();
    }

    void showStatus()
    {
        showPosition();
        updateCommands();
        int errors, warnings;
        foreach (ref p; problems)
            (p.error ? errors : warnings)++;
        problemsLabel.setText(project ? countProblems(errors, warnings) : "");
        if (server)
            serverLabel.setText(server.status == LanguageServer.Status.ready
                                ? (server.serverName.length ? server.serverName : "texlab") : "");
        else if (current && current.language && current.language.name == "LaTeX")
            serverLabel.setText(tr!"no_server");
    }

    // Which commands can be done now. Their menu items, buttons and shortcuts follow them
    void updateCommands()
    {
        with (commands)
        {
            newFile.setDisable(!project);
            save.setDisable(!current);
            saveAll.setDisable(!project);
            closeTab.setDisable(!current);
            compile.setDisable(!project || !project.mainFile || compiling);
            showInPdf.setDisable(!current || !preview.compiledPdf.length);
        }
    }

    void showPosition()
    {
        auto d = current;
        positionLabel.setText(d ? tr!"position"(d.view.caretPosition.line + 1, d.view.caretPosition.column + 1) : "");
    }
}

private import std.path : dirName;
static import std.path;
