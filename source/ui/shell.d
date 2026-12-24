/// Shell: menu bar, the panes and tabs on a dock, status bar. Keys go through
/// the bindings first.
///
/// The model keeps which views each pane holds, the dock where panes sit. A
/// command changes the model and shell_sync moves the dock after it, a drag in
/// the dock moves the model through shell_adopt.
module ui.shell;

import std.algorithm.comparison : max, min;
import std.algorithm.searching : countUntil;
import std.array : replace;
import std.format : format;
import std.path : baseName;

import dentrite.containers : CrossAlign, aligned, column, expanded, panel;
import dentrite.command : Command, command;
import dentrite.dock : DockKind = Kind, DockNode, DockSpace, DockView, PaneContent, Zone;
import dentrite.geom : Point, Rect, Size;
import dentrite.host : Host;
import dentrite.node : Constraints, Key, KeyEvent, Live, Mod, Node;
import dentrite.overlay : Side;
import dentrite.signals;
import dentrite.theme : Theme;
import dentrite.widgets.label : Label, label;
import dentrite.widgets.menu : Menu, MenuItem, menu, menuBar, menuItem, menuSeparator,
    popupMenu;
import dentrite.widgets.tabs : TabInfo, TabProgress;

import bindings;
import hexgrid;
import hexview;
import theme : theme_stamp, theme_text;
import ui;
import ui.host;
import elite : ELITE_TITLE;
import preferences : prefs;
import project : ProjectNode;
import recent : recent_count, recent_files, recent_stamp;
import structure : StructureSpan, structure_siblings;
import ui.crumbs : CrumbStyle, Crumbs;
import ui.elite : ELITE_PANE, elite_close, elite_show;
import ui.hashes : hashes_drop, hashes_page;
import ui.fieldtree : fieldtree_drop, fieldtree_frame, fieldtree_page, fieldtree_pick;
import ui.inspector : inspector_drop, inspector_frame, inspector_page;
import ui.script : script_drop, script_page, script_poll;
import ui.settings : settings_page;
import ui.omnibox : omnibox_frame;

/// Shell root over `window`, after host_init and ui_init. Call inside the
/// root's effect scope.
public Node shell_build(Host window)
{
    host = window;
    stamp = signal(0u);
    status = signal("");
    textSize = signal(0);
    marksRead = signal(0u);
    marks = null;
    toggles = signal(0u);
    toggleIds = null;
    menuRows = null;

    dock = new DockView(new DockSpace(DockNode.stack()), null, null);
    dock.minPane = Size(PANE_MIN, PANE_MIN_H);
    dock.floating = false;
    dock.onLayout = () { shell_adopt(); };
    dock.onCloseRequest = (string id) { shell_close(id); };
    dock.tabMenu = (string id) => shell_tab_menu(id);
    dock.onBarDoubleClick = (DockNode st) { shell_new_tab(st); };
    dock.setTabInfo((string id) => shell_tab_info(id));
    dock.setTrailing((DockNode st) => cast(Node) label(() => shell_badge(st), "muted"));
    effect(() { string id = dock.current.get; untracked(() { shell_current(id); }); });
    shell_sync();

    MenuItem[] menus;
    foreach (ref immutable MenuDef m; MENUS)
        menus ~= menu(m.title)(shell_menu_rows(m.rows));

    window.beforeFrame ~= () { shell_frame(); };
    window.onCloseRequest = () => ui_may_quit();
    window.onText((string s) { cast(void) route_text(s); });
    window.onFileHover = (Point at) { cast(void) dock.fileHover(at); };
    window.onFileLeave = () { dock.fileLeave(); };
    window.onFileDrop = (string[] paths, Point at) { shell_drop(paths, at); };
    sizeChanged = &shell_theme;
    shell_theme();

    return new KeyRoot(column()(
        menuBar(menus),
        expanded(dock),
        panel("status")(statusLabel = label(() => status.get)),
    ));
}

/// Open the Elite title screen in a floating pane.
package void shell_elite()
{
    elite_show(dock);
}

/// Start moving the focused tab by the arrow keys, Enter docks it, Esc cancels.
package void shell_move_tab()
{
    cast(void) dock.startMove(shell_id(&focusedView()));
}

/// Move the focused tab `by` places along its tab bar, stopping at the ends.
package void shell_shift_tab(int by)
{
    if (dock.shiftTab(by, shell_id(&focusedView())))
        shell_adopt();
}

/// Hex panel of the focused view, null on non-hex tabs. For tests and
/// timings.
public HexGrid shell_grid()
{
    HexGrid* g = (&focusedView()) in grids;
    return g ? *g : null;
}

private:

/// Window the shell runs in.
__gshared Host host;
/// Bumped when commands or background work changed what the panels show.
__gshared Signal!uint stamp;
/// Status bar text.
__gshared Signal!string status;
/// Status bar label, announced to screen readers while it shows a message.
__gshared Label statusLabel;
/// Menu toggles that are on, a bit per toggleIds entry, set each frame.
__gshared Signal!uint toggles;
/// Commands of the menu toggles, in bit order.
__gshared int[] toggleIds;
/// Menu bar items that run a command, for their shortcut text.
__gshared BarItem[] menuRows;
/// File > Open Recent submenu.
__gshared Menu recentMenu;
/// recent_stamp and setting the submenu was built for.
__gshared uint recentFor;
/// Ditto.
__gshared bool recentOn;
/// Text size the theme was last made for, for the settings page.
__gshared Signal!int textSize;
/// Panes and tabs. A dock pane is a view, a stack is a model pane.
__gshared DockView dock;
/// Dock pane ID of each view.
__gshared string[View*] ids;
/// Ditto, reversed.
__gshared View*[string] views;
/// Hex panel of each view that has one (hex views).
__gshared HexGrid[View*] grids;
/// Breadcrumb strip of each view with a hex panel.
__gshared Crumbs[View*] crumbs;
/// Breadcrumb menu, built on each open.
__gshared Menu crumbMenu;
/// Strip and component the breadcrumb menu last opened for.
__gshared Crumbs crumbOpenOn;
/// Ditto.
__gshared size_t crumbOpenPart;
/// Page of each non-hex view that owns effects, disposed with its tab.
__gshared Node[View*] pages;
/// Node of a page view that takes the keyboard, like the hex panel does.
__gshared Node[View*] pageFocus;
/// Last dock pane ID handed out.
__gshared uint lastId;
/// shell_sync is moving the dock, whose pane choices are its own.
__gshared bool syncing;
/// Something may have changed the model since the last frame.
__gshared bool dirty;
/// Text of the key a binding just took, dropped when it arrives.
__gshared bool swallowText;
/// Focused view's pane ID at the last shell_sync.
__gshared string wanted;
/// Front view's pane ID shell_sync last gave each stack.
__gshared string[DockNode] fronts;
/// Tab marks by dock pane ID, worked out each frame.
__gshared TabInfo[string] marks;
/// Bumped when marks changed.
__gshared Signal!uint marksRead;
/// theme_stamp and text size of the theme last applied.
__gshared uint themeFor = uint.max;
/// Ditto.
__gshared int sizeFor;
/// Ditto, ligatures.
__gshared bool ligaturesFor;

/// Menu bar item and the command it runs.
struct BarItem
{
    int id;        /// CMD_* code
    MenuItem item; /// Relaid out when its shortcut text changes
}

/// Root around the shell: keys no node took go to the bindings.
final class KeyRoot : Node
{
    /// Around `child`.
    this(Node child)
    {
        add(child);
    }

    /// The child fills it.
    protected override Size performLayout(Constraints c)
    {
        children[0].offset = typeof(children[0].offset).init;
        return children[0].layout(Constraints.tight(Size(c.maxW, c.maxH)));
    }

    /// Any press dismisses the status message, before it lands so it can post
    /// its own.
    override void onPressInside(Point p)
    {
        ui_status_dismiss();
        host.requestFrame();
    }

    /// Keys the focused node left.
    override bool onKey(ref const KeyEvent e)
    {
        return route_key(e);
    }
}

/// Menu items for `rows`, submenus included.
Node[] shell_menu_rows(immutable(MenuRow)[] rows)
{
    Node[] items;
    foreach (ref immutable MenuRow r; rows)
    {
        if (r.id == MENU_RECENT)
        {
            MenuItem sub = menu(r.label)(shell_recent_items());
            recentMenu = sub.sub;
            items ~= sub;
        }
        else if (r.sub.length)
            items ~= menu(r.label)(shell_menu_rows(r.sub));
        else if (r.id < 0)
            items ~= menuSeparator();
        else
        {
            MenuItem it = menuItem(shell_command(r));
            menuRows ~= BarItem(r.id, it);
            items ~= it;
        }
    }
    return items;
}

/// Menu command for `r`: runs through the bindings' dispatch, shows
/// shell_menu_keys, and a check mark for toggles.
Command shell_command(ref immutable MenuRow r)
{
    int id = r.id;
    bool on;
    bool delegate() checked;
    if (ui_menu_toggle(id, on))
    {
        uint bit = 1u << toggleIds.length;
        toggleIds ~= id;
        checked = () => (toggles.get & bit) != 0;
    }
    return command(r.label, () { shell_run(id); }, checked: checked,
        keysLabel: shell_menu_keys(id).idup);
}

/// Shortcut column of menu command `id`: the value for prompts that set one,
/// else its first key.
const(char)[] shell_menu_keys(int id)
{
    switch (id)
    {
    case CMD_COLUMNS: return ui_columns_label();
    case CMD_CHARSET: return focusedDoc.charset.id;
    case CMD_ADDRESS: return ui_address_label(focusedView.hex.offsetBase);
    default:          return bind_keys(id);
    }
}

/// Menu bar shortcut text after a rebinding or a value change.
void shell_menu_sync()
{
    foreach (ref BarItem b; menuRows)
    {
        const(char)[] keys = shell_menu_keys(b.id);
        if (keys == b.item.command.keysLabel)
            continue;
        b.item.command.keysLabel = keys.idup;
        b.item.markNeedsLayout();
    }
}

/// Most files File > Open Recent lists, numbered 1 to 9 then 0.
enum size_t RECENT_MENU_MAX = 10;

/// Rows of File > Open Recent: the newest files by name, full path as tooltip, then Clear.
Node[] shell_recent_items()
{
    recentFor = recent_stamp();
    recentOn = prefs.recent;

    /// Action opening `path`.
    void delegate() opener(string path)
    {
        return () { cast(void) ui_open(path); shell_dirty(); };
    }

    Node[] items;
    const(string)[] files = recent_files();
    foreach (size_t i, string f; files[0 .. min(files.length, RECENT_MENU_MAX)])
    {
        string text = format("&%u  %s", (i + 1) % 10, baseName(f).replace("&", "&&"));
        MenuItem it = menuItem(command(text, opener(f)));
        it.setTooltip(f);
        items ~= it;
    }
    if (items.length == 0)
        items ~= new MenuItem(command(prefs.recent ? "No recent files" : "Turned off in Settings",
            null, enabled: () => false));
    items ~= menuSeparator();
    items ~= new MenuItem(command("Clear Recent Files", () { shell_run(CMD_RECENT_CLEAR); },
        enabled: () => recent_count() > 0, keysLabel: bind_keys(CMD_RECENT_CLEAR).idup));
    return items;
}

/// Run command `id` and refresh the shell.
void shell_run(int id)
{
    ui_run(id);
    shell_dirty();
}

/// Ask for a frame that refreshes the panels.
package void shell_dirty()
{
    dirty = true;
    host.requestFrame();
}

/// Frame start: model work, the model into the dock, theme, title, status.
void shell_frame()
{
    ui_fonts_apply();
    ui_pump();
    if (host_woken() || ui_jobs_busy())
        dirty = true;
    if (theme_stamp() != themeFor || host_size() != sizeFor || prefs.ligatures != ligaturesFor)
        shell_theme();

    ui_bytes_sync();
    shell_sync();
    omnibox_frame(dock, dock.bounds);
    shell_marks();
    if (fieldtree_pick())
        dirty = true; // the hex view is in another pane
    foreach (Pane* p; panes)
        if (p.views[p.current].kind == ViewKind.hex)
            ui_view_prepare(p.views[p.current]);
    if (HexGrid g = shell_grid())
        g.applyQueued();
    else
        shell_page_focus();
    foreach (Pane* p; panes)
        if (Crumbs* c = p.views[p.current] in crumbs)
        {
            View* v = p.views[p.current];
            if (prefs.crumbs == false)
            {
                c.set(null, null, false);
                continue;
            }
            int[16] levels = void;
            size_t first = crumbFirst(v);
            c.set(viewCrumbs(v), fieldMeaning(v.doc, cast(long) v.hex.cursor), true,
                first, first + crumbLevels(v, levels).length);
        }
    inspector_frame(); // after the queued caret moves
    fieldtree_frame();
    if (host_watch_dispatch())
        dirty = true;
    if (script_poll())
        dirty = true; // a fault came up while parsing
    if (ui_sync_diffs())
        dirty = true; // the peer pane was not the one touched
    ui_window_title();

    uint bits;
    foreach (size_t i, int id; toggleIds)
    {
        bool on;
        if (ui_menu_toggle(id, on) && on)
            bits |= 1u << i;
    }
    toggles.set(bits);
    shell_menu_sync();
    if (recent_stamp() != recentFor || prefs.recent != recentOn)
        recentMenu.setItems(shell_recent_items());

    char[256] buf = void;
    bool message;
    const(char)[] line = ui_status_line(buf, message);
    if (line != status.peek)
        status.set(line.idup);
    statusLabel.accessLive = message ? Live.polite : Live.off;

    if (dirty)
    {
        dirty = false;
        stamp.set(stamp.peek + 1);
    }
}

/// Give the focused page view the keyboard when it asks, as HexGrid.applyQueued
/// does for hex views.
void shell_page_focus()
{
    View* v = &focusedView();
    Node* n = v in pageFocus;
    if (n is null || v.hex.takeFocus == false || host.tree.root.holdsKeys(host.focused))
        return;
    v.hex.takeFocus = false;
    host.setFocus(*n);
}

/// Apply the theme, text size and ligatures in use.
void shell_theme()
{
    themeFor = theme_stamp();
    sizeFor = host_size();
    ligaturesFor = prefs.ligatures;
    textSize.set(sizeFor);
    host.setTheme(new Theme(theme_text(sizeFor, ligaturesFor), "vddhx"));
}

/// Breadcrumb trail shown above `v`, null without a strip.
package string shell_crumbs(View* v)
{
    if (Crumbs* c = v in crumbs)
        return c.text;
    return null;
}

/// Dock pane ID of `v`, given out on first use.
package string shell_id(View* v)
{
    if (string* id = v in ids)
        return *id;
    string id = format("view%u", ++lastId);
    ids[v] = id;
    views[id] = v;
    return id;
}

/// Content of a new dock pane for `v`: breadcrumbs over its hex panel, or the
/// settings page.
Node shell_content(View* v)
{
    final switch (v.kind)
    {
    case ViewKind.hex:
        break;
    case ViewKind.settings:
        return settings_page(stamp, textSize);
    case ViewKind.hashes:
        Node focus;
        Node page = hashes_page(v, stamp, textSize.peek, focus);
        pages[v] = page;
        pageFocus[v] = focus;
        return page;
    case ViewKind.inspector:
        Node focus;
        Node page = inspector_page(v, stamp, textSize.peek, focus);
        pages[v] = page;
        pageFocus[v] = focus;
        return page;
    case ViewKind.fields:
        Node focus;
        Node page = fieldtree_page(v, stamp, focus);
        pages[v] = page;
        pageFocus[v] = focus;
        return page;
    case ViewKind.script:
        Node focus;
        Node page = script_page(v, stamp, focus);
        pages[v] = page;
        pageFocus[v] = focus;
        return page;
    }
    HexGrid g;
    Scope s = effectScope(() { g = hexGrid(&v.hex, stamp); });
    g.owner = s;
    g.keyFirst = (ref const KeyEvent e) => route_key(e);
    g.textFirst = (string t) => route_text(t);
    g.byteTip = (long at) {
        if (prefs.fieldTips == false)
            return null;
        return fieldTip(v.doc, at);
    };
    grids[v] = g;
    // Shown even unparsed so the grid does not shift.
    Crumbs c = new Crumbs;
    c.onPick = (size_t part, Rect at) => shell_crumb_menu(v, c, part, at);
    crumbs[v] = c;
    return column()(c, expanded(g));
}

/// Most spans the breadcrumb menu lists ahead of the current one, few enough
/// that it shows without scrolling.
enum size_t CRUMB_BEFORE = 12;
/// Ditto, past it.
enum size_t CRUMB_AFTER = 200;

/// Open the menu of spans next to the one breadcrumb `part` of `v` names,
/// under its window rectangle `at` on `c`, or close it if open there.
void shell_crumb_menu(View* v, Crumbs c, size_t part, Rect at)
{
    if (crumbMenu !is null && crumbMenu.isOpen && crumbOpenOn is c && crumbOpenPart == part)
    {
        crumbMenu.close();
        return;
    }
    size_t first = crumbFirst(v);
    int[16] buf = void;
    int[] levels = crumbLevels(v, buf);
    if (ui_locked(v) || part < first || part - first >= levels.length)
        return;

    size_t self;
    bool before, after;
    StructureSpan[] list = structure_siblings(v.doc.structure, cast(long) v.hex.cursor,
        levels[part - first], CRUMB_BEFORE, CRUMB_AFTER, self, before, after);
    if (list.length == 0)
        return;

    Node[] items;
    if (before)
        items ~= menuItem(command("…", () { ui_side_show(ViewKind.fields); }));
    foreach (size_t i, ref const StructureSpan s; list)
        items ~= menuItem(command(s.name.length ? s.name.replace("&", "&&") : "(unnamed)",
            crumbJump(v, s.at), checked: i == self ? delegate bool() => true : null,
            keysLabel: format("%s", Offset(s.at, v.hex.offsetBase))));
    if (after)
        items ~= menuItem(command("…", () { ui_side_show(ViewKind.fields); }));

    // NOTE: A fresh menu, Menu.setItems keeps the old list's height.
    if (crumbMenu !is null)
        crumbMenu.close();
    crumbMenu = popupMenu(items);
    crumbMenu.openAt(c.tree, at, Side.below);
    crumbMenu.popup.source = c; // a press on another crumb reopens there
    crumbOpenOn = c;
    crumbOpenPart = part;
}

/// Action moving the caret of `v` to `pos`. Its own frame so each menu item
/// keeps its offset.
void delegate() crumbJump(View* v, long pos)
{
    return () {
        hex_set_caret(v.hex, cast(size_t) pos);
        v.hex.takeFocus = true;
    };
}

/// Stack holding the most views of `p`, or null. A view the model moved in
/// from another pane still sits in its old stack until shell_sync.
DockNode shell_stack(Pane* p)
{
    DockNode best;
    size_t most;
    size_t[DockNode] count;
    foreach (View* v; p.views)
    {
        string* id = v in ids;
        DockNode st = id ? dock.space.find(*id) : null;
        if (st is null)
            continue;
        size_t n = ++count.require(st, 0);
        if (n > most)
        {
            most = n;
            best = st;
        }
    }
    return best;
}

/// Move the dock to the model: views added, moved, reordered or closed, front
/// tabs, focus, then the panes in dock reading order.
void shell_sync()
{
    syncing = true;
    scope (exit)
        syncing = false;
    bool[string] live;
    string[DockNode] shown;
    bool moved;
    foreach (Pane* p; panes)
    {
        foreach (size_t i, View* v; p.views)
        {
            string id = shell_id(v);
            live[id] = true;
            DockNode st = shell_stack(p);
            DockNode at = dock.space.find(id);
            if (at is null)
            {
                Node content = shell_content(v);
                if (st !is null)
                    dock.addPane(id, content, ui_view_title(v), st, Zone.center);
                else if (p.splitFrom !is null && shell_stack(p.splitFrom) !is null)
                    dock.addPane(id, content, ui_view_title(v), shell_stack(p.splitFrom),
                        p.splitDown ? Zone.bottom : Zone.right);
                else
                    dock.addPane(id, content, ui_view_title(v));
                st = dock.space.find(id);
            }
            if (st.panes.length <= i || st.panes[i] != id)
            {
                dock.space.move(id, st, i);
                moved = true;
            }
        }
        p.splitFrom = null;

        // A pane that isn't a view (Elite) stays in front until the model's
        // front view changes.
        DockNode st = shell_stack(p);
        string want = shell_id(p.views[p.current]);
        size_t front = countUntil(st.panes, want);
        if (st.active != front && (shell_view(st, st.active) !is null || fronts.get(st, null) != want))
        {
            st.active = front;
            moved = true;
        }
        shown[st] = want;
    }
    fronts = shown;

    foreach (string id; dock.space.paneIds())
    {
        View** pv = id in views;
        if (pv is null || id in live)
            continue; // not a view, or still open
        dock.removePane(id);
        shell_forget(*pv);
    }

    if (moved)
    {
        dock.sync();
        dock.markNeedsLayout();
    }
    // Focus on a pane that isn't a view stays until the model's focus moves,
    // all of it waits while a popup holds the keys (unsaved changes question).
    string want = shell_id(&focusedView());
    bool other = (dock.current.peek in views) is null;
    if (host.tree.root.holdsKeys(host.focused) == false)
    {
        if ((want != wanted || other == false) &&
            (dock.current.peek != want || dock.focusedStack() !is dock.space.find(want)))
            dock.select(want);
        wanted = want;
    }
    shell_order();
}

/// Dispose the content of closed view `v` and forget its pane id. Out of the
/// dock already.
void shell_forget(View* v)
{
    if (HexGrid* g = v in grids)
    {
        g.dispose();
        grids.remove(v);
    }
    crumbs.remove(v);
    if (Node* page = v in pages)
    {
        page.dispose();
        pages.remove(v);
    }
    pageFocus.remove(v);
    hashes_drop(v);
    inspector_drop(v);
    fieldtree_drop(v);
    script_drop(v);
    if (string* id = v in ids)
        views.remove(*id);
    ids.remove(v);
}

/// Dock layout as a project tree, holding only the views in `saved` under
/// their project ids. Null when none of them is docked.
package ProjectNode shell_layout(const(uint[View*]) saved)
{
    return shell_layout_node(dock.space.root, saved);
}

/// Ditto for `n`. Stacks left empty go, and a split left with one child gives
/// way to it.
ProjectNode shell_layout_node(DockNode n, const(uint[View*]) saved)
{
    ProjectNode node = new ProjectNode;
    if (n.kind == DockKind.tabs)
    {
        foreach (size_t i, string id; n.panes)
        {
            View** v = id in views;
            const(uint)* pid = v ? *v in saved : null;
            if (pid is null)
                continue;
            if (i == n.active)
                node.active = node.tabs.length;
            node.tabs ~= *pid;
        }
        return node.tabs.length ? node : null;
    }

    foreach (size_t i, DockNode c; n.children)
    {
        ProjectNode child = shell_layout_node(c, saved);
        if (child is null)
            continue;
        node.children ~= child;
        node.shares ~= n.shares[i];
    }
    if (node.children.length <= 1)
        return node.children.length ? node.children[0] : null;
    node.down = n.vertical;
    return node;
}

/// Dock tree for project `layout`, `byId` giving the views. Ids it lacks (files
/// that failed to open) get placeholder panes for DockView.restore to drop.
DockNode shell_dock_node(ProjectNode layout, View*[uint] byId)
{
    if (layout.split)
    {
        DockNode[] kids;
        foreach (ProjectNode c; layout.children)
            kids ~= shell_dock_node(c, byId);
        DockNode n = DockNode.split(layout.down, kids);
        n.shares = null;
        foreach (double share; layout.shares)
            n.shares ~= cast(float) share;
        return n;
    }
    string[] panes;
    foreach (uint id; layout.tabs)
    {
        View** v = id in byId;
        panes ~= v ? shell_id(*v) : format("missing%u", id);
    }
    DockNode n = DockNode.stack(panes);
    n.active = layout.active;
    return n;
}

/// Replace every view with `all`, placed by project `layout` (views it misses
/// join the first pane), then rebuild the panes from the dock. `byId` maps the
/// layout's ids, `focus` is the project's focused view id or 0.
/// NOTE: Drop the old documents first. Their views are forgotten here.
package void shell_restore(ProjectNode layout, View*[uint] byId, View*[] all, uint focus)
{
    elite_close(dock);
    View*[] old = views.values;

    DockSpace space = new DockSpace(layout ? shell_dock_node(layout, byId) : DockNode.stack());
    if (View** f = focus in byId)
        space.focus = shell_id(*f);
    syncing = true;
    dock.restore(space, (string id) {
        View** v = id in views;
        if (v is null)
            return PaneContent.init;
        return PaneContent(shell_content(*v), ui_view_title(*v));
    });
    syncing = false;
    foreach (View* v; old)
        shell_forget(v);

    panes = null;
    focused = null;
    shell_adopt();

    // Unplaced views, then a scratch tab if nothing opened.
    foreach (View* v; all)
    {
        if (ui_view_pane(v) !is null)
            continue;
        if (panes.length == 0)
            panes ~= newPane();
        panes[0].views ~= v;
    }
    if (panes.length == 0)
        ui_new_tab();

    focused = panes[0];
    if (View** f = focus in byId)
        if (Pane* p = ui_view_pane(*f))
        {
            focused = p;
            p.current = countUntil(p.views, *f);
        }
    focusedView.hex.takeFocus = true;
    shell_sync();
    shell_dirty();
}

/// Put the model's panes in dock reading order, for Ctrl+1..9 and pane cycling.
void shell_order()
{
    Pane*[] order;
    foreach (DockNode st; dock.space.stacks())
    {
        if (View* v = shell_view(st))
            if (Pane* p = ui_view_pane(v))
                order ~= p;
    }
    if (order.length == panes.length)
        panes = order;
}

/// Move the model to the dock after the user dropped a tab: each stack is a
/// pane, kept where it holds views of an old one.
void shell_adopt()
{
    Pane*[View*] was;
    foreach (Pane* p; panes)
        foreach (View* v; p.views)
            was[v] = p;

    bool[Pane*] taken;
    Pane*[] next;
    foreach (DockNode st; dock.space.stacks())
    {
        View*[] vs;
        foreach (string id; st.panes)
            if (View** v = id in views)
                vs ~= *v;
        if (vs.length == 0)
            continue;
        Pane* p;
        foreach (View* v; vs)
        {
            Pane** q = v in was;
            if (q !is null && (*q in taken) is null)
            {
                p = *q;
                break;
            }
        }
        if (p is null)
            p = newPane();
        taken[p] = true;
        View* old = p.views.length ? p.views[p.current] : null;
        View* front = shell_view(st, st.active);
        p.views = vs;
        ptrdiff_t i = countUntil(vs, front ? front : old);
        p.current = max(i, 0);
        next ~= p;
    }
    panes = next;
    shell_current(dock.current.peek);
    shell_dirty();
}

/// Focus the model on dock pane `id`, which the user picked.
void shell_current(string id)
{
    if (syncing)
        return; // the dock follows the model there
    View** v = id in views;
    if (v is null)
        return;
    Pane* p = ui_view_pane(*v);
    if (p is null)
        return;
    size_t i = countUntil(p.views, *v);
    if (p is focused && p.current == i)
        return;
    focused = p;
    p.current = i;
    shell_dirty();
}

/// Close dock pane `id`, asking about unsaved changes first.
package void shell_close(string id)
{
    if (id == ELITE_PANE)
        elite_close(dock);
    View** v = id in views;
    if (v is null)
        return;
    Pane* p = ui_view_pane(*v);
    if (p !is null)
        ui_close_tab_in(p, countUntil(p.views, *v));
    shell_dirty();
}

/// Focus the model on the front view of stack `st`. False if it has no view.
bool shell_focus_stack(DockNode st)
{
    View* v = st is null ? null : shell_view(st);
    if (v is null)
        return false;
    shell_current(ids[v]);
    return true;
}

/// View at `index` of stack `st`, or null for a pane that isn't one.
View* shell_view(DockNode st, size_t index)
{
    if (index >= st.panes.length)
        return null;
    View** v = st.panes[index] in views;
    return v ? *v : null;
}

/// Front view of stack `st`, else its first, or null if it holds none.
View* shell_view(DockNode st)
{
    if (View* v = shell_view(st, st.active))
        return v;
    foreach (size_t i; 0 .. st.panes.length)
        if (View* v = shell_view(st, i))
            return v;
    return null;
}

/// Stacks holding views, in dock reading order.
DockNode[] shell_view_stacks()
{
    DockNode[] all;
    foreach (DockNode st; dock.space.stacks())
        if (shell_view(st) !is null)
            all ~= st;
    return all;
}

/// New scratch tab in stack `st`.
void shell_new_tab(DockNode st)
{
    if (shell_focus_stack(st))
        ui_new_tab();
    shell_dirty();
}

/// Open dropped `paths` in the stack under `at`, or the focused one.
void shell_drop(string[] paths, Point at)
{
    dock.fileLeave();
    cast(void) shell_focus_stack(dock.stackAt(at));
    foreach (string path; paths)
        cast(void) ui_open(path, true);
    shell_dirty();
}

/// Tab marks of dock pane `id` as of the last frame.
package TabInfo shell_tab_info(string id)
{
    marksRead.get;
    return marks.get(id, TabInfo.init);
}

/// Work out every tab's marks, bumping marksRead when one changed.
void shell_marks()
{
    TabInfo[string] next;
    bool changed;
    foreach (string id; dock.space.paneIds())
    {
        TabInfo t = shell_marks_of(id);
        TabInfo* old = id in marks;
        changed |= old is null || *old != t;
        next[id] = t;
    }
    if (changed == false && next.length == marks.length)
        return;
    marks = next;
    marksRead.set(marksRead.peek + 1);
}

/// Tab marks of dock pane `id` from the model: unsaved dot, view count, lock,
/// job progress, path tooltip.
TabInfo shell_marks_of(string id)
{
    TabInfo t;
    if (id == ELITE_PANE)
        t.title = ELITE_TITLE;
    View** pv = id in views;
    if (pv is null)
        return t;
    View* v = *pv;
    Document* d = v.doc;
    t.title = ui_view_title(v);
    t.tooltip = v.kind == ViewKind.settings ? null : d.path.length ? d.path : "not saved yet";
    if (v.kind == ViewKind.script)
        t.tooltip = format("%s on %s", ui_script_path(v) ? ui_script_path(v) : "Unsaved script", d.title);
    // On a hashes tab only once it is the last place the edits live.
    size_t n = ui_hex_count(d);
    t.modified = d.editor && d.editor.edited() && (v.kind == ViewKind.hex || n == 0);
    if (v.kind == ViewKind.script)
        t.modified = ui_script_unsaved(v);
    if (v.kind != ViewKind.hex)
        n = 0;
    t.badge = n > 1 ? format("x%u", n) : null;
    t.locked = d.restricted && v.kind == ViewKind.hex; // nothing to unlock
    int progress = ui_job_progress(v);
    if (progress >= 0)
        t.progress = TabProgress.done(progress / 100.0f);
    return t;
}

/// Pane number for Ctrl+1..9 at the end of the tab bar of `st`, only with
/// several panes. Follows `stamp`.
string shell_badge(DockNode st)
{
    stamp.get;
    DockNode[] all = shell_view_stacks();
    ptrdiff_t i = countUntil(all, st);
    if (all.length <= 1 || i < 0)
        return null;
    return ui_ordinal(i + 1);
}

/// Tab menu of dock pane `id`.
Menu shell_tab_menu(string id)
{
    if ((id in views) is null)
        return popupMenu(menuItem("Close", () { shell_close(id); }));
    void delegate() on(void function() fn)
    {
        return () {
            shell_current(id);
            fn();
            shell_dirty();
        };
    }
    return popupMenu(
        menuItem("Close", () { shell_close(id); }, bind_keys(CMD_CLOSE_TAB)),
        menuItem("Close Others", on(&ui_close_other_tabs), bind_keys(CMD_CLOSE_OTHERS)),
        menuSeparator(),
        menuItem("Split Right", on(&ui_split), bind_keys(CMD_SPLIT)),
        menuItem("Split Down", on(&ui_split_down), bind_keys(CMD_SPLIT_DOWN)),
        menuItem("Move", () { cast(void) dock.startMove(id); }, bind_keys(CMD_TAB_MOVE)),
        menuSeparator(),
        menuItem("Copy Path", () {
            if (View** v = id in views)
                if ((*v).doc.path.length && host_copy((*v).doc.path))
                    ui_status("copied %s", (*v).doc.path);
            shell_dirty();
        }),
    );
}

/// Key press through the bindings, then Esc and the digit chords. True if it
/// ran something.
package bool route_key(ref const KeyEvent e)
{
    // Modifiers alone keep the status message (Ctrl of Ctrl+F acts on it).
    if (e.key >= MODIFIER_FIRST && e.key <= MODIFIER_LAST)
        return false;
    shell_dirty();
    ui_status_dismiss();
    swallowText = false;

    ubyte mods = chord_mods(e.mods);
    int id = bind_find(bind_chord(e.key, mods));
    bool plain = (mods & (MOD_CTRL | MOD_ALT)) == 0;
    if (id >= 0 && (ui_omni_active() == false || bind_global(id)))
    {
        ui_run(id);
        swallowText = plain && typing(e.key);
        return true;
    }
    if (e.key == Key.escape && ui_job_cancel())
        return true;
    // Alt+1..9: tab in the focused pane, Ctrl+1..9: pane.
    if (e.key >= '1' && e.key <= '9')
    {
        if (mods == MOD_ALT)
        {
            ui_select_tab(e.key - '1');
            return true;
        }
        if (mods == MOD_CTRL)
        {
            ui_focus_pane(e.key - '1');
            return true;
        }
    }
    return false;
}

/// Typed text: drops the text of a key a binding took, runs typed-character
/// bindings (brackets, braces). True if it took `s`.
bool route_text(string s)
{
    if (swallowText)
    {
        swallowText = false;
        return true;
    }
    import std.utf : decode, UTFException;

    size_t i;
    dchar ch;
    try
        ch = decode(s, i);
    catch (UTFException)
        return false;
    if (i != s.length)
        return false;
    int id = bind_find(Chord(ch, 0, true));
    if (id < 0)
        return false;
    shell_run(id);
    return true;
}

/// Whether key `k` types a character: arrows, Enter and the like don't, so
/// text arriving after them isn't theirs.
bool typing(uint k)
{
    return k >= ' ' && k != Key.delete_ && (k & SCANCODE_MASK) == 0;
}

/// Bit set in SDL3 key codes of keys without a character.
package enum uint SCANCODE_MASK = 0x4000_0000;

/// MOD_* bits of dentrite's Mod flags `m`.
package ubyte chord_mods(ubyte m)
{
    ubyte mods;
    if (m & Mod.ctrl)  mods |= MOD_CTRL;
    if (m & Mod.alt)   mods |= MOD_ALT;
    if (m & Mod.shift) mods |= MOD_SHIFT;
    return mods;
}

/// SDL3 key codes of the modifier keys, left Ctrl to right GUI.
package enum uint MODIFIER_FIRST = 0x4000_00e0;
/// Ditto.
package enum uint MODIFIER_LAST = 0x4000_00e7;

// Headless: typing edits the scratch tab, bound keys move and select, Ctrl+Z
// and the status bar, then splits, pane focus, new tabs, closing, and a tab
// dropped beside its stack.
unittest
{
    import std.algorithm.searching : canFind;
    import dentrite.backend.software : SoftwareRenderer;
    import dentrite.headless : HeadlessPlatform;
    import dentrite.host : LibraryStyles;
    import dentrite.platform : Event, EventKind, Metrics, WindowOptions;
    import dentrite.text : FontFile;
    import dentrite.widgets.button : Button;
    import dentrite.access : AccessInfo, Role;
    import dentrite.node : PointerKind;
    import std.exception : collectException;
    import std.file : remove, tempDir, write;
    import std.path : buildPath;
    import omnibar : OmniItem, OmniMode, omni_mode, omni_shown;

    static immutable ubyte[] font = cast(immutable(ubyte)[]) import("DejaVuSansMono.ttf");
    WindowOptions o;
    o.fontFiles = FontFile(data: font);
    o.checkTheme = (Theme t) { t.check!(LibraryStyles, HexStyle, CrumbStyle)(); };
    HeadlessPlatform plat = new HeadlessPlatform(800, 480);
    Host h = new Host(plat, new SoftwareRenderer, o);
    void resize(int w, int ht)
    {
        plat.size = Metrics(w, ht, 1);
        Event e = Event(EventKind.resized);
        h.handle(e);
        h.frame();
    }
    scope (exit)
        h.close();
    host_init(h);
    ui_init();
    scope Scope root = effectScope(() { h.setRoot(shell_build(h)); });
    h.setFocus(shell_grid());
    h.frame();

    // Fonts open by path, an unknown name is refused and the font in use stays.
    string fontPath = buildPath(tempDir, "vddhx-shell-font.ttf");
    write(fontPath, font);
    // NOTE: Windows refuses while dentrite keeps the font mapped, until exit.
    scope (exit)
        collectException(remove(fontPath));
    assert(host_set_font(true, fontPath) && host_font_spec(true) == fontPath);
    assert(host_set_font(true, "no such font family") == false);
    assert(host_font_spec(true) == fontPath);
    assert(host_set_font(true, ""));
    assert(host_font_spec(true) is null);
    host_set_builtin(true);
    assert(host_set_font(true, fontPath) && host_font_spec(true) is null, "--builtin-font ignores it");
    host_set_builtin(false);

    h.injectText("4142");
    h.frame();
    assert(focusedDoc.editor.size() == 2);
    assert(h.title.canFind("untitled"));

    h.injectKey(Key.home);
    h.frame();
    assert(focusedView.hex.cursor == 0);
    assert(status.peek == "00000000  OVR  LE", status.peek);

    // Breadcrumbs follow the caret, the preference hides them.
    Crumbs c = crumbs[&focusedView()];
    assert(c.text == "printable" && c.size.h > 0, c.text);
    prefs.crumbs = false;
    h.frame();
    assert(c.size.h == 0);
    prefs.crumbs = true;
    h.frame();
    assert(c.size.h > 0);

    h.injectKey(Key.right, Mod.shift);
    h.frame();
    assert(focusedView.hex.cursor == 1 && focusedView.hex.anchor == 0);

    h.injectKey('b', Mod.ctrl);
    h.frame();
    assert(focusedDoc.marks.length == 1);

    h.injectKey('z', Mod.ctrl);
    h.frame();
    assert(focusedDoc.editor.size() == 0);

    // Tab marks follow the model, whatever changed it.
    string was = focusedDoc.path;
    focusedDoc.path = "/nowhere/marks.bin";
    h.requestFrame();
    h.frame();
    assert(h.find(Role.tab, focusedDoc.title).info.description == "/nowhere/marks.bin");
    focusedDoc.path = was;

    // Menu check marks follow the model, whatever changed it.
    uint readOnly = 1u << toggleIds.countUntil(CMD_READONLY);
    assert((toggles.peek & readOnly) == 0);
    focusedDoc.restricted = true;
    h.frame();
    assert(toggles.peek & readOnly);
    focusedDoc.restricted = false;
    h.frame();
    assert((toggles.peek & readOnly) == 0);

    // Menu shortcuts follow rebinding, prompts show their value instead.
    string keysOf(int id)
    {
        foreach (ref BarItem b; menuRows)
            if (b.id == id)
                return b.item.command.keysLabel;
        assert(false);
    }
    assert(keysOf(CMD_SAVE) == "Ctrl+S", keysOf(CMD_SAVE));
    assert(bind_key("ctrl+s", "refresh"));
    h.frame();
    assert(keysOf(CMD_SAVE) == "");
    bind_defaults();
    h.frame();
    assert(keysOf(CMD_SAVE) == "Ctrl+S");
    assert(keysOf(CMD_ADDRESS) == "hex");
    ui_address_set(HexBase.oct);
    h.frame();
    assert(keysOf(CMD_ADDRESS) == "oct");
    ui_address_set(HexBase.hex);
    assert(ui_columns_set(8));
    h.frame();
    assert(keysOf(CMD_COLUMNS) == "8");
    assert(ui_columns_set(0));
    h.frame();
    assert(keysOf(CMD_COLUMNS) == "auto");
    assert(keysOf(CMD_CHARSET) == focusedDoc.charset.id);

    // A click dismisses the status message. Screen readers announce messages,
    // not the caret line.
    ui_status("hello");
    h.frame();
    assert(status.peek == "hello");
    assert(statusLabel.accessLive == Live.polite);
    h.inject(PointerKind.down, Point(400, 240));
    h.inject(PointerKind.up, Point(400, 240));
    h.frame();
    assert(status.peek != "hello", status.peek);
    assert(statusLabel.accessLive == Live.off);

    // Split right: a second stack, focused, on the same document.
    h.injectKey('\\', Mod.ctrl);
    h.frame();
    assert(dock.space.stacks().length == 2 && ui_pane_index(focused) == 1);
    assert(panes[0].views[0].doc is &focusedDoc());
    assert(dock.current.peek == shell_id(&focusedView()));

    // Ctrl+1 focuses the first pane, a new tab joins its stack.
    h.injectKey('1', Mod.ctrl);
    h.injectKey('t', Mod.ctrl);
    h.frame();
    assert(ui_pane_index(focused) == 0 && focusedPane.views.length == 2);
    assert(dock.space.find(shell_id(&focusedView())).panes.length == 2);

    // The dock's close button closes the view, the emptied pane goes.
    shell_close(shell_id(panes[1].views[0]));
    h.frame();
    assert(dock.space.stacks().length == 1 && panes.length == 1);

    // A tab dropped beside its stack becomes a pane of its own.
    dock.space.dock(shell_id(&focusedView()), dock.space.stacks()[0], Zone.bottom);
    shell_adopt();
    h.frame();
    assert(panes.length == 2 && dock.space.stacks().length == 2);
    assert(panes[0].views.length == 1 && panes[1].views.length == 1);

    // Omnibar: Ctrl+G opens it on ':', typing an offset (decimal, as in ddhx) and Enter goes there.
    h.injectText("000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f");
    h.frame();
    assert(focusedDoc.editor.size() == 32);
    h.injectKey('g', Mod.ctrl);
    h.frame();
    assert(omni_shown(omni) && omni_mode(omni) == OmniMode.address);
    h.injectText("12");
    h.frame();
    h.injectKey(Key.enter);
    h.frame();
    assert(omni_shown(omni) == false && focusedView.hex.cursor == 12);

    // Esc closes it without acting, '>' runs a command by name.
    h.injectKey('e', Mod.ctrl);
    h.frame();
    assert(omni_shown(omni) && omni_mode(omni) == OmniMode.switcher);
    h.injectKey(Key.escape);
    h.frame();
    assert(omni_shown(omni) == false);
    size_t paneCount = panes.length;
    h.injectKey('p', Mod.ctrl | Mod.shift);
    h.frame();
    assert(omni_mode(omni) == OmniMode.command);
    h.injectText("split pane down");
    h.frame();
    h.injectKey(Key.enter);
    h.frame();
    assert(omni_shown(omni) == false && panes.length == paneCount + 1);

    // Open Disk: a typed path gets a row, Enter opens it in a new tab and the
    // grid takes the keys.
    string path = buildPath(tempDir, "vddhx-shell-device.bin");
    write(path, "\x01\x02");
    scope (exit)
        remove(path);
    ui_run(CMD_OPEN_DEVICE);
    h.frame();
    assert(omni_shown(omni));
    h.injectText(path);
    h.frame();
    h.injectKey(Key.enter);
    h.frame();
    h.frame();
    assert(omni_shown(omni) == false && focusedDoc.path == path, focusedDoc.path);
    assert(h.focused is shell_grid());

    // Opened files go first in File > Open Recent, the switcher lists them once
    // closed, and turning recent files off hides them without forgetting.
    bool recentRow()
    {
        foreach (ref const OmniItem it; ui_omni_items())
            if (it.id >= OMNI_RECENT && it.keywords == path)
                return true;
        return false;
    }
    string firstRecent()
    {
        return (cast(MenuItem) recentMenu.list.children[0]).text;
    }
    h.frame();
    assert(recent_files()[0] == path && firstRecent().canFind("vddhx-shell-device.bin"), firstRecent());
    assert((cast(MenuItem) recentMenu.list.children[0]).tooltip == path);
    h.injectKey('e', Mod.ctrl);
    h.frame();
    assert(recentRow() == false);
    h.injectKey(Key.escape);
    h.injectKey('w', Mod.ctrl);
    h.frame();
    h.injectKey('e', Mod.ctrl);
    h.frame();
    assert(recentRow());
    prefs.recent = false;
    h.frame();
    assert(recentRow() == false && firstRecent() == "Turned off in Settings");
    assert(recent_count() > 0);
    prefs.recent = true;
    h.frame();
    assert(recentRow() && firstRecent().canFind("vddhx-shell-device.bin"));
    h.injectText("vddhx-shell-device");
    h.frame();
    h.injectKey(Key.enter);
    h.frame();
    assert(omni_shown(omni) == false && focusedDoc.path == path, focusedDoc.path);

    // About from the omnibar stays open, focuses Close, holds typed text,
    // Enter closes and focus returns.
    Node before = h.focused;
    size_t bytes = focusedDoc.editor.size();
    h.injectKey('p', Mod.ctrl | Mod.shift);
    h.frame();
    h.injectText("about vddhx");
    h.frame();
    h.injectKey(Key.enter);
    h.frame();
    h.frame();
    assert(cast(Button) h.focused !is null);
    h.injectText("41");
    h.frame();
    assert(focusedDoc.editor.size() == bytes);
    h.injectKey(Key.enter);
    h.frame();
    assert(h.focused is before);

    // Elite floats beside the panes, survives syncs, keeps its tab in front,
    // and closes from its tab. The model and pane numbers don't see it.
    paneCount = panes.length;
    shell_elite();
    h.frame();
    h.frame();
    DockNode es = dock.space.find(ELITE_PANE);
    assert(es !is null && dock.space.windowOf(es) == 0);
    assert(dock.current.peek == ELITE_PANE && panes.length == paneCount);
    assert(shell_badge(es) is null && shell_view_stacks().length == paneCount);
    h.injectKey('t', Mod.ctrl);
    h.frame();
    assert(dock.current.peek == shell_id(&focusedView()) && dock.space.find(ELITE_PANE) !is null);

    // Docked into a view stack, it can stay in front there.
    DockNode vs = dock.space.find(shell_id(&focusedView()));
    View* fv = &focusedView();
    dock.space.dock(ELITE_PANE, vs, Zone.center);
    shell_adopt();
    h.frame();
    dock.select(ELITE_PANE);
    h.frame();
    h.frame();
    vs = dock.space.find(ELITE_PANE);
    assert(vs.panes[vs.active] == ELITE_PANE && &focusedView() is fv);
    assert(panes.length == paneCount);
    shell_close(ELITE_PANE);
    h.frame();
    assert(dock.space.find(ELITE_PANE) is null && panes.length == paneCount);

    // Settings: pages switch, a check box writes prefs, a field commits on
    // Enter and refuses bad input, Add captures the next key.
    resize(800, 900);
    ui_run(CMD_SETTINGS);
    h.frame();
    h.frame();
    assert(focusedView.kind == ViewKind.settings);
    h.click(Role.listBoxOption, "Appearance");
    bool crumbsWas = prefs.crumbs;
    // Below the fold at this size: Tab there, which scrolls it in.
    h.click(Role.textInput, "Text size");
    foreach (int i; 0 .. 20)
    {
        AccessInfo a;
        h.focused.describe(a);
        if (a.label == "Breadcrumbs")
            break;
        h.injectKey(Key.tab);
        h.frame();
    }
    h.injectKey(Key.space);
    h.frame();
    assert(prefs.crumbs != crumbsWas);
    h.injectKey(Key.space);
    h.frame();
    assert(prefs.crumbs == crumbsWas);

    h.click(Role.listBoxOption, "Defaults");
    int columnsWas = prefs.columns;
    h.click(Role.textInput, "Columns");
    h.injectKey('a', Mod.ctrl);
    h.injectText("24");
    h.frame();
    assert(prefs.columns == columnsWas, "commits on Enter only");
    h.injectKey(Key.enter);
    h.frame();
    assert(prefs.columns == 24);
    h.injectKey('a', Mod.ctrl);
    h.injectText("abc");
    h.injectKey(Key.enter);
    h.frame();
    h.frame();
    assert(prefs.columns == 24 && h.find(Role.textInput, "Columns").info.value == "24");
    prefs.columns = columnsWas;

    h.click(Role.listBoxOption, "Keys");
    int first = BINDABLE[0].id;
    h.click(Role.button, "Add");
    h.frame();
    assert(bind_capturing() == first && h.find(Role.button, "Cancel") !is null);
    h.injectKey('k', Mod.ctrl | Mod.alt);
    h.frame();
    assert(bind_capturing() < 0 && bind_find(bind_chord('k', MOD_CTRL | MOD_ALT)) == first);
    bind_reset(first);
    assert(bind_find(bind_chord('k', MOD_CTRL | MOD_ALT)) < 0);
    h.click(Role.listBoxOption, "Colors");
    h.click(Role.listBoxOption, "Defaults");
    h.injectKey('w', Mod.ctrl);
    h.frame();
    assert(focusedView.kind == ViewKind.hex);
    resize(800, 480);

    // Close Others asks about unsaved tabs, Esc stops, Don't Save goes on.
    h.injectKey('t', Mod.ctrl);
    h.frame();
    View* keep = &focusedView();
    h.injectKey('t', Mod.ctrl);
    h.frame();
    h.injectText("ab");
    h.frame();
    View* edited = &focusedView();
    ui_select_tab(focusedPane.views.countUntil(keep));
    ui_close_other_tabs();
    h.frame();
    assert(cast(Button) h.focused !is null);
    h.injectKey(Key.escape);
    h.frame();
    assert(ui_view_pane(edited) !is null && ui_view_pane(keep) !is null);
    ui_select_tab(focusedPane.views.countUntil(keep));
    ui_close_other_tabs();
    h.frame();
    h.injectKey(Key.tab); // Save, then Don't Save
    h.injectKey(Key.enter);
    h.frame();
    assert(focusedPane.views.length == 1 && &focusedView() is keep);
    assert(dock.space.find(shell_id(keep)).panes.length == 1);

    // Closing the last view of an edited document asks in the window: Esc
    // keeps it, Don't Save closes it.
    h.injectKey('t', Mod.ctrl);
    h.frame();
    h.injectText("ab");
    h.frame();
    View* ev = &focusedView();
    assert(ui_unsaved(ev.doc));
    shell_close(shell_id(ev));
    h.frame();
    assert(cast(Button) h.focused !is null);
    h.injectKey(Key.escape);
    h.frame();
    assert(ui_view_pane(ev) !is null);
    shell_close(shell_id(ev));
    h.frame();
    h.injectKey(Key.tab); // Save, then Don't Save
    h.injectKey(Key.enter);
    h.frame();
    assert(ui_view_pane(ev) is null);

    // Quitting asks about each unsaved document: Cancel stops, Don't Save on
    // every one quits.
    assert(ui_may_quit() == false);
    h.frame();
    h.injectKey(Key.escape);
    h.frame();
    assert(h.running);
    assert(ui_may_quit() == false);
    foreach (int i; 0 .. 10)
    {
        if (h.running == false)
            break;
        h.frame();
        h.injectKey(Key.tab);
        h.injectKey(Key.enter);
    }
    assert(h.running == false);
}
