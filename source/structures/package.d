/// Structure detection: picks a parser from a document's opening bytes.
/// Authors: dd86k <dd@dax.moe>
module structures;

import structure : IStructure;
import structures.bmp;
import structures.gif;
import structures.jpeg;
import structures.png;
import structures.riff;
import structures.zip;

/// Formats `structure_detect` reads, for messages.
immutable string STRUCTURE_FORMATS = "PNG, JPEG, GIF, ZIP, RIFF, BMP";

/// Parser for the format `head` starts with, or null. Needs at least 18 bytes
/// to tell them all apart.
IStructure structure_detect(const(ubyte)[] head)
{
    if (png_detect(head))
        return new PngStructure();
    if (jpeg_detect(head))
        return new JpegStructure();
    if (gif_detect(head))
        return new GifStructure();
    if (zip_detect(head))
        return new ZipStructure();
    if (riff_detect(head))
        return new RiffStructure(riff_name(head));
    if (bmp_detect(head)) // weakest signature, last
        return new BmpStructure();
    return null;
}

unittest
{
    assert(structure_detect(null) is null);
    assert(structure_detect(cast(const(ubyte)[]) "plain text, nothing to see") is null);
    assert(structure_detect(cast(const(ubyte)[]) "GIF89a").name() == "GIF");
    assert(structure_detect(cast(const(ubyte)[]) "RIFF\0\0\0\0WAVEfmt ").name() == "WAV");
    assert(structure_detect([ 0xff, 0xd8, 0xff, 0xe0 ]).name() == "JPEG");
    assert(structure_detect(cast(const(ubyte)[]) "PK\x03\x04").name() == "ZIP");
}
