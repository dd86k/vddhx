#!/usr/bin/env dub
/+ dub.sdl:
    name "site-patterns"
    dependency "ddhx" repository="git+https://github.com/dd86k/ddhx.git" version="cd53dfd5a2c5216632977df917b40e1295876b9a"
+/
/// Rewrites the find syntax table in site/index.html with what ddhx's own
/// parser makes of each example, so the site never shows bytes vddhx would not
/// search for. Keep the ddhx version in step with dub.sdl.
/// Run from the repository root: dub run --single tools/site-patterns.d
module site_patterns;

import std.array : appender, join;
import std.file : readText, write;
import std.format : format;
import std.stdio : writefln;
import std.string : indexOf;
import std.system : Endian;

import ddhx.charset : ASCII;
import patterns : PATTERN_GLOB_MANY, PATTERN_GLOB_ONE, PATTERN_RANGE, Pattern, pattern;
import utils : Argument, arguments;

/// Examples and what each shows, in table order.
immutable string[2][] EXAMPLES = [
    [ `utf8:hi`,           "text, as typed" ],
    [ `utf16:hi`,          "follows byte order" ],
    [ `utf16bom:hi`,       "the mark, then the text" ],
    [ `utf8:"a\nb"`,       "double quotes take escapes" ],
    [ `utf8:'a\nb'`,       "single quotes do not" ],
    [ `ebcdic037:HELLO`,   "a single-byte set" ],
    [ `x:de ad be ef`,     "prefix carries over" ],
    [ `x16:1122`,          "hex value, follows byte order" ],
    [ `u32:1234`,          "unsigned, four bytes" ],
    [ `i16:-2`,            "two's complement" ],
    [ `i8:min`,            "edges have names" ],
    [ `f32:pi`,            "named constants" ],
    [ `x:89 ? ? 47`,       "any one byte" ],
    [ `u16:1..9`,          "a range of values" ],
    [ `hello`,             "no prefix, no pattern" ],
    [ `"hello world"`,     "quotes are not an encoding" ],
];

/// Byte class name of `b` through ASCII, as vddhx's structure_classify.
string classOf(ubyte b)
{
    if (b == 0)
        return "zero";
    dchar c = ASCII.decode(b);
    if (c == '\t' || c == '\n' || c == '\r')
        return "whitespace";
    if (c < 0x20 || (c >= 0x7f && c < 0xa0))
        return "control";
    return ASCII.printable(b) ? "printable" : "unmapped";
}

/// HTML-escaped `s`.
string esc(const(char)[] s)
{
    auto o = appender!string;
    foreach (char c; s)
    {
        switch (c)
        {
        case '&': o ~= "&amp;"; break;
        case '<': o ~= "&lt;"; break;
        case '>': o ~= "&gt;"; break;
        case '"': o ~= "&quot;"; break;
        default:  o ~= c;
        }
    }
    return o.data;
}

/// Cells for pattern `p`, or ddhx's error message in `err`.
string cells(string text, Endian endian, out string err)
{
    Pattern p;
    try p = pattern(endian, arguments(text));
    catch (Exception e)
    {
        err = e.msg;
        return null;
    }
    string[] o;
    foreach (ushort v; p.data)
    {
        if (v < 256)
            o ~= format(`<i class="k-%s">%02x</i>`, classOf(cast(ubyte) v), v);
        else if (v == PATTERN_GLOB_ONE)
            o ~= `<i class="wild">??</i>`;
        else if (v == PATTERN_GLOB_MANY)
            o ~= `<i class="wild">**</i>`;
        else if (v >= PATTERN_RANGE)
        {
            auto r = p.ranges[v - PATTERN_RANGE];
            o ~= format(`<i class="range" style="--w:%d">%s..%s</i>`, r.width,
                r.signed ? format("%d", cast(long) r.min) : format("%d", r.min),
                r.signed ? format("%d", cast(long) r.max) : format("%d", r.max));
        }
        // PATTERN_RANGE_TAIL: covered by the head's cell
    }
    return o.join("");
}

/// Table rows for every example.
string table()
{
    auto o = appender!string;
    o ~= "<table class=\"pats\">\n";
    o ~= "<thead><tr><th>pattern</th><th>little-endian</th><th class=\"be\">big-endian</th><th>why</th></tr></thead>\n<tbody>\n";
    foreach (ex; EXAMPLES)
    {
        string errLE, errBE;
        string le = cells(ex[0], Endian.littleEndian, errLE);
        string be = cells(ex[0], Endian.bigEndian, errBE);
        o ~= format("<tr><td><code>%s</code></td>", esc(ex[0]));
        if (errLE.length)
            o ~= format("<td colspan=\"2\" class=\"err\">%s</td>", esc(errLE));
        else
            o ~= format("<td class=\"bytes\">%s</td><td class=\"bytes be%s\">%s</td>", le,
                be == le ? " same" : "", be == le ? "same" : be);
        o ~= format("<td>%s</td></tr>\n", esc(ex[1]));
    }
    o ~= "</tbody>\n</table>\n";
    return o.data;
}

void main()
{
    enum PATH = "site/index.html";
    enum OPEN = "<!-- patterns: tools/site-patterns.d -->\n";
    enum CLOSE = "<!-- /patterns -->";
    string html = readText(PATH);
    ptrdiff_t a = html.indexOf(OPEN), b = html.indexOf(CLOSE);
    if (a < 0 || b < a)
        throw new Exception(PATH ~ ": missing the patterns markers");
    write(PATH, html[0 .. a + OPEN.length] ~ table() ~ html[b .. $]);
    writefln("%s: %d patterns", PATH, EXAMPLES.length);
}
