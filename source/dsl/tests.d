/// Structure script runner tests, over the example scripts in assets/structures.
/// Authors: dd86k <dd@dax.moe>
module dsl.tests;

version (unittest):

import std.algorithm : canFind;
import std.bitmanip : nativeToBigEndian, nativeToLittleEndian;

import dsl.ast : Script, Stmt;
import dsl.parser : dsl_compile;
import dsl.run : Detection, dsl_probe, ScriptStructure;
import structure;

/// Compiled example script `file` from assets/structures.
Script example(string file)()
{
    return dsl_compile(import(file), file);
}

/// Parse `doc` whole with `s`.
StructureCache run(Script s, ubyte[] doc)
{
    return structure_test_bind(new ScriptStructure(s), doc);
}

/// Whether `s` is detected on `doc`.
bool detects(Script s, ubyte[] doc)
{
    return dsl_probe(s, structure_reader_for(doc), doc.length).matches;
}

/// Big-endian u32.
private ubyte[] be32(uint v)
{
    return nativeToBigEndian(v).dup;
}

/// Little-endian u16.
private ubyte[] le16(uint v)
{
    return nativeToLittleEndian(cast(ushort) v).dup;
}

/// Little-endian u32.
private ubyte[] le32(uint v)
{
    return nativeToLittleEndian(v).dup;
}

/// PNG chunk of `type` holding `data`, CRC zeroed.
private ubyte[] pngChunk(string type, const(ubyte)[] data)
{
    return be32(cast(uint) data.length) ~ cast(const(ubyte)[]) type ~ data ~ cast(const(ubyte)[]) [ 0, 0, 0, 0 ];
}

/// Signature, IHDR, one IDAT, IEND.
ubyte[] pngFile()
{
    ubyte[] doc = [ 0x89, 'P', 'N', 'G', 0x0d, 0x0a, 0x1a, 0x0a ];
    doc ~= pngChunk("IHDR", be32(1) ~ be32(1) ~ cast(ubyte[]) [ 8, 2, 0, 0, 0 ]);
    doc ~= pngChunk("IDAT", [ 1, 2, 3, 4 ]);
    doc ~= pngChunk("IEND", null);
    return doc;
}

/// RIFF chunk `id` holding `data`, padded to even.
private ubyte[] riffChunk(string id, const(ubyte)[] data)
{
    ubyte[] c = cast(ubyte[]) id.dup ~ le32(cast(uint) data.length) ~ data;
    if (data.length & 1)
        c ~= 0;
    return c;
}

/// WAV: fmt, odd-sized data, LIST INFO with one odd string.
ubyte[] wavFile()
{
    ubyte[] fmt = le16(1) ~ le16(1) ~ le32(8000) ~ le32(8000) ~ le16(1) ~ le16(8);
    ubyte[] info = cast(ubyte[]) "INFO".dup ~ riffChunk("INAM", cast(const(ubyte)[]) "abc");
    ubyte[] body = cast(ubyte[]) "WAVE".dup ~ riffChunk("fmt ", fmt) ~
        riffChunk("data", [ 1, 2, 3, 4, 5 ]) ~ riffChunk("LIST", info);
    return riffChunk("RIFF", body);
}

/// BMP, 2x2 at 8 bits with a 4-color palette.
ubyte[] bmpFile()
{
    uint pixels = 14 + 40 + 16;
    ubyte[] doc = cast(ubyte[]) "BM".dup ~ le32(pixels + 8) ~ le16(0) ~ le16(0) ~ le32(pixels);
    doc ~= le32(40) ~ le32(2) ~ le32(2) ~ le16(1) ~ le16(8) ~ le32(0) ~ le32(8) ~
        le32(2835) ~ le32(2835) ~ le32(4) ~ le32(0);
    doc ~= new ubyte[16]; // palette
    doc ~= [ 0, 1, 0, 0, 2, 3, 0, 0 ];
    return doc;
}

/// ZIP: a stored entry, one with a data descriptor and no size, the central
/// directory for both, the ZIP64 end record and locator, the end record.
ubyte[] zipFile()
{
    ubyte[] local(string name, const(ubyte)[] data, bool descriptor)
    {
        ubyte[] h = le32(0x04034b50) ~ le16(20) ~ le16(descriptor ? 8 : 0) ~ le16(0) ~
            le16(0) ~ le16(0) ~ le32(0) ~ le32(descriptor ? 0 : cast(uint) data.length) ~
            le32(descriptor ? 0 : cast(uint) data.length) ~ le16(cast(uint) name.length) ~ le16(0);
        h ~= cast(const(ubyte)[]) name ~ data;
        if (descriptor)
            h ~= le32(0x08074b50) ~ le32(0) ~ le32(cast(uint) data.length) ~ le32(cast(uint) data.length);
        return h;
    }
    ubyte[] central(string name, uint offset)
    {
        return le32(0x02014b50) ~ le16(20) ~ le16(20) ~ le16(0) ~ le16(0) ~ le16(0) ~ le16(0) ~
            le32(0) ~ le32(3) ~ le32(3) ~ le16(cast(uint) name.length) ~ le16(0) ~ le16(0) ~
            le16(0) ~ le16(0) ~ le32(0) ~ le32(offset) ~ cast(const(ubyte)[]) name;
    }

    ubyte[] doc = local("a.txt", [ 'a', 'b', 'c' ], false);
    uint second = cast(uint) doc.length;
    doc ~= local("b.txt", [ 'x', 'y', 'z' ], true);
    uint dir = cast(uint) doc.length;
    doc ~= central("a.txt", 0) ~ central("b.txt", second);
    uint size = cast(uint) doc.length - dir;
    uint end64 = cast(uint) doc.length;
    doc ~= le32(0x06064b50) ~ le32(44) ~ le32(0) ~ le16(45) ~ le16(45) ~ le32(0) ~ le32(0) ~
        le32(2) ~ le32(0) ~ le32(2) ~ le32(0) ~ le32(size) ~ le32(0) ~ le32(dir) ~ le32(0);
    doc ~= le32(0x07064b50) ~ le32(0) ~ le32(end64) ~ le32(0) ~ le32(1);
    doc ~= le32(0x06054b50) ~ le16(0) ~ le16(0) ~ le16(2) ~ le16(2) ~ le32(size) ~ le32(dir) ~ le16(0);
    return doc;
}

/// GIF89a: 2-entry global table, graphic control, comment, application,
/// one image with a sub-block, trailer, trailing byte.
ubyte[] gifFile()
{
    ubyte[] doc = cast(ubyte[]) "GIF89a".dup;
    doc ~= [ 1, 0, 1, 0, 0x80, 0, 0 ];
    doc ~= [ 0, 0, 0, 255, 255, 255 ];
    doc ~= [ 0x21, 0xf9, 4, 0, 10, 0, 0, 0 ];
    doc ~= [ 0x21, 0xfe, 2, 'h', 'i', 0 ];
    doc ~= cast(ubyte[]) [ 0x21, 0xff, 11 ] ~ cast(ubyte[]) "NETSCAPE2.0" ~ cast(ubyte[]) [ 3, 1, 0, 0, 0 ];
    doc ~= [ 0x2c, 0, 0, 0, 0, 1, 0, 1, 0, 0 ];
    doc ~= [ 2, 2, 0x4c, 0x01, 0 ];
    doc ~= [ 0x3b, 0x99 ];
    return doc;
}

/// JPEG segment `m` holding `data`.
private ubyte[] jpegSegment(ubyte m, const(ubyte)[] data)
{
    size_t n = data.length + 2;
    return cast(ubyte[]) [ 0xff, m, cast(ubyte)(n >> 8), cast(ubyte) n ] ~ data;
}

/// SOI, APP0 JFIF, DQT, DHT with two tables, DRI, COM, SOF0, SOS, scan data
/// with a stuffed zero and RST0, fill, EOI, a trailing byte.
ubyte[] jpegFile()
{
    ubyte[] doc = [ 0xff, 0xd8 ];
    doc ~= jpegSegment(0xe0, cast(ubyte[]) "JFIF\0".dup ~ cast(ubyte[]) [ 1, 2, 0, 0, 1, 0, 1, 0, 0 ]);
    ubyte[] table = new ubyte[65];
    doc ~= jpegSegment(0xdb, table);
    ubyte[] dht = [ 0x00, 1, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 7, 8, 9 ];
    doc ~= jpegSegment(0xc4, dht ~ cast(ubyte[]) [ 0x10, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 5 ]);
    doc ~= jpegSegment(0xdd, [ 0, 4 ]);
    doc ~= jpegSegment(0xfe, cast(ubyte[]) "hi".dup);
    doc ~= jpegSegment(0xc0, [ 8, 0, 1, 0, 1, 1, 1, 0x11, 0 ]);
    doc ~= jpegSegment(0xda, [ 1, 1, 0, 0, 63, 0 ]);
    doc ~= [ 0x12, 0xff, 0x00, 0xff, 0xd0, 0x34 ];
    doc ~= [ 0xff, 0xff, 0xff, 0xd9, 0x42 ];
    return doc;
}

/// ELF: ident, header, two segments, a stray byte, .a, .names, four sections, .b
/// and a byte past it. 64-bit if `wide`, big-endian if `big`. With `swapped`, the
/// segments follow the sections. With `extended`, the first section has the
/// count and the index of .names.
ubyte[] elfFile(bool wide, bool big, bool swapped = false, bool extended = false)
{
    ubyte[] num(ulong v, size_t width)
    {
        return big ? nativeToBigEndian(v)[8 - width .. 8].dup : nativeToLittleEndian(v)[0 .. width].dup;
    }
    ubyte[] half(uint v) { return num(v, 2); }
    ubyte[] word(uint v) { return num(v, 4); }
    ubyte[] addr(ulong v) { return num(v, wide ? 8 : 4); }

    uint header = wide ? 64 : 52;
    uint segment = wide ? 56 : 32;
    uint section = wide ? 64 : 40;
    uint body = swapped ? header : header + 2 * segment;
    ubyte[] names = cast(ubyte[]) "\0.a\0.names\0.b\0".dup;
    uint sections = body + 1 + 2 + cast(uint) names.length;
    uint after = sections + 4 * section;
    uint segments = swapped ? after : header;
    if (swapped)
        after += 2 * segment;

    ubyte[] doc = [ 0x7f, 'E', 'L', 'F', wide ? 2 : 1, big ? 2 : 1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0 ];
    doc ~= half(2) ~ half(big ? 21 : 62) ~ word(1) ~ addr(0x401000) ~ addr(segments) ~ addr(sections) ~
        word(0) ~ half(header) ~ half(segment) ~ half(2) ~ half(section) ~ half(extended ? 0 : 4) ~
        half(extended ? 0xffff : 2);

    ubyte[] table;
    foreach (uint type; [ 1, 0x6474e551 ])
        table ~= word(type) ~ (wide ? word(5) : null) ~ addr(0) ~ addr(0x400000) ~ addr(0x400000) ~
            addr(5) ~ addr(5) ~ (wide ? null : word(5)) ~ addr(4096);
    ubyte[] rest = cast(ubyte[]) [ 0xee, 1, 2 ] ~ names;
    /// Section table entry.
    void entry(uint name, uint type, uint offset, uint size, uint link)
    {
        rest ~= word(name) ~ word(type) ~ addr(0) ~ addr(0) ~ addr(offset) ~ addr(size) ~ word(link) ~
            word(0) ~ addr(1) ~ addr(0);
    }
    entry(0, 0, 0, extended ? 4 : 0, extended ? 2 : 0);
    entry(1, 1, body + 1, 2, 0);
    entry(4, 3, body + 3, cast(uint) names.length, 0);
    entry(11, 7, after, 1, 0);
    return doc ~ (swapped ? rest ~ table : table ~ rest) ~ cast(ubyte[]) [ 0xaa, 0xbb ];
}

/// PE: DOS header, 8-byte stub, one section and a certificate. The section has
/// one import library, by name and ordinal, one export, and a resource named MÜI
/// before one of icons. 64-bit if `wide`.
/// With `tableFirst`, the import addresses lead the section like MSVC's.
ubyte[] peFile(bool wide, bool tableFirst)
{
    enum uint RAW = 0x200, VA = 0x1000;
    ubyte[] addr(ulong v) { return nativeToLittleEndian(v)[0 .. wide ? 8 : 4].dup; }

    uint width = wide ? 8 : 4;
    ubyte[] sec;
    uint names = 160; // "K.dll", hint and "Exit", "x.dll", "add"
    ubyte[] thunks = addr(VA + names + 6) ~ addr((wide ? 1UL << 63 : 1UL << 31) | 5) ~ addr(0);
    uint table = tableFirst ? 0 : 40 + 3 * width;
    uint imports = tableFirst ? 3 * width : 0;
    uint lookups = imports + 40;
    ubyte[] libraries = le32(VA + lookups) ~ le32(0) ~ le32(0) ~ le32(VA + names) ~ le32(VA + table) ~ new ubyte[20];
    sec = tableFirst ? thunks ~ libraries ~ thunks : libraries ~ thunks ~ thunks;
    uint exports = cast(uint) sec.length;
    uint tables = exports + 40;
    sec ~= le32(0) ~ le32(0) ~ le32(0) ~ le32(VA + names + 13) ~ le32(1) ~ le32(1) ~ le32(1) ~
        le32(VA + tables) ~ le32(VA + tables + 4) ~ le32(VA + tables + 8);
    sec ~= le32(VA) ~ le32(VA + names + 19) ~ le16(0);
    sec.length = names;
    sec ~= cast(ubyte[]) "K.dll\0\1\0Exit\0x.dll\0add\0".dup;
    enum uint RESOURCES = 184;
    sec.length = RESOURCES;
    sec ~= new ubyte[12] ~ le16(1) ~ le16(1) ~ le32(0x8000_0020) ~ le32(0) ~ le32(3) ~ le32(0) ~
        le16(3) ~ le16('M') ~ le16('Ü') ~ le16('I');
    sec.length = 0x100;

    ubyte[] opt = le16(wide ? 0x20b : 0x10b) ~ new ubyte[wide ? 22 : 26] ~ addr(0x400000);
    opt.length = wide ? 108 : 92;
    opt ~= le32(16);
    ubyte[] dirs = le32(VA + exports) ~ le32(50) ~ le32(VA + imports) ~ le32(40) ~
        le32(VA + RESOURCES) ~ le32(40);
    dirs.length = 4 * 8;
    dirs ~= le32(RAW + 0x100) ~ le32(16);
    dirs.length = 12 * 8;
    dirs ~= le32(VA + table) ~ le32(3 * width);
    dirs.length = 16 * 8;
    opt ~= dirs;

    ubyte[] doc = cast(ubyte[]) "MZ".dup;
    doc.length = 60;
    doc ~= le32(72) ~ new ubyte[8];
    doc ~= cast(ubyte[]) "PE\0\0".dup ~ le16(wide ? 0x8664 : 0x14c) ~ le16(1) ~ new ubyte[12] ~
        le16(cast(uint) opt.length) ~ le16(0) ~ opt;
    doc ~= cast(ubyte[]) ".rdata\0\0".dup ~ le32(0x100) ~ le32(VA) ~ le32(0x100) ~ le32(RAW) ~ new ubyte[16];
    assert(doc.length <= RAW && sec.length == 0x100);
    doc.length = RAW;
    return doc ~ sec ~ le32(13) ~ le16(0x200) ~ le16(2) ~ cast(ubyte[]) [ 1, 2, 3, 4, 5, 0, 0, 0, 0xaa ];
}

// Detection.
unittest
{
    assert(detects(example!"png.vds", pngFile()));
    assert(detects(example!"png.vds", pngFile()[0 .. 7]) == false);
    assert(detects(example!"riff.vds", wavFile()));
    assert(detects(example!"bmp.vds", bmpFile()));
    assert(detects(example!"zip.vds", zipFile()));
    assert(detects(example!"zip.vds", bmpFile()) == false);
    assert(detects(example!"gif.vds", gifFile()));
    assert(detects(example!"elf.vds", elfFile(true, false)));
    assert(detects(example!"pe.vds", peFile(true, false)));
    assert(detects(example!"jpeg.vds", jpegFile()));
    assert(detects(example!"jpeg.vds", gifFile()) == false);
}

// RIFF: nesting, names joined with ~, padding, the WAV fmt fields.
unittest
{
    ubyte[] doc = wavFile();
    StructureCache c = run(example!"riff.vds", doc);
    assert(structure_test_tiles(c, doc));

    StructureSpan s;
    assert(structure_level(c, 0, 0, s) && s.name == "RIFF WAVE" && s.length == doc.length);
    assert(structure_at(c, 8, s) && s.name == "form");
    assert(structure_level(c, 12, 1, s) && s.name == "fmt ");
    assert(structure_at(c, 20, s) && s.name == "format" && s.value == "pcm");
    assert(structure_at(c, 24, s) && s.name == "sample rate" && s.length == 4);
    // data chunk: 8 header bytes + 5 + pad
    long data = 12 + 8 + 16;
    assert(structure_level(c, data, 1, s) && s.name == "data" && s.length == 14);
    assert(structure_at(c, data + 13, s) && s.name == "pad" && s.role == StructureRole.reserved);
    assert(structure_level(c, data + 14 + 12, 2, s) && s.name == "INAM");
}

// BMP: enum field, within() from a peek, value checks, the palette gap.
unittest
{
    ubyte[] doc = bmpFile();
    StructureCache c = run(example!"bmp.vds", doc);
    assert(structure_test_tiles(c, doc));

    StructureSpan s;
    assert(structure_at(c, 30, s) && s.name == "compression" && s.role == StructureRole.flags &&
        s.type == StructureType.u32 && s.order == StructureOrder.little && s.value == "rgb");
    assert(structure_at(c, 28, s) && s.name == "bit depth" && s.value is null);
    assert(structure_level(c, 14, 0, s) && s.name == "info" && s.length == 40);
    assert(structure_at(c, 54, s) && s.name == "palette" && s.length == 16);
    assert(structure_at(c, 70, s) && s.name == "pixels" && s.length == 8);

    // A number no member names.
    doc[30] = 7;
    c = run(example!"bmp.vds", doc);
    assert(structure_at(c, 30, s) && s.name == "compression" && s.value == "7?");
    doc[30] = 0;

    // Bad bit depth: the check fails inside within(), the rest of the header
    // is unparsed and the file goes on.
    doc[28] = 3;
    c = run(example!"bmp.vds", doc);
    assert(structure_test_tiles(c, doc));
    assert(structure_at(c, 28, s) && s.name == "bit depth");
    assert(structure_at(c, 30, s) && s.name == "unparsed" && s.length == 24);
    assert(structure_at(c, 54, s) && s.name == "palette");

    // Bad signature: the check fails at the top, the rest is trailing data.
    doc = bmpFile();
    doc[1] = 'X';
    c = run(example!"bmp.vds", doc);
    assert(structure_test_tiles(c, doc));
    assert(structure_at(c, 2, s) && s.name == "trailing data");
}

// ZIP: switch on peek, enum, find() for a descriptor.
unittest
{
    ubyte[] doc = zipFile();
    StructureCache c = run(example!"zip.vds", doc);
    assert(structure_test_tiles(c, doc));

    StructureSpan s;
    assert(structure_level(c, 0, 0, s) && s.name == "local: a.txt"); // no Record container
    assert(structure_at(c, 8, s) && s.name == "compression" && s.role == StructureRole.flags);
    long second = 30 + 5 + 3;
    assert(structure_level(c, second, 0, s) && s.name == "local: b.txt" && s.length == 30 + 5 + 3 + 16);
    assert(structure_at(c, second + 35, s) && s.name == "data" && s.length == 3);
    assert(structure_level(c, second + 38, 1, s) && s.name == "descriptor");
    assert(structure_at(c, second + 38, s) && s.name == "signature");
    assert(structure_level(c, second + 54, 0, s) && s.name == "central: a.txt");
    assert(structure_level(c, doc.length - 1, 0, s) && s.name == "end");
    assert(structure_level(c, doc.length - 22 - 1, 0, s) && s.name == "zip64 locator" && s.length == 20);
    assert(structure_level(c, doc.length - 22 - 20 - 1, 0, s) && s.name == "zip64 end" && s.length == 56);

    // An unknown PK record doesn't end the parse.
    doc = cast(ubyte[]) "PK\x01\x01??".dup ~ doc;
    c = run(example!"zip.vds", doc);
    assert(structure_at(c, 0, s) && s.name == "unknown" && s.length == 6);
    assert(structure_level(c, 6, 0, s) && s.name == "local: a.txt");
}

// GIF: enum label, sub-block chains, color tables from flags.
unittest
{
    ubyte[] doc = gifFile();
    StructureCache c = run(example!"gif.vds", doc);
    assert(structure_test_tiles(c, doc));

    StructureSpan s;
    assert(structure_level(c, 6, 0, s) && s.name == "screen descriptor" && s.length == 7);
    assert(structure_at(c, 13, s) && s.name == "global color table" && s.length == 6);
    assert(structure_level(c, 19, 0, s) && s.name == "graphic control" && s.length == 8);
    assert(structure_at(c, 20, s) && s.name == "label" && s.value == "graphic_control");
    assert(structure_at(c, 30, s) && s.name == "text" && s.role == StructureRole.text);
    assert(structure_level(c, 33, 0, s) && s.name == "application" && s.length == 19);
    assert(structure_at(c, 51, s) && s.name == "terminator");
    assert(structure_level(c, 52, 0, s) && s.name == "image" && s.length == 15);
    assert(structure_at(c, 67, s) && s.name == "trailer" && s.depth == 0);
    assert(structure_at(c, 68, s) && s.name == "trailing data");
}

// JPEG: find() over several patterns, .sum, fill runs, enum marker names.
unittest
{
    ubyte[] doc = jpegFile();
    StructureCache c = run(example!"jpeg.vds", doc);
    assert(structure_test_tiles(c, doc));

    StructureSpan s;
    assert(structure_level(c, 2, 0, s) && s.name == "APP0" && s.length == 18);
    assert(structure_at(c, 2, s) && s.name == "marker" && s.value == "APP0");
    assert(structure_at(c, 6, s) && s.name == "identifier" && s.length == 5);
    assert(structure_level(c, 93, 1, s) && s.name == "table" && s.length == 20);
    assert(structure_at(c, 110, s) && s.name == "symbols" && s.length == 3);
    assert(structure_level(c, 113, 1, s) && s.name == "table" && s.length == 18);
    assert(structure_level(c, 143, 0, s) && s.name == "SOF0");
    // Stuffed zero and RST0 stay in the scan data, the fill keeps the last FF.
    assert(structure_at(c, 166, s) && s.name == "scan data" && s.length == 6);
    assert(structure_at(c, 172, s) && s.name == "fill" && s.length == 2);
    assert(structure_at(c, 174, s) && s.name == "EOI");
    assert(structure_at(c, 176, s) && s.name == "trailing data");
}

// ELF: word size and byte order from the ident, both table orders,
// sections named from the file.
unittest
{
    Script elf = example!"elf.vds";
    StructureSpan s;
    foreach (bool wide; [ false, true ])
        foreach (bool big; [ false, true ])
            foreach (bool swapped; [ false, true ])
                foreach (bool extended; [ false, true ])
                {
                    ubyte[] doc = elfFile(wide, big, swapped, extended);
                    StructureCache c = run(elf, doc);
                    assert(structure_test_tiles(c, doc));

                    StructureOrder order = big ? StructureOrder.big : StructureOrder.little;
                    long table = wide ? 64 : 52;
                    long segment = wide ? 56 : 32;
                    long section = wide ? 64 : 40;
                    assert(structure_at(c, 18, s) && s.name == "machine" && s.order == order &&
                        s.value == (big ? "ppc64" : "x86_64"));
                    assert(structure_level(c, 16, 0, s) && s.name == "header" && s.length == table - 16);

                    long body = swapped ? table : table + segment * 2;
                    assert(structure_at(c, body, s) && s.name == "gap" && s.length == 1);
                    assert(structure_level(c, body + 1, 0, s) && s.name == ".a" && s.length == 2);
                    assert(structure_level(c, body + 3, 0, s) && s.name == ".names" && s.length == 14);
                    assert(structure_at(c, body + 3, s) && s.name == "text");
                    long sections = body + 17;
                    assert(structure_level(c, sections, 0, s) && s.name == "null" && s.length == section);
                    assert(structure_level(c, sections + section * 2, 0, s) && s.name == ".names");
                    long segments = swapped ? sections + section * 4 : table;
                    assert(structure_level(c, segments, 0, s) && s.name == "load" && s.length == segment);
                    assert(structure_level(c, segments + segment, 0, s) && s.name == "gnu_stack");
                    assert(structure_at(c, segments + (wide ? 4 : 24), s) && s.name == "flags" &&
                        s.value == "read | execute");
                    assert(structure_level(c, doc.length - 2, 0, s) && s.name == ".b" && s.length == 1);
                    assert(structure_at(c, doc.length - 1, s) && s.name == "trailing data" && s.length == 1);
                }

    // Without a name table, sections go by their type.
    ubyte[] doc = elfFile(true, false);
    doc[62] = 0;
    StructureCache c = run(elf, doc);
    assert(structure_level(c, 64 + 56 * 2 + 1, 0, s) && s.name == "progbits");
    // Cut before the section table.
    doc = elfFile(true, false)[0 .. 64 + 56 * 2 + 10];
    c = run(elf, doc);
    assert(structure_test_tiles(c, doc));
    assert(structure_level(c, 64, 0, s) && s.name == "load");
    assert(structure_at(c, doc.length - 1, s) && s.name == "trailing data" && s.length == 10);
}

// Struct parameters: numbers, records, arrays, orders, in within(), through
// other structs and over arrays, and an ELF symbol named from its table.
unittest
{
    enum string H = "structure \"T\" : le;\n";
    Script s = dsl_compile(H ~ q{
        struct Info { u8 size; u8[2] codes; u16[2] bases; }
        inline struct Inner(info, i) { u8 v == info.bases[i] + info.codes[i]; }
        struct Item(info, sizes, o) within(info.size + sizes[index()]) {
            order = o;
            name = "item " ~ info.codes[index()];
            u16 n;
            Inner(info, index()) inner;
        }
        Info info;
        u8[2] sizes;
        Item(info, sizes, be)[2] items;
        struct Sum(total) { u8 a == total; }
        struct Box(n) { Sum(n + here())[2] sums; }
        Box(0) box;
    });
    ubyte[] doc = [ 3, 5, 6, 1, 0, 2, 0, 0, 1, 0, 9, 6, 0, 9, 8, 0x55, 16, 16 ];
    ScriptStructure r = new ScriptStructure(s);
    StructureCache c = structure_test_bind(r, doc);
    assert(structure_test_tiles(c, doc));
    StructureSpan sp;
    uint line, col;
    assert(r.fault(line, col) is null, r.fault(line, col));
    assert(structure_level(c, 9, 0, sp) && sp.name == "item 5" && sp.length == 3);
    assert(structure_at(c, 9, sp) && sp.name == "n" && sp.order == StructureOrder.big);
    assert(structure_level(c, 12, 0, sp) && sp.name == "item 6" && sp.length == 4);
    assert(structure_at(c, 15, sp) && sp.name == "unparsed");
    assert(structure_level(c, 17, 1, sp) && sp.name == "sums" && sp.at == 17); // once per array
    structure_test_fuzz(() => new ScriptStructure(s), doc, 3000);

    /// Compile error of `body`, or null.
    string error(string body)
    {
        import std.exception : collectException;
        import dsl.lexer : ScriptError;

        ScriptError e = collectException!ScriptError(dsl_compile(H ~ body));
        return e ? e.msg : null;
    }
    assert(error("struct S(a, b) { u8 x; } S(1) s;") == "S takes (a, b), 1 given");
    assert(error("struct S(a) { u8 x; } S s;") == "S takes (a), 0 given");
    assert(error("struct S { u8 x; } S(1) s;") == "S takes no values");
    assert(error("u8(1) s;") == "only structs take values, not u8");
    assert(error("struct S(a) { u8 a; } S(1) s;") == "'a' is a parameter of S already");
    assert(error("struct S(a, a) { u8 x; }") == "second parameter 'a'");
    assert(error("struct S(le) { u8 x; }") == "'le' is reserved, pick another name");
    assert(error("struct S(a) { u8 x; } S(nope) s;") == "unknown name 'nope'");
    assert(error("struct S() { u8 x; }") !is null);

    // A symbol table of one after the section names, linked to them.
    foreach (bool big; [ false, true ])
    {
        ubyte[] num(uint v, size_t n)
        {
            return big ? nativeToBigEndian(v)[4 - n .. 4].dup : nativeToLittleEndian(v)[0 .. n].dup;
        }
        doc = elfFile(false, big);
        size_t entry = 52 + 64 + 17 + 3 * 40; // .b, one byte near the end
        doc = doc[0 .. $ - 2] ~ num(4, 4) ~ new ubyte[12];
        doc[entry + 4 .. entry + 8] = num(2, 4);
        doc[entry + 20 .. entry + 24] = num(16, 4);
        doc[entry + 24 .. entry + 28] = num(2, 4);
        c = run(example!"elf.vds", doc);
        assert(structure_test_tiles(c, doc));
        assert(structure_level(c, doc.length - 16, 0, sp) && sp.name == ".b");
        assert(structure_level(c, doc.length - 16, 1, sp) && sp.name == ".names" && sp.length == 16);
        structure_test_fuzz(() => new ScriptStructure(example!"elf.vds"), doc, 1000);
    }
}

// Flags: declared order, combinations, zero, leftover bits, text and masks.
unittest
{
    Script s = dsl_compile("structure \"T\" : le;\n" ~ q{
        flags Perm : u8 { rw = 6, execute = 1, write = 2, read = 4 }
        flags Wide : u64 { none = 0, top = 0x8000_0000_0000_0000 }
        struct Row {
            Perm flags;
            name = "p: " ~ flags;
            if (flags & Perm.execute)
                u8 extra;
        }
        Perm[6] list;
        Row[2] rows;
        Wide[2] wide;
        Row named at(6);
        u8 end == Perm(5);
    });
    ubyte[] doc = [ 0, 7, 4, 3, 0x86, 0x18, 5, 9, 2, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0x80, 5 ];
    StructureCache c = run(s, doc);
    assert(structure_test_tiles(c, doc));
    StructureSpan sp;
    foreach (size_t i, string text; [ "0", "rw | execute", "read", "execute | write", "rw | 0x80", "0x18" ])
        assert(structure_at(c, i, sp) && sp.value == text, sp.value);
    assert(structure_level(c, 6, 0, sp) && sp.name == "p: execute | read" && sp.length == 2);
    assert(structure_level(c, 8, 0, sp) && sp.name == "p: write" && sp.length == 1);
    assert(structure_at(c, 9, sp) && sp.value == "none");
    assert(structure_at(c, 17, sp) && sp.value == "top | 0x1", sp.value);
    assert(structure_at(c, 25, sp) && sp.name == "end");
}

// at() reads values without spans or moving the cursor, before and after it.
// A field's own width for its enum or flags, alone, in arrays, after a case.
unittest
{
    Script s = dsl_compile("structure \"T\" : le;\n" ~ q{
        enum Kind { raw = 1, text }
        flags Perm : u32 { read = 4, write = 2 }
        be Kind : u16 kind == Kind.text;
        Perm : u8[2] perms;
        switch (kind) {
        case Kind.raw: u8 a;
        case Kind.text: Perm : u64 flags;
        }
        Kind : i8[] kinds until (last() == Kind.raw);
        Perm rest;
    });
    ubyte[] doc = [ 0, 2, 4, 6, 2, 0, 0, 0, 1, 0, 0, 0, 0xff, 1, 4, 0, 0, 0 ];
    StructureCache c = run(s, doc);
    assert(structure_test_tiles(c, doc));
    StructureSpan sp;
    assert(structure_at(c, 0, sp) && sp.length == 2 && sp.value == "text");
    assert(structure_at(c, 3, sp) && sp.at == 3 && sp.length == 1 && sp.value == "read | write");
    assert(structure_at(c, 4, sp) && sp.length == 8 && sp.value == "write | 0x100000000", sp.value);
    assert(structure_at(c, 12, sp) && sp.length == 1 && sp.value == "-1?");
    assert(structure_at(c, 14, sp) && sp.length == 4 && sp.value == "read");
}

// Indexing, index(), counted elements that read nothing, enum names.
unittest
{
    enum string H = "structure \"T\" : le;\n";
    Script s = dsl_compile(H ~ q{
        enum Kind : u8 { raw = 1, text }
        struct Entry { Kind kind; u8 offset; u8 size; }
        struct Body {
            Entry e at(table_offset + index() * 3);
            char[find(`x:00`)] label at(1 + index() * 2);
            name = label ~ " " ~ e.kind;
            u8[e.size] data;
        }
        inline struct Slot {
            if (table[index()].size != 0) {
                u8[table[index()].offset - here()] gap;
                Body body;
            }
        }
        struct Late { u8 v == labels[index() * 2] - '`' + first.offset - first.offset; }

        u8 table_offset;
        Entry first at(table_offset);
        Entry[3] table at(table_offset);
        u16[] pairs within(4) at(1);
        char[7] labels;
        Slot[3] slots;
        u8[table_offset - here()] rest;
        Entry[table.length] entries;
        u8 sum == pairs.sum - pairs[0] - pairs[1];
        Late[2] late;
        u8[] end at(here());
    });
    ubyte[] doc = [ 13, 'a', 0, 'b', 0, 'c', 0, 'x', 9, 7, 7, 8, 9, 1, 9, 2, 1, 0, 0, 2, 11, 1, 0, 1, 2 ];
    StructureCache c = run(s, doc);
    assert(structure_test_tiles(c, doc));
    StructureSpan sp;
    assert(structure_at(c, 1, sp) && sp.name == "labels" && sp.at == 1);
    assert(structure_at(c, 8, sp) && sp.name == "gap" && sp.length == 1);
    assert(structure_level(c, 9, 0, sp) && sp.name == "a raw" && sp.length == 2);
    // The second reads nothing and doesn't end the array.
    assert(structure_level(c, 11, 0, sp) && sp.name == "c text" && sp.length == 1);
    assert(structure_level(c, 13, 0, sp) && sp.name == "entries" && sp.length == 3);
    assert(structure_level(c, 23, 0, sp) && sp.name == "late");
    structure_test_fuzz(() => new ScriptStructure(s), doc, 3000);

    /// First fault running `body` on eight bytes, or null.
    string fault(string body)
    {
        ScriptStructure r = new ScriptStructure(dsl_compile(H ~ body));
        structure_test_bind(r, [ 1, 2, 3, 4, 5, 6, 7, 8 ]);
        uint line, col;
        return r.fault(line, col);
    }
    assert(fault("u8[2] a at(6); u8 b == a[1] - 7; u8 c == \"\\x02\"[0];") is null);
    assert(fault("u16[2] a at(4); u8 b == a[2];") == "index 2 is outside an array of 2");
    assert(fault("u8[2] a at(4); u8 b == a[0 - 1];") == "index -1 is outside an array of 2");
    assert(fault("u8 a at(0 - 1);") == "negative offset -1");
    assert(fault("struct S { u8 a == index(); } S s;") == "index() outside an array element");
    assert(fault("u8 a at(100); u8 b;") is null); // cut
    assert(fault("u8[] a at(100); char[find(`x:00`)] b at(100); u8 c == a.length + b.length + 1;") is null);
    assert(fault("u16[] a until (index() == 1); u8 b == a.length + 3;") is null);

    // Enum(value) names a number, and compares like one.
    s = dsl_compile(H ~ q{
        struct Row { name = Kind(index() + 1); u8 v == Kind(v); }
        Row[3] rows;
        u8 last == Kind("\x02"[0]) + 0;
        enum Kind : u8 { raw = 1, text }
    });
    c = run(s, [ 7, 8, 9, 2 ]);
    assert(structure_level(c, 0, 0, sp) && sp.name == "raw");
    assert(structure_level(c, 1, 0, sp) && sp.name == "text");
    assert(structure_level(c, 2, 0, sp) && sp.name == "3?");
    assert(structure_at(c, 3, sp) && sp.name == "last");

    /// Compile error of `body`.
    string refused(string body)
    {
        import std.exception : collectException;

        Exception e = collectException(dsl_compile(H ~ "enum Kind { raw }\n" ~ body));
        return e is null ? null : e.msg;
    }
    assert(refused("u8 a == Kind(1);") is null);
    assert(refused("u8 a == Kind(\"x\");").canFind("Kind(...) takes a number, not bytes"));
    foreach (string call; [ "Kind()", "Kind(1, 2)", "Nope(1)" ])
        assert(refused("u8 a == " ~ call ~ ";").canFind("isn't an enum, flags or a built-in"));

    // Elements reading nothing: endless without a count, bounded with one.
    s = dsl_compile(H ~ "struct S { if (0) u8 a; } S[] open; S[1 << 40] counted; u8 b == open.length;");
    c = run(s, [ 1, 2 ]);
    assert(structure_at(c, 0, sp) && sp.name == "b");

    // An edit far ahead reparses what read it.
    s = dsl_compile(H ~ "struct S { u8 n at(60); char[4] t at(56); name = t ~ n; u8[8] d; } S[8] s;");
    structure_test_fuzz(() => new ScriptStructure(s), new ubyte[64], 1000);
    // A union member reading elsewhere isn't the shown one.
    s = dsl_compile(H ~ "union U { u8 far at(3); u16 near; u8 one; } U u; u8 v == u.far - 1;");
    c = run(s, [ 1, 2, 3, 4 ]);
    assert(structure_at(c, 0, sp) && sp.name == "near");
    assert(structure_at(c, 3, sp) && sp.name == "trailing data");
}

// PE: both word sizes, imports and exports named through at(), certificates
// past the sections, DOS programs.
unittest
{
    Script pe = example!"pe.vds";
    StructureSpan s;
    foreach (bool wide; [ false, true ])
        foreach (bool tableFirst; [ false, true ])
        {
            ubyte[] doc = peFile(wide, tableFirst);
            ScriptStructure r = new ScriptStructure(pe);
            StructureCache c = structure_test_bind(r, doc);
            assert(structure_test_tiles(c, doc));
            uint line, col;
            assert(r.fault(line, col) is null, r.fault(line, col));

            assert(structure_at(c, 76, s) && s.name == "machine" && s.value == (wide ? "amd64" : "i386"));
            long width = wide ? 8 : 4;
            long directories = 72 + 24 + (wide ? 112 : 96);
            assert(structure_level(c, directories + 8, 1, s) && s.name == "imports" && s.length == 8);
            assert(structure_level(c, directories + 80, 1, s) && s.name == "load_config");
            long imports = 0x200 + (tableFirst ? 3 * width : 0);
            long table = tableFirst ? 0x200 : imports + 40 + 3 * width;
            assert(structure_level(c, 0x200, 0, s) && s.name == ".rdata" && s.length == 0x100);
            assert(structure_level(c, imports, 1, s) && s.name == "imports" && s.length == 40 + 3 * width);
            assert(structure_level(c, imports, 2, s) && s.name == "K.dll" && s.length == 20);
            assert(structure_level(c, imports + 20, 2, s) && s.name == "end");
            assert(structure_level(c, imports + 40, 2, s) && s.name == "K.dll" && s.length == 3 * width);
            foreach (long at; [ imports + 40, table ])
            {
                int level = at == table ? 1 : 3;
                assert(structure_level(c, at, level, s) && s.name == "Exit");
                assert(structure_level(c, at + width, level, s) && s.name == "ordinal 5");
                assert(structure_level(c, at + 2 * width, level, s) && s.name == "end");
            }
            long exports = 0x200 + 40 + 6 * width;
            assert(structure_level(c, exports, 1, s) && s.name == "exports" && s.length == 50);
            assert(structure_level(c, exports + 44, 2, s) && s.name == "add" && s.length == 4);
            long resources = 0x200 + 184;
            assert(structure_level(c, resources, 1, s) && s.name == "resources" && s.length == 40);
            assert(structure_level(c, resources + 16, 2, s) && s.name == "MÜI" && s.length == 8);
            assert(structure_level(c, resources + 24, 2, s) && s.name == "icon");
            assert(structure_level(c, 0x300, 0, s) && s.name == "certificates" && s.length == 16);
            assert(structure_at(c, 0x310, s) && s.name == "trailing data" && s.length == 1);
            structure_test_fuzz(() => new ScriptStructure(pe), doc, 1000);
        }

    // Resource name past the resources, then one too long for them.
    foreach (size_t at; [ 0x200 + 184 + 17, 0x200 + 184 + 33 ])
    {
        ubyte[] bad = peFile(true, false);
        bad[at] = 0x7f;
        StructureCache c = run(pe, bad);
        assert(structure_level(c, 0x200 + 184 + 16, 2, s) && s.name == "entries");
        assert(structure_level(c, 0x200 + 184 + 24, 2, s) && s.name == "icon");
    }

    // No PE header where the DOS header points: not detected, and picked by
    // hand it stops there.
    ubyte[] doc = peFile(true, false);
    doc[72] = 'N';
    assert(detects(pe, doc) == false && detects(example!"mz.vds", doc));
    StructureCache c = run(pe, doc);
    assert(structure_level(c, 0, 0, s) && s.name == "dos" && s.length == 64);
    assert(structure_at(c, 72, s) && s.name == "signature" && s.length == 4);
    assert(structure_at(c, 76, s) && s.name == "trailing data" && s.at == 76);

    // Nor past the end, or inside the DOS header.
    doc = peFile(true, false);
    doc[63] = 0x7f;
    assert(detects(pe, doc) == false);
    doc[60 .. 64] = [ 4, 0, 0, 0 ];
    doc[4 .. 8] = cast(ubyte[]) "PE\0\0".dup;
    c = run(pe, doc);
    assert(detects(pe, doc) && structure_at(c, 64, s) && s.name == "trailing data" && s.at == 64);
}

// MZ: relocations, the program, and one with a newer header in it.
unittest
{
    Script mz = example!"mz.vds";
    StructureSpan s;
    ubyte[] doc = cast(ubyte[]) "MZ".dup ~ le16(10) ~ le16(1) ~ le16(1) ~ le16(3) ~ new ubyte[14] ~ le16(30) ~ le16(0);
    doc.length = 60;
    ScriptStructure r = new ScriptStructure(mz);
    StructureCache c = structure_test_bind(r, doc);
    uint line, col;
    assert(r.fault(line, col) is null && structure_test_tiles(c, doc));
    assert(structure_at(c, 28, s) && s.name == "header data" && s.length == 2);
    assert(structure_level(c, 30, 0, s) && s.name == "relocations" && s.length == 4);
    assert(structure_at(c, 34, s) && s.name == "header data" && s.length == 14);
    assert(structure_at(c, 48, s) && s.name == "overlay" && s.length == 12); // 10 bytes in all

    doc[2 .. 4] = le16(55);
    c = run(mz, doc);
    assert(structure_at(c, 48, s) && s.name == "program" && s.length == 7);
    assert(structure_at(c, 55, s) && s.name == "overlay" && s.length == 5);
    structure_test_fuzz(() => new ScriptStructure(mz), doc, 2000);

    doc = peFile(true, false);
    doc[4 .. 6] = le16(1);
    doc[24 .. 26] = le16(64);
    c = run(mz, doc);
    assert(structure_level(c, 60, 0, s) && s.name == "extended" && s.length == 36);
    assert(structure_at(c, 64, s) && s.name == "program" && s.length == 8);
    assert(structure_at(c, 72, s) && s.name == "overlay");
}

// detect conditions: run up to the last one, ignored once the script is picked.
unittest
{
    enum string H = "structure \"T\" : le;\n";
    ubyte[] doc = [ 4, 0, 0, 0, 'S', 'I', 'G', 0 ];
    /// Detection of a script of `text` on `on`.
    Detection probe(string text, ubyte[] on)
    {
        return dsl_probe(dsl_compile(H ~ text), structure_reader_for(on), on.length);
    }

    Detection d = probe("u32 at_; char[3] sig at(at_); detect sig == \"SIG\"; u8 k; detect k == 'S'; u8 x == 9;", doc);
    assert(d.matches && d.passed == 2 && d.fixed == 0);
    d = probe("detect `x:04 ?` | `x:04 00 00`;\nu32 a;\ndetect a == 4;", doc);
    assert(d.matches && d.passed == 2 && d.fixed == 3);
    d = probe("u32 a;\ndetect a == 4;\n\ndetect a == 5;", doc);
    assert(d.matches == false && d.line == 5);

    // A cut, a failed check or a fault before the last condition, not after it.
    assert(probe("u32 a; char[3] s at(6); detect a == 4;", doc).matches == false);
    assert(probe("u32 a == 5; detect true;", doc).matches == false);
    assert(probe("u32 a; u8 b == 1 / (a - 4); detect true;", doc).matches == false);
    assert(probe("u32 a; detect a == 4; u32 b == 5; u8[99] c;", doc).matches);
    // within() keeps faults, but not a refusal.
    assert(probe("struct S { u8 a == 9; u8[$] b; } S[1] s within(4); detect here() == 4;", doc).matches);
    // Conditions a branch skips don't count.
    d = probe("u8 a; if (a == 9) { u8 b; detect b == 1; } else detect a == 4;", doc);
    assert(d.matches && d.passed == 1);
    d = probe("u8 a; if (a == 9) detect false;", doc);
    assert(d.matches && d.passed == 0);

    // Reading too much, or running too long on nothing.
    ubyte[] big = new ubyte[1024 * 1024];
    big[] = 1;
    assert(probe("u8[find(`x:00`)] a; detect true;", big).matches == false);
    assert(probe("u16[] a; detect true;", big).matches == false);
    assert(probe("struct S { u8 a; } S[] s within(100_000); detect true;", big).matches == false);
    assert(probe("struct N { } struct M { N[60_000] n; } M[60_000] m; detect true;", big).matches == false);
    assert(probe("u8[$ - 1] a; u8 b; detect b == 1;", big).matches); // nothing read in between

    // Picked by hand, the parse goes past a failed one.
    StructureCache c = run(dsl_compile(H ~ "u32 a; detect a == 5; u8[$] rest;"), doc);
    StructureSpan s;
    assert(structure_at(c, 4, s) && s.name == "rest");
}

// Cut at the document end: what's there is shown, nothing past it.
unittest
{
    ubyte[] doc = pngFile()[0 .. 45];
    StructureCache c = run(example!"png.vds", doc);
    assert(structure_test_tiles(c, doc));

    StructureSpan s;
    assert(structure_level(c, 41, 0, s) && s.name == "IDAT" && s.length == 12);
    assert(structure_at(c, 41, s) && s.name == "data" && s.length == 4);
}

// Edits reparse the same as a fresh parse, and every byte stays covered.
unittest
{
    Script png = example!"png.vds";
    Script riff = example!"riff.vds";
    Script bmp = example!"bmp.vds";
    Script zip = example!"zip.vds";
    structure_test_fuzz(() => new ScriptStructure(png), pngFile(), 3000);
    structure_test_fuzz(() => new ScriptStructure(riff), wavFile(), 3000);
    structure_test_fuzz(() => new ScriptStructure(bmp), bmpFile(), 3000);
    Script gif = example!"gif.vds";
    Script jpeg = example!"jpeg.vds";
    structure_test_fuzz(() => new ScriptStructure(zip), zipFile(), 3000);
    structure_test_fuzz(() => new ScriptStructure(gif), gifFile(), 3000);
    structure_test_fuzz(() => new ScriptStructure(jpeg), jpegFile(), 3000);
    Script elf = example!"elf.vds";
    structure_test_fuzz(() => new ScriptStructure(elf), elfFile(true, false), 3000);
    structure_test_fuzz(() => new ScriptStructure(elf), elfFile(false, true, true), 3000);
    structure_test_fuzz(() => new ScriptStructure(elf), elfFile(false, false, false, true), 3000);
}

// Top-level arrays of scalars, within() on arrays, order switches, script faults.
unittest
{
    Script s = dsl_compile(`
        structure "T" : le;
        detect ` ~ "`x:00`" ~ `;
        u8 kind;
        order = kind == 0 ? le : be;
        u16[2] pair;
        u16[] words within(5);
        @magic u8[2] tail == ` ~ "`utf8:ok`" ~ `;
        u8 bad == 1 / (tail.length - 2);
    `);
    ubyte[] doc = [ 0, 1, 0, 2, 0, 3, 0, 4, 0, 5, 'o', 'k', 9, 9 ];
    StructureCache c = run(s, doc);
    assert(structure_test_tiles(c, doc));

    StructureSpan sp;
    assert(structure_at(c, 1, sp) && sp.name == "pair[0]" && sp.order == StructureOrder.little);
    assert(structure_at(c, 3, sp) && sp.name == "pair[1]");
    assert(structure_at(c, 7, sp) && sp.name == "words[1]" && sp.depth == 0);
    assert(structure_at(c, 9, sp) && sp.name == "words[2]" && sp.length == 1); // cut by within()
    assert(structure_at(c, 10, sp) && sp.name == "tail");
    // Division by zero halts after the field: the rest is trailing data.
    assert(structure_at(c, 12, sp) && sp.name == "bad");
    assert(structure_at(c, 13, sp) && sp.name == "trailing data" && sp.length == 1);

    doc[0] = 1;
    c = run(s, doc);
    assert(structure_at(c, 1, sp) && sp.order == StructureOrder.big);

    structure_test_fuzz(() => new ScriptStructure(s), doc, 2000);
}

// Complete scripts in docs/structure-scripts.md compile, and the TIFF recipe
// takes its byte order from the file. A block opening with "// file.vds" is
// written to that file for the scripts to import.
unittest
{
    import std.algorithm.searching : canFind, endsWith, findSplit, startsWith;
    import std.file : mkdirRecurse, readText, rmdirRecurse, tempDir, write;
    import std.path : buildPath, dirName;
    import std.array : replace;

    string dir = buildPath(tempDir(), "vddhx-dsl-docs-test");
    mkdirRecurse(dir);
    scope (exit)
        rmdirRecurse(dir);

    // NOTE: Windows checkouts may turn the guide into CRLF
    string text = readText("docs/structure-scripts.md").replace("\r\n", "\n");
    Script tiff;
    int scripts;
    while (true)
    {
        auto open = text.findSplit("```d\n");
        if (open[1].length == 0)
            break;
        auto close = open[2].findSplit("```");
        string src = close[0];
        text = close[2];
        if (src.startsWith("// "))
        {
            string file = src[3 .. $].findSplit(",")[0];
            if (file.endsWith(".vds"))
            {
                mkdirRecurse(dirName(buildPath(dir, file)));
                write(buildPath(dir, file), src);
            }
        }
        if (src.canFind("\nstructure \"") == false && src[0 .. 10] != "structure ")
            continue;
        Script s = dsl_compile(src, "structure-scripts.md", dir);
        ++scripts;
        if (s.name == "TIFF")
            tiff = s;
    }
    assert(scripts >= 3 && tiff !is null);

    ubyte[] ii = cast(ubyte[]) "II" ~ le16(42) ~ le32(8) ~ cast(ubyte[]) [ 1, 2 ];
    ubyte[] mm = cast(ubyte[]) "MM" ~ cast(ubyte[]) [ 0, 42 ] ~ be32(8) ~ cast(ubyte[]) [ 1, 2 ];
    assert(detects(tiff, ii) && detects(tiff, mm));

    StructureSpan sp;
    StructureCache c = run(tiff, ii);
    assert(structure_at(c, 4, sp) && sp.name == "first directory" && sp.order == StructureOrder.little);
    assert(structure_at(c, 8, sp) && sp.name == "data" && sp.length == 2);
    c = run(tiff, mm);
    assert(structure_at(c, 4, sp) && sp.order == StructureOrder.big);
    mm[3] = 43;
    c = run(tiff, mm);
    assert(structure_at(c, 4, sp) && sp.name == "trailing data");
}

// One char is a number shown as text, char[] is bytes.
unittest
{
    Script s = dsl_compile(`
        structure "T" : le;
        detect ` ~ "`utf8:A`" ~ `;
        char letter == 'A';
        u8 next == letter + 1;
        char[2] pair == "CD";
        char digit;
        u8[digit - '0'] data;
    `);
    ubyte[] doc = cast(ubyte[]) "ABCD3xyz".dup;
    StructureCache c = run(s, doc);
    StructureSpan sp;
    assert(structure_at(c, 0, sp) && sp.name == "letter" && sp.role == StructureRole.text);
    assert(structure_at(c, 1, sp) && sp.name == "next");
    assert(structure_at(c, 5, sp) && sp.name == "data" && sp.length == 3);
    doc[0] = 'B';
    c = run(s, doc);
    assert(structure_at(c, 1, sp) && sp.name == "trailing data");
}

// Inline structs add their fields to the container holding them, or the top
// level, where reparse resumes at the first span of the element.
unittest
{
    Script s = dsl_compile(`
        structure "T" : le;
        detect ` ~ "`x:01`" ~ `;
        inline struct Pad { u8 p; }
        inline struct Pair {
            u8 tag;
            switch (tag) {
            case 1:  u8 a; u8 b;
            case 2:  Box box;
            default: u8[2] rest;
            }
        }
        struct Box { u8 x; Pair inner; }
        Pad pad within(3);
        Pair[] pairs;
    `);
    ubyte[] doc = [ 1, 9, 9, 1, 5, 6, 2, 7, 1, 8, 8, 0, 4, 4 ];
    StructureCache c = run(s, doc);
    assert(structure_test_tiles(c, doc));

    StructureSpan sp;
    assert(structure_at(c, 0, sp) && sp.name == "p" && sp.depth == 0);
    assert(structure_at(c, 1, sp) && sp.name == "unparsed" && sp.depth == 0 && sp.length == 2);
    assert(structure_at(c, 3, sp) && sp.name == "tag" && sp.depth == 0);
    assert(structure_at(c, 5, sp) && sp.name == "b" && sp.depth == 0 && sp.joined);
    assert(structure_at(c, 6, sp) && sp.name == "tag" && sp.joined == false);
    assert(structure_level(c, 7, 0, sp) && sp.name == "box" && sp.length == 4 && sp.joined);
    assert(structure_at(c, 8, sp) && sp.name == "tag" && sp.depth == 1);
    assert(structure_at(c, 10, sp) && sp.name == "b" && sp.depth == 1);
    assert(structure_at(c, 12, sp) && sp.name == "rest" && sp.depth == 0);

    structure_test_fuzz(() => new ScriptStructure(s), doc, 3000);
}

// Union members all start at the union, the first that reads makes spans.
unittest
{
    Script s = dsl_compile(`
        structure "T" : le;
        union Word {
            u32 raw;
            { u16 lo; u16 hi; }
            Inner inner;
        }
        union Inner { u8 x; u16 y; }
        inline union Tag { u8 kind; u16 wide; }
        union Check { u8 a; u8[2] b == ` ~ "`x:01 02`" ~ `; }
        union Late { if (false) u8 no; u8 yes; u8 also; }
        Word w;
        Tag t;
        u8 sum == w.lo + w.hi + w.inner.y - (w.raw >> 16);
        u8 k == t.wide >> 8;
        Check c within(3);
        u8 after;
        Late late;
    `);
    ubyte[] doc = [ 1, 0, 2, 0, 5, 6, 2, 6, 1, 9, 7, 0xaa, 0x42 ];
    StructureCache c = run(s, doc);
    assert(structure_test_tiles(c, doc));

    StructureSpan sp;
    assert(structure_level(c, 0, 0, sp) && sp.name == "w" && sp.length == 4);
    assert(structure_at(c, 0, sp) && sp.name == "raw" && sp.length == 4 && sp.depth == 1);
    assert(structure_at(c, 4, sp) && sp.name == "kind" && sp.depth == 0);
    assert(structure_at(c, 5, sp) && sp.name == "unparsed" && sp.depth == 0 && sp.length == 1);
    assert(structure_at(c, 6, sp) && sp.name == "sum");
    assert(structure_at(c, 7, sp) && sp.name == "k");
    assert(structure_level(c, 8, 0, sp) && sp.name == "c" && sp.length == 3);
    assert(structure_at(c, 8, sp) && sp.name == "a");
    assert(structure_at(c, 9, sp) && sp.name == "unparsed" && sp.length == 2);
    assert(structure_at(c, 11, sp) && sp.name == "after");
    assert(structure_level(c, 12, 0, sp) && sp.name == "late" && sp.length == 1);
    assert(structure_at(c, 12, sp) && sp.name == "yes");

    structure_test_fuzz(() => new ScriptStructure(s), doc, 3000);
}

// A struct's own within sizes every instance, a within on the field wins.
unittest
{
    Script s = dsl_compile(`
        structure "T" : le;
        struct Sector within(4) { u8 a; @reserved u8[$] pad; }
        struct Hdr within(n) { u8 x; }
        struct Bad within(2) { u8 v == 1; u8 w; }
        @version u8 n;
        Sector one;
        Sector[2] two;
        Sector small within(2);
        Hdr h;
        Bad good;
        Bad bad;
        u8 tail;
    `);
    ubyte[] doc = [ 3, 1, 0, 0, 0, 2, 0, 0, 0, 3, 0, 0, 0, 4, 0, 5, 0, 0, 1, 6, 0, 7, 8 ];
    StructureCache c = run(s, doc);
    assert(structure_test_tiles(c, doc));

    StructureSpan sp;
    assert(structure_at(c, 0, sp) && sp.role == StructureRole.version_);
    assert(structure_level(c, 1, 0, sp) && sp.name == "one" && sp.length == 4);
    assert(structure_at(c, 2, sp) && sp.name == "pad" && sp.length == 3);
    assert(structure_level(c, 5, 0, sp) && sp.name == "two" && sp.length == 4);
    assert(structure_level(c, 9, 0, sp) && sp.name == "two" && sp.length == 4);
    assert(structure_level(c, 13, 0, sp) && sp.name == "small" && sp.length == 2);
    assert(structure_at(c, 14, sp) && sp.name == "pad" && sp.length == 1);
    assert(structure_level(c, 15, 0, sp) && sp.name == "h" && sp.length == 3);
    assert(structure_at(c, 16, sp) && sp.name == "unparsed" && sp.length == 2);
    assert(structure_at(c, 19, sp) && sp.name == "w");
    assert(structure_level(c, 20, 0, sp) && sp.name == "bad" && sp.length == 2);
    assert(structure_at(c, 20, sp) && sp.name == "v");
    assert(structure_at(c, 21, sp) && sp.name == "unparsed" && sp.length == 1);
    assert(structure_at(c, 22, sp) && sp.name == "tail");

    structure_test_fuzz(() => new ScriptStructure(s), doc, 3000);
}

// find() takes the nearest of several patterns, even when a longer one
// crosses a read step and a shorter one matches inside it.
unittest
{
    Script s = dsl_compile("structure \"T\" : le; detect `x:00`;\n" ~
        "u8[find(`x:aa bb cc dd`, `x:cc`)] head; u8[$] rest;");
    ubyte[] doc = new ubyte[20_000];
    doc[16_381 .. 16_385] = [ 0xaa, 0xbb, 0xcc, 0xdd ];
    StructureCache c = run(s, doc);
    StructureSpan sp;
    assert(structure_at(c, 0, sp) && sp.name == "head" && sp.length == 16_381);

    doc[16_381] = 0;
    c = run(s, doc);
    assert(structure_at(c, 0, sp) && sp.name == "head" && sp.length == 16_383);
}

// find() with a limit: a field ended by a byte or by its length.
unittest
{
    Script s = dsl_compile("structure \"T\" : le; detect `x:03`;\n" ~
        "struct S { u8 n; char[find(`x:00`, n - 1) + 1] text; }\n" ~
        "S[4] s; u8[find(`x:aa bb`, 6) - 3] cut; u8[find(`x:aa bb`, 4)] fit; u8[find(`x:77`, 99)] rest;");
    // NUL inside, NUL on the last byte, no NUL, no bytes. Then 0xbb falls
    // outside the limit of cut.
    ubyte[] doc = [ 3, 0x41, 0, 2, 0x42, 0, 2, 0x43, 0x44, 0,
        1, 1, 1, 1, 1, 0xaa, 0xbb, 5 ];
    StructureCache c = run(s, doc);
    assert(structure_test_tiles(c, doc));
    StructureSpan sp;
    assert(structure_at(c, 1, sp) && sp.name == "text" && sp.length == 2);
    assert(structure_at(c, 4, sp) && sp.name == "text" && sp.length == 2);
    assert(structure_at(c, 7, sp) && sp.name == "text" && sp.length == 2);
    assert(structure_at(c, 9, sp) && sp.name == "n");
    assert(structure_at(c, 10, sp) && sp.name == "cut" && sp.length == 3);
    assert(structure_at(c, 13, sp) && sp.name == "fit" && sp.length == 2);
    assert(structure_at(c, 15, sp) && sp.name == "rest" && sp.length == 3);
    structure_test_fuzz(() => new ScriptStructure(s), doc, 2000);
}

// PE section names: NUL padded, no NUL when all 8 bytes are used.
unittest
{
    Script s = dsl_compile("structure \"T\" : le; detect `x:2e`;\n" ~
        "struct S { char[find(`x:00`, 8)] text; u8[8 - text.length] padding; }\nS[2] s; u8 end;");
    ubyte[] doc = cast(ubyte[]) ".text\0\0\0.textbss!".dup;
    StructureCache c = run(s, doc);
    assert(structure_test_tiles(c, doc));
    StructureSpan sp;
    assert(structure_at(c, 0, sp) && sp.name == "text" && sp.length == 5);
    assert(structure_at(c, 5, sp) && sp.name == "padding" && sp.length == 3);
    assert(structure_at(c, 8, sp) && sp.name == "text" && sp.length == 8);
    assert(structure_at(c, 16, sp) && sp.name == "end");
}

// .sum adds the bytes of a u8 array or the elements of a number array.
unittest
{
    Script s = dsl_compile("structure \"T\" : le; detect `x:01`;\n" ~
        "struct S { u16[2] w; u8[w.sum] e; }\n" ~
        "u8[3] counts; u8[counts.sum] body; u16[2] words; u8[words.sum] tail; S s; u8[$] rest;");
    ubyte[] doc = [ 1, 2, 0, 7, 7, 7, 1, 0, 1, 0, 8, 8, 2, 0, 0, 0, 9, 9, 5 ];
    StructureCache c = run(s, doc);
    assert(structure_test_tiles(c, doc));
    StructureSpan sp;
    assert(structure_at(c, 3, sp) && sp.name == "body" && sp.length == 3);
    assert(structure_at(c, 10, sp) && sp.name == "tail" && sp.length == 2);
    assert(structure_at(c, 16, sp) && sp.name == "e" && sp.length == 2);
    assert(structure_at(c, 18, sp) && sp.name == "rest");
    structure_test_fuzz(() => new ScriptStructure(s), doc, 2000);
}

// Origins: spans name the field statement that made them, found again by it.
unittest
{
    Script s = dsl_compile(`structure "O" : le;
struct Pair { u8 a; u8 b; }
u16 head;
Pair[2] pairs;
if (head == 1) { u8 one; } else { u8 other; }
`, "o.vds");
    assert(s.fields.length == 6, "head pairs one other a b");
    Stmt a = s.fields[4];
    assert(a.name == "a" && a.line == 2 && a.file == "o.vds" && a.id == 4);

    ubyte[] doc = [ 1, 0, 10, 11, 12, 13, 14 ];
    StructureCache c = run(s, doc);
    StructureSpan span;
    assert(structure_at(c, 0, span) && span.origin == 0);
    assert(structure_level(c, 2, 0, span) && span.origin == 1 && span.name == "pairs");
    assert(structure_at(c, 4, span) && s.fields[span.origin].name == "a");
    assert(structure_at(c, 6, span) && s.fields[span.origin].name == "one");

    bool whole;
    assert(structure_find_origin(c, 4, 0, span, whole) && span.at == 2);
    assert(structure_find_origin(c, 4, 3, span, whole) && span.at == 4);
    assert(structure_find_origin(c, 4, 5, span, whole) == false && whole);
    assert(structure_find_origin(c, 3, 0, span, whole) == false && whole, "other never ran");
}

// peek reads bytes or matches a pattern at the cursor without moving it, and
// fails quietly past the end of the file.
unittest
{
    Script s = dsl_compile("structure \"T\" : le;\n" ~
        "u8[2] mbr;\n" ~
        "if (peek!(char[8]) == \"EFI PART\") char[8] gpt;\n" ~
        "else if (peek(`x:aa 55`)) u8[2] boot;\n" ~
        "u8[$] rest;");
    ubyte[] doc = cast(ubyte[]) "MBEFI PARTxx".dup;
    StructureCache c = run(s, doc);
    assert(structure_test_tiles(c, doc));
    StructureSpan sp;
    assert(structure_at(c, 2, sp) && sp.name == "gpt" && sp.length == 8);
    assert(structure_at(c, 10, sp) && sp.name == "rest");

    doc = [ 0, 0, 0xaa, 0x55, 1 ];
    c = run(s, doc);
    assert(structure_at(c, 2, sp) && sp.name == "boot");
    assert(structure_at(c, 4, sp) && sp.name == "rest");

    doc = [ 0, 0, 0xaa ];
    c = run(s, doc);
    assert(structure_at(c, 2, sp) && sp.name == "rest");
    structure_test_fuzz(() => new ScriptStructure(s), cast(ubyte[]) "MBEFI PARTxx".dup, 2000);
}

// Statements decided by bytes far ahead or by the document size reparse when
// those change, from checks and until conditions as well.
unittest
{
    static immutable string[] BODIES = [
        "if ($ > 20) u8 big; else u8 small; u8[$] rest;",
        "u8[$ - 4] body; u32 crc;",
        "if (find(`x:aa`) < 12) u8 near; else u8 far; u8[$] rest;",
        "u8[find(`x:aa bb`) / 2] half; u8[$] rest;",
        "u8 a; u8 k != find(`x:aa`); u8 b; u8[$] rest;",
        "u8[find(`x:aa bb 6b 6c 6d 6e`, `x:bb`) / 4] part; u8[$] rest;",
        "u8[] skip within(2); u16[] w until (find(`x:aa`) < 6); u8[$] rest;",
        "struct S { u8 a; if ($ > 4) u8 b; } S[] s within(12); u8[$] rest;",
        "inline struct P { u8 a; if (find(`x:bb`) > 9) u8 b; } P[] p;",
        "union U { u8 a; u8[16] b != \"\\x03abc\\0defghij\\xaa\\xbbklm\"; } U u; u8[$] rest;",
        "inline union V { u8 a; { u8[14] skip; u8 k == 0x6b; } } V v; u8[$] rest;",
        "order = find(`x:bb`) > 9 ? be : le; u16[4] w; u8[$] rest;",
    ];
    ubyte[] doc = cast(ubyte[]) "\x03abc\0defghij\xaa\xbbklmnop\x01\x02\x03\x04".dup;
    foreach (string body; BODIES)
    {
        Script s = dsl_compile("structure \"T\" : le;\n" ~ body);
        structure_test_fuzz(() => new ScriptStructure(s), doc, 2000);
    }
}

/// UTF-16 of `text`, big-endian if `big`.
private ubyte[] utf16(string text, bool big = false)
{
    import std.utf : toUTF16;
    ubyte[] raw;
    foreach (wchar w; text.toUTF16)
        raw ~= big ? nativeToBigEndian(cast(ushort) w)[] : nativeToLittleEndian(cast(ushort) w)[];
    return raw;
}

/// Name of the container a struct of `body` makes over `doc`, big-endian if `big`.
private string named(string body, ubyte[] doc, bool big = false)
{
    Script s = dsl_compile("structure \"T\" : " ~ (big ? "be" : "le") ~ ";\n" ~
        "struct S {\n" ~ body ~ "\n}\nS s;\nu8[$] rest;");
    ScriptStructure r = new ScriptStructure(s);
    StructureCache c = structure_test_bind(r, doc);
    uint line, col;
    assert(r.fault(line, col) is null, r.fault(line, col));
    assert(structure_test_tiles(c, doc));
    StructureSpan sp;
    assert(structure_at(c, 0, sp));
    return structure_level(c, 0, 0, sp) ? sp.name : null;
}

// char16 and char32: size and find in characters, text compared decoded.
unittest
{
    foreach (bool big; [ false, true ])
    {
        ubyte[] doc = utf16("Aé😀\0zz", big);
        // One field, 2 units for the emoji.
        assert(named("char16[find(`u16:0`)] t; name = t;", doc, big) == "Aé😀");
        assert(named("char16[find(`u16:0`)] t; name = t.length;", doc, big) == "4");
        assert(named("char16[find(`u16:0`) + 1] t; name = t.length ~ \" \" ~ here();", doc, big) == "5 10");
        assert(named("char16[find(`u16:0`, 2)] t; name = t;", doc, big) == "Aé");
        assert(named("char16[find(`u16:9`)] t; name = t.length;", doc, big) == "7");
        assert(named("char16[4] t; name = t == \"Aé😀\" ? \"same\" : \"other\";", doc, big) == "same");
        assert(named("char16[4] t; name = t in [\"x\", \"Aé😀\"] ? \"in\" : \"out\";", doc, big) == "in");
        assert(named("char16[2] t; name = t == `utf16:Aé` ? \"same\" : \"other\";", doc, big) == "same");
        assert(named("char16[2] t; name = t[1] ~ \" \" ~ t.sum;", doc, big) == "233 298");
        assert(named("char16 a == 'A'; char16 e == 'é'; name = e;", doc, big) == "233");
        assert(named("char16[2] t; char16[2] e; name = \"<\" ~ t ~ e ~ \">\";", doc, big) == "<Aé😀>");
        assert(named("name = peek!char16 ~ \" \" ~ (peek!(char16[4]) == \"Aé😀\"); u8 a;", doc, big) == "65 1");
        // The other order by prefix, find reading its patterns in it.
        assert(named((big ? "be" : "le") ~ " char16[find(`x16:7a`)] t; name = t.length;", doc, big == false) == "5");
        // A half pair isn't text.
        assert(named("char16[3] t; name = t;", doc, big) == "Aé.");
        assert(named("char16[3] t; name = t == \"Aé\xef\xbf\xbd\";", doc, big) == "0");
        assert(named("char16[3] t; char16[3] u at(0); name = t == u;", doc, big) == "1");
        // Open, the odd byte left as unparsed.
        assert(named("char16[] t within(5); name = t ~ here();", doc, big) == "Aé5");
    }

    ubyte[] wide = le32('A') ~ le32(0x1f600) ~ le32(0x11_0000) ~ le32(0);
    assert(named("char32[2] t == \"A😀\"; name = t;", wide) == "A😀");
    assert(named("char32[find(`u32:0`)] t; name = t;", wide) == "A😀.");
    assert(named("char32 c == 'A'; char32 d == '😀'; name = d;", wide) == "128512");

    // An odd offset isn't a match: bytes 1 and 2 are both 0.
    assert(named("char16[find(`u16:0`)] t; name = t.length;", [ 'A', 0, 0, 'B', 0, 0 ]) == "2");

    // char holds UTF-8, dots for the rest and for what doesn't show.
    assert(named("char[$] t; name = t;", cast(ubyte[]) "é😀\t\xe9\xff\u202e.".dup) == "é😀.....");
    assert(named("char[2] t; name = t == \"é\";", cast(ubyte[]) "é".dup) == "1");
    char[] long_ = new char[300];
    long_[] = 'x';
    assert(named("char[$] t; name = t;", cast(ubyte[]) ("é" ~ long_)).length == 201);

    // A script read across its blocks: the match is past the first one.
    ubyte[] far = new ubyte[40_000];
    far[] = 1;
    far[33_001 .. 33_004] = 0;
    assert(named("char16[find(`u16:0`)] t; name = t.length;", far) == "16501");
}

// char16 spans, and scripts using it wrong.
unittest
{
    import std.exception : collectException;
    import dsl.lexer : ScriptError;

    Script s = dsl_compile("structure \"T\" : le;\nbe char16[2] a;\nchar16 b;\nchar[1] c;\nu8[$] d;");
    StructureCache c = run(s, new ubyte[8]);
    StructureSpan sp;
    assert(structure_at(c, 0, sp) && sp.length == 4 && sp.role == StructureRole.text);
    assert(sp.type == StructureType.none && sp.order == StructureOrder.big);
    assert(structure_at(c, 4, sp) && sp.type == StructureType.u16 && sp.role == StructureRole.text);
    assert(structure_at(c, 6, sp) && sp.length == 1 && sp.order == StructureOrder.none);

    /// Message compiling `body` fails with.
    string fails(string body)
    {
        ScriptError e = collectException!ScriptError(dsl_compile("structure \"T\" : le;\n" ~ body));
        assert(e, body);
        return e.msg;
    }
    assert(fails("char16[find(`x:00`)] t;").canFind("whole characters"));
    assert(fails("char32[find(`u16:0`)] t;").canFind("whole characters"));
    assert(fails("char16[] t until (last() == 0);").canFind("char16 array is one field"));
    assert(fails("char16[4] t == 5;").canFind("compare it with a string"));
    assert(fails("char16 t == \"A\";").canFind("one character"));
    assert(fails("struct char16 { u8 a; }").canFind("built-in type"));
    assert(fails("if (peek!(char16[5]) == \"abcde\") u8 a;").canFind("at most 8 bytes"));

    ubyte[] doc = utf16("ab\0é😀\0\0x");
    static immutable string[] BODIES = [
        "struct N { char16[find(`u16:0`) + 1] t; name = t; } N[] n;",
        "be char16[find(`u16:0`, 3)] t; char16 k; u8[$] rest;",
        "char16[$ / 4] t; if (t == \"ab\\0é\") char16[] rest; else u8[$] other;",
        "u8 a; char16[] t within(5); char32 w; u8[$] rest;",
        "if (peek!(char16[2]) == \"ab\") char16[2] tag; u8[$] rest;",
    ];
    foreach (string body; BODIES)
    {
        Script f = dsl_compile("structure \"T\" : le;\n" ~ body);
        structure_test_fuzz(() => new ScriptStructure(f), doc, 2000);
    }
}
