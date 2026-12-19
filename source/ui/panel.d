/// Hex panel hooks: byte reads, colors, edits, and the structure read-ahead.
module ui.panel;

import std.algorithm.comparison : min;
import std.conv : text;
import std.format : sformat;

import bookmarks;
import ddhx.editor : IDocumentEditor;
import ddhx.editor.base : EditChange;
import ddhx.inspector : InspectorType, byteSize, formatInspector;
import ddlogger;
import hexview;
import preferences : Minimap, prefs;
import structure;
import dsl.ast : Script;
import dsl.load : dsl_detect, dsl_detect_bundled, dsl_picked;
import dsl.run : ScriptStructure;
import picks : pick_of;
import theme : Scheme, theme_bg, theme_edge, theme_fg, theme_hex, theme_role,
    theme_stamp;
import ui;

package:

/// Panel byte source: reads via the editor in hex.readUser.
ubyte[] hexRead(long pos, ubyte[] buf, void* user)
{
    IDocumentEditor ed = cast(IDocumentEditor) user;
    return ed.view(pos, buf);
}

/// Panel color hook: class color, dimmed or highlighted in a diff. `user` is
/// the View (hex.colorUser): the diff belongs to the drawn view.
///
/// Marks override the diff color (white text). The diff still shows via the
/// wash. Only the reporting side is diff-colored, see Diff.
Color hexColor(size_t offset, ubyte value, void* user)
{
    View* v = cast(View*) user;
    if (v is null)
        return hex_classify(offset, value, null);

    if (bookmark_has(v.doc.marks, cast(long) offset))
        return theme_fg(Scheme.bookmark);

    if (diff_reports(v))
    {
        long facing = diff_facing(v, cast(long) offset);
        if (facing < 0)
            return theme_fg(Scheme.diff_missing);

        // Short peer read (file changing underneath): not a difference.
        ubyte other;
        if (diff_peer_byte(v, cast(size_t) facing, other) && other != value)
            return theme_fg(Scheme.diff_changed);
        return diff_dim(byteColor(v, offset, value), theme_bg(Scheme.ui_canvas));
    }

    return byteColor(v, offset, value);
}

/// Byte role: structure field role, else the classifier's. Shared by grid
/// colors and breadcrumbs so they agree. `shade` is set on alternating
/// same-role fields. Classifier bytes are never shaded.
StructureRole byteRole(View* v, size_t offset, ubyte value, out bool shade)
{
    // Containers (`none`) fall through to the classifier.
    StructureSpan span;
    if (structure_at(v.doc.structure, cast(long) offset, span) && span.role != StructureRole.none)
    {
        shade = span.shade;
        return span.role;
    }
    // Document charset, matching the text lane.
    return structure_classify(value, v.doc.charset);
}

/// Ditto, as a color.
Color byteColor(View* v, size_t offset, ubyte value)
{
    bool shade;
    return theme_role(byteRole(v, offset, value, shade), shade);
}

/// Panel structure hook: span `level` levels in from the outermost at `pos`,
/// for borders. `user` is the View. The structure is per document, parsed once.
bool hexSpan(long pos, int level, ref HexSpan span, void* user)
{
    View* v = cast(View*) user;
    if (v is null || v.doc is null)
        return false;

    StructureSpan found;
    if (structure_level(v.doc.structure, pos, level, found) == false)
        return false;

    span.start  = found.at;
    span.length = found.length;
    span.edge   = theme_edge(level);
    return true;
}

/// Structure trail at `at`, outermost first ("IDAT / length"), into `buf` (per
/// frame). Unnamed containers are skipped.
/// Returns: Slice of `buf`, empty if uncovered.
const(char)[] structureLabel(Document* doc, long at, char[] buf)
{
    StructureSpan inner;
    if (structure_at(doc.structure, at, inner) == false)
        return null;

    size_t n;
    for (int level; level <= inner.depth; ++level)
    {
        StructureSpan s;
        if (structure_level(doc.structure, at, level, s) == false || s.name.length == 0)
            continue;

        if (n && n + SEP.length <= buf.length)
        {
            buf[n .. n + SEP.length] = SEP;
            n += SEP.length;
        }

        size_t take = s.name.length;
        if (n + take > buf.length)
            take = buf.length - n;
        buf[n .. n + take] = s.name[0 .. take];
        n += take;
    }
    return buf[0 .. n];
}

/// What the field covering byte `at` means: its enum member, else its number as
/// the inspector reads it, or null if not a number field.
string fieldMeaning(Document* doc, long at)
{
    StructureSpan span;
    if (structure_at(doc.structure, at, span) == false)
        return null;
    if (span.value !is null || span.type == StructureType.none || doc.editor is null)
        return span.value;
    InspectorType type = structure_inspector_type(span.type);
    ubyte[8] raw = void;
    ubyte[] bytes = doc.editor.view(span.at, raw[0 .. byteSize(type)]);
    if (bytes.length < byteSize(type))
        return null;
    char[64] buf = void;
    return formatInspector(buf, type, bytes, ui_endian_at(doc, span.at)).idup;
}

/// Tooltip for byte `at`: its structure trail, then what its value means
/// ("IHDR / color (rgb)"), or null if uncovered.
string fieldTip(Document* doc, long at)
{
    char[128] buf = void;
    const(char)[] path = structureLabel(doc, at, buf);
    string meaning = fieldMeaning(doc, at);
    if (path.length == 0 || meaning is null)
        return path.idup;
    return text(path, " (", meaning, ")");
}

immutable string SEP = " / ";

/// Max '#' list rows. Listing forces an eager parse, so cap it rather than
/// parse a large container end to end.
enum size_t STRUCT_ROWS = 2048;

/// Trail for `spans[i]` ("IDAT / length") via parent links.
const(char)[] spanLabel(const(StructureSpan)[] spans, size_t i, char[] buf)
{
    ptrdiff_t[16] chain = void; // deeper than STRUCTURE_MAX_DEPTH
    size_t depth;
    for (ptrdiff_t at = i; at >= 0 && depth < chain.length; at = spans[at].parent)
        chain[depth++] = at;

    size_t n;
    foreach_reverse (ptrdiff_t at; chain[0 .. depth])
    {
        string name = spans[at].name;
        if (name.length == 0)
            continue;

        if (n && n + SEP.length <= buf.length)
        {
            buf[n .. n + SEP.length] = SEP;
            n += SEP.length;
        }

        size_t take = name.length;
        if (n + take > buf.length)
            take = buf.length - n;
        buf[n .. n + take] = name[0 .. take];
        n += take;
    }
    return buf[0 .. n];
}

/// Breadcrumb trail: format, then the caret's span path ("PNG / IDAT /
/// length"). Uncovered bytes end with their class ("PNG / control", or
/// "control" without a structure). The format stays at the root so the strip
/// always shows the document was parsed.
const(char)[] viewCrumbs(View* v)
{
    char[64] pathbuf = void;
    const(char)[] path = structureLabel(v.doc, cast(long) v.hex.cursor, pathbuf);

    ubyte value;
    if (path.length == 0 && viewByte(v, v.hex.cursor, value))
        path = structure_role_name(structure_classify(value, v.doc.charset));

    string format = structure_name(v.doc.structure);
    if (format.length == 0)
        return path.length ? sformat(v.crumbs, "%s", path) : null;
    return path.length ?
        sformat(v.crumbs, "%s%s%s", format, SEP, path) :
        sformat(v.crumbs, "%s", format);
}

/// Trail component of viewCrumbs naming the outermost span, past the format.
size_t crumbFirst(View* v)
{
    return structure_name(v.doc.structure).length ? 1 : 0;
}

/// Levels (see structure_level) of the named spans over the caret, outermost
/// first, one per span component of viewCrumbs, into `buf`.
int[] crumbLevels(View* v, int[] buf)
{
    long at = cast(long) v.hex.cursor;
    StructureSpan inner;
    if (structure_at(v.doc.structure, at, inner) == false)
        return null;

    size_t n;
    for (int level; level <= inner.depth && n < buf.length; ++level)
    {
        StructureSpan s;
        if (structure_level(v.doc.structure, at, level, s) && s.name.length)
            buf[n++] = level;
    }
    return buf[0 .. n];
}

/// Byte at `at`. Read failures are a miss: exceptions in a frame would crash
/// the window.
/// Returns: false past the end or on an empty document.
bool viewByte(View* v, size_t at, out ubyte value)
{
    if (v.doc.editor is null || cast(long) at >= v.doc.editor.size())
        return false;

    if (const(ubyte)[] cached = hex_cached(v.hex, at, 1))
    {
        value = cached[0];
        return true;
    }

    ubyte[1] one = void;
    ubyte[] got;
    try got = v.doc.editor.view(cast(long) at, one);
    catch (Exception e)
        return false;

    if (got.length == 0)
        return false;
    value = got[0];
    return true;
}

/// Structure byte source for `d`. Read failures become short reads (runs in a
/// frame).
StructureReadFn documentReader(Document* d)
{
    return delegate(long at, ubyte[] buf)
    {
        if (at < 0 || buf.length == 0)
            return buf[0 .. 0];

        try
            return structureBuffered(d, at, buf);
        catch (Exception e)
            return buf[0 .. 0];
    };
}

/// Structure read-ahead size.
enum size_t STRUCTURE_BLOCK = 64 * 1024;

/// Read `buf` from `doc`'s structure buffer, refilling from `at` on a miss.
/// Larger requests go to the editor directly.
/// Throws: Editor read errors.
ubyte[] structureBuffered(Document* doc, long at, ubyte[] buf)
{
    if (buf.length > STRUCTURE_BLOCK)
        return doc.editor.view(at, buf);

    bool fresh = doc.structureRev == doc.revision && doc.structureLen > 0 &&
        at >= doc.structureStart && at - doc.structureStart < doc.structureLen;
    // Past the end of a full buffer: refill. Past a short buffer: EOF, serve short.
    if (fresh && at + buf.length > doc.structureStart + doc.structureLen &&
        doc.structureLen == STRUCTURE_BLOCK)
        fresh = false;

    if (fresh == false)
    {
        if (doc.structureBuf.length < STRUCTURE_BLOCK)
            doc.structureBuf.length = STRUCTURE_BLOCK;
        doc.structureLen = 0; // nothing valid after a throw
        ubyte[] got = doc.editor.view(at, doc.structureBuf);
        doc.structureStart = at;
        doc.structureLen   = got.length;
        doc.structureRev   = doc.revision;
    }

    size_t from = cast(size_t)(at - doc.structureStart);
    if (from >= doc.structureLen)
        return buf[0 .. 0];
    size_t n = doc.structureLen - from < buf.length ? doc.structureLen - from : buf.length;
    return buf[0 .. n] = doc.structureBuf[from .. from + n];
}

/// Bind the structure picked for `d`'s file, else one whose header matches a
/// known format. Once, on open.
void detectStructure(Document* d)
{
    if (d.editor is null || pickedStructure(d))
        return;

    ubyte[64] head = void;
    ubyte[] got;
    try
        got = structureBuffered(d, 0, head); // warms the buffer for the parse
    catch (Exception e)
        return;

    // User scripts first, so one can stand in for a shipped one.
    string[] errors;
    IStructure impl = dsl_detect(got, errors);
    foreach (string e; errors)
        logWarning("structure script %s", e);
    if (errors.length)
        ui_status("Structure script %s", errors[0]);
    if (impl is null)
        impl = dsl_detect_bundled(got);
    else
        logInfo("structure %s from a user script", impl.name());
    if (impl)
        d.structure = structure_bind(impl, documentReader(d), d.editor.size());
}

/// Bind the structure picked for `d`'s file. False if there is no pick or its
/// script failed, so detection runs.
bool pickedStructure(Document* d)
{
    string pick = pick_of(d.path);
    if (pick is null)
        return false;
    Script s;
    try
        s = dsl_picked(pick);
    catch (Exception e)
    {
        logWarning("structure picked for %s: %s", d.path, e.msg);
        ui_status("Picked structure script %s", e.msg);
        return false;
    }
    if (s is null) // picked none
        return true;
    d.structure = structure_bind(new ScriptStructure(s), documentReader(d), d.editor.size());
    logInfo("structure %s picked for this file", s.name);
    return true;
}

/// Invalidate spans after an edit at `pos` and update the size. Cheap per
/// keystroke: truncates, reparse happens lazily on draw.
void structureEdited(Document* doc, long pos)
{
    if (pos < 0)
        pos = 0;
    structure_resize(doc.structure, doc.editor.size());
    structure_invalidate(doc.structure, pos);
}

/// Panel background hook: bookmark wash. `user` is the View. The selection
/// draws over it.
Color hexBack(size_t offset, ubyte value, void* user)
{
    View* v = cast(View*) user;
    if (v is null)
        return Color(0, 0, 0, 0);

    return bookmark_has(v.doc.marks, cast(long) offset)
        ? theme_bg(Scheme.bookmark) : Color(0, 0, 0, 0);
}

/// Ditto for a span: whether any byte is marked (bookmark_hits, so tiny marks
/// show on huge files). Same color as hexBack: the panel also probes it
/// per byte for outlines, which must match to join.
Color hexBackSpan(long at, long length, void* user)
{
    View* v = cast(View*) user;
    if (v is null)
        return Color(0, 0, 0, 0);

    return bookmark_hits(v.doc.marks, at, length)
        ? theme_bg(Scheme.bookmark) : Color(0, 0, 0, 0);
}

/// Panel write hooks: forward edits to the editor's piece table (works on
/// read-only files too). Rejected edits are logged, not thrown. `user` is the
/// panel's View, not necessarily the front document.
void hexReplace(long pos, ubyte value, void* user)
{
    View* v = cast(View*) user;
    try
    {
        v.doc.editor.replace(pos, &value, 1);
        ++v.doc.revision;
        structureEdited(v.doc, pos);
    }
    catch (Exception e)
        logError("replace failed: %s", e.msg);
}
/// Ditto.
void hexInsert(long pos, ubyte value, void* user)
{
    View* v = cast(View*) user;
    try
    {
        v.doc.editor.insert(pos, &value, 1);
        ++v.doc.revision;
        ui_doc_shift(v.doc, pos, 1); // bytes after moved up
        structureEdited(v.doc, pos);
    }
    catch (Exception e)
        logError("insert failed: %s", e.msg);
}
/// Ditto.
void hexRemove(long pos, long len, void* user)
{
    View* v = cast(View*) user;
    try
    {
        v.doc.editor.remove(pos, len);
        ++v.doc.revision;
        ui_doc_shift(v.doc, pos, -len);
        structureEdited(v.doc, pos);
    }
    catch (Exception e)
        logError("remove failed: %s", e.msg);
}

/// Panel typing run hook: one edit group per document, held by the typing
/// view. A run opening in another view of the document closes the old one.
void hexGroup(bool open, void* user)
{
    View* v = cast(View*) user;
    Document* d = v.doc;
    if (open)
    {
        ui_end_typing(d);
        d.editor.beginGroup();
        d.typing = v;
    }
    else if (d.typing is v)
    {
        d.editor.endGroup();
        d.typing = null;
    }
}

/// Close `d`'s typing run, if any. Before edits, saves and reloads made
/// outside the panel, so they stay out of the run's undo step.
void ui_end_typing(Document* d)
{
    if (d.typing)
        hex_end_typing(d.typing.hex);
}

/// Panel history hooks: undo/redo and return the change position for the
/// caret. Updates `user`'s view size. Other views update in ui_frame.
long hexUndo(void* user)
{
    return hexHistory(cast(View*) user, false);
}
/// Ditto.
long hexRedo(void* user)
{
    return hexHistory(cast(View*) user, true);
}

/// Undo or redo (`redo`) `v`'s document, shifting bookmarks and alignments by
/// the bytes it changed. Returns the caret position, or -1.
long hexHistory(View* v, bool redo)
{
    ui_end_typing(v.doc);
    long at = -1;
    EditChange change;
    try
        at = redo ? v.doc.editor.redo(change) : v.doc.editor.undo(change);
    catch (Exception e)
        logError("%s failed: %s", redo ? "redo" : "undo", e.msg);
    ++v.doc.revision;
    v.hex.dataSize = v.doc.editor.size();
    if (change.position < 0)
        return at;

    // Same-size part replaced in place, the rest added or removed past it
    long common = min(change.removed, change.inserted);
    ui_doc_shift(v.doc, change.position + common, change.inserted - change.removed);
    structureEdited(v.doc, change.position);
    return at;
}

/// Connect a view's panel to its document: hooks and initial size. Call for
/// new views and on document change. Hooks get `v` back, so it must stay valid.
void wireView(View* v)
{
    IDocumentEditor ed = v.doc.editor;
    v.hex.readFn    = &hexRead;
    v.hex.readUser  = cast(void*) ed;
    v.hex.revision  = &v.doc.revision;
    v.hex.replaceFn = &hexReplace;
    v.hex.insertFn  = &hexInsert;
    v.hex.removeFn  = &hexRemove;
    v.hex.undoFn    = &hexUndo;
    v.hex.redoFn    = &hexRedo;
    v.hex.groupFn   = &hexGroup;
    v.hex.writeUser = cast(void*) v;
    v.hex.colorFn   = &hexColor;
    v.hex.colorUser = cast(void*) v; // the view: holds the diff and marks
    v.hex.backFn     = &hexBack;
    v.hex.backSpanFn = &hexBackSpan;
    v.hex.backUser   = cast(void*) v;
    v.hex.spanFn     = &hexSpan;
    v.hex.spanUser   = cast(void*) v;
    v.hex.data      = null;
    v.hex.dataSize  = ed ? ed.size() : 0;
}

/// Bring view `v` up to date before drawing it: prefs, theme colors, charset,
/// locks, sizes.
public void ui_view_prepare(View* v)
{
    v.hex.minimap = prefs.minimap != Minimap.off;
    v.hex.minimapWidth = prefs.minimapWidth;
    v.hex.mapMode = prefs.minimap == Minimap.entropy ? HexMapMode.entropy : HexMapMode.classes;
    v.hex.colors = theme_hex();
    // A comparison recolors the colored side without touching its bytes.
    v.hex.colorStamp = theme_stamp() + (v.diff ? v.diff.stamp * 0x10000 : 0);

    // Charset is per document. Rebind each frame so moved tabs follow.
    v.hex.textFn    = &ui_charset_text;
    v.hex.textUser  = cast(void*) v.doc;
    v.hex.textLabel = v.doc.charset.id;

    // Other views of a busy document stay readable. Only the waiting view is
    // locked (its caret is about to move).
    v.hex.readOnly = ui_busy(v.doc) || v.doc.restricted;
    v.hex.locked   = ui_locked(v);
    if (ui_fixed(v.doc))
        v.hex.insertMode = false; // fixed size

    // The editor's size is authoritative across frames and panes.
    if (v.doc.editor)
        v.hex.dataSize = v.doc.editor.size();

    // For the reporting side: peer size (changed vs added) and drop the peer
    // block, so edits in either pane show. The other side never reads the peer.
    if (diff_reports(v))
    {
        IDocumentEditor peer = diff_peer(v).doc.editor;
        v.peerSize = peer ? peer.size() : 0;
        v.peerLen  = 0;
    }

    // Gaps on the colored side are bytes the base has alone.
    v.hex.cells = diff_cells(v);
    if (diff_reports(v))
        v.hex.colors.gap = theme_fg(Scheme.diff_changed);
    else
        v.hex.colors.gap = v.hex.colors.header;
}
