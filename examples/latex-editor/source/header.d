module header;

import std.path : baseName;
import mayfair;
import commands;
import workspace;

/*
    The title bar, laid out in header.xml: a TitleBar of the app's own, whose buttons and menu
    hand what they do to the workspace. Its middle says the project's name, and its background
    runs on behind the files, as the sidebar's frosted glass, in the Candle theme. Its buttons and
    menu items are the workspace's commands, which header.xml names; its menu ends with the
    projects opened lately, as showRecent() is given them.
*/
@View("header.xml")
final class Header : TitleBar
{
public:
    /// What its buttons and menu do: the workspace's, which header.xml reads as $commands.save.
    Commands commands;

    this(Workspace workspace)
    {
        this.workspace = workspace;
        commands = workspace.commands; // before the view's built, which reads them
        View.load(this);
    }

    /// Lists `projects` at the end of the menu, under Recent, each opening its project.
    void showRecent(string[] projects)
    {
        foreach (item; recentItems)
            if (item.parent)
                item.parent.remove(item);
        recentItems = null;
        if (!projects.length)
            return;
        recentItems ~= new MenuSeparator();
        auto heading = new MenuItem(tr!"recent");
        heading.setDisable(true);
        recentItems ~= heading;
        foreach (path; projects)
            recentItems ~= recentItem(path);
        foreach (item; recentItems)
            menu.add(item);
    }

private:
    Workspace workspace;
    @xml ContextMenu menu;
    Widget[] recentItems;

    // Each its own closure: one made in the loop above would share the loop's variable
    MenuItem recentItem(string path)
    {
        auto item = new MenuItem(baseName(path), { workspace.openProject(path); });
        item.setTooltip(path);
        return item;
    }
}
