// ============================================================================
// BetterMusic Native In-Process Audio Engine (bettermusic_audio.cpp)
// Target: Splitgate 2 / Splitgate: Arena Reloaded (PortalWars2-Win64-Shipping)
//
// Loaded directly inside PortalWars2-Win64-Shipping.exe via Lua's
// `package.loadlib(".../bettermusic_audio.dll", "bm_start")` with ZERO
// UE4SS C++ SDK / Lua ABI coupling (bm_start never touches lua_State*).
//
// Benefits:
//   - Audio originates from PortalWars2-Win64-Shipping.exe PID:
//       * Captured automatically by Discord Game Stream & OBS App Audio
//       * Controlled under Splitgate 2 in Windows Volume Mixer
//   - Native Windows Media Foundation (mfplay.dll): plays .mp3, .wav, .flac,
//     .m4a, .aac, .wma on its own background STA thread (0 FPS drop!)
//   - Fast (<2 ms) UTF-8 recursive music/ subfolder pack scanner
//   - Smooth 25 ms linear volume fades & fade-pause/stop transitions
//
// Build (MSVC x64 Developer Command Prompt):
//   cl /nologo /O2 /MT /EHsc /std:c++17 /LD /DNDEBUG bettermusic_audio.cpp ^
//      /Fe:..\bettermusic_audio.dll ole32.lib mfplay.lib user32.lib
// ============================================================================

#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>
#include <process.h>
#include <mfplay.h>
#include <mferror.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <ctime>
#include <filesystem>
#include <fstream>
#include <iomanip>
#include <map>
#include <mutex>
#include <set>
#include <sstream>
#include <string>
#include <vector>

namespace fs = std::filesystem;

static HMODULE g_hModule = nullptr;
static std::mutex g_lifecycleMutex;
static HANDLE g_workerThreadHandle = nullptr;
static std::atomic<bool> g_started{ false };
static std::atomic<bool> g_stopRequested{ false };
static std::atomic<bool> g_statusDirty{ false };
static std::atomic<bool> g_cmdDirty{ false };
static std::atomic<HANDLE> g_wakeEvent{ nullptr };

static HANDLE EnsureWakeEvent() {
    HANDLE ev = g_wakeEvent.load(std::memory_order_acquire);
    if (ev != nullptr) return ev;
    HANDLE created = CreateEventW(nullptr, FALSE, FALSE, nullptr);
    if (!created) return nullptr;
    HANDLE expected = nullptr;
    if (!g_wakeEvent.compare_exchange_strong(expected, created, std::memory_order_acq_rel)) {
        CloseHandle(created);
        return expected;
    }
    return created;
}

static void SignalWakeEvent() {
    HANDLE ev = g_wakeEvent.load(std::memory_order_acquire);
    if (ev != nullptr) {
        SetEvent(ev);
    }
}

// ----------------------------------------------------------------------------
// UTF-8 / UTF-16 & JSON Helpers
// ----------------------------------------------------------------------------

static std::string WideToUtf8(const std::wstring& w) {
    if (w.empty()) return {};
    int len = WideCharToMultiByte(CP_UTF8, 0, w.data(), (int)w.size(), nullptr, 0, nullptr, nullptr);
    if (len <= 0) return {};
    std::string out((size_t)len, '\0');
    WideCharToMultiByte(CP_UTF8, 0, w.data(), (int)w.size(), out.data(), len, nullptr, nullptr);
    return out;
}

static std::wstring Utf8ToWide(const std::string& s) {
    if (s.empty()) return {};
    int len = MultiByteToWideChar(CP_UTF8, 0, s.data(), (int)s.size(), nullptr, 0);
    if (len <= 0) return {};
    std::wstring out((size_t)len, L'\0');
    MultiByteToWideChar(CP_UTF8, 0, s.data(), (int)s.size(), out.data(), len);
    return out;
}

static std::string Trim(const std::string& s) {
    size_t a = 0;
    while (a < s.size() && (unsigned char)s[a] <= ' ') ++a;
    size_t b = s.size();
    while (b > a && (unsigned char)s[b - 1] <= ' ') --b;
    return s.substr(a, b - a);
}

static std::string ToLowerAscii(std::string s) {
    for (char& c : s) {
        if (c >= 'A' && c <= 'Z') c = (char)(c - 'A' + 'a');
    }
    return s;
}

static std::string JsonEscape(const std::string& s) {
    std::string out;
    out.reserve(s.size() + 16);
    for (unsigned char c : s) {
        switch (c) {
            case '"':  out += "\\\""; break;
            case '\\': out += "\\\\"; break;
            case '\b': out += "\\b"; break;
            case '\f': out += "\\f"; break;
            case '\n': out += "\\n"; break;
            case '\r': out += "\\r"; break;
            case '\t': out += "\\t"; break;
            default:
                if (c < 0x20) {
                    char buf[8];
                    std::snprintf(buf, sizeof(buf), "\\u%04x", (unsigned)c);
                    out += buf;
                } else {
                    out.push_back((char)c);
                }
                break;
        }
    }
    return out;
}

static bool WriteAllUtf8(const fs::path& path, const std::string& content) {
    std::ofstream f(path, std::ios::binary | std::ios::trunc);
    if (!f.is_open()) return false;
    f.write(content.data(), (std::streamsize)content.size());
    return f.good();
}

static bool WriteAllAtomicUtf8(const fs::path& path, const std::string& content) {
    fs::path tmp = path;
    tmp += L".tmp";
    {
        std::ofstream f(tmp, std::ios::binary | std::ios::trunc);
        if (!f.is_open()) return false;
        f.write(content.data(), (std::streamsize)content.size());
        if (!f.good()) return false;
    }
    if (!MoveFileExW(tmp.c_str(), path.c_str(), MOVEFILE_REPLACE_EXISTING)) {
        std::error_code ec;
        bool ok = WriteAllUtf8(path, content);
        fs::remove(tmp, ec);
        return ok;
    }
    return true;
}

static bool AppendUtf8(const fs::path& path, const std::string& line) {
    std::ofstream f(path, std::ios::binary | std::ios::app);
    if (!f.is_open()) return false;
    f.write(line.data(), (std::streamsize)line.size());
    return f.good();
}

static bool ReadAllUtf8(const fs::path& path, std::string& out) {
    std::ifstream f(path, std::ios::binary);
    if (!f.is_open()) return false;
    std::ostringstream ss;
    ss << f.rdbuf();
    out = ss.str();
    return true;
}

static std::vector<std::string> SplitPipe(const std::string& line) {
    std::vector<std::string> parts;
    size_t start = 0;
    while (true) {
        size_t pos = line.find('|', start);
        if (pos == std::string::npos) {
            parts.push_back(line.substr(start));
            break;
        }
        parts.push_back(line.substr(start, pos - start));
        start = pos + 1;
    }
    return parts;
}

static float ClampVol(float v) {
    if (v < 0.0f) return 0.0f;
    if (v > 1.0f) return 1.0f;
    return v;
}

static float ParseFloatInvariant(const std::string& s, float fallback) {
    if (s.empty()) return fallback;
    char* endp = nullptr;
    // Normalize comma if any locale wrote one, though Lua uses '.'
    std::string tmp = s;
    std::replace(tmp.begin(), tmp.end(), ',', '.');
    double v = std::strtod(tmp.c_str(), &endp);
    if (endp == tmp.c_str()) return fallback;
    return (float)v;
}

static int ParseInt(const std::string& s, int fallback) {
    if (s.empty()) return fallback;
    char* endp = nullptr;
    long v = std::strtol(s.c_str(), &endp, 10);
    if (endp == s.c_str()) return fallback;
    return (int)v;
}

// ----------------------------------------------------------------------------
// Track Filename Display Parsing & One-Time Subfolder Pack Scanner
// ----------------------------------------------------------------------------

static std::string ReplaceUnderscoresTrim(std::string s) {
    std::replace(s.begin(), s.end(), '_', ' ');
    return Trim(s);
}

static void ParseDisplayParts(const std::string& baseName,
                              std::string& outArtist,
                              std::string& outTitle,
                              std::string& outDisplay) {
    std::string clean = Trim(baseName);
    // Strip optional leading track number like "01 - ", "01. ", "01) ", "01_"
    size_t i = 0;
    while (i < clean.size() && i < 3 && clean[i] >= '0' && clean[i] <= '9') ++i;
    if (i > 0 && i < clean.size()) {
        size_t j = i;
        while (j < clean.size() && (clean[j] == '.' || clean[j] == ')' || clean[j] == ' ' || clean[j] == '_' || clean[j] == '-')) {
            ++j;
        }
        if (j > i && j < clean.size()) {
            clean = clean.substr(j);
        }
    }

    // UTF-8 musical note (U+266A) and en-dash (U+2013)
    const std::string kNote = "\xE2\x99\xAA ";
    const std::string kDash = " \xE2\x80\x93 ";

    size_t sep = clean.find(" - ");
    if (sep != std::string::npos && sep > 0 && sep + 3 < clean.size()) {
        outArtist = ReplaceUnderscoresTrim(clean.substr(0, sep));
        outTitle  = ReplaceUnderscoresTrim(clean.substr(sep + 3));
        outDisplay = kNote + outArtist + kDash + outTitle;
    } else {
        outArtist.clear();
        outTitle = ReplaceUnderscoresTrim(clean);
        outDisplay = kNote + outTitle;
    }
}

static bool IsSupportedAudioExt(const std::wstring& extW) {
    std::string ext = ToLowerAscii(WideToUtf8(extW));
    return ext == ".mp3" || ext == ".wav" || ext == ".flac"
        || ext == ".m4a" || ext == ".aac" || ext == ".wma";
}

// ----------------------------------------------------------------------------
// Audio Engine State & IMFPMediaPlayerCallback
// ----------------------------------------------------------------------------

class BetterMusicEngine;

class PlayerCallback final : public IMFPMediaPlayerCallback {
public:
    explicit PlayerCallback(BetterMusicEngine* owner) : m_ref(1), m_owner(owner) {}

    STDMETHODIMP QueryInterface(REFIID riid, void** ppv) override {
        if (!ppv) return E_POINTER;
        if (riid == __uuidof(IUnknown) || riid == __uuidof(IMFPMediaPlayerCallback)) {
            *ppv = static_cast<IMFPMediaPlayerCallback*>(this);
            AddRef();
            return S_OK;
        }
        *ppv = nullptr;
        return E_NOINTERFACE;
    }

    STDMETHODIMP_(ULONG) AddRef() override {
        return (ULONG)InterlockedIncrement(&m_ref);
    }

    STDMETHODIMP_(ULONG) Release() override {
        ULONG r = (ULONG)InterlockedDecrement(&m_ref);
        if (r == 0) delete this;
        return r;
    }

    void STDMETHODCALLTYPE OnMediaPlayerEvent(MFP_EVENT_HEADER* pEventHeader) override;

private:
    LONG m_ref;
    BetterMusicEngine* m_owner;
};

class BetterMusicEngine {
public:
    fs::path modDir;
    fs::path musicDir;
    fs::path runtimeDir;
    fs::path cmdFile;
    fs::path statusFile;
    fs::path tracksFile;
    fs::path logFile;

    IMFPMediaPlayer* player = nullptr;
    PlayerCallback* callback = nullptr;

    int statusSeq = 0;
    int lastCmdSeq = 0;
    int currentTrackId = 0;
    bool isPlaying = false;
    bool isPaused = false;
    bool hasMediaLoaded = false;

    float currentVol = 0.0f;
    float targetVol = 0.0f;
    float fadeRatePerSec = 0.0f;
    std::chrono::steady_clock::time_point lastFadeTime{};
    int fadeActionOnZero = 0; // 0=none, 1=pause, 2=stop
    float pendingStartVol = 0.5f;
    int pendingStartFadeMs = 300;
    bool running = true;

    void Log(const std::string& msg) {
        std::time_t t = std::time(nullptr);
        std::tm tmBuf{};
        localtime_s(&tmBuf, &t);
        char ts[32];
        std::snprintf(ts, sizeof(ts), "[%02d:%02d:%02d] ", tmBuf.tm_hour, tmBuf.tm_min, tmBuf.tm_sec);
        AppendUtf8(logFile, std::string(ts) + msg + "\r\n");
    }

    void PublishStatus(const std::string& state, int trackId, const std::string& detail = "") {
        ++statusSeq;
        std::string safe = detail;
        for (char& c : safe) {
            if (c == '\r' || c == '\n' || c == '|') c = ' ';
        }
        std::ostringstream ss;
        ss << statusSeq << "|" << state << "|" << trackId << "|" << Trim(safe) << "\n";
        WriteAllAtomicUtf8(statusFile, ss.str());
        g_statusDirty.store(true, std::memory_order_release);
    }

    int ScanMusicPacks() {
        struct TrackRec {
            std::string pack;
            std::string pool;
            std::string rel;
            std::string path;
            std::string filename;
            std::string artist;
            std::string title;
            std::string display;
        };

        std::vector<TrackRec> tracks;
        std::set<std::string> packs;

        std::error_code ec;
        if (fs::exists(musicDir, ec)) {
            fs::path rootCanon = fs::weakly_canonical(musicDir, ec);
            if (ec) rootCanon = musicDir;

            std::vector<fs::path> files;
            for (auto it = fs::recursive_directory_iterator(rootCanon, fs::directory_options::skip_permission_denied, ec);
                 !ec && it != fs::recursive_directory_iterator();
                 it.increment(ec)) {
                if (it->is_regular_file(ec) && IsSupportedAudioExt(it->path().extension().wstring())) {
                    files.push_back(it->path());
                }
            }

            std::sort(files.begin(), files.end(), [](const fs::path& a, const fs::path& b) {
                return a.wstring() < b.wstring();
            });

            for (const auto& f : files) {
                fs::path relP = fs::relative(f, rootCanon, ec);
                if (ec) continue;

                std::vector<std::string> comps;
                for (const auto& part : relP) {
                    comps.push_back(WideToUtf8(part.wstring()));
                }
                if (comps.empty()) continue;

                std::string pack = "Default";
                std::string pool = "shared";
                if (comps.size() >= 2) {
                    pack = comps[0];
                    if (comps.size() >= 3) {
                        std::string sub = ToLowerAscii(comps[1]);
                        if (sub == "menu" || sub == "lobby" || sub == "frontend") {
                            pool = "menu";
                        } else if (sub == "match" || sub == "ingame" || sub == "game" || sub == "combat") {
                            pool = "match";
                        }
                    }
                }

                std::string relPosix;
                for (size_t k = 0; k < comps.size(); ++k) {
                    if (k > 0) relPosix.push_back('/');
                    relPosix += comps[k];
                }

                std::string baseName = WideToUtf8(f.stem().wstring());
                TrackRec rec;
                rec.pack = pack;
                rec.pool = pool;
                rec.rel = relPosix;
                rec.path = WideToUtf8(f.wstring());
                rec.filename = baseName;
                ParseDisplayParts(baseName, rec.artist, rec.title, rec.display);

                packs.insert(pack);
                tracks.push_back(std::move(rec));
            }
        }

        std::ostringstream js;
        js << "{\"version\":1,\"scanned_at\":" << (long long)std::time(nullptr)
           << ",\"pack_count\":" << packs.size()
           << ",\"track_count\":" << tracks.size()
           << ",\"packs\":[";
        bool first = true;
        for (const auto& p : packs) {
            if (!first) js << ",";
            first = false;
            js << "\"" << JsonEscape(p) << "\"";
        }
        js << "],\"tracks\":[";
        for (size_t i = 0; i < tracks.size(); ++i) {
            if (i > 0) js << ",";
            const auto& t = tracks[i];
            js << "{\"pack\":\"" << JsonEscape(t.pack)
               << "\",\"pool\":\"" << JsonEscape(t.pool)
               << "\",\"rel\":\"" << JsonEscape(t.rel)
               << "\",\"path\":\"" << JsonEscape(t.path)
               << "\",\"filename\":\"" << JsonEscape(t.filename)
               << "\",\"artist\":\"" << JsonEscape(t.artist)
               << "\",\"title\":\"" << JsonEscape(t.title)
               << "\",\"display\":\"" << JsonEscape(t.display)
               << "\"}";
        }
        js << "]}";

        WriteAllAtomicUtf8(tracksFile, js.str());
        Log("Scanned music/: " + std::to_string(packs.size()) + " pack(s), " + std::to_string(tracks.size()) + " track(s)");
        return (int)tracks.size();
    }

    void ApplyPlayerVolume(float v) {
        currentVol = ClampVol(v);
        if (player) {
            player->SetVolume(currentVol);
        }
    }

    void StartFade(float target, int fadeMs, int actionOnZero) {
        targetVol = ClampVol(target);
        fadeActionOnZero = actionOnZero;
        if (fadeMs <= 25) {
            ApplyPlayerVolume(targetVol);
            fadeRatePerSec = 0.0f;
            if (targetVol <= 0.0005f) {
                CompleteZeroFadeAction();
            }
        } else {
            const float diff = std::fabs(targetVol - currentVol);
            fadeRatePerSec = std::max(0.05f, diff / ((float)fadeMs / 1000.0f));
            lastFadeTime = std::chrono::steady_clock::now();
        }
    }

    void CompleteZeroFadeAction() {
        int act = fadeActionOnZero;
        fadeActionOnZero = 0;
        if (act == 1) { // pause
            if (player) player->Pause();
            isPaused = true;
            isPlaying = false;
            PublishStatus("PAUSED", currentTrackId, "fade_pause");
        } else if (act == 2) { // stop
            if (player) player->Stop();
            isPaused = false;
            isPlaying = false;
            PublishStatus("STOPPED", currentTrackId, "fade_stop");
        }
    }

    void StepFade() {
        if (std::fabs(currentVol - targetVol) <= 0.0008f) return;
        const auto now = std::chrono::steady_clock::now();
        float dtSec = std::chrono::duration<float>(now - lastFadeTime).count();
        if (dtSec < 0.008f) return; // immune to rapid COM-event wakeups
        lastFadeTime = now;
        dtSec = std::min(dtSec, 0.25f);

        const float step = std::max(0.001f, fadeRatePerSec * dtSec);
        if (currentVol < targetVol) {
            ApplyPlayerVolume(std::min(targetVol, currentVol + step));
        } else {
            ApplyPlayerVolume(std::max(targetVol, currentVol - step));
        }
        if (std::fabs(currentVol - targetVol) <= 0.0008f) {
            ApplyPlayerVolume(targetVol);
            if (targetVol <= 0.0005f) {
                CompleteZeroFadeAction();
            }
        }
    }

    void OnMfpEvent(MFP_EVENT_HEADER* pHeader) {
        if (!pHeader || !player) return;

        if (FAILED(pHeader->hrEvent)) {
            char buf[64];
            std::snprintf(buf, sizeof(buf), "hr=0x%08X", (unsigned)pHeader->hrEvent);
            Log("MediaFoundation error (id=" + std::to_string(currentTrackId) + "): " + buf);
            isPlaying = false;
            isPaused = false;
            PublishStatus("FAILED", currentTrackId, buf);
            return;
        }

        switch (pHeader->eEventType) {
            case MFP_EVENT_TYPE_MEDIAITEM_CREATED: {
                auto* ev = MFP_GET_MEDIAITEM_CREATED_EVENT(pHeader);
                int evTrackId = (int)ev->dwUserData;
                if (evTrackId != currentTrackId) {
                    // Stale async open from a skipped track: ignore cleanly
                    break;
                }
                if (ev->pMediaItem) {
                    HRESULT hr = player->SetMediaItem(ev->pMediaItem);
                    if (FAILED(hr)) {
                        char buf[64];
                        std::snprintf(buf, sizeof(buf), "SetMediaItem_hr=0x%08X", (unsigned)hr);
                        Log(buf);
                        PublishStatus("FAILED", currentTrackId, buf);
                    }
                }
                break;
            }
            case MFP_EVENT_TYPE_MEDIAITEM_SET: {
                hasMediaLoaded = true;
                if (pendingStartFadeMs > 25 && pendingStartVol > 0.001f) {
                    ApplyPlayerVolume(0.0f);
                    StartFade(pendingStartVol, pendingStartFadeMs, 0);
                } else {
                    ApplyPlayerVolume(pendingStartVol);
                    targetVol = pendingStartVol;
                    fadeActionOnZero = 0;
                }
                HRESULT hr = player->Play();
                if (SUCCEEDED(hr)) {
                    isPlaying = true;
                    isPaused = false;
                    PublishStatus("PLAYING", currentTrackId, "started");
                } else {
                    char buf[64];
                    std::snprintf(buf, sizeof(buf), "Play_hr=0x%08X", (unsigned)hr);
                    Log(buf);
                    PublishStatus("FAILED", currentTrackId, buf);
                }
                break;
            }
            case MFP_EVENT_TYPE_PLAYBACK_ENDED: {
                if (isPlaying) {
                    int endedId = currentTrackId;
                    Log("Track ended naturally (id=" + std::to_string(endedId) + ")");
                    isPlaying = false;
                    isPaused = false;
                    PublishStatus("ENDED", endedId, "eof");
                }
                break;
            }
            case MFP_EVENT_TYPE_ERROR: {
                Log("MFP_EVENT_TYPE_ERROR (id=" + std::to_string(currentTrackId) + ")");
                isPlaying = false;
                isPaused = false;
                PublishStatus("FAILED", currentTrackId, "mfp_error");
                break;
            }
            default:
                break;
        }
    }

    void HandleCommand(const std::string& rawLine) {
        auto parts = SplitPipe(rawLine);
        if (parts.size() < 2) return;
        int seq = ParseInt(parts[0], -1);
        if (seq <= lastCmdSeq) return;
        lastCmdSeq = seq;

        std::string cmd = ToLowerAscii(Trim(parts[1]));
        if (cmd == "play") {
            // seq|PLAY|trackId|vol|fadeMs|absPath
            if (parts.size() < 6 || !player) return;
            int tid = ParseInt(parts[2], 0);
            float vol = ClampVol(ParseFloatInvariant(parts[3], 0.5f));
            int fadeMs = ParseInt(parts[4], 300);
            std::string path = parts[5];
            for (size_t i = 6; i < parts.size(); ++i) path += "|" + parts[i];
            path = Trim(path);

            std::wstring pathW = Utf8ToWide(path);
            std::error_code ec;
            if (pathW.empty() || !fs::exists(fs::path(pathW), ec)) {
                Log("PLAY missing file (id=" + std::to_string(tid) + "): " + path);
                PublishStatus("FAILED", tid, "file_not_found");
                return;
            }

            currentTrackId = tid;
            pendingStartVol = vol;
            pendingStartFadeMs = fadeMs;
            fadeActionOnZero = 0;
            isPlaying = false;
            isPaused = false;

            player->Stop();
            HRESULT hr = player->CreateMediaItemFromURL(pathW.c_str(), FALSE, (DWORD_PTR)tid, nullptr);
            if (FAILED(hr)) {
                char buf[64];
                std::snprintf(buf, sizeof(buf), "CreateMediaItem_hr=0x%08X", (unsigned)hr);
                Log("PLAY failed (id=" + std::to_string(tid) + "): " + buf);
                PublishStatus("FAILED", tid, buf);
            } else {
                char vbuf[32];
                std::snprintf(vbuf, sizeof(vbuf), "%.2f", vol);
                Log("PLAY (id=" + std::to_string(tid) + ", vol=" + vbuf + ", fade=" + std::to_string(fadeMs) + "ms): " + path);
            }
        } else if (cmd == "vol") {
            if (parts.size() < 3) return;
            float vol = ClampVol(ParseFloatInvariant(parts[2], 0.5f));
            int fadeMs = (parts.size() >= 4) ? ParseInt(parts[3], 400) : 400;
            StartFade(vol, fadeMs, 0);
        } else if (cmd == "pause") {
            int fadeMs = (parts.size() >= 3) ? ParseInt(parts[2], 300) : 300;
            if (isPlaying) {
                StartFade(0.0f, fadeMs, 1);
            }
        } else if (cmd == "resume") {
            float vol = (parts.size() >= 3) ? ClampVol(ParseFloatInvariant(parts[2], 0.5f)) : 0.5f;
            int fadeMs = (parts.size() >= 4) ? ParseInt(parts[3], 400) : 400;
            if (player && hasMediaLoaded) {
                fadeActionOnZero = 0;
                if (isPaused || !isPlaying) {
                    ApplyPlayerVolume(0.0f);
                    player->Play();
                    isPlaying = true;
                    isPaused = false;
                }
                StartFade(vol, fadeMs, 0);
                PublishStatus("PLAYING", currentTrackId, "resumed");
            }
        } else if (cmd == "stop") {
            int fadeMs = (parts.size() >= 3) ? ParseInt(parts[2], 200) : 200;
            if (isPlaying && fadeMs > 25 && currentVol > 0.005f) {
                StartFade(0.0f, fadeMs, 2);
            } else {
                if (player) player->Stop();
                isPlaying = false;
                isPaused = false;
                fadeActionOnZero = 0;
                PublishStatus("STOPPED", currentTrackId, "stopped");
            }
        } else if (cmd == "rescan") {
            int cnt = ScanMusicPacks();
            PublishStatus("SCANNED", currentTrackId, "tracks=" + std::to_string(cnt));
        } else if (cmd == "ping") {
            std::string st = isPlaying ? "PLAYING" : (isPaused ? "PAUSED" : "READY");
            PublishStatus(st, currentTrackId, "pong");
        } else if (cmd == "quit") {
            Log("Received QUIT command.");
            running = false;
        }
    }

    void Run() {
        HRESULT hrCo = CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

        std::error_code ec;
        fs::create_directories(musicDir, ec);
        fs::create_directories(runtimeDir, ec);
        WriteAllUtf8(logFile, "");

        Log("BetterMusic native in-process audio engine started (PID=" + std::to_string(GetCurrentProcessId()) + ", Media Foundation mfplay.dll).");

        // Seed lastCmdSeq if stale cmd.txt exists from a prior session
        std::string oldCmd;
        if (ReadAllUtf8(cmdFile, oldCmd)) {
            auto parts = SplitPipe(Trim(oldCmd));
            if (parts.size() >= 2) {
                int s = ParseInt(parts[0], 0);
                if (s > lastCmdSeq) lastCmdSeq = s;
            }
        }

        callback = new PlayerCallback(this);
        HRESULT hrPlayer = MFPCreateMediaPlayer(
            nullptr,
            FALSE,
            0,
            callback,
            nullptr,
            &player
        );

        if (FAILED(hrPlayer) || !player) {
            char buf[64];
            std::snprintf(buf, sizeof(buf), "MFPCreateMediaPlayer failed: hr=0x%08X", (unsigned)hrPlayer);
            Log(buf);
            PublishStatus("FAILED", 0, buf);
        } else {
            int cnt = ScanMusicPacks();
            PublishStatus("READY", 0, "tracks=" + std::to_string(cnt));
        }

        // Main STA pump + fade + event-driven low-I/O IPC loop (zero GameThread overhead!)
        HANDLE wakeEv = EnsureWakeEvent();
        FILETIME lastCmdWriteTime{};
        DWORD lastCmdSizeLow = 0;
        bool hasLastCmdMeta = false;
        ULONGLONG lastFallbackMetaCheck = 0;

        while (running && !g_stopRequested.load(std::memory_order_relaxed)) {
            MSG msg;
            while (PeekMessageW(&msg, nullptr, 0, 0, PM_REMOVE)) {
                TranslateMessage(&msg);
                DispatchMessageW(&msg);
            }

            const bool isFading = std::fabs(currentVol - targetVol) > 0.0008f;
            if (isFading) {
                StepFade();
            }

            // Event-driven cmd.txt pickup:
            //   - Instant wakeup when Lua calls bm_notify_cmd() (0 ms latency, 0 polling!)
            //   - Fallback GetFileAttributesExW metadata check every ~3000 ms for manual edits
            const bool notified = g_cmdDirty.exchange(false, std::memory_order_acq_rel);
            const ULONGLONG nowTick = GetTickCount64();
            const bool doFallbackCheck = (nowTick - lastFallbackMetaCheck) >= 3000ULL;

            if (notified || doFallbackCheck) {
                if (doFallbackCheck) {
                    lastFallbackMetaCheck = nowTick;
                }
                WIN32_FILE_ATTRIBUTE_DATA attr{};
                if (GetFileAttributesExW(cmdFile.c_str(), GetFileExInfoStandard, &attr)) {
                    const bool changed = notified
                        || !hasLastCmdMeta
                        || attr.ftLastWriteTime.dwLowDateTime != lastCmdWriteTime.dwLowDateTime
                        || attr.ftLastWriteTime.dwHighDateTime != lastCmdWriteTime.dwHighDateTime
                        || attr.nFileSizeLow != lastCmdSizeLow;
                    if (changed) {
                        lastCmdWriteTime = attr.ftLastWriteTime;
                        lastCmdSizeLow = attr.nFileSizeLow;
                        hasLastCmdMeta = true;
                        std::string rawCmd;
                        if (ReadAllUtf8(cmdFile, rawCmd)) {
                            rawCmd = Trim(rawCmd);
                            if (!rawCmd.empty()) {
                                HandleCommand(rawCmd);
                            }
                        }
                    }
                } else {
                    hasLastCmdMeta = false;
                }
            }

            // Re-evaluate fading state (HandleCommand may have just started a fade)
            const bool stillFading = std::fabs(currentVol - targetVol) > 0.0008f;
            const DWORD waitMs = stillFading ? 25 : 2500;
            if (wakeEv != nullptr) {
                MsgWaitForMultipleObjects(1, &wakeEv, FALSE, waitMs, QS_ALLINPUT);
            } else {
                Sleep(waitMs);
            }
        }

        if (player) {
            player->Stop();
            player->Shutdown();
            player->Release();
            player = nullptr;
        }
        if (callback) {
            callback->Release();
            callback = nullptr;
        }
        if (SUCCEEDED(hrCo)) {
            CoUninitialize();
        }
        Log("BetterMusic native audio engine shut down cleanly.");
    }
};

void STDMETHODCALLTYPE PlayerCallback::OnMediaPlayerEvent(MFP_EVENT_HEADER* pEventHeader) {
    if (m_owner) {
        m_owner->OnMfpEvent(pEventHeader);
    }
}

static fs::path ResolveModDirFromModule() {
    wchar_t buf[MAX_PATH * 4]{};
    DWORD len = GetModuleFileNameW(g_hModule, buf, (DWORD)(sizeof(buf) / sizeof(buf[0])));
    if (len > 0) {
        fs::path dllPath(std::wstring(buf, len));
        return dllPath.parent_path();
    }
    return fs::current_path();
}

static unsigned __stdcall WorkerThreadProc(void* /*param*/) {
    SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_BELOW_NORMAL);
    BetterMusicEngine engine;
    engine.modDir = ResolveModDirFromModule();
    engine.musicDir = engine.modDir / L"music";
    engine.runtimeDir = engine.modDir / L"_runtime";
    engine.cmdFile = engine.runtimeDir / L"cmd.txt";
    engine.statusFile = engine.runtimeDir / L"status.txt";
    engine.tracksFile = engine.runtimeDir / L"tracks.json";
    engine.logFile = engine.runtimeDir / L"audio_native.log";
    engine.Run();
    g_started.store(false, std::memory_order_release);
    return 0;
}

// ----------------------------------------------------------------------------
// Exported Lua-compatible C Entry Point (NEVER touches lua_State*!)
// ----------------------------------------------------------------------------

extern "C" __declspec(dllexport) int bm_start(void* /*lua_State*/) {
    std::lock_guard<std::mutex> lk(g_lifecycleMutex);
    if (g_workerThreadHandle != nullptr) {
        if (WaitForSingleObject(g_workerThreadHandle, 0) == WAIT_OBJECT_0) {
            CloseHandle(g_workerThreadHandle);
            g_workerThreadHandle = nullptr;
        } else if (g_started.load(std::memory_order_acquire)) {
            return 0;
        }
    }
    if (g_started.load(std::memory_order_acquire)) return 0;

    EnsureWakeEvent();
    g_stopRequested.store(false, std::memory_order_release);
    g_started.store(true, std::memory_order_release);
    uintptr_t th = _beginthreadex(nullptr, 0, WorkerThreadProc, nullptr, 0, nullptr);
    if (th != 0) {
        g_workerThreadHandle = reinterpret_cast<HANDLE>(th);
    } else {
        g_started.store(false, std::memory_order_release);
    }
    return 0; // 0 Lua return values
}

extern "C" __declspec(dllexport) int bm_stop(void* /*lua_State*/) {
    std::lock_guard<std::mutex> lk(g_lifecycleMutex);
    g_stopRequested.store(true, std::memory_order_release);
    SignalWakeEvent();
    if (g_workerThreadHandle != nullptr) {
        WaitForSingleObject(g_workerThreadHandle, 3000);
        CloseHandle(g_workerThreadHandle);
        g_workerThreadHandle = nullptr;
    }
    HANDLE ev = g_wakeEvent.exchange(nullptr, std::memory_order_acq_rel);
    if (ev != nullptr) {
        CloseHandle(ev);
    }
    g_started.store(false, std::memory_order_release);
    return 0;
}

extern "C" __declspec(dllexport) int bm_notify_cmd(void* /*lua_State*/) {
    g_cmdDirty.store(true, std::memory_order_release);
    SignalWakeEvent();
    return 0;
}

// Zero-Lua-ABI boolean return: call from Lua as `bm_has_status_update(true)`.
// Returning 1 returns the top stack argument (`true`); returning 0 returns `nil`.
// Valid across Lua 5.1-5.4 & LuaJIT without ever touching lua_State*!
extern "C" __declspec(dllexport) int bm_has_status_update(void* /*lua_State*/) {
    return g_statusDirty.exchange(false, std::memory_order_acq_rel) ? 1 : 0;
}

extern "C" __declspec(dllexport) int bm_ram_test_true(void* /*lua_State*/) {
    return 1;
}

extern "C" __declspec(dllexport) int bm_ram_test_false(void* /*lua_State*/) {
    return 0;
}

BOOL APIENTRY DllMain(HMODULE hModule, DWORD ul_reason_for_call, LPVOID lpReserved) {
    if (ul_reason_for_call == DLL_PROCESS_ATTACH) {
        g_hModule = hModule;
        DisableThreadLibraryCalls(hModule);
    } else if (ul_reason_for_call == DLL_PROCESS_DETACH) {
        if (lpReserved == nullptr) {
            g_stopRequested.store(true, std::memory_order_release);
            SignalWakeEvent();
        }
    }
    return TRUE;
}
