/// Compact native Win32 ClearType DIB/GDI host for Meditation.
/// Supports warm-resident tray mode (`--daemon`), `WM_DPICHANGED`, `WM_DISPLAYCHANGE`,
/// zero-stutter `WM_SIZE` re-tiling, and `Ctrl+Wheel` zoom.
module meditation.win32_host;

version (Windows):

import core.sys.windows.windows;
import core.sync.mutex : Mutex;
import dew;
import dew.backend.font : registerUiFontFamily, setDefaultUiFontFamily, setUiFont;
import dew.raster;
import dew.resample : ImageFit, ResampleContext;
import dui;
import dui.whats_new : toWhatsNewReleases, WhatsNewActions;
import dui.window.whats_new_window : showWhatsNewWindow;
import meditation.app_state;
import meditation.changelog_data : meditationChangelogReleases;
import meditation.settings : meditationVersion;
import meditation.ipc_resident;
import std.algorithm : clamp, max, min;
import std.conv : to;
import std.file : exists, thisExePath;
import std.math : ceil;
import std.path : buildPath, dirName;
import std.utf : toUTF16, toUTF16z;

private enum UINT WM_DPICHANGED_ = 0x02E0;
private enum UINT WM_DISPLAYCHANGE_ = 0x007E;
private enum UINT WM_APP_IPC = WM_APP + 1;
private enum UINT WM_APP_TRAY = WM_APP + 2;
private enum DWORD FR_PRIVATE_ = 0x10;
private enum int CLEARTYPE_NATURAL_QUALITY_ = 6;
private enum UINT IMAGE_ICON_ = 1;
private enum UINT LR_LOADFROMFILE_ = 0x0010;
private enum UINT LR_DEFAULTSIZE_ = 0x0040;
private enum UINT WM_SETICON_ = 0x0080;
private enum WPARAM ICON_SMALL_ = 0;
private enum WPARAM ICON_BIG_ = 1;
private enum DWORD NIM_ADD_ = 0;
private enum DWORD NIM_DELETE_ = 2;
private enum UINT NIF_MESSAGE_ = 1;
private enum UINT NIF_ICON_ = 2;
private enum UINT NIF_TIP_ = 4;
private enum UINT TPM_RETURNCMD_ = 0x0100;
private enum UINT TPM_RIGHTBUTTON_ = 0x0002;
private enum UINT MF_STRING_ = 0;
private enum UINT MF_SEPARATOR_ = 0x0800;
private enum UINT CMD_TRAY_SHOW = 1001;
private enum UINT CMD_TRAY_QUIT = 1002;

private struct NOTIFYICONDATAW_
{
    DWORD cbSize;
    HWND hWnd;
    UINT uID;
    UINT uFlags;
    UINT uCallbackMessage;
    HICON hIcon;
    wchar[128] szTip = 0;
    DWORD dwState;
    DWORD dwStateMask;
    wchar[256] szInfo = 0;
    UINT uTimeoutOrVersion;
    wchar[64] szInfoTitle = 0;
    DWORD dwInfoFlags;
}

pragma(lib, "user32");
pragma(lib, "gdi32");
pragma(lib, "shell32");
pragma(lib, "advapi32");

extern (Windows) nothrow @nogc
{
    alias SetDpiCtxFn = BOOL function(HANDLE);
    alias GetDpiForWindowFn = UINT function(HWND);
    alias DwmSetAttrFn = HRESULT function(HWND, DWORD, const(void)*, DWORD);
    int AddFontResourceExW(LPCWSTR, DWORD, PVOID);
    BOOL SetProcessDPIAware();
    BOOL Shell_NotifyIconW(DWORD, NOTIFYICONDATAW_*);
    BOOL SetForegroundWindow(HWND);
}

private void enableDpiAwareness() @trusted nothrow
{
    auto u = GetModuleHandleW("user32.dll"w.ptr);
    if (u !is null)
    {
        auto fn = cast(SetDpiCtxFn) GetProcAddress(u, "SetProcessDpiAwarenessContext");
        if (fn !is null && fn(cast(HANDLE)-4))
            return;
    }
    SetProcessDPIAware();
}

private void loadBundledFonts() @trusted
{
    string exeDir;
    try exeDir = dirName(thisExePath()); catch (Exception) {}
    foreach (base; [buildPath(exeDir, "fonts"), exeDir, buildPath("assets", "fonts")])
    {
        foreach (fn; ["GoogleSans.ttf", "GoogleSans-Italic.ttf"])
        {
            const p = buildPath(base, fn);
            if (exists(p))
                AddFontResourceExW(p.toUTF16z, FR_PRIVATE_, null);
        }
    }
    setDefaultUiFontFamily("Google Sans");
}

private void applyDwmDark(HWND hwnd, bool dark) @trusted nothrow
{
    auto dwm = LoadLibraryW("dwmapi.dll"w.ptr);
    if (dwm is null) return;
    auto fn = cast(DwmSetAttrFn) GetProcAddress(dwm, "DwmSetWindowAttribute");
    if (fn !is null)
    {
        int val = dark ? 1 : 0;
        fn(hwnd, 20, &val, int.sizeof); // DWMWA_USE_IMMERSIVE_DARK_MODE
    }
}

/// Fast GDI DIB renderer consuming `dew.DisplayList` with ClearType Natural text.
final class MeditationGdiBackend : RenderBackend
{
    HWND hwnd;
    HDC memDc;
    HBITMAP bmp;
    HGDIOBJ oldBmp;
    uint* bits;
    uint width, height;
    ColorRgba clearColor = ColorRgba.rgb(17, 20, 29);
    private RasterClip[32] clipStack;
    private size_t clipDepth;
    private RasterPath path;
    private HFONT[ulong] fontCache;

    override void resize(uint w, uint h) @trusted
    {
        if (w == 0 || h == 0) return;
        if (w == width && h == height && bmp !is null) return;
        releaseSurface();
        width = w;
        height = h;
        HDC scr = GetDC(hwnd);
        memDc = CreateCompatibleDC(scr);
        BITMAPINFO bmi;
        bmi.bmiHeader.biSize = BITMAPINFOHEADER.sizeof;
        bmi.bmiHeader.biWidth = cast(int) w;
        bmi.bmiHeader.biHeight = -cast(int) h; // top-down
        bmi.bmiHeader.biPlanes = 1;
        bmi.bmiHeader.biBitCount = 32;
        bmi.bmiHeader.biCompression = BI_RGB;
        void* raw = null;
        bmp = CreateDIBSection(memDc, &bmi, DIB_RGB_COLORS, &raw, null, 0);
        bits = cast(uint*) raw;
        oldBmp = SelectObject(memDc, bmp);
        ReleaseDC(hwnd, scr);
    }

    void releaseSurface() @trusted nothrow
    {
        if (memDc !is null && oldBmp !is null)
            SelectObject(memDc, oldBmp);
        if (bmp !is null)
            DeleteObject(bmp);
        if (memDc !is null)
            DeleteDC(memDc);
        bmp = null;
        memDc = null;
        oldBmp = null;
        bits = null;
        width = 0;
        height = 0;
    }

    override void shutdown() @trusted
    {
        dispose();
    }

    void dispose() @trusted nothrow
    {
        releaseSurface();
        foreach (_, f; fontCache)
            if (f !is null) DeleteObject(f);
        fontCache = null;
    }

    private HFONT getFont(float px, bool bold, string family) @trusted
    {
        const int ipx = max(8, cast(int) (px + 0.5f));
        const ulong key = (cast(ulong) ipx << 1) | (bold ? 1UL : 0UL) ^ (cast(ulong) family.length << 24);
        if (auto p = key in fontCache)
            return *p;
        const face = family.length ? family : "Segoe UI";
        auto hf = CreateFontW(
            -ipx, 0, 0, 0,
            bold ? 700 : 400,
            0, 0, 0,
            DEFAULT_CHARSET, OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS,
            CLEARTYPE_NATURAL_QUALITY_, DEFAULT_PITCH | FF_DONTCARE,
            face.toUTF16z
        );
        fontCache[key] = hf;
        return hf;
    }

    private void pushClip(int x0, int y0, int x1, int y1) @trusted nothrow
    {
        auto c = RasterClip(max(0, x0), max(0, y0), min(cast(int) width, x1), min(cast(int) height, y1));
        if (clipDepth > 0)
        {
            const prev = clipStack[clipDepth - 1];
            c.x0 = max(c.x0, prev.x0);
            c.y0 = max(c.y0, prev.y0);
            c.x1 = min(c.x1, prev.x1);
            c.y1 = min(c.y1, prev.y1);
        }
        if (clipDepth < clipStack.length)
            clipStack[clipDepth++] = c;
    }

    override void present(ref DisplayList list, uint w, uint h) @trusted
    {
        if (w != width || h != height || bits is null)
            resize(w, h);
        if (bits is null || memDc is null)
            return;

        clipDepth = 0;
        path.begin();
        pushClip(0, 0, cast(int) width, cast(int) height);
        applyDuiRasterPolicy(list.renderPolicy);
        auto surf = PixelSurface(cast(ubyte*) bits, width, height, width * 4, true, clipStack[0]); // BGRA!
        const bg = list.hasClearColor ? list.clearColor : clearColor;
        clearSurface(surf, bg.r, bg.g, bg.b, 255);

        SetBkMode(memDc, TRANSPARENT);
        foreach (ref cmd; list.cmds)
        {
            surf.clip = clipDepth ? clipStack[clipDepth - 1] : RasterClip(0, 0, cast(int) width, cast(int) height);
            final switch (cmd.op)
            {
            case DrawOp.FillRect:
                fillRectRaster(surf, cmd.x, cmd.y, cmd.w, cmd.h, cmd.color.r, cmd.color.g, cmd.color.b, cmd.color.a);
                break;
            case DrawOp.StrokeRect:
                strokeRoundedRectRaster(surf, cmd.x, cmd.y, cmd.w, cmd.h, cmd.cornerRadius,
                    cmd.param > 0 ? cmd.param : 1f, cmd.color.r, cmd.color.g, cmd.color.b, cmd.color.a,
                    false, 0, 0, 0, 0, 0);
                break;
            case DrawOp.FillRoundedRect:
                fillRoundedRectRaster(surf, cmd.x, cmd.y, cmd.w, cmd.h, cmd.param,
                    cmd.color.r, cmd.color.g, cmd.color.b, cmd.color.a, false, 0, 0, 0, 0, 0);
                break;
            case DrawOp.FillCircle:
                fillCircleRaster(surf, cmd.x, cmd.y, cmd.param, cmd.color.r, cmd.color.g, cmd.color.b, cmd.color.a);
                break;
            case DrawOp.StrokeCircle:
                strokeCircleRaster(surf, cmd.x, cmd.y, cmd.w, cmd.param > 0 ? cmd.param : 1f,
                    cmd.color.r, cmd.color.g, cmd.color.b, cmd.color.a);
                break;
            case DrawOp.Line:
                strokeLineRaster(surf, cmd.x, cmd.y, cmd.w, cmd.h, cmd.param > 0 ? cmd.param : 1f,
                    cmd.color.r, cmd.color.g, cmd.color.b, cmd.color.a, cmd.roundCap);
                break;
            case DrawOp.TextRun:
                if (cmd.text.length)
                {
                    auto hf = getFont(cmd.fontSize, cmd.bold, cmd.fontFamily.idup);
                    auto prevF = SelectObject(memDc, hf);
                    SetTextColor(memDc, RGB(cmd.color.r, cmd.color.g, cmd.color.b));
                    const wtxt = toUTF16(cmd.text);
                    const c = surf.clip;
                    RECT rc = RECT(c.x0, c.y0, c.x1, c.y1);
                    const int ty = cast(int) (cmd.y - cmd.fontSize * 0.92f);
                    ExtTextOutW(memDc, cast(int) cmd.x, ty, ETO_CLIPPED, &rc, wtxt.ptr, cast(UINT) wtxt.length, null);
                    SelectObject(memDc, prevF);
                }
                break;
            case DrawOp.ClipPush:
                pushClip(cast(int) cmd.x, cast(int) cmd.y, cast(int) (cmd.x + cmd.w), cast(int) (cmd.y + cmd.h));
                break;
            case DrawOp.ClipPop:
                if (clipDepth > 1) clipDepth--;
                break;
            case DrawOp.PathBegin:
                path.begin();
                break;
            case DrawOp.PathMoveTo:
                path.moveTo(cmd.x, cmd.y);
                break;
            case DrawOp.PathLineTo:
                path.lineTo(cmd.x, cmd.y);
                break;
            case DrawOp.PathQuadTo:
                path.quadTo(cmd.c1x, cmd.c1y, cmd.x, cmd.y);
                break;
            case DrawOp.PathCubicTo:
                path.cubicTo(cmd.c1x, cmd.c1y, cmd.c2x, cmd.c2y, cmd.x, cmd.y);
                break;
            case DrawOp.PathClose:
                path.close();
                break;
            case DrawOp.PathFill:
                path.fill(surf, cmd.color.r, cmd.color.g, cmd.color.b, cmd.color.a);
                break;
            case DrawOp.PathStroke:
                path.stroke(surf, cmd.param > 0 ? cmd.param : 1f,
                    cmd.color.r, cmd.color.g, cmd.color.b, cmd.color.a, cmd.roundCap);
                break;
            case DrawOp.ImageBlit:
                blitRgba(cmd, surf.clip);
                break;
            case DrawOp.GlassRegion:
                fillRoundedRectRaster(surf, cmd.x, cmd.y, cmd.w, cmd.h, cmd.cornerRadius,
                    cmd.color.r, cmd.color.g, cmd.color.b, cmd.color.a, false, 0, 0, 0, 0, 0);
                if (cmd.color2.a > 0)
                    strokeRoundedRectRaster(surf, cmd.x, cmd.y, cmd.w, cmd.h, cmd.cornerRadius, 1f,
                        cmd.color2.r, cmd.color2.g, cmd.color2.b, cmd.color2.a, false, 0, 0, 0, 0, 0);
                break;
            }
        }
        GdiFlush();
    }

    /// Blits straight RGBA8 pixels onto the BGRA DIB buffer with clipping & alpha blending.
    private void blitRgba(const ref DrawCmd cmd, const RasterClip clip) @trusted nothrow
    {
        if (bits is null || cmd.srcW == 0 || cmd.srcH == 0 || cmd.w <= 0f || cmd.h <= 0f)
            return;
        const size_t needed = cast(size_t) cmd.srcW * cast(size_t) cmd.srcH * 4;
        if (cmd.pixels.length < needed)
            return;

        const int dx0 = max(clip.x0, cast(int) cmd.x);
        const int dy0 = max(clip.y0, cast(int) cmd.y);
        const int dx1 = min(clip.x1, cast(int) (cmd.x + cmd.w));
        const int dy1 = min(clip.y1, cast(int) (cmd.y + cmd.h));
        if (dx0 >= dx1 || dy0 >= dy1)
            return;

        const float scaleX = cast(float) cmd.srcW / cmd.w;
        const float scaleY = cast(float) cmd.srcH / cmd.h;
        const float cmdAlpha = clamp(cmd.alpha, 0f, 1f);
        const ubyte* src = cmd.pixels.ptr;
        const int dstStride = cast(int) width;

        for (int dy = dy0; dy < dy1; dy++)
        {
            const int sy = clamp(cast(int) ((dy - cmd.y) * scaleY), 0, cast(int) cmd.srcH - 1);
            const size_t srcRow = cast(size_t) sy * cast(size_t) cmd.srcW * 4;
            uint* dstRow = bits + cast(size_t) dy * dstStride;
            for (int dx = dx0; dx < dx1; dx++)
            {
                const int sx = clamp(cast(int) ((dx - cmd.x) * scaleX), 0, cast(int) cmd.srcW - 1);
                const size_t si = srcRow + cast(size_t) sx * 4;
                const ubyte r = src[si];
                const ubyte g = src[si + 1];
                const ubyte b = src[si + 2];
                const float a = (cast(float) src[si + 3] / 255.0f) * cmdAlpha;
                if (a >= 0.996f)
                {
                    dstRow[dx] = (255u << 24) | (cast(uint) r << 16) | (cast(uint) g << 8) | cast(uint) b;
                }
                else if (a > 0.004f)
                {
                    const uint dp = dstRow[dx];
                    const float inv = 1.0f - a;
                    const uint outR = cast(uint) (r * a + ((dp >> 16) & 0xFF) * inv);
                    const uint outG = cast(uint) (g * a + ((dp >> 8) & 0xFF) * inv);
                    const uint outB = cast(uint) (b * a + (dp & 0xFF) * inv);
                    dstRow[dx] = (255u << 24) | (outR << 16) | (outG << 8) | outB;
                }
            }
        }
    }

    void blitTo(HDC targetDc) @trusted nothrow
    {
        if (memDc !is null && width > 0 && height > 0)
            BitBlt(targetDc, 0, 0, width, height, memDc, 0, 0, SRCCOPY);
    }
}

private void presentMeditationWhatsNewWindow(MeditationState state, void* parentHwnd) @trusted
{
    state.pendingWhatsNew = false;
    WhatsNewActions acts;
    acts.onOpenUrl = (string url) @safe {
        if (state.onOpenUrl !is null)
            state.onOpenUrl(url);
    };
    acts.onOpenSetting = (string) @safe {
        state.settingsTab = 0;
        state.activeView = ActiveView.settings;
        state.app.requestRebuild();
    };
    showWhatsNewWindow(parentHwnd, "Meditation", meditationVersion,
        toWhatsNewReleases(meditationChangelogReleases), acts, state.isDark);
}

private __gshared MeditationWin32Host gActiveHost;

final class MeditationWin32Host
{
    MeditationState state;
    MeditationGdiBackend backend;
    ResidentPipeServer pipeServer;
    HWND hwnd;
    HICON appIcon;
    float dpiScale = 1.0f;
    bool trayAdded;
    bool hiddenWarm;

    private Mutex _ipcMutex;
    private OpenRequest[] _ipcQueue;

    this(MeditationState st) @trusted
    {
        state = st;
        backend = new MeditationGdiBackend();
        _ipcMutex = new Mutex();
    }

    int run(bool startHiddenDaemon) @trusted
    {
        enableDpiAwareness();
        loadBundledFonts();
        gActiveHost = this;

        WNDCLASSEXW wc;
        wc.cbSize = WNDCLASSEXW.sizeof;
        wc.style = CS_HREDRAW | CS_VREDRAW;
        wc.lpfnWndProc = &wndProc;
        wc.hInstance = GetModuleHandleW(null);
        wc.hCursor = LoadCursorW(null, IDC_ARROW);
        wc.lpszClassName = "MeditationEditorWindow"w.ptr;
        wc.hIcon = loadIcon();
        wc.hIconSm = wc.hIcon;
        RegisterClassExW(&wc);

        hwnd = CreateWindowExW(
            0, wc.lpszClassName, "Meditation"w.ptr,
            WS_OVERLAPPEDWINDOW,
            CW_USEDEFAULT, CW_USEDEFAULT, 1180, 780,
            null, null, wc.hInstance, null
        );
        if (hwnd is null)
            return 1;

        backend.hwnd = hwnd;
        updateDpi();
        state.chromeMode = WindowChromeMode.native_;
        state.app.dew.backend = backend;
        state.app.dew.contentScale = ScaleFactor(dpiScale, dpiScale);
        state.app.dew.setUserZoom(state.settings.userZoom);
        state.app.theme.reset(state.isDark ? ThemeMode.dark : ThemeMode.light);
        state.app.init((ref UiBuilder ui) @trusted => state.buildRoot(ui));
        state.onThemeChanged = (bool dark) @trusted { applyDwmDark(hwnd, dark); };
        state.onRequestHideToTray = () @trusted { hideToTray(); };
        state.onRequestQuit = () @trusted { DestroyWindow(hwnd); };
        state.onOpenUrl = (string url) @trusted {
            ShellExecuteW(null, "open"w.ptr, url.toUTF16z, null, null, SW_SHOWNORMAL);
        };
        applyDwmDark(hwnd, state.isDark);

        // Start Named Pipe resident server so subsequent `meditation <file>` launches hand off in <15ms.
        pipeServer = new ResidentPipeServer((OpenRequest req) @trusted {
            synchronized (_ipcMutex)
                _ipcQueue ~= req;
            if (hwnd !is null)
                PostMessageW(hwnd, WM_APP_IPC, 0, 0);
        });
        pipeServer.start();

        if (startHiddenDaemon)
        {
            addTrayIcon();
            hiddenWarm = true;
            ShowWindow(hwnd, SW_HIDE);
        }
        else
        {
            if (state.settings.keepWarmInBackground)
                addTrayIcon();
            ShowWindow(hwnd, SW_SHOW);
            UpdateWindow(hwnd);
            state.onShowWhatsNew = () @trusted { presentMeditationWhatsNewWindow(state, cast(void*) hwnd); };
            if (state.pendingWhatsNew)
                presentMeditationWhatsNewWindow(state, cast(void*) hwnd);
        }

        MSG msg;
        while (GetMessageW(&msg, null, 0, 0) > 0)
        {
            TranslateMessage(&msg);
            DispatchMessageW(&msg);
        }
        pipeServer.stop();
        removeTrayIcon();
        backend.dispose();
        return cast(int) msg.wParam;
    }

    private HICON loadIcon() @trusted
    {
        try
        {
            const exeDir = dirName(thisExePath());
            foreach (p; [buildPath(exeDir, "meditation.ico"), buildPath("assets", "icons", "meditation.ico")])
            {
                if (exists(p))
                {
                    appIcon = cast(HICON) LoadImageW(null, p.toUTF16z, IMAGE_ICON_, 0, 0, LR_LOADFROMFILE_ | LR_DEFAULTSIZE_);
                    if (appIcon !is null)
                        return appIcon;
                }
            }
        }
        catch (Exception) {}
        return LoadIconW(null, IDI_APPLICATION);
    }

    private void addTrayIcon() @trusted nothrow
    {
        if (trayAdded || hwnd is null) return;
        NOTIFYICONDATAW_ nid;
        nid.cbSize = NOTIFYICONDATAW_.sizeof;
        nid.hWnd = hwnd;
        nid.uID = 1;
        nid.uFlags = NIF_MESSAGE_ | NIF_ICON_ | NIF_TIP_;
        nid.uCallbackMessage = WM_APP_TRAY;
        nid.hIcon = appIcon;
        enum tip = "Meditation (warm resident)"w;
        nid.szTip[0 .. tip.length] = tip[];
        Shell_NotifyIconW(NIM_ADD_, &nid);
        trayAdded = true;
    }

    private void removeTrayIcon() @trusted nothrow
    {
        if (!trayAdded || hwnd is null) return;
        NOTIFYICONDATAW_ nid;
        nid.cbSize = NOTIFYICONDATAW_.sizeof;
        nid.hWnd = hwnd;
        nid.uID = 1;
        Shell_NotifyIconW(NIM_DELETE_, &nid);
        trayAdded = false;
    }

    private void hideToTray() @trusted nothrow
    {
        addTrayIcon();
        hiddenWarm = true;
        ShowWindow(hwnd, SW_HIDE);
    }

    private void showAndFocus() @trusted nothrow
    {
        hiddenWarm = false;
        ShowWindow(hwnd, SW_RESTORE);
        ShowWindow(hwnd, SW_SHOW);
        SetForegroundWindow(hwnd);
        InvalidateRect(hwnd, null, FALSE);
    }

    private void updateDpi() @trusted nothrow
    {
        auto u = GetModuleHandleW("user32.dll"w.ptr);
        if (u !is null)
        {
            auto fn = cast(GetDpiForWindowFn) GetProcAddress(u, "GetDpiForWindow");
            if (fn !is null)
            {
                const d = fn(hwnd);
                if (d >= 72)
                    dpiScale = cast(float) d / 96.0f;
            }
        }
    }

    private float effScale() const @safe @nogc pure nothrow
    {
        return max(0.5f, dpiScale * state.settings.userZoom);
    }

    private void drainIpc() @trusted
    {
        OpenRequest[] items;
        synchronized (_ipcMutex)
        {
            items = _ipcQueue;
            _ipcQueue = null;
        }
        foreach (req; items)
        {
            if (req.cmd == "quit")
            {
                DestroyWindow(hwnd);
                return;
            }
            if (req.path.length)
                state.openDocument(req.path, req.preview, req.line);
            showAndFocus();
        }
    }

    private void renderFrame() @trusted
    {
        RECT rc;
        GetClientRect(hwnd, &rc);
        const uint pw = max(1u, cast(uint) (rc.right - rc.left));
        const uint ph = max(1u, cast(uint) (rc.bottom - rc.top));
        const float eff = effScale();
        const float lw = cast(float) pw / eff;
        const float lh = cast(float) ph / eff;
        state.app.dew.contentScale = ScaleFactor(dpiScale, dpiScale);
        state.app.dew.setUserZoom(state.settings.userZoom);
        state.app.dew.resize(lw, lh);
        state.app.rebuild();
        layoutTree(state.app.dew.ui.store, state.app.dew.root, lw, lh);
        state.app.markLayoutValid();
        backend.clearColor = state.isDark ? ColorRgba.rgb(17, 20, 29) : ColorRgba.rgb(250, 251, 253);
        state.app.frame(0);
    }

    private LRESULT handle(HWND h, UINT msg, WPARAM wp, LPARAM lp) @trusted
    {
        if (hwnd is null)
            hwnd = h;
        switch (msg)
        {
        case WM_APP_IPC:
            drainIpc();
            return 0;
        case WM_APP_TRAY:
            if (LOWORD(lp) == WM_LBUTTONDBLCLK)
            {
                showAndFocus();
                return 0;
            }
            if (LOWORD(lp) == WM_RBUTTONUP)
            {
                HMENU m = CreatePopupMenu();
                AppendMenuW(m, MF_STRING_, CMD_TRAY_SHOW, "Open Meditation"w.ptr);
                AppendMenuW(m, MF_SEPARATOR_, 0, null);
                AppendMenuW(m, MF_STRING_, CMD_TRAY_QUIT, "Quit"w.ptr);
                POINT pt;
                GetCursorPos(&pt);
                SetForegroundWindow(hwnd);
                auto cmd = TrackPopupMenu(m, TPM_RETURNCMD_ | TPM_RIGHTBUTTON_, pt.x, pt.y, 0, hwnd, null);
                DestroyMenu(m);
                if (cmd == CMD_TRAY_SHOW) showAndFocus();
                else if (cmd == CMD_TRAY_QUIT) DestroyWindow(hwnd);
                return 0;
            }
            break;
        case WM_CLOSE:
            if (state.settings.keepWarmInBackground && !hiddenWarm)
            {
                hideToTray();
                return 0;
            }
            DestroyWindow(hwnd);
            return 0;
        case WM_DPICHANGED_:
            {
                const newDpi = HIWORD(wp);
                if (newDpi >= 72)
                    dpiScale = cast(float) newDpi / 96.0f;
                auto suggested = cast(RECT*) lp;
                if (suggested !is null)
                    SetWindowPos(hwnd, null, suggested.left, suggested.top,
                        suggested.right - suggested.left, suggested.bottom - suggested.top, SWP_NOZORDER);
                InvalidateRect(hwnd, null, FALSE);
                return 0;
            }
        case WM_DISPLAYCHANGE_:
            backend.releaseSurface();
            InvalidateRect(hwnd, null, FALSE);
            return 0;
        case WM_ERASEBKGND:
            return 1;
        case WM_SIZE:
            InvalidateRect(hwnd, null, FALSE);
            return 0;
        case WM_PAINT:
            {
                if (backend is null || backend.hwnd is null)
                    return DefWindowProcW(h, msg, wp, lp);
                PAINTSTRUCT ps;
                HDC dc = BeginPaint(h, &ps);
                renderFrame();
                backend.blitTo(dc);
                EndPaint(h, &ps);
                return 0;
            }
        case WM_SETCURSOR:
            if (LOWORD(lp) == HTCLIENT)
            {
                POINT pt;
                GetCursorPos(&pt);
                ScreenToClient(hwnd, &pt);
                const eff = effScale();
                LPCWSTR cur = IDC_ARROW;
                final switch (state.app.hoveredCursor(pt.x / eff, pt.y / eff))
                {
                case CursorShape.Default: cur = IDC_ARROW; break;
                case CursorShape.IBeam: cur = IDC_IBEAM; break;
                case CursorShape.Pointer:
                case CursorShape.Grab:
                case CursorShape.Grabbing: cur = IDC_HAND; break;
                case CursorShape.ResizeEW: cur = IDC_SIZEWE; break;
                case CursorShape.ResizeNS:
                case CursorShape.ScrollNS:
                case CursorShape.ScrollN:
                case CursorShape.ScrollS: cur = IDC_SIZENS; break;
                case CursorShape.ScrollAll: cur = cast(LPCWSTR) 32646; break;
                }
                SetCursor(LoadCursorW(null, cur));
                return 1;
            }
            break;
        case WM_MOUSEMOVE:
            {
                const eff = effScale();
                const x = cast(short) LOWORD(lp) / eff;
                const y = cast(short) HIWORD(lp) / eff;
                state.app.pointer(mouseMove(x, y));
                InvalidateRect(hwnd, null, FALSE);
                return 0;
            }
        case WM_MOUSEWHEEL:
            {
                const ctrl = (GetKeyState(VK_CONTROL) & 0x8000) != 0;
                const delta = cast(short) HIWORD(wp) / 120.0f;
                if (ctrl)
                    state.setZoom(state.settings.userZoom + (delta > 0 ? 0.1f : -0.1f));
                else
                    state.scrollBy(delta > 0 ? -3 : 3);
                InvalidateRect(hwnd, null, FALSE);
                return 0;
            }
        case WM_LBUTTONDOWN:
            {
                const eff = effScale();
                const x = cast(short) LOWORD(lp) / eff;
                const y = cast(short) HIWORD(lp) / eff;
                state.app.pointer(mouseDown(x, y));
                InvalidateRect(hwnd, null, FALSE);
                return 0;
            }
        case WM_LBUTTONUP:
            {
                const eff = effScale();
                const x = cast(short) LOWORD(lp) / eff;
                const y = cast(short) HIWORD(lp) / eff;
                state.app.pointer(mouseUp(x, y));
                InvalidateRect(hwnd, null, FALSE);
                return 0;
            }
        case WM_KEYDOWN:
        case WM_SYSKEYDOWN:
            {
                KeyEvent ev;
                ev.phase = KeyPhase.Down;
                ev.ctrl = (GetKeyState(VK_CONTROL) & 0x8000) != 0;
                ev.shift = (GetKeyState(VK_SHIFT) & 0x8000) != 0;
                ev.alt = (GetKeyState(VK_MENU) & 0x8000) != 0;
                ev.key = mapKey(wp);
                if (ev.key.length && state.handleKey(ev))
                {
                    InvalidateRect(hwnd, null, FALSE);
                    return 0;
                }
                if (ev.key.length && state.app.key(ev))
                {
                    InvalidateRect(hwnd, null, FALSE);
                    return 0;
                }
                break;
            }
        case WM_CHAR:
            {
                const ctrl = (GetKeyState(VK_CONTROL) & 0x8000) != 0;
                const alt = (GetKeyState(VK_MENU) & 0x8000) != 0;
                if (ctrl || alt)
                    return 0;
                const ch = cast(dchar) wp;
                if (ch >= 32 && ch != 127)
                {
                    const txt = to!string(ch);
                    if (!state.handleTextInput(txt))
                        state.app.textInput(textInput(txt));
                    InvalidateRect(hwnd, null, FALSE);
                    return 0;
                }
                break;
            }
        case WM_DESTROY:
            PostQuitMessage(0);
            return 0;
        default:
            break;
        }
        return DefWindowProcW(h, msg, wp, lp);
    }

    private static string mapKey(WPARAM wp) @safe pure nothrow
    {
        switch (wp)
        {
        case VK_LEFT: return "ArrowLeft";
        case VK_RIGHT: return "ArrowRight";
        case VK_UP: return "ArrowUp";
        case VK_DOWN: return "ArrowDown";
        case VK_HOME: return "Home";
        case VK_END: return "End";
        case VK_PRIOR: return "PageUp";
        case VK_NEXT: return "PageDown";
        case VK_BACK: return "Backspace";
        case VK_DELETE: return "Delete";
        case VK_RETURN: return "Enter";
        case VK_TAB: return "Tab";
        case VK_ESCAPE: return "Escape";
        case VK_F10: return "F10";
        case 0xBB: case VK_ADD: return "=";
        case 0xBD: case VK_SUBTRACT: return "-";
        case 0xBC: return ",";
        case '0': return "0";
        default:
            if (wp >= 'A' && wp <= 'Z')
            {
                static immutable string[26] letters = [
                    "A","B","C","D","E","F","G","H","I","J","K","L","M",
                    "N","O","P","Q","R","S","T","U","V","W","X","Y","Z"
                ];
                return letters[wp - 'A'];
            }
            return null;
        }
    }
}

private extern (Windows) LRESULT wndProc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) nothrow
{
    try
    {
        if (gActiveHost !is null)
            return gActiveHost.handle(hwnd, msg, wp, lp);
    }
    catch (Throwable)
    {
    }
    return DefWindowProcW(hwnd, msg, wp, lp);
}
