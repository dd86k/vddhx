/// Inspector tab: the '=' rows kept up beside a hex view, following its caret.
/// Enter, a double click or Copy takes the selected value.
module ui.inspector;

import std.algorithm.comparison : min;
import std.format : sformat;

import dentrite.containers : CrossAlign, column, expanded, pad;
import dentrite.node : Node;
import dentrite.signals : Scope, Signal, effect, effectScope, signal;
import dentrite.widgets.label : Label, label;
import dentrite.widgets.table : Table, table, tableColumn;

import ui;
import ui.host : host_copy;

/// Inspector tab of `v` over the shell's `stamp`, columns sized for text size
/// `em`. `focus` gets the node that takes the keyboard.
package Node inspector_page(View* v, Signal!uint stamp, float em, out Node focus)
{
    Reading* r = new Reading;
    r.tick = signal(0u);
    r.sel = signal(size_t.max);
    readings[v] = r;
    inspector_read(v, *r);

    /// Text of row `i` that `get` picks, styled as the field's while it is one.
    Node cell(size_t delegate() i, string delegate(size_t) get, string variant = null)
    {
        Label l = label(() {
            r.tick.get;
            size_t at = i();
            return at < INSPECT.length ? get(at) : null;
        }, variant);
        effect(() {
            r.tick.get;
            l.setVariant(i() == r.field ? "accent" : variant);
        });
        return l;
    }

    size_t[] rows = ROWS.dup;
    Node page;
    Scope s = effectScope(() {
        Table!(size_t, size_t) t = table!(size_t, size_t)(
            () => rows, (size_t i) => i, r.sel,
            (size_t i) { cast(void) inspector_copy(v, i); },
            stretchLast: true)(
            tableColumn!size_t("Type", (size_t delegate() i) =>
                cell(i, (size_t at) => r.labels[at]), width: 6 * em),
            tableColumn!size_t("Value", (size_t delegate() i) =>
                cell(i, (size_t at) => r.values[at], "mono"), width: 20 * em));
        focus = t.list;

        string note()
        {
            r.tick.get;
            if (r.from is null)
                return "No hex view of this file to follow.";
            return "Follows the caret. Enter or Copy takes the selected value.";
        }

        page = column(cross: CrossAlign.stretch)(
            pad(all: 6)(label(&note, "muted")),
            expanded(t));
    });
    page.owner = s;
    return page;
}

/// Reread every inspector tab shown, at frame start. Only a changed reading
/// redraws its tab.
package void inspector_frame()
{
    ui_inspector_follow();
    foreach (Pane* p; panes)
    {
        View* v = p.views[p.current];
        Reading** r = v in readings;
        if (r is null)
            continue;
        if (inspector_read(v, **r))
            (*r).tick.set((*r).tick.peek + 1);
    }
}

/// Copy row `index` of inspector tab `v`. False if none or it failed.
package bool inspector_copy(View* v, size_t index)
{
    Reading** r = v in readings;
    if (r is null || index >= INSPECT.length || (*r).from is null)
        return false;
    // The raw value, without the field's meaning.
    ubyte[8] raw = void;
    char[64] buf = void;
    const(char)[] value = ui_inspect_value((*r).from, cast(int) index,
        ui_inspect_bytes((*r).from, raw), buf);
    if (value.length == 0 || host_copy(value) == false)
        return false;
    ui_status("copied %s", (*r).labels[index]);
    return true;
}

/// Selected row of inspector tab `v`, or size_t.max.
package size_t inspector_selected(const(View)* v)
{
    if (Reading** r = v in readings)
        return (*r).sel.peek;
    return size_t.max;
}

/// Forget inspector tab `v`, closed.
package void inspector_drop(const(View)* v)
{
    readings.remove(v);
}

version (Screenshots)
{
    /// Row values inspector tab `v` shows, or null, with the structure field's
    /// row label in `field`. For the key checks.
    package string[] inspector_shown(const(View)* v, out string field)
    {
        Reading** r = v in readings;
        if (r is null)
            return null;
        if ((*r).field < INSPECT.length)
            field = (*r).labels[(*r).field];
        return (*r).values[].dup;
    }
}

private:

/// Row keys, one per INSPECT entry.
immutable size_t[] ROWS = () {
    size_t[] rows;
    foreach (size_t i; 0 .. INSPECT.length)
        rows ~= i;
    return rows;
}();

/// What an inspector tab shows, rebuilt when it reads differently.
struct Reading
{
    /// Hex view read from, or null.
    View* from;
    /// Row labels, the order in force first.
    string[INSPECT.length] labels;
    /// Row values, the field's with its meaning.
    string[INSPECT.length] values;
    /// Row of the structure field at the caret, or size_t.max.
    size_t field = size_t.max;
    /// Bumped when the reading changes.
    Signal!uint tick;
    /// Selected row.
    Signal!size_t sel;
}

/// Reading of each inspector tab.
__gshared Reading*[const(View)*] readings;

/// Read inspector tab `v` into `r`. Whether anything changed.
bool inspector_read(View* v, ref Reading r)
{
    View* from = ui_inspector_source(v);
    bool changed = from !is r.from;
    r.from = from;

    ubyte[8] raw = void;
    ubyte[] bytes = from ? ui_inspect_bytes(from, raw) : null;
    string meaning = from ? ui_inspect_meaning(from) : null;
    size_t field = size_t.max;
    foreach (int i; 0 .. cast(int) INSPECT.length)
    {
        char[64] value = void;
        char[128] named = void;
        string label = from ? ui_inspect_row(from, i).label : INSPECT[i].label;
        const(char)[] shown = from ? ui_inspect_value(from, i, bytes, value) : null;
        if (from && ui_inspect_field(from, i))
        {
            field = i;
            if (meaning.length)
                shown = sformat(named, "%s (%s)", shown, meaning[0 .. min($, 48)]);
        }
        if (label !is r.labels[i])
        {
            r.labels[i] = label;
            changed = true;
        }
        if (shown != r.values[i])
        {
            r.values[i] = shown.idup;
            changed = true;
        }
    }
    if (field != r.field)
    {
        r.field = field;
        changed = true;
    }
    return changed;
}
