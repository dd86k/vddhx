/// Key binding checks: synthetic key and text events on a headless host,
/// through the shell's routing. Only compiled in the screenshots build. Run
/// with `dub run -b screenshots -- --keys`.
/// NOTE: Events carry key codes, keyboard layout translation isn't covered.
module ui.keys;

version (Screenshots):

import core.thread : Thread;
import core.time : msecs, seconds;
import std.algorithm.comparison : min;
import std.algorithm.searching : canFind, endsWith;
import std.datetime.systime : Clock, SysTime;
import std.file : exists, mkdirRecurse, read, readText, remove, rmdirRecurse, tempDir, setTimes, write;
import std.format : format;
import std.path : baseName, buildPath, dirName;
import std.random : Xorshift, uniform;
import std.stdio : File;

import dentrite.access : AccessNode, Role;
import dentrite.host : Host;
import dentrite.node : Key, Mod, PointerKind;
import dentrite.platform : Event, EventKind;
import dentrite.geom : Point;

import bindings;
import ddlogger;
import omnibar : OmniItem, OmniMode;
import preferences : Minimap, prefs;
import recent : recent_files;
import ui;
import ui.host : host_paste, host_size;
import ui.settings : settings_capture;
import ui.shell : shell_close, shell_crumbs, shell_id, shell_tab_info;
import ui.complete : complete_shown;
import ui.fieldtree : fieldtree_busy, fieldtree_in_view, fieldtree_shown;
import ui.inspector : inspector_shown;
import ui.script : script_caret_line, script_shown_marks, script_shown_problem,
    script_shown_selection, script_wait;
import dsl.parser : DSL_ROLES;
import dsl.run : ScriptStructure;
import structure : StructureSpan, structure_at, structure_impl, structure_name;

private __gshared Host host;
private __gshared int failures;

/// Run every check on `h`, a headless host showing the shell.
/// Returns: 0 when every check held, 1 otherwise.
int keys_run(Host h)
{
    host = h;
    Files files = keys_files();

    ui_open(files.start);
    frame();
    Probe p = ui_probe();
    expect(p.tabs == 1 && p.cursor == 0, "starts on one tab, caret at 0");

    keys_omnibar();
    keys_tabs();
    keys_panes();
    keys_zoom();
    keys_minimap();
    keys_caret();
    keys_edit();
    keys_patterns();
    keys_marks();
    keys_bindings();
    keys_menus();

    keys_open(files);
    keys_navigate();
    keys_replace();
    keys_marks_file(files);
    keys_write(files);
    keys_file_write(files);
    keys_export(files);
    keys_inspect();
    keys_structure_order(files);
    keys_crumbs(files);
    keys_fields();
    keys_script(files);
    keys_hash();
    keys_inspector();
    keys_fieldtree(files);
    keys_refresh(files);
    keys_reload(files);
    keys_diff(files);
    keys_project(files);
    uiPickAuto = null;

    keys_quit();

    if (failures)
    {
        logCritical("keys: %d check(s) failed", failures);
        return 1;
    }
    logInfo("keys: all checks held");
    return 0;
}

private:

/// Log `what` as failed unless `ok`.
void expect(bool ok, string what, size_t line = __LINE__)
{
    if (ok)
        return;
    logCritical("ui/keys.d(%d): %s", line, what);
    ++failures;
}

/// One frame, then more until background jobs and field searches finish.
void frame()
{
    host.requestFrame();
    host.frame();
    while (ui_jobs_busy() || ui_fields_busy() || fieldtree_busy())
    {
        Thread.sleep(1.msecs);
        host.requestFrame();
        host.frame();
    }
}

/// Press `key` with `mods` held, then a frame.
void press(uint key, ubyte mods = 0)
{
    host.injectKey(key, mods);
    frame();
}

/// Type `text` as one input method commit, then a frame.
void type(string text)
{
    host.injectText(text);
    frame();
}

/// Press `key` the way a keyboard does: the key, then its `text`.
void typeKey(uint key, string text)
{
    host.injectKey(key);
    host.injectText(text);
    frame();
}

/// Go to `where` through Ctrl+G.
void goto_(string where)
{
    press('g', CTRL);
    type(where);
    press(Key.enter);
}

enum ubyte CTRL  = Mod.ctrl;  /// Ctrl held.
enum ubyte SHIFT = Mod.shift; /// Shift held.
enum ubyte ALT   = Mod.alt;   /// Alt held.

/// Lower end of the selection.
size_t low()
{
    Probe p = ui_probe();
    return min(p.cursor, p.anchor);
}

/// Run command `name` from the omnibar.
void run(string name)
{
    press('p', CTRL | SHIFT);
    type(name);
    press(Key.enter);
}

/// Omnibar modes and what the box keeps from the panel.
void keys_omnibar()
{
    press('e', CTRL);
    Probe p = ui_probe();
    expect(p.omni && p.mode == OmniMode.switcher, "Ctrl+E raises the switcher");
    press('e', CTRL);
    expect(ui_probe().omni == false, "Ctrl+E again puts it away");

    press('p', CTRL | SHIFT);
    p = ui_probe();
    expect(p.omni && p.mode == OmniMode.command, "Ctrl+Shift+P raises commands");
    press(Key.escape);
    expect(ui_probe().omni == false, "Esc closes the omnibar");

    press('g', CTRL);
    expect(ui_probe().mode == OmniMode.address, "Ctrl+G raises goto");
    press('f', CTRL);
    p = ui_probe();
    expect(p.omni && p.mode == OmniMode.find, "Ctrl+F over goto switches to find");
    press(Key.escape);

    press('i', ALT);
    p = ui_probe();
    expect(p.omni && p.mode == OmniMode.inspect, "Alt+I raises the inspector");
    press(Key.escape);

    // Box has keyboard focus: Ctrl+T, brackets and Tab must not leak through.
    press('f', CTRL);
    type("utf1");
    expect(ui_probe().query == "utf1", "text reaches the find box");
    press(Key.backspace);
    expect(ui_probe().query == "utf", "Backspace edits the query");
    press(Key.tab);
    p = ui_probe();
    expect(p.omni && p.query.length > "utf".length, "Tab completes the find word");
    size_t tabs = p.tabs;
    type("[");
    expect(ui_probe().query[$ - 1] == '[', "brackets are text in the box");
    press(Key.escape);
    expect(ui_probe().tabs == tabs, "nothing leaked into the panel");
}

/// New, cycled, picked and closed tabs.
void keys_tabs()
{
    Probe p = ui_probe();
    size_t tabs = p.tabs;
    press('t', CTRL);
    p = ui_probe();
    expect(p.tabs == tabs + 1 && p.tab == tabs, "Ctrl+T opens a tab and selects it");

    press(Key.pageUp, CTRL | SHIFT);
    p = ui_probe();
    expect(p.tabs == tabs + 1 && p.tab == tabs - 1, "Ctrl+Shift+PgUp moves the tab left, still selected");
    press(Key.pageDown, CTRL | SHIFT);
    press(Key.pageDown, CTRL | SHIFT);
    expect(ui_probe().tab == tabs, "Ctrl+Shift+PgDn moves it back and stops at the end");

    press(Key.tab, CTRL);
    expect(ui_probe().tab == 0, "Ctrl+Tab wraps to the first tab");
    press(Key.tab, CTRL | SHIFT);
    expect(ui_probe().tab == tabs, "Ctrl+Shift+Tab wraps back to the last");
    press('1', ALT);
    expect(ui_probe().tab == 0, "Alt+1 selects the first tab");
    press('2', ALT);
    expect(ui_probe().tab == 1, "Alt+2 selects the second tab");

    press('w', CTRL);
    expect(ui_probe().tabs == tabs, "Ctrl+W closes the tab");
    press('1', ALT);
}

/// Splits and pane focus.
void keys_panes()
{
    press('\\', CTRL);
    Probe p = ui_probe();
    expect(p.panes == 2 && p.pane == 1, "Ctrl+\\ splits right, focusing the new pane");
    press('\\', CTRL | SHIFT);
    p = ui_probe();
    expect(p.panes == 3, "Ctrl+Shift+\\ splits down");
    press('1', CTRL);
    expect(ui_probe().pane == 0, "Ctrl+1 focuses the first pane");
    press('3', CTRL);
    expect(ui_probe().pane == 2, "Ctrl+3 focuses the third pane");

    // Closing views until each extra pane empties out of the grid.
    while (ui_probe().panes > 1)
    {
        press('2', CTRL);
        press('w', CTRL);
    }
    expect(ui_probe().pane == 0, "back to one pane");

    press('t', CTRL);
    size_t cursor = ui_probe().cursor;
    press('m', CTRL | SHIFT);
    press(Key.right);
    press(Key.escape);
    p = ui_probe();
    expect(p.panes == 1 && p.cursor == cursor, "Esc cancels a Ctrl+Shift+M move, the arrow left the caret");
    press('m', CTRL | SHIFT);
    press(Key.right);
    press(Key.enter);
    p = ui_probe();
    expect(p.panes == 2 && p.pane == 1, "Ctrl+Shift+M, Right, Enter docks the tab in a new pane on the right");
    press('w', CTRL);
    expect(ui_probe().panes == 1, "closing the moved tab empties its pane");
}

/// Text size shortcuts: a point per press, Ctrl+0 back to the setting.
void keys_zoom()
{
    int base = host_size();
    press('=', CTRL);
    press(KEY_KP_PLUS, CTRL);
    expect(host_size() == base + 2, "Ctrl+= and Ctrl+keypad+ grow the text");
    press('-', CTRL);
    expect(host_size() == base + 1, "Ctrl+- shrinks the text");
    press('0', CTRL);
    expect(host_size() == base, "Ctrl+0 restores the text size");
}

/// Minimap submenu: one mode checked, toggle-minimap brings back the last one.
void keys_minimap()
{
    Minimap was = prefs.minimap;
    bool off, classes, entropy;
    void marks()
    {
        cast(void) ui_menu_toggle(CMD_MINIMAP_OFF, off);
        cast(void) ui_menu_toggle(CMD_MINIMAP_CLASSES, classes);
        cast(void) ui_menu_toggle(CMD_MINIMAP_ENTROPY, entropy);
    }
    run("Minimap: Entropy");
    marks();
    expect(prefs.minimap == Minimap.entropy && entropy && off == false && classes == false,
        "Minimap: Entropy checks Entropy alone");
    run("Toggle Minimap");
    marks();
    expect(prefs.minimap == Minimap.off && off && entropy == false, "Toggle Minimap hides it");
    run("Toggle Minimap");
    expect(prefs.minimap == Minimap.entropy, "Toggle Minimap brings entropy back");
    run("Minimap: Byte Classes");
    marks();
    expect(classes && entropy == false, "Minimap: Byte Classes checks Byte Classes alone");
    prefs.minimap = was;
}

/// Caret keys and Shift selections.
void keys_caret()
{
    press(Key.home, CTRL);
    Probe p = ui_probe();
    expect(p.cursor == 0, "Ctrl+Home goes to the top");
    // Editable, so Right walks nibbles the way typing does.
    press(Key.right);
    expect(ui_probe().cursor == 0, "Right steps to the low nibble");
    press(Key.right);
    expect(ui_probe().cursor == 1, "then onto the next byte");
    press(Key.left);
    press(Key.down);
    p = ui_probe();
    expect(p.cursor > 1 && p.anchor == p.cursor, "Down steps a row, no selection");
    size_t row = p.cursor;

    press(Key.right, SHIFT);
    p = ui_probe();
    expect(p.cursor == row + 1 && p.anchor == row, "Shift+Right extends the selection");
    press(Key.left);
    p = ui_probe();
    expect(p.anchor == p.cursor, "a bare arrow drops the selection");
    press(Key.up);
    press(Key.home);
    expect(ui_probe().cursor == 0, "Home goes to the row start");

    // Text after a bound key that types nothing is typing, not its text.
    type("1");
    expect(ui_probe().edited, "text right after Home types");
    press('z', CTRL);
}

/// Typing, undo and redo, Insert.
void keys_edit()
{
    press(Key.home, CTRL);
    Probe before = ui_probe();
    type("f");
    type("f");
    Probe p = ui_probe();
    expect(p.cursor == 1, "two hex digits fill a byte and move on");
    press('z', CTRL);
    expect(ui_probe().cursor == 0, "Ctrl+Z undoes the byte");
    press('y', CTRL);
    expect(ui_probe().cursor == 1, "Ctrl+Y redoes it");
    press('z', CTRL);
    expect(ui_probe().size == before.size, "size untouched by an overwrite");

    press(Key.insert);
    type("0");
    type("0");
    expect(ui_probe().size == before.size + 1, "Insert switches to inserting");
    press(Key.backspace);
    expect(ui_probe().size == before.size, "Backspace removes the byte");
    press(Key.insert);
}

/// Insert Range, Replace and Select Range from the omnibar.
void keys_patterns()
{
    press(Key.home, CTRL);
    Probe before = ui_probe();

    run("Insert Range");
    Probe p = ui_probe();
    expect(p.omni && p.mode == OmniMode.prompt, "Insert Range asks for text");
    type("4 x:ab");
    press(Key.enter);
    p = ui_probe();
    expect(p.size == before.size + 4, "a length range inserts that many bytes");
    expect(p.anchor == 0 && p.cursor == 3, "the written bytes end up selected");
    press('z', CTRL);
    expect(ui_probe().size == before.size, "one Ctrl+Z undoes the insert");

    // A selection stands in for the range.
    press(Key.home, CTRL);
    press(Key.right, SHIFT);
    press(Key.right, SHIFT);
    run("Replace...");
    type("x:de ad");
    press(Key.enter);
    p = ui_probe();
    expect(p.size == before.size && p.edited, "Replace fills the selection in place");
    expect(p.anchor == 0 && p.cursor == 2, "the selection is kept");
    press('z', CTRL);
    expect(ui_probe().edited == before.edited, "one Ctrl+Z undoes the fill");

    run("Select Range");
    type("0x10:+3");
    press(Key.enter);
    p = ui_probe();
    expect(p.anchor == 0x10 && p.cursor == 0x13, "Select Range selects start to end");
    run("Select Range");
    type(".:$");
    press(Key.enter);
    p = ui_probe();
    expect(p.anchor == 0x13 && p.cursor == p.size - 1, "from the caret to the last byte");
}

/// Bookmark toggle and stepping.
void keys_marks()
{
    press(Key.home, CTRL);
    press(Key.down);
    size_t at = ui_probe().cursor;
    press('b', CTRL);
    expect(ui_probe().marks == 1, "Ctrl+B sets a bookmark");
    press(Key.home, CTRL);
    type("]");
    expect(ui_probe().cursor == at, "] steps to the next bookmark");

    // Undo and redo move it like the insert did
    press(Key.home, CTRL);
    press(Key.insert);
    type("0");
    type("0");
    press(Key.insert);
    press('z', CTRL);
    press(Key.home, CTRL);
    type("]");
    expect(ui_probe().cursor == at, "Ctrl+Z moves it back");
    press('y', CTRL);
    press(Key.home, CTRL);
    type("]");
    expect(ui_probe().cursor == at + 1, "Ctrl+Y moves it again");
    press('z', CTRL);
    press(Key.home, CTRL);
    type("]");
    press('b', CTRL);
    expect(ui_probe().marks == 0, "Ctrl+B again clears it");
}

/// rc bind lines and Settings' key capture, through the same routing.
void keys_bindings()
{
    press(Key.home, CTRL);
    Probe before = ui_probe();
    expect(bind_key("a", "down"), "`bind a down` applies");
    typeKey('a', "a");
    Probe p = ui_probe();
    expect(p.cursor > 1 && p.edited == before.edited, "a bound hex digit moves, typing nothing");

    expect(bind_key("ctrl+b", "bottom"), "`bind ctrl+b bottom` applies");
    press('b', CTRL);
    expect(ui_probe().cursor == p.size, "Ctrl+B runs its new command");
    expect(unbind_key("ctrl+b"), "`unbind ctrl+b` applies");
    press('b', CTRL);
    expect(ui_probe().marks == before.marks + 1, "and gets its default back");
    press('b', CTRL);

    expect(bind_key("#", "top"), "`bind # top` applies");
    type("#");
    expect(ui_probe().cursor == 0, "a typed character runs its command");

    // Capture in Settings, started as Add does.
    run("Settings");
    host.click(Role.listBoxOption, "Keys");
    expect(settings_capture(host.tree.root, CMD_BOTTOM), "Settings shows the Keys page");
    frame();
    typeKey('j', "j");
    expect(bind_capturing() == -1, "a key press ends the capture");
    expect(ui_probe().cursor == 0, "and runs nothing");
    press('w', CTRL);
    typeKey('j', "j");
    expect(ui_probe().cursor == p.size, "and binds it");

    // Closing the tab while waiting drops the capture.
    run("Settings");
    expect(settings_capture(host.tree.root, CMD_TOP), "Settings shows the Keys page again");
    frame();
    shell_close(shell_id(&focusedView()));
    frame();
    typeKey('j', "j");
    expect(bind_capturing() == -1 && ui_probe().cursor == p.size,
        "closing Settings stops the capture, the key keeps its command");

    bind_defaults();
    press(Key.home, CTRL);
}

/// Right-click the middle of the `role` node named `label`, then a frame.
void rightClick(Role role, string label)
{
    const(AccessNode)* n = host.find(role, label);
    expect(n !is null, "nothing to right-click named " ~ label);
    if (n is null)
        return;
    Point p = Point(n.bounds.x + n.bounds.w / 2, n.bounds.y + n.bounds.h / 2);
    host.inject(PointerKind.move, p);
    host.inject(PointerKind.down, p, 1, 3);
    host.inject(PointerKind.up, p, 1, 3);
    frame();
}

/// Right-click menus of text fields, which take the focus while open.
void keys_menus()
{
    press('f', CTRL);
    type("abc");
    press(KEY_F10, SHIFT);
    Probe p = ui_probe();
    expect(host.find(Role.menuItem, "Select all") !is null, "Shift+F10 opens a menu on the omnibar");
    expect(p.omni && p.query == "abc", "the omnibar stays under its menu");
    press(Key.escape);
    expect(ui_probe().omni && host.find(Role.menuItem, "Select all") is null, "Esc closes the menu alone");
    type("d");
    expect(ui_probe().query == "abcd", "and typing goes on in the box");
    press(Key.escape);
    expect(ui_probe().omni == false, "Esc then closes the omnibar");

    run("Settings");
    host.click(Role.listBoxOption, "Defaults");
    frame();
    int columns = prefs.columns;
    rightClick(Role.textInput, "Columns");
    press(Key.escape);
    press('a', CTRL);
    type("zz");
    rightClick(Role.textInput, "Columns");
    expect(host.find(Role.textInput, "Columns").info.value == "zz", "a menu on a settings field keeps the typed text");
    press(Key.escape);
    press('a', CTRL);
    type("24");
    press(KEY_F10, SHIFT);
    expect(prefs.columns == columns, "nor does it commit");
    press(Key.escape);
    press(Key.tab);
    expect(prefs.columns == 24, "leaving the field commits");
    prefs.columns = columns;
    press('w', CTRL);
}

/// Ctrl+Q through the close check, last.
void keys_quit()
{
    press('q', CTRL);
    expect(host.running == false, "Ctrl+Q quits");
}

/// `start`: noise. `nav`: zeros with needles at NEEDLE_A and NEEDLE_B. `drop`,
/// `edit`: copies. `diff`: `nav` changed at DIFF_A and DIFF_B, plus a tail.
/// `saved`, `fresh`, `marks`: don't exist yet. `piece`: PIECE. `empty`: no
/// bytes. `project`: two panes over `nav` and `diff`, plus a missing file.
/// `png`: PNG_FILE.
struct Files
{
    string start, nav, drop, edit, saved, fresh, marks, diff, piece, empty, project, png, exported;
}

enum size_t NAV_SIZE = 0x1000; /// Size of `nav` and `start`.
enum size_t NEEDLE_A = 0x100;  /// First needle in `nav`.
enum size_t NEEDLE_B = 0x300;  /// Second needle in `nav`.
enum size_t DIFF_A = 0x10;     /// First run `diff` changes.
enum size_t DIFF_B = 0x200;    /// Second, one byte.
/// Contents of Files.piece.
immutable ubyte[] PIECE = [ 0xde, 0xad, 0xbe, 0xef ];
/// Contents of Files.png: signature, a 16x16 IHDR, IEND. Width at 0x10.
immutable ubyte[] PNG_FILE = [
    0x89, 'P', 'N', 'G', 0x0d, 0x0a, 0x1a, 0x0a,
    0, 0, 0, 13, 'I', 'H', 'D', 'R',
    0, 0, 0, 16, 0, 0, 0, 16, 8, 6, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 'I', 'E', 'N', 'D', 0, 0, 0, 0,
];

/// Write test files to the temp dir, delete old outputs, return their paths.
Files keys_files()
{
    string dir = buildPath(tempDir, "vddhx-keys");
    mkdirRecurse(dir);

    ubyte[] bytes = new ubyte[NAV_SIZE];
    static immutable ubyte[4] NEEDLE = [ 0xca, 0xfe, 0xba, 0xbe ];
    bytes[NEEDLE_A .. NEEDLE_A + 4] = NEEDLE;
    bytes[NEEDLE_B .. NEEDLE_B + 4] = NEEDLE;

    Xorshift rnd = Xorshift(0x5eed);
    ubyte[] noise = new ubyte[NAV_SIZE];
    foreach (ref ubyte b; noise)
        b = cast(ubyte) uniform(0, 256, rnd);

    Files f;
    f.start = buildPath(dir, "start.bin");
    f.nav   = buildPath(dir, "nav.bin");
    f.drop  = buildPath(dir, "drop.bin");
    f.edit  = buildPath(dir, "edit.bin");
    f.saved = buildPath(dir, "saved.bin");
    f.fresh = buildPath(dir, "fresh.bin");
    f.marks = buildPath(dir, "marks.txt");
    f.diff  = buildPath(dir, "diff.bin");
    f.piece = buildPath(dir, "piece.bin");
    f.empty = buildPath(dir, "empty.bin");
    f.project = buildPath(dir, "test.vddhxproj");
    f.png   = buildPath(dir, "order.png");
    f.exported = buildPath(dir, "exported.bin");
    write(f.start, noise);
    write(f.nav, bytes);
    write(f.drop, bytes);
    write(f.edit, bytes);
    // Runs at DIFF_A and DIFF_B, then a tail.
    ubyte[] other = bytes ~ new ubyte[0x10];
    other[DIFF_A .. DIFF_A + 4] = 0xee;
    other[DIFF_B] = 0xee;
    write(f.diff, other);
    write(f.piece, PIECE);
    write(f.empty, null);
    write(f.png, PNG_FILE);
    write(f.project, "version 1\ndocument nav.bin\n  mark 0x10 4 head\n  view 1\n    caret 0x123\n" ~
        "document diff.bin\n  view 2\n    caret 0x40\ndocument gone.bin\n  view 3\n" ~
        "layout\n  split right 1 1\n    tabs 1\n    tabs 2 3\nfocus 2\n");
    foreach (string gone; [ f.saved, f.fresh, f.marks, f.exported ])
        if (exists(gone))
            remove(gone);
    return f;
}

/// Dropped and picked files, reopening.
void keys_open(ref const(Files) f)
{
    size_t docs = ui_probe().docs;

    Event drop = Event(EventKind.fileDrop);
    drop.paths = [ f.drop ];
    drop.pos = Point(400, 300);
    host.handle(drop);
    frame();
    Probe p = ui_probe();
    expect(p.path == f.drop && p.docs == docs + 1, "a dropped file opens");

    uiPickAuto = f.nav;
    press('o', CTRL);
    frame();
    p = ui_probe();
    expect(p.path == f.nav && p.docs == docs + 2 && p.size == NAV_SIZE, "Ctrl+O opens the picked file");
    press('o', CTRL);
    frame();
    p = ui_probe();
    expect(p.path == f.nav && p.docs == docs + 2, "opening it again reuses its document");
}

/// Goto, row and page keys, word skips, find in both directions.
void keys_navigate()
{
    goto_("0x40");
    expect(ui_probe().cursor == 0x40, "Ctrl+G goes to an offset");
    goto_("+0x10");
    expect(ui_probe().cursor == 0x50, "or relative to the caret");

    press(Key.end, CTRL);
    expect(ui_probe().cursor == NAV_SIZE, "Ctrl+End goes to the append slot");
    press(Key.home, CTRL);
    press(Key.end);
    size_t cols = ui_probe().cursor + 1;
    expect(cols > 1, "End goes to the row end");
    press(Key.pageDown);
    size_t page = ui_probe().cursor;
    expect(page > cols && page % cols == cols - 1, "PgDn goes down a page, same column");
    press(Key.pageUp);
    expect(ui_probe().cursor == cols - 1, "PgUp comes back");

    press(Key.home, CTRL);
    press(Key.right, CTRL);
    expect(ui_probe().cursor == NEEDLE_A, "Ctrl+Right skips the run of zeros");
    press(Key.left, CTRL);
    expect(ui_probe().cursor < NEEDLE_A, "Ctrl+Left skips back");

    // Matches are selected, the caret position within is up to the panel.
    press(Key.home, CTRL);
    press('f', CTRL);
    type("0xcafebabe");
    press(Key.enter);
    expect(ui_probe().omni == false && low() == NEEDLE_A, "Ctrl+F finds the first match");
    press('n', CTRL);
    expect(low() == NEEDLE_B, "Ctrl+N finds the next");
    press('n', CTRL);
    expect(low() == NEEDLE_A, "wrapping round the end");
    press('n', CTRL | SHIFT);
    expect(low() == NEEDLE_B, "Ctrl+Shift+N goes back, wrapping round the top");

    press(Key.home, CTRL);
    press('f', CTRL | SHIFT);
    Probe p = ui_probe();
    expect(p.omni && p.mode == OmniMode.find, "Ctrl+Shift+F raises find");
    type("0xcafebabe");
    press(Key.enter);
    expect(ui_probe().omni == false && low() == NEEDLE_B, "searching back, wrapping round the top");
    press('f', CTRL | SHIFT);
    type("0xcafebabe");
    press(Key.enter);
    expect(low() == NEEDLE_A, "and back again from the match");
    press('n', CTRL);
    expect(low() == NEEDLE_B, "Ctrl+N still goes forward after");
    press('f', CTRL | SHIFT);
    press('f', CTRL | SHIFT);
    expect(ui_probe().omni == false, "Ctrl+Shift+F twice closes the box");

    // Caret on NEEDLE_B's match.
    press('f', CTRL);
    type("0xcafebabe");
    press(Key.enter, SHIFT);
    expect(ui_probe().omni == false && low() == NEEDLE_A, "Shift+Enter in the find box goes back");
    press('f', CTRL | SHIFT);
    type("0xcafebabe");
    press(Key.enter, SHIFT);
    expect(low() == NEEDLE_B, "and forward from a backward one");

    size_t marks = ui_probe().marks;
    run("Bookmark All Matches");
    p = ui_probe();
    expect(p.omni && p.mode == OmniMode.find, "Bookmark All Matches asks for a pattern");
    type("0xcafebabe");
    press(Key.enter);
    expect(ui_probe().marks == marks + 2, "and marks every match");

    // The box goes back to finding afterwards.
    press(Key.home, CTRL);
    press('f', CTRL);
    type("0xcafebabe");
    press(Key.enter);
    expect(low() == NEEDLE_A && ui_probe().marks == marks + 2, "Ctrl+F finds again");
}

/// Find and Replace, Replace Next and Replace All over `nav`'s two needles,
/// undone after.
void keys_replace()
{
    /// Byte at `at`, scrolled into view first.
    int peek(size_t at)
    {
        goto_(format("%#x", at));
        return ui_peek(at);
    }

    press(Key.home, CTRL);
    press('r', CTRL);
    Probe p = ui_probe();
    expect(p.omni && p.mode == OmniMode.find, "Ctrl+R raises find to replace");
    type("0xcafebabe -- x:11 22");
    press(Key.enter);
    p = ui_probe();
    expect(p.omni == false && low() == NEEDLE_A && p.size == NAV_SIZE,
        "overwrites the first match in place and selects it");
    press('r', CTRL | SHIFT);
    expect(low() == NEEDLE_B, "Ctrl+Shift+R replaces the next");
    press('r', CTRL | SHIFT);
    expect(low() == NEEDLE_B, "and stops at the last, without wrapping");
    expect(peek(NEEDLE_A) == 0x11 && ui_peek(NEEDLE_A + 3) == 0x22,
        "the replacement repeats over the match");
    expect(peek(NEEDLE_B) == 0x11, "both of them");
    press('z', CTRL);
    press('z', CTRL);
    expect(peek(NEEDLE_A) == 0xca && peek(NEEDLE_B) == 0xca, "a Ctrl+Z per replace");

    // One-byte matches leave no selection to start past.
    press(Key.home, CTRL);
    press('r', CTRL);
    type("x:ca -- x:ca");
    press(Key.enter);
    expect(low() == NEEDLE_A, "Ctrl+R on one byte");
    press('r', CTRL | SHIFT);
    expect(low() == NEEDLE_B, "then Ctrl+Shift+R moves on");
    press('z', CTRL);
    press('z', CTRL);

    press(Key.home, CTRL);
    run("Replace All");
    type("0xcafebabe -- utf8:z");
    press(Key.enter);
    expect(peek(NEEDLE_A + 3) == 'z' && peek(NEEDLE_B) == 'z', "Replace All overwrites every match");
    expect(ui_probe().edited, "editing the document");
    press('z', CTRL);
    expect(peek(NEEDLE_A) == 0xca && peek(NEEDLE_B + 3) == 0xbe, "one Ctrl+Z undoes them all");
    expect(ui_probe().edited == false, "back to the saved bytes");

    // In a selection: only NEEDLE_B.
    goto_("0x200");
    for (size_t i; i < 0x110 / 0x10; ++i)
        press(Key.down, SHIFT);
    run("Replace All");
    type("0xcafebabe -- x:00");
    press(Key.enter);
    expect(peek(NEEDLE_A) == 0xca && peek(NEEDLE_B) == 0, "or every match in the selection");
    press('z', CTRL);
}

/// Bookmark files: save, clear, load, merge.
void keys_marks_file(ref const(Files) f)
{
    // keys_navigate left the two needles marked.
    size_t marks = ui_probe().marks;
    uiPickAuto = f.marks;
    run("Save Bookmarks");
    frame();
    expect(exists(f.marks) && cast(string) read(f.marks) ==
        "# ddhx bookmarks\n0x100\t4\n0x300\t4\n", "Save Bookmarks writes the ddhx format");

    run("Clear Bookmarks");
    run("Load Bookmarks");
    frame();
    expect(ui_probe().marks == marks, "Load Bookmarks reads them back");
    run("Load Bookmarks");
    frame();
    expect(ui_probe().marks == marks, "merging with the ones there");
}

/// Save in place, grown, as a copy, and a scratch buffer's first save.
void keys_write(ref const(Files) f)
{
    uiPickAuto = f.edit;
    press('o', CTRL);
    frame();
    press(Key.home, CTRL);
    type("a");
    type("b");
    expect(ui_probe().edited, "typing marks the document edited");
    press('s', CTRL);
    ubyte[] disk = cast(ubyte[]) read(f.edit);
    expect(disk.length == NAV_SIZE && disk[0] == 0xab, "Ctrl+S writes in place");
    expect(ui_probe().edited == false, "and leaves it clean");

    press(Key.insert);
    type("c");
    type("d");
    press(Key.insert);
    press('s', CTRL);
    disk = cast(ubyte[]) read(f.edit);
    expect(disk.length == NAV_SIZE + 1 && disk[1] == 0xcd, "an insert saves grown");

    uiPickAuto = f.saved;
    press('s', CTRL | SHIFT);
    frame();
    expect(exists(f.saved) && read(f.saved) == disk, "Ctrl+Shift+S writes the copy");
    expect(ui_probe().path == f.saved, "and the document moves to it");

    // A scratch buffer has nowhere to save in place, so Ctrl+S asks.
    press('t', CTRL);
    type("1");
    type("2");
    uiPickAuto = f.fresh;
    press('s', CTRL);
    frame();
    expect(exists(f.fresh) && cast(ubyte[]) read(f.fresh) == [ cast(ubyte) 0x12 ],
        "Ctrl+S on a scratch buffer saves as");
    expect(ui_probe().path == f.fresh, "and the tab adopts the path");
}

/// Insert File and Replace with File, at the caret and over selections.
void keys_file_write(ref const(Files) f)
{
    void pick(string command, string path)
    {
        uiPickAuto = path;
        run(command);
        frame();
    }
    bool shows(size_t at, const(ubyte)[] want)
    {
        foreach (size_t i, ubyte b; want)
            if (ui_peek(at + i) != b)
                return false;
        return true;
    }

    // Scratch tab holding 0x12, caret on it.
    press('t', CTRL);
    type("1");
    type("2");
    press(Key.home, CTRL);

    pick("Insert File", f.piece);
    Probe p = ui_probe();
    expect(p.size == 1 + PIECE.length && shows(0, PIECE) && ui_peek(PIECE.length) == 0x12,
        "Insert File splices the file in at the caret");
    expect(p.anchor == 0 && p.cursor == PIECE.length - 1, "and selects it");
    press('z', CTRL);
    expect(ui_probe().size == 1 && ui_peek(0) == 0x12, "one Ctrl+Z undoes it");

    pick("Replace with File", f.piece);
    p = ui_probe();
    expect(p.size == PIECE.length && shows(0, PIECE), "Replace with File overwrites, growing past the end");
    press('z', CTRL);
    expect(ui_probe().size == 1 && ui_peek(0) == 0x12, "one Ctrl+Z undoes it");

    // Now 12 34 56 78 9a bc.
    static immutable ubyte[6] BASE = [ 0x12, 0x34, 0x56, 0x78, 0x9a, 0xbc ];
    press(Key.end, CTRL);
    foreach (string digit; [ "3", "4", "5", "6", "7", "8", "9", "a", "b", "c" ])
        type(digit);
    expect(ui_probe().size == BASE.length && shows(0, BASE), "replace with file: typed the base bytes");

    press(Key.home, CTRL);
    press(Key.right, SHIFT);
    pick("Replace with File", f.piece);
    p = ui_probe();
    expect(p.size == BASE.length && shows(0, PIECE[0 .. 2]) && shows(2, BASE[2 .. $]),
        "Replace with File over a selection stops at its end");
    expect(p.anchor == 0 && p.cursor == 1, "and selects what it wrote");
    press('z', CTRL);
    expect(shows(0, BASE), "one Ctrl+Z undoes it");

    press(Key.home, CTRL);
    foreach (size_t _; 0 .. BASE.length - 1)
        press(Key.right, SHIFT);
    pick("Replace with File", f.piece);
    p = ui_probe();
    expect(p.size == BASE.length && shows(0, PIECE) && shows(PIECE.length, BASE[PIECE.length .. $]),
        "a shorter file leaves the rest of the selection");
    expect(p.anchor == 0 && p.cursor == PIECE.length - 1, "and selects what it wrote");
    press('z', CTRL);
    expect(shows(0, BASE), "one Ctrl+Z undoes it");

    press(Key.home, CTRL);
    pick("Insert File", f.empty);
    expect(ui_probe().size == BASE.length, "an empty file is refused");
}

/// Export Selection: the selected bytes to a file, the document untouched.
void keys_export(ref const(Files) f)
{
    void pick(string path)
    {
        uiPickAuto = path;
        run("Export Selection");
        frame();
    }

    // Scratch tab holding 12 34 56 78.
    press('t', CTRL);
    foreach (string digit; [ "1", "2", "3", "4", "5", "6", "7", "8" ])
        type(digit);

    press(Key.home, CTRL);
    pick(f.exported);
    expect(exists(f.exported) == false, "Export Selection refuses a lone caret");

    press(Key.right); // low nibble
    press(Key.right);
    press(Key.right, SHIFT);
    press(Key.right, SHIFT);
    pick(f.exported);
    expect(exists(f.exported) && cast(ubyte[]) read(f.exported) == [ 0x34, 0x56, 0x78 ],
        "Export Selection writes the selected bytes");
    Probe p = ui_probe();
    expect(p.size == 4 && p.path.length == 0 && p.anchor == 1 && p.cursor == 3,
        "and leaves the tab, its selection and path as they were");

    pick(f.nav);
    expect(read(f.nav).length == NAV_SIZE, "a file open in a tab is refused");
}

/// Inspector writes: a typed value lands at the caret in the document's order.
void keys_inspect()
{
    void inspect(string query)
    {
        press('i', ALT);
        type(query);
        press(Key.enter);
    }

    // Scratch tab holding 12 34 56 78.
    press('t', CTRL);
    foreach (string digit; [ "1", "2", "3", "4", "5", "6", "7", "8" ])
        type(digit);

    press(Key.home, CTRL);
    inspect("u16 513");
    Probe p = ui_probe();
    expect(p.omni == false && p.size == 4, "=u16 513 writes in place");
    expect(ui_peek(0) == 0x01 && ui_peek(1) == 0x02 && ui_peek(2) == 0x56, "little-endian");
    expect(p.anchor == 0 && p.cursor == 1, "and selects it");
    press('z', CTRL);
    expect(ui_peek(0) == 0x12 && ui_peek(1) == 0x34, "one Ctrl+Z undoes it");

    // Right after typed bytes, still its own undo step.
    press(Key.home, CTRL);
    type("a");
    type("b");
    inspect("u8 255");
    expect(ui_peek(0) == 0xab && ui_peek(1) == 0xff, "=u8 255 writes at the caret");
    press('z', CTRL);
    expect(ui_peek(0) == 0xab && ui_peek(1) == 0x34, "Ctrl+Z undoes the write alone");
    press('z', CTRL);
    expect(ui_peek(0) == 0x12, "then the typed byte");

    ui_endian_toggle();
    press(Key.home, CTRL);
    inspect("i16 -2");
    expect(ui_peek(0) == 0xff && ui_peek(1) == 0xfe, "a big-endian document writes big-endian");
    ui_endian_toggle();
    press('z', CTRL);

    press(Key.end, CTRL);
    inspect("u32 1");
    p = ui_probe();
    expect(p.size == 8 && ui_peek(4) == 0x01 && ui_peek(7) == 0, "a write at the end grows the document");
    press('z', CTRL);
    expect(ui_probe().size == 4, "one Ctrl+Z undoes it");

    // Neither writes: a value out of range, a byte order word (filters rows).
    press(Key.home, CTRL);
    inspect("u8 256");
    expect(ui_peek(0) == 0x12, "=u8 256 is refused");
    inspect("u32 le");
    expect(ui_peek(0) == 0x12 && ui_peek(3) == 0x78, "=u32 le only filters");
}

/// Byte order of structure fields: status bar, inspector writes, flips.
void keys_structure_order(ref const(Files) f)
{
    uiPickAuto = f.png;
    press('o', CTRL);
    expect(ui_probe().path == f.png, "the PNG opens");

    // Status bar: the document's order, then a field's when it differs.
    char[256] buf = void;
    bool message;
    const(char)[] line;
    goto_("0x10");
    ui_status_dismiss();
    line = ui_status_line(buf, message);
    expect(line.endsWith("  LE[BE]"), format("a big-endian field shows after the document's order: %s", line));
    goto_("0");
    ui_status_dismiss();
    line = ui_status_line(buf, message);
    expect(line.canFind("  LE") && line.canFind('[') == false, "the signature has no order");

    // Inspector: the field's order first, its type marked.
    goto_("0x10");
    press('i', ALT);
    string marked;
    string first;
    foreach (ref const OmniItem it; ui_omni_items())
    {
        if (it.marked)
            marked ~= it.label ~ ";";
        if (first is null && it.label.endsWith("BE", "LE"))
            first = it.label;
    }
    expect(marked == "u32 BE;", "the inspector marks the field's type: " ~ marked);
    expect(first == "u16 BE", "and lists its order first: " ~ first);
    press(Key.escape);

    // A little-endian document, IHDR's width big-endian.
    goto_("0x10");
    press('i', ALT);
    type("u32 32");
    press(Key.enter);
    expect(ui_peek(0x10) == 0 && ui_peek(0x13) == 32, "a write into a field takes its order");
    press('z', CTRL);
    expect(ui_peek(0x13) == 16, "one Ctrl+Z undoes it");

    // The signature has none: the document's.
    goto_("0");
    press('i', ALT);
    type("u16 1");
    press(Key.enter);
    expect(ui_peek(0) == 1 && ui_peek(1) == 0, "a write outside fields takes the document's order");
    press('z', CTRL);
    expect(ui_peek(0) == 0x89, "one Ctrl+Z undoes it");

    // Toggle flips the field at the caret, alone, until an edit reparses it.
    const(char)[] statusAt(string where)
    {
        goto_(where);
        ui_status_dismiss();
        return ui_status_line(buf, message);
    }
    bool big;
    goto_("0x10");
    run("Toggle Byte Order");
    expect(statusAt("0x10").endsWith("  LE"), "Toggle flips the field under the caret");
    expect(ui_menu_toggle(CMD_ENDIAN, big) && big == false, "the check mark follows the field");
    expect(statusAt("0x14").endsWith("  LE[BE]"), "the next field keeps its order");
    goto_("0x10");
    press('i', ALT);
    type("u32 32");
    press(Key.enter);
    expect(ui_peek(0x10) == 32 && ui_peek(0x13) == 0, "a flipped field writes in its new order");
    expect(statusAt("0x10").endsWith("  LE[BE]"), "an edit drops the flip");
    press('z', CTRL);
    expect(ui_peek(0x13) == 16, "one Ctrl+Z undoes it");

    // Record: every field inside follows, a second flip restores it.
    goto_("0x10");
    run("Toggle Record Byte Order");
    expect(statusAt("0x14").endsWith("  LE") && statusAt("0x10").endsWith("  LE"),
        "Toggle Record flips every field in the record");
    goto_("0x10");
    run("Toggle Record Byte Order");
    expect(statusAt("0x14").endsWith("  LE[BE]"), "flipping again restores the format's order");

    // Outside fields: the document's.
    goto_("0");
    run("Toggle Byte Order");
    expect(statusAt("0").endsWith("  BE") && statusAt("0x10").endsWith("  BE"),
        "outside fields the document flips");
    goto_("0");
    run("Toggle Byte Order");
    expect(statusAt("0x10").endsWith("  LE[BE]"), "and flips back");
    press('w', CTRL);
}

/// Breadcrumbs: a click lists the spans beside one, a pick moves the caret.
void keys_crumbs(ref const(Files) f)
{
    uiPickAuto = f.png;
    press('o', CTRL);
    goto_("0x10");
    string trail = shell_crumbs(&focusedView());
    expect(trail == "PNG / IHDR / width (16)", "the trail names the field: " ~ trail);
    expect(host.find(Role.button, "PNG") is null, "the format has nothing beside it");

    host.click(Role.button, "IHDR");
    expect(host.find(Role.menuItem, "signature") !is null, "IHDR lists the top level");
    host.click(Role.menuItem, "IEND");
    frame();
    Probe p = ui_probe();
    expect(p.cursor == 0x21 && p.anchor == 0x21, format("picking IEND goes to its start: %#x", p.cursor));

    goto_("0x10");
    host.click(Role.button, "width");
    host.click(Role.menuItem, "height");
    frame();
    expect(ui_probe().cursor == 0x14, format("width lists IHDR's fields: %#x", ui_probe().cursor));
    press('w', CTRL);
}

/// '#' list: top-level entries, then a search reaching the end of a file with
/// more fields than it lists.
void keys_fields()
{
    enum size_t CHUNKS = 3000;
    immutable(ubyte)[] doc = PNG_FILE[0 .. 0x21];
    foreach (size_t _; 0 .. CHUNKS)
        doc ~= [ 0, 0, 0, 1, 't', 'e', 'S', 't', 0xaa, 0, 0, 0, 0 ];
    size_t end = doc.length;
    doc ~= PNG_FILE[0x21 .. $];
    string path = buildPath(tempDir, "vddhx-keys", "chunks.png");
    write(path, doc);
    uiPickAuto = path;
    press('o', CTRL);

    run("Go to Field...");
    const(OmniItem)[] rows = ui_omni_items();
    expect(rows[1].label == "IHDR" && rows[2].label == "teSt", "lists the top level: " ~ rows[1].label);
    expect(rows[$ - 1].id == -1 && rows[$ - 1].label.canFind("type to search"), "a cut list says so");

    type("iend");
    rows = ui_omni_items();
    expect(rows[0].label == "IEND", "a search reaches the last chunk: " ~ rows[0].label);
    press(Key.enter);
    Probe p = ui_probe();
    expect(p.omni == false && min(p.cursor, p.anchor) == end, format("Enter goes to it: %#x", p.cursor));

    run("Go to Field...");
    type("test crc");
    rows = ui_omni_items();
    expect(rows[$ - 1].id == -1 && rows[$ - 1].label.canFind("more"), "matches past the list are counted");
    press(Key.escape);
    expect(ui_probe().cursor == p.cursor, "Esc puts the caret back");
    press('w', CTRL);
}

/// Script tab: live apply, errors, the editor's own undo, save, and the
/// structure put back when unsaved edits are dropped.
void keys_script(ref const(Files) f)
{
    import std.process : environment;
    version (Windows)
        enum string CONFIG = "LOCALAPPDATA";
    else
        enum string CONFIG = "XDG_CONFIG_HOME";
    string config = buildPath(tempDir, "vddhx-keys", "config");
    string saved = buildPath(config, "vddhx", "structures", "png.vds");
    if (exists(config))
        rmdirRecurse(config);
    string before = environment.get(CONFIG);
    environment[CONFIG] = config;
    ConfirmAuto confirm = uiConfirmAuto;
    scope (exit)
    {
        uiConfirmAuto = confirm;
        if (before is null)
            environment.remove(CONFIG);
        else
            environment[CONFIG] = before;
    }

    uiPickAuto = f.png;
    press('o', CTRL);
    Document* d = &focusedDoc();
    expect(cast(ScriptStructure) structure_impl(d.structure) !is null && exists(saved) == false,
        "the PNG starts on the shipped script");
    size_t panes = ui_probe().panes;
    size_t bytesPane = ui_probe().pane;

    run("Edit Structure Script");
    Probe p = ui_probe();
    View* v = &focusedView();
    expect(p.kind == ViewKind.script && ui_view_title(v) == "Script: PNG",
        "the script tab names its structure");
    expect(panes > 1 || p.panes == 2, "beside the bytes");
    expect(cast(ScriptStructure) structure_impl(d.structure) !is null && structure_name(d.structure) == "PNG",
        "the example script shows at once");
    expect(ui_script_unsaved(v) == false, "an untouched example has nothing to save");

    press(Key.end, CTRL);
    type("u32 oops == nope;");
    expect(script_shown_problem(v).canFind("unknown name 'nope'"), "a compile error shows: " ~
        script_shown_problem(v));
    expect(script_shown_marks(v) == [ "error:nope" ], "and is underlined");
    press(Key.home, CTRL);
    press(KEY_F8);
    expect(script_caret_line(v).canFind("oops"), "F8 goes to it");
    rightClick(Role.multilineTextInput, "Structure script");
    expect(host.find(Role.menuItem, "Show in Hex View") !is null &&
        host.find(Role.menuItem, "Select all") is null, "the script tab keeps its own menu");
    host.click(Role.menuItem, "Select All");
    frame();
    rightClick(Role.multilineTextInput, "Structure script");
    host.click(Role.menuItem, "Copy");
    frame();
    expect(host_paste().canFind("oops == nope;"), "Select All and Copy in it act on the editor");
    press(Key.end, CTRL);
    expect(structure_name(d.structure) == "PNG", "the last good script stays shown");
    press('z', CTRL);
    expect(script_shown_problem(v) is null, "Ctrl+Z is the editor's undo");
    expect(script_shown_marks(v).length == 0, "the underline goes with it");

    type("// note\n");
    expect(ui_script_unsaved(v), "typing leaves edits to save");
    expect(shell_tab_info(shell_id(v)).modified, "and marks the tab");
    press('s', CTRL);
    expect(exists(saved) && readText(saved).canFind("// note"), "Ctrl+S saves to the structure folder");
    expect(ui_script_unsaved(v) == false, "and clears the unsaved mark");
    expect(shell_tab_info(shell_id(v)).modified == false, "on the tab too");

    type("oops");
    host.click(Role.menuItem, "Script");
    host.click(Role.menuItem, "Revert to Saved");
    expect(ui_script_unsaved(v) == false, "Script > Revert to Saved puts back the file");

    uiUrlAuto = true;
    scope (exit)
    {
        uiUrlAuto = false;
        uiUrls = null;
    }
    string folder = "file://" ~ dirName(saved);
    version (Windows)
        folder = null; // drive letter and slashes differ, script_folder_url's unittest covers it
    host.click(Role.menuItem, "Script");
    host.click(Role.menuItem, "Show Script Folder");
    expect(uiUrls.length == 1 && (folder is null || uiUrls[0] == folder),
        "Script > Show Script Folder opens the structure folder");
    run("Show Structure Script Folder");
    expect(uiUrls.length == 2 && uiUrls[1] == uiUrls[0], "so does the command");
    script_focus(v);
    frame();
    type("x");
    expect(ui_script_unsaved(v), "the editor keeps the keyboard after a pane menu");
    press('z', CTRL);

    goto_("0x10");
    View* bytes = ui_hex_of(d, false);
    expect(bytes !is null && bytes.hex.cursor == 0x10, "Go to from the script moves the bytes");
    expect(&focusedView() is v, "and the script keeps its tab");
    type("x");
    expect(ui_script_unsaved(v), "and the keyboard");
    press('z', CTRL);
    press('e', CTRL);
    type(":0x20");
    press(Key.enter);
    expect(bytes.hex.cursor == 0x20 && &focusedView() is v, "so does `:` typed in the switcher");
    size_t marks = d.marks.length;
    press('b', CTRL);
    expect(d.marks.length == marks + 1 && d.marks[$ - 1].at == 0x20 && &focusedView() is v,
        "a byte command from the script acts on the bytes");
    press('b', CTRL);
    type("x");
    expect(ui_script_unsaved(v), "the keyboard stays in the script");
    press('z', CTRL);

    press('a', CTRL);
    type("structure \"Other\" : le; detect `x:89`; u8[$] all;\n");
    expect(structure_name(d.structure) == "Other", "a renamed script shows as typed");

    // `@` in code lists the field roles, typing filters, keys pick.
    expect(complete_shown() is null, "no role list before `@`");
    type("@");
    expect(complete_shown().length == DSL_ROLES.length, "`@` lists every role");
    type("c");
    expect(complete_shown() == [ "count", "checksum" ], "typing filters the roles");
    press(Key.down);
    press(Key.enter);
    expect(script_caret_line(v) == "@checksum", "Down then Enter puts the role in: " ~ script_caret_line(v));
    expect(complete_shown() is null, "and closes the list");
    type(" u8 sum;\n");
    type("@");
    type("ti");
    press(Key.tab);
    expect(script_caret_line(v) == "@timestamp", "Tab puts it in too: " ~ script_caret_line(v));
    type("\n");
    type("@");
    press(Key.escape);
    expect(complete_shown() is null && script_caret_line(v) == "@", "Escape closes the list alone");
    press(Key.space, CTRL);
    expect(complete_shown().length == DSL_ROLES.length, "Ctrl+Space opens it again");
    type("x");
    expect(complete_shown() is null, "no role starts with the name, no list");
    type("\n// @");
    expect(complete_shown() is null, "no list in a comment");

    // Two letters where a value goes list the built-ins.
    type("\nu8[h");
    expect(complete_shown() is null, "one letter lists nothing yet");
    type("e");
    expect(complete_shown() == [ "here()" ], "two do: " ~ format("%s", complete_shown()));
    press(Key.enter);
    expect(script_caret_line(v) == "u8[here()", "Enter puts the call in: " ~ script_caret_line(v));
    type(" - p");
    type("e");
    press(Key.tab);
    expect(script_caret_line(v) == "u8[here() - peek!", "peek waits for its type: " ~ script_caret_line(v));
    type("u8] x;\nu8 he");
    expect(complete_shown() is null, "a field name lists nothing");
    press(Key.space, CTRL);
    expect(complete_shown() == [ "here()" ], "unless asked with Ctrl+Space");
    press(Key.escape);
    type(";\nu8[x.la");
    expect(complete_shown() is null, "nor a member after a dot");

    // An enum field names its member in the tooltip, breadcrumb, and inspector.
    size_t scriptPane = ui_probe().pane;
    press('a', CTRL);
    type("structure \"E\" : le; detect `x:89`; enum K : u8 { a = 137 } K k; u8[$] rest;\n");
    expect(fieldTip(d, 0) == "k (a)", "the tooltip names the member: " ~ fieldTip(d, 0));
    press('1' + cast(uint) bytesPane, CTRL);
    goto_("0");
    string trail = shell_crumbs(&focusedView());
    expect(trail == "E / k (a)", "so does the breadcrumb: " ~ trail);
    press('i', ALT);
    string named;
    foreach (ref const OmniItem it; ui_omni_items())
        if (it.marked)
            named = it.detail;
    expect(named == "137 (a)", "so does the inspector: " ~ named);
    press(Key.escape);
    press('1' + cast(uint) scriptPane, CTRL);

    // Other number fields show their value as the inspector reads it.
    press('a', CTRL);
    type("structure \"N\" : le; detect `x:89`; u8 k; u8[$] rest;\n");
    expect(fieldTip(d, 0) == "k (137)", "the tooltip shows the number: " ~ fieldTip(d, 0));

    // F12 jumps between a field's bytes and its declaration, both ways.
    char[256] buf = void;
    bool message;
    press('a', CTRL);
    type("structure \"J\" : le; detect `x:89`;\nstruct P { u8 a; u8 b; }\nu8 k;\nP[2] ps;\nu8[$] rest;\n");
    press(Key.home, CTRL);
    press(Key.f12);
    expect(ui_status_line(buf, message) == "no field declared on line 1", format("a line without a field says so: %s",
        ui_status_line(buf, message)));
    press(Key.down);
    press(Key.end);
    View* hv;
    foreach (View* w; ui.view.panes[bytesPane].views)
        if (w.doc is d && w.kind == ViewKind.hex)
            hv = w;
    press(Key.f12);
    expect(hv.hex.anchor == 2 && hv.hex.cursor == 2, format("the last field on the line selects its first bytes: %s",
        hv.hex.cursor));
    expect(ui_probe().kind == ViewKind.script, "the script keeps the keyboard");
    press(Key.f12);
    expect(hv.hex.cursor == 4, format("again, the next ones: %s", hv.hex.cursor));
    press(Key.f12);
    expect(hv.hex.cursor == 2 && ui_status_line(buf, message) == "b: back to the first", "then back around");
    press(Key.down);
    press(Key.down);
    press(Key.f12);
    expect(hv.hex.anchor == 1 && hv.hex.cursor == 2, "a struct array selects an element");
    press('1' + cast(uint) bytesPane, CTRL);
    goto_("3");
    press(Key.f12);
    expect(ui_probe().kind == ViewKind.script && script_shown_selection(v) == "a" &&
        script_caret_line(v) == "struct P { u8 a; u8 b; }",
        "from the bytes, the declaration of the field: " ~ script_shown_selection(v));
    press('1' + cast(uint) bytesPane, CTRL);
    goto_("5");
    press(Key.f12);
    expect(script_shown_selection(v) == "rest", "the innermost field: " ~ script_shown_selection(v));
    press('1' + cast(uint) scriptPane, CTRL);

    // An import beside the saved script, applied again when it changes.
    string lib = buildPath(dirName(saved), "lib.vds");
    SysTime stamp = Clock.currTime;
    void library(string text)
    {
        write(lib, text);
        stamp += 1.seconds; // coarse file times can't tell two writes apart
        setTimes(lib, stamp, stamp);
        script_wait(lib);
        frame();
    }
    library("struct L { u8 a; }");
    press('a', CTRL);
    type("structure \"Lib\" : le; detect `x:89`; import \"lib.vds\"; L l; u8[$] rest;\n");
    StructureSpan span;
    expect(structure_at(d.structure, 0, span) && span.name == "a", "a struct from an import shows");
    library("struct L { u8 b; }");
    expect(structure_at(d.structure, 0, span) && span.name == "b", "a changed import shows without typing");
    library("struct L { Nope b; }");
    expect(script_shown_problem(v).canFind("lib.vds:1:12: unknown type 'Nope'"),
        "an error in the import shows: " ~ script_shown_problem(v));
    library("struct L { u8 c; }");
    expect(script_shown_problem(v) is null && structure_at(d.structure, 0, span) && span.name == "c",
        "and goes once fixed");
    press('a', CTRL);
    type("structure \"F\" : le; detect `x:89`; u8 z; u8[1 / (z - z)] w;\n");
    frame(); // the fault comes up while the panel parses
    expect(script_shown_marks(v) == [ "warning:/" ], "a fault while parsing is underlined as a warning");
    // A detect condition reads the file, the status bar says which one failed.
    press('a', CTRL);
    type("structure \"C\" : le; u8 a; detect a == 0x89;\n");
    expect(host.find(Role.label, "Detect doesn't match") is null, "a detect that passes says nothing");
    type("detect a == 1;\n");
    expect(host.find(Role.label, "Detect doesn't match, line 2") !is null, "one that fails gives its line");
    uiConfirmAuto = ConfirmAuto.discard;
    press('w', CTRL);
    expect(ui_probe().kind == ViewKind.hex, "closing the script tab");
    expect(structure_name(d.structure) == "PNG" && cast(ScriptStructure) structure_impl(d.structure) !is null,
        "dropped edits put back the saved script");

    run("Edit Structure Script");
    v = &focusedView();
    expect(ui_script_path(v) == saved, "it reopens from the saved file");

    // The saved file changed elsewhere: the tab loads it, unless it has edits.
    string had = readText(saved);
    /// Write `text` to the saved script and wait for the watcher.
    void disk(string text)
    {
        write(saved, text);
        stamp += 1.seconds;
        setTimes(saved, stamp, stamp);
        expect(script_wait(saved), "the watcher sees the saved script change");
        frame();
    }
    disk("structure \"PNG\" : be; detect `x:89`; u8 disk; u8[$] rest;\n");
    expect(structure_at(d.structure, 0, span) && span.name == "disk" && ui_script_unsaved(v) == false,
        "a script changed on disk shows in its tab");
    press(Key.end, CTRL);
    type("// mine");
    disk("structure \"PNG\" : be; detect `x:89`; u8 lost; u8[$] rest;\n");
    expect(ui_status_line(buf, message) == "png.vds changed on disk, unsaved edits kept" &&
        structure_at(d.structure, 0, span) && span.name == "disk",
        format("unsaved edits stay: %s", ui_status_line(buf, message)));
    press('w', CTRL);
    expect(ui_probe().panes == panes, "the emptied pane closes with it");

    // With no tab, a document whose structure came from the file follows it.
    disk("structure \"PNG\" : be; detect `x:89`; u8 shown; u8[$] rest;\n");
    expect(structure_at(d.structure, 0, span) && span.name == "shown",
        "a script changed on disk shows on the documents using it");
    disk(had);

    // A script without detect is never picked on open, only by hand.
    write(buildPath(dirName(saved), "firmware.vds"), "structure \"Boot ROM\" : le; u8[4] head; u8[$] rest;");
    run("Set Structure");
    Probe sp = ui_probe();
    expect(sp.omni && sp.mode == OmniMode.prompt, "Set Structure raises its prompt");
    type("boot rom");
    press(Key.enter);
    expect(structure_name(d.structure) == "Boot ROM", "a detect-less script is picked by name");
    run("Reload");
    expect(structure_name(d.structure) == "Boot ROM", "the file remembers its pick over detection");
    run("Set Structure");
    type("none");
    press(Key.enter);
    expect(structure_impl(d.structure) is null, "None drops the overlay");
    run("Reload");
    expect(structure_impl(d.structure) is null, "and is remembered too");
    run("Set Structure");
    type("automatic");
    press(Key.enter);
    expect(structure_name(d.structure) == "PNG", "Automatic forgets the pick and detects again");
    run("Reload");
    expect(structure_name(d.structure) == "PNG", "for good");

    // Open Structure Script loads any script file on the file, and its pick sticks.
    string rom = buildPath(dirName(saved), "firmware.vds");
    uiPickAuto = rom;
    run("Open Structure Script");
    v = &focusedView();
    expect(v.kind == ViewKind.script && ui_script_path(v) == rom, "the script opens in a tab: " ~ ui_script_path(v));
    expect(structure_name(d.structure) == "Boot ROM", "and shows on the file");
    uiPickAuto = buildPath(dirName(saved), "lib.vds");
    host.click(Role.menuItem, "Script");
    host.click(Role.menuItem, "Open...");
    expect(ui_script_path(v) == uiPickAuto, "Script > Open... loads into the same tab: " ~ ui_script_path(v));
    uiPickAuto = rom;
    host.click(Role.menuItem, "Script");
    host.click(Role.menuItem, "Open...");
    uiPickAuto = null;
    press('w', CTRL);
    run("Reload");
    expect(structure_name(d.structure) == "Boot ROM", "the loaded script is the file's pick");
    run("Set Structure");
    type("automatic");
    press(Key.enter);
    press('w', CTRL);

    // A file whose extension says nothing starts from an untitled stub, its
    // name selected.
    press('t', CTRL);
    type("00");
    run("Edit Structure Script");
    v = &focusedView();
    d = v.doc;
    type("Boot ROM");
    expect(structure_name(d.structure) == "Boot ROM", "typing replaces the selected name");
    press('w', CTRL);
    press('w', CTRL);
}

/// Hash prompt, its completion, and the hashes tab it fills.
void keys_hash()
{
    enum string MD5    = "900150983cd24fb0d6963f7d28e17f72";
    enum string SHA256 = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad";

    // Scratch tab holding "abc".
    press('t', CTRL);
    foreach (string digit; [ "6", "1", "6", "2", "6", "3" ])
        type(digit);
    size_t tab = ui_probe().tab;

    run("hash");
    Probe p = ui_probe();
    expect(p.omni && p.mode == OmniMode.prompt, ">Hash raises its prompt");
    type("md5 sha25");
    press(Key.tab);
    expect(ui_probe().query == "md5 sha256 ", "Tab completes the hash name");
    press(Key.enter);
    p = ui_probe();
    expect(p.omni == false && p.kind == ViewKind.hashes && p.tab == tab + 1,
        "Enter opens the hashes tab after the hex tab");
    expect(p.digests == [ MD5, SHA256 ], "MD5 and SHA-256 of the whole document");

    press(Key.down);
    press('c', CTRL);
    expect(host_paste() == MD5, "Ctrl+C copies the selected digest, the run in list order");

    // From the hashes tab, the same tab again, on the whole document.
    run("hash");
    // After a space the names not picked yet follow the run row.
    type("crc64iso ");
    press(Key.down);
    press(Key.enter);
    p = ui_probe();
    expect(p.tab == tab + 1 && p.digests.length == 4 && p.digests[2] == "352441c2",
        "after a space, Enter on a listed name adds it and runs");

    // A selection hashes only itself, an unknown name runs nothing.
    press(Key.tab, CTRL | SHIFT);
    expect(ui_probe().kind == ViewKind.hex, "back on the hex tab");
    press(Key.home, CTRL);
    press(Key.right, SHIFT);
    run("hash");
    type("md5 nope");
    press(Key.enter);
    expect(ui_probe().digests.length == 4, "an unknown name runs nothing");
    run("hash");
    type("crc32");
    press(Key.enter);
    p = ui_probe();
    expect(p.kind == ViewKind.hashes && p.digests[$ - 1] == "9e83486d", "a selection hashes itself");

    press('w', CTRL);
    p = ui_probe();
    expect(p.kind == ViewKind.hex && p.tab == tab, "closing the hashes tab leaves the hex tab");
}

/// Inspector tab: opens beside the hex view without taking the keyboard,
/// follows its caret, copies a row, and closes on the same command.
void keys_inspector()
{
    // Scratch tab holding 01 02 03 04.
    press('t', CTRL);
    foreach (string digit; [ "0", "1", "0", "2", "0", "3", "0", "4" ])
        type(digit);
    press(Key.home, CTRL);
    Probe p = ui_probe();
    size_t panes = p.panes, pane = p.pane;

    run("Inspector");
    p = ui_probe();
    expect(p.panes == panes + 1 && p.pane == pane && p.kind == ViewKind.hex,
        "the inspector opens in a pane beside, the hex view keeps the keyboard");
    View* v = ui_side_of(&focusedDoc(), ViewKind.inspector);
    expect(v !is null && ui_view_title(v) == "Inspector: " ~ focusedDoc.title, "it names the document");
    if (v is null)
        return;
    string field;
    string[] shown = inspector_shown(v, field);
    expect(shown.length == INSPECT.length && shown[0] == "1" && shown[2] == "513" &&
        shown[4] == "67305985", "rows read at the caret: " ~ format("%s", shown));

    press(Key.right); // low nibble
    press(Key.right);
    shown = inspector_shown(v, field);
    expect(shown.length && shown[0] == "2" && shown[2] == "770", "rows follow the caret: " ~ format("%s", shown));
    type("ff");
    press(Key.left);
    shown = inspector_shown(v, field);
    expect(shown.length && shown[0] == "255" && shown[1] == "-1", "rows follow an edit: " ~ format("%s", shown));

    // Behind another tab of its pane, the command brings it to front.
    press('2' + cast(uint) pane, CTRL);
    expect(ui_probe().kind == ViewKind.inspector, "Ctrl+N focuses the inspector");
    press('t', CTRL);
    press('1' + cast(uint) pane, CTRL);
    run("Inspector");
    size_t at;
    Pane* q = ui_pane_of(v, at);
    p = ui_probe();
    expect(q !is null && q.current == at && p.pane == pane && p.kind == ViewKind.hex,
        "behind a tab, the command brings it to front, the hex view keeps the keyboard");

    // Its tab takes the keyboard on a click or Ctrl+N, then Copy takes a row.
    press('2' + cast(uint) pane, CTRL);
    press(Key.down);
    press(Key.down);
    press('c', CTRL);
    expect(host_paste() == "-1", "Ctrl+C copies the selected row: " ~ host_paste());

    press('1' + cast(uint) pane, CTRL);
    run("Inspector");
    p = ui_probe();
    expect(ui_side_of(&focusedDoc(), ViewKind.inspector) is null && p.pane == pane && p.kind == ViewKind.hex,
        "the same command closes it, the keyboard stays");
    press('2' + cast(uint) pane, CTRL);
    press('w', CTRL);
    expect(ui_probe().panes == panes, "the scratch tab took its pane along");
    press('w', CTRL);
}

/// Structure tab: lists fields as a tree, follows the caret, moves it, and closes
/// on the same command.
void keys_fieldtree(ref const(Files) f)
{
    uiPickAuto = f.png;
    press('o', CTRL);
    size_t pane = ui_probe().pane;
    goto_("0x10");
    run("Structure");
    frame();
    View* v = ui_side_of(&focusedDoc(), ViewKind.fields);
    Probe p = ui_probe();
    expect(v !is null && p.pane == pane && p.kind == ViewKind.hex, "the hex view keeps the keyboard");
    if (v is null)
        return;
    string[] rows = fieldtree_shown(v);
    expect(rows.canFind(" >width (16)") && rows.canFind("IEND"), "the caret's field is open: " ~ format("%s", rows));

    goto_("0x21");
    frame();
    rows = fieldtree_shown(v);
    expect(rows.canFind("IHDR") && rows.canFind(" >length (0)") && rows.canFind(" width (16)") == false,
        "leaving a chunk closes it: " ~ format("%s", rows));

    // The arrows move the hex view.
    press('2' + cast(uint) pane, CTRL);
    expect(ui_probe().kind == ViewKind.fields, "Ctrl+N focuses the tree");
    press(Key.left);
    View* hex = ui_side_source(v);
    expect(hex.hex.anchor == 0x21 && hex.hex.cursor == doc_end(hex), format("a chunk's row selects it: %#x", hex.hex.cursor));
    rows = fieldtree_shown(v);
    expect(rows.canFind(">IEND"), "and stays selected: " ~ format("%s", rows));
    press(Key.up);
    press(Key.right);
    press(Key.right);
    rows = fieldtree_shown(v);
    expect(rows.canFind(" >length (13)"), "Right opens and enters: " ~ format("%s", rows));
    press('c', CTRL);
    expect(host_paste() == "13", "Ctrl+C copies the value: " ~ host_paste());
    press(Key.enter);
    p = ui_probe();
    expect(p.kind == ViewKind.hex && p.pane == pane && min(p.cursor, p.anchor) == 8,
        "Enter on a field goes to the bytes");

    // An edit keeps what was opened by hand, and shows the new value.
    press(Key.end, CTRL);
    frame();
    goto_("0x10");
    type("00000020");
    frame();
    rows = fieldtree_shown(v);
    expect(rows.canFind(" width (32)") || rows.canFind(" >width (32)"), "values follow edits: " ~ format("%s", rows));
    expect(rows.canFind("IEND"), "later chunks are listed again");
    press('z', CTRL);

    run("Structure");
    p = ui_probe();
    expect(ui_side_of(&focusedDoc(), ViewKind.fields) is null && p.kind == ViewKind.hex, "the command closes it");
    uiConfirmAuto = ConfirmAuto.discard;
    press('w', CTRL);

    // The last of thousands of chunks is listed, selected and scrolled to.
    uiPickAuto = buildPath(tempDir, "vddhx-keys", "chunks.png"); // see keys_fields
    press('o', CTRL);
    press(Key.end, CTRL);
    press(Key.left);
    host.click(Role.button, "IEND");
    host.click(Role.menuItem, "…"); // cut list, opens the tab
    frame();
    v = ui_side_of(&focusedDoc(), ViewKind.fields);
    rows = fieldtree_shown(v);
    expect(rows.length > 3000 && rows[$ - 1].canFind(">crc"), "follows to the last chunk: " ~ rows[$ - 1]);
    expect(fieldtree_in_view(v), "and scrolls there");
    press('w', CTRL);
}

/// Last byte of `v`'s document.
size_t doc_end(View* v)
{
    return cast(size_t) v.doc.editor.size() - 1;
}

/// Refresh rereads bytes changed outside, keeping the edits.
void keys_refresh(ref const(Files) f)
{
    ui_open(f.drop);
    frame();
    press(Key.home, CTRL);
    type("a");
    type("b");
    expect(ui_probe().edited, "refresh: starts edited");

    // Changed in place past the edit, so the held handle sees it.
    {
        File fout = File(f.drop, "r+b");
        fout.seek(1);
        fout.rawWrite([ cast(ubyte) 0x5a ]);
    }
    press('l', CTRL);
    expect(ui_peek(1) == 0x5a, "Ctrl+L rereads bytes changed outside");
    expect(ui_peek(0) == 0xab && ui_probe().edited, "keeping the edits");
}

/// Reload: a shrunk file, edits and undo dropped, caret pulled in.
void keys_reload(ref const(Files) f)
{
    ui_open(f.drop);
    frame();
    press(Key.end, CTRL);
    expect(ui_probe().edited, "reload: starts edited");

    // Shrunk, which refresh misses. fopen shares the file on Windows.
    {
        ubyte[4] four = 0x77;
        File fout = File(f.drop, "wb");
        fout.rawWrite(four);
    }
    run("Reload");
    frame();
    Probe p = ui_probe();
    expect(p.size == 4 && ui_peek(0) == 0x77, "Reload reads the shrunk file");
    expect(p.edited == false && p.cursor <= 4, "dropping the edits, caret within it");
    press('z', CTRL);
    expect(ui_peek(0) == 0x77, "and the undo history");
}

/// Difference stepping on both sides of a comparison.
void keys_diff(ref const(Files) f)
{
    ui_open(f.nav);
    frame();
    press(Key.home, CTRL);
    type("}");
    expect(ui_probe().cursor == 0, "} needs a comparison");

    ui_compare_with(f.diff); // focuses the new pane
    frame();
    press(Key.home, CTRL);
    type("}");
    expect(ui_probe().cursor == DIFF_A, "} goes to the first difference");
    type("}");
    expect(ui_probe().cursor == DIFF_B, "then the next");
    type("}");
    expect(ui_probe().cursor == NAV_SIZE, "then the tail past the shorter file");
    type("}");
    expect(ui_probe().cursor == NAV_SIZE, "and stays at the last");
    goto_("0x12");
    type("{");
    expect(ui_probe().cursor == DIFF_A, "{ from inside a run goes to its start");
    type("{");
    expect(ui_probe().cursor == DIFF_A, "and stays at the first");

    press('1', CTRL);
    expect(ui_probe().cursor == 0, "the base side's caret stays put");
    prefs.diffCaret = true;
    press('2', CTRL);
    type("}");
    press('1', CTRL);
    expect(ui_probe().cursor == DIFF_B, "Sync Caret moves it along");
    prefs.diffCaret = false;
    press(Key.end, CTRL);
    type("{");
    expect(ui_probe().cursor == DIFF_B, "{ works from the other side too");

    run("Toggle Content Alignment");
    expect(ui_diff_aligned() == false, "Toggle Content Alignment drops to offsets");
    run("Toggle Content Alignment");
    expect(ui_diff_aligned(), "and back");

    // Undo and redo shift the alignment, no new job
    char[256] buf = void;
    bool message;
    press('2', CTRL);
    press(Key.home, CTRL);
    press(Key.insert);
    type("0");
    type("0");
    press(Key.insert);
    ui_status_dismiss();
    press('z', CTRL);
    const(char)[] line = ui_status_line(buf, message);
    expect(ui_diff_aligned() && line.canFind("aligned") == false, "Ctrl+Z keeps the alignment");
    press('y', CTRL);
    line = ui_status_line(buf, message);
    expect(ui_diff_aligned() && line.canFind("aligned") == false, "and Ctrl+Y");
    press('z', CTRL);

    press('2', CTRL);
    press('w', CTRL); // ends the diff
}

/// Open a project in place of the workspace, save it back, open it again.
void keys_project(ref const(Files) f)
{
    ConfirmAuto confirm = uiConfirmAuto;
    uiConfirmAuto = ConfirmAuto.discard;
    scope (exit)
        uiConfirmAuto = confirm;

    uiPickAuto = f.project;
    run("Open Project");
    frame();
    Probe p = ui_probe();
    expect(p.docs == 2 && p.panes == 2, "Open Project replaces the workspace, skipping a missing file");
    expect(p.pane == 1 && p.path == f.diff && p.cursor == 0x40, "focusing its view");
    press('1', CTRL);
    p = ui_probe();
    expect(p.path == f.nav && p.cursor == 0x123 && p.marks == 1, "with carets and bookmarks");

    goto_("0x200");
    run("Save Project");
    frame();
    string text = cast(string) read(f.project);
    expect(text.canFind("caret 0x200") && text.canFind("gone.bin") == false,
        "Save Project writes back to it, without the missing file");

    press('2', CTRL);
    run("Open Project");
    frame();
    p = ui_probe();
    expect(p.panes == 2 && p.pane == 0 && p.path == f.nav && p.cursor == 0x200,
        "opening it again restores the saved state");

    // A comparison between the two panes comes back aligned the same way.
    diff_link(panes[0].views[panes[0].current], panes[1].views[panes[1].current]);
    run("Toggle Content Alignment");
    frame();
    run("Save Project");
    frame();
    text = cast(string) read(f.project);
    expect(text.canFind("compare 1 2 content"), "Save Project keeps comparisons");
    run("Open Project");
    frame();
    View* v = &focusedView();
    expect(v.diff && v.diff.base is v && v.diff.content && ui_diff_aligned(),
        "and opening it compares them again, by content");
    run("Stop Comparing");

    // Dropped with a file: the project first, then the file in it.
    run("New Tab");
    Event drop = Event(EventKind.fileDrop);
    drop.paths = [ f.edit, f.project ];
    drop.pos = Point(400, 300);
    host.handle(drop);
    frame();
    p = ui_probe();
    expect(p.panes == 2 && p.docs == 3 && p.path == f.edit, "a dropped project opens, then the files with it");

    expect(recent_files().canFind(f.project), "projects go in the recent files");
    press('e', CTRL);
    type(baseName(f.project));
    press(Key.enter);
    frame();
    p = ui_probe();
    expect(p.panes == 2 && p.docs == 2 && p.path == f.nav, "and open from there as projects");

    uiPickAuto = f.project;
    press('o', CTRL);
    frame();
    p = ui_probe();
    expect(p.docs == 3 && p.path == f.project, "Ctrl+O shows a project's bytes");

    // A bad project leaves the workspace, the files still open.
    string bad = buildPath(tempDir, "vddhx-keys", "bad.vddhxproj");
    write(bad, "version 1\nnonsense\n");
    ui_open_paths([ bad, f.drop ]);
    frame();
    p = ui_probe();
    expect(p.docs == 4 && p.path == f.drop, "a bad project changes nothing, files beside it open");
}
