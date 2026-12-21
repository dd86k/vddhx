/// Window system side of the UI commands: title, clipboard, file dialogs,
/// message box, wake, quit, fonts, light or dark, on the dentrite Host.
module ui.host;

import core.atomic : atomicExchange, atomicStore;

import ddlogger;
import dentrite.host : Host;
import dentrite.platform : ColorScheme, FileDialogKind, FileFilter, wakeUi;
import dentrite.fontfind : FontFace, FontFamily, findFont, fontFamilies;
import dentrite.text : FontFile, FontKind;
import dentrite.widgets.fontdialog : FontChoice, FontDialog, fontDialog;
import dentrite.widgets.dialog : Dialog, dialog;
import dentrite.widgets.label : label;
import hexview : hexMapWake;
import watch : FileWatcher;

/// File type offered by an Open dialog: `PickFilter("Fonts", "ttf;otf")`.
struct PickFilter
{
    string name;    /// Shown to the user.
    string pattern; /// Extensions without dots, separated by `;`.
}

/// Receives a picked path, maybe off the UI thread, so no GC.
alias PickFn = void function(const(char)[] path) nothrow;

/// Window the commands act on, set by host_init.
private __gshared Host window;

/// Set the window before the first frame.
public void host_init(Host w)
{
    window = w;
    hexMapWake = &host_wake; // host_wake marks the panels for repaint
}

package:

/// Set the window title.
void host_title(const(char)[] title)
{
    if (window)
        window.title = title.idup;
}

/// Set by host_wake, taken by host_woken.
private shared bool woken;

/// Wake the event loop for a frame. Thread-safe.
void host_wake() nothrow
{
    atomicStore(woken, true);
    wakeUi();
}

/// Watcher of files the UI shows, see host_watcher.
private __gshared FileWatcher watcher;

/// File watcher that wakes the event loop, made on first use.
FileWatcher host_watcher()
{
    if (watcher is null)
        watcher = new FileWatcher(() nothrow { host_wake(); });
    return watcher;
}

/// Run the calls for watched files that changed. True if any ran.
bool host_watch_dispatch()
{
    return watcher ? watcher.dispatch() : false;
}

/// Whether host_wake ran since the last call.
bool host_woken()
{
    return atomicExchange(&woken, false);
}

/// Put `text` on the clipboard. False on failure.
bool host_copy(const(char)[] text)
{
    window.setClipboard(text.idup);
    return true;
}

/// Clipboard text, or null.
string host_paste()
{
    return window.clipboard();
}

/// Open `url` with the system's handler, a folder in the file manager. False
/// if the system refused it.
bool host_open_url(string url)
{
    return window.openUrl(url);
}

/// Native Open or Save dialog starting in folder `start`, async: `picked`
/// gets the path, not called on cancel.
void host_pick(PickFn picked, bool save, const(PickFilter)[] filters = null, string start = null)
{
    FileFilter[] f;
    foreach (ref const(PickFilter) p; filters)
        f ~= FileFilter(p.name, p.pattern);
    window.fileDialog(save ? FileDialogKind.save : FileDialogKind.open,
        (string[] paths) { if (paths.length) picked(paths[0]); }, f, start);
}

/// Modal question with `buttons` in the window, Enter takes `enter`, Esc
/// `escape`, `danger` is red, -1 for none. `answered` gets the index of the
/// button clicked, later.
void host_ask(string title, string message, const(string)[] buttons, int enter, int escape, int danger,
    void delegate(int) answered)
{
    string[] variants;
    if (danger >= 0)
    {
        variants = new string[buttons.length];
        variants[danger] = "danger";
    }
    Dialog d = dialog(title, buttons: buttons.dup, primary: enter, variants: variants,
        onClose: (int b) { answered(b < 0 ? escape : b); })(label(message, wrap: true));
    d.open(window);
}

/// Whether the OS is in dark mode. Unknown counts as dark.
bool host_dark()
{
    return window is null || window.colorScheme() != ColorScheme.light;
}

/// Embedded font of each slot, used when its setting is empty. Set by main.
public __gshared immutable(ubyte)[][FontKind.max + 1] hostFonts;

/// Font settings of the UI and editor fonts in use, empty for the default.
__gshared string[2] fontSpecs;

/// Built-in font only, see host_set_builtin.
__gshared bool builtinOnly;

/// Use only the built-in font (`--builtin-font`), font settings ignored.
public void host_set_builtin(bool on)
{
    builtinOnly = on;
}

/// Ditto, whether it is on.
public bool host_builtin()
{
    return builtinOnly;
}

/// Use font `spec` for the UI or hex panel (`mono`): a font file or a font
/// name, empty for the default, as is any `spec` under `--builtin-font`. A UI
/// font also takes the bold slot. False if it can't be opened, the font in
/// use stays.
bool host_set_font(bool mono, string spec)
{
    FontKind kind = mono ? FontKind.mono : FontKind.ui;
    if (builtinOnly)
        spec = null;
    if (spec.length == 0)
    {
        foreach (FontKind k; mono ? [ FontKind.mono ] : [ FontKind.ui, FontKind.uiStrong ])
            if (hostFonts[k].length)
                window.setFont(k, hostFonts[k]);
        fontSpecs[mono] = null;
        return true;
    }
    FontFile f = font_spec_file(spec);
    if (f.path.length == 0 && f.data.length == 0)
    {
        logWarning("no font %s", spec);
        return false;
    }
    try
    {
        window.setFont(kind, f);
        if (mono == false)
            window.setFont(FontKind.uiStrong, f);
    }
    catch (Exception e)
    {
        logWarning("%s: %s", f.path, e.msg);
        return false;
    }
    logInfo("%s font: %s", mono ? "hex" : "UI", f.path);
    fontSpecs[mono] = spec;
    return true;
}

/// Font setting of the font in use, for putting back a bad one.
string host_font_spec(bool mono)
{
    return fontSpecs[mono];
}


/// Font file of setting `spec`: a file path, with `#N` for face N in it, else
/// the installed font of that family name. `FontFile.init` if neither.
FontFile font_spec_file(string spec)
{
    import std.conv : ConvException, to;
    import std.file : exists, isFile;
    import std.path : expandTilde;
    import std.string : lastIndexOf;

    string path = expandTilde(spec);
    if (exists(path) && isFile(path))
        return FontFile(path);
    ptrdiff_t hash = lastIndexOf(path, '#');
    if (hash > 0 && exists(path[0 .. hash]) && isFile(path[0 .. hash]))
    {
        try
            return FontFile(path[0 .. hash], face: to!int(path[hash + 1 .. $]));
        catch (ConvException)
        {
        }
    }
    return findFont(spec);
}

/// Setting naming font file `f`, see font_spec_file.
string font_spec(FontFile f)
{
    import std.format : format;

    return f.face ? format("%s#%d", f.path, f.face) : f.path;
}

/// Installed font families, read on first use.
FontFamily[] font_families()
{
    __gshared FontFamily[] families;
    __gshared bool read;
    if (read == false)
    {
        families = fontFamilies();
        read = true;
    }
    return families;
}

/// Dialog font of setting `spec` for the UI or hex panel (`mono`) at `size`.
/// An empty `spec` names the built-in family, selected if it is installed.
FontChoice font_choice(bool mono, string spec, int size)
{
    if (spec.length == 0)
        return FontChoice(mono ? "DejaVu Sans Mono" : "Inter", FontFace.init, size);
    FontFile f = font_spec_file(spec);
    foreach (ref const(FontFamily) fam; font_families())
        foreach (ref const(FontFace) face; fam.faces)
            if (face.file.path == f.path && face.file.face == f.face)
                return FontChoice(fam.name, face, size);
    return FontChoice(spec, FontFace.init, size);
}

/// Font dialog of the UI and hex panel, built on first use.
private __gshared FontDialog[2] fontDialogs;

/// Open the font dialog for the UI or hex panel (`mono`) on setting `spec` at
/// `size` points. `picked` gets the new setting and size after OK.
void host_font_dialog(bool mono, string spec, int size, int min, int max,
    void delegate(string spec, int size) picked)
{
    import std.math : lround;

    static immutable string MONO_SAMPLE = "4D 5A 90 00 03 00 00 00  MZ······  0123456789ABCDEF";

    if (fontDialogs[mono] is null)
    {
        fontDialogs[mono] = mono ?
            fontDialog("Editor Font", sample: MONO_SAMPLE, minSize: min, maxSize: max,
                families: () => font_families()) :
            fontDialog("UI Font", minSize: min, maxSize: max, families: () => font_families());
    }
    FontDialog d = fontDialogs[mono];
    d.onPick = (FontChoice c) { picked(font_spec(c.face.file), cast(int) lround(c.size)); };
    d.open(window, font_choice(mono, spec, size));
}

/// Text size in points, applied with the theme. See host_size.
__gshared int textSize = 14;

/// Set the text size in points.
void host_set_size(int pt)
{
    textSize = pt;
    if (sizeChanged)
        sizeChanged();
}

/// Called after the text size changes, by the shell.
public __gshared void function() sizeChanged;

/// Text size in points, see host_set_size.
public int host_size()
{
    return textSize;
}

/// Quit through the close check, like the window's close button.
void host_quit()
{
    if (window.onCloseRequest is null || window.onCloseRequest())
        window.running = false;
}

/// About box.
void host_about()
{
    import ui.about : about_show;

    about_show(window);
}

// A font setting names a file, a face in it, or a family.
unittest
{
    string path = "assets/fonts/Inter-Regular.otf";
    assert(font_spec_file(path) == FontFile(path));
    assert(font_spec_file(path ~ "#2") == FontFile(path, face: 2));
    assert(font_spec_file(path ~ "#x").path != path);
    assert(font_spec(FontFile(path)) == path);
    assert(font_spec(FontFile(path, face: 2)) == path ~ "#2");
}
