/// Breadcrumb strip above each hex panel. Cutting comes from `crumbs`.
module ui.crumbs;

import std.math : round;
import std.utf : stride;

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
    Color textLast = Color(190, 190, 205, 255);      /// innermost component
}

/// Strip showing a trail set by the owner each frame. Hidden takes no height.
final class Crumbs : Node
{
    private string trail;  /// outermost first, joined with CRUMB_SEP
    private string note;   /// innermost field meaning in parentheses, or null
    private bool shown;    /// takes its height

    /// Trail shown, with its note.
    string text() const
    {
        return trail ~ note;
    }

    /// Show `trail` if `shown`, `meaning` naming what its innermost field means
    /// (an enum member) or null, repainting only on a change.
    void set(const(char)[] trail, string meaning, bool shown)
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
    }

    /// The trail as static text, nothing while hidden.
    override void describe(ref AccessInfo a)
    {
        a.hidden = shown == false || trail.length == 0;
        a.role = Role.label;
        a.label = text;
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

        float measure(string text)
        {
            return t.measure(s.font, s.size, text);
        }
        float x = r.x + s.inset;
        float y = r.y + s.pad + t.ascent(s.font, s.size);
        float end = r.x + r.w - s.inset;
        string paren = note;
        if (paren.length && measure(trail[crumb_last(trail) .. $]) + measure(paren) > end - x)
            paren = null;

        void draw(string text, Color c)
        {
            ctx.list.text(t.shape(s.font, s.size, text), Point(x, y), c);
            x += measure(text);
        }

        bool cut;
        string rest = trail[crumb_from(trail, end - x - measure(paren), &measure, cut) .. $];
        if (cut)
            draw(CRUMB_CUT, s.text);
        size_t head = crumb_last(rest);
        if (head > 0)
            draw(rest[0 .. head], s.text);
        string tail = crumb_elide(rest[head .. $], end - x, &measure);
        if (tail.length)
            draw(tail, s.textLast);
        if (paren.length)
            draw(paren, s.text);
    }
}

private:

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
