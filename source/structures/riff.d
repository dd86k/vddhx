/// RIFF structure (WAV, AVI, WebP): a 12-byte header, then chunks. LIST chunks
/// nest. WAV's fmt chunk is split into fields, other payloads are one span.
/// Authors: dd86k <dd@dax.moe>
module structures.riff;

import structure;

/// Whether `head` starts a RIFF file.
bool riff_detect(const(ubyte)[] head)
{
    return head.length >= 12 && head[0 .. 4] == cast(const(ubyte)[]) "RIFF";
}

/// Format name from the RIFF form type: "WAV", "AVI", "WebP", or "RIFF".
string riff_name(const(ubyte)[] head)
{
    if (head.length < 12)
        return "RIFF";
    switch (cast(const(char)[]) head[8 .. 12])
    {
    case "WAVE": return "WAV";
    case "AVI ": return "AVI";
    case "WEBP": return "WebP";
    default:     return "RIFF";
    }
}

/// LIST nesting past this is one data span.
private enum RIFF_MAX_NESTING = 6;

/// RIFF parser for the structure overlay.
final class RiffStructure : IStructure
{
    /// Parser for a RIFF file named `format` (see riff_name).
    this(string format)
    {
        this.format = format;
    }

    string name()
    {
        return format;
    }

    bool parse(ref StructureBuilder b, long until)
    in (b.at >= 0 && b.at < until, "parse past its target")
    {
        b.order = StructureOrder.little;

        if (b.at == 0 && header(b) == false)
            return false;
        // Resumes land on a span start (see structure_invalidate).
        assert(b.at >= 12, "resumed inside the header");

        if (end < 0)
            end = limit(b);

        while (b.at < until && b.at < b.size)
        {
            if (b.at >= end)
            {
                b.fieldFit(StructureRole.data, "trailing data", b.left());
                return false;
            }
            // Cut chunks run to the body end, the loop then sees trailing data.
            long was = b.at;
            chunk(b, end, false, 0);
            if (b.at <= was) // read failure
                return false;
        }
        return b.at < b.size;
    }

    void forget()
    {
        end = -1; // keep interned tags
    }

    private:

    string format;

    /// End of the RIFF body, -1 until read. Cached to keep reads near the cursor.
    long end = -1;

    /// Interned chunk ids.
    StructureTags tags;

    invariant (end == -1 || end >= 0);

    /// RIFF header, 12 bytes. Returns false if cut.
    bool header(ref StructureBuilder b)
    in (b.at == 0)
    {
        if (b.left() <= 0)
            return false;
        b.open("RIFF", b.fit(12));
        bool whole =
            b.fieldFit(StructureRole.magic, "id", 4) &&
            b.scalarFit(StructureRole.length, "size", StructureType.u32) &&
            b.fieldFit(StructureRole.magic, "form", 4);
        b.close();
        return whole;
    }

    /// End of the RIFF body by its declared size, or the document end if that's
    /// bogus or past it.
    long limit(ref StructureBuilder b)
    {
        ulong declared = b.peekAt(4, 4);
        long stop = 8 + cast(long) declared;
        return declared < 4 || stop > b.size ? b.size : stop;
    }

    /// Chunk at the cursor, cut at `stop`: id, size, payload, and a pad byte
    /// for odd sizes. `info`: payload is text (INFO list members).
    /// Returns: false if cut short or no room for a chunk header.
    bool chunk(ref StructureBuilder b, long stop, bool info, int nesting)
    in (b.at < stop && stop <= b.size)
    {
        long head = b.at;
        if (head + 8 > stop)
        {
            if (head < stop)
                b.field(StructureRole.reserved, "padding", stop - head);
            return false;
        }

        ubyte[4] raw = void;
        if (b.read(head, raw).length < 4)
            return false;
        string tag = tags.get(raw);

        ulong declared = b.peekAt(head + 4, 4);
        long padded = 8 + cast(long) declared + cast(long)(declared & 1);
        bool whole = head + padded <= stop;

        b.open(tag, whole ? padded : stop - head);
        b.field(StructureRole.magic, "id", 4);
        b.scalar(StructureRole.length, "size", StructureType.u32);

        long room = stop - b.at;
        long payload = cast(long) declared < room ? cast(long) declared : room;
        long bodyEnd = b.at + payload;
        if (tag == "LIST" && payload >= 4 && nesting < RIFF_MAX_NESTING)
            list(b, bodyEnd, nesting);
        else if (tag == "fmt " && format == "WAV")
            fmt(b, bodyEnd);
        else if (payload > 0)
            b.field(info ? StructureRole.text : StructureRole.data, "data", payload);

        if (whole && (declared & 1))
            b.field(StructureRole.reserved, "pad", 1);
        b.close();
        return whole;
    }

    /// LIST payload: list type, then member chunks up to `stop`.
    void list(ref StructureBuilder b, long stop, int nesting)
    in (b.at + 4 <= stop)
    {
        bool info = b.peek(4) == 0x4f464e49; // "INFO"
        b.field(StructureRole.magic, "type", 4);
        while (b.at < stop)
            if (chunk(b, stop, info, nesting + 1) == false)
                break;
        if (b.at < stop) // member cut short
            b.field(StructureRole.data, "data", stop - b.at);
    }

    /// WAV format chunk up to `stop`: WAVEFORMAT, its size, WAVEFORMATEXTENSIBLE.
    void fmt(ref StructureBuilder b, long stop)
    {
        if (stop - b.at >= 16)
        {
            b.scalar(StructureRole.flags, "format", StructureType.u16);
            b.scalar(StructureRole.count, "channels", StructureType.u16);
            b.scalar(StructureRole.scalar, "sample rate", StructureType.u32);
            b.scalar(StructureRole.scalar, "byte rate", StructureType.u32);
            b.scalar(StructureRole.scalar, "block align", StructureType.u16);
            b.scalar(StructureRole.scalar, "bits per sample", StructureType.u16);
        }
        if (stop - b.at >= 2)
        {
            ulong extra = b.peek(2);
            b.scalar(StructureRole.length, "extension size", StructureType.u16);
            if (extra >= 22 && stop - b.at >= 22)
            {
                b.scalar(StructureRole.scalar, "valid bits", StructureType.u16);
                b.scalar(StructureRole.flags, "channel mask", StructureType.u32);
                b.field(StructureRole.magic, "subformat", 16);
            }
        }
        if (b.at < stop)
            b.field(StructureRole.data, "data", stop - b.at);
    }
}

version (unittest)
{
    /// Little-endian u32.
    private ubyte[] le32(ulong v)
    {
        return [ cast(ubyte) v, cast(ubyte)(v >> 8), cast(ubyte)(v >> 16), cast(ubyte)(v >> 24) ];
    }

    private ubyte[] riffChunk(string id, const(ubyte)[] data)
    {
        ubyte[] out_ = cast(ubyte[]) id.dup ~ le32(data.length) ~ data;
        if (data.length & 1)
            out_ ~= 0;
        return out_;
    }

    // 0 header (12), 12 fmt (8+16), 36 LIST (8+4 + INFO INAM 8+3+pad), 60 data (8+4).
    private ubyte[] wavFile()
    {
        ubyte[] fmt = cast(ubyte[]) [ 1, 0, 2, 0 ] ~ le32(44_100) ~ le32(176_400) ~ cast(ubyte[]) [ 4, 0, 16, 0 ];
        ubyte[] body = cast(ubyte[]) "WAVE".dup;
        body ~= riffChunk("fmt ", fmt);
        body ~= riffChunk("LIST", cast(ubyte[]) "INFO".dup ~ riffChunk("INAM", cast(ubyte[]) "abc".dup));
        body ~= riffChunk("data", [ 1, 2, 3, 4 ]);
        return cast(ubyte[]) "RIFF".dup ~ le32(body.length) ~ body;
    }
}

unittest
{
    ubyte[] doc = wavFile();
    assert(riff_detect(doc));
    assert(riff_name(doc) == "WAV");
    assert(riff_detect(cast(ubyte[]) "RIFX....WAVE") == false);
    assert(riff_name(cast(ubyte[]) "RIFF....AVI ") == "AVI");
    assert(riff_name(cast(ubyte[]) "RIFF....XXXX") == "RIFF");
}

unittest
{
    ubyte[] doc = wavFile();
    assert(doc.length == 72);

    StructureCache c = structure_test_bind(new RiffStructure("WAV"), doc);
    assert(structure_name(c) == "WAV");
    assert(structure_test_tiles(c, doc));

    StructureSpan s;
    assert(structure_at(c, 8, s) && s.name == "form");
    assert(structure_ancestor(c, 8, 1, s) && s.name == "RIFF" && s.length == 12);

    assert(structure_at(c, 22, s) && s.name == "channels" && s.role == StructureRole.count);
    assert(structure_at(c, 24, s) && s.name == "sample rate");
    assert(structure_ancestor(c, 24, 1, s) && s.name == "fmt " && s.at == 12 && s.length == 24);

    // LIST > INAM, text payload and its pad byte.
    assert(structure_at(c, 44, s) && s.name == "type");
    assert(structure_at(c, 56, s) && s.role == StructureRole.text && s.length == 3);
    assert(structure_ancestor(c, 56, 1, s) && s.name == "INAM" && s.length == 12);
    assert(structure_ancestor(c, 56, 2, s) && s.name == "LIST" && s.at == 36);
    assert(structure_at(c, 59, s) && s.name == "pad");

    assert(structure_at(c, 68, s) && s.role == StructureRole.data);
    assert(structure_ancestor(c, 68, 1, s) && s.name == "data");
}

/// Past the RIFF size: trailing data. Truncated chunk: cut short.
unittest
{
    ubyte[] doc = wavFile() ~ cast(ubyte[]) [ 9, 9 ];
    StructureCache c = structure_test_bind(new RiffStructure("WAV"), doc);
    StructureSpan s;
    assert(structure_at(c, 72, s) && s.name == "trailing data" && s.length == 2);
    assert(structure_ancestor(c, 72, 1, s) == false);

    doc = wavFile()[0 .. 70];
    c = structure_test_bind(new RiffStructure("WAV"), doc);
    assert(structure_ancestor(c, 68, 1, s) && s.name == "data" && s.length == 10);
    assert(structure_at(c, 68, s) && s.length == 2);
}

/// An edit reparses from its chunk, with the cached body end reset.
unittest
{
    ubyte[] doc = wavFile() ~ cast(ubyte[]) [ 9, 9 ];
    StructureCache c = structure_test_bind(new RiffStructure("WAV"), doc);

    structure_invalidate(c, 73);
    StructureSpan s;
    assert(structure_at(c, 73, s) && s.name == "trailing data" && s.at == 72);

    structure_invalidate(c, 66);
    assert(structure_at(c, 68, s) && s.role == StructureRole.data);
    assert(structure_ancestor(c, 68, 1, s) && s.name == "data" && s.at == 60);
    assert(structure_test_tiles(c, doc));
}

/// Random corruption: every byte covered, edits reparse like a fresh parse.
unittest
{
    structure_test_fuzz(() => new RiffStructure("WAV"), wavFile(), 4000);
}

/// Cuts at every length, and a short body with trailing data past it.
unittest
{
    ubyte[] full = wavFile();
    foreach (size_t n; 1 .. full.length)
    {
        ubyte[] doc = full[0 .. n];
        StructureCache c = structure_test_bind(new RiffStructure("WAV"), doc);
        assert(structure_test_tiles(c, doc));
    }

    // Body ends 4 bytes into the data chunk: padding, then trailing data.
    ubyte[] doc = wavFile();
    doc[4] = 52 + 4;
    StructureCache c = structure_test_bind(new RiffStructure("WAV"), doc);
    assert(structure_test_tiles(c, doc));
    StructureSpan s;
    assert(structure_at(c, 60, s) && s.name == "padding" && s.length == 4);
    assert(structure_at(c, 64, s) && s.name == "trailing data" && s.length == 8);
}
