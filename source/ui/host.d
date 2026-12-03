/// Window system side of the UI commands: title, clipboard, file dialogs,
/// message box, wake, quit, fonts, light or dark, on the dentrite Host.
module ui.host;

import core.atomic : atomicExchange, atomicStore;

import ddlogger;
import dentrite.host : Host;
import dentrite.platform : ColorScheme, FileDialogKind, FileFilter, wakeUi;
import dentrite.text : FontKind;
import dentrite.widgets.dialog : Dialog, dialog;
import dentrite.widgets.label : label;
import hexview : hexMapWake;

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

/// Native Open or Save dialog, async: `picked` gets the path, not called on
/// cancel.
void host_pick(PickFn picked, bool save, const(PickFilter)[] filters = null)
{
    FileFilter[] f;
    foreach (ref const(PickFilter) p; filters)
        f ~= FileFilter(p.name, p.pattern);
    window.fileDialog(save ? FileDialogKind.save : FileDialogKind.open,
        (string[] paths) { if (paths.length) picked(paths[0]); }, f);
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

/// Font settings of the UI and hex panel fonts in use, empty for the default.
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
    import std.file : exists, isFile;
    import std.path : expandTilde;
    import dentrite.fontfind : findFont;
    import dentrite.text : FontFile;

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
    string path = expandTilde(spec);
    FontFile f = exists(path) && isFile(path) ? FontFile(path) : findFont(spec);
    if (f.path.length == 0 && f.data.length == 0)
    {
        logWarn("no font %s", spec);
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
        logWarn("%s: %s", f.path, e.msg);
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
