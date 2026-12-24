/// Omnibar rows, previews and answers for each mode.
module ui.omni;

import std.algorithm.comparison : min;
import std.format : sformat;
import std.path : baseName;

import address : Address;
import bindings;
import bookmarks;
import ddhx.charset : charsets;
import ddlogger;
import hexview;
import omnibar;
import recent : recent_files, recent_label, recent_stamp;
import search;
import structure;
import dsl.load : dsl_formats;
import ui;
import ui.host;

package:

/// Bottom of the omnibar box as last drawn, in window pixels, 0 when closed.
/// Set by the drawing module.
__gshared int omniBottom;

/// Omnibar state and rows (rebuilt per frame, only grows).
__gshared Omnibar omni;
/// Ditto.
__gshared OmniItem[] omniItems;

/// Pane and tab per switcher row, parallel to `omniItems`. Indexed by row id.
struct OmniTab
{
    Pane* pane;
    size_t tab;
}
/// Ditto.
__gshared OmniTab[] omniTabs;

/// First switcher row id of the recent files, after the tabs.
enum int OMNI_RECENT = 1 << 20;
/// Recent files the switcher listed, indexed by row id minus OMNI_RECENT.
__gshared string[] omniRecent;
/// Ditto, row details, made when recent_stamp moves.
__gshared string[] omniRecentDetail;
/// recent_stamp the details were made for.
__gshared uint omniRecentFor = uint.max;

/// Which question the prompt is answering. OmniMode.prompt doesn't say.
enum PromptKind
{
    markName,
    columns,
    charset,
    address,
    openDevice,
    write,
    select,
    hash,
    structure,
}
/// Ditto. Only valid while the box is in OmniMode.prompt.
__gshared PromptKind promptKind;

/// Whether the omnibar has the keyboard, main checks before routing keys.
public bool ui_omni_active()
{
    return omni_shown(omni);
}

/// Whether the omnibar is open in a mode acting on the bytes (see
/// ui_bytes_focus).
bool ui_omni_bytes()
{
    if (omni_shown(omni) == false)
        return false;
    final switch (omni_mode(omni))
    {
    case OmniMode.switcher, OmniMode.command, OmniMode.help:
        return false;
    case OmniMode.address, OmniMode.find, OmniMode.inspect, OmniMode.bookmark, OmniMode.structure:
        return true;
    case OmniMode.prompt:
        return promptKind != PromptKind.openDevice;
    }
}

/// Toggle the omnibar on `prefix`'s mode (see omni_toggle). Ctrl+E,
/// Ctrl+Shift+P.
public void ui_omni_toggle(char prefix = 0)
{
    findGoal = FindGoal.next;
    omni_toggle(omni, prefix);
    if (omni_shown(omni) == false)
        focusedView.hex.takeFocus = true; // typing returns to the bytes
}

/// Open the omnibar on `prefix`'s mode without toggling. For menu items, so a
/// second click doesn't close it.
public void ui_omni_open(char prefix)
{
    findGoal = FindGoal.next;
    omni_show(omni, prefix);
}

/// Close the omnibar (Esc).
public void ui_omni_close()
{
    if (omni_shown(omni) == false)
        return;
    omni_hide(omni);
    focusedView.hex.takeFocus = true;
}

/// Omnibar rows for the current mode, rebuilt per frame.
const(OmniItem)[] ui_omni_items()
{
    rowUsed = 0; // reuse the arena
    size_t n;
    void put(string label, string detail, int id, bool marked = false, bool pinned = false,
        string keywords = null)
    {
        if (n >= omniItems.length)
            omniItems.length = n + 16;
        omniItems[n++] = OmniItem(label, detail, keywords, id, marked, pinned);
    }

    final switch (omni_mode(omni))
    {
    case OmniMode.switcher:
        // One row per view (one file in two panes is two places). Detail shows the
        // pane number (what Ctrl+1..9 takes) when split, else the path. The path is
        // matched either way. Row ids index omniTabs (pane + tab).
        size_t at;
        bool split = ui_pane_count() > 1;
        foreach (Pane* p; panes)
        {
            foreach (size_t ti, View* v; p.views)
            {
                if (at >= omniTabs.length)
                    omniTabs.length = at + 16;
                omniTabs[at] = OmniTab(p, ti);

                string path = v.doc.path.length ? v.doc.path : "not saved yet";
                string detail = path;
                if (split)
                {
                    char[32] where = void;
                    size_t used = sformat(where, "pane %s",
                        ui_ordinal(ui_pane_index(p) + 1)).length;
                    // Mark the current tab.
                    if (p is focused && ti == p.current)
                        used += sformat(where[used .. $], "  here").length;
                    detail = ui_row_text(where[0 .. used]);
                }

                put(ui_view_title(v), detail, cast(int) at,
                    v.doc.editor && v.doc.editor.edited(), false, path);
                ++at;
            }
        }

        // Recent files not open, after the tabs.
        const(string)[] files = recent_files();
        if (omniRecentFor != recent_stamp() || omniRecent.length != files.length)
        {
            omniRecentFor = recent_stamp();
            omniRecent = files.dup;
            omniRecentDetail = null;
            foreach (string f; files)
                omniRecentDetail ~= "recent  " ~ recent_label(f);
        }
        foreach (size_t i, string f; omniRecent)
            if (ui_find_document(f) is null)
                put(baseName(f), omniRecentDetail[i], OMNI_RECENT + cast(int) i, false, false, f);
        break;
    case OmniMode.command:
        foreach (ref immutable Entry e; COMMANDS)
            put(e.label, bind_keys(e.id), e.id, false, false, e.keywords);
        break;
    case OmniMode.address:
        // Pinned readout of the offset. Not filtered.
        string label, detail;
        ui_goto_preview(label, detail);
        put(label, detail, 0, false, true);
        break;
    case OmniMode.find:
        // Pinned readout of the pattern bytes. No search per frame.
        string flabel, fdetail;
        if (ui_find_preview(flabel, fdetail))
        {
            put(flabel, fdetail, FIND_RUN, false, true);
            break;
        }
        // No pattern yet: list prefixes, narrowed as typed. After a prefix, the
        // readout's "not yet" row stands instead.
        const(char)[] word = ui_find_word();
        if (search_prefixed(word))
        {
            put(flabel, fdetail, FIND_RUN, false, true);
            break;
        }
        // Pinned: matched by prefix here. The box's fuzzy ranking would misorder them.
        foreach (int i; 0 .. cast(int) SEARCH_PREFIXES.length)
            if (ui_find_offers(SEARCH_PREFIXES[i].text, word))
                put(SEARCH_PREFIXES[i].text, SEARCH_PREFIXES[i].what, i, false, true);
        if (n == 0)
            put("no prefix starts with that", "Esc to give up on it", FIND_RUN, false, true);
        break;
    case OmniMode.inspect:
        // A value after the type ("u32 1234"): one row saying what Enter writes.
        string ilabel, idetail;
        if (ui_inspect_preview(ilabel, idetail))
        {
            put(ilabel, idetail, 0, false, true);
            break;
        }
        ubyte[8] raw = void;
        View* iv = &focusedView();
        ubyte[] bytes = ui_inspect_bytes(iv, raw);
        char[64] value = void;
        char[128] named = void;
        // The field's own row also names what its number means ("2 (rgb)").
        string meaning = ui_inspect_meaning(iv);
        foreach (int i; 0 .. cast(int) INSPECT.length)
        {
            const(char)[] shown = ui_inspect_value(iv, i, bytes, value);
            bool field = ui_inspect_field(iv, i);
            if (field && meaning.length)
                shown = sformat(named, "%s (%s)", shown, meaning[0 .. min($, 48)]);
            put(ui_inspect_row(iv, i).label, ui_row_text(shown), i, field);
        }
        break;
    case OmniMode.bookmark:
        if (focusedDoc.marks.length == 0)
        {
            put("no bookmarks in this document", "Ctrl+B marks the selection",
                -1, false, true);
            break;
        }
        // Row id is the list index (offsets overflow int).
        foreach (size_t i, ref Bookmark mark; focusedDoc.marks)
        {
            char[48] head = void;
            size_t used = sformat(head, "%s", ui_offset(mark.at, true)).length;
            if (mark.length > 1)
                used += sformat(head[used .. $], " .. %s",
                    ui_offset(mark.at + mark.length - 1, true)).length;
            string bytes = ui_bookmark_bytes(mark);
            if (mark.name.length == 0)
            {
                put(ui_row_text(head[0 .. used]), bytes, cast(int) i);
                continue;
            }
            // Named marks show the name, with the address in the detail. Both searchable
            // ("@magic", "@1f40").
            char[128] detail = void;
            put(mark.name,
                ui_row_text(sformat(detail, "%s  %s", ui_offset(mark.at, true), bytes)),
                cast(int) i, false, false, ui_row_text(head[0 .. used]));
        }
        break;
    case OmniMode.structure:
        ui_field_rows(&put);
        break;
    case OmniMode.prompt:
        // Rows by prompt kind.
        final switch (promptKind)
        {
        case PromptKind.markName:
            string plabel, pdetail;
            ui_mark_name_preview(plabel, pdetail);
            put(plabel, pdetail, 0, false, true);
            break;
        case PromptKind.columns:
            ui_columns_rows(&put);
            break;
        case PromptKind.charset:
            ui_charset_rows(&put);
            break;
        case PromptKind.address:
            ui_address_rows(&put);
            break;
        case PromptKind.openDevice:
            ui_device_rows(&put);
            break;
        case PromptKind.write:
            string wlabel, wdetail;
            ui_write_preview(wlabel, wdetail);
            put(wlabel, wdetail, 0, false, true);
            break;
        case PromptKind.select:
            string slabel, sdetail;
            ui_select_preview(slabel, sdetail);
            put(slabel, sdetail, 0, false, true);
            break;
        case PromptKind.hash:
            ui_hash_rows(&put);
            break;
        case PromptKind.structure:
            ui_structure_rows(&put);
            break;
        }
        break;
    case OmniMode.help:
        // Prefixes, bound commands, then fixed keys. Stable sort keeps the order
        // unfiltered. rc names as keywords, to look up a binding.
        foreach (ref immutable Entry e; PREFIXES)
            put(e.label, e.keys, e.id);
        foreach (ref immutable Command c; BINDABLE)
            if (bind_keys(c.id).length)
                put(bind_command_label(c.id), bind_keys_all(c.id), -1, false, false, c.name);
        foreach (ref immutable Entry e; SHORTCUTS)
            put(e.label, e.keys, e.id);
        break;
    }
    return omniItems[0 .. n];
}

/// Search behind the '#' rows. Row ids are its span indices.
__gshared FieldSearch fieldSearch;

/// Whether the '#' list is still searching.
public bool ui_fields_busy()
{
    return omni_shown(omni) && omni_mode(omni) == OmniMode.structure && fieldSearch.done == false;
}

/// '#' rows: the matches so far, then what is missing from them. Pinned, being
/// ranked already.
void ui_field_rows(scope void delegate(string, string, int, bool, bool, string) put)
{
    StructureCache* c = &focusedDoc.structure;
    const(char)[] query = omni_query(omni);
    fields_step(fieldSearch, *c, query, focusedView.hex.offsetBase, FIELD_SLICE);
    if (fieldSearch.done == false)
        ui_wakeup(); // search on next frame

    bool whole;
    const(StructureSpan)[] spans = structure_spans(*c, fieldSearch.scanned, whole);
    if (spans.length == 0)
    {
        put(structure_name(*c).length ? "nothing parsed in this document" : "no structure for this document",
            "reads " ~ dsl_formats(), -1, false, true, null);
        return;
    }

    char[128] buf = void;
    foreach (size_t i; fieldSearch.rows)
    {
        const(StructureSpan) s = spans[i];
        string label = ui_row_text(field_trail(spans, i, buf));
        put(label, ui_row_text(sformat(buf, "%s  %d byte%s", ui_offset(s.at, true), s.length,
            s.length == 1 ? "" : "s")), cast(int) i, false, true, null);
    }

    long end = spans[$ - 1].at;
    if (fieldSearch.done == false)
    {
        long size = focusedDoc.editor.size();
        put(ui_row_text(sformat(buf, "searching, %d%%", size > 0 ? end * 100 / size : 0)), null, -1, false, true, null);
        return;
    }
    size_t listed = fieldSearch.rows.length;
    if (query.length && fieldSearch.matched > listed)
        put(ui_row_text(sformat(buf, "%d more, type more to narrow it down", fieldSearch.matched - listed)),
            null, -1, false, true, null);
    if (fieldSearch.cut)
        put(ui_row_text(sformat(buf, query.length ? "fields past %s not searched" : "more past %s, type to search",
            ui_offset(end, true))), null, -1, false, true, null);
}

/// Caret state before a '#' browse, restored if it's canceled. One at a time
/// (the box has the keyboard).
struct Preview
{
    View* view;
    size_t cursor;
    size_t anchor;
    long topRow;

    /// Caret as last set by the preview. If it differs when the box closes, the
    /// user moved it (e.g. clicked the grid): keep it.
    size_t setCursor;
    size_t setAnchor;

    bool active;
}
/// Ditto.
__gshared Preview preview;

/// Move the caret along the '#' list as rows are highlighted. Enter confirms.
/// Centered below the box, since a minimal reveal would land under it.
void ui_struct_preview(OmniMode mode)
{
    if (mode != OmniMode.structure || ui_omni_active() == false)
    {
        ui_preview_restore(); // mode changed or box closed
        return;
    }

    if (preview.active == false)
    {
        View* v = focused.views[focused.current];
        preview = Preview(v, v.hex.cursor, v.hex.anchor, hex_top(v.hex),
            v.hex.cursor, v.hex.anchor, true);
    }

    int id = omni_current(omni);
    StructureSpan s;
    if (id < 0 || structure_span(focusedDoc.structure, id, s) == false || s.length <= 0)
        return;

    ui_select_range(focusedView, cast(size_t) s.at, cast(size_t) s.length);
    hex_center(focusedView.hex, cast(size_t) s.at, omniBottom);
    preview.setCursor = focusedView.hex.cursor;
    preview.setAnchor = focusedView.hex.anchor;
}

/// Restore the caret from before the browse, unless moved since. No-op without
/// a browse.
void ui_preview_restore()
{
    if (preview.active == false)
        return;

    View* v = preview.view;
    if (v.hex.cursor == preview.setCursor && v.hex.anchor == preview.setAnchor)
    {
        v.hex.cursor = preview.cursor;
        v.hex.anchor = preview.anchor;
        hex_set_top(v.hex, preview.topRow);
    }
    preview = Preview.init;
}

/// Ditto, keeping the browse position (row taken).
void ui_preview_drop()
{
    preview = Preview.init;
}

/// Arena for computed row text (readouts, inspector values), avoiding per-row
/// allocations each frame. Only grows.
__gshared char[] rowArena;
/// Ditto.
__gshared size_t rowUsed;

/// Copy `text` into the arena. Valid until the next frame's rows.
string ui_row_text(const(char)[] text)
{
    if (rowUsed + text.length > rowArena.length)
        rowArena.length = (rowUsed + text.length) * 2 + 256;
    size_t at = rowUsed;
    rowArena[at .. at + text.length] = text;
    rowUsed += text.length;
    return cast(string) rowArena[at .. rowUsed];
}

/// Complete the highlighted row into the query ('/' prefixes, hash names):
/// replaces the partial word, keeps the rest, box stays open. Tab always. Enter
/// falls back to running on other rows.
/// Returns: false if nothing to complete.
bool ui_omni_complete(OmniMode mode, int id)
{
    if (mode == OmniMode.prompt && promptKind == PromptKind.hash)
        return ui_hash_complete(id);
    if (mode != OmniMode.find || id < 0 || id >= cast(int) SEARCH_PREFIXES.length)
        return false;

    // Own buffer: the tail slices the box text omni_refill overwrites. Sized for a
    // full box plus the longest prefix (sformat throws instead of truncating).
    // omni_refill trims.
    char[256] line = void;
    const(char)[] rest = omni_query(omni)[ui_find_word().length .. $];
    omni_refill(omni, sformat(line, "%s%s", SEARCH_PREFIXES[id].text, rest));
    return true;
}

/// Act on the taken row, in the mode its list was built for (a prefix typed
/// this frame only takes effect next frame). `transfer`: Shift, "bring here" in
/// the switcher, the other direction in find.
void ui_omni_accept(OmniMode mode, int id, bool transfer = false)
{
    final switch (mode)
    {
    case OmniMode.switcher:
        // Recent file: open it, Shift in the focused pane.
        if (id >= OMNI_RECENT && id - OMNI_RECENT < omniRecent.length)
        {
            cast(void) ui_open(omniRecent[id - OMNI_RECENT], transfer);
            break;
        }
        // Id indexes omniTabs (pane + tab).
        if (id < 0 || id >= omniTabs.length)
            break;
        Pane* from = omniTabs[id].pane;
        size_t tab = omniTabs[id].tab;
        // Transfer into the same pane is a plain jump.
        if (transfer && from !is focused)
            ui_move_view(from, tab, focused); // takes focus, like the jump
        else
            ui_select_tab_in(from, tab);
        break;
    case OmniMode.command:
        ui_omni_run(id);
        break;
    case OmniMode.address:
        // Reparse (offsets don't fit the int id). Invalid input just closes.
        Address a = ui_goto_target();
        if (a.ok)
        {
            hex_set_caret(focusedView.hex, cast(size_t) a.pos); // scrolls to it
            logDebug("went to %#x", a.pos);
        }
        focusedView.hex.takeFocus = true;
        break;
    case OmniMode.find:
        // Prefix rows complete, like Tab.
        if (ui_omni_complete(mode, id))
            break;
        // Remember the pattern for Find Next, like ddhx's find-replace.
        Needle needle;
        bool found = ui_find_needle(needle);
        if (found && ui_find_replacing() && findError)
        {
            ui_status("replace: %s", findError);
            found = false;
        }
        if (found)
        {
            lastNeedle = needle;
            haveNeedle = true;
            if (ui_find_replacing())
            {
                replaceNeedle = needle;
                replaceWith   = findWith;
            }
            final switch (ui_find_goal(transfer))
            {
            case FindGoal.next:
                ui_find_step(focusedView, false);
                break;
            case FindGoal.back:
                ui_find_step(focusedView, true);
                break;
            case FindGoal.markAll:
                ui_mark_all();
                break;
            case FindGoal.replace:
                ui_replace_step(focusedView);
                break;
            case FindGoal.replaceAll:
                ui_replace_all(focusedView);
                break;
            }
        }
        findGoal = FindGoal.next;
        focusedView.hex.takeFocus = true;
        break;
    case OmniMode.inspect:
        // Reparsed: the rows lag the query by a frame.
        if (ui_inspect_write())
        {
            focusedView.hex.takeFocus = true;
            break;
        }
        // No value typed: copy the row's to the clipboard.
        ubyte[8] raw = void;
        char[64] buf = void;
        View* iv = &focusedView();
        const(char)[] value = ui_inspect_value(iv, id, ui_inspect_bytes(iv, raw), buf);
        if (value.length && id >= 0)
        {
            if (host_copy(value))
                ui_status("copied %s", ui_inspect_row(iv, id).label);
        }
        focusedView.hex.takeFocus = true;
        break;
    case OmniMode.bookmark:
        if (id >= 0 && id < focusedDoc.marks.length)
            ui_mark_select(focusedView, id);
        focusedView.hex.takeFocus = true;
        break;
    case OmniMode.structure:
        // Id indexes the cached spans. No edits happened since the list was built.
        StructureSpan s;
        if (id >= 0 && structure_span(focusedDoc.structure, id, s) && s.length > 0)
        {
            // Select the field, so the status bar shows its length.
            ui_select_range(focusedView, cast(size_t) s.at, cast(size_t) s.length);
            logDebug("went to %s at %#x", s.name, s.at);
        }
        focusedView.hex.takeFocus = true;
        break;
    case OmniMode.prompt:
        // Name prompt: the text. Settings: the row (already previewed).
        final switch (promptKind)
        {
        case PromptKind.markName: ui_mark_name_commit(omni_query(omni)); break;
        case PromptKind.columns:  ui_columns_commit(id);                 break;
        case PromptKind.charset:
            if (id >= 0 && id < charsets.length)
                ui_charset_set(charsets[id]);
            break;
        case PromptKind.address:
            if (id >= 0 && id <= HexBase.max)
                ui_address_set(cast(HexBase) id);
            break;
        case PromptKind.openDevice:
            ui_device_commit(id);
            return; // opened tab has focus
        case PromptKind.write:    ui_write_commit(omni_query(omni));   break;
        case PromptKind.select:   ui_select_commit(omni_query(omni));  break;
        case PromptKind.hash:
            ui_hash_commit(id);
            return; // the hashes tab has focus, or the commit gave it back
        case PromptKind.structure: ui_structure_commit(id); break;
        }
        focusedView.hex.takeFocus = true;
        break;
    case OmniMode.help:
        focusedView.hex.takeFocus = true; // read-only sheet
        break;
    }
}
