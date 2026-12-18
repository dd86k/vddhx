/// How bytes are shown: columns, charset, address base, fonts, theme, zoom.
module ui.display;

import std.conv : ConvException, to;
import std.format : sformat, formattedWrite;
import std.string : strip;
import std.traits : EnumMembers;

import ddhx.charset : Charset, charsets;
import ddlogger;
import hexview;
import omnibar;
import preferences : Minimap, prefs, prefs_save, prefs_theme_name, FONT_SIZE_MAX,
    FONT_SIZE_MIN;
import theme : theme_use;
import ui;
import ui.host;

package:

/// Set the minimap to `mode`.
public void ui_minimap(Minimap mode)
{
    prefs.minimap = mode;
    cast(void) prefs_save();
}
/// Minimap mode that toggle-minimap brings back.
private Minimap minimapShown = Minimap.on;

/// Toggle window chrome. Saved immediately like all settings.
public void ui_toggle_minimap()
{
    if (prefs.minimap == Minimap.off)
        prefs.minimap = minimapShown;
    else
    {
        minimapShown = prefs.minimap;
        prefs.minimap = Minimap.off;
    }
    cast(void) prefs_save();
}
/// Ditto.
public void ui_toggle_crumbs()
{
    prefs.crumbs = prefs.crumbs == false;
    cast(void) prefs_save();
}
/// Ditto.
public void ui_toggle_field_tips()
{
    prefs.fieldTips = prefs.fieldTips == false;
    cast(void) prefs_save();
}
/// Ditto.
public void ui_toggle_diff_caret()
{
    prefs.diffCaret = prefs.diffCaret == false;
    cast(void) prefs_save();
}

/// Font settings wait for the next frame start, see ui_fonts.
__gshared bool fontsPending, fontsSave;

/// Apply prefs.font and prefs.monofont at the next frame start, then save
/// them if `save`. A saved font that fails to open is put back.
public void ui_fonts(bool save)
{
    fontsPending = true;
    fontsSave |= save;
    ui_wakeup();
}

/// Font dialog for the UI (`mono` false) or hex panel font. OK sets the font
/// and the text size.
public void ui_font_dialog(bool mono)
{
    string* spec = mono ? &prefs.monofont : &prefs.font;
    host_font_dialog(mono, *spec, prefs.fontsize, FONT_SIZE_MIN, FONT_SIZE_MAX, (string picked, int size) {
        *spec = picked;
        prefs.fontsize = size;
        ui_zoom(0);
        ui_fonts(true);
    });
}

/// File picker for the UI (`mono` false) or hex panel font.
public void ui_font_file_dialog(bool mono)
{
    static immutable PickFilter[1] filter = [ PickFilter("Fonts", "ttf;otf;ttc") ];
    pendingPick = mono ? Pick.monofont : Pick.font;
    ui_file_dialog(&ui_on_file_picked, false, filter);
}

/// Open the pending font settings, see ui_fonts.
void ui_fonts_apply()
{
    if (fontsPending == false)
        return;
    fontsPending = false;

    string*[2] specs = [ &prefs.font, &prefs.monofont ];
    foreach (size_t i, string* spec; specs)
    {
        bool mono = i == 1;
        if (host_set_font(mono, *spec))
            continue;
        ui_status("%s font not found: %s", mono ? "hex" : "UI", *spec);
        // Keep the file's value at startup: the font may come back.
        if (fontsSave)
            *spec = host_font_spec(mono);
    }

    if (fontsSave)
        cast(void) prefs_save();
    fontsSave = false;
}

/// OS in dark mode as of the last ui_theme_apply. Unknown counts as dark.
__gshared bool systemDark = true;

/// Use the theme .vddhxrc picks: `theme`, or under `auto` `theme-dark` or
/// `theme-light` by the OS mode. Call on load and when either changes.
public void ui_theme_apply()
{
    systemDark = host_dark();
    string name = prefs_theme_name(prefs, systemDark);
    if (theme_use(name) == false)
        logWarning("theme %s could not be read", name);
}

/// Ditto, whether the OS was in dark mode.
public bool ui_system_dark()
{
    return systemDark;
}

/// Session zoom in points, on top of the saved text size.
__gshared int zoom;

/// Grow (1) or shrink (-1) the text a point for this session, or go back to
/// the saved size (0). Also applies a changed saved size.
public void ui_zoom(int step)
{
    int pt = step ? prefs.fontsize + zoom + step : prefs.fontsize;
    if (pt < FONT_SIZE_MIN) pt = FONT_SIZE_MIN;
    if (pt > FONT_SIZE_MAX) pt = FONT_SIZE_MAX;
    zoom = pt - prefs.fontsize;
    host_set_size(pt);
    if (step)
        ui_status("text size %d pt", pt);
}

/// Set the document's charset (shared by its views). No message: the lane
/// header shows it.
public void ui_charset_set(immutable(Charset)* set)
{
    focusedDoc.charset = set;
}

/// Set the focused view's offset base. Per view like columns, splits inherit
/// it. No message: the menu and the lane headers show it.
public void ui_address_set(HexBase base)
{
    focusedView.hex.offsetBase = base;
}

/// Offset for labels and messages, formatted with `%s` in a view's base. Text
/// stays valid Go to input: 0x for hex, a leading zero for octal, so decimal
/// is never zero-padded.
struct Offset
{
    long at;        /// Document offset.
    HexBase base;   /// Base to print in.
    bool pad;       /// Zero-pad hex and octal to 8 digits.

    /// Write the text to `sink`.
    void toString(scope void delegate(const(char)[]) sink) const
    {
        final switch (base)
        {
        case HexBase.hex: sink.formattedWrite(pad ? "0x%08x" : "0x%x", at); break;
        case HexBase.dec: sink.formattedWrite("%d", at);                    break;
        case HexBase.oct: sink.formattedWrite(pad ? "0%08o" : "0%o", at);   break;
        }
    }
}

unittest
{
    import address : address_parse;

    char[32] buf = void;
    assert(sformat(buf, "%s", Offset(0x1f, HexBase.hex, true)) == "0x0000001f");
    assert(sformat(buf, "%s", Offset(0x1f, HexBase.hex)) == "0x1f");
    assert(sformat(buf, "%s", Offset(31, HexBase.dec, true)) == "31");
    assert(sformat(buf, "%s", Offset(31, HexBase.oct)) == "037");
    assert(sformat(buf, "%s", Offset(31, HexBase.oct, true)) == "000000037");
    assert(address_parse("037", 0, 64).pos == 31); // round-trips through Go to
}

/// `at` in the focused view's offset base, see Offset. `pad` for list rows.
Offset ui_offset(long at, bool pad = false)
{
    return Offset(at, focusedView.hex.offsetBase, pad);
}

/// Panel text lane hook. Bound per frame in ui_pane to the document.
const(char)[] ui_charset_text(ubyte value, void* user)
{
    return (cast(const(Document)*) user).charset.glyph(value);
}

/// Set the focused view's bytes per row. 0 fits the pane. Per view (splits may
/// differ). Splits inherit it.
/// Returns: False if out of range, view unchanged.
public bool ui_columns_set(int cols)
{
    if (cols < 0 || cols > HEX_COLUMNS_MAX)
        return false;

    focusedView.hex.autoColumns = cols == 0;
    if (cols > 0)
        focusedView.hex.columns = cols;
    return true;
}

/// Focused view's columns, 0 when auto.
int ui_columns()
{
    return focusedView.hex.autoColumns ? 0 : focusedView.hex.columns;
}

/// Width text for prompt rows. Arena-backed, see ui_columns_label for the
/// menu's copy.
string ui_columns_name(int cols)
{
    if (cols == 0)
        return "auto";

    char[8] buf = void;
    return ui_row_text(sformat(buf, "%d", cols));
}

/// Width text for the menu's shortcut column. Own buffer, since the arena is
/// reset each frame.
const(char)[] ui_columns_label()
{
    if (focusedView.hex.autoColumns)
        return "auto";

    __gshared char[8] buf;
    return sformat(buf, "%d", focusedView.hex.columns);
}

/// Parse a columns prompt answer: a decimal count, or ddhx's auto keywords.
/// Decimal only, like ddhx's `columns`. Blank is invalid.
/// Returns: False if invalid, `cols` untouched.
bool ui_columns_parse(const(char)[] typed, out int cols)
{
    const(char)[] text = strip(typed);
    if (text.length == 0)
        return false;

    // ddhx accepts both. "autoresize" is its option name.
    if (text == "auto" || text == "autoresize")
        return true; // auto is 0

    try
        cols = to!int(text);
    catch (ConvException)
        return false;

    return cols >= 0 && cols <= HEX_COLUMNS_MAX;
}

unittest
{
    int cols;
    assert(ui_columns_parse("16", cols) && cols == 16);
    assert(ui_columns_parse("  32  ", cols) && cols == 32);
    assert(ui_columns_parse("1", cols) && cols == 1);

    // Auto is 0, both names.
    cols = 99;
    assert(ui_columns_parse("auto", cols) && cols == 0);
    cols = 99;
    assert(ui_columns_parse("autoresize", cols) && cols == 0);
    // Typed zero too, like ddhx.
    assert(ui_columns_parse("0", cols) && cols == 0);

    assert(ui_columns_parse("", cols) == false);
    assert(ui_columns_parse("   ", cols) == false);
    assert(ui_columns_parse("wide", cols) == false);
    assert(ui_columns_parse("16 bytes", cols) == false);
    assert(ui_columns_parse("0x10", cols) == false); // decimal only
    assert(ui_columns_parse("-8", cols) == false);
    assert(ui_columns_parse("257", cols) == false);  // over HEX_COLUMNS_MAX
    assert(ui_columns_parse("999999999999", cols) == false); // over int
}

/// Prompt for columns. A prompt, not a cycle, so any count can be typed.
/// Common widths are listed.
public void ui_columns_prompt()
{
    if (ui_on_hex() == false)
        return;
    settingPreview = SettingPreview(&focusedView(), &focusedDoc(), focusedView.hex.columns,
        focusedView.hex.autoColumns, focusedDoc.charset, focusedView.hex.offsetBase, true);
    promptKind = PromptKind.columns;
    omni_prompt(omni, "count, or auto to fit the pane");
    omni_select(omni, ui_columns_index(ui_columns()));
}

/// Prompt for the text lane charset. Closed list. Typing narrows it.
public void ui_charset_prompt()
{
    if (ui_on_hex() == false)
        return;
    settingPreview = SettingPreview(&focusedView(), &focusedDoc(), focusedView.hex.columns,
        focusedView.hex.autoColumns, focusedDoc.charset, focusedView.hex.offsetBase, true);
    promptKind = PromptKind.charset;
    omni_prompt(omni, "ascii, cp437, ebcdic037, macroman, latin1, win1252");
    // Rows follow ddhx's list order.
    omni_select(omni, ui_charset_index(focusedDoc.charset));
}

/// Prompt for the offset base. Closed list, ddhx's names.
public void ui_address_prompt()
{
    if (ui_on_hex() == false)
        return;
    settingPreview = SettingPreview(&focusedView(), &focusedDoc(), focusedView.hex.columns,
        focusedView.hex.autoColumns, focusedDoc.charset, focusedView.hex.offsetBase, true);
    promptKind = PromptKind.address;
    omni_prompt(omni, "hex, dec, oct");
    omni_select(omni, focusedView.hex.offsetBase);
}

/// Suggested widths (0 = auto). Others are typed.
immutable int[5] COLUMN_SUGGESTED = [ 8, 16, 24, 32, 0 ];

/// Suggested widths plus the current one if not among them. Ascending, auto
/// last. The current width needs a row since the highlight opens on it and
/// browsing applies rows.
/// Returns: Entries filled in `offered`.
size_t ui_columns_offered(int current, out int[COLUMN_SUGGESTED.length + 1] offered)
{
    size_t n;
    bool placed = current == 0; // auto is already listed, last

    foreach (int cols; COLUMN_SUGGESTED)
    {
        if (placed == false && (cols == 0 || cols >= current))
        {
            if (cols != current)
                offered[n++] = current;
            placed = true;
        }
        offered[n++] = cols;
    }
    return n;
}

unittest
{
    int[COLUMN_SUGGESTED.length + 1] got;

    // Suggested width: list unchanged.
    assert(ui_columns_offered(16, got) == 5);
    assert(got[0 .. 5] == [ 8, 16, 24, 32, 0 ]);
    assert(ui_columns_offered(0, got) == 5);   // auto
    assert(got[0 .. 5] == [ 8, 16, 24, 32, 0 ]);
    assert(ui_columns_offered(8, got) == 5);   // first
    assert(got[0 .. 5] == [ 8, 16, 24, 32, 0 ]);

    // Others are inserted in order.
    assert(ui_columns_offered(48, got) == 6);
    assert(got[0 .. 6] == [ 8, 16, 24, 32, 48, 0 ]); // before auto
    assert(ui_columns_offered(10, got) == 6);
    assert(got[0 .. 6] == [ 8, 10, 16, 24, 32, 0 ]);
    assert(ui_columns_offered(1, got) == 6);
    assert(got[0 .. 6] == [ 1, 8, 16, 24, 32, 0 ]); // first

    // Highlight index.
    assert(ui_columns_index(16) == 1);
    assert(ui_columns_index(0) == 4);
    assert(ui_columns_index(48) == 4);
    assert(ui_columns_index(10) == 1);
}

/// Columns when the prompt opened (before browsing), else the current width.
int ui_columns_baseline()
{
    if (settingPreview.active)
        return settingPreview.autoColumns ? 0 : settingPreview.columns;
    return ui_columns();
}

/// Ditto for the charset prompt.
immutable(Charset)* ui_charset_baseline()
{
    return settingPreview.active ? settingPreview.charset : focusedDoc.charset;
}

/// Index in ddhx's charset list (row order).
int ui_charset_index(immutable(Charset)* set)
{
    foreach (size_t i, immutable(Charset)* s; charsets)
        if (s == set)
            return cast(int) i;
    return 0;
}

/// Index in the offered widths, for the initial highlight.
int ui_columns_index(int current)
{
    int[COLUMN_SUGGESTED.length + 1] offered = void;
    size_t n = ui_columns_offered(current, offered);
    foreach (size_t i; 0 .. n)
        if (offered[i] == current)
            return cast(int) i;
    return 0;
}

/// Columns prompt rows: offered widths, plus a pinned readout when the typed
/// text matches none.
void ui_columns_rows(scope void delegate(string, string, int, bool, bool, string) put)
{
    // Use the opening width, else rows reshuffle while browsing.
    int current = ui_columns_baseline();
    int[COLUMN_SUGGESTED.length + 1] offered = void;
    size_t n = ui_columns_offered(current, offered);

    const(char)[] query = omni_query(omni);
    int typed;
    if (ui_columns_parse(query, typed))
    {
        bool listed;
        foreach (size_t i; 0 .. n)
            if (offered[i] == typed)
                listed = true;
        if (listed == false)
        {
            char[64] buf = void;
            put(ui_columns_name(typed),
                ui_row_text(sformat(buf, "%d bytes to the row", typed)),
                typed, false, true, null);
        }
    }
    else if (query.length)
    {
        // Everything else is filtered out. An empty list looks unresponsive.
        put("not a column count", "a number up to 256, or auto", -1, false, true, null);
    }

    foreach (size_t i; 0 .. n)
    {
        int cols = offered[i];
        string detail = cols == 0 ? "fit the row to the pane" : null;
        if (cols == current)
            detail = cols == 0 ? "current, fitting the pane" : "current";
        put(ui_columns_name(cols), detail, cols, false, false,
            cols == 0 ? "fit resize pane window" : null);
    }
}

/// Charset rows: ddhx names, full name as detail ("code page", "roman" match).
void ui_charset_rows(scope void delegate(string, string, int, bool, bool, string) put)
{
    immutable(Charset)* current = ui_charset_baseline();
    foreach (size_t i, immutable(Charset)* set; charsets)
    {
        string detail = set.name;
        if (set == current)
            detail = ui_row_text(detail ~ "  -  current");
        put(set.id, detail, cast(int) i, false, false, null);
    }
}

/// Offset base prompt rows, in HexBase order.
void ui_address_rows(scope void delegate(string, string, int, bool, bool, string) put)
{
    HexBase current = settingPreview.active ? settingPreview.offsetBase : focusedView.hex.offsetBase;
    foreach (HexBase base; EnumMembers!HexBase)
    {
        string detail = ui_address_name(base);
        if (base == current)
            detail = ui_row_text(detail ~ "  -  current");
        put(ui_address_label(base), detail, base, false, false, null);
    }
}

/// Short name of `base`, as in ddhx's `address`.
string ui_address_label(HexBase base)
{
    final switch (base)
    {
    case HexBase.hex: return "hex";
    case HexBase.dec: return "dec";
    case HexBase.oct: return "oct";
    }
}

/// Full name of `base`.
string ui_address_name(HexBase base)
{
    final switch (base)
    {
    case HexBase.hex: return "Hexadecimal";
    case HexBase.dec: return "Decimal";
    case HexBase.oct: return "Octal";
    }
}

/// Settings before browsing, restored on cancel. Like Preview, for settings
/// that preview on the grid.
struct SettingPreview
{
    View* view;
    Document* doc;
    int columns;
    bool autoColumns;
    immutable(Charset)* charset;
    HexBase offsetBase;
    bool active;
}
/// Ditto.
__gshared SettingPreview settingPreview;

/// Apply the highlighted row while browsing. Reverted by ui_setting_restore
/// unless taken.
void ui_setting_preview(OmniMode mode)
{
    if (mode != OmniMode.prompt || ui_omni_active() == false
        || promptKind == PromptKind.markName || promptKind == PromptKind.openDevice
        || promptKind == PromptKind.write || promptKind == PromptKind.select)
    {
        ui_setting_restore(); // box moved on or another question
        return;
    }
    if (settingPreview.active == false)
        return;

    // Preview on arrow keys only: while typing, the list re-ranks every key and
    // lags a frame, so previews would strobe. Show the original until Enter.
    if (omni_query(omni).length)
    {
        ui_setting_rewind();
        return;
    }

    int id = omni_current(omni);
    if (id < 0)
        return; // no row: keep the last preview

    if (promptKind == PromptKind.columns)
        cast(void) ui_columns_set(id);
    else if (promptKind == PromptKind.address)
    {
        if (id <= HexBase.max)
            ui_address_set(cast(HexBase) id);
    }
    else if (id < charsets.length)
        ui_charset_set(charsets[id]);
}

/// Revert the settings to their opening values, keeping the browse.
void ui_setting_rewind()
{
    if (settingPreview.active == false)
        return;

    // Use the captured view/document. Still valid since the box has the keyboard.
    settingPreview.view.hex.columns = settingPreview.columns;
    settingPreview.view.hex.autoColumns = settingPreview.autoColumns;
    settingPreview.doc.charset = settingPreview.charset;
    settingPreview.view.hex.offsetBase = settingPreview.offsetBase;
}

/// Ditto, ending the browse.
void ui_setting_restore()
{
    ui_setting_rewind();
    settingPreview = SettingPreview.init;
}

/// Ditto, keeping the browse result (row taken).
void ui_setting_drop()
{
    settingPreview = SettingPreview.init;
}

/// Apply the columns prompt answer. `id` is the width.
void ui_columns_commit(int id)
{
    if (id < 0) // the invalid-input row
        return;
    if (ui_columns_set(id) == false)
        ui_status("columns: %d is past the %d the grid draws", id, HEX_COLUMNS_MAX);
}
