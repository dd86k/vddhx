/// Help > About dialog. Facts come from `about`.
module ui.about;

import std.algorithm.comparison : max;
import std.math : round;

import dentrite.containers : column, row, sized;
import dentrite.draw : DrawList;
import dentrite.host : Host;
import dentrite.node;
import dentrite.widgets.dialog : Dialog, dialog;
import dentrite.widgets.label : TextStyle, label;
import dentrite.widgets.link : link;

import about;
import logging : logging_folder;
import ui.shell : shell_elite;

/// Open dialog, null before the first one.
private __gshared Dialog box;

/// Open the About dialog over `window`, focus on Close so Enter dismisses it.
package void about_show(Host window)
{
    if (box !is null && box.isOpen)
        return;
    box = about_make(window);
    box.open(window);
    window.setFocus(box.button(0));
}

private:

/// Captions of the fact rows, to size their column.
immutable string[] CAPTIONS = ["Author", "Homepage", "License", "Compiler", "SDL", "Logs"];

/// Space between the caption and value columns.
enum float CAPTION_GAP = 16;

/// Dialog with the icon, version and facts. Built per open so the caption
/// column follows the text size.
Dialog about_make(Host window)
{
    TextStyle muted = window.tree.style!TextStyle("muted");
    float w = 0;
    foreach (string c; CAPTIONS)
        w = max(w, window.tree.text.measure(muted.font, muted.size, c));
    w = round(w + CAPTION_GAP);

    Node fact(string caption, Node value)
    {
        return row()(sized(w: w)(label(caption, "muted")), value);
    }

    return dialog(ABOUT_TITLE, buttons: ["Close"])(
        column(gap: 12)(
            row(gap: 14)(new Mark,
                column(gap: 4)(new Secret(label("vddhx " ~ VERSION, "strong"), () { about_elite(); }),
                    label(ABOUT_BLURB))),
            column(gap: 4)(
                fact("Author", label(AUTHOR)),
                fact("Homepage", link(HOMEPAGE, HOMEPAGE)),
                fact("License", label(LICENSE)),
                fact("Compiler", label(COMPILER)),
                fact("SDL", label(sdlVersion())),
                fact("Logs", logging_folder() !is null ?
                    link(about_logs(), fileUrl(logging_folder())) : label("not logging to a file")))));
}

/// Close the dialog for the Elite title screen.
void about_elite()
{
    box.close();
    shell_elite();
}

/// Hidden button around `child`, drawn as is: no hover, no Tab stop.
final class Secret : Node
{
    private void delegate() act; /// runs on a left click

    /// Around `child`, running `act` on a left click.
    this(Node child, void delegate() act)
    {
        this.act = act;
        interactive = true;
        add(child);
    }

    /// Size of the child.
    protected override Size performLayout(Constraints c)
    {
        return children[0].layout(c);
    }

    /// Left press runs the action.
    override bool onPointer(ref const PointerEvent e)
    {
        if (e.kind != PointerKind.down || e.button != 1)
            return false;
        act();
        return true;
    }
}

/// Application icon, from tools/mkicon.d's geometry in 64 units.
final class Mark : Node
{
    /// Square about three text lines tall.
    protected override Size performLayout(Constraints c)
    {
        TextStyle s = tree.style!TextStyle();
        float n = round(tree.text.lineHeight(s.font, s.size) * 2.6f);
        return c.constrain(Size(n, n));
    }

    /// Rounded plate with the 3 by 3 byte cells.
    override void paint(ref PaintContext ctx, Point origin)
    {
        DrawList* dl = ctx.list;
        float u = size.w / 64;
        dl.rect(Rect(origin.x + 2 * u, origin.y + 2 * u, 60 * u, 60 * u), MARK_PLATE, 13 * u);
        foreach (int r, const(Color[3]) line; MARK_CELLS)
            foreach (int c, Color cell; line)
                dl.rect(Rect(origin.x + (11 + c * 15) * u, origin.y + (11 + r * 15) * u, 12 * u, 12 * u),
                    cell, 2.5f * u);
    }
}
