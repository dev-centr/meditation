/// Virtualized syntax-highlighted code viewport (`hintCustomPaint`) + lazy Tier-1 views.
module meditation.editor_view;

import dew;
import dew.layout : measureText;
import dui;
import dui.theme_paint : hintCustomPaint, hintSurface, SurfaceRole;
import meditation.buffer;
import meditation.lexer;
import meditation.structure_analysis;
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

/// Alpha-blend `fg` over opaque `bg` using `opacity` in [0, 1], always returning `a = 255`
/// because Win32 GDI `SetTextColor` ignores the alpha byte.
ColorRgba blendOver(ColorRgba bg, ColorRgba fg, float opacity) @safe @nogc pure nothrow
{
    const a = clamp(opacity, 0.0f, 1.0f);
    const inv = 1.0f - a;
    const r = cast(ubyte) clamp(cast(int) (fg.r * a + bg.r * inv + 0.5f), 0, 255);
    const g = cast(ubyte) clamp(cast(int) (fg.g * a + bg.g * inv + 0.5f), 0, 255);
    const b = cast(ubyte) clamp(cast(int) (fg.b * a + bg.b * inv + 0.5f), 0, 255);
    return ColorRgba.rgb(r, g, b);
}

/// Alpha-blend an RGBA tint over opaque `bg` using `tint.a / 255`.
ColorRgba blendTint(ColorRgba bg, ColorRgba tint) @safe @nogc pure nothrow
{
    return blendOver(bg, tint, cast(float) tint.a / 255.0f);
}

/// Desaturate `c` toward Rec.709 luminance by `amount` in [0, 1].
ColorRgba desaturate(ColorRgba c, float amount) @safe @nogc pure nothrow
{
    const t = clamp(amount, 0.0f, 1.0f);
    const lum = 0.2126f * c.r + 0.7152f * c.g + 0.0722f * c.b;
    const r = cast(ubyte) clamp(cast(int) (c.r + (lum - c.r) * t + 0.5f), 0, 255);
    const g = cast(ubyte) clamp(cast(int) (c.g + (lum - c.g) * t + 0.5f), 0, 255);
    const b = cast(ubyte) clamp(cast(int) (c.b + (lum - c.b) * t + 0.5f), 0, 255);
    return ColorRgba.rgb(r, g, b);
}

private ColorRgba hotInkColor(bool dark, float heat) @safe @nogc pure nothrow
{
    const t = clamp((heat - 0.35f) / 0.50f, 0.0f, 1.0f);
    if (dark)
    {
        // Warm orange -> vivid coral-red
        return blendOver(ColorRgba.rgb(251, 146, 60), ColorRgba.rgb(255, 88, 88), t);
    }
    // Deep burnt orange -> vivid crimson
    return blendOver(ColorRgba.rgb(194, 65, 12), ColorRgba.rgb(185, 28, 28), t);
}

/// Resolve the final opaque (`a == 255`) text color for a token/span run.
ColorRgba resolveRunColor(
    bool dark,
    const ref SyntaxPalette pal,
    ColorRgba surfaceBg,
    TokenKind tk,
    const ref LineAnalysis la,
    SpanHighlightKind spanKind,
    HighlightMode hmode,
    const ref OverlayLayers layers,
) @safe @nogc pure nothrow
{
    if (hmode == HighlightMode.syntax)
        return tokenColor(pal, tk);

    if (hmode == HighlightMode.overlay)
    {
        ColorRgba base = tokenColor(pal, tk);
        if (!layers.fadeBoilerplate)
            return ColorRgba.rgb(base.r, base.g, base.b);

        if (la.role == LineRole.boilerplate)
        {
            const opacity = clamp(1.0f - layers.boilerplateFade * 0.92f, 0.30f, 0.55f);
            return blendOver(surfaceBg, desaturate(base, 0.72f), opacity);
        }
        if (spanKind == SpanHighlightKind.ceremony)
        {
            return blendOver(surfaceBg, desaturate(base, 0.25f), 0.66f);
        }
        if (la.role == LineRole.supporting)
        {
            return blendOver(surfaceBg, desaturate(base, 0.14f), 0.86f);
        }
        return ColorRgba.rgb(base.r, base.g, base.b);
    }

    // Significance & Combined: replace part-of-speech hues with cognitive weight.
    const bool useFade = (hmode == HighlightMode.combined) ? layers.fadeBoilerplate : true;

    if (spanKind == SpanHighlightKind.hot || la.role == LineRole.hot)
    {
        if (spanKind == SpanHighlightKind.ceremony && la.heat < 0.70f)
            return blendOver(surfaceBg, hotInkColor(dark, la.heat), 0.72f);
        const h = spanKind == SpanHighlightKind.hot ? max(la.heat, 0.72f) : la.heat;
        return hotInkColor(dark, h);
    }
    if (spanKind == SpanHighlightKind.boundary || la.role == LineRole.boundary)
    {
        const amber = dark ? ColorRgba.rgb(251, 191, 36) : ColorRgba.rgb(180, 83, 9);
        if (spanKind == SpanHighlightKind.ceremony)
            return blendOver(surfaceBg, amber, 0.68f);
        return amber;
    }
    if (la.role == LineRole.boilerplate)
    {
        const gray = dark ? ColorRgba.rgb(148, 160, 178) : ColorRgba.rgb(108, 118, 134);
        const fade = (hmode == HighlightMode.combined && useFade) ? layers.boilerplateFade : 0.56f;
        const opacity = useFade ? clamp(1.0f - fade * 0.88f, 0.32f, 0.58f) : 0.72f;
        return blendOver(surfaceBg, gray, opacity);
    }
    if (la.role == LineRole.core || spanKind == SpanHighlightKind.coreCall)
    {
        const crisp = dark ? ColorRgba.rgb(241, 245, 249) : ColorRgba.rgb(15, 23, 42);
        if (spanKind == SpanHighlightKind.ceremony && useFade)
            return blendOver(surfaceBg, crisp, 0.66f);
        return crisp;
    }

    // Supporting neutral ink
    const neutral = dark ? ColorRgba.rgb(176, 186, 200) : ColorRgba.rgb(78, 88, 104);
    if (spanKind == SpanHighlightKind.ceremony && useFade)
        return blendOver(surfaceBg, neutral, 0.70f);
    return neutral;
}

private SpanHighlightKind dominantSpanAt(const ref LineAnalysis la, size_t bytePos) @safe @nogc pure nothrow
{
    SpanHighlightKind best = SpanHighlightKind.none;
    foreach (ref sp; la.spans)
    {
        if (bytePos >= sp.byteStart && bytePos < sp.byteEnd)
        {
            if (cast(ubyte) sp.kind > cast(ubyte) best)
                best = sp.kind;
        }
    }
    return best;
}

private struct VisualRowInfo
{
    size_t logIdx;
    VisualSlice sl;
    float py;
    bool isCaretLine;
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
    StructureAnalysisCache analysis = null,
    HighlightMode highlightMode = HighlightMode.syntax,
    OverlayLayers layers = OverlayLayers.init,
) @trusted
{
    const pal = syntaxPalette(dark);
    const totalLines = max(cast(size_t) 1, buf.lineCount());
    const digits = max(cast(size_t) 3, to!string(totalLines).length);
    const charW = max(6.5f, fontSize * 0.59f);
    const gutterW = cast(float) (digits * charW + 22f);

    const bool showBoxes = (highlightMode == HighlightMode.overlay || highlightMode == HighlightMode.combined)
        && layers.coreBoxes && analysis !is null;
    const bool showUnderlights = (highlightMode == HighlightMode.overlay || highlightMode == HighlightMode.combined)
        && layers.underlights && analysis !is null;
    const bool showGutterTicks = (highlightMode != HighlightMode.syntax) && analysis !is null;

    const coreBoxFill = dark ? ColorRgba.rgba(54, 62, 78, 115) : ColorRgba.rgba(220, 226, 236, 125);
    const coreBoxBorder = dark ? ColorRgba.rgba(148, 160, 178, 220) : ColorRgba.rgba(96, 108, 126, 225);
    const hotRailColor = dark ? ColorRgba.rgb(248, 113, 113) : ColorRgba.rgb(220, 38, 38);
    const boundaryRailColor = dark ? ColorRgba.rgb(251, 191, 36) : ColorRgba.rgb(217, 119, 6);
    const coreRailColor = dark ? ColorRgba.rgb(148, 160, 178) : ColorRgba.rgb(100, 116, 139);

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

        // Layer 1: Background + gutter rail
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

        if (highlightMode != HighlightMode.syntax && analysis !is null)
            analysis.ensureAnalyzed(buf, lexer.lang, firstLog);

        // Pre-layout visible visual rows so background boxes/washes know exact line bounds.
        VisualRowInfo[] rows;
        float[size_t] lineTopY;
        float[size_t] lineBotY;
        float py = y + 4f;
        size_t logIdx = firstLog;
        size_t rowsDrawn = 0;

        while (logIdx < totalLines && rowsDrawn <= visibleRows)
        {
            const lineStr = buf.lineText(logIdx);
            const slices = wrapCache.slicesForLine(logIdx, lineStr);
            const isCaretLine = (logIdx == caretLC.line);
            foreach (ref sl; slices)
            {
                if (rowsDrawn > visibleRows)
                    break;
                rows ~= VisualRowInfo(logIdx, sl, py, isCaretLine);
                if (logIdx !in lineTopY)
                    lineTopY[logIdx] = py;
                lineBotY[logIdx] = py + lineHeight;
                py += lineHeight;
                rowsDrawn++;
            }
            logIdx++;
        }

        const lastVisLog = rows.length ? rows[$ - 1].logIdx : firstLog;

        // Layer 2: Cohesive med-high grey structural boxes around core code blocks
        if (showBoxes)
        {
            foreach (ref reg; analysis.boxes())
            {
                if (reg.isHot || reg.endLine < firstLog || reg.startLine > lastVisLog)
                    continue;
                const visStart = max(reg.startLine, firstLog);
                const visEnd = min(reg.endLine, lastVisLog);
                auto pTop = visStart in lineTopY;
                auto pBot = visEnd in lineBotY;
                if (pTop is null || pBot is null)
                    continue;
                const boxX = clamp(textX + reg.minIndentCols * charW - 8f, x + gutterW + 6f, x + bw - 80f);
                const boxW = max(24f, (x + bw - 12f) - boxX);
                const boxY = *pTop - 2.5f;
                const boxH = (*pBot - *pTop) + 5f;
                list.fillRoundedRect(boxX, boxY, boxW, boxH, 6f, coreBoxFill);
                list.strokeRoundedRect(boxX, boxY, boxW, boxH, 6f, coreBoxBorder, 1.5f);
            }
        }

        // Layer 3: Soft red hot-loop washes + 3px left accent rail
        if (showUnderlights)
        {
            foreach (ref reg; analysis.boxes())
            {
                if (!reg.isHot || reg.endLine < firstLog || reg.startLine > lastVisLog)
                    continue;
                const visStart = max(reg.startLine, firstLog);
                const visEnd = min(reg.endLine, lastVisLog);
                auto pTop = visStart in lineTopY;
                auto pBot = visEnd in lineBotY;
                if (pTop is null || pBot is null)
                    continue;
                const washAlpha = cast(ubyte) clamp(cast(int) (20 + reg.peakHeat * 24), 20, 44);
                const washColor = dark ? ColorRgba.rgba(239, 68, 68, washAlpha) : ColorRgba.rgba(220, 38, 38, washAlpha);
                const rx = clamp(textX + reg.minIndentCols * charW - 6f, x + gutterW + 8f, x + bw - 60f);
                const rw = max(20f, (x + bw - 16f) - rx);
                const ry = *pTop - 1f;
                const rh = (*pBot - *pTop) + 2f;
                list.fillRoundedRect(rx, ry, rw, rh, 4f, washColor);
                list.fillRect(rx, ry + 2f, 3f, max(2f, rh - 4f), hotRailColor);
            }
        }

        // Layer 4–8: Per-row gutter ticks, highlights, sub-line underlights, text runs, and caret
        foreach (ref vr; rows)
        {
            const rowLog = vr.logIdx;
            const sl = vr.sl;
            const rPy = vr.py;
            const lineStr = buf.lineText(rowLog);
            const lineBaseOff = buf.offsetAt(rowLog, 0);
            const toks = lexer.tokensForLine(rowLog, lineStr);
            const la = (highlightMode != HighlightMode.syntax && analysis !is null)
                ? analysis.lineInfo(rowLog) : LineAnalysis.init;

            // Layer 4: Gutter significance indicator ticks
            if (showGutterTicks)
            {
                if (la.role == LineRole.hot)
                    list.fillRect(x + gutterW - 3f, rPy, 3f, lineHeight, hotRailColor);
                else if (la.role == LineRole.boundary)
                    list.fillRect(x + gutterW - 3f, rPy, 3f, lineHeight, boundaryRailColor);
                else if (la.role == LineRole.core)
                    list.fillRect(x + gutterW - 3f, rPy, 3f, lineHeight, coreRailColor);
            }

            // Layer 5: Active line highlight, selection, and find highlight
            if (vr.isCaretLine)
                list.fillRect(x + gutterW + 1f, rPy, bw - gutterW - 1f, lineHeight, pal.activeLineBg);

            if (!sl.isContinuation)
            {
                const lnStr = to!string(rowLog + 1);
                const lnW = measureText(lnStr, fontSize * 0.88f, false, fontFace);
                list.textRun(x + gutterW - lnW - 10f, rPy + lineHeight * 0.72f,
                    fontSize * 0.88f, false, lnStr, vr.isCaretLine ? pal.caret : pal.gutterFg, fontFace);
            }

            if (hasSel)
            {
                const slStartOff = lineBaseOff + sl.byteStart;
                const slEndOff = lineBaseOff + sl.byteEnd;
                if (selEnd > slStartOff && selStart < slEndOff)
                {
                    const sCol = max(selStart, slStartOff) - slStartOff;
                    const eCol = min(selEnd, slEndOff) - slStartOff;
                    list.fillRect(textX + sCol * charW, rPy, max(4f, (eCol - sCol) * charW), lineHeight, pal.selectionBg);
                }
            }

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
                        list.fillRect(textX + hs * charW, rPy + 1f, findQuery.length * charW, lineHeight - 2f, pal.findBg);
                        searchPos = hs + findQuery.length;
                    }
                }
            }

            // Compute effective background for opaque GDI text pre-blending
            ColorRgba rowBg = pal.bg;
            if (showBoxes && la.inCoreBox)
                rowBg = blendTint(rowBg, coreBoxFill);
            if (showUnderlights && la.loopDepth > 0)
            {
                const wA = cast(ubyte) clamp(cast(int) (20 + la.heat * 24), 20, 44);
                const wc = dark ? ColorRgba.rgba(239, 68, 68, wA) : ColorRgba.rgba(220, 38, 38, wA);
                rowBg = blendTint(rowBg, wc);
            }
            if (vr.isCaretLine)
                rowBg = blendTint(rowBg, pal.activeLineBg);

            // Layer 6: Sub-line color underlight pills for hot & boundary spans
            if (showUnderlights && la.spans.length && sl.byteEnd > sl.byteStart)
            {
                foreach (ref sp; la.spans)
                {
                    if (sp.kind != SpanHighlightKind.hot && sp.kind != SpanHighlightKind.boundary)
                        continue;
                    const sStart = cast(size_t) sp.byteStart;
                    const sEnd = min(lineStr.length, cast(size_t) sp.byteEnd);
                    if (sEnd <= sl.byteStart || sStart >= sl.byteEnd)
                        continue;
                    const cs = max(sStart, sl.byteStart);
                    const ce = min(sEnd, sl.byteEnd);
                    if (ce > cs)
                    {
                        const pillColor = sp.kind == SpanHighlightKind.hot
                            ? (dark ? ColorRgba.rgba(239, 68, 68, 72) : ColorRgba.rgba(220, 38, 38, 52))
                            : (dark ? ColorRgba.rgba(245, 158, 11, 58) : ColorRgba.rgba(217, 119, 6, 48));
                        const pillX = textX + (cs - sl.byteStart) * charW;
                        const pillW = (ce - cs) * charW;
                        list.fillRoundedRect(pillX - 2f, rPy + 1.5f, pillW + 4f, lineHeight - 3f, 3.5f, pillColor);
                    }
                }
            }

            // Layer 7: Text runs (split by token AND sub-line span boundaries, always bold=false)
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
                        if (ce <= cs)
                            continue;

                        if (highlightMode == HighlightMode.syntax || !la.spans.length)
                        {
                            const fg = resolveRunColor(dark, pal, rowBg, tk.kind, la, SpanHighlightKind.none, highlightMode, layers);
                            list.textRun(textX + (cs - sl.byteStart) * charW, rPy + lineHeight * 0.72f,
                                fontSize, false, lineStr[cs .. ce], fg, fontFace);
                        }
                        else
                        {
                            // Walk sub-segments whenever span kind changes inside this token.
                            size_t segPos = cs;
                            while (segPos < ce)
                            {
                                const sk = dominantSpanAt(la, segPos);
                                size_t segEnd = segPos + 1;
                                while (segEnd < ce && dominantSpanAt(la, segEnd) == sk)
                                    segEnd++;
                                ColorRgba effBg = rowBg;
                                if (showUnderlights && sk == SpanHighlightKind.hot)
                                    effBg = blendTint(effBg, dark ? ColorRgba.rgba(239, 68, 68, 72) : ColorRgba.rgba(220, 38, 38, 52));
                                else if (showUnderlights && sk == SpanHighlightKind.boundary)
                                    effBg = blendTint(effBg, dark ? ColorRgba.rgba(245, 158, 11, 58) : ColorRgba.rgba(217, 119, 6, 48));
                                const fg = resolveRunColor(dark, pal, effBg, tk.kind, la, sk, highlightMode, layers);
                                list.textRun(textX + (segPos - sl.byteStart) * charW, rPy + lineHeight * 0.72f,
                                    fontSize, false, lineStr[segPos .. segEnd], fg, fontFace);
                                segPos = segEnd;
                            }
                        }
                    }
                }
                else
                {
                    const fg = resolveRunColor(dark, pal, rowBg, TokenKind.plain, la, SpanHighlightKind.none, highlightMode, layers);
                    list.textRun(textX, rPy + lineHeight * 0.72f, fontSize, false,
                        lineStr[sl.byteStart .. sl.byteEnd], fg, fontFace);
                }
            }

            // Layer 8: Caret beam
            if (vr.isCaretLine && caretLC.column >= sl.byteStart && caretLC.column <= sl.byteEnd)
            {
                if (!sl.isContinuation || caretLC.column > sl.byteStart || sl.byteStart == sl.byteEnd)
                {
                    const cx = textX + (caretLC.column - sl.byteStart) * charW;
                    list.fillRect(cx, rPy + 2f, 2f, lineHeight - 4f, pal.caret);
                }
            }
        }
    });
}

unittest
{
    const pal = syntaxPalette(true);
    const layers = OverlayLayers.init;
    LineAnalysis bp;
    bp.role = LineRole.boilerplate;
    LineAnalysis hot;
    hot.role = LineRole.hot;
    hot.heat = 0.85f;
    LineAnalysis core;
    core.role = LineRole.core;

    const cSyn = resolveRunColor(true, pal, pal.bg, TokenKind.keyword, bp, SpanHighlightKind.none, HighlightMode.syntax, layers);
    const cOvBp = resolveRunColor(true, pal, pal.bg, TokenKind.keyword, bp, SpanHighlightKind.none, HighlightMode.overlay, layers);
    const cSigBp = resolveRunColor(true, pal, pal.bg, TokenKind.keyword, bp, SpanHighlightKind.none, HighlightMode.significance, layers);
    const cSigHot = resolveRunColor(true, pal, pal.bg, TokenKind.plain, hot, SpanHighlightKind.hot, HighlightMode.significance, layers);
    const cCombCore = resolveRunColor(true, pal, pal.bg, TokenKind.plain, core, SpanHighlightKind.none, HighlightMode.combined, layers);

    // Every GDI text color must be opaque (a == 255).
    assert(cSyn.a == 255 && cOvBp.a == 255 && cSigBp.a == 255 && cSigHot.a == 255 && cCombCore.a == 255);
    // Syntax keeps keyword hue; Overlay fades boilerplate toward bg.
    assert(cSyn.r == pal.keyword.r && cSyn.g == pal.keyword.g && cSyn.b == pal.keyword.b);
    assert(cOvBp != cSyn);
    // Hot ink is strongly red-shifted compared to core neutral ink.
    assert(cSigHot.r > cSigHot.b && cSigHot.r > cSigHot.g);
    assert(cCombCore.r > cSigBp.r);
}
