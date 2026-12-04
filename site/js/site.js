// Page chrome: status bar with the current section, page minimap, wordmark,
// tour, downloads.
"use strict";

const Site = (() => {

const $ = (s, r = document) => r.querySelector(s);
const $$ = (s, r = document) => Array.from(r.querySelectorAll(s));
const REPO = "dd86k/vddhx";

const P = { sections: [], msg: "" };

/// Sections, for the status bar, the minimap and the omnibar.
function measure() {
    P.sections = $$("main > section[id], .foot").map((s) => ({
        el: s, id: s.id || "", title: s.dataset.title || "Footer", role: s.dataset.role || "zero",
    }));
}

// ---------------------------------------------------------------- status bar

/// Section at the top of the viewport.
function where() {
    const y = window.scrollY + window.innerHeight * 0.3;
    let i = 0;
    for (let k = 0; k < P.sections.length; ++k) if (P.sections[k].el.offsetTop <= y) i = k;
    return P.sections[i];
}

/// Refresh status bar, nav highlight and page minimap.
function onScroll() {
    if (P.raf) return;
    P.raf = requestAnimationFrame(() => {
        P.raf = 0;
        if (!P.sections.length) return;
        const s = where();
        $(".sb-crumb").innerHTML = '<span>vddhx</span><span class="sep">/</span><span class="last">' +
            s.title.split(":")[0].toLowerCase() + "</span>";
        for (const a of $$(".topbar nav a")) a.classList.toggle("on", a.getAttribute("href") === "#" + s.id);
        paintMap();
    });
}

/// Status message, kept until the next key or click.
function say(msg) {
    $(".sb-msg").textContent = msg;
    P.msg = msg;
}
const unsay = () => { if (P.msg) say(""); };

/// Page minimap: a band per section in its role color, the viewport outlined.
function paintMap() {
    const cv = $(".pagemap canvas");
    if (!cv || !cv.clientHeight) return;
    const dpr = window.devicePixelRatio || 1;
    const w = Math.round(cv.clientWidth * dpr), h = Math.round(cv.clientHeight * dpr);
    if (cv.width !== w || cv.height !== h) { cv.width = w; cv.height = h; }
    const ctx = cv.getContext("2d");
    const H = document.documentElement.scrollHeight;
    ctx.clearRect(0, 0, w, h);
    for (const s of P.sections) {
        const y0 = s.el.offsetTop / H * h, y1 = (s.el.offsetTop + s.el.offsetHeight) / H * h;
        ctx.fillStyle = Theme.role(s.role);
        ctx.globalAlpha = 0.55;
        ctx.fillRect(dpr * 2, y0 + dpr, w - dpr * 4, Math.max(dpr, y1 - y0 - dpr * 2));
    }
    ctx.globalAlpha = 1;
    const v0 = window.scrollY / H * h, v1 = (window.scrollY + window.innerHeight) / H * h;
    ctx.fillStyle = Theme.css("--minimap-wash");
    ctx.fillRect(0, v0, w, v1 - v0);
    ctx.strokeStyle = Theme.css("--minimap-line");
    ctx.lineWidth = dpr;
    ctx.strokeRect(dpr / 2, v0 + dpr / 2, w - dpr, v1 - v0 - dpr);
}

/// Scroll the page so the pagemap point under `e` is centered.
function mapTo(e) {
    const r = $(".pagemap").getBoundingClientRect();
    const H = document.documentElement.scrollHeight;
    window.scrollTo({ top: (e.clientY - r.top) / r.height * H - window.innerHeight / 2, behavior: "instant" });
}

// ---------------------------------------------------------------- wordmark

/// "vddhx" on a 9-row grid, two-cell strokes, a letter every 8 columns.
const GLYPHS = {
    v: [".......", ".......", ".......", "##...##", "##...##", "##...##", ".##.##.", "..###..", "...#..."],
    d: [".....##", ".....##", ".....##", ".######", "##...##", "##...##", "##...##", "##...##", ".######"],
    h: ["##.....", "##.....", "##.....", "######.", "##...##", "##...##", "##...##", "##...##", "##...##"],
    x: [".......", ".......", ".......", "##...##", ".##.##.", "..###..", "..###..", ".##.##.", "##...##"],
};
const WM_COLS = 39, WM_ROWS = 9;

/// Build the wordmark from cells colored like bytes, filled in left to right.
function wordmark() {
    const grid = $(".wm-grid");
    if (!grid) return;
    const word = "vddhx";
    const palette = ["printable", "printable", "printable", "printable", "printable", "printable",
        "printable", "unmapped", "whitespace", "control", "magic"];
    let seed = 0x5eed;
    const rnd = () => ((seed = (seed * 1103515245 + 12345) & 0x7fffffff) / 0x7fffffff);
    const pick = () => "var(--k-" + palette[Math.floor(rnd() * palette.length)] + ")";
    const cells = [];
    for (let r = 0; r < WM_ROWS; ++r)
        for (let c = 0; c < WM_COLS; ++c) {
            const li = Math.floor(c / 8), lc = c % 8;
            const lit = lc < 7 && li < word.length && GLYPHS[word[li]][r][lc] === "#";
            const i = document.createElement("i");
            if (lit) {
                i.className = "lit cold";
                i.style.setProperty("--c", pick());
            }
            i.dataset.c = c;
            cells.push(i);
        }
    grid.append(...cells);
    const still = window.matchMedia("(prefers-reduced-motion: reduce)").matches;
    for (const i of cells) {
        if (!i.classList.contains("cold")) continue;
        if (still) i.classList.remove("cold");
        else setTimeout(() => i.classList.remove("cold"), 120 + (+i.dataset.c) * 30 + rnd() * 90);
    }
    // Pointer over a lit cell recolors it, as an edit recolors a byte.
    grid.addEventListener("pointerover", (e) => {
        const i = e.target.closest("i.lit");
        if (i) i.style.setProperty("--c", pick());
    });
}

// ---------------------------------------------------------------- downloads

/// Platform of this machine: "windows", "macos", "linux", or "".
function platform() {
    const p = ((navigator.userAgentData && navigator.userAgentData.platform) || navigator.platform || navigator.userAgent).toLowerCase();
    if (p.includes("win")) return "windows";
    if (p.includes("mac")) return "macos";
    if (p.includes("linux") || p.includes("x11")) return /android/.test(navigator.userAgent.toLowerCase()) ? "" : "linux";
    return "";
}

/// OS and a short description of release asset `name`, or null to skip it.
function assetKind(name) {
    const n = name.toLowerCase();
    const arch = /aarch64|arm64/.test(n) ? "ARM64" : /x86_64|amd64|x64/.test(n) ? "x86-64" : "";
    const tail = (s) => s + (arch ? ", " + arch : "");
    if (n.endsWith(".dmg")) return { os: "macos", label: "macOS", what: tail(".dmg") };
    if (n.endsWith(".appimage")) return { os: "linux", label: "Linux", what: tail("AppImage") };
    if (n.endsWith(".deb")) return { os: "linux", label: "Debian, Ubuntu", what: tail(".deb") };
    if (n.endsWith(".rpm")) return { os: "linux", label: "Fedora, openSUSE", what: tail(".rpm") };
    if (n.endsWith(".zip") && /win/.test(n)) return { os: "windows", label: "Windows", what: tail("zip") };
    if (n.endsWith(".exe") || n.endsWith(".msi")) return { os: "windows", label: "Windows", what: tail(n.split(".").pop()) };
    return null;
}

/// Fill the download list and the main button from the latest release.
async function downloads() {
    const mine = platform();
    const names = { windows: "Windows", macos: "macOS", linux: "Linux" };
    for (const li of $$("#downloads li"))
        li.classList.toggle("mine", li.querySelector("span").textContent.toLowerCase() === names[mine]?.toLowerCase());
    if (mine) $("#dl-main-d").textContent = "for " + names[mine];
    let rel;
    try {
        const r = await fetch("https://api.github.com/repos/" + REPO + "/releases/latest", { headers: { Accept: "application/vnd.github+json" } });
        if (!r.ok) return;
        rel = await r.json();
    } catch { return; }
    if (rel.tag_name) {
        $("#ver").textContent = rel.tag_name;
        $("#dl-main-d").textContent = rel.tag_name + (mine ? " for " + names[mine] : "");
    }
    const rows = [];
    for (const a of rel.assets || []) {
        const k = assetKind(a.name);
        if (k) rows.push({ ...k, url: a.browser_download_url, size: a.size, name: a.name });
    }
    if (!rows.length) return;
    // One row per OS and package, an arch link each.
    const order = ["windows", "macos", "linux"].sort((a, b) => (b === mine) - (a === mine));
    const label = { windows: "Windows", macos: "macOS", linux: "Linux" };
    const mib = (n) => (n / 1048576).toFixed(1) + " MiB";
    const archName = (r) => r.os === "macos" ? (/ARM64/.test(r.what) ? "Apple silicon" : "Intel") : (r.what.split(", ")[1] || "download");
    let html = "";
    for (const os of order) {
        const mineOs = rows.filter((r) => r.os === os);
        const rank = (k) => ["AppImage", ".deb", ".rpm"].indexOf(k);
        // x86-64 first, except on macOS where Apple silicon is the common case
        mineOs.sort((a, b) => (/ARM64/.test(a.what) - /ARM64/.test(b.what)) * (os === "macos" ? -1 : 1));
        const kinds = [...new Set(mineOs.map((r) => r.what.split(", ")[0]))].sort((a, b) => rank(a) - rank(b));
        kinds.forEach((kind, i) => {
            const links = mineOs.filter((r) => r.what.split(", ")[0] === kind).map((r) =>
                '<a href="' + r.url + '" title="' + r.name + ", " + mib(r.size) + '">' + archName(r) + "</a>").join("");
            html += '<li class="' + (os === mine ? "mine " : "") + (i ? "cont" : "") + '"><span>' + (i ? "" : label[os]) +
                "</span><em>" + kind + '</em><span class="arch">' + links + "</span></li>";
        });
    }
    $("#downloads").innerHTML = html;
    $("#downloads").classList.add("grouped");
    const best = rows.filter((r) => r.os === mine);
    const pick = mine === "linux" ? best.find((r) => r.what === "AppImage, x86-64")
        : mine === "windows" ? best.find((r) => /x86-64/.test(r.what)) : null;
    if (pick) {
        $("#dl-main").href = pick.url;
        $("#dl-main-d").textContent = rel.tag_name + ", " + pick.what;
    } else if (best.length) {
        $("#dl-main").href = "#get";
    }
}

// ---------------------------------------------------------------- bits

/// Tour: a stop per button, arrow keys walk them.
function tour() {
    const img = $("#tour-img");
    const stops = $$(".tour-list button");
    if (!img || !stops.length) return;
    const show = (b, focus) => {
        for (const o of stops) o.setAttribute("aria-pressed", String(o === b));
        img.src = "img/" + b.dataset.img + ".webp";
        img.alt = b.dataset.alt;
        if (focus) b.focus();
    };
    for (const b of stops) {
        b.addEventListener("click", () => show(b));
        b.addEventListener("keydown", (e) => {
            const i = stops.indexOf(b);
            const j = e.key === "ArrowDown" || e.key === "ArrowRight" ? i + 1
                : e.key === "ArrowUp" || e.key === "ArrowLeft" ? i - 1 : null;
            if (j === null) return;
            e.preventDefault();
            show(stops[(j + stops.length) % stops.length], true);
        });
    }
    // Warm the cache once the tour is near, so stepping never flashes.
    new IntersectionObserver((es, ob) => {
        if (!es.some((x) => x.isIntersecting)) return;
        for (const b of stops) new Image().src = "img/" + b.dataset.img + ".webp";
        ob.disconnect();
    }, { rootMargin: "600px" }).observe(img);
}

/// Dark and light screenshot split, following the slider.
function wipe() {
    const w = $(".wipe");
    if (!w) return;
    const r = $("input", w);
    r.addEventListener("input", () => w.style.setProperty("--x", r.value + "%"));
}

/// Copy the build commands.
async function copyBuild() {
    try {
        await navigator.clipboard.writeText($("#build-cmd").textContent);
        say("copied the build commands");
    } catch { say("clipboard unavailable"); }
}

/// Scroll to section `id`.
function goto(id) {
    const el = id ? document.getElementById(id) : null;
    if (el) el.scrollIntoView({ behavior: "smooth", block: "start" });
}

/// Theme button: dark, light, auto in turn.
function themeButton() {
    const b = $(".sb-theme");
    const label = () => { b.textContent = Theme.mode; };
    b.addEventListener("click", () => {
        Theme.set({ dark: "light", light: "auto", auto: "dark" }[Theme.mode]);
    });
    Theme.onChange(() => { label(); paintMap(); say("theme " + Theme.mode); });
    label();
}

// ---------------------------------------------------------------- start

function init() {
    wordmark();
    measure();
    tour();
    wipe();
    themeButton();
    downloads();
    for (const b of $$("[data-omni]")) b.addEventListener("click", () => Omnibar.open(b.dataset.omni));
    for (const b of $$("[data-copy]")) b.addEventListener("click", copyBuild);
    const map = $(".pagemap");
    map.addEventListener("mousedown", (e) => {
        e.preventDefault();
        mapTo(e);
        const mm = (ev) => mapTo(ev);
        const mu = () => { window.removeEventListener("mousemove", mm); window.removeEventListener("mouseup", mu); };
        window.addEventListener("mousemove", mm);
        window.addEventListener("mouseup", mu);
    });
    window.addEventListener("scroll", onScroll, { passive: true });
    window.addEventListener("resize", onScroll);
    document.addEventListener("keydown", unsay, true);
    document.addEventListener("mousedown", unsay, true);
    onScroll();
}

if (document.readyState === "loading") document.addEventListener("DOMContentLoaded", init);
else init();

return { sections: () => P.sections.filter((s) => s.id).map((s) => ({ id: s.id, title: s.title })), goto, copyBuild, say };
})();
