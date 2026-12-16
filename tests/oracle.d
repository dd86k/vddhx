/// Shipped structure scripts against the D parsers they replaced, on the
/// same documents. Run with `dub test -c oracle`.
///
/// Scripts may rename fields, retype them as enums, and nest them otherwise,
/// so only leaf fields are compared, by where they start and end. A format
/// whose script changes its cuts on purpose leaves the oracle.
module oracle;

version (unittest):

import std.conv : to;
import std.format : format;

import dsl.tests : bmpFile, example, gifFile, jpegFile, pngFile, run, wavFile, zipFile;
import structure;
import structures.bmp : BmpStructure;
import structures.gif : GifStructure;
import structures.jpeg : JpegStructure;
import structures.png : PngStructure;
import structures.riff : RiffStructure;
import structures.zip : ZipStructure;

/// Spans of `c` no other span nests in.
const(StructureSpan)[] leaves(ref StructureCache c)
{
    bool whole;
    const(StructureSpan)[] all = structure_spans(c, size_t.max, whole);
    assert(whole);
    bool[] parent = new bool[all.length];
    foreach (ref const(StructureSpan) s; all)
        if (s.parent >= 0)
            parent[s.parent] = true;
    const(StructureSpan)[] got;
    foreach (size_t i, ref const(StructureSpan) s; all)
        if (parent[i] == false)
            got ~= s;
    return got;
}

/// Assert that `script` and `builtin` cut `doc` into the same leaf fields.
/// With `named`, their names and roles match too.
void same(StructureCache script, StructureCache builtin, bool named = false)
{
    const(StructureSpan)[] a = leaves(script);
    const(StructureSpan)[] b = leaves(builtin);
    assert(a.length == b.length, format("%s leaves != %s\n%s\n%s", a.length, b.length, a, b));
    foreach (size_t i; 0 .. a.length)
    {
        bool ok = a[i].at == b[i].at && a[i].length == b[i].length;
        if (named)
            ok = ok && a[i].name == b[i].name && a[i].role == b[i].role;
        assert(ok, a[i].to!string ~ " != " ~ b[i].to!string);
    }
}

unittest
{
    same(run(example!"png.vds", pngFile()), structure_test_bind(new PngStructure(), pngFile()), true);
    same(run(example!"gif.vds", gifFile()), structure_test_bind(new GifStructure(), gifFile()), true);
    same(run(example!"jpeg.vds", jpegFile()), structure_test_bind(new JpegStructure(), jpegFile()), true);
    same(run(example!"bmp.vds", bmpFile()), structure_test_bind(new BmpStructure(), bmpFile()));
    same(run(example!"riff.vds", wavFile()), structure_test_bind(new RiffStructure("WAV"), wavFile()));
    same(run(example!"zip.vds", zipFile()), structure_test_bind(new ZipStructure(), zipFile()));
}
