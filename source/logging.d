/// Log destinations: stderr when there is one, a per-session file, and SDL's own
/// messages (and dentrite's) folded into both.
/// Authors: dd86k <dd@dax.moe>
module logging;

import std.conv : to;
import std.file : exists, mkdirRecurse, rename;
import std.format : format;
import std.path : buildPath, dirName;
import std.string : fromStringz;
import std.system : os;

import dentrite.c.sdl : SDL_GetVersion, SDL_LogPriority, SDL_SetLogPriorities;
import dentrite.log : Severity, setLogSink;

import about : VERSION, COMPILER;
import ddlogger;
import os.path : getHomeFolder, getUserConfigFolder;

private enum string APPNAME = "vddhx";
private enum string FILENAME = "vddhx.log";

private __gshared string logFolder;

/// Set the level mask, open the log file, log the basics for bug reports.
/// Add console appenders first so a file open failure can be reported.
void logging_init(LogLevel levels, bool file)
{
    logSetLevels(levels);
    string path = file ? openFile(levels) : null;
    logInfo("vddhx %s, built with %s, on %s", VERSION, COMPILER, platform());
    if (path)
        logInfo("logging to %s", path);
}

/// Folder holding the session's log, null when it is not logging to a file.
string logging_folder()
{
    return logFolder;
}

/// Route SDL's messages, and dentrite's, through ddlogger. Before the window.
void logging_sdl(LogLevel levels)
{
    setLogSink(&onLog);
    // SDL filters by its own priorities before the hook ever sees a message.
    if ((levels & LogLevel.trace) != 0)
        SDL_SetLogPriorities(SDL_LogPriority.verbose);
    logInfo("SDL %s", versionText(SDL_GetVersion()));
}

/// Start this session's log file with mask `levels`, its path or null. The last
/// one is kept as .old so a crash log survives relaunch.
private string openFile(LogLevel levels)
{
    string base = stateFolder();
    if (base is null)
        return null;
    string path = buildPath(base, APPNAME, FILENAME);

    try
    {
        mkdirRecurse(dirName(path));
        if (exists(path))
            rename(path, path ~ ".old");
    }
    catch (Exception e) // Windows: another instance holds it, share it
        logDebug("%s: %s", path, e.msg);

    try
    {
        FileAppender appender = new FileAppender(path);
        appender.setLevels(levels);
        logAddAppender(appender);
    }
    catch (Exception e)
    {
        logWarning("%s: %s", path, e.msg);
        return null;
    }
    logFolder = dirName(path);
    return path;
}

/// Folder for logs, or null. XDG: under state, not config.
private string stateFolder()
{
    version (Windows)
        return getUserConfigFolder();
    else
    {
        import std.path : buildPath, isAbsolute;
        import std.process : environment;

        string xdg = environment.get("XDG_STATE_HOME");
        if (xdg.length && isAbsolute(xdg)) // XDG spec: ignore relative paths
            return xdg;
        string home = getHomeFolder();
        return home ? buildPath(home, ".local", "state") : null;
    }
}

/// OS name, release and machine, or the OS alone.
private string platform()
{
    version (Posix)
    {
        import core.sys.posix.sys.utsname : utsname, uname;

        utsname u;
        if (uname(&u) == 0)
            return format("%s %s %s", u.sysname.ptr.fromStringz,
                u.release.ptr.fromStringz, u.machine.ptr.fromStringz);
    }
    return to!string(os);
}

/// SDL version number `v` as major.minor.patch.
private string versionText(int v)
{
    return format("%d.%d.%d", v / 1_000_000, v / 1_000 % 1_000, v % 1_000);
}

/// Message from dentrite or SDL, `from` naming which, on any thread.
private void onLog(Severity severity, string from, const(char)[] text) nothrow
{
    final switch (severity)
    {
    case Severity.critical: logCritical("%s: %s", from, text); break;
    case Severity.error:    logError("%s: %s", from, text); break;
    case Severity.warning:  logWarning("%s: %s", from, text); break;
    case Severity.info:     logInfo("%s: %s", from, text); break;
    case Severity.debug_:   logDebug("%s: %s", from, text); break;
    case Severity.trace:    logTrace("%s: %s", from, text); break;
    }
}
