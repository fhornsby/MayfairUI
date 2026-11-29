module files;

import std.algorithm : startsWith;
import std.file : copy, dirEntries, exists, isDir, mkdirRecurse, rename, SpanMode, write;
import std.path : baseName, buildPath, dirName, extension, relativePath;
import std.string : strip;
import mayfair;
import project;

/*
    The project's files, down the left: a FilesPane, laid out in files.xml. Choosing a file asks
    the workspace to open it (onOpen); the buttons along its top make a file or a folder, in the
    folder chosen in the tree or the project's own, and refresh the tree. With no project open,
    it has a button to open one instead (onOpenFolder).

    Files and folders are dragged onto folders to move them there -- or with Ctrl, to copy them
    -- or onto the space below the tree, for the project's own folder; the workspace hears what
    moved (onMoved), for the files it has open. Files dragged in from a file manager are copied in.
*/
@View("files.xml")
final class FilesPane : Column
{
public:
    /// Hears a file chosen in the tree, to open.
    void delegate(string path) onOpen;

    /// Hears Open Folder pressed, with no project open.
    void delegate() onOpenFolder;

    /// Hears a file or folder moved, from the path it had to the one it has.
    void delegate(string from, string to) onMoved;

    this()
    {
        View.load(this);
        tree.cellFactory(() => cast(TreeCell!Entry) new FileCell(this));
        // Below the rows: the project's own folder
        tree.onDragOver((ref DragEvent e) {
            if (project)
                offer(e, project.folder);
            e.consume();
        });
        tree.onDragDropped((ref DragEvent e) {
            if (project)
                take(e, project.folder);
        });
        tree.onSelectionChanged({
            if (auto item = tree.selectedItem)
                if (!item.value.folder && onOpen)
                    onOpen(item.value.path);
        });
    }

    /// Shows `p`'s files; or, for null, the button to open a project.
    void show(Project p)
    {
        project = p;
        tree.setVisible(p !is null);
        noProject.setVisible(p is null);
        if (p)
            refresh();
        else
            tree.root = null;
    }

    /// Asks for a name, and makes a file -- or a folder -- of it in the folder chosen in the tree.
    void newFile() { ask("new_file", false); }
    void newFolder() { ask("new_folder", true); } /// ditto

    /// Reads the folder again, for files made or deleted elsewhere.
    void refresh()
    {
        if (project)
            tree.root = project.root;
    }

private:
    @xml TreeView!Entry tree;
    @xml Column noProject;
    Project project;

    void openFolder() { if (onOpenFolder) onOpenFolder(); }

    // Whether what's dragged can go into `folder`, accepting it if so: anything from a file
    // manager, copied; from the tree, moved, but not where it is already or into itself
    bool offer(ref DragEvent e, string folder)
    {
        if (!e.gestureSource)
        {
            e.acceptTransferModes(TransferMode.copy); // what it is is only known when it's dropped
            return true;
        }
        if (!e.dragboard.hasFiles)
            return false;
        foreach (p; e.dragboard.files)
            if (dirName(p) == folder || folder == p || folder.startsWith(p ~ "/"))
                return false;
        e.acceptTransferModes(TransferMode.move, TransferMode.copy);
        return true;
    }

    // Moves or copies what was dropped into `folder`, leaving anything that's there already
    void take(ref DragEvent e, string folder)
    {
        const moving = e.transferMode == TransferMode.move;
        foreach (p; e.dragboard.files)
        {
            const to = buildPath(folder, baseName(p));
            if (exists(to))
                continue;
            try
            {
                if (moving)
                {
                    rename(p, to);
                    if (onMoved)
                        onMoved(p, to);
                }
                else
                    copyAll(p, to);
            }
            catch (Exception) {} // not moved: it stays where it was
        }
        refresh();
        e.setDropCompleted(true);
        e.consume();
    }

    static void copyAll(string from, string to)
    {
        if (!isDir(from))
        {
            copy(from, to);
            return;
        }
        mkdirRecurse(to);
        foreach (e; dirEntries(from, SpanMode.breadth))
        {
            const there = buildPath(to, relativePath(e.name, from));
            if (e.isDir)
                mkdirRecurse(there);
            else
                copy(e.name, there);
        }
    }

    // Asks for a name, and makes it in the folder chosen in the tree -- or the one the chosen
    // file's in, or the project's -- then shows it, and opens a file
    void ask(string title, bool folder)
    {
        if (!project)
            return;
        string where = project.folder;
        if (auto item = tree.selectedItem)
            where = item.value.folder ? item.value.path : dirName(item.value.path);
        auto field = new TextField("").prefWidth(260).promptText(folder ? "figures" : "chapter.tex");
        new Dialog(title == "new_file" ? tr!"new_file" : tr!"new_folder")
            .extra(field)
            .addButton(tr!"cancel", null, ButtonKind.cancel)
            .addButton(tr!"create", {
                auto name = field.text.strip;
                if (!name.length)
                    return;
                if (!folder && !extension(name).length)
                    name ~= ".tex";
                const path = buildPath(where, name);
                try
                {
                    if (folder)
                        mkdirRecurse(path);
                    else if (!exists(path))
                        write(path, "");
                }
                catch (Exception) { return; }
                refresh();
                if (!folder && onOpen)
                    onOpen(path);
            }, ButtonKind.default_)
            .show(this);
        Platform.runLater({ field.requestFocus(); });
    }
}

/*
    A row of the tree: dragged to move its file or folder, with its name following the pointer;
    and dropped on, to take what's dragged into its folder -- the one it is, or the one it's in.
    :drop-target while it would.
*/
private final class FileCell : TreeCell!Entry
{
    this(FilesPane pane)
    {
        setOnDragDetected((ref MouseEvent e) {
            if (!item)
                return;
            auto board = startDragAndDrop(TransferMode.move, TransferMode.copy);
            if (!board)
                return;
            board.setContent(new ClipboardContent().putFiles([item.value.path]));
            auto name = new Row().spacing(6).styleClass("dragged-file");
            name.add(new Icon(item.icon)).add(new Label(baseName(item.value.path)));
            board.setDragView(name, -14, -10);
            e.consume();
        });
        setOnDragOver((ref DragEvent e) {
            showTarget(item && pane.offer(e, folder));
            e.consume(); // refused here isn't to go to the tree's own folder
        });
        setOnDragExited((ref DragEvent e) { showTarget(false); });
        setOnDragDropped((ref DragEvent e) {
            showTarget(false);
            if (item)
                pane.take(e, folder);
        });
    }

    // Where what's dropped on it goes
    string folder() { return item.value.folder ? item.value.path : dirName(item.value.path); }

    void showTarget(bool on) { pseudoClassStateChanged(pseudo!"drop-target", on); }
}
