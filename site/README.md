# vddhx site

Static, no build step: plain HTML, CSS and JavaScript. `index.html` is the page.
Nothing on it imitates vddhx: screenshots come from the app, and the find
syntax table from ddhx's own parser.

Deploys to GitHub Pages through `.github/workflows/pages.yml` on pushes to
`master` that touch `site/`. Needs Settings > Pages > Source set to "GitHub
Actions" once. To host it elsewhere, copy this folder as is.

To preview, serve the folder with any static server (`busybox httpd -f -p 8000 -h site`,
`python3 -m http.server -d site`), or open `index.html` directly.

`og:image` in `index.html` assumes `https://dd86k.github.io/vddhx/`. Change it
when hosting elsewhere.

## Upkeep

- Find syntax table: `dub run --single tools/site-patterns.d` from the
  repository root rewrites it between the `patterns` markers. Bump its ddhx
  version along with `dub.sdl`.
- Screenshots (`img/*.webp`): `dub build -b screenshots`, then
  `./vddhx --shots DIR` from the repository root, and
  `magick IN.png -strip -define webp:lossless=true OUT.webp`.
  The `tour-*` files are `omni-command`, `omni-find-words`, `omni-find-picked`,
  `omni-goto-percent`, `omni-inspect-write`, `mark-named`, `charset-ebcdic`,
  `prompt-columns-browse`, `tab-split-hover` and `hashes`. `script` and
  `script-error` keep their names.
  `site-*` come from `./vddhx --shots DIR --site`.
- Colors in `style.css` are `source/theme.d`'s. Script token colors follow
  `source/ui/highlight.d` through the `[textarea]` section.

## Files

- `js/theme.js`: dark, light or auto, remembered in localStorage.
- `js/omnibar.js`: the page's omnibar, sections and page commands only.
- `js/site.js`: offsets, status bar, page minimap, wordmark, tour, downloads
  (GitHub releases API).
- `img/social.png`: 1200x630 link preview.
- `fonts/`: DejaVu Sans Mono subset to Latin and box drawing, `pyftsubset --flavor=woff2`.
