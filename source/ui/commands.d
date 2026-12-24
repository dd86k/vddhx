/// Command codes, the command and menu tables, and their dispatch.
module ui.commands;

import core.atomic : atomicLoad, atomicStore;
import std.string : fromStringz;
import std.system : Endian;

import disks : DISKS_LISTED;
import elevate : Elevated, elevate_poll;
import omnibar;
import preferences : Minimap, prefs;
import ui;
import ui.host;
import ui.shell : shell_move_tab, shell_shift_tab;
import worker : worker_pump;

package:

/// Omnibar command or shortcut sheet row: name, keys, and command code.
public struct Entry
{
    string label;
    string keys;
    int id = -1;

    /// Hidden search terms: names from other editors ("diff", "vsplit"). Kept
    /// English if labels get translated.
    string keywords;
}

/// Disk listing only where disks_list supports it, else a typed path.
enum string OPEN_DEVICE_LABEL = DISKS_LISTED ? "Open Disk..." : "Open Path...";

/// Omnibar '>' commands: the menu actions. ddhx document commands join as
/// ddhx exposes them.
public enum
{
    CMD_NEW_TAB, CMD_OPEN, CMD_OPEN_DEVICE, CMD_RECENT_CLEAR,
    CMD_PROJECT_OPEN, CMD_PROJECT_SAVE, CMD_PROJECT_SAVE_AS,
    CMD_COMPARE, CMD_COMPARE_STOP, CMD_DIFF_NEXT, CMD_DIFF_PREV, CMD_DIFF_CARET, CMD_DIFF_ALIGN,
    CMD_SAVE, CMD_SAVE_AS, CMD_EXPORT,
    CMD_CLOSE_TAB, CMD_CLOSE_OTHERS, CMD_READONLY, CMD_REFRESH, CMD_RELOAD,
    CMD_UNDO, CMD_REDO, CMD_CUT, CMD_CUT_TEXT, CMD_COPY, CMD_COPY_TEXT, CMD_PASTE,
    CMD_REPLACE, CMD_INSERT, CMD_REPLACE_RANGE, CMD_INSERT_RANGE, CMD_REPLACE_FILE, CMD_INSERT_FILE,
    CMD_GOTO, CMD_SELECT_RANGE,
    CMD_FIND, CMD_FIND_BACK, CMD_FIND_NEXT, CMD_FIND_PREV, CMD_MARK_ALL, CMD_INSPECT, CMD_INSPECTOR, CMD_STRUCTURE,
    CMD_FIND_REPLACE, CMD_FIND_REPLACE_ALL, CMD_FIND_REPLACE_NEXT,
    CMD_SKIP_NEXT, CMD_SKIP_PREV, CMD_SKIP_SEL_NEXT, CMD_SKIP_SEL_PREV,
    CMD_MARK, CMD_MARK_NAME, CMD_MARK_NEXT, CMD_MARK_PREV, CMD_MARK_LIST, CMD_MARK_CLEAR,
    CMD_MARK_LOAD, CMD_MARK_SAVE,
    CMD_SPLIT, CMD_SPLIT_DOWN, CMD_CLOSE_PANE, CMD_PANE_NEXT, CMD_PANE_PREV,
    CMD_TAB_MOVE, CMD_TAB_LEFT, CMD_TAB_RIGHT,
    CMD_ZOOM_IN, CMD_ZOOM_OUT, CMD_ZOOM_RESET,
    CMD_MINIMAP, CMD_MINIMAP_OFF, CMD_MINIMAP_CLASSES, CMD_MINIMAP_ENTROPY, CMD_CRUMBS, CMD_FIELD_TIPS, CMD_ENDIAN, CMD_ENDIAN_RECORD,
    CMD_COLUMNS, CMD_CHARSET, CMD_ADDRESS,
    CMD_HASH, CMD_STRUCTURE_SET, CMD_SCRIPT, CMD_SCRIPT_LOAD, CMD_SCRIPT_FOLDER, CMD_STRUCTURE_JUMP,
    CMD_STRUCTURE_TAB,
    CMD_SETTINGS, CMD_KEYS, CMD_ABOUT, CMD_QUIT,
    // Key bindings only.
    CMD_LEFT, CMD_RIGHT, CMD_UP, CMD_DOWN, CMD_HOME, CMD_END, CMD_TOP, CMD_BOTTOM,
    CMD_PAGE_UP, CMD_PAGE_DOWN, CMD_VIEW_UP, CMD_VIEW_DOWN,
    CMD_SELECT_LEFT, CMD_SELECT_RIGHT, CMD_SELECT_UP, CMD_SELECT_DOWN, CMD_SELECT_HOME,
    CMD_SELECT_END, CMD_SELECT_TOP, CMD_SELECT_BOTTOM, CMD_SELECT_PAGE_UP, CMD_SELECT_PAGE_DOWN,
    CMD_OMNIBAR, CMD_MENU, CMD_TAB_NEXT, CMD_TAB_PREV,
    CMD_COUNT, /// Number of command codes.
}

/// Ditto. Keys come from the bindings.
public immutable Entry[] COMMANDS = [
    Entry("New Tab",                "", CMD_NEW_TAB,       "create buffer"),
    Entry("Open File...",           "", CMD_OPEN,          "load edit read"),
    Entry(OPEN_DEVICE_LABEL,        "", CMD_OPEN_DEVICE,   "disk drive device volume partition physical raw block "
        ~ "path type"),
    Entry("Clear Recent Files",     "", CMD_RECENT_CLEAR,  "history forget recently opened files mru"),
    Entry("Open Project...",        "", CMD_PROJECT_OPEN,  "workspace session load restore vddhxproj"),
    Entry("Save Project",           "", CMD_PROJECT_SAVE,  "workspace session store write vddhxproj"),
    Entry("Save Project As...",     "", CMD_PROJECT_SAVE_AS, "workspace session store write export vddhxproj"),
    Entry("Compare With...",        "", CMD_COMPARE,       "diff difference against versus changes"),
    Entry("Stop Comparing",         "", CMD_COMPARE_STOP,  "undiff end diff close comparison"),
    Entry("Next Difference",        "", CMD_DIFF_NEXT,     "diff compare change hunk forward"),
    Entry("Previous Difference",    "", CMD_DIFF_PREV,     "diff compare change hunk back backward"),
    Entry("Toggle Sync Caret",      "", CMD_DIFF_CARET,    "diff compare caret cursor follow sync link mirror"),
    Entry("Toggle Content Alignment", "", CMD_DIFF_ALIGN,  "diff compare align insertion offset gap realign"),
    Entry("Save File",              "", CMD_SAVE,          "write store commit"),
    Entry("Save File As...",        "", CMD_SAVE_AS,       "write export copy to"),
    Entry("Export Selection...",    "", CMD_EXPORT,        "write save range bytes extract dump carve file"),
    Entry("Close Tab",              "", CMD_CLOSE_TAB,     "shut document"),
    Entry("Close Other Tabs",       "", CMD_CLOSE_OTHERS,  "shut rest all but this keep only"),
    Entry("Toggle Read-Only",       "", CMD_READONLY,      "readonly lock unlock writable allow editing restricted "
        ~ "protect elevate admin root"),
    Entry("Refresh",                "", CMD_REFRESH,       "reread redraw repaint disk changed outside"),
    Entry("Reload",                 "", CMD_RELOAD,        "reopen revert discard disk changed outside replaced size"),
    Entry("Undo",                   "", CMD_UNDO,          "back revert history step"),
    Entry("Redo",                   "", CMD_REDO,          "forward again history step"),
    Entry("Cut",                    "", CMD_CUT,           "clipboard remove delete"),
    Entry("Cut as Text",            "", CMD_CUT_TEXT,      "clipboard remove delete ascii string chars characters "
        ~ "column lane"),
    Entry("Copy",                   "", CMD_COPY,          "clipboard yank hex"),
    Entry("Copy as Text",           "", CMD_COPY_TEXT,     "clipboard yank ascii string chars characters column lane"),
    Entry("Paste",                  "", CMD_PASTE,         "clipboard insert put"),
    Entry("Replace...",             "", CMD_REPLACE,       "fill overwrite pattern stamp repeat"),
    Entry("Insert...",              "", CMD_INSERT,        "add splice pattern repeat"),
    Entry("Replace Range...",       "", CMD_REPLACE_RANGE, "fill overwrite pattern stamp repeat span"),
    Entry("Insert Range...",        "", CMD_INSERT_RANGE,  "add splice pattern repeat span"),
    Entry("Replace with File...",   "", CMD_REPLACE_FILE,  "fill overwrite paste contents import read from"),
    Entry("Insert File...",         "", CMD_INSERT_FILE,   "add splice paste contents import read from merge concat"),
    Entry("Go to Offset...",        "", CMD_GOTO,          "goto jump seek address position"),
    Entry("Find...",                "", CMD_FIND,          "search grep pattern bytes string"),
    Entry("Find Backward...",       "", CMD_FIND_BACK,     "search grep pattern back backward reverse"),
    Entry("Find Next",              "", CMD_FIND_NEXT,     "search again forward"),
    Entry("Find Previous",          "", CMD_FIND_PREV,     "search back backward"),
    Entry("Bookmark All Matches...","", CMD_MARK_ALL,      "find search mark every each highlight count occurrences"),
    Entry("Find and Replace...",    "", CMD_FIND_REPLACE,  "search substitute overwrite swap change pattern"),
    Entry("Replace Next",           "", CMD_FIND_REPLACE_NEXT, "find search substitute again repeat"),
    Entry("Replace All...",         "", CMD_FIND_REPLACE_ALL, "find search substitute every each global"),
    Entry("Inspect Bytes...",       "", CMD_INSPECT,       "data types decode value integer float"),
    Entry("Inspector",              "", CMD_INSPECTOR,     "inspect data types decode value integer float tab "
        ~ "panel side live"),
    Entry("Structure",              "", CMD_STRUCTURE_TAB, "structure tree outline fields browse tab panel side "
        ~ "chunk record section header"),
    Entry("Go to Field...",         "", CMD_STRUCTURE,     "structure layout chunk record section symbol header"),
    Entry("Skip Forward",           "", CMD_SKIP_NEXT,     "run element next word"),
    Entry("Skip Back",              "", CMD_SKIP_PREV,     "run element previous word"),
    Entry("Select Run Forward",     "", CMD_SKIP_SEL_NEXT, "skip selection extend next padding"),
    Entry("Select Run Back",        "", CMD_SKIP_SEL_PREV, "skip selection extend previous padding"),
    Entry("Select Range...",        "", CMD_SELECT_RANGE,  "selection mark span offset length start end"),
    Entry("Toggle Bookmark",        "", CMD_MARK,          "mark set flag"),
    Entry("Name Bookmark...",       "", CMD_MARK_NAME,     "mark label rename annotate tag comment field"),
    Entry("Next Bookmark",          "", CMD_MARK_NEXT,     "mark forward"),
    Entry("Previous Bookmark",      "", CMD_MARK_PREV,     "mark back backward"),
    Entry("Bookmarks...",           "", CMD_MARK_LIST,     "marks list show all"),
    Entry("Clear Bookmarks",        "", CMD_MARK_CLEAR,    "marks remove delete none"),
    Entry("Load Bookmarks...",      "", CMD_MARK_LOAD,     "marks open import read file ddhx"),
    Entry("Save Bookmarks...",      "", CMD_MARK_SAVE,     "marks write export file ddhx"),
    Entry("Split Pane Right",       "", CMD_SPLIT,         "vsplit vertical side view new second"),
    Entry("Split Pane Down",        "", CMD_SPLIT_DOWN,    "hsplit horizontal below view new second"),
    Entry("Close Pane",             "", CMD_CLOSE_PANE,    "unsplit remove"),
    Entry("Next Pane",              "", CMD_PANE_NEXT,     "forward switch go"),
    Entry("Previous Pane",          "", CMD_PANE_PREV,     "back backward switch go"),
    Entry("Move Tab",               "", CMD_TAB_MOVE,      "dock drag pane arrow keys place relocate"),
    Entry("Move Tab Left",          "", CMD_TAB_LEFT,      "reorder shift order earlier previous"),
    Entry("Move Tab Right",         "", CMD_TAB_RIGHT,     "reorder shift order later next"),
    Entry("Zoom In",                "", CMD_ZOOM_IN,       "font text size bigger larger increase magnify"),
    Entry("Zoom Out",               "", CMD_ZOOM_OUT,      "font text size smaller decrease shrink"),
    Entry("Reset Zoom",             "", CMD_ZOOM_RESET,    "font text size default normal actual restore"),
    Entry("Toggle Minimap",         "", CMD_MINIMAP,       "ribbon overview scrollbar sidebar"),
    Entry("Minimap: Off",           "", CMD_MINIMAP_OFF,   "ribbon overview scrollbar sidebar hide"),
    Entry("Minimap: Byte Classes",  "", CMD_MINIMAP_CLASSES, "ribbon overview scrollbar sidebar show kinds"),
    Entry("Minimap: Entropy",       "", CMD_MINIMAP_ENTROPY, "ribbon overview randomness compressed encrypted "
        ~ "packed padding shannon"),
    Entry("Toggle Breadcrumbs",     "", CMD_CRUMBS,        "crumbs path field structure format layout trail"),
    Entry("Toggle Field Tooltips",  "", CMD_FIELD_TIPS,    "hover pointer mouse field structure format tip popup"),
    Entry("Toggle Byte Order",      "", CMD_ENDIAN,        "endian endianness little big le be swap order inspector "
        ~ "pattern"),
    Entry("Toggle Record Byte Order", "", CMD_ENDIAN_RECORD, "endian endianness little big le be swap order "
        ~ "structure container region field"),
    Entry("Columns...",             "", CMD_COLUMNS,       "width row bytes per line wrap 8 16 24 32 auto fit resize"),
    Entry("Character Set...",       "", CMD_CHARSET,       "charset encoding text lane ascii cp437 ibm dos oem "
        ~ "ebcdic mainframe mac roman latin1 iso 8859 win1252 windows"),
    Entry("Offset Format...",       "", CMD_ADDRESS,       "address offsets base radix hex hexadecimal dec decimal "
        ~ "oct octal"),
    Entry("Hash...",                "", CMD_HASH,          "checksum digest crc crc32 crc64 md5 sha sha1 sha256 "
        ~ "sha512 sha3 shake blake2 blake2b blake2s blake3 ripemd fingerprint verify"),
    Entry("Set Structure...",       "", CMD_STRUCTURE_SET, "structure format template dsl vds parse fields "
        ~ "overlay pick choose apply firmware none"),
    Entry("Edit Structure Script",  "", CMD_SCRIPT,        "structure format template dsl vds parse fields "
        ~ "overlay write author"),
    Entry("Open Structure Script...", "", CMD_SCRIPT_LOAD, "structure format template dsl vds load file "
        ~ "custom firmware pick apply"),
    Entry("Show Structure Script Folder", "", CMD_SCRIPT_FOLDER, "structure format template dsl vds folder "
        ~ "directory open reveal explorer files config"),
    Entry("Jump Between Bytes and Script", "", CMD_STRUCTURE_JUMP, "structure field member declaration "
        ~ "definition show in hex view script go to source line"),
    Entry("Settings",               "", CMD_SETTINGS,      "preferences options configure defaults rc vddhxrc"),
    Entry("Keyboard Shortcuts...",  "", CMD_KEYS,          "keys chords bindings help cheat sheet"),
    Entry("About vddhx",            "", CMD_ABOUT,         "version credits license help"),
    Entry("Quit",                   "", CMD_QUIT,          "exit leave"),
];

/// MenuRow id of the recent files submenu.
public enum int MENU_RECENT = -2;

/// Menu bar row: label and command, or a separator.
public struct MenuRow
{
    string label;   /// Item text, with `...` when it asks for input first.
    /// CMD_* code run through ui_run, -1 for a separator or submenu, MENU_RECENT
    /// for the recent files submenu.
    int id = -1;
    immutable(MenuRow)[] sub;   /// Submenu rows, if any.
}

/// Menu bar menu: title, `&` before its mnemonic, then its rows.
public struct MenuDef
{
    string title;                   /// Menu title.
    immutable(MenuRow)[] rows;      /// Items in order.
}

/// Menu bar layout, for the builders. Toggles show their state through
/// ui_menu_toggle.
public immutable MenuDef[] MENUS = [
    MenuDef("&File", [
        MenuRow("New Tab", CMD_NEW_TAB),
        MenuRow("Open File...", CMD_OPEN),
        MenuRow(OPEN_DEVICE_LABEL, CMD_OPEN_DEVICE),
        MenuRow("Open Recent", MENU_RECENT),
        MenuRow(),
        MenuRow("Open Project...", CMD_PROJECT_OPEN),
        MenuRow("Save Project", CMD_PROJECT_SAVE),
        MenuRow("Save Project As...", CMD_PROJECT_SAVE_AS),
        MenuRow(),
        MenuRow("Compare With...", CMD_COMPARE),
        MenuRow("Sync Caret", CMD_DIFF_CARET),
        MenuRow("Align by Content", CMD_DIFF_ALIGN),
        MenuRow(),
        MenuRow("Save File", CMD_SAVE),
        MenuRow("Save File As...", CMD_SAVE_AS),
        MenuRow("Export Selection...", CMD_EXPORT),
        MenuRow("Refresh", CMD_REFRESH),
        MenuRow("Reload", CMD_RELOAD),
        MenuRow(),
        MenuRow("Close Tab", CMD_CLOSE_TAB),
        MenuRow("Quit", CMD_QUIT),
    ]),
    MenuDef("&Edit", [
        MenuRow("Read-Only", CMD_READONLY),
        MenuRow(),
        MenuRow("Undo", CMD_UNDO),
        MenuRow("Redo", CMD_REDO),
        MenuRow(),
        MenuRow("Cut", CMD_CUT),
        MenuRow("Cut as Text", CMD_CUT_TEXT),
        MenuRow("Copy", CMD_COPY),
        MenuRow("Copy as Text", CMD_COPY_TEXT),
        MenuRow("Paste", CMD_PASTE),
        MenuRow(),
        MenuRow("Settings", CMD_SETTINGS),
    ]),
    MenuDef("&Search", [
        MenuRow("Find...", CMD_FIND),
        MenuRow("Find Backward...", CMD_FIND_BACK),
        MenuRow("Find Next", CMD_FIND_NEXT),
        MenuRow("Find Previous", CMD_FIND_PREV),
        MenuRow("Bookmark All Matches...", CMD_MARK_ALL),
        MenuRow(),
        MenuRow("Find and Replace...", CMD_FIND_REPLACE),
        MenuRow("Replace Next", CMD_FIND_REPLACE_NEXT),
        MenuRow("Replace All...", CMD_FIND_REPLACE_ALL),
        MenuRow(),
        MenuRow("Go to Offset...", CMD_GOTO),
        MenuRow("Go to Field...", CMD_STRUCTURE),
        MenuRow(),
        MenuRow("Skip Forward", CMD_SKIP_NEXT),
        MenuRow("Skip Back", CMD_SKIP_PREV),
        MenuRow("Select Run Forward", CMD_SKIP_SEL_NEXT),
        MenuRow("Select Run Back", CMD_SKIP_SEL_PREV),
        MenuRow("Select Range...", CMD_SELECT_RANGE),
    ]),
    MenuDef("&Bookmarks", [
        MenuRow("Toggle Bookmark", CMD_MARK),
        MenuRow("Name Bookmark...", CMD_MARK_NAME),
        MenuRow("Next Bookmark", CMD_MARK_NEXT),
        MenuRow("Previous Bookmark", CMD_MARK_PREV),
        MenuRow(),
        MenuRow("List Bookmarks...", CMD_MARK_LIST),
        MenuRow("Clear Bookmarks", CMD_MARK_CLEAR),
        MenuRow(),
        MenuRow("Load Bookmarks...", CMD_MARK_LOAD),
        MenuRow("Save Bookmarks...", CMD_MARK_SAVE),
    ]),
    MenuDef("&View", [
        MenuRow("Inspect Bytes...", CMD_INSPECT),
        MenuRow("Inspector", CMD_INSPECTOR),
        MenuRow("Structure", CMD_STRUCTURE_TAB),
        MenuRow("Big Endian", CMD_ENDIAN),
        MenuRow("Flip Record Byte Order", CMD_ENDIAN_RECORD),
        MenuRow("Columns...", CMD_COLUMNS),
        MenuRow("Character Set...", CMD_CHARSET),
        MenuRow("Offset Format...", CMD_ADDRESS),
        MenuRow(),
        MenuRow("Minimap", -1, [
            MenuRow("Off", CMD_MINIMAP_OFF),
            MenuRow("Byte Classes", CMD_MINIMAP_CLASSES),
            MenuRow("Entropy", CMD_MINIMAP_ENTROPY),
        ]),
        MenuRow("Breadcrumbs", CMD_CRUMBS),
        MenuRow("Field Tooltips", CMD_FIELD_TIPS),
        MenuRow(),
        MenuRow("Zoom In", CMD_ZOOM_IN),
        MenuRow("Zoom Out", CMD_ZOOM_OUT),
        MenuRow("Reset Zoom", CMD_ZOOM_RESET),
    ]),
    MenuDef("&Tools", [
        MenuRow("Hash...", CMD_HASH),
        MenuRow("Set Structure...", CMD_STRUCTURE_SET),
        MenuRow("Edit Structure Script", CMD_SCRIPT),
        MenuRow("Open Structure Script...", CMD_SCRIPT_LOAD),
        MenuRow("Show Field in Script", CMD_STRUCTURE_JUMP),
    ]),
    MenuDef("&Help", [
        MenuRow("Keyboard Shortcuts...", CMD_KEYS),
        MenuRow(),
        MenuRow("About", CMD_ABOUT),
    ]),
];

/// Whether command `id` toggles a setting, `on` its state.
public bool ui_menu_toggle(int id, out bool on)
{
    switch (id)
    {
    case CMD_READONLY:  on = focusedDoc.restricted;                 return true;
    case CMD_ENDIAN:    on = (ui_on_hex() ? ui_inspect_endian(&focusedView()) : focusedDoc.endian) == Endian.bigEndian;
        return true;
    case CMD_MINIMAP:   on = prefs.minimap != Minimap.off;          return true;
    case CMD_MINIMAP_OFF: on = prefs.minimap == Minimap.off;        return true;
    case CMD_MINIMAP_CLASSES: on = prefs.minimap == Minimap.on;     return true;
    case CMD_MINIMAP_ENTROPY: on = prefs.minimap == Minimap.entropy; return true;
    case CMD_INSPECTOR: on = ui_side_of(&focusedDoc(), ViewKind.inspector) !is null; return true;
    case CMD_STRUCTURE_TAB: on = ui_side_of(&focusedDoc(), ViewKind.fields) !is null; return true;
    case CMD_CRUMBS:    on = prefs.crumbs;                          return true;
    case CMD_FIELD_TIPS: on = prefs.fieldTips;                      return true;
    case CMD_DIFF_CARET: on = prefs.diffCaret;                      return true;
    case CMD_DIFF_ALIGN: on = ui_diff_aligned();                     return true;
    default:            return false;
    }
}

/// '?' sheet head: omnibar prefixes, from the omnibar's enums so they can't
/// drift.
immutable Entry[] PREFIXES = [
    Entry("Omnibar: go to an open view",     "(no prefix)"),
    Entry("Omnibar: run a command",          "" ~ OMNI_COMMAND),
    Entry("Omnibar: go to an offset",        "" ~ OMNI_ADDRESS),
    Entry("Omnibar: find a pattern",         "" ~ OMNI_FIND),
    Entry("Omnibar: inspect bytes at caret", "" ~ OMNI_INSPECT),
    Entry("Omnibar: write a value at caret", OMNI_INSPECT ~ "u32 1234"),
    Entry("Omnibar: list bookmarks",         "" ~ OMNI_BOOKMARK),
    Entry("Omnibar: go to a field",          "" ~ OMNI_STRUCTURE),
    Entry("Omnibar: this sheet",             "" ~ OMNI_HELP),
    Entry("Omnibar: fill in the row's word", "Tab"),
];

/// '?' sheet: keys that aren't bindings, listed after the bound commands.
/// Display only.
immutable Entry[] SHORTCUTS = [
    Entry("Take a row / bring it here",     "Enter / Shift+Enter"),
    Entry("Close the omnibar",              "Esc"),
    Entry("Find the other way, in the box", "Shift+Enter"),
    Entry("Go to pane 1, 2, 3...",          "Ctrl+1 .. Ctrl+9"),
    Entry("Go to tab 1, 2, 3...",           "Alt+1 .. Alt+9"),
    Entry("Overwrite or insert",            "Insert"),
    Entry("Delete a byte, back / forward",  "Backspace / Delete"),
    Entry("Type a byte",                    "0-9 a-f"),
];

/// Run bound command `id`. Omnibar keys toggle the box, and none of these take
/// the focus from it.
public void ui_run(int id)
{
    switch (id)
    {
    case CMD_GOTO:       ui_omni_toggle(OMNI_ADDRESS); return;
    case CMD_FIND:       ui_omni_toggle(OMNI_FIND);    return;
    case CMD_FIND_BACK:
        if (ui_bytes_focus()) // the box opens on the bytes, see ui_bytes_sync
            ui_find_back_toggle();
        return;
    case CMD_INSPECT:    ui_omni_toggle(OMNI_INSPECT); return;
    case CMD_ZOOM_IN:    ui_zoom(1);                   return;
    case CMD_ZOOM_OUT:   ui_zoom(-1);                  return;
    case CMD_ZOOM_RESET: ui_zoom(0);                   return;
    default:             ui_omni_run(id);
    }
}

/// Model work between frames: job results, dialog answers, elevation. At the
/// start of every frame, before drawing.
public void ui_pump()
{
    worker_pump();

    // File chosen in the Open dialog.
    if (atomicLoad(pendingReady))
    {
        atomicStore(pendingReady, false);
        string picked = pendingPath.ptr.fromStringz.idup;
        Pick pick = pendingPick;
        pendingPick = Pick.open;
        final switch (pick)
        {
        case Pick.open:      cast(void) ui_open(picked); break;
        case Pick.compare:   ui_compare_with(picked); break;
        case Pick.marksLoad: ui_marks_load(picked); break;
        case Pick.marksSave: ui_marks_save(picked); break;
        case Pick.projectOpen: ui_project_open(picked); break;
        case Pick.projectSave: ui_project_write(picked); break;
        case Pick.replaceFile: ui_file_write(picked, false); break;
        case Pick.insertFile:  ui_file_write(picked, true); break;
        case Pick.exportRange: ui_export(picked); break;
        case Pick.font:      prefs.font = picked;     ui_fonts(true); break;
        case Pick.monofont:  prefs.monofont = picked; ui_fonts(true); break;
        case Pick.scriptOpen: ui_script_load(picked); break;
        }
    }

    Elevated answer;
    if (elevate_poll(answer))
        ui_elevated(answer);

    // Save As destination.
    if (atomicLoad(pendingSaveReady))
    {
        atomicStore(pendingSaveReady, false);
        ui_save_pending(pendingSavePath.ptr.fromStringz.idup);
    }
}

/// Whether command `id` acts on the bytes, so off a script or hashes tab it
/// runs on a hex view of the same file (see ui_bytes_focus). Caret commands
/// are left out: their move waits for the focused grid.
bool ui_byte_command(int id)
{
    switch (id)
    {
    case CMD_READONLY, CMD_COMPARE, CMD_DIFF_NEXT, CMD_DIFF_PREV, CMD_EXPORT,
        CMD_ENDIAN, CMD_ENDIAN_RECORD, CMD_FIND_NEXT, CMD_FIND_PREV, CMD_FIND_REPLACE_NEXT,
        CMD_SKIP_NEXT, CMD_SKIP_PREV, CMD_SKIP_SEL_NEXT, CMD_SKIP_SEL_PREV,
        CMD_MARK, CMD_MARK_NEXT, CMD_MARK_PREV, CMD_MARK_CLEAR, CMD_MARK_LOAD, CMD_MARK_SAVE,
        CMD_REPLACE_FILE, CMD_INSERT_FILE, CMD_GOTO, CMD_FIND, CMD_FIND_BACK, CMD_MARK_ALL,
        CMD_FIND_REPLACE, CMD_FIND_REPLACE_ALL, CMD_INSPECT, CMD_MARK_LIST, CMD_STRUCTURE,
        CMD_MARK_NAME, CMD_COLUMNS, CMD_CHARSET, CMD_ADDRESS, CMD_HASH, CMD_STRUCTURE_SET,
        CMD_REPLACE, CMD_INSERT, CMD_REPLACE_RANGE, CMD_INSERT_RANGE, CMD_SELECT_RANGE:
        return true;
    default:
        return false;
    }
}

/// Run a '>' command or key binding. Off a script or hashes tab, byte
/// commands run on a hex view of the same file.
public void ui_omni_run(int id)
{
    if (ui_byte_command(id) == false)
    {
        runCommand(id);
        return;
    }
    if (ui_bytes_focus() == false)
        return;
    runCommand(id);
    // A byte mode it opened keeps the bytes focused until it closes.
    if (byteFrom && ui_omni_bytes() == false)
        ui_bytes_return();
}

/// Run command `id`. All are menu entry points, so they can't diverge.
void runCommand(int id)
{
    switch (id) {
    case CMD_NEW_TAB:   ui_new_tab();          break;
    case CMD_OPEN:      ui_open_dialog();      break;
    case CMD_RECENT_CLEAR: ui_recent_clear(); break;
    case CMD_PROJECT_OPEN:    ui_project_open_dialog();    break;
    case CMD_PROJECT_SAVE:    ui_project_save();           break;
    case CMD_PROJECT_SAVE_AS: ui_project_save_as();        break;
    case CMD_READONLY:  ui_toggle_readonly();  break;
    case CMD_REFRESH:   ui_refresh();          break;
    case CMD_RELOAD:    ui_reload();           break;
    case CMD_COMPARE:   ui_compare_dialog();   break;
    case CMD_COMPARE_STOP: ui_compare_stop();  break;
    case CMD_DIFF_NEXT: ui_diff_step(false);   break;
    case CMD_DIFF_PREV: ui_diff_step(true);    break;
    case CMD_DIFF_CARET: ui_toggle_diff_caret(); break;
    case CMD_DIFF_ALIGN: ui_toggle_diff_align(); break;
    case CMD_SAVE:      cast(void)ui_save();             break;
    case CMD_SAVE_AS:   ui_save_as();          break;
    case CMD_EXPORT:    ui_export_dialog();    break;
    case CMD_CLOSE_TAB: ui_close_current_tab(); break;
    case CMD_CLOSE_OTHERS: ui_close_other_tabs(); break;
    case CMD_UNDO:      ui_undo(false);        break;
    case CMD_REDO:      ui_undo(true);         break;
    case CMD_CUT:       ui_cut();              break;
    case CMD_CUT_TEXT:  ui_cut_text();         break;
    case CMD_COPY:      cast(void)ui_copy();             break;
    case CMD_COPY_TEXT: cast(void)ui_copy_text();        break;
    case CMD_PASTE:     ui_paste();            break;
    case CMD_ZOOM_IN:   ui_zoom(1);            break;
    case CMD_ZOOM_OUT:  ui_zoom(-1);           break;
    case CMD_ZOOM_RESET: ui_zoom(0);           break;
    case CMD_MINIMAP:   ui_toggle_minimap();   break;
    case CMD_MINIMAP_OFF: ui_minimap(Minimap.off); break;
    case CMD_MINIMAP_CLASSES: ui_minimap(Minimap.on); break;
    case CMD_MINIMAP_ENTROPY: ui_minimap(Minimap.entropy); break;
    case CMD_CRUMBS:    ui_toggle_crumbs();    break;
    case CMD_FIELD_TIPS: ui_toggle_field_tips(); break;
    case CMD_ENDIAN:    ui_endian_toggle();    break;
    case CMD_ENDIAN_RECORD: ui_endian_toggle(true); break;
    case CMD_FIND_NEXT: ui_find_repeat(false); break;
    case CMD_FIND_PREV: ui_find_repeat(true);  break;
    case CMD_FIND_REPLACE_NEXT: ui_replace_repeat(); break;
    case CMD_SKIP_NEXT: ui_skip_element(false); break;
    case CMD_SKIP_PREV: ui_skip_element(true);  break;
    case CMD_SKIP_SEL_NEXT: ui_skip_element(false, true); break;
    case CMD_SKIP_SEL_PREV: ui_skip_element(true, true);  break;
    case CMD_MARK:      ui_mark_toggle();      break;
    case CMD_MARK_NEXT: ui_mark_step(1);       break;
    case CMD_MARK_PREV: ui_mark_step(-1);      break;
    case CMD_SPLIT:      ui_split();           break;
    case CMD_SPLIT_DOWN: ui_split_down();      break;
    case CMD_CLOSE_PANE: ui_close_pane();      break;
    case CMD_PANE_NEXT:  ui_cycle_pane(1);     break;
    case CMD_PANE_PREV:  ui_cycle_pane(-1);    break;
    case CMD_TAB_NEXT:   ui_cycle_tab(1);      break;
    case CMD_TAB_PREV:   ui_cycle_tab(-1);     break;
    case CMD_TAB_LEFT:   shell_shift_tab(-1);  break;
    case CMD_TAB_RIGHT:  shell_shift_tab(1);   break;
    case CMD_MARK_CLEAR: ui_mark_clear();      break;
    case CMD_MARK_LOAD:  ui_marks_load_dialog(); break;
    case CMD_MARK_SAVE:  ui_marks_save_dialog(); break;
    case CMD_REPLACE_FILE: ui_file_write_dialog(false); break;
    case CMD_INSERT_FILE:  ui_file_write_dialog(true);  break;
    // Reopens the box in another mode next frame. Don't give the panel focus.
    case CMD_GOTO:      ui_omni_open(OMNI_ADDRESS);  return;
    case CMD_FIND:      ui_omni_open(OMNI_FIND);     return;
    case CMD_FIND_BACK: ui_find_back_prompt();       return;
    case CMD_MARK_ALL:  ui_mark_all_prompt();        return;
    case CMD_FIND_REPLACE:     ui_replace_prompt(false); return;
    case CMD_FIND_REPLACE_ALL: ui_replace_prompt(true);  return;
    case CMD_INSPECT:   ui_omni_open(OMNI_INSPECT);  return;
    case CMD_MARK_LIST: ui_omni_open(OMNI_BOOKMARK); return;
    case CMD_STRUCTURE: ui_omni_open(OMNI_STRUCTURE); return;
    case CMD_MARK_NAME: ui_mark_name();              return;
    case CMD_COLUMNS:   ui_columns_prompt();         return;
    case CMD_CHARSET:   ui_charset_prompt();         return;
    case CMD_ADDRESS:   ui_address_prompt();         return;
    case CMD_HASH:      ui_hash_prompt();            return;
    case CMD_STRUCTURE_SET: ui_structure_prompt();   return;
    case CMD_SCRIPT_FOLDER: ui_script_folder();      return;
    case CMD_SCRIPT_LOAD:   ui_script_load_dialog(); return;
    case CMD_STRUCTURE_JUMP: ui_structure_jump();    return;
    case CMD_OPEN_DEVICE: ui_open_device_prompt();   return;
    case CMD_REPLACE:       ui_write_prompt(false, false); return;
    case CMD_INSERT:        ui_write_prompt(true, false);  return;
    case CMD_REPLACE_RANGE: ui_write_prompt(false, true);  return;
    case CMD_INSERT_RANGE:  ui_write_prompt(true, true);   return;
    case CMD_SELECT_RANGE:  ui_select_prompt();            return;
    case CMD_KEYS:      ui_omni_open(OMNI_HELP);     return;
    case CMD_OMNIBAR:   ui_omni_toggle();            return;
    case CMD_MENU:      ui_omni_toggle(OMNI_COMMAND); return;
    case CMD_TAB_MOVE:
        shell_move_tab();
        return; // the dock keeps the focus until the move ends
    case CMD_LEFT: .. case CMD_SELECT_PAGE_DOWN:
        ui_caret(id);
        return;
    case CMD_SETTINGS:  ui_settings_open();    break;
    case CMD_SCRIPT:    cast(void) ui_script_open(&focusedDoc()); break;
    case CMD_INSPECTOR: ui_side_toggle(ViewKind.inspector); return; // the keyboard stays put
    case CMD_STRUCTURE_TAB: ui_side_toggle(ViewKind.fields); return; // ditto
    case CMD_ABOUT:
        host_about();
        return; // the dialog keeps the focus
    case CMD_QUIT:
        host_quit();
        return;
    default:
        return;
    }
    focusedView.hex.takeFocus = true; // back to the bytes
}
