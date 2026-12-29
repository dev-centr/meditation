/// Fast single-module shallow-semantic structure and compute-heat analyzer.
/// Powers composable Overlay, Significance, and Combined code highlighting modes
/// without running a compiler or LSP.
module meditation.structure_analysis;

import meditation.buffer : CoWBuffer;
import meditation.lexer : Language, LexState, Token, TokenKind, tokenizeLine;
import std.algorithm : clamp, max, min;
import std.conv : to;
import std.string : indexOf, startsWith, strip, toLower;

enum HighlightMode : ubyte
{
    syntax,
    overlay,
    significance,
    combined,
}

string highlightModeLabel(HighlightMode m) @safe @nogc pure nothrow
{
    final switch (m)
    {
    case HighlightMode.syntax: return "Syntax";
    case HighlightMode.overlay: return "Overlay";
    case HighlightMode.significance: return "Significance";
    case HighlightMode.combined: return "Combined";
    }
}

string highlightModeKey(HighlightMode m) @safe @nogc pure nothrow
{
    final switch (m)
    {
    case HighlightMode.syntax: return "syntax";
    case HighlightMode.overlay: return "overlay";
    case HighlightMode.significance: return "significance";
    case HighlightMode.combined: return "combined";
    }
}

HighlightMode parseHighlightMode(string s) @safe pure
{
    switch (s.strip.toLower)
    {
    case "overlay": return HighlightMode.overlay;
    case "significance", "sig", "heat": return HighlightMode.significance;
    case "combined", "both", "all": return HighlightMode.combined;
    default: return HighlightMode.syntax;
    }
}

HighlightMode nextHighlightMode(HighlightMode m) @safe @nogc pure nothrow
{
    final switch (m)
    {
    case HighlightMode.syntax: return HighlightMode.overlay;
    case HighlightMode.overlay: return HighlightMode.significance;
    case HighlightMode.significance: return HighlightMode.combined;
    case HighlightMode.combined: return HighlightMode.syntax;
    }
}

struct OverlayLayers
{
    bool fadeBoilerplate = true;
    bool coreBoxes = true;
    bool underlights = true;
    float boilerplateFade = 0.62f;
}

enum LineRole : ubyte
{
    boilerplate,
    supporting,
    core,
    boundary,
    hot,
}

string lineRoleLabel(LineRole r) @safe @nogc pure nothrow
{
    final switch (r)
    {
    case LineRole.boilerplate: return "Boilerplate";
    case LineRole.supporting: return "Supporting";
    case LineRole.core: return "Core";
    case LineRole.boundary: return "Boundary";
    case LineRole.hot: return "Hot";
    }
}

enum SpanHighlightKind : ubyte
{
    none,
    ceremony,
    coreCall,
    boundary,
    hot,
}

struct SegmentSpan
{
    uint byteStart;
    uint byteEnd;
    SpanHighlightKind kind;
    float intensity = 1.0f;
    string reason;
}

struct LineAnalysis
{
    LineRole role = LineRole.supporting;
    float salience = 0.5f;
    float heat = 0.0f;
    ubyte loopDepth = 0;
    bool hasBoundary = false;
    bool inCoreBox = false;
    SegmentSpan[] spans;
    string reason;
}

struct CodeBoxRegion
{
    size_t startLine;
    size_t endLine; // inclusive
    bool isHot;
    size_t minIndentCols;
    float peakHeat;
}

/// Cached per-(Language, docVersion) structure & heat analysis for a module.
final class StructureAnalysisCache
{
    private Language _lang = Language.plain;
    private ulong _version = ulong.max;
    private bool _active;
    private size_t _windowStart;
    private size_t _windowEnd; // exclusive
    private LineAnalysis[] _lines;
    private CodeBoxRegion[] _boxes;

    private static enum size_t FullAnalyzeLimit = 12_000;
    private static enum size_t WindowHalf = 600;

    void clear() @safe @nogc nothrow
    {
        _active = false;
        _version = ulong.max;
        _windowStart = 0;
        _windowEnd = 0;
        _lines = null;
        _boxes = null;
    }

    bool isActive() const @safe @nogc pure nothrow
    {
        return _active;
    }

    ulong analyzedVersion() const @safe @nogc pure nothrow
    {
        return _version;
    }

    const(CodeBoxRegion)[] boxes() const @safe @nogc pure nothrow
    {
        return _boxes;
    }

    const(LineAnalysis) lineInfo(size_t lineIdx) const @safe @nogc pure nothrow
    {
        if (!_active || lineIdx < _windowStart || lineIdx >= _windowEnd)
            return LineAnalysis.init;
        return _lines[lineIdx - _windowStart];
    }

    void ensureAnalyzed(CoWBuffer buf, Language lang, size_t focusLine = 0) @trusted
    {
        if (buf is null)
        {
            clear();
            return;
        }
        const ver = buf.contentVersion();
        const total = buf.lineCount();
        size_t wStart = 0;
        size_t wEnd = total;
        if (total > FullAnalyzeLimit)
        {
            const f = min(focusLine, total - 1);
            wStart = f > WindowHalf ? f - WindowHalf : 0;
            wEnd = min(total, f + WindowHalf);
        }

        if (_active && _version == ver && _lang == lang && _windowStart == wStart && _windowEnd == wEnd)
            return;

        _lang = lang;
        _version = ver;
        _windowStart = wStart;
        _windowEnd = wEnd;
        _boxes = null;

        const count = wEnd > wStart ? wEnd - wStart : 0;
        _lines = new LineAnalysis[count];
        _active = true;

        if (!count || !isCodeLanguage(lang))
            return;

        string[] texts = new string[count];
        foreach (i; 0 .. count)
            texts[i] = buf.lineText(wStart + i);

        analyzeLines(lang, texts, wStart, _lines, _boxes);
    }
}

bool isCodeLanguage(Language lang) @safe @nogc pure nothrow
{
    switch (lang)
    {
    case Language.d, Language.typescript, Language.rust, Language.python,
         Language.cpp, Language.powershell, Language.shell:
        return true;
    default:
        return false;
    }
}

private struct FuncSpan
{
    string name;
    size_t startIdx; // relative to window
    size_t endIdx;   // inclusive, relative to window
    bool isEntrypoint;
    uint callCount;
}

private struct LoopScope
{
    int braceDepth;  // for brace languages
    int indentCols;  // for Python
    bool isSingleLine;
}

private bool isIdentStart(char c) @safe @nogc pure nothrow
{
    return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_' || c == '$';
}

private bool isIdentChar(char c) @safe @nogc pure nothrow
{
    return isIdentStart(c) || (c >= '0' && c <= '9');
}

private size_t leadingIndentCols(string s) @safe @nogc pure nothrow
{
    size_t cols = 0;
    foreach (c; s)
    {
        if (c == ' ') cols++;
        else if (c == '\t') cols += 4;
        else break;
    }
    return cols;
}

private bool isBlankOrWs(string s) @safe @nogc pure nothrow
{
    foreach (c; s)
        if (c != ' ' && c != '\t' && c != '\r')
            return false;
    return true;
}

private bool isPureCommentLine(Language lang, string trimmed, LexState startState) @safe @nogc pure nothrow
{
    if (!trimmed.length)
        return false;
    if (startState == LexState.inBlockComment)
        return true;
    if (lang == Language.python || lang == Language.powershell || lang == Language.shell)
        return trimmed[0] == '#';
    return (trimmed.length >= 2 && trimmed[0] == '/' && (trimmed[1] == '/' || trimmed[1] == '*'))
        || (trimmed.length >= 2 && trimmed[0] == '*' && trimmed[1] == ' ');
}

private bool isHeaderBoilerplate(Language lang, string trimmed) @safe @nogc pure nothrow
{
    if (!trimmed.length)
        return false;
    if (lang == Language.d)
    {
        return trimmed.startsWith("import ") || trimmed.startsWith("public import ")
            || trimmed.startsWith("private import ") || trimmed.startsWith("static import ")
            || trimmed.startsWith("module ") || trimmed.startsWith("package ")
            || trimmed.startsWith("pragma(") || trimmed.startsWith("extern ");
    }
    if (lang == Language.typescript)
    {
        return trimmed.startsWith("import ") || trimmed.startsWith("import{")
            || trimmed.startsWith("export type ") || trimmed.startsWith("\"use strict\"")
            || trimmed.startsWith("'use strict'");
    }
    if (lang == Language.rust)
    {
        return trimmed.startsWith("use ") || trimmed.startsWith("pub use ")
            || trimmed.startsWith("mod ") || trimmed.startsWith("extern crate ")
            || trimmed.startsWith("#[derive(") || trimmed.startsWith("#![");
    }
    if (lang == Language.python)
    {
        return trimmed.startsWith("import ") || trimmed.startsWith("from ");
    }
    if (lang == Language.cpp)
    {
        return trimmed.startsWith("#include") || trimmed.startsWith("#pragma")
            || trimmed.startsWith("using namespace ") || trimmed.startsWith("using ");
    }
    return false;
}

private bool isLoggingIdent(string w) @safe @nogc pure nothrow
{
    switch (w)
    {
    case "writeln", "writefln", "printf", "fprintf", "console", "log", "logger",
         "println", "eprintln", "dbg", "print", "assert":
        return true;
    default:
        return false;
    }
}

private bool isEarlyGuard(string trimmed) @safe pure nothrow
{
    if (!trimmed.startsWith("if ") && !trimmed.startsWith("if("))
        return false;
    // Single-line early return / continue / break guard
    const closeIdx = trimmed.indexOf(')');
    if (closeIdx < 0 || closeIdx + 1 >= trimmed.length)
        return false;
    const tail = trimmed[closeIdx + 1 .. $].strip;
    return tail.startsWith("return") || tail.startsWith("continue") || tail.startsWith("break")
        || tail.startsWith("{ return") || tail.startsWith("{return");
}

private bool isTrivialFieldCopyOrGetter(string trimmed) @safe pure nothrow
{
    if (!trimmed.length)
        return false;
    if (trimmed.startsWith("this.") && trimmed.indexOf('=') > 0 && trimmed.indexOf('(') < 0)
    {
        const eq = trimmed.indexOf('=');
        const lhs = trimmed[5 .. eq].strip;
        const rhsRaw = trimmed[eq + 1 .. $].strip;
        const rhs = rhsRaw.length && rhsRaw[$ - 1] == ';' ? rhsRaw[0 .. $ - 1].strip : rhsRaw;
        if (lhs.length && (lhs == rhs || rhs == lhs ~ "_"))
            return true;
    }
    if (trimmed.startsWith("self.") && trimmed.indexOf('=') > 0 && trimmed.indexOf('(') < 0)
    {
        const eq = trimmed.indexOf('=');
        const lhs = trimmed[5 .. eq].strip;
        const rhs = trimmed[eq + 1 .. $].strip;
        if (lhs.length && lhs == rhs)
            return true;
    }
    if (trimmed.startsWith("return this.") && trimmed.indexOf('(') < 0)
        return true;
    if (trimmed.startsWith("return self.") && trimmed.indexOf('(') < 0)
        return true;
    // Pure attribute / decorator line
    if (trimmed[0] == '@' && trimmed.indexOf(' ') < 0 && trimmed.indexOf('{') < 0)
        return true;
    if (trimmed.startsWith("#[") && trimmed[$ - 1] == ']')
        return true;
    return false;
}

private bool isCeremonyWord(Language lang, string w) @safe @nogc pure nothrow
{
    switch (w)
    {
    case "const", "immutable", "ref", "auto", "override", "final", "public", "private",
         "protected", "package", "static", "pure", "nothrow", "export", "async",
         "cast", "scope", "in", "out", "mut", "virtual", "inline", "typename":
        return true;
    default:
        return false;
    }
}

private bool isLoopKeyword(Language lang, string w) @safe @nogc pure nothrow
{
    if (w == "for" || w == "foreach" || w == "while" || w == "do")
        return true;
    if (lang == Language.rust && w == "loop")
        return true;
    return false;
}

private bool isEntrypointName(string name) @safe pure nothrow
{
    if (!name.length)
        return false;
    switch (name)
    {
    case "main", "wmain", "run", "present", "update", "render", "paint", "init", "execute":
        return true;
    default:
        break;
    }
    return name.startsWith("build") || name.startsWith("run") || name.startsWith("update")
        || name.startsWith("handle") || name.startsWith("present");
}

private bool isBoundaryCall(string name) @safe pure nothrow
{
    switch (name)
    {
    case "fillRect", "fillRoundedRect", "strokeRect", "strokeRoundedRect", "line", "textRun",
         "ExtTextOutW", "ExtTextOut", "SetTextColor", "GdiFlush", "BitBlt",
         "write", "writeln", "readText", "openFile", "save", "remove", "insert",
         "spawnProcess", "execute", "fetch", "send", "recv", "lock", "unlock",
         "requestRebuild", "createCheckpoint", "restorePath", "mmap":
        return true;
    default:
        return name.startsWith("atomic") || name.startsWith("mutex")
            || name.indexOf("Write") >= 0 || name.indexOf("ReadFile") >= 0;
    }
}

private bool isInLoopAlloc(string word, string line, size_t pos, size_t len) @safe pure nothrow
{
    switch (word)
    {
    case "new", "malloc", "calloc", "realloc", "format", "push", "append", "dup", "idup",
         "toString", "Vec":
        return true;
    default:
        break;
    }
    if (word == "to" && pos + len < line.length && line[pos + len] == '!')
        return true;
    return false;
}

private bool isInLoopScan(string word) @safe @nogc pure nothrow
{
    switch (word)
    {
    case "sort", "indexOf", "lastIndexOf", "find", "filter", "map", "reduce",
         "startsWith", "endsWith", "split", "regex", "matchFirst", "matchAll",
         "countUntil", "contains", "includes", "canFind":
        return true;
    default:
        return false;
    }
}

private ulong computeShapeHash(const(Token)[] toks) @safe @nogc pure nothrow
{
    // FNV-1a over token kinds and punctuation count to detect repetitive lines.
    ulong h = 1469598103934665603UL;
    if (!toks.length)
        return 0;
    foreach (ref tk; toks)
    {
        h ^= cast(ulong) tk.kind;
        h *= 1099511628211UL;
    }
    return h;
}

private string extractDeclaredFuncName(Language lang, string line, string trimmed, out bool isEntry) @safe pure nothrow
{
    isEntry = false;
    if (!trimmed.length)
        return null;
    if (trimmed.startsWith("if ") || trimmed.startsWith("if(") || trimmed.startsWith("for ")
        || trimmed.startsWith("for(") || trimmed.startsWith("foreach") || trimmed.startsWith("while")
        || trimmed.startsWith("switch") || trimmed.startsWith("return") || trimmed.startsWith("//")
        || trimmed.startsWith("/*") || trimmed.startsWith("#"))
        return null;

    if (lang == Language.python && trimmed.startsWith("def "))
    {
        auto rest = trimmed[4 .. $].strip;
        const p = rest.indexOf('(');
        if (p > 0)
        {
            auto nm = rest[0 .. p].strip;
            isEntry = isEntrypointName(nm) || nm == "__init__";
            return nm;
        }
        return null;
    }
    if (lang == Language.rust && (trimmed.startsWith("fn ") || trimmed.startsWith("pub fn ") || trimmed.startsWith("async fn ") || trimmed.startsWith("pub async fn ")))
    {
        const idx = trimmed.indexOf("fn ");
        auto rest = trimmed[idx + 3 .. $].strip;
        const p = rest.indexOf('(');
        const g = rest.indexOf('<');
        const end = (g > 0 && (p < 0 || g < p)) ? g : p;
        if (end > 0)
        {
            auto nm = rest[0 .. end].strip;
            isEntry = trimmed.startsWith("pub ") || isEntrypointName(nm);
            return nm;
        }
        return null;
    }
    if (lang == Language.typescript)
    {
        if (trimmed.startsWith("function ") || trimmed.startsWith("export function ")
            || trimmed.startsWith("async function ") || trimmed.startsWith("export async function "))
        {
            const idx = trimmed.indexOf("function ");
            auto rest = trimmed[idx + 9 .. $].strip;
            const p = rest.indexOf('(');
            const g = rest.indexOf('<');
            const end = (g > 0 && (p < 0 || g < p)) ? g : p;
            if (end > 0)
            {
                auto nm = rest[0 .. end].strip;
                isEntry = trimmed.startsWith("export ") || isEntrypointName(nm);
                return nm;
            }
        }
        return null;
    }
    if (lang == Language.d || lang == Language.cpp)
    {
        const paren = trimmed.indexOf('(');
        if (paren <= 0 || trimmed.indexOf('=') >= 0 && trimmed.indexOf('=') < paren)
            return null;
        // Must not end with semicolon (that's a call or prototype).
        if (trimmed[$ - 1] == ';')
            return null;
        // Walk backwards from '(' to read identifier.
        size_t e = cast(size_t) paren;
        while (e > 0 && (trimmed[e - 1] == ' ' || trimmed[e - 1] == '\t')) e--;
        if (e == 0 || !isIdentChar(trimmed[e - 1]))
            return null;
        size_t s = e;
        while (s > 0 && isIdentChar(trimmed[s - 1])) s--;
        const nm = trimmed[s .. e];
        if (!nm.length || s == 0)
            return null;
        // Skip control keywords or constructors without return type.
        if (nm == "if" || nm == "for" || nm == "foreach" || nm == "while" || nm == "switch"
            || nm == "catch" || nm == "sizeof" || nm == "typeof" || nm == "version"
            || nm == "scope" || nm == "pragma" || nm == "mixin" || nm == "assert")
            return null;
        // Require something before the name (return type / visibility).
        if (!trimmed[0 .. s].strip.length)
            return null;
        isEntry = trimmed.startsWith("export ") || trimmed.startsWith("public ") || isEntrypointName(nm);
        return nm;
    }
    return null;
}

private void addSpan(ref SegmentSpan[] spans, uint start, uint end, SpanHighlightKind kind, float intensity, string reason = "") @safe pure nothrow
{
    if (end <= start)
        return;
    spans ~= SegmentSpan(start, end, kind, intensity, reason);
}

private void analyzeLines(Language lang, const(string)[] texts, size_t windowStart,
    ref LineAnalysis[] outLines, ref CodeBoxRegion[] outBoxes) @trusted
{
    const n = texts.length;
    if (!n)
        return;

    const bool isPython = (lang == Language.python);

    // Pass 1: tokenize lines, collect symbol frequencies, shape hashes, and function spans.
    auto lineToks = new Token[][n];
    auto startStates = new LexState[n];
    auto shapes = new ulong[n];
    auto indents = new size_t[n];
    auto trimmedArr = new string[n];
    uint[string] symbolUses;
    FuncSpan[] funcs;

    LexState lexSt = LexState.normal;
    int braceDepth = 0;
    int activeFuncIdx = -1;
    int activeFuncBrace = 0;
    size_t activeFuncIndent = 0;

    foreach (i; 0 .. n)
    {
        const line = texts[i];
        startStates[i] = lexSt;
        trimmedArr[i] = line.strip;
        indents[i] = leadingIndentCols(line);
        LexState nextSt;
        auto toks = tokenizeLine(lang, line, lexSt, nextSt);
        lineToks[i] = toks;
        lexSt = nextSt;

        if (!isBlankOrWs(line) && !isPureCommentLine(lang, trimmedArr[i], startStates[i]))
            shapes[i] = computeShapeHash(toks);

        foreach (ref tk; toks)
        {
            if (tk.kind == TokenKind.plain && tk.length >= 2)
            {
                const w = line[tk.start .. min(line.length, cast(size_t) tk.start + tk.length)];
                if (isIdentStart(w[0]))
                    symbolUses[w]++;
            }
        }

        // Detect function declarations
        if (activeFuncIdx < 0)
        {
            bool isEntry;
            const fnName = extractDeclaredFuncName(lang, line, trimmedArr[i], isEntry);
            if (fnName.length)
            {
                funcs ~= FuncSpan(fnName, i, i, isEntry, 0);
                activeFuncIdx = cast(int) funcs.length - 1;
                activeFuncBrace = braceDepth;
                activeFuncIndent = indents[i];
            }
        }
        else if (isPython && trimmedArr[i].length && indents[i] <= activeFuncIndent && i > funcs[activeFuncIdx].startIdx)
        {
            funcs[activeFuncIdx].endIdx = i - 1;
            activeFuncIdx = -1;
            bool isEntry;
            const fnName = extractDeclaredFuncName(lang, line, trimmedArr[i], isEntry);
            if (fnName.length)
            {
                funcs ~= FuncSpan(fnName, i, i, isEntry, 0);
                activeFuncIdx = cast(int) funcs.length - 1;
                activeFuncIndent = indents[i];
            }
        }

        // Update brace depth outside comments/strings
        if (!isPython)
        {
            foreach (ref tk; toks)
            {
                if (tk.kind == TokenKind.punctuation && tk.length == 1)
                {
                    const ch = line[tk.start];
                    if (ch == '{') braceDepth++;
                    else if (ch == '}')
                    {
                        braceDepth = max(0, braceDepth - 1);
                        if (activeFuncIdx >= 0 && braceDepth <= activeFuncBrace && i > funcs[activeFuncIdx].startIdx)
                        {
                            funcs[activeFuncIdx].endIdx = i;
                            activeFuncIdx = -1;
                        }
                    }
                }
            }
        }
    }
    if (activeFuncIdx >= 0)
        funcs[activeFuncIdx].endIdx = n - 1;

    // Identify low-entropy repetitive runs (4+ consecutive non-blank lines with identical token shape).
    auto isRepetitive = new bool[n];
    {
        size_t runStart = 0;
        while (runStart < n)
        {
            const sh = shapes[runStart];
            if (sh == 0)
            {
                runStart++;
                continue;
            }
            size_t runEnd = runStart + 1;
            while (runEnd < n && shapes[runEnd] == sh)
                runEnd++;
            if (runEnd - runStart >= 4)
            {
                foreach (k; runStart .. runEnd)
                    isRepetitive[k] = true;
            }
            runStart = runEnd;
        }
    }

    // Build quick line -> enclosing function index map
    auto lineFunc = new int[n];
    lineFunc[] = -1;
    foreach (fi, ref fs; funcs)
    {
        foreach (li; fs.startIdx .. min(n, fs.endIdx + 1))
            lineFunc[li] = cast(int) fi;
    }

    // Pass 2: assign roles, salience, heat, loop depth, boundary flags, and sub-line spans.
    LoopScope[] loopStack;
    int curBrace = 0;
    int pendingLoopBrace = -1; // waiting for '{' of loop body
    size_t pendingLoopIndent = size_t.max;
    bool pendingLoopHeaderLine = false;

    foreach (i; 0 .. n)
    {
        const line = texts[i];
        const trimmed = trimmedArr[i];
        const toks = lineToks[i];
        const indent = indents[i];
        LineAnalysis la;

        if (!trimmed.length)
        {
            la.role = LineRole.supporting;
            la.salience = 0.35f;
            la.loopDepth = cast(ubyte) min(cast(size_t) 5, loopStack.length);
            outLines[i] = la;
            continue;
        }

        // Pop Python loops when indent drops back to or below loop header indent
        if (isPython)
        {
            while (loopStack.length && indent <= loopStack[$ - 1].indentCols)
                loopStack.length--;
        }

        // Pop single-line loops at start of next line
        if (!isPython && pendingLoopHeaderLine && trimmed.length)
        {
            // Previous line was a loop header without '{'; if this line starts with '{', attach it.
            if (trimmed[0] == '{')
            {
                loopStack ~= LoopScope(curBrace, cast(int) indent, false);
                pendingLoopHeaderLine = false;
            }
            else if (pendingLoopBrace >= 0)
            {
                // Single-statement loop body — pop after this line.
                loopStack ~= LoopScope(curBrace, cast(int) indent, true);
                pendingLoopHeaderLine = false;
            }
        }

        const bool pureComment = isPureCommentLine(lang, trimmed, startStates[i]);
        const bool isHeader = isHeaderBoilerplate(lang, trimmed);
        bool isLog = false;
        const bool isGuard = isEarlyGuard(trimmed);
        const bool isTrivial = isTrivialFieldCopyOrGetter(trimmed);
        const bool isBraceOnly = (trimmed == "{" || trimmed == "}" || trimmed == "};" || trimmed == "},");
        const bool skipCeremony = (isBraceOnly || isTrivial || isGuard);

        // Count braces on this line
        int openBraces = 0;
        int closeBraces = 0;
        bool hasLoopKw = false;
        uint loopKwStart = 0;
        uint loopKwEnd = 0;
        bool hasControlBranch = false;
        bool hasRecursion = false;
        bool hasAllocInLoop = false;
        bool hasScanInLoop = false;
        bool hasBoundary = false;
        bool hasCoreCall = false;
        bool hasMutation = false;

        const fi = lineFunc[i];
        const string enclosingName = fi >= 0 ? funcs[fi].name : "";
        const bool inEntryFunc = fi >= 0 && funcs[fi].isEntrypoint;

        if (!pureComment && !isHeader)
        {
            foreach (ti, ref tk; toks)
            {
                const tEnd = min(line.length, cast(size_t) tk.start + tk.length);
                const word = line[tk.start .. tEnd];

                if (tk.kind == TokenKind.punctuation && tk.length == 1)
                {
                    if (word[0] == '{') openBraces++;
                    else if (word[0] == '}') closeBraces++;
                    if (!skipCeremony)
                        addSpan(la.spans, tk.start, cast(uint) tEnd, SpanHighlightKind.ceremony, 0.58f);
                    continue;
                }

                if (tk.kind == TokenKind.keyword)
                {
                    if (isLoopKeyword(lang, word))
                    {
                        hasLoopKw = true;
                        loopKwStart = tk.start;
                        loopKwEnd = cast(uint) tEnd;
                    }
                    else if (word == "if" || word == "switch" || word == "match" || word == "elif")
                    {
                        hasControlBranch = true;
                    }
                    else if (!skipCeremony && isCeremonyWord(lang, word))
                    {
                        addSpan(la.spans, tk.start, cast(uint) tEnd, SpanHighlightKind.ceremony, 0.65f);
                    }
                }

                // Check for mutation operators in plain operator runs
                if (tk.kind == TokenKind.plain && (word == "~=" || word == "+=" || word == "-=" || word == "*=" || word == "/=" || word == "="))
                {
                    if (word == "~=" || word == "+=" || word == "-=" || word == "*=")
                    {
                        hasMutation = true;
                        if (loopStack.length > 0 && word == "~=")
                        {
                            hasAllocInLoop = true;
                            addSpan(la.spans, tk.start, cast(uint) tEnd, SpanHighlightKind.hot, 0.92f, "append/alloc in loop");
                        }
                        else
                        {
                            addSpan(la.spans, tk.start, cast(uint) tEnd, SpanHighlightKind.boundary, 0.85f, "state mutation");
                        }
                    }
                    else if (word == "=" && !isTrivial && trimmed.indexOf('.') >= 0 && trimmed.indexOf('.') < cast(ptrdiff_t) tk.start)
                    {
                        hasMutation = true;
                        hasBoundary = true;
                        addSpan(la.spans, tk.start, cast(uint) tEnd, SpanHighlightKind.boundary, 0.76f, "member mutation");
                    }
                }

                if (tk.kind == TokenKind.plain && word.length >= 2 && isIdentStart(word[0]))
                {
                    // Check if followed by '(' or '!' or '.' (call/logging-like)
                    bool isCallLike = false;
                    char nextCh = 0;
                    if (ti + 1 < toks.length)
                    {
                        const nextTk = toks[ti + 1];
                        nextCh = line[nextTk.start];
                        if (nextCh == '(' || nextCh == '!')
                            isCallLike = true;
                    }

                    if (isLoggingIdent(word) && (isCallLike || nextCh == '.'))
                    {
                        isLog = true;
                    }
                    else if (isCallLike && enclosingName.length && word == enclosingName && i > funcs[fi].startIdx)
                    {
                        hasRecursion = true;
                        addSpan(la.spans, tk.start, cast(uint) tEnd, SpanHighlightKind.hot, 0.95f, "recursive call");
                    }
                    else if (isCallLike && isBoundaryCall(word))
                    {
                        hasBoundary = true;
                        addSpan(la.spans, tk.start, cast(uint) tEnd, SpanHighlightKind.boundary, 0.88f, "I/O / boundary call");
                    }
                    else if (isCallLike)
                    {
                        if (auto cnt = word in symbolUses)
                        {
                            if (*cnt >= 3)
                            {
                                hasCoreCall = true;
                                addSpan(la.spans, tk.start, cast(uint) tEnd, SpanHighlightKind.coreCall, 1.0f, "high-centrality call");
                            }
                        }
                    }

                    // In-loop cost multipliers
                    const effectiveLoop = loopStack.length > 0 || hasLoopKw;
                    if (effectiveLoop && !isGuard)
                    {
                        if (isInLoopAlloc(word, line, tk.start, tk.length))
                        {
                            hasAllocInLoop = true;
                            addSpan(la.spans, tk.start, cast(uint) tEnd, SpanHighlightKind.hot, 0.94f, "alloc in loop");
                        }
                        else if (isInLoopScan(word))
                        {
                            hasScanInLoop = true;
                            addSpan(la.spans, tk.start, cast(uint) tEnd, SpanHighlightKind.hot, 0.96f, "scan/sort in loop");
                        }
                    }
                }

                // Also catch `new` keyword inside loops
                if (tk.kind == TokenKind.keyword && word == "new" && (loopStack.length > 0 || hasLoopKw))
                {
                    hasAllocInLoop = true;
                    addSpan(la.spans, tk.start, cast(uint) tEnd, SpanHighlightKind.hot, 0.92f, "alloc in loop");
                }
            }
        }

        // Compute effective loop depth including this header line
        const size_t effectiveDepth = loopStack.length + (hasLoopKw ? 1 : 0);
        la.loopDepth = cast(ubyte) min(cast(size_t) 5, effectiveDepth);
        if (hasLoopKw)
            addSpan(la.spans, loopKwStart, loopKwEnd, SpanHighlightKind.hot,
                effectiveDepth >= 2 ? 1.0f : 0.82f, "loop header");

        // Compute heat score
        float heat = 0.0f;
        if (effectiveDepth == 1) heat = 0.42f;
        else if (effectiveDepth == 2) heat = 0.78f;
        else if (effectiveDepth >= 3) heat = 0.96f;
        if (hasRecursion) heat = max(heat, 0.84f);
        if (hasAllocInLoop && effectiveDepth >= 1) heat = min(1.0f, heat + 0.30f);
        if (hasScanInLoop && effectiveDepth >= 1) heat = min(1.0f, heat + 0.35f);
        la.heat = heat;
        la.hasBoundary = hasBoundary || hasMutation;

        // Classify line role & salience
        if (pureComment)
        {
            la.role = LineRole.boilerplate;
            la.salience = 0.14f;
            la.reason = "comment";
        }
        else if (isHeader)
        {
            la.role = LineRole.boilerplate;
            la.salience = 0.12f;
            la.reason = "import / header";
        }
        else if (isLog)
        {
            la.role = LineRole.boilerplate;
            la.salience = 0.20f;
            la.reason = "logging / debug";
        }
        else if (isTrivial)
        {
            la.role = LineRole.boilerplate;
            la.salience = 0.22f;
            la.reason = "trivial plumbing";
        }
        else if (isGuard && effectiveDepth == 0)
        {
            la.role = LineRole.boilerplate;
            la.salience = 0.26f;
            la.reason = "guard clause";
        }
        else if (isBraceOnly)
        {
            la.role = LineRole.supporting;
            la.salience = 0.38f;
            la.reason = "";
        }
        else if (isRepetitive[i] && effectiveDepth == 0 && !hasBoundary)
        {
            la.role = LineRole.boilerplate;
            la.salience = 0.24f;
            la.reason = "repetitive pattern";
        }
        else if (heat >= 0.40f)
        {
            la.role = LineRole.hot;
            la.salience = clamp(0.84f + heat * 0.16f, 0.84f, 1.0f);
            string r = hasRecursion ? "recursive call"
                : ("loop depth " ~ to!string(max(cast(size_t) 1, effectiveDepth)));
            if (hasScanInLoop) r ~= " + scan/sort";
            else if (hasAllocInLoop) r ~= " + alloc";
            la.reason = r;
        }
        else if (hasBoundary || hasMutation)
        {
            la.role = LineRole.boundary;
            la.salience = 0.85f;
            la.reason = hasBoundary ? "I/O / boundary" : "state mutation";
        }
        else if (inEntryFunc && (hasControlBranch || hasCoreCall || trimmed.startsWith("return ")))
        {
            la.role = LineRole.core;
            la.salience = 0.86f;
            la.reason = hasCoreCall ? "core entrypoint · central call" : "core entrypoint";
        }
        else if (hasCoreCall || (hasControlBranch && !isGuard))
        {
            la.role = LineRole.core;
            la.salience = hasCoreCall ? 0.80f : 0.74f;
            la.reason = hasCoreCall ? "central call" : "branch logic";
        }
        else if (fi >= 0 && funcs[fi].startIdx == i && funcs[fi].isEntrypoint)
        {
            la.role = LineRole.core;
            la.salience = 0.82f;
            la.reason = "entrypoint signature";
        }
        else
        {
            la.role = LineRole.supporting;
            la.salience = 0.50f;
            la.reason = "supporting";
        }

        if (la.role == LineRole.boilerplate)
            la.spans = null;

        // Record line before updating post-line brace/loop state
        outLines[i] = la;

        // Update brace depth and loop stack after line
        if (isPython)
        {
            if (hasLoopKw && trimmed.length && trimmed[$ - 1] == ':')
                loopStack ~= LoopScope(0, cast(int) indent, false);
        }
        else
        {
            const prevBrace = curBrace;
            curBrace = max(0, curBrace + openBraces - closeBraces);

            // Pop any single-line loop after its body statement finishes
            while (loopStack.length && loopStack[$ - 1].isSingleLine)
                loopStack.length--;

            // Push new loop scope
            if (hasLoopKw)
            {
                if (openBraces > closeBraces)
                {
                    loopStack ~= LoopScope(prevBrace, cast(int) indent, false);
                    pendingLoopHeaderLine = false;
                }
                else if (openBraces == 0 && trimmed[$ - 1] != ';' && trimmed[$ - 1] != '}')
                {
                    pendingLoopHeaderLine = true;
                    pendingLoopBrace = prevBrace;
                }
            }

            // Pop brace-delimited loops that closed on this line
            while (loopStack.length && !loopStack[$ - 1].isSingleLine && curBrace <= loopStack[$ - 1].braceDepth && closeBraces > 0)
                loopStack.length--;
        }
    }

    // Build cohesive Core Boxes (med-high grey structural islands)
    buildCoreBoxes(texts, indents, windowStart, outLines, outBoxes);
    // Build Hot Loop Regions (contiguous loop depth >= 1 spans)
    buildHotRegions(texts, indents, windowStart, outLines, outBoxes);
}

private void buildCoreBoxes(const(string)[] texts, const(size_t)[] indents, size_t windowStart,
    ref LineAnalysis[] lines, ref CodeBoxRegion[] boxes) @safe
{
    const n = lines.length;
    size_t i = 0;
    while (i < n)
    {
        const isHigh = (lines[i].salience >= 0.72f || lines[i].role == LineRole.core
            || lines[i].role == LineRole.boundary || lines[i].role == LineRole.hot);
        if (!isHigh)
        {
            i++;
            continue;
        }
        const start = i;
        size_t end = i;
        size_t j = i + 1;
        while (j < n)
        {
            const jHigh = (lines[j].salience >= 0.72f || lines[j].role == LineRole.core
                || lines[j].role == LineRole.boundary || lines[j].role == LineRole.hot);
            if (jHigh)
            {
                end = j;
                j++;
                continue;
            }
            // Bridge a single isolated blank/supporting/brace line inside a core island.
            if (j + 1 < n && lines[j].role != LineRole.boilerplate)
            {
                const nextHigh = (lines[j + 1].salience >= 0.72f || lines[j + 1].role == LineRole.core
                    || lines[j + 1].role == LineRole.boundary || lines[j + 1].role == LineRole.hot);
                if (nextHigh)
                {
                    end = j + 1;
                    j += 2;
                    continue;
                }
            }
            break;
        }

        const spanLen = end - start + 1;
        const singleHot = (spanLen == 1 && lines[start].heat >= 0.75f);
        if (spanLen >= 2 || singleHot)
        {
            size_t minInd = size_t.max;
            float peak = 0f;
            foreach (k; start .. end + 1)
            {
                lines[k].inCoreBox = true;
                if (!isBlankOrWs(texts[k]))
                    minInd = min(minInd, indents[k]);
                peak = max(peak, lines[k].heat);
            }
            if (minInd == size_t.max) minInd = 0;
            boxes ~= CodeBoxRegion(windowStart + start, windowStart + end, false, minInd, peak);
        }
        i = end + 1;
    }
}

private void buildHotRegions(const(string)[] texts, const(size_t)[] indents, size_t windowStart,
    const(LineAnalysis)[] lines, ref CodeBoxRegion[] boxes) @safe
{
    const n = lines.length;
    size_t i = 0;
    while (i < n)
    {
        if (lines[i].loopDepth == 0)
        {
            i++;
            continue;
        }
        const start = i;
        size_t end = i;
        float peak = lines[i].heat;
        size_t minInd = isBlankOrWs(texts[i]) ? size_t.max : indents[i];
        size_t j = i + 1;
        while (j < n && lines[j].loopDepth > 0)
        {
            end = j;
            peak = max(peak, lines[j].heat);
            if (!isBlankOrWs(texts[j]))
                minInd = min(minInd, indents[j]);
            j++;
        }
        if (minInd == size_t.max) minInd = 0;
        boxes ~= CodeBoxRegion(windowStart + start, windowStart + end, true, minInd, peak);
        i = end + 1;
    }
}

unittest
{
    const sample =
        "import std.stdio;\n"
        ~ "import std.string;\n"
        ~ "// Boilerplate comment\n"
        ~ "void main() {\n"
        ~ "    if (!ok) return;\n"
        ~ "    writeln(\"debug\");\n"
        ~ "    foreach (i; 0 .. n) {\n"
        ~ "        foreach (j; 0 .. m) {\n"
        ~ "            results ~= format(\"%d\", i + j);\n"
        ~ "        }\n"
        ~ "    }\n"
        ~ "    write(results);\n"
        ~ "}\n";

    auto buf = new CoWBuffer(sample, false);
    auto cache = new StructureAnalysisCache();
    cache.ensureAnalyzed(buf, Language.d, 0);
    assert(cache.isActive());

    assert(cache.lineInfo(0).role == LineRole.boilerplate);
    assert(cache.lineInfo(1).role == LineRole.boilerplate);
    assert(cache.lineInfo(2).role == LineRole.boilerplate);
    assert(cache.lineInfo(4).role == LineRole.boilerplate); // guard
    assert(cache.lineInfo(5).role == LineRole.boilerplate); // logging

    // Nested loop + alloc inside loop
    const nested = cache.lineInfo(8);
    assert(nested.role == LineRole.hot);
    assert(nested.loopDepth >= 2);
    assert(nested.heat >= 0.78f);
    assert(nested.spans.length > 0);

    // Boundary call
    assert(cache.lineInfo(11).role == LineRole.boundary);

    // Should have core box + hot loop region
    bool sawCore = false;
    bool sawHot = false;
    foreach (ref b; cache.boxes())
    {
        if (b.isHot) sawHot = true;
        else sawCore = true;
    }
    assert(sawCore && sawHot);

    // Cache reuse on same version
    const prevVer = cache.analyzedVersion();
    cache.ensureAnalyzed(buf, Language.d, 0);
    assert(cache.analyzedVersion() == prevVer);

    // Helper mode parsing
    assert(parseHighlightMode("overlay") == HighlightMode.overlay);
    assert(parseHighlightMode("Significance") == HighlightMode.significance);
    assert(parseHighlightMode("combined") == HighlightMode.combined);
    assert(nextHighlightMode(HighlightMode.combined) == HighlightMode.syntax);
}

unittest
{
    // Direct recursion & Python indentation loop tracking
    const pySample =
        "import os\n"
        ~ "def fib(n):\n"
        ~ "    if n <= 1: return n\n"
        ~ "    for i in range(n):\n"
        ~ "        items.append(i)\n"
        ~ "    return fib(n - 1) + fib(n - 2)\n";
    auto buf = new CoWBuffer(pySample, false);
    auto cache = new StructureAnalysisCache();
    cache.ensureAnalyzed(buf, Language.python, 0);

    assert(cache.lineInfo(0).role == LineRole.boilerplate);
    assert(cache.lineInfo(4).role == LineRole.hot);
    assert(cache.lineInfo(5).role == LineRole.hot); // recursion
    assert(cache.lineInfo(5).reason.indexOf("recursive") >= 0);
}

unittest
{
    // Repetitive low-entropy boilerplate detection
    const tsSample =
        "case 'a': return 1;\n"
        ~ "case 'b': return 2;\n"
        ~ "case 'c': return 3;\n"
        ~ "case 'd': return 4;\n"
        ~ "case 'e': return 5;\n";
    auto buf = new CoWBuffer(tsSample, false);
    auto cache = new StructureAnalysisCache();
    cache.ensureAnalyzed(buf, Language.typescript, 0);
    assert(cache.lineInfo(0).role == LineRole.boilerplate);
    assert(cache.lineInfo(4).role == LineRole.boilerplate);
}
