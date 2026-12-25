/// Typst live split preview pane for Meditation (cached RGBA8 pages via `typst-d` -> `dew` `imageBlit`).
module meditation.typst_pane;

import dew;
import dui;
import dui.theme_paint : hintCustomPaint, hintSurface, SurfaceRole;
import std.algorithm : clamp, max, min;
import std.file : write;
import std.format : format;
import std.path : dirName;
import typst;

final class TypstPreviewState
{
    TypstSession session;
    CompileResult lastCompile;
    RgbaImage[] cachedPages;
    ulong lastCompiledVersion = 0;
    size_t currentPage = 0;
    float ppi = 110.0f;
    bool previewOnLeft = false;
    string statusNote = "Ready";

    this() @trusted
    {
        session = new TypstSession();
    }

    void compileIfDirty(string docText, string mainName, string rootDir, ulong docVersion, bool force = false) @trusted
    {
        if (!force && lastCompiledVersion == docVersion && cachedPages.length)
            return;
        if (rootDir.length)
            session.setRootDir(rootDir);
        auto normName = mainName.length ? mainName : "document.typ";
        session.setSource(normName, docText);
        lastCompile = session.compile(normName);
        lastCompiledVersion = docVersion;

        if (lastCompile.ok && lastCompile.pageCount > 0)
        {
            if (currentPage >= lastCompile.pageCount)
                currentPage = lastCompile.pageCount - 1;
            cachedPages.length = lastCompile.pageCount;
            foreach (i; 0 .. lastCompile.pageCount)
                cachedPages[i] = session.renderPageRgba(i, ppi);
            statusNote = format("%d page(s) · %d ms", lastCompile.pageCount, lastCompile.compileMs);
        }
        else if (lastCompile.diagnostics.length)
        {
            statusNote = lastCompile.diagnostics[0].message;
        }
    }

    bool exportPdf(string outPath, out string err) @trusted
    {
        auto bytes = session.exportPdf(err);
        if (bytes is null) return false;
        write(outPath, bytes);
        statusNote = "Exported PDF";
        return true;
    }
}

Widget TypstPreviewPaneWidget(
    TypstPreviewState st,
    bool dark,
    void delegate() @safe onRefresh,
    void delegate() @safe onFlipSide,
) @trusted
{
    auto header = hintSurface(
        HStack(
            Badge("Typst", BadgeVariant.accent),
            Label(st.statusNote.length > 36 ? st.statusNote[0 .. 35] ~ "…" : st.statusNote, LabelStyle.caption).flexGrow(1),
            StyledButton("◀", ButtonVariant.plain, () @trusted {
                if (st.currentPage > 0) { st.currentPage--; if (onRefresh !is null) onRefresh(); }
            }),
            Label(format("%d/%d", st.lastCompile.pageCount ? st.currentPage + 1 : 0, st.lastCompile.pageCount), LabelStyle.caption),
            StyledButton("▶", ButtonVariant.plain, () @trusted {
                if (st.currentPage + 1 < st.lastCompile.pageCount) { st.currentPage++; if (onRefresh !is null) onRefresh(); }
            }),
            StyledButton(st.previewOnLeft ? "L|R" : "R|L", ButtonVariant.plain, () @trusted {
                st.previewOnLeft = !st.previewOnLeft;
                if (onFlipSide !is null) onFlipSide();
            })
        ).spacing(6).paddingXY(10, 6).height(34f).width(Length.percent(100)).alignItems(AlignItems.Center),
        SurfaceRole.toolbar
    );

    auto canvas = hintCustomPaint(
        Container().flexGrow(1).clipContent(true),
        (ref DisplayList list, const ref ThemeTokens tokens, float x, float y, float bw, float bh) @trusted
        {
            if (bw <= 8f || bh <= 8f) return;
            list.clipPush(x, y, bw, bh);
            scope (exit) list.clipPop();
            list.fillRect(x, y, bw, bh, dark ? ColorRgba.rgb(18, 22, 31) : ColorRgba.rgb(226, 232, 240));
            if (st.currentPage < st.cachedPages.length && st.cachedPages[st.currentPage].width > 0)
            {
                auto img = &st.cachedPages[st.currentPage];
                const aspect = cast(float) img.height / cast(float) img.width;
                const pad = 18f;
                float sw = max(120f, min(bw - pad * 2f, (bh - pad * 2f) / max(0.3f, aspect)));
                float sh = sw * aspect;
                float px = x + (bw - sw) * 0.5f;
                float py = y + pad;
                list.fillRect(px + 2f, py + 3f, sw, sh, ColorRgba.rgba(0, 0, 0, dark ? 90 : 38));
                list.fillRect(px, py, sw, sh, ColorRgba.rgb(255, 255, 255));
                list.imageBlit(px, py, sw, sh, img.width, img.height, img.pixels, 1.0f, ImageFit.stretch);
                list.strokeRect(px, py, sw, sh, dark ? ColorRgba.rgb(44, 54, 72) : ColorRgba.rgb(180, 192, 208), 1f);
            }
            else
            {
                list.textRun(x + 20f, y + 32f, 13f, false, "Typst preview idle.", dark ? ColorRgba.rgb(148, 163, 184) : ColorRgba.rgb(71, 85, 105), "");
            }
        }
    );

    return VStack(header, Separator(), canvas)
        .width(Length.percent(46)).height(Length.percent(100)).clipContent(true).alignItems(AlignItems.Stretch);
}
