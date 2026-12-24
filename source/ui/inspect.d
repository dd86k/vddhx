/// Byte inspector rows, the inspector tab, and writing a typed value at the caret.
module ui.inspect;

import std.format : sformat;
import std.system : Endian;

import ddhx.inspector : InspectorType, byteSize, formatInspector;
import ddlogger;
import edit : edit_scalar, edit_scalar_split;
import hexview;
import omnibar;
import structure;
import ui;

package:

/// '=' row: a type and its byte order.
struct Inspect
{
    string label;
    InspectorType type;
    Endian endian;
}

/// '=' rows: single bytes once, other types in both orders. Both orders always
/// listed. The order in force only picks which comes first (ui_inspect_row).
immutable Inspect[] INSPECT = [
    Inspect("u8",     InspectorType.u8,  Endian.littleEndian),
    Inspect("i8",     InspectorType.i8,  Endian.littleEndian),
    Inspect("u16 LE", InspectorType.u16, Endian.littleEndian),
    Inspect("i16 LE", InspectorType.i16, Endian.littleEndian),
    Inspect("u32 LE", InspectorType.u32, Endian.littleEndian),
    Inspect("i32 LE", InspectorType.i32, Endian.littleEndian),
    Inspect("u64 LE", InspectorType.u64, Endian.littleEndian),
    Inspect("i64 LE", InspectorType.i64, Endian.littleEndian),
    Inspect("f32 LE", InspectorType.f32, Endian.littleEndian),
    Inspect("f64 LE", InspectorType.f64, Endian.littleEndian),
    Inspect("u16 BE", InspectorType.u16, Endian.bigEndian),
    Inspect("i16 BE", InspectorType.i16, Endian.bigEndian),
    Inspect("u32 BE", InspectorType.u32, Endian.bigEndian),
    Inspect("i32 BE", InspectorType.i32, Endian.bigEndian),
    Inspect("u64 BE", InspectorType.u64, Endian.bigEndian),
    Inspect("i64 BE", InspectorType.i64, Endian.bigEndian),
    Inspect("f32 BE", InspectorType.f32, Endian.bigEndian),
    Inspect("f64 BE", InspectorType.f64, Endian.bigEndian),
];

/// INSPECT layout: singles, then one block per order, so a half can be indexed.
enum size_t INSPECT_SINGLES = 2;
enum size_t INSPECT_ORDERED = (INSPECT.length - INSPECT_SINGLES) / 2;
static assert(INSPECT.length == INSPECT_SINGLES + 2 * INSPECT_ORDERED);

/// Flip the byte order at the caret: its structure field's, with `record` its
/// record's, else the document's. No message: the status bar shows it.
public void ui_endian_toggle(bool record = false)
{
    if (ui_on_hex() == false)
        return;
    if (structure_flip(focusedDoc.structure, ui_inspect_at(&focusedView()), record))
        return;
    focusedDoc.endian = focusedDoc.endian == Endian.littleEndian
        ? Endian.bigEndian : Endian.littleEndian;
}

/// Open the `kind` tab of the focused tab's document beside it, bring it to front
/// if behind another tab, or close it. The keyboard stays put.
public void ui_side_toggle(ViewKind kind)
{
    View* from = &focusedView();
    if (from.kind == ViewKind.settings || from.doc.editor is null)
        return;
    if (View* v = ui_side_of(from.doc, kind))
    {
        size_t at;
        Pane* q = ui_pane_of(v, at);
        if (q.current != at)
        {
            q.current = at;
            return;
        }
        ui_close_view(v);
        size_t index;
        if (v !is from)
            if (Pane* p = ui_pane_of(from, index))
                ui_select_tab_in(p, index); // closing its pane may move the focus
        return;
    }

    View* v = newView(from.doc);
    v.kind = kind;
    Pane* back = focused;
    size_t current = back.current;
    if (panes.length == 1)
        ui_split_pane(v);
    else
    {
        Pane* p = panes[(ui_pane_index(back) + 1) % panes.length];
        p.views ~= v;
        p.current = p.views.length - 1; // @suppress(dscanner.suspicious.length_subtraction)
    }
    ui_select_tab_in(back, current);
}

/// Open the `kind` tab of the focused tab's document, or bring it to front.
void ui_side_show(ViewKind kind)
{
    size_t at;
    View* v = ui_side_of(&focusedDoc(), kind);
    Pane* p = v ? ui_pane_of(v, at) : null;
    if (p is null || p.current != at)
        ui_side_toggle(kind);
}

/// `kind` tab of `d`, or null.
View* ui_side_of(const(Document)* d, ViewKind kind)
{
    foreach (Pane* p; panes)
        foreach (View* v; p.views)
            if (v.doc is d && v.kind == kind)
                return v;
    return null;
}

/// Hex view the inspector or structure tab `v` goes with: the last focused one
/// of its document, else one shown, or null.
View* ui_side_source(View* v)
{
    View* h = v.doc.sideFrom;
    if (h && h.doc is v.doc && h.kind == ViewKind.hex && ui_view_pane(h))
        return h;
    return ui_hex_of(v.doc, false);
}

/// Note the focused hex view as the one its document's side tabs go with.
void ui_side_follow()
{
    View* v = &focusedView();
    if (v.kind == ViewKind.hex)
        v.doc.sideFrom = v;
}

/// Offset the inspector of hex view `v` reads and writes at: the selection start.
long ui_inspect_at(const(View)* v)
{
    return cast(long) hex_sel_low(v.hex);
}

/// Byte order the inspector of `v` reads and writes in: the structure field's
/// at its offset, else the document's.
Endian ui_inspect_endian(View* v)
{
    return ui_endian_at(v.doc, ui_inspect_at(v));
}

/// Inspector row at `index` for `v`, the order in force first.
ref immutable(Inspect) ui_inspect_row(View* v, int index)
{
    size_t at = index;
    if (ui_inspect_endian(v) == Endian.bigEndian && at >= INSPECT_SINGLES)
        at = at < INSPECT_SINGLES + INSPECT_ORDERED ? at + INSPECT_ORDERED : at - INSPECT_ORDERED;
    return INSPECT[at];
}

/// Whether row `index` reads the structure field starting at the offset of
/// `v`'s inspector, in its type and order.
bool ui_inspect_field(View* v, int index)
{
    long at = ui_inspect_at(v);
    StructureSpan span;
    if (structure_at(v.doc.structure, at, span) == false ||
        span.type == StructureType.none || span.at != at)
        return false;
    immutable(Inspect) row = ui_inspect_row(v, index);
    return row.type == structure_inspector_type(span.type) &&
        (byteSize(row.type) == 1 || row.endian == ui_inspect_endian(v));
}

/// What the structure field starting at the offset of `v`'s inspector means,
/// such as its enum member, or null.
string ui_inspect_meaning(View* v)
{
    long at = ui_inspect_at(v);
    StructureSpan span;
    if (structure_at(v.doc.structure, at, span) == false || span.at != at)
        return null;
    return span.value;
}

/// Bytes for the inspector of `v` (widest type), from the selection start.
/// Short reads near EOF are fine (formatInspector shows "N/A").
ubyte[] ui_inspect_bytes(View* v, ubyte[] buf)
{
    if (v.doc.editor is null)
        return null;
    long total = cast(long) hex_total(v.hex);
    long at = ui_inspect_at(v);
    if (at >= total)
        return null;
    // Whole only: a short read near EOF must come from the editor.
    if (const(ubyte)[] cached = hex_cached(v.hex, cast(size_t) at, buf.length))
    {
        buf[] = cached[];
        return buf;
    }
    return v.doc.editor.view(at, buf);
}

/// Format row `index` of `v`'s inspector into `buf`.
const(char)[] ui_inspect_value(View* v, int index, ubyte[] bytes, char[] buf)
{
    if (index < 0 || index >= INSPECT.length)
        return null;
    immutable(Inspect) row = ui_inspect_row(v, index);
    return formatInspector(buf, row.type, bytes, row.endian);
}

/// Inspector row label for `type` in the inspector's byte order ("u32 LE").
string ui_inspect_label(InspectorType type)
{
    Endian endian = ui_inspect_endian(&focusedView());
    foreach (ref immutable Inspect row; INSPECT)
        if (row.type == type && (byteSize(type) == 1 || row.endian == endian))
            return row.label;
    return null;
}

/// Last parse of an inspector value, reused while the query and byte order
/// hold (the pattern parser allocates).
struct InspectParse
{
    string text;
    Endian endian;
    string error;
    ubyte[] data;
}
/// Ditto.
__gshared InspectParse inspectParse;

/// The '=' query as a write: its type and bytes in the document's order, or
/// what's wrong in `error`. Returns: false when the query only filters rows.
bool ui_inspect_parse(out InspectorType type, out ubyte[] data, out string error)
{
    const(char)[] query = omni_query(omni);
    const(char)[] value;
    if (edit_scalar_split(query, type, value) == false)
        return false;

    InspectParse* p = &inspectParse;
    Endian endian = ui_inspect_endian(&focusedView());
    if (p.text != query || p.endian != endian)
    {
        p.text   = query.idup;
        p.endian = endian;
        p.error  = edit_scalar(type, value, p.endian, p.data);
    }
    data  = p.data;
    error = p.error;
    return true;
}

/// Why `length` bytes can't be written at `at` in the focused document, or
/// null.
string ui_inspect_blocked(long at, size_t length)
{
    if (ui_on_hex() == false || focusedDoc.editor is null)
        return "no bytes to write to";
    if (focusedDoc.restricted)
        return "read-only; turn off Edit > Read-Only";
    long total = focusedDoc.editor.size();
    if (at > total)
        return "the caret is past the end";
    if (ui_fixed(&focusedDoc()) && at + cast(long) length > total)
        return "runs past the end of the device";
    return null;
}

/// '=' row for a typed value: what Enter writes where, or what's wrong.
/// Returns: false when the query only filters rows.
bool ui_inspect_preview(out string label, out string detail)
{
    InspectorType type;
    ubyte[] data;
    string error;
    if (ui_inspect_parse(type, data, error) == false)
        return false;

    char[96] buf = void;
    View* v = &focusedView();
    long at = ui_inspect_at(v);
    label = ui_row_text(sformat(buf, "Write %s at %s", ui_inspect_label(type), ui_offset(at, true)));
    if (error is null)
        error = ui_inspect_blocked(at, data.length);
    if (error)
    {
        detail = error;
        return true;
    }

    // Value it replaces, read in the same type and order.
    ubyte[8] raw = void;
    char[64] value = void;
    char[48] hex = void;
    string old = formatInspector(value, type, ui_inspect_bytes(v, raw), ui_inspect_endian(v));
    detail = ui_row_text(old == "N/A"
        ? sformat(buf, "%s, grows the document", ui_hex_head(data, hex))
        : sformat(buf, "%s, replaces %s", ui_hex_head(data, hex), old));
    return true;
}

/// Write the '=' query's value at the caret in the document's byte order, and
/// select it. Returns: false when the query only filters rows.
bool ui_inspect_write()
{
    InspectorType type;
    ubyte[] data;
    string error;
    if (ui_inspect_parse(type, data, error) == false)
        return false;

    View* v = &focusedView();
    Document* d = v.doc;
    long at = cast(long) hex_sel_low(v.hex);
    if (error is null)
        error = ui_inspect_blocked(at, data.length);
    if (error)
    {
        ui_status("write: %s", error);
        return true;
    }
    if (ui_refuse_edit(d)) // busy
        return true;

    ui_end_typing(d);
    // NOTE: replace() would merge this into the undo step of typed bytes.
    try
        d.editor.patternReplace(at, data.length, data.ptr, data.length);
    catch (Exception e)
    {
        logError("write failed: %s", e.msg);
        return true;
    }
    ++d.revision;
    structureEdited(d, at);
    v.hex.dataSize = d.editor.size();
    ui_select_range(*v, cast(size_t) at, data.length);
    logDebug("wrote %s at %#x", ui_inspect_label(type), at);
    return true;
}
