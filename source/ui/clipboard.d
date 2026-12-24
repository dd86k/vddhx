/// Copy, cut, paste, and undo.
module ui.clipboard;

import std.algorithm.comparison : min;
import std.array : Appender, appender;
import std.string : toStringz;

import address : address_digit;
import bookmarks;
import ddhx.editor : IDocumentEditor;
import ddlogger;
import hexview;
import ui;
import ui.hashes : hashes_selected;
import ui.fieldtree : fieldtree_copy;
import ui.inspector : inspector_copy, inspector_selected;
import ui.host;

package:

/// Copy size limit. Hex text is 3 chars per byte (~48 MB). Larger is refused.
enum COPY_MAX = 16 * 1024 * 1024;

/// Copy/Cut range in `v`, clamped. A bare caret is one byte (like Delete).
/// Returns: False if nothing to act on (no document, no caret, caret past the
///          end).
bool ui_selection(ref View v, out size_t low, out size_t high)
{
    if (v.doc.editor is null || v.hex.active == false)
        return false;

    size_t total = hex_total(v.hex);
    low  = hex_sel_low(v.hex);
    high = hex_sel_high(v.hex);
    if (total == 0 || low >= total)
        return false;
    if (high >= total)
        high = total - 1;
    return true;
}

/// Copy the selection as lowercase hex text, wrapped at the column count:
/// ---
/// de ad be ef ...
/// ---
/// ui_paste reads it back. On the hashes or inspector tab, the selected row.
/// On the structure tab, the selected field's value.
/// Returns: Whether it reached the clipboard (ui_cut only removes on success).
public bool ui_copy()
{
    if (focusedView.kind == ViewKind.hashes)
        return ui_hash_copy(&focusedDoc(), hashes_selected(&focusedView()));
    if (focusedView.kind == ViewKind.inspector)
        return inspector_copy(&focusedView(), inspector_selected(&focusedView()));
    if (focusedView.kind == ViewKind.fields)
        return fieldtree_copy(&focusedView());
    if (ui_on_hex() == false)
        return false;
    return copySelection(false);
}

/// Copy the selection as the text lane shows it (unmapped bytes as dots).
/// Unwrapped. Lossy, so ui_paste only accepts hex.
public bool ui_copy_text()
{
    if (ui_on_hex() == false)
        return false;
    return copySelection(true);
}

/// Ditto. `asText` selects the format.
bool copySelection(bool asText)
{
    size_t low, high;
    if (ui_selection(focusedView, low, high) == false)
        return false;

    size_t len = high - low + 1;
    if (len > COPY_MAX)
    {
        logWarning("copy refused: %s bytes selected, over the %s byte limit", len, COPY_MAX);
        return false;
    }

    int cols = focusedView.hex.columns > 0 ? focusedView.hex.columns : 16;
    Appender!(char[]) text = appender!(char[]);
    text.reserve(len * 3 + 1); // terminator. Glyphs can be 3 bytes

    // Chunked: selections can be large.
    ubyte[64 * 1024] buffer = void;
    size_t done;
    while (done < len)
    {
        size_t want = min(len - done, buffer.length);
        ubyte[] chunk = focusedDoc.editor.view(cast(long)(low + done), buffer[0 .. want]);
        if (chunk.length == 0)
            break; // avoid spinning
        foreach (i, ubyte b; chunk)
        {
            if (asText)
            {
                // Document charset, as drawn.
                const(char)[] glyph = focusedDoc.charset.glyph(b);
                if (glyph.length)
                    text.put(glyph);
                else
                    text.put('.');
                continue;
            }
            size_t at = done + i;
            if (at)
                text.put(at % cols == 0 ? '\n' : ' '); // rows like the panel
            text.put(HEX_DIGITS[b >> 4]);
            text.put(HEX_DIGITS[b & 0x0f]);
        }
        done += chunk.length;
    }
    if (host_copy(text.data) == false)
        return false;
    logDebug("copied %s byte(s) from %#x%s", done, low, asText ? " as text" : "");
    // Report characters, so the user can tell the copy happened.
    if (asText)
        ui_status("Copied %s character%s", done, done == 1 ? "" : "s");
    return true;
}

/// Copy, then remove the bytes only if the copy succeeded. A bare caret cuts
/// one byte.
public void ui_cut()
{
    if (ui_on_hex() == false)
        return;
    cutSelection(false);
}

/// Cut, putting the text form on the clipboard (Ctrl+Shift+C plus removal).
/// Can't be pasted back, see ui_copy_text.
public void ui_cut_text()
{
    if (ui_on_hex() == false)
        return;
    cutSelection(true);
}

/// Ditto.
void cutSelection(bool asText)
{
    Document* doc = &focusedDoc();
    View* view = &focusedView();
    if (ui_refuse_edit(doc))
        return;
    size_t low, high;
    if (ui_selection(*view, low, high) == false)
        return;
    if (copySelection(asText) == false)
        return;

    ui_end_typing(doc);
    try
        doc.editor.remove(cast(long) low, cast(long)(high - low + 1));
    catch (Exception e)
    {
        logError("cut failed: %s", e.msg);
        return;
    }
    ++doc.revision;
    structureEdited(doc, cast(long) low);
    ui_doc_shift(doc, cast(long) low, -cast(long)(high - low + 1));

    view.hex.dataSize = doc.editor.size();
    hex_set_caret(view.hex, low); // caret at the gap
}

/// Paste hex text at the caret.
///
/// Accepts ui_copy's format and variants: whitespace, commas, semicolons and
/// colons separate. 0x prefixes are skipped ("de ad", "DEAD", "0xde, 0xad").
/// Tokens must be whole bytes, else the paste is refused.
///
/// Overwrite replaces (growing past EOF), insert splices. A multi-byte
/// selection is replaced in either mode.
public void ui_paste()
{
    if (ui_on_hex() == false)
        return;
    Document* doc = &focusedDoc();
    View* view = &focusedView();
    if (doc.editor is null || ui_refuse_edit(doc))
        return;

    string clip = host_paste();
    if (clip is null)
        return;

    ubyte[] bytes = parseHexText(clip.toStringz);
    if (bytes.length == 0)
    {
        logWarning("paste refused: the clipboard does not hold hex byte pairs");
        return;
    }

    IDocumentEditor editor = doc.editor;
    size_t total = hex_total(view.hex);
    // Stale caret after an outside change.
    size_t low   = view.hex.active ? min(hex_sel_low(view.hex), total) : 0;
    size_t high  = view.hex.active ? min(hex_sel_high(view.hex), total) : 0;
    long pos = cast(long) low;

    // Remove the selection, then insert, as one undo step.
    long cut;
    if (high > low)
    {
        cut = cast(long)(high - low + 1);
        if (high >= total) cut = cast(long) total - pos; // exclude the append slot
    }
    // Past EOF: append regardless of mode.
    bool inserting = cut > 0 || view.hex.insertMode || low >= total;

    ui_end_typing(doc);
    bool ok;
    editor.beginGroup();
    try
    {
        if (cut > 0)
            editor.remove(pos, cut);
        if (inserting)
            editor.insert(pos, bytes.ptr, bytes.length);
        else
            editor.replace(pos, bytes.ptr, bytes.length);
        editor.endGroup();
        ok = true;
    }
    catch (Exception e)
    {
        logError("paste failed: %s", e.msg);
        editor.abortGroup();
    }
    if (ok)
    {
        ui_doc_shift(doc, pos, -cut);
        if (inserting)
            ui_doc_shift(doc, pos, cast(long) bytes.length);
    }

    // Refresh even on failure: without history, the remove stays.
    ++doc.revision;
    structureEdited(doc, pos);
    view.hex.dataSize = editor.size();
    hex_set_caret(view.hex, ok ? low + bytes.length : low);
    if (ok)
        logDebug("pasted %s byte(s) at %#x", bytes.length, low);
}

/// Parse clipboard hex text. Null unless the whole text is separated hex pairs
/// (no partial pastes). Formats: see ui_paste.
ubyte[] parseHexText(const(char)* text)
{
    static bool separator(char c)
    {
        return c == ' ' || c == '\t' || c == '\r' || c == '\n' ||
               c == ',' || c == ';'  || c == ':';
    }

    Appender!(ubyte[]) bytes = appender!(ubyte[]);
    for (const(char)* p = text; *p; )
    {
        if (separator(*p))
        {
            ++p;
            continue;
        }

        // Optional 0x, then digit pairs.
        if (p[0] == '0' && (p[1] == 'x' || p[1] == 'X') && address_digit(p[2]) >= 0)
            p += 2;

        size_t pairs;
        while (address_digit(*p) >= 0)
        {
            int hi = address_digit(*p++);
            int lo = address_digit(*p);
            if (lo < 0)
                return null; // lone digit
            ++p;
            bytes.put(cast(ubyte)((hi << 4) | lo));
            ++pairs;
        }
        if (pairs == 0)
            return null; // not a hex dump
    }
    return bytes.data;
}

unittest
{
    assert(parseHexText("de ad be ef") == [ 0xde, 0xad, 0xbe, 0xef ]);
    assert(parseHexText("DEADBEEF")    == [ 0xde, 0xad, 0xbe, 0xef ]);
    assert(parseHexText("0xde, 0xAD")  == [ 0xde, 0xad ]); // C-style
    assert(parseHexText("de ad\nbe ef") == [ 0xde, 0xad, 0xbe, 0xef ]);
    assert(parseHexText("de:ad;be")    == [ 0xde, 0xad, 0xbe ]);
    assert(parseHexText("  ").length == 0);
    assert(parseHexText("").length == 0);
    assert(parseHexText("de a") is null);       // half a byte
    assert(parseHexText("dead beefs") is null); // past 'f'
    assert(parseHexText("hello") is null);
    assert(parseHexText("0x") is null);       // prefix only
}

/// Undo or redo (`redo`) on the focused document, caret following. For menu and
/// omnibar routes, which take focus from the panel. Uses the panel's hooks.
public void ui_undo(bool redo)
{
    if (ui_on_hex() == false)
        return;
    Document *doc = &focusedDoc();
    if (doc.editor is null || ui_refuse_edit(doc))
        return;

    View *view = &focusedView();
    void* user = cast(void*) view;
    long at = redo ? hexRedo(user) : hexUndo(user);
    if (at < 0)
    {
        ui_status(redo ? "nothing to redo" : "nothing to undo");
        return;
    }
    hex_set_caret(view.hex, cast(size_t) at);
}
