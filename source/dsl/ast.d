/// Structure script syntax tree, as the parser makes it and the runner reads it.
/// Authors: dd86k <dd@dax.moe>
module dsl.ast;

import patterns : Pattern;

import structure : StructureOrder, StructureRole, StructureType;

/// Operator of a unary or binary expression.
enum Op : ubyte
{
    neg, not, compl,
    add, sub, mul, div, mod, cat,
    and, or, xor, shl, shr,
    eq, ne, lt, le, gt, ge,
    andand, oror,
    in_, notin,
}

/// Expression kind.
enum ExprKind : ubyte
{
    integer,
    floating,
    string_,
    pattern,
    boolean,
    order,     // le, be
    ident,
    member,    // a.name
    index,     // a[b]
    unary,
    binary,
    cond,      // a ? b : c
    here,      // cursor
    dollar,    // bytes left in the enclosing scope
    last,      // newest element, in until
    element,   // index(), number of the current element
    peek,      // peek!T, peek!(T[N]), peek(PATTERN)
    find,      // find(pattern, ..., max)
    convert,   // Enum(a)
}

/// ddhx pattern literal, encoded once per byte order.
final class ScriptPattern
{
    /// Text between the backticks.
    string text;
    /// Encoded little- and big-endian (scalars differ, bytes don't).
    Pattern little, big;
    /// Match length in bytes, the same in both orders.
    size_t length;
    /// Bytes of it with one possible value.
    size_t fixed;
}

/// Expression node.
final class Expr
{
    /// Kind.
    ExprKind kind;
    /// Position, for errors.
    uint line, col;
    /// Integer or boolean value.
    long value;
    /// Floating value.
    double real_;
    /// String contents, identifier, or member name.
    string text;
    /// Pattern literal, or the one peek(PATTERN) matches.
    ScriptPattern pat;
    /// Patterns find looks for, nearest match wins.
    ScriptPattern[] pats;
    /// Operator.
    Op op;
    /// Operands (cond: a ? b : c, member: a.text, index: a[b], peek!(T[a]): byte
    /// count, find: most bytes to scan, or null).
    Expr a, b, c;
    /// Right side of `in`.
    Expr[] list;
    /// Type read by peek, the enum of Enum(a) or a folded Enum.member, or the
    /// character type find counts in, inside `char16[...]`.
    TypeRef type;
    /// Order literal, or for find the one its patterns are read in, none for
    /// the order in force.
    StructureOrder order;
}

/// Type kind of a field.
enum TypeKind : ubyte
{
    scalar,
    char_,
    enum_,
    struct_,
}

/// Field type, resolved after parsing.
struct TypeRef
{
    /// Kind.
    TypeKind kind;
    /// Number type, the enum's base, or the character's unsigned number.
    StructureType scalar;
    /// Name as written.
    string name;
    /// Enum or struct, once resolved.
    EnumDef enumDef;
    /// Ditto.
    StructDef structDef;
    /// Number type the field gives its enum, as in `Kind : u8 k;`, or none.
    StructureType width;
}

/// enum or flags declaration.
final class EnumDef
{
    /// Name.
    string name;
    /// File it's declared in, as the importing script wrote it.
    string file;
    /// Position, for errors.
    uint line, col;
    /// Base integer type.
    StructureType base;
    /// Member values.
    long[string] members;
    /// Member names by value, the first declared wins.
    string[long] names;
    /// Whether it is flags: values are bits, any number of them set.
    bool flags;
    /// Member values of flags, in declared order.
    long[] bits;
}

/// struct or union declaration.
final class StructDef
{
    /// Name.
    string name;
    /// Statements run per instance.
    Stmt[] body;
    /// Field declarations anywhere in the body, by name, one per branch.
    Stmt[][string] declared;
    /// Position, for errors.
    uint line, col;
    /// File it's declared in, as the importing script wrote it.
    string file;
    /// Whether its fields go straight into the container holding it, with no
    /// container of its own, like a C anonymous struct.
    bool inline;
    /// Whether it is a union: each statement reads from its start.
    bool union_;
    /// Names of the values each use gives it. In `declared` too, with no Stmt.
    string[] params;
    /// within(n) for every instance, or null. A within on the field wins.
    Expr within;
}

/// Statement kind.
enum StmtKind : ubyte
{
    field,
    name,   // name = expr
    order,  // order = expr
    detect, // detect expr
    if_,
    switch_,
    block,
}

/// switch case: values, or default when empty.
struct Case
{
    /// Values matched, empty for default.
    Expr[] values;
    /// Statements run on a match.
    Stmt[] body;
}

/// Statement node.
final class Stmt
{
    /// Kind.
    StmtKind kind;
    /// Position, for errors.
    uint line, col;
    /// File it's declared in, as the importing script wrote it, set for fields.
    string file;
    /// Index in Script.fields for a field, else -1. Spans carry it as origin.
    int id = -1;

    /// Field role, none for the type's default.
    StructureRole role;
    /// Field order override, none to inherit.
    StructureOrder order;
    /// Field type.
    TypeRef type;
    /// Values for the struct's parameters.
    Expr[] args;
    /// Whether the field is an array, counted by `count` or open if null.
    bool array;
    /// Ditto.
    Expr count;
    /// Field name as declared, and as shown (`_` as a space).
    string name, display;
    /// Check on the field value, with the field as left side.
    Expr check;
    /// within(n) and until(cond), or null.
    Expr within, until;
    /// at(offset): read there for the value alone, or null.
    Expr at;
    /// Whether some expression indexes the array, so its elements are kept.
    bool indexed;

    /// Assigned value, detect condition, or if/switch subject.
    Expr value;
    /// if branches.
    Stmt then, else_;
    /// switch cases.
    Case[] cases;
    /// Block statements.
    Stmt[] body;
}

/// import statement.
struct ImportDecl
{
    /// Path as written, relative to the importing file.
    string path;
    /// Position, for errors.
    uint line, col;
}

/// Compiled structure script, or a library: no header, a null name, only
/// imports and declarations.
final class Script
{
    /// Format name, for the status bar and tab, null for a library.
    string name;
    /// File it came from, for messages.
    string file;
    /// Full path of that file, null for shipped and unsaved scripts.
    string path;
    /// Byte order of the whole file, none to follow the document.
    StructureOrder order;
    /// Patterns the opening bytes must match one of.
    ScriptPattern[] detect;
    /// Top-level statements up to the last one holding a detect condition.
    size_t probed;
    /// Declarations.
    EnumDef[string] enums;
    /// Ditto.
    StructDef[string] structs;
    /// Top-level statements.
    Stmt[] top;
    /// Field declarations at top level, by name, one per branch.
    Stmt[][string] declared;
    /// Field statements of the script and its imports, by Stmt.id.
    Stmt[] fields;
    /// import statements.
    ImportDecl[] imports;
    /// Full paths of the files its compile tried to import.
    string[] files;
    /// Whether another script imports this one: its structs can't read its
    /// top-level fields.
    bool imported;

    /// Whether it says which files it's for, else it's only picked by hand.
    bool detects() const
    {
        return detect.length > 0 || probed > 0;
    }
}
