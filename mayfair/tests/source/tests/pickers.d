module tests.pickers;

import std.datetime.date : Date;
import harness;
import mayfair;

/// The day in `root` a screen reader calls `name`: "Tuesday 15 December 2026".
private Widget day(Widget root, string name)
{
    if (root.styleClass.contains("day") && root.accessibleText == name)
        return root;
    foreach (c; root.children)
        if (auto found = day(c, name))
            return found;
    return null;
}

/// A calendar: a click on a day chooses it and runs the action; the arrows move the choice a day
/// or a week, Page Down a month, and Tab reaches the day chosen; the header's arrows show another
/// month without choosing; and a day of the next month, faded at the end, goes to it.
void calendar()
{
    Calendar cal;
    Button after;
    int actions;
    run("pickers: calendar", {
        auto root = new Column().fillWidth(false).spacing(8).padding(10);
        cal = new Calendar(Date(2026, 12, 9)).today(Date(2026, 12, 9)).onAction({ actions++; });
        after = new Button("After");
        root.add(new Button("Before")).add(cal).add(after);
        return cast(Widget) root;
    }, (Driver d) {
        d.click(day(cal, "Tuesday 15 December 2026"));
        d.ui({
            d.expect(cal.date, Date(2026, 12, 15), "a click chooses the day");
            d.expect(actions, 1, "and runs the action");
        });
        d.key(SDL_Keycode.SDLK_RIGHT);
        d.key(SDL_Keycode.SDLK_DOWN);
        d.ui({
            d.expect(cal.date, Date(2026, 12, 23), "the arrows move it a day and a week");
            d.check(day(cal, "Wednesday 23 December 2026").isFocusOwner, "focus goes with it");
            d.expect(actions, 1, "without the action");
        });
        d.key(SDL_Keycode.SDLK_PAGEDOWN);
        d.ui({ d.expect(cal.date, Date(2027, 1, 23), "Page Down, a month"); d.expect(cal.shownMonth, Date(2027, 1, 1)); });
        d.key(SDL_Keycode.SDLK_TAB);
        d.ui({ d.check(after.isFocusOwner, "the month is one Tab stop"); });
        d.key(SDL_Keycode.SDLK_TAB, SDL_Keymod.KMOD_SHIFT);
        d.ui({ d.check(day(cal, "Saturday 23 January 2027").isFocusOwner, "Shift+Tab comes back to the day chosen"); });

        Widget next;
        d.ui({ next = cal.children[0].children[0].children[2]; }); // the month's › button
        d.click(next);
        d.ui({
            d.expect(cal.shownMonth, Date(2027, 2, 1), "the arrows show the next month");
            d.expect(cal.date, Date(2027, 1, 23), "without choosing");
        });
        d.click(day(cal, "Monday 1 March 2027"));
        d.ui({
            d.expect(cal.date, Date(2027, 3, 1), "a faded day of the next month chooses it");
            d.expect(cal.shownMonth, Date(2027, 3, 1), "and goes to its month");
        });
    });
}

/// A date picker: a click drops a calendar down on the date, the keys move it there, and Enter
/// chooses and closes it; Escape closes it without choosing.
void datePicker()
{
    DatePicker picker;
    run("pickers: date picker", {
        auto root = new Column().fillWidth(false).spacing(8).padding(10);
        picker = new DatePicker(Date(2026, 12, 24));
        root.add(picker);
        return cast(Widget) root;
    }, (Driver d) {
        d.ui({ d.expect(picker.text, "24 December 2026"); });
        d.click(picker);
        d.ui({
            d.check(picker.showing, "a click drops the calendar down");
            d.expect(picker.scene.showingPopups.length, 1);
            d.check(day(picker.calendar, "Thursday 24 December 2026").isFocusOwner, "with the keys on the date");
        });
        d.key(SDL_Keycode.SDLK_RIGHT);
        d.key(SDL_Keycode.SDLK_RETURN);
        d.ui({
            d.check(!picker.showing, "Enter chooses and closes it");
            d.expect(picker.date, Date(2026, 12, 25));
            d.expect(picker.text, "25 December 2026");
        });
        d.key(SDL_Keycode.SDLK_RETURN);
        d.ui({ d.check(picker.showing, "Enter drops it down again"); });
        d.key(SDL_Keycode.SDLK_RIGHT);
        d.key(SDL_Keycode.SDLK_ESCAPE);
        d.ui({
            d.check(!picker.showing, "and Escape closes it");
            d.expect(picker.date, Date(2026, 12, 25), "without choosing where the arrows got to");
            d.expect(picker.calendar.date, Date(2026, 12, 25), "and the calendar's back on the date for next time");
        });
    });
}
