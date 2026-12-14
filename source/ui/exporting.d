/// Export Selection: the selected bytes to a file, as ddhx's `export-range`.
module ui.exporting;

import std.file : exists, isFile, remove, rename;
import std.path : baseName;
import std.stdio : File;

import ddlogger;
import search;
import ui;

package:

/// View Export Selection was raised from. Validate before use: the dialog
/// isn't modal.
__gshared View* exportFrom;

/// Save dialog for Export Selection, over a selection of two bytes or more.
public void ui_export_dialog()
{
    if (ui_on_hex() == false)
        return;
    View* v = &focusedView();
    size_t low, high;
    if (export_selection(*v, low, high) == false || ui_refuse_busy(v.doc))
        return;
    pendingPick = Pick.exportRange;
    exportFrom = v;
    ui_file_dialog(&ui_on_file_picked, true);
}

/// Write the selection of exportFrom to `path` on a background job, the tab
/// locked until done.
void ui_export(string path)
{
    View* v = exportFrom;
    exportFrom = null;
    if (v is null || ui_view_pane(v) is null)
    {
        logWarning("export: the tab was closed before a destination was chosen");
        return;
    }
    size_t low, high;
    if (export_selection(*v, low, high) == false || ui_refuse_busy(v.doc))
        return;

    // Replacing a file open in a tab would change it under that tab.
    string name = ui_clip(baseName(path), 40);
    if (ui_find_document(path))
    {
        ui_status("export: %s is open in a tab; close it first", name);
        return;
    }
    // Renaming over a device node replaces the node.
    try
    {
        if (exists(path) && isFile(path) == false)
        {
            ui_status("export: %s is not a regular file", name);
            return;
        }
    }
    catch (Exception) {} // let the write report it

    long at = low;
    long length = cast(long)(high - low + 1);
    long written;
    ui_job(v, (ref SearchContext ctx) {
        written = export_range(path, at, length, ctx);
    }, (View*) {
        logInfo("exported %d bytes at %#x to %s", written, at, path);
        ui_status("exported %d bytes to %s", written, name);
    }, null, JobKind.export_);
}

/// Write `length` bytes from `at` to `path`, through a temp file beside it so
/// a cancel or failure leaves `path` untouched. Returns bytes written, or -1
/// if canceled.
long export_range(string path, long at, long length, ref SearchContext ctx)
{
    string tmp = path ~ ".vddhx-tmp"; // same directory: atomic rename
    scope(failure)
    {
        try { if (exists(tmp)) remove(tmp); }
        catch (Exception) {} // best effort, the original error goes up
    }

    long written;
    bool done;
    {
        File fout = File(tmp, "wb");
        scope(exit) fout.close();
        done = search_read(at, at + length, (const(ubyte)[] bytes) {
            fout.rawWrite(bytes);
            written += cast(long) bytes.length;
        }, ctx);
        fout.flush();
    }
    if (done == false)
    {
        remove(tmp);
        return -1;
    }
    rename(tmp, path);
    return written;
}

private:

/// Selection of `v` into `low` and `high`, or false (said) under two bytes.
bool export_selection(ref View v, out size_t low, out size_t high)
{
    if (ui_selection(v, low, high) && high > low)
        return true;
    ui_status("export: select the bytes to export first");
    return false;
}

unittest
{
    import std.file : deleteme, read;
    import ddhx.editor.dummy : DummyDocumentEditor;

    string path = deleteme ~ ".export";
    scope(exit)
    {
        if (exists(path))
            remove(path);
    }
    SearchContext* ctx = search_context(new DummyDocumentEditor(cast(immutable(ubyte)[]) "xabcx"));
    assert(export_range(path, 1, 3, *ctx) == 3);
    assert(cast(const(ubyte)[]) read(path) == cast(const(ubyte)[]) "abc");

    // Past the end: stops there.
    assert(export_range(path, 3, 10, *ctx) == 2);
    assert(cast(const(ubyte)[]) read(path) == cast(const(ubyte)[]) "cx");

    // Canceled: the earlier export stays, no temp left.
    shared bool stop = true;
    ctx.cancel = &stop;
    assert(export_range(path, 0, 5, *ctx) == -1);
    assert(cast(const(ubyte)[]) read(path) == cast(const(ubyte)[]) "cx");
    assert(exists(path ~ ".vddhx-tmp") == false);
}
