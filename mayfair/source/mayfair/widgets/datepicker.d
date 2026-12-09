module mayfair.widgets.datepicker;

import std.datetime.date : Date;
import mayfair.accessibility;
import mayfair.layout;
import mayfair.properties;
import mayfair.widgets.buttonbase;
import mayfair.widgets.calendar;
import mayfair.widgets.icon;
import mayfair.widgets.input;
import mayfair.widgets.popup;
import mayfair.widgets.styling;
import mayfair.widgets.widget;

/*
    A date, chosen from a calendar that drops down: JavaFX's DatePicker, and the date buttons in
    GNOME's apps.

        auto due = new DatePicker(Date(2026, 12, 24));
        due.dateProperty.addListener((Date was, Date now) { task.due = now; });

    It shows the date -- "24 December 2026", or as `formatter` writes it -- with a calendar at its
    right. A click, or Enter, Space or Alt+Down, drops a Calendar down below it, on the date, with
    the keys on it; choosing a day there chooses it and closes it, and Escape or a click elsewhere
    closes it without. The text isn't typed into, as a date typed in one country is another
    day in the next.

    Its style class is "date-picker", :showing while the calendar is, and the drop-down is a
    popup with the class "date-picker-popup" round a Calendar, which `calendar` gives, for its
    firstDayOfWeek, markedDates and so on. To a screen reader it's a button whose value is the
    date, expanded while the calendar's showing.
*/
class DatePicker : ButtonBase
{
public:
    /// A picker on `date`, or today.
    this(Date date = Date.init)
    {
        super(null);
        styleClass.add("date-picker");
        setAccessibleRole(AccessibleRole.button);
        // Just the days: a week's number is one more thing to read for someone choosing a date.
        // calendar.showWeekNumbers(true) puts them back
        _calendar = new Calendar(date).showWeekNumbers(false);
        _date = _calendar.date;
        // A day's chosen when it's clicked, or Enter or Space is pressed on it: the arrows only
        // move about the calendar until then
        _calendar.setOnAction({
            setDate(_calendar.date);
            hide();
        });
        label.setGrow(1);
        _icon = new Icon("x-office-calendar-symbolic");
        _icon.styleClass.add("arrow");
        _icon.setAccessibleHidden(true);
        adopt(_icon);
        showDate();
    }

    /// The date chosen.
    mixin(declareProperty!(Date, "date", "Date.init", q{
        _calendar.setDate(_date);
        showDate();
    }));

    /// How the date's written, if not as "24 December 2026".
    mixin(declareProperty!(string delegate(Date), "formatter", "null", q{ showDate(); }));

    /// The calendar that drops down, for its settings.
    final Calendar calendar() nothrow @nogc { return _calendar; }

    /// Whether the calendar's showing.
    final bool showing() const nothrow @nogc { return _popup !is null && _popup.showing; }

    /// Drops the calendar down.
    final void show()
    {
        if (!scene || showing)
            return;
        _calendar.showMonth(_date);
        _popup = new Popup(_calendar);
        _popup.styleClass.add("date-picker-popup");
        _popup.onHidden({
            pseudoClassStateChanged(pseudo!"showing", false);
            _popup.setContent(null); // the calendar's kept, for next time, back on the date
            _calendar.setDate(_date);
            _popup = null;
            invalidateAccessible();
        });
        pseudoClassStateChanged(pseudo!"showing", true);
        _popup.show(this, Side.below, 4);
        _calendar.focusDay();
        invalidateAccessible();
    }

    /// Closes it, if it's showing.
    final void hide()
    {
        if (_popup)
            _popup.hide();
    }

    /// Drops the calendar down: what a click does.
    override void fire()
    {
        show();
        super.fire();
    }

    /// The date as it's shown.
    final string formatted() { return _formatter ? _formatter(_date) : written(_date); }

    /// A date as "24 December 2026".
    static string written(Date d)
    {
        import std.format : format;
        static immutable string[12] months = ["January", "February", "March", "April", "May", "June",
            "July", "August", "September", "October", "November", "December"];
        return format!"%d %s %d"(d.day, months[d.month - 1], d.year);
    }

protected:
    /// The text grows to push the icon to the right, from its own width rather than nothing.
    override void placeChild(Widget child) nothrow @nogc
    {
        super.placeChild(child);
        if (child is label)
        {
            YGNodeStyleSetFlexBasisAuto(child.node);
            YGNodeStyleSetFlexShrink(child.node, 0);
        }
    }

    override void handleKey(ref KeyEvent event)
    {
        if (event.type == KeyEventType.pressed
            && ((event.code == KeyCode.down && event.alt) || event.code == KeyCode.enter
                || event.code == KeyCode.numpadEnter))
        {
            show();
            event.consume();
            return;
        }
        super.handleKey(event);
    }

    override void describeAccessible(ref AccessibleNode node)
    {
        super.describeAccessible(node);
        node.value(formatted);
        node.expanded(showing);
    }

private:
    Calendar _calendar;
    Popup _popup;
    Icon _icon;

    void showDate()
    {
        if (!_calendar)
            return;
        setText(formatted);
        invalidateAccessible();
    }
}

unittest
{
    auto p = new DatePicker(Date(2026, 12, 24));
    assert(p.formatted == "24 December 2026" && p.calendar.date == p.date);
    p.calendar.setDate(Date(2027, 1, 2));
    assert(p.date == Date(2026, 12, 24), "moving about the calendar chooses nothing until a day's chosen");
    p.setDate(Date(2027, 1, 2));
    assert(p.formatted == "2 January 2027");
    p.setFormatter((Date d) => d.toISOExtString);
    assert(p.formatted == "2027-01-02");
    p.setDate(Date(2026, 3, 1));
    assert(p.calendar.date == Date(2026, 3, 1) && p.calendar.shownMonth == Date(2026, 3, 1));
}
