# VDS: vddhx structure scripts

A VDS script describes a file format for the structure overlay: the colored
spans, the `#` field list navigation in the omnibar, and the tooltips that name
each field. vddhx ships scripts for common formats, and a script of your own
can add a new one or replace one.

A script reads like a C declaration, from the top down. Each line
reads a field from the file and names it. Byte literals are ddhx patterns,
written the same way as in the find command.

```d
// Basic PNG example
structure "PNG" : be;                 // Name and natural byte order
detect `x:89 utf8:PNG x:0d 0a 1a 0a`; // (Optional) Detection pattern

// Defines a chunk with some members having roles for colorization
struct Chunk {
    @length u32 length;
    @magic char[4] type;
    name = type;
    u8[length] data;
    @checksum u32 crc;
}

// Match signature, otherwise stop
@magic u8[8] signature == `x:89 utf8:PNG x:0d 0a 1a 0a`;
// Read chunks until the "IEND" chunk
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

vddhx creates it when a script is first saved.

**Detection** tests the `detect` lines of each script when a file opens. Out of
those that match, the closest is used: the one with more `detect` lines passed,
then with more fixed bytes in its pattern, then the first by file name. Bundled
scripts are only tried when no user script matches. A script without `detect` is
never picked on open. See [Header](#header).

**Picking** a script by hand is done with _Tools > Set Structure..._, which
lists every script, None, and Automatic. The pick is remembered per file, and
Automatic forgets it. _Tools > Open Structure Script..._ loads any `.vds`
file, and _Tools > Edit Structure Script_ opens a script tab beside the file,
starting from the script in use. Saving it counts as a pick.

**Jumping** between the hex view and the script editor is done with F12 or
the context menu. From the script, pressing F12 again selects the field's
next instance.

**Roles** are given to fields marked with `@role`, and color them in the hex
view. Role colors can be tweaked in settings.

**Errors** from a script that doesn't compile show in the status bar and the
log as `file:line:col: message`, and the script is skipped. The script editor
underlines them in red, and errors while running in yellow.

The shipped scripts, in this source tree, at `assets/structures`, cover a few
common formats. They are built into vddhx, and a user script with the same
`structure` name replaces the bundled one.

## Walkthrough

Given this PNG script example:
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
Chunk[] chunks until (last().type == "IEND");             // (9)
u8[$] trailing_data;                                      // (10)
```

1. Name, as shown, and natural byte order: `be` (big-endian) or `le`
   (little-endian).
2. (Optional) Auto-detection pattern.
3. A struct is a group of fields that shows up as one container in the
   overlay.
4. Read a big-endian 32-bit number, name it `length`, and color it as a
   length. Later fields can use `length` as a value.
5. Name this chunk's container after its type, so the `#` navigation list
   shows `IHDR`, `IDAT`, `IEND` instead of `chunks` each time.
6. Fields can depend on values read earlier.
7. `length` bytes, shown as a single field.
8. The statements are run in order. A check after the name stops
   the parse if the bytes don't match.
9. Read chunks until the newest one, `last()`, is `IEND`.
10. `$` is the number of bytes left. The `_` in a name shows as a space, so
    this field is labeled "trailing data". Leftover bytes get that label
    anyway, so the line is optional.

Nothing returns a value. Each declaration consumes its bytes
right away, registers a span, and updates the cursor.

### The cursor

The cursor is the offset of the next byte to read, given by `here()`. Only
field declarations move it. `peek` and `find` look ahead without moving it, and
[`at`](#reading-elsewhere) reads a field somewhere else.

`find` counts from the cursor, so its value is already a length and the match
itself is not included:

```
offset  04 05 06 07 08 09 0a 0b 0c
bytes   66 6f 6f 2e 62 69 6e 00 ..
        ^                    ^
        here() = 0x04 (4)    match at 0x0b (11)
        |<-- find = 7 ------>|
```

So a `find()` expression can be used for a NUL-terminated string:

```d
char[find(`x:00`)] name;    // reads 04..0a, here() = 0x0b
u8 nul;                     // reads 0b, here() = 0x0c
```

Subtracting `here()` from `find(...)` counts the cursor twice. Use
`find(...) + 1` to take the match's first byte along, as with C strings.

## Lexical rules

- **Comments:** `// line`, `/* block */`, and nesting `/+ block +/`.
- **Integers:** `42`, `0x2A`, `0b101010`, with `_` as a separator
  (`0x8000_0000`). All integers are 64-bit signed.
- **Floating:** `1.5`, `0.25`.
- **Characters:** `'P'` is the integer 0x50, and `'é'` its code point, 0xE9. It
  compares with numbers, `u8` fields and single character fields (see
  [checks](#checks)).
- **Strings:** `"IHDR"`, with the escapes `\n \t \r \0 \\ \" \' \xHH`. A string
  is a sequence of bytes.
- **Patterns:** a ddhx pattern in backticks on one line, for example
  `` `x:89 utf8:PNG x:0d 0a` ``. The prefixes and syntax match the find box:
  `x:` for hex, `utf8:` for text, `u16:`, `u32:` and the rest for numbers,
  `?` for any byte, and `u16:1..9` for a range. `*` isn't allowed because a
  pattern needs a fixed length. Numbers in a pattern are encoded in the byte
  order currently in force.
- **Reserved words:** `at`, `be`, `case`, `default`, `else`, `enum`, `false`,
  `if`, `in`, `inline`, `le`, `structure`, `struct`, `switch`, `true`, `union`,
  `until`, `within`. They can't be used as field names. Built-ins are called
  (`here()`, `find(...)`) and `name`, `order`, `detect`, `import` and `flags`
  only mean something at the start of a statement, so fields may take those names.

## Header

```
structure "Name" : le | be;
detect PATTERN [| PATTERN ...];
detect CONDITION;
```

- `structure` comes first and appears once. The name is the format name
  shown in the UI, and can be anything: `"ESP32 App Image"`, not `"BIN"`. A
  file without it is a [library](#imports-and-libraries).
  - The natural byte order is required. It applies to every number field
    unless the field or an `order =` statement overrides it. For a format
    where the order doesn't matter, or one that sets it from its own bytes,
    pick either.
- `detect` with patterns matches them against the first 64 bytes of the
  file. Any one of them matching is enough, over all such lines.
- `detect` with a [condition](#expressions) tests fields read before it, and
  every one reached has to be true.
- `detect` is optional: a script without it is only used when picked, which
  suits firmware and other formats with no magic.

```d
detect `x:50 4b 03 04` | `x:50 4b 05 06`;
detect `utf8:II x:2a 00` | `utf8:MM x:00 2a`;
```

### Detecting by contents

Some formats share their opening bytes, or keep their signature further in. Read
it as a field, then test it:

```d
structure "PE" : le;
detect `utf8:MZ`;

u8[60] dos_header;
u32 pe_offset;
char[4] pe_signature at(pe_offset);
detect pe_signature == `utf8:PE x:00 00`;
```

```d
structure "TAR" : le;

char[5] magic at(257);
detect magic == "ustar";
```

To find out, vddhx runs the script from the top to its last `detect`. A field
cut at the end of the file, a failed [check](#checks) or a fault on the way is a
mismatch as well, unless a `within` region holds it. What comes after the last
`detect` isn't run yet, so keep it near the top.

- PE passes two `detect` lines, so it wins over a script that only looks for
  `MZ`.
- A pattern alone always means the opening bytes. For the bytes at the cursor,
  write ``detect peek(`x:55 aa`);``.
- Conditions go at the top level or in its `if` and `switch` blocks, not in
  structs. One in a branch not taken is skipped.
- Once a script is picked, by detection or by hand, conditions do nothing. To
  stop a parse on bad bytes, use a [check](#checks).

## Fields

```
[@role] [le | be] Type[: integer type](values)[count] name [check]
    [within(size)] [until (condition)] [at(offset)];
```

### Types

| Type | Size | Notes |
|------|------|-------|
| `u8` `u16` `u32` `u64` | 1, 2, 4, 8 | unsigned. A `u64` of 2^63 or more reads as negative |
| `i8` `i16` `i32` `i64` | 1, 2, 4, 8 | signed |
| `f32` `f64` | 4, 8 | IEEE floating point |
| `char` | 1 | one byte of text: a number, shown as text. `char[n]` is a single field |
| `char16` `char32` | 2, 4 | same, for UTF-16 and UTF-32 text in the byte order in force |
| enum name | its base type | a number with named constants |
| flags name | its base type | a number with named bits. See [Flags](#flags) |
| struct name | what it reads | a container of fields |

`u8[n]` and `char[n]` are a single field of `n` bytes, `char16[n]` and
`char32[n]` one of `n` characters. Arrays of any other type are one span per
element.

### Text

```d
char16[36] partition_name;                 // GPT: one field of 72 bytes
char16[name_length] label;                 // sized by an earlier field
char16[find(`u16:0`)] title;               // up to the NUL
be char16[4] tag == "ABCD";                // big-endian, whatever the order in force
```

- Sizes, `x.length`, `x[i]` and `x.sum` count characters of the type: 2 bytes in
  `char16`, 4 in `char32`. An emoji takes two in `char16`, as a surrogate pair.
- `find` inside the brackets of a `char16` or `char32` array counts characters
  too, its `MAX` included, and a match has to start on one. Its patterns must
  be whole characters, like `` `u16:0` `` or `` `utf16:END` ``. Everywhere else
  `find` counts bytes, as `$` always does: `char16[$ / 2] rest;`.
- `char16[] text within(n);` takes the region. An odd byte left over becomes
  `unparsed`.
- `==`, `in`, `switch` and `~` use the text itself, so `"ABCD"` needs no prefix
  and a `char16` field can equal a `char` one. Text with half a surrogate pair,
  or anything else that isn't Unicode, never equals a string.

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

Without a role, numbers are `@scalar`, character fields are `@text`, and `u8`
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

- A single `char`, `char16` or `char32` is a code unit, a number. Arrays of them
  and `u8[]` are bytes. Bytes and numbers never convert between each other.
- Numbers compare with numbers, including floats and single character fields:
  `char c == 'A'`, `u8 digit == c - '0'`. Signed types read as signed, so
  `i8 x == 0xFF` is false when the byte is FF, because `x` is -1.
- `char` and `u8` arrays compare with strings byte for byte, so
  `char[4] type == "IHDR"` works. `char16` and `char32` arrays compare as
  [text](#text).
- Bytes compared with a number is a compile error.
- Patterns compare with bytes of the same length, using `?` and ranges:
  ``u8[4] sig == `x:7f utf8:ELF` ``.

### Reading elsewhere

`at(offset)` reads the field at that offset in the file, before or after the
cursor. It only gives a value: the bytes get no color or `#` entry, and the
cursor stays where it was. They can still be read normally when the cursor
gets to them.

```d
u32 names_offset;
u32 name_offset;
char[find(`x:00`)] label at(names_offset + name_offset);
```

- It works on any field: numbers, bytes, structs and arrays.
- The offset counts from the start of the file. `at(here() + n)` counts from
  the cursor.
- The offset is worked out first, then the rest of the declaration runs from
  there: `find`, `peek`, `here()` and `$` in its count, `within` or check see
  the new offset.
- The enclosing `within` region doesn't apply. The field can use the whole
  file, or its own `within`.
- A cut or failed check stops the enclosing region, like in any other field. A
  negative offset is an error while running.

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
- `x[i]` is an element of an array, counting from 0. On a `char`, `char16`,
  `char32` or `u8` array it is one character or byte, a number. An index outside
  the array is an error while running.
- `index()` is the number of the current element, from 0. It works in a struct
  that is an array element, in the structs inside it, and in `until`. The
  innermost array counts.
- An element that reads no bytes ends an array without a count. Without this
  rule, a struct whose fields are all inside a false `if` would repeat forever.
  An array with a count goes on to the next element, giving up after 65536 in a
  row that read nothing.
- Elements of a struct array are each a container named after the array field,
  or after their `name =`. Elements of an inline struct array have no
  container, so their fields sit directly beside each other. Elements of a
  number array are named `x[0]`, `x[1]`, and so on.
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

struct Name(parameter, ...) {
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

flags Name [: unsigned integer type] {
    member = bits, ...
}
```

Structs, unions, enums and flags can be declared anywhere at the top level of the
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
  contains it, but can be [given values](#parameters).
- A field declared in any branch is a known name. Using it when its branch
  didn't run is an error while running ("x isn't read yet here").

### Parameters

A struct can take values from where it is used. Name them after the struct's
name, and give one for each after the type:

```d
struct Symbol(strings) {
    u32 name_offset;
    char[find(`x:00`)] label at(strings + name_offset);
    name = label;
}

struct Table {
    u32 strings_offset;
    Symbol(strings_offset)[] symbols;
}
```

- A parameter reads like a field that was already read. It takes no bytes and
  has no color.
- It can be any value: a number, bytes, a byte order, a struct or an array.
- The values are worked out once, before the first element of an array.
- `within` on the struct can use them:
  `struct Row(width) within(width) { ... }`.
- Unions and inline structs take them too. So do imported structs, which have no
  other way to see the script's fields.
- Giving too many or too few values is a compile error. What a parameter holds
  is only known while running, so using a number as a struct is an error then.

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

Only the first member that reads bytes is shown in the UI. The others give
values only: `w.high` below works, but has no color or `#` entry.

```d
union Word {
    u32 raw;
    { u16 low; u16 high; }  // a block is one member, read in order
    f32 real;
}

Word w;
if (w.high == 0)
    u8[w.low] data;
```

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
  type, and gives its member's name in `name =` and `~`. Math on it gives a
  plain number, so `kind + 0` is the decimal.
- `Enum(value)` turns a number into that enum's value, to name it:
  `name = Directory(index());`. The number itself doesn't change, even if it
  doesn't fit the base type.
- A field can give its own integer type, for formats that store the same values
  in different sizes. Flags take one too, unsigned:

  ```d
  if (wide)
      Compression : u16 compression;
  else
      Compression : u8 compression;
  ```

- The tooltip and breadcrumb name a field's member in parentheses
  ("info / compression (rgb)"), or show `7?` for a number no member has. With
  aliases, the first declared wins. The inspector's row for the field shows it
  too, `0 (rgb)`.
- Other number fields show their value in the tooltip and breadcrumb, read like
  the inspector does in the field's byte order ("IHDR / width (16)").

### Flags

```d
flags Perm : u8 {
    execute = 1, write = 2, read = 4,
}

@flags Perm perm;
if (perm & Perm.write)
    u32 owner;
```

- Flags are an enum whose members can be set together. The field shows every
  member it has, in declared order: "perm (write | read)". `name =`, `~` and
  `Perm(value)` give the same text.
- Every member gives its bits, as the format's documentation or C header does.
  `write = 2` is the value 2, not bit 2.
- The base type defaults to `u32` and must be unsigned.
- Set bits no member has are shown in hex: `write | 0x40`. Zero is `0`, or the
  member declared as 0.
- A member may have several bits. It shows when all of them are set, and
  members after it whose bits are already named don't. Declare
  `read_write = 6` before `read` and `write` to show it instead of both.
- `flags` isn't reserved, fields may take that name.

## Imports and libraries

```
import "path.vds";
```

`import` brings in the structs, enums and flags of another file, so formats can share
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
  `import`, `enum`, `flags`, `struct` and `union`, and detection skips them. Keep them
  in a subfolder such as `common/`, which detection doesn't look in either.
- **Full scripts** can be imported too. Only their structs, unions, enums and flags
  come along: their header, `detect` and top-level fields are left out. Their
  structs can't read their top-level fields, which don't run.
- An imported struct sees only its own fields and [parameters](#parameters). It
  can't read fields of the script that imports it.
- **Names:** a struct, enum or flags declared in two files is an error naming both.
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
name = compression;               // "rgb", the member of an enum field
name = Directory(index());        // "exports", the member with that number
```

Bytes in the name are read as UTF-8, and `char16` and `char32` fields as their
own encoding. Control characters and bytes that aren't text show as dots. The
name is cut at 200 characters.

### `order = expr;`

Sets the byte order for the fields that follow. At the top level it lasts
until the next `order =`. Inside a struct it lasts until the struct ends, and
structs nested inside it use the same order.

```d
@magic char[2] byte_order;
order = byte_order == "II" ? le : be;
```

## Control flow

```d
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
| integer | number fields, single character fields, enums, integer literals, `'c'`, comparisons (1 or 0) |
| floating | `f32`/`f64` fields, floating literals |
| bytes | `char`, `char16`, `char32` and `u8` arrays, strings, `~` |
| pattern | pattern literals |
| order | `le`, `be` |
| struct | struct fields, with `.field` |
| array | struct and number arrays, with `[i]`, `.length`, `.last` and `.sum` |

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
| `+` `-` `~` | `~` joins text: bytes as is, `char16` and `char32` as UTF-8, enums and flags by member name, other numbers in decimal |
| `*` `/` `%` | division by zero is an error while running |
| `!` `-` `~` (prefix) | not, negate, complement |
| `.member` `[i]` | struct field, `.length`, `.last`, `.sum`, `Enum.member`, array element |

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
| `peek!(char[N])`, `peek!(u8[N])` | the next `N` bytes, without moving, to compare with a string or a pattern. At most 8 bytes, shorter at the end of the file. `char16` takes up to 4 characters, `char32` 2 |
| `peek(PATTERN)` | whether the bytes at the cursor match the pattern, false at the end of the file. At most 8 bytes |
| `find(PATTERN, ...)` | distance to the nearest match of any of the patterns, or to the region's end if there is none. Each pattern is at most 8 bytes. See [The cursor](#the-cursor) |
| `find(PATTERN, ..., MAX)` | same, scanning at most `MAX` bytes. The whole match has to fit in them. Without a match, `MAX` or the distance to the region's end, whichever is less. A `MAX` of 0 or less is returned as is |
| `Enum(value)` | `value` as a member of `Enum`. See [Enums](#enums). [Flags](#flags) too |
| `last()` | newest element, only in `until (...)` |
| `index()` | number of the current array element, from 0. See [Arrays](#arrays) |
| `x.length` | element count of an array, byte count of a `char`/`u8` field, or character count of a `char16`/`char32` one |
| `x.last` | newest element of an array |
| `x.sum` | sum of the bytes of a `char`/`u8` field, the characters of a `char16`/`char32` one, or the elements of a number array |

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
  can't be compared, an index outside its array, using a field that wasn't
  read, or structs nested more than 64 deep. A fault is also logged, once per
  document.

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
    default:         u8[find(`x:50 4b 03 04`, `x:50 4b 01 02`, `x:50 4b 05 06`)] unknown;
    }
}

Record[] records;
```

`default` searches for the same signatures the cases handle. With a shorter
`` find(`x:50 4b`) ``, an unknown `PK` record matches at the cursor, `find` gives
0, and an element reading nothing ends the array.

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

### Tables of offsets

A table that says where everything else is. Look it up with `at`, then walk the
file forward:

```d
structure "Archive" : le;

struct Entry {
    @offset u32 offset;
    @length u32 size;
}

struct File {
    Entry entry at(table_offset + index() * 8);
    name = "file " ~ index();
    u8[entry.size] data;
}

// File, unless it's behind the cursor.
inline struct Slot {
    if (table[index()].offset >= here()) {
        u8[table[index()].offset - here()] gap;
        File file;
    }
}

@count u32 count;
@offset u32 table_offset;
Entry[count] table at(table_offset);  // values only
Slot[count] slots;
u8[table_offset - here()] gap;
Entry[count] entries;                 // the same table, in color
```

`File` reads its entry again as `entry`, which is shorter than writing
`table[index()]` each time. Both work. Files are only shown when the table lists
them in file order, others stay in a `gap`. `assets/structures/elf.vds` does
this for sections.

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

UTF-16 works the same way with `char16`, where `find` counts characters and only
matches on one:

```d
char16[find(`u16:0`) + 1] name;    // NUL included
```

`until` can't end these arrays or a `u8` one, because each is one field.

## Limits

- **Forward only.** The cursor only moves ahead. [`at`](#reading-elsewhere)
  reads values anywhere, but only fields at the cursor get a color. Contents a
  table lists out of file order can't all be shown.
- **Edits** reparse from the first field that read past the edited byte. A table
  read with `at` near the end of the file makes most edits reparse from there.
- `find` patterns are at most 8 bytes, the look-ahead the incremental parser
  allows. A search scans at most to the end of the enclosing region,
  or `MAX` bytes when given.
- The overlay shows 8 levels of nesting. Deeper containers are flattened into
  the eighth level, and their fields still show.
- Comparing or naming from a field reads at most 64 KiB of it.
- `detect` patterns see the first 64 bytes of the file. For `detect` conditions,
  a script may read 256 KiB, each statement and array element counting as 64
  bytes on top. Past that it isn't detected. Skipping bytes with a `u8[n]`
  field reads nothing.

## Grammar

```
script      = header { import | detect | enum | flags | struct | statement }
library     = { import | enum | flags | struct }
header      = "structure" STRING ":" order ";"
import      = "import" STRING ";"
detect      = "detect" PATTERN { "|" PATTERN } ";"
condition   = "detect" expr ";"
order       = "le" | "be"
enum        = "enum" IDENT [ ":" IDENT ] "{" [ member { "," member } [ "," ] ] "}"
member      = IDENT [ "=" [ "-" ] INTEGER ]
flags       = "flags" IDENT [ ":" IDENT ] "{" [ bits { "," bits } [ "," ] ] "}"
bits        = IDENT "=" INTEGER
struct      = [ "inline" ] ( "struct" | "union" ) IDENT
              [ "(" IDENT { "," IDENT } ")" ]
              [ "within" "(" expr ")" ] "{" { statement } "}"

statement   = field | block | if | switch | assign | condition
block       = "{" { statement } "}"
if          = "if" "(" expr ")" statement [ "else" statement ]
switch      = "switch" "(" expr ")" "{" { case } "}"
case        = ( "case" expr { "," expr } | "default" ) ":" { statement }
assign      = ( "name" | "order" ) "=" expr ";"
field       = { "@" IDENT } [ order ] IDENT [ ":" IDENT ] [ "(" expr { "," expr } ")" ]
              [ "[" [ expr ] "]" ] IDENT [ check ]
              { "within" "(" expr ")" | "until" "(" expr ")"
              | "at" "(" expr ")" } ";"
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
postfix     = primary { "." IDENT | "[" expr "]" }
primary     = INTEGER | FLOAT | STRING | CHAR | PATTERN | "$" | "(" expr ")"
            | "true" | "false" | "le" | "be" | "here" "(" ")" | "last" "(" ")"
            | "index" "(" ")"
            | "peek" "!" ( IDENT | "(" IDENT [ "[" expr "]" ] ")" )
            | "peek" "(" PATTERN ")" | "find" "(" PATTERN { "," PATTERN } [ "," expr ] ")"
            | IDENT "(" expr ")" | IDENT
```
