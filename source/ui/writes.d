/// Pattern and file writes at the caret, replace or insert.
module ui.writes;

import std.algorithm.comparison : min;
import std.file : isFile;
import std.format : sformat;
import std.path : baseName;

import bookmarks;
import ddhx.document : FileDocument, IDocument, OFlags;
import ddlogger;
import edit : EditRequest, edit_parse;
import hexview;
import omnibar;
import ui;

package:

/// Pattern write being typed: target view, kind, and the selection it opened
/// on. A multi-byte selection stands in for the range, as in ddhx.
struct WritePrompt
{
    View* view;
    bool insert;    /// patternInsert, else patternReplace.
    bool ranged;    /// -range form: text starts with a range.
    bool selected;  /// Multi-byte selection. `high` is valid.
    long low, high;
}
/// Ditto.
__gshared WritePrompt writePrompt;

/// Last parse of the write prompt, reused while the text is unchanged.
__gshared string writeText;
/// Ditto.
__gshared bool writeParsed;
/// Ditto.
__gshared string writeError;
/// Ditto.
__gshared EditRequest writeReq;

/// Prompt for a pattern write (ddhx's replace, insert, and -range forms).
public void ui_write_prompt(bool insert, bool ranged)
{
    if (ui_on_hex() == false)
        return;
    View* v = &focusedView();
    if (v.doc.editor is null || ui_refuse_edit(v.doc))
        return;

    long total = cast(long) hex_total(v.hex);
    long low   = v.hex.active ? cast(long) hex_sel_low(v.hex) : 0;
    long high  = v.hex.active ? cast(long) hex_sel_high(v.hex) : 0;
    if (low > total) low = total;
    if (high >= total) high = total - 1; // exclude the append slot
    writePrompt = WritePrompt(v, insert, ranged, high > low, low, high);
    writeParsed = false;

    string hint;
    if (writePrompt.selected)
        hint = "pattern for the selection: x:00, utf8:abc, u16:1";
    else if (ranged)
        hint = "range then pattern: 0x100:+16 x:00";
    else
        hint = "pattern, written once at the caret: x:00, utf8:abc";
    promptKind = PromptKind.write;
    omni_prompt(omni, hint);
}

/// Parse `typed` into `req` for the write prompt, filling in the selection or
/// caret when no range is typed. Returns: null, or what's wrong.
string ui_write_parse(const(char)[] typed, out EditRequest req)
{
    if (writeParsed && writeText == typed)
    {
        req = writeReq;
        return writeError;
    }

    WritePrompt* w = &writePrompt;
    bool ranged = w.ranged && w.selected == false;
    writeError = edit_parse(typed, ranged, w.view.doc.endian, w.low,
        w.view.doc.editor.size(), writeReq);
    if (writeError is null && ranged == false)
    {
        writeReq.start  = w.low;
        writeReq.length = w.selected ? w.high - w.low + 1 : writeReq.data.length;
    }
    writeText   = typed.idup;
    writeParsed = true;
    req = writeReq;
    return writeError;
}

/// Write prompt row: what Enter writes where, or what's wrong.
void ui_write_preview(out string label, out string detail)
{
    WritePrompt* w = &writePrompt;
    string verb = w.insert ? "Insert" : "Replace";
    char[96] buf = void;

    EditRequest req;
    string error = ui_write_parse(omni_query(omni), req);
    if (error)
    {
        if (w.selected)
            label = ui_row_text(sformat(buf, "%s selection %s, %d byte(s)", verb, ui_offset(w.low, true),
                w.high - w.low + 1));
        else if (w.ranged)
            label = verb;
        else
            label = ui_row_text(sformat(buf, "%s at %s", verb, ui_offset(w.low, true)));
        detail = ui_row_text(error);
        return;
    }

    label = ui_row_text(sformat(buf, "%s %d byte(s) at %s", verb, req.length, ui_offset(req.start, true)));
    char[48] hex = void;
    detail = ui_row_text(sformat(buf, "%s, repeated", ui_hex_head(req.data, hex)));
}

/// Leading bytes of `data` in hex into `buf` (27 chars at least), like
/// bookmark rows.
const(char)[] ui_hex_head(const(ubyte)[] data, char[] buf)
{
    static immutable string digits = "0123456789abcdef";
    enum SHOWN = 8;
    size_t n;
    foreach (size_t i, ubyte b; data[0 .. data.length < SHOWN ? $ : SHOWN])
    {
        if (i) buf[n++] = ' ';
        buf[n++] = digits[b >> 4];
        buf[n++] = digits[b & 0x0f];
    }
    if (data.length > SHOWN)
    {
        buf[n .. n + 4] = " ...";
        n += 4;
    }
    return buf[0 .. n];
}

/// Apply the write prompt's `typed` text. Selects what was written.
void ui_write_commit(const(char)[] typed)
{
    WritePrompt* w = &writePrompt;
    View* v = w.view;
    Document* d = v.doc;
    string verb = w.insert ? "insert" : "replace";

    EditRequest req;
    string error = ui_write_parse(typed, req);
    if (error)
    {
        ui_status("%s: %s", verb, error);
        return;
    }
    if (ui_refuse_edit(d))
        return;

    ui_end_typing(d);
    try
    {
        if (w.insert)
            d.editor.patternInsert(req.start, req.length, req.data.ptr, req.data.length);
        else
            d.editor.patternReplace(req.start, req.length, req.data.ptr, req.data.length);
    }
    catch (Exception e)
    {
        logError("%s failed: %s", verb, e.msg);
        return;
    }
    if (w.insert)
        bookmark_shift(d.marks, req.start, req.length);
    ++d.revision;
    structureEdited(d, req.start);

    v.hex.dataSize = d.editor.size();
    ui_select_range(*v, cast(size_t) req.start, cast(size_t) req.length);
    logDebugging("%s: %d byte(s) at %#x", verb, req.length, req.start);
}

/// Open dialog for Insert File (`insert`) or Replace with File, as ddhx's
/// `insert-file` and `replace-file`.
public void ui_file_write_dialog(bool insert)
{
    if (ui_on_hex() == false)
        return;
    View* v = &focusedView();
    if (v.doc.editor is null || ui_refuse_edit(v.doc))
        return;
    pendingPick = insert ? Pick.insertFile : Pick.replaceFile;
    fileWriteTo = v;
    ui_file_dialog(&ui_on_file_picked, false);
}

/// File bytes cut short at `limit`, for Replace with File over a selection.
/// Owns the file: closing this closes it.
final class CappedDocument : IDocument
{
    /// Source file.
    IDocument file;
    /// Bytes exposed, at most the file size.
    long limit;

    /// Wrap `file`, exposing its first `limit` bytes.
    this(IDocument file, long limit)
    {
        this.file  = file;
        this.limit = min(limit, file.size());
    }

    /// Source capabilities.
    int caps() { return file.caps(); }
    /// Capped size.
    long size() { return limit; }

    /// Read from the file, stopping at the cap.
    ubyte[] readAt(long pos, ubyte[] buf)
    {
        if (pos >= limit)
            return buf[0 .. 0];
        if (buf.length > limit - pos)
            buf = buf[0 .. cast(size_t)(limit - pos)];
        return file.readAt(pos, buf);
    }

    /// Refused: source files are only read.
    void writeAt(long pos, ubyte[] buf)
    {
        throw new Exception("file source is read-only");
    }

    /// Nothing to flush.
    void flush() {}
    /// Close the file.
    void close() { file.close(); }
}

/// Insert or overwrite (`insert`) the bytes of the file at `path` at the
/// selection start of fileWriteTo, then select them. A replace over a
/// multi-byte selection stops at its end. The file is read as needed and stays
/// open until the document closes.
void ui_file_write(string path, bool insert)
{
    View* v = fileWriteTo;
    fileWriteTo = null;
    string verb = insert ? "insert file" : "replace with file";
    if (v is null || ui_view_pane(v) is null)
    {
        logWarn("%s: the tab was closed before a file was chosen", verb);
        return;
    }
    Document* d = v.doc;
    if (d.editor is null || ui_refuse_edit(d))
        return;

    // Devices can be read while written to and change size.
    try
    {
        if (isFile(path) == false)
        {
            ui_status("%s: %s is not a regular file", verb, ui_clip(baseName(path), 40));
            return;
        }
    }
    catch (Exception e)
    {
        ui_status("%s: %s", verb, ui_clip(e.msg, 60));
        return;
    }

    IDocument src;
    try
        src = new FileDocument(path, OFlags.read | OFlags.exists | OFlags.share);
    catch (Exception e)
    {
        ui_status("%s: %s", verb, ui_clip(e.msg, 60));
        return;
    }

    if (src.size() <= 0)
    {
        src.close();
        ui_status("%s: %s is empty", verb, ui_clip(baseName(path), 40));
        return;
    }

    long total = d.editor.size();
    long at    = v.hex.active ? cast(long) hex_sel_low(v.hex) : 0;
    long high  = v.hex.active ? cast(long) hex_sel_high(v.hex) : 0;
    if (at > total)
        at = total;
    if (high >= total)
        high = total - 1; // exclude the append slot
    if (insert == false && high > at)
        src = new CappedDocument(src, high - at + 1);
    long len = src.size();

    ui_end_typing(d);
    try
    {
        if (insert)
            d.editor.fileInsert(at, src);
        else
            d.editor.fileReplace(at, src);
    }
    catch (Exception e)
    {
        src.close(); // checks run before the editor keeps it
        ui_status("%s: %s", verb, ui_clip(e.msg, 60));
        logError("%s failed: %s", verb, e.msg);
        return;
    }
    if (insert)
        bookmark_shift(d.marks, at, len);
    ++d.revision;
    structureEdited(d, at);

    v.hex.dataSize = d.editor.size();
    ui_select_range(*v, cast(size_t) at, cast(size_t) len);
    ui_status("%s %s byte(s) from %s at %s", insert ? "inserted" : "wrote", len,
        ui_clip(baseName(path), 40), ui_offset(at, true));
}
