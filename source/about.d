/// Help > About: application facts. The dialog is `ui.about`.
/// Authors: dd86k <dd@dax.moe>
module about;

import std.algorithm.searching : canFind;
import std.array : Appender;
import std.ascii : isAlphaNum;
import std.format : format;

import hexview : Color, hex_classify;
import logging : logging_folder;

import dentrite.c.sdl : SDL_GetVersion;

/// Application version, dub uses git tags.
enum VERSION    = "0.2.0";
enum AUTHOR     = "dd <dd@dax.moe>";                // @suppress(dscanner.style.undocumented_declaration)
enum HOMEPAGE   = "https://github.com/dd86k/vddhx"; // @suppress(dscanner.style.undocumented_declaration)
enum LICENSE    = "MIT";                            // @suppress(dscanner.style.undocumented_declaration)

/// Compiler that built this binary, e.g. "LDC (frontend 2.111)".
/// NOTE: __VENDOR__/__VERSION__ don't give the compiler's own version (e.g.
/// LDC 1.x), only the frontend.
enum COMPILER = __VENDOR__ ~ " (frontend " ~ frontendVersion(__VERSION__) ~ ")";

/// Render __VERSION__ (major*1000 + minor) as a string: "2.111".
private string frontendVersion(uint v)
{
    return format("%u.%03u", v / 1000, v % 1000);
}

/// Runtime SDL version, e.g. "3.4.12".
string sdlVersion()
{
    static string cached;
    if (cached is null)
    {
        int v = SDL_GetVersion(); // major * 1000000 + minor * 1000 + micro
        cached = format("%d.%d.%d", v / 1_000_000, v / 1000 % 1000, v % 1000);
    }
    return cached;
}

/// `path` as a file:// URL.
string fileUrl(string path)
{
    Appender!string url;
    url.put("file://");
    version (Windows)
        url.put('/'); // file:///C:/...
    foreach (char c; path)
    {
        version (Windows)
        {
            if (c == '\\')
                c = '/';
        }
        if (isAlphaNum(c) || "-._~/:".canFind(c))
            url.put(c);
        else
            url.put(format("%%%02X", c)); // byte-wise, so UTF-8 encodes correctly
    }
    return url.data;
}

// Icon palette. Byte-class colors come from hex_classify so they can't drift.
private enum Color NUL    = hex_classify(0, 0x00, null);
private enum Color PRINT  = hex_classify(0, 'A',  null);
private enum Color WS     = hex_classify(0, '\n', null);
private enum Color CTRL   = hex_classify(0, 0x01, null);
private enum Color HIGH   = hex_classify(0, 0x80, null);
/// Not a byte class: the bookmark tint is too dark for a whole cell.
private enum Color ACCENT = Color(230, 170, 60, 255);
/// Icon background. The black canvas would vanish in a dark dialog.
enum Color MARK_PLATE = Color(18, 18, 22, 255);

/// Icon cells, row by row, from tools/mkicon.d.
immutable Color[3][3] MARK_CELLS = [
    [HIGH,  PRINT,  CTRL],
    [PRINT, ACCENT, WS],
    [NUL,   NUL,    HIGH],
];

/// Window title.
enum ABOUT_TITLE = "About vddhx";

/// One-line blurb under the heading.
enum ABOUT_BLURB = "A graphical port of the ddhx hex editor.";

/// Log folder for display, home shortened to ~ on Posix. Null when not logging
/// to a file.
string about_logs()
{
    static string cached;
    if (cached is null)
    {
        cached = logging_folder();
        version (Posix)
        {
            import os.path : getHomeFolder;
            string home = getHomeFolder();
            if (home.length && cached.length > home.length &&
                cached[0 .. home.length] == home && cached[home.length] == '/')
                cached = "~" ~ cached[home.length .. $];
        }
    }
    return cached;
}
