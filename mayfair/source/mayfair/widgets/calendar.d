module mayfair.widgets.calendar;

import core.time : days;
import std.datetime.date : AllowDayOverflow, Date, DayOfWeek, Month;
import mayfair.accessibility;
import mayfair.layout;
import mayfair.properties;
import mayfair.widgets.button;
import mayfair.widgets.buttonbase;
import mayfair.widgets.grid;
import mayfair.widgets.icon;
import mayfair.widgets.input;
import mayfair.widgets.label;
import mayfair.widgets.layouts;
import mayfair.widgets.styling;
import mayfair.widgets.widget;

/*
    A month at a time, to pick a day from: GTK's Calendar, as GNOME Calendar has it in its
    sidebar. The month and the year each have arrows either side, and below them the days in
    weeks, with each week's number down the side.

        auto calendar = new Calendar();                          // today, chosen
        calendar.dateProperty.addListener((Date was, Date now) { showDay(now); });
        calendar.setMarkedDates([Date(2026, 12, 25)]);           // a dot under each

    A click on a day chooses it, and so does Enter or Space; the arrow keys move a day or a week,
    Page Up and Page Down a month (with Shift, a year), and Home and End to the month's first and
    last. The days of the months either side fill out its first and last weeks, faded, and choosing
    one goes to its month. Today is picked out, the day chosen is, and so is its week.

    It's always six weeks, so it doesn't change height from one month to the next, and they start
    on firstDayOfWeek: Monday, as ISO 8601 has it, and as the week numbers count. Its text is
    English, as the rest of Mayfair's is.

    Tab reaches one day, the one chosen (or the first of the month, while another's showing), and
    the arrows go on from there, so a month is one stop rather than forty-two.

    Its style class is "calendar", made of a `.header` with a `.month` and a `.year` in it -- each
    a `.previous` and a `.next` button either side of a `.title` -- and the `.days`: a grid of
    `.weekday` names along the top, `.week-number`s down the side, the `.selected-week` behind
    the week chosen, and a `.day` for each, which is :selected, :today, :other-month and :marked
    as it is, with a `.dot` under its number. To a screen reader each day is a button named
    for its date, selected while it's chosen.
*/
class Calendar : Column
{
public:
    /// A calendar with `date` chosen, or today.
    this(Date date = Date.init)
    {
        import std.datetime.systime : Clock;
        styleClass.add("calendar");
        _today = cast(Date) Clock.currTime;
        _date = date == Date.init ? _today : date;
        _shown = Date(_date.year, _date.month, 1);
        build();
        refresh();
    }

    /// The day chosen.
    mixin(declareProperty!(Date, "date", "Date.init", q{ dateChanged(); }));

    /// Today, which is picked out. The day the calendar was made on, until it's told otherwise: an
    /// app open past midnight moves it on.
    mixin(declareProperty!(Date, "today", "Date.init", q{ refresh(); }));

    /// The day its weeks start on.
    mixin(declareProperty!(DayOfWeek, "firstDayOfWeek", "DayOfWeek.mon", q{ refresh(); }));

    /// Whether each week's number is down the side.
    mixin(declareProperty!(bool, "showWeekNumbers", "true", q{ refresh(); }));

    /// The days with something on: a dot under each. A calendar app gives it the days of the month
    /// it's showing as shownMonth changes.
    mixin(declareProperty!(Date[], "markedDates", "null", q{ refresh(); }));

    /// The first of the month it's showing.
    mixin(declareReadOnlyProperty!(Date, "shownMonth", "Date.init"));

    /// Shows the month `date` is in, without choosing anything.
    final void showMonth(Date date)
    {
        const first = Date(date.year, date.month, 1);
        if (first == _shown)
            return;
        _shown = first;
        refresh();
    }

    /// Shows the month before, or after, or the year: what the arrows do.
    final void showPreviousMonth() { showMonth(moved(_shown, -1)); }
    final void showNextMonth() { showMonth(moved(_shown, 1)); } /// ditto
    final void showPreviousYear() { showMonth(moved(_shown, -12)); } /// ditto
    final void showNextYear() { showMonth(moved(_shown, 12)); } /// ditto

    /// What to do when a day's chosen by a click, Enter or Space -- not as the arrow keys move
    /// the choice -- as a drop-down calendar closes then.
    final void setOnAction(void delegate() handler) nothrow @nogc { _onAction = handler; }

    /// ditto
    final This onAction(this This)(void delegate() handler)
    {
        _onAction = handler;
        return cast(This) this;
    }

    /// The date in the cell at `week`, from 0 to 5, and `day`, from 0 to 6, as it's showing now.
    final Date dateAt(int week, int day) const
    {
        return gridStart + (week * 7 + day).days;
    }

    /// Moves keyboard focus to the day chosen, if it's showing, or else the first of the month.
    final void focusDay()
    {
        focusStop(true);
    }

protected:
    // As wide as its days, like a control, rather than stretched: the days' size is the stylesheet's
    override float computeMaxWidth() const nothrow @nogc { return usePrefSize; }

private:
    Date _shown;
    Grid _grid;
    Label _monthTitle, _yearTitle;
    Label[7] _weekdays;
    Label[6] _weekNumbers;
    Day[42] _days;
    Widget _week;
    void delegate() _onAction;

    static immutable string[12] monthNames = ["January", "February", "March", "April", "May", "June",
        "July", "August", "September", "October", "November", "December"];
    static immutable string[7] dayNames = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday",
        "Friday", "Saturday"];

    void build()
    {
        auto header = new Row().styleClass("header");
        header.setAlignment(Pos.centre);
        _monthTitle = new Label().styleClass("title");
        _yearTitle = new Label().styleClass("title");
        header.add(stepper("month", _monthTitle, "Previous month", "Next month",
                           { showPreviousMonth(); }, { showNextMonth(); }).grow(1));
        header.add(stepper("year", _yearTitle, "Previous year", "Next year",
                           { showPreviousYear(); }, { showNextYear(); }));
        add(header);

        _grid = new Grid().styleClass("days");
        // The week chosen, behind its row: first, so it's drawn under the days
        _week = new Widget().styleClass("selected-week").accessibleHidden(true);
        _grid.add(_week, 0, 1, 8, 1);
        foreach (i; 0 .. 7)
        {
            _weekdays[i] = new Label().styleClass("weekday").accessibleHidden(true);
            _weekdays[i].setTextAlignment(TextAlignment.centre);
            _weekdays[i].setMaxWidth(float.infinity); // the column's width, so it centres over the days
            _grid.add(_weekdays[i], i + 1, 0);
        }
        foreach (w; 0 .. 6)
        {
            _weekNumbers[w] = new Label().styleClass("week-number").accessibleHidden(true);
            _weekNumbers[w].setTextAlignment(TextAlignment.centre);
            _weekNumbers[w].setMargin(Insets(0, 6, 0, 0)); // apart from the days, but in the week's band
            _grid.add(_weekNumbers[w], 0, w + 1);
            foreach (d; 0 .. 7)
            {
                auto day = new Day(this, w * 7 + d);
                _days[w * 7 + d] = day;
                _grid.add(day, d + 1, w + 1);
            }
        }
        add(_grid);
    }

    Row stepper(string name, Label title, string less, string more, void delegate() back, void delegate() on)
    {
        auto row = new Row().styleClass(name);
        row.setAlignment(Pos.centre);
        auto previous = new Button().graphic(new Icon("go-previous-symbolic")).styleClass("previous");
        previous.setAccessibleText(less);
        previous.setOnAction(back);
        auto next = new Button().graphic(new Icon("go-next-symbolic")).styleClass("next");
        next.setAccessibleText(more);
        next.setOnAction(on);
        title.setTextAlignment(TextAlignment.centre);
        title.setGrow(1);
        row.add(previous).add(title).add(next);
        return row;
    }

    // The first day in the grid: the week's first on or before the first of the month
    Date gridStart() const
    {
        const back = (cast(int) _shown.dayOfWeek - cast(int) _firstDayOfWeek + 7) % 7;
        return _shown - back.days;
    }

    static Date moved(Date d, int months)
    {
        auto m = Date(d.year, d.month, 1);
        m.add!"months"(months, AllowDayOverflow.no);
        return m;
    }

    void dateChanged()
    {
        // Choosing a day in another month goes to it
        _shown = Date(_date.year, _date.month, 1);
        refresh();
    }

    void refresh()
    {
        if (!_grid)
            return;
        import std.conv : to;
        _setShownMonth(_shown);
        _monthTitle.setText(monthNames[_shown.month - 1]);
        _yearTitle.setText(_shown.year.to!string);

        foreach (i; 0 .. 7)
            _weekdays[i].setText(dayNames[(_firstDayOfWeek + i) % 7][0 .. 1]);

        const start = gridStart;
        // Tab's stop: the day chosen, if it's showing, or the first of the month
        const stop = _date.year == _shown.year && _date.month == _shown.month ? _date : _shown;
        int chosenWeek = -1;
        foreach (w; 0 .. 6)
        {
            _weekNumbers[w].setVisible(_showWeekNumbers);
            // A week's number is its Thursday's, as ISO 8601 counts them, whichever day it starts on
            const first = start + (w * 7).days;
            const thursday = first + ((cast(int) DayOfWeek.thu - cast(int) first.dayOfWeek + 7) % 7).days;
            _weekNumbers[w].setText(thursday.isoWeek.to!string);
            foreach (d; 0 .. 7)
            {
                const date = first + d.days;
                auto day = _days[w * 7 + d];
                day.show(date, date == _date, date == _today, date.month != _shown.month,
                         marked(date), date == stop);
                if (date == _date)
                    chosenWeek = w;
            }
        }
        _week.setVisible(chosenWeek >= 0);
        if (chosenWeek >= 0)
            _grid.add(_week, _showWeekNumbers ? 0 : 1, chosenWeek + 1, _showWeekNumbers ? 8 : 7, 1);
        _grid.column(0).maxSize(_showWeekNumbers ? float.infinity : 0);
    }

    bool marked(Date date) const nothrow @nogc
    {
        foreach (m; _markedDates)
            if (m == date)
                return true;
        return false;
    }

    // A day's cell chosen by a click, Enter or Space
    void chose(Date date)
    {
        // Focus follows the choice into another month, shown as it was: by keyboard or not
        Day had;
        foreach (d; _days)
            if (d.isFocusOwner)
                had = d;
        const keyboard = had && had.focusVisible;
        setDate(date);
        if (had)
            focusStop(keyboard);
        if (_onAction)
            _onAction();
    }

    void focusStop(bool keyboard)
    {
        foreach (d; _days)
            if (d.focusTraversable)
            {
                if (!d.isFocusOwner || (keyboard && !d.focusVisible))
                    d.takeFocus(keyboard);
                return;
            }
    }

    // The keys that move the choice, from a day with focus
    void dayKey(ref KeyEvent event)
    {
        Date to = _date;
        switch (event.code)
        {
            case KeyCode.left: to = _date - 1.days; break;
            case KeyCode.right: to = _date + 1.days; break;
            case KeyCode.up: to = _date - 7.days; break;
            case KeyCode.down: to = _date + 7.days; break;
            case KeyCode.pageUp:
                to = _date;
                to.add!"months"(event.shift ? -12 : -1, AllowDayOverflow.no);
                break;
            case KeyCode.pageDown:
                to = _date;
                to.add!"months"(event.shift ? 12 : 1, AllowDayOverflow.no);
                break;
            case KeyCode.home: to = Date(_date.year, _date.month, 1); break;
            case KeyCode.end: to = Date(_date.year, _date.month, _date.daysInMonth); break;
            default: return;
        }
        event.consume();
        // From a month that's showing other than the chosen day's, the keys start at its first
        if (_date.year != _shown.year || _date.month != _shown.month)
            to = _shown;
        setDate(to);
        focusDay();
    }

    static string spoken(Date d)
    {
        import std.format : format;
        return format!"%s %d %s %d"(dayNames[d.dayOfWeek], d.day, monthNames[d.month - 1], d.year);
    }
}

/// One day's cell in a Calendar.
private final class Day : ButtonBase
{
    this(Calendar calendar, int index)
    {
        super(null);
        _calendar = calendar;
        styleClass.add("day");
        setAccessibleRole(AccessibleRole.button);
        setAlignment(Pos.centre);
        YGNodeStyleSetFlexDirection(node, YGFlexDirectionColumn);
        _dot = new Widget().styleClass("dot").accessibleHidden(true);
        adopt(_dot);
        setFocusTraversable(false);
    }

    void show(Date date, bool selected, bool today, bool otherMonth, bool marked, bool stop)
    {
        import std.conv : to;
        _date = date;
        _selected = selected;
        setText(date.day.to!string);
        setAccessibleText(Calendar.spoken(date));
        pseudoClassStateChanged(pseudo!"selected", selected);
        pseudoClassStateChanged(pseudo!"today", today);
        pseudoClassStateChanged(pseudo!"other-month", otherMonth);
        pseudoClassStateChanged(pseudo!"marked", marked);
        setFocusTraversable(stop);
        invalidateAccessible();
    }

    void takeFocus(bool keyboard)
    {
        if (keyboard)
            requestFocusFromKeyboard();
        else
            requestFocus();
    }

    override void fire()
    {
        _calendar.chose(_date);
        super.fire();
    }

protected:
    override void handleKey(ref KeyEvent event)
    {
        if (event.type == KeyEventType.pressed)
        {
            if (event.code == KeyCode.enter || event.code == KeyCode.numpadEnter)
            {
                event.consume();
                fire();
                return;
            }
            _calendar.dayKey(event);
            if (event.consumed)
                return;
        }
        super.handleKey(event);
    }

    override void describeAccessible(ref AccessibleNode node)
    {
        super.describeAccessible(node);
        node.selected(_selected);
    }

private:
    Calendar _calendar;
    Widget _dot;
    Date _date;
    bool _selected;
}

unittest
{
    auto c = new Calendar(Date(2026, 12, 9));
    assert(c.shownMonth == Date(2026, 12, 1));
    // December 2026 starts on a Tuesday: Monday the 30th of November is the grid's first
    assert(c.dateAt(0, 0) == Date(2026, 11, 30));
    assert(c.dateAt(5, 6) == Date(2027, 1, 10), "six weeks, always");
    c.setFirstDayOfWeek(DayOfWeek.sun);
    assert(c.dateAt(0, 0) == Date(2026, 11, 29));
    c.setFirstDayOfWeek(DayOfWeek.mon);

    c.showNextMonth();
    assert(c.shownMonth == Date(2027, 1, 1) && c.date == Date(2026, 12, 9), "showing another month chooses nothing");
    c.showPreviousYear();
    assert(c.shownMonth == Date(2026, 1, 1));

    int actions;
    c.setOnAction({ actions++; });
    c.chose(Date(2026, 2, 28));
    assert(c.date == Date(2026, 2, 28) && c.shownMonth == Date(2026, 2, 1) && actions == 1);

    // From the 31st, a month on is the last of the next, not into the one after
    c.setDate(Date(2027, 1, 31));
    auto e = KeyEvent(KeyEventType.pressed);
    e.code = KeyCode.pageDown;
    c.dayKey(e);
    assert(c.date == Date(2027, 2, 28) && e.consumed);
    e = KeyEvent(KeyEventType.pressed);
    e.code = KeyCode.down;
    c.dayKey(e);
    assert(c.date == Date(2027, 3, 7), "a week on, into the next month");
    assert(actions == 1, "the keys move the choice without choosing");
}
