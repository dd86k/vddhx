/// Settings tab: categories on the left, a page of fields on the right, saved
/// on every change.
///
/// Controls hold signals that follow the model (prefs, theme, bindings) each
/// time the shell's stamp moves, and write back only what the user changed.
/// Text fields commit on Enter or when focus leaves, so typing "24" doesn't
/// save "2" first.
module ui.settings;

import std.algorithm.comparison : max;
import std.algorithm.searching : countUntil;
import std.array : array;
import std.ascii : isAlphaNum;
import std.format : format;
import std.range : iota;
import std.string : strip;
import std.system : Endian;
import std.utf : decode, UTFException;

import dentrite.containers : Axis, CrossAlign, Flex, column, expanded, pad, row, scroll, sized, vrule;
import dentrite.node;
import dentrite.signals : Signal, effect, signal, untracked;
import dentrite.text : FontKind;
import dentrite.widgets.button : ButtonState, ButtonStyle, PressBehavior, button, measureButton,
    paintButton;
import dentrite.widgets.checkbox : checkbox;
import dentrite.widgets.combobox : comboBox;
import dentrite.widgets.icons : Icon;
import dentrite.widgets.label : label;
import dentrite.widgets.list : listItem;
import dentrite.widgets.textbox : TextBox;

import bindings;
import ddhx.charset : Charset, charsets;
import hexview : HexBase, MINIMAP_WIDTH_MAX, MINIMAP_WIDTH_MIN;
import preferences;
import recent : recent_clear, recent_count;
import theme : SCHEMES, SCHEME_UI, Scheme, SchemeInfo, theme_bg, theme_changed, theme_copy,
    theme_current, theme_editable, theme_fg, theme_file, theme_list, theme_overridden, theme_parent,
    theme_reset, theme_reset_all, theme_save, theme_scan, theme_set, theme_spec;
import ui : ui_font_dialog, ui_font_file_dialog, ui_fonts, ui_status, ui_system_dark, ui_theme_apply, ui_zoom;
import ui.host : host_builtin;
import ui.shell : chord_mods, shell_dirty, MODIFIER_FIRST, MODIFIER_LAST, SCANCODE_MASK;

/// Settings page over the shell's `stamp`, laid out for text size `size`.
package Node settings_page(Signal!uint stamp, Signal!int size)
{
    tick = stamp;
    em = size.peek;
    if (category is null)
        category = signal(Category.defaults);
    Node[] cats;
    foreach (size_t i, string name; CATEGORY_NAMES)
        cats ~= settings_category(cast(Category) i, name);

    Flex page = column()();
    effect(() {
        Category c = category.get;
        em = size.get;
        untracked(() {
            bind_capture(-1);
            page.setChildren([expanded(scroll()(pad(all: 16)(settings_build(c))))]);
        });
    });
    return row(cross: CrossAlign.stretch)(
        sized(w: CATEGORY_EM * em)(pad(all: 6)(column(gap: 2)(cats))),
        vrule(),
        expanded(page));
}

private:

/// Pages, in list order.
enum Category { defaults, appearance, colors, keys, history }
/// Ditto, names.
immutable string[] CATEGORY_NAMES = ["Defaults", "Appearance", "Colors", "Keys", "History"];

/// Widths in text sizes: category list, captions, fields, commands, keys.
enum float CATEGORY_EM = 8.5;
/// Ditto.
enum float LABEL_EM = 8.5;
/// Ditto.
enum float FIELD_EM = 18.5;
/// Ditto.
enum float COMMAND_EM = 13;
/// Ditto.
enum float KEYS_EM = 16;
/// Space between rows and between fields in a row.
enum float GAP = 6;

/// Page shown, kept across rebuilds.
__gshared Signal!Category category;
/// Shell's stamp, moves when the model may have changed.
__gshared Signal!uint tick;
/// Text size the page was laid out for.
__gshared float em = 14;
/// Last settings save failed.
__gshared bool prefsFailed;
/// Last theme save failed.
__gshared bool themeFailed;
/// Error of the last Save Copy, null if none.
__gshared string copyError;

/// Category row: selected look, switches the page on click.
Node settings_category(Category c, string name)
{
    return listItem(onClick: () { theme_scan(); category.set(c); },
        selected: () => category.get == c)(label(name));
}

/// Page of category `c`.
Node settings_build(Category c)
{
    final switch (c)
    {
    case Category.defaults:   return settings_defaults();
    case Category.appearance: return settings_appearance();
    case Category.colors:     return switched!bool(() => theme_editable(), (bool ed) => settings_colors(ed));
    case Category.keys:       return settings_keys();
    case Category.history:    return settings_history();
    }
}

/// Signal holding what `read` gives, again whenever the stamp moves. User
/// changes go to `write`, if any.
Signal!T bound(T)(T delegate() read, void delegate(T) write = null)
{
    Signal!T s = signal(read());
    effect(() {
        tick.get;
        untracked(() { s.set(read()); });
    });
    if (write !is null)
        effect(() {
            T v = s.get;
            untracked(() {
                if (v != read())
                    write(v);
            });
        });
    return s;
}

/// Rows `build` makes for the value of `key`, built again when it changes.
/// Takes no space when empty.
Node switched(T)(T delegate() key, Node delegate(T) build)
{
    Signal!T k = bound(key);
    Switched holder = new Switched;
    effect(() {
        T v = k.get;
        untracked(() { holder.setChildren([build(v)]); });
    });
    return holder;
}

/// Holder made by switched, its rows spaced by their own form.
final class Switched : Flex
{
    /// Empty holder.
    this()
    {
        super(Axis.vertical, 0, CrossAlign.stretch, null);
    }
}

/// Column of `rows`, spaced so an empty switched row takes no space.
Node form(Node[] rows...)
{
    Node[] kids;
    foreach (Node r; rows)
        kids ~= cast(Switched) r ? r : pad(y: GAP / 2)(r);
    return column()(kids);
}

/// Text following the model, for notes and values.
Node text(string delegate() get, string variant = null)
{
    return label(() { tick.get; return untracked(get); }, variant, wrap: true);
}

/// Muted note.
Node note(string s)
{
    return label(s, "muted", wrap: true);
}

/// Row with `caption` in the label column, then `fields`.
Node field(string caption, Node[] fields...)
{
    return row(gap: GAP)([cast(Node) sized(w: LABEL_EM * em)(label(caption))] ~ fields);
}

/// Combo box over `names` on the index `read` gives, a pick goes to `write`.
Node choice(const(string)[] names, int delegate() read, void delegate(int) write)
{
    string[] shown = names.dup;
    int[] items = iota(cast(int) shown.length).array;
    return sized(w: FIELD_EM * em)(comboBox!int(items, bound(read, write), (int i) => shown[i]));
}

/// Text field named `name` on `read`, committing through `commit`, which
/// returns false for a value it refused.
Node entry(string name, string delegate() read, bool delegate(string) commit)
{
    Entry e = new Entry(read, commit);
    e.accessName = name;
    return sized(w: FIELD_EM * em)(e);
}

/// Save the settings file, for the saved note.
void save()
{
    prefsFailed = prefs_save() == false;
    shell_dirty();
}

/// Where the settings went, or why not.
Node saved()
{
    return text(() {
        string path = prefs_path();
        if (prefsFailed)
            return "Could not save to " ~ path;
        return path ? "Saved to " ~ path : "No config folder found, changes last until exit.";
    }, "muted");
}

/// Defaults page: what new tabs start with.
Node settings_defaults()
{
    static immutable string[] ENDIANS = ["Little-endian", "Big-endian"];
    static immutable string[] MODES = ["Overwrite", "Insert", "Read-only"];
    static immutable string[] BASES = ["Hexadecimal", "Decimal", "Octal"];
    static immutable string[] ALIGNS = ["By content", "By offset"];
    string[] sets;
    foreach (immutable(Charset)* set; charsets)
        sets ~= set.name;

    return form(
        note("What new tabs start with."),
        field("Columns", entry("Columns", () => prefs_get(prefs, "columns"), (string s) {
            if (prefs_set(prefs, "columns", s) == false)
                return false;
            save();
            return true;
        })),
        field("Character set", choice(sets, () => cast(int) countUntil(charsets, prefs.charset),
            (int i) { prefs.charset = charsets[i]; save(); })),
        field("Byte order", choice(ENDIANS, () => prefs.endian == Endian.bigEndian ? 1 : 0,
            (int i) { prefs.endian = i ? Endian.bigEndian : Endian.littleEndian; save(); })),
        field("Write mode", choice(MODES, () => cast(int) prefs.writemode,
            (int i) { prefs.writemode = cast(WriteMode) i; save(); })),
        field("Offsets", choice(BASES, () => cast(int) prefs.address,
            (int i) { prefs.address = cast(HexBase) i; save(); })),
        field("Compare", choice(ALIGNS, () => prefs.diffAlign ? 0 : 1,
            (int i) { prefs.diffAlign = i == 0; save(); })),
        field("", checkbox(bound(() => prefs.diffCaret, (bool b) { prefs.diffCaret = b; save(); }),
            "Sync caret to the base side")),
        saved());
}

/// Appearance page: theme, text size, fonts, panel options.
Node settings_appearance()
{
    static immutable string[] MINIMAPS = ["Off", "Byte classes", "Entropy"];
    string[] themes = theme_list().dup;
    string[] all = "auto" ~ themes;

    /// Theme combo over `names` for the theme name in `slot`.
    Node pick(string[] names, string* slot)
    {
        return choice(names, () => cast(int) countUntil(names, *slot), (int i) {
            *slot = names[i];
            ui_theme_apply();
            save();
        });
    }

    return form(
        field("Theme", pick(all, &prefs.theme)),
        switched!bool(() => prefs.theme == "auto", (bool auto_) => auto_ ?
            form(
                field("Dark mode", pick(themes, &prefs.themeDark)),
                field("Light mode", pick(themes, &prefs.themeLight)),
                note("auto follows the system's dark or light mode.")) :
            form()),
        field("Text size", entry("Text size", () => prefs_get(prefs, "fontsize"), (string s) {
            if (prefs_set(prefs, "fontsize", s) == false)
                return false;
            ui_zoom(0);
            save();
            return true;
        })),
        settings_font("UI font", false),
        settings_font("Editor font", true),
        note(host_builtin() ? "Saved, but ignored: started with --builtin-font." :
            "A font file or name, empty for the default."),
        field("", checkbox(bound(() => prefs.ligatures, (bool b) { prefs.ligatures = b; save(); }),
            "Editor font ligatures")),
        field("Minimap", choice(MINIMAPS, () => cast(int) prefs.minimap,
            (int i) { prefs.minimap = cast(Minimap) i; save(); })),
        field("Minimap width", entry("Minimap width", () => prefs_get(prefs, "minimap-width"), (string s) {
            if (prefs_set(prefs, "minimap-width", s) == false)
                return false;
            save();
            return true;
        })),
        note(format("In pixels, %d to %d.", MINIMAP_WIDTH_MIN, MINIMAP_WIDTH_MAX)),
        field("", checkbox(bound(() => prefs.crumbs, (bool b) { prefs.crumbs = b; save(); }),
            "Breadcrumbs")),
        field("", checkbox(bound(() => prefs.fieldTips, (bool b) { prefs.fieldTips = b; save(); }),
            "Field tooltips")),
        settings_status("Status bar", "status-format"),
        settings_status("With selection", "status-selection"),
        note("ddhx format: %p offset, %m mode, %E byte order, %B bookmark, " ~
            "%v selection length, %V selection range. Empty for the default."),
        saved());
}

/// History page: recent files.
Node settings_history()
{
    return form(
        field("Recent files", checkbox(bound(() => prefs.recent, (bool b) { prefs.recent = b; save(); }),
            "Remember")),
        field("", label(() {
            tick.get;
            size_t n = untracked(() => recent_count());
            return n == 1 ? "1 file remembered" : format("%u files remembered", n);
        }, "muted"), button("Clear", () { recent_clear(); shell_dirty(); })),
        saved());
}

/// Status bar format row for preference `key`.
Node settings_status(string caption, string key)
{
    string* fmt = key == "status-format" ? &prefs.statusFormat : &prefs.statusSelection;
    return field(caption, entry(caption, () => *fmt, (string s) {
        cast(void) prefs_set(prefs, key, s); // takes any text
        save();
        return true;
    }));
}

/// Font row for the UI or editors (`mono`): setting, font dialog, file picker, Clear.
Node settings_font(string caption, bool mono)
{
    string* spec = mono ? &prefs.monofont : &prefs.font;
    return field(caption,
        entry(caption, () => *spec, (string s) { *spec = s; ui_fonts(true); return true; }),
        button("Choose...", () { ui_font_dialog(mono); }),
        button("File...", () { ui_font_file_dialog(mono); }),
        button("Clear", () { *spec = null; ui_fonts(true); shell_dirty(); }));
}

/// Whether a color line in the settings sets any scheme.
bool colors_overridden()
{
    foreach (size_t i; 0 .. SCHEMES.length)
        if (theme_overridden(cast(Scheme) i))
            return true;
    return false;
}

/// Save the theme file after a color edit.
void colors_save()
{
    if (theme_changed())
        themeFailed = theme_save() == false;
    shell_dirty();
}

/// Colors page: each scheme's swatches and colors in rc syntax. Built-in
/// themes are read-only with Save Copy, user themes are edited in place.
Node settings_colors(bool editable)
{
    Node[] rows;
    if (editable)
    {
        rows ~= text(() => format("Theme %s, based on %s. Same syntax as `color SCHEME FG:BG`.",
            theme_current(), theme_parent()));
        rows ~= note("A name (red, brightblue...) or #rrggbb. A side left empty takes the base theme's.");
        rows ~= row()(button("Reset All", () { theme_reset_all(); colors_save(); }));
    }
    else
    {
        rows ~= text(() => format("Theme %s is built in and can't be edited. Save a copy to edit it.",
            theme_current()));
        rows ~= settings_copy();
    }
    rows ~= switched!bool(() => colors_overridden(), (bool on) => on ?
        form(note(format("* Set by a color line in %s, which wins over the theme.",
            prefs_path() ? prefs_path() : ".vddhxrc"))) :
        form());

    foreach (size_t i, ref immutable SchemeInfo info; SCHEMES)
    {
        Scheme s = cast(Scheme) i;
        if (i == 0 || s == SCHEME_UI)
            rows ~= label(s == SCHEME_UI ? "UI" : "Hex View", "strong");
        rows ~= settings_scheme(s, editable);
    }

    if (editable)
        rows ~= text(() => themeFailed ? "Could not save to " ~ theme_file() : "Saved to " ~ theme_file(),
            "muted");
    return form(rows);
}

/// Row of scheme `s`: label, swatches, then its colors as a field or text.
Node settings_scheme(Scheme s, bool editable)
{
    string name = SCHEMES[s].label;
    Node caption = sized(w: LABEL_EM * em)(text(() => theme_overridden(s) ? name ~ " *" : name));
    Node fg = new Swatch(() => theme_fg(s));
    Node bg = new Swatch(() => theme_bg(s));
    if (editable == false)
        return row(gap: GAP)(caption, fg, bg, text(() => theme_spec(s)));
    return row(gap: GAP)(caption, fg, bg,
        entry(name, () => theme_spec(s), (string spec) {
            bool ok = theme_set(s, spec);
            colors_save();
            return ok;
        }),
        button("Reset", () { theme_reset(s); colors_save(); }));
}

/// Name field and Save Copy: the theme in use as a new user theme, which the
/// settings then select. Its rows.
Node[] settings_copy()
{
    Signal!string name = signal("");

    void copy()
    {
        string n = strip(name.peek);
        copyError = theme_copy(n);
        if (copyError is null)
        {
            // Under auto, the copy takes the current mode's slot.
            if (prefs.theme != "auto")
                prefs.theme = n;
            else if (ui_system_dark())
                prefs.themeDark = n;
            else
                prefs.themeLight = n;
            save();
            name.set("");
        }
        shell_dirty();
    }

    return [
        row(gap: GAP)(sized(w: FIELD_EM * em)(new NameBox(name, &copy)), button("Save Copy", &copy)),
        switched!string(() => copyError, (string e) => e.length ? form(note(e)) : form()),
    ];
}

/// Keys page: each command's keys, Add to capture one more, Reset for its
/// defaults.
Node settings_keys()
{
    Node[] rows = [
        note("To bind a key: Add, then press it (Esc cancels). Same as `bind KEY COMMAND`."),
        note("A default key can only move to another command. Reset brings it back."),
        row()(button("Reset All", () { bind_capture(-1); bind_reset_all(); keys_save(); })),
    ];
    foreach (ref immutable Command c; BINDABLE)
        rows ~= settings_command(c.id);
    rows ~= saved();
    return form(rows);
}

/// Row of command `id`: name, keys, Add, Reset.
Node settings_command(int id)
{
    return row(gap: GAP)(
        sized(w: COMMAND_EM * em)(label(bind_command_label(id))),
        sized(w: KEYS_EM * em)(text(() => bind_capturing() == id ? "Press a key..." : bind_keys_all(id))),
        new KeyButton(id),
        button("Reset", () { bind_capture(-1); bind_reset(id); keys_save(); }));
}

/// Save the bindings if they changed.
void keys_save()
{
    if (bind_changed())
        save();
    shell_dirty();
}

/// Bind `c` to the command being captured, telling what it ran before.
void keys_capture(Chord c)
{
    int id = bind_capturing();
    int was = bind_capture_take(c);
    if (was >= 0 && was != id)
        ui_status("%s now runs %s, no longer %s", bind_label(c), bind_command_label(id),
            bind_command_label(was));
    else
        ui_status("%s now runs %s", bind_label(c), bind_command_label(id));
    keys_save();
}

/// Text field committing on Enter or when focus leaves. Esc puts back the
/// model's value.
final class Entry : TextBox
{
    private string delegate() read;      /// model value
    private bool delegate(string) commit; /// applies text, false if refused

    /// Field on `read`, committing through `commit`.
    this(string delegate() read, bool delegate(string) commit)
    {
        super(signal(read()), null);
        this.read = read;
        this.commit = commit;
        effect(() {
            tick.get;
            untracked(() {
                if (focused == false && menuOpen == false)
                    value.set(read());
            });
        });
    }

    /// Enter commits, Esc reverts, the rest edits.
    override bool onKey(ref const KeyEvent e)
    {
        if (e.key == Key.enter && e.mods == 0)
        {
            apply();
            return true;
        }
        if (e.key == Key.escape && value.peek != read())
        {
            value.set(read());
            return true;
        }
        return super.onKey(e);
    }

    /// Leaving commits, except for the field's own menu, which gives focus back.
    override void onFocus(bool gained)
    {
        super.onFocus(gained);
        if (gained == false && menuOpen == false)
            apply();
    }

    /// Commit an edit, then show the model's value, which a refused one
    /// leaves as it was.
    private void apply()
    {
        string s = strip(value.peek);
        if (s != read())
            cast(void) commit(s);
        value.set(read());
        shell_dirty();
    }
}

/// Text field running `act` on Enter.
final class NameBox : TextBox
{
    private void delegate() act; /// runs on Enter

    /// Field on `value`, running `act` on Enter.
    this(Signal!string value, void delegate() act)
    {
        super(value, "Name of the copy");
        this.act = act;
    }

    /// Enter runs the action.
    override bool onKey(ref const KeyEvent e)
    {
        if (e.key == Key.enter && e.mods == 0)
        {
            act();
            return true;
        }
        return super.onKey(e);
    }
}

version (Screenshots)
{
    /// Press the Add button of command `id` under `n`, for the key checks.
    /// False if the Keys page isn't shown.
    package bool settings_capture(Node n, int id)
    {
        if (KeyButton k = cast(KeyButton) n)
        {
            if (k.id != id)
                return false;
            k.activate();
            return true;
        }
        foreach (Node c; n.children)
            if (settings_capture(c, id))
                return true;
        return false;
    }
}

/// Add button of command `id`: captures the next key press while it has
/// focus, Cancel while waiting.
final class KeyButton : Node
{
    private int id;            /// command
    private string caption;    /// Add or Cancel
    private bool swallow;      /// drop the text of the key just captured
    bool enabled = true;       /// for PressBehavior

    mixin PressBehavior;

    /// Button for command `id`.
    this(int id)
    {
        this.id = id;
        caption = "Add";
        interactive = true;
        focusable = true;
        cursor = CursorShape.pointer;
        effect(() {
            tick.get;
            untracked(() {
                string next = waiting ? "Cancel" : "Add";
                if (next != caption)
                {
                    caption = next;
                    markNeedsLayout();
                }
            });
        });
    }

    /// Whether this command waits for a key.
    private bool waiting()
    {
        return bind_capturing() == id;
    }

    /// Start or cancel the capture.
    void activate()
    {
        bind_capture(waiting ? -1 : id);
        textInput = waiting;
        if (waiting && tree !is null)
            tree.services.setFocus(this);
        shell_dirty();
    }

    /// While waiting, any key: Esc cancels, plain punctuation waits for its
    /// typed character. Otherwise Enter and Space press it.
    override bool onKey(ref const KeyEvent e)
    {
        if (waiting == false)
        {
            if (e.key == Key.enter || e.key == ' ')
            {
                activate();
                return true;
            }
            return false;
        }
        if (e.key >= MODIFIER_FIRST && e.key <= MODIFIER_LAST)
            return true;
        if (e.key == Key.escape)
        {
            stop();
            return true;
        }
        Chord c = bind_chord(e.key, chord_mods(e.mods));
        bool plain = (c.mods & (MOD_CTRL | MOD_ALT)) == 0;
        if (plain && e.key < 0x7F && e.key > ' ' && isAlphaNum(cast(char) e.key) == false)
            return true;
        if (c.key >= 0x80 && (c.key & SCANCODE_MASK) == 0 && c.mods == 0)
            return true; // non-ASCII layout key, same
        swallow = plain;
        keys_capture(c);
        stop();
        return true;
    }

    /// The typed character of a punctuation key while waiting.
    override bool onText(string s)
    {
        if (waiting == false)
        {
            bool was = swallow;
            swallow = false;
            return was;
        }
        size_t i;
        dchar ch;
        try
            ch = decode(s, i);
        catch (UTFException)
            return true;
        keys_capture(Chord(ch, 0, true));
        stop();
        return true;
    }

    /// Leaving cancels, the focus ring follows.
    override void onFocus(bool gained)
    {
        if (gained == false && waiting)
            stop();
        markNeedsPaint();
    }

    /// Stop waiting.
    private void stop()
    {
        if (waiting)
            bind_capture(-1);
        textInput = false;
        shell_dirty();
    }

    /// Named by its caption.
    override void describe(ref AccessInfo a)
    {
        a.role = Role.button;
        a.label = caption;
        a.allow(AccessAction.click);
    }

    /// Wide enough for either caption.
    protected override Size performLayout(Constraints c)
    {
        ButtonStyle s = tree.style!ButtonStyle();
        Size add = measureButton(tree.text, s, "Add", Icon.none);
        Size cancel = measureButton(tree.text, s, "Cancel", Icon.none);
        return c.constrain(Size(max(add.w, cancel.w), add.h));
    }

    /// Button look.
    override void paint(ref PaintContext ctx, Point origin)
    {
        ButtonStyle s = ctx.style!ButtonStyle();
        paintButton(ctx, Rect(origin.x, origin.y, size.w, size.h), s, caption, Icon.none,
            ButtonState(hovered, pressed && hovered, true, focusRing));
    }
}

/// Square of the color `get` gives, nothing for an unused side.
final class Swatch : Node
{
    private Color delegate() get; /// color shown

    /// Swatch of `get`, repainted when the stamp moves.
    this(Color delegate() get)
    {
        this.get = get;
        effect(() {
            tick.get;
            untracked(() { markNeedsPaint(); });
        });
    }

    /// One text line square.
    protected override Size performLayout(Constraints c)
    {
        float h = tree.text.lineHeight(FontKind.ui, em);
        return c.constrain(Size(h, h));
    }

    /// Filled square with a border.
    override void paint(ref PaintContext ctx, Point origin)
    {
        Color c = get();
        if (c.a == 0)
            return;
        ButtonStyle s = ctx.style!ButtonStyle();
        ctx.list.rect(Rect(origin.x + 2, origin.y + 2, size.w - 4, size.h - 4), c, 0, s.text, 1);
    }
}
