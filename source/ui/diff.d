/// Byte comparison of two views: pairing, alignment, coloring, scroll and
/// caret sync.
module ui.diff;

import std.algorithm.comparison : min;

import bookmarks : bookmark_shift;
import ddhx.editor : IDocumentEditor;
import ddlogger;
import diff : DiffContext, Hunk, HunkKind, diff_align, diff_byte_at, diff_cell_count,
    diff_cell_of, diff_hunk_at, diff_shift, diff_side_size, diff_step;
import hexview;
import preferences : prefs;
import search;
import ui;

package:

/// Two views compared, aligned by offset (byte n against byte n) or by content
/// (see the diff module), where both sides share one row of cells and gaps
/// stand for bytes the other side has alone.
///
/// Pairs views, not documents, so one file can be compared against two others.
/// A view is in at most one Diff. `base` keeps its normal colors. Only
/// `against` is tinted and reads the peer's bytes.
///
/// Content alignment starts as a job. Until it lands, and while either size
/// drifts from it (undo, reload), the pair shows by offset.
struct Diff
{
    /// View the diff was started from. Normal colors, the left side of `hunks`.
    View* base;

    /// View opened against it. Carries the coloring. Never `base`.
    View* against;

    /// Content alignment asked for, kept or brought back after drifts.
    bool wantContent;
    /// `hunks` match both sizes and are shown.
    bool content;
    /// Alignment job started and not landed.
    bool aligning;
    /// Content alignment, shifted by edits (diff_doc_shift).
    Hunk[] hunks;
    /// Cells of each side over `hunks`.
    DiffCells baseCells, againstCells;
    /// Bumped when the colored side's colors change without an edit to it.
    uint stamp;
}

/// One side's cells over its diff's hunks.
final class DiffCells : HexCells
{
    private Diff* diff;
    private bool right;

    /// Cells of `diff`'s against side when `right`, else its base side.
    this(Diff* diff, bool right)
    {
        this.diff  = diff;
        this.right = right;
    }

    /// Cell count, gaps included.
    long count() const { return diff_cell_count(diff.hunks); }
    /// Cell of byte `at`.
    long cellOf(long at) const { return diff_cell_of(diff.hunks, right, at); }
    /// Byte in `cell`, see HexCells.
    long byteAt(long cell, out bool gap) const { return diff_byte_at(diff.hunks, right, cell, gap); }
}

/// Gap cells of `v` while its diff is shown by content, else null. Drops a
/// content alignment that no longer matches the sizes, for a realign.
HexCells diff_cells(View* v)
{
    Diff* d = v.diff;
    if (d is null || d.content == false)
        return null;
    IDocumentEditor left = d.base.doc.editor, right = d.against.doc.editor;
    if (left is null || right is null ||
        left.size() != diff_side_size(d.hunks, false) || right.size() != diff_side_size(d.hunks, true))
    {
        d.content = false;
        d.hunks   = null;
        ++d.stamp;
        return null;
    }
    return d.base is v ? d.baseCells : d.againstCells;
}

/// Byte of the peer facing byte `offset` of the colored side `v`, or -1 if
/// none faces it (a byte the base lacks).
long diff_facing(View* v, long offset)
{
    Diff* d = v.diff;
    if (d.content == false)
        return offset < v.peerSize ? offset : -1;
    size_t i = diff_hunk_at(d.hunks, offset, true);
    if (i >= d.hunks.length || d.hunks[i].kind == HunkKind.insert)
        return -1;
    return d.hunks[i].left + (offset - d.hunks[i].right);
}

/// The other view in `v`'s diff, or null.
View* diff_peer(View* v)
{
    if (v is null || v.diff is null)
        return null;
    return v.diff.base is v ? v.diff.against : v.diff.base;
}

/// Whether `v` is the colored side.
bool diff_reports(View* v)
{
    return v.diff && v.diff.against is v;
}

/// Contrast kept by matching bytes in a diff, percent. Faded, not grayed, so
/// the class colors stay readable.
enum int DIFF_MATCH_KEEP = 42;

/// Ditto: `c` faded toward `canvas`, alpha kept.
Color diff_dim(Color c, Color canvas)
{
    static ubyte fade(ubyte v, ubyte to) => cast(ubyte)(to + (v - to) * DIFF_MATCH_KEEP / 100);
    return Color(fade(c.r, canvas.r), fade(c.g, canvas.g), fade(c.b, canvas.b), c.a);
}

unittest
{
    // Black canvas: plain scaling.
    assert(diff_dim(Color(200, 100, 0, 255), Color(0, 0, 0, 255)) == Color(84, 42, 0, 255));
    // White canvas: toward white.
    assert(diff_dim(Color(0, 100, 255, 255), Color(255, 255, 255, 255))
        == Color(148, 190, 255, 255));
}

/// Pair views in a diff: `base` already open, `against` opened to compare and
/// the colored side (see Diff). Existing pairings are dropped first (one peer
/// per view). Self-comparison is refused.
void diff_link(View* a, View* b)
{
    if (a is null || b is null || a is b)
        return;

    diff_unlink(a);
    diff_unlink(b);

    Diff* d = new Diff;
    d.base    = a;
    d.against = b;
    d.baseCells    = new DiffCells(d, false);
    d.againstCells = new DiffCells(d, true);
    a.diff = d;
    b.diff = d;

    // Sync scroll now so they open aligned. Caches fill on next draw.
    hex_set_top_cell(b.hex, hex_top_cell(a.hex));
    a.topSeen  = hex_top_cell(a.hex);
    b.topSeen  = a.topSeen;
    b.topForced = true; // if b is shorter, its clamp isn't a user scroll
}

/// Start aligning `d` by content as a job on its against side. Quiet when a
/// side is busy, the caller retrying later.
void diff_realign(Diff* d)
{
    IDocumentEditor left = d.base.doc.editor, right = d.against.doc.editor;
    if (left is null || right is null || ui_busy(d.base.doc) || ui_busy(d.against.doc))
        return;

    d.wantContent = true;
    d.aligning    = true;
    Hunk[] hunks;
    ui_job(d.against, (ref SearchContext ctx) {
        DiffContext dc;
        dc.left     = left;
        dc.right    = right;
        dc.cancel   = ctx.cancel;
        dc.progress = ctx.progress;
        diff_align(dc, hunks);
    }, (View* w) {
        if (w.diff !is d)
            return; // unpaired meanwhile
        d.aligning = false;
        d.hunks    = hunks;
        d.content  = true;
        ++d.stamp;

        // The base keeps its top byte, the against side follows by cell.
        long top = hex_top_offset(d.base.hex);
        d.base.hex.cells    = d.baseCells;
        d.against.hex.cells = d.againstCells;
        hex_set_top_offset(d.base.hex, top);
        hex_set_top_cell(d.against.hex, hex_top_cell(d.base.hex));
        d.base.topSeen       = hex_top_cell(d.base.hex);
        d.against.topSeen    = d.base.topSeen;
        d.against.topForced  = true;

        long added, removed;
        foreach (ref const(Hunk) h; hunks)
        {
            if (h.kind == HunkKind.insert)
                added += h.length;
            else if (h.kind == HunkKind.remove)
                removed += h.length;
        }
        ui_status("aligned by content: %d bytes added, %d removed", added, removed);
    }, d.base.doc, JobKind.align_);
}

/// Follow an edit of `doc` in every content alignment showing it: `delta`
/// bytes inserted at `at` (positive) or removed from it. Call with
/// bookmark_shift.
void diff_doc_shift(Document* doc, long at, long delta)
{
    foreach (Pane* p; panes)
        foreach (View* v; p.views)
        {
            Diff* d = v.diff;
            if (d is null || d.base !is v || d.content == false)
                continue;
            if (d.base.doc !is doc && d.against.doc !is doc)
                continue;
            if (d.base.doc is doc)
                diff_shift(d.hunks, false, at, delta);
            if (d.against.doc is doc)
                diff_shift(d.hunks, true, at, delta);
            ++d.stamp;
        }
}

/// Shift `doc`'s bookmarks and content alignments for an edit, see
/// diff_doc_shift.
void ui_doc_shift(Document* doc, long at, long delta)
{
    bookmark_shift(doc.marks, at, delta);
    diff_doc_shift(doc, at, delta);
}

/// End `v`'s diff, for both sides. Safe if not in one. Call when a view closes
/// or changes document.
void diff_unlink(View* v)
{
    if (v is null || v.diff is null)
        return;

    Diff* d = v.diff;
    foreach (View* side; [ d.base, d.against ])
    {
        if (side is null)
            continue;
        side.diff      = null;
        side.peerLen   = 0; // drop the stale block
        side.hex.cells = null;
    }
}

/// Peer byte at `offset`, through the view's block cache (see View.peerBuf).
/// Returns: False if the peer has no byte there.
bool diff_peer_byte(View* v, size_t offset, out ubyte value)
{
    if (v.peerLen == 0 || offset < v.peerStart || offset - v.peerStart >= v.peerLen)
    {
        IDocumentEditor ed = diff_peer(v).doc.editor;
        if (ed is null)
            return false;

        if (v.peerBuf.length < DIFF_BLOCK)
            v.peerBuf.length = DIFF_BLOCK;

        // Align down so screens crossing a boundary don't reread.
        size_t start = offset - (offset % DIFF_BLOCK);
        ubyte[] got = ed.view(cast(long) start, v.peerBuf);
        v.peerStart = start;
        v.peerLen   = got.length;

        if (offset - start >= v.peerLen)
            return false;
    }

    value = v.peerBuf[offset - v.peerStart];
    return true;
}

/// Peer read block. A screen is a few thousand bytes at most.
enum size_t DIFF_BLOCK = 8 * 1024;

/// Open dialog for "Compare With...".
public void ui_compare_dialog()
{
    if (ui_on_hex() == false)
        return;
    pendingPick = Pick.compare;
    compareFrom    = focusedPane.views[focusedPane.current];
    ui_file_dialog(&ui_on_file_picked, false);
}

/// Open `path` in a new pane right of the starting tab and diff the two. The
/// pane is created only after the file opens. Public for the scripted driver
/// and a future two-file command line.
public void ui_compare_with(string path)
{
    // The source tab may be gone (non-modal dialog). Fall back to the front tab.
    View* left = compareFrom;
    compareFrom = null;
    if (left is null || ui_view_pane(left) is null)
        left = focusedPane.views[focusedPane.current];

    Document* d = ui_load(path);
    if (d is null)
        return;

    View* right = newView(d);
    wireView(right);
    right.hex.active = true;

    // Beside the source's pane, which may not be focused anymore.
    focused = ui_view_pane(left);
    ui_split_pane(right);
    diff_link(left, right);

    ui_status("comparing %s with %s", left.doc.title, right.doc.title);
    logInfo("comparing %s with %s", left.doc.title, path);

    // Disks and devices never change size: offsets are right there.
    if (prefs.diffAlign && ui_fixed(left.doc) == false && ui_fixed(right.doc) == false)
        diff_realign(left.diff);
}

/// Switch the front tab's comparison between content and offset alignment.
public void ui_toggle_diff_align()
{
    View* v = focusedPane.views[focusedPane.current];
    Diff* d = v.diff;
    if (d is null)
    {
        ui_status("not comparing");
        return;
    }
    if (ui_refuse_busy(d.base.doc) || ui_refuse_busy(d.against.doc))
        return;
    if (d.wantContent == false)
    {
        diff_realign(d);
        return;
    }

    long top = hex_top_offset(d.base.hex);
    d.wantContent = false;
    d.content     = false;
    d.hunks       = null;
    ++d.stamp;
    d.base.hex.cells    = null;
    d.against.hex.cells = null;
    hex_set_top_offset(d.base.hex, top);
    hex_set_top_offset(d.against.hex, top);
    d.base.topSeen    = hex_top_cell(d.base.hex);
    d.against.topSeen = hex_top_cell(d.against.hex);
    ui_status("aligned by offset");
}

/// Whether the front tab's comparison asks for content alignment.
public bool ui_diff_aligned()
{
    View* v = focusedPane.views[focusedPane.current];
    return v.diff && v.diff.wantContent;
}

/// End the front tab's diff, if any.
public void ui_compare_stop()
{
    View* v = focusedPane.views[focusedPane.current];
    if (v.diff is null)
    {
        ui_status("not comparing");
        return;
    }

    ui_status("comparison ended");
    diff_unlink(v);
}

/// ddhx diff-next/diff-prev: move the caret to the start of the next (or
/// previous) run of bytes differing from the peer. Either side of a diff works.
public void ui_diff_step(bool backward)
{
    if (ui_on_hex() == false)
        return;
    View* v = &focusedView();
    View* peer = diff_peer(v);
    if (peer is null)
    {
        ui_status("not comparing");
        return;
    }
    IDocumentEditor mine = v.doc.editor, theirs = peer.doc.editor;
    if (mine is null || theirs is null || ui_refuse_busy(v.doc) || ui_refuse_busy(peer.doc))
        return;

    long from = cast(long) v.hex.cursor;
    long size = mine.size(), peerSize = theirs.size();
    long at = -1;
    Diff* d = v.diff;
    bool content = d.content;
    Hunk[] hunks = d.hunks; // shifts copy, so this stays as it was
    bool right = d.against is v;
    ui_job(v, (ref SearchContext ctx) {
        if (content == false)
        {
            at = search_diff(from, size, peerSize, backward, theirs, ctx);
            return;
        }
        DiffContext dc;
        dc.left   = right ? theirs : mine;
        dc.right  = right ? mine : theirs;
        dc.cancel = ctx.cancel;
        diff_step(dc, hunks, right, from, backward, at);
    }, (View* w) {
        if (at < 0)
        {
            ui_status("no more differences");
            return;
        }
        hex_set_caret(w.hex, cast(size_t) at);
        ui_status("difference at %s", ui_offset(at));
    }, peer.doc);
}

/// Keep both sides of each diff at the same cell, which is the same offset
/// unless aligned by content. The leader is whichever moved since last draw
/// (compared to topSeen, scrolling has no hook).
///
/// Only front tabs are read (background views didn't move), but background
/// peers are written so they're aligned when shown. Called after all panes
/// draw. Only one side can move per frame. Also restarts content alignments
/// that drifted, and drops those whose job was canceled. True if a peer
/// changed and needs a repaint.
bool ui_sync_diffs()
{
    bool changed;
    foreach (Pane* p; panes)
    {
        View* v = p.views[p.current];
        if (v.diff is null)
            continue;
        Diff* d = v.diff;
        if (d.aligning && ui_busy(d.base.doc) == false && ui_busy(d.against.doc) == false)
        {
            // Ended without landing: canceled or failed. Stay by offset.
            d.aligning    = false;
            d.wantContent = false;
        }
        if (d.wantContent && d.content == false && d.aligning == false)
            diff_realign(d);

        if (diff_reports(v) && diff_follow_caret(v))
            changed = true;

        long top = hex_top_cell(v.hex);
        bool forced = v.topForced;
        v.topForced = false;

        if (top == v.topSeen)
            continue; // didn't move

        // Clamped at its end (shorter file): not a lead, else it would drag the
        // longer pane back every frame.
        if (forced && top < v.topSeen)
        {
            v.topSeen = top;
            continue;
        }

        View* peer = diff_peer(v);
        hex_set_top_cell(peer.hex, top);
        changed = true;
        peer.topSeen  = top;
        peer.topForced = true;
        v.topSeen = top;
    }
    return changed;
}

/// Copy the compared side's caret and selection to the base side, clamped to
/// its size, when they moved and Sync Caret is on. True if it copied. Scrolling
/// is left to ui_sync_diffs.
bool diff_follow_caret(View* v)
{
    if (v.hex.cursor == v.cursorSeen && v.hex.anchor == v.anchorSeen)
        return false;
    v.cursorSeen = v.hex.cursor;
    v.anchorSeen = v.hex.anchor;
    if (prefs.diffCaret == false)
        return false;

    HexView* base = &v.diff.base.hex;
    size_t total = hex_total(*base);
    hex_end_typing(*base);
    base.editLow = false; // drops a half-typed byte
    base.cursor  = min(diff_across(v, v.hex.cursor), total);
    base.anchor  = min(diff_across(v, v.hex.anchor), total);
    return true;
}

/// Base side byte in the cell of the colored side's byte `at`, the one after
/// it for a gap.
size_t diff_across(View* v, size_t at)
{
    if (v.diff.content == false)
        return at;
    long b = hex_snap(v.diff.base.hex, hex_cell_of(v.hex, cast(long) at), false);
    return b > 0 ? cast(size_t) b : 0;
}
