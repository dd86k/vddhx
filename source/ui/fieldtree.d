/// Structure tab: the fields of a document as a tree beside its hex view.
/// Selecting a field selects its bytes, moving the caret selects its field.
///
/// Rows are keyed by span index, which edits past a span leave alone, so
/// expanded entries stay so.
module ui.fieldtree;

import core.time : MonoTime;
import std.algorithm.searching : canFind;

import dentrite.containers : CrossAlign, column, expanded, pad, row;
import dentrite.node : Node;
import dentrite.signals : Scope, Signal, effectScope, signal;
import dentrite.widgets.label : label;
import dentrite.widgets.tree : TreeEntry, TreeView, treeView;

import hexview;
import structure;
import ui;
import ui.host : host_copy;

/// Structure tab of `v` over the shell's `stamp`. `focus` gets the node that
/// takes the keyboard.
package Node fieldtree_page(View* v, Signal!uint stamp, out Node focus)
{
    FieldTree* f = new FieldTree;
    f.tick = signal(0u);
    f.sel = signal(NO_ROW);
    fieldTrees[v] = f;

    Node page;
    Scope s = effectScope(() {
        /// Row of the span `i` returns: its name, then its value dimmed.
        Node line(size_t delegate() i)
        {
            return row()(
                label(() {
                    f.tick.get;
                    return spanName(v.doc, i());
                }),
                label(() {
                    stamp.get; // byte order flips
                    f.tick.get;
                    string value = spanValue(v.doc, i());
                    return value.length ? " (" ~ value ~ ")" : null;
                }, "muted"));
        }

        f.tree = treeView!(ulong, size_t)(
            () { f.tick.get; return f.roots; },
            (size_t i) => fieldtree_children(*f, v.doc.structure, i),
            (size_t i) => rowKey(*f, i),
            &line, f.sel,
            (size_t _) { fieldtree_leave(v); },
            (size_t i) => hasFields(v.doc.structure, i),
            (size_t i) => spanName(v.doc, i));
        focus = f.tree.list;

        string note()
        {
            stamp.get;
            f.tick.get;
            string format = structure_name(v.doc.structure);
            if (format.length == 0)
                return "No structure for this file.";
            return f.roots.length ? format : format ~ ": nothing parsed.";
        }

        page = column(cross: CrossAlign.stretch)(
            pad(all: 6)(label(&note, "muted")),
            expanded(f.tree));
    });
    page.owner = s;
    return page;
}

/// Move hex views to the rows picked in the structure tabs shown. Before the
/// hex views read their bytes. Whether one moved.
package bool fieldtree_pick()
{
    bool moved;
    foreach (Pane* p; panes)
    {
        View* v = p.views[p.current];
        FieldTree** f = v in fieldTrees;
        if (f is null || (*f).sel.peek == (*f).shown)
            continue;
        (*f).shown = (*f).sel.peek;
        (*f).opened = null; // being worked in, keep what is open

        View* from = ui_side_source(v);
        StructureSpan s;
        if (from is null || ui_locked(from) || (*f).stamp != structure_stamp(v.doc.structure) ||
            structure_span(v.doc.structure, rowSpan((*f).shown), s) == false || s.length <= 0)
            continue;
        long top = hex_top(from.hex);
        ui_select_range(*from, cast(size_t) s.at, cast(size_t) s.length);
        if (hex_top(from.hex) != top) // was out of view
            hex_center(from.hex, cast(size_t) s.at);
        (*f).follow(from);
        moved = true;
    }
    return moved;
}

/// List more rows of the structure tabs shown as needed, and select the field at
/// the caret when it moved. At frame start, after caret moves.
package void fieldtree_frame()
{
    ui_side_follow();
    fieldtreeBusy = false;
    foreach (Pane* p; panes)
    {
        View* v = p.views[p.current];
        if (FieldTree** f = v in fieldTrees)
        {
            // Asked for a frame ago, scrolling needs the new rows laid out.
            if ((*f).reveal != NO_ROW)
                fieldtree_reveal(**f);

            StructureCache* c = &v.doc.structure;
            bool changed = fieldtree_sync(**f, *c);
            View* from = ui_side_source(v);
            bool moved = from && (changed || (*f).follows(from) == false);
            ptrdiff_t at = moved ? caretSpan(*c, from) : -1;
            changed |= fieldtree_list(**f, *c, at);
            if (changed)
                (*f).tick.set((*f).tick.peek + 1);
            if (moved)
            {
                (*f).follow(from);
                fieldtree_select(**f, *c, at);
            }
            if ((*f).more || (*f).reveal != NO_ROW)
                fieldtreeBusy = true;
        }
    }
    if (fieldtreeBusy)
        ui_wakeup(); // go on next frame
}

/// Whether a structure tab shown is still listing rows or about to scroll.
package bool fieldtree_busy()
{
    return fieldtreeBusy;
}

/// Copy the value of the selected field of structure tab `v`. False if none or
/// it failed.
package bool fieldtree_copy(View* v)
{
    FieldTree** f = v in fieldTrees;
    if (f is null || (*f).sel.peek == NO_ROW)
        return false;
    size_t i = rowSpan((*f).sel.peek);
    string value = spanValue(v.doc, i);
    if (value.length == 0 || host_copy(value) == false)
        return false;
    ui_status("copied %s", spanName(v.doc, i));
    return true;
}

/// Forget structure tab `v`, closed.
package void fieldtree_drop(const(View)* v)
{
    fieldTrees.remove(v);
}

version (Screenshots)
{
    /// Whether the selected row of structure tab `v` is in view.
    package bool fieldtree_in_view(View* v)
    {
        FieldTree** f = v in fieldTrees;
        Node line = f ? (*f).tree.list[(*f).sel.peek] : null;
        return line !is null && line.bounds.y >= (*f).tree.view.bounds.y &&
            line.bounds.bottom <= (*f).tree.view.bounds.bottom + 0.5f;
    }

    /// Rows structure tab `v` lists, indented by depth, `>` on the selected one.
    /// For the key checks.
    package string[] fieldtree_shown(View* v)
    {
        import std.array : replicate;

        FieldTree** f = v in fieldTrees;
        if (f is null)
            return null;
        string[] rows;
        foreach (ref const(TreeEntry!size_t) e; (*f).tree.rows)
        {
            string value = spanValue(v.doc, e.item);
            rows ~= replicate(" ", e.depth) ~ (rowKey(**f, e.item) == (*f).sel.peek ? ">" : "") ~
                spanName(v.doc, e.item) ~ (value.length ? " (" ~ value ~ ")" : null);
        }
        return rows;
    }
}

private:

/// Rows kept listed past the ones in view.
enum size_t ROWS_AHEAD = 10_000;
/// Key of no row.
enum ulong NO_ROW = ulong.max;

/// What a structure tab lists.
struct FieldTree
{
    /// The tree, listing `roots`.
    TreeView!(ulong, size_t) tree;
    /// Top-level spans listed.
    size_t[] roots;
    /// Spans sorted into `roots` so far.
    size_t scanned;
    /// More rows to list, or not known yet.
    bool more;
    /// Fields of the containers expanded so far.
    size_t[][size_t] fields;
    /// Structure the rows are for, see structure_stamp.
    uint stamp;
    /// Its format. Another one starts with everything collapsed.
    string format;
    /// Counts formats, part of the row keys.
    uint formats;
    /// Bumped when the rows change.
    Signal!uint tick;
    /// Selected row.
    Signal!ulong sel;
    /// Ditto, as last matched with the hex view. Differs once the user picks.
    ulong shown = NO_ROW;
    /// Row to scroll to once laid out.
    ulong reveal = NO_ROW;
    /// Rows expanded for the caret, collapsed when it leaves.
    ulong[] opened;
    /// Hex view followed, with its caret as last matched.
    View* from;
    size_t cursor, anchor; /// Ditto.

    /// Note `v`'s caret as matched.
    void follow(View* v)
    {
        from = v;
        cursor = v.hex.cursor;
        anchor = v.hex.anchor;
    }

    /// Whether `v`'s caret is where it was matched last.
    bool follows(const(View)* v) const
    {
        return from is v && cursor == v.hex.cursor && anchor == v.hex.anchor;
    }
}

/// Rows of each structure tab.
__gshared FieldTree*[const(View)*] fieldTrees;
/// See fieldtree_busy.
__gshared bool fieldtreeBusy;

/// Key of span `i`.
ulong rowKey(ref const(FieldTree) f, size_t i)
{
    return cast(ulong) f.formats << 40 | i;
}

/// Span of `key`.
size_t rowSpan(ulong key)
{
    return cast(size_t)(key & ((1UL << 40) - 1));
}

/// Name of span `i` of `d`, as listed.
string spanName(Document* d, size_t i)
{
    StructureSpan s;
    if (structure_span(d.structure, i, s) == false)
        return null;
    return s.name.length ? s.name : "(unnamed)";
}

/// What span `i` of `d` means, see spanMeaning.
string spanValue(Document* d, size_t i)
{
    StructureSpan s;
    return structure_span(d.structure, i, s) ? spanMeaning(d, s) : null;
}

/// Whether span `i` holds others.
bool hasFields(ref const(StructureCache) c, size_t i)
{
    StructureSpan s;
    return structure_span(c, i + 1, s) && s.parent == i;
}

/// Spans right inside span `i`, in order.
size_t[] fieldtree_children(ref FieldTree f, ref const(StructureCache) c, size_t i)
{
    if (size_t[]* known = i in f.fields)
        return *known;
    size_t[] list;
    StructureSpan top, s;
    if (structure_span(c, i, top) == false)
        return null;
    for (size_t at = i + 1; structure_span(c, at, s) && s.depth > top.depth; ++at)
        if (s.parent == i)
            list ~= at;
    f.fields[i] = list;
    return list;
}

/// Start the rows over if `c` was edited or bound again. Whether it was.
bool fieldtree_sync(ref FieldTree f, ref StructureCache c)
{
    uint stamp = structure_stamp(c);
    if (f.stamp == stamp)
        return false;
    f.stamp = stamp;
    f.roots = null;
    f.fields = null;
    f.scanned = 0;
    f.more = true;
    string format = structure_name(c);
    if (format != f.format)
    {
        f.format = format;
        ++f.formats;
        f.opened = null;
    }
    return true;
}

/// List the top-level spans parsed, up to span `need` at least, then parse on
/// for a while if few rows are left below the view. Whether any were added.
bool fieldtree_list(ref FieldTree f, ref StructureCache c, ptrdiff_t need)
{
    enum size_t BATCH = 256;
    size_t before = f.roots.length;
    size_t below = rowsBelow(f);
    // Not at each row scrolled, the tree lists every row again.
    if (below < ROWS_AHEAD / 2)
        f.more = true;
    if (f.more == false && need < cast(ptrdiff_t) f.scanned)
        return false;

    MonoTime end = MonoTime.currTime + FIELD_SLICE;
    StructureSpan s;
    while (true)
    {
        for (; structure_span(c, f.scanned, s); ++f.scanned)
            if (s.depth == 0)
                f.roots ~= f.scanned;

        bool whole;
        size_t budget = f.scanned + BATCH;
        if (below + f.roots.length - before >= ROWS_AHEAD ||
            structure_spans(c, budget, whole).length == f.scanned)
        {
            f.more = false;
            break;
        }
        if (MonoTime.currTime >= end)
            break;
    }
    return f.roots.length != before;
}

/// Rows listed below the ones in view, roughly.
size_t rowsBelow(ref FieldTree f)
{
    float all = f.tree.list.size.h;
    size_t rows = f.tree.rows.length;
    if (all <= 0 || rows == 0)
        return 0;
    float left = all - f.tree.view.scrollY - f.tree.view.size.h;
    return left <= 0 ? 0 : cast(size_t)(rows * (left / all));
}

/// Span to select for `v`'s selection: the one it covers exactly, else the
/// innermost at its start. -1 if none.
ptrdiff_t caretSpan(ref StructureCache c, View* v)
{
    long low = cast(long) hex_sel_low(v.hex);
    long length = cast(long) hex_sel_high(v.hex) - low + 1;
    ptrdiff_t at = structure_index(c, low);
    StructureSpan s;
    for (ptrdiff_t i = at; length > 1 && i >= 0 && structure_span(c, i, s) && s.at == low; i = s.parent)
        if (s.length == length)
            return i;
    return at;
}

/// Select the row of span `at`, or none with -1, expanding what it is in.
/// Containers expanded for the last one collapse.
void fieldtree_select(ref FieldTree f, ref const(StructureCache) c, ptrdiff_t at)
{
    ulong key = at < 0 ? NO_ROW : rowKey(f, at);
    if (key == f.sel.peek)
        return;

    ulong[] around; // innermost first
    StructureSpan s;
    if (at >= 0 && structure_span(c, at, s))
        for (ptrdiff_t up = s.parent; up >= 0 && structure_span(c, up, s); up = s.parent)
            around ~= rowKey(f, up);

    ulong[] keep;
    foreach (ulong k; f.opened)
    {
        if (around.canFind(k) || k == key)
            keep ~= k;
        else
            f.tree.collapse(k);
    }
    f.opened = keep;
    foreach_reverse (ulong k; around)
    {
        if (f.tree.isExpanded(k))
            continue;
        f.tree.expand(k);
        f.opened ~= k;
    }
    f.sel.set(key);
    f.shown = key;
    f.reveal = key;
}

/// Scroll to the row asked for, once the tree has been laid out.
void fieldtree_reveal(ref FieldTree f)
{
    ptrdiff_t at = f.tree.indexOf(f.reveal);
    if (at >= 0 && f.tree.list.size.h <= 0)
        return;
    f.reveal = NO_ROW;
    if (at >= 0)
        f.tree.list.reveal(at);
}

/// Give the keyboard to the hex view structure tab `v` follows.
void fieldtree_leave(View* v)
{
    View* from = ui_side_source(v);
    size_t index;
    if (Pane* p = from ? ui_pane_of(from, index) : null)
        ui_select_tab_in(p, index);
}
