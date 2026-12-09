/*
    A layout from constraints: each child's edges said in terms of the others' and the layout's,
    as Auto Layout says them on Apple's platforms, and solved with Cassowary -- amoeba's
    (vendor/amoeba), Xavier Wang's, in C.

        auto layout = new ConstraintLayout();
        layout.add(ok, "right == parent.right - 12; bottom == parent.bottom - 12");
        layout.add(cancel, "right == ok.left - 8; centreY == ok.centreY");
        layout.add(notes, "left == 12; top == 12; right == parent.right - 12; bottom <= ok.top - 12");

    or in a view:

        <ConstraintLayout>
            <Button id="ok" text="OK" ConstraintLayout.constraints="right == parent.right - 12; bottom == parent.bottom - 12"/>
            <Button id="cancel" text="Cancel" ConstraintLayout.constraints="right == ok.left - 8; centreY == ok.centreY"/>
        </ConstraintLayout>

    A constraint is two sums of edges and numbers, `==`, `<=` or `>=` each other. An edge is
    left, right, top, bottom, width, height, centreX or centreY, of a child named by its id, or of
    `parent`, the layout; one with no name is of the child the constraint came with, or, said of
    the layout itself, of the layout. A sum can multiply an edge by a number -- `width == 2 *
    other.width`, `centreX == parent.width / 3` -- but not by another edge: Cassowary's are linear.
    Constraints are separated by `;` or new lines.

    Each is required, unless it says otherwise after an @: `width == 200 @strong`, and strong,
    medium and weak, or a number, give way to what's stronger. Required ones that can't all be
    met are left out, with a warning, as Auto Layout leaves them.

    What a constraint doesn't say, the layout does, more weakly than anything said:

    - A child is as big as it likes (medium), as wide as it can be squeezed to, and never less
      than nothing (required). A control is held to its preferred size inside whatever it's
      given, as everywhere in Mayfair, at its top left.
    - A child is inside the layout, where it can be (stronger than medium, so what's too big is
      squeezed rather than spilt), and at the top left where nothing places it (weak).
    - The layout is as small as holds them all: its preferred size, which constraints on
      `parent` can change -- `parent.width >= 400 @strong`.

    So a constraint only has to say what matters: two buttons tied to the bottom right corner, a
    list between them and the top. The constraints a child came with go when it's taken out; one
    naming a child that isn't there, by id, waits until it is.

    Constraints are solved as the layout's laid out, without allocating, in a solver made again
    whenever children or constraints change: amoeba keeps what it worked out last, so each solve
    is a few steps from the last one.
*/
module mayfair.widgets.constraints;

import amoeba_c;
import mayfair.layout;
import mayfair.log;
import mayfair.properties;
import mayfair.widgets.layouts;
import mayfair.widgets.widget;

/// An edge or a measurement of a child, or of the layout, that a constraint can say.
enum ConstraintAttribute { left, right, top, bottom, width, height, centreX, centreY }

/// How firmly a constraint holds. Anything between them is a strength too: `cast(ConstraintStrength) 500`.
enum ConstraintStrength : float
{
    weak = AM_WEAK,
    medium = AM_MEDIUM,
    strong = AM_STRONG,
    required = float.infinity,
}

/// A constraint that couldn't be read: what was wrong, and where.
class ConstraintException : Exception
{
    this(string msg, string file = __FILE__, size_t line = __LINE__) pure nothrow @safe
    {
        super(msg, file, line);
    }
}

/*
    A sum of edges and a number, for constraints said in D rather than as text:

        layout.constrain(layout[ok].right.equals(layout.edges.right - 12));
        layout.constrain(layout[notes].width.atLeast(2 * layout[ok].width), ConstraintStrength.strong);
*/
struct ConstraintExpression
{
    private Term[] terms;
    private float constant = 0;

    ConstraintExpression opBinary(string op)(float k) pure nothrow
        if (op == "+" || op == "-" || op == "*" || op == "/")
    {
        ConstraintExpression e = dup;
        static if (op == "+") e.constant += k;
        else static if (op == "-") e.constant -= k;
        else
        {
            static if (op == "/") k = 1 / k;
            foreach (ref t; e.terms)
                t.coefficient *= k;
            e.constant *= k;
        }
        return e;
    }

    ConstraintExpression opBinaryRight(string op)(float k) pure nothrow
        if (op == "+" || op == "*")
    {
        return opBinary!op(k);
    }

    ConstraintExpression opBinaryRight(string op : "-")(float k) pure nothrow
    {
        return -this + k;
    }

    ConstraintExpression opBinary(string op)(ConstraintExpression other) pure nothrow
        if (op == "+" || op == "-")
    {
        ConstraintExpression e = dup;
        const sign = op == "+" ? 1 : -1;
        foreach (t; other.terms)
            e.terms ~= Term(t.who, t.attribute, sign * t.coefficient);
        e.constant += sign * other.constant;
        return e;
    }

    ConstraintExpression opUnary(string op : "-")() pure nothrow
    {
        return this * -1;
    }

    /// That this is the same as `other`.
    LayoutConstraint equals(ConstraintExpression other) pure nothrow { return LayoutConstraint(this - other, Relation.equal); }
    /// ditto
    LayoutConstraint equals(float other) pure nothrow { return LayoutConstraint(this - other, Relation.equal); }
    /// That this is no more than `other`.
    LayoutConstraint atMost(ConstraintExpression other) pure nothrow { return LayoutConstraint(this - other, Relation.atMost); }
    /// ditto
    LayoutConstraint atMost(float other) pure nothrow { return LayoutConstraint(this - other, Relation.atMost); }
    /// That this is no less than `other`.
    LayoutConstraint atLeast(ConstraintExpression other) pure nothrow { return LayoutConstraint(this - other, Relation.atLeast); }
    /// ditto
    LayoutConstraint atLeast(float other) pure nothrow { return LayoutConstraint(this - other, Relation.atLeast); }

private:
    ConstraintExpression dup() pure nothrow
    {
        ConstraintExpression e;
        e.terms = terms.dup;
        e.constant = constant;
        return e;
    }
}

/// That an ConstraintExpression is `==`, `<=` or `>=` nothing: what equals(), atMost() and atLeast() make.
struct LayoutConstraint
{
    private ConstraintExpression expression;
    private Relation relation;
}

/// A child's edges, or the layout's, to make Expressions of. See ConstraintLayout.opIndex.
struct ConstraintAnchors
{
    private Who who;

    ConstraintExpression left() pure nothrow { return of(ConstraintAttribute.left); }
    ConstraintExpression right() pure nothrow { return of(ConstraintAttribute.right); }
    ConstraintExpression top() pure nothrow { return of(ConstraintAttribute.top); }
    ConstraintExpression bottom() pure nothrow { return of(ConstraintAttribute.bottom); }
    ConstraintExpression width() pure nothrow { return of(ConstraintAttribute.width); }
    ConstraintExpression height() pure nothrow { return of(ConstraintAttribute.height); }
    ConstraintExpression centreX() pure nothrow { return of(ConstraintAttribute.centreX); }
    ConstraintExpression centreY() pure nothrow { return of(ConstraintAttribute.centreY); }

    /// The edge `a`.
    ConstraintExpression of(ConstraintAttribute a) pure nothrow
    {
        ConstraintExpression e;
        e.terms = [Term(who, a, 1)];
        return e;
    }
}

/// Places its children where constraints say. See the module's documentation.
class ConstraintLayout : CustomLayout
{
public:
    this() nothrow @nogc {}

    ~this()
    {
        if (_solver)
            am_delsolver(_solver);
    }

    /*
        Constraints of the layout's own, as text: between children, by their ids, or on the
        layout -- `width >= 300` is the layout's. What a view says on the layout itself:
        `<ConstraintLayout constraints="ok.width == cancel.width">`. Setting it again replaces
        those it set before, and no others.
    */
    mixin(declareProperty!(string, "constraints", "null", q{
        removeRules((ref r) => r.fromProperty);
        foreach (r; parse(_constraints, Who.parent))
        {
            r.fromProperty = true;
            _rules ~= r;
        }
        rebuild();
    }));

    alias add = Widget.add;

    /*
        Adds `child`, with `constraints` on it as text: its own edges are those with no name. They
        go when it's taken out. Throws a ConstraintException if they can't be read.
    */
    final ConstraintLayout add(Widget child, string constraints)
    {
        auto rules = parse(constraints, Who(child));
        foreach (ref r; rules)
            r.subject = child;
        _rules ~= rules;
        Widget.add(child);
        return this;
    }

    /// Adds `constraints`, as text, as the constraints property's are, but to those already there.
    final ConstraintLayout constrain(string constraints)
    {
        _rules ~= parse(constraints, Who.parent);
        rebuild();
        return this;
    }

    /// Adds `constraint`, said in D (see ConstraintExpression), as firmly as `strength` says.
    final ConstraintLayout constrain(LayoutConstraint constraint, ConstraintStrength strength = ConstraintStrength.required)
    {
        _rules ~= Rule(constraint.expression.dup, constraint.relation, strength);
        rebuild();
        return this;
    }

    /// Takes out every constraint, but for those the constraints property sets.
    final ConstraintLayout clearConstraints()
    {
        removeRules((ref r) => !r.fromProperty);
        rebuild();
        return this;
    }

    /// `child`'s edges, for a constraint said in D. It doesn't have to be in the layout yet.
    final ConstraintAnchors opIndex(Widget child) pure nothrow { return ConstraintAnchors(Who(child)); }

    /// The layout's own edges, for a constraint said in D: `parent` in one said as text.
    final ConstraintAnchors edges() pure nothrow { return ConstraintAnchors(Who.parent); }

    /// Where `child` was put the last time the layout was arranged, inside its padding, and how
    /// big: left, top, width and height.
    final float[4] frameOf(const Widget child) const nothrow @nogc
    {
        foreach (ref box; _boxes)
            if (box.child is child)
                return box.values;
        return [0, 0, 0, 0];
    }

protected:
    override void placeChild(Widget child) nothrow @nogc
    {
        setCell(child, true, true, Pos.topLeft);
    }

    override void childAdded(Widget child)
    {
        rebuild();
    }

    override void childRemoved(Widget child)
    {
        // What came with it goes; what names it waits for it to be back, if it was named by id
        removeRules((ref r) => r.subject is child || r.mentions(child));
        rebuild();
    }

    override void measureContent(float width, float height, out float w, out float h) nothrow @nogc
    {
        if (!_solver)
            return;
        solve(float.nan, float.nan);
        w = _layout[0];
        h = _layout[1];
        if (width == width && w > width)
        {
            // Too wide for what it's given: as tall as it is squeezed to that
            solve(width, float.nan);
            w = width;
            h = _layout[1];
        }
    }

    override void arrange(float width, float height) nothrow @nogc
    {
        if (!_solver)
            return;
        solve(width, height);
        foreach (ref box; _boxes)
            layoutCell(box.child, box.values[0], box.values[1], box.values[2], box.values[3]);
    }

private:
    struct Box
    {
        Widget child;
        float[4] values = 0;    // left, top, width, height, as the solver last had them
        am_Id[4] ids;
        float[2] preferred = 0;
    }

    am_Solver* _solver;
    Rule[] _rules;
    Box[] _boxes;
    float[] _layout;            // its own width and height, where the solver can find them
    am_Id[2] _layoutIds;
    bool _sizeGiven;            // whether the layout's size is being suggested to the solver

    enum ConstraintStrength inside = cast(ConstraintStrength) 10_000; // children kept in: above a size they'd like

    void removeRules(bool delegate(ref Rule) nothrow which)
    {
        Rule[] kept;
        foreach (ref r; _rules)
            if (!which(r))
                kept ~= r;
        _rules = kept;
    }

    /*
        Makes the solver again, for the children and constraints there are now: a variable for
        each child's left, top, width and height, and for the layout's width and height, with what
        the layout says unless told otherwise, then every constraint that can be.
    */
    void rebuild()
    {
        if (_solver)
            am_delsolver(_solver);
        _solver = am_newsolver(null, null);
        _sizeGiven = false;
        // Where the solver writes: neither moves while it has them
        _layout = new float[2];
        _boxes = new Box[children.length];

        foreach (i; 0 .. 2)
        {
            _layoutIds[i] = am_newvariable(_solver, &_layout[i]);
            addRule([Term(Who.parent, i ? ConstraintAttribute.height : ConstraintAttribute.width, 1)], Relation.atLeast, ConstraintStrength.required);
            addRule([Term(Who.parent, i ? ConstraintAttribute.height : ConstraintAttribute.width, 1)], Relation.equal, ConstraintStrength.weak);
        }
        foreach (i, child; children)
        {
            auto box = &_boxes[i];
            box.child = cast(Widget) child;
            foreach (v; 0 .. 4)
                box.ids[v] = am_newvariable(_solver, &box.values[v]);
            auto me = Who(box.child);
            foreach (a; [ConstraintAttribute.width, ConstraintAttribute.height])
                addRule([Term(me, a, 1)], Relation.atLeast, ConstraintStrength.required);
            foreach (a; [ConstraintAttribute.left, ConstraintAttribute.top])
            {
                addRule([Term(me, a, 1)], Relation.atLeast, inside);
                addRule([Term(me, a, 1)], Relation.equal, ConstraintStrength.weak);
            }
            addRule([Term(me, ConstraintAttribute.right, 1), Term(Who.parent, ConstraintAttribute.width, -1)], Relation.atMost, inside);
            addRule([Term(me, ConstraintAttribute.bottom, 1), Term(Who.parent, ConstraintAttribute.height, -1)], Relation.atMost, inside);
            am_addedit(_solver, box.ids[2], ConstraintStrength.medium);
            am_addedit(_solver, box.ids[3], ConstraintStrength.medium);
        }

        string[] missing;
        foreach (ref r; _rules)
        {
            string name;
            if (!r.resolvable(this, name))
            {
                missing ~= name;
                continue;
            }
            const result = addRule(r.terms, r.relation, r.strength, r.constant);
            if (result == AM_UNSATISFIED || result == AM_UNBOUND)
            {
                const text = r.text.length ? r.text : "one said in D";
                logWarning("ConstraintLayout: %.*s can't be met alongside the others, so is left out",
                           cast(int) text.length, text.ptr);
            }
        }
        // Once it's in a window, what's named should be there: before then, a view's still adding
        if (scene)
            foreach (name; missing)
                logWarning("ConstraintLayout: nothing in it has the id %.*s", cast(int) name.length, name.ptr);
        childLayoutChanged();
    }

    // Adds sum(terms) + constant `relation` 0, as firmly as `strength`
    int addRule(const Term[] terms, Relation relation, float strength, float constant = 0) nothrow
    {
        auto c = am_newconstraint(_solver, strength == float.infinity ? AM_REQUIRED : strength);
        foreach (t; terms)
            addTerm(c, t);
        am_addconstant(c, constant);
        am_setrelation(c, relation == Relation.equal ? AM_EQUAL : relation == Relation.atMost ? AM_LESSEQUAL : AM_GREATEREQUAL);
        const result = am_add(c);
        if (result != AM_OK)
            am_delconstraint(c);
        return result;
    }

    // Adds what `t` is in the solver's variables to `c`
    void addTerm(am_Constraint* c, const Term t) nothrow
    {
        am_Id x, w;     // left or top, and width or height, along the edge's axis
        const across = t.attribute == ConstraintAttribute.left || t.attribute == ConstraintAttribute.right
            || t.attribute == ConstraintAttribute.width || t.attribute == ConstraintAttribute.centreX;
        if (t.who.isParent)
            w = _layoutIds[across ? 0 : 1]; // and its own left and top are nought
        else
        {
            const box = boxOf(t.who);
            x = box.ids[across ? 0 : 1];
            w = box.ids[across ? 2 : 3];
        }
        float start = 0, size = 0;
        final switch (t.attribute)
        {
            case ConstraintAttribute.left: case ConstraintAttribute.top: start = 1; break;
            case ConstraintAttribute.right: case ConstraintAttribute.bottom: start = 1; size = 1; break;
            case ConstraintAttribute.width: case ConstraintAttribute.height: size = 1; break;
            case ConstraintAttribute.centreX: case ConstraintAttribute.centreY: start = 1; size = 0.5f; break;
        }
        if (start && x)
            am_addterm(c, x, start * t.coefficient);
        if (size)
            am_addterm(c, w, size * t.coefficient);
    }

    const(Box)* boxOf(const Who who) const nothrow
    {
        foreach (ref box; _boxes)
            if (who.widget ? box.child is who.widget : box.child.id == who.name)
                return &box;
        assert(0, "resolvable() said it's there");
    }

    /*
        Solves for the layout `width` by `height`, either NaN for as small as it can be: each
        child as big as it likes, then, for those squeezed narrower than that, as tall as they are
        at the width they're given -- text that wraps, taller.
    */
    void solve(float width, float height) nothrow @nogc
    {
        giveSize(width == width || height == height);
        if (_sizeGiven)
        {
            // What isn't given is as small as it can be, as it would be with no edit at all
            am_suggest(_solver, _layoutIds[0], width == width ? width : 0);
            am_suggest(_solver, _layoutIds[1], height == height ? height : 0);
        }
        foreach (ref box; _boxes)
        {
            float w, h;
            measureCell(box.child, float.nan, w, h);
            box.preferred = [w, h];
            am_suggest(_solver, box.ids[2], w);
            am_suggest(_solver, box.ids[3], h);
        }
        am_updatevars(_solver);

        bool again;
        foreach (ref box; _boxes)
            if (box.values[2] < box.preferred[0] - 0.5f)
            {
                float w, h;
                measureCell(box.child, box.values[2], w, h);
                if (h != box.preferred[1])
                {
                    am_suggest(_solver, box.ids[3], h);
                    again = true;
                }
            }
        if (again)
            am_updatevars(_solver);
    }

    void giveSize(bool given) nothrow @nogc
    {
        if (given == _sizeGiven)
            return;
        _sizeGiven = given;
        foreach (id; _layoutIds)
            if (given)
                am_addedit(_solver, id, AM_STRONG);
            else
                am_deledit(_solver, id);
    }
}

private:

enum Relation { equal, atMost, atLeast }

// Whose edge: a child, by reference or by id, or the layout
struct Who
{
    Widget widget;
    string name;
    bool isParent;

    enum parent = Who(null, null, true);

    this(Widget widget) pure nothrow @nogc @safe { this.widget = widget; }
    this(Widget widget, string name, bool isParent) pure nothrow @nogc @safe
    {
        this.widget = widget;
        this.name = name;
        this.isParent = isParent;
    }
}

struct Term
{
    Who who;
    ConstraintAttribute attribute;
    float coefficient = 1;
}

// A constraint as the layout keeps it: sum(terms) + constant `relation` 0
struct Rule
{
    Term[] terms;
    Relation relation;
    float strength = ConstraintStrength.required;
    float constant = 0;
    Widget subject;         // the child it came with, if any
    bool fromProperty;      // whether the constraints property set it
    string text;            // as it was written, for a warning

    this(ConstraintExpression e, Relation relation, float strength) pure nothrow
    {
        terms = e.terms;
        constant = e.constant;
        this.relation = relation;
        this.strength = strength;
    }

    // Whether everything it names is in `layout`, and if not, the first name that isn't
    bool resolvable(const ConstraintLayout layout, out string missing) const nothrow
    {
        foreach (t; terms)
        {
            if (t.who.isParent)
                continue;
            bool found;
            foreach (child; layout.children)
                if (t.who.widget ? child is t.who.widget : child.id == t.who.name)
                    found = true;
            if (!found)
            {
                missing = t.who.widget ? "(a widget taken out)" : t.who.name;
                return false;
            }
        }
        return true;
    }

    bool mentions(const Widget w) const nothrow
    {
        foreach (t; terms)
            if (t.who.widget is w)
                return true;
        return false;
    }
}

/*
    Reads constraints from `text`, separated by `;` or new lines, with the edges that have no
    name being `subject`'s.

        constraint  = sum ("==" | "<=" | ">=") sum ["@" strength]
        sum         = ["-"] product {("+" | "-") product}
        product     = factor {("*" | "/") number}
        factor      = number ["*" edge] | edge | "(" sum ")"
        edge        = [name "."] attribute
*/
Rule[] parse(string text, Who subject)
{
    import std.algorithm : splitter;
    import std.string : strip;
    import std.array : replace;

    Rule[] rules;
    foreach (clause; text.replace("\n", ";").splitter(';'))
    {
        clause = clause.strip;
        if (!clause.length)
            continue;
        auto p = Parser(clause, 0, subject);
        rules ~= p.constraint();
    }
    return rules;
}

struct Parser
{
    string text;
    size_t at;
    Who subject;

    Rule constraint()
    {
        auto left = sum();
        Relation relation;
        if (take("==")) relation = Relation.equal;
        else if (take("<=")) relation = Relation.atMost;
        else if (take(">=")) relation = Relation.atLeast;
        else fail("expected ==, <= or >=");
        auto right = sum();
        float strength = ConstraintStrength.required;
        if (take("@"))
            strength = this.strength();
        space();
        if (at < text.length)
            fail("expected the end, or an @ and a strength");
        auto r = Rule(left - right, relation, strength);
        r.text = text;
        return r;
    }

    ConstraintExpression sum()
    {
        ConstraintExpression e = take("-") ? -product() : product();
        while (true)
        {
            if (take("+")) e = e + product();
            else if (take("-")) e = e - product();
            else return e;
        }
    }

    ConstraintExpression product()
    {
        auto e = factor();
        while (true)
        {
            if (take("*"))
            {
                // A number times an edge is linear; an edge times an edge isn't
                auto other = factor();
                if (e.terms.length && other.terms.length)
                    fail("an edge can only be multiplied by a number");
                e = e.terms.length ? e * other.constant : other * e.constant;
            }
            else if (take("/"))
            {
                auto other = factor();
                if (other.terms.length)
                    fail("an edge can only be divided by a number");
                if (other.constant == 0)
                    fail("division by nought");
                e = e / other.constant;
            }
            else
                return e;
        }
    }

    ConstraintExpression factor()
    {
        import std.ascii : isAlpha, isDigit;
        space();
        if (take("("))
        {
            auto e = sum();
            if (!take(")"))
                fail("expected )");
            return e;
        }
        if (at < text.length && (isDigit(text[at]) || text[at] == '.'))
        {
            ConstraintExpression e;
            e.constant = number();
            return e;
        }
        if (at < text.length && (isAlpha(text[at]) || text[at] == '_'))
        {
            const first = name();
            Who who = subject;
            string attribute = first;
            if (take("."))
            {
                attribute = name();
                who = first == "parent" ? Who.parent : first == "this" ? subject : Who(null, first, false);
            }
            ConstraintAttribute a;
            if (!attributeNamed(attribute, a))
                fail("expected an edge: left, right, top, bottom, width, height, centreX or centreY, not " ~ attribute);
            return ConstraintAnchors(who).of(a);
        }
        fail("expected a number or an edge");
    }

    float strength()
    {
        import std.ascii : isAlpha;
        space();
        if (at < text.length && isAlpha(text[at]))
        {
            switch (name())
            {
                case "required": return ConstraintStrength.required;
                case "strong": return ConstraintStrength.strong;
                case "medium": return ConstraintStrength.medium;
                case "weak": return ConstraintStrength.weak;
                default: fail("expected required, strong, medium, weak or a number");
            }
        }
        return number();
    }

    float number()
    {
        import std.ascii : isDigit;
        import std.conv : to;
        space();
        const start = at;
        while (at < text.length && (isDigit(text[at]) || text[at] == '.'))
            at++;
        if (at == start)
            fail("expected a number");
        try
            return text[start .. at].to!float;
        catch (Exception)
            fail("not a number: " ~ text[start .. at]);
    }

    string name()
    {
        import std.ascii : isAlphaNum;
        space();
        const start = at;
        while (at < text.length && (isAlphaNum(text[at]) || text[at] == '_' || text[at] == '-'))
            at++;
        if (at == start)
            fail("expected a name");
        return text[start .. at];
    }

    bool take(string token)
    {
        space();
        if (at + token.length <= text.length && text[at .. at + token.length] == token)
        {
            at += token.length;
            return true;
        }
        return false;
    }

    void space()
    {
        while (at < text.length && (text[at] == ' ' || text[at] == '\t' || text[at] == '\r'))
            at++;
    }

    noreturn fail(string what)
    {
        import std.format : format;
        throw new ConstraintException(format!"In the constraint \"%s\", at %s: %s"(text, at + 1, what));
    }
}

bool attributeNamed(string name, out ConstraintAttribute a) pure nothrow @nogc @safe
{
    switch (name)
    {
        case "left": a = ConstraintAttribute.left; return true;
        case "right": a = ConstraintAttribute.right; return true;
        case "top": a = ConstraintAttribute.top; return true;
        case "bottom": a = ConstraintAttribute.bottom; return true;
        case "width": a = ConstraintAttribute.width; return true;
        case "height": a = ConstraintAttribute.height; return true;
        case "centreX": case "centerX": a = ConstraintAttribute.centreX; return true;
        case "centreY": case "centerY": a = ConstraintAttribute.centreY; return true;
        default: return false;
    }
}

unittest
{
    // Reading constraints
    auto rules = parse("right == parent.right - 12; centreY == ok.centreY @strong\nwidth >= 2 * ok.width / 4", Who.parent);
    assert(rules.length == 3);
    assert(rules[0].relation == Relation.equal && rules[0].constant == 12);
    assert(rules[0].terms.length == 2 && rules[0].terms[1].coefficient == -1);
    assert(rules[1].strength == ConstraintStrength.strong && rules[1].terms[1].who.name == "ok");
    assert(rules[2].relation == Relation.atLeast && rules[2].terms[1].coefficient == -0.5f);

    import std.exception : assertThrown;
    assertThrown!ConstraintException(parse("width == ok.width * ok.height", Who.parent));
    assertThrown!ConstraintException(parse("width = 3", Who.parent));
    assertThrown!ConstraintException(parse("wide == 3", Who.parent));
    assertThrown!ConstraintException(parse("width == 3 @ firmly", Who.parent));
}
