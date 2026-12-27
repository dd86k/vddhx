# <img src="assets/icon/vddhx-64.png" width="28" alt="3x3 colored squares, logo of vddhx"> vddhx

A graphical port of the [ddhx](https://github.com/dd86k/ddhx) hex editor on
[dentrite](https://github.com/dd86k/dentrite) and SDL3, sharing ddhx's
document core.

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
with nothing installed, and is the default on Windows. It needs the
libraries built first, which `tools/build-libs.d` does, into `~/.local` or
`.\install` on Windows:

```
dmd -run tools/build-libs.d
gdmd -run tools/build-libs.d
ldmd2 -run tools/build-libs.d
dub build -c static
```

Options go after the file name, e.g. `dmd -run tools/build-libs.d --help`.

## Files

Settings live in `.vddhxrc`, the first found of:
1. Home folder: `~/.vddhxrc` or `%USERPROFILE%\.vddhxrc`
2. User config: `$XDG_CONFIG_HOME/vddhx/.vddhxrc` (`~/.config/vddhx/.vddhxrc`)
   or `%LOCALAPPDATA%\vddhx\.vddhxrc`
3. System: `/etc/vddhx/.vddhxrc` or `%ProgramData%\vddhx\.vddhxrc`

The settings tab saves to the first two, never to the system file.

Recent files are kept in `recent-files` in the user config folder
(`~/.config/vddhx/` or `%LOCALAPPDATA%\vddhx\`).

### Key bindings

Same lines and names as ddhx, also editable in Settings > Keys:
```
bind h left
bind ctrl+k find-next
unbind ctrl+b
```

### Themes and colors

Pick a theme in Settings > Appearance, or in `.vddhxrc`:
- `theme dark`: Default.
- `theme light`
- `theme NAME`: A user theme file.
- `theme auto`: Follow the system's dark or light mode, using the themes set
  by `theme-dark` and `theme-light`.

Colors take ddhx's line, `color SCHEME FG:BG`, either side optional. Values are
ddhx's names (`red`, `brightblue`) or `#rrggbb`. In `.vddhxrc`, `color` lines
win over the theme. Settings > Colors lists the schemes.

A user theme is `themes/NAME.theme` in the config folder
(`~/.config/vddhx/themes/` on Linux): a base theme, then `color` lines.
Settings > Colors edits them, and can copy a built-in theme to start from.
```
base light
color zero gray
color bookmark black:#d0a020
color selection :#304060
```

### Structure scripts

`structures/*.vds` in the config folder (`~/.config/vddhx/structures/` on
Linux) describe formats for the structure overlay, ahead of the shipped ones in
`assets/structures`.
Tools > Edit Structure Script writes one beside the file, shown as you type.
Guide: [docs/structure-scripts.md](docs/structure-scripts.md).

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
- `--software`: Force software rendering.
  Useful if window is blank and fallback fails. Graphics driver might be
  at fault.

vddhx draws with OpenGL 3.3, or in software when that fails to start. For
window problems, SDL's `SDL_VIDEO_DRIVER` forces a video backend, e.g. `x11` to
run under XWayland, `offscreen` for headless runs.

## Hacking

`source/README.md` has the module map and the cross-module notes.

## License

MIT, see [LICENSE](LICENSE). Copyright (c) 2026, dd86k <dd@dax.moe>.

Dependencies:
- [ddhx](https://github.com/dd86k/ddhx) (MIT),
- [dentrite](https://github.com/dd86k/dentrite) (MIT-0),
- [ddlogger](https://github.com/dd86k/ddlogger) (BSL-1.0),
- [sha3-d](https://github.com/dd86k/sha3-d) (BSL-1.0),
- [blake2-d](https://github.com/dd86k/blake2-d) (BSL-1.0),
- [blake3dd](https://github.com/dd86k/blake3dd) (BSL-1.0),
- [SDL3](https://github.com/libsdl-org/SDL) (zlib),
- [FreeType](https://freetype.org) (FTL),
- and [HarfBuzz](https://harfbuzz.github.io) (MIT).

Portions of this software are copyright (c) The FreeType Project
(<https://freetype.org>), all rights reserved.
