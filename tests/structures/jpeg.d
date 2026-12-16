/// JPEG structure: marker segments, and the entropy-coded data after each SOS
/// up to the next marker (restart markers stay inside it).
/// Authors: dd86k <dd@dax.moe>
module structures.jpeg;

import std.conv : to;

import structure;

/// Whether `head` starts a JPEG: SOI, then another marker.
bool jpeg_detect(const(ubyte)[] head)
{
    return head.length >= 3 && head[0] == 0xff && head[1] == 0xd8 && head[2] == 0xff;
}

/// Marker names by second byte, "marker" for reserved ones.
private immutable string[256] JPEG_MARKERS = () {
    string[256] t;
    t[] = "marker";
    foreach (int i; 0 .. 16)
    {
        t[0xc0 + i] = "SOF" ~ i.to!string;
        t[0xe0 + i] = "APP" ~ i.to!string;
    }
    foreach (int i; 0 .. 8)
        t[0xd0 + i] = "RST" ~ i.to!string;
    foreach (int i; 0 .. 14)
        t[0xf0 + i] = "JPG" ~ i.to!string;
    t[0x01] = "TEM";
    t[0xc4] = "DHT";
    t[0xc8] = "JPG";
    t[0xcc] = "DAC";
    t[0xd8] = "SOI";
    t[0xd9] = "EOI";
    t[0xda] = "SOS";
    t[0xdb] = "DQT";
    t[0xdc] = "DNL";
    t[0xdd] = "DRI";
    t[0xde] = "DHP";
    t[0xdf] = "EXP";
    t[0xfe] = "COM";
    return t;
}();

/// Whether `m` is a marker without a length: SOI, EOI, RSTn, TEM.
private bool jpeg_standalone(ubyte m)
{
    return m == 0xd8 || m == 0xd9 || (m >= 0xd0 && m <= 0xd7) || m == 0x01;
}

/// Whether `m` after 0xFF continues entropy-coded data: a stuffed zero or RSTn.
private bool jpeg_in_scan(ubyte m)
{
    return m == 0x00 || (m >= 0xd0 && m <= 0xd7);
}

/// Bytes read per step while looking for the end of entropy-coded data.
private enum JPEG_SCAN_STEP = 16 * 1024;

/// JPEG parser for the structure overlay.
final class JpegStructure : IStructure
{
    string name()
    {
        return "JPEG";
    }

    bool parse(ref StructureBuilder b, long until)
    in (b.at >= 0 && b.at < until, "parse past its target")
    {
        b.order = StructureOrder.big;

        // Past EOI: an edit there resumes in what follows it.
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
            if (segment(b) == false)
                return false;
            assert(b.at > was, "segment made no progress");
        }
        return b.at < b.size;
    }

    void forget() {} // keeps endAt

    private:

    invariant (endAt >= -1);

    /// End of EOI, -1 until seen. Kept across edits past it.
    long endAt = -1;

    /// Bytes past EOI as one span. Returns false (done).
    bool trailing(ref StructureBuilder b)
    {
        b.fieldFit(StructureRole.data, "trailing data", b.size - b.at);
        return false;
    }

    /// Segment, fill run or entropy-coded data at the cursor. A length under 2
    /// gives a segment of marker and length only, scan data follows it.
    /// Returns: false at EOI, a cut segment, or the end of the document.
    bool segment(ref StructureBuilder b)
    in (b.left() > 0)
    {
        ubyte[2] m = void;
        if (b.read(b.at, m).length < 2)
        {
            b.fieldFit(StructureRole.data, "data", 1);
            return false;
        }
        if (m[0] != 0xff || jpeg_in_scan(m[1]))
            return scan(b);
        if (m[1] == 0xff)
            return fill(b);

        string name = JPEG_MARKERS[m[1]];
        if (jpeg_standalone(m[1]))
        {
            b.field(StructureRole.magic, name, 2);
            if (m[1] != 0xd9)
                return true;
            endAt = b.at;
            return trailing(b);
        }

        long head = b.at;
        ulong length = b.peekAt(head + 2, 2);
        long total = length < 2 ? 4 : 2 + cast(long) length;
        bool whole = total <= b.left();
        long stop = head + (whole ? total : b.left());

        b.open(name, stop - head);
        b.field(StructureRole.magic, "marker", 2);
        b.scalarFit(StructureRole.length, "length", StructureType.u16);
        if (b.at < stop)
            payload(b, m[1], stop);
        b.close();
        return whole;
    }

    /// Payload of marker `m`, up to `stop`. Unsplit bytes are one span.
    void payload(ref StructureBuilder b, ubyte m, long stop)
    in (b.at < stop && stop <= b.size)
    {
        bool sof = m >= 0xc0 && m <= 0xcf && m != 0xc4 && m != 0xc8 && m != 0xcc;
        if (sof && stop - b.at >= 6)
        {
            ulong n = b.peekAt(b.at + 5, 1);
            b.scalar(StructureRole.scalar, "precision", StructureType.u8);
            b.scalar(StructureRole.scalar, "height", StructureType.u16);
            b.scalar(StructureRole.scalar, "width", StructureType.u16);
            b.scalar(StructureRole.count, "components", StructureType.u8);
            for (ulong i; i < n && stop - b.at >= 3; ++i)
            {
                b.open("component", 3);
                b.scalar(StructureRole.scalar, "id", StructureType.u8);
                b.scalar(StructureRole.flags, "sampling", StructureType.u8);
                b.scalar(StructureRole.scalar, "quantization table", StructureType.u8);
                b.close();
            }
        }
        else if (m == 0xda && stop - b.at >= 1)
        {
            ulong n = b.peek(1);
            b.scalar(StructureRole.count, "components", StructureType.u8);
            for (ulong i; i < n && stop - b.at >= 2; ++i)
            {
                b.open("component", 2);
                b.scalar(StructureRole.scalar, "id", StructureType.u8);
                b.scalar(StructureRole.flags, "tables", StructureType.u8);
                b.close();
            }
            if (stop - b.at >= 3)
            {
                b.scalar(StructureRole.scalar, "spectral start", StructureType.u8);
                b.scalar(StructureRole.scalar, "spectral end", StructureType.u8);
                b.scalar(StructureRole.flags, "approximation", StructureType.u8);
            }
        }
        else if (m == 0xdb)
        {
            // Tables: precision and id, then 64 values of 1 or 2 bytes.
            while (stop - b.at >= 1)
            {
                long size = 1 + ((b.peek(1) >> 4) ? 128 : 64);
                if (stop - b.at < size)
                    break;
                b.open("table", size);
                b.scalar(StructureRole.flags, "precision and id", StructureType.u8);
                b.field(StructureRole.data, "values", size - 1);
                b.close();
            }
        }
        else if (m == 0xc4)
        {
            // Tables: class and id, 16 code counts, then that many symbols.
            while (stop - b.at >= 17)
            {
                ubyte[16] counts = void;
                if (b.read(b.at + 1, counts).length < counts.length)
                    break;
                long symbols;
                foreach (ubyte c; counts)
                    symbols += c;
                if (stop - b.at < 17 + symbols)
                    break;
                b.open("table", 17 + symbols);
                b.scalar(StructureRole.flags, "class and id", StructureType.u8);
                b.field(StructureRole.count, "code counts", 16);
                if (symbols)
                    b.field(StructureRole.data, "symbols", symbols);
                b.close();
            }
        }
        else if (m == 0xdd && stop - b.at >= 2)
            b.scalar(StructureRole.scalar, "restart interval", StructureType.u16);
        else if (m == 0xfe)
            b.field(StructureRole.text, "comment", stop - b.at);
        else if (m >= 0xe0 && m <= 0xef)
            app(b, m, stop);

        if (b.at < stop)
            b.field(StructureRole.data, "data", stop - b.at);
    }

    /// APPn payload: a zero-terminated identifier if there is one, JFIF's
    /// fields after it.
    void app(ref StructureBuilder b, ubyte m, long stop)
    {
        ubyte[32] buf = void;
        long room = stop - b.at < buf.length ? stop - b.at : buf.length;
        ubyte[] got = b.read(b.at, buf[0 .. cast(size_t) room]);

        size_t n;
        while (n < got.length && got[n] >= 0x20 && got[n] < 0x7f)
            ++n;
        if (n == 0 || n >= got.length || got[n] != 0)
            return;

        bool jfif = m == 0xe0 && got[0 .. n] == cast(const(ubyte)[]) "JFIF";
        b.field(StructureRole.text, "identifier", n + 1);
        if (jfif && stop - b.at >= 9)
        {
            b.scalar(StructureRole.scalar, "version", StructureType.u16);
            b.scalar(StructureRole.flags, "units", StructureType.u8);
            b.scalar(StructureRole.scalar, "x density", StructureType.u16);
            b.scalar(StructureRole.scalar, "y density", StructureType.u16);
            b.scalar(StructureRole.scalar, "thumbnail width", StructureType.u8);
            b.scalar(StructureRole.scalar, "thumbnail height", StructureType.u8);
            if (b.at < stop)
                b.field(StructureRole.data, "thumbnail", stop - b.at);
        }
    }

    /// Fill bytes before a marker: all but the last 0xFF of a run.
    bool fill(ref StructureBuilder b)
    in (b.left() >= 2)
    {
        b.field(StructureRole.reserved, "fill", runEnd(b, b.at) - b.at - 1);
        return b.at < b.size;
    }

    /// End of a run of 0xFF bytes from `from`.
    long runEnd(ref StructureBuilder b, long from)
    {
        ubyte[JPEG_SCAN_STEP] buf = void;
        long at = from;
        for (;;)
        {
            ubyte[] got = b.scanRead(at, buf);
            if (got.length == 0)
                break;
            foreach (ubyte c; got)
            {
                if (c != 0xff)
                {
                    b.examined(at + 1);
                    return at;
                }
                ++at;
            }
        }
        b.examined(at);
        return at;
    }

    /// Entropy-coded data up to the next marker other than RSTn, or the end.
    bool scan(ref StructureBuilder b)
    in (b.left() > 0)
    {
        ubyte[JPEG_SCAN_STEP] buf = void;
        long at = b.at;
        long stop = b.size;
        bool prevFF; // last byte of the previous step was 0xFF
        search: for (;;)
        {
            ubyte[] got = b.scanRead(at, buf);
            if (got.length == 0)
                break;
            foreach (size_t i, ubyte c; got)
            {
                if (prevFF && jpeg_in_scan(c) == false)
                {
                    stop = at + cast(long) i - 1;
                    break search;
                }
                prevFF = c == 0xff;
            }
            at += got.length;
        }
        b.examined(stop < b.size ? stop + 2 : b.size); // the marker after it
        b.field(StructureRole.data, "scan data", stop - b.at);
        return b.at < b.size;
    }
}

version (unittest)
{
    private ubyte[] seg(ubyte m, const(ubyte)[] data)
    {
        size_t n = data.length + 2;
        return cast(ubyte[]) [ 0xff, m, n >> 8, n & 0xff ] ~ data;
    }

    // 0 SOI, 2 APP0 (4+14), 20 SOF0 (4+6+3), 33 SOS (4+1+2+3), 43 scan (6),
    // 49 EOI.
    private ubyte[] jpegFile()
    {
        ubyte[] doc = [ 0xff, 0xd8 ];
        doc ~= seg(0xe0, cast(ubyte[]) "JFIF\0".dup ~ cast(ubyte[]) [ 1, 2, 0, 0, 1, 0, 1, 0, 0 ]);
        doc ~= seg(0xc0, [ 8, 0, 1, 0, 1, 1, 1, 0x11, 0 ]);
        doc ~= seg(0xda, [ 1, 1, 0, 0, 63, 0 ]);
        doc ~= [ 0x12, 0xff, 0x00, 0xff, 0xd0, 0x34 ]; // stuffed zero, RST0
        doc ~= [ 0xff, 0xd9 ];
        return doc;
    }
}

unittest
{
    assert(jpeg_detect(jpegFile()));
    assert(jpeg_detect([ 0xff, 0xd8 ]) == false);
    assert(JPEG_MARKERS[0xc2] == "SOF2" && JPEG_MARKERS[0xef] == "APP15");
    assert(JPEG_MARKERS[0xc4] == "DHT" && JPEG_MARKERS[0x02] == "marker");
}

unittest
{
    ubyte[] doc = jpegFile();
    assert(doc.length == 51);

    StructureCache c = structure_test_bind(new JpegStructure(), doc);
    assert(structure_test_tiles(c, doc));

    StructureSpan s;
    assert(structure_at(c, 0, s) && s.name == "SOI");
    assert(structure_at(c, 6, s) && s.name == "identifier" && s.length == 5);
    assert(structure_at(c, 14, s) && s.name == "x density");
    assert(structure_ancestor(c, 14, 1, s) && s.name == "APP0" && s.length == 18);

    assert(structure_at(c, 27, s) && s.name == "width");
    assert(structure_at(c, 31, s) && s.name == "sampling");
    assert(structure_ancestor(c, 31, 1, s) && s.name == "component");
    assert(structure_ancestor(c, 31, 2, s) && s.name == "SOF0" && s.at == 20);

    assert(structure_at(c, 42, s) && s.name == "approximation");
    assert(structure_at(c, 43, s) && s.name == "scan data" && s.length == 6);
    assert(structure_at(c, 49, s) && s.name == "EOI");
}

/// Fill bytes, trailing data, edits past EOI and in the scan.
unittest
{
    ubyte[] doc = jpegFile();
    doc = doc[0 .. 49] ~ cast(ubyte[]) [ 0xff, 0xff ] ~ doc[49 .. $] ~ cast(ubyte[]) [ 0xff, 0xd8 ];

    StructureCache c = structure_test_bind(new JpegStructure(), doc);
    assert(structure_test_tiles(c, doc));
    StructureSpan s;
    assert(structure_at(c, 49, s) && s.name == "fill" && s.length == 2);
    assert(structure_at(c, 51, s) && s.name == "EOI");
    assert(structure_at(c, 53, s) && s.name == "trailing data" && s.length == 2);

    structure_invalidate(c, 54); // stays trailing, not a new SOI
    assert(structure_at(c, 54, s) && s.name == "trailing data" && s.at == 53);

    structure_invalidate(c, 45);
    assert(structure_at(c, 45, s) && s.name == "scan data" && s.at == 43);
    assert(structure_at(c, 53, s) && s.name == "trailing data");
}

/// Truncated segment and scan.
unittest
{
    ubyte[] doc = jpegFile()[0 .. 25];
    StructureCache c = structure_test_bind(new JpegStructure(), doc);
    StructureSpan s;
    assert(structure_ancestor(c, 24, 1, s) && s.name == "SOF0" && s.length == 5);
    assert(structure_test_tiles(c, doc));

    doc = jpegFile()[0 .. 46];
    c = structure_test_bind(new JpegStructure(), doc);
    assert(structure_at(c, 45, s) && s.name == "scan data" && s.length == 3);
}

/// Random corruption: every byte covered, edits reparse like a fresh parse.
unittest
{
    structure_test_fuzz(() => new JpegStructure(), jpegFile(), 4000);
}

/// Cuts at every length, and a bogus segment length.
unittest
{
    ubyte[] full = jpegFile();
    foreach (size_t n; 1 .. full.length)
    {
        ubyte[] doc = full[0 .. n];
        StructureCache c = structure_test_bind(new JpegStructure(), doc);
        assert(structure_test_tiles(c, doc));
    }

    ubyte[] doc = jpegFile();
    doc[35 .. 37] = [ 0, 1 ]; // SOS length
    StructureCache c = structure_test_bind(new JpegStructure(), doc);
    assert(structure_test_tiles(c, doc));
    StructureSpan s;
    assert(structure_ancestor(c, 35, 1, s) && s.name == "SOS" && s.length == 4);
    assert(structure_at(c, 37, s) && s.name == "scan data");
}
