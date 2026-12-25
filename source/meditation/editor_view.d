/// Virtualized syntax-highlighted code viewport (`hintCustomPaint`) + lazy Tier-1 views.
module meditation.editor_view;

import dew;
import dew.layout : measureText;
import dui;
import dui.theme_paint : hintCustomPaint, hintSurface, SurfaceRole;
import meditation.buffer;
import meditation.lexer;
import meditation.wrap_cache;
import std.algorithm : clamp, max, min;
import std.conv : to;
import std.format : format;
import std.string : strip;
import text_engine.ast_prune : IncrementalAstCache, PruneConfig, SyntaxKind, SyntaxNode;

enum EditorMode : ubyte
{
    raw,
    enhanced,
    form,
    dsl,
}

string modeLabel(EditorMode m) @safe @nogc pure nothrow
{
    final switch (m)
    {
    case EditorMode.raw: return "Raw";
    case EditorMode.enhanced: return "Enhanced";
    case EditorMode.form: return "Form";
    case EditorMode.dsl: return "DSL";
    }
}

struct SyntaxPalette
{
    ColorRgba bg;
    ColorRgba gutterBg;
    ColorRgba gutterFg;
    ColorRgba activeLineBg;
    ColorRgba selectionBg;
    ColorRgba caret;
    ColorRgba plain;
    ColorRgba keyword;
    ColorRgba type;
    ColorRgba str;
    ColorRgba comment;
    ColorRgba number;
    ColorRgba heading;
    ColorRgba punctuation;
    ColorRgba findBg;
}

SyntaxPalette syntaxPalette(bool dark) @safe @nogc pure nothrow
{
    SyntaxPalette p;
    if (dark)
    {
        p.bg = ColorRgba.rgb(17, 20, 29);
        p.gutterBg = ColorRgba.rgb(13, 16, 24);
        p.gutterFg = ColorRgba.rgb(100, 116, 139);
        p.activeLineBg = ColorRgba.rgba(56, 189, 248, 22);
        p.selectionBg = ColorRgba.rgba(56, 189, 248, 68);
        p.caret = ColorRgba.rgb(52, 211, 153);
        p.plain = ColorRgba.rgb(226, 232, 240);
        p.keyword = ColorRgba.rgb(192, 132, 252);
        p.type = ColorRgba.rgb(56, 189, 248);
        p.str = ColorRgba.rgb(52, 211, 153);
        p.comment = ColorRgba.rgb(100, 116, 139);
        p.number = ColorRgba.rgb(251, 191, 36);
        p.heading = ColorRgba.rgb(125, 211, 252);
        p.punctuation = ColorRgba.rgb(148, 163, 184);
        p.findBg = ColorRgba.rgba(251, 191, 36, 95);
    }
    else
    {
        p.bg = ColorRgba.rgb(250, 251, 253);
        p.gutterBg = ColorRgba.rgb(241, 244, 249);
        p.gutterFg = ColorRgba.rgb(100, 116, 139);
        p.activeLineBg = ColorRgba.rgba(14, 165, 233, 20);
        p.selectionBg = ColorRgba.rgba(14, 165, 233, 52);
        p.caret = ColorRgba.rgb(5, 150, 105);
        p.plain = ColorRgba.rgb(24, 30, 44);
        p.keyword = ColorRgba.rgb(124, 58, 237);
        p.type = ColorRgba.rgb(2, 132, 199);
        p.str = ColorRgba.rgb(5, 150, 105);
        p.comment = ColorRgba.rgb(115, 128, 148);
        p.number = ColorRgba.rgb(180, 83, 9);
        p.heading = ColorRgba.rgb(3, 105, 161);
        p.punctuation = ColorRgba.rgb(71, 85, 105);
        p.findBg = ColorRgba.rgba(250, 204, 21, 120);
    }
    return p;
}

ColorRgba tokenColor(const ref SyntaxPalette p, TokenKind k) @safe @nogc pure nothrow
{
    final switch (k)
    {
    case TokenKind.plain: return p.plain;
    case TokenKind.keyword: return p.keyword;
    case TokenKind.type: return p.type;
    case TokenKind.str: return p.str;
    case TokenKind.comment: return p.comment;
    case TokenKind.number: return p.number;
    case TokenKind.heading: return p.heading;
    case TokenKind.operator_: return p.punctuation;
    case TokenKind.punctuation: return p.punctuation;
    }
}

struct OutlineSymbol
{
    string label;
    string kind;
    size_t line;
}

/// Extract lightweight structural symbols lazily (only called in Enhanced mode or Outline open).
OutlineSymbol[] extractOutline(CoWBuffer buf, Language lang) @trusted
{
    OutlineSymbol[] outSyms;
    const total = min(buf.lineCount(), cast(size_t) 4000);
    if (lang == Language.typst)
    {
        foreach (idx; 0 .. total)
        {
            const line = buf.lineText(idx).strip;
            if (!line.length) continue;
            if (line[0] == '=')
            {
                size_t lvl = 0;
                while (lvl < line.length && line[lvl] == '=') lvl++;
                if (lvl < line.length && line[lvl] == ' ')
                    outSyms ~= OutlineSymbol(line[lvl .. $].strip, "H" ~ to!string(lvl), idx);
            }
            else if (line.length > 5 && line[0 .. 5] == "#let ")
            {
                outSyms ~= OutlineSymbol(line.length > 52 ? line[0 .. 52] ~ "…" : line, "let", idx);
            }
            if (outSyms.length >= 120) break;
        }
        return outSyms;
    }
    if (lang == Language.markdown || lang == Language.asciidoc)
    {
        auto ast = new IncrementalAstCache();
        auto root = ast.updateAndPrune(buf.fullText(), PruneConfig(3, 0, total, 0));
        foreach (ref ch; root.children)
        {
            if (ch.kind == SyntaxKind.heading)
                outSyms ~= OutlineSymbol(ch.text, "H" ~ to!string(ch.level), ch.startLine);
            else if (ch.kind == SyntaxKind.taskItem)
                outSyms ~= OutlineSymbol(ch.text, ch.level ? "done" : "todo", ch.startLine);
        }
        return outSyms;
    }
    foreach (idx; 0 .. total)
    {
        const line = buf.lineText(idx).strip;
        if (!line.length)
            continue;
        if (lang == Language.d || lang == Language.cpp || lang == Language.rust || lang == Language.typescript)
        {
            foreach (prefix; ["class ", "struct ", "interface ", "enum ", "fn ", "function ", "export function ", "def "])
            {
                if (line.length > prefix.length && line[0 .. prefix.length] == prefix)
                {
                    outSyms ~= OutlineSymbol(line.length > 52 ? line[0 .. 52] ~ "…" : line, prefix.strip, idx);
                    break;
                }
            }
        }
        else if (lang == Language.python)
        {
            if (line.length > 4 && (line[0 .. 4] == "def " || (line.length > 6 && line[0 .. 6] == "class ")))
                outSyms ~= OutlineSymbol(line.length > 52 ? line[0 .. 52] ~ "…" : line, line[0] == 'd' ? "def" : "class", idx);
        }
        else if (lang == Language.kdl)
        {
            if (line.length > 1 && line[$ - 1] == '{')
                outSyms ~= OutlineSymbol(line[0 .. $ - 1].strip, "node", idx);
        }
        if (outSyms.length >= 120)
            break;
    }
    return outSyms;
}

/// Virtualized retained-mode editor canvas widget. Draws ONLY visible lines.
Widget CodeViewportWidget(
    CoWBuffer buf,
    ViewportLexerCache lexer,
    SoftWrapCache wrapCache,
    bool dark,
    string fontFace,
    float fontSize,
    float lineHeight,
    size_t scrollLine,
    size_t caretOffset,
    size_t anchorOffset,
    string findQuery,
    void delegate(size_t line, size_t col) @safe onClickPos = null,
) @trusted
{
    const pal = syntaxPalette(dark);
    const totalLines = max(cast(size_t) 1, buf.lineCount());
    const digits = max(cast(size_t) 3, to!string(totalLines).length);
    const charW = max(6.5f, fontSize * 0.59f);
    const gutterW = cast(float) (digits * charW + 22f);

    auto w = Container()
        .flexGrow(1)
        .clipContent(true)
        .focusable(true)
        .focusKey("meditation:viewport")
        .cursor(CursorShape.IBeam);

    return hintCustomPaint(w, (ref DisplayList list, const ref ThemeTokens tokens,
        float x, float y, float bw, float bh) @trusted
    {
        if (bw <= 4f || bh <= 4f)
            return;

        list.clipPush(x, y, bw, bh);
        scope (exit) list.clipPop();

        // Background + gutter rail
        list.fillRect(x, y, bw, bh, pal.bg);
        list.fillRect(x, y, gutterW, bh, pal.gutterBg);
        list.line(x + gutterW, y, x + gutterW, y + bh, 1f, dark ? ColorRgba.rgb(36, 42, 58) : ColorRgba.rgb(218, 224, 234));

        const textX = x + gutterW + 12f;
        const textW = max(60f, bw - gutterW - 24f);
        const visibleRows = cast(size_t) max(1, cast(int) (bh / lineHeight) + 1);
        const wrapCols = cast(size_t) max(16, cast(int) (textW / charW));
        wrapCache.configure(wrapCache.enabled, wrapCols, buf.contentVersion());

        const caretLC = buf.lineColAt(caretOffset);
        const selStart = min(caretOffset, anchorOffset);
        const selEnd = max(caretOffset, anchorOffset);
        const hasSel = selEnd > selStart;

        const firstLog = min(scrollLine, totalLines - 1);
        const estLastLog = min(totalLines - 1, firstLog + visibleRows);
        lexer.syncVersion(buf.contentVersion());
        lexer.warmRange(firstLog, estLastLog, totalLines, (size_t i) @trusted => buf.lineText(i), 80);

        float py = y + 4f;
        size_t logIdx = firstLog;
        size_t rowsDrawn = 0;

        while (logIdx < totalLines && rowsDrawn <= visibleRows)
        {
            const lineStr = buf.lineText(logIdx);
            const lineBaseOff = buf.offsetAt(logIdx, 0);
            const toks = lexer.tokensForLine(logIdx, lineStr);
            const slices = wrapCache.slicesForLine(logIdx, lineStr);
            const isCaretLine = (logIdx == caretLC.line);

            foreach (ref sl; slices)
            {
                if (rowsDrawn > visibleRows)
                    break;
                if (isCaretLine)
                    list.fillRect(x + gutterW + 1f, py, bw - gutterW - 1f, lineHeight, pal.activeLineBg);

                // Gutter line number only on first slice of logical line
                if (!sl.isContinuation)
                {
                    const lnStr = to!string(logIdx + 1);
                    const lnW = measureText(lnStr, fontSize * 0.88f, false, fontFace);
                    list.textRun(x + gutterW - lnW - 10f, py + lineHeight * 0.72f,
                        fontSize * 0.88f, false, lnStr, isCaretLine ? pal.caret : pal.gutterFg, fontFace);
                }

                // Selection highlight overlapping this slice
                if (hasSel)
                {
                    const slStartOff = lineBaseOff + sl.byteStart;
                    const slEndOff = lineBaseOff + sl.byteEnd;
                    if (selEnd > slStartOff && selStart < slEndOff)
                    {
                        const sCol = max(selStart, slStartOff) - slStartOff;
                        const eCol = min(selEnd, slEndOff) - slStartOff;
                        list.fillRect(textX + sCol * charW, py, max(4f, (eCol - sCol) * charW), lineHeight, pal.selectionBg);
                    }
                }

                // Find highlight
                if (findQuery.length && sl.byteEnd > sl.byteStart)
                {
                    const seg = lineStr[sl.byteStart .. sl.byteEnd];
                    if (seg.length >= findQuery.length)
                    {
                        import std.string : indexOf, CaseSensitive;
                        size_t searchPos = 0;
                        while (searchPos + findQuery.length <= seg.length)
                        {
                            const hit = indexOf(seg[searchPos .. $], findQuery, CaseSensitive.no);
                            if (hit < 0)
                                break;
                            const hs = searchPos + cast(size_t) hit;
                            list.fillRect(textX + hs * charW, py + 1f, findQuery.length * charW, lineHeight - 2f, pal.findBg);
                            searchPos = hs + findQuery.length;
                        }
                    }
                }

                // Syntax-colored token runs for this visual slice
                if (sl.byteEnd > sl.byteStart)
                {
                    if (toks.length)
                    {
                        foreach (ref tk; toks)
                        {
                            const tStart = cast(size_t) tk.start;
                            const tEnd = min(lineStr.length, tStart + cast(size_t) tk.length);
                            if (tEnd <= sl.byteStart || tStart >= sl.byteEnd)
                                continue;
                            const cs = max(tStart, sl.byteStart);
                            const ce = min(tEnd, sl.byteEnd);
                            if (ce > cs)
                            {
                                const run = lineStr[cs .. ce];
                                list.textRun(textX + (cs - sl.byteStart) * charW, py + lineHeight * 0.72f,
                                    fontSize, false, run, tokenColor(pal, tk.kind), fontFace);
                            }
                        }
                    }
                    else
                    {
                        list.textRun(textX, py + lineHeight * 0.72f, fontSize, false,
                            lineStr[sl.byteStart .. sl.byteEnd], pal.plain, fontFace);
                    }
                }

                // Caret beam
                if (isCaretLine && caretLC.column >= sl.byteStart && caretLC.column <= sl.byteEnd)
                {
                    if (!sl.isContinuation || caretLC.column > sl.byteStart || sl.byteStart == sl.byteEnd)
                    {
                        const cx = textX + (caretLC.column - sl.byteStart) * charW;
                        list.fillRect(cx, py + 2f, 2f, lineHeight - 4f, pal.caret);
                    }
                }

                py += lineHeight;
                rowsDrawn++;
            }
            logIdx++;
        }
    });
}
