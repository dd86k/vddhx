/// Caret commands, go to offset, and range selection.
module ui.navigate;

import std.format : sformat;
import std.string : strip;

import address : Address, address_parse;
import edit : EditRequest, edit_range;
import hexview;
import omnibar;
import ui;

package:

/// Offset the ':' text resolves to against the focused document (see address).
Address ui_goto_target()
{
    return address_parse(omni_query(omni), cast(long) focusedView.hex.cursor,
        cast(long) hex_total(focusedView.hex));
}

/// ':' row text: target offset, or the syntax hint while invalid.
void ui_goto_preview(out string label, out string detail)
{
    Address a = ui_goto_target();
    if (a.ok == false)
    {
        label  = "offset: 1234, 0x1f40, 0b1011, +16, -16, %50";
        detail = "waiting for an offset";
        return;
    }

    char[96] buf = void;
    size_t total = hex_total(focusedView.hex);
    label = ui_row_text(sformat(buf, "Go to %s", ui_offset(a.pos, true)));

    // Show the absolute offset and percentage.
    int percent = total ? cast(int)((a.pos * 100) / cast(long) total) : 0;
    if (a.clamped)
        detail = ui_row_text(sformat(buf,
            "%u, clamped to the document (%u bytes)", a.pos, total));
    else
        detail = ui_row_text(sformat(buf,
            "%u of %u bytes, %d%%", a.pos, total, percent));
}

/// Select `len` bytes at `start` and scroll to it. Caret on the last byte so
/// Shift+arrows extend from there.
void ui_select_range(ref View v, size_t start, size_t len)
{
    hex_set_caret(v.hex, start); // clamps, activates, scrolls
    if (len > 1)
    {
        size_t total = hex_total(v.hex);
        size_t end = start + len - 1;
        if (end >= total && total)
            end = total - 1;
        v.hex.cursor = end;
    }
}

/// Range selection being typed (ddhx's select): target view, its caret, and
/// the last parse, reused while the text is unchanged.
struct SelectPrompt
{
    View* view;
    long cursor;    /// Caret when opened, what `.` stands for.
    string text;
    bool parsed;
    string error;
    long start, length;
}
/// Ditto.
__gshared SelectPrompt selectPrompt;

/// Prompt for a range to select, like ddhx's select.
public void ui_select_prompt()
{
    if (ui_on_hex() == false)
        return;
    View* v = &focusedView();
    if (v.doc.editor is null || ui_refuse_busy(v.doc))
        return;

    selectPrompt = SelectPrompt(v, cast(long) v.hex.cursor);
    promptKind = PromptKind.select;
    omni_prompt(omni, "range: 0x100:0x1ff, 0x100:+16, 16, .:$");
}

/// Parse `typed` into `start` and `length`, the end clamped to the last byte.
/// Returns: null, or what's wrong.
string ui_select_parse(const(char)[] typed, out long start, out long length)
{
    SelectPrompt* s = &selectPrompt;
    if (s.parsed == false || s.text != typed)
    {
        s.text   = typed.idup;
        s.parsed = true;
        s.error  = ui_select_resolve(strip(s.text), s.cursor, s.view.doc.editor.size(),
            s.start, s.length);
    }
    start  = s.start;
    length = s.length;
    return s.error;
}

/// Resolve range `text` against `cursor` and the document `size`.
/// Returns: null, or what's wrong.
string ui_select_resolve(string text, long cursor, long size, ref long start, ref long length)
{
    if (size == 0)
        return "the document is empty";
    if (text.length == 0)
        return "type a range";

    EditRequest req;
    string error = edit_range(text, cursor, size, req);
    if (error)
        return error;
    if (req.start >= size)
        return "range starts past the end";
    start  = req.start;
    length = req.start + req.length > size ? size - req.start : req.length;
    return null;
}

/// Select prompt row: what Enter selects, or what's wrong.
void ui_select_preview(out string label, out string detail)
{
    long start, length;
    string error = ui_select_parse(omni_query(omni), start, length);
    if (error)
    {
        label  = "Select";
        detail = ui_row_text(error);
        return;
    }
    char[96] buf = void;
    label  = ui_row_text(sformat(buf, "Select %d byte(s) at %s", length, ui_offset(start, true)));
    detail = ui_row_text(sformat(buf, "to %s", ui_offset(start + length - 1, true)));
}

/// Select the range in `typed`, caret on its last byte.
void ui_select_commit(const(char)[] typed)
{
    long start, length;
    string error = ui_select_parse(typed, start, length);
    if (error)
    {
        ui_status("select: %s", error);
        return;
    }
    if (ui_refuse_busy(selectPrompt.view.doc))
        return;
    ui_select_range(*selectPrompt.view, cast(size_t) start, cast(size_t) length);
}

/// Move the caret for key binding `id` (CMD_LEFT .. CMD_SELECT_PAGE_DOWN).
void ui_caret(int id)
{
    if (ui_on_hex() == false || focusedDoc.editor is null)
        return;
    HexMove m;
    switch (id)
    {
    case CMD_LEFT,      CMD_SELECT_LEFT:      m = HexMove.left;     break;
    case CMD_RIGHT,     CMD_SELECT_RIGHT:     m = HexMove.right;    break;
    case CMD_UP,        CMD_SELECT_UP:        m = HexMove.up;       break;
    case CMD_DOWN,      CMD_SELECT_DOWN:      m = HexMove.down;     break;
    case CMD_HOME,      CMD_SELECT_HOME:      m = HexMove.home;     break;
    case CMD_END,       CMD_SELECT_END:       m = HexMove.end;      break;
    case CMD_TOP,       CMD_SELECT_TOP:       m = HexMove.top;      break;
    case CMD_BOTTOM,    CMD_SELECT_BOTTOM:    m = HexMove.bottom;   break;
    case CMD_PAGE_UP,   CMD_SELECT_PAGE_UP:   m = HexMove.pageUp;   break;
    case CMD_PAGE_DOWN, CMD_SELECT_PAGE_DOWN: m = HexMove.pageDown; break;
    case CMD_VIEW_UP:                         m = HexMove.viewUp;   break;
    case CMD_VIEW_DOWN:                       m = HexMove.viewDown; break;
    default: return;
    }
    hex_move(focusedView.hex, m, id >= CMD_SELECT_LEFT);
}
