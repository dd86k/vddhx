/// Find, replace, mark all, and element skip.
module ui.find;

import std.algorithm.comparison : min;
import std.ascii : toLower;
import std.format : sformat;
import std.system : Endian;

import bookmarks;
import ddlogger;
import edit : edit_parse_replace;
import hexview;
import omnibar;
import patterns : PatternRange;
import search;
import ui;

package:

/// The find box's parsed pattern, the part before `--` when replacing. Cached
/// across frames since the parser allocates; reparsed only when the text
/// changes.
bool ui_find_needle(out Needle needle)
{
    const(char)[] query = omni_query(omni);
    bool replacing = ui_find_replacing();

    // Byte order affects the result: reparse on change.
    bool fits = query.length <= findText.length;
    if (fits == false || findTextLen != query.length || findEndian != focusedDoc.endian
        || findReplacing != replacing || findText[0 .. findTextLen] != query)
    {
        findTextLen   = fits ? query.length : size_t.max;
        findEndian    = focusedDoc.endian;
        findReplacing = replacing;
        if (fits)
            findText[0 .. findTextLen] = query;
        if (replacing)
            findError = edit_parse_replace(query, findEndian, findNeedle, findHave, findWith);
        else
            findHave = search_parse(query, findNeedle, findEndian);
    }
    needle = findNeedle;
    return findHave;
}

/// Whether the find box takes a replacement too.
bool ui_find_replacing()
{
    return findGoal == FindGoal.replace || findGoal == FindGoal.replaceAll;
}

/// Row id for "run the search" (readout and notices). Other '/' ids index
/// SEARCH_PREFIXES; must not overlap.
enum int FIND_RUN = -1;

/// First query token, which must carry the prefix.
const(char)[] ui_find_word()
{
    const(char)[] query = omni_query(omni);
    size_t end;
    while (end < query.length && query[end] != ' ' && query[end] != '\t')
        ++end;
    return query[0 .. end];
}

/// Whether prefix `text` starts with the partial `word`, case-insensitively.
/// ddhx only accepts lowercase, which the row inserts.
bool ui_find_offers(const(char)[] text, const(char)[] word)
{
    if (word.length > text.length)
        return false;
    foreach (size_t i, char c; word)
        if (toLower(c) != text[i])
            return false;
    return true;
}

/// '/' readout: the pattern's bytes.
/// Returns: false if no pattern yet; `label`/`detail` then hold the notice.
bool ui_find_preview(out string label, out string detail)
{
    Needle needle;
    if (ui_find_needle(needle) == false)
    {
        // Name the prefix being typed; ddhx's parser doesn't say where it failed.
        immutable(SearchPrefix)* pfx = search_prefix_of(ui_find_word());
        label  = "not a pattern yet";
        detail = pfx ? pfx.what : "a pattern opens with what it is";
        return false;
    }

    // Bytes, '??' for any byte, '**' for a run, [min..max] for ranges. Truncated
    // here to keep the arena slice short.
    char[128] buf = void;
    size_t at;
    foreach (ushort element; needle.data[0 .. needle.length])
    {
        if (element == SEARCH_RANGE_TAIL)
            continue;
        char[48] word = void;
        const(char)[] text;
        if (element == SEARCH_ANY)
            text = "??";
        else if (element == SEARCH_RUN)
            text = "**";
        else if (element >= SEARCH_RANGE)
        {
            const(PatternRange)* range = &needle.ranges[element - SEARCH_RANGE];
            text = range.signed
                ? sformat(word, "[%d..%d]", cast(long) range.min, cast(long) range.max)
                : sformat(word, "[%u..%u]", range.min, range.max);
        }
        else
            text = sformat(word, "%02x", cast(ubyte) element);

        if (at + 1 + text.length > buf.length - 4) // @suppress(dscanner.suspicious.length_subtraction)
        {
            at += sformat(buf[at .. $], " ...").length;
            break;
        }
        if (at)
            buf[at++] = ' ';
        buf[at .. at + text.length] = text;
        at += text.length;
    }

    // With runs the count is a minimum; say so.
    size_t least = search_least(needle);
    char[64] count = void;
    label  = ui_row_text(buf[0 .. at]);
    string where = FIND_WHERE[findGoal];
    if (ui_find_replacing())
    {
        if (findGoal == FindGoal.replaceAll && focusedView.hex.anchor != focusedView.hex.cursor)
            where = "over every match in the selection";
        char[48] head = void;
        char[96] line = void;
        detail = ui_row_text(findError ? findError
            : sformat(line, "%s repeated, %s", ui_hex_head(findWith, head), where));
        return true;
    }
    detail = ui_row_text(sformat(count, least == needle.length
        ? "%u byte(s), %s" : "%u byte(s) or more, %s", least, where));
    return true;
}

/// Last searched pattern, for Find Next after the box closes.
__gshared Needle lastNeedle;
/// Ditto.
__gshared bool haveNeedle;

/// Find box parse cache, so frames don't reparse the same query. See
/// ui_find_needle.
__gshared Needle findNeedle;
/// Ditto.
__gshared bool findHave;
/// Ditto. size_t.max: nothing cached.
__gshared size_t findTextLen = size_t.max;
/// Ditto. Same size as the omnibar buffer.
__gshared char[192] findText;
/// Ditto, byte order used.
__gshared Endian findEndian;
/// Ditto, parsed as find-replace.
__gshared bool findReplacing;
/// Ditto, replacement bytes.
__gshared ubyte[] findWith;
/// Ditto, what's wrong with the replacement, or null.
__gshared string findError;

/// Last find-replace, for Replace Next.
__gshared Needle replaceNeedle;
/// Ditto.
__gshared ubyte[] replaceWith;

/// Where Replace Next resumes while `view`'s selection is still the last
/// replaced match. A one-byte match leaves no selection to start past.
struct ReplaceResume
{
    const(View)* view;     /// View the replace was in.
    size_t anchor, cursor; /// Its selection after.
    uint revision; /// Document revision after the replace.
    long next;     /// Past the match.
}
/// Ditto.
__gshared ReplaceResume replaceResume;

/// Search `v`'s document for the last pattern past the selection and select
/// the match. Always reports in the status bar, silence would look like a
/// dropped key.
///
/// Same bounds as ddhx's find-next/find-prev: forward starts past the
/// selection, backward only takes matches ending before it. A caret alone
/// bounds nothing going back.
void ui_find_step(ref View v, bool backward)
{
    if (haveNeedle == false)
    {
        ui_status("no pattern to find yet");
        return;
    }
    if (v.doc.editor is null || ui_refuse_busy(v.doc))
        return;

    // Copy: the box may change the pattern meanwhile. Match length comes from the
    // search since '*' varies.
    Needle needle = lastNeedle;
    long size = cast(long) hex_total(v.hex);
    long low  = cast(long) hex_sel_low(v.hex);
    long from = backward ? low - 1 : cast(long) hex_sel_high(v.hex) + 1;
    long stop = backward && v.hex.anchor != v.hex.cursor ? low : long.max;
    long at = -1;
    size_t length;
    ui_job(&v, (ref SearchContext ctx) {
        at = search_find(needle, from, size, backward, length, ctx, stop);
    }, (View* w) {
        if (at < 0)
        {
            ui_status("not found");
            return;
        }
        ui_select_range(*w, cast(size_t) at, length);
        ui_status("found at %s", ui_offset(at));
    });
}

/// Most matches ui_mark_all bookmarks in one go.
enum size_t MARK_ALL_MAX = 100_000;

/// What Enter in the find box does with the pattern.
enum FindGoal
{
    next,    /// Find forward from the caret
    back,    /// Find backward from the caret
    markAll, /// Bookmark every match
    replace,    /// Overwrite the next match, `NEEDLE -- REPLACEMENT`
    replaceAll, /// Ditto, every match
}

/// Find box readout per goal. The tag says the direction, so this says how to flip it.
immutable string[FindGoal.max + 1] FIND_WHERE = [
    "Shift+Enter goes back",
    "Shift+Enter goes forward",
    "bookmarks every match",
    "over the next match",
    "over every match from the caret on",
];

/// Find box tag per goal, shown at the right end of the box.
immutable string[FindGoal.max + 1] FIND_TAG = [
    "forward", "backward", "bookmark all", "replace", "replace all",
];

/// Find box goal. Back to next on any other opening.
__gshared FindGoal findGoal;

/// Goal Enter takes, `shift` swapping next and back.
FindGoal ui_find_goal(bool shift)
{
    if (shift == false || (findGoal != FindGoal.next && findGoal != FindGoal.back))
        return findGoal;
    return findGoal == FindGoal.next ? FindGoal.back : FindGoal.next;
}

/// Open the find box for `goal`.
void ui_find_prompt(FindGoal goal)
{
    if (ui_on_hex() == false)
        return;
    omni_show(omni, OMNI_FIND);
    findGoal = goal;
}

/// Open the find box to search backward from the caret.
public void ui_find_back_prompt()
{
    ui_find_prompt(FindGoal.back);
}

/// Toggle the find box searching backward. Ctrl+Shift+F.
public void ui_find_back_toggle()
{
    if (omni_shown(omni) && omni_mode(omni) == OmniMode.find && findGoal == FindGoal.back)
        ui_omni_close();
    else
        ui_find_back_prompt();
}

/// Open the find box to bookmark every match of the typed pattern.
public void ui_mark_all_prompt()
{
    ui_find_prompt(FindGoal.markAll);
}

/// Bookmark every match of the last pattern in the focused document. Marks
/// land together once the walk is done, so canceling adds none.
void ui_mark_all()
{
    View* v = &focusedView();
    if (v.doc.editor is null || ui_refuse_busy(v.doc))
        return;

    Needle needle = lastNeedle;
    long size = cast(long) hex_total(v.hex);
    Bookmark[] hits;
    bool full;
    ui_job(v, (ref SearchContext ctx) {
        search_all(needle, 0, size, (long at, size_t length) {
            if (hits.length == MARK_ALL_MAX)
            {
                full = true;
                return false;
            }
            hits ~= Bookmark(at, cast(long) length);
            return true;
        }, ctx);
    }, (View* w) {
        if (hits.length == 0)
        {
            ui_status("not found");
            return;
        }
        bookmark_add_all(w.doc.marks, hits);
        ui_status(full ? "bookmarked the first %u matches" : "bookmarked %u match(es)",
            hits.length);
    });
}

/// Open the find box for ddhx's `NEEDLE -- REPLACEMENT`, to overwrite the next
/// match, or every match (`all`).
public void ui_replace_prompt(bool all)
{
    if (ui_on_hex() == false)
        return;
    if (focusedDoc.editor is null || ui_refuse_edit(&focusedDoc()))
        return;
    ui_find_prompt(all ? FindGoal.replaceAll : FindGoal.replace);
}

/// Repeat the last find-replace in the focused view.
public void ui_replace_repeat()
{
    if (ui_on_hex() == false)
        return;
    ui_replace_step(focusedView);
}

/// A match to overwrite.
struct Match
{
    long at;     /// Offset.
    long length; /// Bytes.
}

/// Overwrite the next match of the last find-replace and select it. Like ddhx,
/// from past the selection or at the caret, without wrapping.
void ui_replace_step(ref View v)
{
    if (replaceWith.length == 0)
    {
        ui_status("no find-replace to repeat yet");
        return;
    }
    if (v.doc.editor is null || ui_refuse_edit(v.doc))
        return;

    Needle needle = replaceNeedle;
    const(ubyte)[] data = replaceWith;
    long size = cast(long) hex_total(v.hex);
    long from = v.hex.anchor != v.hex.cursor
        ? cast(long) hex_sel_high(v.hex) + 1 : cast(long) v.hex.cursor;
    ReplaceResume* r = &replaceResume;
    if (r.view is &v && r.anchor == v.hex.anchor && r.cursor == v.hex.cursor
        && r.revision == v.doc.revision)
        from = r.next;

    Match hit = Match(-1, 0);
    ui_job(&v, (ref SearchContext ctx) {
        search_all(needle, from, size, (long at, size_t length) {
            hit = Match(at, cast(long) length);
            return false;
        }, ctx);
    }, (View* w) {
        if (hit.at < 0)
        {
            ui_status("no match from here to the end");
            return;
        }
        if (ui_replace_hits(w, (&hit)[0 .. 1], data) == false)
            return;
        ui_select_range(*w, cast(size_t) hit.at, cast(size_t) hit.length);
        replaceResume = ReplaceResume(w, w.hex.anchor, w.hex.cursor, w.doc.revision,
            hit.at + hit.length);
        ui_status("replaced at %s", ui_offset(hit.at));
    });
}

/// Overwrite every match of the last find-replace in the selection, or from
/// the caret on, like ddhx's find-replace-all. Matches land together once the
/// walk is done, so canceling replaces none.
void ui_replace_all(ref View v)
{
    if (replaceWith.length == 0)
    {
        ui_status("no find-replace to repeat yet");
        return;
    }
    if (v.doc.editor is null || ui_refuse_edit(v.doc))
        return;

    Needle needle = replaceNeedle;
    const(ubyte)[] data = replaceWith;
    bool selected = v.hex.anchor != v.hex.cursor;
    long size = cast(long) hex_total(v.hex);
    long from = cast(long)(selected ? hex_sel_low(v.hex) : v.hex.cursor);
    long end  = selected ? min(cast(long) hex_sel_high(v.hex) + 1, size) : size;
    Match[] hits;
    ui_job(&v, (ref SearchContext ctx) {
        search_all(needle, from, end, (long at, size_t length) {
            hits ~= Match(at, cast(long) length);
            return true;
        }, ctx);
    }, (View* w) {
        if (hits.length == 0)
            ui_status(selected ? "not found in the selection" : "no match from here to the end");
        else if (ui_replace_hits(w, hits, data))
            ui_status("replaced %u match(es)", hits.length);
    });
}

/// Overwrite `hits` in `v`'s document with `data`, repeated or cut to each, as
/// one undo step. Returns: false if refused or failed, nothing changed.
bool ui_replace_hits(View* v, const(Match)[] hits, const(ubyte)[] data)
{
    Document* d = v.doc;
    if (ui_refuse_edit(d)) // turned read-only during the walk
        return false;

    ui_end_typing(d);
    bool ok;
    d.editor.beginGroup();
    try
    {
        foreach (ref const(Match) m; hits)
            d.editor.patternReplace(m.at, m.length, data.ptr, data.length);
        d.editor.endGroup();
        ok = true;
    }
    catch (Exception e)
    {
        logError("replace failed: %s", e.msg);
        ui_status("replace failed: %s", ui_clip(e.msg, 44));
        d.editor.abortGroup();
    }
    // Refresh even on failure, like paste.
    ++d.revision;
    structureEdited(d, hits[0].at);
    return ok;
}

/// Repeat the last search past the selection, so it doesn't refind the same
/// match.
public void ui_find_repeat(bool backward)
{
    if (ui_on_hex() == false)
        return;
    ui_find_step(focusedView, backward);
}

/// ddhx skip-back/forward: move past the run of identical elements at the
/// caret. Goes to the document edge if nothing differs.
///
/// The element is the caret byte, or the selection (walks records). The landed
/// element stays selected so it repeats (ddhx drops it).
///
/// `select` (Shift) keeps the anchor and selects the crossed bytes. It compares
/// byte-wise from the first unselected byte; comparing from where the last
/// press stopped would stall on its own run.
public void ui_skip_element(bool backward, bool select = false)
{
    if (ui_on_hex() == false)
        return;
    if (focusedDoc.editor is null || ui_refuse_busy(&focusedDoc()))
        return;

    long total = cast(long) hex_total(focusedView.hex);
    if (total <= 0)
        return;

    long from, len = 1;
    if (select)
    {
        from = cast(long) focusedView.hex.cursor + (backward ? -1 : 1);
        if (from < 0)
            return;
    }
    else
    {
        // From the selection's low end, like ddhx. Clamped: the selection may outlive
        // deleted bytes.
        from = cast(long) hex_sel_low(focusedView.hex);
        long high = cast(long) hex_sel_high(focusedView.hex);
        if (high >= total)
            high = total - 1;
        if (high >= from)
            len = high - from + 1;
        if (len > cast(long) SEARCH_ELEMENT_MAX)
        {
            ui_status("selection too long to skip over (max %u bytes)", SEARCH_ELEMENT_MAX);
            return;
        }
    }
    // Nothing after the append slot; backward still works.
    if (from >= total && backward == false)
        return;

    long at = -1;
    ui_job(&focusedView(), (ref SearchContext ctx) {
        at = search_skip(from, len, total, backward, ctx);
    }, (View* v) {
        if (at < 0)
            return;
        if (select)
            hex_extend_caret(v.hex, cast(size_t) skipRunEnd(v, from, at, backward, total));
        else if (len > 1)
            ui_select_range(*v, cast(size_t) at, cast(size_t) len);
        else
            hex_set_caret(v.hex, cast(size_t) at);
    });
}

/// Far end of the crossed run, given the landing `at`: one before it (that byte
/// ended the run), unless the walk hit the document edge, where `at` is the
/// run's last byte. Read back to tell which.
long skipRunEnd(View* v, long from, long at, bool backward, long total)
{
    if (from >= total) // append slot: the run was taken from here
        from = total - 1;

    ubyte ended, here;
    if (viewByte(v, cast(size_t) at, ended) && viewByte(v, cast(size_t) from, here)
        && ended == here)
        return at;
    return backward ? at + 1 : at - 1;
}
