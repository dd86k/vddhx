/// Field search behind the omnibar's '#' list. Parses and scores a slice per
/// frame, so the whole document is searched without stalling the window.
module ui.fields;

import core.time : Duration, MonoTime, msecs;
import std.algorithm.searching : any, canFind, startsWith;
import std.ascii : isDigit, isHexDigit, toLower;
import std.format : sformat;
import std.string : stripLeft;
import std.uni : sicmp;

import crumbs : CRUMB_SEP;
import hexview : HexBase;
import omnibar : omni_score;
import structure;
import ui.display : Offset;

package:

/// Most rows listed without a query.
enum size_t FIELD_BROWSE = 2048;
/// Best matches kept for a query.
enum size_t FIELD_HITS = 256;
/// Most fields searched, 160 MB of spans.
enum size_t FIELD_LIMIT = 1 << 21;
/// Time spent searching per frame.
enum Duration FIELD_SLICE = 8.msecs;

/// Search in progress over one structure, see fields_step.
struct FieldSearch
{
    /// Matches listed, span indices: best first, or in file order without a query.
    const(size_t)[] rows() const
    {
        if (query.length)
            return hits;
        // One record around everything (RIFF) lists what is in it.
        return records > 1 ? tops : inner;
    }

    /// Fields that matched, listed or not.
    size_t matched;
    /// Fields searched so far.
    size_t scanned;
    /// Nothing left to search, or `cut`.
    bool done;
    /// Stopped before the last field.
    bool cut;

    private:

    string query;
    HexBase base;   // offsets are matched in
    uint stamp;     // structure the results are for, see structure_stamp
    size_t[] hits;  // best first
    int[] scores;   // of hits
    size_t[] tops;  // top-level spans
    size_t[] inner; // Ditto, with the spans right inside them
    size_t records; // top-level containers
}

/// Search on for `query` in `c` for `slice`, at least one batch, starting over
/// when any changed. Offsets match as printed in `base`. An empty query lists the
/// top-level spans.
void fields_step(ref FieldSearch f, ref StructureCache c, const(char)[] query, HexBase base, Duration slice)
{
    enum size_t BATCH = 256;
    if (f.query != query || f.base != base || f.stamp != structure_stamp(c))
        f = FieldSearch(0, 0, false, false, query.idup, base, structure_stamp(c));

    MonoTime end = MonoTime.currTime + slice;
    while (f.done == false)
    {
        bool whole;
        size_t budget = f.scanned + BATCH;
        const(StructureSpan)[] spans = structure_spans(c, budget, whole);
        for (; f.scanned < spans.length; ++f.scanned)
        {
            if (query.length)
                field_match(f, spans, f.scanned);
            else
                field_browse(f, spans[f.scanned], f.scanned);
        }

        if (whole || spans.length < budget)
            f.done = true;
        else if (f.scanned >= FIELD_LIMIT || (query.length == 0 && f.rows.length >= FIELD_BROWSE))
            f.done = f.cut = true;
        else if (MonoTime.currTime >= end)
            break;
    }
}

/// Trail for `spans[i]` ("IDAT / length") via parent links, cut to `buf`.
const(char)[] field_trail(const(StructureSpan)[] spans, size_t i, char[] buf)
{
    ptrdiff_t[16] chain = void; // deeper than STRUCTURE_MAX_DEPTH
    size_t depth;
    for (ptrdiff_t at = i; at >= 0 && depth < chain.length; at = spans[at].parent)
        chain[depth++] = at;

    size_t n;
    void put(string s)
    {
        size_t take = s.length < buf.length - n ? s.length : buf.length - n;
        buf[n .. n + take] = s[0 .. take];
        n += take;
    }
    foreach_reverse (ptrdiff_t at; chain[0 .. depth])
    {
        string name = spans[at].name;
        if (name.length == 0)
            continue;
        if (n)
            put(CRUMB_SEP);
        put(name);
    }
    return buf[0 .. n];
}

private:

/// Add span `i` to the lists shown without a query.
void field_browse(ref FieldSearch f, ref const(StructureSpan) s, size_t i)
{
    if (s.depth == 0)
    {
        if (s.role == StructureRole.none)
            ++f.records;
        if (f.tops.length < FIELD_BROWSE)
            f.tops ~= i;
    }
    if (s.depth <= 1 && f.inner.length < FIELD_BROWSE)
        f.inner ~= i;
}

/// Score `spans[i]` and keep it if it is among the best. Equal scores stay in
/// file order.
void field_match(ref FieldSearch f, const(StructureSpan)[] spans, size_t i)
{
    int score = field_score(spans, i, f.query, f.base);
    if (score < 0)
        return;
    ++f.matched;
    if (f.hits.length == FIELD_HITS)
    {
        if (score <= f.scores[$ - 1])
            return;
    }
    else
    {
        f.hits.length += 1;
        f.scores.length += 1;
    }
    size_t at = f.hits.length - 1; // @suppress(dscanner.suspicious.length_subtraction)
    for (; at > 0 && f.scores[at - 1] < score; --at)
    {
        f.hits[at] = f.hits[at - 1];
        f.scores[at] = f.scores[at - 1];
    }
    f.hits[at] = i;
    f.scores[at] = score;
}

/// Score of `query` for `spans[i]`: its trail, else its role or offset at half
/// weight. Fields named exactly that come first. -1 for no match.
int field_score(const(StructureSpan)[] spans, size_t i, const(char)[] query, HexBase base)
{
    enum int EXACT = 1 << 16;
    char[512] buf = void; // symbol names run long
    const(char)[] trail = field_trail(spans, i, buf);

    // Also from each component: scoring is greedy, "main" would match the m of
    // "symtab / main".
    int score = omni_score(trail, query);
    if (score >= 0)
    {
        if (query.length == spans[i].name.length && sicmp(query, spans[i].name) == 0)
            score += EXACT;
        else
            for (size_t at = CRUMB_SEP.length; at < trail.length; ++at)
            {
                if (trail[at - CRUMB_SEP.length .. at] != CRUMB_SEP)
                    continue;
                int from = omni_score(trail[at .. $], query);
                if (from > score)
                    score = from;
            }
    }

    int role = omni_score(structure_role_name(spans[i].role), query);
    if (role > 0 && role / 2 > score)
        score = role / 2;

    if (query.length > 2 && query[0 .. 2] == "0x" && field_offset_like(query))
    {
        // Typed with its 0x, it can only mean an offset. Matches from the first digit.
        char[16] hex = void;
        const(char)[] digits = query[2 .. $].stripLeft("0");
        const(char)[] text = sformat(hex, "%x", spans[i].at);
        if (digits.length ? text.startsWith!((a, b) => a == toLower(b))(digits) : spans[i].at == 0)
            score = text.length == digits.length ? EXACT * 2 : EXACT;
    }
    else if (field_offset_like(query))
    {
        char[32] where = void;
        const(char)[] text = sformat(where, "%s", Offset(spans[i].at, base, true));
        int offset = text.canFind(query) ? omni_score(text, query) / 2 : -1;
        if (offset > score)
            score = offset;
    }
    return score;
}

/// Whether `query` reads as part of an offset: hex digits, one of them a
/// number, after an optional 0x.
bool field_offset_like(const(char)[] query)
{
    if (query.length > 2 && query[0 .. 2] == "0x")
        query = query[2 .. $];
    foreach (char c; query)
        if (isHexDigit(c) == false)
            return false;
    return query.any!(c => isDigit(c));
}

unittest
{
    StructureSpan[2] spans = [
        StructureSpan(0, 1, StructureRole.data, "_D0x1f40"),
        StructureSpan(0x1f40, 1, StructureRole.data, "y"),
    ];
    assert(field_score(spans, 1, "0x1f40", HexBase.hex) > field_score(spans, 0, "0x1f40", HexBase.hex));
    assert(field_score(spans, 1, "0x1F", HexBase.dec) > 0 && field_score(spans, 1, "0xf4", HexBase.hex) < 0);
    assert(field_score(spans, 0, "1f40", HexBase.hex) > field_score(spans, 1, "1f40", HexBase.hex));

    assert(field_offset_like("1f40") && field_offset_like("0x40"));
    assert(field_offset_like("bad") == false && field_offset_like("crc32") == false);
    assert(field_offset_like("") == false);
}

version (unittest)
{
    import dsl.parser : dsl_compile;
    import dsl.run : ScriptStructure;

    /// Script `source` over `doc`, nothing parsed yet.
    StructureCache fields_bind(string source, ubyte[] doc)
    {
        return structure_bind(new ScriptStructure(dsl_compile("structure \"T\" : le;\n" ~ source, "t.vds")),
            structure_reader_for(doc), doc.length);
    }

    /// Names of the rows, in order.
    string[] fields_names(ref FieldSearch f, ref StructureCache c)
    {
        string[] names;
        foreach (size_t i; f.rows)
        {
            StructureSpan s;
            assert(structure_span(c, i, s));
            names ~= s.name;
        }
        return names;
    }

    /// Step until done, the steps taken.
    size_t fields_run(ref FieldSearch f, ref StructureCache c, string query)
    {
        size_t steps;
        do
        {
            fields_step(f, c, query, HexBase.hex, Duration.zero);
            ++steps;
        }
        while (f.done == false);
        return steps;
    }
}

/// Without a query: top-level spans, or what a lone record holds.
unittest
{
    StructureCache c = fields_bind("struct P { u8 a; u8 b; }\nu8 k;\nP p;\nP q;", new ubyte[5]);
    FieldSearch f;
    fields_run(f, c, null);
    assert(fields_names(f, c) == ["k", "p", "q"]);

    c = fields_bind("struct P { u8 a; u8 b; }\nstruct Q { P p; u8 z; }\nQ q;\nu8 rest;", new ubyte[4]);
    fields_run(f, c, null);
    assert(fields_names(f, c) == ["q", "p", "z", "rest"]);

    StructureCache none;
    fields_run(f, none, "x");
    assert(f.rows.length == 0 && f.done && f.cut == false);
}

/// A query reaches fields far past the rows listed, over several steps.
unittest
{
    StructureCache c = fields_bind("struct P { u8 a; u8 b; }\nP[3000] many;\nu8 needle;", new ubyte[6001]);
    FieldSearch f;
    assert(fields_run(f, c, "needle") > 10);
    assert(fields_names(f, c) == ["needle"]);
    assert(f.scanned == 9001 && f.cut == false);

    // Best matches kept, the rest counted.
    fields_run(f, c, "a");
    assert(f.rows.length == FIELD_HITS && f.matched > FIELD_HITS);
    StructureSpan first;
    assert(structure_span(c, f.rows[0], first) && first.name == "a" && first.at == 0);

    // Without a query, listing stops at its limit.
    fields_run(f, c, null);
    assert(f.cut && f.rows.length >= FIELD_BROWSE);
}

/// Exact names, then word starts anywhere in the trail. Edits start it over.
unittest
{
    ubyte[] doc = new ubyte[6];
    StructureCache c = fields_bind(
        "struct Entry { u8 domain; u8 main; u8 main_loop; }\nEntry symtab;\nu8 x;\n@magic u8 y;", doc);
    FieldSearch f;
    fields_run(f, c, "main");
    assert(fields_names(f, c) == ["main", "main loop", "domain"]);
    fields_run(f, c, "0x00000004");
    assert(fields_names(f, c) == ["y"]);

    uint stamp = structure_stamp(c);
    structure_invalidate(c, 0);
    assert(structure_stamp(c) != stamp);
    fields_step(f, c, "0x00000004", HexBase.hex, Duration.zero);
    assert(fields_names(f, c) == ["y"]);
}
