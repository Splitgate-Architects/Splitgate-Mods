// ============================================================================
// MapLoader Native Helper DLL (maploader_native.cpp)
// Target: Splitgate 2 / Splitgate: Arena Reloaded (PortalWars2-Win64-Shipping)
//
// Loaded directly inside PortalWars2-Win64-Shipping.exe via Lua's
// `package.loadlib(".../maploader_native.dll", "<export>")` with ZERO
// UE4SS C++ SDK / Lua ABI coupling (never touches lua_State*).
//
// Responsibilities (all executed synchronously on GameThread, < 1 ms):
//   1) One-shot dynamic PE resolver (zero hardcoded RVAs):
//        - UOF1047CloudSaveSubsystem::GetBakedUgcDirectory
//        - UOF1047CloudSaveSubsystem::GetBakedUgcManifestPath
//        - UOF1047CloudSaveSubsystem::ResolveSavePath
//        - UOF1047CloudSaveSubsystem::LoadManifestFromPath
//        - UOF1047CloudSaveSubsystem::BakedUgcManifest member offset
//        - FString::ResizeTo (UE GMalloc-native), IFileManager::Get,
//          FFileHelper::LoadFileToString, GMalloc
//   2) Surgical 18-byte trampoline hook on ResolveSavePath:
//        - If Save.RelativePath is an absolute Windows path (X:/..., \\...),
//          returns it directly (UE GMalloc-allocated FString) without
//          prepending "../../../PortalWars2/Content/BakedUgc".
//        - Stock baked maps ("MapCreator/<guid>/<guid>.bin") and user
//          CloudSave maps pass straight through to the original function.
//   3) Reads original BakedUgcManifest.json directly from .pak via UE's own
//      IFileManager::Get().CreateFileReader() so `keep_baked_maps` can be
//      toggled live without shipping a hardcoded copy of the 17 stock maps.
//   4) Fast UTF-8/UTF-16 .bin folder scanner (with optional recursive
//      subfolders, optional <map>.json sidecar metadata, deterministic UUIDs,
//      change-signature fast path, and real file mtime -> ISO-8601 CreatedAt).
//   5) Writes _runtime/MapLoaderManifest.json atomically and calls the game's
//      own LoadManifestFromPath into UOF1047CloudSaveSubsystem->BakedUgcManifest
//      (zero CloudSaveManifest.json pollution, zero manual UE struct allocation).
//   6) Validates and invokes UPortalWarsUIMapBrowserListingProviderUGC::Refresh
//      (vtable +0x2F8) so open Community tab tiles update live on screen.
//
// Build (MSVC x64 Developer Command Prompt):
//   cl /nologo /O2 /MT /EHsc /std:c++17 /LD /DNDEBUG maploader_native.cpp ^
//      /Fe:..\maploader_native.dll
// ============================================================================

#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>
#include <process.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <ctime>
#include <filesystem>
#include <fstream>
#include <iomanip>
#include <mutex>
#include <sstream>
#include <string>
#include <unordered_map>
#include <unordered_set>
#include <vector>

namespace fs = std::filesystem;

namespace {

// ----------------------------------------------------------------------------
// UE5 ABI Minimal Layouts (verified against PortalWars2-Win64-Shipping.exe)
// ----------------------------------------------------------------------------

struct FString {
    wchar_t* Data = nullptr;
    int32_t ArrayNum = 0;
    int32_t ArrayMax = 0;
};

struct FArchiveVTable {
    void* Destructor; // +0x00: scalar deleting destructor (rcx, edx=1)
};

struct FArchive {
    FArchiveVTable* VTable;
};

struct IFileManagerVTable {
    void* Pad[3];
    FArchive* (*CreateFileReader)(void* self, const wchar_t* Filename, uint32_t ReadFlags); // +0x18
};

struct IFileManager {
    IFileManagerVTable* VTable;
};

struct FMallocVTable {
    void* Pad[10];
    void (*Free)(void* self, void* Original); // +0x50
};

struct FMalloc {
    FMallocVTable* VTable;
};

using FnGetFStringOut       = FString* (*)(FString* outStr);
using FnResolveSavePath     = FString* (*)(FString* outPath, const FString* relativePath, bool bIsBaked);
using FnLoadManifestFromPath = bool (*)(const FString* manifestPath, void* outManifest);
using FnFStringResizeTo     = void (*)(FString* str, int32_t newMax);
using FnGetFileManager      = IFileManager* (*)();
using FnLoadFileToString    = bool (*)(FString* outResult, FArchive* reader, uint32_t verifyFlags);
using FnCreateGMalloc       = void (*)();
using FnProviderRefresh     = void (*)(void* provider);

// ----------------------------------------------------------------------------
// Global State
// ----------------------------------------------------------------------------

HMODULE g_hModule = nullptr;
std::mutex g_mutex;
std::mutex g_manifestFileMutex;
fs::path g_runtimeDir;

struct ScannedMap {
    std::string relPath;       // relative to maps_folder (forward slashes)
    std::string absPath;       // absolute Windows path (forward slashes)
    std::string fileName;      // display name in Community tab
    std::string author;        // AuthorDisplayName
    std::string fileId;        // deterministic UUID from relPath
    std::string saveId;        // deterministic UUID from (relPath, size, mtime)
    std::string createdAt;     // ISO-8601 UTC from file mtime
    std::string sortNameLower; // precomputed lowercase display name for zero-alloc sort
    std::string sortRelLower;  // precomputed lowercase relPath for zero-alloc sort
    uint64_t fileSize = 0;
    int64_t mtimeTicks = 0;
    bool fromInfoJson = false; // true if name or author came from embedded info.json
};

struct CachedZipMeta {
    uint64_t fileSize = 0;
    int64_t mtimeTicks = 0;
    bool hasInfoJson = false;
    std::string infoName;
    std::string infoAuthor;
};

struct CachedSidecarMeta {
    uint64_t fileSize = 0;
    int64_t mtimeTicks = 0;
    std::string sidecarName;
    std::string sidecarAuthor;
};

std::unordered_map<std::string, CachedZipMeta> g_zipMetaCache;
std::unordered_map<std::string, CachedSidecarMeta> g_sidecarCache;

struct NativeState {
    bool initialized = false;
    bool ok = false;
    bool hookInstalled = false;
    bool hookBypassed = false;

    uint8_t* moduleBase = nullptr;
    double scanMs = 0.0;
    std::string lastError;

    // Resolved engine addresses
    FnGetFStringOut fnGetBakedUgcDir = nullptr;
    FnGetFStringOut fnGetBakedUgcManifestPath = nullptr;
    uint8_t* pResolveSavePath = nullptr;
    FnResolveSavePath fnOrigResolveSavePath = nullptr;
    FnLoadManifestFromPath fnLoadManifestFromPath = nullptr;
    FnFStringResizeTo fnFStringResizeTo = nullptr;
    FnGetFileManager fnGetFileManager = nullptr;
    FnLoadFileToString fnLoadFileToString = nullptr;
    FMalloc** ppGMalloc = nullptr;
    FnCreateGMalloc fnCreateGMalloc = nullptr;
    uint32_t bakedManifestOffset = 0xA0;

    // Hook trampoline state
    uint8_t origPrologue[18]{};
    uint8_t* trampoline = nullptr;

    // Cached original BakedUgcManifest.json "Files" raw JSON array inner text (from .pak)
    bool pakSnapshotAttempted = false;
    std::string pakFilesInnerJson;
    int pakMapCount = 0;

    // Last applied scan state (for O(1) change detection on tab open)
    std::string lastSignature;
    std::string lastMapsDir;
    std::string lastManifestPath;
    bool lastKeepBaked = false;
    int lastCustomCount = 0;
    int lastTotalCount = 0;
    int lastSkippedCount = 0;
    int lastManifestAppliedCount = 0;
    bool lastLoadOk = false;
    bool lastWasNoop = false;
    bool lastStatusWrittenAsNoop = false;
    bool lastUiRefreshed = false;
    double lastOpMs = 0.0;
    std::vector<ScannedMap> lastMaps;
};

NativeState g_state;
std::atomic<FnFStringResizeTo> g_hookResizeTo{ nullptr };
std::atomic<FnResolveSavePath> g_hookOrigResolve{ nullptr };
std::atomic<bool> g_hookEnabled{ false };

// ----------------------------------------------------------------------------
// UTF-8 / UTF-16 & Utility Helpers
// ----------------------------------------------------------------------------

std::string WideToUtf8(const std::wstring& w) {
    if (w.empty()) return {};
    int len = WideCharToMultiByte(CP_UTF8, 0, w.data(), (int)w.size(), nullptr, 0, nullptr, nullptr);
    if (len <= 0) return {};
    std::string out((size_t)len, '\0');
    WideCharToMultiByte(CP_UTF8, 0, w.data(), (int)w.size(), out.data(), len, nullptr, nullptr);
    return out;
}

std::wstring Utf8ToWide(const std::string& s) {
    if (s.empty()) return {};
    int len = MultiByteToWideChar(CP_UTF8, 0, s.data(), (int)s.size(), nullptr, 0);
    if (len <= 0) return {};
    std::wstring out((size_t)len, L'\0');
    MultiByteToWideChar(CP_UTF8, 0, s.data(), (int)s.size(), out.data(), len);
    return out;
}

std::string Trim(const std::string& s) {
    size_t a = 0;
    while (a < s.size() && (unsigned char)s[a] <= ' ') ++a;
    size_t b = s.size();
    while (b > a && (unsigned char)s[b - 1] <= ' ') --b;
    return s.substr(a, b - a);
}

std::string ToLowerAscii(std::string s) {
    for (char& c : s) {
        if (c >= 'A' && c <= 'Z') c = (char)(c - 'A' + 'a');
    }
    return s;
}

std::string NormalizeSlashes(std::string s) {
    std::replace(s.begin(), s.end(), '\\', '/');
    return s;
}

std::string JsonEscape(const std::string& s) {
    std::string out;
    out.reserve(s.size() + 16);
    for (unsigned char c : s) {
        switch (c) {
            case '"':  out += "\\\""; break;
            case '\\': out += "\\\\"; break;
            case '\b': out += "\\b";  break;
            case '\f': out += "\\f";  break;
            case '\n': out += "\\n";  break;
            case '\r': out += "\\r";  break;
            case '\t': out += "\\t";  break;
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

fs::path ResolveModDir() {
    wchar_t buf[MAX_PATH * 4]{};
    DWORD len = GetModuleFileNameW(g_hModule, buf, (DWORD)(sizeof(buf) / sizeof(buf[0])));
    if (len > 0) {
        return fs::path(std::wstring(buf, len)).parent_path();
    }
    return fs::current_path();
}

const fs::path& GetRuntimeDirLocked() {
    if (g_runtimeDir.empty()) {
        g_runtimeDir = ResolveModDir() / L"_runtime";
        std::error_code ec;
        fs::create_directories(g_runtimeDir, ec);
    }
    return g_runtimeDir;
}

bool WriteAllAtomic(const fs::path& path, const std::string& content) {
    std::error_code ec;
    fs::create_directories(path.parent_path(), ec);
    fs::path tmp = path;
    tmp += L".tmp";
    {
        std::ofstream f(tmp, std::ios::binary | std::ios::trunc);
        if (!f.is_open()) return false;
        f.write(content.data(), (std::streamsize)content.size());
        if (!f.good()) return false;
    }
    if (!MoveFileExW(tmp.c_str(), path.c_str(), MOVEFILE_REPLACE_EXISTING)) {
        std::ofstream f(path, std::ios::binary | std::ios::trunc);
        if (!f.is_open()) return false;
        f.write(content.data(), (std::streamsize)content.size());
        return f.good();
    }
    return true;
}

bool IsReadableAddress(const void* ptr, size_t size) {
    if (!ptr) return false;
    MEMORY_BASIC_INFORMATION mbi{};
    if (VirtualQuery(ptr, &mbi, sizeof(mbi)) == 0) return false;
    if (mbi.State != MEM_COMMIT) return false;
    if (mbi.Protect & (PAGE_NOACCESS | PAGE_GUARD)) return false;
    const uintptr_t addr = (uintptr_t)ptr;
    const uintptr_t end = (uintptr_t)mbi.BaseAddress + mbi.RegionSize;
    return (addr + size) <= end;
}

uint64_t ParseHexAddress(const std::string& s) {
    std::string t = Trim(s);
    if (t.empty()) return 0;
    char* endp = nullptr;
    unsigned long long val = std::strtoull(t.c_str(), &endp, 0);
    if (endp == t.c_str()) return 0;
    return (uint64_t)val;
}

// ----------------------------------------------------------------------------
// Deterministic 128-bit UUID Generator (FNV-1a 64 x 2 + SplitMix64 avalanche)
// ----------------------------------------------------------------------------

uint64_t SplitMix64(uint64_t x) {
    x += 0x9E3779B97F4A7C15ULL;
    x = (x ^ (x >> 30)) * 0xBF58476D1CE4E5B9ULL;
    x = (x ^ (x >> 27)) * 0x94D049BB133111EBULL;
    return x ^ (x >> 31);
}

uint64_t Fnv1a64(const void* data, size_t len, uint64_t seed) {
    uint64_t h = seed;
    const auto* p = static_cast<const uint8_t*>(data);
    for (size_t i = 0; i < len; ++i) {
        h ^= (uint64_t)p[i];
        h *= 0x100000001B3ULL;
    }
    return h;
}

std::string MakeDeterministicUuid(const std::string& key) {
    uint64_t h1 = SplitMix64(Fnv1a64(key.data(), key.size(), 0xCBF29CE484222325ULL));
    uint64_t h2 = SplitMix64(Fnv1a64(key.data(), key.size(), 0x84222325CBF29CE4ULL) ^ (h1 >> 1));

    // Set RFC 4122 version 4 and variant 1 bits for clean UUID formatting
    h1 = (h1 & 0xFFFFFFFFFFFF0FFFULL) | 0x0000000000004000ULL;
    h2 = (h2 & 0x3FFFFFFFFFFFFFFFULL) | 0x8000000000000000ULL;

    char buf[40];
    std::snprintf(buf, sizeof(buf),
        "%08x-%04x-%04x-%04x-%012llx",
        (uint32_t)(h1 >> 32),
        (uint32_t)((h1 >> 16) & 0xFFFF),
        (uint32_t)(h1 & 0xFFFF),
        (uint32_t)((h2 >> 48) & 0xFFFF),
        (unsigned long long)(h2 & 0xFFFFFFFFFFFFULL));
    return std::string(buf);
}

std::string FileTimeToIso8601(const FILETIME& ft) {
    SYSTEMTIME st{};
    if (!FileTimeToSystemTime(&ft, &st)) {
        return "2026-01-01T00:00:00.000Z";
    }
    char buf[32];
    std::snprintf(buf, sizeof(buf), "%04u-%02u-%02uT%02u:%02u:%02u.%03uZ",
        (unsigned)st.wYear, (unsigned)st.wMonth, (unsigned)st.wDay,
        (unsigned)st.wHour, (unsigned)st.wMinute, (unsigned)st.wSecond,
        (unsigned)st.wMilliseconds);
    return std::string(buf);
}

// ----------------------------------------------------------------------------
// Minimal JSON String Field Extractor (for embedded info.json, optional
// <mapname>.json sidecars, and BakedUgcManifest.json "Files" array)
// ----------------------------------------------------------------------------

void AppendUtf8Codepoint(std::string& out, uint32_t cp) {
    if (cp <= 0x7F) {
        out.push_back((char)cp);
    } else if (cp <= 0x7FF) {
        out.push_back((char)(0xC0 | (cp >> 6)));
        out.push_back((char)(0x80 | (cp & 0x3F)));
    } else if (cp <= 0xFFFF) {
        out.push_back((char)(0xE0 | (cp >> 12)));
        out.push_back((char)(0x80 | ((cp >> 6) & 0x3F)));
        out.push_back((char)(0x80 | (cp & 0x3F)));
    } else if (cp <= 0x10FFFF) {
        out.push_back((char)(0xF0 | (cp >> 18)));
        out.push_back((char)(0x80 | ((cp >> 12) & 0x3F)));
        out.push_back((char)(0x80 | ((cp >> 6) & 0x3F)));
        out.push_back((char)(0x80 | (cp & 0x3F)));
    }
}

bool ParseHex4(const std::string& s, size_t pos, uint32_t& out) {
    if (pos + 4 > s.size()) return false;
    uint32_t v = 0;
    for (int i = 0; i < 4; ++i) {
        char c = s[pos + i];
        uint32_t d = 0;
        if (c >= '0' && c <= '9') d = (uint32_t)(c - '0');
        else if (c >= 'a' && c <= 'f') d = (uint32_t)(c - 'a' + 10);
        else if (c >= 'A' && c <= 'F') d = (uint32_t)(c - 'A' + 10);
        else return false;
        v = (v << 4) | d;
    }
    out = v;
    return true;
}

bool ReadJsonStringToken(const std::string& s, size_t& pos, std::string& outVal) {
    if (pos >= s.size() || s[pos] != '"') return false;
    ++pos;
    std::string val;
    while (pos < s.size()) {
        char c = s[pos++];
        if (c == '\\') {
            if (pos >= s.size()) return false;
            char e = s[pos++];
            switch (e) {
                case '"':  val.push_back('"'); break;
                case '\\': val.push_back('\\'); break;
                case '/':  val.push_back('/'); break;
                case 'b':  val.push_back('\b'); break;
                case 'f':  val.push_back('\f'); break;
                case 'n':  val.push_back('\n'); break;
                case 'r':  val.push_back('\r'); break;
                case 't':  val.push_back('\t'); break;
                case 'u': {
                    uint32_t cp = 0;
                    if (!ParseHex4(s, pos, cp)) return false;
                    pos += 4;
                    if (cp >= 0xD800 && cp <= 0xDBFF && pos + 6 <= s.size() && s[pos] == '\\' && s[pos + 1] == 'u') {
                        uint32_t lo = 0;
                        if (ParseHex4(s, pos + 2, lo) && lo >= 0xDC00 && lo <= 0xDFFF) {
                            pos += 6;
                            cp = 0x10000 + (((cp - 0xD800) << 10) | (lo - 0xDC00));
                        }
                    }
                    AppendUtf8Codepoint(val, cp);
                    break;
                }
                default:
                    val.push_back(e);
                    break;
            }
        } else if (c == '"') {
            outVal = std::move(val);
            return true;
        } else if ((unsigned char)c < 0x20) {
            return false; // unescaped control char in malformed JSON
        } else {
            val.push_back(c);
        }
    }
    return false;
}

bool ExtractJsonStringField(const std::string& jsonRaw, const std::string& key, std::string& outVal) {
    // Strip optional UTF-8 BOM
    size_t pos = 0;
    if (jsonRaw.size() >= 3 &&
        (unsigned char)jsonRaw[0] == 0xEF &&
        (unsigned char)jsonRaw[1] == 0xBB &&
        (unsigned char)jsonRaw[2] == 0xBF) {
        pos = 3;
    }

    auto skipWs = [&]() {
        while (pos < jsonRaw.size() && (unsigned char)jsonRaw[pos] <= ' ') ++pos;
    };

    skipWs();
    if (pos >= jsonRaw.size() || jsonRaw[pos] != '{') return false;

    int braceDepth = 0;
    int bracketDepth = 0;
    while (pos < jsonRaw.size()) {
        skipWs();
        if (pos >= jsonRaw.size()) break;
        char c = jsonRaw[pos];
        if (c == '{') { ++braceDepth; ++pos; continue; }
        if (c == '}') { --braceDepth; ++pos; if (braceDepth <= 0) break; continue; }
        if (c == '[') { ++bracketDepth; ++pos; continue; }
        if (c == ']') { --bracketDepth; ++pos; continue; }

        if (c == '"') {
            std::string tok;
            if (!ReadJsonStringToken(jsonRaw, pos, tok)) return false;
            skipWs();
            if (braceDepth == 1 && bracketDepth == 0 && pos < jsonRaw.size() && jsonRaw[pos] == ':') {
                ++pos;
                skipWs();
                if (tok == key) {
                    if (pos < jsonRaw.size() && jsonRaw[pos] == '"') {
                        return ReadJsonStringToken(jsonRaw, pos, outVal);
                    }
                    return false; // key present with non-string value (e.g. null)
                }
            }
            continue;
        }
        ++pos;
    }
    return false;
}

// ----------------------------------------------------------------------------
// Lightweight Zero-Dependency ZIP + RFC 1951 Raw DEFLATE Reader
// Reads ONLY `info.json` from a .bin archive via EOCD -> Central Directory ->
// Local File Header (~1-2 KB disk I/O total, never extracts Screenshot/World).
// ----------------------------------------------------------------------------

struct DeflateBitReader {
    const uint8_t* data = nullptr;
    size_t size = 0;
    size_t bytePos = 0;
    uint32_t bitBuf = 0;
    int bitCount = 0;

    bool EnsureBits(int n) {
        while (bitCount < n) {
            if (bytePos >= size) return false;
            bitBuf |= ((uint32_t)data[bytePos++]) << bitCount;
            bitCount += 8;
        }
        return true;
    }

    bool ReadBits(int n, uint32_t& out) {
        if (n == 0) { out = 0; return true; }
        if (!EnsureBits(n)) return false;
        out = bitBuf & ((1u << n) - 1u);
        bitBuf >>= n;
        bitCount -= n;
        return true;
    }

    void AlignToByte() {
        int drop = bitCount & 7;
        bitBuf >>= drop;
        bitCount -= drop;
    }

    bool ReadAlignedBytes(void* dst, size_t n) {
        AlignToByte();
        auto* out = static_cast<uint8_t*>(dst);
        size_t i = 0;
        while (i < n && bitCount >= 8) {
            out[i++] = (uint8_t)(bitBuf & 0xFFu);
            bitBuf >>= 8;
            bitCount -= 8;
        }
        if (i < n) {
            size_t rem = n - i;
            if (bytePos + rem > size) return false;
            std::memcpy(out + i, data + bytePos, rem);
            bytePos += rem;
        }
        return true;
    }
};

struct HuffmanTable {
    static constexpr int kMaxBits = 15;
    int count[kMaxBits + 1]{};
    uint16_t symbols[288]{};
    int maxLen = 0;

    bool Build(const uint8_t* lengths, int numSymbols) {
        std::memset(count, 0, sizeof(count));
        maxLen = 0;
        for (int i = 0; i < numSymbols; ++i) {
            int len = lengths[i];
            if (len > kMaxBits) return false;
            if (len > 0) {
                ++count[len];
                if (len > maxLen) maxLen = len;
            }
        }
        if (maxLen == 0) return true;

        // Check over-subscribed tree
        int left = 1;
        for (int len = 1; len <= kMaxBits; ++len) {
            left <<= 1;
            left -= count[len];
            if (left < 0) return false;
        }

        int offsets[kMaxBits + 1]{};
        for (int len = 1; len < kMaxBits; ++len) {
            offsets[len + 1] = offsets[len] + count[len];
        }
        for (int sym = 0; sym < numSymbols; ++sym) {
            int len = lengths[sym];
            if (len > 0) {
                symbols[offsets[len]++] = (uint16_t)sym;
            }
        }
        return true;
    }

    bool Decode(DeflateBitReader& br, uint32_t& outSym) const {
        int code = 0;
        int first = 0;
        int index = 0;
        for (int len = 1; len <= maxLen; ++len) {
            uint32_t bit = 0;
            if (!br.ReadBits(1, bit)) return false;
            code |= (int)bit;
            int cnt = count[len];
            if (code - cnt < first) {
                outSym = symbols[index + (code - first)];
                return true;
            }
            index += cnt;
            first += cnt;
            first <<= 1;
            code <<= 1;
        }
        return false;
    }
};

bool InflateRawDeflate(const uint8_t* src, size_t srcLen, std::string& out, size_t maxOutBytes) {
    out.clear();
    DeflateBitReader br{ src, srcLen, 0, 0, 0 };

    static const uint16_t kLenBase[29] = {
        3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31,
        35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258
    };
    static const uint8_t kLenExtra[29] = {
        0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2,
        3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0
    };
    static const uint16_t kDistBase[30] = {
        1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193,
        257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145,
        8193, 12289, 16385, 24577
    };
    static const uint8_t kDistExtra[30] = {
        0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6,
        7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13
    };
    static const uint8_t kCodeLenOrder[19] = {
        16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15
    };

    uint32_t bfinal = 0;
    do {
        uint32_t btype = 0;
        if (!br.ReadBits(1, bfinal) || !br.ReadBits(2, btype)) return false;

        if (btype == 0) {
            uint16_t hdr[2]{};
            if (!br.ReadAlignedBytes(hdr, 4)) return false;
            if ((uint16_t)(hdr[0] ^ 0xFFFFu) != hdr[1]) return false;
            size_t len = hdr[0];
            if (out.size() + len > maxOutBytes) return false;
            size_t oldSz = out.size();
            out.resize(oldSz + len);
            if (len > 0 && !br.ReadAlignedBytes(out.data() + oldSz, len)) return false;
        } else if (btype == 1 || btype == 2) {
            HuffmanTable litLenTab{}, distTab{};
            if (btype == 1) {
                uint8_t ll[288]{};
                for (int i = 0; i <= 143; ++i) ll[i] = 8;
                for (int i = 144; i <= 255; ++i) ll[i] = 9;
                for (int i = 256; i <= 279; ++i) ll[i] = 7;
                for (int i = 280; i <= 287; ++i) ll[i] = 8;
                uint8_t dl[32]{};
                for (int i = 0; i < 32; ++i) dl[i] = 5;
                if (!litLenTab.Build(ll, 288) || !distTab.Build(dl, 32)) return false;
            } else {
                uint32_t hlit = 0, hdist = 0, hclen = 0;
                if (!br.ReadBits(5, hlit) || !br.ReadBits(5, hdist) || !br.ReadBits(4, hclen)) return false;
                int numLit = (int)hlit + 257;
                int numDist = (int)hdist + 1;
                int numCode = (int)hclen + 4;
                if (numLit > 286 || numDist > 30) return false;

                uint8_t codeLens[19]{};
                for (int i = 0; i < numCode; ++i) {
                    uint32_t v = 0;
                    if (!br.ReadBits(3, v)) return false;
                    codeLens[kCodeLenOrder[i]] = (uint8_t)v;
                }
                HuffmanTable codeTab{};
                if (!codeTab.Build(codeLens, 19)) return false;

                uint8_t lengths[316]{};
                int total = numLit + numDist;
                int idx = 0;
                while (idx < total) {
                    uint32_t sym = 0;
                    if (!codeTab.Decode(br, sym)) return false;
                    if (sym < 16) {
                        lengths[idx++] = (uint8_t)sym;
                    } else if (sym == 16) {
                        if (idx == 0) return false;
                        uint32_t rep = 0;
                        if (!br.ReadBits(2, rep)) return false;
                        int cnt = (int)rep + 3;
                        if (idx + cnt > total) return false;
                        uint8_t prev = lengths[idx - 1];
                        for (int k = 0; k < cnt; ++k) lengths[idx++] = prev;
                    } else if (sym == 17) {
                        uint32_t rep = 0;
                        if (!br.ReadBits(3, rep)) return false;
                        int cnt = (int)rep + 3;
                        if (idx + cnt > total) return false;
                        for (int k = 0; k < cnt; ++k) lengths[idx++] = 0;
                    } else if (sym == 18) {
                        uint32_t rep = 0;
                        if (!br.ReadBits(7, rep)) return false;
                        int cnt = (int)rep + 11;
                        if (idx + cnt > total) return false;
                        for (int k = 0; k < cnt; ++k) lengths[idx++] = 0;
                    } else {
                        return false;
                    }
                }
                if (!litLenTab.Build(lengths, numLit) || !distTab.Build(lengths + numLit, numDist)) return false;
            }

            while (true) {
                uint32_t sym = 0;
                if (!litLenTab.Decode(br, sym)) return false;
                if (sym < 256) {
                    if (out.size() >= maxOutBytes) return false;
                    out.push_back((char)sym);
                } else if (sym == 256) {
                    break;
                } else if (sym <= 285) {
                    int li = (int)(sym - 257);
                    uint32_t extra = 0;
                    if (!br.ReadBits(kLenExtra[li], extra)) return false;
                    size_t copyLen = (size_t)kLenBase[li] + extra;

                    uint32_t dsym = 0;
                    if (!distTab.Decode(br, dsym) || dsym >= 30) return false;
                    uint32_t dextra = 0;
                    if (!br.ReadBits(kDistExtra[dsym], dextra)) return false;
                    size_t dist = (size_t)kDistBase[dsym] + dextra;

                    if (dist == 0 || dist > out.size() || out.size() + copyLen > maxOutBytes) return false;
                    for (size_t k = 0; k < copyLen; ++k) {
                        char ch = out[out.size() - dist];
                        out.push_back(ch);
                    }
                } else {
                    return false;
                }
            }
        } else {
            return false;
        }
    } while (!bfinal);

    return true;
}

bool ReadExactAt(HANDLE hFile, uint64_t offset, void* dst, uint32_t size) {
    if (size == 0) return true;
    LARGE_INTEGER li{};
    li.QuadPart = (LONGLONG)offset;
    if (!SetFilePointerEx(hFile, li, nullptr, FILE_BEGIN)) return false;
    DWORD got = 0;
    return ReadFile(hFile, dst, size, &got, nullptr) && got == size;
}

bool IsInfoJsonZipEntryName(const std::string& rawName) {
    std::string n = ToLowerAscii(NormalizeSlashes(rawName));
    while (n.size() >= 2 && n[0] == '.' && n[1] == '/') n.erase(0, 2);
    while (!n.empty() && n[0] == '/') n.erase(0, 1);
    return n == "info.json";
}

// Reads ONLY `info.json` from a ZIP-format .bin file using minimal tail + entry I/O.
bool ReadInfoJsonFromZipHandle(HANDLE hFile, uint64_t fileSize, std::string& outJson) {
    outJson.clear();
    if (hFile == INVALID_HANDLE_VALUE || fileSize < 22) return false;

    // 1) Locate End of Central Directory (EOCD: PK\x05\x06) near end of file.
    //    First read only the last 4 KB (covers 99.99% of ZIPs in a single read).
    auto findEocd = [&](uint64_t tailLimit, uint32_t& outCdSize, uint32_t& outCdOffset, uint16_t& outEntries) -> bool {
        const uint32_t tailLen = (uint32_t)std::min<uint64_t>(fileSize, tailLimit);
        const uint64_t tailStart = fileSize - tailLen;
        std::vector<uint8_t> tail(tailLen);
        if (!ReadExactAt(hFile, tailStart, tail.data(), tailLen)) return false;

        for (int64_t i = (int64_t)tailLen - 22; i >= 0; --i) {
            if (tail[i] == 0x50 && tail[i + 1] == 0x4B && tail[i + 2] == 0x05 && tail[i + 3] == 0x06) {
                uint16_t commentLen = 0;
                std::memcpy(&commentLen, tail.data() + i + 20, 2);
                if ((uint64_t)i + 22 + commentLen == tailLen) {
                    std::memcpy(&outEntries, tail.data() + i + 10, 2);
                    std::memcpy(&outCdSize, tail.data() + i + 12, 4);
                    std::memcpy(&outCdOffset, tail.data() + i + 16, 4);
                    return true;
                }
            }
        }
        return false;
    };

    uint32_t cdSize = 0, cdOffset = 0;
    uint16_t numEntries = 0;
    if (!findEocd(4096, cdSize, cdOffset, numEntries)) {
        if (fileSize <= 4096 || !findEocd(65558, cdSize, cdOffset, numEntries)) {
            return false;
        }
    }

    if (cdSize == 0 || cdSize > 1024 * 1024 || (uint64_t)cdOffset + cdSize > fileSize) {
        return false;
    }

    // 2) Read ONLY Central Directory and find `info.json`
    std::vector<uint8_t> cd(cdSize);
    if (!ReadExactAt(hFile, cdOffset, cd.data(), cdSize)) return false;

    constexpr uint32_t kMaxInfoJsonBytes = 65536;
    uint16_t method = 0;
    uint32_t compSize = 0, uncompSize = 0, localHdrOff = 0;
    bool found = false;

    size_t pos = 0;
    for (uint16_t e = 0; e < numEntries && pos + 46 <= cd.size(); ++e) {
        if (!(cd[pos] == 0x50 && cd[pos + 1] == 0x4B && cd[pos + 2] == 0x01 && cd[pos + 3] == 0x02)) {
            break;
        }
        uint16_t eMethod = 0, nameLen = 0, extraLen = 0, commentLen = 0;
        uint32_t eComp = 0, eUncomp = 0, eLocalOff = 0;
        std::memcpy(&eMethod, cd.data() + pos + 10, 2);
        std::memcpy(&eComp, cd.data() + pos + 20, 4);
        std::memcpy(&eUncomp, cd.data() + pos + 24, 4);
        std::memcpy(&nameLen, cd.data() + pos + 28, 2);
        std::memcpy(&extraLen, cd.data() + pos + 30, 2);
        std::memcpy(&commentLen, cd.data() + pos + 32, 2);
        std::memcpy(&eLocalOff, cd.data() + pos + 42, 4);

        const size_t nextPos = pos + 46 + nameLen + extraLen + commentLen;
        if (nextPos > cd.size()) break;

        if (nameLen > 0 && nameLen <= 256) {
            std::string entryName(reinterpret_cast<const char*>(cd.data() + pos + 46), nameLen);
            if (IsInfoJsonZipEntryName(entryName)) {
                method = eMethod;
                compSize = eComp;
                uncompSize = eUncomp;
                localHdrOff = eLocalOff;
                found = true;
                break;
            }
        }
        pos = nextPos;
    }

    if (!found) return false;
    if (compSize == 0 || compSize > kMaxInfoJsonBytes || uncompSize > kMaxInfoJsonBytes) return false;
    if (method != 0 && method != 8) return false;

    // 3) Read Local File Header + compressed payload of `info.json` ONLY
    if ((uint64_t)localHdrOff + 30 > fileSize) return false;
    uint8_t lfh[30]{};
    if (!ReadExactAt(hFile, localHdrOff, lfh, 30)) return false;
    if (!(lfh[0] == 0x50 && lfh[1] == 0x4B && lfh[2] == 0x03 && lfh[3] == 0x04)) return false;

    uint16_t lfhNameLen = 0, lfhExtraLen = 0;
    std::memcpy(&lfhNameLen, lfh + 26, 2);
    std::memcpy(&lfhExtraLen, lfh + 28, 2);
    const uint64_t dataOff = (uint64_t)localHdrOff + 30 + lfhNameLen + lfhExtraLen;
    if (dataOff + compSize > fileSize) return false;

    std::vector<uint8_t> payload(compSize);
    if (!ReadExactAt(hFile, dataOff, payload.data(), compSize)) return false;

    if (method == 0) {
        outJson.assign(reinterpret_cast<const char*>(payload.data()), payload.size());
    } else {
        if (!InflateRawDeflate(payload.data(), payload.size(), outJson, kMaxInfoJsonBytes)) {
            outJson.clear();
            return false;
        }
    }

    // Strip optional UTF-8 BOM
    if (outJson.size() >= 3 &&
        (unsigned char)outJson[0] == 0xEF &&
        (unsigned char)outJson[1] == 0xBB &&
        (unsigned char)outJson[2] == 0xBF) {
        outJson.erase(0, 3);
    }
    return !outJson.empty();
}

// Extracts the inner contents of `"Files": [ ... ]` from BakedUgcManifest.json
// and counts top-level `{ ... }` objects inside it.
bool ExtractFilesArrayInnerJson(const std::string& manifestJson, std::string& outInner, int& outCount) {
    outInner.clear();
    outCount = 0;
    size_t keyPos = manifestJson.find("\"Files\"");
    if (keyPos == std::string::npos) return false;
    size_t bracketStart = manifestJson.find('[', keyPos);
    if (bracketStart == std::string::npos) return false;

    int depthBracket = 0;
    int depthBrace = 0;
    bool inString = false;
    bool escaped = false;
    size_t bracketEnd = std::string::npos;

    for (size_t i = bracketStart; i < manifestJson.size(); ++i) {
        char c = manifestJson[i];
        if (inString) {
            if (escaped) {
                escaped = false;
            } else if (c == '\\') {
                escaped = true;
            } else if (c == '"') {
                inString = false;
            }
            continue;
        }
        if (c == '"') {
            inString = true;
        } else if (c == '[') {
            ++depthBracket;
        } else if (c == ']') {
            --depthBracket;
            if (depthBracket == 0) {
                bracketEnd = i;
                break;
            }
        } else if (c == '{') {
            if (depthBracket == 1 && depthBrace == 0) {
                ++outCount;
            }
            ++depthBrace;
        } else if (c == '}') {
            --depthBrace;
        }
    }

    if (bracketEnd == std::string::npos || bracketEnd <= bracketStart) return false;
    outInner = Trim(manifestJson.substr(bracketStart + 1, bracketEnd - bracketStart - 1));
    return true;
}

// ----------------------------------------------------------------------------
// UE5 Free Helper (for temporary FStrings returned by engine helpers)
// ----------------------------------------------------------------------------

void FreeUeFString(FString& str) {
    if (!str.Data) return;
    if (g_state.ppGMalloc) {
        FMalloc* gm = *g_state.ppGMalloc;
        if (!gm && g_state.fnCreateGMalloc) {
            g_state.fnCreateGMalloc();
            gm = *g_state.ppGMalloc;
        }
        if (gm && gm->VTable && gm->VTable->Free) {
            gm->VTable->Free(gm, str.Data);
        }
    }
    str.Data = nullptr;
    str.ArrayNum = 0;
    str.ArrayMax = 0;
}

// ----------------------------------------------------------------------------
// Dynamic PE Section & Xref Scanner (Zero Hardcoded RVAs!)
// ----------------------------------------------------------------------------

struct SectionSpan {
    const uint8_t* start = nullptr;
    size_t size = 0;
};

bool FindPeSections(const uint8_t* base, SectionSpan& textSec, SectionSpan& rdataSec) {
    if (!base) return false;
    const auto* dos = reinterpret_cast<const IMAGE_DOS_HEADER*>(base);
    if (dos->e_magic != IMAGE_DOS_SIGNATURE) return false;
    const auto* nt = reinterpret_cast<const IMAGE_NT_HEADERS64*>(base + dos->e_lfanew);
    if (nt->Signature != IMAGE_NT_SIGNATURE) return false;

    const auto* sec = IMAGE_FIRST_SECTION(nt);
    for (WORD i = 0; i < nt->FileHeader.NumberOfSections; ++i, ++sec) {
        char name[9]{};
        std::memcpy(name, sec->Name, 8);
        const size_t spanSize = sec->Misc.VirtualSize ? sec->Misc.VirtualSize : sec->SizeOfRawData;
        if (std::strcmp(name, ".text") == 0) {
            textSec = { base + sec->VirtualAddress, spanSize };
        } else if (std::strcmp(name, ".rdata") == 0) {
            rdataSec = { base + sec->VirtualAddress, spanSize };
        }
    }
    return textSec.start && rdataSec.start;
}

const uint8_t* FindExactWideString(const SectionSpan& span, const wchar_t* literal) {
    if (!span.start || !literal) return nullptr;
    const size_t charCount = std::wcslen(literal) + 1; // include trailing null
    const size_t needleBytes = charCount * sizeof(wchar_t);
    if (needleBytes > span.size) return nullptr;

    const auto* needle = reinterpret_cast<const uint8_t*>(literal);
    const uint8_t* cur = span.start;
    const uint8_t* end = span.start + span.size - needleBytes;

    while (cur <= end) {
        const void* hit = std::memchr(cur, needle[0], (size_t)(end - cur + 1));
        if (!hit) return nullptr;
        const auto* p = static_cast<const uint8_t*>(hit);
        if (std::memcmp(p, needle, needleBytes) == 0) {
            // Require preceding UTF-16 null (or start of section) so we match exact literal
            if (p == span.start || (p >= span.start + 2 && p[-2] == 0 && p[-1] == 0)) {
                return p;
            }
        }
        cur = p + 1;
    }
    return nullptr;
}

// Single-pass scan over .text for RIP-relative LEA referencing either targetA or targetB.
void FindDualLeaXrefs(const SectionSpan& textSec,
                      const uint8_t* targetA,
                      const uint8_t* targetB,
                      std::vector<const uint8_t*>& outA,
                      std::vector<const uint8_t*>& outB) {
    const uintptr_t vaA = (uintptr_t)targetA;
    const uintptr_t vaB = (uintptr_t)targetB;
    const uint8_t* cur = textSec.start;
    const uint8_t* end = textSec.start + textSec.size - 7;

    while (cur < end) {
        const void* hit = std::memchr(cur, 0x8D, (size_t)(end - cur));
        if (!hit) break;
        const auto* p = static_cast<const uint8_t*>(hit);
        if (p > textSec.start && p + 6 <= textSec.start + textSec.size) {
            const uint8_t rex = p[-1];
            const uint8_t modrm = p[1];
            if ((rex == 0x48 || rex == 0x4C) && (modrm & 0xC7) == 0x05) {
                int32_t disp = 0;
                std::memcpy(&disp, p + 2, sizeof(disp));
                const uintptr_t target = (uintptr_t)(p + 6) + (intptr_t)disp;
                if (target == vaA) {
                    outA.push_back(p - 1);
                } else if (target == vaB) {
                    outB.push_back(p - 1);
                }
            }
        }
        cur = p + 1;
    }
}

// Single-pass scan over .text for direct E8 calls to either funcA or funcB.
void FindDualDirectCalls(const SectionSpan& textSec,
                         const uint8_t* funcA,
                         const uint8_t* funcB,
                         std::vector<const uint8_t*>& outA,
                         std::vector<const uint8_t*>& outB) {
    const uintptr_t vaA = (uintptr_t)funcA;
    const uintptr_t vaB = (uintptr_t)funcB;
    const uint8_t* cur = textSec.start;
    const uint8_t* end = textSec.start + textSec.size - 5;

    while (cur < end) {
        const void* hit = std::memchr(cur, 0xE8, (size_t)(end - cur));
        if (!hit) break;
        const auto* p = static_cast<const uint8_t*>(hit);
        int32_t rel = 0;
        std::memcpy(&rel, p + 1, sizeof(rel));
        const uintptr_t dst = (uintptr_t)(p + 5) + (intptr_t)rel;
        if (dst == vaA) {
            outA.push_back(p);
        } else if (dst == vaB) {
            outB.push_back(p);
        }
        cur = p + 1;
    }
}

const uint8_t* DecodeRel32Call(const uint8_t* callSite) {
    if (!callSite || callSite[0] != 0xE8) return nullptr;
    int32_t rel = 0;
    std::memcpy(&rel, callSite + 1, sizeof(rel));
    return callSite + 5 + rel;
}

const uint8_t* FindBytesBackward(const uint8_t* from, const uint8_t* minBound,
                                 const uint8_t* pat, size_t patLen, size_t maxBack) {
    const size_t avail = (size_t)(from - minBound);
    const size_t limit = avail < maxBack ? avail : maxBack;
    for (size_t back = 1; back <= limit; ++back) {
        const uint8_t* cand = from - back;
        if (std::memcmp(cand, pat, patLen) == 0) {
            return cand;
        }
    }
    return nullptr;
}

// ----------------------------------------------------------------------------
// Surgical Hook on ResolveSavePath(FString* OutPath, const FString* Rel, bool bIsBaked)
// ----------------------------------------------------------------------------

FString* HookedResolveSavePath(FString* outPath, const FString* relativePath, bool bIsBaked) {
    if (g_hookEnabled.load(std::memory_order_acquire) &&
        outPath != nullptr &&
        relativePath != nullptr &&
        relativePath->Data != nullptr &&
        relativePath->ArrayNum >= 4) {
        const wchar_t* s = relativePath->Data;
        const bool isDriveAbs =
            ((s[0] >= L'A' && s[0] <= L'Z') || (s[0] >= L'a' && s[0] <= L'z')) &&
            s[1] == L':' && (s[2] == L'/' || s[2] == L'\\');
        const bool isUncAbs = (s[0] == L'\\' && s[1] == L'\\') || (s[0] == L'/' && s[1] == L'/');

        if (isDriveAbs || isUncAbs) {
            auto resizeFn = g_hookResizeTo.load(std::memory_order_acquire);
            if (resizeFn) {
                outPath->Data = nullptr;
                outPath->ArrayNum = 0;
                outPath->ArrayMax = 0;
                const int32_t num = relativePath->ArrayNum; // includes trailing null
                resizeFn(outPath, num);
                if (outPath->Data && outPath->ArrayMax >= num) {
                    std::memcpy(outPath->Data, relativePath->Data, (size_t)num * sizeof(wchar_t));
                    outPath->ArrayNum = num;
                    return outPath;
                }
            }
        }
    }
    auto orig = g_hookOrigResolve.load(std::memory_order_acquire);
    return orig(outPath, relativePath, bIsBaked);
}

bool InstallResolveSavePathHookLocked() {
    if (g_state.hookInstalled) return true;
    if (!g_state.pResolveSavePath || !g_state.fnFStringResizeTo) return false;

    // Verify exact 18-byte prologue at ResolveSavePath (zero RIP-relative instructions):
    //   48 89 5C 24 20        mov  [rsp+20h], rbx
    //   56 57 41 56           push rsi; push rdi; push r14
    //   48 83 EC 40           sub  rsp, 40h
    //   48 89 6C 24 60        mov  [rsp+60h], rbp
    static const uint8_t kExpectedPrologue[18] = {
        0x48, 0x89, 0x5C, 0x24, 0x20,
        0x56, 0x57, 0x41, 0x56,
        0x48, 0x83, 0xEC, 0x40,
        0x48, 0x89, 0x6C, 0x24, 0x60
    };
    if (std::memcmp(g_state.pResolveSavePath, kExpectedPrologue, sizeof(kExpectedPrologue)) != 0) {
        g_state.lastError = "ResolveSavePath prologue bytes did not match expected 18-byte layout.";
        return false;
    }

    uint8_t* tramp = reinterpret_cast<uint8_t*>(
        VirtualAlloc(nullptr, 4096, MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE));
    if (!tramp) {
        g_state.lastError = "VirtualAlloc failed for ResolveSavePath trampoline.";
        return false;
    }

    std::memcpy(g_state.origPrologue, g_state.pResolveSavePath, 18);
    std::memcpy(tramp, g_state.origPrologue, 18);

    // Append absolute indirect jump back to pResolveSavePath + 18
    // FF 25 00 00 00 00 <8-byte addr>
    const uint64_t resumeAddr = (uint64_t)(g_state.pResolveSavePath + 18);
    tramp[18] = 0xFF;
    tramp[19] = 0x25;
    tramp[20] = 0x00;
    tramp[21] = 0x00;
    tramp[22] = 0x00;
    tramp[23] = 0x00;
    std::memcpy(tramp + 24, &resumeAddr, sizeof(resumeAddr));

    DWORD oldTrampProt = 0;
    if (!VirtualProtect(tramp, 4096, PAGE_EXECUTE_READ, &oldTrampProt)) {
        VirtualFree(tramp, 0, MEM_RELEASE);
        g_state.lastError = "Failed to set ResolveSavePath trampoline to PAGE_EXECUTE_READ.";
        return false;
    }
    FlushInstructionCache(GetCurrentProcess(), tramp, 32);

    g_state.trampoline = tramp;
    g_state.fnOrigResolveSavePath = reinterpret_cast<FnResolveSavePath>(tramp);
    g_hookResizeTo.store(g_state.fnFStringResizeTo, std::memory_order_release);
    g_hookOrigResolve.store(g_state.fnOrigResolveSavePath, std::memory_order_release);
    g_hookEnabled.store(true, std::memory_order_release);

    uint8_t patch[18];
    const uint64_t detourAddr = (uint64_t)&HookedResolveSavePath;
    patch[0] = 0xFF;
    patch[1] = 0x25;
    patch[2] = 0x00;
    patch[3] = 0x00;
    patch[4] = 0x00;
    patch[5] = 0x00;
    std::memcpy(patch + 6, &detourAddr, sizeof(detourAddr));
    patch[14] = 0x90;
    patch[15] = 0x90;
    patch[16] = 0x90;
    patch[17] = 0x90;

    DWORD oldProt = 0;
    if (!VirtualProtect(g_state.pResolveSavePath, 18, PAGE_EXECUTE_READWRITE, &oldProt)) {
        g_state.lastError = "VirtualProtect failed on ResolveSavePath.";
        return false;
    }
    std::memcpy(g_state.pResolveSavePath, patch, 18);
    DWORD dummy = 0;
    VirtualProtect(g_state.pResolveSavePath, 18, oldProt, &dummy);
    FlushInstructionCache(GetCurrentProcess(), g_state.pResolveSavePath, 18);

    g_state.hookInstalled = true;
    return true;
}

void UninstallResolveSavePathHookLocked() {
    g_hookEnabled.store(false, std::memory_order_release);
    if (!g_state.hookInstalled || !g_state.pResolveSavePath) return;

    DWORD oldProt = 0;
    if (VirtualProtect(g_state.pResolveSavePath, 18, PAGE_EXECUTE_READWRITE, &oldProt)) {
        std::memcpy(g_state.pResolveSavePath, g_state.origPrologue, 18);
        DWORD dummy = 0;
        VirtualProtect(g_state.pResolveSavePath, 18, oldProt, &dummy);
        FlushInstructionCache(GetCurrentProcess(), g_state.pResolveSavePath, 18);
    }
    g_state.hookInstalled = false;
    // Keep trampoline allocated until process exit so any in-flight caller never faults
}

// ----------------------------------------------------------------------------
// Read Original BakedUgcManifest.json from .pak via UE's IFileManager
// ----------------------------------------------------------------------------

void EnsurePakManifestSnapshotLocked() {
    if (g_state.pakSnapshotAttempted) return;
    g_state.pakSnapshotAttempted = true;

    if (!g_state.fnGetBakedUgcManifestPath || !g_state.fnGetFileManager || !g_state.fnLoadFileToString) {
        return;
    }

    FString manifestPath{};
    g_state.fnGetBakedUgcManifestPath(&manifestPath);
    if (!manifestPath.Data || manifestPath.ArrayNum <= 1) {
        FreeUeFString(manifestPath);
        return;
    }

    IFileManager* fm = g_state.fnGetFileManager();
    if (!fm || !fm->VTable || !fm->VTable->CreateFileReader) {
        FreeUeFString(manifestPath);
        return;
    }

    FArchive* reader = fm->VTable->CreateFileReader(fm, manifestPath.Data, 0);
    FreeUeFString(manifestPath);
    if (!reader) return;

    FString jsonWide{};
    const bool ok = g_state.fnLoadFileToString(&jsonWide, reader, 0);
    // Destroy FArchive reader (vtable[0](reader, 1))
    if (reader->VTable && reader->VTable->Destructor) {
        using FnScalarDtor = void (*)(void*, int);
        reinterpret_cast<FnScalarDtor>(reader->VTable->Destructor)(reader, 1);
    }

    if (ok && jsonWide.Data && jsonWide.ArrayNum > 1) {
        std::wstring ws(jsonWide.Data, (size_t)(jsonWide.ArrayNum - 1));
        std::string utf8 = WideToUtf8(ws);
        ExtractFilesArrayInnerJson(utf8, g_state.pakFilesInnerJson, g_state.pakMapCount);
    }
    FreeUeFString(jsonWide);
}

// ----------------------------------------------------------------------------
// Status JSON Export (Read by Lua for diagnostics / logging)
// ----------------------------------------------------------------------------

void WriteStatusFileLocked() {
    const fs::path statusPath = GetRuntimeDirLocked() / L"status.json";
    const uintptr_t base = (uintptr_t)g_state.moduleBase;

    auto fmtRva = [base](const void* p) -> std::string {
        if (!p || !base) return "0x0";
        char buf[32];
        std::snprintf(buf, sizeof(buf), "0x%llx", (unsigned long long)((uintptr_t)p - base));
        return buf;
    };

    std::ostringstream os;
    os << "{\n"
       << "  \"initialized\": " << (g_state.initialized ? "true" : "false") << ",\n"
       << "  \"ok\": " << (g_state.ok ? "true" : "false") << ",\n"
       << "  \"hook_installed\": " << (g_state.hookInstalled ? "true" : "false") << ",\n"
       << "  \"scan_ms\": " << std::fixed << std::setprecision(2) << g_state.scanMs << ",\n"
       << "  \"op_ms\": " << std::fixed << std::setprecision(2) << g_state.lastOpMs << ",\n"
       << "  \"get_baked_dir_rva\": \"" << fmtRva((const void*)g_state.fnGetBakedUgcDir) << "\",\n"
       << "  \"get_baked_manifest_rva\": \"" << fmtRva((const void*)g_state.fnGetBakedUgcManifestPath) << "\",\n"
       << "  \"resolve_save_path_rva\": \"" << fmtRva((const void*)g_state.pResolveSavePath) << "\",\n"
       << "  \"load_manifest_rva\": \"" << fmtRva((const void*)g_state.fnLoadManifestFromPath) << "\",\n"
       << "  \"fstring_resize_rva\": \"" << fmtRva((const void*)g_state.fnFStringResizeTo) << "\",\n"
       << "  \"file_manager_rva\": \"" << fmtRva((const void*)g_state.fnGetFileManager) << "\",\n"
       << "  \"load_file_to_str_rva\": \"" << fmtRva((const void*)g_state.fnLoadFileToString) << "\",\n"
       << "  \"gmalloc_rva\": \"" << fmtRva((const void*)g_state.ppGMalloc) << "\",\n"
       << "  \"baked_manifest_offset\": " << g_state.bakedManifestOffset << ",\n"
       << "  \"pak_baked_count\": " << g_state.pakMapCount << ",\n"
       << "  \"custom_count\": " << g_state.lastCustomCount << ",\n"
       << "  \"total_count\": " << g_state.lastTotalCount << ",\n"
       << "  \"skipped_count\": " << g_state.lastSkippedCount << ",\n"
       << "  \"manifest_applied_count\": " << g_state.lastManifestAppliedCount << ",\n"
       << "  \"keep_baked_maps\": " << (g_state.lastKeepBaked ? "true" : "false") << ",\n"
       << "  \"load_ok\": " << (g_state.lastLoadOk ? "true" : "false") << ",\n"
       << "  \"noop\": " << (g_state.lastWasNoop ? "true" : "false") << ",\n"
       << "  \"ui_refreshed\": " << (g_state.lastUiRefreshed ? "true" : "false") << ",\n"
       << "  \"maps_dir\": \"" << JsonEscape(g_state.lastMapsDir) << "\",\n"
       << "  \"manifest_path\": \"" << JsonEscape(g_state.lastManifestPath) << "\",\n"
       << "  \"error\": \"" << JsonEscape(g_state.lastError) << "\",\n"
       << "  \"maps\": [\n";

    for (size_t i = 0; i < g_state.lastMaps.size(); ++i) {
        const auto& m = g_state.lastMaps[i];
        os << "    {"
           << "\"name\":\"" << JsonEscape(m.fileName) << "\","
           << "\"author\":\"" << JsonEscape(m.author) << "\","
           << "\"from_info_json\":" << (m.fromInfoJson ? "true" : "false") << ","
           << "\"file_id\":\"" << JsonEscape(m.fileId) << "\","
           << "\"size\":" << m.fileSize << ","
           << "\"rel\":\"" << JsonEscape(m.relPath) << "\""
           << "}" << (i + 1 < g_state.lastMaps.size() ? "," : "") << "\n";
    }
    os << "  ]\n}\n";

    WriteAllAtomic(statusPath, os.str());
    g_state.lastStatusWrittenAsNoop = g_state.lastWasNoop;
}

// ----------------------------------------------------------------------------
// Dynamic Engine Symbol Resolution (Called Once on Init)
// ----------------------------------------------------------------------------

bool ResolveEngineSymbolsLocked(uint8_t* overrideBase = nullptr, bool installHook = true) {
    if (g_state.initialized && !overrideBase) {
        return g_state.ok;
    }

    const auto t0 = std::chrono::steady_clock::now();
    g_state.initialized = true;
    g_state.ok = false;
    g_state.lastError.clear();

    uint8_t* base = overrideBase ? overrideBase : reinterpret_cast<uint8_t*>(GetModuleHandleW(nullptr));
    g_state.moduleBase = base;

    SectionSpan textSec{}, rdataSec{};
    if (!FindPeSections(base, textSec, rdataSec)) {
        g_state.lastError = "Failed to locate .text/.rdata PE sections.";
        return false;
    }

    const uint8_t* strBakedUgc = FindExactWideString(rdataSec, L"BakedUgc");
    const uint8_t* strBakedManifest = FindExactWideString(rdataSec, L"BakedUgcManifest.json");
    if (!strBakedUgc || !strBakedManifest) {
        g_state.lastError = "Failed to locate BakedUgc / BakedUgcManifest.json strings in .rdata.";
        return false;
    }

    std::vector<const uint8_t*> xrefsBakedDir, xrefsBakedManifest;
    FindDualLeaXrefs(textSec, strBakedUgc, strBakedManifest, xrefsBakedDir, xrefsBakedManifest);
    if (xrefsBakedDir.empty() || xrefsBakedManifest.empty()) {
        g_state.lastError = "Failed to locate .text LEA xrefs to BakedUgc strings.";
        return false;
    }

    // 1) Resolve GetBakedUgcDirectory & GetBakedUgcManifestPath prologues (`40 53 48 83 EC 30`)
    static const uint8_t kHelperPrologue[6] = { 0x40, 0x53, 0x48, 0x83, 0xEC, 0x30 };
    const uint8_t* fnBakedDir = FindBytesBackward(xrefsBakedDir[0], textSec.start, kHelperPrologue, 6, 0xA0);
    const uint8_t* fnBakedManifest = FindBytesBackward(xrefsBakedManifest[0], textSec.start, kHelperPrologue, 6, 0xA0);
    if (!fnBakedDir || !fnBakedManifest) {
        g_state.lastError = "Failed to locate GetBakedUgcDirectory / GetBakedUgcManifestPath prologues.";
        return false;
    }
    g_state.fnGetBakedUgcDir = reinterpret_cast<FnGetFStringOut>(const_cast<uint8_t*>(fnBakedDir));
    g_state.fnGetBakedUgcManifestPath = reinterpret_cast<FnGetFStringOut>(const_cast<uint8_t*>(fnBakedManifest));

    // Extract FString::ResizeTo (E8 call ~11 bytes before LEA L"BakedUgc")
    // and GMalloc + CreateGMalloc (~25 bytes after LEA L"BakedUgc")
    const uint8_t* leaDir = xrefsBakedDir[0];
    for (int back = 5; back <= 24; ++back) {
        if (leaDir[-back] == 0xE8) {
            g_state.fnFStringResizeTo = reinterpret_cast<FnFStringResizeTo>(
                const_cast<uint8_t*>(DecodeRel32Call(leaDir - back)));
            break;
        }
    }
    for (int fwd = 10; fwd <= 64; ++fwd) {
        const uint8_t* p = leaDir + fwd;
        // 48 8B 0D <disp32> (mov rcx, [rip+disp32] ; GMalloc)
        if (p[0] == 0x48 && p[1] == 0x8B && p[2] == 0x0D) {
            int32_t disp = 0;
            std::memcpy(&disp, p + 3, sizeof(disp));
            g_state.ppGMalloc = reinterpret_cast<FMalloc**>(const_cast<uint8_t*>(p + 7 + disp));
            // Check for `E8 <rel32>` (CreateGMalloc) within next 16 bytes
            for (int k = 7; k <= 20; ++k) {
                if (p[k] == 0xE8) {
                    g_state.fnCreateGMalloc = reinterpret_cast<FnCreateGMalloc>(
                        const_cast<uint8_t*>(DecodeRel32Call(p + k)));
                    break;
                }
            }
            break;
        }
    }

    // 2) Find callers of GetBakedUgcDirectory & GetBakedUgcManifestPath
    //    Fast path: search +-128 KB around fnBakedDir (same TU, < 0.05 ms);
    //    fallback to full .text scan if LTCG moved callers further away.
    std::vector<const uint8_t*> callersDir, callersManifest;
    const size_t kWindow = 128 * 1024;
    const uint8_t* winStart = (fnBakedDir > textSec.start + kWindow) ? (fnBakedDir - kWindow) : textSec.start;
    const uint8_t* winEnd = (fnBakedDir + kWindow < textSec.start + textSec.size) ? (fnBakedDir + kWindow) : (textSec.start + textSec.size);
    SectionSpan localSpan{ winStart, (size_t)(winEnd - winStart) };
    FindDualDirectCalls(localSpan, fnBakedDir, fnBakedManifest, callersDir, callersManifest);

    auto resolveCallers = [&](const std::vector<const uint8_t*>& cDir, const std::vector<const uint8_t*>& cMan) {
        static const uint8_t kResolvePrologue[13] = {
            0x48, 0x89, 0x5C, 0x24, 0x20,
            0x56, 0x57, 0x41, 0x56,
            0x48, 0x83, 0xEC, 0x40
        };
        if (!g_state.pResolveSavePath) {
            for (const uint8_t* site : cDir) {
                if (site >= fnBakedManifest && site < fnBakedManifest + 0xB0) continue;
                const uint8_t* pro = FindBytesBackward(site, textSec.start, kResolvePrologue, 13, 0x80);
                if (pro) {
                    g_state.pResolveSavePath = const_cast<uint8_t*>(pro);
                    break;
                }
            }
        }
        if (!g_state.fnLoadManifestFromPath) {
            for (const uint8_t* site : cMan) {
                for (int off = 5; off <= 28; ++off) {
                    const uint8_t* p = site + off;
                    if ((p[0] == 0x49 || p[0] == 0x48) && p[1] == 0x8D && (p[2] & 0xF8) == 0x90) {
                        uint32_t disp32 = 0;
                        std::memcpy(&disp32, p + 3, sizeof(disp32));
                        if (disp32 >= 0x80 && disp32 <= 0x100 && p[7] == 0xE8) {
                            g_state.bakedManifestOffset = disp32;
                            g_state.fnLoadManifestFromPath = reinterpret_cast<FnLoadManifestFromPath>(
                                const_cast<uint8_t*>(DecodeRel32Call(p + 7)));
                            break;
                        }
                    }
                }
                if (g_state.fnLoadManifestFromPath) break;
            }
        }
    };

    resolveCallers(callersDir, callersManifest);
    if (!g_state.pResolveSavePath || !g_state.fnLoadManifestFromPath) {
        callersDir.clear();
        callersManifest.clear();
        FindDualDirectCalls(textSec, fnBakedDir, fnBakedManifest, callersDir, callersManifest);
        resolveCallers(callersDir, callersManifest);
    }

    if (!g_state.pResolveSavePath || !g_state.fnLoadManifestFromPath || !g_state.fnFStringResizeTo) {
        g_state.lastError = "Failed to resolve ResolveSavePath, LoadManifestFromPath, or FString::ResizeTo.";
        return false;
    }

    // 3) Extract IFileManager::Get and FFileHelper::LoadFileToString from LoadManifestFromPath
    const uint8_t* lm = reinterpret_cast<const uint8_t*>(g_state.fnLoadManifestFromPath);
    int e8Count = 0;
    for (int off = 0x30; off < 0xB0; ++off) {
        if (lm[off] == 0xE8) {
            const uint8_t* dst = DecodeRel32Call(lm + off);
            if (e8Count == 0) {
                g_state.fnGetFileManager = reinterpret_cast<FnGetFileManager>(const_cast<uint8_t*>(dst));
            } else if (e8Count == 1) {
                g_state.fnLoadFileToString = reinterpret_cast<FnLoadFileToString>(const_cast<uint8_t*>(dst));
                break;
            }
            ++e8Count;
            off += 4;
        }
    }

    if (installHook && !InstallResolveSavePathHookLocked()) {
        return false;
    }

    const auto t1 = std::chrono::steady_clock::now();
    g_state.scanMs = std::chrono::duration<double, std::milli>(t1 - t0).count();
    g_state.ok = true;
    return true;
}

// ----------------------------------------------------------------------------
// .bin Folder Scanner & MapLoaderManifest.json Generator
// ----------------------------------------------------------------------------

struct SyncParams {
    std::string mapsDir;
    bool keepBakedMaps = false;
    bool scanSubfolders = true;
    bool useSubfolderAsAuthor = false;
    bool fallbackAuthorToFilename = true;
    std::string defaultAuthor = "Community";
    uint64_t cloudSaveSubAddr = 0;
    uint64_t providerAddr = 0;
    bool forceReload = false;
};

SyncParams ReadCmdFileLocked() {
    SyncParams p;
    const fs::path cmdPath = GetRuntimeDirLocked() / L"cmd.txt";
    std::ifstream f(cmdPath, std::ios::binary);
    if (!f.is_open()) return p;

    std::string line;
    while (std::getline(f, line)) {
        if (!line.empty() && line.back() == '\r') line.pop_back();
        size_t eq = line.find('=');
        if (eq == std::string::npos) continue;
        std::string k = ToLowerAscii(Trim(line.substr(0, eq)));
        std::string v = Trim(line.substr(eq + 1));

        if (k == "maps_dir") p.mapsDir = v;
        else if (k == "keep_baked_maps") p.keepBakedMaps = (v == "1" || v == "true");
        else if (k == "scan_subfolders") p.scanSubfolders = (v == "1" || v == "true");
        else if (k == "use_subfolder_as_author") p.useSubfolderAsAuthor = (v == "1" || v == "true");
        else if (k == "fallback_author_to_filename") p.fallbackAuthorToFilename = (v == "1" || v == "true");
        else if (k == "default_author") p.defaultAuthor = v.empty() ? "Community" : v;
        else if (k == "cloudsave_addr") p.cloudSaveSubAddr = ParseHexAddress(v);
        else if (k == "provider_addr") p.providerAddr = ParseHexAddress(v);
        else if (k == "force") p.forceReload = (v == "1" || v == "true");
    }
    return p;
}

CachedZipMeta GetOrReadZipInfoMeta(HANDLE hFile,
                                   const std::string& lowerRel,
                                   uint64_t fileSize,
                                   int64_t mtimeTicks) {
    auto it = g_zipMetaCache.find(lowerRel);
    if (it != g_zipMetaCache.end() &&
        it->second.fileSize == fileSize &&
        it->second.mtimeTicks == mtimeTicks) {
        return it->second;
    }

    CachedZipMeta meta{};
    meta.fileSize = fileSize;
    meta.mtimeTicks = mtimeTicks;

    std::string infoJson;
    if (ReadInfoJsonFromZipHandle(hFile, fileSize, infoJson)) {
        std::string jName, jAuthor;
        if (ExtractJsonStringField(infoJson, "name", jName) ||
            ExtractJsonStringField(infoJson, "FileName", jName)) {
            meta.infoName = Trim(jName);
        }
        if (ExtractJsonStringField(infoJson, "author", jAuthor) ||
            ExtractJsonStringField(infoJson, "AuthorDisplayName", jAuthor)) {
            meta.infoAuthor = Trim(jAuthor);
        }
        meta.hasInfoJson = !meta.infoName.empty() || !meta.infoAuthor.empty();
    }

    g_zipMetaCache[lowerRel] = meta;
    return meta;
}

struct SidecarDiskEntry {
    fs::path path;
    uint64_t fileSize = 0;
    int64_t mtimeTicks = 0;
};

CachedSidecarMeta GetOrReadSidecarMeta(const std::string& lowerKeyNoExt,
                                       const SidecarDiskEntry& entry) {
    auto it = g_sidecarCache.find(lowerKeyNoExt);
    if (it != g_sidecarCache.end() &&
        it->second.fileSize == entry.fileSize &&
        it->second.mtimeTicks == entry.mtimeTicks) {
        return it->second;
    }

    CachedSidecarMeta meta{};
    meta.fileSize = entry.fileSize;
    meta.mtimeTicks = entry.mtimeTicks;

    std::ifstream sf(entry.path, std::ios::binary);
    if (sf.is_open()) {
        std::ostringstream ss;
        ss << sf.rdbuf();
        std::string body = ss.str();
        std::string jName, jAuthor;
        if (ExtractJsonStringField(body, "name", jName) || ExtractJsonStringField(body, "FileName", jName)) {
            meta.sidecarName = Trim(jName);
        }
        if (ExtractJsonStringField(body, "author", jAuthor) || ExtractJsonStringField(body, "AuthorDisplayName", jAuthor)) {
            meta.sidecarAuthor = Trim(jAuthor);
        }
    }

    g_sidecarCache[lowerKeyNoExt] = meta;
    return meta;
}

void ParseDisplayMeta(const fs::path& binPath,
                      const std::string& relPath,
                      const CachedZipMeta& zipMeta,
                      const CachedSidecarMeta* sidecarMeta,
                      const SyncParams& params,
                      std::string& outName,
                      std::string& outAuthor,
                      bool& outFromInfoJson) {
    const std::string stem = Trim(WideToUtf8(binPath.stem().wstring()));

    // 1) Embedded info.json inside the .bin ZIP archive
    std::string resolvedName = zipMeta.infoName;
    std::string resolvedAuthor = zipMeta.infoAuthor;
    outFromInfoJson = !resolvedName.empty() || !resolvedAuthor.empty();

    // 2) Optional external sidecar metadata file (<mapname>.json next to <mapname>.bin, cached in RAM)
    if (sidecarMeta) {
        if (!sidecarMeta->sidecarName.empty()) resolvedName = sidecarMeta->sidecarName;
        if (!sidecarMeta->sidecarAuthor.empty()) resolvedAuthor = sidecarMeta->sidecarAuthor;
    }

    // 3) Optional "Author -- Map Name.bin" naming convention fallback (unambiguous double-dash)
    std::string dashAuthor, dashName;
    size_t ddash = stem.find(" -- ");
    if (ddash != std::string::npos && ddash > 0 && ddash + 4 < stem.size()) {
        dashAuthor = Trim(stem.substr(0, ddash));
        dashName = Trim(stem.substr(ddash + 4));
    }

    // 4) Final FileName resolution
    if (resolvedName.empty()) {
        resolvedName = !dashName.empty() ? dashName : stem;
    }

    // 5) Final AuthorDisplayName resolution (respects fallback_author_to_filename toggle)
    if (resolvedAuthor.empty()) {
        if (!dashAuthor.empty()) {
            resolvedAuthor = dashAuthor;
        } else if (params.useSubfolderAsAuthor) {
            size_t slash = relPath.find('/');
            if (slash != std::string::npos && slash > 0) {
                resolvedAuthor = Trim(relPath.substr(0, slash));
            }
        }
        if (resolvedAuthor.empty()) {
            if (params.fallbackAuthorToFilename && !stem.empty()) {
                resolvedAuthor = stem;
            } else {
                resolvedAuthor = params.defaultAuthor;
            }
        }
    }

    outName = resolvedName.empty() ? "Custom Map" : resolvedName;
    outAuthor = resolvedAuthor.empty() ? "Community" : resolvedAuthor;
}

void ScanBinFolder(const SyncParams& params,
                   std::vector<ScannedMap>& outMaps,
                   std::string& outSig,
                   int& outSkipped) {
    outMaps.clear();
    outSkipped = 0;

    fs::path root = Utf8ToWide(params.mapsDir);
    std::error_code ec;
    fs::create_directories(root, ec);

    struct BinDiskEntry {
        fs::path path;
        std::string relStr;
        std::string lowerRel;
        std::string lowerNoExt;
        std::string absStr;
        uint64_t fsize = 0;
        int64_t ticks = 0;
        FILETIME ftWrite{};
    };

    std::vector<BinDiskEntry> binEntries;
    std::unordered_map<std::string, SidecarDiskEntry> seenSidecars;
    std::unordered_set<std::string> seenBins;

    auto collectEntry = [&](const fs::directory_entry& de) {
        std::error_code e2;
        if (!de.is_regular_file(e2)) return;
        const std::wstring extW = de.path().extension().wstring();
        const bool isBin = (_wcsicmp(extW.c_str(), L".bin") == 0);
        const bool isJson = !isBin && (_wcsicmp(extW.c_str(), L".json") == 0);
        if (!isBin && !isJson) return;

        // Query Win32 attributes directly (fast + gives exact FILETIME for ISO-8601 CreatedAt)
        WIN32_FILE_ATTRIBUTE_DATA fad{};
        if (!GetFileAttributesExW(de.path().c_str(), GetFileExInfoStandard, &fad)) {
            if (isBin) ++outSkipped;
            return;
        }
        const uint64_t fsize = ((uint64_t)fad.nFileSizeHigh << 32) | (uint64_t)fad.nFileSizeLow;
        const int64_t ticks = ((int64_t)fad.ftLastWriteTime.dwHighDateTime << 32)
            | (int64_t)fad.ftLastWriteTime.dwLowDateTime;

        fs::path relP = fs::relative(de.path(), root, e2);
        std::string relStr = NormalizeSlashes(WideToUtf8(relP.wstring()));
        if (relStr.empty()) relStr = WideToUtf8(de.path().filename().wstring());
        std::string lowerRel = ToLowerAscii(relStr);

        if (isJson) {
            if (lowerRel.size() > 5) {
                std::string keyNoExt = lowerRel.substr(0, lowerRel.size() - 5);
                seenSidecars[keyNoExt] = SidecarDiskEntry{ de.path(), fsize, ticks };
            }
            return;
        }

        if (fsize < 16) {
            // Skip empty / partially-written 0-byte files
            ++outSkipped;
            return;
        }

        fs::path absP = fs::absolute(de.path(), e2);
        std::string absStr = NormalizeSlashes(WideToUtf8(absP.lexically_normal().wstring()));

        BinDiskEntry be;
        be.path = de.path();
        be.relStr = std::move(relStr);
        be.lowerRel = std::move(lowerRel);
        be.lowerNoExt = (be.lowerRel.size() > 4) ? be.lowerRel.substr(0, be.lowerRel.size() - 4) : be.lowerRel;
        be.absStr = std::move(absStr);
        be.fsize = fsize;
        be.ticks = ticks;
        be.ftWrite = fad.ftLastWriteTime;
        binEntries.push_back(std::move(be));
    };

    if (params.scanSubfolders) {
        for (auto it = fs::recursive_directory_iterator(root, fs::directory_options::skip_permission_denied, ec);
             !ec && it != fs::recursive_directory_iterator(); it.increment(ec)) {
            collectEntry(*it);
        }
    } else {
        for (auto it = fs::directory_iterator(root, fs::directory_options::skip_permission_denied, ec);
             !ec && it != fs::directory_iterator(); it.increment(ec)) {
            collectEntry(*it);
        }
    }

    outMaps.reserve(binEntries.size());
    seenBins.reserve(binEntries.size());

    for (const auto& be : binEntries) {
        seenBins.insert(be.lowerRel);

        CachedZipMeta zipMeta{};
        auto cacheIt = g_zipMetaCache.find(be.lowerRel);
        if (cacheIt != g_zipMetaCache.end() &&
            cacheIt->second.fileSize == be.fsize &&
            cacheIt->second.mtimeTicks == be.ticks) {
            // Fast RAM cache hit: zero CreateFileW / AV-scan overhead on unchanged files!
            zipMeta = cacheIt->second;
        } else {
            // New or modified file: verify readable and read ONLY info.json from ZIP
            HANDLE hProbe = CreateFileW(be.path.c_str(), GENERIC_READ,
                FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                nullptr, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
            if (hProbe == INVALID_HANDLE_VALUE) {
                ++outSkipped;
                continue;
            }
            zipMeta = GetOrReadZipInfoMeta(hProbe, be.lowerRel, be.fsize, be.ticks);
            CloseHandle(hProbe);
        }

        CachedSidecarMeta sidecarMeta{};
        const CachedSidecarMeta* sidecarPtr = nullptr;
        auto scIt = seenSidecars.find(be.lowerNoExt);
        if (scIt != seenSidecars.end()) {
            sidecarMeta = GetOrReadSidecarMeta(be.lowerNoExt, scIt->second);
            sidecarPtr = &sidecarMeta;
        }

        ScannedMap m;
        m.relPath = be.relStr;
        m.absPath = be.absStr;
        m.fileSize = be.fsize;
        m.mtimeTicks = be.ticks;
        m.createdAt = FileTimeToIso8601(be.ftWrite);
        ParseDisplayMeta(be.path, be.relStr, zipMeta, sidecarPtr, params, m.fileName, m.author, m.fromInfoJson);
        m.sortNameLower = ToLowerAscii(m.fileName);
        m.sortRelLower = be.lowerRel;

        m.fileId = MakeDeterministicUuid("MapLoader:FileId:v1:" + be.lowerRel);
        m.saveId = MakeDeterministicUuid("MapLoader:SaveId:v1:" + be.lowerRel + "|"
            + std::to_string(be.fsize) + "|" + std::to_string(be.ticks));

        outMaps.push_back(std::move(m));
    }

    // Prune deleted files from both ZIP and sidecar RAM caches
    for (auto it = g_zipMetaCache.begin(); it != g_zipMetaCache.end(); ) {
        if (seenBins.find(it->first) == seenBins.end()) {
            it = g_zipMetaCache.erase(it);
        } else {
            ++it;
        }
    }
    for (auto it = g_sidecarCache.begin(); it != g_sidecarCache.end(); ) {
        if (seenSidecars.find(it->first) == seenSidecars.end()) {
            it = g_sidecarCache.erase(it);
        } else {
            ++it;
        }
    }

    // Sort deterministically by filename (case-insensitive) then relative path (zero-alloc)
    std::sort(outMaps.begin(), outMaps.end(), [](const ScannedMap& a, const ScannedMap& b) {
        if (a.sortNameLower != b.sortNameLower) return a.sortNameLower < b.sortNameLower;
        return a.sortRelLower < b.sortRelLower;
    });

    // Build change-detection signature
    std::ostringstream sig;
    sig << "v2|kb=" << (params.keepBakedMaps ? 1 : 0)
        << "|sub=" << (params.scanSubfolders ? 1 : 0)
        << "|sba=" << (params.useSubfolderAsAuthor ? 1 : 0)
        << "|fbf=" << (params.fallbackAuthorToFilename ? 1 : 0)
        << "|auth=" << params.defaultAuthor
        << "|dir=" << ToLowerAscii(NormalizeSlashes(params.mapsDir)) << "|";
    for (const auto& m : outMaps) {
        sig << m.relPath << ":" << m.fileSize << ":" << m.mtimeTicks
            << ":" << m.fileName << ":" << m.author << ";";
    }
    outSig = sig.str();
}

std::string BuildManifestJson(const std::vector<ScannedMap>& maps,
                              bool keepBakedMaps,
                              const std::string& pakFilesInnerJson) {
    std::ostringstream os;
    os << "{\n\t\"Version\": 1,\n\t\"Files\": [\n";

    for (size_t i = 0; i < maps.size(); ++i) {
        const auto& m = maps[i];
        const bool hasMore = (i + 1 < maps.size()) || (keepBakedMaps && !pakFilesInnerJson.empty());
        os << "\t\t{\n"
           << "\t\t\t\"FileId\": \"" << JsonEscape(m.fileId) << "\",\n"
           << "\t\t\t\"FileName\": \"" << JsonEscape(m.fileName) << "\",\n"
           << "\t\t\t\"ContentType\": \"MapCreator\",\n"
           << "\t\t\t\"OwnerId\": \"\",\n"
           << "\t\t\t\"AuthorDisplayName\": \"" << JsonEscape(m.author) << "\",\n"
           << "\t\t\t\"CreatedAt\": \"" << JsonEscape(m.createdAt) << "\",\n"
           << "\t\t\t\"Saves\": [\n"
           << "\t\t\t\t{\n"
           << "\t\t\t\t\t\"SaveId\": \"" << JsonEscape(m.saveId) << "\",\n"
           << "\t\t\t\t\t\"RelativePath\": \"" << JsonEscape(m.absPath) << "\",\n"
           << "\t\t\t\t\t\"SaveType\": \"Manual\",\n"
           << "\t\t\t\t\t\"CreatedAt\": \"" << JsonEscape(m.createdAt) << "\"\n"
           << "\t\t\t\t}\n"
           << "\t\t\t]\n"
           << "\t\t}" << (hasMore ? "," : "") << "\n";
    }

    if (keepBakedMaps && !pakFilesInnerJson.empty()) {
        os << "\t\t" << pakFilesInnerJson << "\n";
    }

    os << "\t]\n}\n";
    return os.str();
}

// ----------------------------------------------------------------------------
// Background BELOW_NORMAL Scan Worker Thread (Disk / ZIP / Sidecar / Manifest)
// Keeps all filesystem, ZIP-DEFLATE, and JSON I/O off the UE GameThread.
// ----------------------------------------------------------------------------

struct WorkerRequest {
    SyncParams params;
    std::string pakFilesInnerJson;
    fs::path runtimeDir;
    uint64_t requestGen = 0;
};

struct PreparedScan {
    bool valid = false;
    uint64_t completedGen = 0;
    std::string paramsKey;
    std::string signature;
    std::wstring manifestPathW;
    std::string manifestPathUtf8;
    int64_t rootMtimeTicks = 0;
    int skippedCount = 0;
    double scanOpMs = 0.0;
    bool manifestWriteOk = false;
    std::vector<ScannedMap> maps;
};

std::mutex g_workerMutex;
std::condition_variable g_workerDoneCv;
HANDLE g_workerThread = nullptr;
HANDLE g_workerWakeEvent = nullptr;
std::atomic<bool> g_workerStop{ false };
std::atomic<bool> g_dirDirty{ false };
std::atomic<bool> g_workerScanning{ false };
WorkerRequest g_workerReq;
PreparedScan g_prepared;

int64_t QueryDirMtimeTicks(const std::wstring& dirW) {
    if (dirW.empty()) return 0;
    WIN32_FILE_ATTRIBUTE_DATA fad{};
    if (!GetFileAttributesExW(dirW.c_str(), GetFileExInfoStandard, &fad)) return 0;
    return ((int64_t)fad.ftLastWriteTime.dwHighDateTime << 32)
         | (int64_t)fad.ftLastWriteTime.dwLowDateTime;
}

std::wstring ToWin32Backslashes(std::wstring w) {
    std::replace(w.begin(), w.end(), L'/', L'\\');
    return w;
}

std::string MakeScanParamsKey(const SyncParams& p) {
    std::ostringstream os;
    os << ToLowerAscii(NormalizeSlashes(p.mapsDir))
       << "|kb=" << (p.keepBakedMaps ? 1 : 0)
       << "|sub=" << (p.scanSubfolders ? 1 : 0)
       << "|sba=" << (p.useSubfolderAsAuthor ? 1 : 0)
       << "|fbf=" << (p.fallbackAuthorToFilename ? 1 : 0)
       << "|auth=" << p.defaultAuthor;
    return os.str();
}

unsigned __stdcall ScanWorkerThreadProc(void* /*param*/) {
    SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_BELOW_NORMAL);

    uint64_t lastProcessedGen = 0;
    HANDLE hDirWatch = INVALID_HANDLE_VALUE;
    std::wstring watchedDirW;
    bool watchedSubtree = false;
    std::string lastWrittenManifestSig;

    auto updateDirWatch = [&](const std::wstring& dirW, bool subtree) {
        if (hDirWatch != INVALID_HANDLE_VALUE && watchedDirW == dirW && watchedSubtree == subtree) {
            return;
        }
        if (hDirWatch != INVALID_HANDLE_VALUE) {
            FindCloseChangeNotification(hDirWatch);
            hDirWatch = INVALID_HANDLE_VALUE;
        }
        watchedDirW = dirW;
        watchedSubtree = subtree;
        if (!dirW.empty()) {
            const std::wstring winDirW = ToWin32Backslashes(dirW);
            hDirWatch = FindFirstChangeNotificationW(
                winDirW.c_str(),
                subtree ? TRUE : FALSE,
                FILE_NOTIFY_CHANGE_FILE_NAME | FILE_NOTIFY_CHANGE_DIR_NAME |
                FILE_NOTIFY_CHANGE_SIZE | FILE_NOTIFY_CHANGE_LAST_WRITE);
        }
    };

    while (!g_workerStop.load(std::memory_order_acquire)) {
        WorkerRequest req;
        bool hasWork = false;
        {
            std::lock_guard<std::mutex> lk(g_workerMutex);
            const bool dirty = g_dirDirty.load(std::memory_order_acquire);
            if (g_workerReq.requestGen > lastProcessedGen || (dirty && !g_workerReq.params.mapsDir.empty())) {
                g_workerScanning.store(true, std::memory_order_release);
                g_dirDirty.store(false, std::memory_order_release);
                req = g_workerReq;
                hasWork = true;
            }
        }

        if (hasWork && !req.params.mapsDir.empty()) {
            const auto t0 = std::chrono::steady_clock::now();
            const std::wstring mapsDirW = ToWin32Backslashes(Utf8ToWide(req.params.mapsDir));

            std::vector<ScannedMap> scanned;
            std::string sig;
            int skipped = 0;
            ScanBinFolder(req.params, scanned, sig, skipped);
            const int64_t dirMtime = QueryDirMtimeTicks(mapsDirW);

            // Keep OS directory watcher attached to the active maps folder
            updateDirWatch(mapsDirW, req.params.scanSubfolders);

            const fs::path manifestPath = req.runtimeDir / L"MapLoaderManifest.json";
            bool writeOk = true;
            std::error_code ecExists;
            const bool needManifestWrite =
                (sig != lastWrittenManifestSig) || !fs::is_regular_file(manifestPath, ecExists);
            if (needManifestWrite) {
                const std::string manifestJson = BuildManifestJson(
                    scanned, req.params.keepBakedMaps, req.pakFilesInnerJson);
                std::lock_guard<std::mutex> mlk(g_manifestFileMutex);
                writeOk = WriteAllAtomic(manifestPath, manifestJson);
                if (writeOk) {
                    lastWrittenManifestSig = sig;
                }
            }

            const auto t1 = std::chrono::steady_clock::now();
            const double opMs = std::chrono::duration<double, std::milli>(t1 - t0).count();

            {
                std::lock_guard<std::mutex> lk(g_workerMutex);
                g_prepared.valid = true;
                g_prepared.completedGen = req.requestGen;
                g_prepared.paramsKey = MakeScanParamsKey(req.params);
                g_prepared.signature = std::move(sig);
                g_prepared.manifestPathW = manifestPath.wstring();
                g_prepared.manifestPathUtf8 = NormalizeSlashes(WideToUtf8(g_prepared.manifestPathW));
                g_prepared.rootMtimeTicks = dirMtime;
                g_prepared.skippedCount = skipped;
                g_prepared.scanOpMs = opMs;
                g_prepared.manifestWriteOk = writeOk;
                g_prepared.maps = std::move(scanned);
                lastProcessedGen = req.requestGen;
                g_workerScanning.store(false, std::memory_order_release);
            }
            g_workerDoneCv.notify_all();
            continue;
        }
        g_workerScanning.store(false, std::memory_order_release);

        HANDLE handles[2]{ g_workerWakeEvent, hDirWatch };
        const DWORD count = (hDirWatch != INVALID_HANDLE_VALUE) ? 2u : 1u;
        const DWORD w = WaitForMultipleObjects(count, handles, FALSE, INFINITE);
        if (g_workerStop.load(std::memory_order_acquire)) break;

        if (w == WAIT_OBJECT_0 + 1 && hDirWatch != INVALID_HANDLE_VALUE) {
            // Mark dirty immediately so any concurrent ml_sync sees pending changes,
            // then debounce briefly (150 ms) for multi-file copies (wakes early on explicit request).
            g_dirDirty.store(true, std::memory_order_release);
            FindNextChangeNotification(hDirWatch);
            WaitForSingleObject(g_workerWakeEvent, 150);
            while (WaitForSingleObject(hDirWatch, 0) == WAIT_OBJECT_0) {
                FindNextChangeNotification(hDirWatch);
            }
        }
    }

    if (hDirWatch != INVALID_HANDLE_VALUE) {
        FindCloseChangeNotification(hDirWatch);
    }
    return 0;
}

void EnsureScanWorkerStartedLocked() {
    if (g_workerThread) return;
    if (!g_workerWakeEvent) {
        g_workerWakeEvent = CreateEventW(nullptr, FALSE, FALSE, nullptr);
    }
    if (!g_workerWakeEvent) return;
    g_workerStop.store(false, std::memory_order_release);
    uintptr_t th = _beginthreadex(nullptr, 0, ScanWorkerThreadProc, nullptr, 0, nullptr);
    if (th != 0) {
        g_workerThread = reinterpret_cast<HANDLE>(th);
    }
}

void TriggerAsyncPreScanLocked(const SyncParams& params) {
    if (params.mapsDir.empty()) return;
    EnsureScanWorkerStartedLocked();
    if (!g_workerThread) return;
    {
        std::lock_guard<std::mutex> lk(g_workerMutex);
        g_workerReq.params = params;
        g_workerReq.pakFilesInnerJson = g_state.pakFilesInnerJson;
        g_workerReq.runtimeDir = GetRuntimeDirLocked();
        ++g_workerReq.requestGen;
    }
    if (g_workerWakeEvent) SetEvent(g_workerWakeEvent);
}

// ----------------------------------------------------------------------------
// Invoke UPortalWarsUIMapBrowserListingProviderUGC::Refresh() Safely
// ----------------------------------------------------------------------------

bool RefreshCommunityProviderLocked(uint64_t providerAddr) {
    if (providerAddr == 0) return false;
    void* provider = reinterpret_cast<void*>((uintptr_t)providerAddr);
    if (!IsReadableAddress(provider, 0x148)) return false;

    void** vtable = *reinterpret_cast<void***>(provider);
    if (!vtable || !IsReadableAddress(vtable, 0x350)) return false;

    // Verify vtable slot +0x2F8 (or scan nearby [0x2C0..0x338]) for
    // UPortalWarsUIMapBrowserListingProviderUGC::Refresh whose prologue checks
    // `80 B9 38 01 00 00 02` (`cmp byte ptr [rcx+0x138], 2`).
    static const uint8_t kRefreshMarker[7] = { 0x80, 0xB9, 0x38, 0x01, 0x00, 0x00, 0x02 };

    auto matchesMarker = [&](const void* fnPtr) -> bool {
        if (!fnPtr || !IsReadableAddress(fnPtr, 0x40)) return false;
        const auto* bytes = reinterpret_cast<const uint8_t*>(fnPtr);
        for (int i = 0; i <= 0x30; ++i) {
            if (std::memcmp(bytes + i, kRefreshMarker, sizeof(kRefreshMarker)) == 0) {
                return true;
            }
        }
        return false;
    };

    FnProviderRefresh fnRefresh = nullptr;
    const size_t primaryIdx = 0x2F8 / sizeof(void*);
    if (matchesMarker(vtable[primaryIdx])) {
        fnRefresh = reinterpret_cast<FnProviderRefresh>(vtable[primaryIdx]);
    } else {
        for (size_t off = 0x2B0; off <= 0x340; off += sizeof(void*)) {
            const size_t idx = off / sizeof(void*);
            if (matchesMarker(vtable[idx])) {
                fnRefresh = reinterpret_cast<FnProviderRefresh>(vtable[idx]);
                break;
            }
        }
    }

    if (!fnRefresh) return false;
    fnRefresh(provider);
    return true;
}

// ----------------------------------------------------------------------------
// Core Sync / Reload / Restore Execution (Runs on GameThread!)
// ----------------------------------------------------------------------------

void ExecuteSyncLocked(bool force) {
    const auto t0 = std::chrono::steady_clock::now();
    g_state.lastWasNoop = false;
    g_state.lastUiRefreshed = false;
    g_state.lastLoadOk = false;

    if (!ResolveEngineSymbolsLocked()) {
        WriteStatusFileLocked();
        return;
    }

    EnsurePakManifestSnapshotLocked();

    const SyncParams params = ReadCmdFileLocked();
    const bool doForce = force || params.forceReload;

    if (params.mapsDir.empty()) {
        g_state.lastError = "maps_dir was empty in _runtime/cmd.txt.";
        WriteStatusFileLocked();
        return;
    }

    EnsureScanWorkerStartedLocked();

    const std::string wantedKey = MakeScanParamsKey(params);
    PreparedScan prep;
    bool havePrepared = false;

    if (g_workerThread) {
        // Fast path: reuse background BELOW_NORMAL worker's already-prepared scan (0 disk I/O on GameThread)
        // Guarded by g_dirDirty, g_workerScanning (no mid-scan stale read), and an O(1) root dir mtime check.
        const int64_t liveRootMtime = QueryDirMtimeTicks(ToWin32Backslashes(Utf8ToWide(params.mapsDir)));
        if (!doForce &&
            !g_dirDirty.load(std::memory_order_acquire) &&
            !g_workerScanning.load(std::memory_order_acquire)) {
            std::lock_guard<std::mutex> lk(g_workerMutex);
            const bool rootMtimeMatch = (liveRootMtime == 0 || g_prepared.rootMtimeTicks == liveRootMtime);
            if (g_prepared.valid && g_prepared.paramsKey == wantedKey && rootMtimeMatch) {
                if (g_prepared.signature == g_state.lastSignature && !g_state.lastSignature.empty()) {
                    // Pure RAM No-Op: skip copying map list, skip LoadManifest, skip redundant status.json writes!
                    g_state.lastMapsDir = params.mapsDir;
                    g_state.lastKeepBaked = params.keepBakedMaps;
                    g_state.lastSkippedCount = g_prepared.skippedCount;
                    g_state.lastWasNoop = true;
                    g_state.lastLoadOk = true;
                    const auto t1 = std::chrono::steady_clock::now();
                    g_state.lastOpMs = std::chrono::duration<double, std::milli>(t1 - t0).count();
                    if (!g_state.lastStatusWrittenAsNoop) {
                        WriteStatusFileLocked();
                    }
                    return;
                }
                prep = g_prepared;
                havePrepared = true;
            }
        }

        if (!havePrepared) {
            uint64_t myGen = 0;
            {
                std::lock_guard<std::mutex> lk(g_workerMutex);
                g_workerReq.params = params;
                g_workerReq.pakFilesInnerJson = g_state.pakFilesInnerJson;
                g_workerReq.runtimeDir = GetRuntimeDirLocked();
                myGen = ++g_workerReq.requestGen;
            }
            if (g_workerWakeEvent) SetEvent(g_workerWakeEvent);

            std::unique_lock<std::mutex> lk(g_workerMutex);
            g_workerDoneCv.wait(lk, [&]() {
                return (g_prepared.valid && g_prepared.completedGen >= myGen) ||
                       g_workerStop.load(std::memory_order_acquire);
            });
            if (g_prepared.valid) {
                prep = g_prepared;
                havePrepared = true;
            }
        }
    }

    if (!havePrepared) {
        // Fallback if worker thread could not be created
        std::vector<ScannedMap> scanned;
        std::string sig;
        int skipped = 0;
        ScanBinFolder(params, scanned, sig, skipped);
        const fs::path manifestPath = GetRuntimeDirLocked() / L"MapLoaderManifest.json";
        const std::string manifestJson = BuildManifestJson(scanned, params.keepBakedMaps, g_state.pakFilesInnerJson);
        std::lock_guard<std::mutex> mlk(g_manifestFileMutex);
        prep.manifestWriteOk = WriteAllAtomic(manifestPath, manifestJson);
        prep.manifestPathW = manifestPath.wstring();
        prep.manifestPathUtf8 = NormalizeSlashes(WideToUtf8(prep.manifestPathW));
        prep.signature = std::move(sig);
        prep.skippedCount = skipped;
        prep.maps = std::move(scanned);
        prep.valid = true;
    }

    g_state.lastMapsDir = params.mapsDir;
    g_state.lastKeepBaked = params.keepBakedMaps;
    g_state.lastSkippedCount = prep.skippedCount;

    if (!doForce && prep.signature == g_state.lastSignature && !g_state.lastSignature.empty()) {
        g_state.lastWasNoop = true;
        g_state.lastLoadOk = true;
        const auto t1 = std::chrono::steady_clock::now();
        g_state.lastOpMs = std::chrono::duration<double, std::milli>(t1 - t0).count();
        if (!g_state.lastStatusWrittenAsNoop) {
            WriteStatusFileLocked();
        }
        return;
    }

    if (params.cloudSaveSubAddr == 0) {
        g_state.lastError = "cloudsave_addr was 0 in _runtime/cmd.txt.";
        WriteStatusFileLocked();
        return;
    }

    uint8_t* csSub = reinterpret_cast<uint8_t*>((uintptr_t)params.cloudSaveSubAddr);
    if (!IsReadableAddress(csSub, g_state.bakedManifestOffset + 0x20)) {
        g_state.lastError = "Invalid UOF1047CloudSaveSubsystem pointer.";
        WriteStatusFileLocked();
        return;
    }

    if (!prep.manifestWriteOk) {
        g_state.lastError = "Failed to write _runtime/MapLoaderManifest.json.";
        WriteStatusFileLocked();
        return;
    }

    // GameThread executes ONLY UE LoadManifestFromPath & UI Refresh
    FString uePath{};
    uePath.Data = const_cast<wchar_t*>(prep.manifestPathW.c_str());
    uePath.ArrayNum = (int32_t)prep.manifestPathW.size() + 1;
    uePath.ArrayMax = uePath.ArrayNum;

    void* bakedManifestPtr = csSub + g_state.bakedManifestOffset;
    bool okLoad = false;
    {
        std::lock_guard<std::mutex> mlk(g_manifestFileMutex);
        okLoad = g_state.fnLoadManifestFromPath(&uePath, bakedManifestPtr);
    }

    g_state.lastLoadOk = okLoad;
    g_state.lastManifestPath = prep.manifestPathUtf8;

    if (okLoad) {
        // Read live TArray<FCloudSaveFileEntry>::ArrayNum at BakedUgcManifest + 0x18 (subsystem + 0xB8)
        int32_t liveCount = 0;
        std::memcpy(&liveCount, csSub + g_state.bakedManifestOffset + 0x18, sizeof(liveCount));
        g_state.lastManifestAppliedCount = liveCount;
        g_state.lastCustomCount = (int)prep.maps.size();
        g_state.lastTotalCount = g_state.lastCustomCount + (params.keepBakedMaps ? g_state.pakMapCount : 0);
        g_state.lastMaps = std::move(prep.maps);
        g_state.lastSignature = std::move(prep.signature);
        g_state.lastError.clear();

        if (params.providerAddr != 0) {
            g_state.lastUiRefreshed = RefreshCommunityProviderLocked(params.providerAddr);
        }
    } else {
        g_state.lastError = "LoadManifestFromPath returned false.";
    }

    const auto t1 = std::chrono::steady_clock::now();
    g_state.lastOpMs = std::chrono::duration<double, std::milli>(t1 - t0).count();
    WriteStatusFileLocked();
}

void ExecuteRestoreLocked() {
    const auto t0 = std::chrono::steady_clock::now();
    g_state.lastWasNoop = false;
    g_state.lastUiRefreshed = false;
    g_state.lastLoadOk = false;

    if (!ResolveEngineSymbolsLocked()) {
        WriteStatusFileLocked();
        return;
    }

    const SyncParams params = ReadCmdFileLocked();
    if (params.cloudSaveSubAddr != 0 && g_state.fnGetBakedUgcManifestPath) {
        uint8_t* csSub = reinterpret_cast<uint8_t*>((uintptr_t)params.cloudSaveSubAddr);
        if (IsReadableAddress(csSub, g_state.bakedManifestOffset + 0x20)) {
            FString pakManifestPath{};
            g_state.fnGetBakedUgcManifestPath(&pakManifestPath);
            if (pakManifestPath.Data && pakManifestPath.ArrayNum > 1) {
                void* bakedManifestPtr = csSub + g_state.bakedManifestOffset;
                g_state.lastLoadOk = g_state.fnLoadManifestFromPath(&pakManifestPath, bakedManifestPtr);
                if (g_state.lastLoadOk) {
                    int32_t liveCount = 0;
                    std::memcpy(&liveCount, csSub + g_state.bakedManifestOffset + 0x18, sizeof(liveCount));
                    g_state.lastManifestAppliedCount = liveCount;
                    g_state.lastCustomCount = 0;
                    g_state.lastTotalCount = liveCount;
                    g_state.lastMaps.clear();
                    g_state.lastSignature.clear();
                    if (params.providerAddr != 0) {
                        g_state.lastUiRefreshed = RefreshCommunityProviderLocked(params.providerAddr);
                    }
                }
            }
            FreeUeFString(pakManifestPath);
        }
    }

    const auto t1 = std::chrono::steady_clock::now();
    g_state.lastOpMs = std::chrono::duration<double, std::milli>(t1 - t0).count();
    WriteStatusFileLocked();
}

} // namespace

// ----------------------------------------------------------------------------
// Zero-Lua-ABI Exported C Entrypoints (Called via Lua package.loadlib)
// ----------------------------------------------------------------------------

extern "C" {

__declspec(dllexport) int ml_init(void* /*luaState*/) {
    std::lock_guard<std::mutex> lock(g_mutex);
    if (ResolveEngineSymbolsLocked()) {
        EnsurePakManifestSnapshotLocked();
        EnsureScanWorkerStartedLocked();
        // Opportunistically warm background scan if cmd.txt already exists from prior run
        const SyncParams prevParams = ReadCmdFileLocked();
        if (!prevParams.mapsDir.empty()) {
            TriggerAsyncPreScanLocked(prevParams);
        }
    }
    WriteStatusFileLocked();
    return 0;
}

__declspec(dllexport) int ml_sync(void* /*luaState*/) {
    std::lock_guard<std::mutex> lock(g_mutex);
    ExecuteSyncLocked(false);
    return 0;
}

__declspec(dllexport) int ml_reload(void* /*luaState*/) {
    std::lock_guard<std::mutex> lock(g_mutex);
    ExecuteSyncLocked(true);
    return 0;
}

__declspec(dllexport) int ml_refresh_ui(void* /*luaState*/) {
    std::lock_guard<std::mutex> lock(g_mutex);
    if (!g_state.initialized) ResolveEngineSymbolsLocked();
    const SyncParams params = ReadCmdFileLocked();
    g_state.lastUiRefreshed = RefreshCommunityProviderLocked(params.providerAddr);
    WriteStatusFileLocked();
    return 0;
}

__declspec(dllexport) int ml_restore(void* /*luaState*/) {
    std::lock_guard<std::mutex> lock(g_mutex);
    ExecuteRestoreLocked();
    return 0;
}

// Offline PE resolver verification export (used by build-time test harness only)
__declspec(dllexport) int ml_verify_pe_image(void* mappedImageBase) {
    std::lock_guard<std::mutex> lock(g_mutex);
    const bool ok = ResolveEngineSymbolsLocked(reinterpret_cast<uint8_t*>(mappedImageBase), false);
    WriteStatusFileLocked();
    return ok ? 1 : 0;
}

// Offline folder + ZIP info.json scan test export (writes manifest + status without calling UE)
__declspec(dllexport) int ml_test_scan(void* /*unused*/) {
    std::lock_guard<std::mutex> lock(g_mutex);
    const auto t0 = std::chrono::steady_clock::now();
    const SyncParams params = ReadCmdFileLocked();
    std::vector<ScannedMap> scanned;
    std::string sig;
    int skipped = 0;
    ScanBinFolder(params, scanned, sig, skipped);

    const fs::path manifestPath = GetRuntimeDirLocked() / L"MapLoaderManifest.json";
    const std::string manifestJson = BuildManifestJson(scanned, false, std::string());
    WriteAllAtomic(manifestPath, manifestJson);

    g_state.lastMapsDir = params.mapsDir;
    g_state.lastManifestPath = NormalizeSlashes(WideToUtf8(manifestPath.wstring()));
    g_state.lastKeepBaked = params.keepBakedMaps;
    g_state.lastCustomCount = (int)scanned.size();
    g_state.lastTotalCount = (int)scanned.size();
    g_state.lastSkippedCount = skipped;
    g_state.lastMaps = std::move(scanned);
    const auto t1 = std::chrono::steady_clock::now();
    g_state.lastOpMs = std::chrono::duration<double, std::milli>(t1 - t0).count();
    WriteStatusFileLocked();
    return g_state.lastCustomCount;
}

} // extern "C"

BOOL WINAPI DllMain(HINSTANCE hinstDLL, DWORD fdwReason, LPVOID lpvReserved) {
    if (fdwReason == DLL_PROCESS_ATTACH) {
        g_hModule = hinstDLL;
        DisableThreadLibraryCalls(hinstDLL);
    } else if (fdwReason == DLL_PROCESS_DETACH) {
        g_hookEnabled.store(false, std::memory_order_release);
        g_workerStop.store(true, std::memory_order_release);
        if (g_workerWakeEvent) {
            SetEvent(g_workerWakeEvent);
        }
        if (lpvReserved == nullptr) {
            // Dynamic FreeLibrary unload only: safe to lock g_mutex & restore hook bytes.
            // Never wait/join threads or acquire mutexes during process exit (lpvReserved != nullptr).
            std::lock_guard<std::mutex> lock(g_mutex);
            UninstallResolveSavePathHookLocked();
            if (g_workerThread) {
                CloseHandle(g_workerThread);
                g_workerThread = nullptr;
            }
            if (g_workerWakeEvent) {
                CloseHandle(g_workerWakeEvent);
                g_workerWakeEvent = nullptr;
            }
        }
    }
    return TRUE;
}
