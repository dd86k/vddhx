/// User structure scripts: found in the config folder, compiled on each open.
/// Authors: dd86k <dd@dax.moe>
module dsl.load;

import std.algorithm.searching : startsWith;
import std.algorithm.sorting : sort;
import std.ascii : isAlphaNum, toLower;
import std.file : dirEntries, exists, isDir, readText, SpanMode;
import std.format : format;
import std.path : baseName, buildPath, dirName;

import os.path : getUserConfigFolder;

import dsl.ast : Script;
import dsl.lexer : ScriptError;
import dsl.parser : dsl_compile;
import dsl.run : Detection, dsl_probe, ScriptStructure;
import structure : IStructure, StructureReadFn;

/// Structure script file extension.
enum string DSL_EXT = ".vds";

/// Scripts shipped with vddhx, by file name, in listing order.
immutable string[2][] DSL_EXAMPLES = [
    [ "png.vds",  import("png.vds") ],
    [ "jpeg.vds", import("jpeg.vds") ],
    [ "gif.vds",  import("gif.vds") ],
    [ "zip.vds",  import("zip.vds") ],
    [ "riff.vds", import("riff.vds") ],
    [ "elf.vds",  import("elf.vds") ],
    [ "pe.vds",   import("pe.vds") ],
    [ "mz.vds",   import("mz.vds") ],
    [ "bmp.vds",  import("bmp.vds") ],
];

/// Shipped scripts, compiled.
Script[] dsl_bundled()
{
    Script[] scripts;
    foreach (ref immutable string[2] e; DSL_EXAMPLES)
    {
        try
            scripts ~= dsl_compile(e[1], e[0]);
        catch (Exception x) // tests keep them compiling
            continue;
    }
    return scripts;
}

/// Names of the shipped formats, for messages: "PNG, JPEG, ...".
string dsl_formats()
{
    static string names;
    if (names is null)
    {
        foreach (Script s; dsl_bundled())
            names ~= names.length ? ", " ~ s.name : s.name;
    }
    return names;
}

/// Source of the example script for format `name`, or null.
string dsl_example(string name)
{
    foreach (ref immutable string[2] e; DSL_EXAMPLES)
    {
        try
        {
            if (dsl_compile(e[1], e[0]).name == name)
                return e[1];
        }
        catch (Exception x) // tests keep them compiling
            continue;
    }
    return null;
}

/// Free path in `dir` for a script of format `name`: "name.vds", else
/// "name-2.vds" and so on.
string dsl_new_path(string dir, string name)
{
    char[] base;
    foreach (char c; name)
    {
        if (isAlphaNum(c))
            base ~= toLower(c);
        else if (base.length && base[$ - 1] != '-')
            base ~= '-';
    }
    while (base.length && base[$ - 1] == '-')
        base.length--;
    if (base.length == 0)
        base = "structure".dup;

    string path = buildPath(dir, base ~ DSL_EXT);
    for (uint n = 2; exists(path); ++n)
        path = buildPath(dir, format("%s-%u%s", base, n, DSL_EXT));
    return path;
}

/// User structure script folder, or null.
string dsl_dir()
{
    string dir = getUserConfigFolder();
    return dir ? buildPath(dir, "vddhx", "structures") : null;
}

/// Scripts in `dir` by file name, compiled, libraries left out. Each that
/// fails adds "file:line:col: message" to `errors`.
Script[] dsl_load(string dir, ref string[] errors)
{
    if (dir is null || exists(dir) == false || isDir(dir) == false)
        return null;

    string[] paths;
    try
    {
        foreach (string path; dirEntries(dir, "*" ~ DSL_EXT, SpanMode.shallow))
            paths ~= path;
    }
    catch (Exception e)
    {
        errors ~= format("%s: %s", dir, e.msg);
        return null;
    }
    sort(paths);

    Script[] scripts;
    foreach (string path; paths)
    {
        string name = baseName(path);
        try
        {
            Script s = dsl_compile(readText(path), name, dir);
            s.path = path;
            if (s.name)
                scripts ~= s;
        }
        catch (ScriptError e)
            errors ~= format("%s:%u:%u: %s", name, e.line, e.col, e.msg);
        catch (Exception e)
            errors ~= format("%s: %s", name, e.msg);
    }
    return scripts;
}

/// Structure from the script in `dir` closest to the `size` bytes `read`
/// gives, or null. Compile failures go to `errors`.
IStructure dsl_detect(StructureReadFn read, long size, ref string[] errors, string dir = dsl_dir())
{
    return closest(dsl_load(dir, errors), read, size);
}

/// Ditto, from the shipped scripts.
IStructure dsl_detect_bundled(StructureReadFn read, long size)
{
    return closest(dsl_bundled(), read, size);
}

/// Structure from the one of `scripts` closest to the `size` bytes `read`
/// gives, the first on a tie, or null if none matches.
private IStructure closest(Script[] scripts, StructureReadFn read, long size)
{
    Detection best;
    Script found;
    foreach (Script s; scripts)
    {
        Detection d = dsl_probe(s, read, size);
        if (d.matches && d.beats(best))
        {
            best = d;
            found = s;
        }
    }
    return found ? new ScriptStructure(found) : null;
}

/// Scripts a document can use: those in `dir` by file name, then the shipped
/// ones no user script shares a name with. `user` gets how many came from
/// `dir`, compile failures go to `errors`.
Script[] dsl_choices(ref string[] errors, out size_t user, string dir = dsl_dir())
{
    Script[] scripts = dsl_load(dir, errors);
    user = scripts.length;
    foreach (Script s; dsl_bundled())
    {
        bool taken;
        foreach (Script u; scripts[0 .. user])
            taken = taken || u.name == s.name;
        if (taken == false)
            scripts ~= s;
    }
    return scripts;
}

unittest
{
    import std.file : mkdirRecurse, remove, rmdirRecurse, tempDir, write;
    import structure : structure_reader_for;

    string dir = buildPath(tempDir(), "vddhx-dsl-load-test");
    mkdirRecurse(dir);
    scope (exit)
        rmdirRecurse(dir);

    write(buildPath(dir, "a.vds"), "structure \"A\" : le; detect `utf8:AA`; u8[$] rest;");
    write(buildPath(dir, "b.vds"), "structure \"B\" : le; detect `utf8:A ?`; u8[$] rest;");
    write(buildPath(dir, "bad.vds"), "structure \"Bad\" : le;\ndetect `utf8:Z`;\n  u32 x == y;");
    write(buildPath(dir, "skip.txt"), "not a script");

    string[] errors;
    /// Structure detected for a file of `text` with the scripts in `folder`.
    IStructure detect(string text, string folder)
    {
        return dsl_detect(structure_reader_for(cast(ubyte[]) text.dup), text.length, errors, folder);
    }
    /// Ditto, with the shipped scripts.
    IStructure shipped(string text)
    {
        return dsl_detect_bundled(structure_reader_for(cast(ubyte[]) text.dup), text.length);
    }

    IStructure s = detect("AAAA", dir);
    assert(s !is null && s.name() == "A");
    assert(errors == [ "bad.vds:3:12: unknown name 'y'" ], errors[0]);

    errors = null;
    s = detect("ABBB", dir);
    assert(s !is null && s.name() == "B");
    assert(detect("ZZZZ", dir) is null);
    assert(detect("AAAA", null) is null);

    assert(dsl_new_path(dir, "My Format!") == buildPath(dir, "my-format.vds"));
    assert(dsl_new_path(dir, "A") == buildPath(dir, "a-2.vds"));
    assert(dsl_new_path(dir, "??") == buildPath(dir, "structure.vds"));
    assert(dsl_example("PNG").length);
    assert(dsl_example("nope") is null);
    assert(dsl_formats() == "PNG, JPEG, GIF, ZIP, RIFF, ELF, PE, MZ, BMP", dsl_formats());
    assert(shipped("\x89PNG\r\n\x1a\n").name() == "PNG");
    assert(shipped("\x7fELF").name() == "ELF");
    assert(shipped("BM").name() == "BMP");
    assert(shipped("GIF89a").name() == "GIF");
    assert(shipped("plain text") is null);

    // The closest one wins: more detects passed, then more fixed bytes.
    write(buildPath(dir, "e.vds"), "structure \"E\" : le; detect `utf8:M`; u8[$] rest;");
    write(buildPath(dir, "f.vds"), "structure \"F\" : le; detect `utf8:M ? ?`; u8[$] rest;");
    write(buildPath(dir, "g.vds"), "structure \"G\" : le; detect `utf8:MO`; u8[$] rest;");
    write(buildPath(dir, "h.vds"), "structure \"H\" : le; detect `utf8:M`; u8[2] a; u8 b; detect b == 'K'; u8[$] rest;");
    assert(detect("MOVE", dir).name() == "G");
    assert(detect("MAKE", dir).name() == "H");
    assert(detect("MAZE", dir).name() == "E"); // a tie, by file name
    foreach (string file; [ "e.vds", "f.vds", "g.vds", "h.vds" ])
        remove(buildPath(dir, file));

    // Libraries are imported, not detected. A fault in one names its file.
    write(buildPath(dir, "lib.vds"), "struct Div {\n  u8 z;\n  u8[8 / z] d;\n}");
    write(buildPath(dir, "c.vds"), "structure \"C\" : le; detect `utf8:C`; import \"lib.vds\"; u8 c; Div div;");
    errors = null;
    s = detect("C", dir);
    assert(s !is null && s.name() == "C" && errors.length == 1, errors[0]); // bad.vds
    assert(detect("S", dir) is null);

    import structure : structure_test_bind;
    ScriptStructure run = cast(ScriptStructure) s;
    structure_test_bind(run, [ 'C', 0, 1, 2 ]);
    uint line, col;
    assert(run.fault(line, col) == "lib.vds:3:8: division by zero" && line == 0, run.fault(line, col));

    // No detect: never detected, still offered. A user PNG hides the shipped one.
    write(buildPath(dir, "d.vds"), "structure \"Firmware\" : le; u8[$] all;");
    write(buildPath(dir, "png.vds"), "structure \"PNG\" : be; u8[$] all;");
    errors = null;
    assert(detect("\0\0\0\0", dir) is null);
    string names;
    size_t user;
    foreach (Script c; dsl_choices(errors, user, dir))
        names ~= c.name ~ "/" ~ c.file ~ " ";
    assert(names == "A/a.vds B/b.vds C/c.vds Firmware/d.vds PNG/png.vds "
        ~ "JPEG/jpeg.vds GIF/gif.vds ZIP/zip.vds RIFF/riff.vds ELF/elf.vds PE/pe.vds MZ/mz.vds BMP/bmp.vds ", names);
    assert(user == 5);
}

/// Pick that means no structure, see dsl_picked.
enum string DSL_PICK_NONE = "none";
/// Prefix of a pick naming a shipped script, its format name after it.
enum string DSL_PICK_SHIPPED = "shipped:";

/// Pick naming `s`: its file, else DSL_PICK_SHIPPED and its name for a
/// shipped one, null for an unsaved script.
string dsl_pick_of(Script s)
{
    if (s.path.length)
        return s.path;
    foreach (ref immutable string[2] e; DSL_EXAMPLES)
        if (e[0] == s.file)
            return DSL_PICK_SHIPPED ~ s.name;
    return null;
}

/// Script `pick` names, compiled, or null for DSL_PICK_NONE. Throws if its
/// file is gone, holds a library or doesn't compile.
Script dsl_picked(string pick)
{
    if (pick == DSL_PICK_NONE)
        return null;
    if (pick.startsWith(DSL_PICK_SHIPPED))
    {
        string name = pick[DSL_PICK_SHIPPED.length .. $];
        foreach (Script s; dsl_bundled())
            if (s.name == name)
                return s;
        throw new Exception(format("no shipped %s script", name));
    }
    string name = baseName(pick);
    Script s;
    try
        s = dsl_compile(readText(pick), name, dirName(pick));
    catch (ScriptError e)
        throw new Exception(format("%s:%u:%u: %s", name, e.line, e.col, e.msg));
    if (s.name is null)
        throw new Exception(format("%s is a library, not a structure", name));
    s.path = pick;
    return s;
}

unittest
{
    import std.exception : assertThrown;
    import std.file : mkdirRecurse, rmdirRecurse, tempDir, write;

    string dir = buildPath(tempDir(), "vddhx-dsl-pick-test");
    mkdirRecurse(dir);
    scope (exit)
        rmdirRecurse(dir);
    string path = buildPath(dir, "rom.vds");
    write(path, "structure \"Boot ROM\" : le; u8[$] all;");

    Script s = dsl_picked(path);
    assert(s.name == "Boot ROM" && s.path == path && dsl_pick_of(s) == path);
    Script png = dsl_picked(DSL_PICK_SHIPPED ~ "PNG");
    assert(png.name == "PNG" && dsl_pick_of(png) == "shipped:PNG");
    assert(dsl_picked(DSL_PICK_NONE) is null);
    assertThrown(dsl_picked(DSL_PICK_SHIPPED ~ "Nope"));
    assertThrown(dsl_picked(buildPath(dir, "gone.vds")));
    write(path, "struct L { u8 a; }");
    assertThrown(dsl_picked(path)); // a library
}
