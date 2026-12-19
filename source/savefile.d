/// Replace files through a temp file beside them, so a failed or canceled
/// write leaves the old file untouched.
/// Authors: dd86k <dd@dax.moe>
module savefile;

import std.file : exists, remove, rename;
import std.stdio : File;

/// Temp file suffix. Same folder as the target so the rename stays atomic.
enum string SAVEFILE_SUFFIX = ".vddhx-tmp";

/// Replace `path` with `data`. Throws on failure, the temp file removed.
void savefile_write(string path, const(void)[] data)
{
    savefile_stream(path, (ref File f) {
        f.rawWrite(data);
        return true;
    });
}

/// Replace `path` with what `fill` writes. False if `fill` returns false
/// (canceled), `path` untouched. Throws on failure, the temp file removed.
bool savefile_stream(string path, scope bool delegate(ref File) fill)
{
    string tmp = path ~ SAVEFILE_SUFFIX;
    scope(failure)
    {
        try { if (exists(tmp)) remove(tmp); }
        catch (Exception) {} // best effort, the original error goes up
    }

    bool done;
    {
        File f = File(tmp, "wb");
        scope(exit) f.close(); // flushes, throws on a failed write
        done = fill(f);
    }
    if (done == false)
    {
        remove(tmp);
        return false;
    }
    rename(tmp, path);
    return true;
}

unittest
{
    import std.file : deleteme, read;

    string path = deleteme ~ ".savefile";
    scope(exit) if (exists(path)) remove(path);

    savefile_write(path, "first");
    assert(read(path) == "first");
    savefile_write(path, "second");
    assert(read(path) == "second");
    assert(exists(path ~ SAVEFILE_SUFFIX) == false);

    // Canceled: old content stays, no temp file left
    assert(savefile_stream(path, (ref File f) { f.rawWrite("partial"); return false; }) == false);
    assert(read(path) == "second");
    assert(exists(path ~ SAVEFILE_SUFFIX) == false);

    // Thrown: same
    bool threw;
    try
        savefile_stream(path, delegate bool(ref File f) { f.rawWrite("partial"); throw new Exception("boom"); });
    catch (Exception)
        threw = true;
    assert(threw);
    assert(read(path) == "second");
    assert(exists(path ~ SAVEFILE_SUFFIX) == false);
}
