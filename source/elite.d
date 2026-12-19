/// About dialog easter egg: Elite (1984) title screen with a tumbling
/// wireframe. Model and projection, the pane is `ui.elite`.
/// Authors: dd86k <dd@dax.moe>
module elite;

import std.algorithm.comparison : min;
import std.math : sin, cos;

import hexview : Color;

/// Window title.
immutable string ELITE_TITLE = "--- E L I T E ---";

/// The prompt the 1984 title screen asks under the ship.
immutable string ELITE_PROMPT = "Load New Commander (Y/N)?";

/// Window width.
enum int ELITE_WIDTH  = 420;
/// Window height.
enum int ELITE_HEIGHT = 360;

/// Yaw rate in rad/s. Unequal to the pitch rate so the attitude never repeats.
enum float ELITE_YAW_RATE   = 0.7f;
/// Pitch rate in rad/s.
enum float ELITE_PITCH_RATE = 0.23f;

/// Longest step in seconds, so stalls (window drag, modal dialog) don't jump.
enum float ELITE_MAX_STEP = 0.25f;

/// Wireframe color.
enum Color ELITE_SHIP  = Color(210, 225, 255, 255);
/// Ship panel color.
enum Color ELITE_SPACE = Color(0, 0, 0, 255);

/// Camera on +Z looking at the origin. Model radius is ~1.4.
private enum float CAMERA = 3.6f;

/// Model space: x right, y up, z forward.
private struct Vec3
{
    float x;
    float y;
    float z;
}

// Cobra Mk III in original game units (hull 256 wide, z from -40 to 90), from
// https://elite.bbcelite.com/cassette/main/variable/ship_cobra_mk_3.html
private immutable Vec3[28] modelVerts = [
    Vec3(  32,   0,  76), // 0  nose, right
    Vec3( -32,   0,  76), // 1  nose, left
    Vec3(   0,  26,  24), // 2  canopy peak
    Vec3(-120,  -3,  -8), // 3  left wing
    Vec3( 120,  -3,  -8), // 4  right wing
    Vec3( -88,  16, -40), // 5  rear, upper left
    Vec3(  88,  16, -40), // 6  rear, upper right
    Vec3( 128,  -8, -40), // 7  right wingtip, rear
    Vec3(-128,  -8, -40), // 8  left wingtip, rear
    Vec3(   0,  26, -40), // 9  rear, spine
    Vec3( -32, -24, -40), // 10 rear, lower left
    Vec3(  32, -24, -40), // 11 rear, lower right
    Vec3( -36,   8, -40), // 12 |
    Vec3(  -8,  12, -40), // 13 |
    Vec3(   8,  12, -40), // 14 |
    Vec3(  36,   8, -40), // 15 | the two panels across the back
    Vec3(  36, -12, -40), // 16 |
    Vec3(   8, -16, -40), // 17 |
    Vec3(  -8, -16, -40), // 18 |
    Vec3( -36, -12, -40), // 19 |
    Vec3(   0,   0,  76), // 20 laser mount, base
    Vec3(   0,   0,  90), // 21 laser mount, tip
    Vec3( -80,  -6, -40), // 22 |
    Vec3( -80,   6, -40), // 23 | left exhaust
    Vec3( -88,   0, -40), // 24 |
    Vec3(  80,   6, -40), // 25 |
    Vec3(  88,   0, -40), // 26 | right exhaust
    Vec3(  80,  -6, -40), // 27 |
];

// Vertex pairs, one line each for the ship.
private immutable ubyte[2][38] modelEdges = [
    [ 0,  1], [ 0,  4], [ 1,  3], [ 3,  8], [ 4,  7], // nose and wings
    [ 6,  7], [ 6,  9], [ 5,  9], [ 5,  8],           // upper rear
    [ 2,  5], [ 2,  6], [ 3,  5], [ 4,  6],           // canopy to the wings
    [ 1,  2], [ 0,  2], [ 2,  9],                     // canopy ridge
    [ 8, 10], [10, 11], [ 7, 11], [ 1, 10], [ 0, 11], // underside
    [ 1,  5], [ 0,  6],                               // upper hull
    [20, 21],                                         // laser mount
    [12, 13], [18, 19], [14, 15], [16, 17],           // |
    [15, 16], [14, 17], [13, 18], [12, 19],           // | back panels
    [22, 24], [23, 24], [22, 23],                     // left exhaust
    [25, 26], [26, 27], [25, 27],                     // right exhaust
];

// Scale, and z offset to center the hull (the original origin is 2/3 toward
// the nose, which would tumble about the tail).
private enum float MODEL_SCALE = 1.0f / 128;
private enum float MODEL_ZOFF  = 25.0f;

/// Number of model vertices.
enum size_t ELITE_VERTS = modelVerts.length;

/// Vertex pairs of the wireframe edges, indexes into the projected points.
alias ELITE_EDGES = modelEdges;

/// Project the ship at `yaw` then `pitch` into the panel at `x`, `y`, `w` by
/// `h`, screen y down. The wireframe stays inside the panel.
void elite_project(float yaw, float pitch, float x, float y, float w, float h,
    ref float[2][ELITE_VERTS] pts)
{
    // Yaw about Y, then pitch about X.
    const float cy = cos(yaw),   sy = sin(yaw);
    const float cp = cos(pitch), sp = sin(pitch);

    // Focal length from the panel's short side. Wingtips reach 1.03 units, so the
    // projection stays within 0.4 focal lengths of center: inside the panel.
    const float focal = min(w, h) * 1.5f;
    const float ox = x + w / 2.0f;
    const float oy = y + h / 2.0f;

    foreach (size_t i, Vec3 v; modelVerts)
    {
        float mx = v.x * MODEL_SCALE;
        float my = v.y * MODEL_SCALE;
        float mz = (v.z - MODEL_ZOFF) * MODEL_SCALE;

        float rx = mx * cy + mz * sy;
        float rz = mz * cy - mx * sy;
        float ry = my * cp - rz * sp;
        rz = rz * cp + my * sp;

        // Clamp instead of near-plane clipping, the model never reaches the camera.
        float d = CAMERA - rz;
        if (d < 0.1f)
            d = 0.1f;

        pts[i] = [ox + focal * rx / d, oy - focal * ry / d];
    }
}
