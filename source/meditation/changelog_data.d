/// Structured in-app changelog highlights for Meditation ("What's new").
module meditation.changelog_data;

struct ChangelogHighlight
{
    string icon; /// "sparkles" | "zap" | "wrap" | "zoom" | "eye" | "settings"
    string title;
    string body;
    string settingTarget;
    string actionLabel;
}

struct ChangelogRelease
{
    string version_;
    string summary;
    string fullNotesHost;
    string fullNotesUrl;
    immutable(ChangelogHighlight)[] items;
}

static immutable ChangelogRelease[] meditationChangelogReleases = [
    ChangelogRelease(
        "0.1.0",
        "Initial release of Meditation — a calm, ultra-fast native code editor with instant memory-mapped open and lazy structural views.",
        "GitHub",
        "https://github.com/dev-centr/meditation/releases/tag/v0.1.0",
        [
            ChangelogHighlight(
                "zap",
                "Instant open and warm-resident launcher",
                "Files open read-only via memory mapping and promote to a PieceTable on your first edit. Run with --daemon to keep a parked window warm over Named Pipe IPC.",
                "editor.warm",
                "Open this setting"
            ),
            ChangelogHighlight(
                "wrap",
                "Zero-stutter soft-wrap (Alt+Z / F10)",
                "Soft-wrap breaks are cached only for visible paragraphs, keeping window drag-resize smooth even on large files.",
                "editor.wrap",
                "Open this setting"
            ),
            ChangelogHighlight(
                "zoom",
                "Per-app zoom over OS DPI scaling",
                "Press Ctrl++ / Ctrl+- / Ctrl+0 or Ctrl+Wheel to multiply UI and editor scale cleanly on top of Windows DPI.",
                "editor.zoom",
                "Open this setting"
            ),
            ChangelogHighlight(
                "eye",
                "Preview mode with one-key edit promotion",
                "Open files with --preview for safe read-only inspection, then press i or Enter to start editing immediately."
            ),
            ChangelogHighlight(
                "sparkles",
                "Lazy Tier-1 modes (Enhanced, Form, DSL)",
                "Raw editing stays fast with zero AST overhead. Switch to Enhanced, Form, or DSL whenever you want structural outlines and projections."
            ),
        ]
    ),
];
