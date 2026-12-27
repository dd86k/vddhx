/// Structure script coloring for the script tab's editor.
module ui.highlight;

import std.algorithm.searching : canFind, startsWith;
import std.ascii : isAlpha, isAlphaNum, isDigit;
import std.string : stripLeft;

import dentrite.textdoc : Token, TextSpan;

/// Words colored as keywords.
private immutable string[] KEYWORDS = [
    "at", "case", "default", "else", "enum", "if", "in", "inline", "struct", "structure", "switch",
    "union", "until", "within",
];

/// Words colored as constants.
private immutable string[] CONSTANTS = [ "be", "false", "le", "true" ];

/// Built-ins, colored only when called since fields may share their names.
private immutable string[] CALLS = [ "find", "here", "index", "last", "peek" ];

/// Words that start a statement, colored only there since fields may share
/// their names.
private immutable string[] LEADS = [ "detect", "import" ];

/// Statements that assign, colored only before a lone `=`.
private immutable string[] ASSIGNS = [ "name", "order" ];

/// Built-in types.
private immutable string[] TYPES = [
    "char", "char16", "char32", "f32", "f64", "i8", "i16", "i32", "i64", "u8", "u16", "u32", "u64",
];

/// Spans of structure script `line`. `state` carries a block comment over
/// lines: 1 inside `/* */`, else twice the `/+ +/` nesting, 0 outside.
TextSpan[] script_highlight(string line, ref uint state)
{
    TextSpan[] o;
    size_t i;
    if (state)
    {
        i = commentEnd(line, 0, state);
        o ~= TextSpan(0, i, Token.comment);
    }

    string previous; // word before, for the name after struct, enum or flags
    bool lead = true; // at a statement's start
    while (i < line.length)
    {
        size_t from = i;
        char c = line[i];
        char next = i + 1 < line.length ? line[i + 1] : 0;
        if (c == ' ' || c == '\t' || c == '\r')
        {
            ++i;
            continue;
        }
        if (c == '/' && next == '/')
        {
            o ~= TextSpan(i, line.length, Token.comment);
            break;
        }
        if (c == '/' && (next == '*' || next == '+'))
        {
            state = next == '*' ? 1 : 2;
            i = commentEnd(line, i + 2, state);
            o ~= TextSpan(from, i, Token.comment);
            continue;
        }

        Token t = Token.operator;
        if (c == '"' || c == '\'' || c == '`')
        {
            for (++i; i < line.length && line[i] != c; ++i)
                if (line[i] == '\\' && c != '`')
                    ++i;
            i = i < line.length ? i + 1 : line.length;
            t = Token.str;
        }
        else if (isDigit(c))
        {
            while (i < line.length && (isAlphaNum(line[i]) || line[i] == '_' || line[i] == '.'))
                ++i;
            t = Token.number;
        }
        else if (c == '@' || isAlpha(c) || c == '_')
        {
            ++i;
            while (i < line.length && (isAlphaNum(line[i]) || line[i] == '_'))
                ++i;
            string word = line[from .. i];
            t = c == '@' ? Token.attribute : wordToken(word, previous, lead, line[i .. $]);
            previous = word == "flags" && t != Token.keyword ? null : word;
        }
        else
        {
            ++i;
            t = c == '$' ? Token.constant : Token.operator;
        }
        lead = t == Token.operator && ";{}):".canFind(c);
        if (t == Token.operator && o.length && o[$ - 1].token == t && o[$ - 1].to == from)
            o[$ - 1].to = i; // `==` as one span
        else
            o ~= TextSpan(from, i, t);
    }
    return o;
}

/// Token of `word` after word `previous`, `lead` if it starts a statement,
/// with `rest` of the line after it.
private Token wordToken(string word, string previous, bool lead, string rest)
{
    if (KEYWORDS.canFind(word))
        return Token.keyword;
    if (CONSTANTS.canFind(word))
        return Token.constant;
    string ahead = rest.stripLeft;
    if (CALLS.canFind(word) && (ahead.startsWith("(") || (word == "peek" && ahead.startsWith("!"))))
        return Token.call;
    if (lead && (LEADS.canFind(word) ||
        (ASSIGNS.canFind(word) && ahead.startsWith("=") && ahead.startsWith("==") == false)))
        return Token.keyword;
    if (lead && word == "flags" && declaresFlags(ahead))
        return Token.keyword;
    if (TYPES.canFind(word) || previous == "struct" || previous == "union" || previous == "enum" ||
        previous == "flags")
        return Token.type;

    // An enum or flags with the field's own type, `Kind : u8 kind`.
    if ((lead || previous.startsWith("@") || previous == "le" || previous == "be") && ahead.startsWith(":"))
    {
        string type = ahead[1 .. $].stripLeft;
        size_t n;
        while (n < type.length && isAlphaNum(type[n]))
            ++n;
        if (TYPES.canFind(type[0 .. n]))
            return Token.type;
    }

    // A field declaration: the type, its (values) and [count] if any, then the
    // field name.
    string field = rest.stripLeft(" \t");
    if (lead && field.startsWith("("))
    {
        size_t close = bracketEnd(field);
        if (close == 0) // still typing it
            return Token.type;
        field = field[close .. $].stripLeft(" \t");
    }
    if (field.startsWith("["))
    {
        size_t close = bracketEnd(field);
        if (close == 0) // still typing it, or a count over lines
            return lead ? Token.type : Token.plain;
        field = field[close .. $].stripLeft(" \t");
    }
    size_t end;
    while (end < field.length && (isAlphaNum(field[end]) || field[end] == '_'))
        ++end;
    if (end == 0 || isDigit(field[0]))
        return Token.plain;
    // Not `x in [...]` or `x until (...)`.
    string after = field[0 .. end];
    return KEYWORDS.canFind(after) || CONSTANTS.canFind(after) ? Token.plain : Token.type;
}

/// Whether `ahead`, what follows a leading `flags`, is a name being declared.
private bool declaresFlags(string ahead)
{
    size_t end;
    while (end < ahead.length && (isAlphaNum(ahead[end]) || ahead[end] == '_'))
        ++end;
    if (end == 0 || isDigit(ahead[0]))
        return false;
    string after = ahead[end .. $].stripLeft;
    return after.length == 0 || after[0] == ':' || after[0] == '{' || after[0] == '/';
}

/// Index past the bracket closing the one `text` starts with, or 0.
private size_t bracketEnd(string text)
{
    int depth;
    foreach (size_t i, char c; text)
    {
        if (c == '[' || c == '(')
            ++depth;
        else if ((c == ']' || c == ')') && --depth == 0)
            return i + 1;
    }
    return 0;
}

/// Index past the block comment `state` says `line` is in from `i`, or the
/// line's end, updating `state`.
private size_t commentEnd(string line, size_t i, ref uint state)
{
    if (state == 1)
    {
        for (; i + 1 < line.length; ++i)
        {
            if (line[i] == '*' && line[i + 1] == '/')
            {
                state = 0;
                return i + 2;
            }
        }
        return line.length;
    }

    uint nest = state / 2;
    while (i + 1 < line.length)
    {
        if (line[i] == '/' && line[i + 1] == '+')
        {
            ++nest;
            i += 2;
        }
        else if (line[i] == '+' && line[i + 1] == '/')
        {
            --nest;
            i += 2;
            if (nest == 0)
            {
                state = 0;
                return i;
            }
        }
        else
            ++i;
    }
    state = nest * 2;
    return line.length;
}

// Tokens of a field line, comments over lines, and every reserved word colored.
unittest
{
    import dsl.parser : DSL_RESERVED;

    /// Token kinds of `line` in order, plain left out.
    Token[] kinds(string line, ref uint state)
    {
        Token[] k;
        foreach (TextSpan s; script_highlight(line, state))
            if (s.token != Token.plain)
                k ~= s.token;
        return k;
    }

    uint state;
    with (Token)
    {
        assert(kinds("@magic u8[4] id == `x:89 utf8:PNG`; // sig", state) ==
            [ attribute, type, operator, number, operator, operator, str, operator, comment ]);
        assert(kinds("Chunk[] chunks until (last().type == \"IE\\\"ND\");", state) ==
            [ type, operator, keyword, operator, call, operator, operator, str, operator ]);
        assert(kinds("struct Extra { u16 xlen; }", state) ==
            [ keyword, type, operator, type, operator, operator ]);
        assert(kinds("if (header.flg & 4) Extra extra;", state) ==
            [ keyword, operator, operator, operator, number, operator, type, operator ]);
        assert(kinds("u8[find(`x:00`)] name; peek!u32", state) ==
            [ type, operator, call, operator, str, operator, operator, call, operator, type ]);
        assert(kinds("struct S(a) { T(a, b[1])[2] t; }", state) ==
            [ keyword, type, operator, operator, operator, type, operator, operator, operator, number, operator,
            number, operator, operator, operator ]);
        // Built-in and statement words used as fields stay plain.
        assert(kinds("u8 here; name = here;", state) == [ type, operator, keyword, operator, operator ]);
        assert(kinds("u8[here() + last] detect;", state) == [ type, operator, call, operator, operator, operator, operator ]);
        assert(kinds("Entry[n[1]] all at(t[index()].far);", state) ==
            [ type, operator, operator, number, operator, keyword, operator, operator, call, operator, operator ]);
        assert(kinds("flags Perm : u8 { r = 4 }", state) ==
            [ keyword, type, operator, type, operator, operator, number, operator ]);
        assert(kinds("be Kind : u8 k; case Kind.a: u8 b;", state) ==
            [ constant, type, operator, type, operator, keyword, operator, operator, type, operator ]);
        assert(kinds("@flags Perm : u16[2] flags;", state) ==
            [ attribute, type, operator, type, operator, number, operator, operator ]);
        assert(kinds("@flags Perm flags; name = flags & mask;", state) ==
            [ attribute, type, operator, keyword, operator, operator, operator ]);
        assert(kinds("detect `x:00`;", state) == [ keyword, str, operator ]);
        assert(kinds("detect sig == 1;", state) == [ keyword, operator, number, operator ]);
        assert(kinds("u8 a in [1, 2]; Kind k; Kind[2] ks;", state) ==
            [ type, keyword, operator, number, operator, number, operator, type, operator, type, operator,
            number, operator, operator ]);

        assert(kinds("u8 a; /* open", state) == [ type, operator, comment ] && state == 1);
        assert(kinds("still", state) == [ comment ] && state == 1);
        assert(kinds("done */ u8 b;", state) == [ comment, type, operator ] && state == 0);
        assert(kinds("/+ a /+ b +/", state) == [ comment ] && state == 2);
        assert(kinds("+/ u8 c;", state) == [ comment, type, operator ] && state == 0);
    }

    foreach (string word; DSL_RESERVED)
    {
        state = 0;
        TextSpan[] s = script_highlight(word, state);
        assert(s.length == 1 && s[0].token != Token.plain, word);
    }
}
