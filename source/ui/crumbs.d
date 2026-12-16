/// Breadcrumb strip above each hex panel. Cutting comes from `crumbs`.
module ui.crumbs;

import std.algorithm.searching : count;
import std.math : round;
import std.string : indexOf;
import std.utf : stride;

import dentrite.access : AccessAction, AccessInfo, AccessParts, AccessRequest, Role;
import dentrite.node;
import dentrite.text : FontKind, TextSystem;

import crumbs;

/// Look of the strip, theme section `[crumbs]`.
struct CrumbStyle
{
    enum section = "crumbs"; /// theme section

    FontKind font = FontKind.ui;                     /// font
    float size = 13;                                 /// text size
    float pad = 2;                                   /// above and below the text
    float inset = 4;                                 /// both ends
    Color background = Color(0, 0, 0, 255);          /// strip
    Color text = Color(130, 130, 145, 255);          /// ancestors
    Color textLast = Color(190, 190, 205, 255);      /// innermost component, hover underline
}

/// Strip showing a trail set by the owner each frame. Hidden takes no height.
/// Components in the pickable range underline on hover and report clicks.
final class Crumbs : Node, AccessParts
{
    /// Component clicked, outermost 0, with its window rectangle.
    void delegate(size_t part, Rect at) onPick;

    private string trail;  /// outermost first, joined with CRUMB_SEP
    private string note;   /// innermost field meaning in parentheses, or null
    private bool shown;    /// takes its height
    private size_t pickFrom; /// first pickable component
    private size_t pickTo;   /// past the last pickable component
    private ptrdiff_t hover = -1; /// component under the pointer, or -1

    /// Take pointer events.
    this()
    {
        interactive = true;
    }

    /// Trail shown, with its note.
    string text() const
    {
        return trail ~ note;
    }

    /// Show `trail` if `shown`, `meaning` naming what its innermost field means
    /// (an enum member) or null, components `from` up to `to` pickable,
    /// repainting only on a change.
    void set(const(char)[] trail, string meaning, bool shown, size_t from = 0, size_t to = 0)
    {
        string note = trail.length && meaning.length ? " (" ~ meaning ~ ")" : null;
        if (note != this.note)
        {
            this.note = note;
            markNeedsPaint();
        }
        if (shown != this.shown)
        {
            this.shown = shown;
            markNeedsLayout();
        }
        if (trail != this.trail)
        {
            this.trail = trail.idup;
            markNeedsPaint();
        }
        if (from != pickFrom || to != pickTo)
        {
            pickFrom = from;
            pickTo = to;
            markNeedsPaint();
        }
    }

    /// The trail as static text, nothing while hidden.
    override void describe(ref AccessInfo a)
    {
        a.hidden = shown == false || trail.length == 0;
        a.role = Role.label;
        a.label = text;
    }

    /// Pickable components on screen.
    size_t accessPartCount()
    {
        if (shown == false || tree is null)
            return 0;
        size_t n;
        foreach (ref const Part p; arrange().parts)
            if (pickable(p.index))
                ++n;
        return n;
    }

    /// Pickable component `i` as a button opening its menu.
    void describePart(size_t i, ref AccessInfo a, ref Rect r)
    {
        const(Part)* p = pickablePart(i);
        if (p is null)
            return;
        a.role = Role.button;
        a.label = p.name;
        a.allow(AccessAction.click);
        a.allow(AccessAction.expand);
        r = Rect(r.x + p.x, r.y, p.w, r.h);
    }

    /// Click and expand pick component `i`.
    bool accessPartAction(size_t i, ref const AccessRequest r)
    {
        if (r.action != AccessAction.click && r.action != AccessAction.expand)
            return false;
        const(Part)* p = pickablePart(i);
        if (p is null)
            return false;
        pick(*p);
        return true;
    }

    /// No focus inside the strip.
    ptrdiff_t accessFocusPart()
    {
        return -1;
    }

    /// Underline the pickable component under the pointer, pick it on a left press.
    override bool onPointer(ref const PointerEvent e)
    {
        Rect b = bounds;
        ptrdiff_t at = -1;
        Part over;
        if (e.kind != PointerKind.leave && e.kind != PointerKind.cancel)
            foreach (ref const Part p; arrange().parts)
                if (pickable(p.index) && e.pos.x >= b.x + p.x && e.pos.x < b.x + p.x + p.w)
                {
                    at = p.index;
                    over = p;
                }
        if (at != hover)
        {
            hover = at;
            cursor = at >= 0 ? CursorShape.pointer : CursorShape.arrow;
            markNeedsPaint();
        }
        if (e.kind != PointerKind.down || e.button != 1 || at < 0)
            return false;
        pick(over);
        if (tree.services !is null)
            tree.services.slidePress();
        return true;
    }

    /// Full width, one text line plus padding when shown.
    protected override Size performLayout(Constraints c)
    {
        if (shown == false)
            return c.constrain(Size(c.maxW, 0));
        CrumbStyle s = tree.style!CrumbStyle();
        return c.constrain(Size(c.maxW, round(tree.text.lineHeight(s.font, s.size) + s.pad * 2)));
    }

    /// Background, dimmed ancestors, the innermost component bright, then its
    /// dimmed note. Short of room, ancestors go first, then the note.
    override void paint(ref PaintContext ctx, Point origin)
    {
        if (shown == false)
            return;
        CrumbStyle s = ctx.style!CrumbStyle();
        TextSystem t = ctx.text;
        Rect r = Rect(origin.x, origin.y, size.w, size.h);
        ctx.list.rect(r, s.background);
        if (trail.length == 0)
            return;

        Arrangement l = arrange();
        float x = r.x + s.inset;
        float y = r.y + s.pad + t.ascent(s.font, s.size);
        void draw(string text, Color c)
        {
            ctx.list.text(t.shape(s.font, s.size, text), Point(x, y), c);
            x += t.measure(s.font, s.size, text);
        }

        if (l.cut)
            draw(CRUMB_CUT, s.text);
        if (l.head.length)
            draw(l.head, s.text);
        if (l.tail.length)
            draw(l.tail, s.textLast);
        if (l.paren.length)
            draw(l.paren, s.text);

        foreach (ref const Part p; l.parts)
            if (p.index == hover)
                ctx.list.rect(Rect(r.x + p.x, y + 2, p.w, 1), s.textLast);
    }

    /// Component `index` is in the pickable range.
    private bool pickable(size_t index) const
    {
        return index >= pickFrom && index < pickTo;
    }

    /// Pickable component `i` on screen, counted from the left, or null.
    private const(Part)* pickablePart(size_t i)
    {
        foreach (ref const Part p; arrange().parts)
            if (pickable(p.index) && i-- == 0)
                return &p;
        return null;
    }

    /// Report component `p` to onPick.
    private void pick(ref const Part p)
    {
        if (onPick is null)
            return;
        Rect b = bounds;
        onPick(p.index, Rect(b.x + p.x, b.y, p.w, b.h));
    }

    /// Trail laid out in the current width, see Arrangement.
    private Arrangement arrange()
    {
        CrumbStyle s = tree.style!CrumbStyle();
        TextSystem t = tree.text;
        float measure(string text)
        {
            return t.measure(s.font, s.size, text);
        }
        return crumb_arrange(trail, note, size.w, s.inset, &measure);
    }
}

private:

/// Component as laid out, x from the strip's left edge.
struct Part
{
    size_t index; /// outermost 0
    string name;  /// full name, even if elided
    float x;      /// left edge
    float w;      /// width, with the note for the innermost
}

/// Trail laid out in a width: the text to draw, left to right, and where each
/// component shown went.
struct Arrangement
{
    bool cut;     /// CRUMB_CUT first
    string head;  /// ancestors shown, with their separators
    string tail;  /// innermost component, maybe elided
    string paren; /// note, null if it did not fit
    Part[] parts; /// components shown
}

/// Lay out `trail` and its `note` in `width`, `inset` kept clear at both ends.
/// Short of room, ancestors go first, then the note.
Arrangement crumb_arrange(string trail, string note, float width, float inset,
    scope float delegate(string) measure)
{
    Arrangement l;
    if (trail.length == 0)
        return l;
    float x = inset;
    float end = width - inset;
    l.paren = note;
    if (l.paren.length && measure(trail[crumb_last(trail) .. $]) + measure(l.paren) > end - x)
        l.paren = null;

    size_t from = crumb_from(trail, end - x - measure(l.paren), measure, l.cut);
    size_t index = trail[0 .. from].count(CRUMB_SEP);
    string rest = trail[from .. $];
    if (l.cut)
        x += measure(CRUMB_CUT);

    size_t head = crumb_last(rest);
    l.head = rest[0 .. head];
    for (size_t at; at < head;)
    {
        size_t len = rest[at .. head].indexOf(CRUMB_SEP);
        l.parts ~= Part(index++, rest[at .. at + len], x + measure(rest[0 .. at]), measure(rest[at .. at + len]));
        at += len + CRUMB_SEP.length;
    }
    x += measure(l.head);

    l.tail = crumb_elide(rest[head .. $], end - x, measure);
    if (l.tail.length)
        l.parts ~= Part(index, rest[head .. $], x, measure(l.tail) + measure(l.paren));
    return l;
}

// One unit per byte: parts land where the text does, cut ones keep their index.
unittest
{
    float bytes(string s) { return s.length; }
    Arrangement l = crumb_arrange("PNG / IHDR / width", " (a)", 100, 0, &bytes);
    assert(l.cut == false && l.head == "PNG / IHDR / " && l.tail == "width" && l.paren == " (a)");
    assert(l.parts.length == 3);
    assert(l.parts[0] == Part(0, "PNG", 0, 3));
    assert(l.parts[1] == Part(1, "IHDR", 6, 4));
    assert(l.parts[2] == Part(2, "width", 13, 9));

    l = crumb_arrange("PNG / IHDR / width", null, 17, 0, &bytes);
    assert(l.cut && l.head == "IHDR / " && l.parts.length == 2);
    assert(l.parts[0] == Part(1, "IHDR", 4, 4));
    assert(l.parts[1] == Part(2, "width", 11, 5));

    assert(crumb_arrange(null, null, 100, 0, &bytes).parts.length == 0);
}

/// Longest start of `text` with an ellipsis that fits `width`, all of it if it
/// fits, null if not even one character does.
string crumb_elide(string text, float width, scope float delegate(string) measure)
{
    enum string ELLIPSIS = "…";
    if (measure(text) <= width)
        return text;
    string best;
    for (size_t i = text.length ? stride(text, 0) : 0; i < text.length; i += stride(text, i))
    {
        string next = text[0 .. i] ~ ELLIPSIS;
        if (measure(next) > width)
            break;
        best = next;
    }
    return best;
}

// One unit per byte, the ellipsis is 3.
unittest
{
    float bytes(string s) { return s.length; }
    assert(crumb_elide("readme.txt", 10, &bytes) == "readme.txt");
    assert(crumb_elide("readme.txt", 9, &bytes) == "readme…");
    assert(crumb_elide("readme.txt", 4, &bytes) == "r…");
    assert(crumb_elide("readme.txt", 3, &bytes) is null);
    assert(crumb_elide("aébbbb", 6, &bytes) == "aé…");
    assert(crumb_elide("aébbbb", 5, &bytes) == "a…");
}
