/// Recently opened files, newest first, kept in a file beside .vddhxrc.
///
/// Every change reads the file again before writing it, so windows open at
/// once add to one list. With `recent-files off` nothing is added and the list
/// is hidden, but the file is left alone.
/// Authors: dd86k <dd@dax.moe>
module recent;

import std.algorithm.searching : any, startsWith;
import std.array : join;
import std.file : exists, mkdirRecurse, readText, rename, write;
import std.path : absolutePath, buildNormalizedPath, buildPath, dirName, filenameCmp;
import std.string : lineSplitter;

import ddlogger;
import os.path : getHomeFolder, getUserConfigFolder;
import preferences : prefs;

/// Most files kept.
enum size_t RECENT_MAX = 20;

/// Read the list, after prefs_load. Until then, or without a config folder, the
/// list lives in memory only, so scripted runs never write it.
void recent_load()
{
    string dir = getUserConfigFolder();
    if (dir is null)
        return;
    filePath = buildPath(dir, "vddhx", "recent-files");
    cast(void) recent_read(filePath, list);
    ++changes;
}

/// Recent files, newest first, empty with `recent-files off`.
const(string)[] recent_files()
{
    return prefs.recent ? list : null;
}

/// Number of files kept, shown or not.
size_t recent_count()
{
    return list.length;
}

/// Bumped on every change to the list.
uint recent_stamp()
{
    return changes;
}

/// `path` for display, `~` for the home folder outside Windows.
string recent_label(string path)
{
    version (Windows)
        return path;
    else
    {
        string home = getHomeFolder();
        if (home.length > 1 && path.length > home.length && path.startsWith(home) &&
            path[home.length] == '/')
            return "~" ~ path[home.length .. $];
        return path;
    }
}

/// Put `path` first, made absolute. Does nothing with `recent-files off`.
void recent_add(string path)
{
    if (prefs.recent == false || path.length == 0 || path.any!(c => c == '\n' || c == '\r'))
        return;
    string key;
    try
        key = buildNormalizedPath(absolutePath(path));
    catch (Exception)
        key = path;
    recent_update((ref string[] l) { recent_push(l, key); });
}

/// Forget every file, whatever the setting.
void recent_clear()
{
    recent_update((ref string[] l) { l = null; });
}

private:

/// Files, newest first.
__gshared string[] list;
/// List file, null to keep the list in memory.
__gshared string filePath;
/// See recent_stamp.
__gshared uint changes;

/// Apply `change` to the list as the file has it now, then write it back.
/// Errors are logged.
void recent_update(scope void delegate(ref string[]) change)
{
    if (filePath)
        cast(void) recent_read(filePath, list);
    change(list);
    ++changes;
    if (filePath is null)
        return;
    try
    {
        mkdirRecurse(dirName(filePath));
        // Write via temp file to avoid partial writes.
        string tmp = filePath ~ ".tmp";
        write(tmp, list.length ? join(list, "\n") ~ "\n" : "");
        rename(tmp, filePath);
    }
    catch (Exception e)
        logWarning("%s: %s", filePath, e.msg);
}

/// Read the list at `path` into `into`, empty if the file is missing.
/// Returns: False if it could not be read, leaving `into` as it was.
bool recent_read(string path, ref string[] into)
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

    string[] read;
    foreach (string line; text.lineSplitter)
        if (line.length)
            recent_append(read, line);
    into = read;
    return true;
}

/// Put `path` first in `l`, dropping its other entries and the oldest past
/// RECENT_MAX.
void recent_push(ref string[] l, string path)
{
    string[] next = [ path ];
    foreach (string p; l)
        if (next.length < RECENT_MAX && filenameCmp(p, path) != 0)
            next ~= p;
    l = next;
}

/// Add `path` last in `l`, unless already in it or full.
void recent_append(ref string[] l, string path)
{
    if (l.length >= RECENT_MAX || l.any!(p => filenameCmp(p, path) == 0))
        return;
    l ~= path;
}

unittest
{
    string[] l;
    recent_push(l, "/a");
    recent_push(l, "/b");
    recent_push(l, "/a");
    assert(l == [ "/a", "/b" ]);

    foreach (int i; 0 .. 30)
        recent_push(l, [ cast(char) ('c' + i) ].idup);
    assert(l.length == RECENT_MAX);
    assert(l[0] == [ cast(char) ('c' + 29) ]);

    string[] r;
    recent_append(r, "/x");
    recent_append(r, "/x");
    recent_append(r, "/y");
    assert(r == [ "/x", "/y" ]);
}

unittest
{
    import std.file : deleteme, remove;

    string path = deleteme ~ ".recent";
    scope (exit)
        if (exists(path))
            remove(path);

    string[] l = [ "/old" ];
    assert(recent_read(path, l) && l.length == 0);

    write(path, "/one\n\n/two\r\n/one\n");
    assert(recent_read(path, l));
    assert(l == [ "/one", "/two" ]);
}
