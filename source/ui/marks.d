/// Bookmark commands: toggle, name, step, and bookmark files.
module ui.marks;

import std.file : getSize, readText, write;
import std.format : sformat;
import std.path : baseName;
import std.string : strip;

import bookmarks;
import ddlogger;
import hexview;
import omnibar;
import ui;

package:

/// Bookmark being named: its document and start offset (not index, since edits
/// while the box is open renumber the list).
struct MarkPrompt
{
    Document* doc;
    long at;
}
/// Ditto.
__gshared MarkPrompt markPrompt;

/// Bookmark row detail: leading bytes in hex and text, plus the length if
/// longer.
string ui_bookmark_bytes(ref const(Bookmark) mark)
{
    if (focusedDoc.editor is null)
        return null;

    ubyte[8] raw = void;
    ubyte[] bytes = focusedDoc.editor.view(mark.at, raw);
    if (bytes.length == 0)
        return "past the end of the document";
    if (bytes.length > mark.length)
        bytes = bytes[0 .. cast(size_t) mark.length];

    // 8 bytes hex, the same as text (glyphs up to 3 bytes), then the length.
    char[96] buf = void;
    size_t n;
    foreach (ubyte b; bytes)
        n += sformat(buf[n .. $], "%02x ", b).length;
    foreach (ubyte b; bytes)
    {
        const(char)[] glyph = focusedDoc.charset.glyph(b);
        if (glyph.length == 0)
            glyph = ".";
        buf[n .. n + glyph.length] = glyph;
        n += glyph.length;
    }
    if (mark.length > bytes.length)
        n += sformat(buf[n .. $], "  (%d bytes)", mark.length).length;
    return ui_row_text(buf[0 .. n]);
}

/// Toggle a bookmark over the selection, or the caret byte.
public void ui_mark_toggle()
{
    if (ui_on_hex() == false)
        return;
    long at  = cast(long) hex_sel_low(focusedView.hex);
    long len = cast(long) hex_sel_high(focusedView.hex) - at + 1;

    bool set = bookmark_toggle(focusedDoc.marks, at, len);
    if (len > 1)
        ui_status(set ? "bookmarked %s, %d byte(s)" : "cleared %s, %d byte(s)",
            ui_offset(at), len);
    else
        ui_status(set ? "bookmark set at %s" : "bookmark cleared at %s", ui_offset(at));
}

/// Name the bookmark at the caret, creating one over the selection if needed.
public void ui_mark_name()
{
    if (ui_on_hex() == false)
        return;
    long at = cast(long) hex_sel_low(focusedView.hex);
    if (bookmark_has(focusedDoc.marks, at) == false)
    {
        long len = cast(long) hex_sel_high(focusedView.hex) - at + 1;
        bookmark_toggle(focusedDoc.marks, at, len);
    }

    ptrdiff_t index = bookmark_find(focusedDoc.marks, at);
    if (index < 0)
    {
        ui_status("nothing to name at %s", ui_offset(at));
        return;
    }

    // The run may start before the caret. Key on its start.
    markPrompt = MarkPrompt(&focusedDoc(), focusedDoc.marks[index].at);
    promptKind = PromptKind.markName;
    omni_prompt(omni, "name this run of bytes", focusedDoc.marks[index].name);
}

/// Naming prompt row: the run being named and the effect of the typed text.
void ui_mark_name_preview(out string label, out string detail)
{
    Document* d = markPrompt.doc;
    ptrdiff_t index = d !is null ? bookmark_find(d.marks, markPrompt.at) : -1;
    if (index < 0)
    {
        label  = "the bookmark is gone";
        detail = "Esc to close";
        return;
    }

    const(Bookmark) mark = d.marks[index];
    char[96] buf = void;
    label = ui_row_text(sformat(buf, "Name %s, %d byte(s)", ui_offset(mark.at, true), mark.length));

    const(char)[] typed = omni_query(omni);
    if (typed.length == 0)
        detail = mark.name.length ? "empty: clear the name" : "type a name, Enter to set";
    else
        detail = ui_row_text(sformat(buf, `set to "%s"`, ui_clip(cast(string) typed, 48)));
}

/// Apply the name. Empty removes the name.
void ui_mark_name_commit(const(char)[] typed)
{
    Document* d = markPrompt.doc;
    if (d is null)
        return;

    string name = ui_mark_name_clean(typed);
    if (bookmark_rename(d.marks, markPrompt.at, name) == false)
    {
        ui_status("the bookmark at %s is gone", ui_offset(markPrompt.at));
        return;
    }
    if (name.length)
        ui_status(`bookmark at %s named "%s"`, ui_offset(markPrompt.at), ui_clip(name, 48));
    else
        ui_status("bookmark at %s unnamed", ui_offset(markPrompt.at));
}

/// Name cleanup: trim, and drop tabs and newlines (names are single-line).
string ui_mark_name_clean(const(char)[] typed)
{
    const(char)[] text = strip(typed);
    if (text.length == 0)
        return null;

    char[] name = new char[text.length];
    foreach (size_t i, char c; text)
        name[i] = c == '\t' || c == '\n' || c == '\r' ? ' ' : c;
    return cast(string) name;
}

/// Jump to the next/previous bookmark (wrapping) and select it.
public void ui_mark_step(int dir)
{
    if (ui_on_hex() == false)
        return;
    ptrdiff_t index = bookmark_step(focusedDoc.marks, cast(long) hex_sel_low(focusedView.hex), dir);
    if (index < 0)
    {
        ui_status("no bookmarks in this document");
        return;
    }
    ui_mark_select(focusedView, index);
}

/// Clear all bookmarks on the focused document.
public void ui_mark_clear()
{
    if (ui_on_hex() == false)
        return;
    ui_status("cleared %u bookmark(s)", focusedDoc.marks.length);
    focusedDoc.marks = null;
}

/// Open dialog for loading a bookmark file into the focused document.
public void ui_marks_load_dialog()
{
    if (ui_on_hex() == false)
        return;
    pendingPick = Pick.marksLoad;
    marksFrom   = &focusedDoc();
    ui_file_dialog(&ui_on_file_picked, false);
}

/// Save dialog for the focused document's bookmarks.
public void ui_marks_save_dialog()
{
    if (ui_on_hex() == false)
        return;
    if (focusedDoc.marks.length == 0)
    {
        ui_status("no bookmarks to save");
        return;
    }
    pendingPick = Pick.marksSave;
    marksFrom   = &focusedDoc();
    ui_file_dialog(&ui_on_file_picked, true);
}

/// Document a bookmark dialog was raised for, or null if its tab closed since.
Document* ui_marks_target()
{
    Document* d = marksFrom;
    marksFrom = null;
    foreach (Document* open; docs)
    {
        if (open is d)
            return d;
    }
    ui_status("the document is gone");
    return null;
}

/// Add the bookmarks in file `path` to the dialog's document. All or nothing.
void ui_marks_load(string path)
{
    Document* d = ui_marks_target();
    if (d is null)
        return;

    // Far past any real list (100000 marks is ~2 MiB). Stops reading a binary.
    enum ulong MARKS_FILE_MAX = 64 * 1024 * 1024;
    string text;
    try
    {
        if (getSize(path) > MARKS_FILE_MAX)
        {
            ui_status("%s is too large for a bookmark file", ui_clip(baseName(path), 40));
            return;
        }
        text = readText(path);
    }
    catch (Exception e)
    {
        logError("bookmarks: cannot read %s: %s", path, e.msg);
        ui_status("cannot read %s: %s", ui_clip(baseName(path), 32), ui_clip(e.msg, 44));
        return;
    }

    Bookmark[] runs;
    size_t line;
    string error = bookmark_parse(text, runs, line);
    if (error)
    {
        logWarning("bookmarks: %s:%u: %s", path, line, error);
        ui_status("%s, line %u: %s", ui_clip(baseName(path), 32), line, error);
        return;
    }

    bookmark_add_all(d.marks, runs);
    ui_status("loaded %u bookmark(s) from %s", runs.length, ui_clip(baseName(path), 40));
}

/// Write the dialog's document bookmarks to `path`, replacing it.
void ui_marks_save(string path)
{
    Document* d = ui_marks_target();
    if (d is null)
        return;

    try write(path, bookmark_format(d.marks));
    catch (Exception e)
    {
        logError("bookmarks: cannot write %s: %s", path, e.msg);
        ui_status("cannot save %s: %s", ui_clip(baseName(path), 32), ui_clip(e.msg, 44));
        return;
    }
    ui_status("saved %u bookmark(s) to %s", d.marks.length, ui_clip(baseName(path), 40));
}

/// Select bookmark `index` in `v`.
void ui_mark_select(ref View v, ptrdiff_t index)
{
    ui_select_range(v, cast(size_t) v.doc.marks[index].at,
        cast(size_t) v.doc.marks[index].length);
}
