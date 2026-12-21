/// Colors by role (bytes, structure fields, UI), set by ddhx's `color` schemes.
///
/// High-coverage roles (data, text, padding) are muted on purpose. Vivid
/// colors go to rare fields. Keep it that way.
/// Authors: dd86k <dd@dax.moe>
module theme;

import std.algorithm.comparison : clamp;
import std.algorithm.searching : countUntil;
import std.algorithm.sorting : sort;
import std.array : array, split, join;
import std.ascii : isAlphaNum, isHexDigit;
import std.conv : to;
import std.file : readText, exists, SpanMode, dirEntries, isDir, mkdirRecurse;
import std.format : format;
import std.path : baseName, stripExtension, buildPath, dirName;
import std.string : lineSplitter, strip, indexOf;

import ddlogger;
import savefile : savefile_write;
import hexview : Color, HexColors;
import os.path : getUserConfigFolder;
import structure;

/// Glyph color for `role`. StructureRole.none has no color: the caller
/// classifies the byte instead.
///
/// `shade` (see StructureSpan.shade) shifts luminance to separate adjacent
/// fields. A shift, not a per-field palette, which would run out of colors.
Color theme_role(StructureRole role, bool shade = false)
{
    Color c = theme_base(role);
    return shade && c.a ? theme_shade(c) : c;
}

/// Shift luminance toward the middle: dark brightens, bright darkens. A fixed
/// direction would sink `zero` and `reserved` into the background.
private Color theme_shade(Color c)
{
    enum STEP = 52; // ~20%, smallest visible difference at glyph size

    int lum = (c.r * 30 + c.g * 59 + c.b * 11) / 100;
    int d = lum >= 128 ? -STEP : STEP;
    return Color(
        cast(ubyte) clamp(c.r + d, 0, 255),
        cast(ubyte) clamp(c.g + d, 0, 255),
        cast(ubyte) clamp(c.b + d, 0, 255),
        c.a);
}

/// Color of structure role `role` from the theme in use.
private Color theme_base(StructureRole role)
{
    switch (role) with (StructureRole) {
    case zero:       return theme_fg(Scheme.zero);
    case printable:  return theme_fg(Scheme.normal);
    case whitespace: return theme_fg(Scheme.whitespace);
    case control:    return theme_fg(Scheme.control);
    case unmapped:   return theme_fg(Scheme.unmapped);

    case magic:      return theme_fg(Scheme.structure_magic);
    case version_:   return theme_fg(Scheme.structure_version);
    case length:     return theme_fg(Scheme.structure_length);
    case offset:     return theme_fg(Scheme.structure_offset);
    case count:      return theme_fg(Scheme.structure_count);
    case flags:      return theme_fg(Scheme.structure_flags);
    case scalar:     return theme_fg(Scheme.structure_scalar);
    case text:       return theme_fg(Scheme.structure_text);
    case timestamp:  return theme_fg(Scheme.structure_timestamp);
    case checksum:   return theme_fg(Scheme.structure_checksum);
    case reserved:   return theme_fg(Scheme.structure_reserved);
    case data:       return theme_fg(Scheme.structure_data);

    default:         return Color(0, 0, 0, 0);          // transparent
    }
}

/// Border color for a structure `level` levels deep, translucent.
Color theme_edge(int level)
{
    return level <= 0 ?
        theme_alpha(theme_fg(Scheme.structure_edge), 220) :
        theme_alpha(theme_fg(Scheme.structure_edge_nested), 170);
}

/// `c` with alpha `a`.
Color theme_alpha(Color c, ubyte a)
{
    c.a = a;
    return c;
}

/// Color scheme, set by .vddhxrc's `color SCHEME COLOR` like ddhx. ddhx's
/// schemes (its `normal` split into the byte classes), then the rest of the
/// Hex View group, then the UI group (from SCHEME_UI).
enum Scheme
{
    normal,         /// Printable bytes.
    zero,           /// Zero bytes.
    whitespace,     /// Whitespace bytes.
    control,        /// Control bytes.
    unmapped,       /// Bytes the charset has no character for.
    cursor,         /// Caret, hex lane.
    mirror,         /// Caret, text lane.
    selection,      /// Selection wash.
    bookmark,       /// Bookmarked bytes: glyph and wash.
    diff_changed,   /// Byte differs from the peer.
    diff_missing,   /// Byte past the peer's end.
    offset,         /// Offset column.
    header,         /// Lane headers.
    scrollbar,      /// Scrollbar thumb and track, minimap backdrop.
    minimap_view,   /// Minimap view marker: outline and wash.
    minimap_entropy,     /// Entropy minimap: high (fg) and low (bg) ends.
    minimap_entropy_mid, /// Ditto, middle of the ramp.

    structure_magic,        /// Structure field roles, see StructureRole.
    structure_version,      /// Ditto.
    structure_length,       /// Ditto.
    structure_offset,       /// Ditto.
    structure_count,        /// Ditto.
    structure_flags,        /// Ditto.
    structure_scalar,       /// Ditto.
    structure_text,         /// Ditto.
    structure_timestamp,    /// Ditto.
    structure_checksum,     /// Ditto.
    structure_reserved,     /// Ditto.
    structure_data,         /// Ditto.
    structure_edge,         /// Record border.
    structure_edge_nested,  /// Nested field border.

    ui_canvas,          /// Panel background, under the grid.
    ui_window,          /// Text and window body.
    ui_title,           /// Title text and bar, tab strip.
    ui_border,          /// Control border.
    ui_button,          /// Button.
    ui_button_hover,    /// Ditto, hovered.
    ui_button_focus,    /// Ditto, pressed.
    ui_input,           /// Text box, check box.
    ui_input_hover,     /// Ditto, hovered.
    ui_input_focus,     /// Ditto, focused.
    ui_scrollbar,       /// Scrollbar thumb and track.
    ui_text_selection,  /// Selected text in a text box.
    ui_accent,          /// Focus, active tab, drop target, links.
    ui_link_hover,      /// Hovered link.
    ui_tab,             /// Inactive tab label and face.
    ui_tab_hover,       /// Hovered tab.
    ui_tab_close,       /// Hovered close box, progress track.
    ui_splitter,        /// Pane splitter.
    ui_splitter_hover,  /// Ditto, hovered.
    ui_tooltip,         /// Tooltip text and face.
    ui_tooltip_border,  /// Tooltip border.
    ui_status,          /// Status bar text and face.
    ui_status_message,  /// Status bar message.
    ui_breadcrumb,      /// Breadcrumb ancestors.
    ui_breadcrumb_last, /// Innermost breadcrumb.
    ui_list,            /// Omnibar list.
    ui_list_selected,   /// Ditto, selected row.
    ui_list_hover,      /// Ditto, hovered row.
    ui_list_detail,     /// Ditto, detail column.
    ui_hint,            /// Placeholder text, empty notice.
    ui_list_scrollbar,  /// Omnibar scrollbar thumb and track.
}

/// First scheme of the UI group.
enum Scheme SCHEME_UI = Scheme.ui_canvas;

/// Scheme name, label and dark theme colors. A side with alpha 0 isn't drawn,
/// in any theme, so a color for it is refused.
struct SchemeInfo
{
    string name;    /// rc name, ddhx's where it has the scheme.
    string label;   /// Settings label.
    Color fg;    /// Glyph, outline, or thumb.
    Color bg;    /// Wash, face, or track.
}

/// All schemes, in Scheme order. Their colors are the dark theme.
immutable SchemeInfo[] SCHEMES = [
    SchemeInfo("normal",       "Printable",    Color(220, 220, 220, 255)),   // off-white
    SchemeInfo("zero",         "Zero",         Color(90, 90, 100, 255)),     // charcoal
    SchemeInfo("whitespace",   "Whitespace",   Color(120, 170, 200, 255)),   // steel blue
    SchemeInfo("control",      "Control",      Color(200, 130, 90, 255)),    // burnt orange
    SchemeInfo("unmapped",     "Unmapped",     Color(150, 190, 130, 255)),   // sage green
    SchemeInfo("cursor",       "Caret",        HexColors.init.caret),
    SchemeInfo("mirror",       "Caret (text)", HexColors.init.mirror),
    SchemeInfo("selection",    "Selection",    Color.init, HexColors.init.selection),
    // Amber wash, which no byte class uses. Dark so white text stays readable
    // (~6.6:1 vs <2:1 for bright amber). The panel brightens it for outlines
    // and the minimap (hex_wash_edge).
    SchemeInfo("bookmark",     "Bookmark",
        Color(255, 255, 255, 255), Color(125, 85, 22, 255)),
    SchemeInfo("diff-changed", "Diff changed", Color(255, 95, 95, 255)),
    // Green so a longer file reads as additions.
    SchemeInfo("diff-missing", "Diff missing", Color(120, 230, 140, 255)),
    SchemeInfo("offset",       "Offset column", HexColors.init.offset),
    SchemeInfo("header",       "Column header", HexColors.init.header),
    SchemeInfo("scrollbar",    "Scrollbar",    HexColors.init.thumb, HexColors.init.track),
    SchemeInfo("minimap-view", "Minimap view", HexColors.init.view, HexColors.init.viewWash),
    // Navy, magenta, gold: three hues so code and compressed data differ.
    SchemeInfo("minimap-entropy", "Minimap entropy", HexColors.init.entropyHigh, HexColors.init.entropyLow),
    SchemeInfo("minimap-entropy-mid", "Minimap entropy (mid)", HexColors.init.entropyMid),

    SchemeInfo("structure-magic",     "Magic field",     Color(240, 205, 115, 255)), // gold
    SchemeInfo("structure-version",   "Version field",   Color(240, 135, 165, 255)), // rose
    SchemeInfo("structure-length",    "Length field",    Color(120, 195, 235, 255)), // sky blue
    SchemeInfo("structure-offset",    "Offset field",    Color(150, 170, 255, 255)), // periwinkle
    SchemeInfo("structure-count",     "Count field",     Color(105, 210, 185, 255)), // teal
    SchemeInfo("structure-flags",     "Flags field",     Color(215, 150, 230, 255)), // orchid
    SchemeInfo("structure-scalar",    "Scalar field",    Color(205, 215, 230, 255)), // pale blue-gray
    SchemeInfo("structure-text",      "Text field",      Color(185, 225, 160, 255)), // light green
    SchemeInfo("structure-timestamp", "Timestamp field", Color(245, 175, 125, 255)), // peach
    SchemeInfo("structure-checksum",  "Checksum field",  Color(155, 155, 180, 255)), // lavender gray
    SchemeInfo("structure-reserved",  "Reserved field",  Color(105, 105, 120, 255)), // slate gray
    SchemeInfo("structure-data",      "Data field",      Color(165, 170, 185, 255)), // light slate
    // Gray: role hues and the selection, caret and focus blues are all taken,
    // and gray reads as chrome (like the offset column).
    SchemeInfo("structure-edge",        "Field border",          Color(165, 168, 180, 255)),
    SchemeInfo("structure-edge-nested", "Field border (nested)", Color(120, 122, 132, 255)),

    // Black: byte colors (dim zeros especially) are tuned for it.
    SchemeInfo("ui-canvas",          "Canvas",          Color.init, Color(0, 0, 0, 255)),
    SchemeInfo("ui-window",          "Window",
        Color(230, 230, 230, 255), Color(50, 50, 50, 255)),
    SchemeInfo("ui-title",           "Title bar",
        Color(240, 240, 240, 255), Color(25, 25, 25, 255)),
    SchemeInfo("ui-border",          "Border",          Color(25, 25, 25, 255)),
    SchemeInfo("ui-button",          "Button",          Color.init, Color(75, 75, 75, 255)),
    SchemeInfo("ui-button-hover",    "Button hover",    Color.init, Color(95, 95, 95, 255)),
    SchemeInfo("ui-button-focus",    "Button pressed",  Color.init, Color(115, 115, 115, 255)),
    SchemeInfo("ui-input",           "Input",           Color.init, Color(30, 30, 30, 255)),
    SchemeInfo("ui-input-hover",     "Input hover",     Color.init, Color(35, 35, 35, 255)),
    SchemeInfo("ui-input-focus",     "Input focus",     Color.init, Color(40, 40, 40, 255)),
    SchemeInfo("ui-scrollbar",       "Scrollbar",
        Color(30, 30, 30, 255), Color(43, 43, 43, 255)),
    SchemeInfo("ui-text-selection",  "Text selection",  Color.init, Color(60, 90, 160, 255)),
    SchemeInfo("ui-accent",          "Accent",          Color(110, 170, 255, 255)),
    SchemeInfo("ui-link-hover",      "Link hover",      Color(160, 205, 255, 255)),
    SchemeInfo("ui-tab",             "Tab",
        Color(170, 170, 185, 255), Color(38, 38, 44, 255)),
    SchemeInfo("ui-tab-hover",       "Tab hover",       Color.init, Color(60, 60, 70, 255)),
    SchemeInfo("ui-tab-close",       "Tab close",       Color.init, Color(90, 90, 105, 255)),
    SchemeInfo("ui-splitter",        "Splitter",        Color.init, Color(30, 30, 38, 255)),
    SchemeInfo("ui-splitter-hover",  "Splitter hover",  Color.init, Color(70, 70, 85, 255)),
    SchemeInfo("ui-tooltip",         "Tooltip",
        Color(215, 215, 225, 255), Color(48, 48, 58, 255)),
    SchemeInfo("ui-tooltip-border",  "Tooltip border",  Color(80, 80, 95, 255)),
    SchemeInfo("ui-status",          "Status bar",
        Color(170, 170, 185, 255), Color(30, 30, 40, 255)),
    SchemeInfo("ui-status-message",  "Status message",  Color(200, 200, 150, 255)),
    SchemeInfo("ui-breadcrumb",      "Breadcrumb",      Color(130, 130, 145, 255)),
    SchemeInfo("ui-breadcrumb-last", "Breadcrumb (last)", Color(190, 190, 205, 255)),
    SchemeInfo("ui-list",            "List",            Color.init, Color(30, 30, 38, 255)),
    SchemeInfo("ui-list-selected",   "List selected",   Color.init, Color(52, 72, 110, 255)),
    SchemeInfo("ui-list-hover",      "List hover",      Color.init, Color(62, 62, 74, 255)),
    SchemeInfo("ui-list-detail",     "List detail",     Color(150, 150, 165, 255)),
    SchemeInfo("ui-hint",            "Hint",            Color(120, 120, 135, 255)),
    SchemeInfo("ui-list-scrollbar",  "List scrollbar",
        Color(90, 110, 150, 255), Color(44, 44, 54, 255)),
];
static assert(SCHEMES.length == Scheme.max + 1);

/// Glyph, outline or thumb color of `s`: its override, else the theme's.
Color theme_fg(Scheme s)
{
    return custom[s][0].a ? custom[s][0] : schemeColors[s][0];
}

/// Wash, face or track color of `s`, alpha 0 if it has none.
Color theme_bg(Scheme s)
{
    return custom[s][1].a ? custom[s][1] : schemeColors[s][1];
}

/// Hex view colors other than the bytes'.
HexColors theme_hex()
{
    HexColors c;
    c.selection = theme_bg(Scheme.selection);
    c.caret     = theme_fg(Scheme.cursor);
    c.mirror    = theme_fg(Scheme.mirror);
    c.offset    = theme_fg(Scheme.offset);
    c.header    = theme_fg(Scheme.header);
    c.thumb     = theme_fg(Scheme.scrollbar);
    c.track     = theme_bg(Scheme.scrollbar);
    c.view      = theme_fg(Scheme.minimap_view);
    c.viewWash  = theme_bg(Scheme.minimap_view);
    c.entropyLow  = theme_bg(Scheme.minimap_entropy);
    c.entropyMid  = theme_fg(Scheme.minimap_entropy_mid);
    c.entropyHigh = theme_fg(Scheme.minimap_entropy);
    c.canvas    = theme_bg(Scheme.ui_canvas);
    return c;
}

/// dentrite theme text from the schemes: a palette of every drawn side,
/// `ui-window.fg` and `ui-window.bg` for `ui-window`, then UI_THEME over it.
/// `size` is the text size in pixels of the UI and the `[hex]` panel, 0 keeps
/// the defaults. `ligatures` false turns them off in the editor font.
string theme_text(int size = 0, bool ligatures = true)
{
    string text = "# Generated from the vddhx color schemes, see theme_text.\n[palette]\n";
    foreach (size_t i; 0 .. SCHEMES.length)
    {
        Scheme s = cast(Scheme) i;
        if (SCHEMES[i].fg.a)
            text ~= SCHEMES[i].name ~ ".fg = " ~ theme_hexa(theme_fg(s)) ~ "\n";
        if (SCHEMES[i].bg.a)
            text ~= SCHEMES[i].name ~ ".bg = " ~ theme_hexa(theme_bg(s)) ~ "\n";
    }
    text ~= UI_THEME;
    if (size > 0)
        text ~= theme_sizes(size);
    if (ligatures == false)
        text ~= NO_LIGATURES;
    return text;
}

/// Apply rc line `color SCHEME COLOR` as an override if `apply`, else only
/// check it. Returns: False for an unknown scheme or a bad color.
bool theme_color(string scheme, string spec, bool apply)
{
    ptrdiff_t i = theme_index(scheme);
    if (i < 0)
        return false;
    Color[2] c;
    if (theme_parse(cast(Scheme) i, spec, c) == false)
        return false;
    if (apply)
    {
        custom[i] = c;
        ++stamp;
    }
    return true;
}

/// Whether a color line overrides `s`, so theme edits don't show.
bool theme_overridden(Scheme s)
{
    return custom[s][0].a || custom[s][1].a;
}

/// Set `s` in the theme being edited, `spec` in rc syntax. An empty side
/// takes the base theme's. False if `spec` is bad or the theme is built-in.
bool theme_set(Scheme s, string spec)
{
    Color[2] c;
    if (editable == false || theme_parse(s, spec, c) == false)
        return false;
    foreach (size_t side; 0 .. 2)
        schemeColors[s][side] = c[side].a ? c[side] : THEMES[parent].colors[s][side];
    changed = true;
    ++stamp;
    return true;
}

/// Colors of `s` as drawn, in rc syntax with both sides.
string theme_spec(Scheme s)
{
    string fg = SCHEMES[s].fg.a ? theme_name(theme_fg(s)) : null;
    string bg = SCHEMES[s].bg.a ? theme_name(theme_bg(s)) : null;
    return bg.length ? fg ~ ":" ~ bg : fg;
}

/// Give `s` the base theme's colors, in the theme being edited.
void theme_reset(Scheme s)
{
    if (editable == false)
        return;
    schemeColors[s] = THEMES[parent].colors[s];
    changed = true;
    ++stamp;
}

/// Give every scheme the base theme's colors, in the theme being edited.
void theme_reset_all()
{
    if (editable == false)
        return;
    schemeColors = THEMES[parent].colors;
    changed = true;
    ++stamp;
}

/// Back to the default theme without overrides, nothing edited.
void theme_defaults()
{
    theme_builtin(0);
    custom = custom.init;
    changed = false;
    ++stamp;
}

/// Switch to theme `name`, built-in or a user file, keeping overrides. A bad
/// file line is logged and skipped. False if there is no such theme.
bool theme_use(string name)
{
    ptrdiff_t i = theme_find(name);
    if (i >= 0)
    {
        theme_builtin(i);
        return true;
    }

    ThemeName user;
    if (theme_name_parse(name, user) == false)
        return false;
    string path = theme_path(user);
    if (path is null)
        return false;
    string text;
    try
        text = readText(path);
    catch (Exception)
        return false;

    fileLines = text.lineSplitter.array;
    theme_read(fileLines, path, schemeColors, parent);
    active = name;
    userTheme = user;
    changed = false;
    ++stamp;
    return true;
}

/// Whether theme `name` exists, built-in or as a user file.
bool theme_exists(string name)
{
    if (theme_find(name) >= 0)
        return true;
    ThemeName user;
    if (theme_name_parse(name, user) == false)
        return false;
    string path = theme_path(user);
    return path !is null && exists(path);
}

/// Name of the theme in use.
string theme_current()
{
    return active;
}

/// Name of the built-in theme the one in use starts from.
string theme_parent()
{
    return THEMES[parent].name;
}

/// Whether the theme in use is a user file, which Settings may edit.
bool theme_editable()
{
    return editable;
}

/// File of the theme in use, null for a built-in one.
string theme_file()
{
    return editable ? theme_path(userTheme) : null;
}

/// Changes whenever any color does.
uint theme_stamp()
{
    return stamp;
}

/// Whether the edited theme changed since the last call. For Settings to save.
bool theme_changed()
{
    bool was = changed;
    changed = false;
    return was;
}

/// Write the edited theme to its file, in place: comments and bad lines stay.
/// Errors are logged. Returns: False if not written.
bool theme_save()
{
    string path = theme_file();
    if (path is null)
        return false;
    fileLines = theme_merge(fileLines, theme_lines());
    return theme_write(path, fileLines);
}

/// Save the theme in use as user theme `name` and switch to it. Overrides
/// stay out of the copy. Returns: Null, or why it failed.
string theme_copy(string name)
{
    ThemeName user;
    if (theme_name_parse(name, user) == false)
        return "Use letters, digits, - and _ only.";
    if (theme_exists(name))
        return "A theme by that name exists.";
    string path = theme_path(user);
    if (path is null)
        return "No config folder found.";

    string[] text = editable ? theme_merge(fileLines, theme_lines()) : theme_merge(null, null);
    if (theme_write(path, text) == false)
        return "Could not write the file.";
    fileLines = text;
    active = name;
    userTheme = user;
    theme_scan();
    return null;
}

/// Built-in theme names, then user themes found by the last theme_scan.
const(string)[] theme_list()
{
    if (scanned == false)
        theme_scan();
    return listed;
}

/// Look for user theme files again.
void theme_scan()
{
    scanned = true;
    string[] users;
    string dir = theme_dir();
    try
    {
        if (dir !is null && exists(dir) && isDir(dir))
        {
            foreach (string path; dirEntries(dir, "*" ~ THEME_EXT, SpanMode.shallow))
            {
                string name = stripExtension(baseName(path));
                ThemeName user;
                if (theme_name_parse(name, user) && theme_find(name) < 0)
                    users ~= name;
            }
        }
    }
    catch (Exception e)
        logWarning("%s: %s", dir, e.msg);
    sort(users);
    listed = theme_names() ~ users;
}

/// Built-in theme: name and the colors of every scheme.
struct ThemeInfo
{
    string name;    /// rc name.
    /// Foreground then background, by scheme. Alpha 0 where SCHEMES has it.
    Color[2][SCHEMES.length] colors;
}

/// Built-in themes. The first is the default.
immutable ThemeInfo[] THEMES = [
    ThemeInfo("dark", theme_initial()),
    ThemeInfo("light", theme_table(LIGHT)),
];

private:

/// User theme file extension.
enum string THEME_EXT = ".theme";

/// Named color, ddhx's terminal names.
struct NamedColor
{
    string name;    /// ddhx name.
    Color color; /// RGB for it.
}

/// ddhx's 16 color names. RGB from VS Code's dark terminal palette.
immutable NamedColor[] PALETTE = [
    NamedColor("black",         Color(  0,   0,   0, 255)),
    NamedColor("red",           Color(205,  49,  49, 255)),
    NamedColor("green",         Color( 13, 188, 121, 255)),
    NamedColor("yellow",        Color(229, 229,  16, 255)),
    NamedColor("blue",          Color( 36, 114, 200, 255)),
    NamedColor("purple",        Color(188,  63, 188, 255)),
    NamedColor("aqua",          Color( 17, 168, 205, 255)),
    NamedColor("lightgray",     Color(204, 204, 204, 255)),
    NamedColor("gray",          Color(118, 118, 118, 255)),
    NamedColor("brightred",     Color(241,  76,  76, 255)),
    NamedColor("brightgreen",   Color( 35, 209, 139, 255)),
    NamedColor("brightyellow",  Color(245, 245,  67, 255)),
    NamedColor("brightblue",    Color( 59, 142, 234, 255)),
    NamedColor("brightpurple",  Color(214, 112, 214, 255)),
    NamedColor("brightaqua",    Color( 41, 184, 219, 255)),
    NamedColor("white",         Color(255, 255, 255, 255)),
];

/// One scheme's colors in a built-in theme table.
struct ThemeEntry
{
    Scheme scheme;  /// Scheme set.
    Color fg;    /// Foreground, unset if SCHEMES has none.
    Color bg;    /// Background, ditto.
}

/// Opaque color.
Color rgb(ubyte r, ubyte g, ubyte b)
{
    return Color(r, g, b, 255);
}

/// Light theme. Every scheme is set: dark colors would vanish on white.
immutable ThemeEntry[] LIGHT = [
    ThemeEntry(Scheme.normal,       rgb( 40,  40,  40)),
    ThemeEntry(Scheme.zero,         rgb(175, 175, 185)),
    ThemeEntry(Scheme.whitespace,   rgb( 30, 110, 160)),
    ThemeEntry(Scheme.control,      rgb(175,  85,  30)),
    ThemeEntry(Scheme.unmapped,     rgb( 60, 130,  50)),
    ThemeEntry(Scheme.cursor,       rgb( 30, 100, 210)),
    ThemeEntry(Scheme.mirror,       rgb( 30, 100, 210)),
    ThemeEntry(Scheme.selection,    Color.init, rgb(180, 210, 250)),
    ThemeEntry(Scheme.bookmark,     rgb( 40,  30,   0), rgb(250, 220, 150)),
    ThemeEntry(Scheme.diff_changed, rgb(205,  30,  30)),
    ThemeEntry(Scheme.diff_missing, rgb( 20, 140,  50)),
    ThemeEntry(Scheme.offset,       rgb(120, 120, 130)),
    ThemeEntry(Scheme.header,       rgb(130, 130, 140)),
    ThemeEntry(Scheme.scrollbar,    rgb(160, 170, 190), rgb(235, 235, 240)),
    ThemeEntry(Scheme.minimap_view, rgb( 60, 100, 170), rgb(120, 150, 210)),
    // Pale low end, dark saturated high end: the busy data stands out on white.
    ThemeEntry(Scheme.minimap_entropy,     rgb(190,  70,   0), rgb(225, 228, 240)),
    ThemeEntry(Scheme.minimap_entropy_mid, rgb(165,  90, 175)),

    ThemeEntry(Scheme.structure_magic,      rgb(170, 120,   0)),
    ThemeEntry(Scheme.structure_version,    rgb(185,  40,  95)),
    ThemeEntry(Scheme.structure_length,     rgb( 20, 120, 170)),
    ThemeEntry(Scheme.structure_offset,     rgb( 60,  80, 200)),
    ThemeEntry(Scheme.structure_count,      rgb(  0, 130, 110)),
    ThemeEntry(Scheme.structure_flags,      rgb(150,  60, 170)),
    ThemeEntry(Scheme.structure_scalar,     rgb( 70,  80, 100)),
    ThemeEntry(Scheme.structure_text,       rgb( 60, 130,  40)),
    ThemeEntry(Scheme.structure_timestamp,  rgb(190,  90,  30)),
    ThemeEntry(Scheme.structure_checksum,   rgb(100, 100, 130)),
    ThemeEntry(Scheme.structure_reserved,   rgb(150, 150, 160)),
    ThemeEntry(Scheme.structure_data,       rgb( 90,  95, 110)),
    ThemeEntry(Scheme.structure_edge,        rgb(100, 104, 116)),
    ThemeEntry(Scheme.structure_edge_nested, rgb(150, 152, 162)),

    ThemeEntry(Scheme.ui_canvas,          Color.init, rgb(255, 255, 255)),
    ThemeEntry(Scheme.ui_window,          rgb( 30,  30,  30), rgb(243, 243, 243)),
    ThemeEntry(Scheme.ui_title,           rgb( 30,  30,  30), rgb(221, 221, 221)),
    ThemeEntry(Scheme.ui_border,          rgb(200, 200, 200)),
    ThemeEntry(Scheme.ui_button,          Color.init, rgb(225, 225, 225)),
    ThemeEntry(Scheme.ui_button_hover,    Color.init, rgb(210, 210, 210)),
    ThemeEntry(Scheme.ui_button_focus,    Color.init, rgb(195, 195, 195)),
    ThemeEntry(Scheme.ui_input,           Color.init, rgb(240, 240, 240)),
    ThemeEntry(Scheme.ui_input_hover,     Color.init, rgb(233, 233, 233)),
    ThemeEntry(Scheme.ui_input_focus,     Color.init, rgb(226, 226, 226)),
    ThemeEntry(Scheme.ui_scrollbar,       rgb(190, 190, 190), rgb(235, 235, 235)),
    ThemeEntry(Scheme.ui_text_selection,  Color.init, rgb(173, 214, 255)),
    ThemeEntry(Scheme.ui_accent,          rgb(  0, 110, 210)),
    ThemeEntry(Scheme.ui_link_hover,      rgb(  0,  80, 160)),
    ThemeEntry(Scheme.ui_tab,             rgb( 90,  90, 100), rgb(228, 228, 232)),
    ThemeEntry(Scheme.ui_tab_hover,       Color.init, rgb(240, 240, 244)),
    ThemeEntry(Scheme.ui_tab_close,       Color.init, rgb(200, 200, 208)),
    ThemeEntry(Scheme.ui_splitter,        Color.init, rgb(215, 215, 222)),
    ThemeEntry(Scheme.ui_splitter_hover,  Color.init, rgb(180, 180, 192)),
    ThemeEntry(Scheme.ui_tooltip,         rgb( 30,  30,  30), rgb(250, 250, 250)),
    ThemeEntry(Scheme.ui_tooltip_border,  rgb(180, 180, 190)),
    ThemeEntry(Scheme.ui_status,          rgb( 70,  70,  80), rgb(230, 230, 236)),
    ThemeEntry(Scheme.ui_status_message,  rgb(120,  90,   0)),
    ThemeEntry(Scheme.ui_breadcrumb,      rgb(120, 120, 130)),
    ThemeEntry(Scheme.ui_breadcrumb_last, rgb( 40,  40,  50)),
    ThemeEntry(Scheme.ui_list,            Color.init, rgb(250, 250, 252)),
    ThemeEntry(Scheme.ui_list_selected,   Color.init, rgb(205, 225, 250)),
    ThemeEntry(Scheme.ui_list_hover,      Color.init, rgb(232, 232, 238)),
    ThemeEntry(Scheme.ui_list_detail,     rgb(110, 110, 120)),
    ThemeEntry(Scheme.ui_hint,            rgb(140, 140, 150)),
    ThemeEntry(Scheme.ui_list_scrollbar,  rgb(170, 180, 200), rgb(230, 230, 236)),
];

/// Editor font styles without ligatures. Code fonts often have theirs in
/// `calt`, so that goes too.
enum string NO_LIGATURES = `
[textarea]
features = noLigatures | noContextual

[text.mono]
features = noLigatures | noContextual

[text.monoMuted]
features = noLigatures | noContextual
`;

/// Library styles over the theme_text palette. Shadows, scrims and sizes keep
/// dentrite's defaults. NOTE: a variant with colors of its own in code needs
/// them here too, or it keeps dark colors in the light theme.
enum string UI_THEME = `
[window]
background = ui-window.bg

[text]
color = ui-window.fg

[text.muted]
color = ui-hint.fg

[text.monoMuted]
color = ui-hint.fg

[text.strong]
color = ui-title.fg

[text.title]
color = ui-title.fg

[text.heading]
color = ui-breadcrumb.fg

[text.accent]
color = ui-accent.fg

[text.changed]
color = ui-status-message.fg

[text.warn]
color = ui-status-message.fg

# No error scheme, diff-changed is the red of every theme.
[text.error]
color = diff-changed.fg

[link]
text = ui-accent.fg
textHover = ui-link-hover.fg
textPressed = ui-accent.fg
textDisabled = ui-hint.fg
focus = ui-accent.fg
hoverUnderline = true

[button]
fill = ui-button.bg
fillHover = ui-button-hover.bg
fillPressed = ui-button-focus.bg
fillDisabled = ui-input.bg
text = ui-window.fg
textDisabled = ui-hint.fg
focus = ui-accent.fg

[button.primary]
fill = ui-accent.fg
fillHover = ui-link-hover.fg
fillPressed = ui-accent.fg
text = ui-canvas.bg

[button.danger]
fill = diff-changed.fg
# Toward the text color, like the link hover.
fillHover = mix(diff-changed.fg, ui-window.fg, 20%)
fillPressed = diff-changed.fg
text = ui-canvas.bg

[button.toolbar]
fillHover = ui-button-hover.bg
fillPressed = ui-button-focus.bg

[checkbox]
box = ui-input.bg
boxHover = ui-input-hover.bg
border = ui-border.fg
checked = ui-accent.fg
checkedHover = ui-link-hover.fg
mark = ui-canvas.bg
boxDisabled = ui-window.bg
text = ui-window.fg
textDisabled = ui-hint.fg
focus = ui-accent.fg

[radio]
box = ui-input.bg
boxHover = ui-input-hover.bg
border = ui-border.fg
checked = ui-accent.fg
checkedHover = ui-link-hover.fg
dot = ui-canvas.bg
boxDisabled = ui-window.bg
text = ui-window.fg
textDisabled = ui-hint.fg
focus = ui-accent.fg

[textbox]
fill = ui-input.bg
fillFocus = ui-input-focus.bg
fillDisabled = ui-window.bg
border = ui-border.fg
borderFocus = ui-accent.fg
text = ui-window.fg
textDisabled = ui-hint.fg
placeholder = ui-hint.fg
selection = ui-text-selection.bg
caret = ui-window.fg

[textarea]
fill = ui-input.bg
fillFocus = ui-input-focus.bg
fillDisabled = ui-window.bg
border = ui-border.fg
borderFocus = ui-accent.fg
text = ui-window.fg
textDisabled = ui-hint.fg
placeholder = ui-hint.fg
selection = ui-text-selection.bg
caret = ui-window.fg
gutter = ui-window.bg
gutterText = ui-hint.fg
gutterCurrent = ui-window.fg
# Script coloring borrows the structure role colors, set for every theme.
keyword = structure-flags.fg
type = structure-count.fg
call = structure-offset.fg
str = structure-text.fg
number = structure-magic.fg
comment = ui-hint.fg
operator = ui-window.fg
constant = structure-length.fg
directive = structure-flags.fg
attribute = structure-timestamp.fg
error = diff-changed.fg
warning = ui-status-message.fg
info = ui-accent.fg
hint = ui-hint.fg

[combobox]
placeholder = ui-hint.fg

[spinbox]
buttonHover = ui-button-hover.bg
buttonPressed = ui-button-focus.bg
divider = ui-border.fg

[slider]
track = ui-input.bg
fill = ui-accent.fg
thumb = ui-window.fg
thumbHover = ui-title.fg
trackDisabled = ui-window.bg
fillDisabled = ui-hint.fg
thumbDisabled = ui-hint.fg
focus = ui-accent.fg

[progress]
track = ui-tab-close.bg
fill = ui-accent.fg

[list]
rowHover = ui-list-hover.bg
rowSelected = ui-list-selected.bg
selectedBar = ui-accent.fg
focus = ui-accent.fg

[tree]
arrow = ui-list-detail.fg
arrowHover = ui-window.fg

[table]
header = ui-title.bg
headerHover = ui-button-hover.bg
headerText = ui-title.fg
line = ui-border.fg
arrow = ui-list-detail.fg
drop = ui-accent.fg
focus = ui-accent.fg

[panel.toolbar]
fill = ui-title.bg
bottomLine = ui-border.fg

[panel.status]
fill = ui-status.bg
topLine = ui-border.fg

[panel.header]
fill = ui-title.bg
bottomLine = ui-border.fg

[panel.pane]
fill = ui-canvas.bg

[panel.popup]
fill = ui-list.bg
border = ui-tooltip-border.fg

[scroll]
thumb = ui-scrollbar.fg
thumbHover = ui-button-focus.bg

[separator]
color = ui-border.fg

[menu]
text = ui-window.fg
textDisabled = ui-hint.fg
keys = ui-list-detail.fg
highlight = ui-list-selected.bg
highlightText = ui-window.fg
separator = ui-border.fg

[menubar]
fill = ui-title.bg
bottomLine = ui-border.fg
text = ui-title.fg
hover = ui-button-hover.bg
open = ui-button-focus.bg

[tooltip]
fill = ui-tooltip.bg
border = ui-tooltip-border.fg
text = ui-tooltip.fg

[dialog]
fill = ui-window.bg
border = ui-tooltip-border.fg
title = ui-title.fg

[tabs]
bar = ui-title.bg
line = ui-border.fg
tabHover = ui-tab-hover.bg
text = ui-tab.fg
textHover = ui-window.fg
textActive = ui-title.fg
textDisabled = ui-hint.fg
accent = ui-accent.fg
closeHover = ui-tab-close.bg
focus = ui-accent.fg
track = ui-tab-close.bg
progress = ui-accent.fg

[crumbs]
background = ui-canvas.bg
text = ui-breadcrumb.fg
textLast = ui-breadcrumb-last.fg

[dock]
background = ui-canvas.bg
tabBar = ui-tab.bg
tabHover = ui-tab-hover.bg
tabActive = ui-window.bg
text = ui-tab.fg
textActive = ui-window.fg
accent = ui-accent.fg
accentIdle = ui-tab.fg
splitter = ui-splitter.bg
splitterHover = ui-splitter-hover.bg
border = ui-border.fg
window = ui-window.bg
drop = fade(ui-accent.fg, 25%)
guide = ui-window.bg
guideBorder = ui-tooltip-border.fg
closeHover = ui-tab-close.bg
track = ui-tab-close.bg
progress = ui-accent.fg

[split]
drawer = ui-window.bg

[island]
focus = ui-accent.fg

[handle]
fill = ui-accent.fg
`;

/// Theme colors by scheme: foreground, then background.
__gshared Color[2][SCHEMES.length] schemeColors = theme_initial();
/// Overrides from color lines, alpha 0 where unset.
__gshared Color[2][SCHEMES.length] custom;
/// Name of the theme in use.
__gshared string active = "dark";
/// Built-in theme the one in use starts from, in THEMES.
__gshared size_t parent;
/// User theme in use, empty for a built-in one.
__gshared ThemeName userTheme;

/// Whether the theme in use is a user file.
private bool editable()
{
    return userTheme.text.length > 0;
}
/// Lines of that file, kept so saving preserves comments.
__gshared string[] fileLines;
/// Edited in Settings since the last theme_changed.
__gshared bool changed;
/// Theme names for Settings, see theme_list.
__gshared string[] listed;
/// User themes were looked for.
__gshared bool scanned;
/// Bumped on every color change, see theme_stamp.
__gshared uint stamp;

/// Dark theme colors of every scheme, from SCHEMES.
Color[2][SCHEMES.length] theme_initial()
{
    Color[2][SCHEMES.length] c;
    foreach (size_t i, ref immutable SchemeInfo info; SCHEMES)
        c[i] = [ info.fg, info.bg ];
    return c;
}

/// Colors from a full table of `entries`. Every scheme must be there once,
/// with the sides SCHEMES draws.
Color[2][SCHEMES.length] theme_table(immutable(ThemeEntry)[] entries)
{
    Color[2][SCHEMES.length] c;
    bool[SCHEMES.length] seen;
    foreach (ref immutable ThemeEntry e; entries)
    {
        assert(seen[e.scheme] == false, SCHEMES[e.scheme].name ~ " twice");
        assert((e.fg.a != 0) == (SCHEMES[e.scheme].fg.a != 0), SCHEMES[e.scheme].name ~ " fg");
        assert((e.bg.a != 0) == (SCHEMES[e.scheme].bg.a != 0), SCHEMES[e.scheme].name ~ " bg");
        seen[e.scheme] = true;
        c[e.scheme] = [ e.fg, e.bg ];
    }
    foreach (size_t i, bool b; seen)
        assert(b, SCHEMES[i].name ~ " missing");
    return c;
}

/// Built-in theme names.
string[] theme_names()
{
    string[] names;
    foreach (ref immutable ThemeInfo t; THEMES)
        names ~= t.name;
    return names;
}

/// Use built-in theme `i`.
void theme_builtin(size_t i)
{
    schemeColors = THEMES[i].colors;
    parent = i;
    active = THEMES[i].name;
    userTheme = ThemeName.init;
    fileLines = null;
    ++stamp;
}

/// Index of built-in theme `name` in THEMES, or -1.
ptrdiff_t theme_find(string name)
{
    return THEMES.countUntil!(t => t.name == name);
}

/// User theme folder, or null.
string theme_dir()
{
    string dir = getUserConfigFolder();
    return dir ? buildPath(dir, "vddhx", "themes") : null;
}

/// File of user theme `name`, or null without a config folder.
string theme_path(ThemeName name)
{
    string dir = theme_dir();
    return dir ? buildPath(dir, name.text ~ THEME_EXT) : null;
}

/// User theme name, fit for a file name. Made by theme_name_parse.
struct ThemeName
{
    /// The name, empty for none.
    private string text;
}

/// Parse `name` into `n`: letters, digits, - and _, at most 64. False if unfit.
bool theme_name_parse(string name, out ThemeName n)
{
    if (name.length == 0 || name.length > 64)
        return false;
    foreach (char c; name)
        if (isAlphaNum(c) == false && c != '-' && c != '_')
            return false;
    n = ThemeName(name);
    return true;
}

/// Words of a theme file line, null for blank lines and comments.
string[] theme_words(string line)
{
    string text = strip(line);
    return text.length && text[0] != '#' ? split(text) : null;
}

/// Theme file `text` into `colors`, over its `base` theme (default the first),
/// setting `from` to it. Bad lines are logged.
void theme_read(const(string)[] text, string path,
    ref Color[2][SCHEMES.length] colors, ref size_t from)
{
    from = 0;
    foreach (string line; text)
    {
        string[] w = theme_words(line);
        if (w.length == 2 && w[0] == "base" && theme_find(w[1]) >= 0)
            from = theme_find(w[1]);
    }

    colors = THEMES[from].colors;
    foreach (size_t i, string line; text)
    {
        string[] w = theme_words(line);
        if (w.length == 0)
            continue;
        if (w.length == 2 && w[0] == "base" && theme_find(w[1]) >= 0)
            continue;
        Color[2] c;
        ptrdiff_t s = w.length == 3 && w[0] == "color" ? theme_index(w[1]) : -1;
        if (s < 0 || theme_parse(cast(Scheme) s, w[2], c) == false)
        {
            logWarning("%s:%u: ignored: %s", path, i + 1, line);
            continue;
        }
        foreach (size_t side; 0 .. 2)
            if (c[side].a)
                colors[s][side] = c[side];
    }
}

/// Theme file color lines for the sides that differ from the base theme.
string[] theme_lines()
{
    string[] lines;
    foreach (size_t i, ref immutable SchemeInfo info; SCHEMES)
    {
        string fg = theme_diff(cast(Scheme) i, 0);
        string bg = theme_diff(cast(Scheme) i, 1);
        if (fg.length || bg.length)
            lines ~= "color " ~ info.name ~ " " ~ (bg.length ? fg ~ ":" ~ bg : fg);
    }
    return lines;
}

/// Side of `s` for theme_lines, null if it matches the base theme.
string theme_diff(Scheme s, size_t side)
{
    Color c = schemeColors[s][side];
    return c == THEMES[parent].colors[s][side] ? null : theme_name(c);
}

/// `text` with its `base` and valid color lines swapped for the current ones,
/// where the first of them was (else at the end).
string[] theme_merge(const(string)[] text, string[] colors)
{
    string[] res;
    bool placed;
    foreach (string line; text)
    {
        string[] w = theme_words(line);
        Color[2] c;
        bool owned = (w.length == 2 && w[0] == "base") ||
            (w.length == 3 && w[0] == "color" && theme_index(w[1]) >= 0 &&
             theme_parse(cast(Scheme) theme_index(w[1]), w[2], c));
        if (owned == false)
        {
            res ~= line;
            continue;
        }
        if (placed)
            continue;
        res ~= "base " ~ THEMES[parent].name;
        res ~= colors;
        placed = true;
    }
    if (placed == false)
    {
        res ~= "base " ~ THEMES[parent].name;
        res ~= colors;
    }
    return res;
}

/// Write `text` to `path` via a temp file. Errors are logged.
bool theme_write(string path, const(string)[] text)
{
    try
    {
        mkdirRecurse(dirName(path));
        savefile_write(path, join(text, "\n") ~ "\n");
    }
    catch (Exception e)
    {
        logError("%s: %s", path, e.msg);
        return false;
    }
    return true;
}

/// Index of scheme `name`, or -1.
ptrdiff_t theme_index(string name)
{
    return SCHEMES.countUntil!(info => info.name == name);
}

/// Parse ddhx's FG:BG into `c` for scheme `s`. A side empty or `default` is
/// left unset (alpha 0). False on a bad color, or one for a side `s` doesn't draw.
bool theme_parse(Scheme s, string spec, out Color[2] c)
{
    if (spec.length == 0)
        return false;
    ptrdiff_t i = indexOf(spec, ':');
    string fg = i >= 0 ? spec[0 .. i] : spec;
    string bg = i >= 0 ? spec[i + 1 .. $] : null;
    return theme_part(fg, SCHEMES[s].fg.a != 0, c[0]) &&
        theme_part(bg, SCHEMES[s].bg.a != 0, c[1]);
}

/// One side of FG:BG into `c`, unset when empty. False if bad or not `drawn`.
bool theme_part(string text, bool drawn, out Color c)
{
    if (text.length == 0 || text == "default")
        return true;
    if (drawn == false)
        return false;
    return theme_value(text, c);
}

/// Color name or `#rrggbb` into `c`. False if neither.
bool theme_value(string text, out Color c)
{
    foreach (ref immutable NamedColor n; PALETTE)
    {
        if (n.name == text)
        {
            c = n.color;
            return true;
        }
    }

    if (text.length != 7 || text[0] != '#')
        return false;
    foreach (char ch; text[1 .. $])
        if (isHexDigit(ch) == false)
            return false;
    c = Color(
        to!ubyte(text[1 .. 3], 16),
        to!ubyte(text[3 .. 5], 16),
        to!ubyte(text[5 .. 7], 16),
        255);
    return true;
}

/// Palette name of `c`, else `#rrggbb`.
string theme_name(Color c)
{
    foreach (ref immutable NamedColor n; PALETTE)
        if (n.color == c)
            return n.name;
    return format("#%02x%02x%02x", c.r, c.g, c.b);
}

/// Size entries for text size `n`: the sections with a font size, offsets as
/// in dentrite's defaults (13 for most).
string theme_sizes(int n)
{
    static immutable string[] SAME = [ "text", "button", "checkbox", "radio", "textbox",
        "textarea", "textarea.code", "menu", "menubar", "tabs", "link", "hex", "crumbs" ];
    static immutable string[] SMALLER = [ "tooltip", "dock", "table", "text.mono",
        "text.monoMuted", "text.changed" ];
    string text;
    foreach (string sec; SAME)
        text ~= format("\n[%s]\nsize = %d\n", sec, n);
    foreach (string sec; SMALLER)
        text ~= format("\n[%s]\nsize = %d\n", sec, n - 1);
    text ~= format("\n[text.heading]\nsize = %d\n", n - 2);
    text ~= format("\n[text.title]\nsize = %d\n", n + 5);
    text ~= format("\n[dialog]\nsize = %d\n", n + 2);
    return text;
}

/// `c` as `#rrggbb`, or `#rrggbbaa` when translucent.
string theme_hexa(Color c)
{
    return c.a == 255 ? format("#%02x%02x%02x", c.r, c.g, c.b) :
        format("#%02x%02x%02x%02x", c.r, c.g, c.b, c.a);
}

unittest
{
    scope (exit) theme_defaults();

    assert(theme_color("zero", "red", true));
    assert(theme_fg(Scheme.zero) == Color(205, 49, 49, 255));
    assert(theme_overridden(Scheme.zero));
    assert(theme_color("bookmark", ":#102030", true));
    assert(theme_fg(Scheme.bookmark) == SCHEMES[Scheme.bookmark].fg);
    assert(theme_bg(Scheme.bookmark) == Color(0x10, 0x20, 0x30, 255));
    assert(theme_color("diff-changed", "#FFaa00:", true));
    assert(theme_fg(Scheme.diff_changed) == Color(255, 170, 0, 255));

    // Parts a scheme doesn't draw, bad colors and schemes.
    assert(theme_color("zero", "red:blue", false) == false);
    assert(theme_color("selection", "blue", false) == false);
    assert(theme_color("selection", ":blue", false));
    assert(theme_color("cursor", "invert", false) == false);
    assert(theme_color("zero", "#12345", false) == false);
    assert(theme_color("zero", "#12345g", false) == false);
    assert(theme_color("zero", "", false) == false);
    assert(theme_color("nope", "red", false) == false);

    assert(theme_spec(Scheme.bookmark) == "white:#102030");
    assert(theme_spec(Scheme.selection) == ":#30548c");

    assert(theme_color("zero", "default", true));
    assert(theme_fg(Scheme.zero) == SCHEMES[Scheme.zero].fg);
    assert(theme_overridden(Scheme.zero) == false);

    assert(theme_color("ui-button", "red", false) == false);
}

unittest
{
    scope (exit) theme_defaults();

    assert(theme_current() == "dark");
    assert(theme_use("light"));
    assert(theme_current() == "light");
    assert(theme_bg(Scheme.ui_canvas) == Color(255, 255, 255, 255));
    assert(theme_use("../light") == false);
    assert(theme_exists("dark"));

    // Overrides win over the theme and survive a switch.
    assert(theme_color("bookmark", ":red", true));
    assert(theme_use("dark"));
    assert(theme_bg(Scheme.bookmark) == Color(205, 49, 49, 255));
    assert(theme_fg(Scheme.bookmark) == SCHEMES[Scheme.bookmark].fg);

    // Built-in themes can't be edited.
    assert(theme_set(Scheme.zero, "red") == false);
    assert(theme_changed() == false);
}

unittest
{
    scope (exit) theme_defaults();

    // A user theme file, minus the disk: base theme, then color lines.
    string[] text = [
        "# mine",
        "color zero red",
        "base light",
        "color zero blue:green",
        "color selection :#102030",
        "color nope red",
    ];
    theme_read(text, "test", schemeColors, parent);
    fileLines = text;
    userTheme = ThemeName("mine");
    assert(parent == 1);
    assert(schemeColors[Scheme.zero][0] == Color(205, 49, 49, 255)); // bad line skipped
    assert(schemeColors[Scheme.selection][1] == Color(0x10, 0x20, 0x30, 255));
    assert(schemeColors[Scheme.normal] == THEMES[1].colors[Scheme.normal]);

    // Edits: an empty side takes the base theme's, Reset drops the line.
    assert(theme_set(Scheme.cursor, "white"));
    assert(theme_set(Scheme.bookmark, ":"));
    assert(theme_changed());
    theme_reset(Scheme.selection);
    assert(theme_lines() == [ "color zero red", "color cursor white" ]);

    // Saving keeps comments and bad lines, in place.
    assert(theme_merge(fileLines, theme_lines()) == [
        "# mine",
        "base light",
        "color zero red",
        "color cursor white",
        "color zero blue:green",
        "color nope red",
    ]);
    assert(theme_merge(null, null) == [ "base light" ]);

    ThemeName n;
    assert(theme_name_parse("my-theme_2", n) && n.text == "my-theme_2");
    assert(theme_name_parse("", n) == false);
    assert(theme_name_parse("a/b", n) == false);
    assert(theme_name_parse("a.b", n) == false);
}

version (Posix) unittest
{
    import std.file : exists, readText, rmdirRecurse, tempDir;
    import std.path : buildPath;
    import std.process : environment;

    // A user theme on disk: copy, edit, save, reload, list.
    string home = buildPath(tempDir(), "vddhx-theme-test");
    string old = environment.get("XDG_CONFIG_HOME");
    environment["XDG_CONFIG_HOME"] = home;
    scope (exit)
    {
        if (old is null)
            environment.remove("XDG_CONFIG_HOME");
        else
            environment["XDG_CONFIG_HOME"] = old;
        if (exists(home))
            rmdirRecurse(home);
        theme_defaults();
        theme_scan();
    }

    assert(theme_use("light"));
    assert(theme_copy("mine") is null);
    assert(theme_copy("mine") !is null); // taken
    assert(theme_copy("dark") !is null); // built-in
    assert(theme_current() == "mine" && theme_editable());
    assert(theme_set(Scheme.zero, "red"));
    assert(theme_save());
    assert(readText(theme_file()) == "base light\ncolor zero red\n");

    assert(theme_use("dark"));
    assert(theme_fg(Scheme.zero) == SCHEMES[Scheme.zero].fg);
    assert(theme_use("mine"));
    assert(theme_parent() == "light");
    assert(theme_fg(Scheme.zero) == Color(205, 49, 49, 255));
    assert(theme_bg(Scheme.ui_canvas) == Color(255, 255, 255, 255));
    assert(theme_list() == [ "dark", "light", "mine" ]);
}

unittest
{
    // Every role but `none` must be visible against the panel.
    foreach (StructureRole role; StructureRole.min .. cast(StructureRole)(StructureRole.max + 1))
    {
        Color c = theme_role(role);
        assert((role == StructureRole.none) == (c.a == 0));
    }

    // Classifier roles must match hex_classify's colors (which reads ASCII), so
    // unclaimed bytes look the same either way.
    import hexview : hex_classify;
    import ddhx.charset : ASCII;
    foreach (ubyte value; [0x00, 'A', '\n', 0x01, 0x7f, 0x80, 0xff])
        assert(theme_role(structure_classify(value, &ASCII))
            == hex_classify(0, value, null));

    assert(theme_edge(0) != theme_edge(1));

    // Shade differs, keeps alpha, and moves away from the nearer end.
    foreach (StructureRole role; StructureRole.min .. cast(StructureRole)(StructureRole.max + 1))
    {
        if (role == StructureRole.none)
            continue;
        Color base = theme_role(role);
        Color alt  = theme_role(role, true);
        assert(base != alt);
        assert(base.a == alt.a);
    }

    assert(theme_role(StructureRole.printable, true).r < theme_role(StructureRole.printable).r);
    assert(theme_role(StructureRole.reserved, true).r > theme_role(StructureRole.reserved).r);
}

unittest
{
    import dentrite.host : LibraryStyles;
    import dentrite.theme : Theme;
    import dentrite.dock : DockStyle;
    import dentrite.text : Features;
    import dentrite.widgets.button : ButtonStyle;
    import dentrite.widgets.textarea : TextAreaStyle;
    import hexgrid : HexStyle;
    import ui.crumbs : CrumbStyle;
    scope (exit) theme_defaults();

    // Every field and token resolves, in both built-in themes.
    foreach (string name; theme_names())
    {
        assert(theme_use(name));
        new Theme(theme_text(), name).check!(LibraryStyles, HexStyle, CrumbStyle)();
        new Theme(theme_text(15), name).check!(LibraryStyles, HexStyle, CrumbStyle)();
        new Theme(theme_text(15, false), name).check!(LibraryStyles, HexStyle, CrumbStyle)();
    }

    // Color lines reach the styles.
    assert(theme_color("ui-button", ":red", true));
    Theme t = new Theme(theme_text(), "test");
    assert(t.style!ButtonStyle(null).fill == Color(205, 49, 49, 255));

    // Expressions follow the schemes.
    Color red = theme_fg(Scheme.diff_changed);
    Color ink = theme_fg(Scheme.ui_window);
    assert(t.style!ButtonStyle("danger").fillHover == red.mix(ink, 0.2f));
    assert(t.style!DockStyle(null).drop == theme_alpha(theme_fg(Scheme.ui_accent), 0x40));

    // Text size reaches the hex panel.
    assert(new Theme(theme_text(15), "test").style!HexStyle(null).size == 15);

    // Turning ligatures off reaches the script editor.
    enum Features OFF = Features.noLigatures | Features.noContextual;
    assert(t.style!TextAreaStyle("code").features == Features.none);
    assert(new Theme(theme_text(15, false), "test").style!TextAreaStyle("code").features == OFF);
}
