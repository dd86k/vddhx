// Page theme: dark, light, or auto (follows the system), read back as CSS
// custom properties so canvas drawing matches the stylesheet.
"use strict";

const Theme = (() => {
    const media = window.matchMedia("(prefers-color-scheme: light)");
    let mode = "auto", stamp = 0, cache = {};
    const listeners = [];

    /// Resolved theme of `m`: "dark" or "light".
    const resolve = (m) => (m === "auto" ? (media.matches ? "light" : "dark") : m);

    /// Apply mode `m` and remember it.
    function set(m, persist = true) {
        mode = m;
        document.documentElement.dataset.theme = resolve(m);
        if (persist) try { localStorage.setItem("vddhx-theme", m); } catch { /* private mode */ }
        cache = {};
        ++stamp;
        for (const fn of listeners) fn();
    }

    /// Value of custom property `name`.
    function css(name) {
        if (!(name in cache))
            cache[name] = getComputedStyle(document.documentElement).getPropertyValue(name).trim();
        return cache[name];
    }

    media.addEventListener("change", () => { if (mode === "auto") set("auto", false); });
    let saved = "auto";
    try { saved = localStorage.getItem("vddhx-theme") || "auto"; } catch { /* ditto */ }
    set(saved, false);

    return {
        set, css, resolve,
        role: (r) => css("--k-" + r),
        onChange: (fn) => listeners.push(fn),
        get mode() { return mode; },
        get stamp() { return stamp; },
    };
})();
