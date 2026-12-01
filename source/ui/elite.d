/// Elite easter egg: the title screen in a floating dock pane. Model and
/// projection come from `elite`.
module ui.elite;

import core.time : MonoTime, msecs;
import std.algorithm.comparison : min;

import dentrite.containers : column, expanded, pad, row, spacer;
import dentrite.dock : DockSpace, DockView;
import dentrite.node;
import dentrite.widgets.label : label;

import elite;

/// Dock pane ID of the title screen.
package enum string ELITE_PANE = "elite";

/// Open the title screen floating in the middle of `dock`, or bring it forward.
package void elite_show(DockView dock)
{
    if (dock.space.find(ELITE_PANE) is null)
    {
        Node content = column()(
            expanded(new Ship),
            pad(y: 6)(row()(spacer(), label(ELITE_PROMPT), spacer())));
        dock.addPane(ELITE_PANE, content, ELITE_TITLE);
        Rect area = Rect(0, 0, dock.size.w, dock.size.h);
        Rect r = Rect((area.w - ELITE_WIDTH) / 2, (area.h - ELITE_HEIGHT) / 2, ELITE_WIDTH, ELITE_HEIGHT);
        dock.space.undock(ELITE_PANE, DockSpace.keepIn(r, area));
        dock.sync();
        dock.markNeedsLayout();
    }
    dock.select(ELITE_PANE);
}

/// Close the title screen in `dock`.
package void elite_close(DockView dock)
{
    if (dock.space.find(ELITE_PANE) !is null)
        dock.removePane(ELITE_PANE);
}

version (Screenshots)
    /// Pose of the ship in 1/60 s steps from the start, set by the screenshot
    /// driver so the shot doesn't depend on frame timing.
    package __gshared int eliteSteps;

private:

/// Ship panel: black space, the wireframe advanced by the frame clock, a
/// repaint every 16 ms while shown.
final class Ship : Node
{
    private float yaw = 0;   /// radians about Y
    private float pitch = 0; /// radians about X
    private MonoTime last;   /// frame time of the last paint, init before the first

    /// Fills its space.
    protected override Size performLayout(Constraints c)
    {
        return c.constrain(Size(c.maxW, c.maxH));
    }

    /// Advance, project and stroke the edges.
    override void paint(ref PaintContext ctx, Point origin)
    {
        MonoTime now = tree.services.now;
        version (Screenshots)
        {
            yaw = eliteSteps / 60.0f * ELITE_YAW_RATE;
            pitch = eliteSteps / 60.0f * ELITE_PITCH_RATE;
        }
        else
        {
            if (last != MonoTime.init)
            {
                float dt = min((now - last).total!"usecs" / 1_000_000.0f, ELITE_MAX_STEP);
                yaw += dt * ELITE_YAW_RATE;
                pitch += dt * ELITE_PITCH_RATE;
            }
            last = now;
        }

        Rect r = Rect(origin.x, origin.y, size.w, size.h);
        ctx.list.rect(r, ELITE_SPACE);
        float[2][ELITE_VERTS] pts = void;
        elite_project(yaw, pitch, r.x, r.y, r.w, r.h, pts);

        // One buffer for every edge, the draw list keeps the slices.
        Point[] line = new Point[ELITE_EDGES.length * 2];
        ctx.list.pushClip(r);
        foreach (size_t i, ubyte[2] e; ELITE_EDGES)
        {
            line[i * 2] = Point(pts[e[0]][0], pts[e[0]][1]);
            line[i * 2 + 1] = Point(pts[e[1]][0], pts[e[1]][1]);
            ctx.list.polyline(line[i * 2 .. i * 2 + 2], 1, ELITE_SHIP);
        }
        ctx.list.popClip();
        markNeedsPaintAt(now + 16.msecs);
    }
}
