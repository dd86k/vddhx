/// Script tab: edits a structure script and shows it on its document as you
/// type. Saves to the user structure folder.
module ui.script;

import core.time : Duration, MonoTime, seconds;
import std.algorithm.comparison : max, min;
import std.algorithm.searching : all, any, canFind;
import std.array : replace;
import std.ascii : isAlphaNum;
import std.file : exists, mkdirRecurse, readText, timeLastModified, write;
import std.format : format;
import std.functional : toDelegate;
import std.path : baseName, buildPath, dirName;
import std.string : indexOf;
import std.utf : count;

import dentrite.command : Command, command;
import dentrite.containers : CrossAlign, column, expanded, panel, row;
import dentrite.node : KeyEvent, Mod, Node;
import dentrite.signals : Signal, effect;
import dentrite.textdoc : Severity, TextMark, TextRange, TextSelection;
import dentrite.widgets.label : label;
import dentrite.widgets.link : Link, link;
import dentrite.widgets.menu : contextMenu, MenuBar, MenuItem, menu, menuBar, menuItem, menuSeparator;
import dentrite.widgets.textarea : TextArea, TextDocument, TextEdit, TextPos, textArea;

import dsl.ast : Script, Stmt;
import dsl.lexer : ScriptError;
import dsl.load : dsl_choices, dsl_dir, dsl_example, dsl_new_path, dsl_pick_of, dsl_picked, DSL_EXT, DSL_PICK_NONE;
import dsl.parser : dsl_compile;
import dsl.run : Detection, dsl_probe, ScriptStructure;
import bindings : bind_keys;
import ddlogger;
import omnibar : omni_prompt, omni_select;
import picks : pick_forget, pick_of, pick_set;
import structure;
import watch : FileWatch;
import ui;
import ui.complete : complete_roles;
import ui.highlight : script_highlight;
import ui.host : host_ask, host_open_url, host_watch_dispatch, host_watcher, PickFilter;
import ui.shell : shell_dirty;

/// Bring `d`'s script tab to front, opened beside the focused pane if none.
/// Starts from the script `d` was parsed with, else the example for its
/// format, else a stub. Null on the settings tab.
public View* ui_script_open(Document* d)
{
    foreach (Pane* p; panes)
    {
        foreach (size_t i, View* v; p.views)
        {
            if (v.doc is d && v.kind == ViewKind.script)
            {
                ui_select_tab_in(p, i);
                return v;
            }
        }
    }
    if (focusedView.kind == ViewKind.settings || d.editor is null)
        return null;
    string path;
    string text = script_source(d, path);
    return script_tab_new(d, path, text);
}

/// Open a script tab on `d` over `text`, from file `path` or null, beside the
/// focused pane.
View* script_tab_new(Document* d, string path, string text)
{
    View* v = newView(d);
    v.kind = ViewKind.script;
    ScriptEdit e = new ScriptEdit;
    e.view = v;
    e.path = path;
    e.saved = e.path ? text : null;
    e.base = text;
    e.text = new TextDocument(text);
    e.untitled = e.path is null && text.indexOf(`"` ~ SCRIPT_UNTITLED ~ `"`) == STUB_NAME - 1;
    e.text.highlighter = toDelegate(&script_highlight);
    e.text.subscribe((ref const TextEdit _) { script_apply(v, e); });
    edits[v] = e;
    script_apply(v, e);

    // Beside the bytes, so the overlay shows while typing.
    if (panes.length == 1)
    {
        ui_split_pane(v);
        return v;
    }
    ptrdiff_t at = ui_pane_index(focused);
    Pane* p = panes[(at + 1) % panes.length];
    p.views ~= v;
    ui_select_tab_in(p, p.views.length - 1);
    return v;
}

/// Script tab of `v` over the shell's `stamp`. `focus` gets the editor.
package Node script_page(View* v, Signal!uint stamp, out Node focus)
{
    ScriptEdit e = edits[v];
    TextArea area = textArea(e.text, tabSpaces: 4, lineNumbers: true, variant: "code",
        accessName: "Structure script");
    e.area = area;
    focus = area;
    if (e.untitled) // the name to type first
    {
        area.select(TextPos(0, STUB_NAME), TextPos(0, STUB_NAME + SCRIPT_UNTITLED.length));
        e.untitled = false;
    }
    if (e.jumping)
        script_jump(e);

    /// Where Save puts the script.
    string where()
    {
        stamp.get;
        if (e.path)
            return script_home(e.path);
        string dir = dsl_dir();
        return dir ? "New script, Save puts it in " ~ script_home(dir) : "New script, no folder to save it in";
    }

    /// Place of the problem as "line:col", or null if it has none.
    string place()
    {
        stamp.get;
        uint line, col;
        if (script_problem(e, line, col) is null || line == 0)
            return null;
        return format("%u:%u", line, col);
    }

    /// Problem message, after a space when it has a place to follow, or null.
    string problem()
    {
        stamp.get;
        uint line, col;
        string msg = script_problem(e, line, col);
        if (msg is null || line == 0)
            return msg;
        return msg[place().length + 1 .. $];
    }

    /// Detect caveat of the shown structure, or null when none or while there is a problem.
    string note()
    {
        stamp.get;
        uint line, col;
        if (script_problem(e, line, col) !is null || e.live is null)
            return null;
        if (e.live.source().detects() == false)
            return "No detect";
        if (e.detection.matches == false)
            return e.detection.line ? format("Detect doesn't match, line %u", e.detection.line) :
                "Detect doesn't match";
        return null;
    }

    /// Caret line and column, 1-based, column in characters.
    string caret()
    {
        TextPos at = area.selection.caret;
        stamp.get;
        string l = at.line < e.text.lineCount ? e.text.line(at.line) : null;
        size_t col = count(l[0 .. min(at.col, l.length)]);
        return format("Ln %u, Col %u", at.line + 1, col + 1);
    }

    /// Whether the problem has a place to go to.
    bool located()
    {
        return place() !is null;
    }

    /// Put the caret on the problem.
    void show()
    {
        uint line, col;
        if (script_problem(e, line, col) is null || line == 0)
            return;
        TextPos at = TextPos(line - 1, col ? col - 1 : 0);
        e.area.select(at, at);
        script_focus(v);
    }

    /// Whether text is selected.
    bool selected()
    {
        TextSelection s = area.selection;
        return s.anchor != s.caret;
    }

    /// Whether the text differs from the file it was loaded from.
    bool revertable()
    {
        stamp.get;
        return e.path !is null && e.text.text() != e.saved;
    }

    /// Put back the text of the script file, as one undo step.
    void revert()
    {
        e.text.replace(TextRange(TextPos(0, 0), e.text.end), e.saved);
        script_focus(v);
    }

    /// Press Ctrl and `k` in the editor, for its clipboard keys.
    void delegate() press(uint k)
    {
        // NOTE: TextArea has no public cut, copy, paste or select all.
        return () {
            KeyEvent ev = KeyEvent(k, Mod.ctrl);
            cast(void) area.onKey(ev);
            script_focus(v);
        };
    }

    // No mnemonics or fired keys: MenuBar hears keys window-wide, and the
    // window menu bar and the editor already own them. Labels only.
    MenuItem save = menuItem(command("Save", () { cast(void) ui_script_save(v); shell_dirty(); },
        keysLabel: bind_keys(CMD_SAVE)));
    // In the Script menu and the context menu.
    Command jump = command("Show in Hex View", () { ui_structure_jump(); },
        keysLabel: bind_keys(CMD_STRUCTURE_JUMP));
    MenuItem jumpBar = menuItem(jump);
    MenuItem jumpContext = menuItem(jump);
    effect(() {
        save.setTooltip(where());
        string k = bind_keys(CMD_SAVE);
        if (k != save.command.keysLabel)
        {
            save.command.keysLabel = k;
            save.markNeedsLayout();
        }
        k = bind_keys(CMD_STRUCTURE_JUMP);
        if (k != jump.keysLabel)
        {
            jump.keysLabel = k;
            jumpBar.markNeedsLayout();
            jumpContext.markNeedsLayout();
        }
    });
    MenuBar bar = menuBar(
        menu("Script")(
            save,
            menuItem(command("Open...", () { ui_script_load_dialog(); })),
            menuItem(command("Revert to Saved", &revert, enabled: &revertable)),
            menuItem(command("Show Script Folder", () { ui_script_folder(); script_focus(v); })),
            menuSeparator(),
            menuItem(command("Go to Problem", &show, enabled: &located))),
        menu("Edit")(
            menuItem(command("Undo", () { area.undo(); script_focus(v); },
                enabled: () { stamp.get; return e.text.canUndo; }, keysLabel: "Ctrl+Z")),
            menuItem(command("Redo", () { area.redo(); script_focus(v); },
                enabled: () { stamp.get; return e.text.canRedo; }, keysLabel: "Ctrl+Shift+Z")),
            menuSeparator(),
            menuItem(command("Cut", press('x'), enabled: &selected, keysLabel: "Ctrl+X")),
            menuItem(command("Copy", press('c'), enabled: &selected, keysLabel: "Ctrl+C")),
            menuItem(command("Paste", press('v'), keysLabel: "Ctrl+V")),
            menuSeparator(),
            menuItem(command("Select All", press('a'), keysLabel: "Ctrl+A"))));

    Link at = link(null, onActivate: &show, tooltip: "Put the caret on the problem");
    effect(() { at.setText(place()); });

    return column(cross: CrossAlign.stretch)(
        bar,
        expanded(contextMenu(
            jumpContext,
            menuSeparator(),
            menuItem(command("Cut", press('x'), enabled: &selected, keysLabel: "Ctrl+X")),
            menuItem(command("Copy", press('c'), enabled: &selected, keysLabel: "Ctrl+C")),
            menuItem(command("Paste", press('v'), keysLabel: "Ctrl+V")),
            menuSeparator(),
            menuItem(command("Select All", press('a'), keysLabel: "Ctrl+A")))(
            complete_roles(area, e.text))),
        panel("status")(row()(
            at,
            label(&problem, "error"),
            expanded(label(&note, "muted")),
            label(&caret))));
}

/// Give the script editor of `v` the keyboard back after a menu or link.
void script_focus(View* v)
{
    v.hex.takeFocus = true; // see shell_page_focus
    shell_dirty();
}

/// Jump between bytes and script: from a hex view to the declaration of the
/// field under the caret, from a script tab to the next bytes the field on the
/// caret line made.
public void ui_structure_jump()
{
    View* v = focused.views[focused.current];
    if (v.kind == ViewKind.script)
        script_show_bytes(v);
    else if (v.kind == ViewKind.hex && v.doc.editor)
        script_show_declaration(v);
}

/// Put the script tab caret on the declaration of the field under the caret
/// of hex view `hv`, opening the tab if needed.
void script_show_declaration(View* hv)
{
    Document* d = hv.doc;
    ScriptStructure s = cast(ScriptStructure) structure_impl(d.structure);
    if (s is null)
    {
        string name = structure_name(d.structure);
        if (name.length)
            ui_status("%s is built in, it has no script", name);
        else
            ui_status("no structure on this file");
        return;
    }

    long at = cast(long) hv.hex.cursor;
    StructureSpan span;
    bool found;
    for (int up; found == false && structure_ancestor(d.structure, at, up, span); ++up)
        found = span.origin >= 0;
    if (found == false)
    {
        ui_status("no field here");
        return;
    }
    Stmt st = s.source().fields[span.origin];
    if (st.file != s.source().file)
    {
        ui_status("%s is declared in %s, line %u", st.name, st.file, st.line);
        return;
    }

    View* open = script_tab_of(d);
    if (open && (edits[open].live !is s || edits[open].text.text() != edits[open].applied))
    {
        ui_status("the script tab has other edits, the file shows %s", s.name());
        return;
    }
    View* v = ui_script_open(d);
    if (v is null)
        return;
    ScriptEdit e = edits[v];
    e.jump = script_name_range(e, st);
    e.jumping = true;
    if (e.area)
        script_jump(e);
    script_focus(v);
}

/// Select in the hex view the next bytes made by the field declared on the
/// caret line of script tab `v`, back to the first after the last.
void script_show_bytes(View* v)
{
    ScriptEdit e = edits[v];
    Document* d = v.doc;
    if (e.error)
    {
        ui_status("fix the script's problem first");
        return;
    }
    if (e.live is null || structure_impl(d.structure) !is e.live)
    {
        ui_status("the file shows %s, not this script", structure_name(d.structure));
        return;
    }
    Script s = e.live.source();
    TextPos caret = e.area.selection.caret;
    Stmt st;
    foreach (Stmt f; s.fields)
    {
        if (f.file != s.file || f.line != caret.line + 1)
            continue;
        if (st is null || f.col <= caret.col + 1)
            st = f;
    }
    if (st is null)
    {
        ui_status("no field declared on line %u", caret.line + 1);
        return;
    }
    View* hv = ui_hex_of(d, true);
    if (hv is null)
    {
        ui_status("no hex view of this file");
        return;
    }

    // Past the selection when it is one already, so repeats step through them.
    long lo = cast(long) min(hv.hex.cursor, hv.hex.anchor);
    long hi = cast(long) max(hv.hex.cursor, hv.hex.anchor);
    StructureSpan span;
    bool whole;
    bool found = structure_find_origin(d.structure, st.id, lo, span, whole);
    if (found && span.at == lo && span.at + span.length - 1 == hi)
        found = structure_find_origin(d.structure, st.id, hi + 1, span, whole);
    if (found == false && whole == false)
    {
        ui_status("%s: none in the next %s fields", st.name, STRUCTURE_FIND_PARSE);
        return;
    }
    if (found == false)
    {
        found = structure_find_origin(d.structure, st.id, 0, span, whole);
        if (found == false)
        {
            ui_status("%s isn't in this file", st.name);
            return;
        }
        if (span.at <= lo)
            ui_status("%s: back to the first", st.name);
    }
    ui_select_range(*hv, cast(size_t) span.at, cast(size_t) span.length);
    redrawWanted = true;
    script_focus(v);
}

/// Script tab of `d`, or null.
View* script_tab_of(const(Document)* d)
{
    foreach (Pane* p; panes)
        foreach (View* v; p.views)
            if (v.doc is d && v.kind == ViewKind.script)
                return v;
    return null;
}

/// Name of field `st` in the editor of `e`, or its place if not found there.
TextRange script_name_range(ScriptEdit e, Stmt st)
{
    TextPos at = TextPos(st.line ? st.line - 1 : 0, st.col ? st.col - 1 : 0);
    if (at.line >= e.text.lineCount)
        return TextRange(at, at);
    string l = e.text.line(at.line);
    for (ptrdiff_t i = min(at.col, l.length); (i = l.indexOf(st.name, i)) >= 0; i += st.name.length)
    {
        size_t end = i + st.name.length;
        bool before = i == 0 || (isAlphaNum(l[i - 1]) == false && l[i - 1] != '_');
        bool after = end == l.length || (isAlphaNum(l[end]) == false && l[end] != '_');
        if (before && after)
            return TextRange(TextPos(at.line, i), TextPos(at.line, end));
    }
    return TextRange(at, at);
}

/// Select the pending jump of `e` in its editor.
void script_jump(ScriptEdit e)
{
    e.area.select(e.jump.start, e.jump.end);
    e.jumping = false;
}

/// Show the structure folder in the file manager, creating it if missing.
public void ui_script_folder()
{
    string dir = dsl_dir();
    if (dir is null)
    {
        ui_status("no config folder for structure scripts");
        return;
    }
    try
        mkdirRecurse(dir);
    catch (Exception x)
    {
        ui_status("couldn't create %s: %s", script_home(dir), x.msg);
        return;
    }
    string url = script_folder_url(dir);
    version (Screenshots)
    {
        if (uiUrlAuto)
        {
            uiUrls ~= url;
            return;
        }
    }
    if (host_open_url(url) == false)
        ui_status("couldn't open %s", script_home(dir));
}

/// `file:` URL of the absolute path `dir`, bytes outside letters, digits and
/// `-._~/:` percent-encoded.
string script_folder_url(string dir)
{
    version (Windows)
    {
        string url = "file:///";
        dir = dir.replace(`\`, "/");
    }
    else
        string url = "file://";
    foreach (char c; dir)
    {
        if (isAlphaNum(c) || "-._~/:".indexOf(c) >= 0)
            url ~= c;
        else
            url ~= format("%%%02X", cast(ubyte) c);
    }
    return url;
}

unittest
{
    version (Posix)
        assert(script_folder_url("/home/a b/#1") == "file:///home/a%20b/%231");
    version (Windows)
        assert(script_folder_url(`C:\Users\a b`) == "file:///C:/Users/a%20b");
}

version (Screenshots)
{
    /// Set by the headless driver: record URLs in uiUrls instead of opening them.
    public __gshared bool uiUrlAuto;
    /// URLs recorded while uiUrlAuto is set.
    public __gshared string[] uiUrls;
}

/// Open dialog in the structure folder for a script to load on the focused
/// document, into its script tab if it has one.
public void ui_script_load_dialog()
{
    if (focusedView.kind != ViewKind.hex && focusedView.kind != ViewKind.script)
        return;
    if (focusedDoc.editor is null)
        return;
    scriptFor = &focusedDoc();
    pendingPick = Pick.scriptOpen;
    string dir = dsl_dir();
    ui_file_dialog(&ui_on_file_picked, false, [ PickFilter("Structure scripts", DSL_EXT[1 .. $]) ],
        dir && exists(dir) ? dir : null);
}

/// Load script file `path` on the dialog's document: into its script tab,
/// asking first about unsaved edits there, else into a new one.
void ui_script_load(string path)
{
    Document* d = scriptFor;
    scriptFor = null;
    bool open;
    foreach (Document* o; docs)
        open = open || o is d;
    if (open == false || d.editor is null)
    {
        ui_status("the document is gone");
        return;
    }
    string text;
    try
        text = readText(path);
    catch (Exception x)
    {
        ui_status("couldn't open %s: %s", baseName(path), x.msg);
        return;
    }

    foreach (View* v; ui_script_views())
    {
        if (v.doc !is d)
            continue;
        ui_script_confirm(v, "Open Structure Script", () {
            ScriptEdit e = edits.get(v, null);
            if (e is null)
                return;
            e.path = path;
            e.saved = e.base = text;
            e.text.load(text); // applies it
            if (e.area)
                e.area.select(TextPos(0, 0), TextPos(0, 0));
            script_loaded(v, e);
        });
        return;
    }
    View* v = script_tab_new(d, path, text);
    script_loaded(v, edits[v]);
}

/// Remember the script loaded in `v` for its file once it shows there.
void script_loaded(View* v, ScriptEdit e)
{
    cast(void) ui_script_open(v.doc); // to front
    if (e.live is null || e.error !is null)
    {
        ui_status("opened %s, it has a problem", baseName(e.path));
        return;
    }
    pick_set(v.doc.path, e.path);
    ui_status("structure %s from %s", e.live.name(), baseName(e.path));
}

/// Save the script of `v`, to a new file in the structure folder the first
/// time. False if it failed.
public bool ui_script_save(View* v)
{
    ScriptEdit e = edits.get(v, null);
    if (e is null)
        return false;
    string text = e.text.text();
    string path = e.path;
    try
    {
        if (path is null)
        {
            string dir = dsl_dir();
            if (dir is null)
            {
                ui_status("no config folder to save the script in");
                return false;
            }
            mkdirRecurse(dir);
            path = dsl_new_path(dir, e.live ? e.live.name() : "structure");
        }
        write(path, text);
    }
    catch (Exception x)
    {
        logWarning("structure script %s: %s", path, x.msg);
        ui_status("couldn't save %s: %s", baseName(path), x.msg);
        return false;
    }
    e.path = path;
    e.saved = e.base = text;
    if (e.live !is null && e.error is null)
    {
        e.live.source().path = path;
        pick_set(v.doc.path, path);
    }
    logInfo("saved structure script %s", path);
    ui_status("saved %s", baseName(path));
    return true;
}

/// Whether the script of `v` has edits a close would lose.
public bool ui_script_unsaved(const(View)* v)
{
    ScriptEdit e = edits.get(v, null);
    return e !is null && e.text.text() != e.base;
}

/// Let the script of `v` close without asking, its edits dropped.
void ui_script_discard(const(View)* v)
{
    if (ScriptEdit e = edits.get(v, null))
        e.base = e.text.text();
}

/// Path of the script `v` saves to, or null before its first save.
public string ui_script_path(const(View)* v)
{
    ScriptEdit e = edits.get(v, null);
    return e ? e.path : null;
}

/// Name of the structure the script of `v` shows, else its file name, else SCRIPT_UNTITLED.
public string ui_script_name(const(View)* v)
{
    ScriptEdit e = edits.get(v, null);
    if (e is null)
        return SCRIPT_UNTITLED;
    if (e.live)
        return e.live.name();
    return e.path ? baseName(e.path) : SCRIPT_UNTITLED;
}

/// Script tabs in pane order.
View*[] ui_script_views()
{
    View*[] all;
    foreach (Pane* p; panes)
        foreach (View* v; p.views)
            if (v.kind == ViewKind.script)
                all ~= v;
    return all;
}

/// Resolve unsaved edits in the script of `v`, then run `proceed`. No edits:
/// at once. Otherwise bring it to front and ask Save / Don't Save / Cancel
/// titled `title`, as ui_confirm_discard does for documents.
void ui_script_confirm(View* v, string title, void delegate() proceed)
{
    if (ui_script_unsaved(v) == false)
    {
        proceed();
        return;
    }
    if (asking)
        return;

    if (Pane* p = ui_view_pane(v))
    {
        foreach (size_t i, View* q; p.views)
            if (q is v)
                ui_select_tab_in(p, i);
    }

    version (Screenshots)
    {
        if (uiConfirmAuto != ConfirmAuto.ask)
        {
            if (uiConfirmAuto == ConfirmAuto.discard)
                proceed();
            return;
        }
    }

    static immutable string[3] buttons = [ "Save", "Don't Save", "Cancel" ];
    string message = format("The script for %s has unsaved changes.", v.doc.title);
    asking = true;
    host_ask(title, message, buttons, btnSave, btnCancel, btnDontSave, (int clicked) {
        asking = false;
        switch (clicked)
        {
        case btnSave:
            if (ui_script_save(v))
                proceed();
            break;
        case btnDontSave:
            proceed();
            break;
        default: // Cancel, or closed
            break;
        }
        redrawWanted = true;
    });
}

/// Put back the structure of `v`'s document from the saved scripts when the
/// script tab closes and what it showed was never saved.
void ui_script_closing(View* v)
{
    ScriptEdit e = edits.get(v, null);
    Document* d = v.doc;
    if (e is null || e.applied is null || e.applied == e.saved ||
        structure_impl(d.structure) !is e.live)
        return;
    d.structure = StructureCache.init;
    d.structureLen = 0;
    detectStructure(d);
    redrawWanted = true;
}

/// Watch the script files in use, and tell whether a tab has a fault the page
/// doesn't show yet. Faults happen while the hex panel parses, after the page
/// was drawn.
package bool script_poll()
{
    script_watch_sync();
    bool changed;
    foreach (ScriptEdit e; edits)
    {
        uint line, col;
        string f = e.live ? e.live.fault(line, col) : null;
        if (f !is e.faultSeen)
        {
            e.faultSeen = f;
            script_mark(e);
            changed = true;
        }
    }
    return changed;
}

/// Forget script view `v`, closed.
package void script_drop(const(View)* v)
{
    if (ScriptEdit* e = v in edits)
        e.area = null;
    edits.remove(v);
}

private:

/// Script tab state.
final class ScriptEdit
{
    View* view;             /// tab it belongs to
    TextDocument text;      /// edited script
    TextArea area;          /// editor showing it, null until built
    string path;            /// file it saves to, null until first saved
    string saved;           /// text in that file, null if none
    string base;            /// text a close would not ask about
    string applied;         /// text of the structure bound to the document, null if none
    ScriptStructure live;   /// structure bound by the last apply
    Detection detection;    /// whether it's for the document
    string error;           /// compile error, null if it compiled
    uint errorLine, errorCol; /// where it points, 1-based, 0 if nowhere
    string faultSeen;       /// fault message the page last showed
    string[] imports;       /// files the last compile imported, full paths
    string appliedStamp;    /// their times when the bound structure compiled
    bool untitled;          /// stub named SCRIPT_UNTITLED, its name not selected yet
    TextRange jump;         /// selection to make once the editor is built
    bool jumping;           /// ditto, waiting
}

/// Script tab state by view.
__gshared ScriptEdit[const(View)*] edits;

/// Watches on script files in use, by full path, see script_watch_sync.
__gshared FileWatch[string] watching;

/// Script files in use, kept between syncs to spare allocations.
__gshared string[] inUse;

/// Watch the script files in use: those script tabs save to, those bound
/// structures came from, and their imports. Stop watching the rest.
void script_watch_sync()
{
    /// Add `path` to inUse once.
    void use(string path)
    {
        if (path.length && inUse.canFind(path) == false)
            inUse ~= path;
    }

    inUse.length = 0;
    inUse.assumeSafeAppend();
    foreach (ScriptEdit e; edits)
    {
        use(e.path);
        foreach (string f; e.imports)
            use(f);
    }
    foreach (Document* d; docs)
        if (ScriptStructure s = cast(ScriptStructure) structure_impl(d.structure))
        {
            use(s.source().path);
            foreach (string f; s.source().files)
                use(f);
        }

    if (watching.length == inUse.length && inUse.all!(p => (p in watching) !is null))
        return;
    foreach (string path; watching.keys)
        if (inUse.canFind(path) == false)
        {
            host_watcher().remove(watching[path]);
            watching.remove(path);
        }
    foreach (string path; inUse)
        if ((path in watching) is null)
            watching[path] = host_watcher().add(path, script_on_change(path));
}

/// Call that applies `path` again once it changed.
void delegate(string) script_on_change(string path)
{
    return (string _) { script_changed(path); };
}

/// Apply script file `path` again, changed on disk, where it shows: script
/// tabs saving to it or importing it, documents whose structure came from it.
void script_changed(string path)
{
    foreach (ScriptEdit e; edits)
    {
        if (e.path == path)
            script_reload(e);
        else if (e.imports.canFind(path))
            script_apply(e.view, e);
    }
    foreach (Document* d; docs)
    {
        ScriptStructure s = cast(ScriptStructure) structure_impl(d.structure);
        if (s is null || d.editor is null || edits.byValue.any!(e => e.live is s))
            continue; // that tab applies its own text
        Script from = s.source();
        if (from.path is null || (from.path != path && from.files.canFind(path) == false))
            continue;
        try
        {
            Script n = dsl_picked(from.path);
            d.structure = structure_bind(new ScriptStructure(n), documentReader(d), d.editor.size());
            logInfo("structure %s reloaded for %s", n.name, d.title);
        }
        catch (Exception x)
        {
            logWarning("structure script %s", x.msg);
            ui_status("structure script %s", x.msg);
        }
    }
    redrawWanted = true;
    shell_dirty();
}

/// Load the file of script tab `e` again, changed on disk, unless the tab has
/// unsaved edits. Undo goes back to the text before.
void script_reload(ScriptEdit e)
{
    string text;
    try
        text = readText(e.path);
    catch (Exception x)
        return; // gone, the tab keeps its text
    string had = e.text.text();
    if (text == had) // its own save
    {
        e.saved = e.base = text;
        return;
    }
    if (had != e.base)
    {
        ui_status("%s changed on disk, unsaved edits kept", baseName(e.path));
        return;
    }
    e.saved = e.base = text;
    TextPos anchor, caret;
    if (e.area)
    {
        anchor = e.area.anchor;
        caret = e.area.caret;
    }
    e.text.replace(TextRange(TextPos(0, 0), e.text.end), text); // applies it
    if (e.area)
        e.area.select(anchor, caret);
    ui_status("reloaded %s", baseName(e.path));
}

/// Modification times of `files`, as one string to compare.
string script_stamp(const(string)[] files)
{
    string stamp;
    foreach (string f; files)
    {
        try
            stamp ~= format("%s;", timeLastModified(f).stdTime);
        catch (Exception e)
            stamp ~= "-;"; // gone, or not there yet
    }
    return stamp;
}

/// Text a script tab on `d` starts with. `path` gets the user script file
/// it came from, if any.
string script_source(Document* d, out string path)
{
    if (ScriptStructure s = cast(ScriptStructure) structure_impl(d.structure))
    {
        string at = s.source().path;
        if (at && exists(at)) // shipped scripts have no file
        {
            try
            {
                string text = readText(at);
                path = at;
                return text;
            }
            catch (Exception e)
                logWarning("structure script %s: %s", at, e.msg);
        }
    }
    string name = structure_name(d.structure);
    if (string example = name.length ? dsl_example(name) : null)
        return example;
    return script_stub(d);
}

/// Structure prompt: the document and the scripts it lists, compiled when it
/// opened. Row 0 is none, row i is choices[i - 1].
struct StructurePrompt
{
    Document* doc;
    Script[] choices;
    size_t user; /// leading choices from the user folder
}

/// Structure prompt row ids: automatic, none, then STRUCT_ROW_FIRST + i for
/// choices[i].
enum int STRUCT_ROW_AUTO = 0;
/// Ditto.
enum int STRUCT_ROW_NONE = 1;
/// Ditto.
enum int STRUCT_ROW_FIRST = 2;
/// Ditto.
__gshared StructurePrompt structPrompt;

/// Prompt for the structure of the focused document, from every script,
/// detect patterns or not.
public void ui_structure_prompt()
{
    if (ui_on_hex() == false || focusedDoc.editor is null)
        return;
    string[] errors;
    Script[] choices = dsl_choices(errors, structPrompt.user);
    foreach (string e; errors)
        logWarning("structure script %s", e);
    if (errors.length)
        ui_status("Structure script %s", errors[0]);
    structPrompt.doc = &focusedDoc();
    structPrompt.choices = choices;
    promptKind = PromptKind.structure;
    omni_prompt(omni, "structure name");
    int current = ui_structure_current();
    omni_select(omni, current >= 0 ? current : STRUCT_ROW_AUTO);
}

/// Row of the structure bound to the prompt's document, STRUCT_ROW_NONE for
/// none, -1 if its script isn't listed.
int ui_structure_current()
{
    ScriptStructure s = cast(ScriptStructure) structure_impl(structPrompt.doc.structure);
    if (s is null)
        return STRUCT_ROW_NONE;
    string pick = dsl_pick_of(s.source());
    foreach (size_t i, Script c; structPrompt.choices)
        if (pick !is null && dsl_pick_of(c) == pick)
            return STRUCT_ROW_FIRST + cast(int) i;
    return -1;
}

/// Structure prompt rows: automatic, none, then each script with where it
/// comes from.
package void ui_structure_rows(scope void delegate(string, string, int, bool, bool, string) put)
{
    int current = ui_structure_current();
    bool picked = pick_of(structPrompt.doc.path) !is null;
    put("Automatic", picked ? "detect from the contents" : "detect from the contents  -  current",
        STRUCT_ROW_AUTO, false, false, "detect");
    put("None", current == STRUCT_ROW_NONE ? "no overlay  -  current" : "no overlay", STRUCT_ROW_NONE,
        false, false, null);
    foreach (size_t i, Script c; structPrompt.choices)
    {
        string from = i < structPrompt.user ? script_home(c.path) : "shipped";
        if (c.detects() == false)
            from ~= ", by hand";
        int id = STRUCT_ROW_FIRST + cast(int) i;
        if (current == id)
            from ~= "  -  current";
        put(ui_row_text(c.name), ui_row_text(from), id, false, false, "vds");
    }
}

/// Bind the structure of prompt row `id` to the prompt's document.
package void ui_structure_commit(int id)
{
    Document* d = structPrompt.doc;
    Script[] choices = structPrompt.choices;
    structPrompt = StructurePrompt.init;
    if (id < 0 || id >= STRUCT_ROW_FIRST + choices.length || d is null || d.editor is null)
        return;
    if (id == STRUCT_ROW_AUTO)
    {
        pick_forget(d.path);
        d.structure = StructureCache.init;
        d.structureLen = 0;
        detectStructure(d);
        string name = structure_name(d.structure);
        if (name.length)
            ui_status("structure %s, detected", name);
        else
            ui_status("no structure detected");
    }
    else if (id == STRUCT_ROW_NONE)
    {
        d.structure = StructureCache.init;
        pick_set(d.path, DSL_PICK_NONE);
        ui_status("no structure");
    }
    else
    {
        Script s = choices[id - STRUCT_ROW_FIRST];
        d.structure = structure_bind(new ScriptStructure(s), documentReader(d), d.editor.size());
        pick_set(d.path, dsl_pick_of(s));
        logInfo("structure %s picked by hand", s.name);
        ui_status("structure %s", s.name);
    }
    redrawWanted = true;
}

/// `path` with the home folder as "~".
string script_home(string path)
{
    version (Posix)
    {
        import os.path : getHomeFolder;
        string home = getHomeFolder();
        if (home.length && path.length > home.length &&
            path[0 .. home.length] == home && path[home.length] == '/')
            return "~" ~ path[home.length .. $];
    }
    return path;
}

/// Name of a new stub, selected so it is typed over first.
enum string SCRIPT_UNTITLED = "Untitled";
/// Column of the name in a stub's first line.
enum size_t STUB_NAME = `structure "`.length;

/// Starting script for `d`, named SCRIPT_UNTITLED. Its detect pattern of the
/// first bytes is commented out, since extensions and opening bytes rarely
/// name a format.
string script_stub(Document* d)
{
    ubyte[4] head = void;
    ubyte[] got;
    try
        got = structureBuffered(d, 0, head);
    catch (Exception e)
        got = null;
    string magic = "utf8:MAGIC";
    if (got.length)
    {
        magic = "x:";
        foreach (size_t i, ubyte b; got)
            magic ~= format(i ? " %02x" : "%02x", b);
    }
    return format("structure \"%s\" : le;\n// detect `%s`;\n\nu8[$] data;\n", SCRIPT_UNTITLED, magic);
}

/// Compile the script of `v` and show it on the document if it compiled.
void script_apply(View* v, ScriptEdit e)
{
    string text = e.text.text();
    string file = e.path ? baseName(e.path) : "untitled" ~ DSL_EXT;
    string dir = e.path ? dirName(e.path) : dsl_dir();
    Script s;
    scope (exit)
        script_mark(e);
    try
    {
        s = dsl_compile(text, file, dir, e.imports);
        s.path = e.path;
        if (s.name is null)
            throw new ScriptError("a library, add a header to show it: structure \"Name\" : le;", 1, 1);
    }
    catch (ScriptError x)
    {
        e.error = x.msg;
        e.errorLine = x.line;
        e.errorCol = x.col;
        shell_dirty();
        return;
    }
    catch (Exception x)
    {
        e.error = x.msg;
        e.errorLine = e.errorCol = 0;
        shell_dirty();
        return;
    }
    if (e.error !is null)
    {
        e.error = null;
        shell_dirty(); // the early return below would keep the old error shown
    }

    Document* d = v.doc;
    string stamp = script_stamp(e.imports);
    if (text == e.applied && stamp == e.appliedStamp && structure_impl(d.structure) is e.live)
        return;
    e.live = new ScriptStructure(s);
    e.applied = text;
    e.appliedStamp = stamp;
    d.structure = structure_bind(e.live, documentReader(d), d.editor.size());
    e.detection = dsl_probe(s, documentReader(d), d.editor.size());
    redrawWanted = true;
    shell_dirty();
}

/// Underline the problem of `e` in its editor: the compile error, else the
/// first fault as a warning. A fault in an imported file has no place here.
void script_mark(ScriptEdit e)
{
    uint line, col;
    string msg = e.error;
    Severity severity = Severity.error;
    if (msg)
    {
        line = e.errorLine;
        col = e.errorCol;
    }
    else if (e.live)
    {
        msg = e.live.fault(line, col);
        severity = Severity.warning;
    }

    TextMark[] marks;
    if (msg && line > 0 && line <= e.text.lineCount)
    {
        string l = e.text.line(line - 1);
        size_t a = col ? min(col - 1, l.length) : 0;
        size_t b = a;
        if (a < l.length && (l[a] == '"' || l[a] == '`'))
        {
            ptrdiff_t close = l.indexOf(l[a], a + 1);
            b = close < 0 ? l.length : close + 1;
        }
        else
        {
            while (b < l.length && (isAlphaNum(l[b]) || l[b] == '_'))
                ++b;
            if (b == a && a < l.length)
                ++b; // an operator, one character
        }
        marks ~= TextMark(TextRange(TextPos(line - 1, a), TextPos(line - 1, b)), severity, msg);
    }
    if (marks != e.text.marks)
        e.text.setMarks(marks);
}

/// Problem to show for `e`, compile error first, then the first fault, as
/// "line:col: message", or null. `line` and `col` get its place, 1-based, 0
/// if none.
string script_problem(ScriptEdit e, out uint line, out uint col)
{
    string msg = e.error;
    if (msg)
    {
        line = e.errorLine;
        col = e.errorCol;
    }
    else if (e.live)
        msg = e.live.fault(line, col);
    if (msg is null || line == 0)
        return msg;
    return format("%u:%u: %s", line, col, msg);
}

version (Screenshots)
{
    /// Wait until the watcher reports that `path` changed and apply it, up to
    /// a few seconds. False if it didn't or isn't watched. For the key checks.
    package bool script_wait(string path)
    {
        import core.thread : Thread;
        import core.time : msecs;

        script_watch_sync();
        if ((path in watching) is null)
            return false;
        bool got;
        FileWatch w = host_watcher().add(path, (string _) { got = true; });
        scope (exit)
            host_watcher().remove(w);
        MonoTime end = MonoTime.currTime + 5.seconds;
        while (got == false && MonoTime.currTime < end)
        {
            cast(void) host_watch_dispatch();
            Thread.sleep(5.msecs);
        }
        return got;
    }

    /// Problem the page of `v` shows, or null. For the key checks.
    package string script_shown_problem(const(View)* v)
    {
        uint line, col;
        ScriptEdit e = edits.get(v, null);
        return e ? script_problem(e, line, col) : null;
    }

    /// Text selected in the editor of `v` on one line, or null. For the key
    /// checks.
    package string script_shown_selection(const(View)* v)
    {
        ScriptEdit e = edits.get(v, null);
        if (e is null || e.area is null)
            return null;
        TextSelection s = e.area.selection;
        TextPos a = s.anchor, b = s.caret;
        if (a.line != b.line || a.col == b.col)
            return null;
        return e.text.line(a.line)[min(a.col, b.col) .. max(a.col, b.col)];
    }

    /// Line of the caret in the editor of `v`. For the key checks.
    package string script_caret_line(const(View)* v)
    {
        ScriptEdit e = edits.get(v, null);
        return e && e.area ? e.text.line(e.area.caret.line) : null;
    }

    /// Text the editor of `v` underlines, by severity, as "error:text". For
    /// the key checks.
    package string[] script_shown_marks(const(View)* v)
    {
        string[] o;
        ScriptEdit e = edits.get(v, null);
        if (e)
            foreach (ref const(TextMark) m; e.text.marks)
                o ~= format("%s:%s", m.severity,
                    e.text.line(m.range.start.line)[m.range.start.col .. m.range.end.col]);
        return o;
    }
}
