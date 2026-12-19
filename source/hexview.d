/// Hex panel model: state, layout math, caret and edit logic, minimap sampling.
///
/// Scrolls in rows, since pixel offsets overflow on multi-gigabyte files.
/// Drawing and input live in `hexgrid`.
/// Authors: dd86k <dd@dax.moe>
module hexview;

import core.atomic : atomicLoad, atomicStore;
import core.thread : Thread;
import core.time : MonoTime, msecs;
import std.algorithm.comparison : clamp, max, min;
import std.ascii : lowerHexDigits;
import std.math : abs, exp2;

public import dentrite.geom : Color;

/// Caret move queued by hex_move, run on the panel's next frame.
enum HexMove
{
    none,       /// Nothing queued.
    left,       /// Back a nibble when editing, else a byte.
    right,      /// Forward a nibble when editing, else a byte.
    up,         /// Up a row.
    down,       /// Down a row.
    home,       /// Row start.
    end,        /// Row end.
    top,        /// First byte.
    bottom,     /// Last byte, or the append slot.
    pageUp,     /// Up a screen.
    pageDown,   /// Down a screen.
    viewUp,     /// Scroll up a row, caret stays.
    viewDown,   /// Scroll down a row, caret stays.
}

/// Number base of the offset column and lane headers.
enum HexBase { hex, dec, oct }

/// Minimap shading.
enum HexMapMode
{
    classes,    /// Dominant byte class of each segment.
    entropy,    /// Shannon entropy of each segment, on a three color ramp.
}

/// Digit radix of `base`.
uint hex_radix(HexBase base)
{
    final switch (base)
    {
    case HexBase.hex: return 16;
    case HexBase.dec: return 10;
    case HexBase.oct: return 8;
    }
}

/// Glyph color for the byte at `offset`. `value` saves a buffer read.
/// `user` is HexView.colorUser.
alias HexColorFn = Color function(size_t offset, ubyte value, void* user);

/// Background for the byte at `offset` (`user`: HexView.backUser), alpha 0 for
/// none. Same-color runs draw as one band.
///
/// Separate from HexColorFn: foreground is what a byte is, background is what
/// was done to it (marked, found).
alias HexBackFn = Color function(size_t offset, ubyte value, void* user);

/// Ditto for a minimap span: wash for `length` bytes from `at`, alpha 0 if none.
/// Needed since cells may cover gigabytes and sampling would miss short marks.
alias HexBackSpanFn = Color function(long at, long length, void* user);

/// Text lane: characters for `value`, empty to draw a dot. `user` is
/// HexView.textUser. A slice since single-byte sets reach beyond ASCII (CP437,
/// EBCDIC) and encode as several UTF-8 bytes.
alias HexTextFn = const(char)[] function(ubyte value, void* user);

/// A structure field or record the panel draws a border around, as returned
/// by HexSpanFn. Not the selection.
struct HexSpan
{
    /// Absolute document offset (not shifted by baseAddress). Cells with the
    /// same start share one border.
    long start;
    long length;    /// In bytes.
    Color edge;  /// Border color.
}

/// Structure hook: span covering `pos` at `level`, counted from the outermost
/// (0: top-level record), or false. `user` is HexView.spanUser.
///
/// Counted from the top so all bytes of a record share a border regardless of
/// depth. Returns an extent, not a color: adjacent same-kind fields are still
/// separate boxes. Cells join only when their spans start at the same place.
/// Offset-only, so rows above and below can be queried to merge multi-row
/// spans.
alias HexSpanFn = bool function(long pos, int level, ref HexSpan span, void* user);

/// On-demand byte source: fill `buf` from `pos`, return what was read (short at
/// EOF). `user` is HexView.readUser. When set, only visible rows are read and
/// `data` is ignored.
alias HexReadFn = ubyte[] function(long pos, ubyte[] buf, void* user);

/// Overwrite the byte at `pos`. With insertFn and removeFn, makes a HexView
/// editable. `user` is HexView.writeUser.
alias HexReplaceFn = void function(long pos, ubyte value, void* user);

/// Insert a byte at `pos`.
alias HexInsertFn = void function(long pos, ubyte value, void* user);

/// Remove `len` bytes at `pos`.
alias HexRemoveFn = void function(long pos, long len, void* user);

/// Step edit history. Returns the touched offset (undo: region start, redo: its
/// end) for the caret, or -1 if nothing left.
alias HexUndoFn = long function(void* user);
/// Ditto.
alias HexRedoFn = long function(void* user);

/// Open (`open`) or close a typing run, so the owner can undo it in one step.
/// See HexView.groupFn.
alias HexGroupFn = void function(bool open, void* user);

/// Grid cells with gaps between bytes, for aligned compare. Rows count cells,
/// a gap cell holds no byte, and bytes keep their order.
interface HexCells
{
    /// Cell count, gaps included.
    long count() const;
    /// Cell of byte `at`. The byte count gives the append slot's.
    long cellOf(long at) const;
    /// Byte in `cell`, or with `gap` set the first byte after it (the byte
    /// count when none).
    long byteAt(long cell, out bool gap) const;
}

/// Grid metrics in pixels, shared by the drawing modules.
enum
{
    MINIMAP_WIDTH = 16,         /// pixels, default
    MINIMAP_WIDTH_MIN = 8,      /// pixels, narrowest setting
    MINIMAP_WIDTH_MAX = 96,     /// pixels, widest setting
    MINIMAP_BLOCK = 3,          /// pixels per cell
    MINIMAP_PROBE = 256,        /// bytes sampled per cell
    MINIMAP_ENTROPY_PROBE = 1024, /// ditto, entropy shading: fewer bytes undercount
    MINIMAP_SAMPLES = 4,        /// evenly spaced reads per cell, sharing the probe budget
    MINIMAP_VIEW_MIN = 14,      /// min viewport marker height
    MINIMAP_VIEW_OUT = 2,       /// marker overhang per side
    MINIMAP_VIEW_ALPHA = 70,    /// marker wash opacity
    SCROLLBAR_WIDTH = 14,       /// plain scrollbar (minimap off)
    SCROLLBAR_THUMB_MIN = 24,   /// min thumb height
    WASH_EDGE_LIFT = 200,       /// wash outline contrast, percent
    SPAN_PAD = 1,               /// border inset, so it boxes the cells instead of looking like a gridline
    SPAN_STROKE = 1,            /// border width
    SPAN_RADIUS = 4,            /// border corner radius
    SPAN_ARC = 4,               /// segments per rounded corner
    MARGIN_HEX  = 4,            /// hex cell bleed
    MARGIN_TEXT = SPAN_STROKE,  /// text cell bleed
                                // NOTE: no gaps here, borders of neighbors meet at the cell edge
}

/// Colors other than the bytes'. Defaults suit a black panel.
struct HexColors
{
    /// Panel background, drawn by the owner. Wash outlines move away from it.
    Color canvas = Color(0, 0, 0, 255);
    /// Selection wash, grid and minimap. Highest priority: see hex_draw_row.
    Color selection = Color(48, 84, 140, 255);
    Color caret  = Color(120, 170, 235, 255);  /// Caret outline, hex lane.
    Color mirror = Color(120, 170, 235, 255);  /// Caret outline, text lane.
    Color offset = Color(150, 150, 160, 255);  /// Offset column.
    Color header = Color(140, 140, 150, 255);  /// Lane headers.
    Color track  = Color( 20,  20,  28, 255);  /// Scrollbar and minimap backdrop.
    Color thumb  = Color( 90, 110, 150, 255);  /// Scrollbar thumb.
    Color view   = Color(190, 215, 255, 255);  /// Minimap view marker.
    Color viewWash = Color(150, 185, 235, 255); /// Ditto, wash, drawn translucent.
    Color gap    = Color( 90,  90, 100, 255);  /// Gap cell glyphs, see HexCells.
    Color entropyLow  = Color( 30,  25,  70, 255); /// Entropy minimap, 0 bits per byte.
    Color entropyMid  = Color(175,  55, 120, 255); /// Ditto, halfway along the ramp.
    Color entropyHigh = Color(255, 210,  90, 255); /// Ditto, 8 bits per byte.
}

/// Max row width, drawn or auto-fitted.
enum int HEX_COLUMNS_MAX = 256;

/// Panel state and config. Persist across frames. Data and options may change
/// per frame.
struct HexView
{
    /// Displayed bytes when readFn is null.
    const(ubyte)[] data;
    /// Number of elements (usually bytes) per row.
    int columns = 16;
    /// Fit `columns` to the panel width. The result is written to `columns`, so
    /// caret math between frames still works.
    bool autoColumns;
    /// Address of the first byte, for showing file offsets of a slice.
    long baseAddress;
    /// Minimum offset digits. Widened as needed.
    int offsetDigits = 8;
    /// Base of the offset column and lane headers. Bytes stay hex.
    HexBase offsetBase;
    /// Minimap ribbon. False shows a plain scrollbar instead. Read per frame.
    bool minimap = true;
    /// Ribbon width in pixels, MINIMAP_WIDTH_MIN to MINIMAP_WIDTH_MAX. Read per frame.
    int minimapWidth = MINIMAP_WIDTH;
    /// Minimap shading. Read per frame.
    HexMapMode mapMode;

    /// Caret, the moving end of the selection.
    size_t cursor;
    /// Fixed end. Selection is [anchor, cursor].
    size_t anchor;
    /// Caret exists. Set on the first click or key.
    bool active;

    /// Take keyboard focus on the next draw (after opening a file or switching
    /// tabs outside a frame). Cleared once done.
    bool takeFocus;

    /// Move queued by hex_move. One per frame, the last one wins.
    HexMove move;
    /// Queued move keeps the anchor.
    bool moveExtend;

    /// Colors other than the bytes'. Read per frame.
    HexColors colors;
    /// Changes when byte colors do, to rebuild the minimap. Read per frame.
    uint colorStamp;

    /// Optional per-byte color scheme. Null falls back to hex_classify.
    HexColorFn colorFn;
    /// Opaque pointer forwarded to colorFn.
    void* colorUser;

    /// Optional per-byte background wash, drawn under the glyphs. See HexBackFn.
    HexBackFn backFn;
    /// Minimap form of backFn. Null leaves the ribbon class-colored.
    HexBackSpanFn backSpanFn;
    /// Opaque pointer forwarded to both background hooks.
    void* backUser;

    /// Optional: printable ASCII, dots for the rest.
    HexTextFn textFn;
    /// Opaque pointer forwarded to textFn.
    void* textUser;
    /// Text lane header, the charset name.
    const(char)[] textLabel = "ascii";

    /// See HexSpanFn.
    HexSpanFn spanFn;
    /// Opaque pointer forwarded to spanFn.
    void* spanUser;
    /// Bordered nesting levels from the outermost. 0 for none. More than 1 just
    /// makes a grid of the grid.
    int spanDepth = 1;

    /// See HexReadFn.
    HexReadFn readFn;
    /// Opaque pointer forwarded to readFn.
    void* readUser;
    /// Owner's edit counter. The cached window is reread when it or the scroll
    /// changes. Null: reread every frame.
    const(uint)* revision;
    /// Document size, with readFn. Updated by the panel's own edits so it's
    /// consistent within the frame.
    long dataSize;

    /// Write hooks. All three make the panel editable (hex digits, Backspace/
    /// Delete, Insert toggles mode). Addressed by document offset, so editing
    /// requires readFn.
    HexReplaceFn replaceFn;
    /// Ditto.
    HexInsertFn insertFn;
    /// Ditto.
    HexRemoveFn removeFn;
    /// Data pointer for the write and undo hooks.
    void* writeUser;

    /// Undo/Redo hooks for Ctrl+Z / Ctrl+Y (Ctrl+Shift+Z), caret follows. Takes writeUser.
    HexUndoFn undoFn;
    /// Ditto.
    HexRedoFn redoFn;

    /// Typing run hook: opens before the first typed digit, closes at the first
    /// caret move, mode toggle, delete or undo. Scrolling keeps it open. Takes
    /// writeUser.
    HexGroupFn groupFn;

    /// Insert splices bytes in. Overwrite (default) edits in place.
    bool insertMode;

    /// Refuse edits. The caret can still move.
    bool readOnly;

    /// Ignore all pointer and key input except the wheel.
    bool locked;

    /// Optional gap cells. Null: one cell per byte. Read per frame.
    HexCells cells;

    // Grid state, written by hexgrid. Other modules go through the hex_*
    // functions.

    // First visible row. Rows, not pixels: the pixel height overflows int on
    // large files. Owned by the grid.
    long topRow;
    // Horizontal scroll of the byte lanes, in glyphs so the edge never splits
    // one. The offset column stays pinned.
    int leftCol;
    // Rows that fit, measured per frame. For hex_set_caret scrolling between
    // frames.
    int visRows = 1;
    // Row area top and row height, for callers measuring overlap in pixels.
    int bodyY;
    int rowHeight = 1;
    // Visible glyph columns and their layout, for hex_reveal between frames.
    int visCols = int.max;
    HexLayout gridLay;
    // Last grid width minus scrollbar, for auto columns. 0 until measured.
    int bodyW;

    // Next hex digit is the low nibble. Reset on caret moves. editByte holds the
    // high nibble's result.
    bool editLow;
    ubyte editByte;
    // groupFn opened a run that is still open.
    bool typing;

    // Button went down inside this grid. Focus alone isn't enough: it can arrive
    // between frames (takeFocus) while a button is held for something else (tab
    // drag).
    bool dragSel;
    // Edge scrolling during a drag: rows owed and last update, clock-paced.
    double edgeRows = 0;
    MonoTime edgeAt;

    // Visible window read through readFn, refilled per frame.
    ubyte[] windowBuf;   // kept across frames
    size_t windowStart;  // document offset of windowBuf[0]
    size_t windowLen;    // valid bytes
    uint windowRev;      // *revision at fill
    void* windowUser;    // readUser at fill

    // Minimap cell colors, per mapMode. Rebuilt on size, cell count, colorStamp
    // or mapMode change, and with readFn on any edit. With readFn, a
    // HexMapReader reads the samples and cells recolor as they come in, over the
    // old colors.
    Color[] mapCells;
    size_t mapForSize;   // size at build, without readFn
    int mapForCells;     // cell count at build, without readFn
    uint mapForStamp;    // colorStamp at build
    HexMapMode mapForMode; // mapMode at build, without readFn
    ubyte[] mapProbe;    // sampling scratch, without readFn
    HexMapReader mapReader; // sample reader, with readFn
    int mapCoarse;       // cells colored from their first sample
    int mapFine;         // cells colored from all samples
}

/// Copy a panel for a split view: caret, selection, scroll, columns and mode
/// carry over. Per-frame scratch buffers are dropped (sharing them would mix
/// the panels' reads). Hooks keep the source's user pointers. Repoint them
/// before drawing.
HexView hex_split(ref HexView src)
{
    HexView v = src;

    v.typing      = false; // the run stays with src

    v.windowBuf   = null;
    v.windowStart = 0;
    v.windowLen   = 0;

    v.mapCells    = null;
    v.mapForSize  = 0;
    v.mapForCells = 0;
    v.mapProbe    = null;
    v.mapReader   = null;
    v.mapCoarse   = 0;
    v.mapFine     = 0;

    return v;
}

unittest
{
    HexView a;
    a.cursor = 0x40;
    a.anchor = 0x30;
    a.active = true;
    a.columns = 24;
    a.insertMode = true;
    a.topRow = 9;
    a.windowBuf = new ubyte[64];
    a.windowLen = 64;
    a.mapCells = new Color[8];
    a.mapForCells = 8;

    HexView b = hex_split(a);

    assert(b.cursor == 0x40);
    assert(b.anchor == 0x30);
    assert(b.active);
    assert(b.columns == 24);
    assert(b.insertMode);
    assert(b.topRow == 9);

    // Scratch isn't shared.
    assert(b.windowBuf is null);
    assert(b.windowLen == 0);
    assert(b.mapCells is null);
    assert(b.mapForCells == 0);

    // And the source keeps its own.
    assert(a.windowBuf.length == 64);
    assert(a.mapCells.length == 8);
}

/// Wait for minimap readers within the frame. For the screenshot driver, whose
/// shots must not depend on disk timing.
__gshared bool hexMapWait;

/// Stop the minimap readers reading through `readUser`, waiting out reads in
/// flight. Call before closing what it reads. Panels still drawing restart
/// theirs on the next frame.
void hex_map_release(const(void)* readUser)
{
    foreach (HexMapReader r; mapReaders)
        if (r.readUser is readUser)
            r.halt();
    hex_map_prune();
}

/// Stop every minimap reader, waiting out reads in flight. Call before exit.
void hex_map_halt_all()
{
    foreach (HexMapReader r; mapReaders)
        r.halt();
    mapReaders.length = 0;
}

/// Whether a minimap reader is still reading.
bool hex_map_reading()
{
    foreach (HexMapReader r; mapReaders)
        if (r.idle() == false)
            return true;
    return false;
}

/// Scroll to the top. Call on loading a document so the caret isn't stranded.
void hex_reset_scroll(ref HexView v)
{
    v.topRow  = 0;
    v.leftCol = 0;
}

/// Offset of the first visible byte, or of the next one when the top row starts
/// with gaps. For syncing panels (diff). Offsets, since panels may differ in
/// columns.
long hex_top_offset(ref const(HexView) v)
{
    int cols = v.columns > 0 ? v.columns : 16;
    return hex_snap(v, v.topRow * cols, false);
}

/// Scroll so the row holding `offset` is on top (rounded down to the row).
/// Unclamped. The next frame clamps it.
void hex_set_top_offset(ref HexView v, long offset)
{
    int cols = v.columns > 0 ? v.columns : 16;
    v.topRow = offset > 0 ? hex_cell_of(v, offset) / cols : 0;
}

/// First visible cell, gaps counted. For syncing panels sharing cells.
long hex_top_cell(ref const(HexView) v)
{
    int cols = v.columns > 0 ? v.columns : 16;
    return v.topRow * cols;
}

/// Scroll so the row holding `cell` is on top. Unclamped.
void hex_set_top_cell(ref HexView v, long cell)
{
    int cols = v.columns > 0 ? v.columns : 16;
    v.topRow = cell > 0 ? cell / cols : 0;
}

/// Cell count, gaps included.
long hex_cell_count(ref const(HexView) v)
{
    return v.cells ? v.cells.count() : cast(long) hex_total(v);
}

/// Cell of byte `at`.
long hex_cell_of(ref const(HexView) v, long at)
{
    return v.cells ? v.cells.cellOf(at) : at;
}

/// Byte in `cell`, or -1 for a gap.
long hex_byte_in(ref const(HexView) v, long cell)
{
    if (v.cells is null)
        return cell;
    bool gap;
    long at = v.cells.byteAt(cell, gap);
    return gap ? -1 : at;
}

/// Byte in `cell`. A gap gives the first byte after it, or the last one before
/// it when `back` (-1 if none). Negative cells pass through.
long hex_snap(ref const(HexView) v, long cell, bool back)
{
    if (v.cells is null || cell < 0)
        return cell;
    bool gap;
    long at = v.cells.byteAt(cell, gap);
    return gap && back ? at - 1 : at;
}

unittest
{
    // Bytes 0-3, three gaps, bytes 4-5.
    static final class Gaps : HexCells
    {
        long count() const { return 9; }
        long cellOf(long at) const { return at < 4 ? at : at + 3; }
        long byteAt(long cell, out bool gap) const
        {
            if (cell < 4)
                return cell;
            gap = cell < 7 || cell >= 9;
            return cell < 7 ? 4 : cell >= 9 ? 6 : cell - 3;
        }
    }

    HexView v;
    v.data = new ubyte[6];
    v.columns = 4;
    v.cells = new Gaps;
    assert(hex_cell_count(v) == 9);
    assert(hex_byte_in(v, 5) == -1);
    assert(hex_byte_in(v, 8) == 5);
    assert(hex_snap(v, 5, false) == 4);
    assert(hex_snap(v, 5, true) == 3);
    assert(hex_snap(v, -2, true) == -2);

    hex_set_top_offset(v, 4); // cell 7, row 1
    assert(v.topRow == 1);
    assert(hex_top_offset(v) == 4); // row 1 starts with gaps
    assert(hex_top_cell(v) == 4);

    v.active = true;
    v.cursor = 1;
    assert(hex_step(v, HexMove.down, false, 4, 4)); // cell 5 is a gap: next byte
    assert(v.cursor == 4);
    assert(hex_step(v, HexMove.up, false, 4, 4)); // cell 3
    assert(v.cursor == 3);
    v.cursor = 5;                                   // cell 8, row 2
    assert(hex_step(v, HexMove.up, false, 4, 4)); // cell 4 is a gap: byte before
    assert(v.cursor == 3);
    v.cursor = 4;                                   // cell 7
    // Row 1 holds only byte 4 (cell 7): home and end stay.
    assert(hex_step(v, HexMove.home, false, 4, 4) == false);
    assert(hex_step(v, HexMove.end, false, 4, 4) == false);
    assert(hex_step(v, HexMove.pageDown, false, 4, 2)); // cell 11, past the end
    assert(v.cursor == 5);
}

unittest
{
    HexView v;
    v.columns = 16;
    v.topRow = 4;
    assert(hex_top_offset(v) == 0x40);

    hex_set_top_offset(v, 0x100);
    assert(v.topRow == 16);
    assert(hex_top_offset(v) == 0x100);

    // Mid-row offset: its row goes on top (0x10a -> 0x100).
    hex_set_top_offset(v, 0x10a);
    assert(hex_top_offset(v) == 0x100);

    // Negative: top.
    hex_set_top_offset(v, -32);
    assert(v.topRow == 0);

    // Panels of different widths agree on the byte: row 16 in one, 8 in the other.
    HexView wide;
    wide.columns = 32;
    hex_set_top_offset(wide, hex_top_offset(v) + 0x100);
    assert(wide.topRow == 8);
    assert(hex_top_offset(wide) == 0x100);
}

/// Byte count: editor size or slice length.
size_t hex_total(ref const(HexView) v)
{
    if (v.readFn)
        return v.dataSize > 0 ? cast(size_t) v.dataSize : 0;
    return v.data.length;
}

/// Byte at an offset, from the window or slice. Outside the window reads 0.
ubyte hex_byte(ref const(HexView) v, size_t idx)
{
    if (v.readFn)
    {
        size_t off = idx - v.windowStart;
        return off < v.windowLen ? v.windowBuf[off] : 0;
    }
    return v.data[idx];
}

/// Lowest selected index (== highest for a bare caret).
size_t hex_sel_low(ref const(HexView) v)
{
    return min(v.cursor, v.anchor);
}

/// Highest selected index (== lowest for a bare caret).
size_t hex_sel_high(ref const(HexView) v)
{
    return max(v.cursor, v.anchor);
}

/// Collapse the selection to `pos` and scroll to it. For outside changes
/// (paste). Set dataSize first.
void hex_set_caret(ref HexView v, size_t pos)
{
    size_t total = hex_total(v);
    if (pos > total) // append slot is valid
        pos = total;
    v.cursor  = pos;
    v.anchor  = pos;
    hex_end_typing(v);
    v.active  = true;
    v.editLow = false; // cancels a half-typed byte
    hex_reveal(v, pos, v.columns > 0 ? v.columns : 16, v.visRows);
}

/// Ditto, keeping the anchor so the selection extends (Shift chords handled
/// outside).
void hex_extend_caret(ref HexView v, size_t pos)
{
    size_t total = hex_total(v);
    if (pos > total)
        pos = total;
    hex_end_typing(v);
    v.cursor  = pos;
    v.active  = true;
    v.editLow = false;
    hex_reveal(v, pos, v.columns > 0 ? v.columns : 16, v.visRows);
}

/// Queue caret move `m` for the next frame, keeping the anchor if `extend`.
/// Takes keyboard focus. For key bindings, which run outside a frame.
void hex_move(ref HexView v, HexMove m, bool extend)
{
    v.move = m;
    v.moveExtend = extend;
    v.takeFocus = true;
}


/// Scroll row, to save and restore (omnibar browsing). Clamped on next draw.
long hex_top(ref const(HexView) v)
{
    return v.topRow;
}
/// Ditto.
void hex_set_top(ref HexView v, long row)
{
    v.topRow = row;
}

/// Center `pos`'s row in the part of the panel below window y `coversTo` (a
/// floating box over the grid). hex_set_caret scrolls minimally, which can land
/// under the box.
void hex_center(ref HexView v, size_t pos, int coversTo = 0)
{
    int hidden;
    if (v.rowHeight > 0 && coversTo > v.bodyY)
        hidden = (coversTo - v.bodyY + v.rowHeight - 1) / v.rowHeight;

    int rows = v.visRows - hidden;
    if (rows < 1) // mostly covered: use what's left
        rows = 1;

    int cols = v.columns > 0 ? v.columns : 16;
    v.topRow = hex_cell_of(v, cast(long) pos) / cols - hidden - rows / 2;
    if (v.topRow < 0)
        v.topRow = 0;
}

unittest
{
    HexView v;
    v.columns = 16;
    v.visRows = 20;
    v.bodyY = 100;
    v.rowHeight = 10; // panel from y=100 to 300

    // Uncovered: row 50 goes 10 rows down (middle of 20).
    hex_center(v, 50 * 16);
    assert(v.topRow == 40);
    hex_center(v, 50 * 16, 90); // box above the grid covers nothing
    assert(v.topRow == 40);

    // Half covered: middle of the remaining half (10 hidden, then 5).
    hex_center(v, 50 * 16, 200);
    assert(v.topRow == 35);

    // Partially covered rows count as hidden.
    hex_center(v, 50 * 16, 190);
    assert(v.topRow == 36);
    hex_center(v, 50 * 16, 191);
    assert(v.topRow == 35);

    // Near the top: no scroll.
    hex_center(v, 3 * 16);
    assert(v.topRow == 0);

    // Fully covered: last sliver.
    hex_center(v, 50 * 16, 300);
    assert(v.topRow == 30);
}

unittest
{
    HexView v;
    v.cursor = 5;
    v.anchor = 2;
    assert(hex_sel_low(v) == 2);
    assert(hex_sel_high(v) == 5);

    v.cursor = 3;
    v.anchor = 9;
    assert(hex_sel_low(v) == 3);
    assert(hex_sel_high(v) == 9);

    // Bare caret: low == high.
    v.cursor = 7;
    v.anchor = 7;
    assert(hex_sel_low(v) == 7);
    assert(hex_sel_high(v) == 7);
}

/// Default colors by ASCII class: dim zeros, bright printable, controls
/// distinct from non-ASCII. Other encodings supply their own colorFn.
Color hex_classify(size_t offset, ubyte value, void* user)
{
    if (value == 0)
        return Color(90, 90, 100, 255);         // zero
    if (value >= 0x20 && value < 0x7f)
        return Color(220, 220, 220, 255);        // printable
    if (value == '\t' || value == '\n' || value == '\r')
        return Color(120, 170, 200, 255);        // whitespace
    if (value < 0x20 || value == 0x7f)
        return Color(200, 130, 90, 255);         // control, DEL
    return Color(150, 190, 130, 255);            // >= 0x80
}

unittest
{
    assert(hex_coleq(hex_classify(0, 0, null),    Color(90, 90, 100, 255)));
    assert(hex_coleq(hex_classify(0, 'A', null),  Color(220, 220, 220, 255)));
    assert(hex_coleq(hex_classify(0, '\n', null), Color(120, 170, 200, 255)));
    assert(hex_coleq(hex_classify(0, 0x01, null), Color(200, 130, 90, 255)));
    assert(hex_coleq(hex_classify(0, 0x7f, null), Color(200, 130, 90, 255)));  // DEL
    assert(hex_coleq(hex_classify(0, 0x80, null), Color(150, 190, 130, 255)));
}


/// Grid geometry in glyph columns, for hit-testing and drawing: offset, two
/// spaces, hex pairs (space between, extra every 8), two spaces, text.
struct HexLayout
{
    int offsetDigits;
    int hexStart;
    int asciiStart;
    int totalCols;  // for content_size.x
    int charW;      // cached
}

/// Digits for `maxOffset` in `base`, at least `min`. Max is 22 (octal
/// ulong.max), which the offset buffer in hex_draw_row fits.
int hex_fit_digits(ulong maxOffset, int min, HexBase base = HexBase.hex)
{
    if (min <= 0) min = 8;
    uint radix = hex_radix(base);
    int digits = 1;
    for (ulong rest = maxOffset / radix; rest; rest /= radix)
        ++digits;
    return max(digits, min);
}

unittest
{
    assert(hex_fit_digits(0, 8) == 8);
    assert(hex_fit_digits(0xffffffff, 8) == 8);  // exactly 32 bits
    assert(hex_fit_digits(0x100000000, 8) == 9);
    assert(hex_fit_digits(ulong.max, 8) == 16);
    assert(hex_fit_digits(0xf, 1) == 1);
    assert(hex_fit_digits(0x10, 1) == 2);
    assert(hex_fit_digits(0xfff, 2) == 3);

    assert(hex_fit_digits(0, 0) == 8); // bad floor: 8
    assert(hex_fit_digits(0, -4) == 8);

    import std.conv : octal;
    assert(hex_fit_digits(99_999_999, 8, HexBase.dec) == 8);
    assert(hex_fit_digits(100_000_000, 8, HexBase.dec) == 9);
    assert(hex_fit_digits(ulong.max, 8, HexBase.dec) == 20);
    assert(hex_fit_digits(octal!77777777, 8, HexBase.oct) == 8);
    assert(hex_fit_digits(octal!100000000, 8, HexBase.oct) == 9);
    assert(hex_fit_digits(ulong.max, 8, HexBase.oct) == 22);
}

/// Max columns fitting `availW` pixels, min 1. Inverse of hex_layout.
int hex_fit_columns(int availW, int charW, int offsetDigits)
{
    if (charW <= 0) charW = 1;
    if (offsetDigits <= 0) offsetDigits = 8;

    int best = 1;
    for (int cols = 1; cols <= HEX_COLUMNS_MAX; ++cols)
    {
        int need = offsetDigits + 4 + cols * 4 + (cols - 1) / 8;
        if (need * charW > availW)
            break;
        best = cols;
    }
    return best;
}

unittest
{
    // Result fits, one more overflows.
    static void fits(int availW, int charW, int digits)
    {
        int cols = hex_fit_columns(availW, charW, digits);
        assert(cols >= 1);
        assert(hex_layout(digits, cols, charW).totalCols * charW <= availW || cols == 1);
        if (cols < HEX_COLUMNS_MAX)
            assert(hex_layout(digits, cols + 1, charW).totalCols * charW > availW);
    }

    foreach (int w; [40, 100, 337, 640, 800, 1024, 1920])
        foreach (int cw; [7, 8, 11])
            fits(w, cw, 8);

    // 16 columns, 8-digit offset: 77 glyphs.
    assert(hex_fit_columns(77 * 8, 8, 8) == 16);
    assert(hex_fit_columns(77 * 8 - 1, 8, 8) == 15);

    // Wider offset: fewer bytes.
    assert(hex_fit_columns(77 * 8, 8, 16) < 16);

    // Too narrow: still 1 (clipped), no division by zero.
    assert(hex_fit_columns(0, 8, 8) == 1);
    assert(hex_fit_columns(-100, 8, 8) == 1);
    assert(hex_fit_columns(1000, 0, 8) >= 1);   // zero-width font

    // Capped.
    assert(hex_fit_columns(int.max, 1, 8) == HEX_COLUMNS_MAX);
}

/// Layout of `cols` bytes per row after `offsetDigits` offset digits (8 if 0).
HexLayout hex_layout(int offsetDigits, int cols, int charW)
{
    if (offsetDigits <= 0) offsetDigits = 8;
    HexLayout lay;
    lay.offsetDigits = offsetDigits;
    lay.charW = charW;
    lay.hexStart = offsetDigits + 2;
    // 3 glyphs per byte, plus a space per completed group of 8.
    int hexCols = cols * 3 + (cols - 1) / 8;
    lay.asciiStart = lay.hexStart + hexCols + 2;
    lay.totalCols = lay.asciiStart + cols;
    return lay;
}

/// Glyph column of byte `i`'s hex pair.
int hex_col_for(ref const(HexLayout) lay, int i)
{
    return lay.hexStart + i * 3 + i / 8;
}

unittest
{
    HexLayout lay = hex_layout(8, 16, 1);
    assert(lay.offsetDigits == 8);
    assert(lay.hexStart == 10);          // 8 digits + 2
    assert(lay.asciiStart == 61);        // + 49 hex + 2
    assert(lay.totalCols == 77);         // + 16 text

    assert(hex_col_for(lay, 0) == 10);
    assert(hex_col_for(lay, 1) == 13);   // +3 per byte
    assert(hex_col_for(lay, 8) == 35);   // +1 group space after 8

    assert(hex_layout(0, 16, 1).offsetDigits == 8);
}

/// Digits for every supported base, lowercase.
/// NOTE: Keep a static array. Indexing the std.ascii slice in hex_format
/// made frames 15% slower.
immutable char[16] HEX_DIGITS = lowerHexDigits;

/// `digits` chars of `value` in `base` into buf, most significant first.
void hex_format(char* buf, ulong value, int digits, HexBase base = HexBase.hex)
{
    uint radix = hex_radix(base);
    for (int i = digits - 1; i >= 0; --i)
    {
        buf[i] = HEX_DIGITS[value % radix];
        value /= radix;
    }
}

unittest
{
    char[16] buf = void;
    hex_format(buf.ptr, 0xdeadbeef, 8);
    assert(buf[0 .. 8] == "deadbeef");

    hex_format(buf.ptr, 0, 4);
    assert(buf[0 .. 4] == "0000"); // zero-padded

    hex_format(buf.ptr, 0x100000000UL, 9);
    assert(buf[0 .. 9] == "100000000");

    hex_format(buf.ptr, 0x100000000UL, 4);
    assert(buf[0 .. 4] == "0000"); // truncated to low nibbles

    hex_format(buf.ptr, 1234, 8, HexBase.dec);
    assert(buf[0 .. 8] == "00001234");

    hex_format(buf.ptr, 0x1ff, 4, HexBase.oct);
    assert(buf[0 .. 4] == "0777");
}

/// Whether `chars` glyphs at `x` fit within `startX .. endX`. Text clipped
/// mid-glyph is misleading, so partially visible labels are skipped. Rects are
/// left to the clip.
bool hex_fits(int x, int chars, int charW, int startX, int endX)
{
    return x >= startX && x + chars * charW <= endX;
}

unittest
{
    assert(hex_fits(0, 2, 8, 0, 16));       // reaches the edge
    assert(hex_fits(0, 2, 8, 0, 15) == false);
    assert(hex_fits(100, 5, 8, 0, 200));
    assert(hex_fits(180, 5, 8, 0, 200) == false); // straddles
    assert(hex_fits(-8, 2, 8, 0, 200) == false);  // half scrolled off
}

/// Screen position to cell index, or -1. Hex and text columns are hittable.
/// `snap` assigns the gap after a pair to it, for hover tracking (a third of
/// the hex lane is gaps).
long hex_hit(ref const(HexLayout) lay, int bodyX, int bodyY, long topRow, int rowH,
    int cols, size_t total, int mx, int my, bool snap = false)
{
    int localX = mx - bodyX;
    int localY = my - bodyY;
    if (localX < 0 || localY < 0)
        return -1;

    long row = topRow + localY / rowH;
    int col = localX / lay.charW;

    int ai = col - lay.asciiStart;
    if (ai >= 0 && ai < cols)
        return hex_index(row, cols, ai, total);

    for (int i; i < cols; ++i)
    {
        int start = hex_col_for(lay, i);
        if (col == start || col == start + 1 || (snap && col == start + 2))
            return hex_index(row, cols, i, total);
    }
    return -1;
}

/// hex_hit for clicks and drags, never missing: spaces between pairs take the left
/// cell, the space before text the last pair, past the end the last cell.
long hex_drag_hit(ref const(HexLayout) lay, int bodyX, int bodyY, long topRow, int rowH,
    int cols, size_t total, int mx, int my)
{
    int localY = my - bodyY;
    if (localY < 0 || total == 0)
        return -1;

    long row = topRow + localY / rowH;
    int col = (mx - bodyX) / lay.charW;

    int i;
    if (col >= lay.asciiStart)
        i = col - lay.asciiStart < cols ? col - lay.asciiStart : cols - 1;
    else
        while (i + 1 < cols && col >= hex_col_for(lay, i + 1))
            ++i;

    long idx = row * cols + i;
    return idx < cast(long) total ? idx : cast(long) total - 1;
}

unittest
{
    HexLayout lay = hex_layout(8, 16, 1);
    int gap = hex_col_for(lay, 3) + 2; // after pair 3
    assert(hex_hit(lay, 0, 0, 0, 1, 16, 100, gap, 2) == -1);
    assert(hex_drag_hit(lay, 0, 0, 0, 1, 16, 100, gap, 2) == 2 * 16 + 3);
    int group = hex_col_for(lay, 8) - 1; // group space after 8
    assert(hex_drag_hit(lay, 0, 0, 0, 1, 16, 100, group, 0) == 7);
    assert(hex_drag_hit(lay, 0, 0, 0, 1, 16, 100, 0, 0) == 0);              // offset column
    assert(hex_drag_hit(lay, 0, 0, 0, 1, 16, 100, lay.asciiStart - 1, 0) == 15);
    assert(hex_drag_hit(lay, 0, 0, 0, 1, 16, 100, lay.asciiStart + 99, 0) == 15);
    assert(hex_drag_hit(lay, 0, 0, 0, 1, 16, 100, gap, 50) == 99);          // past EOF
    assert(hex_drag_hit(lay, 0, 0, 0, 1, 16, 100, gap, -1) == -1);
}

/// Rows per second for a pointer `past` pixels beyond the grid, doubling every two rows.
double hex_edge_rate(int past, int rowH)
{
    double rows = cast(double) abs(past) / rowH;
    return exp2(rows < 74 ? 3 + rows / 2 : 40.0);
}

unittest
{
    assert(hex_edge_rate(1, 20) > 8 && hex_edge_rate(1, 20) < 9);
    assert(hex_edge_rate(-40, 20) == 16);  // symmetric
    assert(hex_edge_rate(400, 20) == 8192);
    assert(hex_edge_rate(int.max, 1) == hex_edge_rate(int.min + 1, 1)); // capped
}

/// Rows to scroll this frame, signed like `past`. The first frame starts the
/// clock.
long hex_edge_scroll(ref HexView v, int past, int rowH)
{
    MonoTime now = MonoTime.currTime;
    if (v.edgeAt == MonoTime.init)
    {
        v.edgeAt = now;
        return 0;
    }
    // Don't catch up after stalls.
    double dt = (now - v.edgeAt).total!"usecs" / 1e6;
    if (dt > 0.1)
        dt = 0.1;
    v.edgeAt = now;

    v.edgeRows += hex_edge_rate(past, rowH) * dt;
    long n = cast(long) v.edgeRows;
    v.edgeRows -= n;
    return past < 0 ? -n : n;
}

/// Stop edge scrolling, see hex_edge_scroll.
void hex_edge_stop(ref HexView v)
{
    v.edgeAt = MonoTime.init;
    v.edgeRows = 0;
}

/// Cell index of column `i` on `row`, or -1 past either end.
long hex_index(long row, int cols, int i, size_t total)
{
    if (row < 0)
        return -1;
    long idx = row * cols + i;
    if (idx >= cast(long) total)
        return -1;
    return idx;
}

unittest
{
    assert(hex_index(0, 16, 0, 100) == 0);
    assert(hex_index(1, 16, 2, 100) == 18);
    assert(hex_index(6, 16, 3, 100) == 99);  // last byte
    assert(hex_index(-1, 16, 0, 100) == -1);
    assert(hex_index(6, 16, 4, 100) == -1);  // past EOF
    assert(hex_index(10, 16, 0, 100) == -1);
}

/// Forget a half-typed byte, so the next digit starts a new one. For bytes
/// replaced outside the panel.
public void hex_cancel_nibble(ref HexView v)
{
    v.editLow = false;
}

/// Close the panel's typing run, if open. For changes made outside the panel.
public void hex_end_typing(ref HexView v)
{
    if (v.typing == false)
        return;
    v.typing = false;
    v.groupFn(false, v.writeUser);
}

/// Run caret move `move`, keeping the anchor if `extend`, and scroll the caret
/// into view. True if the caret moved. viewUp and viewDown only scroll, the
/// caller clamps.
bool hex_step(ref HexView v, HexMove move, bool extend, int cols, int visibleRows)
{
    if (move == HexMove.none || v.active == false)
        return false;

    bool editable = hex_editable(v);
    size_t total = hex_total(v);
    // Editable: caret may sit on the append slot.
    long caretMax = editable ? cast(long) total : cast(long) total - 1;
    if (caretMax < 0)
        return false;

    long dst = cast(long) v.cursor;
    bool low = v.editLow;
    int page = max(1, (visibleRows - 1) * cols);
    // Row moves go by cells. Landing on a gap takes the byte beyond it, so the
    // caret never sticks.
    long cell = hex_cell_of(v, dst);

    // Byte-wise moves reset to the high nibble.
    final switch (move)
    {
    case HexMove.none:     break;
    case HexMove.viewUp:   v.topRow -= 1; break;
    case HexMove.viewDown: v.topRow += 1; break;
    case HexMove.up:       dst = hex_snap(v, cell - cols, true); low = false; break;
    case HexMove.down:     dst = hex_snap(v, cell + cols, false); low = false; break;
    case HexMove.pageUp:   dst = hex_snap(v, cell - page, true); low = false; break;
    case HexMove.pageDown: dst = hex_snap(v, cell + page, false); low = false; break;
    case HexMove.home:     dst = hex_snap(v, cell - cell % cols, false); low = false; break;
    case HexMove.end:      dst = hex_snap(v, cell + (cols - 1) - cell % cols, true); low = false; break;
    case HexMove.top:      dst = 0; low = false; break;
    case HexMove.bottom:   dst = caretMax; low = false; break;
    // A nibble when editing, a byte when extending or read-only.
    case HexMove.left, HexMove.right:
        int step = move == HexMove.left ? -1 : 1;
        if (editable && extend == false)
        {
            // The append slot has only a high nibble: cap at caretMax * 2.
            long nib = clamp(dst * 2 + (low ? 1 : 0) + step, 0L, caretMax * 2);
            dst = nib / 2;
            low = (nib & 1) != 0;
        }
        else
        {
            dst += step;
            low = false;
        }
        break;
    }

    dst = clamp(dst, 0L, caretMax);
    if (cast(size_t) dst == v.cursor && low == v.editLow)
        return false;
    hex_end_typing(v);
    v.cursor  = cast(size_t) dst;
    v.editLow = low;
    if (extend == false)
        v.anchor = v.cursor;
    hex_reveal(v, v.cursor, cols, visibleRows);
    return true;
}

unittest
{
    HexView v;
    v.data = new ubyte[100];
    v.active = true;
    assert(hex_step(v, HexMove.down, false, 16, 4));
    assert(v.cursor == 16 && v.anchor == 16);
    assert(hex_step(v, HexMove.end, true, 16, 4));
    assert(v.cursor == 31 && v.anchor == 16);
    assert(hex_step(v, HexMove.bottom, false, 16, 4));
    assert(v.cursor == 99); // read-only: last byte, no append slot
    assert(hex_step(v, HexMove.right, false, 16, 4) == false);
    assert(hex_step(v, HexMove.pageUp, false, 16, 4));
    assert(v.cursor == 99 - 3 * 16);
    v.active = false;
    assert(hex_step(v, HexMove.top, false, 16, 4) == false);
}

/// Step edit history through undoFn (`redo` false) or redoFn, moving the caret
/// to the change. True if something was undone or redone.
bool hex_history(ref HexView v, bool redo, int cols, int visibleRows)
{
    if (v.readOnly || v.active == false)
        return false;
    HexUndoFn fn = redo ? v.redoFn : v.undoFn;
    if (fn is null)
        return false;

    hex_end_typing(v);
    long at = fn(v.writeUser);
    if (at < 0)
        return false;

    // The hooks update dataSize.
    size_t total = hex_total(v);
    if (cast(size_t) at > total)
        at = cast(long) total;
    v.cursor  = cast(size_t) at;
    v.anchor  = v.cursor;
    v.editLow = false;
    hex_reveal(v, v.cursor, cols, visibleRows);
    return true;
}

/// Whether all write hooks are set.
bool hex_editable(ref const(HexView) v)
{
    return v.readOnly == false && v.locked == false &&
        v.replaceFn && v.insertFn && v.removeFn;
}

/// Apply a typed nibble at the caret, per mode. Keeps dataSize current.
void hex_edit_nibble(ref HexView v, int nib, int cols, int visibleRows)
{
    long pos = cast(long) v.cursor;
    if (v.typing == false && v.groupFn)
    {
        v.typing = true;
        v.groupFn(true, v.writeUser);
    }

    if (v.editLow == false)
    {
        // Insert mode, empty document, or caret at EOF: insert a byte. Else overwrite,
        // keeping the low nibble.
        if (v.insertMode || v.cursor >= hex_total(v))
        {
            v.editByte = cast(ubyte)(nib << 4);
            v.insertFn(pos, v.editByte, v.writeUser);
            if (v.readFn) ++v.dataSize;
        }
        else
        {
            ubyte cur = hex_byte(v, v.cursor);
            v.editByte = cast(ubyte)((nib << 4) | (cur & 0x0f));
            v.replaceFn(pos, v.editByte, v.writeUser);
        }
        v.editLow = true;
    }
    else
    {
        // Low nibble: combine with the high, then advance.
        v.editByte = cast(ubyte)((v.editByte & 0xf0) | nib);
        v.replaceFn(pos, v.editByte, v.writeUser);
        v.editLow = false;
        if (cast(long) v.cursor + 1 <= cast(long) hex_total(v))
            ++v.cursor;
        v.anchor = v.cursor;
        hex_reveal(v, v.cursor, cols, visibleRows);
    }
}

/// Delete the selection or one byte. `back`: Backspace, else Delete.
void hex_delete(ref HexView v, bool back, int cols, int visibleRows)
{
    hex_end_typing(v);
    size_t total = hex_total(v);
    if (total == 0)
        return;

    size_t low  = hex_sel_low(v);
    size_t high = hex_sel_high(v);

    if (low != high) // range: drop all
    {
        long len = cast(long)(high - low + 1);
        if (high >= total) len = cast(long) total - cast(long) low; // exclude the append slot
        v.removeFn(cast(long) low, len, v.writeUser);
        if (v.readFn) v.dataSize -= len;
        v.cursor = low;
    }
    else if (back)
    {
        if (v.cursor == 0)
            return;
        --v.cursor;
        v.removeFn(cast(long) v.cursor, 1, v.writeUser);
        if (v.readFn) --v.dataSize;
    }
    else // Delete
    {
        if (v.cursor >= total) // append slot: nothing to delete
            return;
        v.removeFn(cast(long) v.cursor, 1, v.writeUser);
        if (v.readFn) --v.dataSize;
    }

    v.anchor  = v.cursor;
    v.editLow = false;
    hex_reveal(v, v.cursor, cols, visibleRows);
}

// A typing run undoes in one step. Caret moves and deletes end it.
unittest
{
    import ddhx.document.memory : MemoryDocument;
    import ddhx.editor.base : IDocumentEditor;
    import ddhx.editor.piecev5 : PieceV5DocumentEditor;

    static IDocumentEditor ed(void* user) { return cast(IDocumentEditor) user; }
    static ubyte[] read(long pos, ubyte[] buf, void* user) { return ed(user).view(pos, buf); }
    static void put(long pos, ubyte b, void* user) { ed(user).replace(pos, &b, 1); }
    static void add(long pos, ubyte b, void* user) { ed(user).insert(pos, &b, 1); }
    static void cut(long pos, long len, void* user) { ed(user).remove(pos, len); }
    static void group(bool open, void* user)
    {
        if (open)
            ed(user).beginGroup();
        else
            ed(user).endGroup();
    }

    IDocumentEditor editor = new PieceV5DocumentEditor().open(
        new MemoryDocument(cast(const(ubyte)[]) "ABCDEFGH"));
    ubyte[16] buf;
    const(ubyte)[] bytes() { return editor.view(0, buf[]); }

    HexView v = { active: true, insertMode: true };
    v.readFn    = &read;
    v.readUser  = cast(void*) editor;
    v.replaceFn = &put;
    v.insertFn  = &add;
    v.removeFn  = &cut;
    v.groupFn   = &group;
    v.writeUser = cast(void*) editor;
    v.dataSize  = editor.size();

    // Insert "11 22 33", then overwrite F with 44 after a caret jump
    foreach (int nib; [ 1, 1, 2, 2, 3 ])
        hex_edit_nibble(v, nib, 16, 4);
    assert(hex_split(v).typing == false, "the run stays with the source panel");
    hex_edit_nibble(v, 3, 16, 4);
    hex_set_caret(v, 8);
    v.insertMode = false;
    hex_edit_nibble(v, 4, 16, 4);
    hex_edit_nibble(v, 4, 16, 4);
    assert(bytes() == "\x11\x22\x33ABCDE\x44GH");
    hex_delete(v, true, 16, 4); // Backspace: its own step
    assert(bytes() == "\x11\x22\x33ABCDEGH");

    assert(editor.undo() >= 0);
    assert(bytes() == "\x11\x22\x33ABCDE\x44GH");
    assert(editor.undo() >= 0);
    assert(bytes() == "\x11\x22\x33ABCDEFGH");
    assert(editor.undo() >= 0);
    assert(bytes() == "ABCDEFGH");
    assert(editor.undo() < 0);
}

/// Scroll the caret into view after a keyboard move. The grid re-clamps.
/// Horizontally reveals the hex pair right of the pinned offset column,
/// scrolling fully left if it fits there.
void hex_reveal(ref HexView v, size_t cursor, int cols, int visibleRows)
{
    long cell = hex_cell_of(v, cast(long) cursor);
    long row = cell / cols;
    if (row < v.topRow)
        v.topRow = row;
    else if (row >= v.topRow + visibleRows)
        v.topRow = row - visibleRows + 1;

    int start = hex_col_for(v.gridLay, cast(int)(cell % cols));
    int end = start + 2;
    int pin = v.gridLay.hexStart;
    if (start - pin < v.leftCol)
        v.leftCol = end <= v.visCols ? 0 : start - pin;
    else if (end - v.leftCol > v.visCols)
        v.leftCol = end - v.visCols;
}

unittest
{
    HexView v;
    v.data = new ubyte[64];
    hex_reveal(v, 15, 16, 4); // nothing measured yet
    assert(v.leftCol == 0);

    v.gridLay = hex_layout(8, 16, 1);
    v.visCols = 20;
    hex_reveal(v, 15, 16, 4);
    assert(v.leftCol == hex_col_for(v.gridLay, 15) + 2 - 20); // minimal scroll
    hex_reveal(v, 14, 16, 4);
    assert(v.leftCol == hex_col_for(v.gridLay, 15) + 2 - 20); // already visible
    hex_reveal(v, 3, 16, 4);
    assert(v.leftCol == hex_col_for(v.gridLay, 3) - v.gridLay.hexStart); // past the pin
    hex_reveal(v, 0, 16, 4);
    assert(v.leftCol == 0); // fits from the left
}

/// Bytes `at .. at + len` from the cached window, or null if not fully cached.
public const(ubyte)[] hex_cached(ref const(HexView) v, size_t at, size_t len)
{
    if (v.readFn is null)
        return at + len <= v.data.length ? v.data[at .. at + len] : null;
    if (at < v.windowStart || at + len > v.windowStart + v.windowLen ||
        v.revision is null || v.windowRev != *v.revision || v.windowUser != v.readUser)
        return null;
    return v.windowBuf[at - v.windowStart .. at - v.windowStart + len];
}

/// Keep the window covering visible rows plus a screen of slack each side,
/// page-aligned. Reread only when visible rows leave it or the revision
/// changes. No-op for in-memory data.
void hex_fill_window(ref HexView v, int bodyH, long topRow, int rowH, int cols)
{
    if (v.readFn is null)
        return;

    size_t total = hex_total(v);
    long rows  = (hex_cell_count(v) + cols - 1) / cols;

    long firstRow = max(topRow, 0);
    long lastRow  = min(topRow + bodyH / rowH, rows - 1);
    if (lastRow < firstRow)
    {
        v.windowLen = 0;
        return;
    }

    size_t start = cast(size_t) hex_snap(v, firstRow * cols, false);
    size_t end   = cast(size_t) hex_snap(v, (lastRow + 1) * cols, false);
    if (end > total)
        end = total;
    if (end <= start) // only gaps
        return;
    size_t need = end - start;

    if (v.revision && v.windowRev == *v.revision && v.windowUser == v.readUser &&
        start >= v.windowStart && end <= v.windowStart + v.windowLen)
        return;

    enum size_t ALIGN = 4096;
    size_t lo = (start > need ? start - need : 0) & ~(ALIGN - 1);
    size_t hi = (end + need + ALIGN - 1) & ~(ALIGN - 1);
    if (hi > total)
        hi = total;
    if (v.windowBuf.length < hi - lo)
        v.windowBuf.length = hi - lo;

    ubyte[] got = v.readFn(cast(long) lo, v.windowBuf[0 .. hi - lo], v.readUser);
    v.windowStart = lo;
    v.windowLen   = got.length;
    v.windowRev   = v.revision ? *v.revision : 0;
    v.windowUser  = v.readUser;
}

unittest
{
    static int reads;
    static ubyte[] fill(long pos, ubyte[] buf, void*)
    {
        ++reads;
        foreach (i, ref ubyte b; buf)
            b = cast(ubyte)(pos + i);
        return buf;
    }

    uint rev;
    HexView v;
    v.readFn   = &fill;
    v.revision = &rev;
    v.dataSize = 1 << 20;
    int bodyH = 10 * 16; // ten rows of 16

    hex_fill_window(v, bodyH, 1000, 16, 16);
    assert(reads == 1);
    assert(v.windowStart % 4096 == 0);
    hex_fill_window(v, bodyH, 1001, 16, 16); // small scroll stays inside
    assert(reads == 1);
    assert(hex_cached(v, 1001 * 16, 4) == [0x90, 0x91, 0x92, 0x93]); // 0x3e90

    ++rev; // edit
    assert(hex_cached(v, 1001 * 16, 1) is null);
    hex_fill_window(v, bodyH, 1001, 16, 16);
    assert(reads == 2);

    hex_fill_window(v, bodyH, 50_000, 16, 16); // far away
    assert(reads == 3);
    assert(hex_cached(v, 0, 1) is null);
}

/// Wash for minimap cell `index` of `cells` over `total` bytes, alpha 0 for
/// none. Same priority as hex_draw_row (selection over hook wash). Queries the
/// whole span, so tiny marks show. Lifted like outlines: the ribbon has no
/// glyphs to keep readable.
Color hex_map_wash(ref const(HexView) v, long index, int cells, long total)
{
    long start = index * total / cells;
    long end   = (index + 1) * total / cells;
    if (end <= start) // as in hex_build_minimap
        end = start + 1;

    size_t selLow  = hex_sel_low(v);
    size_t selHigh = hex_sel_high(v);
    if (v.active && selLow != selHigh && cast(long) selHigh >= start && cast(long) selLow < end)
        return hex_wash_edge(v.colors.selection, v.colors.canvas);

    if (v.backSpanFn is null)
        return Color(0, 0, 0, 0);

    Color wash = v.backSpanFn(start, end - start, cast(void*) v.backUser);
    return wash.a ? hex_wash_edge(wash, v.colors.canvas) : wash;
}

/// Set `first` and `last` to the bytes under ribbon row `row` of `rows`, gaps
/// skipped as the ribbon draws them. False if the row holds only gaps or is
/// out of range.
bool hex_map_span(ref const(HexView) v, long row, int rows, out long first, out long last)
{
    long count = hex_cell_count(v);
    long total = cast(long) hex_total(v);
    if (rows <= 0 || row < 0 || row >= rows || total == 0)
        return false;
    long start = row * count / rows;
    long end   = max((row + 1) * count / rows, start + 1);
    first = hex_snap(v, start, false);
    if (first < 0 || first >= total || hex_cell_of(v, first) >= end)
        return false;
    last = clamp(hex_snap(v, end - 1, true), first, total - 1);
    return true;
}

unittest
{
    HexView v;
    v.data = new ubyte[](1000);
    long first, last;
    assert(hex_map_span(v, 0, 10, first, last) && first == 0 && last == 99);
    assert(hex_map_span(v, 9, 10, first, last) && first == 900 && last == 999);
    assert(hex_map_span(v, 10, 10, first, last) == false);

    // More rows than bytes: rows share a byte.
    v.data = new ubyte[](4);
    assert(hex_map_span(v, 5, 10, first, last) && first == 2 && last == 2);

    v.data = null;
    assert(hex_map_span(v, 0, 10, first, last) == false);
}

unittest
{
    enum int CELLS = 176;

    HexView v;
    v.data   = cast(const(ubyte)[]) "0123456789abcdef\x00\x01";
    v.active = true;
    v.anchor = 0;
    v.cursor = 1; // two bytes at the head
    long total = cast(long) v.data.length;

    // One run, no gaps between selected cells.
    int runs;
    bool prev;
    foreach (int c; 0 .. CELLS)
    {
        bool washed = hex_map_wash(v, c, CELLS, total).a != 0;
        if (washed && prev == false)
            ++runs;
        prev = washed;
    }
    assert(runs == 1);
    assert(hex_map_wash(v, 0, CELLS, total).a != 0);
}

/// Build every minimap color at once from `v.data`, sampling each segment with
/// a fixed budget. For panels without readFn.
void hex_build_minimap(ref HexView v, int cells)
{
    size_t total = hex_total(v);
    if (v.mapForSize == total && v.mapForCells == cells && v.mapForStamp == v.colorStamp &&
        v.mapForMode == v.mapMode && v.mapCells.length == cast(size_t) cells)
        return;

    v.mapCells.length = cells;
    v.mapForSize  = total;
    v.mapForCells = cells;
    v.mapForStamp = v.colorStamp;
    v.mapForMode  = v.mapMode;

    int probe = hex_map_probe(v.mapMode);
    if (v.mapProbe.length < probe)
        v.mapProbe.length = probe;
    ubyte[] cell = v.mapProbe[0 .. probe];

    ushort[MINIMAP_SAMPLES] got;
    for (int c; c < cells; ++c)
    {
        for (int k; k < MINIMAP_SAMPLES; ++k)
        {
            long pos;
            ubyte[] slot = hex_map_slot(cell, c, k, cells, cast(long) total, v.mapMode, pos);
            got[k] = slot.length ? cast(ushort) hex_probe(v, pos, slot).length : 0;
        }
        v.mapCells[c] = hex_map_color(v, cell, got, MINIMAP_SAMPLES, c, cells, cast(long) total, v.mapMode);
    }
}

/// Bytes sampled per minimap cell in `mode`.
int hex_map_probe(HexMapMode mode)
{
    return mode == HexMapMode.entropy ? MINIMAP_ENTROPY_PROBE : MINIMAP_PROBE;
}

/// Slot in `cell` (one cell's probe bytes for `mode`) for sample `k` of
/// minimap cell `c` of `cells` over `total` bytes, empty if the cell has no
/// such sample. Its document offset goes to `pos`.
inout(ubyte)[] hex_map_slot(inout(ubyte)[] cell, int c, int k, int cells, long total, HexMapMode mode,
    out long pos)
{
    int probe = hex_map_probe(mode);
    long start = c * total / cells;
    long end   = (c + 1) * total / cells;
    // More cells than bytes: empty spans use the byte at `start`, else uncolored
    // cells stripe the ribbon.
    long span = end > start ? end - start : 1;
    if (span <= probe) // whole span as the first sample
    {
        // A few bytes always count low, so entropy reads a full probe around
        // the span instead.
        if (mode == HexMapMode.entropy)
        {
            span  = min(total, probe);
            start = clamp((start + end) / 2 - span / 2, 0, total - span);
        }
        pos = start;
        return k == 0 ? cell[0 .. cast(size_t) span] : cell[0 .. 0];
    }

    // Spread over the segment, first read at its head.
    int slot = probe / MINIMAP_SAMPLES;
    pos = start + k * span / MINIMAP_SAMPLES;
    return cell[k * slot .. (k + 1) * slot];
}

unittest
{
    ubyte[MINIMAP_ENTROPY_PROBE] cell;
    long pos;

    // Big segments: four slots spread over each.
    assert(hex_map_slot(cell[], 1, 2, 4, 40_000, HexMapMode.classes, pos).length == MINIMAP_PROBE / 4);
    assert(pos == 15_000);
    assert(hex_map_slot(cell[], 1, 2, 4, 40_000, HexMapMode.entropy, pos).length == MINIMAP_ENTROPY_PROBE / 4);
    assert(pos == 15_000);

    // Small segments: classes keep the span, entropy widens around it, clamped
    // to the document.
    assert(hex_map_slot(cell[], 5, 0, 10, 100, HexMapMode.classes, pos).length == 10);
    assert(pos == 50);
    assert(hex_map_slot(cell[], 5, 0, 10, 100, HexMapMode.entropy, pos).length == 100);
    assert(pos == 0);
    assert(hex_map_slot(cell[], 9, 0, 10, 4000, HexMapMode.entropy, pos).length == MINIMAP_ENTROPY_PROBE);
    assert(pos == 4000 - MINIMAP_ENTROPY_PROBE);
    assert(hex_map_slot(cell[], 5, 0, 10, 4000, HexMapMode.entropy, pos).length == MINIMAP_ENTROPY_PROBE);
    assert(pos == 2200 - MINIMAP_ENTROPY_PROBE / 2);
    assert(hex_map_slot(cell[], 5, 1, 10, 4000, HexMapMode.entropy, pos).length == 0);
}

/// Color of minimap cell `c` in `mode` from its first `samples` samples in
/// `cell`, `got` holding the bytes read per sample.
Color hex_map_color(ref const(HexView) v, const(ubyte)[] cell, const(ushort)[] got,
    int samples, int c, int cells, long total, HexMapMode mode)
{
    if (mode == HexMapMode.entropy)
    {
        uint[256] counts;
        for (int k; k < samples; ++k)
        {
            long pos;
            const(ubyte)[] slot = hex_map_slot(cell, c, k, cells, total, mode, pos);
            foreach (ubyte b; slot[0 .. got[k]])
                ++counts[b];
        }
        double bits = hex_entropy(counts);
        return bits < 0 ? Color(0, 0, 0, 0) : hex_entropy_color(v.colors, bits);
    }

    HexVotes votes;
    for (int k; k < samples; ++k)
    {
        long pos;
        const(ubyte)[] slot = hex_map_slot(cell, c, k, cells, total, mode, pos);
        votes.add(v, slot[0 .. got[k]], pos);
    }
    return votes.best();
}

/// Shannon entropy in bits per byte of a byte histogram, Miller-Madow
/// corrected so small samples don't read low, or -1 if empty.
double hex_entropy(ref const(uint[256]) counts)
{
    import std.math : log2;

    ulong n;
    int seen;
    foreach (uint k; counts)
    {
        n += k;
        if (k)
            ++seen;
    }
    if (n == 0)
        return -1;

    double bits = 0;
    foreach (uint k; counts)
    {
        if (k == 0)
            continue;
        double p = cast(double) k / n;
        bits -= p * log2(p);
    }
    // 1 / (2 ln 2) bits per extra symbol.
    bits += (seen - 1) / (2 * n * 0.6931471805599453);
    return min(bits, 8);
}

unittest
{
    uint[256] counts;
    assert(hex_entropy(counts) == -1);

    counts[0] = 1000; // padding
    assert(hex_entropy(counts) == 0);

    counts[] = 4; // every byte as often
    assert(hex_entropy(counts) == 8);

    counts[] = 0;
    counts[0 .. 64] = 4; // 64 symbols, 6 bits, nudged up by the correction
    double bits = hex_entropy(counts);
    assert(bits > 6 && bits < 6.2);
}

/// Ramp color of `bits` (0 to 8) of entropy per byte: low, mid, high stops.
/// Cubed first, so code (about 6 bits) and compressed data (near 8) differ.
Color hex_entropy_color(ref const(HexColors) colors, double bits)
{
    double t = clamp(bits / 8, 0.0, 1.0);
    t = t * t * t;
    return t < 0.5 ?
        hex_mix(colors.entropyLow, colors.entropyMid, t * 2) :
        hex_mix(colors.entropyMid, colors.entropyHigh, t * 2 - 1);
}

/// Color `t` (0 to 1) of the way from `a` to `b`, opaque.
Color hex_mix(Color a, Color b, double t)
{
    ubyte at(ubyte x, ubyte y)
    {
        return cast(ubyte)(x + (y - x) * t + 0.5);
    }
    return Color(at(a.r, b.r), at(a.g, b.g), at(a.b, b.b), 255);
}

unittest
{
    HexColors colors;
    assert(hex_coleq(hex_entropy_color(colors, 0), colors.entropyLow));
    assert(hex_coleq(hex_entropy_color(colors, 8), colors.entropyHigh));
    assert(hex_coleq(hex_entropy_color(colors, 8 * 0.5 ^^ (1.0 / 3)), colors.entropyMid));

    Color mid = hex_mix(Color(0, 100, 200, 255), Color(200, 100, 0, 255), 0.5);
    assert(hex_coleq(mid, Color(100, 100, 100, 255)));
}

/// Reads minimap samples on its own thread so the ribbon fills without the UI
/// waiting on the disk. A first pass reads one sample per cell, a second the
/// rest. Only reads: colors are picked on the UI thread (hex_map_update), since
/// color hooks touch UI state.
final class HexMapReader
{
    HexReadFn readFn;   /// Byte source, called from the reader thread.
    void* readUser;     /// Forwarded to readFn.
    long total;         /// Document size at start.
    uint rev;           /// Owner's edit counter at start.
    int cells;          /// Cell count at start.
    HexMapMode mode;    /// Shading at start, sets the probe size.
    ubyte[] samples;    /// Probe bytes per cell, see hex_map_probe.
    ushort[] got;       /// Bytes read per sample, MINIMAP_SAMPLES per cell.
    shared int coarse;  /// Cells with their first sample in.
    shared int fine;    /// Cells with all samples in.
    shared bool halted; /// Stop request, checked between cells.
    shared bool failed; /// readFn threw, the reader gave up.
    Thread thread;      /// Reader thread.

    /// Whether the reader has finished, stopped or failed.
    bool idle()
    {
        return atomicLoad(fine) >= cells || atomicLoad(halted) || atomicLoad(failed);
    }

    /// Stop and wait out the read in flight.
    void halt()
    {
        atomicStore(halted, true);
        thread.join(false);
    }

    /// Reader thread body.
    private void run()
    {
        MonoTime last = MonoTime.currTime;
        // Tell the UI about new cells, at most every MINIMAP_WAKE, and at the end.
        void progress(bool end)
        {
            if (hexMapWake is null)
                return;
            MonoTime now = MonoTime.currTime;
            if (end == false && now - last < MINIMAP_WAKE)
                return;
            last = now;
            hexMapWake();
        }
        scope (exit)
            if (atomicLoad(halted) == false)
                progress(true);

        try
        {
            for (int c; c < cells; ++c)
            {
                if (atomicLoad(halted))
                    return;
                read(c, 0);
                atomicStore(coarse, c + 1);
                progress(false);
            }
            for (int c; c < cells; ++c)
            {
                if (atomicLoad(halted))
                    return;
                for (int k = 1; k < MINIMAP_SAMPLES; ++k)
                    read(c, k);
                atomicStore(fine, c + 1);
                progress(false);
            }
        }
        catch (Exception)
            atomicStore(failed, true);
    }

    /// Read sample `k` of cell `c` into its slot.
    private void read(int c, int k)
    {
        int probe = hex_map_probe(mode);
        ubyte[] cell = samples[c * probe .. (c + 1) * probe];
        long pos;
        ubyte[] slot = hex_map_slot(cell, c, k, cells, total, mode, pos);
        got[c * MINIMAP_SAMPLES + k] = slot.length ? cast(ushort) readFn(pos, slot, readUser).length : 0;
    }
}

/// Called from a minimap reader thread when cells came in, at most every
/// MINIMAP_WAKE and once more when it ends, so the UI repaints. Null for none,
/// else thread-safe and nothrow.
__gshared void function() nothrow hexMapWake;

/// Shortest time between two hexMapWake calls of a reader.
enum MINIMAP_WAKE = 16.msecs;

/// Running minimap readers, for hex_map_release. UI thread only.
HexMapReader[] mapReaders;

/// Start a minimap reader for `cells` cells over `total` bytes in `mode`,
/// reusing the buffers of `old` (stopped) when they fit.
HexMapReader hex_map_start(HexReadFn fn, void* user, long total, uint rev, int cells,
    HexMapMode mode, HexMapReader old)
{
    hex_map_prune();

    HexMapReader r = new HexMapReader;
    r.readFn   = fn;
    r.readUser = user;
    r.total    = total;
    r.rev      = rev;
    r.cells    = cells;
    r.mode     = mode;
    size_t n = cast(size_t) cells;
    size_t probe = hex_map_probe(mode);
    if (old && old.got.length == n * MINIMAP_SAMPLES && old.samples.length == n * probe)
    {
        r.samples = old.samples;
        r.got     = old.got;
    }
    else
    {
        r.samples = new ubyte[](n * probe);
        r.got     = new ushort[](n * MINIMAP_SAMPLES);
    }

    r.thread = new Thread(&r.run);
    r.thread.isDaemon = true; // don't hold up exit
    r.thread.start();
    mapReaders ~= r;
    return r;
}

/// Drop finished and stopped readers from mapReaders.
void hex_map_prune()
{
    size_t n;
    foreach (HexMapReader r; mapReaders)
    {
        if (r.idle() == false)
            mapReaders[n++] = r;
        else
            r.thread.join(false); // done or about to be
    }
    mapReaders.length = n;
}

/// Start, poll or restart the panel's minimap reader and recolor the cells
/// whose samples came in. For panels with readFn. Returns true once every cell
/// has its final color.
bool hex_map_update(ref HexView v, int cells)
{
    long total = cast(long) hex_total(v);
    uint rev   = v.revision ? *v.revision : 0;
    HexMapReader r = v.mapReader;
    // Any edit restarts it: samples read before it may be stale.
    if (r is null || r.total != total || r.rev != rev || r.cells != cells ||
        r.mode != v.mapMode || r.readFn != v.readFn || r.readUser != v.readUser ||
        (atomicLoad(r.halted) && atomicLoad(r.fine) < cells))
    {
        if (r)
            r.halt();
        if (v.mapCells.length != cast(size_t) cells)
            v.mapCells.length = cells; // old colors stay until replaced
        if (r && r.mode != v.mapMode)
            v.mapCells[] = Color(0, 0, 0, 0); // except across shadings
        r = v.mapReader = hex_map_start(v.readFn, v.readUser, total, rev, cells, v.mapMode, r);
        v.mapCoarse   = 0;
        v.mapFine     = 0;
        v.mapForStamp = v.colorStamp;
    }
    if (hexMapWait)
        while (r.idle() == false)
            Thread.sleep(1.msecs);
    if (v.mapForStamp != v.colorStamp) // samples are current, recolor them
    {
        v.mapCoarse   = 0;
        v.mapFine     = 0;
        v.mapForStamp = v.colorStamp;
    }

    // Fine first: coarse can only be ahead of it.
    int probe  = hex_map_probe(r.mode);
    int fine   = atomicLoad(r.fine);
    int coarse = atomicLoad(r.coarse);
    for (int c = max(v.mapCoarse, fine); c < coarse; ++c)
        v.mapCells[c] = hex_map_color(v, r.samples[c * probe .. (c + 1) * probe],
            r.got[c * MINIMAP_SAMPLES .. (c + 1) * MINIMAP_SAMPLES], 1, c, cells, total, r.mode);
    if (coarse > v.mapCoarse)
        v.mapCoarse = coarse;
    for (; v.mapFine < fine; ++v.mapFine)
    {
        int c = v.mapFine;
        v.mapCells[c] = hex_map_color(v, r.samples[c * probe .. (c + 1) * probe],
            r.got[c * MINIMAP_SAMPLES .. (c + 1) * MINIMAP_SAMPLES], MINIMAP_SAMPLES, c, cells, total, r.mode);
    }

    return v.mapFine >= cells || atomicLoad(r.failed);
}

unittest
{
    enum int CELLS = 176; // 600px window, where striping showed

    HexView v;
    v.data = cast(const(ubyte)[]) "0123456789abcdef\x00\x01";
    hex_build_minimap(v, CELLS);

    // All cells colored despite 10x more cells than bytes.
    assert(v.mapCells.length == CELLS);
    foreach (Color c; v.mapCells)
        assert(c.a != 0);

    // In order, ends included.
    assert(hex_coleq(v.mapCells[0], hex_dominant(v, v.data[0 .. 1], 0)));
    assert(hex_coleq(v.mapCells[CELLS - 1],
        hex_dominant(v, v.data[$ - 1 .. $], cast(long) v.data.length - 1)));
}

unittest
{
    // Zero header, text body: a head-only probe would see zeros.
    ubyte[] data = new ubyte[](4096);
    data[256 .. $] = cast(ubyte) 'A';

    HexView v;
    v.data = data;
    hex_build_minimap(v, 1);
    assert(hex_coleq(v.mapCells[0], hex_dominant(v, data[256 .. 257], 256)));
}

unittest
{
    // Padding, then noise: entropy shading tells them apart, class shading
    // repaints when switched.
    ubyte[] data = new ubyte[](64 * 1024);
    uint x = 1;
    foreach (ref ubyte b; data[$ / 2 .. $])
    {
        x = x * 1_103_515_245 + 12_345;
        b = cast(ubyte)(x >> 16);
    }

    HexView v;
    v.data = data;
    hex_build_minimap(v, 4);
    Color zeros = v.mapCells[0];
    v.mapMode = HexMapMode.entropy;
    hex_build_minimap(v, 4);
    assert(hex_coleq(v.mapCells[0], zeros) == false);
    assert(hex_coleq(v.mapCells[0], v.colors.entropyLow));
    assert(hex_coleq(v.mapCells[3], v.colors.entropyHigh) || v.mapCells[3].r > 240);
}

unittest
{
    // Reader thread over a slice. `user` points at it. Slow, so release lands
    // mid-way.
    static ubyte[] readMem(long pos, ubyte[] buf, void* user)
    {
        const(ubyte)[] src = *cast(const(ubyte)[]*) user;
        Thread.sleep(1.msecs);
        if (pos >= src.length)
            return buf[0 .. 0];
        size_t n = min(src.length - cast(size_t) pos, buf.length);
        buf[0 .. n] = src[cast(size_t) pos .. cast(size_t) pos + n];
        return buf[0 .. n];
    }

    enum int CELLS = 16;
    ubyte[] src = new ubyte[](CELLS * 4096);
    foreach (int c; 0 .. CELLS)
        src[c * 4096 + 256 .. (c + 1) * 4096] = cast(ubyte) 'A'; // zero head, text body

    HexView v;
    v.readFn   = &readMem;
    v.readUser = cast(void*) &src;
    v.dataSize = src.length;

    // Released mid-way: stops, and the next update starts over.
    assert(hex_map_update(v, CELLS) == false);
    HexMapReader first = v.mapReader;
    hex_map_release(v.readUser);
    assert(first.idle());
    assert(hex_map_reading() == false);
    assert(hex_map_update(v, CELLS) == false);
    assert(v.mapReader !is first);

    while (hex_map_update(v, CELLS) == false)
        Thread.sleep(1.msecs);
    Color text = hex_dominant(v, src[256 .. 257], 256);
    foreach (Color c; v.mapCells)
        assert(hex_coleq(c, text)); // all samples voted
    assert(hex_map_update(v, CELLS)); // nothing to do

    // An edit, same size: read again, waking the UI on the way and at the end.
    import core.atomic : atomicOp;
    static shared int wakes;
    hexMapWake = function() nothrow { atomicOp!"+="(wakes, 1); };
    scope (exit)
        hexMapWake = null;
    uint rev = 1;
    v.revision = &rev;
    assert(hex_map_update(v, CELLS) == false);
    while (hex_map_update(v, CELLS) == false)
        Thread.sleep(1.msecs);
    v.mapReader.thread.join();
    assert(atomicLoad(wakes) >= 2, "64 reads of 1 ms wake more than once");
    ++rev;
    assert(hex_map_update(v, CELLS) == false);

    // Size change: new reader, old colors kept meanwhile.
    v.dataSize = src.length - 1;
    assert(hex_map_update(v, CELLS) == false);
    assert(hex_coleq(v.mapCells[CELLS - 1], text));
    hex_map_release(v.readUser);
}

/// Read up to buf.length bytes at `pos`. Returns what's available.
ubyte[] hex_probe(ref HexView v, long pos, ubyte[] buf)
{
    if (v.readFn)
        return v.readFn(pos, buf, v.readUser);

    if (pos < 0 || cast(size_t) pos >= v.data.length)
        return buf[0 .. 0];
    size_t p = cast(size_t) pos;
    size_t n = min(v.data.length - p, buf.length);
    buf[0 .. n] = v.data[p .. p + n];
    return buf[0 .. n];
}

/// Color votes over one or more samples, via the panel's scheme so ribbon and
/// grid match. Class only. Washes are added by hex_map_wash.
struct HexVotes
{
    // Few colors from hex_classify. Extras past the cap don't vote.
    Color[8] pal;
    int[8] hits;
    int n;

    /// Count each byte of `chunk`, read at document offset `baseOff`.
    void add(ref const(HexView) v, const(ubyte)[] chunk, long baseOff)
    {
        HexColorFn colorFn = v.colorFn ? v.colorFn : &hex_classify;
        void* user = cast(void*) v.colorUser;

        foreach (i, b; chunk)
        {
            Color c = colorFn(cast(size_t)(baseOff + i), b, user);
            int j;
            for (; j < n; ++j)
                if (hex_coleq(pal[j], c)) { ++hits[j]; break; }
            if (j == n && n < pal.length)
            {
                pal[n]  = c;
                hits[n] = 1;
                ++n;
            }
        }
    }

    /// Most counted color, or transparent if nothing was added.
    Color best() const
    {
        if (n == 0)
            return Color(0, 0, 0, 0);
        int top;
        for (int j = 1; j < n; ++j)
            if (hits[j] > hits[top])
                top = j;
        return pal[top];
    }
}

/// Dominant color of one sample at `baseOff`, transparent if empty.
Color hex_dominant(ref const(HexView) v, const(ubyte)[] chunk, long baseOff)
{
    HexVotes votes;
    votes.add(v, chunk, baseOff);
    return votes.best();
}

/// Whether colors `a` and `b` are the same, alpha included.
bool hex_coleq(Color a, Color b)
{
    return a.r == b.r && a.g == b.g && a.b == b.b && a.a == b.a;
}

unittest
{
    Color a = Color(1, 2, 3, 4);
    assert(hex_coleq(a, Color(1, 2, 3, 4)));
    assert(hex_coleq(a, Color(9, 2, 3, 4)) == false);
    assert(hex_coleq(a, Color(1, 2, 3, 5)) == false); // alpha counts
}

/// Text lane characters for a byte. `scratch` holds single-char results.
const(char)[] hex_text(ref const(HexView) v, ubyte b, char[] scratch)
{
    if (v.textFn)
    {
        const(char)[] s = v.textFn(b, cast(void*) v.textUser);
        if (s.length)
            return s;
    }
    else if (b >= 0x20 && b < 0x7f)
    {
        scratch[0] = cast(char) b;
        return scratch[0 .. 1];
    }

    scratch[0] = '.';
    return scratch[0 .. 1];
}

unittest
{
    static const(char)[] upper(ubyte value, void* user)
    {
        // A set mapping one character and leaving the rest unmapped.
        return value == 'a' ? "A" : null;
    }

    char[1] ch = void;
    HexView v;

    assert(hex_text(v, 'a', ch) == "a");
    assert(hex_text(v, 0, ch) == ".");
    assert(hex_text(v, 0x7f, ch) == ".");

    v.textFn = &upper;
    assert(hex_text(v, 'a', ch) == "A");
    assert(hex_text(v, 'b', ch) == "."); // unmapped
    assert(hex_text(v, 0, ch) == ".");
}

/// Caret box: -1 whole pair (read-only), 0 high nibble, 1 low. Like GHex.
int hex_caret_nib(ref const(HexView) v)
{
    if (hex_editable(v) == false)
        return -1;
    return v.editLow ? 1 : 0;
}

/// Outline color of wash `c`: brighter on a dark `canvas`, darker on a light
/// one. Scaled, not blended to white or black, to keep the hue.
Color hex_wash_edge(Color c, Color canvas)
{
    bool light = (canvas.r * 30 + canvas.g * 59 + canvas.b * 11) / 100 >= 128;
    return Color(hex_lift(c.r, light), hex_lift(c.g, light), hex_lift(c.b, light), 255);
}

/// Channel `v` scaled by WASH_EDGE_LIFT, up or (`down`) down, clamped.
ubyte hex_lift(ubyte v, bool down)
{
    int n = down ? v * 100 / WASH_EDGE_LIFT : v * WASH_EDGE_LIFT / 100;
    return cast(ubyte) min(n, 255);
}

unittest
{
    enum Color BLACK = Color(0, 0, 0, 255);
    enum Color WHITE = Color(255, 255, 255, 255);
    // Clamps instead of wrapping.
    assert(hex_coleq(hex_wash_edge(Color(125, 85, 22, 255), BLACK), Color(250, 170, 44, 255)));
    assert(hex_coleq(hex_wash_edge(Color(200, 0, 0, 128), BLACK), Color(255, 0, 0, 255)));
    // Darker on a light canvas.
    assert(hex_coleq(hex_wash_edge(Color(250, 170, 44, 255), WHITE), Color(125, 85, 22, 255)));
}

