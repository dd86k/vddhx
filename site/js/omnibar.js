// The page's omnibar: Ctrl+E jumps to a section, `>` runs a page command,
// `?` lists the keys. Shaped like vddhx's, but only drives this page.
"use strict";

const Omnibar = (() => {

const site = (fn) => (...a) => typeof Site !== "undefined" && Site[fn](...a);
const E = (s) => String(s).replace(/[&<>"]/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;" }[c]));

/// Whether every word of `q` is in `hay`.
const words = (q, hay) => q.toLowerCase().split(/\s+/).filter(Boolean).every((w) => hay.toLowerCase().includes(w));

/// Page commands: label, search tags, action.
const COMMANDS = [
    ["Theme: Dark", "color scheme night", () => Theme.set("dark")],
    ["Theme: Light", "color scheme day", () => Theme.set("light")],
    ["Theme: Auto", "color scheme system follow", () => Theme.set("auto")],
    ["Download vddhx", "get install release deb rpm appimage dmg windows", () => site("goto")("get")],
    ["Copy Build Command", "dub source compile", () => site("copyBuild")()],
    ["Open the Source on GitHub", "repository git code", () => window.open("https://github.com/dd86k/vddhx")],
    ["Open ddhx, the Terminal Version", "tui terminal", () => window.open("https://github.com/dd86k/ddhx")],
    ["Open the Changelog", "news release notes", () => window.open("https://github.com/dd86k/vddhx/blob/master/CHANGELOG.md")],
    ["Back to Top", "home start", () => site("goto")("top")],
];

const O = { el: null, input: null, list: null, open: false, rows: [], hi: 0 };

/// Build the box once.
function build() {
    const el = document.createElement("div");
    el.className = "omni";
    el.hidden = true;
    el.setAttribute("role", "dialog");
    el.setAttribute("aria-label", "Omnibar");
    el.innerHTML = '<div class="omni-in"><input type="text" spellcheck="false" autocomplete="off" ' +
        'aria-controls="omni-list" aria-autocomplete="list" placeholder="Go to a section, > for commands, ? for keys">' +
        '</div><ul class="omni-list" id="omni-list" role="listbox"></ul>';
    O.el = el;
    O.input = el.querySelector("input");
    O.list = el.querySelector("ul");
    O.input.addEventListener("input", () => { O.hi = 0; refresh(); });
    O.input.addEventListener("keydown", keydown);
    O.input.addEventListener("blur", () => setTimeout(() => { if (O.open && !O.el.contains(document.activeElement)) close(); }, 120));
    O.list.addEventListener("mousedown", (e) => {
        const li = e.target.closest("li[data-i]");
        if (!li) return;
        e.preventDefault();
        O.hi = +li.dataset.i;
        accept();
    });
    document.body.appendChild(el);
}

/// Open on `text`, a prefix or nothing.
function open(text = "") {
    if (!O.el) build();
    O.open = true;
    O.el.hidden = false;
    O.input.value = text;
    O.hi = 0;
    refresh();
    O.input.focus({ preventScroll: true });
}

function close() {
    if (!O.open) return;
    O.open = false;
    O.el.hidden = true;
}

/// Rows for the box's text.
function rowsFor(t) {
    if (t[0] === ">")
        return COMMANDS.filter(([l, tags]) => words(t.slice(1), l + " " + tags))
            .map(([l, , run]) => ({ label: E(l), run }));
    if (t[0] === "?")
        return [
            { label: "Omnibar: go to a section", key: "Ctrl+E", run: () => { O.input.value = ""; refresh(); return true; } },
            { label: "Omnibar: run a page command", key: ">", run: () => { O.input.value = ">"; refresh(); return true; } },
            { label: "This sheet", key: "?" },
            { label: "Walk the tour", key: "↑ ↓" },
        ];
    const out = [];
    for (const s of (typeof Site !== "undefined" ? Site.sections() : []))
        if (words(t, s.title + " " + s.id))
            out.push({ label: E(s.title), run: () => site("goto")(s.id) });
    return out.length ? out : [{ label: "no section named that, > runs commands", cls: "hint" }];
}

function refresh() {
    O.rows = rowsFor(O.input.value);
    O.hi = Math.max(0, Math.min(O.hi, O.rows.length - 1));
    paint();
}

/// Draw rows, the highlight kept in view.
function paint() {
    O.list.innerHTML = O.rows.map((r, i) => '<li id="omni-row-' + i + '" data-i="' + i + '" role="option" class="' +
        (i === O.hi ? "on " : "") + (r.cls || "") + '" aria-selected="' + (i === O.hi) + '"><span class="l">' + r.label +
        '</span><span class="d">' + (r.detail || "") + "</span>" + (r.key ? "<kbd>" + r.key + "</kbd>" : "") + "</li>").join("");
    const on = O.list.children[O.hi];
    O.input.setAttribute("aria-activedescendant", on ? on.id : "");
    if (on) on.scrollIntoView({ block: "nearest" });
}

/// Run the highlighted row, closing unless it asks to stay.
function accept() {
    const r = O.rows[O.hi];
    if (!r || !r.run) return;
    if (r.run() !== true) close();
}

function keydown(e) {
    const n = O.rows.length;
    switch (e.key) {
    case "Escape": close(); break;
    case "ArrowDown": O.hi = Math.min(n - 1, O.hi + 1); paint(); break;
    case "ArrowUp": O.hi = Math.max(0, O.hi - 1); paint(); break;
    case "Enter": accept(); break;
    default: return;
    }
    e.preventDefault();
}

/// Ctrl+E or Ctrl+K anywhere, Ctrl+Shift+P for commands, ? outside text boxes.
document.addEventListener("keydown", (e) => {
    if (O.open) return;
    const ctrl = e.ctrlKey || e.metaKey;
    const t = e.target;
    const typing = t && (t.tagName === "INPUT" || t.tagName === "TEXTAREA" || t.isContentEditable);
    const key = e.key.toLowerCase();
    let text = null;
    if (ctrl && !e.shiftKey && !e.altKey && (key === "e" || key === "k")) text = "";
    else if (ctrl && e.shiftKey && key === "p") text = ">";
    else if (!ctrl && !e.altKey && !typing && e.key === "?") text = "?";
    if (text === null) return;
    e.preventDefault();
    open(text);
});

return { open, close, isOpen: () => O.open };
})();
