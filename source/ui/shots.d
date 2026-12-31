/// Screenshot set: scripted UI states on a headless host, one PNG each, for
/// regression checks. Generates its own fixtures. Only compiled in the
/// screenshots build. Run with `dub run -b screenshots -- --shots DIR`,
/// `--readme` for the assets/screenshot.png pose, `--site` for site/img's.
module ui.shots;

version (Screenshots):

import core.thread : Thread;
import core.time : msecs;
import std.algorithm.searching : canFind, endsWith, startsWith;
import std.file : mkdirRecurse, tempDir, write;
import std.format : format;
import std.path : buildPath;
import std.random : Xorshift, uniform;

import dentrite.access : AccessNode, AccessTree, Role, accessRootId;
import dentrite.geom : Point, Rect;
import dentrite.host : Host;
import dentrite.node : Key, Mod, PointerKind;
import dentrite.platform : Event, EventKind;

import ddhx.charset : ASCII;
import ddlogger;
import hexview : HexBase, hex_set_caret;
import omnibar : OMNI_ADDRESS, OMNI_BOOKMARK, OMNI_COMMAND, OMNI_FIND, OMNI_HELP, OMNI_INSPECT,
    OMNI_STRUCTURE;
import preferences : prefs;
import theme : theme_color, theme_defaults, theme_use;
import ui;
import ui.elite : eliteSteps;
import ui.fieldtree : fieldtree_busy;
import ui.shell : shell_dirty, shell_grid;

private __gshared Host host;
private __gshared string outdir;

/// Which scripted shots to write.
enum ShotSet
{
    regression, /// The regression set.
    readme,     /// assets/screenshot.png.
    site,       /// Poses for the website, site/img.
}

/// Write `set` to `dir` from `h`, a headless host showing the shell. 0 on
/// success, 1 if a step failed.
int shots_run(Host h, string dir, ShotSet set)
{
    host = h;
    outdir = dir;
    try
    {
        mkdirRecurse(dir);
        final switch (set)
        {
        case ShotSet.regression: shots_all();    break;
        case ShotSet.readme:     shots_readme(); break;
        case ShotSet.site:       shots_site();   break;
        }
    }
    catch (Exception e)
    {
        logCritical("shots: %s", e.msg);
        return 1;
    }
    return 0;
}

private:

/// Fixture paths. `mid`: multi-screen document, `other`: second document,
/// `diffB`: `diffA` with overwritten bytes and a tail, `diffC`: `diffA` with
/// bytes inserted, removed and overwritten.
struct Fixtures
{
    string mid, other, diffA, diffB, diffC;
}

/// Write the fixtures. Seeded PRNG so runs produce identical pixels.
Fixtures fixtures()
{
    string dir = buildPath(tempDir, "vddhx-shots");
    mkdirRecurse(dir);

    Xorshift rnd = Xorshift(0x5eed);
    ubyte[] noise(size_t n)
    {
        ubyte[] bytes = new ubyte[n];
        foreach (ref ubyte b; bytes)
            b = cast(ubyte) uniform(0, 256, rnd);
        return bytes;
    }

    Fixtures f;
    f.mid   = buildPath(dir, "mid.bin");
    f.other = buildPath(dir, "other.bin");
    f.diffA = buildPath(dir, "diff-a.bin");
    f.diffB = buildPath(dir, "diff-b.bin");
    f.diffC = buildPath(dir, "diff-c.bin");

    // 0x1000: several screens, so %50, Ctrl+End and find wrap-around move.
    write(f.mid, noise(0x1000));
    write(f.other, noise(0x200));

    ubyte[] a = noise(0x800);
    ubyte[] b = a.dup;
    // Differences within the first screen.
    foreach (size_t at; [0x08, 0x09, 0x31, 0x32, 0x33, 0xa0, 0x155, 0x1f0, 0x1f1])
        b[at] = cast(ubyte) ~b[at];
    write(f.diffA, a);
    write(f.diffB, b ~ noise(0x400)); // tail only in diffB
    ubyte[] c = a[0 .. 0x40] ~ noise(5) ~ a[0x40 .. 0x100] ~ a[0x120 .. $];
    c[0x190] = cast(ubyte) ~c[0x190];
    write(f.diffC, c);
    return f;
}

/// One frame after model changes, then more until background jobs and field searches finish.
void frame()
{
    shell_dirty();
    host.frame();
    while (ui_jobs_busy() || ui_fields_busy() || fieldtree_busy())
    {
        Thread.sleep(1.msecs);
        shell_dirty();
        host.frame();
    }
}

/// Write a frame to `name`.png once background jobs settle.
void shot(string name)
{
    frame();
    host.screenshotPath = buildPath(outdir, name ~ ".png");
    shell_dirty();
    host.frame();
}

/// Same state under the light theme, then back to dark.
void light(string name)
{
    theme_use("light");
    frame();
    shot(name);
    theme_defaults();
    frame();
}

/// Press `k` with `mods` held.
void key(uint k, ubyte mods = 0)
{
    host.injectKey(k, mods);
    frame();
}

/// Type `s`.
void text(string s)
{
    host.injectText(s);
    frame();
}

/// Throw `what` unless `ok`: later shots would show the wrong state.
void need(bool ok, string what)
{
    if (ok == false)
        throw new Exception(what);
}

/// First node in tree order with one of `roles` and label `prefix`, else one
/// starting with it, or null.
const(AccessNode)* seek(string prefix, Role[] roles...)
{
    const(AccessNode)* exact = search((const(AccessNode)* n) =>
        roles.canFind(n.info.role) && n.info.label == prefix);
    if (exact)
        return exact;
    return search((const(AccessNode)* n) =>
        roles.canFind(n.info.role) && n.info.label.startsWith(prefix));
}

/// First node in tree order that `match` takes, or null.
const(AccessNode)* search(scope bool delegate(const(AccessNode)*) match)
{
    AccessTree t = new AccessTree;
    t.update(host.tree, host.focused, true);
    const(AccessNode)* walk(ulong id)
    {
        const(AccessNode)* n = t.find(id);
        if (n is null)
            return null;
        if (match(n))
            return n;
        foreach (ulong c; n.children)
            if (const(AccessNode)* hit = walk(c))
                return hit;
        return null;
    }
    return walk(accessRootId);
}

/// Whether an omnibar row has `text` in its label or detail, or the empty list
/// hint does.
bool shows(string text)
{
    return search((const(AccessNode)* n) {
        if (n.info.role == Role.listBoxOption)
            return n.info.label.canFind(text) || n.info.description.canFind(text);
        return n.info.role == Role.listBox && n.info.label == "Matches" && n.info.description.canFind(text);
    }) !is null;
}

/// Bounds of every node with `role`, in tree order.
Rect[] every(Role role)
{
    AccessTree t = new AccessTree;
    t.update(host.tree, host.focused, true);
    Rect[] found;
    void walk(ulong id)
    {
        const(AccessNode)* n = t.find(id);
        if (n is null)
            return;
        if (n.info.role == role)
            found ~= n.bounds;
        foreach (ulong c; n.children)
            walk(c);
    }
    walk(accessRootId);
    return found;
}

/// Middle of `r`.
Point mid(Rect r)
{
    return Point(r.x + r.w / 2, r.y + r.h / 2);
}

/// Middle of the node `seek` finds, throws if there is none.
Point at(string prefix, Role[] roles...)
{
    const(AccessNode)* n = seek(prefix, roles);
    need(n !is null, format("nothing shown named \"%s\"", prefix));
    return mid(n.bounds);
}

/// Middle of tab `title`.
Point tab(string title)
{
    return at(title, Role.tab);
}

/// Drop button of `pane` a step `dx`, `dy` from its middle one (center, -1
/// left or up, 1 right or down). Default dock style: 32 pixel buttons, 4 apart.
Point guide(Rect pane, int dx, int dy)
{
    Point m = mid(pane);
    return Point(m.x + dx * 36, m.y + dy * 36);
}

/// Bounds of the dock panes, in tree order.
Rect[] panes()
{
    return every(Role.pane);
}

/// Pointer to `p`.
void move(Point p)
{
    host.inject(PointerKind.move, p);
    frame();
}

/// `button` down at `p`.
void down(Point p, ubyte button = 1)
{
    host.inject(PointerKind.move, p);
    host.inject(PointerKind.down, p, 1, button);
    frame();
}

/// `button` up at `p`.
void up(Point p, ubyte button = 1)
{
    host.inject(PointerKind.up, p, 1, button);
    frame();
}

/// Click `button` at `p`.
void click(Point p, ubyte button = 1)
{
    down(p, button);
    up(p, button);
}

/// Press at `from`, drag to each of `to`, shooting `names` on the way, then
/// release at the last.
void drag(Point from, Point[] to, string[] names = null)
{
    down(from);
    foreach (size_t i, Point p; to)
    {
        // Two steps, so the drag passes its threshold before arriving.
        host.inject(PointerKind.move, Point((from.x + p.x) / 2, (from.y + p.y) / 2));
        move(p);
        if (i < names.length && names[i].length)
            shot(names[i]);
    }
    up(to[$ - 1]);
}

/// Pointer to the bottom right corner, off tabs and rows.
void park()
{
    move(Point(host.logicalSize.w - 2, host.logicalSize.h - 2));
}

/// Wheel `dy` and `dx` pixels at `p`.
void wheel(Point p, float dy, float dx = 0)
{
    host.injectWheel(p, dy, dx);
    frame();
}

/// Open menu `title` and take `item`.
void menu(string title, string item)
{
    click(at(title, Role.menuItem));
    click(at(item, Role.menuItem, Role.menuItemCheckBox));
    park();
}

/// Close the omnibar the way Esc does, restoring previews.
void close()
{
    if (ui_omni_active())
        key(Key.escape);
}

/// Files dragged over `p` from outside, not dropped.
void hover(Point p)
{
    Event e = Event(EventKind.fileHover);
    e.pos = p;
    host.handle(e);
    frame();
}

/// File `path` dropped at `p`.
void drop(string path, Point p)
{
    Event e = Event(EventKind.fileDrop);
    e.paths = [ path ];
    e.pos = p;
    host.handle(e);
    frame();
}

/// Readme pose from the repo's files (run from the repo root). Panes split
/// top and bottom so both views keep every column, the icon's structure on
/// top under the `#` omnibar, the ELF below for byte colors.
void shots_readme()
{
    prefs.columns = 16; // flush with the 710 wide window
    ui_open("README.md");
    ui_open("assets/icon/vddhx-256.png");
    frame();

    ui_split_down();
    ui_open("vddhx");
    frame();
    foreach (int i; 0 .. 4)
        key(Key.down);
    foreach (int i; 0 .. 2)
        key(Key.right);
    foreach (int i; 0 .. 9)
        key(Key.right, Mod.shift);
    ui_focus_pane(0);

    ui_omni_toggle(OMNI_STRUCTURE);
    frame();
    text("iend");
    foreach (int i; 0 .. 2)
        key(Key.down);
    shot("readme");
}

/// Website poses. `site-diff`: a comparison stacked top and bottom, so both
/// sides keep every column. `site-panes`: a column beside two stacked panes.
void shots_site()
{
    Fixtures fix = fixtures();
    prefs.columns = 16;
    ui_open(fix.diffA);
    frame();
    ui_compare_with(fix.diffB);
    focused.splitDown = true; // compare splits right, the dock places it next frame
    frame();
    ui_diff_step(false); // `}`: caret on the first difference
    frame();
    park();
    shot("site-diff");

    // One column left, two panes stacked right: same document in three views,
    // the lower right also holding another file.
    ui_close_pane();         // diff-b's, which ends the diff
    ui_close_current_tab();  // diff-a, leaves a scratch tab the next open reuses
    prefs.columns = 0;       // auto: each pane fits its width
    ui_open(fix.mid);
    ui_columns_set(0);       // the reused tab kept its own width, splits copy it
    frame();
    ui_split();
    ui_split_down();
    ui_open(fix.other);
    frame();
    ui_focus_pane(1);        // upper right: same document, further down
    foreach (int i; 0 .. 40)
        key(Key.down);
    frame();
    park();
    shot("site-panes");
}

/// The regression set.
void shots_all()
{
    Fixtures fix = fixtures();

    // Multi-row file.
    ui_open(fix.mid);
    frame();
    shot("rows");

    // PNG, for structure colors and borders. Closed after, later scenarios
    // count tabs.
    ui_open("assets/icon/vddhx-256.png");
    frame();
    shot("structure-png");
    light("structure-png-light");
    // Inspector tab beside it, on IHDR width, its field row highlighted.
    hex_set_caret(focusedView.hex, 0x10);
    ui_side_toggle(ViewKind.inspector);
    frame();
    frame();
    shot("inspector");
    ui_side_toggle(ViewKind.inspector);
    ui_side_toggle(ViewKind.fields);
    frame();
    frame();
    shot("structure-tab");
    ui_side_toggle(ViewKind.fields);
    hex_set_caret(focusedView.hex, 0);
    frame();
    // Hovering a byte names its field. Needs real time (tooltip delay).
    move(shell_grid().pointOf(0x12));
    Thread.sleep(800.msecs);
    frame();
    shot("structure-tip");
    park();
    // Off under View, the same byte shows nothing.
    menu("View", "Field Tooltips");
    move(shell_grid().pointOf(0x12));
    Thread.sleep(800.msecs);
    frame();
    shot("structure-tip-off");
    menu("View", "Field Tooltips");

    // '#' list: flat fields with trails. Enter selects the whole span.
    ui_omni_toggle(OMNI_STRUCTURE);
    frame();
    shot("omni-struct");
    light("omni-struct-light");

    // The wheel scrolls the list, not the highlight, an arrow key scrolls back
    // to it.
    const(AccessNode)* matches = seek("Matches", Role.listBox);
    need(matches !is null, "omnibar rows shown");
    Rect list = matches.bounds;
    foreach (int i; 0 .. 4)
        wheel(mid(list), list.h / 10);
    shot("omni-wheel");
    key(Key.down);
    shot("omni-wheel-reveal");
    park();

    // Walking the list moves the caret, centered in the area the box doesn't
    // cover. Esc restores.
    text("idat");
    foreach (int i; 0 .. 4) // to the chunk's crc
        key(Key.down);
    shot("omni-struct-preview");
    close();
    shot("omni-struct-restored");

    ui_omni_toggle(OMNI_STRUCTURE);
    frame();
    text("ihdr wid");
    need(shows("IHDR / width"), "struct rows match through the trail");
    shot("omni-struct-filter");
    key(Key.enter);
    shot("omni-struct-jump");

    ui_close_current_tab();
    frame();

    shot("startup");

    // File menu open.
    click(at("File", Role.menuItem));
    shot("menu");

    // Its Open Recent submenu, the files opened so far by name. Hovering one
    // shows its path, which needs real time (tooltip delay).
    click(at("Open Recent", Role.menuItem));
    shot("menu-recent");
    move(at("1 ", Role.menuItem));
    Thread.sleep(800.msecs);
    frame();
    shot("menu-recent-tip");
    key(Key.escape);

    // Editing. Esc closes the menu.
    key(Key.escape);
    park();
    text("deadbeefcafe");
    shot("edit");

    // Overwrite the first byte, then Delete.
    key(Key.home);
    text("42");
    key(Key.delete_);
    shot("edit-ovr");

    key('z', Mod.ctrl);
    shot("undo");
    key('y', Mod.ctrl);
    shot("redo");

    // Nibble caret. One digit leaves a half byte, caret on the low nibble,
    // Left goes back to the high one.
    key(Key.home);
    text("a");
    shot("nibble-low");
    key(Key.left);
    shot("nibble-high");

    // Copy four bytes, paste at the end.
    key(Key.home);
    foreach (int i; 0 .. 3)
        key(Key.right, Mod.shift);
    shot("clip-sel");
    // Same, recolored through .vddhxrc color lines.
    foreach (string[2] c; [ ["zero", "red"], ["normal", "yellow"], ["selection", ":#204020"],
        ["cursor", "brightpurple"], ["mirror", "white"], ["ui-accent", "brightred"],
        ["ui-status", "black:#c0c0c0"], ["ui-tab", "white:#303060"], ["offset", "aqua"] ])
        theme_color(c[0], c[1], true);
    shot("colors");
    theme_defaults();
    light("light");
    // Text lane copy, non-printables become dots.
    ui_copy_text();
    shot("clip-text");
    ui_copy();
    key(Key.end, Mod.ctrl);
    ui_paste();
    shot("clip-paste");

    // Paste on a bare caret, overwriting: row 0x10's head, size unchanged.
    key(Key.home, Mod.ctrl);
    key(Key.down);
    ui_paste();
    shot("clip-ovr");

    // Paste over a two-byte selection at 0x24: replaces it, document grows by 2.
    key(Key.down);
    key(Key.right, Mod.shift);
    ui_paste();
    shot("clip-replace");

    // Cut the four bytes at 0x24. Caret is at 0x28, a bare Left moves a nibble
    // while editing, hence 8. Pasting back on a bare caret overwrites.
    foreach (int i; 0 .. 8)
        key(Key.left);
    foreach (int i; 0 .. 3)
        key(Key.right, Mod.shift);
    ui_cut();
    shot("clip-cut");
    ui_paste();
    shot("clip-cut-undone");

    // Help > About through the menu.
    menu("Help", "About");
    shot("about");

    // Link hover.
    move(at("https://", Role.link));
    shot("about-link");
    click(at("Close", Role.button));
    park();

    // Edit > Settings, one shot per category.
    menu("Edit", "Settings");
    shot("settings");
    foreach (string page; ["Appearance", "Colors", "Keys", "History", "Defaults"])
    {
        click(at(page, Role.listBoxOption));
        switch (page)
        {
        case "Appearance":
            shot("settings-appearance");
            // Font dialog over the UI font, lists the installed fonts.
            click(at("Choose...", Role.button));
            shot("settings-font-dialog");
            // OK takes the font the dialog opened on.
            click(at("OK", Role.button));
            shot("settings-font-picked");
            prefs.font = null;
            ui_fonts(false);
            frame();
            // auto adds the dark and light mode rows.
            prefs.theme = "auto";
            shot("settings-appearance-auto");
            prefs.theme = "dark";
            frame();
            break;
        case "Colors":
            shot("settings-colors");
            light("settings-colors-light");
            break;
        case "Keys":
            shot("settings-keys");
            // First row waits for a key, Esc stops it.
            click(at("Add", Role.button));
            shot("settings-keys-capture");
            key(Key.escape);
            break;
        case "History":
            shot("settings-history");
            break;
        default:
            shot("settings-defaults");
        }
    }
    ui_close_current_tab();
    frame();

    // Tools > Hash: the name list, a run row, then the hashes tab.
    menu("Tools", "Hash...");
    shot("hash-prompt");
    text("md5 sha");
    shot("hash-prompt-complete");
    text("25");
    key(Key.tab);
    text("crc32");
    shot("hash-prompt-run");
    key(Key.enter);
    shot("hashes");
    key(Key.down);
    shot("hashes-selected");
    light("hashes-light");
    ui_close_current_tab();
    frame();

    // Tools > Edit Structure Script: beside the bytes, then a compile error.
    ui_open("assets/icon/vddhx-256.png");
    frame();
    menu("Tools", "Edit Structure Script");
    shot("script");
    click(at("Script", Role.menuItem));
    shot("script-menu");
    key(Key.escape);
    park();
    key(Key.end, Mod.ctrl);
    text("@");
    text("c");
    shot("script-roles");
    light("script-roles-light");
    key(Key.escape);
    key(Key.backspace);
    key(Key.backspace);
    text("u32 oops == nope;");
    shot("script-error");
    light("script-error-light");
    ConfirmAuto confirm = uiConfirmAuto;
    uiConfirmAuto = ConfirmAuto.discard;
    ui_close_current_tab();
    uiConfirmAuto = confirm;
    ui_close_current_tab();
    frame();

    // Three tabs, the first has the unsaved dot, scratch in front.
    ui_open(fix.other);
    ui_new_tab();
    park();
    shot("tabs");

    // Clicking a tab restores its document, caret and all.
    click(tab("mid.bin"));
    park();
    shot("tabs-select");

    // Read-only shows on the tab.
    ui_toggle_readonly();
    shot("tab-readonly");
    ui_toggle_readonly();

    // Tab hover shows the full path. Needs real time (tooltip delay).
    move(tab("other.bin"));
    Thread.sleep(800.msecs);
    frame();
    shot("tab-tip");

    // Drag reorders. Dragged past the last tab, it stops at the last slot.
    Point grab = tab("mid.bin");
    drag(grab, [ Point(grab.x + 40, grab.y), Point(grab.x + 500, grab.y) ],
        [ "tabs-drag", "tabs-drag2" ]);
    park();
    shot("tabs-dropped");

    // Middle-click closes. other.bin is unmodified, so no prompt.
    click(tab("other.bin"), 2);
    park();
    shot("tabs-closed");

    // Right-click opens the tab menu.
    click(tab("mid.bin"), 3);
    shot("tab-menu");
    key(Key.escape);
    park();

    // Panes. Same document, separate view, only the focused pane's accent is lit.
    ui_split();
    shot("pane-split");

    // Moving in the right pane doesn't move the left.
    foreach (int i; 0 .. 24)
        key(Key.down);
    shot("pane-apart");

    // Edits show in both panes.
    text("ff");
    shot("pane-shared-edit");

    ui_split();
    shot("pane-three");

    // Drag the first splitter, the third pane keeps its width.
    Rect[] p = panes();
    Point bar = Point((p[0].x + p[0].w + p[1].x) / 2, p[0].y + p[0].h / 2);
    down(bar);
    move(Point(bar.x + 100, bar.y));
    shot("pane-resize");
    up(Point(bar.x + 100, bar.y));

    // Clicking a pane focuses it.
    click(Point(panes()[0].x + 40, panes()[0].y + 120));
    park();
    shot("pane-focus");

    // Drops go to the pane under the pointer, not the focused one (the left).
    Point right = mid(panes()[$ - 1]);
    hover(right);
    shot("drop-hover");
    drop(fix.other, right);
    park();
    shot("drop-landed");

    // Drag a tab into another pane, the target highlighted. Aimed at the
    // leftmost pane's middle drop button to join.
    drag(tab("other.bin"), [ mid(panes()[0]) ], [ "tab-detached" ]);
    park();
    // The view moves whole, the target takes focus.
    shot("tab-handed-over");

    // Dragging a pane's last tab out closes the pane, a neighbor takes its
    // width.
    Rect last = panes()[$ - 1];
    Point leaving;
    foreach (Rect r; every(Role.tab))
        if (r.x >= last.x)
            leaving = mid(r);
    need(leaving != Point.init, "the rightmost pane has a tab");
    drag(leaving, [ mid(panes()[0]) ]);
    park();
    shot("pane-emptied");

    // Dropped on the top button: split, the preview covers the top half.
    Rect first = panes()[0];
    drag(tab("mid."), [ guide(first, 0, -1) ], [ "tab-split-hover" ]);
    park();
    shot("tab-split-done");

    // Restore for later scenarios.
    ui_close_pane();
    frame();

    // Dragging a tab down over its grid must not select bytes. Offsets must
    // match in both shots.
    first = panes()[0];
    click(Point(first.x + 100, first.y + 100));
    park();
    shot("tab-drag-caret");
    Point own = tab(focusedDoc.title);
    down(own);
    move(Point(own.x, own.y + 120));
    move(Point(own.x, own.y + 250));
    shot("tab-drag-held");
    // Released back on its tab, nothing moves.
    move(own);
    up(own);
    park();

    // Split down. New pane below in the same column, others don't move.
    ui_split_down();
    shot("pane-split-down");

    // Lower pane moves alone, the upper stays dim.
    foreach (int i; 0 .. 12)
        key(Key.down);
    shot("pane-stacked-apart");

    // Drag the horizontal splitter.
    p = panes();
    Rect upper, lower;
    foreach (Rect a; p)
        foreach (Rect b; p)
            if (b.y > a.y + a.h - 1 && b.x < a.x + a.w && a.x < b.x + b.w)
            {
                upper = a;
                lower = b;
            }
    need(lower.h > 0, "split down made a pane below");
    Point hbar = Point(upper.x + upper.w / 2, (upper.y + upper.h + lower.y) / 2 - 10);
    down(hbar);
    move(Point(hbar.x, hbar.y - 120));
    shot("pane-stack-resize");
    up(Point(hbar.x, hbar.y - 120));

    // Restore. The closing view shares its document: no prompt.
    ui_close_pane();
    park();
    shot("pane-stack-closed");

    // Dropped on the wide pane's left button: new column beside it, left-half
    // preview. The narrow one has no side buttons.
    drag(tab("other"), [ guide(panes()[0], -1, 0) ], [ "tab-split-side-hover" ]);
    park();
    shot("tab-split-side-done");

    // Restore.
    ui_close_pane();
    frame();

    // Omnibar.
    ui_omni_toggle();
    frame();
    shot("omni");

    text("mid");
    shot("omni-filter");

    // Down wraps on a single match.
    key(Key.down);
    shot("omni-down");

    // Toggling another mode switches instead of closing.
    ui_omni_toggle(OMNI_COMMAND);
    shot("omni-command");

    // Alias "diff" finds "Compare With...", label shown unchanged.
    text("diff");
    shot("omni-alias");

    ui_omni_toggle(OMNI_HELP);
    shot("omni-help");

    // Enter on the sheet just closes it.
    key(Key.enter);
    shot("omni-closed");

    // Switcher: pick a tab by name.
    ui_omni_toggle();
    frame();
    text("unt");
    key(Key.enter);
    shot("omni-switched");

    // ':' shows a live readout of the target. On mid.bin.
    ui_omni_toggle();
    frame();
    text("mid");
    key(Key.enter);

    ui_omni_toggle(OMNI_ADDRESS);
    shot("omni-goto-empty"); // syntax hint

    text("0x40");
    shot("omni-goto");

    key(Key.enter);
    shot("omni-goto-done"); // caret on 0x40, scrolled to

    // Relative and percent forms.
    ui_omni_toggle(OMNI_ADDRESS);
    frame();
    text("+16");
    shot("omni-goto-relative");
    close();

    ui_omni_toggle(OMNI_ADDRESS);
    frame();
    text("%50");
    shot("omni-goto-percent");
    close();

    // Find. A needle at the top, caret at the end, so the search wraps.
    key(Key.home, Mod.ctrl);
    text("cafebabe");
    key(Key.end, Mod.ctrl);

    ui_omni_toggle(OMNI_FIND);
    shot("omni-find-words"); // prefix list
    text("u");
    shot("omni-find-narrow");
    text("tf16:");
    shot("omni-find-text"); // prefix only

    // Enter on a prefix fills it in, caret after it.
    close();
    ui_omni_toggle(OMNI_FIND);
    frame();
    text("utf1");
    key(Key.enter);
    text("hi");
    shot("omni-find-picked");

    // Same for Tab, the box keeps the keyboard.
    close();
    ui_omni_toggle(OMNI_FIND);
    frame();
    text("utf1");
    key(Key.tab);
    shot("omni-find-tab");
    need(shows("not a pattern yet"), "Tab keeps the find box open");

    close();
    ui_omni_toggle(OMNI_FIND);
    frame();
    text("0xcafebabe");
    shot("omni-find"); // pattern bytes preview
    key(Key.enter);
    shot("omni-find-hit"); // match selected, scrolled to, reported

    // Backward box: the tag says so.
    ui_find_back_prompt();
    frame();
    text("0xcafebabe");
    shot("omni-find-back");
    close();

    // No match is reported.
    ui_omni_toggle(OMNI_FIND);
    frame();
    text("utf8:'no such text here'");
    key(Key.enter);
    shot("omni-find-miss");

    // Pattern write prompt: the row says what Enter writes, or what's wrong.
    key(Key.home); // drop the find hit's selection
    ui_write_prompt(false, true);
    frame();
    text("0x40:0x7f x:de ad be ef");
    shot("omni-write");
    close();
    ui_write_prompt(true, true);
    frame();
    text("16 deadbeef");
    shot("omni-write-bad");
    close();

    // Inspector, filtered by type name.
    ui_omni_toggle(OMNI_INSPECT);
    shot("omni-inspect");
    text("32");
    shot("omni-inspect-filter");
    close();

    // A value after the type: one row saying what Enter writes.
    ui_omni_toggle(OMNI_INSPECT);
    frame();
    text("u32 1234");
    shot("omni-inspect-write");
    close();
    ui_omni_toggle(OMNI_INSPECT);
    frame();
    text("u8 256");
    shot("omni-inspect-write-bad");
    close();

    // The document's byte order sorts its half first, both are listed.
    ui_endian_toggle();
    ui_omni_toggle(OMNI_INSPECT);
    shot("omni-inspect-big");
    close();
    ui_endian_toggle();
    frame();

    // Columns and charset through the omnibar, back to 16 columns ASCII after.

    // Empty: placeholder, suggested widths, the current one highlighted.
    ui_columns_prompt();
    shot("prompt-columns");

    // Walking the list previews on the grid.
    key(Key.down);
    key(Key.down);
    shot("prompt-columns-browse");

    // Esc reverts.
    close();
    shot("columns-restored");

    // Typed width, read back in the pinned row. 48 overflows the pane and
    // clips.
    ui_columns_prompt();
    frame();
    text("48");
    need(shows("48 bytes to the row"), "columns row reads the typed width");
    shot("prompt-columns-typed");
    key(Key.enter);
    shot("columns-48");

    // Sideways wheel reveals the clipped part, the header follows. End brings
    // the caret in, Home goes back. The selection is put back after.
    Point grid = mid(panes()[0]);
    foreach (int i; 0 .. 6)
        wheel(grid, 0, 30);
    shot("columns-48-wheel");
    key(Key.end);
    shot("columns-48-end");
    key(Key.home);
    shot("columns-48-home");
    foreach (int i; 0 .. 3)
        key(Key.right, Mod.shift);

    // A bad count is reported.
    ui_columns_prompt();
    frame();
    text("wide");
    need(shows("not a column count"), "columns row reports a bad count");
    shot("prompt-columns-bad");
    close();

    // "auto" by name.
    ui_columns_prompt();
    frame();
    text("auto");
    key(Key.enter);
    shot("columns-auto");

    // Charset: walking the list previews the text lane.
    ui_charset_prompt();
    shot("prompt-charset");
    key(Key.down);
    shot("prompt-charset-browse");
    key(Key.enter);
    shot("charset-cp437");

    // Typing matches short and full names.
    ui_charset_prompt();
    frame();
    text("ebc");
    need(shows("ebcdic"), "charset rows match short names");
    key(Key.enter);
    shot("charset-ebcdic");

    // No chords for either, the command list is the keyboard route.
    ui_omni_toggle(OMNI_COMMAND);
    frame();
    text("set");
    need(shows("Character Set..."), "commands list Character Set");
    shot("omni-command-charset");
    close();

    // Offset base: octal by browsing, then decimal by name. Lane headers and
    // the status bar follow. Left on decimal for the View menu shot.
    ui_address_prompt();
    frame();
    key(Key.down);
    key(Key.down);
    shot("prompt-address-browse");
    key(Key.enter);
    shot("address-oct");
    ui_address_prompt();
    frame();
    text("dec");
    key(Key.enter);
    shot("address-dec");

    // View menu shows both values. Non-default values, so a fixed label would
    // show.
    click(at("View", Role.menuItem));
    shot("menu-view");
    click(at("Inspect Bytes...", Role.menuItem));
    close();

    ui_charset_set(&ASCII);
    ui_address_set(HexBase.hex);
    cast(void) ui_columns_set(16);
    park();

    // Text size: four points up, then back. Grid rows and lanes follow.
    foreach (int i; 0 .. 4)
        ui_zoom(1);
    shot("zoom");
    ui_zoom(0);
    frame();

    // Fonts swap between frames: the UI takes the file, the editor font is
    // missing and stays.
    prefs.font = "assets/fonts/DejaVuSansMono.ttf";
    prefs.monofont = "No Such Font";
    ui_fonts(false);
    shot("fonts");
    prefs.font = prefs.monofont = null;
    ui_fonts(false);
    frame();

    // Bookmarks, one byte then four, in grid and minimap.
    ui_mark_toggle();
    shot("mark-set");
    key(Key.down);
    key(Key.down);
    foreach (int i; 0 .. 3)
        key(Key.right, Mod.shift);
    ui_mark_toggle();
    shot("mark-range");
    ui_omni_toggle(OMNI_BOOKMARK);
    shot("omni-marks");
    key(Key.enter);
    shot("omni-marks-jump");

    // Name the bookmark. The status bar and '@' list show the name.
    ui_mark_name();
    frame();
    text("magic");
    shot("mark-name");
    key(Key.enter);
    shot("mark-named-message");
    ui_status_dismiss(); // as the next key would
    char[256] buf = void;
    bool message;
    need(ui_status_line(buf, message).endsWith("  magic"), "status bar names the bookmark");
    shot("mark-named");
    light("mark-named-light");
    ui_omni_toggle(OMNI_BOOKMARK);
    shot("omni-marks-named");
    text("mag");
    need(shows("magic"), "bookmarks match by name");
    close();

    // A command that reopens the box in another mode (inspector).
    ui_omni_toggle(OMNI_COMMAND);
    frame();
    text("inspect");
    key(Key.enter);
    shot("omni-command-reopen");
    close();

    // Clear all from the command list, the empty list shows a hint.
    ui_omni_toggle(OMNI_COMMAND);
    frame();
    text("clear book");
    key(Key.enter);
    ui_omni_toggle(OMNI_BOOKMARK);
    shot("omni-marks-empty");
    close();

    // Skip runs. Eight zeroes at row 0.
    key(Key.home, Mod.ctrl);
    text("0000000000000000");
    key(Key.home, Mod.ctrl);
    shot("skip-run");       // caret at 0x00
    ui_skip_element(false);
    shot("skip-fwd");       // past the zeroes: 0x08
    ui_skip_element(true);
    shot("skip-back");      // 0x07, the run's last byte
    ui_skip_element(true);
    shot("skip-back2");     // back to 0x00

    // Shift selects the run, not the byte after it.
    ui_skip_element(false, true);
    shot("skip-grow");      // 0x00-0x07 selected
    ui_skip_element(false, true);
    shot("skip-grow2");     // extends over the next run

    // Backward with nothing different below: ends at 0x00.
    key(Key.home, Mod.ctrl);
    foreach (int i; 0 .. 16) // a nibble each: 8 bytes
        key(Key.right);
    ui_skip_element(true, true);
    shot("skip-grow-back"); // 0x00-0x08

    // The selection is the element: three identical 4-byte records at 0x10,
    // the first selected. Skips record-wise, keeping the selection.
    key(Key.home, Mod.ctrl);
    key(Key.down);
    text("cafe0001cafe0001cafe0001");
    key(Key.home, Mod.ctrl);
    key(Key.down);
    foreach (int i; 0 .. 3)
        key(Key.right, Mod.shift);
    shot("skip-sel");       // cafe0001 at 0x10
    ui_skip_element(false);
    shot("skip-sel-fwd");   // past the run, selection kept
    ui_skip_element(true);
    shot("skip-sel-back");  // back onto the last record

    // Clicking outside closes without taking.
    ui_omni_toggle();
    frame();
    click(Point(400, 400));
    park();
    shot("omni-dismissed");

    // Diff: diffA draws normally, diffB carries the coloring (dim where equal,
    // red where not).
    ui_open(fix.diffA);
    frame();
    ui_compare_with(fix.diffB);
    frame();
    shot("diff");
    light("diff-light");

    // Scrolling one side scrolls the other, offsets still line up.
    Point other = at("diff-b.bin", Role.pane);
    wheel(other, 200);
    frame();
    shot("diff-scrolled");

    // Past the shorter file's end: diffA stops at its last screen, diffB goes
    // on into added bytes.
    foreach (int i; 0 .. 10)
        wheel(other, 600);
    frame();
    shot("diff-tail");

    // Closing one side ends the diff. diffB has no edits: no prompt.
    ui_close_current_tab(); // the focused pane is the diff's
    park();
    shot("diff-closed");

    // Aligned by content: 5 bytes inserted at 0x40 and 0x20 removed at 0x100
    // show as gaps, rows after them stay level.
    ui_open(fix.diffA);
    frame();
    ui_compare_with(fix.diffC);
    frame();
    shot("diff-aligned");
    ui_diff_step(false); // the insertion
    frame();
    ui_diff_step(false); // the removal
    frame();
    shot("diff-aligned-removal");
    // An insert on the colored side faces a gap, undoing it realigns.
    focusedView.hex.insertMode = true;
    text("ee");
    shot("diff-aligned-insert");
    key('z', Mod.ctrl);
    shot("diff-aligned-undone");
    focusedView.hex.insertMode = false;
    ui_toggle_diff_align();
    shot("diff-aligned-off");
    ui_close_current_tab();
    frame();

    // Menu items that open the omnibar, clicked. One shot for the sheet, the
    // rest check for a row of the expected mode.
    static immutable string[3][9] raises = [
        [ "Help",      "Keyboard Shortcuts...", "Omnibar: this sheet" ],
        [ "Search",    "Find...",               "bytes as written" ],
        [ "Search",    "Go to Offset...",       "waiting for an offset" ],
        [ "View",      "Inspect Bytes...",      "u8" ],
        [ "View",      "Columns...",            "fit the row to the pane" ],
        [ "View",      "Character Set...",      "IBM PC Code Page 437" ],
        [ "View",      "Offset Format...",      "Octal" ],
        [ "Bookmarks", "List Bookmarks...",     "no bookmarks in this document" ],
        [ "Bookmarks", "Name Bookmark...",      "type a name, Enter to set" ],
    ];
    foreach (ref immutable string[3] step; raises)
    {
        menu(step[0], step[1]);
        need(shows(step[2]), format("%s > %s opens the omnibar", step[0], step[1]));
        if (step[1] == "Keyboard Shortcuts...")
            shot("menu-keys");
        close();
    }
    ui_mark_clear(); // Name Bookmark marked the caret
    frame();

    // Elite, from the About version line, posed 1.5 s in.
    menu("Help", "About");
    eliteSteps = 90; // before the first paint, the next one waits 16 ms
    click(at("vddhx ", Role.label));
    shot("elite");
}
