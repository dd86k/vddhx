/// User structure scripts: found in the config folder, compiled on each open.
/// Authors: dd86k <dd@dax.moe>
module dsl.load;

import std.algorithm.sorting : sort;
import std.file : dirEntries, exists, isDir, readText, SpanMode;
import std.format : format;
import std.path : baseName, buildPath;

import os.path : getUserConfigFolder;

import dsl.ast : Script;
import dsl.lexer : ScriptError;
import dsl.parser : dsl_compile;
import dsl.run : dsl_matches, ScriptStructure;
import structure : IStructure;

/// Structure script file extension.
enum string DSL_EXT = ".vds";

/// User structure script folder, or null.
string dsl_dir()
{
    string dir = getUserConfigFolder();
    return dir ? buildPath(dir, "vddhx", "structures") : null;
}

/// Scripts in `dir` by file name, compiled. Each that fails adds
/// "file:line:col: message" to `errors`.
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
            scripts ~= dsl_compile(readText(path), name);
        catch (ScriptError e)
            errors ~= format("%s:%u:%u: %s", name, e.line, e.col, e.msg);
        catch (Exception e)
            errors ~= format("%s: %s", name, e.msg);
    }
    return scripts;
}

/// Structure from the first script in `dir` whose detect patterns match the
/// opening bytes `head`, or null. Compile failures go to `errors`.
IStructure dsl_detect(const(ubyte)[] head, ref string[] errors, string dir = dsl_dir())
{
    foreach (Script s; dsl_load(dir, errors))
        if (dsl_matches(s, head))
            return new ScriptStructure(s);
    return null;
}

unittest
{
    import std.file : mkdirRecurse, remove, rmdirRecurse, tempDir, write;

    string dir = buildPath(tempDir(), "vddhx-dsl-load-test");
    mkdirRecurse(dir);
    scope (exit)
        rmdirRecurse(dir);

    write(buildPath(dir, "a.vds"), "structure \"A\" : le; detect `utf8:AA`; u8[$] rest;");
    write(buildPath(dir, "b.vds"), "structure \"B\" : le; detect `utf8:A ?`; u8[$] rest;");
    write(buildPath(dir, "bad.vds"), "structure \"Bad\" : le;\ndetect `utf8:Z`;\n  u32 x == y;");
    write(buildPath(dir, "skip.txt"), "not a script");

    string[] errors;
    IStructure s = dsl_detect(cast(const(ubyte)[]) "AAAA", errors, dir);
    assert(s !is null && s.name() == "A");
    assert(errors == [ "bad.vds:3:12: unknown name 'y'" ], errors[0]);

    errors = null;
    s = dsl_detect(cast(const(ubyte)[]) "ABBB", errors, dir);
    assert(s !is null && s.name() == "B");
    assert(dsl_detect(cast(const(ubyte)[]) "ZZZZ", errors, dir) is null);
    assert(dsl_detect(cast(const(ubyte)[]) "AAAA", errors, null) is null);
}
