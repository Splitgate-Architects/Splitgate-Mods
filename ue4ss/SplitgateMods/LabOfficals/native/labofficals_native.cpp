// ============================================================================
// LabOfficals Native Helper DLL (labofficals_native.cpp)
// Target: Splitgate 2 / Splitgate: Arena Reloaded (PortalWars2-Win64-Shipping)
//
// Loaded directly inside PortalWars2-Win64-Shipping.exe via Lua's
// `package.loadlib(".../labofficals_native.dll", "<export>")` with ZERO
// UE4SS C++ SDK / Lua ABI coupling (never touches lua_State*).
//
// Root Cause Solved:
//   `UCF1047EditTimeSpawnSelectionComponent::ChoosePlayerStart` queries
//   `UGF1047ActorCacheSubsystem::GetActorsOfClass(ACF1047EditTimePlayerStart)`.
//   Standard Creative Canvas maps have 6-12 `ACF1047EditTimePlayerStart`
//   actors; Official Arena/Onslaught/BR maps have 0. When empty,
//   `ChoosePlayerStart` returns `nullptr`, preventing `BP_EditPawn_C` from
//   spawning, leaving the PlayerController in `NAME_Spectating`, which causes
//   `UCF1047EditToolsComponent` to immediately call `ClientSetEditMode(false, true)`
//   (hiding the Editor HUD, disabling Creative IMCs, and locking camera movement).
//
// Surgical 5-Byte Call-Site Hook (Zero Hardcoded RVAs):
//   1) One-shot dynamic PE resolver (< 5 ms at init):
//        - `ACF1047EditTimePlayerStart::GetPrivateStaticClass`
//        - `AGF1047PlayerStart::GetPrivateStaticClass`
//        - `APlayerStart::GetPrivateStaticClass`
//        - Exact `E8 <rel32>` call to `UGF1047ActorCacheSubsystem::GetActorsOfClass`
//          inside `UCF1047EditTimeSpawnSelectionComponent::ChoosePlayerStart`
//   2) Patches ONLY that 5-byte `E8` call site to jump through a +-2GB
//      executable relay stub to `Detour_GetEditTimePlayerStarts`:
//        - Always calls original `GetActorsOfClass(ACF1047EditTimePlayerStart)`
//        - If `ArrayNum > 0` (all 4 Canvas maps) OR hook disabled -> returns
//          original array untouched (100% vanilla behavior).
//        - If `ArrayNum == 0` (Official map) AND enabled -> falls back to
//          `GetActorsOfClass(AGF1047PlayerStart)` (or `APlayerStart`), letting
//          the rest of `ChoosePlayerStart` (PlayerState registration + random
//          spawn selection) execute natively.
//   3) Atomic live enable/disable (`lo_enable` / `lo_disable`) and status IPC
//      written to `_runtime/status.json` only on explicit Lua calls.
//
// Build (MSVC x64 Developer Command Prompt):
//   cl /nologo /O2 /MT /EHsc /std:c++17 /LD /DNDEBUG labofficals_native.cpp ^
//      /Fe:..\labofficals_native.dll
// ============================================================================

#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>

#include <atomic>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <cwchar>
#include <filesystem>
#include <fstream>
#include <iomanip>
#include <mutex>
#include <sstream>
#include <string>
#include <vector>

namespace fs = std::filesystem;

namespace {

// ----------------------------------------------------------------------------
// UE5 ABI Minimal Layouts (verified against PortalWars2-Win64-Shipping.exe)
// ----------------------------------------------------------------------------

struct FActorArray {
    void** Data;
    int32_t ArrayNum;
    int32_t ArrayMax;
};

using FnGetStaticClass   = void* (*)();
using FnGetActorsOfClass = const FActorArray* (*)(void* actorCache, void** classPtr);

// ----------------------------------------------------------------------------
// Global State
// ----------------------------------------------------------------------------

HMODULE g_hModule = nullptr;
std::mutex g_mutex;
fs::path g_runtimeDir;

struct NativeState {
    bool initialized = false;
    bool ok = false;
    bool hookInstalled = false;

    uint8_t* moduleBase = nullptr;
    double scanMs = 0.0;
    std::string lastError;

    // Dynamically resolved engine addresses
    const uint8_t* fnEditTimeStartClass = nullptr;
    const uint8_t* fnGFPlayerStartClass = nullptr;
    const uint8_t* fnPlayerStartClass = nullptr;
    uint8_t* pCallSite = nullptr;
    const uint8_t* fnGetActorsOfClass = nullptr;

    // 5-byte call-site hook + +-2GB relay stub
    uint8_t origCallBytes[5]{};
    uint8_t* relayStub = nullptr;
};

NativeState g_state;

// Hot-path lock-free atomics (read inside Detour_GetEditTimePlayerStarts)
std::atomic<bool> g_hookEnabled{ false };
std::atomic<FnGetActorsOfClass> g_fnGetActorsOfClass{ nullptr };
std::atomic<FnGetStaticClass> g_fnGetGFPlayerStartClass{ nullptr };
std::atomic<FnGetStaticClass> g_fnGetPlayerStartClass{ nullptr };
std::atomic<uint64_t> g_totalCalls{ 0 };
std::atomic<uint64_t> g_fallbackHits{ 0 };
std::atomic<int32_t> g_lastFallbackCount{ 0 };
std::atomic<int32_t> g_lastFallbackKind{ 0 }; // 0=none, 1=GF1047PlayerStart, 2=APlayerStart

// ----------------------------------------------------------------------------
// Filesystem & JSON Helpers
// ----------------------------------------------------------------------------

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

std::string JsonEscape(const std::string& s) {
    std::string out;
    out.reserve(s.size() + 8);
    for (unsigned char c : s) {
        switch (c) {
            case '"':  out += "\\\""; break;
            case '\\': out += "\\\\"; break;
            case '\n': out += "\\n";  break;
            case '\r': out += "\\r";  break;
            case '\t': out += "\\t";  break;
            default:
                if (c >= 0x20) out.push_back((char)c);
                break;
        }
    }
    return out;
}

bool WriteAllAtomic(const fs::path& dst, const std::string& content) {
    fs::path tmp = dst;
    tmp += L".tmp";
    {
        std::ofstream ofs(tmp, std::ios::binary | std::ios::trunc);
        if (!ofs) return false;
        ofs.write(content.data(), (std::streamsize)content.size());
        if (!ofs) return false;
    }
    if (!MoveFileExW(tmp.c_str(), dst.c_str(), MOVEFILE_REPLACE_EXISTING)) {
        std::error_code ec;
        fs::remove(tmp, ec);
        return false;
    }
    return true;
}

// ----------------------------------------------------------------------------
// PE Section & Dynamic Byte/Xref Scanner (Zero Hardcoded RVAs)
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
    const size_t charCount = std::wcslen(literal) + 1; // include NUL
    const size_t needleBytes = charCount * sizeof(wchar_t);
    if (needleBytes > span.size) return nullptr;

    const auto* needle = reinterpret_cast<const uint8_t*>(literal);
    const uint8_t* cur = span.start;
    const uint8_t* end = span.start + span.size - needleBytes;

    while (cur <= end) {
        const uint8_t* hit = static_cast<const uint8_t*>(
            std::memchr(cur, needle[0], (size_t)(end - cur + 1)));
        if (!hit) break;
        if (std::memcmp(hit, needle, needleBytes) == 0) {
            // Require word-aligned start and NUL or section boundary before string
            const bool aligned = ((uintptr_t)(hit - span.start) & 1u) == 0;
            const bool cleanBefore =
                (hit < span.start + 2) || (hit[-2] == 0 && hit[-1] == 0);
            if (aligned && cleanBefore) {
                return hit;
            }
        }
        cur = hit + 1;
    }
    return nullptr;
}

const uint8_t* DecodeRel32Call(const uint8_t* callInstr) {
    int32_t disp = 0;
    std::memcpy(&disp, callInstr + 1, sizeof(disp));
    return callInstr + 5 + disp;
}

const uint8_t* DecodeRipLea(const uint8_t* leaInstr) {
    // 48 8D xx <disp32> (7 bytes)
    int32_t disp = 0;
    std::memcpy(&disp, leaInstr + 3, sizeof(disp));
    return leaInstr + 7 + disp;
}

// Single-pass .text scanner for up to 3 `48 8D 15 <disp32>` (lea rdx, [rip+disp32])
// instructions referencing class name pointers, each preceded within 0x68 bytes by
// the UE5 GetPrivateStaticClass prologue `4C 8B DC 48 83 EC 78` (`mov r11, rsp; sub rsp, 78h`).
// Scanning for opcode `0x8D` (instead of the ubiquitous `0x48` REX.W prefix) in a
// single pass reduces init scan time from ~650 ms to < 15 ms.
void FindGetPrivateStaticClassesSinglePass(
    const SectionSpan& textSec,
    const uint8_t* targetA, const uint8_t*& outA,
    const uint8_t* targetB, const uint8_t*& outB,
    const uint8_t* targetC, const uint8_t*& outC) {
    outA = nullptr;
    outB = nullptr;
    outC = nullptr;
    if (!textSec.start || textSec.size < 16) return;

    int remaining = (targetA ? 1 : 0) + (targetB ? 1 : 0) + (targetC ? 1 : 0);
    if (remaining == 0) return;

    static const uint8_t kPrologue[7] = { 0x4C, 0x8B, 0xDC, 0x48, 0x83, 0xEC, 0x78 };

    auto findPrologue = [&](const uint8_t* leaInstr) -> const uint8_t* {
        if (leaInstr < textSec.start + sizeof(kPrologue)) return nullptr;
        const uint8_t* minBack = (leaInstr > textSec.start + 0x68) ? (leaInstr - 0x68) : textSec.start;
        for (const uint8_t* p = leaInstr - sizeof(kPrologue); p >= minBack; --p) {
            if (std::memcmp(p, kPrologue, sizeof(kPrologue)) == 0) {
                return p;
            }
            if (p == minBack) break;
        }
        return nullptr;
    };

    // Valid 7-byte `48 8D 15 <disp32>` instruction starts at `hit - 1` and ends at `hit + 6`.
    const uint8_t* cur = textSec.start + 1;
    const uint8_t* end = textSec.start + textSec.size - 6;

    while (cur <= end && remaining > 0) {
        const uint8_t* hit = static_cast<const uint8_t*>(
            std::memchr(cur, 0x8D, (size_t)(end - cur + 1)));
        if (!hit) break;

        if (hit[-1] == 0x48 && hit[1] == 0x15) {
            const uint8_t* leaInstr = hit - 1;
            const uint8_t* ref = DecodeRipLea(leaInstr);
            if (!outA && targetA && ref == targetA) {
                if (const uint8_t* fn = findPrologue(leaInstr)) {
                    outA = fn;
                    --remaining;
                }
            } else if (!outB && targetB && ref == targetB) {
                if (const uint8_t* fn = findPrologue(leaInstr)) {
                    outB = fn;
                    --remaining;
                }
            } else if (!outC && targetC && ref == targetC) {
                if (const uint8_t* fn = findPrologue(leaInstr)) {
                    outC = fn;
                    --remaining;
                }
            }
        }
        cur = hit + 1;
    }
}

std::vector<const uint8_t*> FindDirectCalls(const SectionSpan& span, const uint8_t* target) {
    std::vector<const uint8_t*> results;
    if (!span.start || !target || span.size < 5) return results;

    const uint8_t* cur = span.start;
    const uint8_t* end = span.start + span.size - 5;
    while (cur <= end) {
        const uint8_t* hit = static_cast<const uint8_t*>(
            std::memchr(cur, 0xE8, (size_t)(end - cur + 1)));
        if (!hit) break;
        if (DecodeRel32Call(hit) == target) {
            results.push_back(hit);
        }
        cur = hit + 1;
    }
    return results;
}

// Allocates a single RW page within +-1.8 GB of targetAddr so a 5-byte `E8 rel32`
// call can reach it directly (switched to PAGE_EXECUTE_READ after stub write).
uint8_t* AllocNearPage(const void* targetAddr) {
    SYSTEM_INFO si{};
    GetSystemInfo(&si);
    const uintptr_t gran = si.dwAllocationGranularity ? (uintptr_t)si.dwAllocationGranularity : 0x10000ULL;
    const uintptr_t base = (uintptr_t)targetAddr;
    const uintptr_t maxDelta = 0x70000000ULL; // 1.75 GB (safely inside signed int32)
    const uintptr_t minAddr = (uintptr_t)si.lpMinimumApplicationAddress;
    const uintptr_t maxAddr = (uintptr_t)si.lpMaximumApplicationAddress;

    auto tryAddr = [&](uintptr_t candidate) -> uint8_t* {
        candidate &= ~(gran - 1);
        if (candidate < minAddr || candidate >= maxAddr) return nullptr;
        int64_t diff = (int64_t)candidate - (int64_t)base;
        if (diff < -(int64_t)maxDelta || diff > (int64_t)maxDelta) return nullptr;
        void* p = VirtualAlloc((void*)candidate, 0x1000, MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE);
        return reinterpret_cast<uint8_t*>(p);
    };

    // Probe alternating upward and downward in 256 KB steps (fast, < 1 ms)
    for (uintptr_t step = gran * 4; step < maxDelta; step += gran * 4) {
        if (base + step > base) {
            if (uint8_t* p = tryAddr(base + step)) return p;
        }
        if (base > step) {
            if (uint8_t* p = tryAddr(base - step)) return p;
        }
    }
    return nullptr;
}

// ----------------------------------------------------------------------------
// Hot-Path Detour (Called from ChoosePlayerStart at pCallSite)
// ----------------------------------------------------------------------------

const FActorArray* Detour_GetEditTimePlayerStarts(void* actorCache, void** classPtr) {
    const FnGetActorsOfClass fnOrig = g_fnGetActorsOfClass.load(std::memory_order_acquire);
    if (!fnOrig) return nullptr;

    // 1) Always call original GetActorsOfClass(ACF1047EditTimePlayerStart) first
    const FActorArray* origRes = fnOrig(actorCache, classPtr);
    g_totalCalls.fetch_add(1, std::memory_order_relaxed);

    // 2) Canvas maps (ArrayNum > 0) or hook disabled -> 100% untouched vanilla
    if (!origRes || origRes->ArrayNum > 0 || !g_hookEnabled.load(std::memory_order_acquire)) {
        return origRes;
    }

    // 3) Official map (0 ACF1047EditTimePlayerStart actors):
    //    Fallback #1 -> AGF1047PlayerStart (all official Arena/Onslaught/BR spawns)
    if (const FnGetStaticClass fnGF = g_fnGetGFPlayerStartClass.load(std::memory_order_acquire)) {
        void* gfClass = fnGF();
        if (gfClass) {
            const FActorArray* gfRes = fnOrig(actorCache, &gfClass);
            if (gfRes && gfRes->ArrayNum > 0) {
                g_fallbackHits.fetch_add(1, std::memory_order_relaxed);
                g_lastFallbackCount.store(gfRes->ArrayNum, std::memory_order_relaxed);
                g_lastFallbackKind.store(1, std::memory_order_relaxed);
                return gfRes;
            }
        }
    }

    // 4) Fallback #2 -> APlayerStart (any generic UE PlayerStart subclass)
    if (const FnGetStaticClass fnPS = g_fnGetPlayerStartClass.load(std::memory_order_acquire)) {
        void* psClass = fnPS();
        if (psClass) {
            const FActorArray* psRes = fnOrig(actorCache, &psClass);
            if (psRes && psRes->ArrayNum > 0) {
                g_fallbackHits.fetch_add(1, std::memory_order_relaxed);
                g_lastFallbackCount.store(psRes->ArrayNum, std::memory_order_relaxed);
                g_lastFallbackKind.store(2, std::memory_order_relaxed);
                return psRes;
            }
        }
    }

    return origRes;
}

// ----------------------------------------------------------------------------
// Hook Install / Uninstall (Surgical 5-Byte Relative Call Patch)
// ----------------------------------------------------------------------------

bool InstallCallSiteHookLocked() {
    if (g_state.hookInstalled) return true;
    if (!g_state.pCallSite || !g_state.fnGetActorsOfClass) return false;

    if (!g_state.relayStub) {
        g_state.relayStub = AllocNearPage(g_state.pCallSite);
        if (!g_state.relayStub) {
            g_state.lastError = "Failed to allocate +-2GB relay stub near ChoosePlayerStart.";
            return false;
        }
        // Write 14-byte absolute jump: `FF 25 00 00 00 00 <64-bit addr>`
        const uint64_t detourAddr = reinterpret_cast<uint64_t>(&Detour_GetEditTimePlayerStarts);
        g_state.relayStub[0] = 0xFF;
        g_state.relayStub[1] = 0x25;
        g_state.relayStub[2] = 0x00;
        g_state.relayStub[3] = 0x00;
        g_state.relayStub[4] = 0x00;
        g_state.relayStub[5] = 0x00;
        std::memcpy(g_state.relayStub + 6, &detourAddr, sizeof(detourAddr));

        DWORD oldStubProt = 0;
        if (!VirtualProtect(g_state.relayStub, 0x1000, PAGE_EXECUTE_READ, &oldStubProt)) {
            VirtualFree(g_state.relayStub, 0, MEM_RELEASE);
            g_state.relayStub = nullptr;
            g_state.lastError = "Failed to set relay stub to PAGE_EXECUTE_READ.";
            return false;
        }
        FlushInstructionCache(GetCurrentProcess(), g_state.relayStub, 16);
    }

    const int64_t rel = (int64_t)(g_state.relayStub - (g_state.pCallSite + 5));
    if (rel < INT32_MIN || rel > INT32_MAX) {
        g_state.lastError = "Relay stub out of rel32 range.";
        return false;
    }

    std::memcpy(g_state.origCallBytes, g_state.pCallSite, 5);
    uint8_t patch[5]{};
    patch[0] = 0xE8;
    const int32_t rel32 = (int32_t)rel;
    std::memcpy(patch + 1, &rel32, sizeof(rel32));

    DWORD oldProt = 0;
    if (!VirtualProtect(g_state.pCallSite, 5, PAGE_EXECUTE_READWRITE, &oldProt)) {
        g_state.lastError = "VirtualProtect failed on ChoosePlayerStart call site.";
        return false;
    }
    std::memcpy(g_state.pCallSite, patch, 5);
    DWORD dummy = 0;
    VirtualProtect(g_state.pCallSite, 5, oldProt, &dummy);
    FlushInstructionCache(GetCurrentProcess(), g_state.pCallSite, 5);

    g_state.hookInstalled = true;
    return true;
}

void UninstallCallSiteHookLocked() {
    g_hookEnabled.store(false, std::memory_order_release);
    if (!g_state.hookInstalled || !g_state.pCallSite) return;

    DWORD oldProt = 0;
    if (VirtualProtect(g_state.pCallSite, 5, PAGE_EXECUTE_READWRITE, &oldProt)) {
        std::memcpy(g_state.pCallSite, g_state.origCallBytes, 5);
        DWORD dummy = 0;
        VirtualProtect(g_state.pCallSite, 5, oldProt, &dummy);
        FlushInstructionCache(GetCurrentProcess(), g_state.pCallSite, 5);
    }
    g_state.hookInstalled = false;
    // Keep relayStub mapped until process exit so an in-flight caller never faults
}

// ----------------------------------------------------------------------------
// Status JSON Export (Read by Lua for diagnostics / /laboff status / /inspect)
// ----------------------------------------------------------------------------

void WriteStatusFileLocked() {
    const fs::path statusPath = GetRuntimeDirLocked() / L"status.json";
    const uintptr_t base = reinterpret_cast<uintptr_t>(g_state.moduleBase);

    auto fmtRva = [base](const void* p) -> std::string {
        if (!p || !base) return "0x0";
        char buf[32];
        std::snprintf(buf, sizeof(buf), "0x%llx", (unsigned long long)((uintptr_t)p - base));
        return buf;
    };

    auto fmtPtr = [](const void* p) -> std::string {
        char buf[32];
        std::snprintf(buf, sizeof(buf), "0x%llx", (unsigned long long)(uintptr_t)p);
        return buf;
    };

    const int32_t kind = g_lastFallbackKind.load(std::memory_order_relaxed);
    const char* kindStr = (kind == 1) ? "GF1047PlayerStart" : (kind == 2 ? "APlayerStart" : "none");

    std::ostringstream os;
    os << "{\n"
       << "  \"initialized\": " << (g_state.initialized ? "true" : "false") << ",\n"
       << "  \"ok\": " << (g_state.ok ? "true" : "false") << ",\n"
       << "  \"hook_installed\": " << (g_state.hookInstalled ? "true" : "false") << ",\n"
       << "  \"hook_enabled\": " << (g_hookEnabled.load(std::memory_order_acquire) ? "true" : "false") << ",\n"
       << "  \"scan_ms\": " << std::fixed << std::setprecision(2) << g_state.scanMs << ",\n"
       << "  \"edit_time_start_class_rva\": \"" << fmtRva(g_state.fnEditTimeStartClass) << "\",\n"
       << "  \"gf_player_start_class_rva\": \"" << fmtRva(g_state.fnGFPlayerStartClass) << "\",\n"
       << "  \"player_start_class_rva\": \"" << fmtRva(g_state.fnPlayerStartClass) << "\",\n"
       << "  \"choose_player_start_call_rva\": \"" << fmtRva(g_state.pCallSite) << "\",\n"
       << "  \"get_actors_of_class_rva\": \"" << fmtRva(g_state.fnGetActorsOfClass) << "\",\n"
       << "  \"relay_stub\": \"" << fmtPtr(g_state.relayStub) << "\",\n"
       << "  \"total_calls\": " << g_totalCalls.load(std::memory_order_relaxed) << ",\n"
       << "  \"fallback_hits\": " << g_fallbackHits.load(std::memory_order_relaxed) << ",\n"
       << "  \"last_fallback_count\": " << g_lastFallbackCount.load(std::memory_order_relaxed) << ",\n"
       << "  \"last_fallback_kind\": \"" << kindStr << "\",\n"
       << "  \"error\": \"" << JsonEscape(g_state.lastError) << "\"\n"
       << "}\n";

    WriteAllAtomic(statusPath, os.str());
}

// ----------------------------------------------------------------------------
// Dynamic Engine Symbol Resolution (Called Once on Init)
// ----------------------------------------------------------------------------

bool ResolveAndHookLocked() {
    if (g_state.initialized) {
        return g_state.ok;
    }

    const auto t0 = std::chrono::steady_clock::now();
    g_state.initialized = true;
    g_state.ok = false;
    g_state.lastError.clear();

    uint8_t* base = reinterpret_cast<uint8_t*>(GetModuleHandleW(nullptr));
    g_state.moduleBase = base;

    SectionSpan textSec{}, rdataSec{};
    if (!FindPeSections(base, textSec, rdataSec)) {
        g_state.lastError = "Failed to locate .text/.rdata PE sections.";
        return false;
    }

    // 1-3) Resolve all three GetPrivateStaticClass functions in ONE single-pass .text scan on `0x8D`:
    //      UE5 stores L"A<ClassName>" and passes +2 (skipping 'A').
    const uint8_t* strEditStartFull = FindExactWideString(rdataSec, L"ACF1047EditTimePlayerStart");
    if (!strEditStartFull) {
        g_state.lastError = "Failed to locate L\"ACF1047EditTimePlayerStart\" in .rdata.";
        return false;
    }
    const uint8_t* strGFStartFull = FindExactWideString(rdataSec, L"AGF1047PlayerStart");
    const uint8_t* strPSFull = FindExactWideString(rdataSec, L"APlayerStart");

    const uint8_t* fnEditStart = nullptr;
    const uint8_t* fnGFStart = nullptr;
    const uint8_t* fnPSStart = nullptr;
    FindGetPrivateStaticClassesSinglePass(
        textSec,
        strEditStartFull + 2, fnEditStart,
        strGFStartFull ? (strGFStartFull + 2) : nullptr, fnGFStart,
        strPSFull ? (strPSFull + 2) : nullptr, fnPSStart);

    if (!fnEditStart) {
        g_state.lastError = "Failed to locate ACF1047EditTimePlayerStart::GetPrivateStaticClass.";
        return false;
    }
    g_state.fnEditTimeStartClass = fnEditStart;
    g_state.fnGFPlayerStartClass = fnGFStart;
    g_state.fnPlayerStartClass = fnPSStart;

    if (!g_state.fnPlayerStartClass && fnEditStart) {
        // Inside fnEditStart: offset +0x3B is `48 8D 05 <disp32>` -> SuperClass::StaticClass (APlayerStart)
        if (fnEditStart[0x3B] == 0x48 && fnEditStart[0x3C] == 0x8D && fnEditStart[0x3D] == 0x05) {
            const uint8_t* cand = DecodeRipLea(fnEditStart + 0x3B);
            static const uint8_t kPrologue[7] = { 0x4C, 0x8B, 0xDC, 0x48, 0x83, 0xEC, 0x78 };
            if (cand >= textSec.start && cand + 7 <= textSec.start + textSec.size &&
                std::memcmp(cand, kPrologue, sizeof(kPrologue)) == 0) {
                g_state.fnPlayerStartClass = cand;
            }
        }
    }

    if (!g_state.fnGFPlayerStartClass && !g_state.fnPlayerStartClass) {
        g_state.lastError = "Failed to resolve fallback PlayerStart static class (GF1047PlayerStart / APlayerStart).";
        return false;
    }

    // 4) Find the caller of ACF1047EditTimePlayerStart::GetPrivateStaticClass
    //    inside UCF1047EditTimeSpawnSelectionComponent::ChoosePlayerStart.
    //    Fast path: scan +-512 KB around fnEditStart first (same module, < 0.1 ms),
    //    then full .text fallback if LTCG relocated it.
    const size_t kWindow = 512 * 1024;
    const uint8_t* winStart = (fnEditStart > textSec.start + kWindow) ? (fnEditStart - kWindow) : textSec.start;
    const uint8_t* winEnd = (fnEditStart + kWindow < textSec.start + textSec.size)
        ? (fnEditStart + kWindow) : (textSec.start + textSec.size);
    SectionSpan localSpan{ winStart, (size_t)(winEnd - winStart) };

    std::vector<const uint8_t*> callers = FindDirectCalls(localSpan, fnEditStart);
    if (callers.empty()) {
        callers = FindDirectCalls(textSec, fnEditStart);
    }
    if (callers.empty()) {
        g_state.lastError = "Failed to locate ChoosePlayerStart caller of ACF1047EditTimePlayerStart::StaticClass.";
        return false;
    }

    // 5) Locate the exact `GetActorsOfClass` call site +0x18..+0x70 bytes ahead:
    //      48 8B CE        ; mov rcx, rsi
    //      E8 xx xx xx xx  ; call UGF1047ActorCacheSubsystem::GetActorsOfClass
    //      4C 8B F0        ; mov r14, rax
    //      39 78 08        ; cmp dword ptr [rax+8], edi
    for (const uint8_t* site : callers) {
        for (int off = 0x18; off <= 0x70; ++off) {
            const uint8_t* p = site + off;
            if (p + 14 > textSec.start + textSec.size) break;
            if (p[0] == 0x48 && p[1] == 0x8B && p[2] == 0xCE &&
                p[3] == 0xE8 &&
                p[8] == 0x4C && p[9] == 0x8B && p[10] == 0xF0 &&
                p[11] == 0x39 && p[12] == 0x78 && p[13] == 0x08) {
                g_state.pCallSite = const_cast<uint8_t*>(p + 3);
                g_state.fnGetActorsOfClass = DecodeRel32Call(p + 3);
                break;
            }
        }
        if (g_state.pCallSite) break;
    }

    if (!g_state.pCallSite || !g_state.fnGetActorsOfClass) {
        g_state.lastError = "Failed to match GetActorsOfClass call-site signature inside ChoosePlayerStart.";
        return false;
    }

    // Publish atomic function pointers BEFORE installing the 5-byte call patch
    g_fnGetActorsOfClass.store(
        reinterpret_cast<FnGetActorsOfClass>(const_cast<uint8_t*>(g_state.fnGetActorsOfClass)),
        std::memory_order_release);
    g_fnGetGFPlayerStartClass.store(
        reinterpret_cast<FnGetStaticClass>(const_cast<uint8_t*>(g_state.fnGFPlayerStartClass)),
        std::memory_order_release);
    g_fnGetPlayerStartClass.store(
        reinterpret_cast<FnGetStaticClass>(const_cast<uint8_t*>(g_state.fnPlayerStartClass)),
        std::memory_order_release);

    if (!InstallCallSiteHookLocked()) {
        return false;
    }

    const auto t1 = std::chrono::steady_clock::now();
    g_state.scanMs = std::chrono::duration<double, std::milli>(t1 - t0).count();
    g_state.ok = true;
    return true;
}

} // namespace

// ============================================================================
// Zero-Lua-ABI Exported C Entrypoints (Called via Lua `package.loadlib`)
// NEVER touch lua_State*; always return 0 (0 Lua return values).
// ============================================================================

extern "C" {

__declspec(dllexport) int lo_init(void* /*unused*/) {
    std::lock_guard<std::mutex> lock(g_mutex);
    if (ResolveAndHookLocked()) {
        g_hookEnabled.store(true, std::memory_order_release);
    }
    WriteStatusFileLocked();
    return 0;
}

__declspec(dllexport) int lo_enable(void* /*unused*/) {
    std::lock_guard<std::mutex> lock(g_mutex);
    if (!g_state.initialized) {
        ResolveAndHookLocked();
    }
    if (g_state.ok) {
        g_hookEnabled.store(true, std::memory_order_release);
    }
    WriteStatusFileLocked();
    return 0;
}

__declspec(dllexport) int lo_disable(void* /*unused*/) {
    std::lock_guard<std::mutex> lock(g_mutex);
    g_hookEnabled.store(false, std::memory_order_release);
    WriteStatusFileLocked();
    return 0;
}

__declspec(dllexport) int lo_status(void* /*unused*/) {
    std::lock_guard<std::mutex> lock(g_mutex);
    WriteStatusFileLocked();
    return 0;
}

__declspec(dllexport) int lo_shutdown(void* /*unused*/) {
    std::lock_guard<std::mutex> lock(g_mutex);
    UninstallCallSiteHookLocked();
    WriteStatusFileLocked();
    return 0;
}

} // extern "C"

BOOL WINAPI DllMain(HINSTANCE hinstDLL, DWORD fdwReason, LPVOID lpvReserved) {
    if (fdwReason == DLL_PROCESS_ATTACH) {
        g_hModule = hinstDLL;
        DisableThreadLibraryCalls(hinstDLL);
    } else if (fdwReason == DLL_PROCESS_DETACH) {
        g_hookEnabled.store(false, std::memory_order_release);
        if (lpvReserved == nullptr) {
            std::lock_guard<std::mutex> lock(g_mutex);
            UninstallCallSiteHookLocked();
        }
    }
    return TRUE;
}
