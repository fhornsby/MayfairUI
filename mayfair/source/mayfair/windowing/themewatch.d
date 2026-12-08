module mayfair.windowing.themewatch;

/*
    The desktop going light or dark while an app sits idle. SDL hears it from the XDG portal's
    SettingChanged signal, but only when it pumps events, and an idle app waits on the window
    system alone: the change went unheard until the next input, so a window left in the
    background kept the old scheme until the pointer next crossed it.

    So a thread of its own listens on the session bus too. It sleeps in poll() with nothing to
    do, as the notifications' bus thread does, so it costs nothing in between. What it hears it
    keeps (heardScheme, which systemColourScheme goes by), and it wakes the loop with SDL's own
    event for a change of theme. It's stopped before SDL is, as the loop ends.

    Linux and the BSDs, where the portal is; elsewhere SDL hears the system itself.
*/

version (linux) version = PortalDesktop;
else version (FreeBSD) version = PortalDesktop;
else version (OpenBSD) version = PortalDesktop;
else version (NetBSD) version = PortalDesktop;
else version (DragonFlyBSD) version = PortalDesktop;

/// Whether there's a portal here to listen to, and so a thread for it.
version (PortalDesktop) enum watchesTheme = true;
else enum watchesTheme = false;

import core.atomic : atomicLoad, atomicStore;

/// The portal's color-scheme as last heard here: -1 if nothing's been heard, else the portal's
/// own value, 0 for no preference, 1 for dark and 2 for light.
shared int heardScheme = -1;

version (PortalDesktop):

import core.thread : Thread;
import mayfair.log : logWarning;
import mayfair.notifications.dbus;

private __gshared Thread thread;
private __gshared int[2] wake = [-1, -1]; // a pipe the thread polls, written to to stop it
private shared bool stopping;

/// Starts listening, if it isn't already. Called once SDL has started, as the loop does.
void startThemeWatch() nothrow
{
    import core.sys.posix.fcntl : fcntl, F_SETFL, O_NONBLOCK;
    import core.sys.posix.unistd : pipe;
    if (thread)
        return;
    if (pipe(wake) != 0)
        return;
    fcntl(wake[0], F_SETFL, O_NONBLOCK);
    fcntl(wake[1], F_SETFL, O_NONBLOCK);
    atomicStore(stopping, false);
    try
    {
        thread = new Thread(&run);
        thread.isDaemon = true;
        thread.start();
    }
    catch (Exception)
        thread = null;
}

/// Stops listening and waits for the thread: before SDL stops, so it posts no event after.
void stopThemeWatch() nothrow
{
    import core.sys.posix.unistd : close, write;
    if (!thread)
        return;
    atomicStore(stopping, true);
    ubyte one = 1;
    write(wake[1], &one, 1);
    try
        thread.join(false);
    catch (Exception) {}
    thread = null;
    close(wake[0]);
    close(wake[1]);
}

// The portal's settings, as SDL watches them
private enum settingsInterface = "org.freedesktop.portal.Settings";
private enum appearance = "org.freedesktop.appearance";
private enum rule = "type='signal',interface='" ~ settingsInterface ~ "',member='SettingChanged',"
    ~ "path='/org/freedesktop/portal/desktop',arg0='" ~ appearance ~ "'";

// ---- From here on, the thread's

private void run()
{
    import core.sys.posix.poll : poll, pollfd, POLLIN, POLLHUP, POLLERR;
    LibDBus d;
    if (!d.open())
        return; // no libdbus: SDL has none either, and hears nothing from the portal
    DBusError err;
    d.fn.error_init(&err);
    auto conn = d.fn.bus_get_private(DBusBusType.session, &err);
    if (!conn)
    {
        d.fn.error_free(&err);
        return; // no session bus, so no portal to hear
    }
    d.fn.connection_set_exit_on_disconnect(conn, 0);
    d.fn.bus_add_match(conn, rule.ptr, &err);
    if (d.fn.error_is_set(&err))
    {
        logWarning("Couldn't listen for the desktop going light or dark: %s", err.message);
        d.fn.error_free(&err);
    }
    else
    {
        d.fn.connection_flush(conn);
        int fd;
        d.fn.connection_get_unix_fd(conn, &fd);
        for (;;)
        {
            receive(d, conn);
            pollfd[2] fds = [pollfd(fd, POLLIN), pollfd(wake[0], POLLIN)];
            const ready = poll(fds.ptr, 2, -1);
            if (atomicLoad(stopping))
                break;
            if (ready < 0)
                continue; // a signal interrupted it
            if ((fds[0].revents & (POLLHUP | POLLERR)) || !d.fn.connection_read_write(conn, 0))
                break; // the bus is gone: SDL's left to hear what it can
        }
    }
    d.fn.connection_close(conn);
    d.fn.connection_unref(conn);
}

// Every message that's come in: a change of color-scheme is kept, and the loop woken for it
private void receive(ref LibDBus d, DBusConnection* conn) nothrow @nogc
{
    for (auto m = d.fn.connection_pop_message(conn); m; m = d.fn.connection_pop_message(conn))
    {
        scope(exit) d.fn.message_unref(m);
        if (!d.fn.message_is_signal(m, settingsInterface, "SettingChanged"))
            continue;
        const scheme = colourScheme(d, m);
        if (scheme < 0)
            continue;
        atomicStore(heardScheme, scheme);
        wakeLoop();
    }
}

/*
    The color-scheme a SettingChanged carries -- its arguments are the namespace, the key and the
    value in a variant, a uint32 -- or -1 when it's some other setting's.
*/
private int colourScheme(ref LibDBus d, DBusMessage* m) nothrow @nogc
{
    import core.stdc.string : strcmp;
    DBusMessageIter it, inner;
    const(char)* ns, key;
    if (!d.fn.message_iter_init(m, &it) || d.fn.message_iter_get_arg_type(&it) != typeString)
        return -1;
    d.fn.message_iter_get_basic(&it, &ns);
    if (!d.fn.message_iter_next(&it) || d.fn.message_iter_get_arg_type(&it) != typeString)
        return -1;
    d.fn.message_iter_get_basic(&it, &key);
    if (strcmp(ns, appearance) != 0 || strcmp(key, "color-scheme") != 0)
        return -1;
    if (!d.fn.message_iter_next(&it) || d.fn.message_iter_get_arg_type(&it) != typeVariant)
        return -1;
    d.fn.message_iter_recurse(&it, &inner);
    if (d.fn.message_iter_get_arg_type(&inner) != typeUint32)
        return -1;
    uint value;
    d.fn.message_iter_get_basic(&inner, &value);
    return value <= 2 ? cast(int) value : 0;
}

// SDL's own event for a change of theme, which the loop takes as it would SDL's: safe from any
// thread, and it wakes a loop waiting for events
private void wakeLoop() nothrow @nogc
{
    import sdl : SDL_Event, SDL_EventType, SDL_PushEvent;
    SDL_Event event;
    event.type = SDL_EventType.SDL_EVENT_SYSTEM_THEME_CHANGED;
    SDL_PushEvent(&event);
}
