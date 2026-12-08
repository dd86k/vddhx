/// PNG structure: signature, then chunks. Only IHDR is split into fields.
/// Other payloads are one span.
/// Authors: dd86k <dd@dax.moe>
module structures.png;

import structure;

/// First 8 bytes of every PNG file.
immutable ubyte[8] PNG_SIGNATURE = [ 0x89, 'P', 'N', 'G', 0x0d, 0x0a, 0x1a, 0x0a ];

/// Whether `head` starts with the PNG signature.
bool png_detect(const(ubyte)[] head)
{
    return head.length >= PNG_SIGNATURE.length && head[0 .. PNG_SIGNATURE.length] == PNG_SIGNATURE;
}

/// Largest chunk length the specification allows (2^31 - 1).
private enum PNG_MAX_LENGTH = 0x7fff_ffffL;

/// PNG parser for the structure overlay.
final class PngStructure : IStructure
{
    string name()
    {
        return "PNG";
    }

    bool parse(ref StructureBuilder b, long until)
    in (b.at >= 0 && b.at < until, "parse past its target")
    {
        b.order = StructureOrder.big;

        // Past IEND: an edit there stays trailing data.
        if (endAt >= 0)
        {
            if (b.at < endAt)
                endAt = -1;
            else
                return trailing(b);
        }

        if (b.at == 0)
        {
            if (b.fieldFit(StructureRole.magic, "signature", PNG_SIGNATURE.length) == false)
                return false;
        }

        while (b.at < until && b.at < b.size)
            if (chunk(b) == false)
                return false;
        return b.at < b.size;
    }

    void forget() {} // keeps endAt and interned tags

    private:

    invariant (endAt >= -1);

    /// End of IEND, -1 until seen. Kept across edits past it.
    long endAt = -1;

    /// Interned chunk type names, so many IDATs allocate once.
    StructureTags tags;

    /// Bytes past IEND as one span. Returns false (done).
    bool trailing(ref StructureBuilder b)
    {
        b.fieldFit(StructureRole.data, "trailing data", b.size - b.at);
        return false;
    }

    /// Chunk at the cursor: length, type, payload, CRC. A chunk past the end
    /// of the document or with a length over PNG_MAX_LENGTH is cut there, so
    /// a short last chunk shows as such.
    /// Returns: false at IEND, a cut chunk, or a read failure.
    bool chunk(ref StructureBuilder b)
    in (b.at < b.size)
    {
        long head = b.at;
        if (b.left() < 8)
        {
            header(b, "chunk", b.left());
            return false;
        }

        ubyte[8] raw = void;
        if (b.read(head, raw).length < raw.length)
            return false;
        ulong declared = (cast(ulong) raw[0] << 24) | (raw[1] << 16) | (raw[2] << 8) | raw[3];
        string tag = tags.get(raw[4 .. 8]);

        long total = 12 + cast(long) declared;
        bool whole = declared <= PNG_MAX_LENGTH && total <= b.left();
        long length = whole ? total : b.left();

        b.open(tag, length);
        header(b, null, 8);
        long payload = whole ? cast(long) declared : b.left();
        if (tag == "IHDR" && whole && declared == 13)
            ihdr(b);
        else if (payload > 0)
            b.field(StructureRole.data, "data", payload);
        if (whole)
            b.scalar(StructureRole.checksum, "crc", StructureType.u32);
        b.close();
        assert(b.at == head + length, "chunk misplaced the cursor");

        if (whole == false)
            return false;
        if (tag == "IEND")
        {
            endAt = b.at;
            return trailing(b);
        }
        return true;
    }

    /// Length and type fields over `size` bytes (8 or less), in a container
    /// named `name` if given.
    void header(ref StructureBuilder b, string name, long size)
    in (size > 0 && size <= 8 && size <= b.left())
    {
        if (name)
            b.open(name, size);
        if (size < 4)
            b.field(StructureRole.length, "length", size);
        else
            b.scalar(StructureRole.length, "length", StructureType.u32);
        if (size > 4)
            b.field(StructureRole.magic, "type", size - 4);
        if (name)
            b.close();
    }

    /// IHDR's 13 bytes, the only payload split into fields.
    void ihdr(ref StructureBuilder b)
    in (b.left() >= 13 + 4)
    {
        b.scalar(StructureRole.scalar, "width", StructureType.u32);
        b.scalar(StructureRole.scalar, "height", StructureType.u32);
        b.scalar(StructureRole.scalar, "bit depth", StructureType.u8);
        b.scalar(StructureRole.flags, "color type", StructureType.u8);
        b.scalar(StructureRole.flags, "compression", StructureType.u8);
        b.scalar(StructureRole.flags, "filter", StructureType.u8);
        b.scalar(StructureRole.flags, "interlace", StructureType.u8);
    }
}

version (unittest)
{
    private ubyte[] pngChunk(string type, const(ubyte)[] data)
    {
        uint length = cast(uint) data.length;
        ubyte[] out_;
        out_ ~= [
            cast(ubyte)(length >> 24), cast(ubyte)(length >> 16),
            cast(ubyte)(length >> 8), cast(ubyte) length
        ];
        out_ ~= cast(const(ubyte)[]) type;
        out_ ~= data;
        out_ ~= [ 0, 0, 0, 0 ]; // CRC, unchecked
        return out_;
    }

    // Signature, IHDR, one IDAT, IEND. Offsets used by the tests:
    //   0  signature (8)
    //   8  IHDR chunk (25): 8 length, 12 type, 16 width, 20 height, 24 depth,
    //      25 color, 26 compression, 27 filter, 28 interlace, 29 crc
    //   33 IDAT chunk (16): 33 length, 37 type, 41 data, 45 crc
    //   49 IEND chunk (12): 49 length, 53 type, 57 crc
    private ubyte[] pngFile()
    {
        ubyte[] doc = PNG_SIGNATURE.dup;
        doc ~= pngChunk("IHDR", [
            0, 0, 0, 16, 0, 0, 0, 16, 8, 6, 0, 0, 0
        ]);
        doc ~= pngChunk("IDAT", [ 0xde, 0xad, 0xbe, 0xef ]);
        doc ~= pngChunk("IEND", null);
        return doc;
    }
}

unittest
{
    assert(png_detect(PNG_SIGNATURE));
    assert(png_detect(pngFile()));
    assert(png_detect(PNG_SIGNATURE[0 .. 7]) == false);
    assert(png_detect([ 'G', 'I', 'F', '8', '9', 'a', 0, 0 ]) == false);
    assert(png_detect(null) == false);
}

unittest
{
    ubyte[] doc = pngFile();
    assert(doc.length == 61);

    StructureCache c = structure_bind(new PngStructure(), structure_reader_for(doc), doc.length);
    assert(structure_name(c) == "PNG");

    StructureSpan s;
    assert(structure_at(c, 0, s));
    assert(s.role == StructureRole.magic && s.name == "signature" && s.length == 8);
    assert(structure_ancestor(c, 0, 1, s) == false); // signature isn't in a chunk

    // IHDR fields, nested in the chunk.
    assert(structure_at(c, 8, s) && s.role == StructureRole.length && s.name == "length");
    assert(structure_at(c, 12, s) && s.role == StructureRole.magic && s.name == "type");
    assert(structure_at(c, 16, s) && s.name == "width" && s.length == 4);
    assert(structure_at(c, 20, s) && s.name == "height");
    assert(structure_at(c, 24, s) && s.name == "bit depth" && s.length == 1);
    assert(structure_at(c, 28, s) && s.name == "interlace");
    assert(structure_at(c, 29, s) && s.role == StructureRole.checksum && s.name == "crc");

    // Numbers are typed big-endian, the type name has no order but its chunk does.
    assert(structure_at(c, 16, s) && s.type == StructureType.u32 && s.order == StructureOrder.big);
    assert(structure_at(c, 24, s) && s.type == StructureType.u8);
    assert(structure_at(c, 12, s) && s.type == StructureType.none && s.order == StructureOrder.none);
    assert(structure_order(c, 12) == StructureOrder.big);
    assert(structure_order(c, 0) == StructureOrder.none); // signature, top level

    assert(structure_ancestor(c, 16, 1, s));
    assert(s.name == "IHDR" && s.at == 8 && s.length == 25 && s.role == StructureRole.none);

    // Other payloads: one span.
    assert(structure_at(c, 41, s));
    assert(s.role == StructureRole.data && s.name == "data" && s.at == 41 && s.length == 4);
    assert(structure_ancestor(c, 41, 1, s));
    assert(s.name == "IDAT" && s.at == 33 && s.length == 16);

    // IEND: no payload, CRC follows type.
    assert(structure_at(c, 57, s) && s.role == StructureRole.checksum);
    assert(structure_ancestor(c, 57, 1, s) && s.name == "IEND" && s.length == 12);

    assert(structure_at(c, 61, s) == false);

    // Chunks tile the whole file.
    foreach (long at; 0 .. cast(long) doc.length)
        assert(structure_at(c, at, s), "uncovered byte");
}

/// Parsing stops at the requested offset.
unittest
{
    ubyte[] doc = pngFile();

    StructureCache c = structure_bind(new PngStructure(), structure_reader_for(doc), doc.length);

    StructureSpan s;
    assert(structure_at(c, 16, s) && s.name == "width");

    // Only up to IHDR was parsed.
    assert(structure_ancestor(c, 41, 1, s) && s.name == "IDAT");
}

/// Truncated file: the short chunk is still shown.
unittest
{
    ubyte[] doc = pngFile()[0 .. 45]; // inside IDAT, CRC lost

    StructureCache c = structure_bind(new PngStructure(), structure_reader_for(doc), doc.length);

    StructureSpan s;
    assert(structure_ancestor(c, 41, 1, s));
    assert(s.name == "IDAT" && s.at == 33 && s.length == 12); // 16 declared, 12 left
    assert(structure_at(c, 41, s) && s.role == StructureRole.data && s.length == 4);

    // Cut inside a chunk header: what's left of it.
    doc = pngFile()[0 .. 14];
    c = structure_test_bind(new PngStructure(), doc);
    assert(structure_test_tiles(c, doc));
    assert(structure_at(c, 8, s) && s.name == "length" && s.length == 4);
    assert(structure_at(c, 12, s) && s.name == "type" && s.length == 2);
    assert(structure_ancestor(c, 12, 1, s) && s.name == "chunk" && s.length == 6);

    // Cut inside the signature.
    doc = pngFile()[0 .. 5];
    c = structure_test_bind(new PngStructure(), doc);
    assert(structure_at(c, 4, s) && s.name == "signature" && s.length == 5);
}

/// Corrupt chunk type still gives a 4-character name.
unittest
{
    ubyte[] doc = PNG_SIGNATURE.dup;
    doc ~= pngChunk("\x00A\xffB", [ 1, 2 ]);

    StructureCache c = structure_bind(new PngStructure(), structure_reader_for(doc), doc.length);

    StructureSpan s;
    assert(structure_ancestor(c, 8 + 8, 1, s));
    assert(s.name == ".A.B" && s.length == 14);
}

/// An edit only drops the chunk it lands in. Reparse gives the same spans.
unittest
{
    ubyte[] doc = pngFile();

    StructureCache c = structure_bind(new PngStructure(), structure_reader_for(doc), doc.length);

    StructureSpan s;
    assert(structure_at(c, 57, s)); // parse all

    structure_invalidate(c, 41); // IDAT payload
    assert(structure_at(c, 16, s) && s.name == "width"); // IHDR survived
    assert(structure_ancestor(c, 41, 1, s) && s.name == "IDAT" && s.at == 33);
    assert(structure_ancestor(c, 57, 1, s) && s.name == "IEND");
}

/// Past IEND: trailing data, also after an edit there.
unittest
{
    ubyte[] doc = pngFile() ~ cast(ubyte[]) [ 0, 0, 0, 0, 'I', 'D', 'A', 'T' ];
    StructureCache c = structure_test_bind(new PngStructure(), doc);
    assert(structure_test_tiles(c, doc));

    StructureSpan s;
    assert(structure_at(c, 61, s) && s.name == "trailing data" && s.length == 8);
    assert(structure_ancestor(c, 61, 1, s) == false);

    structure_invalidate(c, 65); // not read as a chunk
    assert(structure_at(c, 65, s) && s.name == "trailing data" && s.at == 61);

    structure_invalidate(c, 41);
    assert(structure_at(c, 41, s) && s.name == "data");
    assert(structure_at(c, 65, s) && s.name == "trailing data" && s.at == 61);
    assert(structure_test_tiles(c, doc));
}

/// A length over 2^31 - 1 is cut at the end of the document.
unittest
{
    ubyte[] doc = pngFile();
    doc[33 .. 37] = [ 0x80, 0, 0, 0 ]; // IDAT
    StructureCache c = structure_test_bind(new PngStructure(), doc);
    assert(structure_test_tiles(c, doc));

    StructureSpan s;
    assert(structure_ancestor(c, 41, 1, s) && s.name == "IDAT" && s.length == doc.length - 33);
    assert(structure_at(c, 41, s) && s.role == StructureRole.data && s.length == doc.length - 41);
}

/// Truncation after an edit shortened the document.
unittest
{
    ubyte[] doc = pngFile();
    StructureReadFn live = (long at, ubyte[] buf) => structure_reader_for(doc)(at, buf);
    StructureCache c = structure_bind(new PngStructure(), live, doc.length);
    bool whole;
    structure_spans(c, size_t.max, whole);

    doc = doc[0 .. 45];
    structure_resize(c, doc.length);
    structure_invalidate(c, 38);
    StructureSpan s;
    assert(structure_test_tiles(c, doc));
    assert(structure_ancestor(c, 37, 1, s) && s.name == "IDAT" && s.length == 12);
}

/// Random corruption: every byte covered, edits reparse like a fresh parse.
unittest
{
    structure_test_fuzz(() => new PngStructure(), pngFile(), 4000);
}
