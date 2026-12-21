/// Saved settings (.vddhxrc, ddhx's `key value` syntax): defaults for new
/// documents and views, plus window chrome.
///
/// Saving edits lines in place, preserving comments, order and unknown keys.
/// Key bindings (`bind`, `unbind`) are bindings.d's, colors (`color`) theme.d's.
/// Authors: dd86k <dd@dax.moe>
module preferences;

import std.algorithm.iteration : filter;
import std.algorithm.searching : any, canFind;
import std.array : array, replace, join;
import std.ascii : isWhite;
import std.conv : to;
import std.file : readText, mkdirRecurse;
import std.path : dirName, buildPath;
import std.string : lineSplitter, strip;
import std.system : Endian;

import bindings : Binding, bind_apply, bind_defaults, bind_edited, bind_lines, bind_parse_binding;
import ddhx.charset : Charset, ASCII, findCharset;
import ddlogger;
import savefile : savefile_write;
import hexview : HEX_COLUMNS_MAX, HexBase, MINIMAP_WIDTH, MINIMAP_WIDTH_MAX, MINIMAP_WIDTH_MIN;
import os.path : findConfig, getSystemFolder, getUserConfigFolder;
import statusline : STATUS_FORMAT, STATUS_SELECTION;
import theme : theme_color, theme_defaults, theme_exists;
import utils : Argument, arguments;

/// Mode new tabs start in. Read-only only sets the tab's starting state.
enum WriteMode { overwrite, insert, readonly }

/// Default text size in points.
enum int FONT_SIZE = 14;
/// Smallest text size in points.
enum int FONT_SIZE_MIN = 6;
/// Largest text size in points.
enum int FONT_SIZE_MAX = 72;

/// Copied into documents and views on creation. Changes don't affect open ones.
struct Prefs
{
    int columns = 16;   /// Elements per row. 0 to fit to pane.
    immutable(Charset)* charset = &ASCII;   /// Change charset default.
    Endian endian = Endian.littleEndian;    /// Change endianness default.
    WriteMode writemode;    /// Change write mode default.
    HexBase address;        /// Offset base default.
    Minimap minimap = Minimap.on; /// Minimap shading, or a plain scrollbar.
    int minimapWidth = MINIMAP_WIDTH; /// Minimap width in pixels.
    bool crumbs = true;     /// Show breadcrumbs.
    bool fieldTips = true;  /// Name the structure field under the pointer.
    bool recent = true;     /// Remember opened files, see recent.d.
    bool diffCaret;     /// Caret moves on the compared side follow on the base side.
    bool diffAlign = true; /// Compare aligns by content, else by offset.
    int fontsize = FONT_SIZE;   /// Text size in points.
    string font;        /// UI font file or name, empty for the default.
    string monofont;    /// Hex panel and script editor font file or name, empty for the default.
    bool ligatures = true; /// Ligatures in the editor font, never in the hex panel.
    string theme = "dark";        /// Theme name, built-in or a user file, or `auto`.
    string themeDark = "dark";    /// Ditto, `auto` with the OS in dark mode.
    string themeLight = "light";  /// Ditto, light mode.
    string statusFormat = STATUS_FORMAT;        /// Status bar, ddhx format string.
    string statusSelection = STATUS_SELECTION;  /// Ditto, above one selected byte.
}

/// Ditto.
__gshared Prefs prefs;

/// Minimap setting, named as in the file.
enum Minimap
{
    off,        /// Plain scrollbar.
    on,         /// Byte classes.
    entropy,    /// Entropy.
}

/// All keys, in the order a new file lists them.
immutable string[] PREFS_KEYS = [
    "columns", "charset", "endian", "writemode", "address", "minimap", "minimap-width",
    "breadcrumbs", "field-tooltips", "recent-files", "diff-caret", "diff-align", "fontsize",
    "font", "monofont", "ligatures", "theme", "theme-dark", "theme-light",
    "status-format", "status-selection",
];

private enum string APPNAME = "vddhx";
private enum string FILENAME = ".vddhxrc";

private __gshared string[] lines;
private __gshared string savePath;

/// Read the first .vddhxrc found, same lookup as ddhx. Bad lines are logged
/// and skipped.
void prefs_load()
{
    savePath = prefs_user_path();
    bind_defaults();
    theme_defaults();

    string path = findConfig(APPNAME, FILENAME);
    if (path is null)
        return;

    string text;
    try
        text = readText(path);
    catch (Exception e)
    {
        logWarning("%s: %s", path, e.msg);
        return;
    }

    // Don't overwrite a system-wide file: save a user copy, seeded with its lines.
    if (prefs_system(path) == false)
        savePath = path;

    lines = text.lineSplitter.array;
    prefs_parse(prefs, lines, path);
}

/// Theme `p` picks, `dark` telling the OS mode for `auto`.
string prefs_theme_name(ref const(Prefs) p, bool dark)
{
    if (p.theme != "auto")
        return p.theme;
    return dark ? p.themeDark : p.themeLight;
}

/// Write `prefs` back. Errors are logged, not thrown.
/// Returns: False if the file could not be written.
bool prefs_save()
{
    if (savePath is null)
    {
        logWarning("no place to save settings");
        return false;
    }

    prefs_merge(lines, prefs);

    try
    {
        mkdirRecurse(dirName(savePath));
        savefile_write(savePath, prefs_text(lines));
    }
    catch (Exception e)
    {
        logError("%s: %s", savePath, e.msg);
        return false;
    }
    return true;
}

/// prefs_save target, null if there is no config folder.
string prefs_path()
{
    return savePath;
}

/// Set one key from its file text.
/// Returns: False for an unknown key or invalid value.
bool prefs_set(ref Prefs p, string key, string value)
{
    switch (key)
    {
    case "columns":
        if (value == "auto" || value == "autoresize") // ddhx takes both
        {
            p.columns = 0;
            return true;
        }
        int cols;
        try
            cols = to!int(value);
        catch (Exception)
            return false;
        if (cols < 1 || cols > HEX_COLUMNS_MAX)
            return false;
        p.columns = cols;
        return true;
    case "charset":
        immutable(Charset)* set = findCharset(value);
        if (set is null)
            return false;
        p.charset = set;
        return true;
    case "endian":
        switch (value)
        {
        case "little", "le": p.endian = Endian.littleEndian; return true;
        case "big", "be":    p.endian = Endian.bigEndian;    return true;
        default:             return false;
        }
    case "writemode":
        switch (value)
        {
        case "overwrite": p.writemode = WriteMode.overwrite; return true;
        case "insert":    p.writemode = WriteMode.insert;    return true;
        case "readonly":  p.writemode = WriteMode.readonly;  return true;
        default:          return false;
        }
    case "address":
        // ddhx's values, spelled out or short.
        switch (value)
        {
        case "hexadecimal", "hex": p.address = HexBase.hex; return true;
        case "decimal", "dec":     p.address = HexBase.dec; return true;
        case "octal", "oct":       p.address = HexBase.oct; return true;
        default:                   return false;
        }
    case "minimap":
        switch (value)
        {
        case "off":     p.minimap = Minimap.off;     return true;
        case "on":      p.minimap = Minimap.on;      return true;
        case "entropy": p.minimap = Minimap.entropy; return true;
        default:        return false;
        }
    case "breadcrumbs": return prefs_bool(value, p.crumbs);
    case "field-tooltips": return prefs_bool(value, p.fieldTips);
    case "recent-files": return prefs_bool(value, p.recent);
    case "diff-caret":  return prefs_bool(value, p.diffCaret);
    case "diff-align":
        switch (value)
        {
        case "content": p.diffAlign = true;  return true;
        case "offset":  p.diffAlign = false; return true;
        default:        return false;
        }
    case "minimap-width":
        int px;
        try
            px = to!int(value);
        catch (Exception)
            return false;
        if (px < MINIMAP_WIDTH_MIN || px > MINIMAP_WIDTH_MAX)
            return false;
        p.minimapWidth = px;
        return true;
    case "fontsize":
        int pt;
        try
            pt = to!int(value);
        catch (Exception)
            return false;
        if (pt < FONT_SIZE_MIN || pt > FONT_SIZE_MAX)
            return false;
        p.fontsize = pt;
        return true;
    case "font":        p.font = value;     return true;
    case "monofont":    p.monofont = value; return true;
    case "ligatures":   return prefs_bool(value, p.ligatures);
    // ddhx's keys. Empty puts back the default.
    case "status-format":
        p.statusFormat = value.length ? value : STATUS_FORMAT;
        return true;
    case "status-selection":
        p.statusSelection = value.length ? value : STATUS_SELECTION;
        return true;
    case "theme":
        if (value != "auto" && theme_exists(value) == false)
            return false;
        p.theme = value;
        return true;
    case "theme-dark", "theme-light":
        if (theme_exists(value) == false)
            return false;
        (key == "theme-dark" ? p.themeDark : p.themeLight) = value;
        return true;
    default:            return false;
    }
}

/// One key's value in file syntax.
string prefs_get(ref const(Prefs) p, string key)
{
    switch (key)
    {
    case "columns":     return p.columns ? to!string(p.columns) : "auto";
    case "charset":     return p.charset.id;
    case "endian":      return p.endian == Endian.bigEndian ? "big" : "little";
    case "writemode":   return to!string(p.writemode);
    case "address":     return to!string(p.address);
    case "minimap":     return to!string(p.minimap);
    case "breadcrumbs": return p.crumbs ? "on" : "off";
    case "field-tooltips": return p.fieldTips ? "on" : "off";
    case "recent-files": return p.recent ? "on" : "off";
    case "diff-caret":  return p.diffCaret ? "on" : "off";
    case "diff-align":  return p.diffAlign ? "content" : "offset";
    case "minimap-width": return to!string(p.minimapWidth);
    case "fontsize":    return to!string(p.fontsize);
    case "font":        return prefs_quote(p.font);
    case "monofont":    return prefs_quote(p.monofont);
    case "ligatures":   return p.ligatures ? "on" : "off";
    case "theme":       return p.theme;
    case "theme-dark":  return p.themeDark;
    case "theme-light": return p.themeLight;
    case "status-format":    return prefs_quote(p.statusFormat);
    case "status-selection": return prefs_quote(p.statusSelection);
    default:            assert(false, key);
    }
}

/// `value` as one argument for the file: bare, single-quoted if it has spaces
/// or quotes, double-quoted with escapes if it also has a single quote.
string prefs_quote(string value)
{
    if (value.length == 0)
        return value;
    if (value.any!(c => isWhite(c) || c == '"' || c == '\'') == false && value[0] != '#')
        return value;
    if (value.canFind('\'') == false)
        return "'" ~ value ~ "'";
    return `"` ~ value.replace(`\`, `\\`).replace(`"`, `\"`) ~ `"`;
}

private:

/// Parse on/off `value` into `field`, false if neither. Same values as ddhx's
/// configuration.boolean.
bool prefs_bool(string value, ref bool field)
{
    switch (value)
    {
    case "on":  field = true;  return true;
    case "off": field = false; return true;
    default:    return false;
    }
}

/// Whether `path` is the system-wide rc file.
bool prefs_system(string path)
{
    string sys = getSystemFolder();
    return sys !is null && path == buildPath(sys, APPNAME, FILENAME);
}

/// Path of the user rc file, or null without a config folder.
string prefs_user_path()
{
    string dir = getUserConfigFolder();
    return dir ? buildPath(dir, APPNAME, FILENAME) : null;
}

/// Key set by `line`, null for blank lines and comments. `value` gets its first
/// argument.
string prefs_line_key(string line, out string value)
{
    string text = strip(line);
    if (text.length == 0 || text[0] == '#')
        return null;

    Argument[] args;
    try
        args = arguments(text);
    catch (Exception)
        return text; // key-like. Caller reports it
    if (args.length == 0)
        return null;
    if (args.length > 1)
        value = args[1].text;
    return args[0].text;
}

/// Apply rc lines `text` to `p`, bindings and colors, logging bad lines against `path`.
void prefs_parse(ref Prefs p, const(string)[] text, string path)
{
    foreach (size_t i, string line; text)
    {
        string value;
        string key = prefs_line_key(line, value);
        if (key is null)
            continue;
        if (key == "bind" || key == "unbind")
        {
            Binding b;
            if (prefs_binding(line, b))
                bind_apply(b);
            else
                logWarning("%s:%u: ignored: %s", path, i + 1, line);
            continue;
        }
        if (key == "color")
        {
            if (prefs_color(line) == false)
                logWarning("%s:%u: ignored: %s", path, i + 1, line);
            continue;
        }
        if (prefs_set(p, key, value) == false)
            logWarning("%s:%u: ignored: %s", path, i + 1, line);
    }
}

/// Write `p` into rc lines `text`: each key's last line (the effective one) is
/// rewritten. Missing keys are added only when non-default, so an untouched
/// file stays empty. A key cleared to its empty default loses all its lines.
/// Bindings edited in Settings replace their lines.
/// NOTE: Colors aren't written, Settings edits themes.
void prefs_merge(ref string[] text, ref const(Prefs) p)
{
    if (bind_edited())
        prefs_replace(text, bind_lines(), &prefs_is_binding);

    static immutable Prefs defaults;

    foreach (string key; PREFS_KEYS)
    {
        string value = prefs_get(p, key);
        string def = prefs_get(defaults, key);
        if (value.length == 0 && def.length == 0)
        {
            text = text.filter!((string l) {
                string v;
                return prefs_line_key(l, v) != key;
            }).array;
            continue;
        }
        string line = value.length ? key ~ " " ~ value : key;

        ptrdiff_t at = -1;
        foreach (size_t i, string l; text)
        {
            string v;
            if (prefs_line_key(l, v) == key)
                at = i;
        }

        if (at >= 0)
            text[at] = line;
        else if (value != def)
            text ~= line;
    }
}

/// Parse rc line `line` (bind or unbind) into `b`, false if bad.
/// NOTE: Parameters after the command aren't supported yet.
bool prefs_binding(string line, out Binding b)
{
    Argument[] args;
    try
        args = arguments(strip(line));
    catch (Exception)
        return false;
    if (args.length == 3 && args[0].text == "bind")
        return bind_parse_binding(args[1].text, args[2].text, b);
    if (args.length == 2 && args[0].text == "unbind")
        return bind_parse_binding(args[1].text, null, b);
    return false;
}

/// Whether rc line `line` is a valid bind or unbind.
bool prefs_is_binding(string line)
{
    Binding b;
    return prefs_binding(line, b);
}

/// Apply rc line `line` (color), false if bad.
bool prefs_color(string line)
{
    Argument[] args;
    try
        args = arguments(strip(line));
    catch (Exception)
        return false;
    if (args.length == 3 && args[0].text == "color")
        return theme_color(args[1].text, args[2].text, true);
    return false;
}

/// Replace the lines `owned` accepts with `repl`, where the first one was.
/// Others, like ignored ones, stay as written.
void prefs_replace(ref string[] text, string[] repl, bool function(string) owned)
{
    string[] kept;
    ptrdiff_t at = -1;
    foreach (string line; text)
    {
        if (owned(line))
        {
            if (at < 0)
                at = kept.length;
            continue;
        }
        kept ~= line;
    }
    if (at < 0)
        at = kept.length;
    text = kept[0 .. at] ~ repl ~ kept[at .. $];
}

/// rc lines `text` as file contents, newline-terminated.
string prefs_text(const(string)[] text)
{
    return text.length ? join(text, "\n") ~ "\n" : "";
}

unittest
{
    import ddhx.charset : CP437;

    Prefs p;
    string[] text = [
        "# mine",
        "columns 8",
        "bind j left",
        "charset cp437",
        "columns 24",
    ];
    prefs_parse(p, text, "test");
    assert(p.columns == 24);
    assert(p.charset == &CP437);

    // Only the effective line changes. Untouched defaults add nothing.
    p.columns = 0;
    p.minimap = Minimap.off;
    p.fieldTips = false;
    prefs_merge(text, p);
    assert(text == [
        "# mine",
        "columns 8",
        "bind j left",
        "charset cp437",
        "columns auto",
        "minimap off",
        "field-tooltips off",
    ]);
}

unittest
{
    // Clearing a font drops every line, else an earlier one comes back.
    Prefs p;
    string[] text = [ "monofont a.ttf", "font b.ttf", "monofont c.ttf" ];
    prefs_merge(text, p);
    assert(text.any!(l => l.canFind("font")) == false, text.join("|"));
}

unittest
{
    string[] text = [
        "columns 8",
        "bind j down",
        "# vim",
        "bind k nope",
        "unbind j",
        "bind ctrl+p goto +32",
    ];
    prefs_replace(text, [ "bind h left" ], &prefs_is_binding);
    assert(text == [
        "columns 8",
        "bind h left",
        "# vim",
        "bind k nope",
        "bind ctrl+p goto +32",
    ]);
}

unittest
{
    Prefs p;
    assert(prefs_set(p, "columns", "0") == false);
    assert(prefs_set(p, "columns", "257") == false);
    assert(prefs_set(p, "endian", "be"));
    assert(p.endian == Endian.bigEndian);
    assert(prefs_set(p, "writemode", "readonly"));
    assert(p.writemode == WriteMode.readonly);
    assert(prefs_get(p, "writemode") == "readonly");
    assert(prefs_set(p, "writemode", "digit") == false);
    assert(prefs_set(p, "address", "octal"));
    assert(p.address == HexBase.oct);
    assert(prefs_get(p, "address") == "oct");
    assert(prefs_set(p, "address", "dec"));
    assert(p.address == HexBase.dec);
    assert(prefs_set(p, "address", "binary") == false);
    assert(prefs_set(p, "minimap", "true") == false);
    assert(prefs_set(p, "minimap", "entropy") && p.minimap == Minimap.entropy);
    assert(prefs_get(p, "minimap") == "entropy");
    assert(prefs_set(p, "recent-files", "off") && p.recent == false);
    assert(prefs_get(p, "recent-files") == "off");
    assert(prefs_set(p, "ligatures", "off") && p.ligatures == false);
    assert(prefs_get(p, "ligatures") == "off");
    assert(prefs_set(p, "minimap-width", "32") && p.minimapWidth == 32);
    assert(prefs_get(p, "minimap-width") == "32");
    assert(prefs_set(p, "minimap-width", "4") == false);
    assert(prefs_set(p, "minimap-width", "wide") == false);
    assert(prefs_set(p, "fontsize", "18"));
    assert(p.fontsize == 18);
    assert(prefs_get(p, "fontsize") == "18");
    assert(prefs_set(p, "fontsize", "5") == false);
    assert(prefs_set(p, "fontsize", "big") == false);
    assert(prefs_set(p, "nope", "on") == false);

    // Font names round-trip through quoting.
    foreach (string name; [ "Iosevka", "DejaVu Sans Mono", "it's.ttf", `C:\f "x".ttf`, "#x" ])
    {
        string[] text = [ "font " ~ prefs_quote(name) ];
        Prefs q;
        prefs_parse(q, text, "test");
        assert(q.font == name, q.font);
    }

    // Status formats round-trip too, and empty puts back the default.
    foreach (string fmt; [ "%p", "SEL: %V (%v Bytes)", "%p 'x' %B" ])
    {
        string[] text = [ "status-format " ~ prefs_quote(fmt) ];
        Prefs q;
        prefs_parse(q, text, "test");
        assert(q.statusFormat == fmt, q.statusFormat);
    }
    assert(prefs_set(p, "status-selection", "%V"));
    assert(p.statusSelection == "%V");
    assert(prefs_set(p, "status-selection", ""));
    assert(p.statusSelection == STATUS_SELECTION);
}

unittest
{
    import hexview : Color;
    import theme : Scheme, theme_current, theme_defaults, theme_fg;
    scope (exit) theme_defaults();

    Prefs p;
    string[] text = [
        "color zero gray",
        "# mine",
        "color selection blue",
        "color zero red",
    ];
    prefs_parse(p, text, "test");
    assert(theme_fg(Scheme.zero) == Color(205, 49, 49, 255));

    // Themes: built-in names only here, unknown ones ignored.
    assert(prefs_set(p, "theme", "light"));
    assert(p.theme == "light");
    assert(theme_current() == "dark"); // applied by ui_theme_apply
    assert(prefs_set(p, "theme", "no-such-theme") == false);

    // auto follows the OS through theme-dark and theme-light.
    assert(prefs_set(p, "theme", "auto"));
    assert(prefs_set(p, "theme-light", "dark"));
    assert(prefs_set(p, "theme-dark", "auto") == false);
    assert(prefs_theme_name(p, true) == "dark");
    assert(prefs_theme_name(p, false) == "dark");
    assert(prefs_set(p, "theme-light", "light"));
    assert(prefs_theme_name(p, false) == "light");
    assert(prefs_get(p, "theme-dark") == "dark");
}
