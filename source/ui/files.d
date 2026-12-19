/// Opening, saving, reloading and elevating files, and the native dialogs.
module ui.files;

import core.atomic : atomicStore;
import std.algorithm.comparison : min;
import std.algorithm.searching : canFind;
import std.file : rename, exists, remove, isFile;
import std.format : format;
import std.path : baseName, absolutePath, buildNormalizedPath;
import std.stdio : File;
import std.string : indexOfAny;

import bookmarks;
import ddhx.document : DocCaps, FileDocument, IDocument, OFlags;
import ddhx.editor : IDocumentEditor;
import ddhx.editor.base : PieceInfo;
import ddhx.editor.piecev5 : PieceV5DocumentEditor;
import ddlogger;
import disks : DISKS_LISTED, Disk, disks_list, disks_size;
import elevate : Elevated, elevate_denied, elevate_request;
import hexview;
import omnibar;
import recent : recent_add, recent_clear;
import preferences : prefs, WriteMode;
import structure;
import ui;
import ui.host;

package:

/// Path from the async Open dialog, consumed next frame. The callback may run
/// off-thread. The atomic flag orders the buffer write.
__gshared char[4096] pendingPath;
shared bool pendingReady;

/// What the pending path is for. Main thread only.
enum Pick
{
    open,        /// Open in a tab.
    compare,     /// Diff against compareFrom.
    marksLoad,   /// Load bookmarks into marksFrom.
    marksSave,   /// Save the bookmarks of marksFrom.
    projectOpen, /// Open as a project, replacing the workspace.
    projectSave, /// Save the workspace as a project.
    replaceFile, /// Overwrite at the caret of fileWriteTo.
    insertFile,  /// Insert at the caret of fileWriteTo.
    exportRange, /// Write the selection of exportFrom.
    font,        /// Set as the UI font.
    monofont,    /// Set as the hex panel font.
    scriptOpen,  /// Load as the structure script of scriptFor.
}
/// Ditto.
__gshared Pick pendingPick;
/// View "Compare With..." was raised from. Validate before use: the dialog
/// isn't modal.
__gshared View* compareFrom;
/// Ditto for the bookmark dialogs.
__gshared Document* marksFrom;
/// Ditto for Insert File and Replace with File.
__gshared View* fileWriteTo;
/// Ditto for Open Structure Script.
__gshared Document* scriptFor;

/// Ditto for Save As. The callback does no GC work. The write happens on the
/// main thread.
__gshared char[4096] pendingSavePath;
shared bool pendingSaveReady;

/// Editor the Save As was raised for. Tabs may switch while the dialog is
/// open, so save to this, not the front document.
__gshared IDocumentEditor pendingSaveTarget;
/// Runs after the Save As target is written, set by ui_save_then.
__gshared void delegate() pendingSaveThen;

/// Open dialog result, possibly off-thread: no GC. Copies the path and flags
/// it for the next frame.
void ui_on_file_picked(const(char)[] path) nothrow
{
    size_t n;
    while (n < path.length && n + 1 < pendingPath.length)
    {
        pendingPath[n] = path[n];
        ++n;
    }
    pendingPath[n] = 0;
    atomicStore(pendingReady, true);
    ui_wakeup();
}

/// Show a native Open (or Save if `save`) dialog in folder `start`, `picked`
/// gets the path. All file dialogs go through here so scripted runs can answer
/// them.
void ui_file_dialog(PickFn picked, bool save, const(PickFilter)[] filters = null, string start = null)
{
    version (Screenshots)
    {
        if (uiPickAuto.length)
        {
            picked(uiPickAuto);
            return;
        }
    }
    host_pick(picked, save, filters, start);
}

/// Native Open dialog, async: ui_on_file_picked stores the path, the next frame
/// opens it.
public void ui_open_dialog()
{
    pendingPick = Pick.open;
    ui_file_dialog(&ui_on_file_picked, false);
}

/// Open `path` in a tab of the focused pane. Replaces an untouched scratch tab.
/// On failure nothing changes (logged).
///
/// Already-open files are shown, not reopened. `here` forces a view in the
/// focused pane (drops). Always one document, possibly several views.
public bool ui_open(string path, bool here = false)
{
    Document* d = ui_load(path, true);
    if (d is null)
        return false;
    if (ui_show(d, here) == false)
        return false;
    recent_add(d.path);
    return true;
}

/// Ditto, for a loaded document.
bool ui_show(Document* doc, bool here)
{
    // Focused pane, or the drop target.
    Pane* p = focused;

    if (ui_hex_count(doc) > 0)
    {
        // Already in this pane: switch to it.
        foreach (size_t i, View* q; p.views)
        {
            if (q.doc is doc && q.kind == ViewKind.hex)
            {
                ui_select_tab_in(p, i);
                ui_status("%s is already open here", ui_clip(doc.title, 48));
                return true;
            }
        }

        if (here == false)
        {
            ui_focus_document(doc);
            Pane* at = focused;
            ui_status("%s is already open in pane %d",
                ui_clip(doc.title, 40), cast(int)(ui_pane_index(at) + 1));
            return true;
        }
    }

    View* v = p.views[p.current];
    Document* scratch = v.doc;

    if (v.kind == ViewKind.hex && scratchEmpty(*scratch))
    {
        // Reuse the view. The scratch document goes only if this was its last view.
        // New document, so any diff is over.
        diff_unlink(v);
        ui_end_typing(scratch);
        v.doc = doc;
        if (ui_view_count(scratch) == 0)
            ui_drop_document(scratch);
    }
    else
    {
        v = newView(doc);
        p.views ~= v;
        p.current = p.views.length - 1; // @suppress(dscanner.suspicious.length_subtraction)
    }

    wireView(v); // new editor
    v.hex.baseAddress = 0;
    v.hex.active = true;    // caret on the first byte
    v.hex.takeFocus = true; // take keys without a click
    v.hex.cursor = 0;
    v.hex.anchor = 0;
    hex_reset_scroll(v.hex); // first byte visible
    logInfo("opened %s (%s bytes)", doc.path, v.hex.dataSize);
    return true;
}

/// Open document for `path`, or null. Paths are normalized, so relative and
/// absolute forms match.
Document* ui_find_document(string path)
{
    string want = ui_path_key(path);
    if (want.length == 0)
        return null;
    foreach (Document* d; docs)
        if (d.path.length && ui_path_key(d.path) == want)
            return d;
    return null;
}

/// Path comparison key: absolute and normalized. Symlinks and case aren't
/// resolved, since that needs the filesystem and deleted files would differ.
string ui_path_key(string path)
{
    try
        return buildNormalizedPath(absolutePath(path));
    catch (Exception)
        return path;
}

/// Load `path` as a document, or null on failure (logged, status bar, nothing
/// else changes). Already-open files return the existing document: two
/// documents on one file would have separate editors, undo and bookmarks, and
/// the last save would win.
///
/// Separate from ui_open since a diff loads without picking a tab (see
/// ui_compare_with). `elevate`: on a permission error, request an elevated open
/// (delivered later via ui_elevated) and return null.
Document* ui_load(string path, bool elevate = false)
{
    if (Document* open = ui_find_document(path))
        return open;

    try
    {
        // Shared, like ddhx: Windows refuses exclusive opens of held devices.
        return ui_adopt(path, new FileDocument(path, OFlags.read | OFlags.exists | OFlags.share));
    }
    catch (Exception e)
    {
        if (elevate && elevate_denied(e))
        {
            ui_elevate(path, false);
            return null;
        }
        logError("open failed: %s", e.msg);
        // Report it, else a failed open looks like nothing happened. Clipped to fit
        // ui_status.
        ui_status("cannot open %s: %s", ui_clip(baseName(path), 32), ui_clip(e.msg, 44));
        return null;
    }
}

/// New document over `src`, opened at `path`.
Document* ui_adopt(string path, IDocument src)
{
    IDocumentEditor ed = new PieceV5DocumentEditor(true);
    ed.open(src);

    Document* d = newDocument();
    d.editor = ed;
    d.path   = path; // Save target
    d.title  = baseName(path);
    d.restricted = ui_fixed(d) || prefs.writemode == WriteMode.readonly;
    detectStructure(d);
    return d;
}

/// Whether `d` is a disk or device, saved in place (renaming over it would
/// replace the node).
bool ui_fixed(Document* d)
{
    IDocument src = d.editor ? d.editor.document() : null;
    return src && (src.caps() & DocCaps.replace) == 0;
}

/// Untouched scratch buffer (no path, edits or bytes). Open replaces it.
bool scratchEmpty(ref Document d)
{
    return d.path.length == 0 && d.editor && d.editor.edited() == false && d.editor.size() == 0;
}

/// Save to `path` and mark saved. Writes a temp file beside it, then renames
/// atomically. The source handle keeps the old inode, so the editor and undo
/// survive. Returns false (file untouched) on failure.
///
/// Disks and devices write in place to their own path. Another path gets a
/// copy, leaving the edits pending.
bool saveTo(ref Document d, string path)
{
    if (d.editor is null)
        return false;
    ui_end_typing(&d); // undo stops at the save

    bool fixed = ui_fixed(&d);
    if (fixed && path == d.path)
        return saveInPlace(d);

    // Renaming over a device node replaces the node.
    try
    {
        if (exists(path) && isFile(path) == false)
        {
            ui_status("%s is not a regular file", ui_clip(baseName(path), 40));
            return false;
        }
    }
    catch (Exception) {} // let the write report it

    IDocumentEditor editor = d.editor;
    long docsize = editor.size();
    string tmp = path ~ ".vddhx-tmp"; // same directory: atomic rename
    try
    {
        {
            File fout = File(tmp, "wb");
            scope(exit) fout.close();
            ubyte[64 * 1024] buffer = void;
            long pos;
            while (pos < docsize)
            {
                ubyte[] chunk = editor.view(pos, buffer);
                if (chunk.length == 0) // avoid spinning
                    break;
                fout.rawWrite(chunk);
                pos += chunk.length;
            }
            fout.flush();
        }
        rename(tmp, path);
    }
    catch (Exception e)
    {
        try { if (exists(tmp)) remove(tmp); }
        catch (Exception) {} // best effort. Report the original error
        logError("save failed: %s", e.msg);
        return false;
    }

    if (fixed == false)
        editor.markSaved();
    logInfo("saved %s (%s bytes)", path, docsize);
    return true;
}

/// Write `d`'s edits in place through its own handle (the only one with write
/// access after an elevated reopen).
bool saveInPlace(ref Document d)
{
    FileDocument src = cast(FileDocument) d.editor.document();
    if (src is null || src.writable() == false)
    {
        ui_status("%s is read-only; turn off Edit > Read-Only first", ui_clip(d.title, 32));
        return false;
    }

    IDocumentEditor editor = d.editor;
    try
    {
        // Read before preserving: preserving buffers displaced pieces but keeps their
        // positions.
        PieceInfo[] pieces = editor.dirtyPieceInfos(true);
        bool preserved = editor.prepareInplaceSave();
        ubyte[] buf = new ubyte[64 * 1024];
        foreach (ref PieceInfo piece; pieces)
        {
            for (long off; off < piece.size; off += buf.length)
            {
                size_t len = cast(size_t) min(piece.size - off, buf.length);
                long at = piece.logicalPos + off;
                src.writeAt(at, editor.view(at, buf[0 .. len]));
            }
        }
        src.flush();
        if (preserved)
            editor.markSaved();
        else
            editor.open(src); // history referenced overwritten data
    }
    catch (Exception e)
    {
        logError("save failed: %s", e.msg);
        ui_status("cannot save %s: %s", ui_clip(d.title, 32), ui_clip(e.msg, 44));
        return false;
    }
    logInfo("saved %s in place", d.path);
    return true;
}

/// Save As result, possibly off-thread: copies the path for the next frame.
void ui_on_save_picked(const(char)[] path) nothrow
{
    size_t n;
    while (n < path.length && n + 1 < pendingSavePath.length)
    {
        pendingSavePath[n] = path[n];
        ++n;
    }
    pendingSavePath[n] = 0;
    atomicStore(pendingSaveReady, true);
    ui_wakeup();
}

/// Toggle read-only. Enabling just blocks edits. Disabling on a disk without
/// write access reopens it writable first (nothing lost: no edits got through).
public void ui_toggle_readonly()
{
    if (ui_on_hex() == false)
        return;
    Document* doc = &focusedDoc();
    if (doc.restricted == false)
    {
        doc.restricted = true;
        ui_status("%s is read-only", ui_clip(doc.title, 40));
        return;
    }
    if (ui_refuse_busy(doc))
        return;

    // Files save by replacing, so they never need a writable handle.
    FileDocument src = cast(FileDocument) doc.editor.document();
    if (ui_fixed(doc) && src && src.writable() == false)
    {
        FileDocument rw;
        try
            rw = new FileDocument(doc.path, OFlags.readWrite | OFlags.exists | OFlags.share);
        catch (Exception e)
        {
            if (elevate_denied(e))
            {
                ui_elevate(doc.path, true);
                return;
            }
            logError("read-only off: %s", e.msg);
            ui_status("cannot open %s for writing: %s", ui_clip(doc.title, 32), ui_clip(e.msg, 44));
            return;
        }
        ui_swap_source(doc, rw);
    }

    doc.restricted = false;
    ui_status(ui_fixed(doc) ? "%s is editable; Save writes into it directly" : "%s is editable",
        ui_clip(doc.title, 40));
}

/// Request an elevated open of `path`, for a reload of its document if
/// `reload`. Handled in ui_elevated.
void ui_elevate(string path, bool write, bool reload = false)
{
    if (elevate_request(path, write, reload, &ui_wakeup) == false)
    {
        ui_status("a permission prompt is already up");
        return;
    }
    ui_status("asking for permission to %s %s", write ? "write" : "open",
        ui_clip(baseName(path), 40));
}

/// Handle an elevated open: a new tab, write access or a reload for the
/// requesting document. Unwanted handles are closed.
void ui_elevated(ref Elevated answer)
{
    if (answer.error.length)
    {
        logError("elevated open of %s: %s", answer.path, answer.error);
        ui_status("cannot open %s: %s", ui_clip(baseName(answer.path), 32),
            ui_clip(answer.error, 44));
        return;
    }

    OFlags flags = OFlags.exists | (answer.write ? OFlags.readWrite : OFlags.read);
    FileDocument src;
    try
        src = new FileDocument(answer.handle, flags, answer.path);
    catch (Exception e)
    {
        ui_status("cannot open %s: %s", ui_clip(baseName(answer.path), 32), ui_clip(e.msg, 44));
        return;
    }

    Document* d = ui_find_document(answer.path);
    if (answer.reload)
    {
        // Edits made during the prompt weren't confirmed for discarding.
        if (d is null || ui_busy(d) || d.revision != reloadRevision)
        {
            src.close();
            if (d)
                ui_status("%s changed during the prompt; reload again", ui_clip(d.title, 40));
            return;
        }
        ui_reload_with(d, src);
        return;
    }
    if (answer.write)
    {
        // The tab may have closed or been edited during the prompt.
        if (d is null || d.restricted == false || ui_busy(d))
        {
            src.close();
            return;
        }
        ui_swap_source(d, src);
        d.restricted = false;
        ui_status("%s is editable; Save writes into it directly", ui_clip(d.title, 40));
        return;
    }

    if (d) // opened another way meanwhile
    {
        src.close();
        cast(void) ui_show(d, false);
        return;
    }
    try
        d = ui_adopt(answer.path, src);
    catch (Exception e)
    {
        src.close();
        ui_status("cannot open %s: %s", ui_clip(baseName(answer.path), 32), ui_clip(e.msg, 44));
        return;
    }
    cast(void) ui_show(d, false);
    recent_add(d.path);
}

/// Point `d`'s editor at `src`, a new handle to the same bytes.
void ui_swap_source(Document* doc, IDocument src)
{
    ui_end_typing(doc);
    IDocument old = doc.editor.document();
    doc.editor.open(src);
    if (old)
        old.close();
}

/// Full redraw requested by ui_refresh, done in ui_frame.
__gshared bool redrawWanted;

/// Reread the shown bytes through the held handles and redraw everything, like
/// ddhx's refresh (Ctrl+L). Edits and undo stay.
/// NOTE: Misses size changes and files replaced on disk. See ui_reload.
public void ui_refresh()
{
    redrawWanted = true;
    foreach (Document* d; docs)
    {
        if (d.editor is null)
            continue;
        ++d.revision;
        structureEdited(d, 0);
    }
}

/// Document revision when its elevated reload was requested. A mismatch on the
/// answer means it was edited during the prompt.
__gshared uint reloadRevision;

/// Reopen the focused document's file with a new handle, dropping edits and
/// undo after a Save / Don't Save / Cancel prompt. Picks up size changes and
/// replaced files. Keeps the handle's access, asking for permission again if
/// the open is refused.
public void ui_reload()
{
    if (ui_on_hex() == false)
        return;
    Document* doc = &focusedDoc();
    if (doc.editor is null || doc.path.length == 0)
    {
        ui_status("%s has no file to reload", ui_clip(doc.title, 40));
        return;
    }
    if (ui_refuse_busy(doc))
        return;
    ui_confirm_discard(doc, "Reload document", () { ui_reload_now(doc); });
}

/// Reload `doc` without asking, if still open.
void ui_reload_now(Document* doc)
{
    if (canFind(docs, doc) == false)
        return;
    FileDocument old = cast(FileDocument) doc.editor.document();
    bool write = old && old.writable();
    FileDocument src;
    try
        src = new FileDocument(doc.path, (write ? OFlags.readWrite : OFlags.read) | OFlags.exists | OFlags.share);
    catch (Exception e)
    {
        if (elevate_denied(e))
        {
            reloadRevision = doc.revision;
            ui_elevate(doc.path, write, true);
            return;
        }
        logError("reload failed: %s", e.msg);
        ui_status("cannot reload %s: %s", ui_clip(doc.title, 32), ui_clip(e.msg, 44));
        return;
    }
    ui_reload_with(doc, src);
}

/// Point `doc` at `src`, a new handle to its file, dropping edits and undo.
/// Carets and bookmarks are cut to the new size, the structure detected again.
void ui_reload_with(Document* doc, FileDocument src)
{
    ui_swap_source(doc, src);
    ++doc.revision;
    long size = doc.editor.size();
    bookmark_truncate(doc.marks, size);

    size_t total = cast(size_t) size;
    foreach (Pane* p; panes)
        foreach (View* v; p.views)
        {
            if (v.doc !is doc)
                continue;
            v.hex.dataSize = size;
            v.hex.cursor = min(v.hex.cursor, total);
            v.hex.anchor = min(v.hex.anchor, total);
            hex_cancel_nibble(v.hex);
        }

    doc.structure = StructureCache.init;
    doc.structureLen = 0;
    detectStructure(doc);
    redrawWanted = true;
    logInfo("reloaded %s (%s bytes)", doc.path, size);
    ui_status("reloaded %s", ui_clip(doc.title, 48));
}

/// Save the focused document. With a path: write, return success. Without:
/// open Save As and return false (written later).
public bool ui_save()
{
    if (focusedView.kind == ViewKind.script)
        return ui_script_save(&focusedView());
    if (ui_on_hex() == false)
        return false;
    Document doc = focusedDoc();
    if (doc.path.length)
        return saveTo(doc, doc.path);

    ui_save_as();
    return false;
}

/// Save As dialog, async: ui_on_save_picked stores the path, the next frame
/// writes and adopts it.
public void ui_save_as()
{
    if (ui_on_hex() == false)
        return;
    pendingSaveTarget = focusedDoc.editor;
    pendingSaveThen = null;
    ui_file_dialog(&ui_on_save_picked, true);
}

/// Save `doc`, then run `then` once written. Save As first without a path.
void ui_save_then(Document* doc, void delegate() then)
{
    if (doc.path.length)
    {
        if (saveTo(*doc, doc.path))
            then();
        return;
    }
    pendingSaveTarget = doc.editor;
    pendingSaveThen = then;
    ui_file_dialog(&ui_on_save_picked, true);
}

/// Write the Save As target document to `dest` and adopt the path. Found by
/// editor, not tab index, since tabs may move. Dropped if it was closed.
void ui_save_pending(string dest)
{
    foreach (Document* d; docs)
    {
        if (d.editor !is pendingSaveTarget)
            continue;

        // Refuse saving onto a file open in another tab: two documents on one path
        // (separate undo, bookmarks) and its unsaved edits would conflict.
        Document* held = ui_find_document(dest);
        if (held && held !is d)
        {
            ui_status("%s is open in another tab; close it first",
                ui_clip(baseName(dest), 40));
            logWarning("save as: %s is already open as another document", dest);
            return;
        }

        // Disk copies are snapshots. The tab stays on the disk.
        bool saved = saveTo(*d, dest);
        if (saved && ui_fixed(d) == false)
        {
            d.path  = dest;
            d.title = baseName(dest);
            recent_add(dest);
        }
        void delegate() then = pendingSaveThen;
        pendingSaveThen = null;
        if (saved && then)
            then();
        return;
    }
    logWarning("save as: the document was closed before a destination was chosen");
}

/// Prompt buttons, by index.
enum { btnSave, btnDontSave, btnCancel }

version (Screenshots)
{
    /// Scripted answer for unsaved-changes prompts. `ask` (default) shows the
    /// native box.
    public enum ConfirmAuto { ask, discard, keep }

    /// Set by the headless driver.
    public __gshared ConfirmAuto uiConfirmAuto;

    /// Scripted answer for file dialogs, via their callbacks. Empty: native dialog.
    public __gshared string uiPickAuto;
}

/// A Save / Don't Save / Cancel question is open.
__gshared bool asking;

/// Every unsaved document was answered for, the next quit goes through.
__gshared bool quitApproved;

/// Whether `doc` has edits a discard would lose.
bool ui_unsaved(Document* doc)
{
    return doc !is null && doc.editor && doc.editor.edited();
}

/// Resolve unsaved edits in `doc` before discarding (last view closed, reload,
/// quit), then run `proceed`. No edits: at once. Otherwise bring it to front
/// and ask Save / Don't Save / Cancel titled `title`. `proceed` runs on Don't
/// Save or once saved, never on Cancel, a failed save, or while another
/// question is open.
void ui_confirm_discard(Document* doc, string title, void delegate() proceed)
{
    if (ui_unsaved(doc) == false)
    {
        proceed();
        return;
    }
    if (asking)
        return;

    ui_focus_document(doc);

    // Focus still changes, matching a real run, only the question is skipped.
    version (Screenshots)
    {
        if (uiConfirmAuto != ConfirmAuto.ask)
        {
            if (uiConfirmAuto == ConfirmAuto.discard)
                proceed();
            return;
        }
    }

    static immutable string[3] buttons = [ "Save", "Don't Save", "Cancel" ];
    // Name the document, there may be several tabs.
    string message = format("%s has unsaved changes.", doc.title);
    asking = true;
    host_ask(title, message, buttons, btnSave, btnCancel, btnDontSave, (int clicked) {
        asking = false;
        switch (clicked)
        {
        case btnSave:     ui_save_then(doc, proceed); break;
        case btnDontSave: proceed();                  break;
        default:          break; // Cancel, or closed
        }
        redrawWanted = true;
    });
}

/// Resolve unsaved edits before quitting, true to quit now. Called on every
/// quit route. With unsaved documents, asks about each in turn (per document,
/// not tab) and quits through host_quit once all are answered. The first
/// Cancel stops.
public bool ui_may_quit()
{
    if (quitApproved)
        return true;
    if (asking)
        return false;
    ui_quit_ask(0);
    return quitApproved;
}

/// Ask about the unsaved script tabs, then documents, from number `from` on,
/// then approve the quit. Quits through host_quit when an answer came after
/// ui_may_quit returned.
void ui_quit_ask(size_t from, bool later = false)
{
    View*[] scripts = ui_script_views();
    foreach (size_t i; from .. scripts.length + docs.length)
    {
        if (i < scripts.length)
        {
            if (ui_script_unsaved(scripts[i]) == false)
                continue;
            ui_script_confirm(scripts[i], "Quit vddhx", () { ui_quit_ask(i + 1, true); });
            return;
        }
        Document* d = docs[i - scripts.length];
        if (ui_unsaved(d) == false)
            continue;
        ui_confirm_discard(d, "Quit vddhx", () { ui_quit_ask(i + 1, true); });
        return;
    }
    quitApproved = true;
    if (later)
        host_quit();
}

/// Forget the recent files, with a status message.
public void ui_recent_clear()
{
    recent_clear();
    ui_status("recent files cleared");
}

/// Prompt for a disk or a typed path. For devices the native dialog doesn't
/// show.
public void ui_open_device_prompt()
{
    deviceRows = disks_list();
    deviceLabels.length = deviceRows.length;
    deviceDetails.length = deviceRows.length;
    foreach (size_t i, ref const(Disk) disk; deviceRows)
    {
        string name = disk.name.length ? disk.name : baseName(disk.path);
        deviceLabels[i] = disk.part ? "    " ~ name : name;
        deviceDetails[i] = disk.size ? disk.path ~ "  " ~ disks_size(disk.size) : disk.path;
    }
    promptKind = PromptKind.openDevice;
    omni_prompt(omni, DISKS_LISTED ? "pick a disk, or type a path" : "type a path to open");
}

/// Disks found by ui_open_device_prompt, kept while the box is open.
__gshared Disk[] deviceRows;
/// Ditto, row text.
__gshared string[] deviceLabels, deviceDetails;

/// Disk rows, plus the typed text as a path row once it looks like one.
void ui_device_rows(scope void delegate(string, string, int, bool, bool, string) put)
{
    const(char)[] query = omni_query(omni);
    if (query.indexOfAny(`/\:`) >= 0)
        put(ui_row_text(query), "open this path", cast(int) deviceRows.length, false, true, null);
    foreach (size_t i, ref const(Disk) disk; deviceRows)
        put(deviceLabels[i], deviceDetails[i], cast(int) i, false, false, disk.path);
}

/// Open disk row `id`, or the typed path for the row after the last disk.
void ui_device_commit(int id)
{
    if (id >= 0 && id < deviceRows.length)
        cast(void) ui_open(deviceRows[id].path);
    else if (id == deviceRows.length)
        cast(void) ui_open(omni_query(omni).idup);
    focusedView.hex.takeFocus = true;
}
