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
import meditation.wrap_cache;
import std.conv : to;
import std.file : exists;
import std.format : format;
import std.stdio : stdout, writeln;
import std.string : startsWith, strip;
import tgc.gcobj;

version (MeditationWindowed)
    version (Windows)
        import meditation.win32_host;

int main(string[] args)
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
        else if (!a.startsWith("-"))
            fileArg = a;
    }

    if (showHelp)
    {
        writeln("Meditation ", meditationVersion, " — fast native code & text editor");
        writeln("Usage: meditation [file] [--preview] [--line=N] [--daemon|--warm] [--quit-daemon] [--self-test] [--bench]");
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
    if (fileArg.length)
        state.openDocument(fileArg, previewMode, targetLine);
    else if (!daemonMode)
        state.openText("// Meditation v" ~ meditationVersion ~ "\n// Alt+Z toggles soft-wrap · Ctrl++/-/0 zooms · --preview opens read-only\nvoid main() {\n    auto greeting = \"hello\";\n}\n", "Welcome.d", false);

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

    st.openText("// Sample D code\nmodule sample;\nstruct Point { int x; int y; }\nvoid main() {\n    auto p = Point(1, 2);\n}\n", "sample.d", true);
    assert(st.buffer.readOnlyPreview);
    assert(!st.tier1Loaded);
    check("Raw preview mode (Tier 1 idle)");

    st.buffer.promoteToWritable();
    assert(!st.buffer.readOnlyPreview);
    st.toggleSoftWrap();
    assert(st.wrapCache.enabled);
    check("Raw edit mode + soft-wrap ON");

    st.switchMode(EditorMode.enhanced);
    assert(st.tier1Loaded);
    check("Enhanced mode (Tier 1 loaded lazily)");

    st.outlineOpen = true;
    check("Enhanced mode + Outline sidebar");

    st.switchMode(EditorMode.form);
    check("Form mode (notice banner + structural cards)");

    st.switchMode(EditorMode.dsl);
    check("DSL mode (fallback banner)");

    st.outlineOpen = false;
    st.activeView = ActiveView.settings;
    st.settingsTab = 0;
    check("Settings -> Editor + UniConfig link");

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

    writeln(format("MEDITATION_BENCH lines=10000 open_index_ms=%.2f viewport_lex_ms=%.2f frame_resize_ms=%.2f tier1_idle=%s",
        tOpen, tLex, tFrame, !st.tier1Loaded));
    return 0;
}
