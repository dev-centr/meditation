/// Meditation entry point: thin-shim Named Pipe handoff, warm-resident daemon,
/// self-test, benchmark, and native Win32 editor window.
module app;

import core.time : MonoTime;
import dew;
import dew.inspect : auditLayout, LayoutIssueKind;
import dui;
import meditation.app_state;
import meditation.buffer;
import meditation.editor_view;
import meditation.ipc_resident;
import meditation.lexer;
import meditation.settings;
import meditation.structure_analysis;
import meditation.wrap_cache;
import std.conv : to;
import std.file : exists;
import std.format : format;
import std.stdio : stdout, writeln;
import std.string : startsWith, strip;
import tgc.gcobj;
import dui.cli_launch : CliLaunchSpec;
import dui.window.cli_launch_window : cliLaunchNoticeFlag, runCliWithLaunchWindow, runServiceWithLaunchWindow;

version (MeditationWindowed)
    version (Windows)
        import meditation.win32_host;

int main(string[] args)
{
    // The notice relaunches this same binary. Handle that before the editor window.
    if (args.length > 1 && args[1] == cliLaunchNoticeFlag)
    {
        CliLaunchSpec spec;
        spec.toolName = "Meditation";
        spec.designatedGuiTitle = "Meditation";
        return runCliWithLaunchWindow(spec, () => 0);
    }

    bool daemonLaunch;
    bool cliLaunch;
    foreach (a; args[1 .. $])
    {
        if (a == "--daemon" || a == "--warm")
            daemonLaunch = true;
        if (a == "--version" || a == "-V" || a == "--help" || a == "-h"
            || a == "--quit-daemon" || a == "--self-test" || a == "--bench" || a == "--headless")
            cliLaunch = true;
    }
    CliLaunchSpec spec;
    spec.toolName = "Meditation";
    spec.designatedGuiTitle = "Meditation";
    if (daemonLaunch)
        return runServiceWithLaunchWindow(spec, () => runMeditation(args));
    if (cliLaunch)
        return runCliWithLaunchWindow(spec, () => runMeditation(args));
    return runMeditation(args);
}

int runMeditation(string[] args)
{
    bool showVersion;
    bool showHelp;
    bool daemonMode;
    bool quitDaemon;
    bool previewMode;
    bool selfTest;
    bool benchMode;
    bool headless;
    size_t targetLine;
    string fileArg;
    string highlightArg;

    foreach (a; args[1 .. $])
    {
        if (a == "--version" || a == "-V") showVersion = true;
        else if (a == "--help" || a == "-h") showHelp = true;
        else if (a == "--daemon" || a == "--warm") daemonMode = true;
        else if (a == "--quit-daemon") quitDaemon = true;
        else if (a == "--preview") previewMode = true;
        else if (a == "--self-test") selfTest = true;
        else if (a == "--bench") benchMode = true;
        else if (a == "--headless") headless = true;
        else if (a.startsWith("--line="))
        {
            try targetLine = to!size_t(a[7 .. $]); catch (Exception) {}
        }
        else if (a.startsWith("--highlight="))
            highlightArg = a[12 .. $];
        else if (!a.startsWith("-"))
            fileArg = a;
    }

    if (showHelp)
    {
        writeln("Meditation ", meditationVersion, " — fast native code & text editor");
        writeln("Usage: meditation [file] [--preview] [--line=N] [--highlight=syntax|overlay|significance|combined] [--daemon|--warm] [--quit-daemon] [--self-test] [--bench]");
        return 0;
    }
    if (showVersion)
    {
        writeln(meditationVersion);
        return 0;
    }
    if (quitDaemon)
    {
        OpenRequest q;
        q.cmd = "quit";
        string ack;
        if (tryForwardToResident(q, ack))
            writeln("Sent quit to warm resident: ", ack);
        else
            writeln("No warm resident running.");
        return 0;
    }
    if (selfTest)
        return runSelfTest();
    if (benchMode)
        return runBenchmark();
    if (headless)
        return runHeadlessSmoke();

    // Thin-shim handoff: if a warm resident is already listening, pass request & exit immediately.
    if (!daemonMode)
    {
        OpenRequest req;
        req.cmd = fileArg.length ? "open" : "show";
        req.path = fileArg;
        req.preview = previewMode;
        req.line = targetLine;
        string ack;
        if (tryForwardToResident(req, ack))
            return 0;
    }

    auto state = new MeditationState(daemonMode);
    if (highlightArg.length)
        state.highlightMode = parseHighlightMode(highlightArg);
    if (fileArg.length)
        state.openDocument(fileArg, previewMode, targetLine);
    else if (!daemonMode)
    {
        enum welcomeSample =
            "// Meditation v" ~ meditationVersion ~ "\n"
            ~ "// Alt+Z soft-wrap · Ctrl++/-/0 zoom · Ctrl+Shift+H cycles Syntax / Overlay / Significance / Combined\n"
            ~ "import std.stdio;\n"
            ~ "import std.format;\n"
            ~ "\n"
            ~ "string[] buildReport(const string[] rows, const string needle, bool enabled)\n"
            ~ "{\n"
            ~ "    if (!enabled) return null;\n"
            ~ "    writeln(\"building report...\");\n"
            ~ "\n"
            ~ "    string[] outRows;\n"
            ~ "    foreach (i, row; rows)\n"
            ~ "    {\n"
            ~ "        foreach (j, other; rows)\n"
            ~ "        {\n"
            ~ "            if (i != j && row.indexOf(needle) >= 0)\n"
            ~ "                outRows ~= format(\"%s -> %s\", row, other);\n"
            ~ "        }\n"
            ~ "    }\n"
            ~ "    write(outRows);\n"
            ~ "    return outRows;\n"
            ~ "}\n"
            ~ "\n"
            ~ "void main()\n"
            ~ "{\n"
            ~ "    auto data = [\"alpha\", \"beta\"];\n"
            ~ "    auto report = buildReport(data, \"a\", true);\n"
            ~ "    writeln(report.length);\n"
            ~ "}\n";
        state.openText(welcomeSample, "Welcome.d", false);
    }

    version (MeditationWindowed)
    {
        version (Windows)
        {
            auto host = new MeditationWin32Host(state);
            return host.run(daemonMode);
        }
        else
            return runHeadlessSmoke();
    }
    else
    {
        return runHeadlessSmoke();
    }
}

private int runHeadlessSmoke() @trusted
{
    auto st = new MeditationState(false);
    st.openText("module demo;\nvoid hello() { auto x = 42; }\n", "demo.d", false);
    st.app.init((ref UiBuilder ui) @trusted => st.buildRoot(ui));
    st.app.theme.reset(ThemeMode.dark);
    st.app.dew.resize(1180, 780);
    st.app.rebuild();
    layoutTree(st.app.dew.ui.store, st.app.dew.root, 1180, 780);
    st.app.frame(0);
    writeln("Meditation headless OK (", st.app.dew.ui.store.length, " nodes)");
    return 0;
}

private int runSelfTest() @trusted
{
    auto st = new MeditationState(false);
    st.app.init((ref UiBuilder ui) @trusted => st.buildRoot(ui));
    st.app.dew.resize(1180, 780);

    int issuesTotal;
    void check(string label)
    {
        st.app.rebuild();
        layoutTree(st.app.dew.ui.store, st.app.dew.root, 1180, 780);
        st.app.frame(0);
        auto iss = auditLayout(st.app.dew.ui.store, st.app.dew.root, st.app.dew.list);
        if (iss.length)
        {
            writeln("ISSUE (", iss.length, ") on ", label);
            foreach (ref x; iss)
                writeln("  [", x.kind, "] ", x.detail, " text=", x.text);
            issuesTotal += cast(int) iss.length;
        }
        else
            writeln("ok    ", label, " (", st.app.dew.ui.store.length, " nodes)");
        stdout.flush();
    }

    st.openText(
        "import std.stdio;\n"
        ~ "import std.format;\n"
        ~ "void main() {\n"
        ~ "    if (!ok) return;\n"
        ~ "    writeln(\"trace\");\n"
        ~ "    foreach (i; 0 .. n) {\n"
        ~ "        foreach (j; 0 .. m) {\n"
        ~ "            outBuf ~= format(\"%d\", i + j);\n"
        ~ "        }\n"
        ~ "    }\n"
        ~ "    write(outBuf);\n"
        ~ "}\n",
        "sample.d", true);
    assert(st.buffer.readOnlyPreview);
    assert(!st.tier1Loaded);
    check("Raw preview mode (Tier 1 idle)");

    st.buffer.promoteToWritable();
    assert(!st.buffer.readOnlyPreview);
    st.toggleSoftWrap();
    assert(st.wrapCache.enabled);
    check("Raw edit mode + soft-wrap ON");

    st.highlightMode = HighlightMode.overlay;
    check("Overlay highlight mode (fade + core boxes + underlights)");

    st.highlightMode = HighlightMode.significance;
    check("Significance highlight mode (cognitive-weight ink)");

    st.highlightMode = HighlightMode.combined;
    check("Combined highlight mode (ink + fade + boxes + underlights)");

    st.switchMode(EditorMode.enhanced);
    assert(st.tier1Loaded);
    check("Enhanced mode (Tier 1 loaded lazily)");

    st.outlineOpen = true;
    check("Enhanced mode + Outline sidebar + Combined badges");

    st.switchMode(EditorMode.form);
    check("Form mode (notice banner + structural cards + Combined badges)");

    st.switchMode(EditorMode.dsl);
    check("DSL mode (fallback banner)");

    st.highlightMode = HighlightMode.syntax;
    st.outlineOpen = false;
    st.activeView = ActiveView.settings;
    st.settingsTab = 0;
    check("Settings -> Editor + Highlighting + UniConfig link");

    st.settingsTab = 1;
    check("Settings -> Updates & Diagnostics");

    st.activeView = ActiveView.whatsNew;
    check("What's new in-app changelog");

    st.openText("= Typst in Meditation\n\nInline math $E = m c^2$.\n", "paper.typ", false);
    st.typstPreviewOpen = true;
    check("Typst split preview pane");

    st.historyOpen = true;
    check("Typst split preview + generic History drawer");
    st.historyOpen = false;
    st.typstPreviewOpen = false;

    writeln(issuesTotal ? "SELF-TEST FAILED: " : "SELF-TEST PASSED: ", issuesTotal, " layout issue(s)");
    return issuesTotal ? 1 : 0;
}

private int runBenchmark() @trusted
{
    string doc;
    foreach (i; 0 .. 10_000)
        doc ~= format("void fn_%d() { auto val = %d; // line %d }\n", i, i * 2, i);

    const t0 = MonoTime.currTime;
    auto buf = new CoWBuffer(doc, false);
    const tOpen = cast(double) (MonoTime.currTime - t0).total!"usecs" / 1000.0;

    auto lex = new ViewportLexerCache(Language.d);
    const t1 = MonoTime.currTime;
    lex.warmRange(0, 60, buf.lineCount(), (size_t i) @trusted => buf.lineText(i), 100);
    const tLex = cast(double) (MonoTime.currTime - t1).total!"usecs" / 1000.0;

    auto st = new MeditationState(false);
    st.openText(doc, "bench.d", false);
    st.app.init((ref UiBuilder ui) @trusted => st.buildRoot(ui));
    st.app.dew.resize(1200, 800);
    const t2 = MonoTime.currTime;
    foreach (f; 0 .. 30)
    {
        st.scrollBy(5);
        st.app.rebuild();
        layoutTree(st.app.dew.ui.store, st.app.dew.root, 1200f + (f % 10) * 20f, 800f);
        st.app.frame(0);
    }
    const tFrame = cast(double) (MonoTime.currTime - t2).total!"usecs" / 1000.0 / 30.0;

    auto sa = new StructureAnalysisCache();
    const t3 = MonoTime.currTime;
    sa.ensureAnalyzed(buf, Language.d, 0);
    const tAnalyze = cast(double) (MonoTime.currTime - t3).total!"usecs" / 1000.0;

    writeln(format("MEDITATION_BENCH lines=10000 open_index_ms=%.2f viewport_lex_ms=%.2f frame_resize_ms=%.2f structure_analysis_ms=%.2f tier1_idle=%s",
        tOpen, tLex, tFrame, tAnalyze, !st.tier1Loaded));
    return 0;
}
