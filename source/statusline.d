/// Status bar readout, expanded by ddhx's status format strings.
///
/// A ddhx session is one document seen through one view, so the session ddhx
/// reads is built per call from the view and its document.
/// Authors: dd86k <dd@dax.moe>
module statusline;

import std.string : stripRight;
import std.system : Endian;

import bookmarks : Bookmark;
import configuration : RC;
import ddhx.charset : Charset, ASCII;
import ddhx.editor : IDocumentEditor;
import ddhx.formatting : AddressType, WritingMode;
import hexview : HexBase;
import status : formatStatus, SliceWriter;

/// Default `status-format`: caret offset, entry mode, byte order at the caret,
/// bookmark name.
enum string STATUS_FORMAT = "%08p  %m  %O  %B";
/// Default `status-selection`, used when more than one byte is selected.
enum string STATUS_SELECTION = "%08p  %m  %O  (%v selected)  %B";

/// Facts the readout shows, from the focused view and its document.
struct StatusState
{
    IDocumentEditor editor; /// Document bytes, for sizes and the edited mark.
    string path;            /// Document path, empty for a scratch buffer.
    long cursor;            /// Caret offset.
    long selLow;            /// First selected byte.
    long selHigh;           /// Last selected byte, inclusive.
    HexBase base;           /// Offset base of the view.
    bool insert;            /// Insert mode, else overwrite.
    bool readonly;          /// Document refuses edits.
    Endian endian = Endian.littleEndian;    /// Document byte order.
    bool inField;           /// A structure field sets the byte order at the caret.
    Endian field;           /// That field's byte order.
    immutable(Charset)* charset = &ASCII;   /// Document character set.
    const(Bookmark)[] marks;    /// Document bookmarks, sorted.
}

/// Readout of `s` in `buf`, by `selection` above one selected byte, else by `normal`.
const(char)[] status_line(char[] buf, StatusState s, string normal, string selection)
{
    StatusSession session;
    session.rc.address_type = status_address(s.base);
    session.rc.writemode = s.readonly ? WritingMode.readonly :
        s.insert ? WritingMode.insert : WritingMode.overwrite;
    session.rc.endian = s.endian;
    session.inField = s.inField;
    session.field = s.field;
    session.rc.charset = s.charset;
    session.editor = s.editor;
    session.target = s.path;
    session.position_cursor = s.cursor;
    session.bookmarks = s.marks;

    StatusSelection sel = StatusSelection(s.selLow, s.selHigh, s.selHigh - s.selLow + 1);
    string fmt = sel.length > 1 ? selection : normal;

    SliceWriter writer = SliceWriter(buf);
    formatStatus(writer, fmt, &session, sel, cast(int) buf.length);
    return stripRight(buf[0 .. writer.length]);
}

private:

/// Stand-in for ddhx's Session, holding only what formatStatus reads.
struct StatusSession
{
    RC rc;
    IDocumentEditor editor;
    string target;
    long position_cursor;
    const(Bookmark)[] bookmarks;
    bool inField;
    Endian field;

    /// Byte order a structure field gives the caret, false if none does.
    bool field_endian(out Endian endian)
    {
        endian = field;
        return inField;
    }
}

/// Stand-in for ddhx's Selection, bounds inclusive.
struct StatusSelection
{
    long start, end, length;
}

/// ddhx address type for offset base `base`.
AddressType status_address(HexBase base)
{
    final switch (base)
    {
    case HexBase.hex: return AddressType.hex;
    case HexBase.dec: return AddressType.dec;
    case HexBase.oct: return AddressType.oct;
    }
}

unittest
{
    import ddhx.editor.dummy : DummyDocumentEditor;

    char[128] buf = void;
    StatusState s;
    s.editor = new DummyDocumentEditor(new immutable(ubyte)[0x100]);
    s.cursor = 0x2a;
    s.selLow = s.selHigh = 0x2a;
    s.marks = [ Bookmark(0x20, 16, "header") ];

    assert(status_line(buf, s, STATUS_FORMAT, STATUS_SELECTION) == "0000002a  OVR  LE  header");

    // Offset follows the view's base, mode and byte order the view and document.
    s.base = HexBase.dec;
    s.insert = true;
    s.endian = Endian.bigEndian;
    s.marks = null;
    assert(status_line(buf, s, STATUS_FORMAT, STATUS_SELECTION) == "00000042  INS  BE");
    s.readonly = true;
    assert(status_line(buf, s, "%m", null) == "R/O");

    // A selection switches formats, a range one included.
    s.base = HexBase.hex;
    s.selLow = 0x20;
    assert(status_line(buf, s, STATUS_FORMAT, "%V (%v)") == "20-2a (11)");
    assert(status_line(buf, s, STATUS_FORMAT, STATUS_SELECTION) == "0000002a  R/O  BE  (11 selected)");

    // A field of the other order shows after the document's.
    s.inField = true;
    s.field = Endian.littleEndian;
    assert(status_line(buf, s, STATUS_FORMAT, STATUS_SELECTION) == "0000002a  R/O  BE[LE]  (11 selected)");
    assert(status_line(buf, s, "%E", "%E") == "BE");
    s.field = Endian.bigEndian;
    assert(status_line(buf, s, "%O", "%O") == "BE");
}
