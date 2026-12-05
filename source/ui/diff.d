/// Byte comparison of two views: pairing, coloring, scroll and caret sync.
module ui.diff;

import std.algorithm.comparison : min;

import ddhx.editor : IDocumentEditor;
import ddlogger;
import hexview;
import preferences : prefs;
import search;
import ui;

package:

/// Two views compared byte for byte, offset-aligned.
///
/// Pairs views, not documents, so one file can be compared against two others.
/// A view is in at most one Diff. `base` keeps its normal colors; only
/// `against` is tinted and reads the peer's bytes.
///
/// NOTE: Strictly offset-aligned (byte n vs n), wrong after an insertion.
/// Content alignment would need rows without offsets, which conflicts with
/// row = offset / columns everywhere else. A separate feature.
struct Diff
{
    /// View the diff was started from; normal colors.
    View* base;

    /// View opened against it; carries the coloring. Never `base`.
    View* against;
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
    a.diff = d;
    b.diff = d;

    // Sync scroll now so they open aligned; caches fill on next draw.
    hex_set_top_offset(b.hex, hex_top_offset(a.hex));
    a.topSeen  = hex_top_offset(a.hex);
    b.topSeen  = a.topSeen;
    b.topForced = true; // if b is shorter, its clamp isn't a user scroll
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
        side.diff    = null;
        side.peerLen = 0; // drop the stale block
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

/// Peer read block; a screen is a few thousand bytes at most.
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
    // The source tab may be gone (non-modal dialog); fall back to the front tab.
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
    ui_job(v, (ref SearchContext ctx) {
        at = search_diff(from, size, peerSize, backward, theirs, ctx);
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

/// Keep both sides of each diff at the same offset. The leader is whichever
/// moved since last draw (compared to topSeen; scrolling has no hook).
///
/// Only front tabs are read (background views didn't move), but background
/// peers are written so they're aligned when shown. Called after all panes
/// draw. Only one side can move per frame. True if a peer changed and needs a
/// repaint.
bool ui_sync_diffs()
{
    bool changed;
    foreach (Pane* p; panes)
    {
        View* v = p.views[p.current];
        if (v.diff is null)
            continue;
        if (diff_reports(v) && diff_follow_caret(v))
            changed = true;

        long top = hex_top_offset(v.hex);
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
        hex_set_top_offset(peer.hex, top);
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
    base.cursor  = min(v.hex.cursor, total);
    base.anchor  = min(v.hex.anchor, total);
    return true;
}
