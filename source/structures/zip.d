/// ZIP structure: records in file order, each named by its signature. Local
/// entries (header, data, data descriptor) are named by their file name.
///
/// Read front to back, without the central directory: a local entry with a
/// data descriptor and no size is measured by finding that descriptor. Bytes
/// that start no record run to the next signature as unknown data.
/// Authors: dd86k <dd@dax.moe>
module structures.zip;

import structure;

/// Record signatures, little-endian.
private enum : uint
{
    ZIP_LOCAL       = 0x04034b50,
    ZIP_CENTRAL     = 0x02014b50,
    ZIP_END         = 0x06054b50,
    ZIP_END64       = 0x06064b50,
    ZIP_LOCATOR64   = 0x07064b50,
    ZIP_DESCRIPTOR  = 0x08074b50, // also the spanning marker at offset 0
    ZIP_SIGNATURE   = 0x05054b50,
    ZIP_EXTRA_DATA  = 0x08064b50,
}

/// Little-endian u32 at `at` in `head`.
private uint zip_u32(const(ubyte)[] head, size_t at)
{
    return head[at] | (head[at + 1] << 8) | (head[at + 2] << 16) | (head[at + 3] << 24);
}

/// Whether `head` starts a ZIP: a local entry, an empty archive's end record,
/// or the spanning marker before a local entry.
bool zip_detect(const(ubyte)[] head)
{
    if (head.length < 4)
        return false;
    uint sig = zip_u32(head, 0);
    return sig == ZIP_LOCAL || sig == ZIP_END ||
        (sig == ZIP_DESCRIPTOR && head.length >= 8 && zip_u32(head, 4) == ZIP_LOCAL);
}

/// Display name for an extra field by header ID.
private string zip_extra_name(ulong id)
{
    switch (id)
    {
    case 0x0001: return "zip64";
    case 0x000a: return "NTFS";
    case 0x5455: return "extended timestamp";
    case 0x5855: return "Info-ZIP Unix";
    case 0x6375: return "Unicode comment";
    case 0x7075: return "Unicode path";
    case 0x7875: return "Unix owner";
    case 0x9901: return "AES";
    default:     return "extra field";
    }
}

/// File names longer than this are cut in span names.
private enum ZIP_NAME_MAX = 200;

/// Bytes read per step while looking for a data descriptor.
private enum ZIP_SCAN_STEP = 16 * 1024;

/// Fixed header field.
private struct ZipField
{
    StructureRole role;
    string name;
    StructureType type;
    long width; // untyped fields only
}

/// Local file header, 30 bytes.
private immutable ZipField[] ZIP_LOCAL_FIELDS = [
    ZipField(StructureRole.magic, "signature", StructureType.none, 4),
    ZipField(StructureRole.scalar, "version needed", StructureType.u16),
    ZipField(StructureRole.flags, "flags", StructureType.u16),
    ZipField(StructureRole.flags, "compression", StructureType.u16),
    ZipField(StructureRole.timestamp, "modified time", StructureType.u16),
    ZipField(StructureRole.timestamp, "modified date", StructureType.u16),
    ZipField(StructureRole.checksum, "crc-32", StructureType.u32),
    ZipField(StructureRole.length, "compressed size", StructureType.u32),
    ZipField(StructureRole.length, "uncompressed size", StructureType.u32),
    ZipField(StructureRole.length, "name length", StructureType.u16),
    ZipField(StructureRole.length, "extra length", StructureType.u16),
];

/// Central directory header, 46 bytes.
private immutable ZipField[] ZIP_CENTRAL_FIELDS = [
    ZipField(StructureRole.magic, "signature", StructureType.none, 4),
    ZipField(StructureRole.scalar, "version made by", StructureType.u16),
    ZipField(StructureRole.scalar, "version needed", StructureType.u16),
    ZipField(StructureRole.flags, "flags", StructureType.u16),
    ZipField(StructureRole.flags, "compression", StructureType.u16),
    ZipField(StructureRole.timestamp, "modified time", StructureType.u16),
    ZipField(StructureRole.timestamp, "modified date", StructureType.u16),
    ZipField(StructureRole.checksum, "crc-32", StructureType.u32),
    ZipField(StructureRole.length, "compressed size", StructureType.u32),
    ZipField(StructureRole.length, "uncompressed size", StructureType.u32),
    ZipField(StructureRole.length, "name length", StructureType.u16),
    ZipField(StructureRole.length, "extra length", StructureType.u16),
    ZipField(StructureRole.length, "comment length", StructureType.u16),
    ZipField(StructureRole.scalar, "disk start", StructureType.u16),
    ZipField(StructureRole.flags, "internal attributes", StructureType.u16),
    ZipField(StructureRole.flags, "external attributes", StructureType.u32),
    ZipField(StructureRole.offset, "local header offset", StructureType.u32),
];

/// End of central directory record, 22 bytes.
private immutable ZipField[] ZIP_END_FIELDS = [
    ZipField(StructureRole.magic, "signature", StructureType.none, 4),
    ZipField(StructureRole.scalar, "disk", StructureType.u16),
    ZipField(StructureRole.scalar, "central directory disk", StructureType.u16),
    ZipField(StructureRole.count, "disk entries", StructureType.u16),
    ZipField(StructureRole.count, "total entries", StructureType.u16),
    ZipField(StructureRole.length, "central directory size", StructureType.u32),
    ZipField(StructureRole.offset, "central directory offset", StructureType.u32),
    ZipField(StructureRole.length, "comment length", StructureType.u16),
];

/// Zip64 end of central directory record, 56 bytes.
private immutable ZipField[] ZIP_END64_FIELDS = [
    ZipField(StructureRole.magic, "signature", StructureType.none, 4),
    ZipField(StructureRole.length, "record size", StructureType.u64),
    ZipField(StructureRole.scalar, "version made by", StructureType.u16),
    ZipField(StructureRole.scalar, "version needed", StructureType.u16),
    ZipField(StructureRole.scalar, "disk", StructureType.u32),
    ZipField(StructureRole.scalar, "central directory disk", StructureType.u32),
    ZipField(StructureRole.count, "disk entries", StructureType.u64),
    ZipField(StructureRole.count, "total entries", StructureType.u64),
    ZipField(StructureRole.length, "central directory size", StructureType.u64),
    ZipField(StructureRole.offset, "central directory offset", StructureType.u64),
];

/// Zip64 end of central directory locator, 20 bytes.
private immutable ZipField[] ZIP_LOCATOR64_FIELDS = [
    ZipField(StructureRole.magic, "signature", StructureType.none, 4),
    ZipField(StructureRole.scalar, "zip64 end disk", StructureType.u32),
    ZipField(StructureRole.offset, "zip64 end offset", StructureType.u64),
    ZipField(StructureRole.count, "total disks", StructureType.u32),
];

/// ZIP parser for the structure overlay.
final class ZipStructure : IStructure
{
    string name()
    {
        return "ZIP";
    }

    bool parse(ref StructureBuilder b, long until)
    in (b.at >= 0 && b.at < until, "parse past its target")
    {
        b.order = StructureOrder.little;

        // Past the end record: an edit there stays trailing data.
        if (endAt >= 0)
        {
            if (b.at < endAt)
                endAt = -1;
            else
                return trailing(b);
        }

        while (b.at < until && b.at < b.size)
        {
            long was = b.at;
            bool more = record(b);
            assert(b.at > was, "record made no progress");
            if (more == false)
                return false;
        }
        return b.at < b.size;
    }

    void forget() {} // keeps endAt

    private:

    invariant (endAt >= -1);

    /// End of the end record, -1 until seen. Kept across edits past it.
    long endAt = -1;

    /// Bytes from the cursor to the document end as one span. Returns false (done).
    bool trailing(ref StructureBuilder b)
    {
        b.fieldFit(StructureRole.data, "trailing data", b.left());
        return false;
    }

    /// Record at the cursor by its signature. Bytes that start none run to the
    /// next record as unknown data. Records are cut at the document end.
    /// Returns: false at the end record or the end of the document.
    bool record(ref StructureBuilder b)
    in (b.left() > 0)
    {
        uint sig = b.left() >= 4 ? cast(uint) b.peek(4) : 0;
        switch (sig)
        {
        case ZIP_LOCAL:      local(b); break;
        case ZIP_CENTRAL:    central(b); break;
        case ZIP_END64:      end64(b); break;
        case ZIP_LOCATOR64:  fixed(b, "zip64 locator", ZIP_LOCATOR64_FIELDS); break;
        case ZIP_SIGNATURE:  sized(b, "digital signature", 2); break;
        case ZIP_EXTRA_DATA: sized(b, "archive extra data", 4); break;
        case ZIP_DESCRIPTOR:
            b.field(StructureRole.magic, "spanning marker", 4);
            break;
        case ZIP_END:
            end(b);
            endAt = b.at;
            return trailing(b);
        default:
            b.field(StructureRole.data, "unknown data", nextRecord(b, b.at + 1) - b.at);
            break;
        }
        return b.at < b.size;
    }

    /// Offset of the next local, central, end or zip64 record signature from
    /// `from`, or the document end.
    long nextRecord(ref StructureBuilder b, long from)
    out (r; r > b.at && r <= b.size)
    {
        ubyte[ZIP_SCAN_STEP] buf = void;
        for (long at = from;;)
        {
            ubyte[] got = b.scanRead(at, buf);
            if (got.length < 4)
                break;
            foreach (size_t i; 0 .. got.length - 3)
            {
                if (got[i] != 'P' || got[i + 1] != 'K')
                    continue;
                uint sig = zip_u32(got, i);
                if (sig == ZIP_LOCAL || sig == ZIP_CENTRAL || sig == ZIP_END ||
                    sig == ZIP_END64 || sig == ZIP_LOCATOR64)
                {
                    b.examined(at + cast(long) i + 4);
                    return at + cast(long) i;
                }
            }
            at += got.length - 3;
        }
        b.examined(b.size);
        return b.size;
    }

    /// Fields of `list` in order, each cut at the document end.
    /// Returns: false if cut.
    bool fields(ref StructureBuilder b, const(ZipField)[] list)
    {
        foreach (ref const(ZipField) f; list)
            if ((f.type == StructureType.none ? b.fieldFit(f.role, f.name, f.width) :
                b.scalarFit(f.role, f.name, f.type)) == false)
                return false;
        return true;
    }

    /// Record `name` of fixed fields only.
    void fixed(ref StructureBuilder b, string name, const(ZipField)[] list)
    {
        b.open(name);
        fields(b, list);
        b.close();
    }

    /// Local entry: header, name, extra fields, data, data descriptor.
    void local(ref StructureBuilder b)
    in (b.left() >= 4)
    {
        // Missing bytes peek as 0.
        long head = b.at;
        ulong flags    = b.peekAt(head + 6, 2);
        ulong csize    = b.peekAt(head + 18, 4);
        ulong usize    = b.peekAt(head + 22, 4);
        ulong nameLen  = b.peekAt(head + 26, 2);
        ulong extraLen = b.peekAt(head + 28, 2);
        long extraAt = head + 30 + cast(long) nameLen;
        long dataAt = extraAt + cast(long) extraLen;

        // Zip64: sizes in the extra field, 8 bytes each in the descriptor too.
        // The extra field holds only the sizes the header marks as 0xFFFFFFFF.
        long zip64At;
        bool zip64 = findExtra(b, extraAt, extraLen, 0x0001, zip64At);
        if (zip64 && csize == 0xffff_ffff)
            csize = b.peekAt(zip64At + (usize == 0xffff_ffff ? 8 : 0), 8);

        ulong dataLen = csize;
        long descLen;
        if (flags & 8)
        {
            if (csize == 0)
                findDescriptor(b, dataAt, zip64, dataLen, descLen);
            else if (csize < cast(ulong) b.size)
                descLen = descriptorSize(b, dataAt + cast(long) csize, zip64);
        }

        b.open(fileName(b, head + 30, nameLen));
        scope (exit) b.close();
        bool whole = fields(b, ZIP_LOCAL_FIELDS) &&
            b.fieldFit(StructureRole.text, "file name", nameLen) &&
            extras(b, extraLen) &&
            b.fieldFit(StructureRole.data, "data", dataLen);
        if (whole && descLen > 0)
            descriptor(b, descLen, zip64);
    }

    /// Data descriptor of `size` bytes: optional signature, CRC, sizes.
    void descriptor(ref StructureBuilder b, long size, bool zip64)
    in (size == 12 || size == 16 || size == 20 || size == 24)
    {
        if (b.left() < size)
        {
            b.fieldFit(StructureRole.data, "data descriptor", size);
            return;
        }

        int width = zip64 ? 8 : 4;
        b.open("data descriptor", size);
        if (size == 4 + 4 + 2 * width)
            b.field(StructureRole.magic, "signature", 4);
        b.scalar(StructureRole.checksum, "crc-32", StructureType.u32);
        b.scalar(StructureRole.length, "compressed size", structure_unsigned(width));
        b.scalar(StructureRole.length, "uncompressed size", structure_unsigned(width));
        b.close();
    }

    /// Size of the data descriptor at `at`, with or without its signature.
    long descriptorSize(ref StructureBuilder b, long at, bool zip64)
    {
        long size = zip64 ? 20 : 12;
        return b.peekAt(at, 4) == ZIP_DESCRIPTOR ? size + 4 : size;
    }

    /// Measure data of unknown size from `dataAt`: the first data descriptor
    /// whose compressed size matches its distance, signed or followed by the
    /// next record. Not found: data runs to the document end, no descriptor.
    void findDescriptor(ref StructureBuilder b, long dataAt, bool zip64,
        out ulong dataLen, out long descLen)
    {
        long width = zip64 ? 8 : 4;
        long bare = 4 + 2 * width; // descriptor without signature
        ubyte[ZIP_SCAN_STEP] buf = void;

        for (long at = dataAt;;)
        {
            ubyte[] got = b.scanRead(at, buf);
            if (got.length < 4)
                break;
            foreach (size_t i; 0 .. got.length - 3)
            {
                if (got[i] != 'P' || got[i + 1] != 'K')
                    continue;
                long p = at + cast(long) i;
                uint sig = zip_u32(got, i);
                if (sig == ZIP_DESCRIPTOR && b.peekAt(p + 8, width) == p - dataAt)
                {
                    dataLen = p - dataAt;
                    descLen = bare + 4;
                    b.examined(p + 4);
                    return;
                }
                if ((sig == ZIP_LOCAL || sig == ZIP_CENTRAL) && p - bare >= dataAt &&
                    b.peekAt(p - 2 * width, width) == p - bare - dataAt)
                {
                    dataLen = p - bare - dataAt;
                    descLen = bare;
                    b.examined(p + 4); // the record after it
                    return;
                }
            }
            at += got.length - 3;
        }
        b.examined(b.size);
        dataLen = dataAt < b.size ? b.size - dataAt : 0;
    }

    /// Find extra field `id` in `len` bytes at `at`, `dataAt` gets its data.
    bool findExtra(ref StructureBuilder b, long at, ulong len, ulong id, out long dataAt)
    {
        long stop = at + cast(long) len;
        while (at + 4 <= stop)
        {
            ulong n = b.peekAt(at + 2, 2);
            if (b.peekAt(at, 2) == id && at + 4 + cast(long) n <= stop)
            {
                dataAt = at + 4;
                return true;
            }
            at += 4 + cast(long) n;
        }
        return false;
    }

    /// Extra fields in `len` bytes at the cursor: ID, size, data each.
    /// Returns: false if the document ends first.
    bool extras(ref StructureBuilder b, ulong len)
    {
        long room = b.fit(len);
        long stop = b.at + room;
        while (stop - b.at >= 4)
        {
            ulong id = b.peek(2);
            long n = cast(long) b.peekAt(b.at + 2, 2);
            if (n > stop - b.at - 4)
                n = stop - b.at - 4;
            b.open(zip_extra_name(id), 4 + n);
            b.field(StructureRole.magic, "id", 2);
            b.scalar(StructureRole.length, "size", StructureType.u16);
            if (n > 0)
                b.field(StructureRole.data, "data", n);
            b.close();
        }
        if (b.at < stop)
            b.field(StructureRole.data, "data", stop - b.at);
        return room == len;
    }

    /// Central directory entry: header, name, extra fields, comment.
    void central(ref StructureBuilder b)
    in (b.left() >= 4)
    {
        long head = b.at;
        ulong nameLen    = b.peekAt(head + 28, 2);
        ulong extraLen   = b.peekAt(head + 30, 2);
        ulong commentLen = b.peekAt(head + 32, 2);

        b.open("central: " ~ fileName(b, head + 46, nameLen));
        scope (exit) b.close();
        if (fields(b, ZIP_CENTRAL_FIELDS) &&
            b.fieldFit(StructureRole.text, "file name", nameLen) &&
            extras(b, extraLen))
            b.fieldFit(StructureRole.text, "comment", commentLen);
    }

    /// End of central directory record and its comment.
    void end(ref StructureBuilder b)
    in (b.left() >= 4)
    {
        ulong commentLen = b.peekAt(b.at + 20, 2);
        b.open("end of central directory");
        if (fields(b, ZIP_END_FIELDS))
            b.fieldFit(StructureRole.text, "comment", commentLen);
        b.close();
    }

    /// Zip64 end of central directory record.
    void end64(ref StructureBuilder b)
    in (b.left() >= 4)
    {
        ulong record = b.peekAt(b.at + 4, 8); // size past this field
        b.open("zip64 end of central directory");
        if (fields(b, ZIP_END64_FIELDS) && record > 44)
            b.fieldFit(StructureRole.data, "extensible data", record - 44);
        b.close();
    }

    /// Record `name`: signature, a size of `width` bytes, then that much data.
    void sized(ref StructureBuilder b, string name, int width)
    in (b.left() >= 4)
    {
        ulong n = b.peekAt(b.at + 4, width);
        b.open(name);
        bool whole =
            b.fieldFit(StructureRole.magic, "signature", 4) &&
            b.scalarFit(StructureRole.length, "size", structure_unsigned(width));
        if (whole)
            b.fieldFit(StructureRole.data, "data", n);
        b.close();
    }

    /// File name of `len` bytes at `at` for a span name: UTF-8 if valid, else
    /// non-ASCII bytes as dots, controls as dots, cut to ZIP_NAME_MAX bytes.
    string fileName(ref StructureBuilder b, long at, ulong len)
    {
        import std.utf : validate;

        ubyte[ZIP_NAME_MAX] buf = void;
        ubyte[] got = b.read(at, buf[0 .. len < buf.length ? cast(size_t) len : buf.length]);
        if (got.length == 0)
            return "(no name)";

        char[] name = cast(char[]) got.dup;
        bool utf8 = true;
        try
            validate(name);
        catch (Exception e)
            utf8 = false;

        foreach (ref char c; name)
            if (c < 0x20 || c == 0x7f || (c >= 0x80 && utf8 == false))
                c = '.';
        return cast(string) name;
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

    private ubyte[] localHeader(string name, ulong flags, ulong csize, const(ubyte)[] extra)
    {
        return le(ZIP_LOCAL, 4) ~ le(20, 2) ~ le(flags, 2) ~ le(0, 2) ~ le(0, 4) ~
            le(0, 4) ~ le(csize, 4) ~ le(csize, 4) ~ le(name.length, 2) ~ le(extra.length, 2) ~
            cast(const(ubyte)[]) name ~ extra;
    }

    private ubyte[] centralHeader(string name, ulong csize, ulong offset)
    {
        return le(ZIP_CENTRAL, 4) ~ le(20, 2) ~ le(20, 2) ~ le(0, 2) ~ le(0, 2) ~ le(0, 4) ~
            le(0, 4) ~ le(csize, 4) ~ le(csize, 4) ~ le(name.length, 2) ~ le(0, 2) ~ le(0, 2) ~
            le(0, 2) ~ le(0, 2) ~ le(0, 4) ~ le(offset, 4) ~ cast(const(ubyte)[]) name;
    }

    private ubyte[] endRecord(ulong entries, ulong cdSize, ulong cdOffset, string comment)
    {
        return le(ZIP_END, 4) ~ le(0, 2) ~ le(0, 2) ~ le(entries, 2) ~ le(entries, 2) ~
            le(cdSize, 4) ~ le(cdOffset, 4) ~ le(comment.length, 2) ~ cast(const(ubyte)[]) comment;
    }

    // 0 local "a.txt" (30 + 5 name + 7 extra + 3 data), 45 central (46 + 5),
    // 96 end (22 + 2 comment).
    private ubyte[] zipFile()
    {
        ubyte[] extra = [ 0x75, 0x78, 3, 0, 1, 2, 3 ];
        ubyte[] doc = localHeader("a.txt", 0, 3, extra) ~ cast(ubyte[]) "hi!".dup;
        ubyte[] cd = centralHeader("a.txt", 3, 0);
        return doc ~ cd ~ endRecord(1, cd.length, doc.length, "ok");
    }
}

unittest
{
    assert(zip_detect(zipFile()));
    assert(zip_detect(endRecord(0, 0, 0, null)));
    assert(zip_detect(le(ZIP_DESCRIPTOR, 4) ~ le(ZIP_LOCAL, 4)));
    assert(zip_detect(le(ZIP_DESCRIPTOR, 4) ~ le(0, 4)) == false);
    assert(zip_detect(cast(ubyte[]) "PK") == false);
}

unittest
{
    ubyte[] doc = zipFile();
    assert(doc.length == 120);

    StructureCache c = structure_test_bind(new ZipStructure(), doc);
    assert(structure_name(c) == "ZIP");
    assert(structure_test_tiles(c, doc));

    StructureSpan s;
    assert(structure_at(c, 0, s) && s.name == "signature");
    assert(structure_ancestor(c, 0, 1, s) && s.name == "a.txt" && s.length == 45);
    assert(structure_at(c, 10, s) && s.role == StructureRole.timestamp);
    assert(structure_at(c, 18, s) && s.name == "compressed size");
    assert(s.type == StructureType.u32 && s.order == StructureOrder.little);
    assert(structure_at(c, 0, s) && s.type == StructureType.none);
    assert(structure_order(c, 0) == StructureOrder.little); // from the entry
    assert(structure_at(c, 30, s) && s.name == "file name" && s.length == 5);
    assert(structure_at(c, 37, s) && s.name == "size");
    assert(structure_ancestor(c, 37, 1, s) && s.name == "Unix owner" && s.length == 7);
    assert(structure_at(c, 42, s) && s.name == "data" && s.length == 3);

    assert(structure_at(c, 45 + 42, s) && s.name == "local header offset");
    assert(structure_ancestor(c, 45 + 42, 1, s) && s.name == "central: a.txt" && s.length == 51);

    assert(structure_at(c, 106, s) && s.name == "total entries");
    assert(structure_at(c, 118, s) && s.name == "comment" && s.length == 2);
    assert(structure_ancestor(c, 118, 1, s) && s.name == "end of central directory" && s.at == 96);
}

/// Data descriptor found by its signature, or by the record after it.
unittest
{
    ubyte[] data = cast(ubyte[]) "hello".dup;
    ubyte[] desc = le(0, 4) ~ le(5, 4) ~ le(5, 4);

    foreach (bool signed; [ true, false ])
    {
        ubyte[] doc = localHeader("b.txt", 8, 0, null) ~ data ~
            (signed ? le(ZIP_DESCRIPTOR, 4) : null) ~ desc;
        long cdAt = doc.length;
        ubyte[] cd = centralHeader("b.txt", 5, 0);
        doc ~= cd ~ endRecord(1, cd.length, cdAt, null);

        StructureCache c = structure_test_bind(new ZipStructure(), doc);
        assert(structure_test_tiles(c, doc));

        StructureSpan s;
        assert(structure_at(c, 35, s) && s.name == "data" && s.length == 5);
        assert(structure_ancestor(c, 41, 1, s) && s.name == "data descriptor");
        assert(s.at == 40 && s.length == (signed ? 16 : 12));
        assert(structure_ancestor(c, 40, 2, s) && s.name == "b.txt" && s.length == cdAt);
        assert(structure_at(c, cdAt, s) && s.name == "signature");
        assert(structure_ancestor(c, cdAt, 1, s) && s.name == "central: b.txt");
    }
}

/// Trailing data, edits past the end record and in an entry, truncation.
unittest
{
    ubyte[] doc = zipFile() ~ cast(ubyte[]) [ 'P', 'K', 3, 4 ];
    StructureCache c = structure_test_bind(new ZipStructure(), doc);
    StructureSpan s;
    assert(structure_at(c, 120, s) && s.name == "trailing data" && s.length == 4);

    structure_invalidate(c, 121); // stays trailing, not a new entry
    assert(structure_at(c, 121, s) && s.name == "trailing data" && s.at == 120);

    structure_invalidate(c, 43);
    assert(structure_at(c, 43, s) && s.name == "data");
    assert(structure_at(c, 121, s) && s.name == "trailing data");
    assert(structure_test_tiles(c, doc));

    doc = zipFile()[0 .. 40];
    c = structure_test_bind(new ZipStructure(), doc);
    assert(structure_ancestor(c, 39, 1, s) && s.name == "Unix owner" && s.length == 5);
    assert(structure_ancestor(c, 39, 2, s) && s.name == "a.txt" && s.length == 40);
    assert(structure_test_tiles(c, doc));
}

/// Odd file names.
unittest
{
    ubyte[] doc = localHeader("d\x01\xffx", 0, 0, null) ~ endRecord(0, 0, 0, null);
    StructureCache c = structure_test_bind(new ZipStructure(), doc);
    StructureSpan s;
    assert(structure_ancestor(c, 0, 1, s) && s.name == "d..x");

    doc = localHeader("é", 0, 0, null) ~ endRecord(0, 0, 0, null);
    c = structure_test_bind(new ZipStructure(), doc);
    assert(structure_ancestor(c, 0, 1, s) && s.name == "é");

    doc = localHeader("", 0, 0, null) ~ endRecord(0, 0, 0, null);
    c = structure_test_bind(new ZipStructure(), doc);
    assert(structure_ancestor(c, 0, 1, s) && s.name == "(no name)");
}

/// Random corruption: every byte covered, edits reparse like a fresh parse.
unittest
{
    structure_test_fuzz(() => new ZipStructure(), zipFile(), 4000);
}

/// Cuts at every length, and a broken signature resyncs at the next record.
unittest
{
    ubyte[] full = zipFile();
    foreach (size_t n; 1 .. full.length)
    {
        ubyte[] doc = full[0 .. n];
        StructureCache c = structure_test_bind(new ZipStructure(), doc);
        assert(structure_test_tiles(c, doc));
    }

    ubyte[] doc = zipFile();
    doc[2] = '/';
    StructureCache c = structure_test_bind(new ZipStructure(), doc);
    assert(structure_test_tiles(c, doc));
    StructureSpan s;
    assert(structure_at(c, 0, s) && s.name == "unknown data" && s.length == 45);
    assert(structure_ancestor(c, 45, 1, s) && s.name == "central: a.txt");
}

/// Zip64: the compressed size follows the uncompressed one only if both are
/// in the extra field.
unittest
{
    ubyte[] data = cast(ubyte[]) "abc".dup;
    foreach (bool both; [ true, false ])
    {
        ubyte[] extra = le(1, 2) ~ le(both ? 16 : 8, 2) ~ (both ? le(3, 8) : null) ~ le(3, 8);
        ubyte[] doc = localHeader("z", 0, 0xffff_ffff, extra);
        if (both == false)
            doc[22 .. 26] = [ 3, 0, 0, 0 ]; // uncompressed size in the header
        doc ~= data ~ endRecord(0, 0, 0, null);

        StructureCache c = structure_test_bind(new ZipStructure(), doc);
        assert(structure_test_tiles(c, doc));
        StructureSpan s;
        long dataAt = 30 + 1 + cast(long) extra.length;
        assert(structure_at(c, dataAt, s) && s.name == "data" && s.length == 3);
    }
}
