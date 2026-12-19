/// Structure scripts picked for files, kept beside .vddhxrc so the next open
/// shows the same one. Read again before each write, as recent files are.
/// Authors: dd86k <dd@dax.moe>
module picks;

import std.algorithm.searching : any;
import std.array : join;
import std.file : exists, mkdirRecurse, readText, rename, write;
import std.path : absolutePath, buildNormalizedPath, buildPath, dirName, filenameCmp;
import std.string : indexOf, lineSplitter;

import ddlogger;
import os.path : getUserConfigFolder;
import preferences : prefs;

/// Most files kept.
enum size_t PICKS_MAX = 200;

/// File one pick is for and the script it names, see dsl_picked.
struct StructurePick
{
    string file;   /// absolute path of the file
    string script; /// what dsl_picked reads
}

/// Set the picks file, after prefs_load. Without a config folder, picks live
/// in memory only, so scripted runs never write it.
void picks_load()
{
    string dir = getUserConfigFolder();
    if (dir is null)
        return;
    filePath = buildPath(dir, "vddhx", "structure-picks");
}

/// Script picked for `file`, or null.
string pick_of(string file)
{
    if (file.length == 0)
        return null;
    if (filePath)
        cast(void) picks_read(filePath, list);
    string key = picks_key(file);
    foreach (ref const StructurePick p; list)
        if (filenameCmp(p.file, key) == 0)
            return p.script;
    return null;
}

/// Remember `script` for `file`, newest first. Does nothing with
/// `recent-files off`, as it also tells which files were opened.
void pick_set(string file, string script)
{
    if (prefs.recent == false || file.length == 0 || script.length == 0 ||
        (file ~ script).any!(c => c == '\n' || c == '\r' || c == '\t'))
        return;
    picks_update((ref StructurePick[] l) { picks_push(l, StructurePick(picks_key(file), script)); });
}

/// Forget the pick for `file`, so detection decides again.
void pick_forget(string file)
{
    if (file.length == 0)
        return;
    string key = picks_key(file);
    picks_update((ref StructurePick[] l) {
        StructurePick[] kept;
        foreach (ref const StructurePick p; l)
            if (filenameCmp(p.file, key) != 0)
                kept ~= p;
        l = kept;
    });
}

private:

/// Picks, newest first.
__gshared StructurePick[] list;
/// Picks file, null to keep them in memory.
__gshared string filePath;

/// Apply `change` to the picks as the file has them now, then write them back.
/// Errors are logged.
void picks_update(scope void delegate(ref StructurePick[]) change)
{
    if (filePath)
        cast(void) picks_read(filePath, list);
    change(list);
    if (filePath is null)
        return;
    string[] lines;
    foreach (ref const StructurePick p; list)
        lines ~= p.file ~ "\t" ~ p.script;
    try
    {
        mkdirRecurse(dirName(filePath));
        // Write via temp file to avoid partial writes.
        string tmp = filePath ~ ".tmp";
        write(tmp, lines.length ? join(lines, "\n") ~ "\n" : "");
        rename(tmp, filePath);
    }
    catch (Exception e)
        logWarning("%s: %s", filePath, e.msg);
}

/// `file` made absolute and normalized, or as is if that fails.
string picks_key(string file)
{
    try
        return buildNormalizedPath(absolutePath(file));
    catch (Exception)
        return file;
}

/// Read the picks at `path` into `into`, empty if the file is missing. Lines
/// are "file<TAB>script", others are skipped.
/// Returns: False if it could not be read, leaving `into` as it was.
bool picks_read(string path, ref StructurePick[] into)
{
    string text;
    try
    {
        if (exists(path) == false)
        {
            into = null;
            return true;
        }
        text = readText(path);
    }
    catch (Exception e)
    {
        logWarning("%s: %s", path, e.msg);
        return false;
    }

    StructurePick[] read;
    foreach (string line; text.lineSplitter)
    {
        ptrdiff_t tab = line.indexOf('\t');
        if (tab <= 0 || tab + 1 == line.length || read.length == PICKS_MAX)
            continue;
        string file = line[0 .. tab];
        if (read.any!(p => filenameCmp(p.file, file) == 0) == false)
            read ~= StructurePick(file, line[tab + 1 .. $]);
    }
    into = read;
    return true;
}

/// Put `pick` first in `l`, dropping its file's other pick and the oldest past
/// PICKS_MAX.
void picks_push(ref StructurePick[] l, StructurePick pick)
{
    StructurePick[] next = [ pick ];
    foreach (ref const StructurePick p; l)
        if (next.length < PICKS_MAX && filenameCmp(p.file, pick.file) != 0)
            next ~= p;
    l = next;
}

unittest
{
    StructurePick[] l;
    picks_push(l, StructurePick("/a", "x.vds"));
    picks_push(l, StructurePick("/b", "none"));
    picks_push(l, StructurePick("/a", "y.vds"));
    assert(l == [ StructurePick("/a", "y.vds"), StructurePick("/b", "none") ]);
    foreach (int i; 0 .. PICKS_MAX + 5)
        picks_push(l, StructurePick([ cast(char) ('a' + i % 26), cast(char) ('a' + i / 26) ].idup, "none"));
    assert(l.length == PICKS_MAX);
}

unittest
{
    import std.file : deleteme, remove;

    string path = deleteme ~ ".picks";
    scope (exit)
        if (exists(path))
            remove(path);

    StructurePick[] l = [ StructurePick("/old", "none") ];
    assert(picks_read(path, l) && l.length == 0);

    write(path, "/one\t/s/a.vds\nbroken\n\n/two\tshipped:PNG\r\n/one\tnone\n");
    assert(picks_read(path, l));
    assert(l == [ StructurePick("/one", "/s/a.vds"), StructurePick("/two", "shipped:PNG") ]);
}

unittest
{
    string saved = filePath;
    StructurePick[] kept = list;
    bool recent = prefs.recent;
    scope (exit)
    {
        filePath = saved;
        list = kept;
        prefs.recent = recent;
    }
    filePath = null;
    list = null;

    prefs.recent = true;
    pick_set("/f/rom.bin", "/s/rom.vds");
    assert(pick_of("/f/rom.bin") == "/s/rom.vds" && pick_of("/f/other.bin") is null);
    pick_set("/f/rom.bin", "none");
    assert(pick_of("/f/rom.bin") == "none" && list.length == 1);
    pick_forget("/f/rom.bin");
    assert(pick_of("/f/rom.bin") is null && list.length == 0);
    prefs.recent = false;
    pick_set("/f/new.bin", "none");
    assert(pick_of("/f/new.bin") is null);
}
