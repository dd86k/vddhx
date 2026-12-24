/// Workspace model: documents, views, panes, tabs, and the status message.
module ui.view;

import std.algorithm.comparison : min;
import std.algorithm.searching : countUntil;
import std.format : format, formattedWrite;
import std.system : Endian;

import bookmarks;
import ddhx.charset : Charset, ASCII;
import ddhx.document : IDocument;
import ddhx.editor : IDocumentEditor;
import ddhx.editor.piecev5 : PieceV5DocumentEditor;
import hashes;
import hexview;
import omnibar;
import preferences : prefs, WriteMode;
import statusline : StatusState, status_line;
import structure;
import ui;
import ui.host;
import worker : BackgroundWorker, worker_wake;

// NOTE: Use ref locals once DMD 2.111 is the minimum. Until then, pointers.

package:

/// An open document: the editor and the file path. Viewing state lives in
/// View, so a document can be open in several panes.
///
/// Per-document state (marks, structure, endian, charset) belongs to the bytes,
/// so it's shared by every view of the file.
struct Document
{
    /// Owns the bytes and undo history. Panels only read through it.
    IDocumentEditor editor;

    /// Bumped on every byte change, for view caches. See HexView.revision.
    uint revision;

    /// Empty for a scratch buffer. Set on Open and first Save As. Save writes here.
    string path;

    /// Tab text: base name, or "untitled".
    string title;

    /// Refuse edits until ui_toggle_readonly. Disks and devices open this way
    /// since writes go straight to the device.
    bool restricted;

    /// Bookmarks, sorted. Shifted by edits, undo and redo (ui_doc_shift).
    Bookmark[] marks;

    /// Structure overlay, bound by detectStructure if the format is known.
    /// Otherwise unbound and bytes are colored by class.
    StructureCache structure;

    /// Structure parser read-ahead. Length is capacity.
    ubyte[] structureBuf;
    /// Document offset of structureBuf[0].
    long structureStart;
    /// Valid bytes in structureBuf.
    size_t structureLen;
    /// Revision at fill. A mismatch forces a reread.
    uint structureRev;

    /// Byte order for the inspector and find scalars (`u16:`, `f32:`, `utf16:`).
    /// A structure field with its own order overrides it at the caret.
    Endian endian = Endian.littleEndian;

    /// Background find/skip/hash. Null until first used. Edits are refused while it
    /// runs, since matches would shift.
    BackgroundWorker job;
    /// View that started the job. Locked until done.
    View* jobView;
    /// Other document the job reads (a diff's peer), or null. Edits to it are
    /// refused too.
    Document* jobPeer;
    /// What the job does, for its messages.
    JobKind jobKind;

    /// View whose typing run holds the editor's open edit group, or null.
    /// See hexGroup.
    View* typing;

    /// Text lane charset. Find patterns specify their own encoding.
    immutable(Charset)* charset = &ASCII;

    /// Hex view last focused, which the inspector and structure tabs go with.
    /// May be closed, see ui_side_source.
    View* sideFrom;

    /// Hash results, oldest first. Shown by the hashes tab, kept after it closes.
    HashResult[] hashes;
}

/// What a view shows. Non-hex views still carry a document, so tabs, panes
/// and the switcher treat every view alike.
enum ViewKind
{
    hex,        /// Hex panel over the document bytes.
    settings,   /// Settings page, over an empty read-only placeholder document.
    hashes,     /// Hash results of the document, see ui.hashes.
    inspector,  /// Values at the caret of a hex view of the document, see ui.inspector.
    fields,     /// Structure of the document as a tree, see ui.fieldtree.
    script,     /// Structure script shown on the document, see ui.script.
}

/// A view onto a document: caret, selection, scroll, entry mode. Separate from
/// Document so one file can be open in several panes. Created by splitting.
struct View
{
    /// Never null while in a pane.
    Document* doc;

    /// What the tab shows. Commands on bytes check ui_on_hex.
    ViewKind kind;

    /// Caret active from the start so a blank panel accepts typing.
    HexView hex = { active: true };

    /// Comparison this view is in, or null. See diff_peer.
    Diff* diff;

    /// Read-ahead of the peer's bytes for the color hook (asked in offset order).
    /// Dropped each frame in ui_pane instead of invalidated: the peer can change
    /// in ways that don't pass through here.
    ubyte[] peerBuf;
    /// Document offset of peerBuf[0].
    size_t peerStart;
    /// Valid bytes. 0 means empty.
    size_t peerLen;

    /// Peer size, read once a frame. Bytes past it are additions.
    long peerSize;

    /// Scroll position at last draw, to detect user scrolling. Only the side that
    /// moved drives the other, see ui_sync_diffs.
    long topSeen;

    /// Breadcrumb buffer, passed to the panel as a slice. Must outlive the frame.
    char[128] crumbs = void;

    /// Position was set by the peer, not the user. Distinguishes a clamped
    /// follow (shorter file at its end) from a user scroll, else the panes fight.
    bool topForced;

    /// Caret and anchor at last sync, to detect caret moves on the compared side.
    size_t cursorSeen, anchorSeen;
}

/// A tab strip over a hex panel, a dock stack on screen.
struct Pane
{
    /// Tabbed views, in strip order. Never empty while in `panes`.
    View*[] views;

    /// Index of the visible view.
    size_t current;

    /// Pane this one split off, for the dock to place it beside, null once
    /// placed.
    Pane* splitFrom;
    /// Ditto, below it, else to its right.
    bool splitDown;
}

/// All documents, and all panes in reading order. The dock holds the geometry.
///
/// Held by pointer: panel callbacks keep Document*/View* across frames, and
/// panes are referenced by pointer so splits and closes can't redirect them.
/// Never empty: startup opens a scratch buffer, closing the last tab leaves a
/// fresh one, and an emptied pane closes unless it's the only one.
__gshared Document*[] docs;
/// Ditto.
__gshared Pane*[] panes;

/// Pane with keyboard focus. Actions apply to its front tab. Always valid after
/// ui_init.
__gshared Pane* focused;

/// Minimum pane width when dragging: offsets and a few bytes stay legible.
enum int PANE_MIN = 180;

/// Minimum pane height when dragging: tab strip and a row or two.
enum int PANE_MIN_H = 120;

/// Scratch buffer counter: "untitled", "untitled 2" and so on.
__gshared uint untitled;

/// Focused pane, its front view, and that view's document.
ref Pane focusedPane()
{
    return *focused;
}
/// Ditto.
ref View focusedView()
{
    return *focused.views[focused.current];
}
/// Ditto.
ref Document focusedDoc()
{
    return *focusedView().doc;
}

/// Total panes.
size_t ui_pane_count()
{
    return panes.length;
}

/// `n`th pane in reading order, or null. Used by Ctrl+1..9 and next/previous
/// pane.
Pane* ui_pane_nth(size_t n)
{
    return n < panes.length ? panes[n] : null;
}

/// Ditto, reversed: `p`'s index, or -1.
ptrdiff_t ui_pane_index(const(Pane)* p)
{
    return panes.countUntil(p);
}

/// Status message, replacing the readout until the next key or click (empty
/// find, bookmark set, copied value). Covers the readout instead of sharing
/// the row, since windows are often narrow.
__gshared char[96] statusText;
/// Ditto.
__gshared size_t statusLen;

/// Ditto. Fixed buffer. Long messages are truncated.
public void ui_status(Args...)(string fmt, Args args)
{
    // NOTE: sformat throws if the message doesn't fit ("comparing %s with %s"
    //       tripped it).
    static struct Sink
    {
        void put(scope const(char)[] s)
        {
            size_t room = statusText.length - statusLen;
            size_t n = min(s.length, room);
            statusText[statusLen .. statusLen + n] = s[0 .. n];
            statusLen += n;
        }
    }
    statusLen = 0;
    Sink sink;
    try
        formattedWrite(sink, fmt, args);
    catch (Exception e)
        statusLen = 0;
}

/// Clear the message. Called by the event loop on every key/button press,
/// before dispatch, so a key can still post its own message.
public void ui_status_dismiss()
{
    statusLen = 0;
}

/// Open the first tab, an empty editable scratch buffer. After host_init.
public void ui_init()
{
    worker_wake = &ui_wakeup;
    ui_new_tab();
}

/// Open a new scratch document (empty, in-memory, editable) in a new tab.
public void ui_new_tab()
{
    ++untitled;

    Document* d = newDocument();
    d.editor = new PieceV5DocumentEditor(true); // in-memory, empty
    d.title  = untitled == 1 ? "untitled" : format("untitled %u", untitled);

    View* v = newView(d);
    wireView(v);

    // First tab: no pane exists yet.
    if (panes.length == 0)
    {
        panes ~= newPane();
        focused = panes[0];
    }

    Pane* p = focused;
    p.views ~= v;
    p.current = p.views.length - 1; // @suppress(dscanner.suspicious.length_subtraction)
    v.hex.takeFocus = true; // take typing without a click
}

/// New document from the saved defaults, added to `docs`.
Document* newDocument()
{
    Document* d = new Document;
    d.charset = prefs.charset;
    d.endian  = prefs.endian;
    docs ~= d;
    return d;
}

/// New view of `d`. Splits copy instead, see ui_split_view.
View* newView(Document* d)
{
    View* v = new View;
    v.doc = d;
    v.hex.autoColumns = prefs.columns == 0;
    if (prefs.columns)
        v.hex.columns = prefs.columns;
    v.hex.insertMode = prefs.writemode == WriteMode.insert;
    v.hex.offsetBase = prefs.address;
    return v;
}

/// Empty pane. Fill `views` before the next frame.
Pane* newPane()
{
    Pane* p = new Pane;
    return p;
}

/// Bring tab `index` of the focused pane to front. Out of range is ignored
/// (stale index after a close).
public void ui_select_tab(size_t index)
{
    ui_select_tab_in(focused, index);
}

/// Ditto in `p`, which also gets focus.
void ui_select_tab_in(Pane* p, size_t index)
{
    if (p is null || index >= p.views.length)
        return;
    focused = p;
    p.current = index;
    p.views[index].hex.takeFocus = true; // typing follows the tab
}

/// Step `delta` tabs, wrapping.
public void ui_cycle_tab(int delta)
{
    Pane* p = focused;
    if (p.views.length <= 1)
        return;

    long count = cast(long) p.views.length;
    long at = (cast(long) p.current + delta) % count;
    if (at < 0)
        at += count;
    ui_select_tab(cast(size_t) at);
}

/// Close tab `index`, prompting for unsaved edits first (cancel keeps it).
/// Closes the view. The document closes only with its last view.
public void ui_close_tab(size_t index)
{
    ui_close_tab_in(focused, index);
}

/// Ditto in `p`. By pointer: the prompt or Save As may change focus.
void ui_close_tab_in(Pane* p, size_t index)
{
    if (p is null || index >= p.views.length)
        return;

    View* v = p.views[index];
    void close()
    {
        if (ui_view_count(v.doc) <= 1)
            ui_confirm_discard(v.doc, "Close document", () { ui_close_view(v); });
        else
            ui_close_view(v);
    }
    if (v.kind == ViewKind.script)
        ui_script_confirm(v, "Close script", &close);
    else
        close();
}

/// Close view `v` without asking, if still open.
void ui_close_view(View* v)
{
    Pane* p = ui_view_pane(v);
    if (p is null)
        return;
    size_t index = countUntil(p.views, v);
    Document* d = v.doc;
    bool last = ui_view_count(d) <= 1;

    // End any diff. After the prompt, which may cancel.
    diff_unlink(p.views[index]);

    // No view left for the job. The document may live on elsewhere.
    if (d.jobView is p.views[index])
    {
        d.job.abandon();
        d.jobView = null;
        d.jobPeer = null;
    }

    if (v.kind == ViewKind.script && last == false)
        ui_script_closing(v);

    // The only route where a view leaves to nowhere.
    cast(void) ui_take_view(p, index);
    if (last)
        ui_drop_document(d);

    if (p.views.length == 0)
    {
        // Close the emptied pane, unless it's the last.
        if (ui_pane_count() > 1)
        {
            ui_drop_pane(p);
            return;
        }

        // Last pane emptied: open a scratch buffer. Closing a tab isn't quitting
        // (that's ui_may_quit).
        ui_new_tab();
        return;
    }

    p.views[p.current].hex.takeFocus = true;
}

/// Views of `d` across all panes.
size_t ui_view_count(const(Document)* d)
{
    size_t n;
    foreach (Pane* p; panes)
        foreach (View* v; p.views)
            if (v.doc is d)
                ++n;
    return n;
}

/// Ditto, hex views only.
size_t ui_hex_count(const(Document)* d)
{
    size_t n;
    foreach (Pane* p; panes)
        foreach (View* v; p.views)
            if (v.doc is d && v.kind == ViewKind.hex)
                ++n;
    return n;
}

/// Tab text of `v`: the document title, after what a non-hex view shows of it.
/// A script tab names its structure, plus the document when another script tab shares the name.
public string ui_view_title(const(View)* v)
{
    final switch (v.kind)
    {
    case ViewKind.hex:
    case ViewKind.settings:
        return v.doc.title;
    case ViewKind.hashes:
        return "Hashes: " ~ v.doc.title;
    case ViewKind.inspector:
        return "Inspector: " ~ v.doc.title;
    case ViewKind.fields:
        return "Structure: " ~ v.doc.title;
    case ViewKind.script:
        string name = ui_script_name(v);
        foreach (const(View)* o; ui_script_views())
            if (o !is v && ui_script_name(o) == name)
                return format("Script: %s (%s)", name, v.doc.title);
        return "Script: " ~ name;
    }
}

/// Close `d`'s editor and remove it. Only when no view shows it.
void ui_drop_document(Document* d)
{
    if (d.job)
        d.job.abandon(); // before the editor goes
    foreach (Document* other; docs)
    {
        if (other.jobPeer !is d || other is d)
            continue;
        other.job.abandon(); // reads this editor too
        other.jobView = null;
        other.jobPeer = null;
    }
    if (d.editor)
    {
        ui_end_typing(d);
        hex_map_release(cast(void*) d.editor); // minimap readers, before the editor goes
        IDocument[] held = (cast(PieceV5DocumentEditor) d.editor).documents();
        d.editor.close();
        foreach (IDocument doc; held)
            doc.close();
        d.editor = null;
    }
    foreach (size_t i, Document* other; docs)
    {
        if (other !is d)
            continue;
        docs = docs[0 .. i] ~ docs[i + 1 .. $];
        return;
    }
}

/// Bring a view of `d` to front, so a prompt matches the screen, a hex view
/// if any. No-op if none.
void ui_focus_document(const(Document)* d)
{
    foreach (bool anyKind; [false, true])
    {
        foreach (Pane* p; panes)
        {
            foreach (size_t j, View* v; p.views)
            {
                if (v.doc is d && (anyKind || v.kind == ViewKind.hex))
                {
                    ui_select_tab_in(p, j);
                    return;
                }
            }
        }
    }
}

/// Remove `p`, focusing the pane before it, or after if it is first. Close its
/// views first (ui_close_tab_in does).
void ui_drop_pane(Pane* p)
{
    ptrdiff_t at = ui_pane_index(p);
    if (at < 0 || panes.length <= 1)
        return;
    Pane* heir = panes[at > 0 ? at - 1 : at + 1];
    panes = panes[0 .. at] ~ panes[at + 1 .. $];

    if (focused is p)
    {
        focused = heir;
        focused.views[focused.current].hex.takeFocus = true;
    }
}

/// New view of the focused document at the same position, for a split. Same
/// editor, undo and bookmarks. Caret and scroll diverge after.
View* ui_split_view()
{
    View* src = focusedPane.views[focusedPane.current];

    View* v = new View;
    v.doc = src.doc;
    v.hex = hex_split(src.hex); // own scratch, same position
    wireView(v); // own hooks
    v.hex.takeFocus = true;
    return v;
}

/// Split the focused pane: a new pane to its right, focused.
public void ui_split()
{
    if (ui_on_hex() == false)
        return;
    ui_split_pane(ui_split_view());
}

/// Ditto, opening on `v` (same document for a split, the other file for a
/// diff).
void ui_split_pane(View* v)
{
    ptrdiff_t at = ui_pane_index(focused);
    if (at < 0)
        return;

    Pane* p = newPane();
    p.views ~= v;
    p.splitFrom = focused; // next in reading order, the dock puts it beside
    panes = panes[0 .. at + 1] ~ p ~ panes[at + 1 .. $];
    focused = p;
}

/// Split the focused pane vertically: a new pane below, focused.
public void ui_split_down()
{
    if (ui_on_hex() == false)
        return;
    ptrdiff_t at = ui_pane_index(focused);
    if (at < 0)
        return;

    Pane* p = newPane();
    p.views ~= ui_split_view();
    panes = panes[0 .. at + 1] ~ p ~ panes[at + 1 .. $];
    p.splitFrom = focused;
    p.splitDown = true;
    focused = p;
}

/// Close the focused pane tab by tab, with unsaved prompts. A cancel stops.
/// The last pane can't be closed.
public void ui_close_pane()
{
    if (ui_pane_count() <= 1)
    {
        ui_status("the last pane cannot be closed");
        return;
    }

    Pane* p = focused;
    for (;;)
    {
        // Re-locate each round: closing the last tab removes the pane.
        if (ui_pane_index(p) < 0)
            return; // gone, done

        size_t before = p.views.length;
        ui_close_tab_in(p, p.current);
        if (p.views.length == before) // canceled
            return;
    }
}

/// Focus pane `index` (ui_pane_nth order). Out of range is ignored.
public void ui_focus_pane(size_t index)
{
    Pane* p = ui_pane_nth(index);
    if (p is null)
        return;
    focused = p;
    p.views[p.current].hex.takeFocus = true;
}

/// Step `delta` panes, wrapping.
public void ui_cycle_pane(int delta)
{
    long count = cast(long) ui_pane_count();
    if (count <= 1)
        return;

    long at = (ui_pane_index(focused) + delta) % count;
    if (at < 0)
        at += count;
    ui_focus_pane(cast(size_t) at);
}

/// Close the visible tab (Ctrl+W, File > Close Tab).
public void ui_close_current_tab()
{
    ui_close_tab(focusedPane.current);
}

/// Close every tab of the focused pane but the visible one.
public void ui_close_other_tabs()
{
    ui_close_others(focusedPane.views[focusedPane.current]);
}

/// Close every tab in the pane of `keep` but `keep`, asking about unsaved
/// edits in turn, then show it. The first Cancel stops.
void ui_close_others(View* keep)
{
    for (;;)
    {
        Pane* p = ui_view_pane(keep);
        if (p is null)
            return;
        View* other;
        foreach (View* v; p.views)
        {
            if (v !is keep)
            {
                other = v;
                break;
            }
        }
        if (other is null)
        {
            ui_select_tab_in(p, countUntil(p.views, keep));
            return;
        }
        if (other.kind == ViewKind.script && ui_script_unsaved(other))
        {
            ui_script_confirm(other, "Close script", () {
                ui_script_discard(other);
                ui_close_others(keep);
            });
            return;
        }
        if (ui_view_count(other.doc) <= 1 && ui_unsaved(other.doc))
        {
            ui_confirm_discard(other.doc, "Close document", () {
                ui_close_view(other);
                ui_close_others(keep);
            });
            return;
        }
        ui_close_view(other);
    }
}

/// Last title sent to SDL, to skip unchanged updates.
__gshared char[512] titleShown;
__gshared size_t titleShownLen;

/// Update the window title (document name, unsaved marker). Called per frame.
/// Composed on the stack and compared, so unchanged titles skip SDL.
void ui_window_title()
{
    char[512] buf = void;
    Document* doc = &focusedDoc();
    char[] text = ui_title_text(buf, doc.title, doc.editor && doc.editor.edited());
    if (text.length == titleShownLen && text == titleShown[0 .. titleShownLen])
        return;

    titleShown[0 .. text.length] = text;
    titleShownLen = text.length;
    host_title(text);
}

/// `s` truncated to `max` bytes on a UTF-8 boundary.
string ui_clip(string s, size_t max)
{
    if (s.length <= max)
        return s;

    size_t cut = max;
    while (cut > 0 && (s[cut] & 0xc0) == 0x80) // mid-character
        --cut;
    return s[0 .. cut];
}

unittest
{
    assert(ui_clip("short", 32) == "short");
    assert(ui_clip("exactly8", 8) == "exactly8");
    assert(ui_clip("truncate me", 8) == "truncate");

    // Cut inside "é" drops it.
    assert(ui_clip("abécd", 3) == "ab");
    assert(ui_clip("abécd", 4) == "abé");
    assert(ui_clip("é", 1) == "");
}

/// Small numbers as strings, from a table (called per frame, no allocation).
/// "-" past the table.
string ui_ordinal(ptrdiff_t n)
{
    static immutable string[64] NUMBERS = ()
    {
        string[64] t;
        foreach (int i; 0 .. 64)
            t[i] = format("%d", i);
        return t;
    }();

    return n >= 0 && n < NUMBERS.length ? NUMBERS[n] : "-";
}

unittest
{
    assert(ui_ordinal(1) == "1");
    assert(ui_ordinal(12) == "12");
    assert(ui_ordinal(63) == "63");
    assert(ui_ordinal(64) == "-");
    assert(ui_ordinal(-1) == "-");
}

/// "name * - vddhx" into `buf` (must fit the fixed parts). Long names are cut.
char[] ui_title_text(char[] buf, string name, bool dirty)
{
    enum string DIRTY  = " *";
    enum string SUFFIX = " - vddhx";
    assert(buf.length > DIRTY.length + SUFFIX.length);

    name = ui_clip(name, buf.length - DIRTY.length - SUFFIX.length);

    size_t n = name.length;
    buf[0 .. n] = name;
    if (dirty)
    {
        buf[n .. n + DIRTY.length] = DIRTY;
        n += DIRTY.length;
    }
    buf[n .. n + SUFFIX.length] = SUFFIX;
    return buf[0 .. n + SUFFIX.length];
}

unittest
{
    char[32] buf = void;
    assert(ui_title_text(buf, "mid.bin", false) == "mid.bin - vddhx");
    assert(ui_title_text(buf, "mid.bin", true)  == "mid.bin * - vddhx");
    assert(ui_title_text(buf, "", false)        == " - vddhx");

    // 32-byte buffer, 10 fixed: names cut to 22.
    assert(ui_title_text(buf, "123456789012345678901234", false) ==
        "1234567890123456789012 - vddhx");
    // Exactly 22 with "é" last: no cut.
    assert(ui_title_text(buf, "12345678901234567890é", false) ==
        "12345678901234567890é - vddhx");
    // One over, cut inside "é": dropped.
    assert(ui_title_text(buf, "123456789012345678901é", false) ==
        "123456789012345678901 - vddhx");
}

/// Wake the event loop for a frame. For changes made outside events (dialog
/// callbacks on SDL's thread). Thread-safe.
void ui_wakeup() nothrow
{
    host_wake();
}

/// Pane holding `v`, or null (closed while a dialog was open). Validates a
/// View* kept across frames.
Pane* ui_view_pane(const(View)* v)
{
    foreach (Pane* p; panes)
        foreach (View* q; p.views)
            if (q is v)
                return p;
    return null;
}

/// Show the settings tab, in the focused pane unless already open.
public void ui_settings_open()
{
    foreach (Pane* q; panes)
    {
        foreach (size_t i, View* v; q.views)
        {
            if (v.kind == ViewKind.settings)
            {
                ui_select_tab_in(q, i);
                return;
            }
        }
    }

    Document* d = newDocument();
    d.editor = new PieceV5DocumentEditor(true);
    d.title  = "Settings";
    d.restricted = true;

    View* v = newView(d);
    v.kind = ViewKind.settings;
    Pane* p = focused;
    p.views ~= v;
    p.current = p.views.length - 1; // @suppress(dscanner.suspicious.length_subtraction)
}

/// Whether the focused tab is a hex view, which byte commands need.
public bool ui_on_hex()
{
    return focusedView.kind == ViewKind.hex;
}

/// Hex view of `d`, or null. Prefers one shown, else brings one to front in
/// its pane if `front`.
View* ui_hex_of(Document* d, bool front)
{
    foreach (Pane* p; panes)
        if (p.views.length && p.views[p.current].doc is d && p.views[p.current].kind == ViewKind.hex)
            return p.views[p.current];
    foreach (Pane* p; panes)
    {
        foreach (size_t i, View* v; p.views)
        {
            if (v.doc is d && v.kind == ViewKind.hex)
            {
                if (front)
                    ui_select_tab_in(p, i);
                return v;
            }
        }
    }
    return null;
}

// Byte commands run from a script or hashes tab act on a hex view of the same
// file: focus moves to it while the command or its omnibar mode runs, then
// goes back. The keyboard stays in that tab unless the hex view covers it.

/// Tab focus was taken from for a byte command, null if none.
__gshared View* byteFrom;
/// Hex view focus went to, see byteFrom.
__gshared View* byteTo;
/// Whether the last frame's omnibar mode wanted bytes, so a missing hex view
/// is reported once.
__gshared bool byteWanted;

/// Pane holding `v` with its tab index, or null.
Pane* ui_pane_of(const(View)* v, out size_t index)
{
    foreach (Pane* p; panes)
    {
        foreach (size_t i, View* w; p.views)
        {
            if (w is v)
            {
                index = i;
                return p;
            }
        }
    }
    return null;
}

/// Focus a hex view of the focused tab's file, for a byte command run off a
/// script or hashes tab. False when there's no hex view to act on.
bool ui_bytes_focus()
{
    View* from = &focusedView();
    if (from.kind == ViewKind.hex)
        return true;
    if (from.kind == ViewKind.settings)
        return false;
    View* to = ui_hex_of(from.doc, false);
    size_t index;
    Pane* p = to ? ui_pane_of(to, index) : null;
    if (p is null)
    {
        ui_status("no hex view of %s", ui_clip(from.doc.title, 40));
        return false;
    }
    // Not ui_select_tab_in: the omnibar or the script editor keeps the keyboard.
    focused = p;
    p.current = index;
    byteFrom = from;
    byteTo = to;
    return true;
}

/// Give focus back to the tab ui_bytes_focus took it from, unless something
/// else took it since or the hex view now covers that tab.
void ui_bytes_return()
{
    View* from = byteFrom, to = byteTo;
    byteFrom = byteTo = null;
    if (from is null || &focusedView() !is to)
        return;
    size_t index;
    Pane* p = ui_pane_of(from, index);
    if (p is null || p.current != index)
        return; // its tab is gone or covered, the bytes keep focus
    focused = p;
    // An open omnibar keeps the keyboard, its close hands it to the focused tab.
    if (to.hex.takeFocus && ui_omni_active() == false)
    {
        to.hex.takeFocus = false;
        from.hex.takeFocus = true;
    }
}

/// Keep focus on the bytes while the omnibar is in a mode acting on them,
/// and return it after. Once per frame, before the omnibar rows.
void ui_bytes_sync()
{
    bool want = ui_omni_bytes();
    if (want && byteFrom is null && byteWanted == false)
        cast(void) ui_bytes_focus();
    else if (want == false && byteFrom)
        ui_bytes_return();
    byteWanted = want;
}

/// Byte order a structure field gives offset `at` of `d` in `endian`, false
/// if none does.
bool ui_field_endian(Document* d, long at, out Endian endian)
{
    StructureOrder order = structure_order(d.structure, at);
    endian = structure_endian(order);
    return order != StructureOrder.none;
}

/// Byte order in force at offset `at` of `d`: the field's, else the document's.
Endian ui_endian_at(Document* d, long at)
{
    Endian field;
    return ui_field_endian(d, at, field) ? field : d.endian;
}

/// Status bar text into `buf`: the status message if any (`message` set),
/// else the caret readout, empty on non-hex tabs.
public const(char)[] ui_status_line(char[] buf, out bool message)
{
    if (statusLen)
    {
        message = true;
        return statusText[0 .. statusLen];
    }
    if (ui_on_hex() == false) // no caret
        return null;

    HexView* h = &focusedView.hex;
    StatusState s;
    s.editor = focusedDoc.editor;
    s.path = focusedDoc.path;
    s.cursor = h.cursor;
    // An empty document has no selection, only the caret.
    s.selLow = hex_total(*h) ? hex_sel_low(*h) : h.cursor;
    s.selHigh = hex_total(*h) ? hex_sel_high(*h) : h.cursor;
    s.base = h.offsetBase;
    s.insert = h.insertMode;
    s.readonly = focusedDoc.restricted;
    s.endian = focusedDoc.endian;
    s.inField = ui_field_endian(&focusedDoc(), s.selLow, s.field);
    s.charset = focusedDoc.charset;
    s.marks = focusedDoc.marks;
    return status_line(buf, s, prefs.statusFormat, prefs.statusSelection);
}

/// Move view `index` from `src` to the end of `dst` and show it (drag between
/// panes). Caret, scroll and document come along. An emptied `src` closes. `dst`
/// takes focus. Null `dst` (splitter, status bar) does nothing.
void ui_move_view(Pane* src, size_t index, Pane* dst)
{
    if (src is null || dst is null || src is dst || index >= src.views.length)
        return;

    View* v = ui_take_view(src, index);

    dst.views ~= v;
    dst.current = dst.views.length - 1; // @suppress(dscanner.suspicious.length_subtraction)
    v.hex.takeFocus = true;

    // Close an emptied source. Panes are pointers, so `dst` is unaffected.
    if (src.views.length == 0 && ui_pane_count() > 1)
        ui_drop_pane(src);

    focused = dst;
}

/// Remove view `index` from `p`, keeping the front tab nearest its old
/// position. May leave `p` empty. The caller handles it.
View* ui_take_view(Pane* p, size_t index)
{
    View* v = p.views[index];
    p.views = p.views[0 .. index] ~ p.views[index + 1 .. $];
    if (index < p.current)
        --p.current;
    if (p.views.length && p.current >= p.views.length)
        p.current = p.views.length - 1; // @suppress(dscanner.suspicious.length_subtraction)
    return v;
}

version (Screenshots)
{
    /// State read back by the key checks (ui.keys).
    public struct Probe
    {
        bool omni;
        OmniMode mode;
        string query;
        size_t panes, pane, tabs, tab, docs, marks;
        size_t cursor, anchor;
        long size;
        string path;
        bool edited;
        ViewKind kind;
        string[] digests; /// Hash results of the focused document, oldest first.
    }

    /// Ditto.
    public Probe ui_probe()
    {
        Probe p;
        p.omni   = omni_shown(omni);
        p.mode   = omni_mode(omni);
        p.query  = omni_query(omni).idup;
        p.panes  = ui_pane_count();
        p.pane   = ui_pane_index(focused);
        p.tabs   = focusedPane.views.length;
        p.tab    = focusedPane.current;
        p.docs   = docs.length;
        p.marks  = focusedDoc.marks.length;
        p.cursor = focusedView.hex.cursor;
        p.anchor = focusedView.hex.anchor;
        p.size   = focusedDoc.editor.size();
        p.path   = focusedDoc.path;
        p.edited = focusedDoc.editor.edited();
        p.kind   = focusedView.kind;
        foreach (ref HashResult r; focusedDoc.hashes)
            p.digests ~= r.digest;
        return p;
    }

    /// Byte at `at` as the focused view last drew it, or -1 if outside its cache.
    public int ui_peek(size_t at)
    {
        const(ubyte)[] b = hex_cached(focusedView.hex, at, 1);
        return b.length ? b[0] : -1;
    }
}
