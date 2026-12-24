# Internals

Notes for working on the source. Each module's header comment carries the detail;
this is the map and the handful of things that span modules.

## Modules

| File | What it holds |
| --- | --- |
| `main.d` | command line, logging, preferences, the window |
| `cli.d` | `--help` and `--version` text, the Windows console |
| `bindings.d` | key bindings: chords to commands, ddhx's `bind`/`unbind` |
| `ui/package.d` | public imports of the `ui/` model modules, for `import ui` |
| `ui/view.d` | documents, views, panes, tabs, the status message |
| `ui/commands.d` | command codes, command and menu tables, dispatch |
| `ui/files.d` | open, save, reload, elevation, native dialogs |
| `ui/panel.d` | hex panel hooks: reads, colors, edits |
| `ui/diff.d` | comparing two views |
| `ui/omni.d` | omnibar rows, previews and answers per mode |
| `ui/fields.d` | field search behind the omnibar's `#` list |
| `ui/find.d`, `ui/jobs.d` | find, replace, skip, and their background jobs |
| `ui/navigate.d` | caret commands, go to, range selection |
| `ui/clipboard.d` | copy, cut, paste, undo |
| `ui/writes.d` | pattern and file writes at the caret |
| `ui/exporting.d` | Export Selection, the selection to a file |
| `ui/inspect.d`, `ui/inspector.d` | byte inspector, and its tab |
| `ui/fieldtree.d` | structure tab, the fields as a tree |
| `ui/marks.d` | bookmark commands and files |
| `ui/hashing.d`, `ui/hashes.d` | hash prompt and results, and their tab |
| `ui/display.d` | columns, charset, address base, fonts, theme, zoom |
| `ui/shell.d` | menu bar, the dock of panes and tabs, status bar, key routing |
| `ui/host.d` | window system calls: title, clipboard, dialogs, fonts, wake |
| `ui/omnibox.d` | the omnibar popup, over `omnibar.d` |
| `ui/settings.d` | the Settings tab |
| `ui/about.d`, `ui/elite.d` | About dialog and its easter egg |
| `ui/crumbs.d` | breadcrumb strip above each hex panel |
| `ui/keys.d`, `ui/shots.d` | key checks and screenshot set (`-b screenshots`) |
| `hexview.d` | the hex panel model: caret, layout math, minimap, edit hooks |
| `hexgrid.d` | the hex panel node: paint and input |
| `omnibar.d` | omnibar matching, selection and modes |
| `search.d` | pattern parsing and document scanning |
| `edit.d` | pattern writes (replace, insert) |
| `address.d` | offset expression parsing |
| `bookmarks.d` | bookmark list, names, edit shifting, and the ddhx bookmark file |
| `structure.d`, `structures/` | structure overlay and its format parsers |
| `theme.d` | colors by role, themes, dentrite theme text |
| `preferences.d` | `.vddhxrc` |
| `worker.d` | background jobs (find, skip) |
| `disks.d`, `elevate.d` | disk enumeration, elevated opens |
| `icon.d` | window icon lookup |
| `logging.d` | log file, SDL and dentrite messages |
| `about.d`, `elite.d`, `crumbs.d` | facts and models behind the matching `ui/` modules |

## Frame

dentrite is retained: the shell is built once (`shell_build`) and redraws only
what changed. The model in `ui/view.d` is plain data, so the shell follows it
through one signal, `stamp`, which `shell_frame` bumps when anything may have
changed. Every frame starts with `shell_frame` (a `beforeFrame` hook): queued
work, the model into the dock (`shell_sync`), the grids' queued caret moves,
breadcrumbs, diff scroll sync, title, menus and status line.

- **Commands go through `shell_run`** or set `shell_dirty`, so the next frame
  picks the change up. A command that changes the model without either shows
  nothing until something else asks for a frame.
- **Other threads wake the loop** with `host_wake` (minimap readers, background
  jobs, file dialogs). It is the only thread-safe entry.
- **The renderer is dentrite's**: OpenGL 3.3, falling back to software when it
  fails to start.

## Ownership

All application state is three module globals in `ui/view.d`:

```
docs[]      every open document
panes[]     every pane, in dock reading order
focused     the pane taking the keyboard
```

Those are two separate structures, joined by `View.doc`. Where a pane sits on
screen is the dock's business, the model only keeps their reading order
(`shell_order`) for `Ctrl+1..9` and pane cycling:

```
Pane          a tab strip over one hex panel, a dock stack  panes[]
  View        caret, scroll, entry mode, diff pairing       .views[] (.current is the front tab)
    \-----> Document   bytes, path, title, bookmarks        docs[]
```

A command changes the model and `shell_sync` moves the dock after it. A drag in
the dock moves the model through `shell_adopt`.

So a document does not know what is looking at it, and several views can point at
one: that is what puts the same file in two panes at different offsets. Closing a
tab closes a view; the document outlives it until its last view goes.

**One document per file.** `ui_load` hands back the document a path already has
rather than building a second one over the same bytes, and `ui_save_pending`
refuses a destination another document holds. Two documents on one file would
each carry their own editor, undo history and bookmarks, so an edit in one tab
would be invisible in the other and the last save would win silently - while two
views of one document share all of it. On screen the two states are the same
picture, which is why only one of them is allowed to exist. Everything the user
sees of the distinction hangs off it: the `x2` on a tab and the switcher's pane
column.

Each part of that model is shown in exactly one place: the document is the window
title and the tab, the pane is the number on its strip, the view is the tab. So
the status bar carries none of them, only what nothing else on screen says - the
caret offset, the entry mode, the selection length and the bookmark under the
caret. Anything tempted into it should go to whichever surface owns that fact
instead; the bar had already grown past the window's width once.

Every level is held by pointer, never by value, because the hex panel's hooks
park a `Document*` and a `View*` for every read, color and edit, and those have
to survive their neighbors closing. A pane is likewise named by its pointer
everywhere, so splitting or closing another cannot silently turn a reference to
one pane into a reference to another.

None of `docs`, `panes`, or a pane's `views` is ever empty: startup opens a
scratch buffer, closing the last tab leaves a fresh one, and a pane that empties
is closed unless it is the last. So every command can assume it has a pane, a
view and a document.

## The hex panel

`hexview.d` knows nothing about ddhx, dentrite's widgets or the `ui` package.
Everything outside the grid arrives as a function pointer plus a user pointer:
`HexReadFn` for bytes, `HexColorFn` / `HexBackFn` / `HexBackSpanFn` for tinting,
`HexReplaceFn` / `HexInsertFn` / `HexRemoveFn` / `HexUndoFn` / `HexRedoFn` for
editing. A panel with no write hooks is read-only; one with no read hook draws
its `data` slice. That is what lets the panel be unit-tested against a plain
array, and what makes the diff coloring a hook rather than a mode. `hexgrid.d`
is the dentrite node drawing it and taking its input.

Scrolling is tracked in **rows, not pixels**, so a multi-gigabyte file cannot
overflow the offset, and rows are virtualized: only what is on screen is ever
read.

`hex_split` copies a panel onto the same bytes for a new pane. It is not a struct
copy - the per-frame scratch buffers are dropped so the two panels do not draw
through each other's, and the hooks come across carrying the *source* view's user
pointers, so the caller must repoint them before the new panel draws.

## Keys

A key press goes through `route_key` first: the bindings, then Esc and the digit
chords. The grid only sees what that left, for its own caret keys and hex digits.
Bound caret keys queue a move (`hex_move`) that the grid runs at the next frame
start, so a binding's own modifiers (`bind ctrl+j down`) don't leak into the
move.

Every command has a code (`CMD_*` in `ui/commands.d`) and one entry in
`bindings.d`'s table: rc name and default keys. A new command needs both, never
a key check in the shell. Rules in the routing:

- The omnibar takes the keyboard when it is open (`ui_omni_active`), since it
  wants text where the panel wants hex digits and chords. Only commands marked
  global (omnibar modes, zoom) get past it.
- Punctuation shortcuts bind to **typed characters, not keycodes** - a `[` is not
  at a fixed position on every layout (`route_text`).
- One modifier per level: `Ctrl+1..9` counts panes, `Alt+1..9` counts tabs
  within the focused one. A number key never means both at once.
