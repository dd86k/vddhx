/// GIF structure: header, screen descriptor, global color table, then blocks
/// (extensions and images) up to the trailer. Sub-blocks show their size byte.
/// Authors: dd86k <dd@dax.moe>
module structures.gif;

import structure;

/// Whether `head` starts a GIF87a or GIF89a file.
bool gif_detect(const(ubyte)[] head)
{
    return head.length >= 6 && head[0 .. 3] == cast(const(ubyte)[]) "GIF" &&
        (head[3 .. 6] == cast(const(ubyte)[]) "87a" || head[3 .. 6] == cast(const(ubyte)[]) "89a");
}

/// Size in bytes of a color table from a packed field's low 3 bits.
private long gif_table_size(ulong packed)
{
    return 3L << ((packed & 7) + 1);
}

/// GIF parser for the structure overlay.
final class GifStructure : IStructure
{
    string name()
    {
        return "GIF";
    }

    bool parse(ref StructureBuilder b, long until)
    in (b.at >= 0 && b.at < until, "parse past its target")
    {
        b.order = StructureOrder.little;

        // Past the trailer: an edit there stays trailing data.
        if (endAt >= 0)
        {
            if (b.at < endAt)
                endAt = -1;
            else
                return trailing(b);
        }

        // Header sections, each cut at the end of the document.
        if (b.at == 0 && b.fieldFit(StructureRole.magic, "signature", 3) == false)
            return false;
        if (b.at == 3 && b.fieldFit(StructureRole.text, "version", 3) == false)
            return false;
        if (b.at == 6 && screen(b) == false)
            return false;
        if (b.at == 13)
        {
            ulong packed = b.peekAt(10, 1);
            if ((packed & 0x80) && b.fieldFit(StructureRole.data, "global color table",
                gif_table_size(packed)) == false)
                return false;
        }
        // Resumes land on a section start (see structure_invalidate). Elsewhere,
        // the block loop shows the rest as unknown data.
        assert(b.at >= 13 || b.at >= b.size, "resumed inside the header");

        while (b.at < until && b.at < b.size)
        {
            long was = b.at;
            if (block(b) == false)
                return false;
            assert(b.at > was, "block made no progress");
        }
        return b.at < b.size;
    }

    void forget() {} // keeps endAt

    private:

    invariant (endAt >= -1);

    /// End of the trailer, -1 until seen. Kept across edits past it.
    long endAt = -1;

    /// Bytes past the trailer as one span. Returns false (done).
    bool trailing(ref StructureBuilder b)
    {
        b.fieldFit(StructureRole.data, "trailing data", b.size - b.at);
        return false;
    }

    /// Logical screen descriptor, 7 bytes. Returns false if cut.
    bool screen(ref StructureBuilder b)
    in (b.at == 6)
    {
        if (b.left() <= 0)
            return false;
        b.open("screen descriptor", b.fit(7));
        bool whole =
            b.scalarFit(StructureRole.scalar, "width", StructureType.u16) &&
            b.scalarFit(StructureRole.scalar, "height", StructureType.u16) &&
            b.scalarFit(StructureRole.flags, "flags", StructureType.u8) &&
            b.scalarFit(StructureRole.scalar, "background color", StructureType.u8) &&
            b.scalarFit(StructureRole.scalar, "aspect ratio", StructureType.u8);
        b.close();
        return whole;
    }

    /// Block at the cursor. Returns: false at the trailer, the end of the
    /// document, or an unknown byte, shown with the rest as unknown data.
    bool block(ref StructureBuilder b)
    in (b.left() > 0)
    {
        switch (b.peek(1))
        {
        case 0x21:
            return extension(b);
        case 0x2c:
            return image(b);
        case 0x3b:
            b.field(StructureRole.magic, "trailer", 1);
            endAt = b.at;
            return trailing(b);
        default:
            b.field(StructureRole.data, "unknown data", b.left());
            return false;
        }
    }

    /// Extension: introducer, label, a fixed block for known labels, sub-blocks.
    /// Returns false if cut.
    bool extension(ref StructureBuilder b)
    in (b.left() > 0)
    {
        // Missing bytes peek as 0: a generic extension.
        ubyte label = cast(ubyte) b.peekAt(b.at + 1, 1);
        ulong fixed = b.peekAt(b.at + 2, 1);
        string name;
        switch (label)
        {
        case 0xf9: name = "graphic control"; break;
        case 0xff: name = "application"; break;
        case 0xfe: name = "comment"; break;
        case 0x01: name = "plain text"; break;
        default:   name = "extension"; break;
        }

        b.open(name);
        scope (exit) b.close();
        b.field(StructureRole.magic, "introducer", 1);
        if (b.fieldFit(StructureRole.magic, "label", 1) == false)
            return false;

        // Fixed blocks only when whole, else they read as sub-blocks.
        StructureRole role = StructureRole.data;
        if (label == 0xf9 && fixed == 4 && b.left() >= 5)
        {
            b.scalar(StructureRole.length, "block size", StructureType.u8);
            b.scalar(StructureRole.flags, "flags", StructureType.u8);
            b.scalar(StructureRole.scalar, "delay", StructureType.u16);
            b.scalar(StructureRole.scalar, "transparent color", StructureType.u8);
        }
        else if (label == 0xff && fixed == 11 && b.left() >= 12)
        {
            b.scalar(StructureRole.length, "block size", StructureType.u8);
            b.field(StructureRole.text, "identifier", 8);
            b.field(StructureRole.text, "auth code", 3);
        }
        else if (label == 0x01 && fixed == 12 && b.left() >= 13)
        {
            b.scalar(StructureRole.length, "block size", StructureType.u8);
            b.scalar(StructureRole.scalar, "left", StructureType.u16);
            b.scalar(StructureRole.scalar, "top", StructureType.u16);
            b.scalar(StructureRole.scalar, "width", StructureType.u16);
            b.scalar(StructureRole.scalar, "height", StructureType.u16);
            b.scalar(StructureRole.scalar, "cell width", StructureType.u8);
            b.scalar(StructureRole.scalar, "cell height", StructureType.u8);
            b.scalar(StructureRole.scalar, "foreground color", StructureType.u8);
            b.scalar(StructureRole.scalar, "background color", StructureType.u8);
            role = StructureRole.text;
        }
        else if (label == 0xfe)
            role = StructureRole.text;

        return subBlocks(b, role);
    }

    /// Image: descriptor, local color table, LZW code size, data sub-blocks.
    /// Returns false if cut.
    bool image(ref StructureBuilder b)
    in (b.left() > 0)
    {
        ulong packed = b.peekAt(b.at + 9, 1); // 0 if cut: no table
        b.open("image");
        scope (exit) b.close();
        bool whole =
            b.fieldFit(StructureRole.magic, "separator", 1) &&
            b.scalarFit(StructureRole.scalar, "left", StructureType.u16) &&
            b.scalarFit(StructureRole.scalar, "top", StructureType.u16) &&
            b.scalarFit(StructureRole.scalar, "width", StructureType.u16) &&
            b.scalarFit(StructureRole.scalar, "height", StructureType.u16) &&
            b.scalarFit(StructureRole.flags, "flags", StructureType.u8);
        if (whole && (packed & 0x80))
            whole = b.fieldFit(StructureRole.data, "local color table", gif_table_size(packed));
        return whole &&
            b.scalarFit(StructureRole.scalar, "LZW code size", StructureType.u8) &&
            subBlocks(b, StructureRole.data);
    }

    /// Sub-blocks up to the empty one: size byte, then data in `role`.
    /// Returns: false if the document ends first.
    bool subBlocks(ref StructureBuilder b, StructureRole role)
    {
        string name = role == StructureRole.text ? "text" : "data";
        while (b.left() > 0)
        {
            ulong n = b.peek(1);
            if (n == 0)
            {
                b.scalar(StructureRole.length, "terminator", StructureType.u8);
                return true;
            }
            b.scalar(StructureRole.length, "size", StructureType.u8);
            if (b.fieldFit(role, name, n) == false)
                return false;
        }
        return false;
    }
}

version (unittest)
{
    // 0 header (6), 6 screen (7), 13 color table (6), 19 graphic control (8),
    // 27 comment (2+1+2+1), 33 image (10+1+1+2+1), 48 trailer.
    private ubyte[] gifFile()
    {
        ubyte[] doc = cast(ubyte[]) "GIF89a".dup;
        doc ~= [ 1, 0, 1, 0, 0x80, 0, 0 ];                     // 2-entry global table
        doc ~= [ 0, 0, 0, 255, 255, 255 ];
        doc ~= [ 0x21, 0xf9, 4, 0, 10, 0, 0, 0 ];               // graphic control
        doc ~= [ 0x21, 0xfe, 2, 'h', 'i', 0 ];                  // comment
        doc ~= [ 0x2c, 0, 0, 0, 0, 1, 0, 1, 0, 0 ];             // image descriptor
        doc ~= [ 2, 2, 0x4c, 0x01, 0 ];                         // LZW size, sub-block
        doc ~= [ 0x3b ];
        return doc;
    }
}

unittest
{
    assert(gif_detect(gifFile()));
    assert(gif_detect(cast(ubyte[]) "GIF87a"));
    assert(gif_detect(cast(ubyte[]) "GIF88a") == false);
    assert(gif_detect(cast(ubyte[]) "GIF") == false);
}

unittest
{
    ubyte[] doc = gifFile();
    assert(doc.length == 49);

    StructureCache c = structure_test_bind(new GifStructure(), doc);
    assert(structure_test_tiles(c, doc));

    StructureSpan s;
    assert(structure_at(c, 3, s) && s.name == "version");
    assert(structure_at(c, 10, s) && s.name == "flags");
    assert(structure_ancestor(c, 10, 1, s) && s.name == "screen descriptor");
    assert(structure_at(c, 13, s) && s.name == "global color table" && s.length == 6);

    assert(structure_at(c, 23, s) && s.name == "delay" && s.length == 2);
    assert(structure_ancestor(c, 23, 1, s) && s.name == "graphic control" && s.length == 8);

    assert(structure_at(c, 30, s) && s.role == StructureRole.text && s.length == 2);
    assert(structure_ancestor(c, 30, 1, s) && s.name == "comment" && s.at == 27);

    assert(structure_at(c, 43, s) && s.name == "LZW code size");
    assert(structure_at(c, 44, s) && s.name == "size");
    assert(structure_at(c, 45, s) && s.name == "data" && s.length == 2);
    assert(structure_at(c, 47, s) && s.name == "terminator");
    assert(structure_ancestor(c, 47, 1, s) && s.name == "image" && s.at == 33 && s.length == 15);

    assert(structure_at(c, 48, s) && s.name == "trailer");
}

/// Trailing data, and edits on either side of the trailer.
unittest
{
    ubyte[] doc = gifFile() ~ cast(ubyte[]) [ 0x21, 0x21 ];
    StructureCache c = structure_test_bind(new GifStructure(), doc);
    StructureSpan s;
    assert(structure_at(c, 49, s) && s.name == "trailing data" && s.length == 2);

    structure_invalidate(c, 50); // stays trailing, not parsed as an extension
    assert(structure_at(c, 50, s) && s.name == "trailing data" && s.at == 49);

    structure_invalidate(c, 45);
    assert(structure_at(c, 45, s) && s.name == "data");
    assert(structure_at(c, 50, s) && s.name == "trailing data");
    assert(structure_test_tiles(c, doc));
}

/// Truncated inside image data.
unittest
{
    ubyte[] doc = gifFile()[0 .. 46];
    StructureCache c = structure_test_bind(new GifStructure(), doc);
    StructureSpan s;
    assert(structure_at(c, 45, s) && s.name == "data" && s.length == 1);
    assert(structure_ancestor(c, 45, 1, s) && s.name == "image" && s.length == 13);
}

/// Truncated header and blocks still cover every byte.
unittest
{
    ubyte[] full = gifFile();
    foreach (size_t n; 1 .. full.length)
    {
        ubyte[] doc = full[0 .. n];
        StructureCache c = structure_test_bind(new GifStructure(), doc);
        assert(structure_test_tiles(c, doc));
    }

    StructureSpan s;
    ubyte[] doc = full[0 .. 9];
    StructureCache c = structure_test_bind(new GifStructure(), doc);
    assert(structure_at(c, 8, s) && s.name == "height" && s.length == 1);
    assert(structure_ancestor(c, 8, 1, s) && s.name == "screen descriptor" && s.length == 3);

    doc = full[0 .. 20]; // introducer only
    c = structure_test_bind(new GifStructure(), doc);
    assert(structure_at(c, 19, s) && s.name == "introducer");
    assert(structure_ancestor(c, 19, 1, s) && s.length == 1);
}

/// A byte that starts no block: the rest is unknown data.
unittest
{
    ubyte[] doc = gifFile();
    doc[27] = 0x99; // comment introducer
    StructureCache c = structure_test_bind(new GifStructure(), doc);
    assert(structure_test_tiles(c, doc));
    StructureSpan s;
    assert(structure_at(c, 27, s) && s.name == "unknown data" && s.length == doc.length - 27);
}

/// Growing a truncated file reparses the section it was cut in.
unittest
{
    ubyte[] full = gifFile();
    ubyte[] doc = full[0 .. 5];
    StructureReadFn live = (long at, ubyte[] buf) => structure_reader_for(doc)(at, buf);
    StructureCache c = structure_bind(new GifStructure(), live, doc.length);
    bool whole;
    structure_spans(c, size_t.max, whole);

    doc = full;
    structure_resize(c, doc.length);
    structure_invalidate(c, 5);
    StructureSpan s;
    assert(structure_at(c, 5, s) && s.name == "version" && s.at == 3 && s.length == 3);
    assert(structure_test_tiles(c, doc));
    assert(structure_at(c, 48, s) && s.name == "trailer");
}

/// Random corruption: every byte covered, edits reparse like a fresh parse.
unittest
{
    structure_test_fuzz(() => new GifStructure(), gifFile(), 4000);
}
