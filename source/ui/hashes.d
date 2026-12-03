/// Hashes tab: a document's hash results, newest first. Enter, a double click
/// or Copy takes the selected digest.
module ui.hashes;

import dentrite.containers : CrossAlign, column, expanded, pad, row;
import dentrite.node : Node;
import dentrite.signals : Scope, Signal, effectScope, signal, untracked;
import dentrite.widgets.button : button;
import dentrite.widgets.label : label;
import dentrite.widgets.table : Table, table, tableColumn;

import hashes : HashResult;
import ui;
import ui.shell : shell_dirty;

/// Hashes tab of `v` over the shell's `stamp`, columns sized for text size
/// `em`. `focus` gets the node that takes the keyboard.
package Node hashes_page(View* v, Signal!uint stamp, float em, out Node focus)
{
    Document* d = v.doc;
    Signal!size_t sel = signal(size_t.max);
    selections[v] = sel;

    /// Text of result `i` that `get` picks, again whenever the stamp moves.
    Node cell(size_t delegate() i, string delegate(ref const(HashResult)) get, string variant = null)
    {
        return label(() {
            stamp.get;
            size_t at = i();
            return at < d.hashes.length ? get(d.hashes[at]) : null;
        }, variant);
    }

    Node page;
    Scope s = effectScope(() {
        Table!(size_t, size_t) t = table!(size_t, size_t)(
            () { stamp.get; return untracked(() => hashes_order(d)); },
            (size_t i) => i, sel,
            (size_t i) { cast(void) ui_hash_copy(d, i); },
            stretchLast: true)(
            tableColumn!size_t("Algorithm", (size_t delegate() i) =>
                cell(i, (ref const(HashResult) r) => r.label), width: 7 * em),
            tableColumn!size_t("Range", (size_t delegate() i) =>
                cell(i, (ref const(HashResult) r) => r.range), width: 11 * em),
            tableColumn!size_t("Digest", (size_t delegate() i) =>
                cell(i, (ref const(HashResult) r) => r.digest, "mono"), width: 36 * em));
        focus = t.list;

        string note()
        {
            stamp.get;
            if (untracked(() => ui_locked(v)))
                return "Hashing, Esc cancels.";
            if (d.hashes.length == 0)
                return "No hashes yet, Tools > Hash adds them.";
            return "Enter or Copy takes the selected digest.";
        }

        page = column(cross: CrossAlign.stretch)(
            pad(all: 6)(row(gap: 6)(
                expanded(label(&note, "muted")),
                button("Clear", () { ui_hashes_clear(d); sel.set(size_t.max); shell_dirty(); }))),
            expanded(t));
    });
    page.owner = s;
    return page;
}

/// Selected result index of hashes view `v`, or size_t.max.
package size_t hashes_selected(const(View)* v)
{
    if (Signal!size_t* sel = v in selections)
        return sel.peek;
    return size_t.max;
}

/// Forget hashes view `v`, closed.
package void hashes_drop(const(View)* v)
{
    selections.remove(v);
}

private:

/// Selected row of each hashes view.
__gshared Signal!size_t[const(View)*] selections;

/// Result indexes of `d`, newest run first, each run in algorithm order.
size_t[] hashes_order(const(Document)* d)
{
    size_t[] order;
    order.reserve(d.hashes.length);
    size_t end = d.hashes.length;
    while (end > 0)
    {
        size_t start = end - 1;
        while (start > 0 && d.hashes[start - 1].run == d.hashes[end - 1].run)
            --start;
        foreach (size_t i; start .. end)
            order ~= i;
        end = start;
    }
    return order;
}
