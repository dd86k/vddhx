/// Structure script runner: an IStructure driving StructureBuilder from a Script.
///
/// The top level runs as an explicit frame stack, one top-level span per step,
/// and a copy of that stack and the top-level fields is kept at each step's
/// offset. An edit resumes from the copy at the reparsed span. Struct bodies
/// run recursively inside one step. An inline struct can emit more top-level
/// spans in one step, joined to its first so reparse resumes there.
/// Union members after the first that reads, and at() fields, run quiet,
/// moving the cursor without registering spans.
///
/// Containers open on their first field, so a struct reading nothing leaves no
/// empty span. Every byte ends up covered: a cut or failed check fills the
/// nearest within() region with "unparsed", or ends the parse, the rest
/// becoming "trailing data".
/// Authors: dd86k <dd@dax.moe>
module dsl.run;

import std.algorithm.comparison : max, min;
import std.format : format;
import std.system : Endian;
import std.typecons : Yes;
import std.uni : isGraphical;
import std.utf : decode, isValidDchar, replacementDchar;

import ddlogger;
import patterns : Pattern, matchPattern;

import dsl.ast;
import structure;

/// Value kind.
enum Kind : ubyte
{
    none,
    integer,
    floating,
    bytes,    // in memory
    blob,     // document range, read on use
    pattern,
    order,
    record,
    array,
}

/// Fields of a struct instance.
final class Record
{
    /// Values by field name.
    Value[string] fields;
}

/// Array: its length and newest element, and all of them if indexed.
final class ArrayValue
{
    /// Elements read.
    long length;
    /// Newest element.
    Value last;
    /// Sum of the integer elements.
    long sum;
    /// Every element, if the script indexes the array.
    Value[] items;
}

/// Script value.
struct Value
{
    /// Kind.
    Kind kind;
    /// Integer, or blob offset.
    long i;
    /// Blob length, in bytes.
    long len;
    /// Bytes per character of a blob, in `order` past 1.
    ubyte width = 1;
    /// Floating value.
    double f = 0;
    /// Bytes.
    string s;
    /// Pattern.
    ScriptPattern pat;
    /// Order, or the one a blob's characters are in.
    StructureOrder order;
    /// Record.
    Record rec;
    /// Array.
    ArrayValue arr;
    /// Enum of an integer, for its text, or null.
    EnumDef def;
}

/// Integer value.
private Value vint(long i)
{
    Value v;
    v.kind = Kind.integer;
    v.i = i;
    return v;
}

/// Longest blob read into memory, for comparisons and names.
private enum long BLOB_MAX = 64 * 1024;

/// Longest span name taken from file contents, in characters.
private enum size_t NAME_MAX = 200;

/// Most bytes a character of a name takes, in any encoding.
private enum size_t CHAR_MAX = 4;

/// Text of UTF-16 or, past 2 bytes a character, UTF-32 `units`. What isn't a
/// character becomes U+FFFD, and `valid` false.
private string decodeUnits(const(uint)[] units, uint width, out bool valid)
{
    string text;
    valid = true;
    for (size_t i; i < units.length; ++i)
    {
        uint c = units[i];
        if (width == 2 && c >= 0xd800 && c < 0xdc00 && i + 1 < units.length &&
            units[i + 1] >= 0xdc00 && units[i + 1] < 0xe000)
            c = 0x10000 + ((c - 0xd800) << 10) + (units[++i] - 0xdc00);
        if (isValidDchar(c) == false)
        {
            c = replacementDchar;
            valid = false;
        }
        text ~= cast(dchar) c;
    }
    return text;
}

/// `text` as a span name: UTF-8, with dots for control and other invisible
/// characters and for each byte that isn't UTF-8, cut to NAME_MAX.
private string displayName(string text)
{
    string shown;
    size_t count;
    for (size_t i; i < text.length && count < NAME_MAX; ++count)
    {
        size_t from = i;
        dchar c = decode!(Yes.useReplacementDchar)(text, i);
        if (c == replacementDchar)
        {
            // Decoding may skip several bytes, each one gets a dot.
            if (text[from .. i] != "\uFFFD")
                i = from + 1;
            shown ~= '.';
        }
        else
            shown ~= isGraphical(c) || c == ZWJ ? c : '.';
    }
    return shown;
}

/// Zero-width joiner, invisible but holding emoji together.
private enum dchar ZWJ = '\u200D';

/// Elements reading nothing in a row that end a counted array.
private enum long EMPTY_MAX = 64 * 1024;

/// Deepest struct nesting, against runaway recursion.
private enum int DEPTH_MAX = 64;

/// Unwinds the runner to the nearest within() region, or ends the parse.
private final class Halt : Exception
{
    /// Script fault (logged), not a cut or failed check.
    bool error;
    /// Position, 0 if unknown.
    uint line, col;
    /// File of the struct it came from, set once `placed`.
    string file;
    /// Ditto.
    bool placed;

    /// Halt with `msg` at `line`:`col`.
    this(string msg, bool error, uint line = 0, uint col = 0)
    {
        super(msg);
        this.error = error;
        this.line = line;
        this.col = col;
    }
}

/// Container waiting for its first field.
private struct Rec
{
    string name;
    string file; // of the struct
    int origin;  // Stmt.id of the field holding it
    long length; // -1: measured on close
    bool opened;
    bool inline; // never opens
    StructureOrder order;
}

/// Evaluation scope.
private struct Env
{
    /// Fields of the running struct, or the top-level ones.
    Value[string]* vars;
    /// Whether `vars` is the top level.
    bool top;
    /// End of the enclosing within() region, long.max for the document end.
    long limit;
    /// Newest element, in until conditions.
    Value* last;
}

/// Top-level frame kind.
private enum FrameKind : ubyte
{
    block,
    array,
}

/// Top-level frame.
private struct Frame
{
    FrameKind kind;
    /// End of the enclosing within() region, long.max for the document end.
    long end;
    // block
    Stmt[] stmts;
    size_t index;
    // array
    Stmt decl;
    Value[] args; // for its struct
    long count; // -1: open
    long i;
    long empty; // elements in a row that read nothing
    bool stop;
}

/// Runner state at a top-level offset.
private struct Checkpoint
{
    long at;
    Frame[] frames;
    Value[string] globals;
    StructureOrder order;
    bool done;
}

/// Opening bytes detect patterns are matched against.
enum size_t DSL_HEAD = 64;

/// Bytes a script may read before its last detect condition.
private enum long PROBE_MAX = 256 * 1024;

/// What a statement or an array element counts for in PROBE_MAX.
private enum long PROBE_STEP = 64;

/// Whether a script is for a file, and how sure it is of it.
struct Detection
{
    /// Whether every detect passed.
    bool matches;
    /// Conditions passed, the patterns counting as one.
    int passed;
    /// Fixed bytes of the longest pattern matched.
    size_t fixed;
    /// Line of the condition that failed, or 0.
    uint line;

    /// Whether it's a closer match than `other`.
    bool beats(ref const(Detection) other) const
    {
        if (matches != other.matches)
            return matches;
        return passed != other.passed ? passed > other.passed : fixed > other.fixed;
    }
}

/// Test the detect patterns and conditions of `s` on the `size` bytes `read`
/// gives, running it up to the last condition. A cut, a failed check or a fault
/// before that is a mismatch, so is reading too much.
Detection dsl_probe(Script s, StructureReadFn read, long size)
{
    Detection d;
    if (s.detects() == false)
        return d;
    if (s.detect.length)
    {
        ubyte[DSL_HEAD] buf = void;
        ubyte[] head = read(0, buf);
        bool any;
        foreach (ScriptPattern p; s.detect)
        {
            Pattern pat = s.order == StructureOrder.big ? p.big : p.little;
            if (head.length < p.length || matchPattern(head, pat, 0, 0) < 0)
                continue;
            any = true;
            d.fixed = max(d.fixed, p.fixed);
        }
        if (any == false)
            return d;
        d.passed = 1;
    }
    d.matches = s.probed == 0 || new ScriptStructure(s).probe(read, size, d);
    return d;
}

/// Unwinds a detection run that read too much or failed a condition, past any
/// within().
private final class Refused : Exception
{
    this()
    {
        super("not detected");
    }
}

/// Structure driven by a script.
final class ScriptStructure : IStructure
{
    /// Run `script`.
    this(Script script)
    {
        this.script = script;
        reset();
    }

    string name()
    {
        return script.name;
    }

    /// Script it runs.
    Script source()
    {
        return script;
    }

    /// First script fault message and its `line` and `col`, or null. A fault in
    /// an imported struct names its file, with no `line`.
    string fault(out uint line, out uint col)
    {
        line = faultLine;
        col = faultCol;
        return faultText;
    }

    bool parse(ref StructureBuilder builder, long until)
    {
        b = &builder;
        scope (exit)
            b = null;

        if (forgotten)
            restore();
        if (probing)
        {
            runProbe();
            return false;
        }
        while (finished == false && b.at < until)
            step();
        live = b.at;
        return finished == false;
    }

    void forget()
    {
        forgotten = true;
    }

    /// Run up to the last detect condition over `size` bytes from `read`,
    /// counting those passed in `d`. True if none failed. Use it for nothing else.
    bool probe(StructureReadFn read, long size, ref Detection d)
    {
        probing = true;
        budget = PROBE_MAX;
        StructureReadFn counted = delegate(long at, ubyte[] buf)
        {
            spend(cast(long) buf.length);
            return read(at, buf);
        };
        StructureCache c = structure_bind(this, counted, size);
        StructureSpan span;
        structure_at(c, 0, span); // parses
        d.passed += passed;
        d.line = failedLine;
        return probed;
    }

    private:

    Script script;

    // Detection run, see probe().
    bool probing;
    bool probed;        // every condition passed
    int passed;         // conditions passed
    uint failedLine;    // line of the one that didn't
    long budget;        // bytes left to read

    // Top-level state, saved in checkpoints.
    Frame[] frames;
    Value[string] globals;
    StructureOrder order;
    bool done;      // program over, trailing data next
    bool finished;  // trailing data emitted

    Checkpoint[] checks;
    bool forgotten;
    long live;      // cursor the state above sits at

    // During parse.
    StructureBuilder* b;
    Rec[] recs;
    int depth;
    bool quiet;     // in at() or a union member past the shown one: read, register nothing
    long element = -1; // number of the current array element, -1 outside one
    bool warned;
    string faultText;
    uint faultLine, faultCol;

    /// Run up to the last detect condition, then set `probed`.
    void runProbe()
    {
        try
        {
            // The root block is the only frame between top-level statements.
            while (done == false && (frames.length != 1 || frames[0].index < script.probed))
                step();
            probed = done == false;
        }
        catch (Refused)
            probed = false;
    }

    /// Count `n` bytes against a detection run. Throws Refused past its limit.
    void spend(long n)
    {
        if (probing == false)
            return;
        budget -= n;
        if (budget < 0)
            throw new Refused;
    }

    /// Start over from the top.
    void reset()
    {
        frames = [ Frame(FrameKind.block, long.max, script.top) ];
        globals = null;
        order = script.order;
        done = finished = false;
        checks = null;
        live = 0;
    }

    /// Return to the state at the cursor the cache resumes from.
    void restore()
    {
        forgotten = false;
        recs = null;
        depth = 0;
        quiet = false;

        long r = b.at;
        if (r == 0 || checks.length == 0)
        {
            reset();
            b.at = 0;
            return;
        }
        if (r >= live) // edit past the frontier, nothing parsed depends on it
        {
            b.at = live;
            return;
        }

        size_t low, high = checks.length;
        while (low < high)
        {
            size_t mid = low + (high - low) / 2;
            if (checks[mid].at <= r)
                low = mid + 1;
            else
                high = mid;
        }
        if (low == 0)
        {
            reset();
            b.at = 0;
            return;
        }
        Checkpoint* cp = &checks[low - 1];
        if (cp.at != r)
            logWarning("%s: resuming at %s from a checkpoint at %s", script.file, r, cp.at);
        frames = cp.frames.dup;
        globals = cp.globals.dup;
        order = cp.order;
        done = cp.done;
        finished = false;
        b.at = cp.at;
        checks.length = low;
    }

    /// Run until the next top-level span, or a frame ends.
    void step()
    {
        if (checks.length == 0 || checks[$ - 1].at < b.at)
            checks ~= Checkpoint(b.at, frames.dup, globals.dup, order, done);
        b.joinFrom = b.at; // inline structs may emit several top-level spans
        spend(PROBE_STEP);
        scope (exit)
            b.endStep();

        if (done)
        {
            if (b.at < b.size)
                leaf(StructureRole.data, "trailing data", b.size - b.at, StructureType.none,
                    StructureOrder.none, long.max, -1);
            finished = true;
            return;
        }
        if (frames.length == 0)
        {
            done = true;
            return;
        }

        size_t fi = frames.length - 1;
        try
        {
            final switch (frames[fi].kind)
            {
            case FrameKind.block:
                if (frames[fi].index >= frames[fi].stmts.length)
                {
                    frames.length = fi;
                    return;
                }
                Stmt st = frames[fi].stmts[frames[fi].index++];
                topStatement(st, frames[fi].end);
                break;
            case FrameKind.array:
                arrayStep(fi);
                break;
            }
        }
        catch (Halt h)
        {
            note(h);
            recs = null;
            depth = 0;
            quiet = false;
            foreach_reverse (size_t j, ref Frame f; frames)
                if (f.kind == FrameKind.array && f.decl.within)
                {
                    frames.length = j + 1;
                    frames[j].stop = true;
                    return;
                }
            frames = null;
            done = true;
        }
    }

    /// Top-level env with `limit`.
    Env topEnv(long limit)
    {
        return Env(&globals, true, limit, null);
    }

    /// Run top-level `st`: fields and assignments now, blocks as frames.
    void topStatement(Stmt st, long end)
    {
        Env env = topEnv(end);
        final switch (st.kind)
        {
        case StmtKind.field:
            if (st.at)
                runAt(st, env);
            else if (st.array && isBytes(st) == false)
            {
                Frame f;
                f.kind = FrameKind.array;
                f.decl = st;
                f.args = arguments(st, env);
                f.count = st.count ? count(st.count, env) : -1;
                f.end = st.within ? region(st.within, env) : end;
                frames ~= f;
                Value v;
                v.kind = Kind.array;
                v.arr = new ArrayValue;
                globals[st.name] = v;
            }
            else
                runField(st, env);
            break;
        case StmtKind.order:
            order = orderOf(eval(st.value, env), st.value);
            break;
        case StmtKind.name:
            break; // refused by the parser
        case StmtKind.detect:
            if (probing == false) // the script is picked already
                break;
            if (truthy(eval(st.value, env)) == false)
            {
                failedLine = st.line;
                throw new Refused;
            }
            ++passed;
            break;
        case StmtKind.if_:
            Stmt branch = truthy(eval(st.value, env)) ? st.then : st.else_;
            if (branch)
                frames ~= Frame(FrameKind.block, end, [ branch ]);
            break;
        case StmtKind.switch_:
            Case* c = pick(st, env);
            if (c)
                frames ~= Frame(FrameKind.block, end, c.body);
            break;
        case StmtKind.block:
            frames ~= Frame(FrameKind.block, end, st.body);
            break;
        }
    }

    /// One element of the top-level array at `fi`, or its end.
    void arrayStep(size_t fi)
    {
        Stmt st = frames[fi].decl;
        long end = frames[fi].end;
        bool more = frames[fi].stop == false &&
            (frames[fi].count >= 0 ? frames[fi].i < frames[fi].count : b.at < lim(end));
        if (more == false)
        {
            frames.length = fi;
            if (st.within && b.at < lim(end))
                leaf(StructureRole.data, "unparsed", lim(end) - b.at, StructureType.none,
                    StructureOrder.none, end, -1);
            return;
        }

        Env env = topEnv(end);
        long was = b.at;
        long i = frames[fi].i++;
        Value v = globals[st.name];
        Value last = runElement(st, i, frames[fi].args, env);
        v.arr = append(v.arr, last, st.indexed);
        globals[st.name] = v;
        frames[fi].empty = b.at == was ? frames[fi].empty + 1 : 0;
        frames[fi].stop = ended(st, i, frames[fi].empty, last, env);
    }

    /// Copy of `a` with `v` added, as checkpoints hold on to `a`. Elements
    /// are kept if `keep`.
    static ArrayValue append(ArrayValue a, Value v, bool keep)
    {
        ArrayValue next = new ArrayValue;
        next.length = a.length + 1;
        next.last = v;
        next.sum = a.sum + (v.kind == Kind.integer ? v.i : 0);
        if (keep)
        {
            next.items = a.items; // extended in place, or copied if `a` isn't the newest
            next.items ~= v;
        }
        return next;
    }

    /// Whether array `st` ends after element `i`, `last`, with `empty` elements
    /// in a row having read nothing.
    bool ended(Stmt st, long i, long empty, ref Value last, ref Env env)
    {
        if (empty >= (st.count ? EMPTY_MAX : 1))
            return true;
        if (st.until is null)
            return false;
        long outer = element;
        element = i;
        env.last = &last;
        scope (exit)
        {
            element = outer;
            env.last = null;
        }
        return truthy(eval(st.until, env));
    }

    /// Log a script fault once.
    void note(Halt h)
    {
        if (h.error == false || warned || probing)
            return;
        warned = true;
        string file = h.placed ? h.file : recs.length ? recs[$ - 1].file : script.file;
        logWarning("%s:%u:%u: %s", file, h.line, h.col, h.msg);
        if (file !is script.file) // an imported struct, lines of another file
        {
            faultText = format("%s:%u:%u: %s", file, h.line, h.col, h.msg);
            return;
        }
        faultText = h.msg;
        faultLine = h.line;
        faultCol = h.col;
    }

    /// `limit` cut to the document.
    long lim(long limit)
    {
        return min(limit, b.size);
    }

    /// Order in force.
    StructureOrder current()
    {
        return recs.length ? recs[$ - 1].order : order;
    }

    /// Whether field `st` is one span, characters or a u8 array.
    static bool isBytes(Stmt st)
    {
        return st.type.kind == TypeKind.char_ ||
            (st.type.kind == TypeKind.scalar && st.type.scalar == StructureType.u8 && st.array);
    }

    /// Run statements in a struct.
    void block(Stmt[] stmts, ref Env env)
    {
        foreach (Stmt st; stmts)
            exec(st, env);
    }

    /// Run one statement in a struct.
    void exec(Stmt st, ref Env env)
    {
        spend(PROBE_STEP);
        final switch (st.kind)
        {
        case StmtKind.field:
            if (st.at)
                runAt(st, env);
            else if (st.array && isBytes(st) == false)
                runArray(st, env);
            else
                runField(st, env);
            break;
        case StmtKind.name:
            string text = nameOf(eval(st.value, env));
            Rec* r = &recs[$ - 1];
            r.name = text;
            if (r.opened)
                b.rename(text);
            break;
        case StmtKind.order:
            StructureOrder o = orderOf(eval(st.value, env), st.value);
            if (env.top)
                order = o;
            else
                recs[$ - 1].order = o;
            break;
        case StmtKind.if_:
            if (truthy(eval(st.value, env)))
                exec(st.then, env);
            else if (st.else_)
                exec(st.else_, env);
            break;
        case StmtKind.switch_:
            Case* c = pick(st, env);
            if (c)
                block(c.body, env);
            break;
        case StmtKind.block:
            block(st.body, env);
            break;
        case StmtKind.detect:
            break; // refused by the parser
        }
    }

    /// Case of switch `st` matching its subject, or null.
    Case* pick(Stmt st, ref Env env)
    {
        Value subject = eval(st.value, env);
        Case* fallback;
        foreach (ref Case c; st.cases)
        {
            if (c.values.length == 0)
                fallback = &c;
            foreach (Expr e; c.values)
                if (equal(subject, eval(e, env), e))
                    return &c;
        }
        return fallback;
    }

    /// Non-negative count from `e`.
    long count(Expr e, ref Env env)
    {
        long n = integer(eval(e, env), e);
        if (n < 0)
            throw new Halt(format("negative size %s", n), true, e.line, e.col);
        return n;
    }

    /// End of a within(`e`) region starting at the cursor, kept inside `env`'s.
    long region(Expr e, ref Env env)
    {
        long n = count(e, env);
        long end = n > long.max - b.at ? long.max : b.at + n;
        return min(end, env.limit);
    }

    /// Read field `st` at its at() offset for the value alone, registering
    /// nothing and leaving the cursor. Only its own within() limits it.
    void runAt(Stmt st, ref Env env)
    {
        long offset = integer(eval(st.at, env), st.at);
        if (offset < 0)
            throw new Halt(format("negative offset %s", offset), true, st.at.line, st.at.col);

        long cursor = b.at;
        bool outer = quiet;
        scope (exit)
        {
            b.at = cursor;
            quiet = outer;
        }
        b.at = offset;
        quiet = true;
        Env far = Env(env.vars, env.top, long.max, null);
        if (st.array && isBytes(st) == false)
            runArray(st, far);
        else
            runField(st, far);
        if (b.at >= b.size)
            b.examinedSize();
    }

    /// Run a field that isn't an array of structs or scalars.
    void runField(Stmt st, ref Env env)
    {
        Value v;
        if (st.type.kind == TypeKind.struct_)
        {
            long end = st.within ? region(st.within, env) : -1;
            v = runStruct(st.type.structDef, arguments(st, env), st.display, end, env, st.id);
        }
        else if (isBytes(st))
        {
            long width = structure_type_size(st.type.scalar);
            StructureOrder o = width == 1 ? StructureOrder.none :
                st.order != StructureOrder.none ? st.order : current();
            StructureRole role = st.role != StructureRole.none ? st.role :
                st.type.kind == TypeKind.char_ ? StructureRole.text : StructureRole.data;
            long n = width;
            long rest; // bytes of within() too few for a character
            StructureType type;
            if (st.array)
            {
                if (st.count)
                    n = scaled(count(st.count, env), width);
                else
                {
                    long room = st.within ? region(st.within, env) - b.at : max(lim(env.limit) - b.at, 0);
                    n = room - room % width;
                    rest = st.within ? room - n : 0;
                }
                v = characters(b.at, n, width, o);
            }
            else // one character is a code unit, a number
            {
                v = read(st.type.scalar, b.at, o);
                type = width == 1 ? StructureType.none : st.type.scalar;
            }
            (*env.vars)[st.name] = v;
            leaf(role, st.display, n, type, o, env.limit, st.id);
            if (rest > 0)
                leaf(StructureRole.data, "unparsed", rest, StructureType.none, StructureOrder.none, env.limit, -1);
        }
        else
            v = runScalar(st, st.display, env);

        (*env.vars)[st.name] = v;
        if (st.check && truthy(eval(st.check, env)) == false)
            throw new Halt(format("%s: check failed", st.name), false, st.line, st.col);
    }

    /// Read scalar field `st` named `name`.
    Value runScalar(Stmt st, string name, ref Env env)
    {
        StructureOrder o = st.order != StructureOrder.none ? st.order : current();
        Value v = read(st.type.scalar, b.at, o);
        v.def = st.type.enumDef;
        StructureRole role = st.role != StructureRole.none ? st.role : StructureRole.scalar;
        leaf(role, name, structure_type_size(st.type.scalar), st.type.scalar, o, env.limit,
            st.id, meaning(v));
        return v;
    }

    /// Enum member `v` stands for, "N?" if none, the flags it has set, or null
    /// if neither.
    static string meaning(Value v)
    {
        if (v.def is null)
            return null;
        if (string* name = v.i in v.def.names)
            return *name;
        return v.def.flags ? flagsText(v) : format("%s?", v.i);
    }

    /// Flags set in `v`, like "read | write | 0x100", bits no member has in hex.
    static string flagsText(Value v)
    {
        string text;
        long left = v.i;
        foreach (long bits; v.def.bits)
        {
            // Only members naming a bit none before did.
            if ((v.i & bits) != bits || (left & bits) == 0)
                continue;
            text ~= (text.length ? " | " : null) ~ v.def.names[bits];
            left &= ~bits;
        }
        if (left)
            text ~= format("%s%#x", text.length ? " | " : null, left);
        return text.length ? text : "0";
    }

    /// Values field `st` gives its struct.
    Value[] arguments(Stmt st, ref Env env)
    {
        Value[] args;
        foreach (Expr e; st.args)
            args ~= eval(e, env);
        return args;
    }

    /// Element `i` of array `st`, its struct given `args`.
    Value runElement(Stmt st, long i, Value[] args, ref Env env)
    {
        spend(PROBE_STEP);
        if (st.type.kind != TypeKind.struct_)
            return runScalar(st, format("%s[%s]", st.display, i), env);
        long outer = element;
        element = i;
        scope (exit)
            element = outer;
        return runStruct(st.type.structDef, args, st.display, -1, env, st.id);
    }

    /// Run array `st` of structs or scalars inside a struct.
    void runArray(Stmt st, ref Env env)
    {
        Value[] args = arguments(st, env);
        long n = st.count ? count(st.count, env) : -1;
        Env inner = env;
        if (st.within)
            inner.limit = region(st.within, env);

        Value v;
        v.kind = Kind.array;
        v.arr = new ArrayValue;
        (*env.vars)[st.name] = v;

        try
        {
            long empty;
            for (long i; n >= 0 ? i < n : b.at < lim(inner.limit); ++i)
            {
                long was = b.at;
                Value last = runElement(st, i, args, inner);
                v.arr = append(v.arr, last, st.indexed);
                (*env.vars)[st.name] = v;
                empty = b.at == was ? empty + 1 : 0;
                if (ended(st, i, empty, last, inner))
                    break;
            }
        }
        catch (Halt h)
        {
            if (st.within is null)
                throw h;
            note(h);
        }

        if (st.within && b.at < lim(inner.limit))
            leaf(StructureRole.data, "unparsed", lim(inner.limit) - b.at, StructureType.none,
                StructureOrder.none, inner.limit, -1);
    }

    /// Run struct `d` given `args` as container `name` declared by field `origin`, or into
    /// the open one if inline, limited to `end` if not -1, else to its within.
    Value runStruct(StructDef d, Value[] args, string name, long end, ref Env outer, int origin)
    {
        if (depth >= DEPTH_MAX)
        {
            Halt h = new Halt(format("structs nested deeper than %s", DEPTH_MAX), true, d.line, d.col);
            h.file = d.file;
            h.placed = true;
            throw h;
        }
        ++depth;
        scope (exit)
            --depth;

        long start = b.at;
        Record rec = new Record;
        foreach (size_t i, string param; d.params)
            rec.fields[param] = args[i];
        if (end < 0 && d.within)
        {
            Env given = Env(&rec.fields, false, outer.limit, null);
            try
                end = region(d.within, given);
            catch (Halt h)
            {
                h.file = d.file;
                h.placed = true;
                throw h;
            }
        }
        Env env = Env(&rec.fields, false, end >= 0 ? end : outer.limit, null);
        recs ~= Rec(name, d.file, origin, end >= 0 ? lim(end) - start : -1, false, d.inline, current());
        scope (exit)
        {
            if (recs[$ - 1].opened)
                b.close();
            recs.length -= 1;
        }

        try
        {
            if (d.union_)
                unionBody(d.body, env, start);
            else
                block(d.body, env);
        }
        catch (Halt h)
        {
            if (h.placed == false)
            {
                h.file = d.file;
                h.placed = true;
            }
            if (end < 0)
                throw h;
            note(h);
        }
        if (end >= 0 && b.at < lim(end))
            leaf(StructureRole.data, "unparsed", lim(end) - b.at, StructureType.none,
                StructureOrder.none, end, -1);

        Value v;
        v.kind = Kind.record;
        v.rec = rec;
        return v;
    }

    /// Run union statements `stmts` each from `start`. The first to read bytes
    /// registers spans, the rest only give values. Leave the cursor past the
    /// longest, the bytes the first left becoming "unparsed".
    void unionBody(Stmt[] stmts, ref Env env, long start)
    {
        bool outer = quiet;
        long shown = -1; // end of the member with spans
        long end = start;
        try
        {
            foreach (Stmt st; stmts)
            {
                b.at = start;
                quiet = outer || shown >= 0;
                exec(st, env);
                if (shown < 0 && b.at > start)
                    shown = b.at;
                end = max(end, b.at);
            }
        }
        catch (Halt h)
        {
            // Spans end at the shown member, quiet ones moved only the cursor.
            if (quiet && outer == false)
                b.at = shown;
            quiet = outer;
            throw h;
        }
        quiet = outer;
        b.at = shown >= 0 ? shown : start;
        if (end > b.at)
            leaf(StructureRole.data, "unparsed", end - b.at, StructureType.none,
                StructureOrder.none, env.limit, -1);
    }

    /// Open containers waiting for a field.
    void flush()
    {
        foreach (ref Rec r; recs)
            if (r.opened == false && r.inline == false)
            {
                b.order = r.order;
                b.origin = r.origin;
                b.open(r.name, r.length > 0 ? r.length : -1);
                r.opened = true;
            }
    }

    /// Register `n` bytes at the cursor from field `origin` (-1 for none), cut
    /// at `limit` and the document end. `value` names what a number means, or
    /// null. Throws Halt if cut.
    void leaf(StructureRole role, string name, long n, StructureType type,
        StructureOrder o, long limit, int origin, string value = null)
    {
        long room = lim(limit) - b.at;
        if (room < 0)
            room = 0;
        bool cut = n > room;
        if (cut)
        {
            n = room;
            type = StructureType.none;
            o = StructureOrder.none;
        }
        if (quiet) // no span covers what it used
        {
            b.at += n;
            b.examined(b.at);
            if (b.at >= b.size || (cut && limit > b.size))
                b.examinedSize();
        }
        else if (n > 0)
        {
            flush();
            b.order = o;
            b.origin = origin;
            if (type != StructureType.none)
                b.scalar(role, name, type, value);
            else
                b.field(role, name, n, o);
        }
        if (cut)
            throw new Halt(format("%s: cut", name), false);
    }

    /// Number of `type` at `at` in order `o` (little-endian if none), 0 past
    /// the end.
    Value read(StructureType type, long at, StructureOrder o)
    {
        size_t width = structure_type_size(type);
        Endian e = o == StructureOrder.big ? Endian.bigEndian : Endian.littleEndian;
        ulong raw = b.peekAt(at, width, e);

        Value v;
        v.kind = Kind.integer;
        final switch (type)
        {
        case StructureType.none:
            break;
        case StructureType.u8, StructureType.u16, StructureType.u32, StructureType.u64:
            v.i = cast(long) raw;
            break;
        case StructureType.i8:
            v.i = cast(byte) raw;
            break;
        case StructureType.i16:
            v.i = cast(short) raw;
            break;
        case StructureType.i32:
            v.i = cast(int) raw;
            break;
        case StructureType.i64:
            v.i = cast(long) raw;
            break;
        case StructureType.f32:
            uint bits = cast(uint) raw;
            v.kind = Kind.floating;
            v.f = *cast(float*) &bits;
            break;
        case StructureType.f64:
            v.kind = Kind.floating;
            v.f = *cast(double*) &raw;
            break;
        }
        return v;
    }

    /// `n` characters of `width` bytes, in bytes.
    static long scaled(long n, long width)
    {
        return n > long.max / width ? long.max : n * width;
    }

    /// Blob of `len` bytes at `at`, characters of `width` bytes in order `o`.
    static Value characters(long at, long len, long width, StructureOrder o)
    {
        Value v;
        v.kind = Kind.blob;
        v.i = at;
        v.len = len;
        v.width = cast(ubyte) width;
        v.order = o;
        return v;
    }

    /// Bytes of `v` (bytes or blob). Throws Halt for other kinds.
    string bytesOf(Value v, Expr at)
    {
        if (v.kind == Kind.bytes)
            return v.s;
        if (v.kind != Kind.blob)
            throw new Halt("expected bytes or text", true, at.line, at.col);
        if (v.len > BLOB_MAX)
            throw new Halt(format("field of %s bytes is too large to compare", v.len), true, at.line, at.col);
        ubyte[] buf = new ubyte[cast(size_t) v.len];
        ubyte[] got = b.read(v.i, buf);
        return cast(string) got;
    }

    /// Code units in `raw`, characters of `width` bytes in order `o`.
    static uint[] unitsOf(const(ubyte)[] raw, uint width, StructureOrder o)
    {
        uint[] units = new uint[raw.length / width];
        foreach (size_t i, ref uint unit; units)
            foreach (size_t j; 0 .. width)
            {
                size_t shift = o == StructureOrder.big ? width - 1 - j : j;
                unit |= raw[i * width + j] << (shift * 8);
            }
        return units;
    }

    /// UTF-8 text of `v` (bytes or blob), `valid` false if some of its char16
    /// or char32 characters aren't Unicode. Throws Halt for other kinds.
    string decoded(Value v, Expr at, out bool valid)
    {
        string raw = bytesOf(v, at);
        valid = true;
        if (v.width == 1)
            return raw;
        return decodeUnits(unitsOf(cast(const(ubyte)[]) raw, v.width, v.order), v.width, valid);
    }

    /// Whether `a` and `c` (bytes or blobs) are the same text.
    bool sameText(Value a, Value c, Expr at)
    {
        if (a.width == 1 && c.width == 1)
            return bytesOf(a, at) == bytesOf(c, at);
        if (a.width == c.width)
            return unitsOf(cast(const(ubyte)[]) bytesOf(a, at), a.width, a.order) ==
                unitsOf(cast(const(ubyte)[]) bytesOf(c, at), c.width, c.order);
        bool validA, validC;
        string x = decoded(a, at, validA);
        string y = decoded(c, at, validC);
        return validA && validC && x == y;
    }

    /// Sum of the bytes or characters of `v` (bytes or blob), read in steps.
    long byteSum(Value v)
    {
        long sum;
        if (v.kind == Kind.bytes)
        {
            foreach (char c; v.s)
                sum += cast(ubyte) c;
            return sum;
        }
        ubyte[] buf = new ubyte[16 * 1024];
        for (long at = v.i, end = v.i + v.len; at < end;)
        {
            ubyte[] got = b.read(at, buf[0 .. cast(size_t) min(cast(long) buf.length, end - at)]);
            if (got.length == 0)
                break;
            if (v.width == 1)
                foreach (ubyte c; got)
                    sum += c;
            else
                foreach (uint unit; unitsOf(got, v.width, v.order))
                    sum += unit;
            at += cast(long) got.length;
        }
        return sum;
    }

    /// Integer of `v`. Throws Halt for other kinds.
    long integer(Value v, Expr at)
    {
        if (v.kind == Kind.integer)
            return v.i;
        if (v.kind == Kind.floating)
            return cast(long) v.f;
        throw new Halt("expected a number", true, at.line, at.col);
    }

    /// Order of `v`. Throws Halt for other kinds.
    StructureOrder orderOf(Value v, Expr at)
    {
        if (v.kind != Kind.order)
            throw new Halt("expected le or be", true, at.line, at.col);
        return v.order;
    }

    /// Whether `v` counts as true.
    static bool truthy(Value v)
    {
        final switch (v.kind)
        {
        case Kind.none:     return false;
        case Kind.integer:  return v.i != 0;
        case Kind.floating: return v.f != 0;
        case Kind.bytes:    return v.s.length > 0;
        case Kind.blob:     return v.len > 0;
        case Kind.pattern, Kind.order, Kind.record, Kind.array:
            return true;
        }
    }

    /// Text of `v` for ~ and names.
    string textOf(Value v, Expr at)
    {
        final switch (v.kind)
        {
        case Kind.integer:  return v.def ? meaning(v) : format("%s", v.i);
        case Kind.floating: return format("%g", v.f);
        case Kind.bytes, Kind.blob:
            bool valid;
            return decoded(v, at, valid);
        case Kind.order:    return v.order == StructureOrder.big ? "be" : "le";
        case Kind.none, Kind.pattern, Kind.record, Kind.array:
            throw new Halt("expected text or a number", true, at.line, at.col);
        }
    }

    /// Span name from `v`, see displayName.
    string nameOf(Value v)
    {
        if (v.kind == Kind.blob && v.len > NAME_MAX * CHAR_MAX)
            v.len = NAME_MAX * CHAR_MAX;
        final switch (v.kind)
        {
        case Kind.integer:  return v.def ? meaning(v) : format("%s", v.i);
        case Kind.floating: return format("%g", v.f);
        case Kind.bytes, Kind.blob:
            bool valid;
            return displayName(decoded(v, null, valid));
        case Kind.order:    return v.order == StructureOrder.big ? "be" : "le";
        case Kind.none, Kind.pattern, Kind.record, Kind.array:
            return "?";
        }
    }

    /// Whether `a` equals `b`: values, bytes, or bytes matching a pattern.
    bool equal(Value a, Value b, Expr at)
    {
        if (b.kind == Kind.pattern)
        {
            Value t = a;
            a = b;
            b = t;
        }
        if (a.kind == Kind.pattern)
        {
            if (b.kind != Kind.bytes && b.kind != Kind.blob)
                throw new Halt("a pattern compares with bytes or text", true, at.line, at.col);
            if ((b.kind == Kind.blob ? b.len : cast(long) b.s.length) != cast(long) a.pat.length)
                return false;
            StructureOrder o = b.width > 1 ? b.order : current();
            Pattern pat = o == StructureOrder.big ? a.pat.big : a.pat.little;
            ubyte[] hay = cast(ubyte[]) bytesOf(b, at).dup;
            return hay.length == a.pat.length && matchPattern(hay, pat, 0, 0) >= 0;
        }

        bool aBytes = a.kind == Kind.bytes || a.kind == Kind.blob;
        bool bBytes = b.kind == Kind.bytes || b.kind == Kind.blob;
        if (aBytes && bBytes)
            return sameText(a, b, at);
        if (a.kind == Kind.order && b.kind == Kind.order)
            return a.order == b.order;
        if (a.kind == Kind.integer && b.kind == Kind.integer)
            return a.i == b.i;
        if ((a.kind == Kind.integer || a.kind == Kind.floating) &&
            (b.kind == Kind.integer || b.kind == Kind.floating))
            return number(a) == number(b);
        throw new Halt("these values can't be compared", true, at.line, at.col);
    }

    /// `v` as a double.
    static double number(Value v)
    {
        return v.kind == Kind.floating ? v.f : cast(double) v.i;
    }

    /// Field `name` in `env`.
    Value lookup(string name, ref Env env, Expr at)
    {
        if (Value* v = name in *env.vars)
            return *v;
        if (env.top == false)
            if (Value* v = name in globals)
                return *v;
        throw new Halt(format("%s isn't read yet here", name), true, at.line, at.col);
    }

    /// Element `i` of array `a`, or character `i` of a text field, u8 array or
    /// string.
    Value elementOf(Value a, long i, Expr at)
    {
        long length = a.kind == Kind.array ? a.arr.length :
            a.kind == Kind.blob ? a.len / a.width : cast(long) a.s.length;
        if (a.kind != Kind.array && a.kind != Kind.blob && a.kind != Kind.bytes)
            throw new Halt("expected an array or bytes", true, at.line, at.col);
        if (i < 0 || i >= length)
            throw new Halt(format("index %s is outside an array of %s", i, length), true, at.line, at.col);
        if (a.kind == Kind.array && a.arr.items.length != length)
            throw new Halt("the elements of this array weren't kept", true, at.line, at.col);
        if (a.kind == Kind.array)
            return a.arr.items[cast(size_t) i];
        if (a.kind == Kind.blob)
            return read(structure_unsigned(a.width), a.i + i * a.width, a.order);
        return vint(cast(ubyte) a.s[cast(size_t) i]);
    }

    /// Whether the bytes at the cursor match `p`, false past the end.
    bool peekMatch(ScriptPattern p)
    {
        ubyte[STRUCTURE_LOOKAHEAD] buf;
        ubyte[] got = b.read(b.at, buf[0 .. p.length]);
        Pattern pat = current() == StructureOrder.big ? p.big : p.little;
        return got.length == p.length && matchPattern(got, pat, 0, 0) >= 0;
    }

    /// Distance from the cursor to the nearest match of any of `pats` in the
    /// region, or to the region's end. Matches fit in `most` bytes, which is the
    /// distance without one. 0 or less comes back as is. Past a `width` of 1,
    /// all of these count characters of `width` bytes, and matches start on one.
    /// Patterns are read in order `o`, or the one in force if none.
    long find(ScriptPattern[] pats, long most, uint width, StructureOrder o, ref Env env)
    {
        if (most <= 0)
            return most;
        most = scaled(most, width);
        bool big = (o != StructureOrder.none ? o : current()) == StructureOrder.big;
        size_t longest;
        foreach (ScriptPattern p; pats)
            longest = max(longest, p.length);
        long from = b.at;
        long end = lim(env.limit);
        if (end <= from) // at() past the end
        {
            b.examinedSize();
            return 0;
        }
        if (most < end - from)
            end = from + most;
        ubyte[] buf = new ubyte[cast(size_t) min(16 * 1024, end - from)];
        long pos = from;
        while (pos < end)
        {
            size_t want = cast(size_t) min(cast(long) buf.length, end - pos);
            ubyte[] got = b.scanRead(pos, buf[0 .. want]);
            bool last = got.length < want || pos + cast(long) got.length >= end;
            // Starts past this go to the next read, where every pattern fits.
            size_t stop = last ? got.length : got.length - longest + 1;
            stop = (stop + width - 1) / width * width;
            for (size_t h; h < stop; h += width)
                foreach (ScriptPattern p; pats)
                    if (h + p.length <= got.length && matchPattern(got, big ? p.big : p.little, h, 0) >= 0)
                    {
                        long hit = pos + cast(long) h;
                        // A longer pattern may start before the hit and end later.
                        b.examined(hit + cast(long) longest);
                        if (hit + cast(long) longest > b.size)
                            b.examinedSize();
                        return (hit - from) / width;
                    }
            if (last)
                break;
            pos += cast(long) stop;
        }
        b.examined(end);
        if (end == b.size)
            b.examinedSize();
        return (end - from) / width;
    }

    /// Value of `e` in `env`.
    Value eval(Expr e, ref Env env)
    {
        final switch (e.kind)
        {
        case ExprKind.integer, ExprKind.boolean:
            Value v = vint(e.value);
            v.def = e.type.enumDef;
            return v;
        case ExprKind.floating:
            Value v;
            v.kind = Kind.floating;
            v.f = e.real_;
            return v;
        case ExprKind.string_:
            Value v;
            v.kind = Kind.bytes;
            v.s = e.text;
            return v;
        case ExprKind.pattern:
            Value v;
            v.kind = Kind.pattern;
            v.pat = e.pat;
            return v;
        case ExprKind.order:
            Value v;
            v.kind = Kind.order;
            v.order = e.order;
            return v;
        case ExprKind.ident:
            return lookup(e.text, env, e);
        case ExprKind.member:
            Value a = eval(e.a, env);
            if (a.kind == Kind.record)
            {
                if (Value* v = e.text in a.rec.fields)
                    return *v;
                throw new Halt(format("%s isn't read in that struct", e.text), true, e.line, e.col);
            }
            if (e.text == "length")
            {
                if (a.kind == Kind.array)
                    return vint(a.arr.length);
                if (a.kind == Kind.blob)
                    return vint(a.len / a.width);
                if (a.kind == Kind.bytes)
                    return vint(cast(long) a.s.length);
            }
            if (e.text == "last" && a.kind == Kind.array)
            {
                if (a.arr.length == 0)
                    throw new Halt("empty array has no last", true, e.line, e.col);
                return a.arr.last;
            }
            if (e.text == "sum")
            {
                if (a.kind == Kind.array && (a.arr.length == 0 || a.arr.last.kind == Kind.integer))
                    return vint(a.arr.sum);
                if (a.kind == Kind.bytes || a.kind == Kind.blob)
                    return vint(byteSum(a));
            }
            throw new Halt(format("no member '%s' here", e.text), true, e.line, e.col);
        case ExprKind.index:
            return elementOf(eval(e.a, env), integer(eval(e.b, env), e.b), e);
        case ExprKind.unary:
            Value a = eval(e.a, env);
            final switch (e.op)
            {
            case Op.not:
                return vint(truthy(a) == false);
            case Op.neg:
                if (a.kind == Kind.floating)
                {
                    a.f = -a.f;
                    return a;
                }
                return vint(-integer(a, e));
            case Op.compl:
                return vint(~integer(a, e));
            case Op.add, Op.sub, Op.mul, Op.div, Op.mod, Op.cat, Op.and, Op.or, Op.xor,
                Op.shl, Op.shr, Op.eq, Op.ne, Op.lt, Op.le, Op.gt, Op.ge,
                Op.andand, Op.oror, Op.in_, Op.notin:
                assert(false, "binary operator in a unary node");
            }
        case ExprKind.binary:
            return binary(e, env);
        case ExprKind.cond:
            return truthy(eval(e.a, env)) ? eval(e.b, env) : eval(e.c, env);
        case ExprKind.here:
            return vint(b.at);
        case ExprKind.dollar:
            if (env.limit > b.size)
                b.examinedSize();
            else
                b.examined(env.limit);
            long left = lim(env.limit) - b.at;
            return vint(max(left, 0));
        case ExprKind.last:
            if (env.last is null)
                throw new Halt("no element yet", true, e.line, e.col);
            return *env.last;
        case ExprKind.element:
            if (element < 0)
                throw new Halt("index() outside an array element", true, e.line, e.col);
            return vint(element);
        case ExprKind.peek:
            if (e.pat !is null)
                return vint(peekMatch(e.pat));
            if (e.a !is null)
            {
                long width = structure_type_size(e.type.scalar);
                long n = scaled(count(e.a, env), width);
                if (n > STRUCTURE_LOOKAHEAD)
                    throw new Halt(format("peek reads at most %s bytes, not %s", STRUCTURE_LOOKAHEAD, n),
                        true, e.a.line, e.a.col);
                return characters(b.at, n, width, current());
            }
            Value v = read(e.type.scalar, b.at, current());
            v.def = e.type.enumDef;
            return v;
        case ExprKind.convert:
            Value v = vint(integer(eval(e.a, env), e.a));
            v.def = e.type.enumDef;
            return v;
        case ExprKind.find:
            uint width = cast(uint) max(structure_type_size(e.type.scalar), 1);
            return vint(find(e.pats, e.a is null ? long.max : integer(eval(e.a, env), e.a), width, e.order, env));
        }
    }

    /// Value of binary `e`.
    Value binary(Expr e, ref Env env)
    {
        switch (e.op)
        {
        case Op.andand:
            return vint(truthy(eval(e.a, env)) && truthy(eval(e.b, env)));
        case Op.oror:
            return vint(truthy(eval(e.a, env)) || truthy(eval(e.b, env)));
        case Op.in_, Op.notin:
            Value a = eval(e.a, env);
            bool found;
            foreach (Expr x; e.list)
                if (equal(a, eval(x, env), x))
                {
                    found = true;
                    break;
                }
            return vint(found == (e.op == Op.in_));
        default:
        }

        Value a = eval(e.a, env);
        Value c = eval(e.b, env);
        switch (e.op)
        {
        case Op.eq:
            return vint(equal(a, c, e));
        case Op.ne:
            return vint(equal(a, c, e) == false);
        case Op.cat:
            Value v;
            v.kind = Kind.bytes;
            v.s = textOf(a, e.a) ~ textOf(c, e.b);
            return v;
        default:
        }

        if (a.kind == Kind.floating || c.kind == Kind.floating)
        {
            double x = number(numeric(a, e.a));
            double y = number(numeric(c, e.b));
            switch (e.op)
            {
            case Op.add: return floating(x + y);
            case Op.sub: return floating(x - y);
            case Op.mul: return floating(x * y);
            case Op.div: return floating(x / y);
            case Op.lt:  return vint(x < y);
            case Op.le:  return vint(x <= y);
            case Op.gt:  return vint(x > y);
            case Op.ge:  return vint(x >= y);
            default:
                throw new Halt("integer operator on a floating value", true, e.line, e.col);
            }
        }

        long x = integer(a, e.a);
        long y = integer(c, e.b);
        switch (e.op)
        {
        case Op.add: return vint(x + y);
        case Op.sub: return vint(x - y);
        case Op.mul: return vint(x * y);
        case Op.div, Op.mod:
            if (y == 0)
                throw new Halt("division by zero", true, e.line, e.col);
            if (y == -1) // long.min / -1 traps
                return vint(e.op == Op.div ? -x : 0);
            return vint(e.op == Op.div ? x / y : x % y);
        case Op.and: return vint(x & y);
        case Op.or:  return vint(x | y);
        case Op.xor: return vint(x ^ y);
        case Op.shl: return vint(y < 0 || y > 63 ? 0 : x << y);
        case Op.shr: return vint(y < 0 || y > 63 ? 0 : cast(long)(cast(ulong) x >> y));
        case Op.lt:  return vint(x < y);
        case Op.le:  return vint(x <= y);
        case Op.gt:  return vint(x > y);
        case Op.ge:  return vint(x >= y);
        default:
            assert(false, "unhandled operator");
        }
    }

    /// `v` if a number. Throws Halt otherwise.
    Value numeric(Value v, Expr at)
    {
        if (v.kind != Kind.integer && v.kind != Kind.floating)
            throw new Halt("expected a number", true, at.line, at.col);
        return v;
    }

    /// Floating value.
    static Value floating(double f)
    {
        Value v;
        v.kind = Kind.floating;
        v.f = f;
        return v;
    }
}
