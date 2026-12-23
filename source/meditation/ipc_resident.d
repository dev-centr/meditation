/// Single-instance warm-resident launcher using Windows Named Pipe IPC.
/// Thin-shim clients send JSON open requests to `\\.\pipe\meditation-v1-<user>` and exit immediately.
module meditation.ipc_resident;

import std.conv : to;
import std.json : JSONType, JSONValue, parseJSON;
import std.process : environment, thisProcessID;
import std.string : strip;

struct OpenRequest
{
    string cmd = "open"; // "open" | "show" | "quit" | "ping"
    string path;
    bool preview;
    size_t line;
}

string meditationPipeName() @trusted
{
    string user = environment.get("USERNAME", environment.get("USER", "default"));
    string clean;
    foreach (c; user)
    {
        if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '-' || c == '_')
            clean ~= c;
    }
    if (!clean.length)
        clean = "default";
    version (Windows)
        return `\\.\pipe\meditation-v1-` ~ clean;
    else
        return "/tmp/meditation-v1-" ~ clean ~ ".sock";
}

string encodeOpenRequest(const ref OpenRequest req) @trusted
{
    JSONValue j = JSONValue([
        "cmd": JSONValue(req.cmd),
        "path": JSONValue(req.path),
        "preview": JSONValue(req.preview),
        "line": JSONValue(cast(long) req.line),
    ]);
    return j.toString();
}

bool decodeOpenRequest(string payload, out OpenRequest req) @trusted
{
    try
    {
        auto j = parseJSON(payload.strip);
        if (j.type != JSONType.object)
            return false;
        if ("cmd" in j && j["cmd"].type == JSONType.string)
            req.cmd = j["cmd"].str;
        if ("path" in j && j["path"].type == JSONType.string)
            req.path = j["path"].str;
        if ("preview" in j && j["preview"].type == JSONType.true_)
            req.preview = true;
        if ("line" in j && j["line"].type == JSONType.integer && j["line"].integer > 0)
            req.line = cast(size_t) j["line"].integer;
        return true;
    }
    catch (Exception)
    {
        return false;
    }
}

version (Windows)
{
    import core.sys.windows.windows;
    import core.atomic : atomicLoad, atomicStore;
    import core.thread : Thread;
    import std.utf : toUTF16z;

    private extern (Windows) nothrow @nogc
    {
        BOOL AllowSetForegroundWindow(DWORD dwProcessId);
        BOOL ConnectNamedPipe(HANDLE hNamedPipe, LPOVERLAPPED lpOverlapped);
        BOOL DisconnectNamedPipe(HANDLE hNamedPipe);
        HANDLE CreateNamedPipeW(
            LPCWSTR lpName,
            DWORD dwOpenMode,
            DWORD dwPipeMode,
            DWORD nMaxInstances,
            DWORD nOutBufferSize,
            DWORD nInBufferSize,
            DWORD nDefaultTimeOut,
            LPSECURITY_ATTRIBUTES lpSecurityAttributes
        );
    }

    private enum DWORD PIPE_ACCESS_DUPLEX_ = 0x00000003;
    private enum DWORD PIPE_TYPE_MESSAGE_ = 0x00000004;
    private enum DWORD PIPE_READMODE_MESSAGE_ = 0x00000002;
    private enum DWORD PIPE_WAIT_ = 0x00000000;
    private enum DWORD PIPE_UNLIMITED_INSTANCES_ = 255;
    private enum DWORD ERROR_PIPE_CONNECTED_ = 535;
    private enum DWORD OPEN_EXISTING_ = 3;
    private enum DWORD GENERIC_READ_ = 0x80000000;
    private enum DWORD GENERIC_WRITE_ = 0x40000000;

    /// Try to forward an open/ping/quit request to an already-running warm resident.
    /// Returns true when the resident accepted the message (caller should exit immediately).
    bool tryForwardToResident(const ref OpenRequest req, out string ackOut, string customPipe = null) @trusted
    {
        const pipe = customPipe.length ? customPipe : meditationPipeName();
        auto h = CreateFileW(pipe.toUTF16z, GENERIC_READ_ | GENERIC_WRITE_, 0, null, OPEN_EXISTING_, 0, null);
        if (h is INVALID_HANDLE_VALUE)
            return false;
        scope (exit)
            CloseHandle(h);

        const body = encodeOpenRequest(req);
        DWORD written = 0;
        if (!WriteFile(h, body.ptr, cast(DWORD) body.length, &written, null))
            return false;

        char[256] resp;
        DWORD nread = 0;
        if (ReadFile(h, resp.ptr, cast(DWORD) resp.length, &nread, null) && nread > 0)
        {
            ackOut = cast(string) resp[0 .. nread].idup;
            try
            {
                auto j = parseJSON(ackOut);
                if ("pid" in j && j["pid"].type == JSONType.integer && j["pid"].integer > 0)
                    AllowSetForegroundWindow(cast(DWORD) j["pid"].integer);
            }
            catch (Exception)
            {
            }
        }
        return true;
    }

    /// Background Named Pipe server hosted by the warm-resident Meditation process.
    final class ResidentPipeServer
    {
        string pipeName;
        void delegate(OpenRequest) @trusted onRequest;
        private shared bool _stopping;
        private Thread _thread;

        this(void delegate(OpenRequest) @trusted onRequest, string customPipe = null) @trusted
        {
            this.pipeName = customPipe.length ? customPipe : meditationPipeName();
            this.onRequest = onRequest;
        }

        void start() @trusted
        {
            if (_thread !is null)
                return;
            atomicStore(_stopping, false);
            _thread = new Thread(&loop);
            _thread.isDaemon = true;
            _thread.start();
        }

        void stop() @trusted
        {
            atomicStore(_stopping, true);
            // Wake blocking ConnectNamedPipe with a quick ping connection.
            OpenRequest wake;
            wake.cmd = "ping";
            string ignored;
            tryForwardToResident(wake, ignored, pipeName);
            if (_thread !is null)
            {
                try _thread.join(); catch (Exception) {}
                _thread = null;
            }
        }

        private void loop() @trusted
        {
            const wpipe = pipeName.toUTF16z;
            while (!atomicLoad(_stopping))
            {
                auto h = CreateNamedPipeW(
                    wpipe,
                    PIPE_ACCESS_DUPLEX_,
                    PIPE_TYPE_MESSAGE_ | PIPE_READMODE_MESSAGE_ | PIPE_WAIT_,
                    PIPE_UNLIMITED_INSTANCES_,
                    4096, 4096, 0, null
                );
                if (h is INVALID_HANDLE_VALUE)
                    break;

                const connected = ConnectNamedPipe(h, null) || GetLastError() == ERROR_PIPE_CONNECTED_;
                if (connected)
                {
                    char[4096] buf;
                    DWORD nread = 0;
                    if (ReadFile(h, buf.ptr, cast(DWORD) buf.length, &nread, null) && nread > 0)
                    {
                        OpenRequest req;
                        if (decodeOpenRequest(cast(string) buf[0 .. nread].idup, req))
                        {
                            const ack = `{"ok":true,"pid":` ~ to!string(thisProcessID) ~ `}`;
                            DWORD written = 0;
                            WriteFile(h, ack.ptr, cast(DWORD) ack.length, &written, null);
                            FlushFileBuffers(h);
                            if (req.cmd != "ping" && onRequest !is null && !atomicLoad(_stopping))
                                onRequest(req);
                        }
                    }
                    DisconnectNamedPipe(h);
                }
                CloseHandle(h);
            }
        }
    }
}
else
{
    bool tryForwardToResident(const ref OpenRequest, out string, string = null) @trusted
    {
        return false;
    }

    final class ResidentPipeServer
    {
        this(void delegate(OpenRequest) @trusted, string = null) @trusted {}
        void start() @trusted {}
        void stop() @trusted {}
    }
}

unittest
{
    OpenRequest r;
    r.cmd = "open";
    r.path = `Z:\code\foo.d`;
    r.preview = true;
    r.line = 42;
    const enc = encodeOpenRequest(r);
    OpenRequest d;
    assert(decodeOpenRequest(enc, d));
    assert(d.cmd == "open");
    assert(d.path == `Z:\code\foo.d`);
    assert(d.preview);
    assert(d.line == 42);
}
