/// Breadcrumbs: cutting a trail to fit. The strip is `ui.crumbs`.
/// Authors: dd86k <dd@dax.moe>
module crumbs;

import std.string : indexOf, lastIndexOf;

/// Component separator. Callers join with it, the strip splits on it.
enum string CRUMB_SEP = " / ";

/// Shown when components are dropped.
enum string CRUMB_CUT = "... ";

/// Offset into `trail` to draw from so it fits `width` after CRUMB_CUT,
/// dropping whole components from the root end. `cut` is set if any were.
/// A lone component is never dropped, the caller truncates it.
size_t crumb_from(string trail, float width, scope float delegate(string) measure, out bool cut)
{
    float cutW = measure(CRUMB_CUT);
    size_t from;
    while ((cut ? cutW : 0) + measure(trail[from .. $]) > width)
    {
        ptrdiff_t sep = trail[from .. $].indexOf(CRUMB_SEP);
        if (sep < 0)
            break;
        from += sep + CRUMB_SEP.length;
        cut = true;
    }
    return from;
}

/// Offset in `trail` where its innermost component starts.
size_t crumb_last(string trail)
{
    ptrdiff_t last = trail.lastIndexOf(CRUMB_SEP);
    return last < 0 ? 0 : last + CRUMB_SEP.length;
}

// One unit per byte: drops from the root end, keeps a lone component.
unittest
{
    float bytes(string s) { return s.length; }
    bool cut;
    assert(crumb_from("PNG / IHDR / width", 18, &bytes, cut) == 0 && cut == false);
    assert(crumb_from("PNG / IHDR / width", 17, &bytes, cut) == 6 && cut);
    assert(crumb_from("PNG / IHDR / width", 12, &bytes, cut) == 13 && cut);
    assert(crumb_from("signature", 8, &bytes, cut) == 0 && cut == false);
    assert(crumb_last("PNG / IHDR / width") == 13 && crumb_last("width") == 0);
}
