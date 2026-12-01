# <img src="assets/icon/vddhx-64.png" width="28" alt=""> vddhx

A graphical port of the [ddhx](https://github.com/dd86k/ddhx) hex editor on
[dentrite](https://github.com/dd86k/dentrite) and SDL3, while using the same
robust document core as ddhx.

Tabs and splits, byte-class coloring, a minimap, ddhx's find and goto syntax,
bookmarks, byte-for-byte compare, and an omnibar over the lot.

![vddhx: two panes and the omnibar](assets/screenshot.png)

Currently supports Windows, macOS, and Linux.

## Building

Requirements:
- A D compiler with front-end 2.108 or newer
  - DMD: 2.108 or newer
  - GDC: 14 or newer
  - LDC: 1.38 or newer
- DUB: Available via dlang.org (bundled with dmd) or your distro's package manager
- SDL3, FreeType and HarfBuzz

The default configuration links the system's libraries (`libsdl3-dev`,
`libfreetype-dev`, `libharfbuzz-dev` on Debian/Ubuntu, `SDL3-devel`,
`freetype-devel`, `harfbuzz-devel` on Fedora, `sdl3 freetype harfbuzz` from
Homebrew):

```
dub build
```

The `static` configuration links all three in instead, for a binary that runs
with nothing installed. This is the way to build on Windows. It needs the
libraries built first, which `tools/build-libs.d` does, into `~/.local` or
`.\install` on Windows:

```
dmd -run tools/build-libs.d       # or: rdmd tools/build-libs.d
gdmd -run tools/build-libs.d      # or: gdc -o build-libs tools/build-libs.d && ./build-libs
ldmd2 -run tools/build-libs.d     # or: ldc2 -run tools/build-libs.d
dub build -c static
```

Options go after the file name, e.g. `dmd -run tools/build-libs.d --help`.

## Variables

vddhx draws with OpenGL 3.3, or in software when that fails to start. SDL reads
a few environment variables of its own, useful for diagnostics or preference.

- `SDL_VIDEO_DRIVER`: Video backend (`wayland`, `x11`, `windows`, ...).

## Files

Settings live in `.vddhxrc`, the first found of:
1. Home folder: `~/.vddhxrc` or `%USERPROFILE%\.vddhxrc`
2. User config: `$XDG_CONFIG_HOME/vddhx/.vddhxrc` (`~/.config/vddhx/.vddhxrc`)
   or `%LOCALAPPDATA%\vddhx\.vddhxrc`
3. System: `/etc/vddhx/.vddhxrc` or `%ProgramData%\vddhx\.vddhxrc`

The settings tab saves to the first two, never to the system file.

Key bindings use ddhx's lines and names, also editable in Settings > Keys:
```
bind h left
bind ctrl+k find-next
unbind ctrl+b
```

Colors come from a theme: `theme dark` (default), `theme light`, a user theme
file, or `theme auto` to follow the system's dark or light mode (`theme-dark`
and `theme-light` name the two). Settings > Appearance picks them. Settings >
Colors edits user themes, and saves a copy of a built-in one to start from. A
theme file lives in the config folder as `themes/NAME.theme`
(`~/.config/vddhx/themes/` on Linux) and holds its base theme plus ddhx's
`color SCHEME FG:BG` lines:
```
base light
color zero gray
color bookmark black:#d0a020
color selection :#304060
```
Values are ddhx's names (`red`, `brightblue`...) or `#rrggbb`. `color` lines in
`.vddhxrc` still work, as in ddhx, and win over any theme.

Schemes are ddhx's (`normal`, `zero`, `cursor`, `mirror`, `selection`, `bookmark`,
`diff-changed`, `diff-missing`) plus the byte classes `whitespace`, `control` and
`unmapped`. `normal` is printable bytes. The offset column, header, scrollbar,
minimap, structure fields (`structure-magic`...) and the UI (`ui-accent`,
`ui-tab`...) have schemes too: Settings > Colors lists them all.

## Diagnostics

Each session logs to `vddhx.log`, the previous session's kept as `vddhx.log.old`:
- Linux and macOS: `$XDG_STATE_HOME/vddhx/` (`~/.local/state/vddhx/`)
- Windows: `%LOCALAPPDATA%\vddhx\`

Help > About links to the folder. Please attach the log to bug reports.

Options that help narrow a problem down:
- `--verbose`: Log debugging messages.
- `--trace`: Log everything, SDL's verbose messages included.
- `--console`: Windows only, attach a console to see the log live.
- `--builtin-font`: Use only the built-in font, skipping system fonts and
  fontconfig. If text renders badly without it and fine with it, the system
  fonts are at fault.

For window problems, see [Variables](#variables) to pick another video backend.

## Hacking

`source/README.md` has the module map and the cross-module notes.

## License

MIT, see [LICENSE](LICENSE). Copyright (c) 2026, dd86k <dd@dax.moe>.

Dependencies:
- [ddhx](https://github.com/dd86k/ddhx) (MIT),
- [dentrite](https://github.com/dd86k/dentrite),
- [ddlogger](https://github.com/dd86k/ddlogger) (BSL-1.0),
- [SDL3](https://github.com/libsdl-org/SDL) (zlib),
- [FreeType](https://freetype.org) (FTL),
- and [HarfBuzz](https://harfbuzz.github.io) (MIT).

Portions of this software are copyright (c) The FreeType Project
(<https://freetype.org>), all rights reserved.
