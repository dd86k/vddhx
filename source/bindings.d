/// Key bindings: chords to commands, set by .vddhxrc's `bind KEY COMMAND` and
/// `unbind KEY` lines, with ddhx's key and command names.
///
/// Like ddhx, unbinding a key restores its default command if it has one, so a
/// default key can be moved to another command but never left unbound.
/// Authors: dd86k <dd@dax.moe>
module bindings;

import std.algorithm.searching : startsWith;
import std.algorithm.sorting : sort;
import std.array : split, join;
import std.ascii : isAlphaNum, isPrintable, toUpper;
import std.conv : to;
import std.uni : toLower;
import std.utf : decode, UTFException;

import ui;

/// SDL3 key codes the bindings name: characters as their code point, other
/// keys as scan code with bit 30 set. Same values as dentrite's Key.
enum : uint
{
    KEY_BACKSPACE = 0x08,           /// Backspace.
    KEY_TAB       = 0x09,           /// Tab.
    KEY_RETURN    = 0x0d,           /// Enter.
    KEY_ESCAPE    = 0x1b,           /// Esc.
    KEY_SPACE     = 0x20,           /// Space bar.
    KEY_PLUS      = 0x2b,           /// `+`.
    KEY_MINUS     = 0x2d,           /// `-`.
    KEY_0         = 0x30,           /// `0`, `1` .. `9` follow.
    KEY_1         = 0x31,           /// `1`.
    KEY_EQUALS    = 0x3d,           /// `=`.
    KEY_BACKSLASH = 0x5c,           /// `\`.
    KEY_B         = 0x62,           /// Letters are lowercase code points.
    KEY_H         = 0x68,           /// Ditto.
    KEY_S         = 0x73,           /// Ditto.
    KEY_DELETE    = 0x7f,           /// Delete.
    KEY_F1        = 0x4000_003a,    /// F1.
    KEY_F2        = 0x4000_003b,    /// F2.
    KEY_F3        = 0x4000_003c,    /// F3.
    KEY_F4        = 0x4000_003d,    /// F4.
    KEY_F5        = 0x4000_003e,    /// F5.
    KEY_F6        = 0x4000_003f,    /// F6.
    KEY_F7        = 0x4000_0040,    /// F7.
    KEY_F8        = 0x4000_0041,    /// F8.
    KEY_F9        = 0x4000_0042,    /// F9.
    KEY_F10       = 0x4000_0043,    /// F10.
    KEY_F11       = 0x4000_0044,    /// F11.
    KEY_F12       = 0x4000_0045,    /// F12.
    KEY_INSERT    = 0x4000_0049,    /// Insert.
    KEY_HOME      = 0x4000_004a,    /// Home.
    KEY_PAGEUP    = 0x4000_004b,    /// Page Up.
    KEY_END       = 0x4000_004d,    /// End.
    KEY_PAGEDOWN  = 0x4000_004e,    /// Page Down.
    KEY_RIGHT     = 0x4000_004f,    /// Right arrow.
    KEY_LEFT      = 0x4000_0050,    /// Left arrow.
    KEY_DOWN      = 0x4000_0051,    /// Down arrow.
    KEY_UP        = 0x4000_0052,    /// Up arrow.
    KEY_KP_MINUS  = 0x4000_0056,    /// Keypad `-`.
    KEY_KP_PLUS   = 0x4000_0057,    /// Keypad `+`.
    KEY_KP_ENTER  = 0x4000_0058,    /// Keypad Enter.
    KEY_KP_1      = 0x4000_0059,    /// Keypad `1`, `2` .. `9` follow.
    KEY_KP_9      = 0x4000_0061,    /// Keypad `9`.
    KEY_KP_0      = 0x4000_0062,    /// Keypad `0`.
    KEY_KP_EQUALS = 0x4000_0067,    /// Keypad `=`.
}

/// Chord modifier bits.
enum : ubyte
{
    MOD_CTRL  = 1,  /// Either Ctrl.
    MOD_ALT   = 2,  /// Either Alt.
    MOD_SHIFT = 4,  /// Either Shift.
}

/// A key with modifiers, or a typed character.
struct Chord
{
    uint key;   /// SDL keycode, or the code point when `text` is set.
    ubyte mods; /// MOD_* bits, zero for text.
    /// Matched on the typed character, so it follows the keyboard layout
    /// (brackets behind AltGr). Plain punctuation and non-ASCII keys.
    bool text;
}

/// Bindable command: rc name, command code, default keys in rc syntax
/// (space-separated).
struct Command
{
    /// Command name, akin to ddhx: "replace".
    string name;
    /// CMD_* command ID.
    int id;
    /// Text representation of the shortcut.
    string keys;
    /// If set, also runs while the omnibar has the keyboard.
    bool global;
    /// Pretty name label used in omnibar, null to take the '>' command's.
    string label;
}

/// All bindable commands, in list order. Names are ddhx's where it has the
/// command. Caret moves come last.
immutable Command[] BINDABLE = [
    Command("omnibar",          CMD_OMNIBAR,        "ctrl+e",               true,  "Omnibar"),
    Command("menu",             CMD_MENU,           "ctrl+shift+p",         true,  "Omnibar, on Commands"),
    Command("new-tab",          CMD_NEW_TAB,        "ctrl+t"),
    Command("open",             CMD_OPEN,           "ctrl+o"),
    Command("open-device",      CMD_OPEN_DEVICE,    ""),
    Command("clear-recent",     CMD_RECENT_CLEAR,   ""),
    Command("project-open",     CMD_PROJECT_OPEN,   ""),
    Command("project-save",     CMD_PROJECT_SAVE,   ""),
    Command("project-save-as",  CMD_PROJECT_SAVE_AS, ""),
    Command("save",             CMD_SAVE,           "ctrl+s"),
    Command("save-as",          CMD_SAVE_AS,        "ctrl+shift+s"),
    Command("export-range",     CMD_EXPORT,         ""),
    Command("close-tab",        CMD_CLOSE_TAB,      "ctrl+w"),
    Command("close-others",     CMD_CLOSE_OTHERS,   ""),
    Command("tab-next",         CMD_TAB_NEXT,       "ctrl+tab",             false, "Next Tab"),
    Command("tab-prev",         CMD_TAB_PREV,       "ctrl+shift+tab",       false, "Previous Tab"),
    Command("toggle-readonly",  CMD_READONLY,       ""),
    Command("refresh",          CMD_REFRESH,        "ctrl+l"),
    Command("reload",           CMD_RELOAD,         ""),
    Command("diff-file",        CMD_COMPARE,        ""),
    Command("diff-stop",        CMD_COMPARE_STOP,   ""),
    Command("diff-next",        CMD_DIFF_NEXT,      "}"),
    Command("diff-prev",        CMD_DIFF_PREV,      "{"),
    Command("toggle-diff-caret", CMD_DIFF_CARET,    ""),
    Command("toggle-diff-align", CMD_DIFF_ALIGN,    ""),
    Command("undo",             CMD_UNDO,           "ctrl+z"),
    Command("redo",             CMD_REDO,           "ctrl+y ctrl+shift+z"),
    Command("cut",              CMD_CUT,            "ctrl+x"),
    Command("cut-text",         CMD_CUT_TEXT,       "ctrl+shift+x"),
    Command("copy",             CMD_COPY,           "ctrl+c"),
    Command("copy-text",        CMD_COPY_TEXT,      "ctrl+shift+c"),
    Command("paste",            CMD_PASTE,          "ctrl+v"),
    Command("replace",          CMD_REPLACE,        ""),
    Command("insert",           CMD_INSERT,         ""),
    Command("replace-range",    CMD_REPLACE_RANGE,  ""),
    Command("insert-range",     CMD_INSERT_RANGE,   ""),
    Command("replace-file",     CMD_REPLACE_FILE,   ""),
    Command("insert-file",      CMD_INSERT_FILE,    ""),
    Command("goto",             CMD_GOTO,           "ctrl+g",               true),
    Command("goto-field",       CMD_STRUCTURE,      ""),
    Command("find",             CMD_FIND,           "ctrl+f",               true),
    Command("find-back",        CMD_FIND_BACK,      "ctrl+shift+f",         true),
    Command("find-next",        CMD_FIND_NEXT,      "ctrl+n"),
    Command("find-prev",        CMD_FIND_PREV,      "ctrl+shift+n"),
    Command("find-bookmark",    CMD_MARK_ALL,       ""),
    Command("find-replace",     CMD_FIND_REPLACE,   "ctrl+r",               true),
    Command("find-replace-next", CMD_FIND_REPLACE_NEXT, "ctrl+shift+r"),
    Command("find-replace-all", CMD_FIND_REPLACE_ALL, ""),
    Command("toggle-inspector", CMD_INSPECT,        "alt+i",                true),
    Command("bookmark-toggle",  CMD_MARK,           "ctrl+b"),
    Command("bookmark-name",    CMD_MARK_NAME,      "ctrl+shift+b"),
    Command("bookmark-next",    CMD_MARK_NEXT,      "]"),
    Command("bookmark-prev",    CMD_MARK_PREV,      "["),
    Command("bookmark-list",    CMD_MARK_LIST,      ""),
    Command("bookmark-clear",   CMD_MARK_CLEAR,     ""),
    Command("bookmark-load",    CMD_MARK_LOAD,      ""),
    Command("bookmark-save",    CMD_MARK_SAVE,      ""),
    Command("split",            CMD_SPLIT,          "ctrl+\\"),
    Command("split-down",       CMD_SPLIT_DOWN,     "ctrl+shift+\\"),
    Command("pane-close",       CMD_CLOSE_PANE,     ""),
    Command("pane-next",        CMD_PANE_NEXT,      ""),
    Command("pane-prev",        CMD_PANE_PREV,      ""),
    Command("tab-move",         CMD_TAB_MOVE,       "ctrl+shift+m"),
    Command("tab-move-left",    CMD_TAB_LEFT,       "ctrl+shift+page-up"),
    Command("tab-move-right",   CMD_TAB_RIGHT,      "ctrl+shift+page-down"),
    // Ctrl+Shift+= is Ctrl++ on US layouts. Keypad keys arrive as their main ones.
    Command("zoom-in",          CMD_ZOOM_IN,        "ctrl+= ctrl+shift+= ctrl++", true),
    Command("zoom-out",         CMD_ZOOM_OUT,       "ctrl+-",               true),
    Command("zoom-reset",       CMD_ZOOM_RESET,     "ctrl+0",               true),
    Command("toggle-minimap",   CMD_MINIMAP,        ""),
    Command("minimap-off",      CMD_MINIMAP_OFF,    ""),
    Command("minimap-classes",  CMD_MINIMAP_CLASSES, ""),
    Command("minimap-entropy",  CMD_MINIMAP_ENTROPY, ""),
    Command("toggle-breadcrumbs", CMD_CRUMBS,       ""),
    Command("toggle-field-tooltips", CMD_FIELD_TIPS, ""),
    Command("toggle-endian",    CMD_ENDIAN,         ""),
    Command("toggle-endian-record", CMD_ENDIAN_RECORD, ""),
    Command("columns",          CMD_COLUMNS,        ""),
    Command("charset",          CMD_CHARSET,        ""),
    Command("address",          CMD_ADDRESS,        ""),
    Command("hash",             CMD_HASH,           ""),
    Command("structure-set",    CMD_STRUCTURE_SET,  ""),
    Command("structure-edit",   CMD_SCRIPT,         ""),
    Command("structure-open",   CMD_SCRIPT_LOAD,    ""),
    Command("structure-folder", CMD_SCRIPT_FOLDER,  ""),
    Command("structure-jump",   CMD_STRUCTURE_JUMP, "f12"),
    Command("settings",         CMD_SETTINGS,       ""),
    Command("shortcuts",        CMD_KEYS,           ""),
    Command("about",            CMD_ABOUT,          ""),
    Command("quit",             CMD_QUIT,           "ctrl+q"),
    Command("left",             CMD_LEFT,           "left-arrow",           false, "Move Left"),
    Command("right",            CMD_RIGHT,          "right-arrow",          false, "Move Right"),
    Command("up",               CMD_UP,             "up-arrow",             false, "Move Up a Row"),
    Command("down",             CMD_DOWN,           "down-arrow",           false, "Move Down a Row"),
    Command("home",             CMD_HOME,           "home",                 false, "Go to Row Start"),
    Command("end",              CMD_END,            "end",                  false, "Go to Row End"),
    Command("top",              CMD_TOP,            "ctrl+home",            false, "Go to File Start"),
    Command("bottom",           CMD_BOTTOM,         "ctrl+end",             false, "Go to File End"),
    Command("page-up",          CMD_PAGE_UP,        "page-up",              false, "Page Up"),
    Command("page-down",        CMD_PAGE_DOWN,      "page-down",            false, "Page Down"),
    Command("view-up",          CMD_VIEW_UP,        "ctrl+up-arrow",        false, "Scroll Up a Row"),
    Command("view-down",        CMD_VIEW_DOWN,      "ctrl+down-arrow",      false, "Scroll Down a Row"),
    Command("skip-front",       CMD_SKIP_NEXT,      "ctrl+right-arrow"),
    Command("skip-back",        CMD_SKIP_PREV,      "ctrl+left-arrow"),
    Command("select-left",      CMD_SELECT_LEFT,    "shift+left-arrow",     false, "Select Left"),
    Command("select-right",     CMD_SELECT_RIGHT,   "shift+right-arrow",    false, "Select Right"),
    Command("select-up",        CMD_SELECT_UP,      "shift+up-arrow",       false, "Select Up a Row"),
    Command("select-down",      CMD_SELECT_DOWN,    "shift+down-arrow",     false, "Select Down a Row"),
    Command("select-home",      CMD_SELECT_HOME,    "shift+home",           false, "Select to Row Start"),
    Command("select-end",       CMD_SELECT_END,     "shift+end",            false, "Select to Row End"),
    Command("select-top",       CMD_SELECT_TOP,     "ctrl+shift+home",      false, "Select to File Start"),
    Command("select-bottom",    CMD_SELECT_BOTTOM,  "ctrl+shift+end",       false, "Select to File End"),
    Command("select-page-up",   CMD_SELECT_PAGE_UP, "shift+page-up",        false, "Select a Page Up"),
    Command("select-page-down", CMD_SELECT_PAGE_DOWN, "shift+page-down",    false, "Select a Page Down"),
    Command("select-skip-front", CMD_SKIP_SEL_NEXT, "ctrl+shift+right-arrow"),
    Command("select-skip-back", CMD_SKIP_SEL_PREV,  "ctrl+shift+left-arrow"),
    Command("select",           CMD_SELECT_RANGE,   ""),
];

/// Load the default bindings, dropping all others.
void bind_defaults()
{
    keymap = null;
    foreach (ref immutable Command c; BINDABLE)
        foreach (Chord chord; bind_default_chords(c))
            keymap[chord] = c.id;
    bind_rebuild();
}

/// Parse `spec` in ddhx's syntax ("ctrl+shift+s", "page-up", "]") into `c`.
/// Returns: False if it names no key.
bool bind_parse(string spec, out Chord c)
{
    static import std.ascii;

    // Modifiers in any order, like ddhx. A lone "+" is the key.
    ubyte mods;
    string rest = spec;
    for (;;)
    {
        string low = toLower(rest);
        if (low.startsWith("ctrl+") && rest.length > 5)
        {
            mods |= MOD_CTRL;
            rest = rest[5 .. $];
        }
        else if (low.startsWith("alt+") && rest.length > 4)
        {
            mods |= MOD_ALT;
            rest = rest[4 .. $];
        }
        else if (low.startsWith("shift+") && rest.length > 6)
        {
            mods |= MOD_SHIFT;
            rest = rest[6 .. $];
        }
        else
            break;
    }
    if (rest.length == 0)
        return false;

    string name = toLower(rest);
    foreach (ref immutable KeyName k; KEY_NAMES)
    {
        if (k.name == name)
        {
            c = Chord(k.key, mods);
            return true;
        }
    }

    dchar ch;
    size_t i;
    try
        ch = decode(rest, i);
    catch (UTFException)
        return false;
    if (i != rest.length)
        return false; // more than one character

    if (ch < 0x80)
    {
        if (isPrintable(cast(char) ch) == false)
            return false;
        ch = std.ascii.toLower(cast(char) ch); // "H" is "h", as in ddhx
        // Letters and digits are keys. Plain punctuation is matched as typed.
        if (isAlphaNum(cast(char) ch) || ch == ' ' || mods)
            c = Chord(ch, mods);
        else
            c = Chord(ch, 0, true);
        return true;
    }
    c = mods ? Chord(ch, mods) : Chord(ch, 0, true);
    return true;
}

/// `c` in rc syntax, e.g. "ctrl+shift+s".
string bind_name(Chord c)
{
    string s;
    if (c.mods & MOD_CTRL)  s ~= "ctrl+";
    if (c.mods & MOD_ALT)   s ~= "alt+";
    if (c.mods & MOD_SHIFT) s ~= "shift+";
    if (c.text == false)
        foreach (ref immutable KeyName k; KEY_NAMES)
            if (k.key == c.key)
                return s ~ k.name;
    return s ~ to!string(cast(dchar) c.key);
}

/// `c` for display, e.g. "Ctrl+Shift+S".
string bind_label(Chord c)
{
    string s;
    if (c.mods & MOD_CTRL)  s ~= "Ctrl+";
    if (c.mods & MOD_ALT)   s ~= "Alt+";
    if (c.mods & MOD_SHIFT) s ~= "Shift+";
    if (c.text == false)
        foreach (ref immutable KeyName k; KEY_NAMES)
            if (k.key == c.key)
                return s ~ k.label;
    dchar ch = cast(dchar) c.key;
    return s ~ to!string(ch < 0x80 ? cast(dchar) toUpper(cast(char) ch) : ch);
}

/// Chord for key code `key` with MOD_* bits `mods`, keypad keys folded into
/// their main ones.
Chord bind_chord(uint key, ubyte mods)
{

    switch (key)
    {
    case KEY_KP_ENTER:  key = KEY_RETURN; break;
    case KEY_KP_PLUS:   key = KEY_PLUS;   break;
    case KEY_KP_MINUS:  key = KEY_MINUS;  break;
    case KEY_KP_EQUALS: key = KEY_EQUALS; break;
    case KEY_KP_0:      key = KEY_0;      break;
    case KEY_KP_1: .. case KEY_KP_9:
        key = KEY_1 + (key - KEY_KP_1);
        break;
    default:
    }
    return Chord(key, mods);
}

/// Command bound to `c`, or -1.
int bind_find(Chord c)
{
    if (const(int)* id = c in active())
        return *id;
    return -1;
}

/// Whether command `id` also runs while the omnibar has the keyboard.
bool bind_global(int id)
{
    ptrdiff_t i = bind_index(id);
    return i >= 0 && BINDABLE[i].global;
}

/// rc name of command `id`, or null.
string bind_command_name(int id)
{
    ptrdiff_t i = bind_index(id);
    return i >= 0 ? BINDABLE[i].name : null;
}

/// List label of command `id`.
string bind_command_label(int id)
{
    ptrdiff_t i = bind_index(id);
    if (i >= 0 && BINDABLE[i].label)
        return BINDABLE[i].label;
    foreach (ref immutable Entry e; COMMANDS)
        if (e.id == id)
            return e.label;
    return null;
}

/// First key of command `id` for display, empty if unbound. NUL-terminated.
string bind_keys(int id)
{
    if (firstKeys is null)
        bind_defaults();
    return id >= 0 && id < firstKeys.length ? firstKeys[id] : "";
}

/// Ditto, all keys joined with commas.
string bind_keys_all(int id)
{
    if (firstKeys is null)
        bind_defaults();
    return id >= 0 && id < allKeys.length ? allKeys[id] : "";
}

/// Parsed rc line `bind KEY COMMAND` or `unbind KEY`.
struct Binding
{
    /// Key it applies to.
    Chord chord;
    /// Command bound, or -1 to unbind.
    int command = -1;
}

/// Parse `bind KEY COMMAND` (`command` non-null) or `unbind KEY` into `b`.
/// Returns: False for an unknown key or command.
bool bind_parse_binding(string key, string command, out Binding b)
{
    if (bind_parse(key, b.chord) == false)
        return false;
    if (command is null)
        return true;
    b.command = bind_command_id(command);
    return b.command >= 0;
}

/// Apply `b`. Unbinding goes back to the key's default command, else unbound.
void bind_apply(Binding b)
{
    if (b.command >= 0)
        active()[b.chord] = b.command;
    else
        bind_unset(b.chord);
    bind_rebuild();
}

/// Apply rc line `bind KEY COMMAND`, false for an unknown key or command.
bool bind_key(string key, string command)
{
    Binding b;
    if (bind_parse_binding(key, command, b) == false)
        return false;
    bind_apply(b);
    return true;
}

/// Apply rc line `unbind KEY`, false for an unknown key.
bool unbind_key(string key)
{
    Binding b;
    if (bind_parse_binding(key, null, b) == false)
        return false;
    bind_apply(b);
    return true;
}

/// Command whose next key press is captured as a new key (Settings), or -1.
int bind_capturing()
{
    return captureId;
}

/// Start capturing a key for command `id`, -1 to stop.
void bind_capture(int id)
{
    captureId = id;
}

/// Bind `c` to the command being captured and stop capturing.
/// Returns: Command `c` ran before, or -1.
int bind_capture_take(Chord c)
{
    int was = bind_find(c);
    if (captureId >= 0)
    {
        active()[c] = captureId;
        captureId = -1;
        bind_edit();
    }
    return was;
}

/// Give command `id` back its default keys and drop the others it has.
void bind_reset(int id)
{
    Chord[] mine;
    foreach (Chord c, int to; active())
        if (to == id)
            mine ~= c;
    foreach (Chord c; mine)
        bind_unset(c);
    ptrdiff_t i = bind_index(id);
    if (i >= 0)
        foreach (Chord c; bind_default_chords(BINDABLE[i]))
            active()[c] = id;
    bind_edit();
}

/// Reset all commands to their default keys.
void bind_reset_all()
{
    bind_defaults();
    bind_edit();
}

/// Whether bindings were edited (Settings) since loading, so the rc's bind
/// lines need rewriting.
bool bind_edited()
{
    return edited;
}

/// Whether bindings were edited since the last call. For Settings to save.
bool bind_changed()
{
    bool was = changed;
    changed = false;
    return was;
}

/// rc lines for the bindings that differ from the defaults, in list order.
string[] bind_lines()
{
    string[] lines;
    foreach (ref immutable Command cmd; BINDABLE)
    {
        Chord[] defs = bind_default_chords(cmd);
        string[] names;
        foreach (Chord c, int id; active())
        {
            if (id != cmd.id)
                continue;
            bool isDefault;
            foreach (Chord d; defs)
                if (d == c)
                    isDefault = true;
            if (isDefault == false)
                names ~= bind_name(c);
        }
        sort(names);
        foreach (string n; names)
            lines ~= "bind " ~ bind_quote(n) ~ " " ~ cmd.name;
    }
    return lines;
}

private:

/// Key with an rc name and a display label.
struct KeyName
{
    string name;    /// rc name, ddhx's.
    uint key;       /// SDL keycode.
    string label;   /// Display label.
}

/// Named keys. Esc stays the omnibar's and the job cancel's.
immutable KeyName[] KEY_NAMES = [
    KeyName("left-arrow",  KEY_LEFT,      "Left"),
    KeyName("right-arrow", KEY_RIGHT,     "Right"),
    KeyName("up-arrow",    KEY_UP,        "Up"),
    KeyName("down-arrow",  KEY_DOWN,      "Down"),
    KeyName("home",        KEY_HOME,      "Home"),
    KeyName("end",         KEY_END,       "End"),
    KeyName("page-up",     KEY_PAGEUP,    "PgUp"),
    KeyName("page-down",   KEY_PAGEDOWN,  "PgDn"),
    KeyName("insert",      KEY_INSERT,    "Insert"),
    KeyName("delete",      KEY_DELETE,    "Delete"),
    KeyName("tab",         KEY_TAB,       "Tab"),
    KeyName("backspace",   KEY_BACKSPACE, "Backspace"),
    KeyName("enter",       KEY_RETURN,    "Enter"),
    KeyName("spacebar",    KEY_SPACE,     "Space"),
    KeyName("f1",          KEY_F1,        "F1"),
    KeyName("f2",          KEY_F2,        "F2"),
    KeyName("f3",          KEY_F3,        "F3"),
    KeyName("f4",          KEY_F4,        "F4"),
    KeyName("f5",          KEY_F5,        "F5"),
    KeyName("f6",          KEY_F6,        "F6"),
    KeyName("f7",          KEY_F7,        "F7"),
    KeyName("f8",          KEY_F8,        "F8"),
    KeyName("f9",          KEY_F9,        "F9"),
    KeyName("f10",         KEY_F10,       "F10"),
    KeyName("f11",         KEY_F11,       "F11"),
    KeyName("f12",         KEY_F12,       "F12"),
];

/// Active bindings.
__gshared int[Chord] keymap;
/// bind_keys and bind_keys_all text by command code, NUL-terminated.
__gshared string[] firstKeys, allKeys;
/// See bind_capturing.
__gshared int captureId = -1;
/// See bind_edited and bind_changed.
__gshared bool edited, changed;

/// Active bindings, the defaults until something loads them.
ref int[Chord] active()
{
    if (firstKeys is null)
        bind_defaults();
    return keymap;
}

/// Index of command `id` in BINDABLE, or -1.
ptrdiff_t bind_index(int id)
{
    foreach (size_t i, ref immutable Command c; BINDABLE)
        if (c.id == id)
            return i;
    return -1;
}

/// Code of the command named `name`, or -1.
int bind_command_id(string name)
{
    foreach (ref immutable Command c; BINDABLE)
        if (c.name == name)
            return c.id;
    return -1;
}

/// Default chords of `c`. The table is checked by a unittest.
Chord[] bind_default_chords(ref immutable Command c)
{
    Chord[] chords;
    foreach (string spec; split(c.keys))
    {
        Chord chord;
        if (bind_parse(spec, chord))
            chords ~= chord;
    }
    return chords;
}

/// Unbind `c`, restoring its default command if it has one.
void bind_unset(Chord c)
{
    foreach (ref immutable Command cmd; BINDABLE)
    {
        foreach (Chord d; bind_default_chords(cmd))
        {
            if (d == c)
            {
                active()[c] = cmd.id;
                return;
            }
        }
    }
    active().remove(c);
}

/// Mark an edit from Settings.
void bind_edit()
{
    edited = true;
    changed = true;
    bind_rebuild();
}

/// `name` as one rc argument: quoted if it has a quote or starts a comment.
string bind_quote(string name)
{
    if (name == "\"" || name == "'" || name == "#")
        return name == "'" ? `"'"` : "'" ~ name ~ "'";
    return name;
}

/// Refresh the key labels: defaults first, then the rest by name.
void bind_rebuild()
{
    firstKeys = new string[CMD_COUNT];
    allKeys = new string[CMD_COUNT];
    foreach (ref immutable Command cmd; BINDABLE)
    {
        Chord[] defs = bind_default_chords(cmd);
        string[] labels;
        foreach (Chord d; defs)
            if (bind_find(d) == cmd.id)
                labels ~= bind_label(d);
        string[] extra;
        foreach (Chord c, int id; active())
        {
            if (id != cmd.id)
                continue;
            bool isDefault;
            foreach (Chord d; defs)
                if (d == c)
                    isDefault = true;
            if (isDefault == false)
                extra ~= bind_label(c);
        }
        sort(extra);
        labels ~= extra;
        firstKeys[cmd.id] = labels.length ? (labels[0] ~ '\0')[0 .. $ - 1] : "";
        allKeys[cmd.id] = labels.length ? (join(labels, ", ") ~ '\0')[0 .. $ - 1] : "";
    }
}

unittest
{
    // Every default parses, every '>' command is bindable, names are unique.
    foreach (size_t i, ref immutable Command c; BINDABLE)
    {
        import std.array : split;
        assert(bind_default_chords(c).length == split(c.keys).length, c.name);
        assert(bind_command_label(c.id).length, c.name);
        foreach (ref immutable Command d; BINDABLE[i + 1 .. $])
            assert(c.name != d.name && c.id != d.id, c.name);
    }
    foreach (ref immutable Entry e; COMMANDS)
        assert(bind_index(e.id) >= 0, e.label);
}

unittest
{
    Chord c;
    assert(bind_parse("ctrl+shift+s", c) && c == Chord(KEY_S, MOD_CTRL | MOD_SHIFT));
    assert(bind_parse("Shift+Ctrl+S", c) && c == Chord(KEY_S, MOD_CTRL | MOD_SHIFT));
    assert(bind_parse("H", c) && c == Chord(KEY_H, 0));
    assert(bind_parse("page-up", c) && c == Chord(KEY_PAGEUP, 0));
    assert(bind_parse("]", c) && c == Chord(']', 0, true));
    assert(bind_parse("ctrl++", c) && c == Chord(KEY_PLUS, MOD_CTRL));
    assert(bind_parse("ctrl+\\", c) && c == Chord(KEY_BACKSLASH, MOD_CTRL));
    assert(bind_parse("€", c) && c == Chord('€', 0, true));
    assert(bind_parse("ctrl+", c) == false);
    assert(bind_parse("ab", c) == false);
    assert(bind_parse("escape", c) == false);

    assert(bind_name(Chord(KEY_PAGEUP, MOD_CTRL)) == "ctrl+page-up");
    assert(bind_label(Chord(KEY_S, MOD_CTRL | MOD_SHIFT)) == "Ctrl+Shift+S");
    assert(bind_label(Chord(']', 0, true)) == "]");
    assert(bind_chord(KEY_KP_PLUS, MOD_CTRL) == Chord(KEY_PLUS, MOD_CTRL));
}

unittest
{
    bind_defaults();
    Chord ctrlB = Chord(KEY_B, MOD_CTRL);
    assert(bind_find(ctrlB) == CMD_MARK);
    assert(bind_keys(CMD_REDO) == "Ctrl+Y");
    assert(bind_keys_all(CMD_REDO) == "Ctrl+Y, Ctrl+Shift+Z");

    // ddhx: unbind restores a default key, drops any other.
    assert(bind_key("ctrl+b", "left"));
    assert(bind_key("h", "left"));
    assert(bind_find(ctrlB) == CMD_LEFT);
    assert(bind_keys(CMD_MARK) == "");
    assert(unbind_key("ctrl+b") && bind_find(ctrlB) == CMD_MARK);
    assert(unbind_key("h") && bind_find(Chord(KEY_H, 0)) == -1);
    assert(bind_key("h", "nope") == false);
    assert(bind_key("ctrl+b", "left"));
    assert(bind_key("h", "left"));
    assert(bind_lines() == [ "bind ctrl+b left", "bind h left" ]);

    // Reset gives the command its defaults back, wherever they went.
    bind_reset(CMD_MARK);
    assert(bind_find(ctrlB) == CMD_MARK);
    assert(bind_lines() == [ "bind h left" ]);
    bind_reset(CMD_LEFT);
    assert(bind_lines().length == 0);

    bind_capture(CMD_MARK_NEXT);
    assert(bind_capture_take(Chord('#', 0, true)) == -1);
    assert(bind_capturing() == -1);
    assert(bind_lines() == [ "bind '#' bookmark-next" ]);
    assert(bind_edited() && bind_changed() && bind_changed() == false);
    bind_defaults();
}
