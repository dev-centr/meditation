/// Meditation application state, UI builder, Settings, Updates & Diagnostics, and What's new.
module meditation.app_state;

import app_essentials;
import dew;
import dew.inspect : auditLayout;
import dui;
import dui.icons_lucide;
import dui.whats_new : toWhatsNewReleases, WhatsNewActions, WhatsNewCards;
import dui.theme_paint : hintSurface, SurfaceRole;
import meditation.buffer;
import meditation.changelog_data;
import meditation.editor_view;
import meditation.history_drawer;
import meditation.lexer;
import meditation.settings;
import meditation.structure_analysis;
import meditation.typst_pane;
import meditation.wrap_cache;
import repodrive.vfs_client;
import repodrive.versioning;
import std.algorithm : clamp, max, min;
import std.conv : to;
import std.file : exists, thisExePath;
import std.format : format;
import std.path : buildPath, dirName;
import std.string : strip;

enum string embeddedInstallerKdl = import("installer.kdl");

/// Meditation full-color brand mark (deep charcoal-indigo tile, ice-cyan brackets, sage-mint beam).
static immutable IconGlyph appIconMeditation = IconGlyph("meditation-app", 128f, [
    IconLayer(IconColorSlot.custom, true, 0f, true, ColorRgba(0x13, 0x17, 0x22, 255), [
        IconPrim.rect(0f, 0f, 128f, 128f, 28f),
    ]),
    IconLayer(IconColorSlot.custom, false, 2f, true, ColorRgba(0x26, 0x2D, 0x40, 255), [
        IconPrim.rect(1f, 1f, 126f, 126f, 27f),
    ]),
    IconLayer(IconColorSlot.custom, false, 10f, true, ColorRgba(0x38, 0xBD, 0xF8, 255), [
        IconPrim.moveTo(46f, 34f),
        IconPrim.lineTo(24f, 64f),
        IconPrim.lineTo(46f, 94f),
        IconPrim.moveTo(82f, 34f),
        IconPrim.lineTo(104f, 64f),
        IconPrim.lineTo(82f, 94f),
    ]),
    IconLayer(IconColorSlot.custom, true, 0f, true, ColorRgba(0x34, 0xD3, 0x99, 255), [
        IconPrim.rect(58f, 28f, 12f, 72f, 6f),
    ]),
]);

/// UniConfig full-color app mark (never reuse Vibrato or Meditation icon).
static immutable IconGlyph appIconUniConfig = IconGlyph("uniconfig-app", 128f, [
    IconLayer(IconColorSlot.custom, true, 0f, true, ColorRgba(0x18, 0x1A, 0x1F, 255), [
        IconPrim.rect(0f, 0f, 128f, 128f, 28f),
    ]),
    IconLayer(IconColorSlot.custom, false, 2f, true, ColorRgba(0x2A, 0x2F, 0x3A, 255), [
        IconPrim.rect(1f, 1f, 126f, 126f, 27f),
    ]),
    IconLayer(IconColorSlot.custom, true, 0f, true, ColorRgba(0xF4, 0xF4, 0xF5, 255), [
        IconPrim.rect(22f, 24f, 84f, 22f, 6f),
    ]),
    IconLayer(IconColorSlot.custom, true, 0f, true, ColorRgba(0x14, 0xB8, 0xA6, 255), [
        IconPrim.rect(22f, 53f, 84f, 22f, 6f),
        IconPrim.rect(68f, 44f, 18f, 12f, 3f),
        IconPrim.rect(42f, 72f, 18f, 12f, 3f),
    ]),
    IconLayer(IconColorSlot.custom, true, 0f, true, ColorRgba(0xE4, 0xE4, 0xE7, 255), [
        IconPrim.rect(22f, 82f, 84f, 22f, 6f),
    ]),
]);

enum ActiveView : ubyte
{
    editor,
    settings,
    whatsNew,
}

final class MeditationState
{
    DuiApp app;
    MeditationSettings settings;
    AppEssentials essentials;

    CoWBuffer buffer;
    ViewportLexerCache lexer;
    SoftWrapCache wrapCache;
    StructureAnalysisCache analysis;
    HighlightMode highlightMode = HighlightMode.syntax;
    OverlayLayers overlayLayers;
    Language lang = Language.plain;
    EditorMode mode = EditorMode.raw;
    ActiveView activeView = ActiveView.editor;
    size_t settingsTab = 0; // 0=Editor, 1=Updates & Diagnostics, 2=What's new

    bool outlineOpen;
    bool typstPreviewOpen;
    bool historyOpen;
    TypstPreviewState typstPreview;
    IVersionProvider versionProvider;
    VfsDaemonClient vfsDaemon;
    RevisionEntry[] revisions;
    string selectedRevId;
    string historyNote;
    bool tier1Loaded;
    OutlineSymbol[] cachedOutline;
    ulong outlineVersion;

    bool findOpen;
    State!string findQuery;
    size_t scrollLine;
    size_t caretOffset;
    size_t anchorOffset;
    string statusMessage;
    bool isWarmDaemon;
    bool isDark = true;
    bool pendingWhatsNew;

    void delegate(string url) @trusted onOpenUrl;
    void delegate() @trusted onShowWhatsNew;
    void delegate(bool dark) @trusted onThemeChanged;
    void delegate() @trusted onRequestOpenFile;
    void delegate() @trusted onRequestHideToTray;
    void delegate() @trusted onRequestQuit;
    void delegate() @trusted onMinimize;
    void delegate() @trusted onMaximizeRestore;
    bool delegate() @trusted isMaximized;
    WindowChromeMode chromeMode = WindowChromeMode.native_;

    this(bool daemonMode = false) @trusted
    {
        isWarmDaemon = daemonMode;
        bool isUpgrade;
        settings = loadMeditationSettings(isUpgrade);
        isDark = settings.darkMode;

        buffer = new CoWBuffer("", false);
        lexer = new ViewportLexerCache(Language.plain);
        wrapCache = new SoftWrapCache();
        wrapCache.enabled = settings.wordWrapDefault;
        analysis = new StructureAnalysisCache();
        highlightMode = parseHighlightMode(settings.highlightMode);
        overlayLayers = OverlayLayers(
            settings.overlayFadeBoilerplate,
            settings.overlayCoreBoxes,
            settings.overlayUnderlights,
            settings.overlayBoilerplateFade,
        );
        typstPreview = new TypstPreviewState();

        app.bind(findQuery);
        initEssentials();

        pendingWhatsNew = isUpgrade;
    }

    private void initEssentials() @trusted
    {
        string exePath;
        try exePath = thisExePath(); catch (Exception) {}
        const dir = meditationDataDir();
        BuildInfo bi;
        bi.appId = "meditation";
        bi.appName = "Meditation";
        bi.appVersion = meditationVersion;
        bi.toolkit = "D + dui / dew / tgc + text-engine-d";
        bi.repoSlug = "dev-centr/meditation";
        bi.wingetId = "DevCentr.Meditation";
        bi.issuesUrl = "https://github.com/dev-centr/meditation/issues";
        bi.homepageUrl = "https://devcentr.org";
        bi.logsDir = buildPath(dir, "logs");
        bi.configDir = dir;
        bi.dataDir = dir;
        bi.executablePath = exePath;
        bi.quietInstallerArgs = ["/S"];
        bi.relaunchAfterInstall = true;
        auto decl = loadBundledUpdateConfig(exePath, embeddedInstallerKdl);
        applyDeclarativeUpdateConfig(bi, decl);
        essentials = new AppEssentials(bi, false);
        essentials.setAutoCheck(settings.autoCheckUpdates);
        essentials.daemonStatusProvider = () @trusted => isWarmDaemon ? "warm resident active" : "standalone";
        essentials.onStateChanged = () @trusted { app.requestRebuild(); };
    }

    void openDocument(string path, bool preview = false, size_t line = 0) @trusted
    {
        if (buffer !is null)
            buffer.closeMapping();
        buffer = CoWBuffer.openFile(path, preview);
        const firstLine = buffer.lineCount() ? buffer.lineText(0) : "";
        lang = detectLanguage(path, firstLine);
        lexer.reset(lang, buffer.contentVersion());
        scrollLine = line > 0 ? min(line - 1, buffer.lineCount() - 1) : 0;
        caretOffset = buffer.offsetAt(scrollLine, 0);
        anchorOffset = caretOffset;
        tier1Loaded = false;
        cachedOutline = null;
        if (analysis !is null) analysis.clear();
        if (lang == Language.typst)
        {
            typstPreviewOpen = true;
            typstPreview.compileIfDirty(buffer.fullText(), buffer.displayName(),
                path.length ? dirName(path) : "", buffer.contentVersion(), true);
        }
        activeView = ActiveView.editor;
        statusMessage = preview ? "Preview mode (read-only) — press i or Enter to edit" : ("Opened " ~ buffer.displayName());
        app.requestRebuild();
    }

    void openText(string text, string fakeName = "Untitled.d", bool preview = false) @trusted
    {
        if (buffer !is null)
            buffer.closeMapping();
        buffer = new CoWBuffer(text, preview);
        buffer.filePath = fakeName;
        lang = detectLanguage(fakeName, buffer.lineCount() ? buffer.lineText(0) : "");
        lexer.reset(lang, buffer.contentVersion());
        scrollLine = 0;
        caretOffset = 0;
        anchorOffset = 0;
        tier1Loaded = false;
        cachedOutline = null;
        if (analysis !is null) analysis.clear();
        if (lang == Language.typst)
        {
            typstPreviewOpen = true;
            typstPreview.compileIfDirty(buffer.fullText(), buffer.displayName(), "", buffer.contentVersion(), true);
        }
        activeView = ActiveView.editor;
        app.requestRebuild();
    }

    void toggleSoftWrap() @trusted
    {
        wrapCache.enabled = !wrapCache.enabled;
        statusMessage = wrapCache.enabled ? "Word wrap ON" : "Word wrap OFF";
        app.requestRebuild();
    }

    void setHighlightMode(HighlightMode next) @trusted
    {
        highlightMode = next;
        settings.highlightMode = highlightModeKey(next);
        saveMeditationSettings(settings);
        if (highlightMode != HighlightMode.syntax && analysis !is null)
            analysis.ensureAnalyzed(buffer, lang, scrollLine);
        statusMessage = "Highlight: " ~ highlightModeLabel(next);
        app.requestRebuild();
    }

    void cycleHighlightMode() @trusted
    {
        setHighlightMode(nextHighlightMode(highlightMode));
    }

    private void syncOverlaySettings() @trusted
    {
        settings.overlayFadeBoilerplate = overlayLayers.fadeBoilerplate;
        settings.overlayCoreBoxes = overlayLayers.coreBoxes;
        settings.overlayUnderlights = overlayLayers.underlights;
        settings.overlayBoilerplateFade = clamp(overlayLayers.boilerplateFade, 0.20f, 0.85f);
        overlayLayers.boilerplateFade = settings.overlayBoilerplateFade;
        saveMeditationSettings(settings);
    }

    void setZoom(float z) @trusted
    {
        settings.userZoom = clamp(z, 0.7f, 2.5f);
        app.dew.setUserZoom(settings.userZoom);
        saveMeditationSettings(settings);
        statusMessage = format("Zoom %.0f%%", settings.userZoom * 100f);
        app.requestRebuild();
    }

    void toggleTheme() @trusted
    {
        isDark = !isDark;
        settings.darkMode = isDark;
        saveMeditationSettings(settings);
        app.theme.reset(isDark ? ThemeMode.dark : ThemeMode.light);
        if (onThemeChanged !is null)
            onThemeChanged(isDark);
        app.requestRebuild();
    }

    void switchMode(EditorMode next) @trusted
    {
        mode = next;
        if (next != EditorMode.raw)
            ensureTier1Loaded();
        app.requestRebuild();
    }

    void ensureTier1Loaded() @trusted
    {
        if (tier1Loaded && outlineVersion == buffer.contentVersion())
            return;
        cachedOutline = extractOutline(buffer, lang);
        outlineVersion = buffer.contentVersion();
        tier1Loaded = true;
    }

    void saveCurrent() @trusted
    {
        if (!buffer.filePath.length)
        {
            statusMessage = "No file path yet — open an existing file to save.";
            app.requestRebuild();
            return;
        }
        string err;
        if (buffer.save(null, err))
            statusMessage = "Saved " ~ buffer.displayName();
        else
            statusMessage = "Save failed: " ~ err;
        app.requestRebuild();
    }

    void scrollBy(int deltaLines) @trusted
    {
        const total = max(cast(size_t) 1, buffer.lineCount());
        const next = cast(long) scrollLine + deltaLines;
        scrollLine = cast(size_t) clamp(next, 0L, cast(long) (total - 1));
        app.requestRebuild();
    }

    bool handleKey(KeyEvent ev) @trusted
    {
        if (ev.phase != KeyPhase.Down)
            return false;

        // Global shortcuts
        if (ev.ctrl && (ev.key == "=" || ev.key == "+"))
        {
            setZoom(settings.userZoom + 0.1f);
            return true;
        }
        if (ev.ctrl && ev.key == "-")
        {
            setZoom(settings.userZoom - 0.1f);
            return true;
        }
        if (ev.ctrl && ev.key == "0")
        {
            setZoom(1.0f);
            return true;
        }
        if ((ev.alt && (ev.key == "z" || ev.key == "Z")) || ev.key == "F10")
        {
            toggleSoftWrap();
            return true;
        }
        if (ev.ctrl && ev.shift && (ev.key == "h" || ev.key == "H"))
        {
            cycleHighlightMode();
            return true;
        }
        if (ev.ctrl && ev.key == ",")
        {
            activeView = ActiveView.settings;
            app.requestRebuild();
            return true;
        }
        if (ev.ctrl && (ev.key == "s" || ev.key == "S"))
        {
            saveCurrent();
            return true;
        }
        if (ev.ctrl && (ev.key == "o" || ev.key == "O"))
        {
            if (onRequestOpenFile !is null)
                onRequestOpenFile();
            return true;
        }
        if (ev.ctrl && (ev.key == "f" || ev.key == "F"))
        {
            findOpen = !findOpen;
            app.requestRebuild();
            return true;
        }
        if (ev.key == "Escape")
        {
            if (findOpen)
            {
                findOpen = false;
                app.requestRebuild();
                return true;
            }
            if (activeView != ActiveView.editor)
            {
                activeView = ActiveView.editor;
                app.requestRebuild();
                return true;
            }
            return false;
        }

        if (activeView != ActiveView.editor)
            return false;

        // One-key promotion from read-only preview mode.
        if (buffer.readOnlyPreview && (ev.key == "i" || ev.key == "I" || ev.key == "Enter"))
        {
            buffer.promoteToWritable();
            statusMessage = "Editing enabled";
            app.requestRebuild();
            return true;
        }

        if (ev.ctrl && (ev.key == "z" || ev.key == "Z"))
        {
            if (buffer.undo())
            {
                caretOffset = min(caretOffset, buffer.byteLength());
                anchorOffset = caretOffset;
                statusMessage = "Undo";
                app.requestRebuild();
            }
            return true;
        }
        if (ev.ctrl && (ev.key == "y" || ev.key == "Y"))
        {
            if (buffer.redo())
            {
                caretOffset = min(caretOffset, buffer.byteLength());
                anchorOffset = caretOffset;
                statusMessage = "Redo";
                app.requestRebuild();
            }
            return true;
        }
        if (ev.ctrl && (ev.key == "a" || ev.key == "A"))
        {
            anchorOffset = 0;
            caretOffset = buffer.byteLength();
            app.requestRebuild();
            return true;
        }

        const lc = buffer.lineColAt(caretOffset);
        switch (ev.key)
        {
        case "ArrowLeft":
            if (caretOffset > 0) caretOffset--;
            if (!ev.shift) anchorOffset = caretOffset;
            app.requestRebuild();
            return true;
        case "ArrowRight":
            if (caretOffset < buffer.byteLength()) caretOffset++;
            if (!ev.shift) anchorOffset = caretOffset;
            app.requestRebuild();
            return true;
        case "ArrowUp":
            if (lc.line > 0)
            {
                caretOffset = buffer.offsetAt(lc.line - 1, lc.column);
                if (lc.line - 1 < scrollLine) scrollLine = lc.line - 1;
            }
            if (!ev.shift) anchorOffset = caretOffset;
            app.requestRebuild();
            return true;
        case "ArrowDown":
            if (lc.line + 1 < buffer.lineCount())
                caretOffset = buffer.offsetAt(lc.line + 1, lc.column);
            if (!ev.shift) anchorOffset = caretOffset;
            app.requestRebuild();
            return true;
        case "Home":
            caretOffset = buffer.offsetAt(lc.line, 0);
            if (!ev.shift) anchorOffset = caretOffset;
            app.requestRebuild();
            return true;
        case "End":
            caretOffset = buffer.offsetAt(lc.line, buffer.lineText(lc.line).length);
            if (!ev.shift) anchorOffset = caretOffset;
            app.requestRebuild();
            return true;
        case "PageUp":
            scrollBy(-25);
            return true;
        case "PageDown":
            scrollBy(25);
            return true;
        case "Backspace":
            if (deleteSelectionIfAny())
                return true;
            if (caretOffset > 0 && buffer.remove(caretOffset - 1, 1))
            {
                caretOffset--;
                anchorOffset = caretOffset;
                app.requestRebuild();
            }
            return true;
        case "Delete":
            if (deleteSelectionIfAny())
                return true;
            if (caretOffset < buffer.byteLength() && buffer.remove(caretOffset, 1))
                app.requestRebuild();
            return true;
        case "Enter":
            deleteSelectionIfAny();
            if (buffer.insert(caretOffset, "\n"))
            {
                caretOffset++;
                anchorOffset = caretOffset;
                app.requestRebuild();
            }
            return true;
        case "Tab":
            {
                deleteSelectionIfAny();
                string spaces = "";
                foreach (_; 0 .. settings.tabWidth) spaces ~= " ";
                if (buffer.insert(caretOffset, spaces))
                {
                    caretOffset += spaces.length;
                    anchorOffset = caretOffset;
                    app.requestRebuild();
                }
                return true;
            }
        default:
            break;
        }
        return false;
    }

    bool handleTextInput(string text) @trusted
    {
        if (activeView != ActiveView.editor || findOpen || !text.length)
            return false;
        if (buffer.readOnlyPreview)
            return false;
        deleteSelectionIfAny();
        if (buffer.insert(caretOffset, text))
        {
            caretOffset += text.length;
            anchorOffset = caretOffset;
            app.requestRebuild();
            return true;
        }
        return false;
    }

    private bool deleteSelectionIfAny() @trusted
    {
        const s = min(caretOffset, anchorOffset);
        const e = max(caretOffset, anchorOffset);
        if (e <= s)
            return false;
        if (buffer.remove(s, e - s))
        {
            caretOffset = s;
            anchorOffset = s;
            app.requestRebuild();
            return true;
        }
        return false;
    }

    Widget buildRoot(ref UiBuilder ui) @trusted
    {
        auto titleBar = buildTitleBar();
        Widget body;
        final switch (activeView)
        {
        case ActiveView.editor:
            body = buildEditorWorkspace();
            break;
        case ActiveView.settings:
            body = buildSettingsView();
            break;
        case ActiveView.whatsNew:
            body = buildWhatsNewView();
            break;
        }
        return VStack(titleBar, Separator(), body, Separator(), buildStatusBar())
            .width(Length.percent(100)).height(Length.percent(100)).alignItems(AlignItems.Stretch);
    }

    private Widget buildTitleBar() @trusted
    {
        const dirtyDot = buffer.dirty ? " ●" : "";
        Widget[] leftKids = [
            VectorIcon(&appIconMeditation, 20),
            Label(buffer.displayName() ~ dirtyDot, LabelStyle.title3),
            Badge(languageLabel(lang), BadgeVariant.outline),
        ];
        if (buffer.readOnlyPreview)
            leftKids ~= Badge("Preview", BadgeVariant.accent);

        Widget[] modeKids;
        foreach (m; [EditorMode.raw, EditorMode.enhanced, EditorMode.form, EditorMode.dsl])
        {
            const mm = m;
            modeKids ~= StyledButton(modeLabel(m), mode == m ? ButtonVariant.accent : ButtonVariant.plain,
                () @trusted {
                    activeView = ActiveView.editor;
                    switchMode(mm);
                });
        }

        Widget[] rightKids = [
            HStack(modeKids).spacing(2).alignItems(AlignItems.Center),
            Separator(true).height(18),
            StyledButton(highlightModeLabel(highlightMode),
                highlightMode != HighlightMode.syntax ? ButtonVariant.accent : ButtonVariant.bordered,
                () @trusted { cycleHighlightMode(); }),
            Separator(true).height(18),
            StyledButton("Preview", typstPreviewOpen ? ButtonVariant.accent : ButtonVariant.plain, () @trusted {
                typstPreviewOpen = !typstPreviewOpen;
                if (typstPreviewOpen && lang == Language.typst)
                    typstPreview.compileIfDirty(buffer.fullText(), buffer.displayName(), "", buffer.contentVersion(), true);
                app.requestRebuild();
            }),
            StyledButton("History", historyOpen ? ButtonVariant.accent : ButtonVariant.plain, () @trusted {
                historyOpen = !historyOpen;
                if (historyOpen && versionProvider is null && buffer.filePath.length)
                {
                    auto d = dirName(buffer.filePath);
                    versionProvider = autoDetectVersionProvider(d);
                    if (versionProvider.providerKind() == "git")
                    {
                        vfsDaemon = new VfsDaemonClient(versionProvider.rootPath());
                        vfsDaemon.ensureRunning(true);
                    }
                    revisions = versionProvider.listRevisions(60);
                    if (revisions.length) selectedRevId = revisions[0].id;
                }
                app.requestRebuild();
            }),
            VectorIconButton(lucideListTodo(), () @trusted {
                outlineOpen = !outlineOpen;
                if (outlineOpen) ensureTier1Loaded();
                app.requestRebuild();
            }, outlineOpen ? ButtonVariant.bordered : ButtonVariant.plain, false, 28, 15),
            ThemeToggleButton(isDark, () @trusted { toggleTheme(); }),
            VectorIconButton(lucideSettings(), () @trusted {
                activeView = activeView == ActiveView.settings ? ActiveView.editor : ActiveView.settings;
                app.requestRebuild();
            }, activeView == ActiveView.settings ? ButtonVariant.bordered : ButtonVariant.plain, false, 28, 16),
        ];

        WindowControlActions winActs;
        if (onMinimize !is null || onMaximizeRestore !is null || onRequestQuit !is null)
        {
            winActs = WindowControlActions(
                onMinimize,
                onMaximizeRestore,
                onRequestHideToTray !is null && settings.keepWarmInBackground ? onRequestHideToTray : onRequestQuit,
                isMaximized !is null ? isMaximized() : false
            );
        }
        return WindowTitleBar(chromeMode, leftKids, rightKids, winActs, 42f);
    }

    private Widget buildEditorWorkspace() @trusted
    {
        Widget[] topBanners;
        if (buffer.readOnlyPreview)
        {
            topBanners ~= hintSurface(
                HStack(
                    VectorIcon(lucideInfo(), 15),
                    Label("Preview mode (read-only) — press i or Enter to promote to editing.", LabelStyle.secondary).flexGrow(1),
                    StyledButton("Edit", ButtonVariant.accent, () @trusted {
                        buffer.promoteToWritable();
                        statusMessage = "Editing enabled";
                        app.requestRebuild();
                    })
                ).spacing(8).paddingXY(12, 6).alignItems(AlignItems.Center).width(Length.percent(100)),
                SurfaceRole.alertInfo, true
            );
        }
        if (findOpen)
        {
            topBanners ~= hintSurface(
                HStack(
                    SearchField(findQuery, "Find in file…").width(260),
                    StyledButton("Next", ButtonVariant.bordered, () @trusted {
                        const hit = buffer.findNext(findQuery.value, caretOffset + 1);
                        if (hit != size_t.max)
                        {
                            caretOffset = hit;
                            anchorOffset = hit + findQuery.value.length;
                            scrollLine = buffer.lineColAt(hit).line;
                            statusMessage = "Match at line " ~ to!string(scrollLine + 1);
                        }
                        else
                            statusMessage = "No match";
                        app.requestRebuild();
                    }),
                    Spacer(),
                    StyledButton("Close", ButtonVariant.plain, () @trusted { findOpen = false; app.requestRebuild(); })
                ).spacing(8).paddingXY(12, 6).alignItems(AlignItems.Center).width(Length.percent(100)),
                SurfaceRole.toolbar
            );
        }

        if (mode == EditorMode.form || mode == EditorMode.dsl)
        {
            const bannerMsg = mode == EditorMode.form
                ? "Form mode: structural view active (Tier 1). Showing extracted document nodes — raw text stays untouched."
                : "DSL mode: no custom MPS-style projection pack registered for " ~ languageLabel(lang) ~ " yet. Falling back to structural outline.";
            topBanners ~= hintSurface(
                HStack(
                    VectorIcon(lucideSparkles(), 15),
                    Label(bannerMsg, LabelStyle.secondary).flexGrow(1),
                    StyledButton("Back to Raw", ButtonVariant.bordered, () @trusted { switchMode(EditorMode.raw); })
                ).spacing(8).paddingXY(12, 8).alignItems(AlignItems.Center).width(Length.percent(100)),
                SurfaceRole.alertInfo, true
            );
        }

        const fontSize = 13.5f * settings.userZoom;
        const lineH = fontSize * 1.52f;
        Widget mainPane;
        if (mode == EditorMode.form || mode == EditorMode.dsl)
        {
            ensureTier1Loaded();
            Widget[] rows;
            if (!cachedOutline.length)
                rows ~= Card(Label("No structural symbols detected", LabelStyle.headline),
                    Label("Switch to Raw mode to view and edit the full text buffer.", LabelStyle.secondary));
            foreach (ref sym; cachedOutline)
            {
                const ln = sym.line;
                Widget[] rowKids = [Badge(sym.kind, BadgeVariant.outline)];
                if (highlightMode != HighlightMode.syntax && analysis !is null)
                {
                    analysis.ensureAnalyzed(buffer, lang, ln);
                    const li = analysis.lineInfo(ln);
                    if (li.role == LineRole.hot || li.role == LineRole.boundary || li.role == LineRole.core || li.role == LineRole.boilerplate)
                        rowKids ~= Badge(lineRoleLabel(li.role), li.role == LineRole.hot ? BadgeVariant.accent : BadgeVariant.outline);
                }
                rowKids ~= Label(sym.label, LabelStyle.body).flexGrow(1);
                rowKids ~= StyledButton("L" ~ to!string(ln + 1), ButtonVariant.plain, () @trusted {
                    scrollLine = ln;
                    caretOffset = buffer.offsetAt(ln, 0);
                    anchorOffset = caretOffset;
                    switchMode(EditorMode.raw);
                });
                rows ~= Card(
                    HStack(rowKids).spacing(8).alignItems(AlignItems.Center).width(Length.percent(100))
                );
            }
            mainPane = ScrollView(VStack(rows).spacing(8).padding(16).width(Length.percent(100)).alignItems(AlignItems.Stretch))
                .flexGrow(1).alignItems(AlignItems.Start);
        }
        else
        {
            mainPane = CodeViewportWidget(
                buffer, lexer, wrapCache, isDark, settings.fontFace, fontSize, lineH,
                scrollLine, caretOffset, anchorOffset, findOpen ? findQuery.value : "",
                null, analysis, highlightMode, overlayLayers
            );
        }

        Widget contentRow = mainPane;
        if (typstPreviewOpen && lang == Language.typst)
        {
            typstPreview.compileIfDirty(buffer.fullText(), buffer.displayName(), "", buffer.contentVersion(), false);
            auto tp = TypstPreviewPaneWidget(typstPreview, isDark,
                () @trusted { app.requestRebuild(); },
                () @trusted { app.requestRebuild(); });
            contentRow = typstPreview.previewOnLeft
                ? HStack(tp, Separator(true), mainPane).flexGrow(1).clipContent(true).alignItems(AlignItems.Stretch)
                : HStack(mainPane, Separator(true), tp).flexGrow(1).clipContent(true).alignItems(AlignItems.Stretch);
        }
        if (historyOpen)
        {
            auto hd = HistoryDrawerWidget(
                versionProvider, revisions, selectedRevId, historyNote,
                (string rv) @safe { selectedRevId = rv; historyNote = "Selected " ~ (rv.length > 7 ? rv[0 .. 7] : rv); app.requestRebuild(); },
                () @trusted {
                    if (versionProvider is null) { historyNote = "Open a file first."; app.requestRebuild(); return; }
                    string nid, err;
                    if (versionProvider.createCheckpoint("Meditation checkpoint", nid, err))
                    {
                        revisions = versionProvider.listRevisions(60);
                        historyNote = "Checkpoint saved";
                    }
                    else historyNote = err;
                    app.requestRebuild();
                },
                () @trusted {
                    if (versionProvider is null || !selectedRevId.length || !buffer.filePath.length) return;
                    string bkp, err;
                    if (versionProvider.restorePath(selectedRevId, buffer.displayName(), bkp, err))
                    {
                        openDocument(buffer.filePath);
                        historyNote = "Restored with backup";
                    }
                    else historyNote = err;
                    app.requestRebuild();
                },
                () @trusted {
                    if (versionProvider !is null) versionProvider.openInExternalClient(versionProvider.rootPath());
                }
            );
            contentRow = HStack(contentRow, Separator(true), hd)
                .flexGrow(1).width(Length.percent(100)).clipContent(true).alignItems(AlignItems.Stretch);
        }
        if (outlineOpen)
        {
            ensureTier1Loaded();
            Widget[] symRows = [Label("Outline (Tier 1)", LabelStyle.headline)];
            if (!cachedOutline.length)
                symRows ~= Label("No symbols found", LabelStyle.tertiary);
            foreach (ref sym; cachedOutline)
            {
                const ln = sym.line;
                const shortLbl = sym.label.length > 18 ? sym.label[0 .. 17] ~ "…" : sym.label;
                Widget[] rowKids = [Badge(sym.kind, BadgeVariant.outline)];
                if (highlightMode != HighlightMode.syntax && analysis !is null)
                {
                    analysis.ensureAnalyzed(buffer, lang, ln);
                    const li = analysis.lineInfo(ln);
                    if (li.role == LineRole.hot || li.role == LineRole.boundary)
                        rowKids ~= Badge(li.role == LineRole.hot ? "Hot" : "IO", li.role == LineRole.hot ? BadgeVariant.accent : BadgeVariant.outline);
                }
                rowKids ~= Label(shortLbl, LabelStyle.caption).flexGrow(1);
                symRows ~= hintSurface(
                    HStack(rowKids).spacing(6).paddingXY(6, 4).alignItems(AlignItems.Center)
                        .width(Length.percent(100)).clipContent(true).focusable()
                        .onClick(() @trusted {
                            scrollLine = ln;
                            caretOffset = buffer.offsetAt(ln, 0);
                            anchorOffset = caretOffset;
                            app.requestRebuild();
                        }),
                    SurfaceRole.listRow, false, 4
                );
            }
            auto outlinePane = hintSurface(
                VStack(
                    ScrollView(VStack(symRows).spacing(4).padding(10).width(Length.percent(100)).alignItems(AlignItems.Stretch))
                        .width(Length.percent(100)).flexGrow(1).alignItems(AlignItems.Start)
                ).width(240).height(Length.percent(100)).clipContent(true).alignItems(AlignItems.Stretch),
                SurfaceRole.sidebar
            );
            contentRow = HStack(mainPane, Separator(true), outlinePane)
                .flexGrow(1).width(Length.percent(100)).clipContent(true).alignItems(AlignItems.Stretch);
        }

        Widget[] stack = topBanners ~ [contentRow];
        return VStack(stack).spacing(0).flexGrow(1).width(Length.percent(100)).alignItems(AlignItems.Stretch);
    }

    private Widget buildStatusBar() @trusted
    {
        const lc = buffer.lineColAt(caretOffset);
        const tierText = tier1Loaded ? "Tier 1 active" : "Tier 1 idle";
        string sigReadout = "";
        if (highlightMode != HighlightMode.syntax && analysis !is null)
        {
            analysis.ensureAnalyzed(buffer, lang, lc.line);
            const li = analysis.lineInfo(lc.line);
            sigReadout = li.reason.length
                ? (lineRoleLabel(li.role) ~ " · " ~ li.reason)
                : lineRoleLabel(li.role);
        }
        return hintSurface(
            HStack(
                Label(format("Ln %d, Col %d", lc.line + 1, lc.column + 1), LabelStyle.tertiary),
                Label("·  " ~ buffer.encodingLabel ~ " · " ~ (buffer.eol == LineEnding.crlf ? "CRLF" : "LF"), LabelStyle.tertiary),
                sigReadout.length ? Label("·  " ~ sigReadout, LabelStyle.tertiary) : Spacer().width(1),
                statusMessage.length ? Label("·  " ~ statusMessage, LabelStyle.tertiary) : Spacer().width(1),
                Spacer(),
                Label(tierText, LabelStyle.tertiary),
                StyledButton(wrapCache.enabled ? "Wrap: ON" : "Wrap: OFF", ButtonVariant.plain,
                    () @trusted { toggleSoftWrap(); }),
                StyledButton(format("%.0f%%", settings.userZoom * 100f), ButtonVariant.plain,
                    () @trusted { setZoom(1.0f); }),
                Label("v" ~ meditationVersion, LabelStyle.tertiary)
            ).spacing(8).paddingXY(12, 2).height(36f).clipContent(true).alignItems(AlignItems.Center).width(Length.percent(100)),
            SurfaceRole.toolbar
        );
    }

    private Widget buildSettingsView() @trusted
    {
        Widget[] tabs;
        foreach (i, lbl; ["Editor", "Updates & Diagnostics", "What's new"])
        {
            const idx = i;
            tabs ~= StyledButton(lbl, settingsTab == idx ? ButtonVariant.accent : ButtonVariant.bordered,
                () @trusted {
                    settingsTab = idx;
                    if (idx == 2) activeView = ActiveView.whatsNew;
                    app.requestRebuild();
                });
        }

        Widget body;
        if (settingsTab == 0)
        {
            body = VStack(
                Card(
                    Label("Editor & Startup", LabelStyle.title3),
                    CheckBox("Soft-wrap lines by default (Alt+Z / F10)", settings.wordWrapDefault).onClick(() @trusted {
                        settings.wordWrapDefault = !settings.wordWrapDefault;
                        wrapCache.enabled = settings.wordWrapDefault;
                        saveMeditationSettings(settings);
                        app.requestRebuild();
                    }),
                    CheckBox("Keep warm resident in background on close (--daemon)", settings.keepWarmInBackground).onClick(() @trusted {
                        settings.keepWarmInBackground = !settings.keepWarmInBackground;
                        saveMeditationSettings(settings);
                        app.requestRebuild();
                    }),
                    CheckBox("Show What's new after an update", settings.showWhatsNewAfterUpdate).onClick(() @trusted {
                        settings.showWhatsNewAfterUpdate = !settings.showWhatsNewAfterUpdate;
                        saveMeditationSettings(settings);
                        app.requestRebuild();
                    }),
                    HStack(
                        Label(format("UI + Editor Zoom: %.0f%%", settings.userZoom * 100f), LabelStyle.body),
                        StyledButton("−", ButtonVariant.bordered, () @trusted { setZoom(settings.userZoom - 0.1f); }),
                        StyledButton("100%", ButtonVariant.bordered, () @trusted { setZoom(1.0f); }),
                        StyledButton("+", ButtonVariant.bordered, () @trusted { setZoom(settings.userZoom + 0.1f); })
                    ).spacing(8).alignItems(AlignItems.Center)
                ),
                Card(
                    Label("Structure & Significance Highlighting", LabelStyle.title3),
                    Label("Fade boilerplate noise, frame core logic in med-high grey boxes, and underlight hot loops & I/O boundaries (Ctrl+Shift+H).", LabelStyle.secondary),
                    HStack(
                        StyledButton("Syntax", highlightMode == HighlightMode.syntax ? ButtonVariant.accent : ButtonVariant.bordered, () @trusted { setHighlightMode(HighlightMode.syntax); }),
                        StyledButton("Overlay", highlightMode == HighlightMode.overlay ? ButtonVariant.accent : ButtonVariant.bordered, () @trusted { setHighlightMode(HighlightMode.overlay); }),
                        StyledButton("Significance", highlightMode == HighlightMode.significance ? ButtonVariant.accent : ButtonVariant.bordered, () @trusted { setHighlightMode(HighlightMode.significance); }),
                        StyledButton("Combined", highlightMode == HighlightMode.combined ? ButtonVariant.accent : ButtonVariant.bordered, () @trusted { setHighlightMode(HighlightMode.combined); })
                    ).spacing(8).alignItems(AlignItems.Center),
                    CheckBox("Fade boilerplate & line ceremony", overlayLayers.fadeBoilerplate).onClick(() @trusted {
                        overlayLayers.fadeBoilerplate = !overlayLayers.fadeBoilerplate;
                        syncOverlaySettings();
                        app.requestRebuild();
                    }),
                    CheckBox("Med-high grey boxes around core code", overlayLayers.coreBoxes).onClick(() @trusted {
                        overlayLayers.coreBoxes = !overlayLayers.coreBoxes;
                        syncOverlaySettings();
                        app.requestRebuild();
                    }),
                    CheckBox("Sub-line color underlighting (hot loops & boundaries)", overlayLayers.underlights).onClick(() @trusted {
                        overlayLayers.underlights = !overlayLayers.underlights;
                        syncOverlaySettings();
                        app.requestRebuild();
                    }),
                    HStack(
                        Label(format("Boilerplate Fade: %.0f%%", overlayLayers.boilerplateFade * 100f), LabelStyle.body),
                        StyledButton("−", ButtonVariant.bordered, () @trusted {
                            overlayLayers.boilerplateFade = clamp(overlayLayers.boilerplateFade - 0.08f, 0.20f, 0.85f);
                            syncOverlaySettings();
                            app.requestRebuild();
                        }),
                        StyledButton("Default", ButtonVariant.bordered, () @trusted {
                            overlayLayers.boilerplateFade = 0.62f;
                            syncOverlaySettings();
                            app.requestRebuild();
                        }),
                        StyledButton("+", ButtonVariant.bordered, () @trusted {
                            overlayLayers.boilerplateFade = clamp(overlayLayers.boilerplateFade + 0.08f, 0.20f, 0.85f);
                            syncOverlaySettings();
                            app.requestRebuild();
                        })
                    ).spacing(8).alignItems(AlignItems.Center)
                ),
                Card(
                    HStack(
                        VectorIcon(&appIconUniConfig, 24),
                        VStack(
                            Label("UniConfig", LabelStyle.headline),
                            Label("Open Meditation's settings.json in the full UniConfig Config Panel.", LabelStyle.secondary)
                        ).spacing(2).flexGrow(1).alignItems(AlignItems.Start),
                        StyledButton("Open in UniConfig…", ButtonVariant.bordered, () @trusted {
                            if (!openSettingsInUniConfig())
                                statusMessage = "UniConfig not installed.";
                            app.requestRebuild();
                        })
                    ).spacing(12).alignItems(AlignItems.Center).width(Length.percent(100))
                )
            ).spacing(12).width(Length.percent(100)).alignItems(AlignItems.Stretch);
        }
        else
        {
            auto snap = essentials !is null ? essentials.snapshot() : UpdatesDiagnosticsSnapshot.init;
            body = VStack(
                Card(
                    Label("Version & Updates", LabelStyle.title3),
                    Label("Version: v" ~ (snap.currentVersion.length ? snap.currentVersion : meditationVersion), LabelStyle.body),
                    Label("Channel: " ~ (snap.installChannel.length ? snap.installChannel : "dev"), LabelStyle.secondary),
                    Label(snap.statusMessage.length ? snap.statusMessage : "Ready.", LabelStyle.secondary),
                    HStack(
                        StyledButton("Check for updates", ButtonVariant.accent, () @trusted {
                            if (essentials !is null) essentials.checkForUpdates();
                            app.requestRebuild();
                        }),
                        CheckBox("Check automatically on startup", settings.autoCheckUpdates).onClick(() @trusted {
                            settings.autoCheckUpdates = !settings.autoCheckUpdates;
                            if (essentials !is null) essentials.setAutoCheck(settings.autoCheckUpdates);
                            saveMeditationSettings(settings);
                            app.requestRebuild();
                        })
                    ).spacing(10).alignItems(AlignItems.Center)
                ),
                Card(
                    Label("Debug Information", LabelStyle.title3),
                    Label("Toolkit: D + dui / dew / tgc + text-engine-d", LabelStyle.secondary),
                    Label("Config: " ~ meditationSettingsPath(), LabelStyle.secondary),
                    HStack(
                        StyledButton("Copy debug info", ButtonVariant.bordered, () @trusted {
                            if (essentials !is null) essentials.copyDebugInfo();
                        }),
                        StyledButton("Export debug dump…", ButtonVariant.bordered, () @trusted {
                            if (essentials !is null) essentials.exportDebugDumpFile();
                        })
                    ).spacing(8)
                ),
                Card(
                    Label("Application Logs", LabelStyle.title3),
                    Label(snap.logFilePath.length ? snap.logFilePath : buildPath(meditationDataDir(), "logs"), LabelStyle.secondary),
                    HStack(
                        StyledButton("Open log file", ButtonVariant.bordered, () @trusted {
                            if (essentials !is null) essentials.openLogFile();
                        }),
                        StyledButton("Open logs folder", ButtonVariant.bordered, () @trusted {
                            if (essentials !is null) essentials.openLogsFolder();
                        })
                    ).spacing(8)
                )
            ).spacing(12).width(Length.percent(100)).alignItems(AlignItems.Stretch);
        }

        return ScrollView(
            VStack(
                HStack(
                    StyledButton("← Back to Editor", ButtonVariant.plain, () @trusted {
                        activeView = ActiveView.editor;
                        app.requestRebuild();
                    }),
                    Spacer(),
                    Label("Settings", LabelStyle.title2)
                ).width(Length.percent(100)).alignItems(AlignItems.Center),
                HStack(tabs).spacing(8),
                body
            ).spacing(14).padding(24).width(Length.percent(100)).alignItems(AlignItems.Stretch)
        ).flexGrow(1).width(Length.percent(100)).alignItems(AlignItems.Start);
    }

    private Widget buildWhatsNewView() @trusted
    {
        Widget[] cards = [
            HStack(
                StyledButton("← Back to Editor", ButtonVariant.plain, () @trusted {
                    activeView = ActiveView.editor;
                    app.requestRebuild();
                }),
                Spacer(),
                StyledButton("Settings", ButtonVariant.bordered, () @trusted {
                    settingsTab = 0;
                    activeView = ActiveView.settings;
                    app.requestRebuild();
                })
            ).width(Length.percent(100)).alignItems(AlignItems.Center),
        ];
        cards ~= StyledButton("Open What's new window", ButtonVariant.bordered, () @trusted {
            if (onShowWhatsNew !is null) onShowWhatsNew();
        });
        WhatsNewActions acts;
        acts.onOpenUrl = (string url) @safe { if (onOpenUrl !is null) onOpenUrl(url); };
        acts.onOpenSetting = (string) @safe {
            settingsTab = 0;
            activeView = ActiveView.settings;
            app.requestRebuild();
        };
        cards ~= WhatsNewCards("Meditation", toWhatsNewReleases(meditationChangelogReleases), acts);
        return ScrollView(VStack(cards).spacing(12).padding(24).width(Length.percent(100)).alignItems(AlignItems.Stretch))
            .flexGrow(1).width(Length.percent(100)).alignItems(AlignItems.Start);
    }
}
