# CHANGELOG

Changelog file for vddhx with newest tags first.

Rules:
- Separated by change type: Added, Changed, Fixed, and Removed.
- Entries may lead with the area in bold, e.g. "**Omnibar**: ...", when it helps.
- Keep things simple and easy to read, long technical topics best left in source.
- Better to keep entries closest to the actual intent: "Bookmarks survive closing
  the tab" is clearer than "Bookmarks are written to a sidecar file".

## Unreleased

Project files, Structure Overlay scripts and editor, comparisons aligned by
content, and additional hashes.

It's true! You can now script structure overlays for your reverse engineering
projects. And saving your current work as a project allows you to save your
layout and progress into a single file, to be resumed later. Comparing two
versions of a file no longer turns red past the first inserted byte: both sides
line up, with gaps where one has bytes the other lacks.

### Added

- **Structure**: `peek!(char[8]) == "EFI PART"` and ``peek(`x:aa 55`)`` test the
  bytes at the cursor before reading them.
- **Structure**: `flags` declarations name the bits of a field, shown as
  "code | execute | read". Used by the PE, ELF and ZIP scripts.
- **Structure**: A field may size its enum or flags, `SectionFlags : u64 flags;`,
  for formats with 32 and 64-bit variants. ELF dynamic entries show their tag.
- **Structure**: Built-ins are written as calls, `here()` and `last()`, so
  fields may be named `here`, `last`, `find`, `peek`, `name`, `order`,
  `detect` or `import`.
- **View**: Structure (`structure-tab`) shows the fields of the file as a tree
  beside the hex view. It follows the caret, and picking a field selects its
  bytes.
- **Structure**: The tooltip and breadcrumb show a number field's value, as
  the inspector reads it ("IHDR / width (16)").
- **File**: Open Project, Save Project and Save Project As. A `.vddhxproj`
  keeps the open files, their tabs, carets, bookmarks, comparisons and the
  pane layout. Opening one replaces the workspace. Projects also open from the
  command line, dropped on the window, and from Open Recent.
- **File**: Export Selection (`export-range`) writes the selected bytes to a
  file.
- **Compare**: Comparisons line up by content. Bytes one file has and the other
  lacks show as `??` gaps across from them, so the rest stays level after an
  insertion. Edits, undo and redo keep it lined up. File > Align by Content
  (`toggle-diff-align`) switches a comparison to offsets, `diff-align offset`
  makes that the default. Disks and devices compare by offset.
- **View**: Minimap submenu (Off, Byte Classes, Entropy). Entropy
  (`minimap-entropy`, `minimap entropy`) shades the minimap by how random the
  bytes are, so padding, code and compressed or encrypted data stand apart
  across the whole file. Toggle Minimap brings back the last mode.
- **Settings**: Minimap width (`minimap-width`, 8 to 96 pixels).
- **Settings**: Editor font ligatures (`ligatures off`), for the script editor.
  The hex panel never uses them.
- **View**: Flip Record Byte Order (`toggle-endian-record`) flips the byte
  order of the whole structure record at the caret.
- **Tools**: Hash... adds SHA-3, SHAKE128, SHAKE256, BLAKE2b, BLAKE2s and
  BLAKE3.
- **Structure**: Scripts describe formats in `~/.config/vddhx/structures/*.vds`,
  with ddhx patterns for byte literals. Examples for PNG, JPEG, GIF, ZIP, RIFF,
  BMP, ELF, PE and MZ in `assets/structures`, guide in `docs/structure-scripts.md`.
- **Structure**: ELF files, 32 and 64-bit in either byte order: header, segments,
  and sections by name with their symbols, relocations and dynamic entries.
- **Structure**: PE files (EXE, DLL, EFI): headers, sections, imports and exports by
  name, relocations, exception tables, debug entries, symbols and certificates.
- **Structure**: `at(offset)` on a script field reads its value anywhere in the
  file. `x[i]` gets an array element or byte, `index()` is the current
  element's number, and enum fields in `name =` and `~` give their member's name.
  `Enum(value)` does the same for any number.
- **Structure**: `char16` and `char32` fields hold UTF-16 and UTF-32 text in
  scripts: ``char16[find(`u16:0`)] title;``. Names taken from text show accents
  and emoji. Named PE resources use it.
- **Structure**: Script structs take values: `struct Symbol(strings) { ... }`,
  used as `Symbol(strings_offset)[] symbols;`.
- **Structure**: `import "common/x.vds";` shares structs and enums between
  scripts. Files without a header are libraries, skipped by detection.
- **Structure**: Click a breadcrumb to list the fields or records beside it and
  jump to one.
- **Tools**: Edit Structure Script opens a script tab beside the file. Edits
  show on the file as you type, colored, with errors underlined and under the
  editor. Typing `@` lists the field roles with their colors, and built-ins
  are listed where a value goes. Ctrl+S saves to the structure folder.
- **Structure**: Show Script Folder opens the structure folder in the file
  manager, from the script tab's Script menu or the command palette.
- **Structure**: `detect` also takes a condition on fields read before it,
  ``detect pe_signature == `utf8:PE x:00 00`;``, for formats sharing their
  opening bytes or keeping their signature further in.
- **Structure**: DOS programs (MZ) have their own script. They, and NE, LE and LX
  files, no longer show as PE.
- **Tools**: Set Structure picks a script by hand. Scripts may skip `detect`,
  for firmware and other formats without a signature.
- **Tools**: Open Structure Script loads a script file on the current file.
- **Structure**: F12 jumps between a field's bytes and its line in the
  script, both ways. From the script, pressing it again steps through every
  place the field shows up.
- **Structure**: Files remember the structure picked for them, so the next
  open shows the same script. Set Structure > Automatic goes back to
  detection.
- `--software` draws in software, for graphics driver problems.
- **UI**: Right-click a text field for Cut, Copy, Paste and Select All, or a link
  to copy it.
- **Tools**: F8 and Shift+F8 step through the problems in a structure script.

### Changed

- **Omnibar**: `#` lists the top-level records, and typing searches every field
  in the file instead of the first 2048. Exact names come first.
- **Structure**: Fields carry their own byte order. The inspector, `=` writes
  and the status bar follow the field at the caret, and Toggle Byte Order flips
  that field, else the document.
- **File**: Open..., Save and Save As... read Open File..., Save File and Save
  File As..., apart from the project commands.
- **File**: Next/Previous Difference and Stop Comparing left the menu, still in
  the omnibar and key bindings.
- **Touch**: Controls grow after a touch press and shrink back on a mouse
  press.
- **Settings**: Hex font reads Editor font, it also sets the script editor.

### Fixed

- Undo and redo keep bookmarks on their bytes.
- A crashing find, skip or hash no longer leaves its tab locked.
- A missing OpenGL library falls back to software instead of failing to start.
- **Windows**: Opening a disk tells a crashed elevation helper apart from an
  access error.

## v0.3.0

Quality of life enhancements, additional Structure definitions, and migrated
from ddui (immediate-mode UI) to dentrite.

dentrite is a signal-driven, hybrid retained-mode UI library for D with proper
widgets, AccessKit for accessibility, dead accent keys, and only redraws on
screen when necessary.

### Added

- **File**: "Reload" reopens the file, picking up size changes and files
  replaced on disk. Drops edits and undo, after asking.
- **Inspector**: type a value after a type (`=u32 1234`) and Enter writes it at
  the caret, in the document's byte order. Supports ddhx's `0x`, `0b` and
  leading `0` (octal) prefixes.
- **Structure**: Tooltips in fields.
  To disable: View > Field Tooltips, Settings > Appearance, or `field-tooltips off`.
- **Structure**: ZIP, JPEG, GIF, BMP and RIFF (WAV, AVI, WebP) files, alongside
  PNG. Bytes past a format's end show as "trailing data".
- **File**: Open Recent submenu and recent files in the omnibar switcher, below
  the open tabs. To disable: Settings > History or `recent-files off`, which
  keeps the list for later.
- **Tabs**: right-click a tab for Close, Close Others, Split Right, Split Down,
  Move and Copy Path.
- **Tabs**: "Close Other Tabs" command (`close-others`).
- **Tabs**: double-click the empty part of a tab bar for a new tab.
- **Tabs**: `Ctrl+Shift+M` moves the tab by keyboard: arrow keys pick where,
  Enter docks it, Esc cancels. Also Move in the tab menu.
- **Tabs**: `Ctrl+Shift+PgUp` and `Ctrl+Shift+PgDn` move the tab along its
  tab bar.
- **Accessibility**: Screen reader support through AccessKit, when installed.
- **Settings**: Choose... next to the UI and hex fonts opens a font dialog: pick
  an installed family, style and size with a preview. File... still takes a
  font file.
- **Tools**: Hash... (`>Hash`, `hash`) computes CRC-32, CRC-64, MD5,
  RIPEMD-160, SHA-1 and SHA-2 digests of the selection, or the whole file
  without one. Pick or type one or more names (`md5 sha256`). Results
  stay in a Hashes tab per file, Enter or Copy takes a digest.
- **Compare**: "Sync Caret" in the File menu (`toggle-diff-caret`): moving the
  caret on the compared side moves it on the base side too. Off by default, also
  in Settings > Defaults or `diff-caret on`.

### Changed

- **UI**: Built on [dentrite](https://github.com/dd86k/dentrite) instead of ddui.
  Panes and tabs sit in a dock: drag a tab onto a pane's drop buttons to split
  it.
- Drawn with OpenGL 3.3, or in software when that fails to start.
  `SDL_RENDER_DRIVER` no longer applies.
- The pointer turns into a text cursor over the bytes.
- Menus, lists and tooltips that do not fit open past the window edge.
- The unsaved changes prompt marks "Don't Save" in red.
- The UI uses Inter, a proportional font, by default.
- **Status bar**: Removed "offset" label.
  The offset is zero-padded to 8 digits.
  Set formatting same as ddhx's `status-format` and `status-selection` format
  strings, also in Settings > Appearance.
- **Packaging**: The .deb and .rpm depend on the distro's SDL3, FreeType and
  HarfBuzz. SDL3_ttf is no longer used.

### Removed

- The default build no longer loads SDL3 at startup, it links SDL3, FreeType
  and HarfBuzz when built.
- `Ctrl+Shift+F12` frame capture in screenshots builds. `--shot FILE` writes a
  headless frame instead.

## v0.2.0

"Make it yours" update: Customizable font, colors, and many QOL enhancements.

### Added

- **Packaging**: macOS `.dmg` for Apple Silicon and Intel.
- **Bookmarks**: "Bookmark All Matches..." command.
  Search data and mark new bookmarks using a pattern. Esc cancels it.
- **Bookmarks**: "Save Bookmarks..." and "Load Bookmarks...", in ddhx's format.
  Names are kept.
- **Find**: "Find and Replace..." (`Ctrl+R`), "Replace Next" (`Ctrl+Shift+R`) and
  "Replace All...", as ddhx's `find-replace` and `find-replace-all`. Replace All
  undoes in one step.
- "Replace..." and "Insert..." commands with their Range equivalent.
  Same syntax as ddhx.
- "Insert File..." and "Replace with File..." commands, as ddhx's `insert-file`
  and `replace-file`. Replace only with selection also supported.
- **Settings**: Add `writemode readonly`.
- Decimal and octal offsets: "Offset Format..." per view, `address` in Settings.
  Same values as ddhx.
- **Settings**: Text size (`fontsize`). Ctrl+= and Ctrl+- zoom for the session,
  Ctrl+0 goes back to the setting.
- **Settings**: UI and hex fonts (`font`, `monofont`), by file or font name.
- Built-in fonts, used when the system has none.
- `--builtin-font` forces the built-in font, when system fonts render badly.
- **Find**: "Find Backward..." (Ctrl+Shift+F in omnibar), like ddhx's
  `find-back`. Add direction label.
- **Find**: Shift+Enter in the find box searches the other way.
- **File**: "Refresh" (Ctrl+L), like ddhx's `refresh`.
  Re-read document and redraw screen.
- **Compare**: "Next Difference" (`}`) and "Previous Difference" (`{`) keys.
  Like ddhx's `diff-next` and `diff-prev` commands.
- "Select Range...", like ddhx's `select`. Same range syntax as "Replace Range...".
- **Settings**: Key bindings. `bind KEY COMMAND` and `unbind KEY` in `.vddhxrc`,
  with ddhx's key and command names, or Settings > Keys. Caret moves are
  bindable too (`bind h left`).
- **Settings**: Colors. `color SCHEME FG:BG` in `.vddhxrc`, with ddhx's scheme
  and color names plus `#rrggbb`, or Settings > Colors.
- **Themes**: built-in `dark` and `light`, plus user themes (`themes/NAME.theme`:
  a `base` theme and `color` lines). `theme NAME` in `.vddhxrc`, or Settings >
  Appearance. Settings > Colors edits user themes and copies built-in ones.
- **Themes**: `theme auto` follows the system's dark or light mode, live, using
  `theme-dark` and `theme-light`.

### Changed

- The offset column stays in place when scrolling sideways.
- Arrow keys and Home/End work after clicking outside the grid, without
  clicking back into it.
- Shortcuts need their exact modifiers: Ctrl+Alt+N no longer acts as Ctrl+N.
- **Find**: Find Previous skips matches overlapping the selection, and Find
  Next resumes past the whole selection, like ddhx.
- **Find**: Find, Bookmark All Matches and skips use ddhx's search. A `*` run
  reaches at least 64 KiB, like ddhx, no longer the whole file.
- **Edit**: Undo takes back a whole run of typing, up to the last caret move,
  delete or mode switch. Pasting over a selection undoes in one step.
- Documents use ddhx's piecev5 editor.
- **Minimap**: Built in the background, with a rough first pass first.

## v0.1.1

### Added

- **Logging**: each session writes a log file, the previous one kept as
  `vddhx.log.old`. Help > About links to its folder, and the README lists
  where it and `.vddhxrc` live.
- `--trace` logs everything, SDL's own messages included. `--verbose` is now
  listed in `--help`.

### Changed

- SDL's warnings and errors now show up in vddhx's log.
- Failed actions (save, paste, undo...) are logged as errors; routine ones
  (goto, copy, paste) only with `--verbose`.

### Fixed

- **Packaging**: fix "CPU ISA level is lower than required" by trimming
  the `.note.gnu.property` for DEB and RPM packages.
- Closing a tab releases every file it held open, not just the first.

## v0.1.0

First release of vddhx, a graphical port of the ddhx hex editor. It runs on
SDL3 and ddui and uses the same document core as ddhx, so large files and
devices stay cheap to open and scroll.

### Highlights

- **Tabs and splits**: several documents and several views of each. Drag tabs
  between panes or onto a pane's edge to split it. An edit made in one view
  shows in all of them.
- **ddhx syntax**: goto (0x1f40, +16, %50) and find patterns (utf8:,
  x:, u32:, f64:, ? and * wildcards, ranges) are read by ddhx's own
  parser.
- **Omnibar** (Ctrl+E): one box for views, commands (>), offsets (:),
  find (/), the inspector (=), bookmarks (@), structure fields (#) and
  shortcuts (?).
- **Coloring**: bytes are colored by class under the chosen character set
  (ASCII, CP437, EBCDIC, Mac OS Roman, Latin-1, Windows-1252). A minimap
  shows the same colors plus bookmark and diff marks.
- **Structure overlay**: PNG files get their fields colored and named, a
  breadcrumb trail, and a "go to field" list.
- **Editing**: overwrite and insert modes, undo/redo, hex and text copy/cut,
  skip or select a run of identical bytes in one keystroke.
- **Bookmarks** (named or not), an inspector for the bytes at the caret, and a
  per-document byte order setting.
- **Compare**: synced scrolling and highlighted differences between two
  documents.
- **Disks**: lists drives and partitions on Windows and Linux, opens them
  read-only, and asks for elevation (UAC, pkexec) only when needed. vddhx
  itself never runs privileged.
- **Settings** (Edit > Settings): opens as a tab. Defaults for new tabs and
  window options apply and save at once, to a .vddhxrc in ddhx's syntax.

### Known limitations

- Offsets are shown in hex only.
- Bookmarks are not saved; they are lost when the tab closes.
- Compare goes strictly byte for byte by offset, so it does not realign after
  an insertion.
- The structure overlay only understands PNG so far.
