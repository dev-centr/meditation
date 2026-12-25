/// Viewport-first incremental syntax highlighter for 12+ languages.
module meditation.lexer;

import std.algorithm : max, min;
import std.path : baseName, extension;
import std.string : startsWith, toLower;

enum Language : ubyte
{
    plain,
    d,
    typescript,
    json,
    kdl,
    markdown,
    asciidoc,
    rust,
    python,
    powershell,
    cpp,
    html,
    shell,
    typst,
}

string languageLabel(Language lang) @safe @nogc pure nothrow
{
    final switch (lang)
    {
    case Language.plain: return "Plain Text";
    case Language.d: return "D";
    case Language.typescript: return "TS / JS";
    case Language.json: return "JSON";
    case Language.kdl: return "KDL / SDL";
    case Language.markdown: return "Markdown";
    case Language.asciidoc: return "AsciiDoc";
    case Language.rust: return "Rust";
    case Language.python: return "Python";
    case Language.powershell: return "PowerShell";
    case Language.cpp: return "C / C++";
    case Language.html: return "HTML / CSS";
    case Language.shell: return "Shell";
    case Language.typst: return "Typst";
    }
}

Language detectLanguage(string path, string firstLine = "") @safe pure
{
    const ext = extension(path).toLower;
    switch (ext)
    {
    case ".d", ".di": return Language.d;
    case ".ts", ".tsx", ".js", ".jsx", ".mjs", ".cjs": return Language.typescript;
    case ".json", ".json5", ".jsonc": return Language.json;
    case ".kdl", ".sdl": return Language.kdl;
    case ".md", ".markdown", ".mdx", ".cmk": return Language.markdown;
    case ".adoc", ".asciidoc": return Language.asciidoc;
    case ".rs": return Language.rust;
    case ".py", ".pyi", ".pyw": return Language.python;
    case ".ps1", ".psm1", ".psd1": return Language.powershell;
    case ".c", ".h", ".cpp", ".hpp", ".cc", ".cxx": return Language.cpp;
    case ".html", ".htm", ".xml", ".svg", ".css": return Language.html;
    case ".sh", ".bash", ".zsh", ".nu", ".fish": return Language.shell;
    case ".typ": return Language.typst;
    default: break;
    }
    const bn = baseName(path).toLower;
    if (bn == "dockerfile" || bn == "makefile")
        return Language.shell;
    if (firstLine.startsWith("#!"))
    {
        if (firstLine.toLower.startsWith("#!/usr/bin/env python")) return Language.python;
        if (firstLine.toLower.startsWith("#!/usr/bin/env node")) return Language.typescript;
        if (firstLine.toLower.startsWith("#!/bin/sh") || firstLine.toLower.startsWith("#!/usr/bin/env bash"))
            return Language.shell;
    }
    return Language.plain;
}

enum TokenKind : ubyte
{
    plain,
    keyword,
    type,
    str,
    comment,
    number,
    heading,
    operator_,
    punctuation,
}

struct Token
{
    uint start;
    uint length;
    TokenKind kind;
}

enum LexState : ubyte
{
    normal,
    inBlockComment,
}

struct CachedLineTokens
{
    ulong docVersion;
    LexState endState;
    Token[] tokens;
}

/// Viewport-first syntax cache: lexes only visible lines synchronously before first paint,
/// and supports incremental batch lexing for the remainder.
final class ViewportLexerCache
{
    Language lang;
    private CachedLineTokens[size_t] _lines;
    private ulong _docVersion;

    this(Language lang = Language.plain) @safe @nogc pure nothrow
    {
        this.lang = lang;
    }

    void reset(Language nextLang, ulong version_) @safe nothrow
    {
        lang = nextLang;
        _docVersion = version_;
        _lines = null;
    }

    void syncVersion(ulong version_) @safe nothrow
    {
        if (version_ != _docVersion)
        {
            _docVersion = version_;
            _lines = null;
        }
    }

    /// Synchronously ensure tokens exist for `[firstLine .. lastLine + overscan]`.
    void warmRange(size_t firstLine, size_t lastLine, size_t totalLines,
        scope string delegate(size_t) @trusted getLine, size_t overscan = 100) @trusted
    {
        if (!totalLines)
            return;
        const end = min(totalLines, lastLine + overscan + 1);
        LexState state = LexState.normal;
        if (firstLine > 0)
        {
            if (auto prev = (firstLine - 1) in _lines)
            {
                if (prev.docVersion == _docVersion)
                    state = prev.endState;
            }
        }
        foreach (idx; firstLine .. end)
        {
            if (auto existing = idx in _lines)
            {
                if (existing.docVersion == _docVersion)
                {
                    state = existing.endState;
                    continue;
                }
            }
            const text = getLine(idx);
            LexState nextState;
            auto toks = tokenizeLine(lang, text, state, nextState);
            _lines[idx] = CachedLineTokens(_docVersion, nextState, toks);
            state = nextState;
        }
    }

    const(Token)[] tokensForLine(size_t lineIdx, string lineText) @trusted
    {
        if (auto p = lineIdx in _lines)
        {
            if (p.docVersion == _docVersion)
                return p.tokens;
        }
        LexState nextState;
        auto toks = tokenizeLine(lang, lineText, LexState.normal, nextState);
        _lines[lineIdx] = CachedLineTokens(_docVersion, nextState, toks);
        return toks;
    }

    size_t cachedLineCount() const @safe @nogc pure nothrow
    {
        return _lines.length;
    }
}

private bool isIdentStart(char c) @safe @nogc pure nothrow
{
    return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_' || c == '$';
}

private bool isIdentChar(char c) @safe @nogc pure nothrow
{
    return isIdentStart(c) || (c >= '0' && c <= '9');
}

private bool isKeyword(Language lang, const(char)[] word) @safe @nogc pure nothrow
{
    final switch (lang)
    {
    case Language.d:
        switch (word)
        {
        case "module", "import", "public", "private", "package", "protected", "static", "immutable",
             "const", "enum", "struct", "class", "interface", "union", "auto", "void", "if", "else",
             "for", "foreach", "while", "do", "switch", "case", "default", "break", "continue",
             "return", "try", "catch", "finally", "throw", "new", "ref", "out", "in", "alias",
             "pure", "nothrow", "unittest", "version", "scope", "true", "false", "null", "this", "override", "final":
            return true;
        default: return false;
        }
    case Language.typescript:
        switch (word)
        {
        case "import", "export", "from", "function", "const", "let", "var", "return", "if", "else",
             "for", "while", "switch", "case", "default", "break", "continue", "class", "interface",
             "type", "async", "await", "try", "catch", "finally", "throw", "new", "this", "true",
             "false", "null", "undefined", "extends", "implements":
            return true;
        default: return false;
        }
    case Language.rust:
        switch (word)
        {
        case "fn", "let", "mut", "pub", "use", "mod", "struct", "enum", "impl", "trait", "for",
             "while", "loop", "if", "else", "match", "return", "async", "await", "where", "const",
             "static", "true", "false", "self", "Self":
            return true;
        default: return false;
        }
    case Language.python:
        switch (word)
        {
        case "def", "class", "import", "from", "as", "return", "if", "elif", "else", "for",
             "while", "try", "except", "finally", "with", "yield", "lambda", "pass", "break",
             "continue", "and", "or", "not", "in", "is", "True", "False", "None", "async", "await":
            return true;
        default: return false;
        }
    case Language.powershell:
        switch (word)
        {
        case "function", "param", "return", "if", "elseif", "else", "foreach", "for", "while",
             "switch", "try", "catch", "finally", "throw", "in", "begin", "process", "end":
            return true;
        default: return false;
        }
    case Language.cpp:
        switch (word)
        {
        case "include", "if", "else", "for", "while", "do", "switch", "case", "default", "break",
             "continue", "return", "struct", "class", "enum", "namespace", "using", "auto", "const",
             "static", "void", "template", "typename", "public", "private", "protected", "virtual",
             "override", "new", "delete", "nullptr", "true", "false":
            return true;
        default: return false;
        }
    case Language.shell:
        switch (word)
        {
        case "if", "then", "else", "elif", "fi", "for", "in", "do", "done", "while", "case", "esac",
             "function", "return", "export", "local", "echo", "exit", "true", "false":
            return true;
        default: return false;
        }
    case Language.json, Language.kdl:
        return word == "true" || word == "false" || word == "null";
    case Language.plain, Language.markdown, Language.asciidoc, Language.html, Language.typst:
        return false;
    }
}

private bool isBuiltinType(Language lang, const(char)[] word) @safe @nogc pure nothrow
{
    if (lang == Language.d || lang == Language.cpp || lang == Language.rust)
    {
        switch (word)
        {
        case "int", "uint", "long", "ulong", "byte", "ubyte", "short", "ushort", "float", "double",
             "bool", "char", "wchar", "dchar", "string", "size_t", "ptrdiff_t", "i32", "i64", "u32",
             "u64", "usize", "f32", "f64", "String", "Vec", "Option", "Result":
            return true;
        default: return false;
        }
    }
    if (lang == Language.typescript)
    {
        switch (word)
        {
        case "string", "number", "boolean", "any", "unknown", "never", "void", "Promise", "Array", "Record":
            return true;
        default: return false;
        }
    }
    return false;
}

Token[] tokenizeLine(Language lang, string line, LexState inState, out LexState outState) @safe
{
    outState = inState;
    if (!line.length)
        return null;
    if (lang == Language.plain)
        return [Token(0, cast(uint) line.length, TokenKind.plain)];

    if (lang == Language.typst)
    {
        import typst.lexer : tokenizeTypstLine, TypstLexState, TypstTokenKind;
        TypstLexState tst = inState == LexState.inBlockComment ? TypstLexState.inBlockComment : TypstLexState.normal;
        auto raw = tokenizeTypstLine(line, tst, tst);
        outState = tst == TypstLexState.inBlockComment ? LexState.inBlockComment : LexState.normal;
        Token[] mapped;
        foreach (tk; raw)
        {
            TokenKind mk = TokenKind.plain;
            final switch (tk.kind)
            {
            case TypstTokenKind.plain: mk = TokenKind.plain; break;
            case TypstTokenKind.heading: mk = TokenKind.heading; break;
            case TypstTokenKind.keyword: mk = TokenKind.keyword; break;
            case TypstTokenKind.funcCall: mk = TokenKind.type; break;
            case TypstTokenKind.math: mk = TokenKind.type; break;
            case TypstTokenKind.str: mk = TokenKind.str; break;
            case TypstTokenKind.comment: mk = TokenKind.comment; break;
            case TypstTokenKind.label: mk = TokenKind.number; break;
            case TypstTokenKind.ref_: mk = TokenKind.keyword; break;
            case TypstTokenKind.emphasis: mk = TokenKind.heading; break;
            case TypstTokenKind.number: mk = TokenKind.number; break;
            case TypstTokenKind.punctuation: mk = TokenKind.punctuation; break;
            }
            mapped ~= Token(tk.start, tk.length, mk);
        }
        return mapped;
    }

    if (lang == Language.markdown || lang == Language.asciidoc)
    {
        size_t s = 0;
        while (s < line.length && (line[s] == ' ' || line[s] == '\t')) s++;
        if (s < line.length && ((lang == Language.markdown && line[s] == '#')
            || (lang == Language.asciidoc && line[s] == '=')))
            return [Token(0, cast(uint) line.length, TokenKind.heading)];
        if (s + 2 < line.length && (line[s .. $].startsWith("```") || line[s .. $].startsWith("----")))
            return [Token(0, cast(uint) line.length, TokenKind.comment)];
        return [Token(0, cast(uint) line.length, TokenKind.plain)];
    }

    Token[] toks;
    size_t i = 0;
    const n = line.length;
    const bool cLikeComment = (lang == Language.d || lang == Language.typescript || lang == Language.rust
        || lang == Language.cpp || lang == Language.kdl || lang == Language.json);
    const bool hashComment = (lang == Language.python || lang == Language.powershell || lang == Language.shell);

    if (inState == LexState.inBlockComment)
    {
        size_t start = 0;
        while (i + 1 < n && !(line[i] == '*' && line[i + 1] == '/'))
            i++;
        if (i + 1 < n)
        {
            i += 2;
            outState = LexState.normal;
            toks ~= Token(cast(uint) start, cast(uint) (i - start), TokenKind.comment);
        }
        else
        {
            toks ~= Token(cast(uint) start, cast(uint) (n - start), TokenKind.comment);
            return toks;
        }
    }

    while (i < n)
    {
        const ch = line[i];
        if (cLikeComment && ch == '/' && i + 1 < n && line[i + 1] == '/')
        {
            toks ~= Token(cast(uint) i, cast(uint) (n - i), TokenKind.comment);
            break;
        }
        if (cLikeComment && ch == '/' && i + 1 < n && line[i + 1] == '*')
        {
            const start = i;
            i += 2;
            bool closed = false;
            while (i + 1 < n)
            {
                if (line[i] == '*' && line[i + 1] == '/')
                {
                    i += 2;
                    closed = true;
                    break;
                }
                i++;
            }
            if (!closed)
            {
                i = n;
                outState = LexState.inBlockComment;
            }
            toks ~= Token(cast(uint) start, cast(uint) (i - start), TokenKind.comment);
            continue;
        }
        if (hashComment && ch == '#')
        {
            toks ~= Token(cast(uint) i, cast(uint) (n - i), TokenKind.comment);
            break;
        }
        if (ch == '"' || ch == '\'' || (lang == Language.d && ch == '`'))
        {
            const q = ch;
            const start = i++;
            while (i < n)
            {
                if (line[i] == '\\' && q != '`')
                {
                    i += min(cast(size_t) 2, n - i);
                    continue;
                }
                if (line[i] == q)
                {
                    i++;
                    break;
                }
                i++;
            }
            toks ~= Token(cast(uint) start, cast(uint) (i - start), TokenKind.str);
            continue;
        }
        if (ch >= '0' && ch <= '9')
        {
            const start = i++;
            while (i < n && ((line[i] >= '0' && line[i] <= '9') || line[i] == '.' || line[i] == '_'
                || line[i] == 'x' || line[i] == 'X' || (line[i] >= 'a' && line[i] <= 'f')
                || (line[i] >= 'A' && line[i] <= 'F')))
                i++;
            toks ~= Token(cast(uint) start, cast(uint) (i - start), TokenKind.number);
            continue;
        }
        if (isIdentStart(ch))
        {
            const start = i++;
            while (i < n && isIdentChar(line[i]))
                i++;
            const word = line[start .. i];
            TokenKind k = TokenKind.plain;
            if (isKeyword(lang, word))
                k = TokenKind.keyword;
            else if (isBuiltinType(lang, word))
                k = TokenKind.type;
            toks ~= Token(cast(uint) start, cast(uint) (i - start), k);
            continue;
        }
        if (ch == '(' || ch == ')' || ch == '{' || ch == '}' || ch == '[' || ch == ']' || ch == ';' || ch == ',' || ch == ':')
        {
            toks ~= Token(cast(uint) i, 1, TokenKind.punctuation);
            i++;
            continue;
        }
        const start = i++;
        while (i < n && line[i] != ' ' && line[i] != '\t' && !isIdentStart(line[i])
            && !(line[i] >= '0' && line[i] <= '9') && line[i] != '"' && line[i] != '\''
            && line[i] != '/' && line[i] != '#' && line[i] != '(' && line[i] != ')'
            && line[i] != '{' && line[i] != '}' && line[i] != '[' && line[i] != ']'
            && line[i] != ';' && line[i] != ',' && line[i] != ':')
            i++;
        toks ~= Token(cast(uint) start, cast(uint) (i - start), TokenKind.plain);
    }
    return toks;
}

unittest
{
    assert(detectLanguage("foo.d") == Language.d);
    assert(detectLanguage("bar.tsx") == Language.typescript);
    assert(detectLanguage("installer.kdl") == Language.kdl);
    assert(detectLanguage("notes.adoc") == Language.asciidoc);
    assert(detectLanguage("paper.typ") == Language.typst);
    assert(languageLabel(Language.typst) == "Typst");
    {
        LexState tst;
        auto tt = tokenizeLine(Language.typst, "#let x = $a + b$ // hi", LexState.normal, tst);
        assert(tt.length >= 3 && tt[0].kind == TokenKind.keyword && tt[$ - 1].kind == TokenKind.comment);
    }

    LexState st;
    auto toks = tokenizeLine(Language.d, `int x = 42; // hi`, LexState.normal, st);
    assert(st == LexState.normal);
    assert(toks.length >= 4);
    assert(toks[0].kind == TokenKind.type);
    assert(toks[$ - 1].kind == TokenKind.comment);

    // Block comment state carries across lines.
    tokenizeLine(Language.d, "/* start", LexState.normal, st);
    assert(st == LexState.inBlockComment);
    auto mid = tokenizeLine(Language.d, "inside comment */ int y;", st, st);
    assert(st == LexState.normal);
    assert(mid[0].kind == TokenKind.comment);
}
