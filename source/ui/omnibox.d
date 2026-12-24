/// Omnibar popup: query box and row list under the menu bar, over the omnibar
/// model (omnibar.d) and the ui_omni_* modes.
module ui.omnibox;

import std.algorithm.comparison : clamp, max, min;

import dentrite.access : AccessParts;
import dentrite.containers : column, panel, sized;
import dentrite.draw : DrawList;
import dentrite.geom : Color, Point, Rect, Size;
import dentrite.node : AccessAction, AccessInfo, AccessRequest, Constraints, CursorShape, Key,
    KeyEvent, Mod, Node, PaintContext, PointerEvent, PointerKind, Role, WheelEvent, tri;
import dentrite.overlay : Popup, Side, popup;
import dentrite.signals;
import dentrite.text : FontKind;
import dentrite.widgets.label : TextStyle;
import dentrite.widgets.textbox : TextBox;

import omnibar;
import theme : Scheme, theme_bg, theme_fg;
import ui;
import ui.shell : route_key, shell_dirty;

package:

/// Bring the box in line with the model at frame start: open or close it,
/// take model writes to the query, rebuild the rows, run the previews. `area`
/// is where it may sit, in window coordinates.
void omnibox_frame(Node owner, Rect area)
{
    if (box is null)
        omnibox_make();

    bool shown = omni_shown(omni);
    if (shown == false)
    {
        omnibox_close();
        return;
    }

    float w = clamp(area.w - MARGIN * 2, MIN_WIDTH, WIDTH);
    Rect at = Rect(area.x + (area.w - w) / 2, area.y + TOP, w, 0);
    width.set(w);
    if (pop.isOpen == false)
        pop.openAt(owner.tree, at);
    else
        pop.moveTo(at);

    // Model writes (opened, refilled, prompt seed) win over the box.
    const(char)[] text = omni_text(omni);
    if (text != query.peek)
        query.set(text.idup);
    if (omni_take_focus(omni))
    {
        box.caret = box.anchor = box.text.length;
        if (owner.tree.services !is null)
            owner.tree.services.setFocus(box);
    }
    box.placeholder = omni_hint(omni);

    bool searching = mode == OmniMode.structure;
    mode = omni_mode(omni);
    omni_tag(omni, mode == OmniMode.find ? FIND_TAG[findGoal] : null);
    box.tag = omni_tag_text(omni);
    const(OmniItem)[] items = ui_omni_active() ? ui_omni_items() : null;
    const(OmniItem)[] matched = omni_filter(omni, items);
    if (searching && mode == OmniMode.structure)
        omni_follow(omni, rows, matched);
    // Own copies: row text may live in buffers the next frame reuses.
    rows.length = matched.length;
    foreach (size_t i, ref const(OmniItem) it; matched)
    {
        rows[i] = it;
        rows[i].label = it.label.idup;
        rows[i].detail = it.detail.idup;
    }
    omni_highlight(omni, rows);
    list.markNeedsLayout();
    list.markNeedsPaint();
    box.markNeedsPaint();

    ui_struct_preview(mode);
    ui_setting_preview(mode);
    omniBottom = cast(int)(pop.bounds.y + pop.bounds.h);
}

private:

enum float WIDTH = 560;     /// preferred width
enum float MIN_WIDTH = 240; /// narrowest
enum float MARGIN = 40;     /// kept clear either side
enum float TOP = 12;        /// below the top of the area
enum int MAX_ROWS = 10;     /// rows shown before the list scrolls
enum float ROW_PAD = 4;     /// above and below each row's text
enum float ROW_INSET = 10;  /// row left and right inset
enum float ROW_GAP = 10;    /// between label and detail
enum float ACCENT_W = 2;    /// selected row left edge
enum float ROW_DOT = 6;     /// unsaved dot size
enum float BAR_W = 3;       /// scrollbar width
enum float BAR_INSET = 3;   /// either side of the scrollbar
enum float BAR_MIN = 12;    /// shortest scrollbar thumb
enum float DETAIL_SHARE = 2; /// detail takes up to 1/n of the row before eliding

/// Popup holding the box and the list.
__gshared Popup pop;
/// Query box.
__gshared QueryBox box;
/// Row list.
__gshared RowList list;
/// Query text, prefix included, bound to the box.
__gshared Signal!string query;
/// Box width.
__gshared Signal!float width;
/// Filtered rows as last built, own copies.
__gshared OmniItem[] rows;
/// Mode the rows were built for, so taking a row acts on the list shown.
__gshared OmniMode mode;
/// omnibox_frame closes the popup, not the user.
__gshared bool closing;

/// Close the popup if open.
void omnibox_close()
{
    if (pop.isOpen)
    {
        closing = true;
        pop.close();
        closing = false;
    }
    omniBottom = 0;
}

/// Build the popup, closed. Lives as long as the program.
void omnibox_make()
{
    Scope s = effectScope(() {
        query = signal("");
        width = signal(WIDTH);
        box = new QueryBox(query);
        list = new RowList();
        pop = popup(side: Side.below, onClose: () { if (closing == false) omnibox_act(OmniAction.dismiss); })(
            panel("popup")(new BoxWidth(column(gap: 4)(box, list))));
        effect(() {
            string q = query.get;
            untracked(() {
                if (q != omni_text(omni))
                {
                    omni_type(omni, q);
                    shell_dirty();
                }
            });
        });
    });
    pop.owner = s;
}

/// Take the highlighted row (`accept`, `transfer`, `complete`) or close the box
/// (`dismiss`), and run the mode's answer.
void omnibox_act(OmniAction action)
{
    if (action != OmniAction.dismiss && rows.length == 0)
        return;
    int chosen = action == OmniAction.dismiss ? -1 : rows[omni_highlight(omni, rows)].id;
    // Closed before the answer runs, which may open a popup (About) that
    // closing this one later would take down with it.
    if (action != OmniAction.complete)
    {
        omni_hide(omni);
        omnibox_close();
    }
    final switch (action)
    {
    case OmniAction.none:
        break;
    case OmniAction.complete:
        cast(void) ui_omni_complete(mode, chosen);
        ui_struct_preview(mode);
        ui_setting_preview(mode);
        break;
    case OmniAction.accept:
    case OmniAction.transfer:
        ui_preview_drop();
        ui_setting_drop();
        ui_omni_accept(mode, chosen, action == OmniAction.transfer);
        break;
    case OmniAction.dismiss:
        ui_preview_restore();
        ui_setting_restore();
        focusedView.hex.takeFocus = true;
        break;
    }
    shell_dirty();
}

/// Rows the list shows at once.
int visibleRows()
{
    return rows.length ? min(cast(int) rows.length, MAX_ROWS) : 1;
}

/// Text size and row height of the UI font.
void metrics(Node n, out float size, out float rowH)
{
    size = n.tree.style!TextStyle().size;
    rowH = n.tree.text.lineHeight(FontKind.ui, size) + ROW_PAD * 2;
}

/// Width box `width` asks for, the content of the popup.
final class BoxWidth : Node
{
    /// Around `child`.
    this(Node child)
    {
        add(child);
    }

    /// The child at the box width.
    protected override Size performLayout(Constraints c)
    {
        children[0].offset = Point.init;
        float w = width.get;
        return children[0].layout(Constraints(w, w, 0, c.maxH));
    }
}

/// Query box: Esc, Enter, Tab and the list keys act on the omnibar, global
/// key bindings run, the rest edits.
final class QueryBox : TextBox
{
    string tag; /// dimmed word at the right end, see omni_tag

    /// Over `value`.
    this(Signal!string value)
    {
        super(value, null);
    }

    /// Omnibar keys first, then editing, then the bindings.
    override bool onKey(ref const KeyEvent e)
    {
        bool shift = (e.mods & Mod.shift) != 0;
        int count = cast(int) rows.length;
        switch (e.key)
        {
        case Key.escape:
            omnibox_act(OmniAction.dismiss);
            return true;
        case Key.enter:
            omnibox_act(shift ? OmniAction.transfer : OmniAction.accept);
            return true;
        case Key.tab:
            omnibox_act(OmniAction.complete);
            return true; // focus stays in the box
        case Key.up:
        case Key.down:
            omni_move(omni, count, e.key == Key.up ? -1 : 1, true, visibleRows());
            shell_dirty();
            return true;
        case Key.pageUp:
        case Key.pageDown:
            int page = visibleRows();
            omni_move(omni, count, e.key == Key.pageUp ? -page : page, false, page);
            shell_dirty();
            return true;
        default:
        }
        if (super.onKey(e))
            return true;
        return route_key(e);
    }

    /// The box, then the tag where the text leaves room.
    override void paint(ref PaintContext ctx, Point origin)
    {
        super.paint(ctx, origin);
        if (tag.length == 0 || tree is null)
            return;
        float size, rowH;
        metrics(this, size, rowH);
        float tw = tree.text.measure(FontKind.ui, size, tag);
        float qw = tree.text.measure(FontKind.ui, size, text);
        float pad = 6;
        if (pad + qw + ROW_GAP + tw + pad > this.size.w)
            return;
        float y = origin.y + (this.size.h - tree.text.lineHeight(FontKind.ui, size)) / 2;
        ctx.list.text(tree.text.shape(FontKind.ui, size, tag),
            Point(origin.x + this.size.w - pad - tw, y + tree.text.ascent(FontKind.ui, size)),
            theme_fg(Scheme.ui_list_detail));
    }
}

/// Matching rows: label left, detail right, unsaved dot, the highlight, a
/// scrollbar when they overflow. A click takes a row, the wheel scrolls.
final class RowList : Node, AccessParts
{
    private int hover = -1; // row under the pointer, -1 for none

    /// Row list.
    this()
    {
        interactive = true;
        cursor = CursorShape.arrow;
    }

    /// Full width, as many rows as show.
    protected override Size performLayout(Constraints c)
    {
        float size, rowH;
        metrics(this, size, rowH);
        return c.constrain(Size(c.maxW, visibleRows() * rowH));
    }

    /// Rows from the first visible one.
    override void paint(ref PaintContext ctx, Point origin)
    {
        DrawList* dl = ctx.list;
        float size, rowH;
        metrics(this, size, rowH);
        float lineH = tree.text.lineHeight(FontKind.ui, size);
        float ascent = tree.text.ascent(FontKind.ui, size);
        dl.rect(Rect(origin.x, origin.y, this.size.w, this.size.h), theme_bg(Scheme.ui_list));

        int count = cast(int) rows.length;
        int visible = visibleRows();
        if (count == 0)
        {
            dl.text(tree.text.shape(FontKind.ui, size, OMNI_EMPTY),
                Point(origin.x + ROW_INSET, origin.y + ROW_PAD + ascent), theme_fg(Scheme.ui_hint));
            return;
        }

        int top = omni_scroll(omni, count, visible);
        int selected = omni_highlight(omni, rows);
        float barW = count > visible ? BAR_W + BAR_INSET * 2 : 0;
        dl.pushClip(Rect(origin.x, origin.y, this.size.w, this.size.h));
        foreach (int k; 0 .. visible)
        {
            int i = top + k;
            Rect r = Rect(origin.x, origin.y + k * rowH, this.size.w, rowH);
            if (i == selected)
            {
                dl.rect(r, theme_bg(Scheme.ui_list_selected));
                dl.rect(Rect(r.x, r.y, ACCENT_W, r.h), theme_fg(Scheme.ui_accent));
            }
            else if (i == hover)
                dl.rect(r, theme_bg(Scheme.ui_list_hover));
            paintRow(dl, rows[i], Rect(r.x, r.y, r.w - barW, r.h), size, r.y + ROW_PAD + ascent, lineH);
        }
        if (barW > 0)
        {
            Rect track = Rect(origin.x + this.size.w - BAR_INSET - BAR_W, origin.y, BAR_W, this.size.h);
            dl.rect(track, theme_bg(Scheme.ui_list_scrollbar));
            float thumbH = clamp(visible * track.h / count, BAR_MIN, track.h);
            float y = track.y + (track.h - thumbH) * top / (count - visible);
            dl.rect(Rect(track.x, y, BAR_W, thumbH), theme_fg(Scheme.ui_list_scrollbar));
        }
        dl.popClip();
    }

    /// Row `it` in `r`: detail first so long paths don't crowd out the label.
    private void paintRow(DrawList* dl, ref const(OmniItem) it, Rect r, float size, float baseline,
        float lineH)
    {
        float right = r.x + r.w - ROW_INSET;
        if (it.detail.length)
        {
            string detail = elide(it.detail, r.w / DETAIL_SHARE, size);
            float dw = tree.text.measure(FontKind.ui, size, detail);
            dl.text(tree.text.shape(FontKind.ui, size, detail), Point(right - dw, baseline),
                theme_fg(Scheme.ui_list_detail));
            right -= dw + ROW_GAP;
        }
        if (it.marked)
        {
            dl.rect(Rect(right - ROW_DOT, baseline - lineH / 2 - ROW_DOT / 2 + 2, ROW_DOT, ROW_DOT),
                theme_fg(Scheme.ui_accent));
            right -= ROW_DOT + ROW_GAP;
        }
        float labelX = r.x + ROW_INSET;
        string label = elide(it.label, right - labelX, size);
        if (label.length)
            dl.text(tree.text.shape(FontKind.ui, size, label), Point(labelX, baseline),
                theme_fg(Scheme.ui_window));
    }

    /// `s` cut to `w` pixels with an ellipsis at the end, whole if it fits.
    private string elide(string s, float w, float size)
    {
        if (w <= 0)
            return null;
        if (tree.text.measure(FontKind.ui, size, s) <= w)
            return s;
        size_t n = s.length;
        while (n > 0)
        {
            do
                --n;
            while (n > 0 && (s[n] & 0xC0) == 0x80); // UTF-8 boundary
            string cut = s[0 .. n] ~ "…";
            if (tree.text.measure(FontKind.ui, size, cut) <= w)
                return cut;
        }
        return null;
    }

    /// Row under window point `p`, or -1.
    private int rowAt(Point p)
    {
        float size, rowH;
        metrics(this, size, rowH);
        Rect b = bounds;
        int k = cast(int)((p.y - b.y) / rowH);
        int i = omni_scroll(omni, cast(int) rows.length, visibleRows()) + k;
        return p.y >= b.y && k < visibleRows() && i < rows.length ? i : -1;
    }

    /// Hover highlight, a press takes the row (Shift brings it here).
    override bool onPointer(ref const PointerEvent e)
    {
        switch (e.kind)
        {
        case PointerKind.move:
        case PointerKind.enter:
            int at = rowAt(e.pos);
            if (at != hover)
            {
                hover = at;
                markNeedsPaint();
            }
            return true;
        case PointerKind.leave:
            hover = -1;
            markNeedsPaint();
            return true;
        case PointerKind.down:
            int at = rowAt(e.pos);
            if (e.button != 1 || at < 0)
                return true;
            omni_pick(omni, at);
            omnibox_act((e.mods & Mod.shift) ? OmniAction.transfer : OmniAction.accept);
            return true;
        default:
            return false;
        }
    }

    /// List box named Matches, describing the empty list hint while no row
    /// matches.
    override void describe(ref AccessInfo a)
    {
        a.role = Role.listBox;
        a.label = "Matches";
        if (rows.length == 0)
            a.description = OMNI_EMPTY;
    }

    /// Every row, an access part each.
    size_t accessPartCount()
    {
        return rows.length;
    }

    /// Row `i`: label, detail as its description, selected when highlighted, `r`
    /// where it sits (outside the list when scrolled away).
    void describePart(size_t i, ref AccessInfo a, ref Rect r)
    {
        float size, rowH;
        metrics(this, size, rowH);
        int count = cast(int) rows.length;
        int top = omni_scroll(omni, count, visibleRows());
        a.role = Role.listBoxOption;
        a.label = rows[i].label;
        a.description = rows[i].detail;
        a.selected = tri(i == omni_highlight(omni, rows));
        a.position = cast(uint) i + 1;
        a.setSize = cast(uint) count;
        a.allow(AccessAction.click);
        r = Rect(r.x, r.y + (cast(int) i - top) * rowH, r.w, rowH);
    }

    /// Click takes row `i`.
    bool accessPartAction(size_t i, ref const AccessRequest r)
    {
        if (r.action != AccessAction.click || i >= rows.length)
            return false;
        omni_pick(omni, cast(int) i);
        omnibox_act(OmniAction.accept);
        return true;
    }

    /// None, focus stays in the query box.
    ptrdiff_t accessFocusPart()
    {
        return -1;
    }

    /// Scrolls whole rows, the highlight stays.
    override bool onWheel(ref const WheelEvent e)
    {
        float size, rowH;
        metrics(this, size, rowH);
        int step = cast(int)(e.dy / rowH);
        if (step == 0)
            step = e.dy > 0 ? 1 : e.dy < 0 ? -1 : 0;
        omni_wheel(omni, step);
        markNeedsPaint();
        return true;
    }
}
