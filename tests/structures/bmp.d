/// BMP structure: file header, info header, optional bit masks and color
/// table, then pixels.
///
/// Sections come from the headers, so each parse recomputes them and emits
/// those at or past the cursor. An edit then resumes at any section. Bogus
/// sizes and offsets are cut to the document, so every byte is in a section.
/// Authors: dd86k <dd@dax.moe>
module structures.bmp;

import structure;

/// Info header sizes known, by version: core, OS/2 short, 3 to 5, OS/2 2.
private immutable uint[] BMP_HEADER_SIZES = [ 12, 16, 40, 52, 56, 64, 108, 124 ];

/// Whether `head` starts a BMP: "BM" and a known info header size.
bool bmp_detect(const(ubyte)[] head)
{
    if (head.length < 18 || head[0] != 'B' || head[1] != 'M')
        return false;
    uint size = head[14] | (head[15] << 8) | (head[16] << 16) | (head[17] << 24);
    foreach (uint known; BMP_HEADER_SIZES)
        if (size == known)
            return true;
    return false;
}

/// Info header field, from the version 5 layout.
private struct BmpField
{
    StructureRole role;
    string name;
    StructureType type;
    long width; // untyped fields only

    /// Size in bytes.
    long size() const
    {
        return type == StructureType.none ? width : cast(long) structure_type_size(type);
    }
}

/// BITMAPV5HEADER fields. Older versions stop early.
private immutable BmpField[] BMP_INFO = [
    BmpField(StructureRole.length, "header size", StructureType.u32),
    BmpField(StructureRole.scalar, "width", StructureType.i32),
    BmpField(StructureRole.scalar, "height", StructureType.i32),
    BmpField(StructureRole.scalar, "planes", StructureType.u16),
    BmpField(StructureRole.scalar, "bit count", StructureType.u16),
    BmpField(StructureRole.flags, "compression", StructureType.u32),
    BmpField(StructureRole.length, "image size", StructureType.u32),
    BmpField(StructureRole.scalar, "x pixels per meter", StructureType.i32),
    BmpField(StructureRole.scalar, "y pixels per meter", StructureType.i32),
    BmpField(StructureRole.count, "colors used", StructureType.u32),
    BmpField(StructureRole.count, "colors important", StructureType.u32),
    BmpField(StructureRole.flags, "red mask", StructureType.u32),
    BmpField(StructureRole.flags, "green mask", StructureType.u32),
    BmpField(StructureRole.flags, "blue mask", StructureType.u32),
    BmpField(StructureRole.flags, "alpha mask", StructureType.u32),
    BmpField(StructureRole.magic, "color space", StructureType.none, 4),
    BmpField(StructureRole.data, "endpoints", StructureType.none, 36),
    BmpField(StructureRole.scalar, "red gamma", StructureType.u32),
    BmpField(StructureRole.scalar, "green gamma", StructureType.u32),
    BmpField(StructureRole.scalar, "blue gamma", StructureType.u32),
    BmpField(StructureRole.flags, "intent", StructureType.u32),
    BmpField(StructureRole.offset, "profile offset", StructureType.u32),
    BmpField(StructureRole.length, "profile size", StructureType.u32),
    BmpField(StructureRole.reserved, "reserved", StructureType.none, 4),
];

/// BITMAPCOREHEADER fields (OS/2 1.x).
private immutable BmpField[] BMP_CORE = [
    BmpField(StructureRole.length, "header size", StructureType.u32),
    BmpField(StructureRole.scalar, "width", StructureType.u16),
    BmpField(StructureRole.scalar, "height", StructureType.u16),
    BmpField(StructureRole.scalar, "planes", StructureType.u16),
    BmpField(StructureRole.scalar, "bit count", StructureType.u16),
];

/// BMP parser for the structure overlay.
final class BmpStructure : IStructure
{
    string name()
    {
        return "BMP";
    }

    bool parse(ref StructureBuilder b, long until)
    in (b.at >= 0 && b.at < until, "parse past its target")
    {
        b.order = StructureOrder.little;

        // Missing bytes peek as 0. The info header holds at least its size.
        ulong pixelOffset = b.peekAt(10, 4);
        long infoSize = cast(long) b.peekAt(14, 4);
        if (infoSize < 4)
            infoSize = 4;
        if (b.at == 0 && fileHeader(b) == false)
            return false;
        if (b.at == 14 && infoHeader(b, infoSize) == false)
            return false;
        // Resumes land on a section start (see structure_invalidate).
        assert(b.at >= 14 + infoSize, "resumed inside the headers");

        // Read after the headers: the file header doesn't depend on it.
        ulong compression = infoSize >= 20 ? b.peekAt(30, 4) : 0;

        // BI_BITFIELDS and BI_ALPHABITFIELDS put masks after a version 3 header.
        long masksAt = 14 + infoSize;
        long masks = infoSize == 40 && compression == 3 ? 12 :
                     infoSize == 40 && compression == 6 ? 16 : 0;
        if (masks && seek(b, masksAt))
            bitMasks(b, masks);

        long tableAt = masksAt + masks;
        long pixelsAt = pixelOffset > tableAt && pixelOffset < b.size ? cast(long) pixelOffset : tableAt;
        if (pixelsAt > tableAt && seek(b, tableAt))
            b.fieldFit(StructureRole.data, "color table", pixelsAt - tableAt);

        if (seek(b, pixelsAt))
            b.fieldFit(StructureRole.data, "pixels", b.size - pixelsAt);
        assert(b.at >= b.size, "section left uncovered");
        return false;
    }

    void forget() {}

    private:

    /// Move the cursor to `to` if it's at or before it and in the document.
    bool seek(ref StructureBuilder b, long to)
    {
        if (b.at > to || to >= b.size)
            return false;
        b.at = to;
        return true;
    }

    /// BITMAPFILEHEADER, 14 bytes. Returns false if cut.
    bool fileHeader(ref StructureBuilder b)
    in (b.at == 0)
    {
        if (b.left() <= 0)
            return false;
        b.open("file header", b.fit(14));
        bool whole =
            b.fieldFit(StructureRole.magic, "signature", 2) &&
            b.scalarFit(StructureRole.length, "file size", StructureType.u32) &&
            b.fieldFit(StructureRole.reserved, "reserved", 2) &&
            b.fieldFit(StructureRole.reserved, "reserved", 2) &&
            b.scalarFit(StructureRole.offset, "pixel offset", StructureType.u32);
        b.close();
        return whole;
    }

    /// Info header of `size` bytes, any version. Bytes past known fields are
    /// one span. Returns false if cut.
    bool infoHeader(ref StructureBuilder b, long size)
    in (b.at == 14 && size >= 4)
    {
        long start = b.at;
        long stop = start + b.fit(size);
        if (stop <= start)
            return false;
        b.open("info header", stop - start);

        // OS/2 2.x shares version 3's first 40 bytes, then differs.
        const(BmpField)[] fields = size == 12 ? BMP_CORE : BMP_INFO;
        long known = size == 64 ? 40 : size;
        foreach (ref const(BmpField) f; fields)
        {
            if (b.at + f.size > start + known)
                break;
            if (b.at + f.size > stop) // cut by the document end
            {
                if (b.at < stop)
                    b.field(f.role, f.name, stop - b.at);
                break;
            }
            if (f.type == StructureType.none)
                b.field(f.role, f.name, f.width);
            else
                b.scalar(f.role, f.name, f.type);
        }
        if (b.at < stop)
            b.field(StructureRole.data, size == 64 ? "OS/2 fields" : "extra", stop - b.at);
        b.close();
        return stop - start == size;
    }

    /// Masks after a version 3 header: red, green, blue, and alpha if 16 bytes.
    void bitMasks(ref StructureBuilder b, long size)
    in (size == 12 || size == 16)
    {
        if (b.left() < size)
        {
            b.fieldFit(StructureRole.flags, "bit masks", size);
            return;
        }
        b.open("bit masks", size);
        b.scalar(StructureRole.flags, "red mask", StructureType.u32);
        b.scalar(StructureRole.flags, "green mask", StructureType.u32);
        b.scalar(StructureRole.flags, "blue mask", StructureType.u32);
        if (size == 16)
            b.scalar(StructureRole.flags, "alpha mask", StructureType.u32);
        b.close();
    }
}

version (unittest)
{
    private ubyte[] le(ulong v, size_t width)
    {
        ubyte[] out_ = new ubyte[width];
        foreach (size_t i; 0 .. width)
            out_[i] = cast(ubyte)(v >> (i * 8));
        return out_;
    }

    // 0 file header (14), 14 info header (40), 54 color table (8), 62 pixels (4).
    private ubyte[] bmpFile(uint compression = 0)
    {
        ubyte[] info = le(40, 4) ~ le(1, 4) ~ le(1, 4) ~ le(1, 2) ~ le(1, 2) ~
            le(compression, 4) ~ le(4, 4) ~ le(0, 4) ~ le(0, 4) ~ le(2, 4) ~ le(0, 4);
        ubyte[] table = [ 0, 0, 0, 0, 255, 255, 255, 0 ];
        ubyte[] pixels = [ 0x80, 0, 0, 0 ];
        uint offset = cast(uint)(14 + info.length + table.length);
        ubyte[] head = cast(ubyte[]) "BM".dup ~ le(offset + pixels.length, 4) ~ le(0, 4) ~ le(offset, 4);
        return head ~ info ~ table ~ pixels;
    }
}

unittest
{
    assert(bmp_detect(bmpFile()));
    assert(bmp_detect(cast(ubyte[]) "BM") == false);
    ubyte[] wrong = bmpFile();
    wrong[14] = 41;
    assert(bmp_detect(wrong) == false);
}

unittest
{
    ubyte[] doc = bmpFile();
    assert(doc.length == 66);

    StructureCache c = structure_test_bind(new BmpStructure(), doc);
    assert(structure_test_tiles(c, doc));

    StructureSpan s;
    assert(structure_at(c, 0, s) && s.name == "signature");
    assert(structure_at(c, 10, s) && s.name == "pixel offset" && s.role == StructureRole.offset);
    assert(structure_at(c, 18, s) && s.name == "width");
    assert(structure_at(c, 30, s) && s.name == "compression");
    assert(structure_at(c, 50, s) && s.name == "colors important");
    assert(structure_ancestor(c, 50, 1, s) && s.name == "info header" && s.length == 40);
    assert(structure_at(c, 54, s) && s.name == "color table" && s.length == 8);
    assert(structure_at(c, 62, s) && s.name == "pixels" && s.length == 4);
}

/// Bit masks after a version 3 header.
unittest
{
    ubyte[] doc = bmpFile(3);
    StructureCache c = structure_test_bind(new BmpStructure(), doc);
    StructureSpan s;
    assert(structure_at(c, 54, s) && s.name == "red mask");
    assert(structure_at(c, 62, s) && s.name == "blue mask");
    assert(structure_ancestor(c, 62, 1, s) && s.name == "bit masks");
    assert(structure_at(c, 66, s) == false); // pixel offset inside the masks: none left
}

/// Edits resume at the section they land in.
unittest
{
    ubyte[] doc = bmpFile();
    StructureCache c = structure_test_bind(new BmpStructure(), doc);
    StructureSpan s;

    structure_invalidate(c, 63);
    assert(structure_at(c, 62, s) && s.name == "pixels");
    structure_invalidate(c, 56);
    assert(structure_at(c, 56, s) && s.name == "color table");
    assert(structure_at(c, 63, s) && s.name == "pixels");
    structure_invalidate(c, 20);
    assert(structure_at(c, 22, s) && s.name == "height");
    assert(structure_test_tiles(c, doc));
}

/// Truncated info header.
unittest
{
    ubyte[] doc = bmpFile()[0 .. 30];
    StructureCache c = structure_test_bind(new BmpStructure(), doc);
    StructureSpan s;
    assert(structure_at(c, 26, s) && s.name == "planes");
    assert(structure_ancestor(c, 26, 1, s) && s.length == 16);
    assert(structure_test_tiles(c, doc));
}

/// Bogus header size and pixel offset, and cuts at every length.
unittest
{
    ubyte[] full = bmpFile();
    foreach (size_t n; 1 .. full.length)
    {
        ubyte[] doc = full[0 .. n];
        StructureCache c = structure_test_bind(new BmpStructure(), doc);
        assert(structure_test_tiles(c, doc));
    }

    ubyte[] doc = bmpFile();
    doc[14 .. 18] = 0; // header size
    doc[10 .. 14] = 0xff; // pixel offset
    StructureCache c = structure_test_bind(new BmpStructure(), doc);
    assert(structure_test_tiles(c, doc));
    StructureSpan s;
    assert(structure_ancestor(c, 14, 1, s) && s.name == "info header" && s.length == 4);
    assert(structure_at(c, 18, s) && s.name == "pixels" && s.length == doc.length - 18);
}

/// Random corruption: every byte covered, edits reparse like a fresh parse.
unittest
{
    structure_test_fuzz(() => new BmpStructure(), bmpFile(), 4000);
}
