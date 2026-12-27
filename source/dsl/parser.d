/// Structure script parser: tokens to a checked Script.
///
/// Names are checked here so the runner never meets an unknown one: each struct
/// sees its own fields (declared in any branch) and the top-level ones.
///
/// Imports are compiled on their own, then their types join the importing
/// script. Their structs don't see the importer's fields, nor their own file's
/// top-level ones, which don't run.
/// Authors: dd86k <dd@dax.moe>
module dsl.parser;

import std.algorithm.comparison : max;
import std.algorithm.iteration : map;
import std.algorithm.searching : canFind;
import std.algorithm.sorting : sort;
import std.array : replace;
import std.file : exists, readText;
import std.format : format;
import std.path : absolutePath, baseName, buildNormalizedPath, dirName;
import std.system : Endian;

import dsl.ast;
import dsl.lexer;
import search : Needle, search_parse, search_pattern, SEARCH_ANY, SEARCH_RANGE, SEARCH_RANGE_TAIL, SEARCH_RUN;
import structure : structure_type_size, StructureOrder, StructureRole, StructureType, STRUCTURE_LOOKAHEAD;

/// Compile script `src` read from `file` in folder `dir`, which imports are
/// relative to. A file without a structure header compiles as a library, with
/// a null name. Throws ScriptError, at the import line for an imported file.
Script dsl_compile(string src, string file = null, string dir = null)
{
    string[] files;
    return dsl_compile(src, file, dir, files);
}

/// Ditto, `files` getting the full path of every file it tried to import,
/// even if it fails.
Script dsl_compile(string src, string file, string dir, ref string[] files)
{
    Linker l;
    scope (exit)
        files = l.files;
    Script s = compile(src, file, dir, l, false);
    s.files = l.files;
    number(s);
    return s;
}

/// Give every field statement of `s` and its imports an id and its file.
private void number(Script s)
{
    /// Number the fields in `stmts`, declared in `file`.
    void walk(Stmt[] stmts, string file)
    {
        foreach (Stmt st; stmts)
        {
            if (st is null)
                continue;
            final switch (st.kind)
            {
            case StmtKind.field:
                st.file = file;
                st.id = cast(int) s.fields.length;
                s.fields ~= st;
                break;
            case StmtKind.name, StmtKind.order, StmtKind.detect:
                break;
            case StmtKind.if_:
                walk([ st.then, st.else_ ], file);
                break;
            case StmtKind.switch_:
                foreach (ref Case c; st.cases)
                    walk(c.body, file);
                break;
            case StmtKind.block:
                walk(st.body, file);
                break;
            }
        }
    }

    walk(s.top, s.file);
    foreach (string name; s.structs.keys.sort)
        walk(s.structs[name].body, s.structs[name].file);
}

/// Imports of one compile.
private struct Linker
{
    Script[string] done; /// compiled imports by full path
    string[] chain;      /// full paths being compiled, outermost first
    string[] files;      /// full paths tried, in order
}

/// Compile `src` from `file` in `dir` with its imports, `imported` if another
/// script imports it.
private Script compile(string src, string file, string dir, ref Linker l, bool imported)
{
    string self = dir && file ? absolutePath(buildNormalizedPath(dir, file)) : null;
    if (self)
        l.chain ~= self;
    scope (exit)
        if (self)
            l.chain.length -= 1;

    Parser p;
    p.toks = dsl_lex(src);
    Script s = p.script();
    s.file = file;
    s.imported = imported;
    StructDef[] own;
    foreach (StructDef d; s.structs)
    {
        d.file = file;
        own ~= d;
    }
    foreach (EnumDef e; s.enums)
        e.file = file;

    foreach (ref const(ImportDecl) im; s.imports)
        merge(s, link(im, dir, l), im);
    resolve(s, own);
    return s;
}

/// Script `im` names, from `dir`, compiled once per compile.
private Script link(ref const(ImportDecl) im, string dir, ref Linker l)
{
    if (dir is null)
        failAt(im.line, im.col, "no folder to import from");
    string path = absolutePath(buildNormalizedPath(dir, im.path));
    foreach (size_t i, string c; l.chain)
    {
        if (c == path)
            failAt(im.line, im.col, format("import cycle: %-(%s -> %) -> %s",
                l.chain[i .. $].map!baseName, baseName(path)));
    }
    if (Script* got = path in l.done)
        return *got;

    l.files ~= path;
    if (exists(path) == false)
        failAt(im.line, im.col, format("%s not found", im.path));
    string text;
    try
        text = readText(path);
    catch (Exception e)
        failAt(im.line, im.col, e.msg);

    Script lib;
    try
        lib = compile(text, im.path, dirName(path), l, true);
    catch (ScriptError e)
    {
        failAt(im.line, im.col, e.line
            ? format("%s:%u:%u: %s", im.path, e.line, e.col, e.msg)
            : format("%s: %s", im.path, e.msg));
    }
    l.done[path] = lib;
    return lib;
}

/// Add the types of `lib` to `s`, failing at `im` on a name both declare.
private void merge(Script s, Script lib, ref const(ImportDecl) im)
{
    /// Fail if `s` has `name` other than `same`, declared in `file` at `line`.
    void clash(string name, Object same, string file, uint line)
    {
        string there;
        uint at;
        if (EnumDef* e = name in s.enums)
        {
            if (*e is same)
                return;
            there = e.file;
            at = e.line;
        }
        else if (StructDef* d = name in s.structs)
        {
            if (*d is same)
                return;
            there = d.file;
            at = d.line;
        }
        else
            return;
        failAt(im.line, im.col, format("'%s' is declared in both %s:%u and %s:%u",
            name, there ? there : "this script", at, file, line));
    }

    foreach (string name, EnumDef e; lib.enums)
    {
        clash(name, e, e.file, e.line);
        s.enums[name] = e;
    }
    foreach (string name, StructDef d; lib.structs)
    {
        clash(name, d, d.file, d.line);
        s.structs[name] = d;
    }
}

/// Names a field can't take.
immutable string[] DSL_RESERVED = [
    "at", "be", "case", "default", "else", "enum", "false", "if", "in", "inline", "le",
    "structure", "struct", "switch", "true", "union", "until", "within",
];

/// Number type named `name`, or none.
private StructureType scalarType(string name)
{
    switch (name)
    {
    case "u8":  return StructureType.u8;
    case "u16": return StructureType.u16;
    case "u32": return StructureType.u32;
    case "u64": return StructureType.u64;
    case "i8":  return StructureType.i8;
    case "i16": return StructureType.i16;
    case "i32": return StructureType.i32;
    case "i64": return StructureType.i64;
    case "f32": return StructureType.f32;
    case "f64": return StructureType.f64;
    default:    return StructureType.none;
    }
}

/// Integer type named `name`, or none.
private StructureType integerType(string name)
{
    StructureType type = scalarType(name);
    return type == StructureType.f32 || type == StructureType.f64 ? StructureType.none : type;
}

/// Number a character of type `name` is stored as, or none.
private StructureType charType(string name)
{
    switch (name)
    {
    case "char":   return StructureType.u8;
    case "char16": return StructureType.u16;
    case "char32": return StructureType.u32;
    default:       return StructureType.none;
    }
}

/// Built-in type named `name`, or one of kind `other` to resolve later.
private TypeRef builtinType(string name, TypeKind other)
{
    StructureType number = scalarType(name);
    if (number != StructureType.none)
        return TypeRef(TypeKind.scalar, number, name);
    StructureType character = charType(name);
    return TypeRef(character != StructureType.none ? TypeKind.char_ : other, character, name);
}

/// Field role a script names after `@`, with what it is for.
struct DslRole
{
    string name;        /// name after `@`
    StructureRole role; /// role it gives the field
    string about;       /// what the role is for, as in the guide
}

/// Every field role, in guide order.
immutable DslRole[] DSL_ROLES = [
    DslRole("magic",     StructureRole.magic,     "signatures and type tags"),
    DslRole("version",   StructureRole.version_,  "format and layout versions"),
    DslRole("length",    StructureRole.length,    "sizes in bytes"),
    DslRole("offset",    StructureRole.offset,    "positions in the file"),
    DslRole("count",     StructureRole.count,     "numbers of items"),
    DslRole("flags",     StructureRole.flags,     "bit fields, modes, enum values"),
    DslRole("scalar",    StructureRole.scalar,    "plain numbers"),
    DslRole("text",      StructureRole.text,      "text"),
    DslRole("timestamp", StructureRole.timestamp, "dates and times"),
    DslRole("checksum",  StructureRole.checksum,  "CRCs and hashes"),
    DslRole("reserved",  StructureRole.reserved,  "padding and unused bytes"),
    DslRole("data",      StructureRole.data,      "payload bytes"),
];

/// Built-in a script calls, with what it gives.
struct DslBuiltin
{
    string name;   /// name before the call
    string shown;  /// call as listed ("peek!T")
    string insert; /// text completion puts in, the caret after it
    string about;  /// what it gives, as in the guide
}

/// Every built-in, in guide order.
immutable DslBuiltin[] DSL_BUILTINS = [
    DslBuiltin("here", "here()", "here()", "current offset in the file"),
    DslBuiltin("peek", "peek!T", "peek!", "number at the cursor, not moving it"),
    DslBuiltin("peek", "peek(PATTERN)", "peek(", "whether the bytes at the cursor match"),
    DslBuiltin("find", "find(PATTERN, ..., MAX)", "find(", "distance to the nearest match"),
    DslBuiltin("last", "last()", "last()", "newest element, in until (...)"),
    DslBuiltin("index", "index()", "index()", "number of the current array element"),
];

/// Role named `name`, or none (not a field role).
private StructureRole roleNamed(string name)
{
    foreach (ref immutable DslRole r; DSL_ROLES)
    {
        if (r.name == name)
            return r.role;
    }
    return StructureRole.none;
}

unittest
{
    // Every field role, once each.
    foreach (StructureRole role; StructureRole.magic .. cast(StructureRole)(StructureRole.max + 1))
    {
        size_t n;
        foreach (ref immutable DslRole r; DSL_ROLES)
            n += r.role == role;
        assert(n == 1);
    }
    assert(DSL_ROLES.length == StructureRole.max - StructureRole.magic + 1);
}

/// Recursive descent over a token array.
private struct Parser
{
    Token[] toks;
    size_t pos;
    bool elements; // in a struct or an until condition, where index() works
    bool probes; // the top-level statement being read holds a detect condition
    TypeRef counted; // type of the char array whose size is being read
    StructureOrder countedOrder; // its le or be prefix

    /// Current token.
    ref Token cur() return
    {
        return toks[pos];
    }

    /// Token `n` past the current one, or the end token.
    ref Token ahead(size_t n) return
    {
        return toks[pos + n < toks.length ? pos + n : toks.length - 1];
    }

    /// Throw at `t`.
    noreturn fail(ref const(Token) t, string msg)
    {
        throw new ScriptError(msg, t.line, t.col);
    }

    /// Whether the current token is `kind`.
    bool at(Tok kind)
    {
        return cur.kind == kind;
    }

    /// Whether the current token is identifier `word`.
    bool atWord(string word)
    {
        return cur.kind == Tok.ident && cur.text == word;
    }

    /// Whether `!in` is next.
    bool atNotIn()
    {
        return at(Tok.not) && ahead(1).kind == Tok.ident && ahead(1).text == "in";
    }

    /// Take the current token if it's `kind`.
    bool take(Tok kind)
    {
        if (cur.kind != kind)
            return false;
        ++pos;
        return true;
    }

    /// Take identifier `word` if current.
    bool takeWord(string word)
    {
        if (atWord(word) == false)
            return false;
        ++pos;
        return true;
    }

    /// Take a token of `kind` or fail.
    Token expect(Tok kind)
    {
        if (cur.kind != kind)
            fail(cur, format("expected '%s', got '%s'", TOK_TEXT[kind], describe(cur)));
        return toks[pos++];
    }

    /// Take identifier `word` or fail.
    void expectWord(string word)
    {
        if (takeWord(word) == false)
            fail(cur, format("expected '%s', got '%s'", word, describe(cur)));
    }

    /// Token as shown in messages.
    static string describe(ref const(Token) t)
    {
        return t.kind == Tok.ident ? t.text : TOK_TEXT[t.kind];
    }

    /// Whole script: header, then imports, declarations and statements. A
    /// library has no header and no statements.
    Script script()
    {
        Script s = new Script;

        if (takeWord("structure"))
        {
            s.name = expect(Tok.string_).text;
            if (s.name.length == 0)
                fail(toks[pos - 1], "empty structure name");
            if (take(Tok.colon) == false)
                fail(cur, "a script needs a byte order: structure \"" ~ s.name ~ "\" : le; (or be)");
            s.order = orderWord();
            expect(Tok.semicolon);
        }

        while (at(Tok.end) == false)
        {
            if (takeWord("import"))
            {
                Token t = expect(Tok.string_);
                if (t.text.length == 0)
                    fail(t, "empty import path");
                s.imports ~= ImportDecl(t.text, t.line, t.col);
                expect(Tok.semicolon);
            }
            else if (s.name is null && atWord("enum") == false && atFlags() == false &&
                atWord("struct") == false && atWord("union") == false && atWord("inline") == false)
                fail(cur, atWord("structure")
                    ? "the structure header goes first"
                    : "a script starts with: structure \"Name\" : le; " ~
                        "(a library holds only import, enum, flags, struct and union)");
            else if (atSignature())
            {
                ++pos;
                do
                    s.detect ~= pattern(expect(Tok.pattern));
                while (take(Tok.pipe));
                expect(Tok.semicolon);
            }
            else if (atWord("enum") || atFlags())
                enumDecl(s);
            else if (atWord("struct") || atWord("union"))
                structDecl(s, false);
            else if (takeWord("inline"))
            {
                if (atWord("struct") == false && atWord("union") == false)
                    fail(cur, "inline goes before struct or union");
                structDecl(s, true);
            }
            else if (atWord("structure"))
                fail(cur, "one structure per script");
            else
            {
                probes = false;
                s.top ~= statement();
                if (probes)
                    s.probed = s.top.length;
            }
        }
        return s;
    }

    /// Whether a detect of the opening bytes is next, patterns alone.
    bool atSignature()
    {
        return atWord("detect") && ahead(1).kind == Tok.pattern &&
            (ahead(2).kind == Tok.pipe || ahead(2).kind == Tok.semicolon);
    }

    /// `le` or `be`.
    StructureOrder orderWord()
    {
        if (takeWord("le"))
            return StructureOrder.little;
        if (takeWord("be"))
            return StructureOrder.big;
        fail(cur, format("expected 'le' or 'be', got '%s'", describe(cur)));
    }

    /// Pattern literal from `t`, encoded in both orders.
    ScriptPattern pattern(Token t)
    {
        ScriptPattern p = new ScriptPattern;
        p.text = t.text;

        Needle needle;
        if (search_parse(t.text, needle, Endian.littleEndian) == false)
            fail(t, format("not a ddhx pattern: `%s` (needs a prefix like x: or utf8:)", t.text));
        foreach (ushort element; needle.data[0 .. needle.length])
        {
            if (element == SEARCH_RUN)
                fail(t, "'*' has no fixed length, use ? per byte");
            p.fixed += element != SEARCH_ANY && element != SEARCH_RANGE && element != SEARCH_RANGE_TAIL;
        }
        p.little = search_pattern(needle);
        search_parse(t.text, needle, Endian.bigEndian);
        p.big = search_pattern(needle);
        p.length = p.little.data.length;
        return p;
    }

    /// Whether a flags declaration is next. Fields may be named flags.
    bool atFlags()
    {
        return atWord("flags") && ahead(1).kind == Tok.ident &&
            (ahead(2).kind == Tok.colon || ahead(2).kind == Tok.lbrace);
    }

    /// enum Name [: type] { a, b = 2, } or flags Name [: type] { a = 1, b = 2, }
    void enumDecl(Script s)
    {
        bool flags = atWord("flags");
        ++pos;
        Token nameTok = expect(Tok.ident);
        checkTypeName(s, nameTok);

        EnumDef e = new EnumDef;
        e.name = nameTok.text;
        e.flags = flags;
        e.line = nameTok.line;
        e.col = nameTok.col;
        e.base = StructureType.u32;
        if (take(Tok.colon))
        {
            Token t = expect(Tok.ident);
            e.base = integerType(t.text);
            if (e.base == StructureType.none)
                fail(t, format("%s base is an integer type", flags ? "a flags" : "an enum's"));
            if (flags && t.text[0] == 'i')
                fail(t, format("flags are unsigned, use u%s", t.text[1 .. $]));
        }

        expect(Tok.lbrace);
        long next;
        while (take(Tok.rbrace) == false)
        {
            Token m = expect(Tok.ident);
            if (m.text in e.members)
                fail(m, format("'%s' is already in %s", m.text, e.name));
            if (flags)
            {
                if (at(Tok.assign) == false)
                    fail(cur, format("flags need their bits written out, like %s = 0x1", m.text));
                ++pos;
                Token v = expect(Tok.integer);
                next = v.value;
                size_t width = structure_type_size(e.base) * 8;
                if (width < 64 && cast(ulong) next >> width)
                    fail(v, format("doesn't fit in %s bits", width));
                e.bits ~= next;
            }
            else if (take(Tok.assign))
            {
                bool negative = take(Tok.minus);
                Token v = expect(Tok.integer);
                next = negative ? -v.value : v.value;
            }
            e.members[m.text] = next;
            e.names.require(next, m.text);
            ++next;
            if (take(Tok.comma) == false)
            {
                expect(Tok.rbrace);
                break;
            }
        }
        s.enums[e.name] = e;
    }

    /// struct or union Name { statements }, after `inline` if `inline`.
    void structDecl(Script s, bool inline)
    {
        string kind = cur.text;
        ++pos;
        Token nameTok = expect(Tok.ident);
        checkTypeName(s, nameTok);

        StructDef d = new StructDef;
        d.name = nameTok.text;
        d.inline = inline;
        d.union_ = kind == "union";
        d.line = nameTok.line;
        d.col = nameTok.col;
        if (take(Tok.lparen))
        {
            do
            {
                Token p = expect(Tok.ident);
                checkFieldName(p);
                if (d.params.canFind(p.text))
                    fail(p, format("second parameter '%s'", p.text));
                d.params ~= p.text;
            }
            while (take(Tok.comma));
            expect(Tok.rparen);
        }
        elements = true;
        scope (exit)
            elements = false;
        if (takeWord("within"))
        {
            expect(Tok.lparen);
            d.within = expr();
            expect(Tok.rparen);
        }
        expect(Tok.lbrace);
        while (take(Tok.rbrace) == false)
        {
            if (at(Tok.end))
                fail(cur, format("%s %s is missing its '}'", kind, d.name));
            d.body ~= statement();
        }
        s.structs[d.name] = d;
    }

    /// Fail if `t` can't name a field or parameter.
    void checkFieldName(ref const(Token) t)
    {
        foreach (string word; DSL_RESERVED)
            if (t.text == word)
                fail(t, format("'%s' is reserved, pick another name", word));
    }

    /// Fail if `t` can't name a new type.
    void checkTypeName(Script s, ref const(Token) t)
    {
        if (scalarType(t.text) != StructureType.none || charType(t.text) != StructureType.none)
            fail(t, format("'%s' is a built-in type", t.text));
        if (t.text in s.enums || t.text in s.structs)
            fail(t, format("'%s' is already declared", t.text));
    }

    /// One statement.
    Stmt statement()
    {
        Token first = cur;
        Stmt st = new Stmt;
        st.line = first.line;
        st.col = first.col;

        if (take(Tok.lbrace))
        {
            st.kind = StmtKind.block;
            while (take(Tok.rbrace) == false)
            {
                if (at(Tok.end))
                    fail(first, "block is missing its '}'");
                st.body ~= statement();
            }
            return st;
        }

        if (atWord("import"))
            fail(cur, "import goes at the top level of a script");
        if (atWord("struct") || atWord("union") || atWord("inline") || atWord("enum") || atFlags())
            fail(cur, format("%s declarations go at the top level of a script",
                atWord("inline") ? "inline " ~ (toks[pos + 1].text == "union" ? "union" : "struct") :
                cur.text));

        if (takeWord("if"))
        {
            st.kind = StmtKind.if_;
            expect(Tok.lparen);
            st.value = expr();
            expect(Tok.rparen);
            st.then = statement();
            if (takeWord("else"))
                st.else_ = statement();
            return st;
        }

        if (takeWord("switch"))
        {
            st.kind = StmtKind.switch_;
            expect(Tok.lparen);
            st.value = expr();
            expect(Tok.rparen);
            expect(Tok.lbrace);
            bool sawDefault;
            while (take(Tok.rbrace) == false)
            {
                Case c;
                Token label = cur;
                if (takeWord("case"))
                {
                    do
                        c.values ~= expr();
                    while (take(Tok.comma));
                }
                else if (takeWord("default"))
                {
                    if (sawDefault)
                        fail(label, "second default");
                    sawDefault = true;
                }
                else
                    fail(cur, format("expected 'case' or 'default', got '%s'", describe(cur)));
                expect(Tok.colon);
                while (atWord("case") == false && atWord("default") == false && at(Tok.rbrace) == false)
                {
                    if (at(Tok.end))
                        fail(first, "switch is missing its '}'");
                    c.body ~= statement();
                }
                st.cases ~= c;
            }
            return st;
        }

        if (atWord("detect"))
        {
            if (elements)
                fail(cur, "detect goes at the top level of a script");
            if (atSignature())
                fail(cur, "detect tests the opening bytes outside of blocks, here use peek(`...`) or a field");
            ++pos;
            st.kind = StmtKind.detect;
            st.value = expr();
            expect(Tok.semicolon);
            probes = true;
            return st;
        }

        if (cur.kind == Tok.ident && ahead(1).kind == Tok.assign &&
            (cur.text == "name" || cur.text == "order"))
        {
            st.kind = cur.text == "name" ? StmtKind.name : StmtKind.order;
            pos += 2;
            st.value = expr();
            expect(Tok.semicolon);
            return st;
        }

        if (at(Tok.at) || (cur.kind == Tok.ident &&
            (ahead(1).kind == Tok.ident || ahead(1).kind == Tok.lbracket || ahead(1).kind == Tok.lparen ||
            ahead(1).kind == Tok.colon)))
            return field(st);

        if (cur.kind == Tok.ident && ahead(1).kind == Tok.assign)
            fail(cur, format("only name and order can be assigned, '%s' is read from the file", cur.text));
        fail(cur, format("expected a statement, got '%s'", describe(cur)));
    }

    /// Field declaration into `st`.
    Stmt field(Stmt st)
    {
        st.kind = StmtKind.field;

        while (take(Tok.at))
        {
            Token r = expect(Tok.ident);
            StructureRole role = roleNamed(r.text);
            if (role == StructureRole.none)
                fail(r, format("unknown role '@%s'", r.text));
            if (st.role != StructureRole.none)
                fail(r, "one role per field");
            st.role = role;
        }

        if ((atWord("le") || atWord("be")) && ahead(1).kind == Tok.ident)
            st.order = orderWord();

        Token typeTok = expect(Tok.ident);
        st.type = builtinType(typeTok.text, TypeKind.struct_); // or enum, see resolve
        if (take(Tok.colon))
        {
            Token t = expect(Tok.ident);
            st.type.width = integerType(t.text);
            if (st.type.width == StructureType.none)
                fail(t, format("expected an integer type, got '%s'", t.text));
            if (st.type.kind != TypeKind.struct_)
                fail(t, format("only an enum or flags takes a type, '%s' has its own", typeTok.text));
        }

        if (take(Tok.lparen))
        {
            do
                st.args ~= expr();
            while (take(Tok.comma));
            expect(Tok.rparen);
        }
        if (take(Tok.lbracket))
        {
            st.array = true;
            if (take(Tok.rbracket) == false)
            {
                if (st.type.kind == TypeKind.char_)
                {
                    counted = st.type;
                    countedOrder = st.order;
                }
                st.count = expr();
                counted = TypeRef.init;
                countedOrder = StructureOrder.none;
                expect(Tok.rbracket);
            }
        }

        Token nameTok = expect(Tok.ident);
        checkFieldName(nameTok);
        st.name = nameTok.text;
        st.display = nameTok.text.replace("_", " ");

        // Check, written with the field as its left side.
        Token checkTok = cur;
        if (at(Tok.eq) || at(Tok.ne) || atWord("in") || atNotIn())
        {
            Expr self = node(ExprKind.ident, nameTok);
            self.text = st.name;
            st.check = equality(self, true);
        }

        while (true)
        {
            Token clause = cur;
            if (takeWord("within"))
            {
                if (st.within)
                    fail(clause, "second within");
                expect(Tok.lparen);
                st.within = expr();
                expect(Tok.rparen);
            }
            else if (takeWord("until"))
            {
                if (st.until)
                    fail(clause, "second until");
                expect(Tok.lparen);
                bool outer = elements;
                elements = true;
                st.until = expr();
                elements = outer;
                expect(Tok.rparen);
            }
            else if (takeWord("at"))
            {
                if (st.at)
                    fail(clause, "second at");
                expect(Tok.lparen);
                st.at = expr();
                expect(Tok.rparen);
            }
            else
                break;
        }
        expect(Tok.semicolon);

        bool bytes = st.type.kind == TypeKind.char_ || st.type.scalar == StructureType.u8;
        if (st.until && st.array == false)
            fail(typeTok, "until needs an array, like T[] name until (...)");
        if (st.until && st.array && bytes)
            fail(typeTok, format("a %s array is one field, until can't end it", typeTok.text));
        if (st.within && st.array == false && st.type.kind != TypeKind.struct_)
            fail(typeTok, "within limits a struct or an array");
        if (st.check && st.array && bytes == false)
            fail(checkTok, "checks apply to scalars and u8/char arrays");
        return st;
    }

    /// New expression of `kind` at `t`.
    static Expr node(ExprKind kind, ref const(Token) t)
    {
        Expr e = new Expr;
        e.kind = kind;
        e.line = t.line;
        e.col = t.col;
        return e;
    }

    /// Binary node.
    static Expr binary(Op op, Expr a, Expr b, ref const(Token) t)
    {
        Expr e = node(ExprKind.binary, t);
        e.op = op;
        e.a = a;
        e.b = b;
        return e;
    }

    /// Full expression.
    Expr expr()
    {
        Expr e = oror();
        Token t = cur;
        if (take(Tok.question))
        {
            Expr c = node(ExprKind.cond, t);
            c.a = e;
            c.b = expr();
            expect(Tok.colon);
            c.c = expr();
            return c;
        }
        return e;
    }

    /// Left-associative level over `ops`, operands from `next`.
    Expr level(alias next)(const(Tok)[] toks, const(Op)[] ops)
    {
        Expr e = next();
        bool matched = true;
        while (matched)
        {
            matched = false;
            foreach (size_t i, Tok k; toks)
            {
                Token t = cur;
                if (take(k))
                {
                    e = binary(ops[i], e, next(), t);
                    matched = true;
                    break;
                }
            }
        }
        return e;
    }

    /// ||
    Expr oror() { return level!andand([ Tok.oror ], [ Op.oror ]); }
    /// &&
    Expr andand() { return level!bitor([ Tok.andand ], [ Op.andand ]); }
    /// |
    Expr bitor() { return level!bitxor([ Tok.pipe ], [ Op.or ]); }
    /// ^
    Expr bitxor() { return level!bitand([ Tok.caret ], [ Op.xor ]); }
    /// &
    Expr bitand() { return level!equalityLevel([ Tok.amp ], [ Op.and ]); }
    /// == != in !in
    Expr equalityLevel() { return equality(relational(), false); }

    /// ==, !=, in, !in after `left`. `once` for field checks.
    Expr equality(Expr left, bool once)
    {
        Expr e = left;
        while (true)
        {
            Token t = cur;
            if (take(Tok.eq))
                e = binary(Op.eq, e, relational(), t);
            else if (take(Tok.ne))
                e = binary(Op.ne, e, relational(), t);
            else if (atWord("in") || atNotIn())
            {
                bool not = take(Tok.not);
                ++pos;
                Expr x = binary(not ? Op.notin : Op.in_, e, null, t);
                expect(Tok.lbracket);
                do
                {
                    if (at(Tok.rbracket))
                        break;
                    x.list ~= expr();
                }
                while (take(Tok.comma));
                expect(Tok.rbracket);
                if (x.list.length == 0)
                    fail(t, "empty list");
                e = x;
            }
            else
                return e;
            if (once)
                return e;
        }
    }

    /// < <= > >=
    Expr relational() { return level!shift([ Tok.lt, Tok.le, Tok.gt, Tok.ge ], [ Op.lt, Op.le, Op.gt, Op.ge ]); }
    /// << >>
    Expr shift() { return level!additive([ Tok.shl, Tok.shr ], [ Op.shl, Op.shr ]); }
    /// + - ~
    Expr additive() { return level!multiplicative([ Tok.plus, Tok.minus, Tok.tilde ], [ Op.add, Op.sub, Op.cat ]); }
    /// * / %
    Expr multiplicative() { return level!unary([ Tok.star, Tok.slash, Tok.percent ], [ Op.mul, Op.div, Op.mod ]); }

    /// ! - ~ prefixes.
    Expr unary()
    {
        Token t = cur;
        Op op;
        if (take(Tok.not))
            op = Op.not;
        else if (take(Tok.minus))
            op = Op.neg;
        else if (take(Tok.tilde))
            op = Op.compl;
        else
            return postfix();
        Expr e = node(ExprKind.unary, t);
        e.op = op;
        e.a = unary();
        return e;
    }

    /// Member access and indexing.
    Expr postfix()
    {
        Expr e = primary();
        while (true)
        {
            Token t = cur;
            if (take(Tok.lbracket))
            {
                Expr x = node(ExprKind.index, t);
                x.a = e;
                x.b = expr();
                expect(Tok.rbracket);
                e = x;
                continue;
            }
            if (take(Tok.dot) == false)
                return e;
            Expr m = node(ExprKind.member, t);
            m.a = e;
            m.text = expect(Tok.ident).text;
            e = m;
        }
    }

    /// Literals, names, and built-ins.
    Expr primary()
    {
        Token t = cur;
        switch (t.kind)
        {
        case Tok.integer:
            ++pos;
            Expr e = node(ExprKind.integer, t);
            e.value = t.value;
            return e;
        case Tok.floating:
            ++pos;
            Expr e = node(ExprKind.floating, t);
            e.real_ = t.real_;
            return e;
        case Tok.string_:
            ++pos;
            Expr e = node(ExprKind.string_, t);
            e.text = t.text;
            return e;
        case Tok.pattern:
            ++pos;
            Expr e = node(ExprKind.pattern, t);
            e.pat = pattern(t);
            return e;
        case Tok.dollar:
            ++pos;
            return node(ExprKind.dollar, t);
        case Tok.lparen:
            ++pos;
            Expr e = expr();
            expect(Tok.rparen);
            return e;
        case Tok.ident:
            break;
        default:
            fail(t, format("expected a value, got '%s'", describe(t)));
        }

        ++pos;
        switch (t.text)
        {
        case "true", "false":
            Expr e = node(ExprKind.boolean, t);
            e.value = t.text == "true";
            return e;
        case "le", "be":
            Expr e = node(ExprKind.order, t);
            e.order = t.text == "le" ? StructureOrder.little : StructureOrder.big;
            return e;
        default:
            break;
        }

        // Built-ins read as calls, so a field may share their name.
        if (at(Tok.lparen) || (t.text == "peek" && at(Tok.not) && atNotIn() == false))
            return builtin(t);
        Expr e = node(ExprKind.ident, t);
        e.text = t.text;
        return e;
    }

    /// Built-in call named by `t`, its name taken.
    Expr builtin(Token t)
    {
        switch (t.text)
        {
        case "here":
            expect(Tok.lparen);
            expect(Tok.rparen);
            return node(ExprKind.here, t);
        case "last":
            expect(Tok.lparen);
            expect(Tok.rparen);
            return node(ExprKind.last, t);
        case "index":
            expect(Tok.lparen);
            expect(Tok.rparen);
            if (elements == false)
                fail(t, "index() is the current array element's number, use it in a struct or until (...)");
            return node(ExprKind.element, t);
        case "peek":
            Expr e = node(ExprKind.peek, t);
            if (take(Tok.lparen))
            {
                Token p = expect(Tok.pattern);
                e.pat = pattern(p);
                if (e.pat.length > STRUCTURE_LOOKAHEAD)
                    fail(p, format("peek patterns are at most %s bytes", STRUCTURE_LOOKAHEAD));
                expect(Tok.rparen);
                return e;
            }
            expect(Tok.not);
            bool paren = take(Tok.lparen);
            Token ty = expect(Tok.ident);
            e.type = builtinType(ty.text, TypeKind.enum_);
            if (paren && take(Tok.lbracket))
            {
                if (e.type.kind != TypeKind.char_ && e.type.scalar != StructureType.u8)
                    fail(ty, format("peek reads char or u8 arrays, not '%s'", ty.text));
                e.a = expr();
                expect(Tok.rbracket);
            }
            if (paren)
                expect(Tok.rparen);
            return e;
        case "find":
            Expr e = node(ExprKind.find, t);
            e.type = counted;
            e.order = countedOrder;
            size_t width = max(structure_type_size(counted.scalar), 1);
            expect(Tok.lparen);
            do
            {
                if (e.pats.length && at(Tok.pattern) == false)
                {
                    e.a = expr();
                    break;
                }
                Token p = expect(Tok.pattern);
                e.pats ~= pattern(p);
                if (e.pats[$ - 1].length > STRUCTURE_LOOKAHEAD)
                    fail(p, format("find patterns are at most %s bytes", STRUCTURE_LOOKAHEAD));
                if (e.pats[$ - 1].length % width)
                    fail(p, format("%s[...] looks for whole characters, %s bytes each, like `u%s:0`",
                        counted.name, width, width * 8));
            }
            while (take(Tok.comma));
            expect(Tok.rparen);
            return e;
        default:
            // Enums may be declared further down, see checkExpr.
            Expr e = node(ExprKind.convert, t);
            e.type.name = t.text;
            expect(Tok.lparen);
            if (at(Tok.rparen))
                failCall(t.line, t.col, t.text);
            e.a = expr();
            if (at(Tok.comma))
                failCall(t.line, t.col, t.text);
            expect(Tok.rparen);
            return e;
        }
    }
}

/// Resolve type names, fold enum members, and check every name is declared
/// and every comparison is between values that compare, over the top level
/// and the structs `own` declares.
private void resolve(Script s, StructDef[] own)
{
    foreach (Stmt st; s.top)
        collect(s, st, s.declared);
    foreach (StructDef d; own)
        foreach (Stmt st; d.body)
            collect(s, st, d.declared);
    foreach (StructDef d; own)
        foreach (string p; d.params)
        {
            if (Stmt[]* same = p in d.declared)
                failAt((*same)[0].line, (*same)[0].col, format("'%s' is a parameter of %s already", p, d.name));
            d.declared[p] = null;
        }

    foreach (Stmt st; s.top)
        check(s, st, s.declared, null, null);
    foreach (StructDef d; own)
        foreach (Stmt st; d.body)
            check(s, st, d.declared, s.imported ? null : s.declared, d);
    foreach (StructDef d; own)
    {
        Stmt[][string] params;
        foreach (string p; d.params)
            params[p] = null;
        unread(d.within, d);
        checkExpr(s, d.within, params, s.imported ? null : s.declared, null);
    }
}

/// Fail if `e`, the within() of struct `d`, reads one of its fields, unread
/// at that point.
private void unread(Expr e, StructDef d)
{
    if (e is null)
        return;
    if (e.kind == ExprKind.ident && e.text in d.declared && d.params.canFind(e.text) == false)
        failAt(e.line, e.col, format("'%s' isn't read yet, %s's within runs before its fields",
            e.text, d.name));
    unread(e.a, d);
    unread(e.b, d);
    unread(e.c, d);
    foreach (Expr x; e.list)
        unread(x, d);
}

/// Throw at `line`:`col`.
private noreturn failAt(uint line, uint col, string msg)
{
    throw new ScriptError(msg, line, col);
}

/// Add fields declared by `st` and its branches to `names`, resolving their
/// types.
private void collect(Script s, Stmt st, ref Stmt[][string] names)
{
    final switch (st.kind)
    {
    case StmtKind.field:
        if (st.type.kind == TypeKind.struct_)
        {
            if (StructDef* d = st.type.name in s.structs)
            {
                if (st.type.width != StructureType.none)
                    failAt(st.line, st.col, format("only an enum or flags takes a type, '%s' is a %s", d.name,
                        d.union_ ? "union" : "struct"));
                st.type.structDef = *d;
            }
            else if (EnumDef* e = st.type.name in s.enums)
            {
                st.type.kind = TypeKind.enum_;
                st.type.enumDef = *e;
                st.type.scalar = st.type.width != StructureType.none ? st.type.width : e.base;
                if (e.flags && [ StructureType.i8, StructureType.i16, StructureType.i32,
                    StructureType.i64 ].canFind(st.type.scalar))
                    failAt(st.line, st.col, "flags are unsigned, use a u type");
            }
            else
                failAt(st.line, st.col, format("unknown type '%s'", st.type.name));
        }
        names[st.name] ~= st;
        break;
    case StmtKind.if_:
        collect(s, st.then, names);
        if (st.else_)
            collect(s, st.else_, names);
        break;
    case StmtKind.switch_:
        foreach (ref Case c; st.cases)
            foreach (Stmt inner; c.body)
                collect(s, inner, names);
        break;
    case StmtKind.block:
        foreach (Stmt inner; st.body)
            collect(s, inner, names);
        break;
    case StmtKind.name, StmtKind.order, StmtKind.detect:
        break;
    }
}

/// Check `st` with fields `own`, and `outer`, the top level, in the body of
/// struct `d`, null at the top level.
private void check(Script s, Stmt st, ref Stmt[][string] own, Stmt[][string] outer, StructDef d)
{
    final switch (st.kind)
    {
    case StmtKind.field:
        if (st.type.kind == TypeKind.struct_ && st.role != StructureRole.none)
            failAt(st.line, st.col, "a struct field has no role, its fields do");
        if (st.type.kind == TypeKind.struct_ && st.check)
            failAt(st.line, st.col, "a struct field can't be checked, check its fields");
        if (st.type.kind != TypeKind.struct_ && st.array == false && st.within)
            failAt(st.line, st.col, "within limits a struct or an array");
        checkArgs(s, st, own, outer);
        checkExpr(s, st.count, own, outer, null);
        checkExpr(s, st.check, own, outer, null);
        checkExpr(s, st.within, own, outer, null);
        checkExpr(s, st.at, own, outer, null);
        checkExpr(s, st.until, own, outer, st);
        break;
    case StmtKind.name:
        if (d is null)
            failAt(st.line, st.col, "name = names a struct instance, use it inside one");
        if (d.inline)
            failAt(st.line, st.col, format("name = names a container, inline %s %s has none",
                d.union_ ? "union" : "struct", d.name));
        checkExpr(s, st.value, own, outer, null);
        break;
    case StmtKind.order, StmtKind.detect:
        checkExpr(s, st.value, own, outer, null);
        break;
    case StmtKind.if_:
        checkExpr(s, st.value, own, outer, null);
        check(s, st.then, own, outer, d);
        if (st.else_)
            check(s, st.else_, own, outer, d);
        break;
    case StmtKind.switch_:
        checkExpr(s, st.value, own, outer, null);
        Static subject = staticOf(st.value, own, outer, null);
        foreach (ref Case c; st.cases)
        {
            foreach (Expr v; c.values)
            {
                checkExpr(s, v, own, outer, null);
                comparable(st.value, subject, v, staticOf(v, own, outer, null));
            }
            foreach (Stmt inner; c.body)
                check(s, inner, own, outer, d);
        }
        break;
    case StmtKind.block:
        foreach (Stmt inner; st.body)
            check(s, inner, own, outer, d);
        break;
    }
}

/// Check the values field `st` gives its struct. Arrays in them keep their
/// elements, as the struct may index them.
private void checkArgs(Script s, Stmt st, ref Stmt[][string] own, Stmt[][string] outer)
{
    if (st.type.kind != TypeKind.struct_)
    {
        if (st.args.length)
            failAt(st.line, st.col, format("only structs take values, not %s", st.type.name));
        return;
    }
    StructDef d = st.type.structDef;
    if (st.args.length != d.params.length)
        failAt(st.line, st.col, d.params.length
            ? format("%s takes (%-(%s, %)), %s given", d.name, d.params, st.args.length)
            : format("%s takes no values", d.name));
    foreach (Expr e; st.args)
    {
        checkExpr(s, e, own, outer, null);
        keep(e, own, outer, null);
        bool[StructDef] seen;
        keepAll(staticOf(e, own, outer, null).def, seen);
    }
}

/// Have every array in struct `d` and the structs in it keep its elements,
/// `seen` being those done.
private void keepAll(StructDef d, ref bool[StructDef] seen)
{
    if (d is null || d in seen)
        return;
    seen[d] = true;
    foreach (Stmt[] decls; d.declared)
        foreach (Stmt st; decls)
        {
            st.indexed = true;
            keepAll(st.type.structDef, seen);
        }
}

/// Whether `e` is a parameter or something in one, unknown until it runs.
private bool fromParam(Expr e, ref Stmt[][string] own)
{
    while (e.kind == ExprKind.member || e.kind == ExprKind.index)
        e = e.a;
    if (e.kind != ExprKind.ident)
        return false;
    Stmt[]* decls = e.text in own;
    return decls !is null && decls.length == 0;
}

/// Fail on a call to `name`, neither a built-in nor an enum or flags taking one
/// value.
private noreturn failCall(uint line, uint col, string name)
{
    failAt(line, col, format("'%s' isn't an enum, flags or a built-in, those are %-(%s %)", name,
        DSL_BUILTINS.map!(b => b.shown)));
}

/// Check names in `e`, folding `Enum.member` into integers. `last()` is allowed
/// in the until condition of array `until` only.
private void checkExpr(Script s, Expr e, ref Stmt[][string] own, Stmt[][string] outer, Stmt until)
{
    if (e is null)
        return;

    switch (e.kind)
    {
    case ExprKind.ident:
        if (e.text in own || (outer !is null && e.text in outer))
            return;
        if (e.text in s.enums)
            failAt(e.line, e.col, format("%s needs a member, like %s.name", e.text, e.text));
        if (s.imported && e.text in s.declared)
            failAt(e.line, e.col, format("'%s' is top-level, an imported struct can't read it", e.text));
        foreach (ref immutable DslBuiltin b; DSL_BUILTINS)
            if (e.text == b.name)
                failAt(e.line, e.col, format("unknown name '%s', the built-in is %s", e.text, b.shown));
        failAt(e.line, e.col, format("unknown name '%s'", e.text));
    case ExprKind.member:
        if (e.a.kind == ExprKind.ident && (e.a.text in own) is null &&
            (outer is null || (e.a.text in outer) is null))
        {
            if (EnumDef* d = e.a.text in s.enums)
            {
                long* v = e.text in d.members;
                if (v is null)
                    failAt(e.line, e.col, format("%s has no member '%s'", d.name, e.text));
                e.kind = ExprKind.integer;
                e.value = *v;
                e.type.enumDef = *d;
                e.a = null;
                return;
            }
        }
        checkExpr(s, e.a, own, outer, until);
        return;
    case ExprKind.index:
        checkExpr(s, e.a, own, outer, until);
        checkExpr(s, e.b, own, outer, until);
        Form indexed = staticOf(e.a, own, outer, until).form;
        if (indexed != Form.unknown && indexed != Form.array && indexed != Form.text)
            failAt(e.line, e.col, format("%s can't be indexed", formName(indexed)));
        if (keep(e.a, own, outer, until) == false && indexed != Form.text)
            failAt(e.line, e.col, "can't tell which array this indexes");
        return;
    case ExprKind.last:
        if (until is null)
            failAt(e.line, e.col, "last() is the newest element, only in until (...)");
        return;
    case ExprKind.peek:
        checkExpr(s, e.a, own, outer, until);
        if (e.a !is null && e.a.kind == ExprKind.integer &&
            e.a.value > cast(long)(STRUCTURE_LOOKAHEAD / structure_type_size(e.type.scalar)))
            failAt(e.a.line, e.a.col, format("peek reads at most %s bytes", STRUCTURE_LOOKAHEAD));
        if (e.type.kind == TypeKind.enum_)
        {
            EnumDef* d = e.type.name in s.enums;
            if (d is null)
                failAt(e.line, e.col, format("peek reads a number type, not '%s'", e.type.name));
            e.type.enumDef = *d;
            e.type.scalar = d.base;
        }
        return;
    default:
        checkExpr(s, e.a, own, outer, until);
        checkExpr(s, e.b, own, outer, until);
        checkExpr(s, e.c, own, outer, until);
        foreach (Expr x; e.list)
            checkExpr(s, x, own, outer, until);
    }

    if (e.kind == ExprKind.convert)
    {
        EnumDef* d = e.type.name in s.enums;
        if (d is null)
            failCall(e.line, e.col, e.type.name);
        Form form = staticOf(e.a, own, outer, until).form;
        if (form != Form.unknown && form != Form.number)
            failAt(e.a.line, e.a.col, format("%s(...) takes a number, not %s", d.name, formName(form)));
        e.type.enumDef = *d;
        return;
    }
    if (e.kind != ExprKind.binary)
        return;
    switch (e.op)
    {
    case Op.eq, Op.ne:
        comparable(e.a, staticOf(e.a, own, outer, until), e.b, staticOf(e.b, own, outer, until));
        break;
    case Op.in_, Op.notin:
        Static left = staticOf(e.a, own, outer, until);
        foreach (Expr x; e.list)
            comparable(e.a, left, x, staticOf(x, own, outer, until));
        break;
    default:
    }
}

/// Have the arrays `e` may stand for keep their elements. False if none is
/// known. A parameter's arrays are kept where they are passed.
private bool keep(Expr e, ref Stmt[][string] own, Stmt[][string] outer, Stmt until)
{
    if (fromParam(e, own))
        return true;
    Stmt[] decls;
    if (e.kind == ExprKind.cond)
    {
        bool b = keep(e.b, own, outer, until);
        return keep(e.c, own, outer, until) && b;
    }
    if (e.kind == ExprKind.ident)
    {
        if (Stmt[]* found = e.text in own)
            decls = *found;
        else if (outer !is null)
            decls = outer.get(e.text, null);
    }
    else if (e.kind == ExprKind.member)
    {
        Static a = staticOf(e.a, own, outer, until);
        if (a.form == Form.record && a.def !is null)
            decls = a.def.declared.get(e.text, null);
    }
    foreach (Stmt st; decls)
        st.indexed = true;
    return decls.length > 0;
}

/// Kind of value an expression has, as far as it's known before running.
private enum Form : ubyte
{
    unknown, number, text, pattern, order, record, array,
}

/// Form of an expression, with the struct of a record or a struct array.
private struct Static
{
    /// Form.
    Form form;
    /// Struct of a record, or of an array's elements.
    StructDef def;
    /// Whether a number is one character.
    bool character;
}

/// Form of a value read by field `st`.
private Static fieldStatic(Stmt st)
{
    bool bytes = st.type.kind == TypeKind.char_ ||
        (st.type.kind == TypeKind.scalar && st.type.scalar == StructureType.u8 && st.array);
    if (bytes && st.array)
        return Static(Form.text);
    if (st.type.kind == TypeKind.char_)
        return Static(Form.number, null, true);
    if (st.array)
        return Static(Form.array, st.type.structDef);
    if (st.type.kind == TypeKind.struct_)
        return Static(Form.record, st.type.structDef);
    return Static(Form.number);
}

/// Form of one element of array field `st`.
private Static elementStatic(Stmt st)
{
    return st.type.kind == TypeKind.struct_ ? Static(Form.record, st.type.structDef) : Static(Form.number);
}

/// Form shared by every declaration in `decls`, or unknown. Parameters have
/// none.
private Static declStatic(Stmt[] decls)
{
    if (decls.length == 0)
        return Static.init;
    Static first = fieldStatic(decls[0]);
    foreach (Stmt st; decls[1 .. $])
    {
        Static other = fieldStatic(st);
        if (other.form != first.form || other.def !is first.def || other.character != first.character)
            return Static.init;
    }
    return first;
}

/// Form of `e` with fields `own` and `outer`, `until` being the array whose
/// condition holds `last()`.
private Static staticOf(Expr e, ref Stmt[][string] own, Stmt[][string] outer, Stmt until)
{
    final switch (e.kind)
    {
    case ExprKind.integer, ExprKind.floating, ExprKind.boolean, ExprKind.unary,
        ExprKind.here, ExprKind.dollar, ExprKind.find, ExprKind.element,
        ExprKind.convert:
        return Static(Form.number);
    case ExprKind.peek:
        if (e.a !is null)
            return Static(Form.text);
        return Static(Form.number, null, e.type.kind == TypeKind.char_);
    case ExprKind.string_:
        return Static(Form.text);
    case ExprKind.pattern:
        return Static(Form.pattern);
    case ExprKind.order:
        return Static(Form.order);
    case ExprKind.ident:
        if (Stmt[]* decls = e.text in own)
            return declStatic(*decls);
        if (outer !is null)
            if (Stmt[]* decls = e.text in outer)
                return declStatic(*decls);
        return Static.init;
    case ExprKind.member:
        Static a = staticOf(e.a, own, outer, until);
        if (a.form == Form.record && a.def !is null)
        {
            if (Stmt[]* decls = e.text in a.def.declared)
                return declStatic(*decls);
            return Static.init;
        }
        if (e.text == "length" && (a.form == Form.array || a.form == Form.text))
            return Static(Form.number);
        if (e.text == "sum" && ((a.form == Form.array && a.def is null) || a.form == Form.text))
            return Static(Form.number);
        if (e.text == "last" && a.form == Form.array)
            return a.def !is null ? Static(Form.record, a.def) : Static(Form.number);
        return Static.init;
    case ExprKind.index:
        Static a = staticOf(e.a, own, outer, until);
        if (a.form == Form.text || (a.form == Form.array && a.def is null))
            return Static(Form.number);
        return a.form == Form.array ? Static(Form.record, a.def) : Static.init;
    case ExprKind.last:
        return until !is null ? elementStatic(until) : Static.init;
    case ExprKind.binary:
        return e.op == Op.cat ? Static(Form.text) : Static(Form.number);
    case ExprKind.cond:
        Static b = staticOf(e.b, own, outer, until);
        Static c = staticOf(e.c, own, outer, until);
        return b.form == c.form && b.def is c.def ? b : Static.init;
    }
}

/// Fail unless `a` (form `fa`) and `b` (form `fb`) can be compared.
private void comparable(Expr a, Static fa, Expr b, Static fb)
{
    if (fa.form == Form.unknown || fb.form == Form.unknown)
        return;
    if (fa.form == Form.pattern && fb.form != Form.pattern)
    {
        comparable(b, fb, a, fa);
        return;
    }
    Form x = fa.form, y = fb.form;
    if ((x == Form.number && y == Form.number) || (x == Form.text && y == Form.text) ||
        (x == Form.text && y == Form.pattern) || (x == Form.order && y == Form.order))
        return;

    if ((x == Form.text && y == Form.number) || (x == Form.number && y == Form.text))
    {
        Expr text = x == Form.text ? a : b;
        Expr number = x == Form.text ? b : a;
        bool character = x == Form.text ? fb.character : fa.character;
        if (text.kind == ExprKind.ident)
            failAt(b.line, b.col, format("%s is bytes, compare it with a string or a pattern", text.text));
        if (character && number.kind == ExprKind.ident)
            failAt(b.line, b.col, format("%s is one character, compare it with 'A'", number.text));
        failAt(b.line, b.col, "bytes can't be compared with a number");
    }
    failAt(b.line, b.col, format("%s can't be compared with %s", formName(x), formName(y)));
}

/// Form as shown in messages.
private string formName(Form f)
{
    final switch (f)
    {
    case Form.unknown: return "a value";
    case Form.number:  return "a number";
    case Form.text:    return "bytes";
    case Form.pattern: return "a pattern";
    case Form.order:   return "a byte order";
    case Form.record:  return "a struct";
    case Form.array:   return "an array";
    }
}

unittest
{
    import std.exception : assertThrown, collectException;

    Script s = dsl_compile(`
        structure "PNG" : be;
        detect ` ~ "`x:89 utf8:PNG x:0d 0a 1a 0a`" ~ `;
        enum Color : u8 { gray, rgb = 2, indexed }
        @magic u8[8] signature;
        struct Chunk {
            @length u32 length;
            @magic char[4] type;
            name = type;
            switch (type) {
            case "IHDR": Ihdr header within(length);
            default:     u8[length] data;
            }
            @checksum u32 crc;
        }
        struct Ihdr { u32 width; Color color in [Color.gray, Color.rgb]; }
        Chunk[] chunks until (last().type == "IEND");
        u8[$] trailing_data;
    `);
    assert(s.name == "PNG" && s.order == StructureOrder.big);
    assert(s.detect.length == 1 && s.detect[0].length == 8);
    assert(s.enums["Color"].members["indexed"] == 3);
    assert(s.enums["Color"].names[2] == "rgb");
    assert(s.structs["Chunk"].body[3].cases[0].body[0].type.structDef is s.structs["Ihdr"]);
    assert(s.top[2].display == "trailing data");
    assert(s.structs["Ihdr"].body[1].type.kind == TypeKind.enum_);

    Script f = dsl_compile(`
        flags Perm : u8 { read = 4, write = 2, }
        struct S { Perm flags; u8[flags & Perm.read] flags_data; }
    `);
    assert(f.enums["Perm"].flags && f.enums["Perm"].bits == [ 4, 2 ]);

    enum string H = "structure \"T\" : le; detect `x:00`;\n";
    /// Message refusing `body`.
    string refused(string body)
    {
        return collectException!ScriptError(dsl_compile(H ~ body)).msg;
    }
    enum string F = "flags F { a = 1 } struct S { u8 a; } ";
    assert(refused(F ~ "F : i64 x;") == "flags are unsigned, use a u type");
    assert(refused(F ~ "F : f32 x;") == "expected an integer type, got 'f32'");
    assert(refused(F ~ "S : u8 x;") == "only an enum or flags takes a type, 'S' is a struct");
    assert(refused(F ~ "u8 : u16 x;") == "only an enum or flags takes a type, 'u8' has its own");
    assert(refused("flags F { a }") == "flags need their bits written out, like a = 0x1");
    assert(refused("flags F : u8 { a = 0x100 }") == "doesn't fit in 8 bits");
    assert(refused("flags F : i16 { a = 1 }") == "flags are unsigned, use u16");
    assert(refused("flags F : f32 { a = 1 }") == "a flags base is an integer type");
    assert(refused("struct S { flags F { a = 1 } }") == "flags declarations go at the top level of a script");
    assert(dsl_compile(H ~ "flags F : u64 { top = 0x8000_0000_0000_0000 }").enums["F"].bits == [ long.min ]);
    assert(dsl_compile(`structure "T" : le;`).detect.length == 0);                // picked by hand
    assertThrown!ScriptError(dsl_compile("structure \"T\"; detect `x:00`;"));       // no order
    assertThrown!ScriptError(dsl_compile(H ~ "u32 x; u8 y == z;"));                // unknown name
    assertThrown!ScriptError(dsl_compile(H ~ "Nope x;"));                          // unknown type
    assertThrown!ScriptError(dsl_compile(H ~ "u32 within;"));                      // reserved
    // Built-ins are calls and statement words lead, so fields may take their names.
    Script free = dsl_compile(H ~ "u8 here; u8 last; u8 find; u8 peek; u8 name; u8 order; u8 detect; u8 import;\n" ~
        "u8[here + last + find + order] a; if (peek !in [1]) u8 b; u8[here() + peek!u8] c;");
    assert(free.top.length == 11 && free.top[8].count.a.a.a.kind == ExprKind.ident);
    ScriptError bare = collectException!ScriptError(dsl_compile(H ~ "u8[here] x;"));
    assert(bare && bare.msg == "unknown name 'here', the built-in is here()", bare.msg);
    assertThrown!ScriptError(dsl_compile(H ~ "u8[size()] x;"));                    // not a built-in
    assertThrown!ScriptError(dsl_compile(H ~ "u32 x until (last().x);"));         // until on scalar
    assertThrown!ScriptError(dsl_compile(H ~ "u32 x == last();"));                 // last outside until
    assertThrown!ScriptError(dsl_compile(H ~ "u8[find(`x:00 *`)] x;"));            // '*'
    assertThrown!ScriptError(dsl_compile(H ~ "u8[find(`x:00`, `x:00 *`)] x;"));    // '*' in any
    assertThrown!ScriptError(dsl_compile(H ~ "u8[find(`x:00`,)] x;"));
    dsl_compile(H ~ "u8[find(`x:00`, `x:ff x8:01..cf`)] x;");
    dsl_compile(H ~ "u8 n; u8[find(`x:00`, `x:ff`, n - 1) + 1] x;");
    assertThrown!ScriptError(dsl_compile(H ~ "u8[find(4)] x;"));
    assertThrown!ScriptError(dsl_compile(H ~ "u8[find(`x:00`, 4, `x:ff`)] x;"));  // limit goes last
    assertThrown!ScriptError(dsl_compile(H ~ "u8[find(`x:00`, nope)] x;"));
    assertThrown!ScriptError(dsl_compile(H ~ "u8[find(`x:00 01 02 03 04 05 06 07 08`)] x;"));
    // peek by type, by byte array, and by pattern, all within the look-ahead.
    dsl_compile(H ~ "if (peek!(char[8]) == \"EFI PART\" && peek!(u8[2]) == `x:45 46`) u8 a;\n" ~
        "u8 n; if (peek!(u8) == n && peek!char == 'E' && peek(`utf8:EFI`) && peek!(char[n]) == \"x\") u8 b;");
    assertThrown!ScriptError(dsl_compile(H ~ "if (peek!(char[9]) == \"x\") u8 a;"));
    assertThrown!ScriptError(dsl_compile(H ~ "if (peek!(u16[2]) == \"x\") u8 a;"));
    assertThrown!ScriptError(dsl_compile(H ~ "if (peek!(char[2]) == 1) u8 a;"));
    assertThrown!ScriptError(dsl_compile(H ~ "if (peek!(char[y]) == \"x\") u8 a;"));
    assertThrown!ScriptError(dsl_compile(H ~ "if (peek(`x:00 01 02 03 04 05 06 07 08`)) u8 a;"));
    assertThrown!ScriptError(dsl_compile(H ~ "if (peek(\"x\")) u8 a;"));
    assertThrown!ScriptError(dsl_compile(H ~ "u32 x; x = 2;"));                    // assigning a field
    assertThrown!ScriptError(dsl_compile(H ~ "name = \"a\";"));                    // name at top level
    assertThrown!ScriptError(dsl_compile(H ~ "inline struct S { u8 a; name = \"x\"; }")); // no container
    assertThrown!ScriptError(dsl_compile(H ~ "inline u8 a;"));
    assertThrown!ScriptError(dsl_compile(H ~ "struct S { inline struct T { u8 a; } }"));
    assert(dsl_compile(H ~ "inline struct S { u8 a; } S s;").structs["S"].inline);
    assert(dsl_compile(H ~ "union U { u8 a; u16 b; } U u;").structs["U"].union_);
    assert(dsl_compile(H ~ "inline union U { u8 a; } U u;").structs["U"].inline);
    assertThrown!ScriptError(dsl_compile(H ~ "inline union U { u8 a; name = \"x\"; }")); // no container
    assertThrown!ScriptError(dsl_compile(H ~ "struct S { union U { u8 a; } }"));
    assertThrown!ScriptError(dsl_compile(H ~ "u8 union;"));
    assert(dsl_compile(H ~ "u8 n; struct S within(n + peek!u8) { u8 a; } S s;").structs["S"].within);
    assertThrown!ScriptError(dsl_compile(H ~ "struct S within(a) { u8 a; } S s;"));   // not read yet
    assertThrown!ScriptError(dsl_compile(H ~ "struct S within(b) { u8 a; } S s;"));   // unknown
    assertThrown!ScriptError(dsl_compile(H ~ "struct S within(1 { u8 a; } S s;"));
    assertThrown!ScriptError(dsl_compile("structure \"T\" : le; detect `nope`;")); // no prefix

    // at(), indexing and index().
    Stmt[] tops = dsl_compile(H ~ "struct S { u8 a at(4 + index()); } " ~
        "S[2] s at(8) within(2); S[2] t; u8[s[1].a] b;").top;
    assert(tops[0].at && tops[0].indexed && tops[1].indexed == false);
    dsl_compile(H ~ "struct S { u8[2] a; u16[2] b; } S[2] s; u8 c == s[0].a[1] + s.last.b[1];");
    assertThrown!ScriptError(dsl_compile(H ~ "u8 at;"));
    assertThrown!ScriptError(dsl_compile(H ~ "u8 a at(1) at(2);"));
    assertThrown!ScriptError(dsl_compile(H ~ "u8 a at(nope);"));
    assertThrown!ScriptError(dsl_compile(H ~ "u8 a; u8 b == a[0];"));
    assertThrown!ScriptError(dsl_compile(H ~ "u16[2] a; u8 b == a[nope];"));
    assertThrown!ScriptError(dsl_compile(H ~ "u8[index()] a;"));                   // no element there
    // Bytes compare with strings and patterns, numbers and one char with numbers.
    dsl_compile(H ~ "u8 a == 'A'; char b == 'B'; u8 n == b - '0'; char[2] c in [\"CD\", `x:00 ?`]; u8[2] d == c;");
    dsl_compile(H ~ "struct S { char[4] t; } S[] s until (last().t == \"IEND\"); u8 n == s.length;");
    dsl_compile(H ~ "u8 k; if (k) char[1] v; else u8 v; u8 w == v;");     // differs by branch, checked later
    assertThrown!ScriptError(dsl_compile(H ~ "char a == \"A\";"));
    assertThrown!ScriptError(dsl_compile(H ~ "char[1] a == 'A';"));
    assertThrown!ScriptError(dsl_compile(H ~ "u8 a in [1, \"B\"];"));
    assertThrown!ScriptError(dsl_compile(H ~ "char[4] a; switch (a) { case 1: u8 b; }"));
    assertThrown!ScriptError(dsl_compile(H ~ "struct S { char[4] t; } S[] s until (last().t == 1);"));
    assertThrown!ScriptError(dsl_compile(H ~ "struct S { u8 t; } S s; u8 n == s;"));
    assertThrown!ScriptError(dsl_compile(H ~ "u32 a == `x:00 00 00 00`;"));
    assertThrown!ScriptError(dsl_compile(H ~ "u8 a; order = a == le ? le : be;"));
    assertThrown!ScriptError(dsl_compile(H ~ "u8 a; if ((a ? \"x\" ~ a : \"y\") == 1) u8 b;"));
    ScriptError err = collectException!ScriptError(dsl_compile(H ~ "char c == \"A\";"));
    assert(err.msg == "c is one character, compare it with 'A'" && err.col == 11, err.msg);

    // detect with a condition, at the top level or in its blocks.
    Script cond = dsl_compile(H ~ "u8 a; if (a) { detect a in [1, 2]; } u8 b;");
    assert(cond.detect.length == 1 && cond.probed == 2 && cond.detects());
    assert(dsl_compile(H ~ "u8 a;").probed == 0);
    assert(dsl_compile(`structure "T" : le; detect peek!u8 == 1;`).detects());
    assertThrown!ScriptError(dsl_compile(H ~ "struct S { u8 a; detect a == 1; } S s;"));
    assertThrown!ScriptError(dsl_compile(H ~ "u8 a; if (a) detect `x:01`;"));
    assertThrown!ScriptError(dsl_compile(H ~ "u8 a; detect a == nope;"));
    assertThrown!ScriptError(dsl_compile(H ~ "u8 a; detect a == \"x\";"));
    assertThrown!ScriptError(dsl_compile(H ~ "detect ;"));
}

// Imports: libraries, nested folders, each file once, and their errors.
unittest
{
    import std.exception : collectException;
    import std.file : mkdirRecurse, rmdirRecurse, tempDir, write;
    import std.path : buildPath;

    string dir = buildPath(tempDir(), "vddhx-dsl-import-test");
    mkdirRecurse(buildPath(dir, "common"));
    scope (exit)
        rmdirRecurse(dir);
    /// Write `text` to `file` in the test folder.
    void put(string file, string text)
    {
        write(buildPath(dir, file), text);
    }
    /// Compile `text` as main.vds in the test folder.
    Script main(string text)
    {
        return dsl_compile(text, "main.vds", dir);
    }
    /// Error compiling `text` as main.vds, as "line:col: message".
    string error(string text)
    {
        ScriptError e = collectException!ScriptError(main(text));
        return e ? format("%u:%u: %s", e.line, e.col, e.msg) : null;
    }
    enum string H = "structure \"T\" : le; detect `x:00`;\n";

    put("common/base.vds", "enum Kind : u8 { a, b }\nstruct Base { u8 x; }");
    put("common/pair.vds", "import \"base.vds\";\nstruct Pair { Base l; Base r; Kind k; }");
    put("other.vds", "import \"common/base.vds\";\nstruct Other { Base b; }");
    Script s = main(H ~ "import \"common/pair.vds\";\nimport \"other.vds\";\nPair p; Other o; u8 k == Kind.b;");
    assert(s.structs["Pair"].body[0].type.structDef is s.structs["Base"]);
    assert(s.structs["Other"].body[0].type.structDef is s.structs["Base"]); // diamond, one Base
    assert(s.structs["Base"].file == "base.vds" && s.structs["Pair"].file == "common/pair.vds");

    string[] files;
    dsl_compile(H ~ "import \"other.vds\";", "main.vds", dir, files);
    assert(files == [ buildPath(dir, "other.vds"), buildPath(dir, "common", "base.vds") ]);

    // A library has no header, and is no structure.
    Script lib = dsl_compile("struct A { u8 a; }", "lib.vds", dir);
    assert(lib.name is null && "A" in lib.structs);
    assert(error("u8 a;")[0 .. 4] == "1:1:");
    assert(error("struct A { u8 a; } structure \"T\" : le;") == "1:20: the structure header goes first");
    assert(error("detect `x:00`;")[0 .. 4] == "1:1:");

    // Errors point at the import line.
    put("bad.vds", "struct Bad {\n  Nope n;\n}");
    assert(error(H ~ "import \"bad.vds\";") == "2:8: bad.vds:2:3: unknown type 'Nope'");
    assert(error(H ~ "import \"gone.vds\";") == "2:8: gone.vds not found");
    assert(dsl_compile(H, "main.vds").name == "T");
    assert(collectException!ScriptError(dsl_compile(H ~ "import \"other.vds\";", "x.vds")).msg ==
        "no folder to import from");
    assert(error(H ~ "struct S { import \"other.vds\"; }") == "2:12: import goes at the top level of a script");

    put("a.vds", "import \"b.vds\";");
    put("b.vds", "import \"a.vds\";");
    assert(error(H ~ "import \"a.vds\";") ==
        "2:8: a.vds:1:8: b.vds:1:8: import cycle: a.vds -> b.vds -> a.vds");
    put("self.vds", H ~ "import \"self.vds\";");
    ScriptError cyc = collectException!ScriptError(dsl_compile(H ~ "import \"self.vds\";", "self.vds", dir));
    assert(cyc && cyc.msg == "import cycle: self.vds -> self.vds", cyc ? cyc.msg : "none");

    // A name both declare.
    assert(error(H ~ "import \"other.vds\";\nstruct Base { u8 y; }") ==
        "2:8: 'Base' is declared in both main.vds:3 and common/base.vds:2");

    // A full script imports as its types, its structs not reading its fields.
    put("full.vds", H ~ "struct F { u8 f; }\nF top;");
    assert(main(H ~ "import \"full.vds\";\nF mine;").top.length == 1);
    put("reads.vds", H ~ "u8 n;\nstruct R { u8[n] r; }");
    assert(error(H ~ "import \"reads.vds\";") ==
        "2:8: reads.vds:3:15: 'n' is top-level, an imported struct can't read it");
    dsl_compile(readText(buildPath(dir, "reads.vds")), "reads.vds", dir); // fine on its own
}
