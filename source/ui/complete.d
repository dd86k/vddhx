/// Role list for the script editor: typing `@` in code lists the field roles
/// with their colors, Up and Down pick, Enter or Tab puts the name in.
module ui.complete;

import std.algorithm.comparison : max;
import std.algorithm.searching : startsWith;
import std.ascii : isAlphaNum;

import dentrite.access : AccessParts;
import dentrite.containers : panel;
import dentrite.draw : DrawList;
import dentrite.geom : Point, Rect, Size;
import dentrite.node : AccessAction, AccessInfo, AccessRequest, Constraints, CursorShape, Key, KeyEvent, Mod,
    Node, PaintContext, PointerEvent, PointerKind, Role, tri, Updatable;
import dentrite.overlay : Popup, popup;
import dentrite.text : FontKind;
import dentrite.signals : effect, untracked;
import dentrite.textdoc : TextSelection, TextSpan, Token;
import dentrite.widgets.button : ButtonStyle;
import dentrite.widgets.label : TextStyle;
import dentrite.widgets.textarea : TextArea, TextDocument, TextEdit, TextPos, TextRange;

import dsl.parser : DSL_ROLES, DslRole;
import theme : Scheme, theme_bg, theme_fg, theme_role;

/// Editor `area` over `text`, with the role list.
Node complete_roles(TextArea area, TextDocument text)
{
    return new RoleComplete(area, text);
}

version (Screenshots)
{
    /// Names in the open role list, or null if closed. For the key checks.
    package string[] complete_shown()
    {
        string[] o;
        if (openList !is null)
            foreach (size_t i; openList.shown)
                o ~= DSL_ROLES[i].name;
        return o;
    }
}

private:

enum float ROW_PAD = 3;    /// above and below each row's text
enum float ROW_INSET = 8;  /// row left and right inset
enum float GAP = 8;        /// between swatch, name and what it is for
enum float ACCENT_W = 2;   /// picked row left edge

/// Role list showing, or null.
__gshared RoleComplete openList;

/// True if `c` can be part of a role name.
bool roleChar(char c)
{
    return isAlphaNum(c) || c == '_';
}

/// Indexes into DSL_ROLES of the roles starting with `typed`.
size_t[] roles_matching(const(char)[] typed)
{
    size_t[] o;
    foreach (size_t i, ref immutable DslRole r; DSL_ROLES)
    {
        if (r.name.startsWith(typed))
            o ~= i;
    }
    return o;
}

/// Where `@` sits before `col` on `line`, its name typed up to `col`: start of
/// the name, or -1 if `col` is not in a role name.
ptrdiff_t role_start(string line, size_t col)
{
    if (col > line.length)
        return -1;
    size_t a = col;
    while (a > 0 && roleChar(line[a - 1]))
        --a;
    return a > 0 && line[a - 1] == '@' ? a : -1;
}

/// True if the byte at `col` is in an attribute span, which is how the script
/// colors put `@` in code, not in a comment or string.
bool in_code(const(TextSpan)[] spans, size_t col)
{
    foreach (ref const TextSpan s; spans)
    {
        if (s.from <= col && col < s.to)
            return s.token == Token.attribute;
    }
    return false;
}

/// Holds the editor and the role list next to its caret. Keys reach the list
/// first while it is open, the editor keeps focus.
final class RoleComplete : Node, Updatable
{
    private TextArea area;     /// editor
    private TextDocument text; /// script it edits
    private Popup pop;         /// list popup
    private RoleList list;     /// rows in the popup
    private TextPos from;      /// start of the role name after `@`
    private size_t[] shown;    /// DSL_ROLES indexes of the rows
    private size_t pick;       /// picked row
    private bool armed;        /// `@` just typed, open at the next caret check
    private bool opening;      /// open at the next layout, once the caret has a place
    private Rect at;           /// caret rectangle the popup was put next to
    private void delegate(ref const TextEdit) watch; /// edit listener

    /// Around `area` over `text`.
    this(TextArea area, TextDocument text)
    {
        this.area = area;
        this.text = text;
        add(area);
        list = new RoleList(this);
        pop = popup(focus: false, source: area)(panel("popup")(list));
        watch = &edited;
        effect(() {
            TextSelection s = area.selection;
            untracked(() { check(s.caret); });
        });
    }

    /// Listen to the script and to frames.
    override void onAttach()
    {
        super.onAttach();
        text.subscribe(watch);
        tree.addUpdater(this);
    }

    /// Stop listening, take the list down.
    override void onDetach()
    {
        tree.removeUpdater(this);
        text.unsubscribe(watch);
        close();
        super.onDetach();
    }

    /// The editor's size.
    protected override Size performLayout(Constraints c)
    {
        children[0].offset = Point.init;
        return children[0].layout(c);
    }

    /// Open the list at the caret if due, else move it to where the caret
    /// went. After layout, the caret has no place before.
    void update()
    {
        if (opening)
        {
            opening = false;
            at = area.caretRect();
            pop.openAt(tree, at);
            openList = this;
            return;
        }
        if (pop.isOpen == false)
            return;
        Rect r = area.caretRect();
        if (r != at)
        {
            at = r;
            pop.moveTo(r);
        }
    }

    /// Nothing cached.
    void invalidate()
    {
    }

    /// List keys while open, Ctrl+Space to open it in a role name.
    override bool onKeyPreview(ref const KeyEvent e)
    {
        if (active() == false)
        {
            if (e.key != Key.space || e.mods != Mod.ctrl)
                return false;
            armed = true;
            check(area.caret);
            return active();
        }
        if (e.mods & (Mod.ctrl | Mod.alt | Mod.gui))
            return false;
        switch (e.key)
        {
        case Key.up:
            pick = pick == 0 ? shown.length - 1 : pick - 1;
            list.markNeedsPaint();
            return true;
        case Key.down:
            pick = pick + 1 == shown.length ? 0 : pick + 1;
            list.markNeedsPaint();
            return true;
        case Key.enter:
        case Key.tab:
            accept(pick);
            return true;
        case Key.escape:
            close();
            return true;
        default:
            return false;
        }
    }

    /// Arm on a typed `@`, follow the typing while open.
    private void edited(ref const TextEdit e)
    {
        if (e.inserted == "@")
            armed = true;
        check(e.end);
    }

    /// Open, refilter or close the list for caret `p`. Opens only when armed.
    private void check(TextPos p)
    {
        if (active() == false && armed == false)
            return;
        armed = false;
        string l = p.line < text.lineCount ? text.line(p.line) : null;
        ptrdiff_t a = role_start(l, p.col);
        if (a < 0 || in_code(text.spans(p.line), a - 1) == false)
        {
            close();
            return;
        }
        size_t[] matched = roles_matching(l[a .. p.col]);
        if (matched.length == 0)
        {
            close();
            return;
        }
        size_t kept = pick < shown.length ? shown[pick] : 0;
        pick = 0;
        foreach (size_t i, size_t m; matched)
        {
            if (m == kept)
                pick = i;
        }
        shown = matched;
        from = TextPos(p.line, a);
        list.markNeedsLayout();
        if (pop.isOpen == false)
        {
            opening = true;
            markNeedsPaint(); // a frame to open in
        }
    }

    /// Put row `i`'s name over the role name at the caret, caret after it.
    private void accept(size_t i)
    {
        string name = DSL_ROLES[shown[i]].name;
        string l = text.line(from.line);
        size_t b = from.col;
        while (b < l.length && roleChar(l[b]))
            ++b;
        close();
        TextPos end = text.replace(TextRange(from, TextPos(from.line, b)), name);
        area.select(end, end);
    }

    /// True if the list is open or about to.
    private bool active()
    {
        return opening || pop.isOpen;
    }

    /// Close the list if open.
    private void close()
    {
        armed = false;
        opening = false;
        pop.close();
        if (openList is this)
            openList = null;
    }
}

/// Rows of the role list: swatch, name, what it is for.
final class RoleList : Node, AccessParts
{
    private RoleComplete owner; /// list state
    private ptrdiff_t hover = -1; /// row under the pointer, -1 for none

    /// List of `owner`.
    this(RoleComplete owner)
    {
        this.owner = owner;
        interactive = true;
        cursor = CursorShape.arrow;
    }

    /// Text size and row height.
    private void metrics(out float size, out float rowH)
    {
        size = tree.style!TextStyle().size;
        rowH = tree.text.lineHeight(FontKind.mono, size) + ROW_PAD * 2;
    }

    /// Widest name and description over every role, so filtering keeps the
    /// width.
    protected override Size performLayout(Constraints c)
    {
        float size, rowH;
        metrics(size, rowH);
        float names = 0, abouts = 0;
        foreach (ref immutable DslRole r; DSL_ROLES)
        {
            names = max(names, tree.text.measure(FontKind.mono, size, r.name));
            abouts = max(abouts, tree.text.measure(FontKind.ui, size, r.about));
        }
        float swatch = rowH - ROW_PAD * 2;
        float w = ROW_INSET + swatch + GAP + names + GAP * 2 + abouts + ROW_INSET;
        return c.constrain(Size(w, owner.shown.length * rowH));
    }

    /// Every row, the picked one highlighted.
    override void paint(ref PaintContext ctx, Point origin)
    {
        DrawList* dl = ctx.list;
        float size, rowH;
        metrics(size, rowH);
        float ascent = tree.text.ascent(FontKind.mono, size);
        float swatch = rowH - ROW_PAD * 2;
        float names = 0;
        foreach (size_t i; owner.shown)
            names = max(names, tree.text.measure(FontKind.mono, size, DSL_ROLES[i].name));
        ButtonStyle bs = ctx.style!ButtonStyle();
        dl.rect(Rect(origin.x, origin.y, this.size.w, this.size.h), theme_bg(Scheme.ui_list));
        foreach (size_t k, size_t i; owner.shown)
        {
            immutable DslRole r = DSL_ROLES[i];
            Rect row = Rect(origin.x, origin.y + k * rowH, this.size.w, rowH);
            if (k == owner.pick)
            {
                dl.rect(row, theme_bg(Scheme.ui_list_selected));
                dl.rect(Rect(row.x, row.y, ACCENT_W, row.h), theme_fg(Scheme.ui_accent));
            }
            else if (k == hover)
                dl.rect(row, theme_bg(Scheme.ui_list_hover));
            float x = row.x + ROW_INSET;
            dl.rect(Rect(x + 1, row.y + ROW_PAD + 1, swatch - 2, swatch - 2), theme_role(r.role), 0, bs.text, 1);
            x += swatch + GAP;
            float baseline = row.y + ROW_PAD + ascent;
            dl.text(tree.text.shape(FontKind.mono, size, r.name), Point(x, baseline), theme_fg(Scheme.ui_window));
            x += names + GAP * 2;
            dl.text(tree.text.shape(FontKind.ui, size, r.about), Point(x, baseline),
                theme_fg(Scheme.ui_list_detail));
        }
    }

    /// Row under window point `p`, or -1.
    private ptrdiff_t rowAt(Point p)
    {
        float size, rowH;
        metrics(size, rowH);
        Rect b = bounds;
        if (p.y < b.y)
            return -1;
        size_t k = cast(size_t)((p.y - b.y) / rowH);
        return k < owner.shown.length ? k : -1;
    }

    /// Hover highlight, a press puts the row in.
    override bool onPointer(ref const PointerEvent e)
    {
        switch (e.kind)
        {
        case PointerKind.move:
        case PointerKind.enter:
            ptrdiff_t k = rowAt(e.pos);
            if (k != hover)
            {
                hover = k;
                markNeedsPaint();
            }
            return true;
        case PointerKind.leave:
            hover = -1;
            markNeedsPaint();
            return true;
        case PointerKind.down:
            ptrdiff_t k = rowAt(e.pos);
            if (e.button == 1 && k >= 0)
                owner.accept(k);
            return true;
        default:
            return false;
        }
    }

    /// List box named Roles.
    override void describe(ref AccessInfo a)
    {
        a.role = Role.listBox;
        a.label = "Roles";
    }

    /// Every row, an access part each.
    size_t accessPartCount()
    {
        return owner.shown.length;
    }

    /// Row `i`: name, what it is for as its description, selected when picked.
    void describePart(size_t i, ref AccessInfo a, ref Rect r)
    {
        float size, rowH;
        metrics(size, rowH);
        immutable DslRole role = DSL_ROLES[owner.shown[i]];
        a.role = Role.listBoxOption;
        a.label = role.name;
        a.description = role.about;
        a.selected = tri(i == owner.pick);
        a.position = cast(uint) i + 1;
        a.setSize = cast(uint) owner.shown.length;
        a.allow(AccessAction.click);
        r = Rect(r.x, r.y + i * rowH, r.w, rowH);
    }

    /// Click puts row `i` in.
    bool accessPartAction(size_t i, ref const AccessRequest r)
    {
        if (r.action != AccessAction.click || i >= owner.shown.length)
            return false;
        owner.accept(i);
        return true;
    }

    /// None, focus stays in the editor.
    ptrdiff_t accessFocusPart()
    {
        return -1;
    }
}

unittest
{
    assert(role_start("@mag", 4) == 1);
    assert(role_start("  @", 3) == 3);
    assert(role_start("a@b c", 5) == -1);
    assert(role_start("magic", 5) == -1);
    assert(roles_matching("").length == DSL_ROLES.length);
    assert(roles_matching("c").length == 2); // count, checksum
    assert(roles_matching("x").length == 0);
}
