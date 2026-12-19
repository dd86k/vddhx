local $/; $_ = <STDIN>;
s{        \+\+pos;
        switch \(t.text\)
        \{
        case "true", "false":}{        // Built-ins read as calls, so a field may share their name.
        bool call = ahead(1).kind == Tok.lparen;
        bool peek = t.text == "peek" && ahead(1).kind == Tok.not &&
            (ahead(2).kind != Tok.ident || ahead(2).text != "in");
        ++pos;
        switch (call || peek ? t.text : null)
        {
        case "here":
            expect(Tok.lparen);
            expect(Tok.rparen);
            return node(ExprKind.here, t);
        case "last":
            expect(Tok.lparen);
            expect(Tok.rparen);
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
            do
            {
                Token p = expect(Tok.pattern);
                e.pats ~= pattern(p);
                if (e.pats[\$ - 1].length > STRUCTURE_LOOKAHEAD)
                    fail(p, format("find patterns are at most %s bytes", STRUCTURE_LOOKAHEAD));
            }
            while (take(Tok.comma));
            expect(Tok.rparen);
            return e;
        case null:
            break;
        default:
            fail(t, format("'%s' isn't a built-in, here() last() peek!T find(...) are", t.text));
        }

        switch (t.text)
        {
        case "true", "false":} or die "a";
s{        case "here":
            return node\(ExprKind.here, t\);
        case "last":
            return node\(ExprKind.last, t\);
        case "peek":.*?            expect\(Tok.rparen\);
            return e;
        default:
            Expr e = node\(ExprKind.ident, t\);}{        default:
            Expr e = node(ExprKind.ident, t);}s or die "b";
print;
