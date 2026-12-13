/// Script tab: edits a structure script and shows it on its document as you
/// type. Saves to the user structure folder.
module ui.script;

import core.time : Duration, MonoTime, seconds;
import std.algorithm.comparison : min;
import std.ascii : isAlphaNum;
import std.file : exists, mkdirRecurse, readText, timeLastModified, write;
import std.format : format;
import std.functional : toDelegate;
import std.path : baseName, buildPath, dirName, extension;
import std.string : indexOf, toUpper;

import dentrite.containers : CrossAlign, column, expanded, pad, row;
import dentrite.node : Node;
import dentrite.signals : Signal;
import dentrite.textdoc : Severity, TextMark, TextRange;
import dentrite.widgets.button : button;
import dentrite.widgets.label : label;
import dentrite.widgets.textarea : TextArea, TextDocument, TextEdit, TextPos, textArea;

import dsl.ast : Script;
import dsl.lexer : ScriptError;
import dsl.load : dsl_dir, dsl_example, dsl_new_path, DSL_EXT;
import dsl.parser : dsl_compile;
import dsl.run : dsl_matches, ScriptStructure;
import ddlogger;
import structure;
import ui;
import ui.highlight : script_highlight;
import ui.host : host_ask;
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

    View* v = newView(d);
    v.kind = ViewKind.script;
    ScriptEdit e = new ScriptEdit;
    e.view = v;
    string text = script_source(d, e.path);
    e.saved = e.path ? text : null;
    e.base = text;
    e.text = new TextDocument(text);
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

    string where()
    {
        stamp.get;
        if (e.path)
            return script_home(e.path);
        string dir = dsl_dir();
        return dir ? "New script, Save puts it in " ~ script_home(dir) : "New script";
    }

    string problem()
    {
        stamp.get;
        uint line, col;
        return script_problem(e, line, col);
    }

    string note()
    {
        stamp.get;
        uint line, col;
        if (script_problem(e, line, col) !is null || e.live is null)
            return null;
        if (e.matches == false)
            return format("Showing %s. Its detect patterns don't match this file.", e.live.name());
        return format("Showing %s.", e.live.name());
    }

    bool located()
    {
        stamp.get;
        uint line, col;
        return script_problem(e, line, col) !is null && line > 0;
    }

    void show()
    {
        uint line, col;
        if (script_problem(e, line, col) is null || line == 0)
            return;
        TextPos at = TextPos(line - 1, col ? col - 1 : 0);
        e.area.select(at, at);
        v.hex.takeFocus = true; // the editor, see shell_page_focus
        shell_dirty();
    }

    return column(cross: CrossAlign.stretch)(
        pad(all: 6)(row(gap: 6)(
            expanded(label(&where, "muted")),
            button("Save", () { cast(void) ui_script_save(v); shell_dirty(); }))),
        expanded(area),
        pad(all: 6)(row(gap: 6)(
            label(&problem, "error"),
            expanded(label(&note, "muted")),
            button("Show", &show, enabled: &located, tooltip: "Put the caret on the problem"))));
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

/// Apply script tabs again when a file they import changed, and tell whether
/// a tab has a fault the page doesn't show yet. Faults happen while the hex
/// panel parses, after the page was drawn.
package bool script_poll()
{
    bool changed;
    MonoTime now = MonoTime.currTime;
    bool look = now - importsSeen >= IMPORT_POLL;
    if (look)
        importsSeen = now;
    foreach (ScriptEdit e; edits)
    {
        if (look && e.imports.length && script_stamp(e.imports) != e.importStamp)
        {
            script_apply(e.view, e);
            changed = true;
        }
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
    bool matches;           /// detect patterns match the document
    string error;           /// compile error, null if it compiled
    uint errorLine, errorCol; /// where it points, 1-based, 0 if nowhere
    string faultSeen;       /// fault message the page last showed
    string[] imports;       /// files the last compile imported, full paths
    string importStamp;     /// their times at the last compile
    string appliedStamp;    /// their times when the bound structure compiled
}

/// Script tab state by view.
__gshared ScriptEdit[const(View)*] edits;

/// How often script tabs look for changed imports.
enum Duration IMPORT_POLL = 1.seconds;

/// When script tabs last looked for changed imports.
__gshared MonoTime importsSeen;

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
        string dir = dsl_dir();
        string file = s.source().file;
        if (dir && file.length)
        {
            string at = buildPath(dir, file);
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

/// Starting script for `d`: named after its extension, detecting its first
/// bytes.
string script_stub(Document* d)
{
    string ext = extension(d.title);
    string name = ext.length > 1 ? toUpper(ext[1 .. $]) : "Untitled";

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
    return format("structure \"%s\" : le;\ndetect `%s`;\n\nu8[$] data;\n", name, magic);
}

/// Compile the script of `v` and show it on the document if it compiled.
void script_apply(View* v, ScriptEdit e)
{
    string text = e.text.text();
    string file = e.path ? baseName(e.path) : "untitled" ~ DSL_EXT;
    string dir = e.path ? dirName(e.path) : dsl_dir();
    Script s;
    scope (exit)
    {
        e.importStamp = script_stamp(e.imports);
        script_mark(e);
    }
    try
    {
        s = dsl_compile(text, file, dir, e.imports);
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
    e.error = null;

    Document* d = v.doc;
    string stamp = script_stamp(e.imports);
    if (text == e.applied && stamp == e.appliedStamp && structure_impl(d.structure) is e.live)
        return;
    e.live = new ScriptStructure(s);
    e.applied = text;
    e.appliedStamp = stamp;
    d.structure = structure_bind(e.live, documentReader(d), d.editor.size());
    ubyte[64] head = void;
    try
        e.matches = dsl_matches(s, structureBuffered(d, 0, head));
    catch (Exception x)
        e.matches = false;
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
    /// Look for changed imports on the next poll. For the key checks.
    package void script_poll_now()
    {
        importsSeen = MonoTime.init;
    }

    /// Problem the page of `v` shows, or null. For the key checks.
    package string script_shown_problem(const(View)* v)
    {
        uint line, col;
        ScriptEdit e = edits.get(v, null);
        return e ? script_problem(e, line, col) : null;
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
