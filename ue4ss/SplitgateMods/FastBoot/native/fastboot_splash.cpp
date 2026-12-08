// ============================================================================
// FastBoot Native Splash Overlay (fastboot_splash.cpp)
// Target: Splitgate 2 / Splitgate: Arena Reloaded (PortalWars2-Win64-Shipping)
//
// Loaded via Lua `package.loadlib(".../fastboot_splash.dll", "<export>")`
// with ZERO UE4SS C++ SDK / Lua ABI coupling (never touches lua_State*).
//
// Displays the loading image immediately over the black UE5 startup window
// using a non-activating Win32 layered window + GDI+, tracking the game
// window's bounds and fading out smoothly once Main Menu is reached.
//
// Build (MSVC x64 Developer Command Prompt):
//   cl /nologo /O2 /MT /EHsc /std:c++17 /LD /DNDEBUG fastboot_splash.cpp ^
//      user32.lib gdi32.lib gdiplus.lib /Fe:..\fastboot_splash.dll
// ============================================================================

#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>
#include <process.h>
#include <objidl.h>
#include <gdiplus.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <filesystem>
#include <mutex>
#include <string>
#include <vector>

namespace fs = std::filesystem;

namespace {

HMODULE g_hModule = nullptr;
std::mutex g_mutex;
HANDLE g_hThread = nullptr;
std::atomic<bool> g_running{false};
std::atomic<bool> g_stopRequested{false};
std::atomic<bool> g_spinnerEnabled{true};
std::atomic<DWORD> g_timeoutMs{15000};

constexpr UINT WM_APP_FADE_CLOSE = WM_APP + 1;
constexpr int kMaxSpinnerPx = 72;
std::atomic<HWND> g_splashHwnd{nullptr};

std::wstring GetModuleDirW() {
    wchar_t buf[MAX_PATH * 4] = {};
    DWORD len = GetModuleFileNameW(g_hModule, buf, static_cast<DWORD>(sizeof(buf) / sizeof(buf[0])));
    if (len == 0 || len >= static_cast<DWORD>(sizeof(buf) / sizeof(buf[0]))) return L".";
    fs::path p(std::wstring(buf, len));
    return p.parent_path().wstring();
}

std::wstring FindSplashImagePathW() {
    std::wstring modDir = GetModuleDirW(); // .../SplitgateMods/FastBoot
    fs::path fastBootDir(modDir);
    fs::path modsRoot = fastBootDir.parent_path();

    // 1. Check FastBoot/splash.{png,jpg,jpeg}
    for (const wchar_t* name : {L"splash.png", L"splash.jpg", L"splash.jpeg"}) {
        fs::path cand = fastBootDir / name;
        std::error_code ec;
        if (fs::is_regular_file(cand, ec)) return cand.wstring();
    }

    // 2. Check LoadingScreen/loading/loading.{png,jpg,jpeg} or first image in LoadingScreen/loading/
    fs::path loadingDir = modsRoot / L"LoadingScreen" / L"loading";
    for (const wchar_t* name : {L"loading.png", L"loading.jpg", L"loading.jpeg"}) {
        fs::path cand = loadingDir / name;
        std::error_code ec;
        if (fs::is_regular_file(cand, ec)) return cand.wstring();
    }
    std::error_code ec;
    if (fs::is_directory(loadingDir, ec)) {
        for (const auto& entry : fs::directory_iterator(loadingDir, ec)) {
            if (!entry.is_regular_file(ec)) continue;
            auto ext = entry.path().extension().wstring();
            std::transform(ext.begin(), ext.end(), ext.begin(), ::towlower);
            if (ext == L".png" || ext == L".jpg" || ext == L".jpeg") {
                return entry.path().wstring();
            }
        }
    }

    // 3. Check LoadingScreen/loading.{png,jpg,jpeg}
    fs::path lsRoot = modsRoot / L"LoadingScreen";
    for (const wchar_t* name : {L"loading.png", L"loading.jpg", L"loading.jpeg"}) {
        fs::path cand = lsRoot / name;
        if (fs::is_regular_file(cand, ec)) return cand.wstring();
    }

    return L"";
}

std::wstring FindSpinnerImagePathW() {
    fs::path fastBootDir(GetModuleDirW());
    std::error_code ec;
    for (const wchar_t* name : {L"spinner.png", L"spinner.jpg", L"spinner.jpeg"}) {
        fs::path cand = fastBootDir / name;
        if (fs::is_regular_file(cand, ec)) return cand.wstring();
    }
    return L"";
}

struct FindGameWindowCtx {
    DWORD pid = 0;
    HWND best = nullptr;
};

BOOL CALLBACK EnumGameWindowsProc(HWND hwnd, LPARAM lParam) {
    auto* ctx = reinterpret_cast<FindGameWindowCtx*>(lParam);
    DWORD pid = 0;
    GetWindowThreadProcessId(hwnd, &pid);
    if (pid != ctx->pid) return TRUE;
    if (hwnd == g_splashHwnd.load()) return TRUE;
    if (!IsWindowVisible(hwnd)) return TRUE;

    LONG_PTR exStyle = GetWindowLongPtrW(hwnd, GWL_EXSTYLE);
    if (exStyle & WS_EX_TOOLWINDOW) return TRUE;

    RECT rc{};
    if (GetWindowRect(hwnd, &rc)) {
        int w = rc.right - rc.left;
        int h = rc.bottom - rc.top;
        if (w >= 320 && h >= 200) {
            ctx->best = hwnd;
            return FALSE;
        }
    }
    return TRUE;
}

HWND FindGameWindow() {
    FindGameWindowCtx ctx;
    ctx.pid = GetCurrentProcessId();
    EnumWindows(EnumGameWindowsProc, reinterpret_cast<LPARAM>(&ctx));
    return ctx.best;
}

struct SplashState {
    Gdiplus::Image* image = nullptr;
    Gdiplus::Image* spinnerImage = nullptr;
    HDC bgDC = nullptr;
    HBITMAP bgBmp = nullptr;
    HGDIOBJ oldBgBmp = nullptr;
    int bgW = 0;
    int bgH = 0;
    HDC spinDC = nullptr;
    HBITMAP spinBmp = nullptr;
    HGDIOBJ oldSpinBmp = nullptr;
    HWND cachedGameHwnd = nullptr;
    std::chrono::steady_clock::time_point lastSpinTick{};
    float spinnerAngle = 0.0f;
    bool fadingOut = false;
    BYTE alpha = 255;
    RECT lastRc{0, 0, 0, 0};
    bool visible = true;
};

RECT GetSpinnerRect(int cw, int ch) {
    int sz = std::clamp(static_cast<int>(ch * 0.042f), 36, kMaxSpinnerPx);
    int margin = std::clamp(static_cast<int>(ch * 0.035f), 24, 56);
    return RECT{ cw - margin - sz, ch - margin - sz, cw - margin, ch - margin };
}

void EnsureBackgroundCache(HDC hdc, int cw, int ch, SplashState* state) {
    if (!state || cw <= 0 || ch <= 0) return;
    if (state->bgDC && state->bgBmp && state->bgW == cw && state->bgH == ch) return;

    if (state->bgDC && state->oldBgBmp) {
        SelectObject(state->bgDC, state->oldBgBmp);
        state->oldBgBmp = nullptr;
    }
    if (state->bgBmp) {
        DeleteObject(state->bgBmp);
        state->bgBmp = nullptr;
    }
    if (!state->bgDC) {
        state->bgDC = CreateCompatibleDC(hdc);
    }
    if (!state->bgDC) return;

    state->bgBmp = CreateCompatibleBitmap(hdc, cw, ch);
    if (!state->bgBmp) return;
    state->oldBgBmp = SelectObject(state->bgDC, state->bgBmp);
    {
        Gdiplus::Graphics g(state->bgDC);
        g.SetInterpolationMode(Gdiplus::InterpolationModeHighQualityBicubic);
        g.SetSmoothingMode(Gdiplus::SmoothingModeHighQuality);
        g.Clear(Gdiplus::Color(255, 0, 0, 0));

        if (state->image && state->image->GetWidth() > 0 && state->image->GetHeight() > 0) {
            double iw = static_cast<double>(state->image->GetWidth());
            double ih = static_cast<double>(state->image->GetHeight());
            double scale = std::max(static_cast<double>(cw) / iw, static_cast<double>(ch) / ih);
            int dw = static_cast<int>(iw * scale + 0.5);
            int dh = static_cast<int>(ih * scale + 0.5);
            int dx = (cw - dw) / 2;
            int dy = (ch - dh) / 2;
            g.DrawImage(state->image, dx, dy, dw, dh);
        }
    }
    state->bgW = cw;
    state->bgH = ch;
}

void EnsureSpinnerScratch(HDC hdc, SplashState* state) {
    if (!state) return;
    if (!state->spinDC) {
        state->spinDC = CreateCompatibleDC(hdc);
    }
    if (!state->spinBmp && state->spinDC) {
        state->spinBmp = CreateCompatibleBitmap(hdc, kMaxSpinnerPx, kMaxSpinnerPx);
        if (state->spinBmp) {
            state->oldSpinBmp = SelectObject(state->spinDC, state->spinBmp);
        }
    }
}

void PaintSplash(HWND /*hwnd*/, HDC hdc, const RECT& clientRc, const RECT& dirtyRc, SplashState* state) {
    int cw = clientRc.right - clientRc.left;
    int ch = clientRc.bottom - clientRc.top;
    if (cw <= 0 || ch <= 0 || !state) return;

    EnsureBackgroundCache(hdc, cw, ch, state);
    if (!state->bgDC || !state->bgBmp) return;

    RECT rc{};
    if (!IntersectRect(&rc, &clientRc, &dirtyRc)) {
        rc = clientRc;
    }

    if (!g_spinnerEnabled.load(std::memory_order_relaxed)) {
        BitBlt(hdc, rc.left, rc.top, rc.right - rc.left, rc.bottom - rc.top,
               state->bgDC, rc.left, rc.top, SRCCOPY);
        return;
    }

    RECT spRc = GetSpinnerRect(cw, ch);
    int spW = spRc.right - spRc.left;
    int spH = spRc.bottom - spRc.top;

    // Fast path: spinner timer only invalidates spRc -> skip full-screen blit completely.
    const bool spinnerOnly =
        (rc.left >= spRc.left && rc.top >= spRc.top &&
         rc.right <= spRc.right && rc.bottom <= spRc.bottom);
    if (!spinnerOnly) {
        BitBlt(hdc, rc.left, rc.top, rc.right - rc.left, rc.bottom - rc.top,
               state->bgDC, rc.left, rc.top, SRCCOPY);
    }

    RECT inter{};
    if (IntersectRect(&inter, &rc, &spRc) &&
        spW > 0 && spH > 0 && spW <= kMaxSpinnerPx && spH <= kMaxSpinnerPx) {
        EnsureSpinnerScratch(hdc, state);
        if (state->spinDC && state->spinBmp) {
            BitBlt(state->spinDC, 0, 0, spW, spH, state->bgDC, spRc.left, spRc.top, SRCCOPY);
            {
                Gdiplus::Graphics g(state->spinDC);
                g.SetInterpolationMode(Gdiplus::InterpolationModeHighQualityBicubic);
                g.SetSmoothingMode(Gdiplus::SmoothingModeHighQuality);
                g.TranslateTransform(spW * 0.5f, spH * 0.5f);
                g.RotateTransform(state->spinnerAngle);

                if (state->spinnerImage && state->spinnerImage->GetWidth() > 0) {
                    g.DrawImage(state->spinnerImage, -spW * 0.5f, -spH * 0.5f,
                        static_cast<Gdiplus::REAL>(spW), static_cast<Gdiplus::REAL>(spH));
                } else {
                    Gdiplus::Pen pen(Gdiplus::Color(255, 255, 255, 255), std::max(3.0f, spW * 0.14f));
                    float r = spW * 0.36f;
                    g.DrawArc(&pen, -r, -r, r * 2.0f, r * 2.0f, -65.0f, 270.0f);
                }
            }
            BitBlt(hdc, spRc.left, spRc.top, spW, spH, state->spinDC, 0, 0, SRCCOPY);
        }
    }
}

LRESULT CALLBACK SplashWndProc(HWND hwnd, UINT msg, WPARAM wParam, LPARAM lParam) {
    auto* state = reinterpret_cast<SplashState*>(GetWindowLongPtrW(hwnd, GWLP_USERDATA));

    switch (msg) {
    case WM_ERASEBKGND:
        return 1;

    case WM_PAINT: {
        PAINTSTRUCT ps{};
        HDC hdc = BeginPaint(hwnd, &ps);
        RECT rc{};
        GetClientRect(hwnd, &rc);
        PaintSplash(hwnd, hdc, rc, ps.rcPaint, state);
        EndPaint(hwnd, &ps);
        return 0;
    }

    case WM_APP_FADE_CLOSE:
        if (state && !state->fadingOut) {
            state->fadingOut = true;
            SetTimer(hwnd, 2, 16, nullptr);
        } else if (!state) {
            DestroyWindow(hwnd);
        }
        return 0;

    case WM_TIMER:
        if (wParam == 1) {
            if (g_stopRequested.load(std::memory_order_acquire)) {
                SendMessageW(hwnd, WM_APP_FADE_CLOSE, 0, 0);
                return 0;
            }
            if (state) {
                HWND gameHwnd = state->cachedGameHwnd;
                if (!gameHwnd || !IsWindow(gameHwnd) || !IsWindowVisible(gameHwnd)) {
                    gameHwnd = FindGameWindow();
                    state->cachedGameHwnd = gameHwnd;
                }
                if (gameHwnd) {
                    if (IsIconic(gameHwnd)) {
                        if (state->visible) {
                            ShowWindow(hwnd, SW_HIDE);
                            state->visible = false;
                        }
                    } else {
                        HWND fg = GetForegroundWindow();
                        DWORD fgPid = 0;
                        if (fg) GetWindowThreadProcessId(fg, &fgPid);
                        // Only treat as unfocused when another real app window is in foreground (ignore transient fg == nullptr)
                        bool otherAppFocused = (fg != nullptr && fgPid != GetCurrentProcessId());

                        if (otherAppFocused) {
                            if (state->visible) {
                                ShowWindow(hwnd, SW_HIDE);
                                state->visible = false;
                            }
                        } else {
                            RECT rc{};
                            if (GetWindowRect(gameHwnd, &rc)) {
                                int w = rc.right - rc.left;
                                int h = rc.bottom - rc.top;
                                if (w < 320 || h < 200) {
                                    state->cachedGameHwnd = nullptr;
                                } else {
                                    bool rectChanged = (rc.left != state->lastRc.left || rc.top != state->lastRc.top
                                        || rc.right != state->lastRc.right || rc.bottom != state->lastRc.bottom);
                                    if (rectChanged || !state->visible) {
                                        state->lastRc = rc;
                                        state->visible = true;
                                        SetWindowPos(hwnd, HWND_TOPMOST, rc.left, rc.top, w, h,
                                            SWP_NOACTIVATE | SWP_SHOWWINDOW);
                                    }
                                }
                            }
                        }
                    }
                }
            }
        } else if (wParam == 2 && state) {
            if (state->alpha <= 32) {
                KillTimer(hwnd, 2);
                DestroyWindow(hwnd);
            } else {
                state->alpha -= 32;
                SetLayeredWindowAttributes(hwnd, 0, state->alpha, LWA_ALPHA);
            }
        } else if (wParam == 3 && state) {
            if (g_spinnerEnabled.load(std::memory_order_relaxed) && state->visible && !state->fadingOut) {
                const auto now = std::chrono::steady_clock::now();
                float dtSec = 0.033f;
                if (state->lastSpinTick.time_since_epoch().count() != 0) {
                    dtSec = std::clamp(
                        std::chrono::duration<float>(now - state->lastSpinTick).count(),
                        0.005f, 0.25f);
                }
                state->lastSpinTick = now;
                state->spinnerAngle = std::fmod(state->spinnerAngle + dtSec * 360.0f, 360.0f);
                RECT rc{};
                GetClientRect(hwnd, &rc);
                RECT spRc = GetSpinnerRect(rc.right - rc.left, rc.bottom - rc.top);
                InvalidateRect(hwnd, &spRc, FALSE);
            }
        }
        return 0;

    case WM_DESTROY:
        KillTimer(hwnd, 1);
        KillTimer(hwnd, 2);
        KillTimer(hwnd, 3);
        PostQuitMessage(0);
        return 0;
    }
    return DefWindowProcW(hwnd, msg, wParam, lParam);
}

unsigned __stdcall SplashThreadProc(void* /*param*/) {
    SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_BELOW_NORMAL);

    if (g_stopRequested.load(std::memory_order_acquire)) {
        g_running.store(false, std::memory_order_release);
        return 0;
    }

    // Perform directory/image discovery off the GameThread.
    std::wstring imagePath = FindSplashImagePathW();
    if (imagePath.empty() || g_stopRequested.load(std::memory_order_acquire)) {
        g_running.store(false, std::memory_order_release);
        return 0;
    }

    Gdiplus::GdiplusStartupInput gdiplusInput{};
    ULONG_PTR gdiplusToken = 0;
    if (Gdiplus::GdiplusStartup(&gdiplusToken, &gdiplusInput, nullptr) != Gdiplus::Ok) {
        g_running.store(false, std::memory_order_release);
        return 0;
    }

    SplashState state;
    state.image = Gdiplus::Image::FromFile(imagePath.c_str());
    if (!state.image || state.image->GetLastStatus() != Gdiplus::Ok) {
        delete state.image;
        state.image = nullptr;
        Gdiplus::GdiplusShutdown(gdiplusToken);
        g_running.store(false, std::memory_order_release);
        return 0;
    }

    std::wstring spPath = FindSpinnerImagePathW();
    if (!spPath.empty()) {
        state.spinnerImage = Gdiplus::Image::FromFile(spPath.c_str());
        if (state.spinnerImage && state.spinnerImage->GetLastStatus() != Gdiplus::Ok) {
            delete state.spinnerImage;
            state.spinnerImage = nullptr;
        }
    }

    const wchar_t* clsName = L"FastBootSplashWnd";
    WNDCLASSEXW wc{};
    wc.cbSize = sizeof(wc);
    wc.lpfnWndProc = SplashWndProc;
    wc.hInstance = g_hModule;
    wc.lpszClassName = clsName;
    wc.hCursor = LoadCursorW(nullptr, MAKEINTRESOURCEW(32512));
    RegisterClassExW(&wc);

    RECT targetRc{0, 0, GetSystemMetrics(SM_CXSCREEN), GetSystemMetrics(SM_CYSCREEN)};
    HWND gameHwnd = FindGameWindow();
    if (gameHwnd) {
        state.cachedGameHwnd = gameHwnd;
        GetWindowRect(gameHwnd, &targetRc);
    }

    int w = std::max(320, static_cast<int>(targetRc.right - targetRc.left));
    int h = std::max(200, static_cast<int>(targetRc.bottom - targetRc.top));

    HWND hwnd = nullptr;
    if (!g_stopRequested.load(std::memory_order_acquire)) {
        hwnd = CreateWindowExW(
            WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE | WS_EX_LAYERED | WS_EX_TRANSPARENT,
            clsName,
            L"",
            WS_POPUP,
            targetRc.left, targetRc.top, w, h,
            nullptr, nullptr, g_hModule, nullptr);
    }

    if (hwnd) {
        SetWindowLongPtrW(hwnd, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(&state));
        SetLayeredWindowAttributes(hwnd, 0, 255, LWA_ALPHA);
        g_splashHwnd.store(hwnd, std::memory_order_release);
        ShowWindow(hwnd, SW_SHOWNOACTIVATE);
        UpdateWindow(hwnd);
        SetTimer(hwnd, 1, 50, nullptr);
        if (g_spinnerEnabled.load(std::memory_order_relaxed)) {
            state.lastSpinTick = std::chrono::steady_clock::now();
            SetTimer(hwnd, 3, 33, nullptr);
        }

        auto startTime = std::chrono::steady_clock::now();
        MSG msg{};
        while (GetMessageW(&msg, nullptr, 0, 0) > 0) {
            auto elapsed = std::chrono::duration_cast<std::chrono::milliseconds>(
                std::chrono::steady_clock::now() - startTime).count();
            if (elapsed >= static_cast<long long>(g_timeoutMs.load(std::memory_order_relaxed)) && !state.fadingOut) {
                SendMessageW(hwnd, WM_APP_FADE_CLOSE, 0, 0);
            }
            TranslateMessage(&msg);
            DispatchMessageW(&msg);
        }
    }

    g_splashHwnd.store(nullptr, std::memory_order_release);
    UnregisterClassW(clsName, g_hModule);
    if (state.spinDC) {
        if (state.oldSpinBmp) {
            SelectObject(state.spinDC, state.oldSpinBmp);
            state.oldSpinBmp = nullptr;
        }
        DeleteDC(state.spinDC);
        state.spinDC = nullptr;
    }
    if (state.spinBmp) {
        DeleteObject(state.spinBmp);
        state.spinBmp = nullptr;
    }
    if (state.bgDC) {
        if (state.oldBgBmp) {
            SelectObject(state.bgDC, state.oldBgBmp);
            state.oldBgBmp = nullptr;
        }
        DeleteDC(state.bgDC);
        state.bgDC = nullptr;
    }
    if (state.bgBmp) {
        DeleteObject(state.bgBmp);
        state.bgBmp = nullptr;
    }
    delete state.spinnerImage;
    state.spinnerImage = nullptr;
    delete state.image;
    state.image = nullptr;
    Gdiplus::GdiplusShutdown(gdiplusToken);
    g_running.store(false, std::memory_order_release);
    return 0;
}

} // namespace

extern "C" __declspec(dllexport) int fb_splash_disable_spinner(void* /*lua_State*/) {
    g_spinnerEnabled.store(false, std::memory_order_relaxed);
    return 0;
}

extern "C" __declspec(dllexport) int fb_splash_enable_spinner(void* /*lua_State*/) {
    g_spinnerEnabled.store(true, std::memory_order_relaxed);
    return 0;
}

extern "C" __declspec(dllexport) int fb_splash_show(void* /*lua_State*/) {
    std::lock_guard<std::mutex> lock(g_mutex);
    if (g_hThread) {
        if (WaitForSingleObject(g_hThread, 0) == WAIT_OBJECT_0) {
            CloseHandle(g_hThread);
            g_hThread = nullptr;
        } else {
            return 0;
        }
    }
    if (g_running.load(std::memory_order_acquire)) return 0;

    g_stopRequested.store(false, std::memory_order_release);
    g_running.store(true, std::memory_order_release);

    uintptr_t th = _beginthreadex(nullptr, 0, SplashThreadProc, nullptr, 0, nullptr);
    if (th != 0) {
        g_hThread = reinterpret_cast<HANDLE>(th);
    } else {
        g_running.store(false, std::memory_order_release);
    }
    return 0;
}

extern "C" __declspec(dllexport) int fb_splash_hide(void* /*lua_State*/) {
    g_stopRequested.store(true, std::memory_order_release);
    HWND hwnd = g_splashHwnd.load(std::memory_order_acquire);
    if (hwnd && IsWindow(hwnd)) {
        PostMessageW(hwnd, WM_APP_FADE_CLOSE, 0, 0);
    }
    return 0;
}

BOOL APIENTRY DllMain(HMODULE hModule, DWORD ul_reason_for_call, LPVOID lpvReserved) {
    if (ul_reason_for_call == DLL_PROCESS_ATTACH) {
        g_hModule = hModule;
        DisableThreadLibraryCalls(hModule);
    } else if (ul_reason_for_call == DLL_PROCESS_DETACH) {
        // Loader-Lock safe: never call PostMessageW, lock mutexes, or join threads here.
        g_stopRequested.store(true, std::memory_order_release);
        if (lpvReserved == nullptr && g_hThread) {
            CloseHandle(g_hThread);
            g_hThread = nullptr;
        }
    }
    return TRUE;
}
