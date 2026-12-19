/// Hex panel node for dentrite: header, offset column, byte lanes and the
/// minimap or scrollbar, drawn from a hexview model.
///
/// Geometry is in whole logical pixels, the same math as hexview's layout and
/// hit functions. Paint and input work in node coordinates, see `ox`/`oy`.
/// Authors: dd86k <dd@dax.moe>
module hexgrid;

import core.time : MonoTime, msecs;
import std.algorithm.comparison : clamp, max, min;
import std.format : format;
import std.math : PI, abs, ceil, cos, isFinite, round, sin;

import dentrite.draw : DrawList;
import dentrite.geom : Color, Point, Rect, Size;
import dentrite.node;
import dentrite.signals : Signal, effect;
import dentrite.text : Features, FontKind, FontFile, ShapedRun, TextSystem;

import address : address_digit;
import hexview;

/// Look of the grid, theme section `[hex]`. Colors come from HexView.colors.
struct HexStyle
{
    enum section = "hex"; /// theme section
    float size = 14;      /// font size
}

/// Font features for the grid: no code ligatures, slashed zero.
private enum Features HEX_FEATURES = Features.noContextual | Features.slashedZero;

/// Two-digit strings in `radix` for 0 to `n` - 1.
private string[] hex_pairs(uint radix, uint n)
{
    string[] r;
    foreach (uint i; 0 .. n)
        r ~= [HEX_DIGITS[i / radix], HEX_DIGITS[i % radix]];
    return r;
}

/// Byte pairs and hex header labels, 00 to ff.
private immutable string[] HEX_PAIRS = hex_pairs(16, 256);
/// Decimal header labels, 00 to 99.
private immutable string[] DEC_PAIRS = hex_pairs(10, 100);
/// Octal header labels, 00 to 77.
private immutable string[] OCT_PAIRS = hex_pairs(8, 64);

/// What a held button drags.
private enum Drag
{
    none,      /// nothing
    select,    /// selection, press in the grid
    minimap,   /// view position, press on the minimap
    scrollbar, /// thumb, press on the plain scrollbar
}

/// Interval of the edge scrolling timer, and of the minimap one with no
/// hexMapWake.
private enum TICK = 16.msecs;

/// Hex panel over a HexView kept by the owner. Repaints when `stamp` changes,
/// so the owner bumps it after changing the view from outside.
final class HexGrid : Node
{
    HexView* view; /// model, kept by the owner, see setView
    /// Key handler run before the grid's own keys, such as the key bindings.
    /// True if it took the key.
    bool delegate(ref const KeyEvent) keyFirst;
    /// Ditto, for typed text.
    bool delegate(string) textFirst;
    /// Tooltip text for byte `at`, such as its structure field, or null.
    string delegate(long at) byteTip;

    private int charW = 1;      // glyph advance
    private int rowH = 1;       // row height
    private float ascent = 0;   // baseline below the row top
    private float fontSize = 0; // HexStyle.size at measure
    private uint metricsFor = uint.max; // tree.styleVersion at measure
    private float pppFor = 0;   // tree.ppp at measure

    private ShapedRun[256] pairRuns; // byte pairs
    private ShapedRun[16] digitRuns; // offset digits
    private ShapedRun[256] textRuns; // text lane, per byte value
    private string[256] textFor;     // text lane strings shaped
    private ShapedRun labelRun;      // text lane header
    private string labelFor;         // its text
    private ShapedRun offsetRun;     // "offset" header
    private ShapedRun gapRun;        // gap cell, hex lane

    // From sync(), node coordinates. The header row is on top, the body under
    // it, the strip right of the body.
    private HexLayout lay;
    private int cols = 16;
    private long rows;
    private long maxTop;
    private int visibleRows = 1;
    private int bodyW;
    private int bodyH;
    private int stripW;

    private Drag drag;        // what the held button drags
    private int dragX, dragY; // pointer during the drag, node coordinates
    private long tipAt = -1;  // byte of tipText, -1 to ask byteTip again
    private string tipText;   // byteTip of tipAt
    private long mapTipRow = -1; // ribbon row of mapTipText, -1 to format again
    private string mapTipText;   // byte range of mapTipRow
    private float wheelY = 0; // sub-row wheel remainder, logical pixels
    private float wheelX = 0; // sub-glyph wheel remainder

    // Set during paint: draw list and node origin in the window.
    private DrawList* list;
    private float ox = 0, oy = 0;

    /// Creates a panel over `view`, repainting when `stamp` changes. The binding
    /// effect belongs to the current owner.
    this(HexView* view, Signal!uint stamp)
    {
        this.view = view;
        interactive = true;
        focusable = true;
        textInput = true;
        repaintBoundary = true;
        cursor = CursorShape.text;
        if (stamp !is null)
            effect(() { stamp.get; markNeedsPaint(); });
    }

    /// Show `v` from now on.
    void setView(HexView* v)
    {
        if (v is view)
            return;
        onDetach(); // drop a drag on the old view
        view = v;
        markNeedsPaint();
    }

    /// Run the move hex_move queued and take the focus takeFocus asks for. Call
    /// after commands change the view. The focus waits while a popup holds the
    /// keys, such as an unsaved changes question.
    void applyQueued()
    {
        HexView* v = view;
        if (v.takeFocus && tree !is null && tree.services !is null &&
            tree.root.holdsKeys(tree.services.focused) == false)
        {
            v.takeFocus = false;
            tree.services.setFocus(this);
        }
        if (v.move == HexMove.none || size.w <= 0)
            return;
        sync();
        hex_step(*v, v.move, v.moveExtend, cols, visibleRows);
        v.move = HexMove.none;
        markNeedsPaint();
    }

    /// Fills what it is offered.
    protected override Size performLayout(Constraints c)
    {
        float w = isFinite(c.maxW) ? c.maxW : 640;
        float h = isFinite(c.maxH) ? c.maxH : 480;
        return c.constrain(Size(w, h));
    }

    /// Font metrics and shaped runs, again after a theme or scale change.
    private void measure()
    {
        if (tree is null || (metricsFor == tree.styleVersion && pppFor == tree.ppp))
            return;
        HexStyle s = tree.style!HexStyle();
        TextSystem ts = tree.text;
        fontSize = s.size;
        charW  = max(1, cast(int) ceil(ts.measure(FontKind.mono, fontSize, "0", HEX_FEATURES)));
        rowH   = max(1, cast(int) ceil(ts.lineHeight(FontKind.mono, fontSize)));
        ascent = ts.ascent(FontKind.mono, fontSize);
        foreach (size_t i; 0 .. 256)
            pairRuns[i] = shape(HEX_PAIRS[i]);
        foreach (size_t i; 0 .. 16)
            digitRuns[i] = shape(HEX_PAIRS[i][1 .. 2]);
        offsetRun = shape("offset");
        gapRun = shape("??");
        textFor[] = null;
        labelFor = null;
        metricsFor = tree.styleVersion;
        pppFor = tree.ppp;
    }

    /// `s` shaped in the grid font.
    private ShapedRun shape(string s)
    {
        return tree.text.shape(FontKind.mono, fontSize, s, HEX_FEATURES);
    }

    /// Fits the model to the node size: columns, visible rows, scroll range.
    private void sync()
    {
        measure();
        HexView* v = view;
        size_t total = hex_total(*v);

        stripW = v.minimap ? clamp(v.minimapWidth, MINIMAP_WIDTH_MIN, MINIMAP_WIDTH_MAX) : SCROLLBAR_WIDTH;
        bodyW = max(0, cast(int) size.w - stripW);
        bodyH = max(0, cast(int) size.h - rowH);

        // Fitted with the widest offset (last byte), so it can't overflow.
        if (v.autoColumns && bodyW > 0)
            v.columns = hex_fit_columns(bodyW, charW,
                hex_fit_digits(cast(ulong)(v.baseAddress + total), v.offsetDigits, v.offsetBase));
        cols = v.columns > 0 ? v.columns : 16;
        rows = (hex_cell_count(*v) + cols - 1) / cols;

        // Widen for the last row's offset, else large offsets lose digits.
        long lastRowOff = v.baseAddress + (rows > 0 ? (rows - 1) * cols : 0);
        lay = hex_layout(hex_fit_digits(cast(ulong) lastRowOff, v.offsetDigits, v.offsetBase), cols, charW);

        visibleRows = max(1, bodyH / rowH);
        // Editable with a full last row: the append slot needs its own row.
        long scrollRows = hex_editable(*v) ? max(rows, hex_cell_of(*v, cast(long) total) / cols + 1) : rows;
        maxTop = scrollRows > visibleRows ? scrollRows - visibleRows : 0;

        v.visRows   = visibleRows;
        v.bodyY     = cast(int) bounds.y + rowH;
        v.rowHeight = rowH;
        v.bodyW     = bodyW;
        v.visCols   = bodyW / charW;
        v.gridLay   = lay;
        clampScroll();
    }

    /// Keeps the scroll position in range.
    private void clampScroll()
    {
        view.topRow  = clamp(view.topRow, 0L, maxTop);
        view.leftCol = clamp(view.leftCol, 0, max(0, lay.totalCols - view.visCols));
    }

    /// Asks for `tick` after the next interval.
    private void schedule()
    {
        if (tree !is null)
            tree.callAt(this, MonoTime.currTime + TICK, &tick);
    }

    /// Edge scrolling while a drag holds past the grid, minimap progress with no
    /// hexMapWake.
    private void tick()
    {
        if (drag == Drag.select)
            dragTo(dragX, dragY);
        markNeedsPaint(); // the minimap polls its reader in paint
    }

    //
    // Paint
    //

    /// Header, rows, strip.
    override void paint(ref PaintContext ctx, Point origin)
    {
        sync();
        tipAt = -1; // the model changed, the field under the pointer may too
        mapTipRow = -1;
        HexView* v = view;
        list = ctx.list;
        ox = origin.x;
        oy = origin.y;
        scope (exit)
            list = null;

        fill(0, 0, cast(int) size.w, cast(int) size.h, v.colors.canvas);
        list.pushClip(Rect(ox, oy, size.w, size.h));
        paintHeader();
        hex_fill_window(*v, bodyH, v.topRow, rowH, cols);
        list.pushClip(Rect(ox, oy + rowH, bodyW, bodyH));
        paintBody();
        list.popClip();
        if (v.minimap)
            paintMinimap();
        else
            paintScrollbar();
        list.popClip();
    }

    /// Filled rect, node coordinates.
    private void fill(int x, int y, int w, int h, Color c)
    {
        list.rect(Rect(ox + x, oy + y, w, h), c);
    }

    /// One-pixel outline, node coordinates.
    private void box(int x, int y, int w, int h, Color c)
    {
        fill(x + 1, y, w - 2, 1, c);
        fill(x + 1, y + h - 1, w - 2, 1, c);
        fill(x, y, 1, h, c);
        fill(x + w - 1, y, 1, h, c);
    }

    /// `run` with its row top at `y`, node coordinates.
    private void glyphs(ShapedRun run, int x, int y, Color c)
    {
        list.text(run, Point(ox + x, oy + y + ascent), c);
    }

    /// Dim column titles: offset, byte lanes, charset name. The strip under
    /// the header has no column, so labels end before it.
    private void paintHeader()
    {
        HexView* v = view;
        Color dim = v.colors.header;
        int endX = cast(int) size.w - stripW;
        int originX = -v.leftCol * charW;
        int laneX = lay.hexStart * charW; // pinned offset title before it

        if (hex_fits(0, 6, charW, 0, endX))
            glyphs(offsetRun, 0, 0, dim);

        immutable(string)[] labels = v.offsetBase == HexBase.dec ? DEC_PAIRS :
            v.offsetBase == HexBase.oct ? OCT_PAIRS : HEX_PAIRS;
        for (int i; i < cols; ++i)
        {
            int x = originX + hex_col_for(lay, i) * charW;
            if (x + 2 * charW > endX)
                break; // past the edge
            if (hex_fits(x, 2, charW, laneX, endX) == false)
                continue;
            glyphs(shape(labels[i % labels.length]), x, 0, dim);
        }

        const(char)[] label = v.textLabel.length ? v.textLabel : "ascii";
        if (label != labelFor)
        {
            labelFor = label.idup;
            labelRun = shape(labelFor);
        }
        int ax = originX + lay.asciiStart * charW;
        if (hex_fits(ax, cast(int) label.length, charW, laneX, endX))
            glyphs(labelRun, ax, 0, dim);
    }

    /// Offsets and visible rows.
    private void paintBody()
    {
        HexView* v = view;
        size_t total = hex_total(*v);
        int originX = -v.leftCol * charW;
        int laneX = lay.hexStart * charW;
        int endX = bodyW;
        // Lanes scroll under the pinned offset column, clipped so rects stay off
        // it. Starts early: caret and span borders sit outside their glyphs.
        Rect lanes = Rect(ox + laneX - MARGIN_HEX, oy + rowH, max(0, endX - laneX + MARGIN_HEX), bodyH);

        // Empty document: the first offset and a caret.
        if (rows == 0)
        {
            paintOffset(rowH, 0);
            list.pushClip(lanes);
            if (v.active)
                paintCaret(originX, rowH, 0);
            list.popClip();
            return;
        }

        long firstRow = v.topRow;
        long lastRow  = min(v.topRow + bodyH / rowH, rows - 1);

        for (long row = firstRow; row <= lastRow; ++row)
        {
            // First byte of the row. Rows of gaps only have none.
            long at = hex_snap(*v, row * cols, false);
            if (at < cast(long) total && hex_cell_of(*v, at) < (row + 1) * cols)
                paintOffset(rowY(row), at);
        }

        cacheText();
        list.pushClip(lanes);
        for (long row = firstRow; row <= lastRow; ++row)
            paintBack(originX, rowY(row), row);
        // Structure borders over the washes, under the glyphs. Spans cross
        // rows, so they draw once for the whole body.
        if (v.spanFn)
            paintSpans(originX, firstRow, lastRow);
        for (long row = firstRow; row <= lastRow; ++row)
            paintRow(originX, laneX, endX, rowY(row), row);

        // Caret on the append slot is outside every row's range.
        if (v.active && v.cursor == total)
        {
            long cell = hex_cell_of(*v, cast(long) total);
            long row = cell / cols;
            if (row >= firstRow && row <= lastRow + 1)
                paintCaret(originX, rowY(row), cast(int)(cell % cols));
        }
        list.popClip();
    }

    /// Top of `row`, node coordinates.
    private int rowY(long row)
    {
        return rowH + cast(int)((row - view.topRow) * rowH);
    }

    /// Shapes the text lane characters that changed since the last paint.
    private void cacheText()
    {
        char[1] scratch = void;
        foreach (int b; 0 .. 256)
        {
            const(char)[] s = hex_text(*view, cast(ubyte) b, scratch);
            if (s == textFor[b] && textRuns[b] !is null)
                continue;
            textFor[b] = s.idup;
            textRuns[b] = shape(textFor[b]);
        }
    }

    /// Offset of byte `at` at row top `y`, if it fits before the strip.
    private void paintOffset(int y, long at)
    {
        HexView* v = view;
        char[24] off = void;
        int digits = min(lay.offsetDigits, cast(int) off.length);
        hex_format(off.ptr, cast(ulong)(v.baseAddress + at), digits, v.offsetBase);
        if (hex_fits(0, digits, charW, 0, bodyW) == false)
            return;
        foreach (int i; 0 .. digits)
        {
            char c = off[i];
            glyphs(digitRuns[c <= '9' ? c - '0' : c - 'a' + 10], i * charW, y, v.colors.offset);
        }
    }

    /// Row backgrounds: washes, selection, wash outlines.
    private void paintBack(int originX, int y, long row)
    {
        HexView* v = view;
        long rowStart = row * cols;
        int count = cast(int) min(cast(long) cols, hex_cell_count(*v) - rowStart);
        // Gaps inside the selection are washed with it.
        long selLow  = hex_cell_of(*v, cast(long) hex_sel_low(*v));
        long selHigh = hex_cell_of(*v, cast(long) hex_sel_high(*v));

        // Backgrounds by priority: hook wash, selection, then the wash outline.
        // The outline goes over the selection so a fresh mark under it stays
        // visible.
        if (v.backFn)
            washFill(originX, y, rowStart, count);

        // Selection is contiguous: at most one band. A bare caret has no wash.
        if (v.active && selLow != selHigh && selHigh >= rowStart && selLow < rowStart + count)
        {
            int lo = selLow  > rowStart ? cast(int)(selLow - rowStart) : 0;
            int hi = selHigh < rowStart + count ? cast(int)(selHigh - rowStart) : count - 1;
            band(originX, y, lo, hi, v.colors.selection);
        }

        if (v.backFn)
            washOutline(originX, y, rowStart, count);
    }

    /// Row foreground: glyphs and caret.
    private void paintRow(int originX, int startX, int endX, int y, long row)
    {
        HexView* v = view;
        size_t total = hex_total(*v);
        long rowStart = row * cols;
        int count = cast(int) min(cast(long) cols, hex_cell_count(*v) - rowStart);

        // Hex pair and text glyph share the byte color.
        HexColorFn colorFn = v.colorFn ? v.colorFn : &hex_classify;
        for (int i; i < count; ++i)
        {
            int hx = originX + hex_col_for(lay, i) * charW;
            long at = hex_byte_in(*v, rowStart + i);
            if (at < 0) // gap: nothing in the text lane
            {
                if (hex_fits(hx, 2, charW, startX, endX))
                    glyphs(gapRun, hx, y, v.colors.gap);
                continue;
            }

            size_t idx = cast(size_t) at;
            ubyte b = hex_byte(*v, idx);
            Color color = colorFn(idx, b, v.colorUser);

            if (hex_fits(hx, 2, charW, startX, endX))
                glyphs(pairRuns[b], hx, y, color);

            int ax = originX + (lay.asciiStart + i) * charW;
            if (hex_fits(ax, 1, charW, startX, endX))
                glyphs(textRuns[b], ax, y, color);
        }

        if (v.active && v.cursor < total)
        {
            long cell = hex_cell_of(*v, cast(long) v.cursor);
            if (cell >= rowStart && cell < rowStart + count)
                paintCaret(originX, y, cast(int)(cell - rowStart));
        }
    }

    /// Wash of `cell` from backFn, transparent for a gap.
    private Color cellBack(long cell)
    {
        HexView* v = view;
        long at = hex_byte_in(*v, cell);
        if (at < 0)
            return Color(0, 0, 0, 0);
        return v.backFn(cast(size_t) at, hex_byte(*v, cast(size_t) at), v.backUser);
    }

    /// Ditto from backSpanFn, for cells outside the read window.
    private Color cellSpanBack(long cell)
    {
        HexView* v = view;
        long at = cell >= 0 ? hex_byte_in(*v, cell) : -1;
        if (at < 0)
            return Color(0, 0, 0, 0);
        return v.backSpanFn(at, 1, v.backUser);
    }

    /// Washed cells, same-color neighbors (gaps included) merged into one rect.
    private void washFill(int originX, int y, long rowStart, int count)
    {
        int runStart;
        Color runColor; // .init is transparent
        for (int i; i <= count; ++i)
        {
            Color c;
            if (i < count)
                c = cellBack(rowStart + i);
            if (i < count && hex_coleq(c, runColor))
                continue;
            if (runColor.a)
                band(originX, y, runStart, i - 1, runColor);
            runStart = i;
            runColor = c;
        }
    }

    /// Outline of washed cells in a stronger color, edges dropped between
    /// same-wash neighbors so runs outline as one region across rows. Rows
    /// above and below come from backSpanFn, no backSpanFn draws no outline.
    private void washOutline(int originX, int y, long rowStart, int count)
    {
        HexView* v = view;
        if (v.backSpanFn is null || count <= 0)
            return;

        Color left;  // carried, not queried again
        Color here = cellBack(rowStart);

        for (int i; i < count; ++i)
        {
            // Transparent at row end: wrapped runs close here and reopen next row.
            Color right;
            if (i + 1 < count)
                right = cellBack(rowStart + i + 1);

            if (here.a)
            {
                long idx = rowStart + i;
                Color above = cellSpanBack(idx - cols);
                Color below = cellSpanBack(idx + cols);

                bool joinR  = hex_coleq(here, right);
                bool top    = hex_coleq(here, above) == false;
                bool bottom = hex_coleq(here, below) == false;
                bool onL    = hex_coleq(here, left) == false;
                Color edge  = hex_wash_edge(here, v.colors.canvas);

                // Joined hex cells extend over the gap, matching the fill.
                int hx0 = originX + hex_col_for(lay, i) * charW;
                int hx1 = originX + charW * (joinR ? hex_col_for(lay, i + 1) : hex_col_for(lay, i) + 2);
                edges(hx0, hx1, y, top, bottom, onL, joinR == false, edge);

                // Text lane: no gaps, one glyph wide.
                int ax0 = originX + (lay.asciiStart + i) * charW;
                edges(ax0, ax0 + charW, y, top, bottom, onL, joinR == false, edge);
            }

            left = here;
            here = right;
        }
    }

    /// Structure span borders on rows `first` to `last`, outermost level first.
    private void paintSpans(int originX, long first, long last)
    {
        HexView* v = view;
        long to = min(cast(long) hex_total(*v), hex_snap(*v, (last + 1) * cols, false));
        float px = pppFor > 0 ? pppFor : 1;
        float width = max(1f, cast(float) round(SPAN_STROKE * px)); // physical
        float half = width / px / 2;
        // Ends past the body are clipped, so they clamp to one row out.
        long before = hex_snap(*v, (first - 1) * cols, false);
        long after  = hex_snap(*v, (last + 2) * cols, false);

        for (int level; level < v.spanDepth; ++level)
        {
            long at = max(0L, hex_snap(*v, first * cols, false));
            while (at < to)
            {
                HexSpan span;
                if (v.spanFn(at, level, span, v.spanUser) == false || span.length <= 0)
                {
                    ++at;
                    continue;
                }
                long a = max(span.start, before);
                long b = min(span.start + span.length, after) - 1;
                // Gaps inside a span are boxed with it.
                long ca = hex_cell_of(*v, a);
                long cb = hex_cell_of(*v, b);
                spanBorder(originX, ca, cb, true, half, width, span.edge);
                spanBorder(originX, ca, cb, false, half, width, span.edge);
                at = max(at + 1, span.start + span.length);
            }
        }
    }

    /// Border of cells `a` to `b` in the hex or text lane: one box per row
    /// when wrapped rows don't overlap, else one stepped outline. `half` is
    /// half the stroke in logical pixels, `width` the stroke in physical ones.
    private void spanBorder(int originX, long a, long b, bool hex, float half, float width, Color color)
    {
        int m = hex ? MARGIN_HEX : MARGIN_TEXT;
        float radius = max(0f, SPAN_RADIUS - half);

        // Stroke centers, half a stroke inside the bled cell box.
        float left(int col)
        {
            int c = hex ? hex_col_for(lay, col) : lay.asciiStart + col;
            return originX + c * charW - m + half;
        }
        float right(int col)
        {
            int c = hex ? hex_col_for(lay, col) + 2 : lay.asciiStart + col + 1;
            return originX + c * charW + m - half;
        }
        float top(long row)    { return rowY(row) + SPAN_PAD + half; }
        float bottom(long row) { return rowY(row) + rowH - SPAN_PAD - half; }

        long ra = a / cols;
        long rb = b / cols;
        int ca = cast(int)(a % cols);
        int cb = cast(int)(b % cols);

        Point[8] pts;
        size_t n;
        if (ra == rb || (rb == ra + 1 && cb < ca))
        {
            int end = ra == rb ? cb : cols - 1;
            pts[0] = Point(left(ca), top(ra));
            pts[1] = Point(right(end), top(ra));
            pts[2] = Point(right(end), bottom(ra));
            pts[3] = Point(left(ca), bottom(ra));
            strokeLoop(pts[0 .. 4], radius, width, color);
            if (ra == rb)
                return;
            pts[0] = Point(left(0), top(rb));
            pts[1] = Point(right(cb), top(rb));
            pts[2] = Point(right(cb), bottom(rb));
            pts[3] = Point(left(0), bottom(rb));
            strokeLoop(pts[0 .. 4], radius, width, color);
            return;
        }

        // First row from `ca`, full rows, last row up to `cb`, clockwise.
        pts[n++] = Point(left(ca), top(ra));
        pts[n++] = Point(right(cols - 1), top(ra));
        if (cb != cols - 1)
        {
            pts[n++] = Point(right(cols - 1), bottom(rb - 1));
            pts[n++] = Point(right(cb), bottom(rb - 1));
        }
        pts[n++] = Point(right(cb), bottom(rb));
        pts[n++] = Point(left(0), bottom(rb));
        if (ca != 0)
        {
            pts[n++] = Point(left(0), top(ra + 1));
            pts[n++] = Point(left(ca), top(ra + 1));
        }
        strokeLoop(pts[0 .. n], radius, width, color);
    }

    /// Stroke the closed axis-aligned outline `pts`, node coordinates, with
    /// corners rounded to `radius` (shrunk on short edges), `width` physical
    /// pixels wide.
    private void strokeLoop(const(Point)[] pts, float radius, float width, Color color)
    {
        size_t n = pts.length;
        // NOTE: the draw list keeps the points, so a new array per outline.
        Point[] path;
        path.reserve(n * (SPAN_ARC + 1) + 2);

        // Mid edge start so both ends meet on a straight line, not a corner.
        Point start = Point(ox + (pts[0].x + pts[1].x) / 2, oy + (pts[0].y + pts[1].y) / 2);
        path ~= start;
        foreach (size_t k; 1 .. n + 1)
        {
            Point p = pts[k - 1];
            Point v = pts[k % n];
            Point q = pts[(k + 1) % n];
            float lp = abs(p.x - v.x) + abs(p.y - v.y);
            float lq = abs(q.x - v.x) + abs(q.y - v.y);
            float r = min(radius, lp / 2, lq / 2);
            if (r <= 0)
            {
                path ~= Point(ox + v.x, oy + v.y);
                continue;
            }

            // Quarter turn from the incoming edge to the outgoing one.
            Point dp = Point((p.x - v.x) / lp, (p.y - v.y) / lp);
            Point dq = Point((q.x - v.x) / lq, (q.y - v.y) / lq);
            float cx = ox + v.x + (dp.x + dq.x) * r;
            float cy = oy + v.y + (dp.y + dq.y) * r;
            foreach (int s; 0 .. SPAN_ARC + 1)
            {
                float t = s * (PI / 2) / SPAN_ARC;
                float ct = cos(t);
                float st = sin(t);
                path ~= Point(cx - (dq.x * ct + dp.x * st) * r, cy - (dq.y * ct + dp.y * st) * r);
            }
        }
        path ~= start;
        list.polyline(path, width, color);
    }

    /// Cell edges not shared with neighbors, one pixel.
    private void edges(int x0, int x1, int y, bool top, bool bottom, bool left, bool right, Color color)
    {
        if (top)    fill(x0, y, x1 - x0, 1, color);
        if (bottom) fill(x0, y + rowH - 1, x1 - x0, 1, color);
        if (left)   fill(x0, y, 1, rowH, color);
        if (right)  fill(x1 - 1, y, 1, rowH, color);
    }

    /// Columns `lo` to `hi` filled in both lanes, the hex band covering gaps.
    private void band(int originX, int y, int lo, int hi, Color color)
    {
        int hx = originX + hex_col_for(lay, lo) * charW;
        int hw = (hex_col_for(lay, hi) + 2 - hex_col_for(lay, lo)) * charW;
        fill(hx, y, hw, rowH, color);

        int ax = originX + (lay.asciiStart + lo) * charW;
        fill(ax, y, (hi - lo + 1) * charW, rowH, color);
    }

    /// Caret outline in both lanes at column `col`: the whole pair when read
    /// only, else the nibble being typed.
    private void paintCaret(int originX, int y, int col)
    {
        HexView* v = view;
        int nib = hex_caret_nib(*v);
        int hx = originX + hex_col_for(lay, col) * charW;
        if (nib < 0)
            box(hx - 1, y, 2 * charW + 2, rowH, v.colors.caret);
        else
            box(hx + nib * charW - 1, y, charW + 2, rowH, v.colors.caret);
        int ax = originX + (lay.asciiStart + col) * charW;
        box(ax - 1, y, charW + 2, rowH, v.colors.mirror);
    }

    /// Minimap ribbon: the whole document by row, each block the dominant
    /// class or the entropy of its segment, with washes and the view marker.
    private void paintMinimap()
    {
        HexView* v = view;
        int sx = bodyW, sy = rowH, sh = bodyH;
        fill(sx, sy, stripW, sh, v.colors.track);

        size_t total = hex_total(*v);
        int cells = sh / MINIMAP_BLOCK;
        if (total == 0 || cells <= 0)
            return;

        bool done = true;
        if (v.readFn)
            done = hex_map_update(*v, cells);
        else
            hex_build_minimap(*v, cells);
        if (done == false && hexMapWake is null) // else the reader wakes the UI
            schedule();

        // Samples are by byte, the ribbon by cell like the scroll: with gaps,
        // each block shows the sample at its first byte, blank for gaps only.
        long count = hex_cell_count(*v);
        foreach (size_t i; 0 .. v.mapCells.length)
        {
            long j = cast(long) i;
            if (v.cells)
            {
                long end = (j + 1) * count / cells;
                long at = hex_snap(*v, j * count / cells, false);
                if (at >= cast(long) total || hex_cell_of(*v, at) >= max(end, j * count / cells + 1))
                    continue;
                j = at * cells / cast(long) total;
            }
            int y = sy + cast(int) i * MINIMAP_BLOCK;
            Color c = v.mapCells[cast(size_t) j];
            if (c.a) // not built yet
                fill(sx, y, stripW, MINIMAP_BLOCK, c);
            // Washes on top, same priority as the grid.
            Color wash = hex_map_wash(*v, j, cells, cast(long) total);
            if (wash.a)
                fill(sx, y, stripW, MINIMAP_BLOCK, wash);
        }

        // View marker, floored height since it can be under a pixel.
        if (rows > 0)
        {
            int hy = sy + cast(int)(v.topRow * sh / rows);
            int hh = max(MINIMAP_VIEW_MIN, cast(int)(cast(long) visibleRows * sh / rows));
            if (hy + hh > sy + sh) hy = sy + sh - hh;
            if (hy < sy) hy = sy;
            Color wash = v.colors.viewWash;
            wash.a = MINIMAP_VIEW_ALPHA;
            fill(sx - MINIMAP_VIEW_OUT, hy, stripW + MINIMAP_VIEW_OUT * 2, hh, wash);
            box(sx - MINIMAP_VIEW_OUT, hy, stripW + MINIMAP_VIEW_OUT * 2, hh, v.colors.view);
        }
    }

    /// Plain scrollbar (minimap off), in rows.
    private void paintScrollbar()
    {
        HexView* v = view;
        fill(bodyW, rowH, stripW, bodyH, v.colors.track);
        if (rows <= 0 || bodyH <= 0)
            return;
        int thumbH = thumbHeight();
        int travel = bodyH - thumbH;
        int ty = rowH + (maxTop > 0 ? cast(int)(v.topRow * travel / maxTop) : 0);
        fill(bodyW, ty, stripW, thumbH, v.colors.thumb);
    }

    /// Scrollbar thumb height, big enough to grab.
    private int thumbHeight()
    {
        int h = rows > 0 ? cast(int)(cast(long) visibleRows * bodyH / rows) : bodyH;
        return clamp(h, min(SCROLLBAR_THUMB_MIN, bodyH), bodyH);
    }

    //
    // Input
    //

    /// Grid origin x for pointer hits at `x`: lanes scroll, the pinned offset
    /// column does not.
    private int gridX(int x)
    {
        return x >= lay.hexStart * charW ? -view.leftCol * charW : 0;
    }

    /// Byte under node point `x`, `y` on the lanes, or -1.
    private long byteAt(int x, int y)
    {
        if (x >= bodyW || y < rowH)
            return -1;
        long cell = hex_hit(lay, gridX(x), rowH, view.topRow, rowH, cols,
            cast(size_t) hex_cell_count(*view), x, y, true);
        return cell < 0 ? -1 : hex_byte_in(*view, cell);
    }

    /// Byte under a click or drag at `x`, `y`: a gap takes the byte after it,
    /// past the end the last byte. -1 with no bytes.
    private long dragByte(int x, int y)
    {
        HexView* v = view;
        long cell = hex_drag_hit(lay, gridX(x), rowH, v.topRow, rowH, cols,
            cast(size_t) hex_cell_count(*v), x, y);
        if (cell < 0)
            return -1;
        return min(hex_snap(*v, cell, false), cast(long) hex_total(*v) - 1);
    }

    /// Window point in the middle of byte `at` on the hex lane, as of the last
    /// layout. For tests and screenshots.
    Point pointOf(long at)
    {
        long cell = hex_cell_of(*view, at);
        long row = cell / cols - view.topRow;
        int x = (hex_col_for(lay, cast(int)(cell % cols)) - view.leftCol) * charW + charW;
        return Point(bounds.x + x, bounds.y + rowH * (row + 1) + rowH / 2);
    }

    /// Tooltip under window point `p`: the byte's from byteTip, or the byte
    /// range of the minimap row.
    override string tooltipAt(Point p)
    {
        if (view.locked || drag != Drag.none)
            return null;
        sync();
        int x = cast(int)(p.x - bounds.x);
        int y = cast(int)(p.y - bounds.y);
        if (x >= bodyW)
            return y >= rowH && view.minimap ? mapTip((y - rowH) / MINIMAP_BLOCK) : null;
        if (byteTip is null)
            return null;
        long at = byteAt(x, y);
        if (at < 0)
            return null;
        if (at != tipAt)
        {
            tipAt = at;
            tipText = byteTip(at);
        }
        return tipText;
    }

    /// Byte range under minimap row `row`, as the offset column writes it, or
    /// null past the ribbon or on a row of gaps.
    private string mapTip(int row)
    {
        if (row == mapTipRow)
            return mapTipText;
        HexView* v = view;
        long first, last;
        if (hex_map_span(*v, row, bodyH / MINIMAP_BLOCK, first, last) == false)
            return null;
        char[24] a = void, b = void;
        int digits = min(lay.offsetDigits, cast(int) a.length);
        hex_format(a.ptr, cast(ulong)(v.baseAddress + first), digits, v.offsetBase);
        hex_format(b.ptr, cast(ulong)(v.baseAddress + last), digits, v.offsetBase);
        mapTipRow = row;
        mapTipText = first == last ? a[0 .. digits].idup :
            format("%s - %s", a[0 .. digits], b[0 .. digits]);
        return mapTipText;
    }

    /// Caret offset and byte for screen readers, the field there as the
    /// description.
    override void describe(ref AccessInfo a)
    {
        HexView* v = view;
        a.role = Role.group;
        a.label = "Hex view";
        a.readOnly = v.readOnly;
        size_t total = hex_total(*v);
        if (total == 0)
        {
            a.value = "empty";
            return;
        }
        size_t at = min(v.cursor, total - 1);
        static immutable string[3] SPECS = [
            "offset %x, byte %02x", "offset %d, byte %02x", "offset %o, byte %02x" ];
        a.value = format(SPECS[v.offsetBase], at, hex_byte(*v, at));
        size_t sel = hex_sel_high(*v) - hex_sel_low(*v) + 1;
        if (sel > 1)
            a.value ~= format(", %d selected", sel);
        if (byteTip)
            a.description = byteTip(at);
    }

    /// Press places the caret or grabs the strip, drags extend or scroll.
    override bool onPointer(ref const PointerEvent e)
    {
        HexView* v = view;
        sync();
        int x = cast(int)(e.pos.x - bounds.x);
        int y = cast(int)(e.pos.y - bounds.y);

        switch (e.kind)
        {
        case PointerKind.enter:
        case PointerKind.move:
            if (drag != Drag.none)
            {
                dragTo(x, y);
                return true;
            }
            bool inBody = x < bodyW && y >= rowH;
            cursor = inBody ? CursorShape.text : CursorShape.arrow;
            return true;
        case PointerKind.leave:
            return true;
        case PointerKind.down:
            if (e.button != 1 || v.locked || y < rowH)
                return false;
            if (x >= bodyW)
                drag = v.minimap ? Drag.minimap : Drag.scrollbar;
            else
            {
                drag = Drag.select;
                v.dragSel = true;
                long hit = dragByte(x, y);
                if (hit >= 0)
                {
                    v.cursor = cast(size_t) hit;
                    if ((e.mods & Mod.shift) == 0 || v.active == false)
                        v.anchor = v.cursor;
                    v.active  = true;
                    v.editLow = false; // high nibble first
                    hex_end_typing(*v);
                }
            }
            dragTo(x, y);
            return true;
        case PointerKind.up:
        case PointerKind.cancel:
            if (drag == Drag.none)
                return false;
            drag = Drag.none;
            v.dragSel = false;
            hex_edge_stop(*v);
            return true;
        default:
            return false;
        }
    }

    /// Follows the held button to `x`, `y`: extends the selection, scrolling
    /// while past the grid, or moves the view by the strip.
    private void dragTo(int x, int y)
    {
        HexView* v = view;
        dragX = x;
        dragY = y;
        final switch (drag)
        {
        case Drag.none:
            return;
        case Drag.select:
            if (v.active == false)
                return;
            // Past top or bottom: scroll, caret rides the edge row.
            int top = rowH;
            int bottom = rowH + visibleRows * rowH - 1;
            int past = y < top ? y - top : y > bottom ? y - bottom : 0;
            if (past != 0)
            {
                v.topRow += hex_edge_scroll(*v, past, rowH);
                clampScroll();
                y = clamp(y, top, bottom);
                schedule();
            }
            else
                hex_edge_stop(*v);

            long hit = dragByte(x, y);
            if (hit >= 0 && cast(size_t) hit != v.cursor)
            {
                v.cursor  = cast(size_t) hit;
                v.editLow = false;
                hex_end_typing(*v);
            }
            break;
        case Drag.minimap:
            // Center the view there.
            if (maxTop > 0 && bodyH > 0)
                v.topRow = clamp(cast(long)(y - rowH) * rows / bodyH - visibleRows / 2, 0L, maxTop);
            break;
        case Drag.scrollbar:
            // Thumb center follows the pointer.
            int thumbH = thumbHeight();
            int travel = bodyH - thumbH;
            if (maxTop > 0 && travel > 0)
                v.topRow = clamp(cast(long)(y - rowH - thumbH / 2) * maxTop / travel, 0L, maxTop);
            break;
        }
        markNeedsPaint();
    }

    /// Scrolls by rows, Shift scrolls the lanes sideways.
    override bool onWheel(ref const WheelEvent e)
    {
        HexView* v = view;
        sync();
        float dy = e.dy, dx = e.dx;
        if (e.mods & Mod.shift)
        {
            dx += dy;
            dy = 0;
        }
        wheelY += dy;
        long down = cast(long)(wheelY / rowH);
        wheelY -= down * rowH;
        wheelX += dx;
        int right = cast(int)(wheelX / charW);
        wheelX -= right * charW;
        if (down == 0 && right == 0)
            return true;
        v.topRow  += down;
        v.leftCol += right;
        clampScroll();
        markNeedsPaint();
        return true;
    }

    /// keyFirst, then caret keys, Insert, Delete, Backspace, undo and redo. The
    /// rest go to the parents.
    override bool onKey(ref const KeyEvent e)
    {
        if (keyFirst !is null && keyFirst(e))
            return true;
        HexView* v = view;
        if (v.locked)
            return false;
        sync();
        bool shift = (e.mods & Mod.shift) != 0;
        bool ctrl  = (e.mods & Mod.ctrl) != 0;
        bool editable = hex_editable(*v);

        HexMove move;
        switch (e.key)
        {
        case Key.up:       move = ctrl ? HexMove.viewUp : HexMove.up; break;
        case Key.down:     move = ctrl ? HexMove.viewDown : HexMove.down; break;
        case Key.pageUp:   move = HexMove.pageUp; break;
        case Key.pageDown: move = HexMove.pageDown; break;
        case Key.home:     move = ctrl ? HexMove.top : HexMove.home; break;
        case Key.end:      move = ctrl ? HexMove.bottom : HexMove.end; break;
        case Key.left:     move = HexMove.left; break;
        case Key.right:    move = HexMove.right; break;
        case Key.insert:
            if (editable == false || v.active == false)
                return false;
            // Restart the byte's entry so the new mode applies cleanly.
            v.insertMode = v.insertMode == false;
            v.editLow = false;
            hex_end_typing(*v);
            break;
        case Key.delete_:
        case Key.backspace:
            if (editable == false || v.active == false)
                return false;
            hex_delete(*v, e.key == Key.backspace, cols, visibleRows);
            break;
        case 'z':
        case 'y':
            if (ctrl == false)
                return false;
            hex_history(*v, e.key == 'y' || shift, cols, visibleRows);
            break;
        default:
            return false;
        }
        if (move != HexMove.none)
            hex_step(*v, move, shift, cols, visibleRows);
        sync(); // edits change the size and scroll range
        markNeedsPaint();
        return true;
    }

    /// textFirst, then hex digits edit at the caret. The rest is left alone.
    override bool onText(string s)
    {
        if (textFirst !is null && textFirst(s))
            return true;
        HexView* v = view;
        if (hex_editable(*v) == false || v.active == false)
            return false;
        sync();
        bool used;
        foreach (char c; s)
        {
            int nib = address_digit(c);
            if (nib < 0)
                continue; // hex digits only, no text lane editing
            hex_edit_nibble(*v, nib, cols, visibleRows);
            sync();
            used = true;
        }
        if (used)
            markNeedsPaint();
        return used;
    }

    /// Stops a drag that lost its node.
    override void onDetach()
    {
        drag = Drag.none;
        view.dragSel = false;
    }
}

/// Retained hex panel over `view`, repainting when `stamp` changes.
HexGrid hexGrid(HexView* view, Signal!uint stamp = null)
{
    return new HexGrid(view, stamp);
}

// Headless: a press places the caret, digits edit, Ctrl+Z undoes the run,
// Shift extends, the wheel scrolls by rows.
unittest
{
    import ddhx.document.memory : MemoryDocument;
    import ddhx.editor.base : IDocumentEditor;
    import ddhx.editor.piecev5 : PieceV5DocumentEditor;
    import dentrite.backend.software : SoftwareRenderer;
    import dentrite.headless : HeadlessPlatform;
    import dentrite.host : Host;
    import dentrite.platform : WindowOptions;
    import dentrite.signals : effectScope, Scope;

    static IDocumentEditor ed(void* user) { return cast(IDocumentEditor) user; }
    static ubyte[] read(long pos, ubyte[] buf, void* user) { return ed(user).view(pos, buf); }
    static void put(long pos, ubyte b, void* user) { ed(user).replace(pos, &b, 1); }
    static void add(long pos, ubyte b, void* user) { ed(user).insert(pos, &b, 1); }
    static void cut(long pos, long len, void* user) { ed(user).remove(pos, len); }
    static long undo(void* user) { return ed(user).undo(); }
    static void group(bool open, void* user)
    {
        if (open)
            ed(user).beginGroup();
        else
            ed(user).endGroup();
    }

    IDocumentEditor editor = new PieceV5DocumentEditor().open(new MemoryDocument(new ubyte[4096]));
    uint rev;
    HexView v = { columns: 16, active: true };
    v.readFn    = &read;
    v.readUser  = cast(void*) editor;
    v.revision  = &rev;
    v.replaceFn = &put;
    v.insertFn  = &add;
    v.removeFn  = &cut;
    v.undoFn    = &undo;
    v.groupFn   = &group;
    v.writeUser = cast(void*) editor;
    v.dataSize  = editor.size();

    static immutable ubyte[] font = cast(immutable(ubyte)[]) import("DejaVuSansMono.ttf");
    WindowOptions o;
    o.fontFiles = FontFile(data: font);
    HeadlessPlatform p = new HeadlessPlatform(640, 400);
    Host h = new Host(p, new SoftwareRenderer, o);
    scope (exit)
        h.close();
    HexGrid g;
    scope Scope root = effectScope(() { g = hexGrid(&v); h.setRoot(g); });
    h.frame();
    assert(g.visibleRows > 4);

    // Byte 3 of row 2.
    Point at(int row, int i)
    {
        return Point(hex_col_for(g.lay, i) * g.charW + 1, g.rowH * (row + 1) + 1);
    }
    h.inject(PointerKind.down, at(2, 3));
    h.inject(PointerKind.up, at(2, 3));
    assert(v.cursor == 2 * 16 + 3 && v.anchor == v.cursor);

    // I-beam over the bytes only.
    assert(p.cursor == CursorShape.text);
    h.inject(PointerKind.move, Point(g.bodyW + 1, g.rowH * 3));
    assert(p.cursor == CursorShape.arrow, "arrow over the strip");
    h.inject(PointerKind.move, Point(1, 1));
    assert(p.cursor == CursorShape.arrow, "arrow over the header");

    ubyte[1] b;
    h.injectText("ab");
    ++rev;
    assert(editor.view(35, b[]) == [0xab]);
    assert(v.cursor == 36);
    h.injectKey('z', Mod.ctrl);
    assert(editor.view(35, b[]) == [0x00]);

    h.injectKey(Key.right, Mod.shift);
    h.injectKey(Key.right, Mod.shift);
    assert(hex_sel_high(v) - hex_sel_low(v) == 2);

    // Tooltips name the byte under the pointer, none on the header.
    g.byteTip = (long b) => b == 35 ? "field" : null;
    assert(g.tooltipAt(g.pointOf(35)) == "field");
    assert(g.tooltipAt(g.pointOf(36)) is null);
    assert(g.tooltipAt(Point(1, 1)) is null);

    // Minimap rows name their byte range.
    long first, last;
    assert(hex_map_span(v, 1, g.bodyH / MINIMAP_BLOCK, first, last));
    string want = format("%08x - %08x", first, last);
    assert(g.tooltipAt(Point(g.bodyW + 1, g.rowH + MINIMAP_BLOCK)) == want, want);
    assert(g.tooltipAt(Point(g.bodyW + 1, 1)) is null, "none on the header");

    // Screen readers get the caret and the field there.
    AccessInfo a;
    v.cursor = v.anchor = 35;
    g.describe(a);
    assert(a.role == Role.group && a.value == "offset 23, byte 00", a.value);
    assert(a.description == "field");

    h.injectWheel(at(2, 3), 48 * 2);
    h.frame();
    assert(hex_top(v) > 0);
}
