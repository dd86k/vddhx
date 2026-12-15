/// Byte inspector rows, and writing a typed value at the caret.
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
    if (structure_flip(focusedDoc.structure, ui_inspect_at(), record))
        return;
    focusedDoc.endian = focusedDoc.endian == Endian.littleEndian
        ? Endian.bigEndian : Endian.littleEndian;
}

/// Offset the inspector reads and writes at: the selection start.
long ui_inspect_at()
{
    return cast(long) hex_sel_low(focusedView.hex);
}

/// Byte order the inspector reads and writes in: the structure field's at its
/// offset, else the document's.
Endian ui_inspect_endian()
{
    return ui_endian_at(&focusedDoc(), ui_inspect_at());
}

/// Inspector row at `index`, the order in force first.
ref immutable(Inspect) ui_inspect_row(int index)
{
    size_t at = index;
    if (ui_inspect_endian() == Endian.bigEndian && at >= INSPECT_SINGLES)
        at = at < INSPECT_SINGLES + INSPECT_ORDERED ? at + INSPECT_ORDERED : at - INSPECT_ORDERED;
    return INSPECT[at];
}

/// Whether row `index` reads the structure field starting at the inspector's
/// offset, in its type and order.
bool ui_inspect_field(int index)
{
    long at = ui_inspect_at();
    StructureSpan span;
    if (structure_at(focusedDoc.structure, at, span) == false ||
        span.type == StructureType.none || span.at != at)
        return false;
    immutable(Inspect) row = ui_inspect_row(index);
    return row.type == structure_inspector_type(span.type) &&
        (byteSize(row.type) == 1 || row.endian == ui_inspect_endian());
}

/// What the structure field starting at the inspector's offset means, such
/// as its enum member, or null.
string ui_inspect_meaning()
{
    long at = ui_inspect_at();
    StructureSpan span;
    if (structure_at(focusedDoc.structure, at, span) == false || span.at != at)
        return null;
    return span.value;
}

/// Bytes for the inspector (widest type), from the selection start. Short reads
/// near EOF are fine (formatInspector shows "N/A").
ubyte[] ui_inspect_bytes(ubyte[] buf)
{
    if (focusedDoc.editor is null)
        return null;
    long total = cast(long) hex_total(focusedView.hex);
    long at = ui_inspect_at();
    if (at >= total)
        return null;
    // Whole only: a short read near EOF must come from the editor.
    if (const(ubyte)[] cached = hex_cached(focusedView.hex, cast(size_t) at, buf.length))
    {
        buf[] = cached[];
        return buf;
    }
    return focusedDoc.editor.view(at, buf);
}

/// Format one inspector row's value into `buf`.
const(char)[] ui_inspect_value(int index, ubyte[] bytes, char[] buf)
{
    if (index < 0 || index >= INSPECT.length)
        return null;
    immutable(Inspect) row = ui_inspect_row(index);
    return formatInspector(buf, row.type, bytes, row.endian);
}

/// Inspector row label for `type` in the inspector's byte order ("u32 LE").
string ui_inspect_label(InspectorType type)
{
    Endian endian = ui_inspect_endian();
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
    Endian endian = ui_inspect_endian();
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
    long at = ui_inspect_at();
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
    string old = formatInspector(value, type, ui_inspect_bytes(raw), ui_inspect_endian());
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
