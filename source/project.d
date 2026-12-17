/// Project files: documents, their views and bookmarks, the pane layout and
/// comparisons.
///
/// Lines are `key value` like .vddhxrc, with its spellings for shared keys
/// (prefs_set), and marks are ddhx bookmark lines. Each key applies to the last
/// `document` or `view` above it, so indentation is only for reading. Unknown
/// keys are errors: a new key comes with a new PROJECT_VERSION.
/// Authors: dd86k <dd@dax.moe>
module project;

import std.array : appender, Appender;
import std.conv : ConvException, to;
import std.format : formattedWrite;
import std.math : isFinite;
import std.path : absolutePath, buildNormalizedPath, isAbsolute, pathSplitter, relativePath;
import std.string : indexOfAny, lineSplitter, strip, stripLeft;
import std.system : Endian;

import address : address_number;
import bookmarks : Bookmark, bookmark_line, bookmark_parse_line, bookmark_sort;
import ddhx.charset : Charset, ASCII;
import hexview : HexBase;
import preferences : Prefs, WriteMode, prefs_get, prefs_quote, prefs_set;
import utils : Argument, arguments;

/// Format version written, and the newest one read.
enum uint PROJECT_VERSION = 1;

/// A view onto a project document, one tab.
struct ProjectView
{
    uint id;                /// Layout id, unique in the project, never 0.
    int columns;            /// Elements per row, 0 to fit the pane.
    WriteMode writemode;    /// Entry mode.
    HexBase address;        /// Offset column base.
    long caret;             /// Caret offset.
    long anchor;            /// Selection's fixed end, the caret without one.
    long top;               /// Offset of the first shown row.
}

/// A file in the project.
struct ProjectDocument
{
    string path;            /// As written: relative to the project file, or absolute.
    immutable(Charset)* charset = &ASCII;   /// Text lane charset.
    Endian endian = Endian.littleEndian;    /// Byte order.
    Bookmark[] marks;       /// Sorted and merged.
    ProjectView[] views;    /// Its tabs. Empty opens one with the defaults.
}

/// Two views compared, see ui.diff.
struct ProjectCompare
{
    uint base;              /// View compared against, normal colors.
    uint against;           /// View opened to compare, colored.
    bool content;           /// Aligned by content, else by offset.
}

/// Pane layout node, a split or a tab stack. Mirrors dentrite's DockNode.
final class ProjectNode
{
    double[] shares;        /// Split weights, one per child. Empty for a stack.
    ProjectNode[] children; /// Split children, two or more.
    bool down;              /// Split runs top to bottom, else left to right.
    uint[] tabs;            /// Stack's view ids in strip order, one or more.
    size_t active;          /// Index of the stack's shown tab.

    /// Whether this is a split.
    bool split() const
    {
        return shares.length > 0;
    }
}

/// Parsed project. Every view id is unique, and the layout only names views
/// that exist, each once.
struct Project
{
    ProjectDocument[] documents;    /// Files in opening order.
    ProjectNode layout;     /// Null to let the app place the views.
    ProjectCompare[] compares; /// Comparisons, each view in one at most.
    uint focus;             /// View with keyboard focus, 0 for the app's choice.
}

/// Project text for `p`.
string project_format(ref const(Project) p)
{
    Appender!string text = appender!string;
    text.formattedWrite("# vddhx project\nversion %u\n", PROJECT_VERSION);

    foreach (ref const(ProjectDocument) d; p.documents)
    {
        Prefs values;
        values.charset = d.charset;
        values.endian = d.endian;
        text.formattedWrite("\ndocument %s\n", prefs_quote(d.path));
        text.formattedWrite("  charset %s\n", prefs_get(values, "charset"));
        text.formattedWrite("  endian %s\n", prefs_get(values, "endian"));
        foreach (ref const(Bookmark) b; d.marks)
            text.formattedWrite("  mark %s\n", bookmark_line(b));

        foreach (ref const(ProjectView) v; d.views)
        {
            values.columns = v.columns;
            values.writemode = v.writemode;
            values.address = v.address;
            text.formattedWrite("  view %u\n", v.id);
            text.formattedWrite("    columns %s\n", prefs_get(values, "columns"));
            text.formattedWrite("    writemode %s\n", prefs_get(values, "writemode"));
            text.formattedWrite("    address %s\n", prefs_get(values, "address"));
            if (v.anchor == v.caret)
                text.formattedWrite("    caret 0x%x\n", v.caret);
            else
                text.formattedWrite("    caret 0x%x 0x%x\n", v.caret, v.anchor);
            text.formattedWrite("    top 0x%x\n", v.top);
        }
    }

    if (p.layout !is null)
    {
        text.put("\nlayout\n");
        project_format_node(text, p.layout, 1);
    }
    foreach (ref const(ProjectCompare) c; p.compares)
        text.formattedWrite("compare %u %u %s\n", c.base, c.against, c.content ? "content" : "offset");
    if (p.focus)
        text.formattedWrite("focus %u\n", p.focus);
    return text.data;
}

/// Parse project text into `p`, values it leaves out taken from `defaults`.
/// Returns null, or the error with its line in `line` (the last one when the
/// text ends early).
string project_parse(const(char)[] text, ref const(Prefs) defaults, out Project p, out size_t line)
{
    bool versioned;
    bool inLayout;
    bool inView;        // a view was declared since the last document
    bool[uint] declared;
    bool[uint] placed;
    bool[uint] compared;
    ProjectNode[] open; // splits still taking children

    foreach (const(char)[] raw; lineSplitter(text))
    {
        ++line;
        const(char)[] rest = strip(raw);
        if (rest.length == 0 || rest[0] == '#')
            continue;

        ptrdiff_t space = indexOfAny(rest, " \t");
        const(char)[] key  = space < 0 ? rest : rest[0 .. space];
        const(char)[] tail = space < 0 ? null : stripLeft(rest[space .. $]);

        if (versioned == false)
        {
            if (key != "version")
                return "not a vddhx project";
            uint ver;
            try ver = to!uint(tail);
            catch (ConvException)
                return "invalid version";
            if (ver == 0)
                return "invalid version";
            if (ver > PROJECT_VERSION)
                return "made by a newer vddhx";
            versioned = true;
            continue;
        }

        // Before the arguments split: a mark name is the rest of the line.
        if (key == "mark")
        {
            if (p.documents.length == 0 || inLayout)
                return "'mark' outside a document";
            Bookmark b;
            if (string error = bookmark_parse_line(tail, b))
                return error;
            p.documents[$ - 1].marks ~= b;
            continue;
        }

        string[] args;
        try
        {
            foreach (Argument a; arguments(tail))
                args ~= a.text;
        }
        catch (Exception)
            return "invalid quoting or text";

        switch (key)
        {
        case "version":
            return "version given twice";
        case "document":
            if (inLayout)
                return "document after the layout";
            if (args.length != 1)
                return "expected 'document <path>'";
            p.documents ~= ProjectDocument(args[0], defaults.charset, defaults.endian);
            inView = false;
            continue;
        case "charset", "endian":
            if (p.documents.length == 0 || inLayout)
                return "'" ~ key.idup ~ "' outside a document";
            Prefs values;
            if (args.length != 1 || prefs_set(values, key.idup, args[0]) == false)
                return "invalid " ~ key.idup;
            if (key == "charset")
                p.documents[$ - 1].charset = values.charset;
            else
                p.documents[$ - 1].endian = values.endian;
            continue;
        case "view":
            if (p.documents.length == 0 || inLayout)
                return "'view' outside a document";
            uint id;
            if (args.length != 1 || project_id(args[0], id) == false)
                return "expected 'view <id>'";
            if (id in declared)
                return "view id given twice";
            declared[id] = true;
            p.documents[$ - 1].views ~= ProjectView(id, defaults.columns,
                defaults.writemode, defaults.address);
            inView = true;
            continue;
        case "columns", "writemode", "address":
            if (inView == false || inLayout)
                return "'" ~ key.idup ~ "' outside a view";
            Prefs values;
            if (args.length != 1 || prefs_set(values, key.idup, args[0]) == false)
                return "invalid " ~ key.idup;
            ProjectView* v = &p.documents[$ - 1].views[$ - 1];
            switch (key)
            {
            case "columns":   v.columns = values.columns;     break;
            case "writemode": v.writemode = values.writemode; break;
            default:          v.address = values.address;     break;
            }
            continue;
        case "caret", "top":
            if (inView == false || inLayout)
                return "'" ~ key.idup ~ "' outside a view";
            long[2] at;
            if (args.length == 0 || args.length > (key == "caret" ? 2 : 1))
                return key == "caret" ? "expected 'caret <offset> [<anchor>]'" : "expected 'top <offset>'";
            foreach (size_t i, string arg; args)
            {
                if (address_number(arg, at[i]) == false || at[i] < 0)
                    return "invalid offset";
            }
            ProjectView* v = &p.documents[$ - 1].views[$ - 1];
            if (key == "top")
                v.top = at[0];
            else
            {
                v.caret = at[0];
                v.anchor = args.length == 2 ? at[1] : at[0];
            }
            continue;
        case "layout":
            if (inLayout)
                return "layout given twice";
            if (args.length)
                return "expected 'layout' alone";
            inLayout = true;
            continue;
        case "split", "tabs":
            if (inLayout == false)
                return "'" ~ key.idup ~ "' outside the layout";
            ProjectNode node = new ProjectNode;
            string error = key == "split" ?
                project_split(args, node) : project_tabs(args, declared, placed, node);
            if (error)
                return error;

            if (open.length)
            {
                open[$ - 1].children ~= node;
                if (open[$ - 1].children.length == open[$ - 1].shares.length)
                    --open.length;
            }
            else if (p.layout is null)
                p.layout = node;
            else
                return "layout has a second root";
            if (node.split)
                open ~= node;
            continue;
        case "compare":
            if (string error = project_compare(args, defaults, declared, compared, p))
                return error;
            continue;
        case "focus":
            uint id;
            if (args.length != 1 || project_id(args[0], id) == false)
                return "expected 'focus <id>'";
            if ((id in declared) is null)
                return "focus names no view";
            p.focus = id;
            continue;
        default:
            return "unknown key '" ~ key.idup ~ "'";
        }
    }

    if (versioned == false)
        return "not a vddhx project";
    if (open.length)
        return "layout ends early";

    foreach (ref ProjectDocument d; p.documents)
        bookmark_sort(d.marks);
    line = 0;
    return null;
}

/// `path` as a project in folder `dir` stores it: relative when inside `dir`,
/// else absolute.
string project_relative(string path, string dir)
{
    string full = absolutePath(path);
    string rel = relativePath(full, absolutePath(dir));
    return pathSplitter(rel).front == ".." ? full : rel;
}

/// Document path `path` from a project in folder `dir`, made absolute.
string project_resolve(string path, string dir)
{
    return isAbsolute(path) ? path : buildNormalizedPath(absolutePath(dir), path);
}

private:

/// Write `node` and its children, indented by `depth`.
void project_format_node(ref Appender!string text, const(ProjectNode) node, int depth)
{
    foreach (int i; 0 .. depth)
        text.put("  ");

    if (node.split)
    {
        text.put(node.down ? "split down" : "split right");
        foreach (double share; node.shares)
            text.formattedWrite(" %g", share);
        text.put('\n');
        foreach (const(ProjectNode) child; node.children)
            project_format_node(text, child, depth + 1);
        return;
    }

    text.put("tabs");
    foreach (size_t i, uint id; node.tabs)
    {
        // A lone tab is always the shown one.
        if (i == node.active && node.tabs.length > 1)
            text.formattedWrite(" *%u", id);
        else
            text.formattedWrite(" %u", id);
    }
    text.put('\n');
}

/// Parse `compare BASE AGAINST [content|offset]` arguments into `p`. Views must
/// be `declared`, two, and not yet `compared`. Returns null, or the error.
string project_compare(string[] args, ref const(Prefs) defaults, ref bool[uint] declared,
    ref bool[uint] compared, ref Project p)
{
    ProjectCompare c;
    c.content = defaults.diffAlign;
    if (args.length < 2 || args.length > 3 ||
        project_id(args[0], c.base) == false || project_id(args[1], c.against) == false)
        return "expected 'compare <id> <id> [content|offset]'";
    if (args.length == 3)
    {
        Prefs values;
        if (prefs_set(values, "diff-align", args[2]) == false)
            return "compare aligns by 'content' or 'offset'";
        c.content = values.diffAlign;
    }
    if ((c.base in declared) is null || (c.against in declared) is null)
        return "compare names no such view";
    if (c.base == c.against)
        return "view compared with itself";
    if (c.base in compared || c.against in compared)
        return "view compared twice";
    compared[c.base] = true;
    compared[c.against] = true;
    p.compares ~= c;
    return null;
}

/// Parse view id `text` into `id`, false unless a positive integer.
bool project_id(string text, out uint id)
{
    try id = to!uint(text);
    catch (ConvException)
        return false;
    return id != 0;
}

/// Parse `split right|down SHARE SHARE...` arguments into `node`. Returns
/// null, or the error.
string project_split(string[] args, ProjectNode node)
{
    if (args.length < 3)
        return "expected 'split right|down <share> <share>...'";
    switch (args[0])
    {
    case "right": node.down = false; break;
    case "down":  node.down = true;  break;
    default:      return "split goes 'right' or 'down'";
    }
    foreach (string arg; args[1 .. $])
    {
        double share;
        try share = to!double(arg);
        catch (ConvException)
            return "invalid share";
        if (isFinite(share) == false || share <= 0)
            return "invalid share";
        node.shares ~= share;
    }
    return null;
}

/// Parse `tabs ID [*ID]...` arguments into `node`, the star marking the shown
/// tab. Ids must be `declared` and not yet `placed`. Returns null, or the error.
string project_tabs(string[] args, ref bool[uint] declared, ref bool[uint] placed, ProjectNode node)
{
    if (args.length == 0)
        return "expected 'tabs <id>...'";
    bool starred;
    foreach (size_t i, string arg; args)
    {
        bool star = arg.length && arg[0] == '*';
        uint id;
        if (project_id(star ? arg[1 .. $] : arg, id) == false)
            return "invalid view id";
        if ((id in declared) is null)
            return "tabs name no such view";
        if (id in placed)
            return "view placed twice";
        if (star)
        {
            if (starred)
                return "two shown tabs";
            starred = true;
            node.active = i;
        }
        placed[id] = true;
        node.tabs ~= id;
    }
    return null;
}

/// Round trip and a hand-written file.
unittest
{
    import ddhx.charset : findCharset;

    Prefs defaults;
    Project p;
    p.documents = [
        ProjectDocument("fw.bin", findCharset("cp437"), Endian.bigEndian,
            [ Bookmark(0x10, 4, "magic"), Bookmark(0x40, 2) ],
            [ ProjectView(1, 16, WriteMode.insert, HexBase.dec, 0x1a0, 0x190, 0x100),
              ProjectView(2, 0, WriteMode.overwrite, HexBase.hex, 0x20, 0x20, 0) ]),
        ProjectDocument("my file.bin"),
    ];
    ProjectNode left = new ProjectNode;
    left.tabs = [ 1 ];
    ProjectNode right = new ProjectNode;
    right.tabs = [ 2 ];
    p.layout = new ProjectNode;
    p.layout.shares = [ 1, 0.5 ];
    p.layout.children = [ left, right ];
    p.compares = [ ProjectCompare(1, 2, true) ];
    p.focus = 2;

    string text = project_format(p);
    assert(text ==
`# vddhx project
version 1

document fw.bin
  charset cp437
  endian big
  mark 0x10	4	magic
  mark 0x40	2
  view 1
    columns 16
    writemode insert
    address dec
    caret 0x1a0 0x190
    top 0x100
  view 2
    columns auto
    writemode overwrite
    address hex
    caret 0x20
    top 0x0

document 'my file.bin'
  charset ascii
  endian little

layout
  split right 1 0.5
    tabs 1
    tabs 2
compare 1 2 content
focus 2
`, text);

    Project back;
    size_t line;
    assert(project_parse(text, defaults, back, line) is null);
    assert(back.documents == p.documents);
    assert(back.compares == p.compares);
    assert(project_format(back) == text);

    // Hand-written: defaults fill in, marks sort, indentation is free.
    defaults.columns = 8;
    assert(project_parse("version 1\ndocument a.bin\nmark 0x20 2\nmark 0x10 2\nview 3\ncaret 5\n",
        defaults, back, line) is null);
    assert(back.documents.length == 1);
    assert(back.documents[0].marks == [ Bookmark(0x10, 2), Bookmark(0x20, 2) ]);
    assert(back.documents[0].views == [ ProjectView(3, 8, WriteMode.overwrite, HexBase.hex, 5, 5, 0) ]);
    assert(back.layout is null && back.focus == 0);

    // Alignment left out: the default.
    defaults.diffAlign = false;
    assert(project_parse("version 1\ndocument a\nview 1\nview 2\ncompare 2 1\n", defaults, back, line) is null);
    assert(back.compares == [ ProjectCompare(2, 1, false) ]);

    // Nested splits close in order, the star picks the shown tab.
    assert(project_parse("version 1\ndocument a\nview 1\nview 2\nview 3\nview 4\nlayout\n" ~
        "split down 1 1\nsplit right 2 1\ntabs 1\ntabs 3 *2\ntabs 4\n", defaults, back, line) is null);
    ProjectNode root = back.layout;
    assert(root.down && root.children.length == 2);
    assert(root.children[0].split && root.children[0].shares == [ 2, 1 ]);
    assert(root.children[0].children[1].tabs == [ 3, 2 ]);
    assert(root.children[0].children[1].active == 1);
    assert(root.children[1].tabs == [ 4 ]);
}

/// Errors, with their line.
unittest
{
    Prefs defaults;
    Project p;
    size_t line;

    string fails(string text)
    {
        string error = project_parse(text, defaults, p, line);
        assert(error !is null, text);
        return error;
    }

    fails("");
    fails("document a\n");
    fails("version 2\n");
    fails("version 1\nversion 1\n");
    fails("version 1\ncolumns 8\n");
    fails("version 1\ndocument a\ncolumns 8\n");
    fails("version 1\ndocument a\nview 0\n");
    fails("version 1\ndocument a\nview 1\nview 1\n");
    fails("version 1\ndocument a\nview 1\ncolumns 9999\n");
    fails("version 1\ndocument a\nview 1\ncaret -1\n");
    fails("version 1\ndocument a\nview 1\ntop 1 2\n");
    fails("version 1\ndocument 'a\n");
    fails("version 1\ndocument a\nmark 0x10\n");
    fails("version 1\nsplit right 1 1\n");
    fails("version 1\nfrobnicate\n");

    // Layout trees.
    string views = "version 1\ndocument a\nview 1\nview 2\nlayout\n";
    fails(views ~ "tabs 3\n");
    fails(views ~ "tabs 1 1\n");
    fails(views ~ "tabs *1 *2\n");
    fails(views ~ "split right 1\ntabs 1\n");
    fails(views ~ "split right 1 0\ntabs 1\ntabs 2\n");
    fails(views ~ "split up 1 1\ntabs 1\ntabs 2\n");
    fails(views ~ "tabs 1\ntabs 2\n");
    fails(views ~ "tabs 1\ndocument b\n");
    fails(views ~ "split right 1 1\ntabs 1\n");
    assert(line == 7);
    fails(views ~ "tabs 1\nfocus 3\n");
    assert(line == 7);
    fails(views ~ "compare 1 3\n");
    fails(views ~ "compare 1 1\n");
    fails(views ~ "compare 1 2 sideways\n");
    fails(views ~ "compare 1 2\ncompare 2 1\n");
    fails("version 1\ndocument a\nview 1\ncompare 1 2\nview 2\n");
    assert(fails("version 1\n\n# note\nview 1\n") == "'view' outside a document");
    assert(line == 4);
}

/// Paths.
version (Posix) unittest
{
    assert(project_relative("/work/fw/a.bin", "/work") == "fw/a.bin");
    assert(project_relative("/other/a.bin", "/work") == "/other/a.bin");
    assert(project_relative("/dev/sda", "/work") == "/dev/sda");
    assert(project_resolve("fw/a.bin", "/work") == "/work/fw/a.bin");
    assert(project_resolve("../a.bin", "/work/x") == "/work/a.bin");
    assert(project_resolve("/dev/sda", "/work") == "/dev/sda");
}
