/// Structure overlay: parsers register named spans (fields, records, chunks)
/// that the grid borders, the theme colors, and the status bar names.
///
/// Parsing is incremental: the cache only drives a parser up to the offset
/// asked for. Spans nest but never straddle, so they're a sorted array with
/// parent links (binary search, walk up for ancestors). Parsers must register
/// in ascending order. Seeking backwards is unsupported.
///
/// An edit reparses from the start of the outermost span covering it, so a
/// parser registering one span over the whole document reparses everything on
/// each edit. Only open real containers.
/// Authors: dd86k <dd@dax.moe>
module structure;

import std.algorithm.comparison : min;
import std.algorithm.searching : canFind;
import std.algorithm.mutation : remove, reverse;
import std.conv : to;
import std.format : format;
import std.string : stripRight;
import std.system : Endian;

import ddhx.charset : Charset, ASCII;
import ddhx.inspector : InspectorType, byteSize;

/// Span or byte role. The theme maps each to a color.
enum StructureRole
{
    // Unclaimed: containers, or bytes no span covers. Never a classifier answer.
    none,

    // Classifier roles, for bytes no structure claims.
    zero,
    printable,
    whitespace,
    control,
    unmapped,

    // Structure field roles.
    magic,
    version_, // "version" is a D keyword
    length,
    offset,
    count,
    flags,
    scalar,
    text,
    timestamp,
    checksum,
    reserved,
    data,
}

/// Byte order of a span, `none` where it means nothing (text, magic, data).
/// Containers carry one too, so fields inside take it as their region's.
enum StructureOrder : ubyte
{
    none,
    little,
    big,
}

/// Number type of a field, `none` for anything else. Same order as ddhx's
/// InspectorType, one past it.
enum StructureType : ubyte
{
    none,
    u8,
    u16,
    u32,
    u64,
    i8,
    i16,
    i32,
    i64,
    f32,
    f64,
}

/// Size in bytes of `type`, 0 for `none`.
size_t structure_type_size(StructureType type)
{
    final switch (type)
    {
    case StructureType.none:
        return 0;
    case StructureType.u8, StructureType.i8:
        return 1;
    case StructureType.u16, StructureType.i16:
        return 2;
    case StructureType.u32, StructureType.i32, StructureType.f32:
        return 4;
    case StructureType.u64, StructureType.i64, StructureType.f64:
        return 8;
    }
}

/// ddhx inspector type for `type`, which can't be `none`.
InspectorType structure_inspector_type(StructureType type)
in (type != StructureType.none)
{
    return cast(InspectorType)(type - 1);
}

/// Unsigned type `width` bytes wide, `none` for other widths.
StructureType structure_unsigned(size_t width)
{
    switch (width)
    {
    case 1: return StructureType.u8;
    case 2: return StructureType.u16;
    case 4: return StructureType.u32;
    case 8: return StructureType.u64;
    default: return StructureType.none;
    }
}

/// Phobos byte order for `order`, little-endian for `none`.
Endian structure_endian(StructureOrder order)
{
    return order == StructureOrder.big ? Endian.bigEndian : Endian.littleEndian;
}

unittest
{
    static foreach (string m; __traits(allMembers, InspectorType))
        assert(structure_inspector_type(__traits(getMember, StructureType, m)) ==
            __traits(getMember, InspectorType, m));
    foreach (StructureType t; StructureType.u8 .. StructureType.max)
        assert(structure_type_size(t) == byteSize(structure_inspector_type(t)));
    assert(structure_type_size(StructureType.f64) == 8);
    assert(structure_unsigned(4) == StructureType.u32);
    assert(structure_unsigned(3) == StructureType.none);
    assert(structure_endian(StructureOrder.none) == Endian.littleEndian);
}

/// Role of a byte no structure claims, one of the classifier buckets.
///
/// Charset-bound: buckets follow the text lane's encoding (EBCDIC 0xC1 is 'A',
/// printable). Colors per role never change by charset.
///
/// `control` and `whitespace` are by mapped code point, not glyph: CP437 draws
/// all of C0, but calling those printable would color everything the same.
/// `unmapped`: nothing to draw (includes soft hyphen and private use).
StructureRole structure_classify(ubyte value, immutable(Charset)* set = &ASCII)
{
    if (value == 0)
        return StructureRole.zero;
    dchar c = set.decode(value);
    if (c == '\t' || c == '\n' || c == '\r' || c == 0x85) // 0x85: NEL (EBCDIC newline)
        return StructureRole.whitespace;
    if (c < 0x20 || (c >= 0x7f && c < 0xa0))
        return StructureRole.control;
    return set.printable(value) ? StructureRole.printable : StructureRole.unmapped;
}

/// Display name for a role, empty for `none`. The member name, lowercase like
/// field names.
string structure_role_name(StructureRole role)
{
    return role != StructureRole.none ? role.to!string().stripRight("_") : null;
}

unittest
{
    assert(structure_classify(0x00) == StructureRole.zero);
    assert(structure_classify('A')  == StructureRole.printable);
    assert(structure_classify('\n') == StructureRole.whitespace);
    assert(structure_classify(0x01) == StructureRole.control);
    assert(structure_classify(0x80) == StructureRole.unmapped);
    assert(structure_classify(0x7f) == StructureRole.control); // DEL is in the set

    assert(structure_role_name(StructureRole.printable) == "printable");
    assert(structure_role_name(StructureRole.length) == "length");
    assert(structure_role_name(StructureRole.version_) == "version");
    assert(structure_role_name(StructureRole.none) is null);
}

/// Buckets follow the encoding.
unittest
{
    import ddhx.charset : charsets, findCharset;

    // EBCDIC: letters in the high half, controls up to 0x40, soft hyphen unmapped.
    immutable(Charset)* ebcdic = findCharset("ebcdic037");
    assert(structure_classify(0xc1, ebcdic) == StructureRole.printable);  // 'A'
    assert(structure_classify(0x40, ebcdic) == StructureRole.printable);  // space
    assert(structure_classify(0x25, ebcdic) == StructureRole.whitespace); // LF
    assert(structure_classify(0x15, ebcdic) == StructureRole.whitespace); // NEL
    assert(structure_classify(0x3f, ebcdic) == StructureRole.control);
    assert(structure_classify(0xff, ebcdic) == StructureRole.control);    // U+009F
    assert(structure_classify(0xca, ebcdic) == StructureRole.unmapped);

    // CP437 covers all 256, nothing unmapped. C0 is still control despite glyphs.
    immutable(Charset)* cp437 = findCharset("cp437");
    assert(structure_classify(0x80, cp437) == StructureRole.printable); // 'Ç'
    assert(structure_classify(0x01, cp437) == StructureRole.control);   // draws '☺'
    foreach (int i; 0 .. 256)
        assert(structure_classify(cast(ubyte) i, cp437) != StructureRole.unmapped);

    immutable(Charset)* mac = findCharset("macroman");
    assert(structure_classify(0xf0, mac) == StructureRole.unmapped); // Apple logo
    assert(structure_classify(0x80, mac) == StructureRole.printable);

    assert(structure_classify(0x85, findCharset("latin1")) == StructureRole.whitespace);
    assert(structure_classify(0x80, findCharset("win1252")) == StructureRole.printable); // '€'
    assert(structure_classify(0x81, findCharset("win1252")) == StructureRole.unmapped);

    // Consistent with the glyph table: printable implies drawable, unmapped
    // implies not. Not the converse (CP437 controls draw).
    foreach (immutable(Charset)* set; charsets)
        foreach (int i; 0 .. 256)
        {
            ubyte value = cast(ubyte) i;
            StructureRole role = structure_classify(value, set);
            assert(role != StructureRole.none); // never none, see StructureRole.none
            if (role == StructureRole.printable)
                assert(set.printable(value));
            else if (role == StructureRole.unmapped)
                assert(set.printable(value) == false);
        }
}

/// A registered span: a field or a container.
struct StructureSpan
{
    /// Document offset of the first byte.
    long at;
    /// Size in bytes, -1 until close() measures a container opened without one.
    long length;
    /// Color role, `none` for containers.
    StructureRole role;
    /// Field or container name, shown in the status bar.
    string name;
    /// Nesting level, 0 at top level, cached for border drawing.
    int depth;
    /// Index of the enclosing span in the span array, -1 at top level.
    int parent = -1;
    /// Alternates across adjacent same-role fields (e.g. IHDR's scalars) so
    /// the theme can tell them apart.
    bool shade;
    /// Number type, `none` unless registered by scalar().
    StructureType type;
    /// Byte order, `none` if it means nothing here. See structure_order.
    StructureOrder order;
    /// Top-level span decided in one step with the one before it, so reparse
    /// can't resume at it. See StructureBuilder.joinFrom.
    bool joined;
    /// Meaning of a number field's value, such as its enum member, or null.
    string value;
    /// Parser number of the declaration that made it, -1 if none. See
    /// StructureBuilder.origin.
    int origin = -1;
}

/// Read into `buf` from `at`. Returns the bytes read (short at end of document).
alias StructureReadFn = ubyte[] delegate(long at, ubyte[] buf);

/// Document parser. The cache calls `parse` repeatedly with increasing targets.
/// The builder keeps the resume position between calls.
///
/// A span may depend on bytes before it and up to STRUCTURE_LOOKAHEAD bytes
/// past its end, so an edit only reparses spans near it. Parsers setting
/// StructureBuilder.joinFrom may look further, see StructureDep.
interface IStructure
{
    /// Format name, for the status bar and tab.
    string name();

    /// Register spans until `until` is covered or the document ends.
    /// Returns: false when done.
    bool parse(ref StructureBuilder b, long until);

    /// Reset parser state after an edit. Parsing resumes from an earlier offset.
    /// The cursor is reset by the cache. Caches (e.g. interning) may be kept.
    void forget();
}

/// Bytes past a span's end a parser may read to decide it (e.g. a signature
/// that follows it). See structure_invalidate.
enum STRUCTURE_LOOKAHEAD = 8;

/// Max nesting depth. Deeper open() calls are dropped.
private enum STRUCTURE_MAX_DEPTH = 8;

/// Parse step decided by bytes past the look-ahead, or by the document size.
/// Edits touching either reparse from the step.
private struct StructureDep
{
    /// Offset the step started at.
    long at;
    /// End of the furthest byte it examined.
    long reach;
    /// Whether it used the document size.
    bool sized;
}

/// Parser output: a cursor, the reader, and the spans.
/// `at` is the only state kept between parse calls.
struct StructureBuilder
{
    /// Next field position. field()/open() advance it. Parsers may seek forward.
    long at;
    /// Document size in bytes, updated by structure_resize() after edits.
    long size;
    /// Byte order given to containers and scalar fields. open() saves it,
    /// close() restores it, and it survives between parse calls and edits.
    StructureOrder order;
    /// Top-level spans starting past this offset are joined to the one before
    /// them, so reparse resumes earlier. Parsers that can only resume at some
    /// offsets set it to the last one. structure_invalidate resets it.
    long joinFrom = long.max;
    /// Parser number of the declaration the next spans come from, -1 for
    /// none, so the UI can link a span to it.
    int origin = -1;

    /// Read `buf.length` bytes from `from`, short at end of document. Counts
    /// toward the look-ahead check.
    ubyte[] read(long from, ubyte[] buf)
    {
        ubyte[] got = scanRead(from, buf);
        if (got.length)
            examined(from + cast(long) got.length);
        return got;
    }

    /// Ditto, for scans reading ahead in blocks: only what examined() reports
    /// counts toward the look-ahead check.
    ubyte[] scanRead(long from, ubyte[] buf)
    {
        return readFn ? readFn(from, buf) : null;
    }

    /// Note bytes up to `end` were used to decide the current top-level span,
    /// which must end at most STRUCTURE_LOOKAHEAD bytes before it, unless the
    /// parser sets joinFrom.
    void examined(long end)
    {
        if (end > reach)
            reach = end;
    }

    /// Note the document size was used to decide the current step.
    /// For parsers setting joinFrom.
    void examinedSize()
    in (joinFrom != long.max, "no step to reparse from")
    {
        depend(0, true);
    }

    /// End a step, keeping what it examined past the cursor.
    /// For parsers setting joinFrom.
    void endStep()
    {
        reached(at);
    }

    /// Unsigned scalar of `width` bytes at the cursor, without advancing, in
    /// the builder's order (little-endian if none).
    /// Returns: 0 if the document ends inside it.
    ulong peek(size_t width)
    {
        return peekAt(at, width, structure_endian(order));
    }

    /// Ditto, in `endian`.
    ulong peek(size_t width, Endian endian)
    {
        return peekAt(at, width, endian);
    }

    /// Ditto, at `from`.
    ulong peekAt(long from, size_t width)
    {
        return peekAt(from, width, structure_endian(order));
    }

    /// Ditto, in `endian`.
    ulong peekAt(long from, size_t width, Endian endian)
    {
        if (width == 0 || width > 8)
            return 0;

        ubyte[8] buf = void;
        ubyte[] got = read(from, buf[0 .. width]);
        if (got.length < width)
            return 0;

        ulong value;
        if (endian == Endian.littleEndian)
            foreach_reverse (ubyte b; got)
                value = (value << 8) | b;
        else
            foreach (ubyte b; got)
                value = (value << 8) | b;
        return value;
    }

    /// Bytes from the cursor to the end of the document, 0 past it.
    long left() const
    {
        return at < size ? size - at : 0;
    }

    /// `length` cut to what's left of the document.
    long fit(ulong length) const
    {
        long rest = left();
        return length < cast(ulong) rest ? cast(long) length : rest;
    }

    /// Register a leaf of `length` bytes cut at the end of the document, none
    /// if nothing is left. Returns false if cut.
    bool fieldFit(StructureRole role, string name, ulong length)
    {
        long n = fit(length);
        if (n > 0)
            field(role, name, n);
        return n == length;
    }

    /// Register a leaf of `length` bytes at the cursor and advance past it.
    void field(StructureRole role, string name, long length, StructureOrder order = StructureOrder.none)
    {
        leaf(role, name, length, StructureType.none, order);
    }

    /// Register a number field of `type` at the cursor in the builder's order
    /// and advance past it. `value` names what its number means, or null.
    void scalar(StructureRole role, string name, StructureType type, string value = null)
    in (type != StructureType.none, "scalar without a type")
    {
        leaf(role, name, structure_type_size(type), type, order, value);
    }

    /// Ditto, cut at the end of the document as a plain field, none if nothing
    /// is left. Returns false if cut.
    bool scalarFit(StructureRole role, string name, StructureType type)
    in (type != StructureType.none, "scalar without a type")
    {
        long length = cast(long) structure_type_size(type);
        if (left() < length)
            return fieldFit(role, name, length);
        scalar(role, name, type);
        return true;
    }

    /// Register a leaf at the cursor and advance past it.
    private void leaf(StructureRole role, string name, long length,
        StructureType type, StructureOrder order, string value = null)
    in (length > 0, "empty field")
    in (at >= 0 && at + length <= size, "field past the document end")
    {
        // Leaves only, so containers between same-role fields don't break the run.
        bool shade = role == lastRole && at == lastEnd && !lastShade;
        size_t index = emit(role, name, length, shade, type, order);
        (*spans)[index].value = value;

        lastRole = role;
        lastShade = shade;
        lastEnd = at + length;
        at += length;
        if (depth == 0 && dropped == 0)
            reached(at);
    }

    /// Open a container at the cursor. The cursor doesn't move. `length` -1: close()
    /// measures it.
    ///
    /// No role: color belongs to the leaves. A role per record would color the
    /// whole file one way.
    void open(string name, long length = -1)
    in (length == -1 || (length > 0 && at >= 0 && at + length <= size), "container past the document end")
    {
        if (depth >= STRUCTURE_MAX_DEPTH)
        {
            ++dropped;
            return;
        }
        // Emit before incrementing depth: the parent link needs the container's own
        // depth.
        size_t index = emit(StructureRole.none, name, length, false, StructureType.none, order);
        orders[depth] = order;
        stack[depth++] = cast(int) index;
    }

    /// Rename the innermost open container, for names read from its own fields.
    void rename(string name)
    {
        if (dropped == 0 && depth > 0)
            (*spans)[stack[depth - 1]].name = name;
    }

    /// Close the innermost container. Measures it if open() was given -1.
    void close()
    {
        if (dropped)
        {
            --dropped;
            return;
        }
        if (depth <= 0)
            return;

        order = orders[--depth];
        StructureSpan* s = &(*spans)[stack[depth]];
        if (s.length < 0)
            s.length = at - s.at;
        assert(s.length > 0, "empty container");
        assert(at <= s.at + s.length, "children past their container");
        if (depth == 0)
            reached(s.at + s.length);
    }

    private:

    StructureReadFn readFn;
    StructureSpan[]* spans;
    int[STRUCTURE_MAX_DEPTH] stack;
    StructureOrder[STRUCTURE_MAX_DEPTH] orders; // order before each open
    int depth;
    int dropped; // opens dropped past the cap, for close() to match

    /// End of the furthest byte examined since the last top-level span.
    long reach;

    /// Steps to reparse for edits further than the look-ahead, by offset.
    StructureDep[] deps;

    /// Keep the step if the top-level span ending at `end` depended on bytes
    /// past the look-ahead, then start over for the next one.
    void reached(long end)
    {
        if (reach > end + STRUCTURE_LOOKAHEAD)
        {
            assert(joinFrom != long.max,
                format("span ending at %s decided by bytes up to %s, past STRUCTURE_LOOKAHEAD", end, reach));
            depend(reach, false);
        }
        reach = 0;
    }

    /// Add to what the current step depends on.
    void depend(long end, bool sized)
    {
        if (deps.length == 0 || deps[$ - 1].at != joinFrom)
            deps ~= StructureDep(joinFrom);
        StructureDep* d = &deps[$ - 1];
        if (end > d.reach)
            d.reach = end;
        d.sized = d.sized || sized;
    }

    // Last leaf, for shading.
    long lastEnd = long.min;
    StructureRole lastRole;
    bool lastShade;

    /// Add a span at the cursor under the open record, its index.
    size_t emit(StructureRole role, string name, long length, bool shade,
        StructureType type, StructureOrder order)
    {
        int parent = depth > 0 ? stack[depth - 1] : -1;
        assert(spans.length == 0 || (*spans)[$ - 1].at <= at, "spans out of order");
        assert(parent < 0 || length < 0 || (*spans)[parent].length < 0 ||
            at + length <= (*spans)[parent].at + (*spans)[parent].length, "span past its container");
        (*spans) ~= StructureSpan(at, length, role, name, depth, parent, shade, type, order);
        (*spans)[$ - 1].origin = origin;
        (*spans)[$ - 1].joined = depth == 0 && at > joinFrom;
        return spans.length - 1; // @suppress(dscanner.suspicious.length_subtraction)
    }
}

/// Interned names for tags of up to 4 bytes (chunk types, markers), so repeats
/// allocate once. Non-printable bytes become dots, keeping the width.
struct StructureTags
{
    /// Name for `raw`, cut to 4 bytes.
    string get(const(ubyte)[] raw)
    {
        if (raw.length > 4)
            raw = raw[0 .. 4];

        ulong key = cast(ulong) raw.length << 32; // tell "\0A" from "A"
        foreach (size_t i, ubyte c; raw)
            key |= cast(ulong) c << (i * 8);
        if (string* found = key in names)
            return *found;

        char[4] chars = void;
        foreach (size_t i, ubyte c; raw)
            chars[i] = c >= 0x20 && c < 0x7f ? cast(char) c : '.';

        string name = chars[0 .. raw.length].idup;
        names[key] = name;
        return name;
    }

    private string[ulong] names;
}

unittest
{
    StructureTags tags;
    string a = tags.get(cast(const(ubyte)[]) "IDAT");
    assert(a == "IDAT");
    assert(tags.get(cast(const(ubyte)[]) "IDAT") is a);
    assert(tags.get([ 0x00, 'A', 0xff, 'B' ]) == ".A.B");
    assert(tags.get(cast(const(ubyte)[]) "A") == "A");
    assert(tags.get([ 0x00, 'A' ]) == ".A");
    assert(tags.get(cast(const(ubyte)[]) "LISTx") == "LIST");
}

/// A structure bound to a document, with its spans parsed so far.
struct StructureCache
{
    private: // fields only. Struct used in ui

    IStructure impl;
    StructureSpan[] spans;
    StructureBuilder builder;
    bool exhausted;
    bool resized; // since the last structure_invalidate

    // Changes when the spans are bound or dropped. See structure_stamp.
    uint stamp;

    // Last answer, so in-order walks skip the search. See structure_index.
    size_t hint;

    // Indices of spans whose byte order the user flipped. See structure_flip.
    size_t[] flips;
}

/// Last stamp given out, see structure_stamp.
private __gshared uint structureStamps;

/// Number unique to this cache and its spans, new after each bind and edit, so
/// callers know when span indices are stale. 0 if never bound.
uint structure_stamp(ref const(StructureCache) c)
{
    return c.stamp;
}

/// Bind a structure and document to a cache, clearing it.
StructureCache structure_bind(IStructure impl, StructureReadFn readFn, long size)
{
    StructureCache c;
    c.impl = impl;
    if (impl)
        impl.forget(); // may have parsed another document
    c.builder.readFn = readFn;
    c.builder.size = size;
    c.builder.spans = &c.spans;
    c.stamp = ++structureStamps;
    return c;
}

/// Structure the cache runs, or null if unbound.
IStructure structure_impl(ref StructureCache c)
{
    return c.impl;
}

/// Format name, empty if unbound.
string structure_name(ref StructureCache c)
{
    return c.impl ? c.impl.name() : null;
}

/// Innermost span holding `at`, parsing as needed.
/// Returns: false if nothing covers it.
bool structure_at(ref StructureCache c, long at, out StructureSpan span)
{
    ptrdiff_t i = structure_index(c, at);
    if (i < 0)
        return false;
    span = c.spans[i];
    return true;
}

/// Ditto, `up` levels out from the innermost (0: innermost, 1: its container).
bool structure_ancestor(ref StructureCache c, long at, int up, out StructureSpan span)
{
    ptrdiff_t i = structure_index(c, at);
    for (; i >= 0 && up > 0; --up)
        i = c.spans[i].parent;
    if (i < 0)
        return false;
    span = c.spans[i];
    return true;
}

/// Span `level` levels in from the outermost over `at` (0: top-level record).
/// Counts from the top, unlike structure_ancestor, so all bytes of a record
/// agree at level 0 regardless of depth. For record borders.
/// Returns: false if nothing covers `at` or it's shallower than `level`.
bool structure_level(ref StructureCache c, long at, int level, out StructureSpan span)
{
    StructureSpan inner;
    if (structure_at(c, at, inner) == false)
        return false;

    int up = inner.depth - level;
    return up >= 0 && structure_ancestor(c, at, up, span);
}

/// Role at `at`, innermost span wins.
/// Returns: StructureRole.none if uncovered. Classify the byte instead.
StructureRole structure_role(ref StructureCache c, long at)
{
    StructureSpan span;
    return structure_at(c, at, span) ? span.role : StructureRole.none;
}

/// Byte order in force at `at`: the innermost span's, else its nearest
/// container's, inverted once per flipped span holding `at`.
/// Returns: StructureOrder.none if no span sets one, so the document's order
/// applies.
StructureOrder structure_order(ref StructureCache c, long at)
{
    StructureOrder order;
    bool flip;
    for (ptrdiff_t i = structure_index(c, at); i >= 0; i = c.spans[i].parent)
    {
        if (order == StructureOrder.none)
            order = c.spans[i].order;
        if (c.flips.canFind(i))
            flip = !flip;
    }
    if (flip == false || order == StructureOrder.none)
        return order;
    return order == StructureOrder.little ? StructureOrder.big : StructureOrder.little;
}

/// Flip the byte order of the span supplying it at `at`, or with `record` of
/// the nearest container with one, so everything inside follows. Flipping
/// again undoes it. Flips last until an edit reparses the span.
/// Returns: false if no such span, so the document's order applies.
bool structure_flip(ref StructureCache c, long at, bool record)
{
    ptrdiff_t i = structure_index(c, at);
    for (; i >= 0; i = c.spans[i].parent)
        if (c.spans[i].order != StructureOrder.none &&
            (record == false || c.spans[i].role == StructureRole.none))
            break;
    if (i < 0)
        return false;

    size_t before = c.flips.length;
    c.flips = c.flips.remove!(f => f == i);
    if (c.flips.length == before)
        c.flips ~= i;
    return true;
}

/// All spans, parsing up to `budget` of them. `whole` is false if cut short.
/// Spans are kept, so repeat calls are free.
const(StructureSpan)[] structure_spans(ref StructureCache c, size_t budget, out bool whole)
{
    while (c.spans.length < budget && structure_step(c))
    {
    }

    whole = c.exhausted && c.spans.length <= budget;
    return c.spans.length > budget ? c.spans[0 .. budget] : c.spans;
}

/// Span `i` of structure_spans, without parsing on.
/// Returns: false if there is none yet.
bool structure_span(ref const(StructureCache) c, size_t i, out StructureSpan span)
{
    if (i >= c.spans.length)
        return false;
    span = c.spans[i];
    return true;
}

/// Most spans structure_find_origin parses past the frontier looking for one.
enum size_t STRUCTURE_FIND_PARSE = 1 << 18;

/// First span from declaration `origin` ending past `from`, parsing up to
/// STRUCTURE_FIND_PARSE more spans. Returns false if none, `whole` false if
/// parsing stopped short of the end.
bool structure_find_origin(ref StructureCache c, int origin, long from, out StructureSpan span, out bool whole)
{
    size_t budget = c.spans.length + STRUCTURE_FIND_PARSE;
    for (size_t i;; ++i)
    {
        while (i >= c.spans.length)
        {
            if (c.spans.length >= budget || structure_step(c) == false)
            {
                whole = c.exhausted;
                return false;
            }
        }
        const(StructureSpan)* s = &c.spans[i];
        if (s.origin != origin || (s.length >= 0 && s.at + s.length <= from))
            continue;
        // A container still open has no length yet.
        while (c.spans[i].length < 0 && structure_step(c))
        {
        }
        span = c.spans[i];
        whole = true;
        return span.length > 0;
    }
}

/// Most spans structure_siblings parses past the frontier looking for more.
enum size_t STRUCTURE_SIBLING_PARSE = 1 << 16;

/// Spans in the same container as the one `level` levels in over `at` (see
/// structure_level), or top-level spans for level 0, in order. At most
/// `before` ahead of it and `after` past it, `cutBefore`/`cutAfter` set when
/// more were left out. `self` is its index in the result. Parses on as needed.
/// Returns: null if nothing that deep covers `at`.
StructureSpan[] structure_siblings(ref StructureCache c, long at, int level, size_t before, size_t after,
    out size_t self, out bool cutBefore, out bool cutAfter)
{
    ptrdiff_t i = structure_index(c, at);
    if (i < 0 || c.spans[i].depth < level)
        return null;
    while (c.spans[i].depth > level)
        i = c.spans[i].parent;
    int p = c.spans[i].parent;

    StructureSpan[] list;
    for (ptrdiff_t j = i - 1; j > p; --j)
    {
        if (c.spans[j].parent != p)
            continue;
        if (list.length == before)
        {
            cutBefore = true;
            break;
        }
        list ~= c.spans[j];
    }
    list.reverse();
    self = list.length;
    list ~= c.spans[i];

    // Sorted by start with children after parents: a span no deeper than the
    // container is past it.
    size_t limit = c.spans.length + STRUCTURE_SIBLING_PARSE;
    size_t past;
    for (size_t j = i + 1;; ++j)
    {
        while (j >= c.spans.length)
        {
            if (c.spans.length >= limit)
            {
                cutAfter = c.exhausted == false;
                return list;
            }
            if (structure_step(c) == false)
                return list;
        }
        if (p >= 0 && c.spans[j].depth <= c.spans[p].depth)
            return list;
        if (c.spans[j].parent != p)
            continue;
        if (past == after)
        {
            cutAfter = true;
            return list;
        }
        list ~= c.spans[j];
        ++past;
    }
}

/// Parse one byte past the frontier, so callers count spans as they come.
/// Returns: false once the parser is done.
private bool structure_step(ref StructureCache c)
{
    if (c.impl is null || c.exhausted)
        return false;
    c.builder.spans = &c.spans; // see structure_ensure
    long was = c.builder.at;
    if (c.impl.parse(c.builder, was + 1) == false || c.builder.at <= was)
        c.exhausted = true;
    return true;
}

/// Drop spans covering `from` onwards and reparse from the outermost span over
/// it, whose registration may depend on changed bytes. Spans are dropped, not
/// shifted like bookmarks. Spans ending up to STRUCTURE_LOOKAHEAD bytes before
/// `from` are reparsed too, as they may have read it, or been cut short by
/// the end of the document. So are steps depending on more, see StructureDep.
/// Flips on dropped spans go with them.
void structure_invalidate(ref StructureCache c, long from)
{
    // Not past the cursor, an earlier edit may still wait for its reparse.
    long resume = min(from, c.builder.at);
    foreach (ref const(StructureSpan) s; c.spans)
        if (s.at + s.length + STRUCTURE_LOOKAHEAD > from && s.at < resume)
            resume = s.at;
    foreach (ref const(StructureDep) d; c.builder.deps)
        if ((d.reach > from || (d.sized && c.resized)) && d.at < resume)
            resume = d.at;
    c.resized = false;

    // A joined span resumes from the top-level span its run starts with.
    bool back;
    foreach_reverse (ref const(StructureSpan) s; c.spans)
    {
        if (s.depth != 0 || s.at > resume)
            continue;
        if (back)
            resume = s.at;
        else if (s.at < resume)
            break;
        back = s.joined;
        if (back == false)
            break;
    }

    size_t keep;
    while (keep < c.spans.length && c.spans[keep].at < resume)
        ++keep;

    c.spans.length = keep;
    c.spans.assumeSafeAppend();
    c.flips = c.flips.remove!(f => f >= keep);
    c.builder.deps = c.builder.deps.remove!(d => d.at >= resume);
    if (c.impl)
        c.impl.forget();
    c.builder.at = resume;
    if (c.builder.depth > 0)
        c.builder.order = c.builder.orders[0];
    c.builder.depth = 0;
    c.builder.dropped = 0;
    c.builder.reach = 0;
    c.builder.joinFrom = long.max;

    // Resume the shade run from the surviving leaf so fields don't flip color.
    c.builder.lastEnd = long.min;
    c.builder.lastRole = StructureRole.none;
    c.builder.lastShade = false;
    foreach_reverse (ref const(StructureSpan) s; c.spans)
        if (s.role != StructureRole.none && s.at + s.length == resume)
        {
            c.builder.lastEnd = resume;
            c.builder.lastRole = s.role;
            c.builder.lastShade = s.shade;
            break;
        }

    c.exhausted = false;
    c.hint = 0;
    c.stamp = ++structureStamps;
}

/// Update the document size after an edit, before structure_invalidate.
void structure_resize(ref StructureCache c, long size)
{
    c.resized = c.resized || size != c.builder.size;
    c.builder.size = size;
}

/// Index of the innermost span holding `at`, or -1.
///
/// Sorted by start, children after parents: the last span starting at or
/// before `at` is the candidate. If it ends too early, the answer is one of its
/// ancestors.
ptrdiff_t structure_index(ref StructureCache c, long at)
{
    structure_ensure(c, at + 1);

    if (c.spans.length == 0)
        return -1;

    // Sequential walk: the hint still holds unless the next span starts inside.
    if (c.hint < c.spans.length && structure_holds(c.spans[c.hint], at) &&
        (c.hint + 1 >= c.spans.length || c.spans[c.hint + 1].at > at))
        return cast(ptrdiff_t) c.hint;

    size_t low;
    size_t high = c.spans.length;
    while (low < high)
    {
        size_t mid = low + (high - low) / 2;
        if (c.spans[mid].at <= at)
            low = mid + 1;
        else
            high = mid;
    }
    if (low == 0)
        return -1;

    ptrdiff_t i = cast(ptrdiff_t) low - 1;
    while (i >= 0 && structure_holds(c.spans[i], at) == false)
        i = c.spans[i].parent;

    if (i >= 0)
        c.hint = i;
    return i;
}

/// Whether span `s` covers offset `at`.
private bool structure_holds(ref const(StructureSpan) s, long at)
{
    return at >= s.at && at < s.at + s.length;
}

/// Parse until spans reach `until` or the parser is done.
private void structure_ensure(ref StructureCache c, long until)
{
    if (c.impl is null || c.exhausted || c.builder.at >= until)
        return;

    // Re-pointed here, not just at bind: the cache may have been copied.
    c.builder.spans = &c.spans;

    // Stop if the cursor doesn't move, else a no-op parse would spin.
    while (c.builder.at < until)
    {
        long was = c.builder.at;
        if (c.impl.parse(c.builder, until) == false || c.builder.at <= was)
        {
            c.exhausted = true;
            return;
        }
    }
}

version (unittest)
{
    // 4-byte magic, then 8-byte records (4-byte length + 4 bytes). Enough for
    // nesting, laziness and ancestors.
    private final class RecordStructure : IStructure
    {
        int calls; // parse calls

        string name() { return "record"; }
        void forget() {}

        bool parse(ref StructureBuilder b, long until)
        {
            ++calls;

            if (b.at == 0)
                b.field(StructureRole.magic, "magic", 4);

            while (b.at < until && b.at + 8 <= b.size)
            {
                b.open("record", 8);
                b.field(StructureRole.length, "length", 4);
                b.field(StructureRole.data, "payload", 4);
                b.close();
            }
            return b.at + 8 <= b.size;
        }
    }

    private StructureReadFn zeroReader()
    {
        return delegate(long at, ubyte[] buf) { buf[] = 0; return buf; };
    }

    /// Reader over `doc`, short at its end. For parser tests.
    StructureReadFn structure_reader_for(ubyte[] doc)
    {
        return delegate(long at, ubyte[] buf)
        {
            if (at < 0 || at >= doc.length)
                return buf[0 .. 0];
            size_t n = cast(size_t)(doc.length - at);
            if (n > buf.length)
                n = buf.length;
            buf[0 .. n] = doc[cast(size_t) at .. cast(size_t) at + n];
            return buf[0 .. n];
        };
    }

    /// Bind `impl` to `doc` and parse it all. For parser tests.
    StructureCache structure_test_bind(IStructure impl, ubyte[] doc)
    {
        StructureCache c = structure_bind(impl, structure_reader_for(doc), doc.length);
        bool whole;
        structure_spans(c, size_t.max, whole);
        assert(whole);
        return c;
    }

    /// Whether spans of `c` cover every byte of `doc`. For parser tests.
    bool structure_test_tiles(ref StructureCache c, ubyte[] doc)
    {
        return structure_test_hole(c, doc) < 0;
    }

    /// First byte of `doc` no span of `c` covers, or -1. For parser tests.
    long structure_test_hole(ref StructureCache c, ubyte[] doc)
    {
        StructureSpan s;
        foreach (long at; 0 .. cast(long) doc.length)
            if (structure_at(c, at, s) == false)
                return at;
        return -1;
    }

    /// Parse `rounds` mutations of `seed`, each a few changed bytes and maybe a
    /// cut, with parsers from `make`. Each must cover every byte, then reparse
    /// after an edit (overwrite, insert or delete) the same as a fresh parse.
    /// Seeded, so failures repeat. For parser tests.
    void structure_test_fuzz(IStructure delegate() make, const(ubyte)[] seed, uint rounds)
    {
        import std.format : format;
        import std.random : Random, uniform;

        Random rng = Random(cast(uint) seed.length);
        foreach (uint round; 0 .. rounds)
        {
            ubyte[] doc = seed.dup;
            foreach (int i; 0 .. uniform(1, 4, rng))
                doc[uniform(0, doc.length, rng)] = cast(ubyte) uniform(0, 256, rng);
            if (uniform(0, 4, rng) == 0)
                doc = doc[0 .. uniform(0, doc.length, rng)];
            if (doc.length == 0)
                continue;

            // Live: the reader sees doc as edited below.
            StructureReadFn live = (long at, ubyte[] buf) => structure_reader_for(doc)(at, buf);
            StructureCache c = structure_bind(make(), live, doc.length);
            bool whole;
            structure_spans(c, size_t.max, whole);
            assert(whole);
            long hole = structure_test_hole(c, doc);
            assert(hole < 0, format("fuzz round %s: byte %s uncovered in %(%02x %)", round, hole, doc));

            size_t at = uniform(0, doc.length, rng);
            size_t n = uniform(1, 5, rng);
            switch (uniform(0, 3, rng))
            {
            case 0:
                doc[at] = cast(ubyte) uniform(0, 256, rng);
                break;
            case 1:
                ubyte[] add = new ubyte[n];
                foreach (ref ubyte v; add)
                    v = cast(ubyte) uniform(0, 256, rng);
                doc = doc[0 .. at] ~ add ~ doc[at .. $];
                break;
            default:
                doc = doc[0 .. at] ~ doc[at + n < doc.length ? at + n : doc.length .. $];
                break;
            }
            structure_resize(c, doc.length);
            structure_invalidate(c, at);
            const(StructureSpan)[] edited = structure_spans(c, size_t.max, whole);
            StructureCache fresh = structure_test_bind(make(), doc);
            if (edited == fresh.spans)
                continue;
            size_t i;
            while (i < edited.length && i < fresh.spans.length && edited[i] == fresh.spans[i])
                ++i;
            assert(false, format("fuzz round %s: edit at %s reparses span %s as %s, fresh %s, in %(%02x %)",
                round, at, i, i < edited.length ? edited[i].to!string : "none",
                i < fresh.spans.length ? fresh.spans[i].to!string : "none", doc));
        }
    }
}

unittest
{
    RecordStructure impl = new RecordStructure();
    StructureCache c = structure_bind(impl, zeroReader(), 4 + 8 * 4);
    assert(structure_name(c) == "record");

    // Magic, then the first record's fields.
    StructureSpan s;
    assert(structure_at(c, 0, s));
    assert(s.role == StructureRole.magic && s.at == 0 && s.length == 4);
    assert(structure_at(c, 3, s) && s.role == StructureRole.magic);

    assert(structure_at(c, 4, s));
    assert(s.role == StructureRole.length && s.at == 4 && s.depth == 1);
    assert(structure_at(c, 8, s));
    assert(s.role == StructureRole.data && s.at == 8);

    // Field -> record -> nothing.
    assert(structure_ancestor(c, 8, 1, s));
    assert(s.role == StructureRole.none && s.at == 4 && s.length == 8);
    assert(structure_ancestor(c, 8, 2, s) == false);

    // Magic is top-level.
    assert(structure_ancestor(c, 0, 1, s) == false);

    // From the top, a field and its record agree.
    assert(structure_level(c, 4, 0, s) && s.name == "record" && s.at == 4);
    assert(structure_level(c, 8, 0, s) && s.name == "record" && s.at == 4);
    assert(structure_level(c, 8, 1, s) && s.name == "payload");
    assert(structure_level(c, 8, 2, s) == false); // too deep
    assert(structure_level(c, 0, 0, s) && s.role == StructureRole.magic); // top-level leaf

    assert(structure_role(c, 12) == StructureRole.length);
    assert(structure_role(c, 16) == StructureRole.data);

    // Past the last record.
    assert(structure_at(c, 4 + 8 * 4, s) == false);
}

/// Laziness: parse only on demand, no reparse of known spans.
unittest
{
    RecordStructure impl = new RecordStructure();
    StructureCache c = structure_bind(impl, zeroReader(), 4 + 8 * 1024);

    assert(impl.calls == 0);
    assert(c.spans.length == 0);

    StructureSpan s;
    assert(structure_at(c, 4, s));
    int first = impl.calls;
    assert(first > 0);

    // Records past the target weren't parsed.
    assert(c.spans.length < 16);

    // Known spans don't call the parser.
    assert(structure_at(c, 5, s));
    assert(impl.calls == first);

    // Further offsets do.
    assert(structure_at(c, 4 + 8 * 512, s));
    assert(impl.calls > first);
    assert(s.role == StructureRole.length);
}

/// Sequential walk (hint).
unittest
{
    StructureCache c = structure_bind(new RecordStructure(), zeroReader(), 4 + 8 * 8);

    foreach (long at; 0 .. 4 + 8 * 8)
    {
        StructureSpan s;
        assert(structure_at(c, at, s));
        if (at < 4)
            assert(s.role == StructureRole.magic);
        else
            assert(s.role == ((at - 4) % 8 < 4 ? StructureRole.length : StructureRole.data));
    }
}

/// structure_siblings: top level, inside a container, cuts, lazy parsing.
unittest
{
    StructureCache c = structure_bind(new RecordStructure(), zeroReader(), 4 + 8 * 8);
    size_t self;
    bool before, after;

    // Third record's length: the fields of its record.
    StructureSpan[] list = structure_siblings(c, 4 + 8 * 2, 1, 1, 1, self, before, after);
    assert(list.length == 2 && self == 0 && before == false && after == false);
    assert(list[0].name == "length" && list[1].name == "payload");

    // Top level, parsed on past the frontier, cut both ways.
    list = structure_siblings(c, 4 + 8 * 2, 0, 2, 3, self, before, after);
    assert(list.length == 6 && self == 2 && before && after);
    assert(list[0].name == "record" && list[0].at == 4 + 8 * 0);
    assert(list[$ - 1].at == 4 + 8 * 5);

    // All of them, the magic too.
    list = structure_siblings(c, 4 + 8 * 7, 0, 16, 16, self, before, after);
    assert(list.length == 9 && self == 8 && before == false && after == false);
    assert(list[0].name == "magic");

    // Too deep, or uncovered.
    assert(structure_siblings(c, 0, 1, 4, 4, self, before, after) is null);
    assert(structure_siblings(c, 4 + 8 * 8, 0, 4, 4, self, before, after) is null);
}

/// structure_spans and its budget.
unittest
{
    StructureCache c = structure_bind(new RecordStructure(), zeroReader(), 4 + 8 * 4);

    // Budget reached: partial.
    bool whole;
    const(StructureSpan)[] some = structure_spans(c, 4, whole);
    assert(some.length == 4);
    assert(whole == false);
    assert(some[0].name == "magic");
    assert(some[1].name == "record");

    // Magic plus 4 records of 3 spans each.
    const(StructureSpan)[] all = structure_spans(c, 64, whole);
    assert(all.length == 1 + 4 * 3);
    assert(whole);
    assert(all[$ - 1].name == "payload");

    // Registration order: parents first.
    foreach (ref const(StructureSpan) s; all)
        assert(s.parent < 0 || all[s.parent].at <= s.at);

    // Unbound cache.
    StructureCache none;
    assert(structure_spans(none, 16, whole).length == 0);
    assert(whole == false); // not parsed, not empty
}

/// Invalidation resumes from the outermost span over the edit.
unittest
{
    StructureCache c = structure_bind(new RecordStructure(), zeroReader(), 4 + 8 * 4);

    StructureSpan s;
    assert(structure_at(c, 4 + 8 * 3, s));
    size_t parsed = c.spans.length;
    assert(parsed > 3);

    // Edit in the second record's payload drops the whole record.
    structure_invalidate(c, 4 + 8 + 5);
    assert(c.spans.length < parsed);
    foreach (ref const(StructureSpan) sp; c.spans)
        assert(sp.at < 4 + 8);

    // Reparses identically.
    assert(structure_at(c, 4 + 8 + 5, s));
    assert(s.role == StructureRole.data && s.at == 4 + 8 + 4);
    assert(structure_ancestor(c, 4 + 8 + 5, 1, s));
    assert(s.role == StructureRole.none && s.at == 4 + 8);

    // Edit at a record's end: that record too.
    structure_invalidate(c, 4 + 8 + STRUCTURE_LOOKAHEAD - 1);
    foreach (ref const(StructureSpan) sp; c.spans)
        assert(sp.at < 4);
    assert(structure_at(c, 4 + 8 * 3, s));

    // Edit past the parsed range: nothing dropped.
    structure_invalidate(c, long.max);
    assert(c.spans.length > 0);

    // Two edits before a reparse, the later one leaves no hole.
    structure_invalidate(c, 4 + 8 + 5);
    structure_invalidate(c, 4 + 8 * 3 + 5);
    assert(structure_at(c, 4 + 8 + 5, s) && s.at == 4 + 8 + 4);
}

/// peek.
unittest
{
    ubyte[] doc = [ 0x01, 0x02, 0x03, 0x04, 0xff ];

    StructureBuilder b;
    b.size = doc.length;
    b.readFn = delegate(long at, ubyte[] buf)
    {
        if (at >= doc.length)
            return buf[0 .. 0];
        size_t n = doc.length - at;
        if (n > buf.length)
            n = buf.length;
        buf[0 .. n] = doc[at .. at + n];
        return buf[0 .. n];
    };

    assert(b.peek(1) == 0x01);
    assert(b.peek(4, Endian.littleEndian) == 0x04030201);
    assert(b.peek(4, Endian.bigEndian) == 0x01020304);

    b.at = 3;
    assert(b.peek(2, Endian.bigEndian) == 0x04ff);
    assert(b.peek(4) == 0); // past the end
    assert(b.peek(0) == 0);
    assert(b.peek(9) == 0);
}

/// Shading over adjacent same-role fields.
unittest
{
    StructureSpan[] spans;
    StructureBuilder b;
    b.spans = &spans;
    b.size = 64;

    b.field(StructureRole.magic, "signature", 8);
    b.open("IHDR");
    b.field(StructureRole.scalar, "width", 4);
    b.field(StructureRole.scalar, "height", 4);
    b.field(StructureRole.scalar, "bit depth", 1);
    b.field(StructureRole.flags, "color type", 1);
    b.field(StructureRole.flags, "compression", 1);
    b.close();

    assert(spans[0].shade == false);          // first
    assert(spans[2].shade == false);          // width
    assert(spans[3].shade);                   // height, the same role touching it
    assert(spans[4].shade == false);          // bit depth, back again
    assert(spans[5].shade == false);          // new role restarts
    assert(spans[6].shade);
    assert(spans[1].shade == false);          // container excluded

    // Containers don't break the run. Gaps do.
    spans = null;
    b = StructureBuilder.init;
    b.spans = &spans;
    b.size = 64;
    b.field(StructureRole.data, "a", 4);
    b.open("record");
    b.field(StructureRole.data, "b", 4);
    b.close();
    b.at += 4; // gap
    b.field(StructureRole.data, "c", 4);

    assert(spans[0].shade == false);
    assert(spans[2].shade);
    assert(spans[3].shade == false);
}

/// Reparse keeps the shade run.
unittest
{
    // Four adjacent same-role fields.
    static final class RunStructure : IStructure
    {
        string name() { return "run"; }
        void forget() {}
        bool parse(ref StructureBuilder b, long until)
        {
            while (b.at < until && b.at + 4 <= b.size)
                b.field(StructureRole.scalar, "n", 4);
            return b.at + 4 <= b.size;
        }
    }

    StructureCache c = structure_bind(new RunStructure(), zeroReader(), 16);
    StructureSpan s;
    assert(structure_at(c, 12, s) && s.shade);
    assert(structure_at(c, 4, s) && s.shade);
    assert(structure_at(c, 8, s) && s.shade == false);

    // Editing the third field reparses 3 and 4 unchanged.
    structure_invalidate(c, 9);
    assert(structure_at(c, 8, s) && s.shade == false);
    assert(structure_at(c, 12, s) && s.shade);
}

/// close() measuring, and the depth cap.
unittest
{
    StructureSpan[] spans;
    StructureBuilder b;
    b.spans = &spans;
    b.size = 64;

    b.open("chunk"); // length unknown
    b.field(StructureRole.magic, "tag", 4);
    b.field(StructureRole.data, "body", 12);
    b.close();

    assert(spans.length == 3);
    assert(spans[0] == StructureSpan(0, 16, StructureRole.none, "chunk", 0, -1));
    assert(spans[1] == StructureSpan(0, 4, StructureRole.magic, "tag", 1, 0));
    assert(spans[2] == StructureSpan(4, 12, StructureRole.data, "body", 1, 0));

    // Past the cap: dropped, close() still balances.
    spans = null;
    b = StructureBuilder.init;
    b.spans = &spans;
    b.size = 64;
    foreach (i; 0 .. STRUCTURE_MAX_DEPTH + 4)
        b.open("deep");
    b.field(StructureRole.data, "leaf", 1);
    foreach (i; 0 .. STRUCTURE_MAX_DEPTH + 4)
        b.close();

    assert(spans.length == STRUCTURE_MAX_DEPTH + 1);
    assert(spans[$ - 1].depth == STRUCTURE_MAX_DEPTH);
    assert(b.depth == 0);
    assert(b.dropped == 0);
}

/// Look-ahead check: a span decided by bytes past STRUCTURE_LOOKAHEAD asserts,
/// a block scan counts only what it examined.
unittest
{
    import core.exception : AssertError;
    import std.exception : assertThrown, assertNotThrown;

    static final class PeekStructure : IStructure
    {
        long ahead; // peek this far past the field's end
        bool scan;  // read 64 bytes, examined up to the field's end only
        this(long ahead, bool scan) { this.ahead = ahead; this.scan = scan; }
        string name() { return "peek"; }
        void forget() {}
        bool parse(ref StructureBuilder b, long until)
        {
            ubyte[64] buf;
            if (scan)
            {
                b.scanRead(b.at, buf);
                b.examined(b.at + 4);
            }
            else
                b.peekAt(b.at + 4 + ahead - 1, 1);
            b.field(StructureRole.data, "n", 4);
            return b.at + 4 <= b.size;
        }
    }

    assertNotThrown!AssertError(structure_test_bind(new PeekStructure(STRUCTURE_LOOKAHEAD, false), new ubyte[64]));
    assertThrown!AssertError(structure_test_bind(new PeekStructure(STRUCTURE_LOOKAHEAD + 1, false), new ubyte[64]));
    assertNotThrown!AssertError(structure_test_bind(new PeekStructure(0, true), new ubyte[64]));
}

// Byte order scope, scalars and structure_order
unittest
{
    // Big-endian magic and u16, a little-endian record of a u32 and a text
    // field, then a big-endian u32 cut by the document end.
    static final class OrderStructure : IStructure
    {
        string name() { return "order"; }
        void forget() {}

        bool parse(ref StructureBuilder b, long until)
        {
            b.order = StructureOrder.big;
            b.field(StructureRole.magic, "magic", 2);
            b.scalar(StructureRole.length, "size", StructureType.u16);
            b.order = StructureOrder.little;
            b.open("record", 8);
            assert(b.peek(2) == 0x0201);
            b.scalar(StructureRole.count, "count", StructureType.u32);
            b.field(StructureRole.text, "text", 4);
            b.close();
            assert(b.order == StructureOrder.little);
            b.order = StructureOrder.big;
            assert(b.peek(2) == 0x0102);
            assert(b.scalarFit(StructureRole.offset, "offset", StructureType.u32) == false);
            return false;
        }
    }

    ubyte[] doc = [ 'M', 'G', 0, 4, 1, 2, 3, 4, 'a', 'b', 'c', 'd', 1, 2 ];
    StructureCache c = structure_test_bind(new OrderStructure(), doc);

    StructureSpan s;
    assert(structure_at(c, 0, s) && s.type == StructureType.none && s.order == StructureOrder.none);
    assert(structure_order(c, 0) == StructureOrder.none);
    assert(structure_at(c, 2, s) && s.type == StructureType.u16 && s.order == StructureOrder.big);
    assert(structure_order(c, 3) == StructureOrder.big);

    assert(structure_ancestor(c, 4, 1, s) && s.name == "record" && s.order == StructureOrder.little);
    assert(structure_at(c, 4, s) && s.type == StructureType.u32 && s.length == 4);
    assert(structure_order(c, 4) == StructureOrder.little);

    // Text has no order of its own, the record's applies.
    assert(structure_at(c, 8, s) && s.order == StructureOrder.none);
    assert(structure_order(c, 8) == StructureOrder.little);

    // Cut scalar: a plain field.
    assert(structure_at(c, 12, s) && s.type == StructureType.none && s.length == 2);
    assert(structure_order(c, 12) == StructureOrder.none);

    // Flips: a field alone, a record with everything inside, undone by a
    // second flip, dropped with the span on edit.
    assert(structure_flip(c, 4, false));
    assert(structure_order(c, 4) == StructureOrder.big);
    assert(structure_order(c, 8) == StructureOrder.little);
    assert(structure_flip(c, 8, true));
    assert(structure_order(c, 4) == StructureOrder.little);
    assert(structure_order(c, 8) == StructureOrder.big);
    assert(structure_flip(c, 4, false));
    assert(structure_order(c, 4) == StructureOrder.big);
    assert(structure_flip(c, 0, false) == false);
    assert(structure_flip(c, 0, true) == false);
    assert(structure_flip(c, 2, true) == false); // top-level field, no record
    assert(structure_flip(c, 2, false));
    assert(structure_order(c, 2) == StructureOrder.little);

    structure_invalidate(c, 13); // reparses from the record
    assert(structure_order(c, 2) == StructureOrder.little);
    assert(c.flips == [ 1 ]); // the u16 before it
}
