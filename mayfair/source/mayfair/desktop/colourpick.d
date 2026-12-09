module mayfair.desktop.colourpick;

import mayfair.theme : Colour;

/*
    A colour off the screen, wherever it is, picked by the person: the eyedropper in a colour
    chooser. Apps can't read the screen themselves on Wayland, so the desktop's XDG portal does
    it -- PickColor, on its Screenshot interface -- showing a magnifier until they click, and
    handing back the colour under it.

        pickScreenColour((Colour c) { fill = c; }, (string why) { if (why) showError(why); });

    It returns at once: the asking happens on a thread of its own, and `picked` or `failed` is
    called on the UI thread when there's an answer -- `failed` with null when they changed their
    mind, as Escape does, or with why when there's no portal to ask, or it said no.

    Linux and the BSDs, where the portal is; elsewhere it fails at once.
*/
void pickScreenColour(void delegate(Colour) picked, void delegate(string why) failed = null)
{
    version (PortalDesktop)
    {
        import core.thread : Thread;
        auto t = new Thread({
            Colour c;
            string why;
            const ok = ask(c, why);
            import mayfair.windowing.platform : Platform;
            Platform.runLater({
                if (ok && picked)
                    picked(c);
                else if (!ok && failed)
                    failed(why);
            });
        });
        t.isDaemon = true;
        t.start();
    }
    else if (failed)
        failed("Picking a colour off the screen isn't available here");
}

/// Whether there might be a portal to pick with: Linux and the BSDs. Whether there is, and it
/// can, is only known by asking it.
enum canPickScreenColour = isPortalDesktop;

version (linux) version = PortalDesktop;
else version (FreeBSD) version = PortalDesktop;
else version (OpenBSD) version = PortalDesktop;
else version (NetBSD) version = PortalDesktop;
else version (DragonFlyBSD) version = PortalDesktop;

version (PortalDesktop) private enum isPortalDesktop = true;
else private enum isPortalDesktop = false;

version (PortalDesktop):

import mayfair.notifications.dbus;

private enum desktop = "org.freedesktop.portal.Desktop";
private enum desktopPath = "/org/freedesktop/portal/desktop";
private enum request = "org.freedesktop.portal.Request";

/*
    Asks the portal, and waits for its answer: on the thread of its own. The Request's Response
    signal is listened for before asking, so an answer can't come before it's being listened for;
    and the person has as long as they like to pick, up to ten minutes.
*/
private bool ask(out Colour colour, out string why)
{
    import core.sys.posix.poll : poll, pollfd, POLLIN;
    import core.stdc.string : strcmp;
    import core.time : MonoTime, minutes;
    import std.string : fromStringz;

    LibDBus d;
    if (!d.open())
    {
        why = "There's no D-Bus here to ask the desktop with";
        return false;
    }
    DBusError err;
    d.fn.error_init(&err);
    auto conn = d.fn.bus_get_private(DBusBusType.session, &err);
    if (!conn)
    {
        why = "There's no session bus to ask the desktop on";
        d.fn.error_free(&err);
        return false;
    }
    d.fn.connection_set_exit_on_disconnect(conn, 0);
    scope (exit)
    {
        d.fn.connection_close(conn);
        d.fn.connection_unref(conn);
    }
    d.fn.bus_add_match(conn, "type='signal',interface='" ~ request ~ "',member='Response'", &err);
    if (d.fn.error_is_set(&err))
        d.fn.error_free(&err);

    auto call = d.fn.message_new_method_call(desktop, desktopPath, "org.freedesktop.portal.Screenshot", "PickColor");
    DBusMessageIter args;
    d.fn.message_iter_init_append(call, &args);
    Writer(&d, &args).str("").array("{sv}", (Writer w) {});
    auto reply = d.fn.connection_send_with_reply_and_block(conn, call, 5000, &err);
    d.fn.message_unref(call);
    if (!reply)
    {
        why = "The desktop can't pick a colour off the screen: " ~ fromStringz(err.message).idup;
        d.fn.error_free(&err);
        return false;
    }
    const(char)* handlePtr;
    d.fn.message_get_args(reply, &err, typeObjectPath, &handlePtr, typeInvalid);
    const handle = handlePtr ? fromStringz(handlePtr).idup : null;
    d.fn.message_unref(reply);
    if (!handle.length)
    {
        why = "The desktop didn't say where it would answer";
        d.fn.error_free(&err);
        return false;
    }

    int fd;
    d.fn.connection_get_unix_fd(conn, &fd);
    const until = MonoTime.currTime + 10.minutes;
    while (MonoTime.currTime < until)
    {
        for (auto m = d.fn.connection_pop_message(conn); m; m = d.fn.connection_pop_message(conn))
        {
            scope (exit) d.fn.message_unref(m);
            if (!d.fn.message_is_signal(m, request, "Response"))
                continue;
            const path = d.fn.message_get_path(m);
            if (!path || fromStringz(path) != handle)
                continue;
            // 0 is a colour picked; anything else, they changed their mind, or it failed
            DBusMessageIter it;
            uint response = 2;
            if (d.fn.message_iter_init(m, &it) && d.fn.message_iter_get_arg_type(&it) == typeUint32)
                d.fn.message_iter_get_basic(&it, &response);
            if (response != 0 || !d.fn.message_iter_next(&it) || !readColour(d, &it, colour))
                return false; // why's null: nothing to tell them
            return true;
        }
        pollfd[1] fds = [pollfd(fd, POLLIN)];
        poll(fds.ptr, 1, 1000);
        if (!d.fn.connection_read_write(conn, 0))
        {
            why = "The session bus went away";
            return false;
        }
    }
    return false;
}

/// The "color" of a Response's results, an a{sv} whose value is (ddd), red, green and blue from 0 to 1.
private bool readColour(ref LibDBus d, DBusMessageIter* results, out Colour colour) nothrow @nogc
{
    import core.stdc.string : strcmp;
    if (d.fn.message_iter_get_arg_type(results) != typeArray)
        return false;
    DBusMessageIter entries;
    d.fn.message_iter_recurse(results, &entries);
    while (d.fn.message_iter_get_arg_type(&entries) == typeDictEntry)
    {
        DBusMessageIter entry, value, rgb;
        d.fn.message_iter_recurse(&entries, &entry);
        const(char)* key;
        d.fn.message_iter_get_basic(&entry, &key);
        if (key && strcmp(key, "color") == 0 && d.fn.message_iter_next(&entry)
            && d.fn.message_iter_get_arg_type(&entry) == typeVariant)
        {
            d.fn.message_iter_recurse(&entry, &value);
            if (d.fn.message_iter_get_arg_type(&value) != typeStruct)
                return false;
            d.fn.message_iter_recurse(&value, &rgb);
            double[3] c;
            foreach (i; 0 .. 3)
            {
                if (d.fn.message_iter_get_arg_type(&rgb) != typeDouble)
                    return false;
                d.fn.message_iter_get_basic(&rgb, &c[i]);
                d.fn.message_iter_next(&rgb);
            }
            static ubyte channel(double v) nothrow @nogc { return v <= 0 ? 0 : v >= 1 ? 255 : cast(ubyte)(v * 255 + 0.5); }
            colour = Colour(channel(c[0]), channel(c[1]), channel(c[2]));
            return true;
        }
        if (!d.fn.message_iter_next(&entries))
            break;
    }
    return false;
}
