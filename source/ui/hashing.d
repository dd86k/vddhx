/// Hash prompt, hash jobs, and the hash results of a document.
module ui.hashing;

import std.algorithm.searching : canFind;
import std.format : sformat;
import std.string : strip;
import std.uni : sicmp;

import hashes;
import omnibar;
import search;
import ui;
import ui.host;

package:

/// Hash prompt: the document and the range it opened on.
struct HashPrompt
{
    Document* doc;
    long at, length;
    /// Range as the hashes tab lists it, in the opening view's offset base.
    string range;
}
/// Ditto.
__gshared HashPrompt hashPrompt;

/// Hash prompt row id that runs the typed names.
enum int HASH_RUN = -1;

/// Prompt for hash names, over the selection or else the whole document.
public void ui_hash_prompt()
{
    View* v = &focusedView();
    if (v.kind == ViewKind.settings || v.doc.editor is null)
        return;
    Document* d = v.doc;
    char[96] buf = void;
    size_t low, high;
    if (v.kind == ViewKind.hex && ui_selection(*v, low, high) && high > low)
    {
        long n = cast(long)(high - low + 1);
        hashPrompt = HashPrompt(d, low, n,
            sformat(buf, "%s .. %s, %d bytes", ui_offset(low), ui_offset(high), n).idup);
    }
    else
    {
        long n = cast(long) d.editor.size();
        hashPrompt = HashPrompt(d, 0, n,
            sformat(buf, "whole, %d byte%s", n, n == 1 ? "" : "s").idup);
    }
    promptKind = PromptKind.hash;
    omni_prompt(omni, "md5 sha256 ...");
}

/// Last word of the hash prompt, empty after a separator.
const(char)[] ui_hash_word(const(char)[] query)
{
    size_t i = query.length;
    while (i > 0 && query[i - 1] != ' ' && query[i - 1] != ',')
        --i;
    return query[i .. $];
}

/// Hash prompt rows: what Enter hashes, then the names the last word starts.
/// An empty last word lists the names not picked yet.
void ui_hash_rows(scope void delegate(string, string, int, bool, bool, string) put)
{
    const(char)[] query = omni_query(omni);
    const(char)[] word = ui_hash_word(query);
    char[192] buf = void;

    HashSet set;
    const(char)[] bad = strip(query).length ? hash_parse(query, set) : null;
    bool typing = bad !is null && bad.ptr == word.ptr; // only the last word is off
    if (bad is null && set)
    {
        size_t used;
        foreach (size_t i, ref immutable Hash h; HASHES)
            if (set & (1u << i))
                used += sformat(buf[used .. $], used ? ", %s" : "%s", h.label).length;
        put(ui_row_text(buf[0 .. used]), hashPrompt.range, HASH_RUN, false, true, null);
    }
    else if (bad !is null && typing == false)
        put(ui_row_text(sformat(buf, "no hash named %s", bad)), null, HASH_RUN, false, true, null);

    // Names the last word starts, besides itself.
    bool offered;
    foreach (size_t i, ref immutable Hash h; HASHES)
    {
        bool shown = word.length == 0 ? (set & (1u << i)) == 0
            : h.name.length > word.length && sicmp(h.name[0 .. word.length], word) == 0;
        if (shown == false)
            continue;
        put(h.name, h.label, cast(int) i, false, true, null);
        offered = true;
    }
    if (typing && offered == false)
        put(ui_row_text(sformat(buf, "no hash named %s", word)), null, HASH_RUN, false, true, null);
}

/// Hash prompt text with row `id`'s name in place of the last word, into
/// `buf`. Other rows keep the text.
const(char)[] ui_hash_filled(int id, char[] buf)
{
    const(char)[] query = omni_query(omni);
    if (id < 0 || id >= cast(int) HASHES.length)
        return query;
    const(char)[] word = ui_hash_word(query);
    return sformat(buf, "%s%s", query[0 .. $ - word.length], HASHES[id].name);
}

/// Tab on a hash name row: complete the last word, then a space for the next.
bool ui_hash_complete(int id)
{
    if (id < 0 || id >= cast(int) HASHES.length)
        return false;
    // Own buffer: omni_refill overwrites the text the query slices.
    char[256] line = void; // a full box and the longest name
    const(char)[] filled = ui_hash_filled(id, line[0 .. $ - 1]);
    line[filled.length] = ' ';
    omni_refill(omni, line[0 .. filled.length + 1]);
    return true;
}

/// Enter in the hash prompt: a name row completes the last word first, then
/// every typed name runs.
void ui_hash_commit(int id)
{
    char[256] line = void; // a full box and the longest name
    HashSet set;
    const(char)[] bad = hash_parse(ui_hash_filled(id, line), set);
    if (bad !is null || set == 0)
    {
        if (bad !is null)
            ui_status("no hash named %s", ui_clip(bad.idup, 32));
        focusedView.hex.takeFocus = true;
        return;
    }
    HashPrompt p = hashPrompt;
    if (canFind(docs, p.doc) == false || p.doc.editor is null || ui_refuse_busy(p.doc))
    {
        focusedView.hex.takeFocus = true;
        return;
    }

    View* v = ui_hashes_open(p.doc);
    string[] hex;
    ui_job(v, (ref SearchContext ctx) {
        hex = hash_range(set, p.at, p.length, ctx);
    }, (View* w) {
        if (hex is null)
            return;
        uint run = w.doc.hashes.length ? w.doc.hashes[$ - 1].run + 1 : 0;
        size_t n;
        foreach (size_t i, ref immutable Hash h; HASHES)
            if (set & (1u << i))
                w.doc.hashes ~= HashResult(run, h.label, p.range, hex[n++]);
    }, null, JobKind.hash);
}

/// Bring `d`'s hashes tab to front, opened after the focused tab if none.
View* ui_hashes_open(Document* d)
{
    foreach (Pane* p; panes)
    {
        foreach (size_t i, View* v; p.views)
        {
            if (v.doc is d && v.kind == ViewKind.hashes)
            {
                ui_select_tab_in(p, i);
                return v;
            }
        }
    }

    View* v = newView(d);
    v.kind = ViewKind.hashes;
    Pane* p = focused;
    size_t at = p.current + 1;
    p.views = p.views[0 .. at] ~ v ~ p.views[at .. $];
    ui_select_tab_in(p, at);
    return v;
}

/// Copy hash result `index` of `d` to the clipboard. False if none or it failed.
public bool ui_hash_copy(const(Document)* d, size_t index)
{
    if (index >= d.hashes.length || host_copy(d.hashes[index].digest) == false)
        return false;
    ui_status("copied %s", d.hashes[index].label);
    return true;
}

/// Forget `d`'s hash results.
public void ui_hashes_clear(Document* d)
{
    d.hashes = null;
}
