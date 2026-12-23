/// Persistent settings & UniConfig integration for Meditation.
module meditation.settings;

import std.algorithm : clamp;
import std.file : exists, mkdirRecurse, readText, write;
import std.json : JSONType, JSONValue, parseJSON;
import std.path : buildPath, dirName;
import std.process : Config, environment, execute, spawnProcess;
import std.string : splitLines, strip;

enum string meditationVersion = import("VERSION").strip;

struct MeditationSettings
{
    bool darkMode = true;
    float userZoom = 1.0f;
    bool wordWrapDefault = false;
    int tabWidth = 4;
    string fontFace = "Cascadia Mono";
    bool keepWarmInBackground = false;
    bool autoCheckUpdates = true;
    bool showWhatsNewAfterUpdate = true;
    string lastSeenChangelogVersion;
}

string meditationDataDir() @trusted
{
    version (Windows)
    {
        auto la = environment.get("LOCALAPPDATA", "");
        if (!la.length)
            la = buildPath(environment.get("USERPROFILE", "."), "AppData", "Local");
        return buildPath(la, "DevCentr", "Meditation");
    }
    else
    {
        auto xdg = environment.get("XDG_CONFIG_HOME", "");
        if (xdg.length)
            return buildPath(xdg, "meditation");
        return buildPath(environment.get("HOME", "."), ".config", "meditation");
    }
}

string meditationSettingsPath() @trusted
{
    return buildPath(meditationDataDir(), "settings.json");
}

MeditationSettings loadMeditationSettings(out bool isUpgrade) @trusted
{
    isUpgrade = false;
    MeditationSettings s;
    const p = meditationSettingsPath();
    if (!exists(p))
    {
        // Fresh install: silently record current version so onboarding is not interrupted.
        s.lastSeenChangelogVersion = meditationVersion;
        saveMeditationSettings(s);
        return s;
    }
    try
    {
        auto j = parseJSON(readText(p));
        if (j.type == JSONType.object)
        {
            if ("darkMode" in j)
                s.darkMode = j["darkMode"].type == JSONType.true_;
            if ("userZoom" in j && (j["userZoom"].type == JSONType.float_ || j["userZoom"].type == JSONType.integer))
            {
                const z = j["userZoom"].type == JSONType.float_ ? cast(float) j["userZoom"].floating : cast(float) j["userZoom"].integer;
                s.userZoom = clamp(z, 0.7f, 2.5f);
            }
            if ("wordWrapDefault" in j)
                s.wordWrapDefault = j["wordWrapDefault"].type == JSONType.true_;
            if ("tabWidth" in j && j["tabWidth"].type == JSONType.integer)
                s.tabWidth = clamp(cast(int) j["tabWidth"].integer, 2, 8);
            if ("fontFace" in j && j["fontFace"].type == JSONType.string && j["fontFace"].str.strip.length)
                s.fontFace = j["fontFace"].str.strip;
            if ("keepWarmInBackground" in j)
                s.keepWarmInBackground = j["keepWarmInBackground"].type == JSONType.true_;
            if ("autoCheckUpdates" in j)
                s.autoCheckUpdates = j["autoCheckUpdates"].type == JSONType.true_;
            if ("showWhatsNewAfterUpdate" in j)
                s.showWhatsNewAfterUpdate = j["showWhatsNewAfterUpdate"].type == JSONType.true_;
            if ("lastSeenChangelogVersion" in j && j["lastSeenChangelogVersion"].type == JSONType.string)
                s.lastSeenChangelogVersion = j["lastSeenChangelogVersion"].str;
        }
    }
    catch (Exception)
    {
    }
    if (!s.lastSeenChangelogVersion.length)
    {
        s.lastSeenChangelogVersion = meditationVersion;
        saveMeditationSettings(s);
    }
    else if (s.lastSeenChangelogVersion != meditationVersion && s.showWhatsNewAfterUpdate)
    {
        isUpgrade = true;
        s.lastSeenChangelogVersion = meditationVersion;
        saveMeditationSettings(s);
    }
    return s;
}

void saveMeditationSettings(const ref MeditationSettings s) @trusted
{
    try
    {
        const p = meditationSettingsPath();
        const d = dirName(p);
        if (!exists(d))
            mkdirRecurse(d);
        JSONValue j = JSONValue([
            "darkMode": JSONValue(s.darkMode),
            "userZoom": JSONValue(cast(double) s.userZoom),
            "wordWrapDefault": JSONValue(s.wordWrapDefault),
            "tabWidth": JSONValue(s.tabWidth),
            "fontFace": JSONValue(s.fontFace),
            "keepWarmInBackground": JSONValue(s.keepWarmInBackground),
            "autoCheckUpdates": JSONValue(s.autoCheckUpdates),
            "showWhatsNewAfterUpdate": JSONValue(s.showWhatsNewAfterUpdate),
            "lastSeenChangelogVersion": JSONValue(s.lastSeenChangelogVersion),
        ]);
        write(p, j.toPrettyString());
    }
    catch (Exception)
    {
    }
}

string findUniConfigExe() @trusted
{
    version (Windows)
    {
        auto la = environment.get("LOCALAPPDATA", "");
        if (la.length)
        {
            auto p = buildPath(la, "Programs", "UniConfig Config Panel", "uniconfig.exe");
            if (exists(p))
                return p;
        }
    }
    try
    {
        version (Windows)
            auto r = execute(["where", "uniconfig"], null, Config.suppressConsole);
        else
            auto r = execute(["which", "uniconfig"], null, Config.suppressConsole);
        if (r.status == 0)
        {
            foreach (line; r.output.splitLines)
            {
                auto cand = line.strip;
                if (cand.length && exists(cand))
                    return cand;
            }
        }
    }
    catch (Exception)
    {
    }
    return "";
}

bool openSettingsInUniConfig() @trusted
{
    const exe = findUniConfigExe();
    if (!exe.length)
        return false;
    const p = meditationSettingsPath();
    try
    {
        if (exists(p))
            spawnProcess([exe, p], null, Config.suppressConsole | Config.detached);
        else
            spawnProcess([exe], null, Config.suppressConsole | Config.detached);
        return true;
    }
    catch (Exception)
    {
        return false;
    }
}
