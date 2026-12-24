/// Omnibar: floating quick-open box with a filtered list. Enter takes the
/// highlighted row. The first character selects the mode:
///
///   (nothing)  open documents (tab switcher)
///   >          commands
///   :          go to offset (ddhx goto syntax)
///   /          find pattern
///   =          inspect bytes at caret position
///   @          bookmarks
///   #          structure fields
///   ?          shortcut sheet (read-only)
///
/// Computed modes hand in a single pinned row (never filtered) and rewrite it
/// as a live preview. Callers with their own matching pin all rows. '/' does
/// this for prefixes, and omni_refill writes the chosen one back.
///
/// omni_prompt opens a prefix-less mode for caller questions (bookmark name,
/// columns). The whole text is the answer. Its hint replaces the prefix sheet.
///
/// Matching and selection live here, `ui.omnibox` draws the box. The caller
/// rebuilds rows for omni_mode each frame. Rows are matched against the query
/// from the start of the frame, so the list lags the text by one frame.
/// Authors: dd86k <dd@dax.moe>
module omnibar;

import std.algorithm.comparison : clamp, max, min;
import std.ascii : toLower;

// Mode prefix characters.
enum char OMNI_COMMAND = '>';   // @suppress(dscanner.style.undocumented_declaration)
enum char OMNI_ADDRESS = ':';   // @suppress(dscanner.style.undocumented_declaration)
enum char OMNI_FIND    = '/';   // @suppress(dscanner.style.undocumented_declaration)
enum char OMNI_INSPECT = '=';   // @suppress(dscanner.style.undocumented_declaration)
enum char OMNI_BOOKMARK = '@';  // @suppress(dscanner.style.undocumented_declaration)
enum char OMNI_STRUCTURE = '#'; // @suppress(dscanner.style.undocumented_declaration)
enum char OMNI_HELP    = '?';   // @suppress(dscanner.style.undocumented_declaration)

/// Current mode, from the first character.
enum OmniMode
{
    switcher,   /// No prefix: caller's default (open tabs).
    command,    /// '>': run a command
    address,    /// ':': offset, parsed from the query.
    find,       /// '/': pattern, parsed from the query.
    inspect,    /// '=': one row per type.
    bookmark,   /// '@': bookmark list
    structure,  /// '#': structure list (of fields)
    help,       /// '?': help list
    prompt,     /// Raised by omni_prompt: free-text answer from user.
}

/// User action in response to omnibar.
enum OmniAction
{
    none,    /// Still open.
    accept,  /// Row taken (Enter or click). Box closed.
    /// Tab: fill the row into the query (omni_refill), keep the box up. Ignored by
    /// modes without completion. Never closes the box.
    complete,
    /// Shift+accept: "bring it here" instead of "go to it". Meaning is per mode.
    transfer,
    dismiss, /// Lost focus, closed without taking anything.
}

/// One row. The caller fills these each frame.
struct OmniItem
{
    /// Left-aligned, elided.
    string label;
    /// Right-aligned, dimmed (path, shortcut, hint). Matched, ranked below label.
    string detail;
    /// Hidden aliases ("diff" for "Compare With..."), ranked like `detail`.
    /// Separate from the label so translations can keep English aliases.
    string keywords;
    /// Returned on accept (tab index, command code). -1: no action.
    int id = -1;
    /// Accent dot: unsaved changes, the current tab, the field under the caret.
    bool marked;
    /// Never filtered, sorted first. For computed modes.
    bool pinned;
}

/// Persistent state. Keep across frames.
struct Omnibar
{
    private:

    // Open, set by omni_show and omni_hide.
    bool shown;
    // Set by omni_prompt: text is an answer, not a query.
    bool prompting;
    // Placeholder for an empty prompt. Empty for none.
    string hint;
    // Dimmed word at the box's right end, set per frame by omni_tag. Empty for none.
    string tag;
    // Take focus with the caret at the end on the next frame.
    bool focusWanted;
    // Query including prefix, NUL-terminated.
    char[TEXT_MAX] text = 0;
    // Highlighted row and first visible row. Scroll follows selection moves, but
    // the wheel doesn't move the selection.
    int selected;
    int scroll;
    // Matches, best first, and scores. Only grows, so steady lists don't allocate.
    OmniItem[] matches;
    int[] scores;
    // Highlighted id as of the last draw. See omni_current.
    int current = -1;
}

/// Whether the box is open (and owns the keyboard).
bool omni_shown(ref const(Omnibar) o)
{
    return o.shown;
}

/// Open the box with `prefix` (0: default mode).
void omni_show(ref Omnibar o, char prefix = 0)
{
    o.shown = true;
    o.prompting = false;
    o.tag = null;
    o.focusWanted = true;
    o.selected = 0;
    o.scroll = 0;
    o.text[0] = prefix;
    o.text[prefix ? 1 : 0] = 0;
}

/// Open the box for a caller question, prefilled with `seed` (e.g. the current
/// bookmark name). The caller handles OmniMode.prompt rows and reads the answer
/// via omni_query or the accepted id.
///
/// `hint`: placeholder when empty, replacing the prefix sheet. Empty for none.
void omni_prompt(ref Omnibar o, string hint = null, const(char)[] seed = null)
{
    omni_show(o);
    o.prompting = true;
    o.hint = hint;

    // o.text is fixed-size, subtraction is safe.
    size_t n = seed.length < o.text.length ? seed.length
        : o.text.length - 1; // @suppress(dscanner.suspicious.length_subtraction)
    o.text[0 .. n] = seed[0 .. n];
    o.text[n] = 0;
}

/// Show `tag` at the right end of the query box (e.g. the find direction), hidden
/// when the query runs into it. Null for none.
void omni_tag(ref Omnibar o, string tag)
{
    o.tag = tag;
}

/// Start the highlight on `index` (for lists whose current value is a row).
/// Indexes the caller's rows as given. Typing resets to the best match.
void omni_select(ref Omnibar o, int index)
{
    o.selected = max(index, 0);
    o.scroll = 0;
}

/// Close the box. Text is kept until the next omni_show.
void omni_hide(ref Omnibar o)
{
    o.shown = false;
    o.current = -1;
}

/// Set the query (after the prefix), keep the box open, caret at the end. For
/// completion modes, after taking a row closed the box.
/// `query` must not slice the box's text (omni_query does). Copy it first.
void omni_refill(ref Omnibar o, const(char)[] query)
{
    o.shown = true;
    o.focusWanted = true;
    o.selected = 0;
    o.scroll = 0;

    size_t at = omni_start(o);
    size_t n = query.length;
    if (n > o.text.length - at - 1)
        n = o.text.length - at - 1;
    o.text[at .. at + n] = query[0 .. n];
    o.text[at + n] = 0;
}

/// Highlighted row id, for modes that preview as the list is walked ('#').
/// Set by omni_frame.
/// Returns: -1 when closed or empty.
int omni_current(ref const(Omnibar) o)
{
    return o.current;
}

/// Open `prefix`'s mode, or close if already in it. Another mode's key switches.
void omni_toggle(ref Omnibar o, char prefix = 0)
{
    if (o.shown && omni_mode(o) == omni_prefix_mode(prefix))
        omni_hide(o);
    else
        omni_show(o, prefix);
}

/// Mode from the first character. Prompts can't be changed by typing.
OmniMode omni_mode(ref const(Omnibar) o)
{
    return o.prompting ? OmniMode.prompt : omni_prefix_mode(o.text[0]);
}

/// Query after the prefix, leading blanks stripped (": 20" == ":20"). For
/// computed modes and acting on taken rows. Slices the box's buffer. Valid until
/// the next keystroke.
const(char)[] omni_query(ref const(Omnibar) o)
{
    // Prompt text is kept as typed.
    size_t at = omni_start(o);
    if (o.prompting == false)
        while (at < o.text.length && o.text[at] == ' ')
            ++at;
    size_t end = at;
    while (end < o.text.length && o.text[end])
        ++end;
    return o.text[at .. end];
}

/// Whole box text, prefix included. Slices the box's buffer.
const(char)[] omni_text(ref const(Omnibar) o)
{
    return o.text[0 .. omni_textlen(o)];
}

/// Replace the box text with what the user typed: the list starts over at the
/// best row. Cut to the buffer size.
void omni_type(ref Omnibar o, const(char)[] s)
{
    size_t n = min(s.length, o.text.length - 1);
    o.text[0 .. n] = s[0 .. n];
    o.text[n] = 0;
    o.selected = 0;
    o.scroll = 0;
}

/// Placeholder for an empty box: the prompt's hint, else the prefix sheet.
string omni_hint(ref const(Omnibar) o)
{
    return o.prompting ? o.hint : HINT;
}

/// Tag set by omni_tag, null for none.
string omni_tag_text(ref const(Omnibar) o)
{
    return o.tag;
}

/// Whether the box asked for focus with the caret at the end since the last
/// call (opened, refilled).
bool omni_take_focus(ref Omnibar o)
{
    bool wanted = o.focusWanted;
    o.focusWanted = false;
    return wanted;
}

/// Highlighted row index into `rows` (from omni_filter), clamped to them.
/// Also sets the id omni_current reports.
int omni_highlight(ref Omnibar o, const(OmniItem)[] rows)
{
    if (o.selected >= rows.length)
        o.selected = rows.length ? cast(int) rows.length - 1 : 0;
    o.current = rows.length ? rows[o.selected].id : -1;
    return o.selected;
}

/// Move the highlight `delta` rows of `count`, `visible` at once. Steps wrap,
/// pages (`wrap` false) stop at the ends. The list scrolls to follow.
void omni_move(ref Omnibar o, int count, int delta, bool wrap, int visible)
{
    if (count <= 0)
        return;
    int at = o.selected + delta;
    if (wrap)
        at = ((at % count) + count) % count;
    else
        at = clamp(at, 0, count - 1);
    o.selected = at;
    if (o.scroll > at)
        o.scroll = at;
    if (o.scroll < at - visible + 1)
        o.scroll = at - visible + 1;
}

/// Keep the highlight on the same row while results come in: `was` listed
/// before, `rows` now. The first row stays first, to follow the best match.
void omni_follow(ref Omnibar o, const(OmniItem)[] was, const(OmniItem)[] rows)
{
    if (o.selected <= 0 || o.selected >= was.length || was[o.selected].id < 0)
        return;
    int id = was[o.selected].id;
    foreach (size_t i, ref const(OmniItem) it; rows)
        if (it.id == id)
        {
            o.scroll += cast(int) i - o.selected;
            o.selected = cast(int) i;
            return;
        }
}

/// Highlight row `index`, as for a click.
void omni_pick(ref Omnibar o, int index)
{
    o.selected = max(index, 0);
}

/// First visible row, clamped for `count` rows with `visible` shown.
int omni_scroll(ref Omnibar o, int count, int visible)
{
    o.scroll = clamp(o.scroll, 0, max(count - visible, 0));
    return o.scroll;
}

/// Scroll the list `rows` rows, the highlight stays. See omni_scroll.
void omni_wheel(ref Omnibar o, int rows)
{
    o.scroll += rows;
}

/// Notice shown in place of rows when nothing matches.
enum string OMNI_EMPTY = "no matches";


private:

/// Placeholder, also shown when nothing matches.
enum string HINT  = "tabs, > commands, : go to, / find, = inspect, @ bookmarks, ? keys";

/// Query buffer size. Fits long paths.
enum size_t TEXT_MAX = 192;

/// Query start: past the prefix, if the mode has one.
size_t omni_start(ref const(Omnibar) o)
{
    if (o.prompting)
        return 0;
    return omni_prefix_mode(o.text[0]) == OmniMode.switcher ? 0 : 1;
}

/// Text length up to the terminator.
size_t omni_textlen(ref const(Omnibar) o)
{
    size_t n;
    while (n < o.text.length && o.text[n])
        ++n;
    return n;
}

/// The mode a prefix character opens.
OmniMode omni_prefix_mode(char prefix)
{
    switch (prefix)
    {
    case OMNI_COMMAND:      return OmniMode.command;
    case OMNI_ADDRESS:      return OmniMode.address;
    case OMNI_FIND:         return OmniMode.find;
    case OMNI_INSPECT:      return OmniMode.inspect;
    case OMNI_BOOKMARK:     return OmniMode.bookmark;
    case OMNI_STRUCTURE:    return OmniMode.structure;
    case OMNI_HELP:         return OmniMode.help;
    default:                return OmniMode.switcher;
    }
}

/// Filter `items` by the query, best first. Stable for equal scores.
/// Returns: A slice of the box's storage, valid until the next call.
public const(OmniItem)[] omni_filter(ref Omnibar o, const(OmniItem)[] items)
{
    const(char)[] query = omni_query(o);
    if (o.matches.length < items.length)
    {
        o.matches.length = items.length;
        o.scores.length  = items.length;
    }

    size_t n;
    foreach (ref const(OmniItem) it; items)
    {
        int score = void;
        if (it.pinned)
            score = int.max; // always kept, on top
        else
        {
            score = omni_score(it.label, query);
            // Detail and alias hits count at half weight, so label matches rank first.
            int alt = omni_score(it.detail, query);
            if (alt > 0 && alt / 2 > score)
                score = alt / 2;
            int key = omni_score(it.keywords, query);
            if (key > 0 && key / 2 > score)
                score = key / 2;
        }
        if (score < 0)
            continue;

        // Insertion sort: lists are small, and it's stable.
        size_t at = n;
        while (at > 0 && o.scores[at - 1] < score)
        {
            o.scores[at]  = o.scores[at - 1];
            o.matches[at] = o.matches[at - 1];
            --at;
        }
        o.scores[at]  = score;
        o.matches[at] = it;
        ++n;
    }
    return o.matches[0 .. n];
}

/// Fuzzy subsequence score of `query` in `text`. Higher is better. -1 drops it.
/// An empty query scores 0 for everything.
///
/// Adjacent runs and word starts score highest ("sa" ranks "Save As..." above
/// "Close Tab"). ASCII case folding only.
public int omni_score(const(char)[] text, const(char)[] query)
{
    if (query.length == 0)
        return 0;
    if (text.length == 0)
        return -1;

    int score;
    size_t at;
    bool run; // previous query char matched the previous text char
    foreach (char q; query)
    {
        char want = toLower(q);
        while (at < text.length && toLower(text[at]) != want)
        {
            ++at;
            run = false;
        }
        if (at >= text.length)
            return -1;

        ++score;
        if (run)
            score += RUN_BONUS;
        if (at == 0 || omni_boundary(text[at - 1]))
            score += WORD_BONUS;
        ++at;
        run = true;
    }
    return score;
}

enum int RUN_BONUS  = 4; // adjacent to the previous match
enum int WORD_BONUS = 6; // word start

/// Whether the character after `c` starts a word.
bool omni_boundary(char c)
{
    return c == ' ' || c == '_' || c == '-' || c == '.' ||
           c == '/' || c == '\\';
}

unittest
{
    assert(omni_score("main.d", "") == 0);       // empty query keeps everything
    assert(omni_score("", "x") == -1);           // empty row matches nothing
    assert(omni_score("main.d", "md") > 0);      // subsequence
    assert(omni_score("main.d", "dm") == -1);    // in order
    assert(omni_score("main.d", "xyz") == -1);
    assert(omni_score("README", "rd") > 0);      // case-insensitive
    assert(omni_score("readme", "RD") > 0);

    // Adjacent beats scattered. Word start beats mid-word.
    assert(omni_score("readme", "rea") > omni_score("readme", "rdm"));
    assert(omni_score("Save As...", "sa") > omni_score("Close Tab", "sa"));
    assert(omni_score("save.bin", "s") > omni_score("class", "s"));
}

/// The highlight follows its row, not its place. The first row holds its place.
unittest
{
    static immutable OmniItem[] was = [ OmniItem("a", "", "", 1), OmniItem("b", "", "", 2) ];
    static immutable OmniItem[] now = [ OmniItem("c", "", "", 3), OmniItem("a", "", "", 1), OmniItem("b", "", "", 2) ];
    Omnibar o;
    omni_follow(o, was, now);
    assert(o.selected == 0);
    o.selected = 1;
    omni_follow(o, was, now);
    assert(o.selected == 2);
    omni_follow(o, now, was[0 .. 1]); // row gone
    assert(o.selected == 2);
}

/// Aliases find rows but don't outrank rows named for the query.
unittest
{
    static immutable OmniItem[] rows = [
        OmniItem("Compare With...", "",       "diff against", 1),
        OmniItem("Find...",         "Ctrl+F", "search",       2),
        OmniItem("Split Pane Down", "",       "hsplit",       3),
        OmniItem("Search Marks",    "",       "",             4),
    ];

    Omnibar o;
    void type(string q)
    {
        o.text[0 .. q.length] = q;
        o.text[q.length] = 0;
    }

    type("diff");
    const(OmniItem)[] got = omni_filter(o, rows);
    assert(got.length == 1);
    assert(got[0].id == 1);

    // Alias matches only its row.
    type("hsplit");
    got = omni_filter(o, rows);
    assert(got.length == 1);
    assert(got[0].id == 3);

    // Label match ("Search Marks") beats alias match ("Find...").
    type("search");
    got = omni_filter(o, rows);
    assert(got.length == 2);
    assert(got[0].id == 4); // label
    assert(got[1].id == 2); // alias

    // Aliases aren't shown.
    type("diff");
    got = omni_filter(o, rows);
    assert(got[0].label == "Compare With...");

    // No aliases: unaffected.
    static immutable OmniItem[] bare = [ OmniItem("Quit", "Ctrl+Q", null, 9) ];
    type("quit");
    got = omni_filter(o, bare);
    assert(got.length == 1);
    type("zzz");
    assert(omni_filter(o, bare).length == 0);
}
