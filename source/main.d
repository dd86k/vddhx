/// Entry point: command line, logging, preferences, then the window.
/// Authors: dd86k <dd@dax.moe>
module main;

import core.time : MonoTime, Duration;
import std.algorithm.sorting : sort;
import std.conv : to;
import std.getopt : getopt, GetoptResult;
import std.stdio : writefln;
import std.string : split;

import ddlogger;
import dentrite.backend.software : SoftwareRenderer;
import dentrite.draw : DrawList;
import dentrite.geom : Point;
import dentrite.headless : HeadlessPlatform;
import dentrite.host : Host, LibraryStyles;
import dentrite.node : PaintContext;
import dentrite.platform : RendererKind, TouchSizes;
import dentrite.signals;
import dentrite.text : FontFile, FontKind;
import dentrite.theme : Theme;
import dentrite.window;

import cli : HELP, VERSION_TEXT, cli_print;
version (Windows) import cli : console_attach;
import elevate : ELEVATE_ARG, elevate_helper;
import hexgrid;
import hexview;
import icon : icon_apply;
import logging : logging_init, logging_sdl;
import preferences : prefs_load;
import picks : picks_load;
import recent : recent_load;
import bindings : bind_defaults;
import theme : theme_defaults, theme_use;
import ui;
import ui.crumbs : CrumbStyle;
import ui.host : hostFonts, host_builtin, host_init, host_set_builtin;
import ui.shell : shell_build, shell_grid;
version (Screenshots)
{
    import ui.keys : keys_run;
    import ui.shots : ShotSet, shots_run;
}

/// Embedded font of each slot: Inter for the UI, DejaVu Sans Mono for the hex panel.
private immutable immutable(ubyte)[][FontKind.max + 1] embeddedFonts = [
    FontKind.ui:       cast(immutable(ubyte)[]) import("Inter-Regular.otf"),
    FontKind.uiStrong: cast(immutable(ubyte)[]) import("Inter-SemiBold.otf"),
    FontKind.mono:     cast(immutable(ubyte)[]) import("DejaVuSansMono.ttf"),
];

/// Window options shared by the window and the headless host.
WindowOptions options(int width, int height)
{
    WindowOptions o;
    o.title = "vddhx";
    o.width = width;
    o.height = height;
    o.minWidth = 640;
    o.minHeight = 480;
    foreach (size_t i, immutable(ubyte)[] data; embeddedFonts)
        o.fontFiles[i] = FontFile(data: data);
    o.systemFallbacks = host_builtin() == false;
    o.accessibility = true;
    o.touchSizes = TouchSizes.follow;
    o.checkTheme = (Theme t) { t.check!(LibraryStyles, HexStyle, CrumbStyle)(); };
    return o;
}

/// Headless host of `w` by `h` drawing in software, for shots and timings.
Host headless(int w, int h)
{
    return new Host(new HeadlessPlatform(w, h), new SoftwareRenderer, options(w, h));
}

/// Prefs, theme and the first tabs on `host`: `paths`, or a scratch buffer.
/// `themeName` replaces the prefs' theme when set.
void start(Host host, string[] paths, string themeName)
{
    hostFonts = embeddedFonts;
    host_init(host);
    ui_theme_apply();
    if (themeName.length && theme_use(themeName) == false)
        logWarning("no theme %s", themeName);
    ui_zoom(0);
    ui_fonts(false);
    ui_init();
    foreach (string path; paths)
        ui_open(path);
}

/// Writes one headless frame of the shell to `path`.
void shot(string path, int w, int h, string[] paths, string themeName)
{
    Host host = headless(w, h);
    scope (exit)
        host.close();
    hexMapWait = true; // complete minimap, independent of disk timing
    start(host, paths, themeName);
    scope Scope root = effectScope(() { host.setRoot(shell_build(host)); });
    host.setFocus(shell_grid());
    host.frame();
    host.screenshotPath = path;
    host.requestFrame();
    host.frame();
    writefln("%s: %dx%d", path, w, h);
}

version (Screenshots)
/// Runs the key checks, or writes the screenshot `set` to `shots`, on a
/// headless host of `w` by `h`. 1 if a step failed.
int scripted(int w, int h, string shots, ShotSet set)
{
    Host host = headless(w, h);
    scope (exit)
        host.close();
    hexMapWait = true; // complete minimap, independent of disk timing
    uiConfirmAuto = ConfirmAuto.discard; // the native prompt would block
    bind_defaults();
    theme_defaults();
    start(host, null, null);
    scope Scope root = effectScope(() { host.setRoot(shell_build(host)); });
    host.setFocus(shell_grid());
    host.frame();
    return shots.length ? shots_run(host, shots, set) : keys_run(host);
}

/// Prints hex panel paint and full headless frame times while scrolling, at
/// 1080p and 4K.
void bench(string[] paths)
{
    enum int FRAMES = 120;
    bool started;
    foreach (int[2] wh; [[1920, 1080], [3840, 2160]])
    {
        Host host = headless(wh[0], wh[1]);
        scope (exit)
            host.close();
        if (started)
            host_init(host);
        else
            start(host, paths, null);
        started = true;
        scope Scope root = effectScope(() { host.setRoot(shell_build(host)); });
        host.setFocus(shell_grid());
        host.frame();
        HexGrid grid = shell_grid();
        HexView* v = grid.view;

        // Paint alone: the draw list the UI thread builds per changed frame.
        Duration[] paints, frames;
        DrawList list;
        foreach (int i; 0 .. FRAMES)
        {
            hex_set_top(*v, i * 3);
            list.clear();
            PaintContext ctx = { list: &list, clip: grid.bounds, tree: grid.tree };
            MonoTime t0 = MonoTime.currTime;
            grid.paint(ctx, grid.bounds.pos);
            paints ~= MonoTime.currTime - t0;
        }
        size_t cmds = list.cmds.length;

        // Whole frames: layout, paint, software raster.
        foreach (int i; 0 .. FRAMES / 4)
        {
            host.injectWheel(grid.bounds.pos + Point(100, 100), 48);
            MonoTime t0 = MonoTime.currTime;
            host.frame();
            frames ~= MonoTime.currTime - t0;
        }

        writefln("%dx%d: %s columns, %s draw commands", wh[0], wh[1], v.columns, cmds);
        writefln("  paint    median %s  p95 %s", median(paints), p95(paints));
        writefln("  frame    median %s  p95 %s (software renderer)", median(frames), p95(frames));
    }
}

/// Middle of `t`, sorted in place.
Duration median(Duration[] t)
{
    sort(t);
    return t[$ / 2];
}

/// 95th percentile of `t`, sorted in place.
Duration p95(Duration[] t)
{
    sort(t);
    return t[t.length * 95 / 100];
}

/// Options of this build past the shared ones, for `--help`.
private enum DEV_HELP =
    "\n" ~
    "Development options:\n" ~
    "  --size WxH      Window or shot size (800x640)\n" ~
    "  --theme NAME    Theme for this run, built-in or a user file\n" ~
    "  --shot FILE     Write one headless frame to this PNG and exit\n" ~
    "  --bench         Print scroll paint times at 1080p and 4K and exit\n" ~
    "  --keys          Run the key checks and exit (screenshots build)\n" ~
    "  --shots DIR     Write the screenshot set to this folder and exit\n" ~
    "                  (screenshots build)\n" ~
    "  --readme        With --shots, the README pose at 710x800 instead\n" ~
    "  --site          With --shots, the website's poses at 800x720 instead\n";

/// Opens the window, or writes a shot or timings, and runs until done.
int main(string[] args)
{
    // Elevated helper (elevate.d): one open, no window.
    if (args.length > 1 && args[1] == ELEVATE_ARG)
        return elevate_helper(args[2 .. $]);
    scope (exit)
        hex_map_halt_all(); // daemon readers must not outlive the runtime

    string shotPath, shotsDir;
    string size = "800x640";
    string themeName;
    bool timings, keyChecks, readme, site, verbose, trace, console, builtinFont, software,
        showVersion;
    GetoptResult opts;
    try
    {
        opts = getopt(args,
            "builtin-font", &builtinFont,
            "software", &software,
            "console", &console,
            "verbose", &verbose,
            "trace", &trace,
            "version", &showVersion,
            "shot", &shotPath,
            "size", &size,
            "theme", &themeName,
            "bench", &timings,
            "keys", &keyChecks,
            "shots", &shotsDir,
            "readme", &readme,
            "site", &site);
    }
    catch (Exception e)
    {
        cli_print(e.msg ~ "\n");
        return 1;
    }
    if (opts.helpWanted)
        return cli_print(HELP ~ DEV_HELP);
    if (showVersion)
        return cli_print(VERSION_TEXT);
    string[] paths = args[1 .. $];

    version (Windows)
    {
        // GUI subsystem has no stderr, attach a console only on request.
        if (console && console_attach())
            logAddAppender(new ConsoleAppender());
    }
    else
        logAddAppender(new ConsoleAppender());

    // Headless runs don't rotate out a real session's log.
    bool headlessRun = keyChecks || shotsDir.length || shotPath.length || timings;
    LogLevel levels = logUpTo(trace ? LogLevel.trace
        : verbose ? LogLevel.debugging : LogLevel.info);
    logging_init(levels, headlessRun == false);
    logging_sdl(levels);
    host_set_builtin(builtinFont);

    string[] wh = size.split("x");
    int w = wh[0].to!int;
    int h = wh.length > 1 ? wh[1].to!int : w;

    // Before prefs_load: scripted runs use the defaults and never save.
    if (keyChecks || shotsDir.length)
    {
        version (Screenshots)
        {
            if (shotsDir.length == 0)
                return scripted(w, h, null, ShotSet.regression);
            if (readme)
                return scripted(710, 800, shotsDir, ShotSet.readme);
            if (site)
                return scripted(800, 720, shotsDir, ShotSet.site);
            return scripted(800, 600, shotsDir, ShotSet.regression);
        }
        else
        {
            logCritical("--keys and --shots need the screenshots build (-b screenshots)");
            return 1;
        }
    }
    prefs_load();

    if (timings)
    {
        bench(paths);
        return 0;
    }
    if (shotPath.length)
    {
        shot(shotPath, w, h, paths, themeName);
        return 0;
    }
    recent_load();
    picks_load();

    WindowOptions winOptions = options(w, h);
    if (software)
        winOptions.renderer = RendererKind.software;
    Window win;
    try
        win = new Window(winOptions);
    catch (Exception e)
    {
        // Desktop launches have no console to read the reason in.
        alert(Severity.critical, "vddhx", e.msg);
        return 1;
    }
    scope (exit)
        win.close();
    icon_apply(win);
    start(win, paths, themeName);
    scope Scope root = effectScope(() { win.setRoot(shell_build(win)); });
    win.setFocus(shell_grid());
    win.run();
    return 0;
}

