/// Structure script tokenizer: D-like tokens plus backtick ddhx patterns.
/// Authors: dd86k <dd@dax.moe>
module dsl.lexer;

import std.ascii : isAlpha, isAlphaNum, isDigit, isHexDigit;
import std.conv : to;
import std.format : format;
import std.typecons : Yes;
import std.utf : decode, replacementDchar;

import address : address_digit;

/// Token kind.
enum Tok : ubyte
{
    end,
    ident,
    integer,
    floating,
    string_,  // "..." with D escapes, or 'c' as an integer
    pattern,  // `...` ddhx pattern, raw
    lbrace, rbrace, lparen, rparen, lbracket, rbracket,
    semicolon, colon, comma, dot, question, at, dollar,
    not, tilde, plus, minus, star, slash, percent,
    amp, pipe, caret, lt, gt, assign,
    eq, ne, le, ge, shl, shr, andand, oror,
}

/// Token text for messages.
immutable string[] TOK_TEXT = [
    "end of file", "identifier", "integer", "number", "string", "pattern",
    "{", "}", "(", ")", "[", "]",
    ";", ":", ",", ".", "?", "@", "$",
    "!", "~", "+", "-", "*", "/", "%",
    "&", "|", "^", "<", ">", "=",
    "==", "!=", "<=", ">=", "<<", ">>", "&&", "||",
];

/// Token with its position.
struct Token
{
    /// Kind.
    Tok kind;
    /// Identifier, string contents (escapes applied), or pattern text.
    string text;
    /// Integer or character value.
    long value;
    /// Floating value.
    double real_;
    /// 1-based line and column.
    uint line, col;
}

/// Script error with its position.
class ScriptError : Exception
{
    /// 1-based line and column, 0 if unknown.
    uint line, col;

    /// Error `msg` at `line`:`col`.
    this(string msg, uint line, uint col)
    {
        super(msg);
        this.line = line;
        this.col = col;
    }
}

/// Split `src` into tokens, ending with Tok.end. Throws ScriptError.
Token[] dsl_lex(string src)
{
    Token[] toks;
    size_t i;
    uint line = 1;
    size_t lineStart;

    /// Column of `pos`.
    uint colOf(size_t pos)
    {
        return cast(uint)(pos - lineStart + 1);
    }

    /// Throw at `pos`.
    void fail(size_t pos, string msg)
    {
        throw new ScriptError(msg, line, colOf(pos));
    }

    /// Advance past a newline at `i`, keeping line counts.
    void newline()
    {
        ++line;
        lineStart = i + 1;
    }

    while (true)
    {
        // Whitespace and comments.
        while (i < src.length)
        {
            char c = src[i];
            if (c == '\n')
            {
                newline();
                ++i;
            }
            else if (c == ' ' || c == '\t' || c == '\r')
                ++i;
            else if (c == '/' && i + 1 < src.length && src[i + 1] == '/')
            {
                while (i < src.length && src[i] != '\n')
                    ++i;
            }
            else if (c == '/' && i + 1 < src.length && src[i + 1] == '*')
            {
                size_t from = i;
                i += 2;
                while (i + 1 < src.length && (src[i] != '*' || src[i + 1] != '/'))
                {
                    if (src[i] == '\n')
                        newline();
                    ++i;
                }
                if (i + 1 >= src.length)
                    fail(from, "unterminated comment");
                i += 2;
            }
            else if (c == '/' && i + 1 < src.length && src[i + 1] == '+')
            {
                size_t from = i;
                int nest = 1;
                i += 2;
                while (nest > 0)
                {
                    if (i + 1 >= src.length)
                        fail(from, "unterminated comment");
                    if (src[i] == '/' && src[i + 1] == '+')
                    {
                        ++nest;
                        i += 2;
                    }
                    else if (src[i] == '+' && src[i + 1] == '/')
                    {
                        --nest;
                        i += 2;
                    }
                    else
                    {
                        if (src[i] == '\n')
                            newline();
                        ++i;
                    }
                }
            }
            else
                break;
        }

        Token t;
        t.line = line;
        t.col = colOf(i);
        if (i >= src.length)
        {
            t.kind = Tok.end;
            toks ~= t;
            return toks;
        }

        char c = src[i];
        if (isIdentStart(c))
        {
            size_t from = i;
            while (i < src.length && isIdentChar(src[i]))
                ++i;
            t.kind = Tok.ident;
            t.text = src[from .. i];
        }
        else if (isDigit(c))
            i = lexNumber(src, i, t, &fail);
        else if (c == '"')
            i = lexString(src, i, t, &fail);
        else if (c == '\'')
            i = lexChar(src, i, t, &fail);
        else if (c == '`')
        {
            size_t from = ++i;
            while (i < src.length && src[i] != '`')
            {
                if (src[i] == '\n')
                    fail(from - 1, "unterminated pattern");
                ++i;
            }
            if (i >= src.length)
                fail(from - 1, "unterminated pattern");
            t.kind = Tok.pattern;
            t.text = src[from .. i++];
        }
        else
        {
            char n = i + 1 < src.length ? src[i + 1] : 0;
            Tok two = Tok.end;
            switch (c)
            {
            case '=': two = n == '=' ? Tok.eq : Tok.end; break;
            case '!': two = n == '=' ? Tok.ne : Tok.end; break;
            case '<': two = n == '=' ? Tok.le : n == '<' ? Tok.shl : Tok.end; break;
            case '>': two = n == '=' ? Tok.ge : n == '>' ? Tok.shr : Tok.end; break;
            case '&': two = n == '&' ? Tok.andand : Tok.end; break;
            case '|': two = n == '|' ? Tok.oror : Tok.end; break;
            default:
            }
            if (two != Tok.end)
            {
                t.kind = two;
                i += 2;
            }
            else
            {
                switch (c)
                {
                case '{': t.kind = Tok.lbrace; break;
                case '}': t.kind = Tok.rbrace; break;
                case '(': t.kind = Tok.lparen; break;
                case ')': t.kind = Tok.rparen; break;
                case '[': t.kind = Tok.lbracket; break;
                case ']': t.kind = Tok.rbracket; break;
                case ';': t.kind = Tok.semicolon; break;
                case ':': t.kind = Tok.colon; break;
                case ',': t.kind = Tok.comma; break;
                case '.': t.kind = Tok.dot; break;
                case '?': t.kind = Tok.question; break;
                case '@': t.kind = Tok.at; break;
                case '$': t.kind = Tok.dollar; break;
                case '!': t.kind = Tok.not; break;
                case '~': t.kind = Tok.tilde; break;
                case '+': t.kind = Tok.plus; break;
                case '-': t.kind = Tok.minus; break;
                case '*': t.kind = Tok.star; break;
                case '/': t.kind = Tok.slash; break;
                case '%': t.kind = Tok.percent; break;
                case '&': t.kind = Tok.amp; break;
                case '|': t.kind = Tok.pipe; break;
                case '^': t.kind = Tok.caret; break;
                case '<': t.kind = Tok.lt; break;
                case '>': t.kind = Tok.gt; break;
                case '=': t.kind = Tok.assign; break;
                default:
                    fail(i, format("unexpected character '%s'", c));
                }
                ++i;
            }
        }
        toks ~= t;
    }
}

/// Whether `c` starts an identifier.
private bool isIdentStart(char c)
{
    return isAlpha(c) || c == '_';
}

/// Whether `c` continues an identifier.
private bool isIdentChar(char c)
{
    return isAlphaNum(c) || c == '_';
}

/// Lex a number at `i` into `t` (0x, 0b, decimal, `_` separators, decimal
/// fractions), the index past it.
private size_t lexNumber(string src, size_t i, ref Token t, void delegate(size_t, string) fail)
{
    size_t from = i;
    uint radix = 10;
    if (src[i] == '0' && i + 1 < src.length && (src[i + 1] == 'x' || src[i + 1] == 'X'))
    {
        radix = 16;
        i += 2;
    }
    else if (src[i] == '0' && i + 1 < src.length && (src[i + 1] == 'b' || src[i + 1] == 'B'))
    {
        radix = 2;
        i += 2;
    }

    ulong value;
    bool digits;
    bool overflow;
    for (; i < src.length; ++i)
    {
        char c = src[i];
        if (c == '_')
            continue;
        int d = address_digit(c);
        if (d < 0 || d >= radix)
            break;
        ulong next = value * radix + d;
        if (next / radix != value)
            overflow = true;
        value = next;
        digits = true;
    }
    if (digits == false)
        fail(from, "number without digits");
    if (overflow)
        fail(from, "number too large");

    // Decimal fraction: 1.5, not 1..2 or 1.member
    if (radix == 10 && i + 1 < src.length && src[i] == '.' && isDigit(src[i + 1]))
    {
        import std.array : replace;
        ++i;
        while (i < src.length && (isDigit(src[i]) || src[i] == '_'))
            ++i;
        t.kind = Tok.floating;
        t.real_ = src[from .. i].replace("_", "").to!double;
        return i;
    }

    if (i < src.length && isIdentChar(src[i]))
        fail(i, "bad digit in number");
    t.kind = Tok.integer;
    t.value = cast(long) value;
    return i;
}

/// Read one escape after the backslash at `i` into `out_`, the index past it.
private size_t lexEscape(string src, size_t i, ref string out_, void delegate(size_t, string) fail)
{
    if (i + 1 >= src.length)
        fail(i, "unterminated escape");
    char e = src[i + 1];
    switch (e)
    {
    case 'n': out_ ~= '\n'; break;
    case 't': out_ ~= '\t'; break;
    case 'r': out_ ~= '\r'; break;
    case '0': out_ ~= '\0'; break;
    case '\\': out_ ~= '\\'; break;
    case '"': out_ ~= '"'; break;
    case '\'': out_ ~= '\''; break;
    case 'x':
        if (i + 3 >= src.length || isHexDigit(src[i + 2]) == false || isHexDigit(src[i + 3]) == false)
            fail(i, "\\x needs two hex digits");
        out_ ~= cast(char) src[i + 2 .. i + 4].to!ubyte(16);
        return i + 4;
    default:
        fail(i, format("unknown escape '\\%s'", e));
    }
    return i + 2;
}

/// Lex a "string" at `i` into `t`, the index past it.
private size_t lexString(string src, size_t i, ref Token t, void delegate(size_t, string) fail)
{
    size_t from = i++;
    string text;
    while (true)
    {
        if (i >= src.length || src[i] == '\n')
            fail(from, "unterminated string");
        char c = src[i];
        if (c == '"')
            break;
        if (c == '\\')
            i = lexEscape(src, i, text, fail);
        else
        {
            text ~= c;
            ++i;
        }
    }
    t.kind = Tok.string_;
    t.text = text;
    return i + 1;
}

/// Lex a 'c' character at `i` into `t` as an integer, its code point, the index
/// past it.
private size_t lexChar(string src, size_t i, ref Token t, void delegate(size_t, string) fail)
{
    size_t from = i++;
    bool found;
    if (i < src.length && src[i] == '\\')
    {
        string text;
        i = lexEscape(src, i, text, fail);
        t.value = cast(ubyte) text[0];
        found = true;
    }
    else if (i < src.length && src[i] != '\'' && src[i] != '\n')
    {
        dchar c = decode!(Yes.useReplacementDchar)(src, i);
        t.value = c;
        found = c != replacementDchar;
    }
    if (found == false || i >= src.length || src[i] != '\'')
        fail(from, "character literal needs one character");
    t.kind = Tok.integer;
    return i + 1;
}

unittest
{
    Token[] t = dsl_lex("u32 x == 0x1F_00; // c\n/+ a /+ b +/ +/ `x:89 utf8:PNG` \"a\\n\" 'P' 1.5 <= !in");
    assert(t[0].kind == Tok.ident && t[0].text == "u32");
    assert(t[2].kind == Tok.eq);
    assert(t[3].kind == Tok.integer && t[3].value == 0x1f00);
    assert(t[5].kind == Tok.pattern && t[5].text == "x:89 utf8:PNG" && t[5].line == 2);
    assert(t[6].kind == Tok.string_ && t[6].text == "a\n");
    assert(t[7].kind == Tok.integer && t[7].value == 'P');
    assert(t[8].kind == Tok.floating && t[8].real_ == 1.5);
    assert(t[9].kind == Tok.le);
    assert(t[10].kind == Tok.not && t[11].text == "in");
    assert(t[$ - 1].kind == Tok.end);

    assert(dsl_lex("'é'")[0].value == 0xe9);
    assert(dsl_lex(`'\xe9'`)[0].value == 0xe9);

    import std.exception : assertThrown;
    assertThrown!ScriptError(dsl_lex("'ab'"));
    assertThrown!ScriptError(dsl_lex("''"));
    assertThrown!ScriptError(dsl_lex("'\xe9'"));
    assertThrown!ScriptError(dsl_lex("\"open"));
    assertThrown!ScriptError(dsl_lex("`open"));
    assertThrown!ScriptError(dsl_lex("0x"));
    assertThrown!ScriptError(dsl_lex("12ab"));
    assertThrown!ScriptError(dsl_lex("#"));
}
