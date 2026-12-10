module mayfair.widgets.toggleswitch;

import core.time : msecs;
import mayfair.accessibility;
import mayfair.animation;
import mayfair.layout;
import mayfair.widgets.layouts : Pos;
import mayfair.widgets.styling;
import mayfair.widgets.toggle;
import mayfair.widgets.widget;

/*
    On or off, as a light switch is: GNOME's and Candle's switch, a rounded track with a thumb that
    slides to one end or the other. For a setting that takes effect at once, where a check box is
    for one that's applied later.

        auto wifi = new Switch();
        wifi.selectedProperty.addListener((bool was, bool now) { turnWifi(now); });

        new Switch("Do Not Disturb")   // its text before it, the switch at the end

    It's a ToggleButton underneath -- selected while it's on, a click or Space turns it over and
    runs its action, and it follows a toggle Action -- drawn as a switch instead of a button. The
    thumb slides between the ends, as the highlight in a segmented control does; one that isn't on
    screen yet starts at its end.

    Its style class is "switch", :selected while it's on, and it's made of a `.track`, after its
    text, with the `.thumb` in it, for a stylesheet to draw. To a screen reader it's a switch,
    toggled while it's on.
*/
class Switch : ToggleButton
{
public:
    this(string text = null)
    {
        super(text);
        styleClass.remove("toggle-button");
        styleClass.add("switch");
        setAccessibleRole(AccessibleRole.switch_);
        setAlignment(Pos.centreLeft);

        // The track holds the thumb between two spacers, whose shares of the room to spare put it
        // where it is: all of it after the thumb while it's off, all of it before while it's on
        _track = new Widget().styleClass("track").accessibleHidden(true);
        YGNodeStyleSetFlexDirection(_track.node, YGFlexDirectionRow);
        YGNodeStyleSetAlignItems(_track.node, YGAlignCenter);
        _before = new Widget().accessibleHidden(true);
        _thumb = new Widget().styleClass("thumb").accessibleHidden(true);
        _after = new Widget().accessibleHidden(true);
        _track.add(_before);
        _track.add(_thumb);
        _track.add(_after);
        adopt(_track);

        // Its text, if it has any, takes the room, so the switch is at the end
        label.setGrow(1);
        label.setMaxWidth(float.infinity);
        textProperty.addListener((string was, string now) { showText(); });
        showText();

        _slide = new Transition(150.msecs, (double t) { place(_from + (_to - _from) * t); });
        selectedProperty.addListener((bool was, bool now) { slideTo(now); });
        place(0);
    }

    /// The thumb's place along the track while it's moving, from 0, off, to 1, on.
    final float position() const nothrow @nogc { return _position; }

protected:
    override float computeMaxWidth() const nothrow @nogc
    {
        // As wide as its track, unless there's text, which a row of settings stretches it out for
        return _hasText ? float.infinity : usePrefSize;
    }

    /// The text grows to push the switch to the end, from its own width rather than nothing,
    /// as a combo box's does to push its arrow there.
    override void placeChild(Widget child) nothrow @nogc
    {
        super.placeChild(child);
        if (child is label)
        {
            YGNodeStyleSetFlexBasisAuto(child.node);
            YGNodeStyleSetFlexShrink(child.node, 0);
        }
    }

    override void unmounted()
    {
        _slide.stop();
        place(_to);
    }

private:
    Widget _track, _thumb, _before, _after;
    Transition _slide;
    float _position = 0, _from = 0, _to = 0;
    bool _hasText; // for computeMaxWidth, which can't read the text

    void slideTo(bool on)
    {
        _from = _position;
        _to = on ? 1 : 0;
        if (scene)
            _slide.playFromStart();
        else
            place(_to);
    }

    void place(double p)
    {
        _position = cast(float) p;
        _before.setGrow(_position);
        _after.setGrow(1 - _position);
    }

    // No text: nothing beside the track, not even the gap
    void showText()
    {
        _hasText = text.length > 0;
        YGNodeStyleSetDisplay(label.node, _hasText ? YGDisplayFlex : YGDisplayNone);
        maxChanged();
    }
}

unittest
{
    auto s = new Switch();
    assert(!s.selected && s.position == 0, "off, at the start");
    s.fire();
    assert(s.selected && s.position == 1, "a click turns it on; off screen, the thumb's straight there");
    s.setSelected(false);
    assert(s.position == 0);
    assert(s.hasStyleClass("switch") && !s.hasStyleClass("toggle-button"), "drawn as a switch, not a button");
    assert(s.accessibleRole == AccessibleRole.switch_);
}
