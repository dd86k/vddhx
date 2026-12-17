/// Content alignment of two documents for Compare, insertions and removals
/// included.
///
/// Both sides are cut into content-defined chunks, so an insertion only moves
/// the cuts near it. Chunks found once on each side are anchors, and the
/// longest run of anchors in the same order on both sides is kept. Gaps
/// between anchors are trimmed of common bytes, then aligned in a band that
/// keeps bytes paired unless shifting them saves more, so a run of zeros reads
/// as overwritten rather than shuffled. Offset alignment (ui/diff.d) needs none
/// of this.
/// Authors: dd86k <dd@dax.moe>
module diff;

import core.atomic : atomicLoad;
import core.bitop : bsf;
import std.algorithm.comparison : min;
import std.algorithm.mutation : reverse;
import std.algorithm.sorting : sort;

import ddhx.editor.base : IDocumentEditor;

/// What a hunk holds.
enum HunkKind : ubyte
{
    same,   /// Equal bytes on both sides.
    change, /// As many bytes on both sides, compared byte by byte.
    insert, /// Bytes on the right only.
    remove, /// Bytes on the left only.
}

/// Run of aligned bytes. Hunks follow each other on both sides with no holes.
///
/// Both sides share one row of cells, a hunk taking `length` of them. A side
/// with no bytes in a hunk shows gaps there.
struct Hunk
{
    long left;     /// Start on the left.
    long right;    /// Start on the right.
    long length;   /// Byte count on each side holding bytes.
    HunkKind kind; /// What the bytes are.
    long cell;     /// First cell.
}

/// Byte count of `h` on the left.
long hunk_left_length(ref const(Hunk) h)
{
    return h.kind == HunkKind.insert ? 0 : h.length;
}

/// Byte count of `h` on the right.
long hunk_right_length(ref const(Hunk) h)
{
    return h.kind == HunkKind.remove ? 0 : h.length;
}

/// Alignment job over two documents.
struct DiffContext
{
    IDocumentEditor left;  /// Left document.
    IDocumentEditor right; /// Right document.
    /// Checked per window. Results of a canceled alignment are meaningless.
    shared(bool)* cancel;
    /// Called per window with 0-100.
    void delegate(int percent) progress;

    private ubyte[] window, peerWindow;
    private long total, done;
}

/// Align `ctx.left` against `ctx.right` into `hunks`, or false if canceled.
bool diff_align(ref DiffContext ctx, out Hunk[] hunks)
{
    diff_ready(ctx);
    long sizeLeft  = ctx.left.size();
    long sizeRight = ctx.right.size();
    ctx.total = sizeLeft + sizeRight;
    ctx.done  = 0;

    uint average = chunk_average(sizeLeft > sizeRight ? sizeLeft : sizeRight);
    Chunk[] chunksLeft, chunksRight;
    if (chunk_cut(ctx, ctx.left, sizeLeft, average, chunksLeft) == false)
        return false;
    if (chunk_cut(ctx, ctx.right, sizeRight, average, chunksRight) == false)
        return false;

    Region[] regions = anchor_regions(chunksLeft, chunksRight);
    regions ~= Region(sizeLeft, sizeRight, 0);
    chunksLeft  = null;
    chunksRight = null;

    Aligner al;
    long atLeft, atRight;
    foreach (size_t i, ref const(Region) r; regions)
    {
        if (diff_halted(ctx))
            return false;
        if (gap_align(ctx, al, atLeft, r.left, atRight, r.right) == false)
            return false;
        hunk_put(al.hunks, Hunk(r.left, r.right, r.length, HunkKind.same));
        atLeft  = r.left + r.length;
        atRight = r.right + r.length;
        diff_report(ctx, CHUNK_SHARE + cast(int)((100 - CHUNK_SHARE) * (i + 1) / regions.length));
    }
    if (hunks_slide(ctx, al.hunks) == false)
        return false;
    hunks = al.hunks;
    return true;
}

/// Index of the hunk holding `offset` on the left, or on the right when
/// `right` is set, or `hunks.length` past the end.
size_t diff_hunk_at(const(Hunk)[] hunks, long offset, bool right)
{
    size_t lo, hi = hunks.length;
    while (lo < hi)
    {
        size_t mid = (lo + hi) / 2;
        if (hunk_start(hunks[mid], right) + hunk_side_length(hunks[mid], right) <= offset)
            lo = mid + 1;
        else
            hi = mid;
    }
    return lo;
}

/// Cell count of an alignment.
long diff_cell_count(const(Hunk)[] hunks)
{
    return hunks.length ? hunks[$ - 1].cell + hunks[$ - 1].length : 0;
}

/// Cell of byte `at` on the right side, or on the left. Past the last byte,
/// the cell count.
long diff_cell_of(const(Hunk)[] hunks, bool right, long at)
{
    size_t i = diff_hunk_at(hunks, at, right);
    if (i >= hunks.length)
        return diff_cell_count(hunks);
    return hunks[i].cell + (at - hunk_start(hunks[i], right));
}

/// Byte in `cell` on the right side, or on the left. A gap sets `gap` and
/// gives the first byte after it, the side's size when none.
long diff_byte_at(const(Hunk)[] hunks, bool right, long cell, out bool gap)
{
    size_t i = hunk_of_cell(hunks, cell);
    if (i >= hunks.length || cell < 0)
    {
        gap = true;
        return cell < 0 ? 0 : diff_side_size(hunks, right);
    }
    const(Hunk)* h = &hunks[i];
    if (hunk_side_length(*h, right) == 0)
    {
        gap = true;
        return hunk_start(*h, right);
    }
    return hunk_start(*h, right) + (cell - h.cell);
}

/// Byte count of the right side, or of the left, as the alignment has it.
long diff_side_size(const(Hunk)[] hunks, bool right)
{
    if (hunks.length == 0)
        return 0;
    return hunk_start(hunks[$ - 1], right) + hunk_side_length(hunks[$ - 1], right);
}

/// Byte on the right side, or the left, starting the next run of differing
/// cells after the one holding byte `from`, or the previous run when
/// `backward`, into `at` (-1 if none). A run starting with gaps gives the byte
/// after them. False if canceled.
bool diff_step(ref DiffContext ctx, const(Hunk)[] hunks, bool right, long from, bool backward,
    out long at)
{
    at = -1;
    long size = diff_side_size(hunks, right);
    if (size == 0)
        return true;
    long cell = diff_cell_of(hunks, right, from);

    /// Byte landing on cell `c`, or -1 in a trailing gap.
    long land(long c)
    {
        bool gap;
        long b = diff_byte_at(hunks, right, c, gap);
        return b < size ? b : -1;
    }

    long found;
    if (backward == false)
    {
        // Past the run holding the caret, then to the next one.
        if (diff_seek(ctx, hunks, cell, false, false, found) == false)
            return false;
        if (found < 0)
            return true;
        if (diff_seek(ctx, hunks, found, false, true, found) == false)
            return false;
        if (found >= 0 && land(found) > from)
            at = land(found); // a trailing gap lands nowhere
        return true;
    }

    // Start of the run holding `c`, past `c` when `c` matches.
    long start;
    bool run_start(long c)
    {
        long m;
        if (diff_seek(ctx, hunks, c, true, false, m) == false)
            return false;
        start = m + 1;
        return true;
    }

    if (run_start(cell) == false)
        return false;
    long before = cell;
    if (start <= cell) // inside a run: its start first
    {
        if (land(start) >= 0 && land(start) < from)
        {
            at = land(start);
            return true;
        }
        before = start - 1;
    }
    while (before >= 0)
    {
        if (diff_seek(ctx, hunks, before, true, true, found) == false)
            return false;
        if (found < 0)
            return true;
        if (run_start(found) == false)
            return false;
        // A run of gaps lands past itself, maybe on the caret: keep going.
        if (land(start) >= 0 && land(start) < from)
        {
            at = land(start);
            return true;
        }
        before = start - 1;
    }
    return true;
}

/// First cell from `cell` on, or back from it when `backward`, whose sides
/// differ (`want`) or match, into `found` (-1 if none). A gap differs. False if
/// canceled.
bool diff_seek(ref DiffContext ctx, const(Hunk)[] hunks, long cell, bool backward, bool want,
    out long found)
{
    found = -1;
    long count = diff_cell_count(hunks);
    if (backward)
    {
        if (cell < 0)
            return true;
        if (cell >= count)
            cell = count - 1;
    }
    else
    {
        if (cell >= count)
            return true;
        if (cell < 0)
            cell = 0;
    }
    diff_ready(ctx);

    ptrdiff_t i = cast(ptrdiff_t) hunk_of_cell(hunks, cell);
    for (; i >= 0 && i < cast(ptrdiff_t) hunks.length; i += backward ? -1 : 1)
    {
        const(Hunk)* h = &hunks[i];
        long k = backward ? min(cell, h.cell + h.length - 1) - h.cell
                          : (cell > h.cell ? cell : h.cell) - h.cell;
        if (h.kind == HunkKind.insert || h.kind == HunkKind.remove)
        {
            if (want)
            {
                found = h.cell + k;
                return true;
            }
            continue;
        }

        while (backward ? k >= 0 : k < h.length)
        {
            if (diff_halted(ctx))
                return false;
            size_t n = cast(size_t) min(cast(long) ctx.window.length, backward ? k + 1 : h.length - k);
            long base = backward ? k + 1 - cast(long) n : k;
            ubyte[] a = ctx.left.view(h.left + base, ctx.window[0 .. n]);
            ubyte[] b = ctx.right.view(h.right + base, ctx.peerWindow[0 .. n]);
            if (a.length < n || b.length < n) // changed underneath
                break;
            for (size_t j; j < n; ++j)
            {
                size_t x = backward ? n - 1 - j : j;
                if ((a[x] != b[x]) == want)
                {
                    found = h.cell + base + cast(long) x;
                    return true;
                }
            }
            k = backward ? base - 1 : base + cast(long) n;
        }
    }
    return true;
}

/// Follow an edit of the right side, or of the left: `delta` bytes inserted at
/// `at` (positive) or removed from it (negative). Inserted bytes face gaps.
/// Removed bytes leave gaps facing the other side's, or vanish when the other
/// side had none.
void diff_shift(ref Hunk[] hunks, bool right, long at, long delta)
{
    if (delta == 0)
        return;
    HunkKind lone = hunk_lone(right);
    HunkKind other = hunk_lone(!right);
    Hunk[] result;
    result.reserve(hunks.length + 2);

    long pos;  // side position of the hunk
    bool placed = delta < 0;
    long end = at - delta; // removal end
    foreach (ref const(Hunk) h; hunks)
    {
        long length = hunk_side_length(h, right);
        if (placed == false && at < pos + length)
        {
            long before = at - pos;
            hunk_add(result, h.kind, before);
            hunk_add(result, lone, delta);
            hunk_add(result, h.kind, h.length - before);
            placed = true;
        }
        else if (delta < 0 && length > 0 && at < pos + length && end > pos)
        {
            long from = at > pos ? at : pos;
            long to = end < pos + length ? end : pos + length;
            hunk_add(result, h.kind, from - pos);
            if (h.kind != lone) // the other side's bytes stay
                hunk_add(result, other, to - from);
            hunk_add(result, h.kind, pos + length - to);
        }
        else
            hunk_add(result, h.kind, h.length);
        pos += length;
    }
    if (placed == false)
        hunk_add(result, lone, delta);
    hunks = result;
}

private:

/// Read window per side.
enum size_t DIFF_WINDOW = 64 * 1024;
/// Smallest average chunk length, a power of two.
enum uint CHUNK_AVERAGE_MIN = 256;
/// Largest average chunk length, a power of two.
enum uint CHUNK_AVERAGE_MAX = 1024 * 1024;
/// Chunk count per side the average grows to stay under.
enum long CHUNK_COUNT = 1L << 20;
/// Progress percent given to cutting chunks, the rest going to gaps.
enum int CHUNK_SHARE = 90;
/// Longest gap side aligned. Longer gaps count as changed.
enum long GAP_MAX = 16 * 1024;
/// Largest size difference of a gap aligned. Larger ones count as changed.
enum long SKEW_MAX = 256;
/// Bytes a gap's alignment may stray past the band its size difference sets.
enum long BAND_SLACK = 32;
/// Cost of an inserted or removed byte, a mismatch costing 1.
enum int GAP_COST = 2;
/// Shortest equal run kept inside an aligned gap. Shorter ones are noise.
enum long EQUAL_MIN = 8;

/// FNV-1a 64-bit offset basis.
enum ulong FNV_BASIS = 0xcbf29ce484222325;
/// FNV-1a 64-bit prime.
enum ulong FNV_PRIME = 0x100000001b3;

/// Gear hash table. Fixed seed, so cuts never change between runs.
immutable ulong[256] GEAR = gear_table();

/// Gear table from a splitmix64 sequence.
ulong[256] gear_table()
{
    ulong[256] table;
    ulong state;
    foreach (ref ulong v; table)
    {
        state += 0x9e3779b97f4a7c15;
        v = mix64(state);
    }
    return table;
}

/// splitmix64 finalizer of `z`.
ulong mix64(ulong z)
{
    z = (z ^ (z >> 30)) * 0xbf58476d1ce4e5b9;
    z = (z ^ (z >> 27)) * 0x94d049bb133111eb;
    return z ^ (z >> 31);
}

/// Content-defined chunk of one side.
struct Chunk
{
    long offset; /// Start.
    uint length; /// Byte count.
    ulong hash;  /// Content hash, length included.
}

/// Chunk hash and its index, for sorting.
struct Key
{
    ulong hash;  /// Chunk hash.
    uint index;  /// Chunk index.
}

/// Chunks paired across sides by index.
struct Pair
{
    uint left;  /// Left chunk index.
    uint right; /// Right chunk index.
}

/// Bytes known equal on both sides.
struct Region
{
    long left;   /// Start on the left.
    long right;  /// Start on the right.
    long length; /// Byte count.
}

/// Alignment step.
enum Edit : ubyte
{
    same,   /// Paired, equal.
    change, /// Paired, different.
    remove, /// Left byte alone.
    insert, /// Right byte alone.
}

/// Hunks being built and buffers reused across gaps.
struct Aligner
{
    Hunk[] hunks;      /// Output.
    ubyte[] gapLeft;   /// Left gap bytes.
    ubyte[] gapRight;  /// Right gap bytes.
    int[] cost;        /// Alignment costs, two rows.
    ubyte[] trace;     /// Alignment moves, a row per left byte.
    Edit[] script;     /// Alignment steps.
}

/// Index of the hunk holding `cell`, or `hunks.length` past the end.
size_t hunk_of_cell(const(Hunk)[] hunks, long cell)
{
    size_t lo, hi = hunks.length;
    while (lo < hi)
    {
        size_t mid = (lo + hi) / 2;
        if (hunks[mid].cell + hunks[mid].length <= cell)
            lo = mid + 1;
        else
            hi = mid;
    }
    return lo;
}

/// Allocate the read windows of `ctx` once.
void diff_ready(ref DiffContext ctx)
{
    if (ctx.window.length)
        return;
    ctx.window     = new ubyte[DIFF_WINDOW];
    ctx.peerWindow = new ubyte[DIFF_WINDOW];
}

/// Whether the alignment was canceled.
bool diff_halted(ref DiffContext ctx)
{
    return ctx.cancel && atomicLoad(*ctx.cancel);
}

/// Count `bytes` cut into chunks and report progress.
void diff_advance(ref DiffContext ctx, long bytes)
{
    ctx.done += bytes;
    if (ctx.total > 0)
        diff_report(ctx, cast(int)(min(ctx.done, ctx.total) * CHUNK_SHARE / ctx.total));
}

/// Report `percent` done.
void diff_report(ref DiffContext ctx, int percent)
{
    if (ctx.progress)
        ctx.progress(percent);
}

/// Average chunk length for sides up to `size` bytes.
uint chunk_average(long size)
{
    uint average = CHUNK_AVERAGE_MIN;
    while (average < CHUNK_AVERAGE_MAX && size / average > CHUNK_COUNT)
        average <<= 1;
    return average;
}

/// Chunk hash from the running FNV-1a `sum` and the chunk `length`.
ulong chunk_seal(ulong sum, uint length)
{
    return mix64(sum ^ (cast(ulong) length * 0x9e3779b97f4a7c15));
}

/// Cut `size` bytes of `ed` into chunks near `average` bytes long, or false
/// if canceled.
bool chunk_cut(ref DiffContext ctx, IDocumentEditor ed, long size, uint average,
    out Chunk[] chunks)
{
    // Top bits, as a gear hash's low bits only see the last few bytes.
    immutable ulong mask  = ~0UL << (64 - bsf(average));
    immutable uint  least = average / 4;
    immutable uint  most  = average * 4;

    chunks.reserve(cast(size_t)(size / average + 1));
    ulong gear;
    ulong sum = FNV_BASIS;
    uint length;
    long start, pos;
    while (pos < size)
    {
        if (diff_halted(ctx))
            return false;
        size_t n = cast(size_t) min(cast(long) ctx.window.length, size - pos);
        ubyte[] got = ed.view(pos, ctx.window[0 .. n]);
        if (got.length == 0)
            break;
        foreach (ubyte b; got)
        {
            gear = (gear << 1) + GEAR[b];
            sum  = (sum ^ b) * FNV_PRIME;
            ++length;
            if (length >= most || (length >= least && (gear & mask) == 0))
            {
                chunks ~= Chunk(start, length, chunk_seal(sum, length));
                start += length;
                length = 0;
                sum = FNV_BASIS;
            }
        }
        pos += cast(long) got.length;
        diff_advance(ctx, cast(long) got.length);
    }
    if (length)
        chunks ~= Chunk(start, length, chunk_seal(sum, length));
    return true;
}

/// Keys of `chunks` sorted by hash.
Key[] chunk_keys(const(Chunk)[] chunks)
{
    Key[] keys = new Key[chunks.length];
    foreach (size_t i, ref const(Chunk) c; chunks)
        keys[i] = Key(c.hash, cast(uint) i);
    sort!((a, b) => a.hash < b.hash)(keys);
    return keys;
}

/// Index past the run of keys sharing the hash at `i`.
size_t key_skip(const(Key)[] keys, size_t i)
{
    ulong hash = keys[i].hash;
    while (i < keys.length && keys[i].hash == hash)
        ++i;
    return i;
}

/// Equal regions from chunks found once on each side, kept where both sides
/// agree on their order.
Region[] anchor_regions(const(Chunk)[] left, const(Chunk)[] right)
{
    Key[] keysLeft  = chunk_keys(left);
    Key[] keysRight = chunk_keys(right);
    Pair[] pairs;
    size_t i, j;
    while (i < keysLeft.length && j < keysRight.length)
    {
        if (keysLeft[i].hash < keysRight[j].hash)
        {
            i = key_skip(keysLeft, i);
            continue;
        }
        if (keysLeft[i].hash > keysRight[j].hash)
        {
            j = key_skip(keysRight, j);
            continue;
        }
        size_t nextLeft  = key_skip(keysLeft, i);
        size_t nextRight = key_skip(keysRight, j);
        if (nextLeft - i == 1 && nextRight - j == 1)
            pairs ~= Pair(keysLeft[i].index, keysRight[j].index);
        i = nextLeft;
        j = nextRight;
    }
    sort!((a, b) => a.left < b.left)(pairs);

    Region[] regions;
    foreach (size_t at; rising_run(pairs))
    {
        const(Chunk)* a = &left[pairs[at].left];
        const(Chunk)* b = &right[pairs[at].right];
        if (regions.length &&
            regions[$ - 1].left + regions[$ - 1].length == a.offset &&
            regions[$ - 1].right + regions[$ - 1].length == b.offset)
            regions[$ - 1].length += a.length;
        else
            regions ~= Region(a.offset, b.offset, a.length);
    }
    return regions;
}

/// Indices into `pairs`, sorted by left, of the longest run whose right
/// indices rise.
size_t[] rising_run(const(Pair)[] pairs)
{
    size_t[] tails; // Per run length, the pair ending the lowest such run.
    size_t[] back = new size_t[pairs.length];
    foreach (size_t i, ref const(Pair) p; pairs)
    {
        size_t lo, hi = tails.length;
        while (lo < hi)
        {
            size_t mid = (lo + hi) / 2;
            if (pairs[tails[mid]].right < p.right)
                lo = mid + 1;
            else
                hi = mid;
        }
        back[i] = lo > 0 ? tails[lo - 1] : size_t.max;
        if (lo == tails.length)
            tails ~= i;
        else
            tails[lo] = i;
    }

    size_t[] run = new size_t[tails.length];
    size_t at = tails.length ? tails[$ - 1] : size_t.max;
    foreach_reverse (ref size_t slot; run)
    {
        slot = at;
        at = back[at];
    }
    return run;
}

/// Append `h` to `hunks`, merged into the last hunk of its kind. Empty hunks
/// are dropped.
void hunk_put(ref Hunk[] hunks, Hunk h)
{
    if (h.length == 0)
        return;
    if (hunks.length && hunks[$ - 1].kind == h.kind)
    {
        hunks[$ - 1].length += h.length;
        return;
    }
    h.cell = hunks.length ? hunks[$ - 1].cell + hunks[$ - 1].length : 0;
    hunks ~= h;
}

/// Append `length` bytes of `kind` after the last hunk.
void hunk_add(ref Hunk[] hunks, HunkKind kind, long length)
{
    long left, right;
    if (hunks.length)
    {
        left  = hunks[$ - 1].left + hunk_left_length(hunks[$ - 1]);
        right = hunks[$ - 1].right + hunk_right_length(hunks[$ - 1]);
    }
    hunk_put(hunks, Hunk(left, right, length, kind));
}

/// Start of `h` on the right side, or on the left.
long hunk_start(ref const(Hunk) h, bool right)
{
    return right ? h.right : h.left;
}

/// Byte count of `h` on the right side, or on the left.
long hunk_side_length(ref const(Hunk) h, bool right)
{
    return right ? hunk_right_length(h) : hunk_left_length(h);
}

/// Kind of bytes found on the right side only, or on the left only.
HunkKind hunk_lone(bool right)
{
    return right ? HunkKind.insert : HunkKind.remove;
}

/// Append `removed` left bytes at `left` replaced by `inserted` right bytes at
/// `right`: changed as far as both go, the rest removed or inserted.
void edits_put(ref Hunk[] hunks, long left, long removed, long right, long inserted)
{
    long common = min(removed, inserted);
    hunk_put(hunks, Hunk(left, right, common, HunkKind.change));
    if (removed > common)
        hunk_put(hunks, Hunk(left + common, right + common, removed - common, HunkKind.remove));
    else if (inserted > common)
        hunk_put(hunks, Hunk(left + common, right + common, inserted - common, HunkKind.insert));
}

/// Align the gap `left .. leftEnd` against `right .. rightEnd`, or false if
/// canceled.
bool gap_align(ref DiffContext ctx, ref Aligner al, long left, long leftEnd,
    long right, long rightEnd)
{
    long prefix;
    if (common_prefix(ctx, left, right, min(leftEnd - left, rightEnd - right), prefix) == false)
        return false;
    hunk_put(al.hunks, Hunk(left, right, prefix, HunkKind.same));
    left  += prefix;
    right += prefix;

    long suffix;
    if (common_suffix(ctx, leftEnd, rightEnd, min(leftEnd - left, rightEnd - right), suffix) == false)
        return false;
    leftEnd  -= suffix;
    rightEnd -= suffix;

    gap_core(ctx, al, left, leftEnd - left, right, rightEnd - right);
    hunk_put(al.hunks, Hunk(leftEnd, rightEnd, suffix, HunkKind.same));
    return true;
}

/// Align a gap whose first and last bytes differ.
void gap_core(ref DiffContext ctx, ref Aligner al, long left, long leftLength,
    long right, long rightLength)
{
    long skew = leftLength > rightLength ? leftLength - rightLength : rightLength - leftLength;
    if (skew == 0 || leftLength == 0 || rightLength == 0 || skew > SKEW_MAX ||
        leftLength > GAP_MAX || rightLength > GAP_MAX)
    {
        edits_put(al.hunks, left, leftLength, right, rightLength);
        return;
    }

    if (al.gapLeft.length == 0)
    {
        al.gapLeft  = new ubyte[GAP_MAX];
        al.gapRight = new ubyte[GAP_MAX];
    }
    ubyte[] a = ctx.left.view(left, al.gapLeft[0 .. cast(size_t) leftLength]);
    ubyte[] b = ctx.right.view(right, al.gapRight[0 .. cast(size_t) rightLength]);
    if (a.length != leftLength || b.length != rightLength)
    {
        edits_put(al.hunks, left, leftLength, right, rightLength);
        return;
    }
    band_align(a, b, al.cost, al.trace, al.script);

    long removed, inserted, run;
    void settle()
    {
        if (run == 0)
            return;
        if (run < EQUAL_MIN)
        {
            removed  += run;
            inserted += run;
        }
        else
        {
            edits_put(al.hunks, left, removed, right, inserted);
            left  += removed;
            right += inserted;
            hunk_put(al.hunks, Hunk(left, right, run, HunkKind.same));
            left  += run;
            right += run;
            removed  = 0;
            inserted = 0;
        }
        run = 0;
    }
    foreach (Edit e; al.script)
    {
        final switch (e)
        {
        case Edit.same:
            ++run;
            break;
        case Edit.change:
            settle();
            ++removed;
            ++inserted;
            break;
        case Edit.remove:
            settle();
            ++removed;
            break;
        case Edit.insert:
            settle();
            ++inserted;
            break;
        }
    }
    settle();
    edits_put(al.hunks, left, removed, right, inserted);
}

/// Slide each lone run as late as the equal bytes after it allow, its bytes
/// turning over (zeros inserted among zeros go to their end). False if
/// canceled.
bool hunks_slide(ref DiffContext ctx, ref Hunk[] hunks)
{
    Hunk[] result;
    result.reserve(hunks.length);
    long taken; // bytes moved off the start of the next hunk
    foreach (size_t i, ref const(Hunk) h; hunks)
    {
        long length = h.length - taken;
        taken = 0;
        bool lone = h.kind == HunkKind.insert || h.kind == HunkKind.remove;
        if (lone && i + 1 < hunks.length && hunks[i + 1].kind == HunkKind.same)
        {
            bool right = h.kind == HunkKind.insert;
            if (slide_length(ctx, right ? ctx.right : ctx.left, hunk_start(h, right), h.length,
                hunks[i + 1].length, taken) == false)
                return false;
            hunk_add(result, HunkKind.same, taken);
        }
        hunk_add(result, h.kind, length);
    }
    hunks = result;
    return true;
}

/// Count of bytes of `ed` a run of `length` at `at` can slide over, each byte
/// after it equal to the one leaving its start, up to `most`. False if
/// canceled.
bool slide_length(ref DiffContext ctx, IDocumentEditor ed, long at, long length, long most,
    out long count)
{
    while (count < most)
    {
        if (diff_halted(ctx))
            return false;
        size_t n = cast(size_t) min(cast(long) ctx.window.length, most - count);
        ubyte[] a = ed.view(at + count, ctx.window[0 .. n]);
        ubyte[] b = ed.view(at + length + count, ctx.peerWindow[0 .. n]);
        size_t got = min(a.length, b.length);
        size_t i;
        while (i < got && a[i] == b[i])
            ++i;
        count += i;
        if (i < n)
            break;
    }
    return true;
}

/// Count of equal bytes from `left` and `right` onward, up to `most`, or false
/// if canceled.
bool common_prefix(ref DiffContext ctx, long left, long right, long most, out long count)
{
    while (count < most)
    {
        if (diff_halted(ctx))
            return false;
        size_t n = cast(size_t) min(cast(long) ctx.window.length, most - count);
        ubyte[] a = ctx.left.view(left + count, ctx.window[0 .. n]);
        ubyte[] b = ctx.right.view(right + count, ctx.peerWindow[0 .. n]);
        size_t got = min(a.length, b.length);
        size_t i;
        while (i < got && a[i] == b[i])
            ++i;
        count += i;
        if (i < n)
            break;
    }
    return true;
}

/// Count of equal bytes before `leftEnd` and `rightEnd`, up to `most`, or false
/// if canceled.
bool common_suffix(ref DiffContext ctx, long leftEnd, long rightEnd, long most, out long count)
{
    while (count < most)
    {
        if (diff_halted(ctx))
            return false;
        size_t n = cast(size_t) min(cast(long) ctx.window.length, most - count);
        ubyte[] a = ctx.left.view(leftEnd - count - n, ctx.window[0 .. n]);
        ubyte[] b = ctx.right.view(rightEnd - count - n, ctx.peerWindow[0 .. n]);
        if (a.length < n || b.length < n)
            break;
        size_t i;
        while (i < n && a[n - 1 - i] == b[n - 1 - i])
            ++i;
        count += i;
        if (i < n)
            break;
    }
    return true;
}

/// Alignment of `x` to `y` into `script`, straying at most BAND_SLACK bytes
/// past the band their size difference sets. A mismatch costs 1, an inserted
/// or removed byte GAP_COST. Ties put insertions and removals last, so offsets
/// stay paired as long as they can. `cost` and `trace` are scratch.
void band_align(const(ubyte)[] x, const(ubyte)[] y, ref int[] cost, ref ubyte[] trace,
    ref Edit[] script)
{
    enum ubyte PAIR = 0, DROP = 1, ADD = 2;
    enum int FAR = int.max / 2;
    long n = cast(long) x.length;
    long m = cast(long) y.length;
    // Diagonal d = j - i, kept within [low, low + width).
    long low = min(0L, m - n) - BAND_SLACK;
    size_t width = cast(size_t)((m > n ? m - n : n - m) + 2 * BAND_SLACK + 1);
    cost.length  = 2 * width;
    trace.length = cast(size_t)(n + 1) * width;
    int[] prev = cost[0 .. width];
    int[] row  = cost[width .. $];

    foreach (size_t k; 0 .. width)
    {
        long j = low + cast(long) k;
        prev[k] = j >= 0 && j <= m ? cast(int) j * GAP_COST : FAR;
        trace[k] = ADD;
    }
    for (long i = 1; i <= n; ++i)
    {
        ubyte[] moves = trace[cast(size_t) i * width .. cast(size_t)(i + 1) * width];
        foreach (size_t k; 0 .. width)
        {
            long j = i + low + cast(long) k;
            if (j < 0 || j > m)
            {
                row[k] = FAR;
                continue;
            }
            int best = FAR;
            ubyte move = PAIR;
            if (j >= 1 && prev[k] < FAR)
                best = prev[k] + (x[cast(size_t) i - 1] == y[cast(size_t) j - 1] ? 0 : 1);
            if (k + 1 < width && prev[k + 1] < FAR && prev[k + 1] + GAP_COST <= best)
            {
                best = prev[k + 1] + GAP_COST;
                move = DROP;
            }
            if (k >= 1 && row[k - 1] < FAR && row[k - 1] + GAP_COST <= best)
            {
                best = row[k - 1] + GAP_COST;
                move = ADD;
            }
            row[k]   = best;
            moves[k] = move;
        }
        int[] swap = prev;
        prev = row;
        row  = swap;
    }

    script.length = 0;
    long i = n;
    size_t k = cast(size_t)(m - n - low);
    while (i > 0 || i + low + cast(long) k > 0)
    {
        long j = i + low + cast(long) k;
        final switch (trace[cast(size_t) i * width + k])
        {
        case PAIR:
            script ~= x[cast(size_t) i - 1] == y[cast(size_t) j - 1] ? Edit.same : Edit.change;
            --i;
            break;
        case DROP:
            script ~= Edit.remove;
            --i;
            ++k;
            break;
        case ADD:
            script ~= Edit.insert;
            --k;
            break;
        }
    }
    reverse(script);
}

version (unittest)
{
    import ddhx.editor.dummy : DummyDocumentEditor;

    /// Hunks of `a` against `b`, asserting they tile both and same hunks match.
    Hunk[] test_align(immutable(ubyte)[] a, immutable(ubyte)[] b)
    {
        DiffContext ctx;
        ctx.left  = new DummyDocumentEditor(a);
        ctx.right = new DummyDocumentEditor(b);
        Hunk[] hunks;
        assert(diff_align(ctx, hunks));

        long l, r, c;
        foreach (size_t i, ref const(Hunk) h; hunks)
        {
            assert(h.left == l && h.right == r && h.cell == c);
            c += h.length;
            assert(h.length > 0);
            assert(i == 0 || hunks[i - 1].kind != h.kind);
            if (h.kind == HunkKind.same)
                assert(a[cast(size_t) l .. cast(size_t)(l + h.length)] ==
                    b[cast(size_t) r .. cast(size_t)(r + h.length)]);
            l += hunk_left_length(h);
            r += hunk_right_length(h);
        }
        assert(l == a.length && r == b.length);
        return hunks;
    }

    /// `size` pseudo-random bytes from `seed`.
    immutable(ubyte)[] test_noise(size_t size, ulong seed)
    {
        ubyte[] data = new ubyte[size];
        foreach (ref ubyte b; data)
        {
            seed += 0x9e3779b97f4a7c15;
            b = cast(ubyte) mix64(seed);
        }
        return cast(immutable(ubyte)[]) data;
    }
}

// Edges: empty sides, identical sides, small texts below a chunk.
unittest
{
    alias H = Hunk;
    alias K = HunkKind;
    immutable(ubyte)[] hello = cast(immutable(ubyte)[]) "hello world";

    assert(test_align(null, null).length == 0);
    assert(test_align(null, hello) == [H(0, 0, 11, K.insert)]);
    assert(test_align(hello, null) == [H(0, 0, 11, K.remove)]);
    assert(test_align(hello, hello) == [H(0, 0, 11, K.same)]);
    assert(test_align(hello, cast(immutable(ubyte)[]) "hello, world") ==
        [H(0, 0, 5, K.same), H(5, 5, 1, K.insert, 5), H(5, 6, 6, K.same, 6)]);
    assert(test_align(hello, cast(immutable(ubyte)[]) "jello world") ==
        [H(0, 0, 1, K.change), H(1, 1, 10, K.same, 1)]);
}

// Insertion, removal and change far apart in a megabyte.
unittest
{
    alias H = Hunk;
    alias K = HunkKind;
    immutable(ubyte)[] a = test_noise(1 << 20, 1);
    immutable(ubyte)[] b =
        a[0 .. 1000] ~ test_noise(37, 2) ~
        a[1000 .. 500_000] ~ a[500_100 .. 700_000] ~
        test_noise(10, 3) ~ a[700_010 .. $];
    Hunk[] hunks = test_align(a, b);
    assert(hunks == [
        H(0, 0, 1000, K.same),
        H(1000, 1000, 37, K.insert, 1000),
        H(1000, 1037, 499_000, K.same, 1037),
        H(500_000, 500_037, 100, K.remove, 500_037),
        H(500_100, 500_037, 199_900, K.same, 500_137),
        H(700_000, 699_937, 10, K.change, 700_037),
        H(700_010, 699_947, a.length - 700_010, K.same, 700_047),
    ], "hunks");

    assert(diff_hunk_at(hunks, 0, false) == 0);
    assert(diff_hunk_at(hunks, 1000, false) == 2); // Insert has no left bytes.
    assert(diff_hunk_at(hunks, 1000, true) == 1);
    assert(diff_hunk_at(hunks, 500_050, false) == 3);
    assert(diff_hunk_at(hunks, a.length, false) == hunks.length);
}

// Several edits in one gap.
unittest
{
    immutable(ubyte)[] a = test_noise(4096, 4);
    immutable(ubyte)[] b = a[0 .. 100] ~ a[103 .. 2000] ~ test_noise(5, 5) ~ a[2000 .. $];
    Hunk[] hunks = test_align(a, b);
    long removed, inserted;
    foreach (ref const(Hunk) h; hunks)
    {
        if (h.kind == HunkKind.remove)
            removed += h.length;
        else if (h.kind == HunkKind.insert)
            inserted += h.length;
        else
            assert(h.kind == HunkKind.same);
    }
    assert(removed == 3 && inserted == 5);
}

// A moved block is removed in one place and inserted in another.
unittest
{
    immutable(ubyte)[] a = test_noise(256 * 1024, 6);
    immutable(ubyte)[] b = a[0 .. 10_000] ~ a[50_000 .. 200_000] ~ a[10_000 .. 50_000] ~ a[200_000 .. $];
    long removed, inserted;
    foreach (ref const(Hunk) h; test_align(a, b))
    {
        if (h.kind == HunkKind.remove)
            removed += h.length;
        else if (h.kind == HunkKind.insert)
            inserted += h.length;
    }
    assert(removed == 40_000 && inserted == 40_000);
}

// Unrelated sides fall back to changed bytes, zero runs to a plain insertion.
unittest
{
    alias H = Hunk;
    alias K = HunkKind;
    assert(test_align(test_noise(100_000, 7), test_noise(90_000, 8)) ==
        [H(0, 0, 90_000, K.change), H(90_000, 90_000, 10_000, K.remove, 90_000)]);

    immutable(ubyte)[] zeros = new immutable(ubyte)[200_000];
    assert(test_align(zeros, zeros ~ zeros[0 .. 5]) ==
        [H(0, 0, 200_000, K.same), H(200_000, 200_000, 5, K.insert, 200_000)]);
}

// Mostly zeros: overwrites stay paired, zeros appended stay at the end.
unittest
{
    alias H = Hunk;
    alias K = HunkKind;
    ubyte[] a = new ubyte[0x1000];
    a[0x100 .. 0x104] = [ 0xca, 0xfe, 0xba, 0xbe ];
    a[0x300 .. 0x304] = [ 0xca, 0xfe, 0xba, 0xbe ];
    ubyte[] b = a ~ new ubyte[0x10];
    b[0x10 .. 0x14] = 0xee;
    b[0x200] = 0xee;
    assert(test_align(a.idup, b.idup) == [
        H(0, 0, 0x10, K.same),
        H(0x10, 0x10, 4, K.change, 0x10),
        H(0x14, 0x14, 0x1ec, K.same, 0x14),
        H(0x200, 0x200, 1, K.change, 0x200),
        H(0x201, 0x201, 0xdff, K.same, 0x201),
        H(0x1000, 0x1000, 0x10, K.insert, 0x1000),
    ]);
}

// Cells: left "abcXYZdef" against right "abcdefQ".
unittest
{
    alias K = HunkKind;
    Hunk[] hunks;
    hunk_add(hunks, K.same, 3);
    hunk_add(hunks, K.remove, 3);
    hunk_add(hunks, K.same, 3);
    hunk_add(hunks, K.insert, 1);
    assert(diff_cell_count(hunks) == 10);

    assert(diff_cell_of(hunks, false, 4) == 4);
    assert(diff_cell_of(hunks, true, 3) == 6);   // "d" after the gap
    assert(diff_cell_of(hunks, false, 9) == 10); // append slot
    assert(diff_cell_of(hunks, true, 7) == 10);

    bool gap;
    assert(diff_byte_at(hunks, true, 4, gap) == 3 && gap);
    assert(diff_byte_at(hunks, true, 9, gap) == 6 && gap == false);
    assert(diff_byte_at(hunks, false, 9, gap) == 9 && gap);
    assert(diff_byte_at(hunks, false, 12, gap) == 9 && gap);
    assert(diff_byte_at(hunks, false, 5, gap) == 5 && gap == false);
}

// Stepping between differences: left "abcXYZdefghij", right "abcdefgQij".
unittest
{
    alias K = HunkKind;
    Hunk[] hunks;
    hunk_add(hunks, K.same, 3);
    hunk_add(hunks, K.remove, 3);
    hunk_add(hunks, K.same, 4);
    hunk_add(hunks, K.change, 1);
    hunk_add(hunks, K.same, 2);

    DiffContext ctx;
    ctx.left  = new DummyDocumentEditor(cast(immutable(ubyte)[]) "abcXYZdefghij");
    ctx.right = new DummyDocumentEditor(cast(immutable(ubyte)[]) "abcdefgQij");
    long at;
    long step(bool right, long from, bool backward)
    {
        assert(diff_step(ctx, hunks, right, from, backward, at));
        return at;
    }

    assert(step(true, 0, false) == 3); // gap: the byte after it
    assert(step(true, 3, false) == 7);
    assert(step(true, 7, false) == -1);
    assert(step(false, 0, false) == 3);
    assert(step(false, 4, false) == 10); // from inside the removal

    assert(step(true, 9, true) == 7);
    assert(step(true, 7, true) == 3);
    assert(step(true, 3, true) == -1); // the gap lands on the caret
    assert(step(false, 12, true) == 10);
    assert(step(false, 10, true) == 3);
    assert(step(false, 5, true) == 3); // inside the removal: its start

    // Gaps at the end have no byte after them to land on.
    hunks = null;
    hunk_add(hunks, K.same, 3);
    hunk_add(hunks, K.insert, 2);
    ctx.left  = new DummyDocumentEditor(cast(immutable(ubyte)[]) "abc");
    ctx.right = new DummyDocumentEditor(cast(immutable(ubyte)[]) "abcde");
    assert(step(true, 0, false) == 3);
    assert(step(false, 0, false) == -1);
    assert(step(false, 3, true) == -1);
}

// Edits shift the alignment.
unittest
{
    alias H = Hunk;
    alias K = HunkKind;
    Hunk[] base;
    hunk_add(base, K.same, 10);
    hunk_add(base, K.insert, 4);
    hunk_add(base, K.same, 10);

    // Inside a hunk: splits it.
    Hunk[] h = base.dup;
    diff_shift(h, false, 5, 2);
    assert(h == [H(0, 0, 5, K.same), H(5, 5, 2, K.remove, 5), H(7, 5, 5, K.same, 7),
        H(12, 10, 4, K.insert, 12), H(12, 14, 10, K.same, 16)]);

    // Right side, next to its own lone bytes: joins them.
    h = base.dup;
    diff_shift(h, true, 12, 3);
    assert(h == [H(0, 0, 10, K.same), H(10, 10, 7, K.insert, 10), H(10, 17, 10, K.same, 17)]);

    // At the end.
    h = base.dup;
    diff_shift(h, false, 20, 1);
    assert(h[$ - 1] == H(20, 24, 1, K.remove, 24));

    // Removing across both kinds: lone bytes vanish, paired ones leave gaps.
    h = base.dup;
    diff_shift(h, true, 8, -8); // right 8 .. 16: 2 same, 4 lone, 2 same
    assert(h == [H(0, 0, 8, K.same), H(8, 8, 4, K.remove, 8), H(12, 8, 8, K.same, 12)]);

    // Every hunk keeps tiling after a run of edits.
    h = base.dup;
    diff_shift(h, false, 0, 3);
    diff_shift(h, true, 0, -24);
    diff_shift(h, false, 10, -13);
    long l, r, c;
    foreach (ref const(Hunk) x; h)
    {
        assert(x.left == l && x.right == r && x.cell == c);
        l += hunk_left_length(x);
        r += hunk_right_length(x);
        c += x.length;
    }
    assert(l == 10 && r == 0);
}

// Cancel.
unittest
{
    shared bool stop = true;
    DiffContext ctx;
    ctx.left   = new DummyDocumentEditor(test_noise(1000, 9));
    ctx.right  = new DummyDocumentEditor(test_noise(1000, 10));
    ctx.cancel = &stop;
    Hunk[] hunks;
    assert(diff_align(ctx, hunks) == false);
}
