# VDS: vddhx structure scripts

A VDS script describes a file format for the structure overlay: the colored
spans, the `#` field list, and the tooltips that name each field. vddhx ships
scripts for common formats, and a script of your own can add a new one or
replace one.

A script reads like a C declaration, from the top down. Each line
reads a field from the file and names it. Byte literals are ddhx patterns,
written the same way as in the find box.

```d
structure "PNG" : be;
detect `x:89 utf8:PNG x:0d 0a 1a 0a`;

struct Chunk {
    @length u32 length;
    @magic char[4] type;
    name = type;
    u8[length] data;
    @checksum u32 crc;
}

@magic u8[8] signature == `x:89 utf8:PNG x:0d 0a 1a 0a`;
Chunk[] chunks until (last().type == "IEND");
```

## Contents

- [Using scripts](#using-scripts)
- [Walkthrough](#walkthrough)
- [Lexical rules](#lexical-rules)
- [Header](#header)
- [Fields](#fields)
- [Arrays](#arrays)
- [Structs and enums](#structs-and-enums)
- [Imports and libraries](#imports-and-libraries)
- [Naming and byte order](#naming-and-byte-order)
- [Control flow](#control-flow)
- [Expressions](#expressions)
- [Errors and coverage](#errors-and-coverage)
- [Recipes](#recipes)
- [Limits](#limits)
- [Grammar](#grammar)

## Using scripts

Scripts are `*.vds` files in the `structures` folder of the user config
folder:
- Linux: `~/.config/vddhx/structures/` (or `$XDG_CONFIG_HOME/vddhx/structures/`)
- Windows: `%LOCALAPPDATA%\vddhx\structures\`

```sh
mkdir -p ~/.config/vddhx/structures
cp assets/structures/*.vds ~/.config/vddhx/structures/
```

- **Detection:** opening a file tries each script, sorted by file name, and
  the first whose `detect` pattern matches is used. Your scripts are tried
  before the shipped ones, so a script can replace one.
- **Picking:** Tools > Set Structure lists every script, with or without
  `detect`, None, and Automatic. Tools > Open Structure Script loads any
  `.vds` file, starting in the folder above. The file remembers what was
  picked for it, and saving a script from a tab on the file counts as a pick,
  so the next open shows the same script without `detect`. Automatic forgets
  the pick and detects again. Picks follow the file's path and are kept beside
  the recent files, so `recent-files off` keeps none.
- **Editing:** Tools > Edit Structure Script opens a script tab beside the
  file. The tab starts from the script the file was parsed with. If the file
  used a shipped script, it starts from a copy of that script, and
  otherwise from an `"Untitled"` stub, its name selected for you to type
  over, with a `detect` of the file's first bytes commented out. Every edit
  that compiles is shown on the file at once, whether or not `detect` matches it.
  Ctrl+S saves the script to the folder above, naming a new script after its
  format. Script > Open loads another script file into the tab, and Script >
  Show Script Folder opens that folder in your file manager. Closing the tab without saving puts back what the saved scripts give.
- **Jumping:** F12 jumps between bytes and script. In the hex view it puts
  the script tab's caret on the declaration of the field under the caret,
  opening the tab if needed. In the script tab, also from the right-click menu
  as Show in Hex View, it selects the bytes made by the field declared on the
  caret line, and pressing it again moves on to the next ones, back to the
  first after the last. A field declared in an imported file names its file
  and line instead.
- **Reloading:** other files read the scripts again when they are opened. The
  script tab applies its script again when a file it imports changes.
- **Errors:** a script that doesn't compile is skipped. Its error shows in the
  status bar as `file:line:col: message` and is also written to the log.
  Errors while running are logged once per document, with their line and
  column. In the script tab, both show under the editor, and Show puts the
  caret on them. The editor underlines compile errors in red and errors while
  running in yellow, with the message on hover.
- **Roles:** typing `@` in the script tab lists the field roles with their
  colors. Typing narrows the list, Up and Down pick, Enter or Tab puts the
  role in, Escape closes it, and Ctrl+Space opens it again on a role.
- **Built-ins:** two letters where a value goes (after `(`, `[`, `,` or an
  operator) list the built-ins that start with them, `here()`, `peek!T`,
  `peek(PATTERN)`, `find(...)` and `last()`, with what each gives. The same
  keys apply, and Ctrl+Space opens the list on any word.

The shipped scripts, in `assets/structures`, cover PNG, JPEG, GIF, RIFF (WAV,
AVI, WebP), BMP and ZIP. They are built into vddhx, so copying them is only
needed to change one.

## Walkthrough

A full script for PNG, the one in `assets/structures/png.vds`:

```d
// PNG: signature, then chunks. Only IHDR is split into fields.
structure "PNG" : be;                       // (1)
detect `x:89 utf8:PNG x:0d 0a 1a 0a`;       // (2)

struct Chunk {                              // (3)
    @length u32 length;                     // (4)
    @magic char[4] type;
    name = type;                            // (5)
    if (type == "IHDR" && length == 13) {   // (6)
        u32 width;
        u32 height;
        u8 bit_depth;
        @flags u8 color_type;
        @flags u8 compression;
        @flags u8 filter;
        @flags u8 interlace;
    } else
        u8[length] data;                    // (7)
    @checksum u32 crc;
}

@magic u8[8] signature == `x:89 utf8:PNG x:0d 0a 1a 0a`;  // (8)
Chunk[] chunks until (last().type == "IEND");               // (9)
u8[$] trailing_data;                                      // (10)
```

1. The name shown in the UI, then the byte order: `be` (big-endian) or `le`
   (little-endian).
2. The script is used when the file starts with these bytes.
3. A struct is a group of fields that shows up as one container in the
   overlay.
4. Read a big-endian 32-bit number, name it `length`, and color it as a
   length. Later fields can use `length` as a value.
5. Name this chunk's container after its type, so the `#` list shows `IHDR`,
   `IDAT`, `IEND` instead of `chunks` each time.
6. Fields can depend on values read earlier.
7. `length` bytes, shown as a single field.
8. The statements at the top level run in order. A check after the name stops
   the parse if the bytes don't match.
9. Read chunks until the newest one, `last()`, is `IEND`.
10. `$` is the number of bytes left. The `_` in a name shows as a space, so
    this field is labeled "trailing data".

Nothing in a script returns a value. Each field declaration reads its bytes
right away, registers a span, and moves the cursor past them.

## Lexical rules

- **Comments:** `// line`, `/* block */`, and nesting `/+ block +/`, as in D.
- **Integers:** `42`, `0x2A`, `0b101010`, with `_` as a separator
  (`0x8000_0000`). All integers are 64-bit signed.
- **Floating:** `1.5`, `0.25`.
- **Characters:** `'P'` is the integer 0x50. It compares with numbers, `u8`
  fields and single `char` fields (see [checks](#checks)).
- **Strings:** `"IHDR"`, with the escapes `\n \t \r \0 \\ \" \' \xHH`. A string
  is a sequence of bytes.
- **Patterns:** a ddhx pattern in backticks on one line, for example
  `` `x:89 utf8:PNG x:0d 0a` ``. The prefixes and syntax match the find box:
  `x:` for hex, `utf8:` for text, `u16:`, `u32:` and the rest for numbers,
  `?` for any byte, and `u16:1..9` for a range. `*` isn't allowed because a
  pattern needs a fixed length. Numbers in a pattern are encoded in the byte
  order currently in force.
- **Reserved words:** `be case default else enum false if in inline le
  structure struct switch true union until within`. They can't be used as
  field names. Built-ins are called (`here()`, `find(...)`) and `name`, `order`,
  `detect` and `import` only mean something at the start of a statement, so
  fields may take those names.

## Header

```
structure "Name" : le | be;
detect PATTERN [| PATTERN ...];
```

- `structure` comes first and appears once. The name is shown in the UI and
  the log. Name the format, not the file extension: `"ESP32 App Image"`, not
  `"BIN"`. A file without it is a [library](#imports-and-libraries).
- The byte order is required. It applies to every number field unless the
  field or an `order =` statement overrides it. For a format where the order
  doesn't matter, or one that sets it from its own bytes, pick either.
- `detect` lists patterns that are matched against the first 64 bytes of the
  file. Any one of them matching is enough, and `detect` may appear several
  times. A script without one is never picked on open, only with
  Tools > Set Structure. That suits firmware and other formats with no magic.

```d
detect `x:50 4b 03 04` | `x:50 4b 05 06`;
detect `utf8:II x:2a 00` | `utf8:MM x:00 2a`;
```

## Fields

```
[@role] [le | be] Type[count] name [check] [within(size)] [until (condition)];
```

### Types

| Type | Size | Notes |
|------|------|-------|
| `u8` `u16` `u32` `u64` | 1, 2, 4, 8 | unsigned. A `u64` of 2^63 or more reads as negative |
| `i8` `i16` `i32` `i64` | 1, 2, 4, 8 | signed |
| `f32` `f64` | 4, 8 | IEEE floating point |
| `char` | 1 | one character: a number, shown as text. `char[n]` is bytes, a single field |
| enum name | its base type | a number with named constants |
| struct name | what it reads | a container of fields |

`u8[n]` and `char[n]` are a single field of `n` bytes. Arrays of any other type
are one span per element.

### Roles

The role decides the color and how the tooltip describes the field.

| Role | For |
|------|-----|
| `@magic` | signatures and type tags |
| `@version` | format and layout versions |
| `@length` | sizes in bytes |
| `@offset` | positions in the file |
| `@count` | numbers of items |
| `@flags` | bit fields, modes, enum values |
| `@scalar` | plain numbers |
| `@text` | text |
| `@timestamp` | dates and times |
| `@checksum` | CRCs and hashes |
| `@reserved` | padding and unused bytes |
| `@data` | payload bytes |

Without a role, numbers are `@scalar`, `char` fields are `@text`, and `u8`
arrays are `@data`. A struct field takes no role, but its own fields do.

### Names

Field names follow identifier rules: letters, digits and `_`, not starting
with a digit. An `_` shows as a space in the UI, so `file_size` is labeled
"file size". A field becomes a value as soon as it is read, and the
statements after it can use that value.

### Byte order

`le` or `be` before the type overrides the byte order for that field only:

```d
be u32 magic;
le u16 count;
```

### Checks

A check follows the name and compares the value that was just read:

```d
u16 planes == 1;
u16 bit_depth in [1, 2, 4, 8, 16, 24, 32];
u8 kind != 0;
@magic char[4] id !in ["JUNK", "PAD "];
@magic u8[8] signature == `x:89 utf8:PNG x:0d 0a 1a 0a`;
```

The field is registered first, and then the check runs. A failed check stops
the enclosing region (see [Errors and coverage](#errors-and-coverage)).

Comparisons follow D, without converting between bytes and numbers. A single
`char` is one code unit, a number. `char[]` and `u8[]` are bytes.
- Numbers compare with numbers, including floats and single `char` fields:
  `char c == 'A'`, `u8 digit == c - '0'`. Signed types read as signed, so
  `i8 x == 0xFF` is false when the byte is FF, because `x` is -1.
- `char` and `u8` arrays compare with strings byte for byte, so
  `char[4] type == "IHDR"` works.
- Bytes compared with a number is a compile error, with a hint:
  `char c == "A"` reports `c is one character, compare it with 'A'`, and
  `char[4] type == 1` reports `type is bytes, compare it with a string or a
  pattern`. The same applies to `in` lists, `switch` cases and `==` anywhere
  in an expression, when the types are known before running.
- Patterns compare with bytes of the same length, using `?` and ranges:
  ``u8[4] sig == `x:7f utf8:ELF` ``.

## Arrays

| Form | Reads |
|------|-------|
| `T[n] x;` | `n` elements |
| `T[] x within(n);` | elements until `n` bytes are used |
| `T[] x until (cond);` | elements until `cond` is true after one, with `last()` being the newest |
| `T[] x;` | elements until the enclosing region or the file ends |

```d
u16[2] pair;
Extra[] extra within(extra_length);
Chunk[] chunks until (last().type == "IEND");
Record[] records;
```

- `n` is any expression, so it can use earlier fields: `u8[length] data;`
  or `u8[file.pixels - here()] palette;`.
- `last()` is allowed only in an `until` condition. After the array, `x.last`
  is its newest element, `x.length` is its element count, and `x.sum` adds
  the elements of a number array.
- An element that reads no bytes ends the array. Without this rule, a struct
  whose fields are all inside a false `if` would repeat forever.
- Elements of a struct array are each a container named after the array field,
  or after their `name =`. Elements of an inline struct array have no
  container, so their fields sit directly beside each other. Elements of a number array are named `x[0]`,
  `x[1]`, and so on.
- Struct arrays at the top level are reparsed one element at a time after an
  edit. This keeps large files fast, so prefer `Chunk[] chunks;` at the top
  level over wrapping the whole file in one struct.

## Structs and enums

```
struct Name {
    statements
}

struct Name within(size) {
    statements
}

inline struct Name {
    statements
}

union Name {
    statements
}

enum Name [: integer type] {
    member, member = value, ...
}
```

Structs, unions and enums can be declared anywhere at the top level of the
script, before or after they are used.

### Structs

- A struct field opens a container in the overlay. Its fields nest inside it.
- `within(n)` on a struct field makes the struct exactly `n` bytes. Bytes the
  struct leaves unread become an "unparsed" span. To name them, end the
  struct with `u8[$] rest;`.
- `within(n)` on the struct itself sizes every instance, for formats where
  the size belongs to the type. A `within` on a field still wins:

  ```
  struct Sector within(512) {
      u32 checksum;
      @reserved u8[$] reserved;   // the rest of the 512 bytes
  }
  Sector boot;
  Sector big within(4096);       // this one is 4096 bytes
  ```

  `n` runs before the struct's fields are read, so it can use top-level
  fields and `peek`, not the struct's own fields.
- A struct's fields are values inside the struct. Outside it, they are reached
  through the field: `file.pixels`.
- Inside a struct, the names in scope are its own fields, then the top-level
  fields read so far. A struct can't see the fields of the struct that
  contains it.
- A field declared in any branch is a known name. Using it when its branch
  didn't run is an error while running ("x isn't read yet here").

### Inline structs

An `inline struct` has no container of its own. Its fields go straight into
the container holding it, or the top level. It works like an anonymous struct
member in C, `struct { int a; int b; };`, whose members belong to the
enclosing struct. Unlike C, it has a name, so it can be reused and used as an
array element.

```d
inline struct Pair {
    u8 key;
    u8 value;
}

struct Entry {
    u16 id;
    Pair pair;                    // key and value sit beside id in Entry
}
```

- Use it to dispatch without an extra level: a struct whose only job is a
  `switch` picking the real struct, like the ZIP recipe in
  [Dispatch on a tag](#dispatch-on-a-tag).
- Its fields are still values inside it: `pair.key`, `records.last.local`.
- `name =` is an error inside it, as there is no container to name.
- `within(n)` still limits it to `n` bytes, and the unread rest still becomes
  an "unparsed" span, beside its fields.
- Declaring a struct inside another struct is an error. Nesting doesn't make
  a struct inline, only the `inline` keyword does.

### Unions

A union reads the same bytes several ways. Each statement in it starts at
the union's offset, and the union is as long as the longest one.

```d
union Word {
    u32 raw;
    { u16 low; u16 high; }        // a block is one member, read in order
    f32 real;
}

Word w;
if (w.high == 0)
    u8[w.low] data;
```

- Bytes can show only one field, so the first statement that reads bytes
  makes the spans. The others are read for their values only: `w.high`
  works, but they have no colors, no entry in the `#` list and no F12 target.
  Put the member to show first.
- When the shown member is shorter than the union, the rest of the union
  becomes an "unparsed" span.
- `if`, `switch` and blocks are members too, each read in order from the
  union's offset. A statement reading nothing, like a false `if`, doesn't
  count as the shown one.
- A failed check or a cut in any member stops the union like in a struct.
- A union field opens a container like a struct field. `inline union` has
  none, `within(n)` limits it, and `name =` names it.

### Enums

```d
enum Compression : u32 {
    rgb, rle8, rle4, bitfields,
    cmyk = 11, cmyk_rle8, cmyk_rle4,
}

@flags Compression compression;
if (compression == Compression.bitfields)
    u32[3] masks;
```

- The base type defaults to `u32` and must be an integer type.
- Members count up from 0, or from the last given value. A trailing comma is
  allowed.
- `Enum.member` is an integer constant. An enum field reads like its base
  type. The tooltip and breadcrumb name its member in parentheses
  ("info / compression (rgb)"), or show `7?` for a number no member has. With
  aliases, the first declared wins. The inspector's row for the field shows it
  too, `0 (rgb)`.
- Other number fields show their value in the tooltip and breadcrumb, read like
  the inspector does in the field's byte order ("IHDR / width (16)").

## Imports and libraries

```
import "path.vds";
```

`import` brings in the structs and enums of another file, so formats can share
them. It goes at the top level, anywhere after the header.

```d
// common/chunk.vds, a library: no header
struct Chunk {
    @magic char[4] id;
    @length u32 size;
    u8[size] data;
}
```

```d
structure "Mine" : le;
detect `utf8:MINE`;
import "common/chunk.vds";

@magic char[4] signature;
Chunk[] chunks;
```

- **Paths** are relative to the folder of the file that imports. The
  extension is written out. A script not saved yet imports from the
  structures folder.
- **Libraries** are files without a `structure` header. They hold only
  `import`, `enum`, `struct` and `union`, and detection skips them. Keep them
  in a subfolder such as `common/`, which detection doesn't look in either.
- **Full scripts** can be imported too. Only their structs, unions and enums
  come along: their header, `detect` and top-level fields are left out. Their
  structs can't read their top-level fields, which don't run.
- An imported struct sees only its own fields. It can't read fields of the
  script that imports it.
- **Names:** a struct or enum declared in two files is an error naming both.
  Importing the same file twice, directly or through other imports, counts
  once. An import cycle is an error.
- **Errors** in an imported file show at its `import` line as
  `file:line:col: message`. Errors while running inside an imported struct
  name its file.

## Naming and byte order

### `name = expr;`

Names the current struct's container. It can come before or after fields,
and if it runs more than once, the last value wins. It is allowed only inside
a struct, and not in an inline one.

```d
name = type;                      // "IHDR"
name = id ~ " " ~ form;           // "LIST INFO"
name = "local: " ~ file_name;     // "local: a.txt" in ZIP
```

Bytes in the name are shown as ASCII, with other bytes as dots. The name is
cut at 200 characters.

### `order = expr;`

Sets the byte order for the fields that follow. At the top level it lasts
until the next `order =`. Inside a struct it lasts until the struct ends, and
structs nested inside it use the same order.

```d
@magic char[2] byte_order;
order = byte_order == "II" ? le : be;
```

## Control flow

```
if (cond) statement [else statement]
{ statements }
switch (expr) {
case a, b: statements
case `x:50 4b ? ?`: statements
default: statements
}
```

- `if` and blocks work like in C.
- In a `switch`, a case lists one or more values and compares them like `==`,
  so strings and patterns work. There is no `break` and no fall-through: each
  case runs its own statements and stops. `default` runs when nothing
  matches. Without a `default`, a switch with no match does nothing.

There are no loops, functions, variables or `return`. Arrays are the loops,
and fields are the variables.

## Expressions

### Values

| Kind | From |
|------|------|
| integer | number fields, single `char` fields, enums, integer literals, `'c'`, comparisons (1 or 0) |
| floating | `f32`/`f64` fields, floating literals |
| bytes | `char` and `u8` arrays, strings, `~` |
| pattern | pattern literals |
| order | `le`, `be` |
| struct | struct fields, with `.field` |
| array | struct and number arrays, with `.length`, `.last` and `.sum` |

Truth: zero and empty bytes are false. Everything else is true, including
`true` (1) and `false` (0).

### Operators

From lowest to highest precedence:

| Operators | Notes |
|-----------|-------|
| `a ? b : c` | |
| `\|\|` | |
| `&&` | |
| `\|` | |
| `^` | |
| `&` | |
| `==` `!=` `in [...]` `!in [...]` | see [checks](#checks) for what compares |
| `<` `<=` `>` `>=` | numbers |
| `<<` `>>` | `>>` is unsigned, and a shift of 64 or more gives 0 |
| `+` `-` `~` | `~` joins text: bytes as is, numbers in decimal |
| `*` `/` `%` | division by zero is an error while running |
| `!` `-` `~` (prefix) | not, negate, complement |
| `.member` | struct field, `.length`, `.last`, `.sum`, `Enum.member` |

Integer math wraps around at 64 bits. If either side is a float, the math is
done in floating point, and `%`, bitwise operators and shifts are errors on
floats. Comparisons between integers are signed.

As in C, `&` binds looser than `==`, so write `(flags & 8) == 8`, not
`flags & 8 == 8`.

### Built-ins

| Name | Value |
|------|-------|
| `here()` | current offset in the file |
| `$` | bytes left in the enclosing `within` region, or in the file |
| `peek!T` | a number of type `T` read at the cursor without moving it, in the order in force. 0 past the end of the file |
| `peek!(char[N])`, `peek!(u8[N])` | the next `N` bytes, without moving, to compare with a string or a pattern. At most 8 bytes, shorter at the end of the file |
| `peek(PATTERN)` | whether the bytes at the cursor match the pattern, false at the end of the file. At most 8 bytes |
| `find(PATTERN, ...)` | distance to the nearest match of any of the patterns, or to the region's end if there is none. Each pattern is at most 8 bytes |
| `find(PATTERN, ..., MAX)` | same, scanning at most `MAX` bytes. The whole match has to fit in them. Without a match, `MAX` or the distance to the region's end, whichever is less. A `MAX` of 0 or less is returned as is |
| `last()` | newest element, only in `until (...)` |
| `x.length` | element count of an array, or byte count of a `char`/`u8` field |
| `x.last` | newest element of an array |
| `x.sum` | sum of the bytes of a `char`/`u8` field, or of the elements of a number array |

```d
InfoHeader info within(peek!u32);          // the header gives its own size
if (peek!(char[8]) == "EFI PART") Gpt gpt; // test a signature before reading it
if (peek(`x:50 4b 03 04`)) Zip zip;        // or match a pattern
u8[0x10c58 - here()] gap;                  // up to a known offset
u8[find(`x:50 4b 07 08`)] data;            // up to the next descriptor
char[find(`x:00`) + 1] text;               // C string, NUL included
char[find(`x:00`, 16)] label;              // up to a NUL, 16 bytes at most
u8[find(`x:ff x8:01..cf`, `x:ff x8:d8..ff`)] scan;  // JPEG scan data
u8[code_counts.sum] symbols;               // JPEG Huffman table
```

## Errors and coverage

Every byte of the file ends up in a span. When a script stops partway, the
remaining bytes are labeled rather than left uncovered.

Three things stop a region:
- **Cut:** a field runs past the end of its region or the file. The part that
  fits is registered.
- **Failed check:** the field is registered, and its check is false.
- **Script fault:** division by zero, a negative size, comparing values that
  can't be compared, using a field that wasn't read, or structs nested more
  than 64 deep. A fault is also logged, once per document.

When one of these happens, the runner unwinds to the nearest field with
`within(...)`:
- **Inside a `within` region,** the rest of that region becomes "unparsed",
  and the parse continues after the region. One bad chunk doesn't hide the
  rest of the file.
- **Outside any region,** the parse ends, and the rest of the file becomes
  "trailing data".

When the script finishes normally with bytes left over, they also become
"trailing data". To name them yourself, end the script with
`u8[$] trailing_data;` or similar.

```d
// A bad chunk header only loses this chunk.
struct Chunk {
    @magic char[4] id;
    @length u32 size;
    Body body within(size);   // a fault in Body fills the rest of it as "unparsed"
}
```

## Recipes

### Byte order from the file

```d
structure "TIFF" : le;  // until byte_order says otherwise
detect `utf8:II x:2a 00` | `utf8:MM x:00 2a`;

@magic char[2] byte_order;
order = byte_order == "II" ? le : be;
@magic u16 version == 42;
@offset u32 first_directory;
u8[$] data;
```

### Dispatch on a tag

```d
inline struct Record {
    switch (peek!u32) {
    case 0x04034b50: Local local;
    case 0x02014b50: Central central;
    case 0x06054b50: End end;
    default:         u8[find(`x:50 4b`)] unknown;
    }
}

Record[] records;
```

`Record` only picks what comes next, so it's inline: the overlay shows each
`Local`, `Central` or `End` at the top level, with no `Record` container
around it.

### Nested chunks

From `assets/structures/riff.vds`. A struct can contain an array of itself:

```d
struct Chunk {
    @magic char[4] id;
    @length u32 size;
    name = id;
    switch (id) {
    case "RIFF", "LIST":
        @magic char[4] form;
        name = id ~ " " ~ form;
        Chunk[] chunks within(size >= 4 ? size - 4 : 0);
    default:
        u8[size] data;
    }
    if (size & 1)
        @reserved u8 pad;
}

Chunk riff;
```

### A header that gives its own size

From `assets/structures/bmp.vds`. Newer BMP headers are longer, so the struct
reads the fields it knows and ends with the rest as one field:

```d
struct InfoHeader {
    @length u32 size;
    i32 width;
    i32 height;
    // ...
    u8[$] extended;
}

InfoHeader info within(peek!u32);
```

### Optional fields

```d
struct Descriptor {
    if (peek!u32 == 0x08074b50)
        @magic u8[4] signature;
    @checksum u32 crc32;
    u32 compressed_size;
    u32 uncompressed_size;
}
```

### Null-terminated strings

`find` gives the length up to the NUL, which stays unread. Read it as its own
field, or count it in the string:

```d
char[find(`x:00`)] name;
u8 terminator == 0;

char[find(`x:00`) + 1] name;    // one field, NUL included
```

Without a NUL, `find` reaches the region's end, so `name` takes the rest and
the terminator is cut (see [Errors and coverage](#errors-and-coverage)).

When the string ends at a NUL or at a maximum length, whichever comes first,
give `find` the limit. To count the NUL, search one byte less, since the `+ 1`
applies without a match too:

```d
char[find(`x:00`, length)] name;            // NUL left unread
char[find(`x:00`, length - 1) + 1] name;    // NUL included, length bytes at most
```

A fixed-size field padded with NULs, like a PE section name, has no NUL when
the text fills it:

```d
char[find(`x:00`, 8)] name;
u8[8 - name.length] padding;    // none when name takes all 8
```

`until` can't end a `char` or `u8` array, because those are one field. For
UTF-16, `` find(`x:00 00`) `` can match across two characters at an odd offset.
Read code units instead, one span each:

```d
u16[] name until (last() == 0);
```

## Limits

- **Forward only.** The cursor only moves ahead. Formats that point back or
  far ahead by offset, like TIFF directories or the ZIP central directory read
  by its offset, can't be followed.
- `find` patterns are at most 8 bytes, the look-ahead the incremental parser
  allows. A search scans at most to the end of the enclosing region,
  or `MAX` bytes when given.
- The overlay shows 8 levels of nesting. Deeper containers are flattened into
  the eighth level, and their fields still show.
- Comparing or naming from a field reads at most 64 KiB of it.
- Detection sees the first 64 bytes of the file.

## Grammar

```
script      = header { import | detect | enum | struct | statement }
library     = { import | enum | struct }
header      = "structure" STRING ":" order ";"
import      = "import" STRING ";"
detect      = "detect" PATTERN { "|" PATTERN } ";"
order       = "le" | "be"
enum        = "enum" IDENT [ ":" IDENT ] "{" [ member { "," member } [ "," ] ] "}"
member      = IDENT [ "=" [ "-" ] INTEGER ]
struct      = [ "inline" ] ( "struct" | "union" ) IDENT
              [ "within" "(" expr ")" ] "{" { statement } "}"

statement   = field | block | if | switch | assign
block       = "{" { statement } "}"
if          = "if" "(" expr ")" statement [ "else" statement ]
switch      = "switch" "(" expr ")" "{" { case } "}"
case        = ( "case" expr { "," expr } | "default" ) ":" { statement }
assign      = ( "name" | "order" ) "=" expr ";"
field       = { "@" IDENT } [ order ] IDENT [ "[" [ expr ] "]" ] IDENT
              [ check ] { "within" "(" expr ")" | "until" "(" expr ")" } ";"
check       = ( "==" | "!=" ) expr | [ "!" ] "in" "[" expr { "," expr } "]"

expr        = oror [ "?" expr ":" expr ]
oror        = andand { "||" andand }
andand      = bitor { "&&" bitor }
bitor       = bitxor { "|" bitxor }
bitxor      = bitand { "^" bitand }
bitand      = equality { "&" equality }
equality    = relational { ( "==" | "!=" ) relational
                         | [ "!" ] "in" "[" expr { "," expr } "]" }
relational  = shift { ( "<" | "<=" | ">" | ">=" ) shift }
shift       = additive { ( "<<" | ">>" ) additive }
additive    = multiply { ( "+" | "-" | "~" ) multiply }
multiply    = unary { ( "*" | "/" | "%" ) unary }
unary       = ( "!" | "-" | "~" ) unary | postfix
postfix     = primary { "." IDENT }
primary     = INTEGER | FLOAT | STRING | CHAR | PATTERN | "$" | "(" expr ")"
            | "true" | "false" | "le" | "be" | "here" "(" ")" | "last" "(" ")"
            | "peek" "!" ( IDENT | "(" IDENT [ "[" expr "]" ] ")" )
            | "peek" "(" PATTERN ")" | "find" "(" PATTERN { "," PATTERN } ")" | IDENT
```
