/// Generic version history drawer for Meditation backed by `repodrive.versioning.IVersionProvider`.
module meditation.history_drawer;

import dew;
import dui;
import dui.theme_paint : hintSurface, SurfaceRole;
import repodrive.versioning;

private ClickHandler makeRevClick(void delegate(string) @safe cb, string id) @trusted
{
    return () @trusted { if (cb !is null) cb(id); };
}

private ClickHandler makeSimple(void delegate() @safe cb) @trusted
{
    return () @trusted { if (cb !is null) cb(); };
}

Widget HistoryDrawerWidget(
    IVersionProvider provider,
    const(RevisionEntry)[] revisions,
    string selectedRevId,
    string statusNote,
    void delegate(string revId) @safe onSelectRev,
    void delegate() @safe onCheckpoint,
    void delegate() @safe onRestore,
    void delegate() @safe onOpenExternal,
) @trusted
{
    auto kind = provider !is null ? provider.providerKind() : "none";
    auto extLbl = provider !is null ? ("Open in " ~ provider.externalClientName() ~ "…") : "Open Git client…";

    Widget[] rows = [
        HStack(
            Label("History", LabelStyle.headline),
            Spacer(),
            Badge(kind, BadgeVariant.outline)
        ).width(Length.percent(100)).alignItems(AlignItems.Center),
        HStack(
            StyledButton("Checkpoint", ButtonVariant.accent, makeSimple(onCheckpoint)),
            StyledButton("Restore", ButtonVariant.bordered, makeSimple(onRestore))
        ).spacing(6),
        StyledButton(extLbl, ButtonVariant.plain, makeSimple(onOpenExternal))
    ];
    if (statusNote.length)
        rows ~= Label(statusNote, LabelStyle.tertiary);

    if (!revisions.length)
    {
        rows ~= Label("No revisions yet.", LabelStyle.tertiary);
    }
    else
    {
        foreach (ref rv; revisions)
        {
            const sel = rv.id == selectedRevId;
            auto title = rv.label.length > 26 ? rv.label[0 .. 25] ~ "…" : rv.label;
            rows ~= hintSurface(
                VStack(
                    Badge(rv.shortId, sel ? BadgeVariant.accent : BadgeVariant.outline),
                    Label(title, LabelStyle.caption)
                ).spacing(2).paddingXY(6, 5).width(Length.percent(100)).alignItems(AlignItems.Stretch)
                    .focusable().cursor(CursorShape.Pointer)
                    .onClick(makeRevClick(onSelectRev, rv.id)),
                sel ? SurfaceRole.card : SurfaceRole.listRow, sel, 4
            );
        }
    }

    return hintSurface(
        ScrollView(VStack(rows).spacing(5).padding(10).width(Length.percent(100)).alignItems(AlignItems.Stretch))
            .width(248).height(Length.percent(100)).clipContent(true).alignItems(AlignItems.Start),
        SurfaceRole.sidebar
    );
}
