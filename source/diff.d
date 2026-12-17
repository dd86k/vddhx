/// Content alignment of two documents for Compare, insertions and removals
/// included.
///
/// Both sides are cut into content-defined chunks, so an insertion only moves
/// the cuts near it. Chunks found once on each side are anchors, and the
/// longest run of anchors in the same order on both sides is kept. Gaps
/// between anchors are trimmed of common bytes, then aligned with a bounded
/// Myers diff. Offset alignment (ui/diff.d) needs none of this.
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
struct Hunk
{
    long left;     /// Start on the left.
    long right;    /// Start on the right.
    long length;   /// Byte count on each side holding bytes.
    HunkKind kind; /// What the bytes are.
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
    if (ctx.window.length == 0)
    {
        ctx.window     = new ubyte[DIFF_WINDOW];
        ctx.peerWindow = new ubyte[DIFF_WINDOW];
    }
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
        const(Hunk)* h = &hunks[mid];
        long end = right ? h.right + hunk_right_length(*h) : h.left + hunk_left_length(*h);
        if (end <= offset)
            lo = mid + 1;
        else
            hi = mid;
    }
    return lo;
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
/// Longest gap side read for Myers. Longer gaps count as changed.
enum long GAP_MAX = 16 * 1024;
/// Most edits Myers looks for before a gap counts as changed.
enum int EDIT_MAX = 256;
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

/// Myers edit step.
enum Edit : ubyte
{
    same,
    remove,
    insert,
}

/// Hunks being built and buffers reused across gaps.
struct Aligner
{
    Hunk[] hunks;      /// Output.
    ubyte[] gapLeft;   /// Left gap bytes.
    ubyte[] gapRight;  /// Right gap bytes.
    int[] trace;       /// Myers frontier per edit count.
    Edit[] script;     /// Myers edit script.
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
    hunks ~= h;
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
    if (skew == 0 || leftLength == 0 || rightLength == 0 || skew > EDIT_MAX ||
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
    if (a.length != leftLength || b.length != rightLength ||
        myers(a, b, EDIT_MAX, al.trace, al.script) == false)
    {
        edits_put(al.hunks, left, leftLength, right, rightLength);
        return;
    }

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

/// Shortest edit script from `x` to `y` into `script`, or false past `limit`
/// edits. `trace` is scratch.
bool myers(const(ubyte)[] x, const(ubyte)[] y, int limit, ref int[] trace, ref Edit[] script)
{
    int n = cast(int) x.length;
    int m = cast(int) y.length;
    int most = min(n + m, limit);
    int offset = most + 1;
    size_t width = 2 * most + 3;

    // v[offset + k]: furthest x on diagonal k. trace holds v before each round.
    int[] v = new int[width];
    trace.length = 0;
    int found = -1;
    Lsearch: for (int d; d <= most; ++d)
    {
        trace ~= v;
        for (int k = -d; k <= d; k += 2)
        {
            int px = (k == -d || (k != d && v[offset + k - 1] < v[offset + k + 1]))
                ? v[offset + k + 1]
                : v[offset + k - 1] + 1;
            int py = px - k;
            while (px < n && py < m && x[px] == y[py])
            {
                ++px;
                ++py;
            }
            v[offset + k] = px;
            if (px >= n && py >= m)
            {
                found = d;
                break Lsearch;
            }
        }
    }
    if (found < 0)
        return false;

    script.length = 0;
    int cx = n, cy = m;
    for (int d = found; d >= 0; --d)
    {
        const(int)[] pv = trace[d * width .. (d + 1) * width];
        int k = cx - cy;
        int pk = (k == -d || (k != d && pv[offset + k - 1] < pv[offset + k + 1])) ? k + 1 : k - 1;
        int px = pv[offset + pk];
        int py = px - pk;
        while (cx > px && cy > py)
        {
            script ~= Edit.same;
            --cx;
            --cy;
        }
        if (d > 0)
            script ~= cx == px ? Edit.insert : Edit.remove;
        cx = px;
        cy = py;
    }
    reverse(script);
    return true;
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

        long l, r;
        foreach (size_t i, ref const(Hunk) h; hunks)
        {
            assert(h.left == l && h.right == r);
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
        [H(0, 0, 5, K.same), H(5, 5, 1, K.insert), H(5, 6, 6, K.same)]);
    assert(test_align(hello, cast(immutable(ubyte)[]) "jello world") ==
        [H(0, 0, 1, K.change), H(1, 1, 10, K.same)]);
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
        H(1000, 1000, 37, K.insert),
        H(1000, 1037, 499_000, K.same),
        H(500_000, 500_037, 100, K.remove),
        H(500_100, 500_037, 199_900, K.same),
        H(700_000, 699_937, 10, K.change),
        H(700_010, 699_947, a.length - 700_010, K.same),
    ], "hunks");

    assert(diff_hunk_at(hunks, 0, false) == 0);
    assert(diff_hunk_at(hunks, 1000, false) == 2); // Insert has no left bytes.
    assert(diff_hunk_at(hunks, 1000, true) == 1);
    assert(diff_hunk_at(hunks, 500_050, false) == 3);
    assert(diff_hunk_at(hunks, a.length, false) == hunks.length);
}

// Several edits in one gap, aligned by Myers.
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
        [H(0, 0, 90_000, K.change), H(90_000, 90_000, 10_000, K.remove)]);

    immutable(ubyte)[] zeros = new immutable(ubyte)[200_000];
    assert(test_align(zeros, zeros ~ zeros[0 .. 5]) ==
        [H(0, 0, 200_000, K.same), H(200_000, 200_000, 5, K.insert)]);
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
