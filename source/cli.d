/// Command line text and the Windows console.
/// Authors: dd86k <dd@dax.moe>
module cli;

import std.stdio : write;

import about : COMPILER, HOMEPAGE, LICENSE, VERSION;

/// Output of `--version`.
enum VERSION_TEXT =
    "vddhx " ~ VERSION ~ "\n" ~
    "Built with " ~ COMPILER ~ "\n" ~
    "License: " ~ LICENSE ~ "\n" ~
    HOMEPAGE ~ "\n";

/// Output of `--help`, the user options.
enum HELP =
    "Graphical hex editor\n" ~
    "\n" ~
    "Usage: vddhx [OPTIONS] [FILE...]\n" ~
    "\n" ~
    "A .vddhxproj file opens as a project.\n" ~
    "\n" ~
    "Options:\n" ~
    "  --builtin-font  Use only the built-in font: monospace UI, no CJK or\n" ~
    "                  symbol glyphs, font settings ignored\n" ~
    "  --software      Draw in software instead of with OpenGL\n" ~
    "  --console       Windows: attach a console for logs\n" ~
    "  --verbose       Log debugging messages\n" ~
    "  --trace         Log everything, SDL's verbose messages included\n" ~
    "  -h, --help      Print this help and exit\n" ~
    "  --version       Print version information and exit\n";

/// Attach the parent's console, or open one, so stdout and stderr show.
/// False if neither worked.
version (Windows)
bool console_attach()
{
    import core.sys.windows.windef : FALSE;
    import core.sys.windows.wincon : AttachConsole, AllocConsole, ATTACH_PARENT_PROCESS;
    import std.stdio : stdout, stderr;

    // Alloc for shortcut launches with no parent console.
    if (AttachConsole(ATTACH_PARENT_PROCESS) == FALSE && AllocConsole() == FALSE)
        return false;
    try
    {
        stdout.reopen("CONOUT$", "w");
        stderr.reopen("CONOUT$", "w");
    }
    catch (Exception)
        return false;
    return true;
}

/// Print `text` to stdout, attaching a console first on Windows (the GUI
/// subsystem has none). Exit status: 0, or 1 if no console.
int cli_print(string text)
{
    version (Windows)
    {
        if (console_attach() == false)
            return 1;
    }
    write(text);
    return 0;
}
