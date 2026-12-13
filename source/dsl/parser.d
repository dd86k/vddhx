/// Structure script parser: tokens to a checked Script.
///
/// Names are checked here so the runner never meets an unknown one: each struct
/// sees its own fields (declared in any branch) and the top-level ones.
/// Authors: dd86k <dd@dax.moe>
module dsl.parser;

import std.array : replace;
import std.format : format;
import std.system : Endian;

import dsl.ast;
import dsl.lexer;
import search : Needle, search_parse, search_pattern, SEARCH_RUN;
import structure : StructureOrder, StructureRole, StructureType, STRUCTURE_LOOKAHEAD;

/// Compile script `src` read from `file`. Throws ScriptError.
Script dsl_compile(string src, string file = null)
{
    Parser p;
    p.toks = dsl_lex(src);
    Script s = p.script();
    s.file = file;
    resolve(s);
    return s;
}

/// Names a field can't take.
private immutable string[] RESERVED = [
    "be", "case", "default", "detect", "else", "enum", "false", "find", "here",
    "if", "in", "last", "le", "name", "order", "peek", "structure", "struct",
    "switch", "true", "until", "within",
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

/// Role named `name`, or none (not a field role).
private StructureRole roleNamed(string name)
{
    switch (name)
    {
    case "magic":     return StructureRole.magic;
    case "length":    return StructureRole.length;
    case "offset":    return StructureRole.offset;
    case "count":     return StructureRole.count;
    case "flags":     return StructureRole.flags;
    case "scalar":    return StructureRole.scalar;
    case "text":      return StructureRole.text;
    case "timestamp": return StructureRole.timestamp;
    case "checksum":  return StructureRole.checksum;
    case "reserved":  return StructureRole.reserved;
    case "data":      return StructureRole.data;
    default:          return StructureRole.none;
    }
}

/// Recursive descent over a token array.
private struct Parser
{
    Token[] toks;
    size_t pos;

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

    /// Whole script: header, then declarations and statements.
    Script script()
    {
        Script s = new Script;

        if (atWord("structure") == false)
            fail(cur, "a script starts with: structure \"Name\" : le;");
        ++pos;
        s.name = expect(Tok.string_).text;
        if (s.name.length == 0)
            fail(toks[pos - 1], "empty structure name");
        if (take(Tok.colon) == false)
            fail(cur, "a script needs a byte order: structure \"" ~ s.name ~ "\" : le; (or be)");
        s.order = orderWord();
        expect(Tok.semicolon);

        while (at(Tok.end) == false)
        {
            if (takeWord("detect"))
            {
                do
                    s.detect ~= pattern(expect(Tok.pattern));
                while (take(Tok.pipe));
                expect(Tok.semicolon);
            }
            else if (atWord("enum"))
                enumDecl(s);
            else if (atWord("struct"))
                structDecl(s);
            else if (atWord("structure"))
                fail(cur, "one structure per script");
            else
                s.top ~= statement();
        }

        if (s.detect.length == 0)
            fail(cur, "no detect pattern, nothing would pick this structure");
        return s;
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
            if (element == SEARCH_RUN)
                fail(t, "'*' has no fixed length, use ? per byte");
        p.little = search_pattern(needle);
        search_parse(t.text, needle, Endian.bigEndian);
        p.big = search_pattern(needle);
        p.length = p.little.data.length;
        return p;
    }

    /// enum Name [: type] { a, b = 2, }
    void enumDecl(Script s)
    {
        ++pos;
        Token nameTok = expect(Tok.ident);
        checkTypeName(s, nameTok);

        EnumDef e = new EnumDef;
        e.name = nameTok.text;
        e.base = StructureType.u32;
        if (take(Tok.colon))
        {
            Token t = expect(Tok.ident);
            e.base = scalarType(t.text);
            if (e.base == StructureType.none || e.base == StructureType.f32 || e.base == StructureType.f64)
                fail(t, "an enum's base is an integer type");
        }

        expect(Tok.lbrace);
        long next;
        while (take(Tok.rbrace) == false)
        {
            Token m = expect(Tok.ident);
            if (m.text in e.members)
                fail(m, format("'%s' is already in %s", m.text, e.name));
            if (take(Tok.assign))
            {
                bool negative = take(Tok.minus);
                Token v = expect(Tok.integer);
                next = negative ? -v.value : v.value;
            }
            e.members[m.text] = next++;
            if (take(Tok.comma) == false)
            {
                expect(Tok.rbrace);
                break;
            }
        }
        s.enums[e.name] = e;
    }

    /// struct Name { statements }
    void structDecl(Script s)
    {
        ++pos;
        Token nameTok = expect(Tok.ident);
        checkTypeName(s, nameTok);

        StructDef d = new StructDef;
        d.name = nameTok.text;
        d.line = nameTok.line;
        d.col = nameTok.col;
        expect(Tok.lbrace);
        while (take(Tok.rbrace) == false)
        {
            if (at(Tok.end))
                fail(cur, format("struct %s is missing its '}'", d.name));
            d.body ~= statement();
        }
        s.structs[d.name] = d;
    }

    /// Fail if `t` can't name a new type.
    void checkTypeName(Script s, ref const(Token) t)
    {
        if (scalarType(t.text) != StructureType.none || t.text == "char")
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
            (ahead(1).kind == Tok.ident || ahead(1).kind == Tok.lbracket)))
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
        st.type.name = typeTok.text;
        st.type.scalar = scalarType(typeTok.text);
        if (st.type.scalar != StructureType.none)
            st.type.kind = TypeKind.scalar;
        else if (typeTok.text == "char")
            st.type.kind = TypeKind.char_;
        else
            st.type.kind = TypeKind.struct_; // or enum, see resolve

        if (take(Tok.lbracket))
        {
            st.array = true;
            if (take(Tok.rbracket) == false)
            {
                st.count = expr();
                expect(Tok.rbracket);
            }
        }

        Token nameTok = expect(Tok.ident);
        foreach (string word; RESERVED)
            if (nameTok.text == word)
                fail(nameTok, format("'%s' is reserved, pick another field name", word));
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
                st.until = expr();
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
            fail(typeTok, "u8 and char arrays are one field, until can't end them");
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

    /// Member access.
    Expr postfix()
    {
        Expr e = primary();
        while (true)
        {
            Token t = cur;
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
        case "here":
            return node(ExprKind.here, t);
        case "last":
            return node(ExprKind.last, t);
        case "peek":
            expect(Tok.not);
            Expr e = node(ExprKind.peek, t);
            Token ty = expect(Tok.ident);
            e.type.name = ty.text;
            e.type.scalar = scalarType(ty.text);
            e.type.kind = e.type.scalar != StructureType.none ? TypeKind.scalar : TypeKind.enum_;
            return e;
        case "find":
            Expr e = node(ExprKind.find, t);
            expect(Tok.lparen);
            Token p = expect(Tok.pattern);
            e.pat = pattern(p);
            if (e.pat.length > STRUCTURE_LOOKAHEAD)
                fail(p, format("find patterns are at most %s bytes", STRUCTURE_LOOKAHEAD));
            expect(Tok.rparen);
            return e;
        default:
            Expr e = node(ExprKind.ident, t);
            e.text = t.text;
            return e;
        }
    }
}

/// Resolve type names, fold enum members, and check every name is declared.
private void resolve(Script s)
{
    foreach (Stmt st; s.top)
        collect(st, s.declared);
    foreach (StructDef d; s.structs)
        foreach (Stmt st; d.body)
            collect(st, d.declared);

    foreach (Stmt st; s.top)
        check(s, st, s.declared, null);
    foreach (StructDef d; s.structs)
        foreach (Stmt st; d.body)
            check(s, st, d.declared, s.declared);
}

/// Throw at `line`:`col`.
private noreturn failAt(uint line, uint col, string msg)
{
    throw new ScriptError(msg, line, col);
}

/// Add fields declared by `st` and its branches to `names`.
private void collect(Stmt st, ref bool[string] names)
{
    final switch (st.kind)
    {
    case StmtKind.field:
        names[st.name] = true;
        break;
    case StmtKind.if_:
        collect(st.then, names);
        if (st.else_)
            collect(st.else_, names);
        break;
    case StmtKind.switch_:
        foreach (ref Case c; st.cases)
            foreach (Stmt inner; c.body)
                collect(inner, names);
        break;
    case StmtKind.block:
        foreach (Stmt inner; st.body)
            collect(inner, names);
        break;
    case StmtKind.name, StmtKind.order:
        break;
    }
}

/// Check `st` with fields `own` (and `outer`, the top level, for structs).
private void check(Script s, Stmt st, ref bool[string] own, bool[string] outer)
{
    bool top = outer is null;
    final switch (st.kind)
    {
    case StmtKind.field:
        if (st.type.kind == TypeKind.struct_)
        {
            if (StructDef* d = st.type.name in s.structs)
                st.type.structDef = *d;
            else if (EnumDef* e = st.type.name in s.enums)
            {
                st.type.kind = TypeKind.enum_;
                st.type.enumDef = *e;
                st.type.scalar = e.base;
            }
            else
                failAt(st.line, st.col, format("unknown type '%s'", st.type.name));
        }
        if (st.type.kind == TypeKind.struct_ && st.role != StructureRole.none)
            failAt(st.line, st.col, "a struct field has no role, its fields do");
        if (st.type.kind == TypeKind.struct_ && st.check)
            failAt(st.line, st.col, "a struct field can't be checked, check its fields");
        if (st.type.kind != TypeKind.struct_ && st.array == false && st.within)
            failAt(st.line, st.col, "within limits a struct or an array");
        checkExpr(s, st.count, own, outer, false);
        checkExpr(s, st.check, own, outer, false);
        checkExpr(s, st.within, own, outer, false);
        checkExpr(s, st.until, own, outer, true);
        break;
    case StmtKind.name:
        if (top)
            failAt(st.line, st.col, "name = names a struct instance, use it inside one");
        checkExpr(s, st.value, own, outer, false);
        break;
    case StmtKind.order:
        checkExpr(s, st.value, own, outer, false);
        break;
    case StmtKind.if_:
        checkExpr(s, st.value, own, outer, false);
        check(s, st.then, own, outer);
        if (st.else_)
            check(s, st.else_, own, outer);
        break;
    case StmtKind.switch_:
        checkExpr(s, st.value, own, outer, false);
        foreach (ref Case c; st.cases)
        {
            foreach (Expr v; c.values)
                checkExpr(s, v, own, outer, false);
            foreach (Stmt inner; c.body)
                check(s, inner, own, outer);
        }
        break;
    case StmtKind.block:
        foreach (Stmt inner; st.body)
            check(s, inner, own, outer);
        break;
    }
}

/// Check names in `e`, folding `Enum.member` into integers. `last` is allowed
/// in until conditions only.
private void checkExpr(Script s, Expr e, ref bool[string] own, bool[string] outer, bool inUntil)
{
    if (e is null)
        return;

    switch (e.kind)
    {
    case ExprKind.ident:
        if (e.text in own || (outer !is null && e.text in outer))
            return;
        if (e.text in s.enums)
            failAt(e.line, e.col, format("enum %s needs a member, like %s.name", e.text, e.text));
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
                e.a = null;
                return;
            }
        }
        checkExpr(s, e.a, own, outer, inUntil);
        return;
    case ExprKind.last:
        if (inUntil == false)
            failAt(e.line, e.col, "last is the newest element, only in until (...)");
        return;
    case ExprKind.peek:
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
        checkExpr(s, e.a, own, outer, inUntil);
        checkExpr(s, e.b, own, outer, inUntil);
        checkExpr(s, e.c, own, outer, inUntil);
        foreach (Expr x; e.list)
            checkExpr(s, x, own, outer, inUntil);
    }
}

unittest
{
    import std.exception : assertThrown;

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
        Chunk[] chunks until (last.type == "IEND");
        u8[$] trailing_data;
    `);
    assert(s.name == "PNG" && s.order == StructureOrder.big);
    assert(s.detect.length == 1 && s.detect[0].length == 8);
    assert(s.enums["Color"].members["indexed"] == 3);
    assert(s.structs["Chunk"].body[3].cases[0].body[0].type.structDef is s.structs["Ihdr"]);
    assert(s.top[2].display == "trailing data");
    assert(s.structs["Ihdr"].body[1].type.kind == TypeKind.enum_);

    enum string H = "structure \"T\" : le; detect `x:00`;\n";
    assertThrown!ScriptError(dsl_compile(`structure "T" : le;`));                  // no detect
    assertThrown!ScriptError(dsl_compile("structure \"T\"; detect `x:00`;"));       // no order
    assertThrown!ScriptError(dsl_compile(H ~ "u32 x; u8 y == z;"));                // unknown name
    assertThrown!ScriptError(dsl_compile(H ~ "Nope x;"));                          // unknown type
    assertThrown!ScriptError(dsl_compile(H ~ "u32 order;"));                       // reserved
    assertThrown!ScriptError(dsl_compile(H ~ "u32 x until (last.x);"));           // until on scalar
    assertThrown!ScriptError(dsl_compile(H ~ "u32 x == last;"));                   // last outside until
    assertThrown!ScriptError(dsl_compile(H ~ "u8[find(`x:00 *`)] x;"));            // '*'
    assertThrown!ScriptError(dsl_compile(H ~ "u8[find(`x:00 01 02 03 04 05 06 07 08`)] x;"));
    assertThrown!ScriptError(dsl_compile(H ~ "u32 x; x = 2;"));                    // assigning a field
    assertThrown!ScriptError(dsl_compile(H ~ "name = \"a\";"));                    // name at top level
    assertThrown!ScriptError(dsl_compile("structure \"T\" : le; detect `nope`;")); // no prefix
}
