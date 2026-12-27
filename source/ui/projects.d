/// Project commands: open a project in place of the workspace, save the
/// workspace as one. The file itself is project.d's.
module ui.projects;

import std.algorithm.comparison : min;
import std.file : getSize, readText;
import std.path : absolutePath, baseName, dirName, extension;
import std.uni : icmp;

import bookmarks : bookmark_add_all, bookmark_truncate;
import ddlogger;
import hexview : hex_set_top_offset, hex_top_offset;
import preferences : prefs, WriteMode;
import project;
import recent : recent_add;
import savefile : savefile_write;
import ui;
import ui.host : PickFilter;
import ui.shell : shell_layout, shell_restore;

package:

/// Project file extension, added on save when the name has none.
enum string PROJECT_EXT = ".vddhxproj";

/// File type offered by the project dialogs.
immutable PickFilter[] PROJECT_FILTERS = [ PickFilter("vddhx projects", "vddhxproj") ];

/// Project file the workspace was last opened from or saved to, null for none.
__gshared string projectPath;

/// True if `path` is named like a project.
bool ui_project_named(string path)
{
    return icmp(extension(path), PROJECT_EXT) == 0;
}

/// Open `paths` from the command line, a drop or the recent files. The first
/// project replaces the workspace, then the files open in it. `here`: see
/// ui_open.
/// NOTE: Call after shell_build, a project needs its dock.
public void ui_open_paths(const(string)[] paths, bool here = false)
{
    string projectFile;
    string[] files;
    size_t extra;
    foreach (string path; paths)
    {
        if (ui_project_named(path) == false)
            files ~= path;
        else if (projectFile is null)
            projectFile = path;
        else
        {
            logWarning("project: %s left out, one opens at a time", path);
            ++extra;
        }
    }

    void openFiles()
    {
        foreach (string path; files)
            cast(void) ui_open(path, here);
    }

    if (projectFile is null || ui_project_open(projectFile, &openFiles) == false)
        openFiles();
    if (extra)
        ui_status("one project opens at a time, %u left out", extra);
}

/// Open dialog for a project.
public void ui_project_open_dialog()
{
    pendingPick = Pick.projectOpen;
    ui_file_dialog(&ui_on_file_picked, false, PROJECT_FILTERS);
}

/// Save the workspace to the project it came from, else ask where.
public void ui_project_save()
{
    if (projectPath.length)
        ui_project_write(projectPath);
    else
        ui_project_save_as();
}

/// Save dialog for the workspace as a project.
public void ui_project_save_as()
{
    pendingPick = Pick.projectSave;
    ui_file_dialog(&ui_on_file_picked, true, PROJECT_FILTERS);
}

/// Open project file `path` in place of the workspace, after asking about
/// unsaved edits, then run `then`. A bad file changes nothing.
/// Returns: False if it can't open, true once opened, asking or canceled.
bool ui_project_open(string path, void delegate() then = null)
{
    // Far past any real project. Stops reading a binary.
    enum ulong PROJECT_FILE_MAX = 64 * 1024 * 1024;
    string text;
    try
    {
        if (getSize(path) > PROJECT_FILE_MAX)
        {
            ui_status("%s is too large for a project file", ui_clip(baseName(path), 40));
            return false;
        }
        text = readText(path);
    }
    catch (Exception e)
    {
        logError("project: cannot read %s: %s", path, e.msg);
        ui_status("cannot read %s: %s", ui_clip(baseName(path), 32), ui_clip(e.msg, 44));
        return false;
    }

    Project p;
    size_t line;
    if (string error = project_parse(text, prefs, p, line))
    {
        logWarning("project: %s:%u: %s", path, line, error);
        ui_status("%s, line %u: %s", ui_clip(baseName(path), 32), line, error);
        return false;
    }
    if (ui_project_refuse_busy())
        return false;
    ui_project_ask(path, p, 0, then);
    return true;
}

/// Write the workspace to project file `path`. Untitled tabs are left out.
void ui_project_write(string path)
{
    if (extension(path).length == 0)
        path ~= PROJECT_EXT;
    string dir = dirName(absolutePath(path));

    Project p;
    uint[View*] saved;
    size_t[Document*] index;
    bool[Document*] untitled;
    foreach (Pane* pane; panes)
    {
        foreach (View* v; pane.views)
        {
            Document* d = v.doc;
            if (v.kind != ViewKind.hex)
                continue;
            if (d.path.length == 0)
            {
                if (scratchEmpty(*d) == false)
                    untitled[d] = true;
                continue;
            }

            size_t* at = d in index;
            if (at is null)
            {
                index[d] = p.documents.length;
                p.documents ~= ProjectDocument(project_relative(d.path, dir), d.charset, d.endian,
                    d.marks.dup);
                at = d in index;
            }

            ProjectView pv;
            pv.id = cast(uint) saved.length + 1;
            pv.columns = v.hex.autoColumns ? 0 : v.hex.columns;
            pv.writemode = d.restricted ? WriteMode.readonly :
                v.hex.insertMode ? WriteMode.insert : WriteMode.overwrite;
            pv.address = v.hex.offsetBase;
            pv.caret = v.hex.cursor;
            pv.anchor = v.hex.anchor;
            pv.top = hex_top_offset(v.hex);
            saved[v] = pv.id;
            p.documents[*at].views ~= pv;
        }
    }
    p.layout = shell_layout(saved);
    foreach (Pane* pane; panes)
        foreach (View* v; pane.views)
        {
            // Once per pair, both sides kept.
            Diff* d = v.diff;
            if (d is null || d.base !is v)
                continue;
            uint* base = v in saved;
            uint* against = d.against in saved;
            if (base && against)
                p.compares ~= ProjectCompare(*base, *against, d.wantContent);
        }
    if (uint* id = &focusedView() in saved)
        p.focus = *id;

    try
        savefile_write(path, project_format(p));
    catch (Exception e)
    {
        logError("project: cannot write %s: %s", path, e.msg);
        ui_status("cannot save %s: %s", ui_clip(baseName(path), 32), ui_clip(e.msg, 44));
        return;
    }

    projectPath = path;
    if (ui_project_named(path))
        recent_add(path);
    logInfo("saved project %s (%u files)", path, p.documents.length);
    if (untitled.length)
        ui_status("saved project %s, %u untitled document(s) left out",
            ui_clip(baseName(path), 40), untitled.length);
    else
        ui_status("saved project %s", ui_clip(baseName(path), 48));
}

private:

/// Refuse while a job runs on any document, with a message. True if refused.
bool ui_project_refuse_busy()
{
    foreach (Document* d; docs)
        if (ui_refuse_busy(d))
            return true;
    return false;
}

/// Ask about the unsaved documents from `docs[from]` on, then open project
/// `p` read from `path` and run `then`. The first Cancel stops.
void ui_project_ask(string path, Project p, size_t from, void delegate() then)
{
    foreach (size_t i; from .. docs.length)
    {
        if (ui_unsaved(docs[i]) == false)
            continue;
        ui_confirm_discard(docs[i], "Open project", () { ui_project_ask(path, p, i + 1, then); });
        return;
    }
    if (ui_project_refuse_busy())
        return;
    ui_project_apply(path, p);
    if (then)
        then();
}

/// Replace the workspace with project `p` read from `path`. Files that fail
/// to open are left out and counted.
void ui_project_apply(string path, ref Project p)
{
    foreach (Pane* pane; panes)
        foreach (View* v; pane.views)
            diff_unlink(v);
    foreach (Document* d; docs.dup)
        ui_drop_document(d);

    string dir = dirName(absolutePath(path));
    View*[uint] byId;
    View*[] all;
    size_t missing;
    foreach (ref ProjectDocument pd; p.documents)
    {
        Document* d = ui_load(project_resolve(pd.path, dir));
        if (d is null)
        {
            ++missing;
            continue;
        }
        long size = d.editor.size();
        d.charset = pd.charset;
        d.endian = pd.endian;
        bookmark_add_all(d.marks, pd.marks);
        bookmark_truncate(d.marks, size);

        if (pd.views.length == 0)
        {
            View* v = newView(d);
            wireView(v);
            v.hex.active = true;
            all ~= v;
            continue;
        }

        bool readonly;
        foreach (ref ProjectView pv; pd.views)
        {
            View* v = newView(d);
            v.hex.autoColumns = pv.columns == 0;
            if (pv.columns)
                v.hex.columns = pv.columns;
            v.hex.insertMode = pv.writemode == WriteMode.insert;
            v.hex.offsetBase = pv.address;
            readonly |= pv.writemode == WriteMode.readonly;
            wireView(v);
            v.hex.active = true;
            v.hex.cursor = cast(size_t) min(pv.caret, size);
            v.hex.anchor = cast(size_t) min(pv.anchor, size);
            hex_set_top_offset(v.hex, min(pv.top, size));
            byId[pv.id] = v;
            all ~= v;
        }
        d.restricted = ui_fixed(d) || readonly;
    }

    projectPath = absolutePath(path);
    if (ui_project_named(path))
        recent_add(path);
    shell_restore(p.layout, byId, all, p.focus);
    foreach (ref const(ProjectCompare) c; p.compares)
    {
        View** base = c.base in byId;
        View** against = c.against in byId;
        if (base is null || against is null) // a side failed to open
            continue;
        diff_link(*base, *against);
        // Disks and devices stay by offset, as when compared by hand.
        if (c.content && ui_fixed((*base).doc) == false && ui_fixed((*against).doc) == false)
            diff_realign((*base).diff);
    }
    logInfo("opened project %s (%u files, %u missing)", path, p.documents.length - missing, missing);
    if (missing)
        ui_status("opened project %s, %u file(s) could not be opened",
            ui_clip(baseName(path), 40), missing);
    else
        ui_status("opened project %s", ui_clip(baseName(path), 48));
}
