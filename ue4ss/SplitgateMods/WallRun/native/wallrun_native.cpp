// ============================================================================
// WallRun Native CVar Controller (wallrun_native.cpp)
// Target: Splitgate 2 / Splitgate: Arena Reloaded (PortalWars2-Win64-Shipping)
//
// Loaded directly inside PortalWars2-Win64-Shipping.exe via Lua's
// `package.loadlib(".../wallrun_native.dll", "<export>")` with ZERO
// UE4SS C++ SDK / Lua ABI coupling (never touches lua_State*).
//
// Replaces the legacy standalone `version.dll` proxy hack:
//   - No AllocConsole, no MessageBox popup, no 15-second Sleep
//   - Single-pass SIMD-accelerated PE scanner (~5 ms once on init)
//   - Dynamically resolves the FAutoConsoleVariableRef backing globals for:
//       * 1047.char.EnableWallRun   (bool)
//       * 1047.char.EnableWallJump  (bool)
//       * 1047.char.WallTestTime    (float)
//   - Instant, reversible live toggling & readback via `_runtime/status.json`
//
// Build (MSVC x64 Developer Command Prompt):
//   cl /nologo /O2 /MT /EHsc /std:c++17 /LD /DNDEBUG wallrun_native.cpp ^
//      /Fe:..\wallrun_native.dll
// ============================================================================

#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>
#include <intrin.h>

#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <mutex>
#include <sstream>
#include <string>

namespace fs = std::filesystem;

namespace {

HMODULE g_hModule = nullptr;
std::mutex g_mutex;
fs::path g_runtimeDir;

struct CVarAddresses {
    bool initialized = false;
    uint8_t* moduleBase = nullptr;
    uint8_t* pEnableWallRun = nullptr;
    uint8_t* pEnableWallJump = nullptr;
    float* pWallTestTime = nullptr;
    uint8_t* pJetpackWallJnz = nullptr; // 2-byte `75 21` (jnz +0x21) in Thruster recharge check
    uint8_t origJetpackJnz[2] = { 0x75, 0x21 };
    bool wrWritable = false;
    bool wjWritable = false;
    bool wtWritable = false;
    bool jpReadable = false;
    float originalWallTestTime = 0.1f;
    bool hasOriginalWallTestTime = false;
    double scanMs = 0.0;
    std::string lastError;
};

CVarAddresses g_state;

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

bool IsWritableAddress(const void* ptr, size_t size) {
    if (!ptr) return false;
    MEMORY_BASIC_INFORMATION mbi{};
    if (VirtualQuery(ptr, &mbi, sizeof(mbi)) == 0) return false;
    if (mbi.State != MEM_COMMIT) return false;
    const DWORD protect = mbi.Protect & 0xFF;
    const bool writable =
        protect == PAGE_READWRITE ||
        protect == PAGE_EXECUTE_READWRITE ||
        protect == PAGE_WRITECOPY ||
        protect == PAGE_EXECUTE_WRITECOPY;
    if (!writable) return false;
    const uintptr_t addr = (uintptr_t)ptr;
    const uintptr_t end = (uintptr_t)mbi.BaseAddress + mbi.RegionSize;
    return (addr + size) <= end;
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

struct SectionSpan {
    const uint8_t* start = nullptr;
    size_t size = 0;
};

bool FindPeSections(const uint8_t* base, SectionSpan& textSec, SectionSpan& rdataSec, SectionSpan& dataSec) {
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
        } else if (std::strcmp(name, ".data") == 0) {
            dataSec = { base + sec->VirtualAddress, spanSize };
        }
    }
    return textSec.start && rdataSec.start && dataSec.start;
}

const uint8_t* FindWideStringInSpan(const SectionSpan& span, const wchar_t* literal) {
    if (!span.start || !literal) return nullptr;
    const size_t charCount = std::wcslen(literal) + 1; // include null terminator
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
            return p;
        }
        cur = p + 1;
    }
    return nullptr;
}

// Given the RIP-relative LEA referencing a CVar name string inside an
// FAutoConsoleVariableRef static initializer, scan backwards up to 64 bytes
// for `4C 8D 05 <disp32>` (lea r8, [rip+disp32]) pointing into `.data`.
uint8_t* FindBackingGlobalBefore(const uint8_t* leaIp, const SectionSpan& textSec, const SectionSpan& dataSec) {
    const uintptr_t dataStart = (uintptr_t)dataSec.start;
    const uintptr_t dataEnd = dataStart + dataSec.size;

    const size_t maxBack = 64;
    const size_t avail = (size_t)(leaIp - textSec.start);
    const size_t limit = avail < maxBack ? avail : maxBack;

    // Search closest-first backwards (the CVar ref LEA is typically ~15 bytes before the name LEA)
    for (size_t back = 7; back <= limit; ++back) {
        const uint8_t* cand = leaIp - back;
        // 4C 8D 05 <disp32> (lea r8, [rip+disp32]) or 48 8D 05 / 4C 8D 0D fallback if register allocation shifts
        if (cand[0] == 0x4C && cand[1] == 0x8D && cand[2] == 0x05) {
            int32_t disp = 0;
            std::memcpy(&disp, cand + 3, sizeof(disp));
            const uintptr_t target = (uintptr_t)(cand + 7) + (intptr_t)disp;
            if (target >= dataStart && target < dataEnd) {
                return reinterpret_cast<uint8_t*>(target);
            }
        }
    }
    // Secondary fallback: any REX.W LEA r64, [rip+disp32] pointing into .data
    for (size_t back = 7; back <= limit; ++back) {
        const uint8_t* cand = leaIp - back;
        if ((cand[0] == 0x4C || cand[0] == 0x48) && cand[1] == 0x8D && (cand[2] & 0xC7) == 0x05) {
            int32_t disp = 0;
            std::memcpy(&disp, cand + 3, sizeof(disp));
            const uintptr_t target = (uintptr_t)(cand + 7) + (intptr_t)disp;
            if (target >= dataStart && target < dataEnd) {
                return reinterpret_cast<uint8_t*>(target);
            }
        }
    }
    return nullptr;
}

void WriteStatusFileLocked() {
    const fs::path statusPath = GetRuntimeDirLocked() / L"status.json";
    const uintptr_t base = (uintptr_t)g_state.moduleBase;

    auto fmtRva = [base](const void* p) -> std::string {
        if (!p || !base) return "0x0";
        char buf[32];
        std::snprintf(buf, sizeof(buf), "0x%llx", (unsigned long long)((uintptr_t)p - base));
        return buf;
    };

    int wrVal = -1;
    if (g_state.pEnableWallRun && g_state.wrWritable) {
        wrVal = (*g_state.pEnableWallRun != 0) ? 1 : 0;
    }
    int wjVal = -1;
    if (g_state.pEnableWallJump && g_state.wjWritable) {
        wjVal = (*g_state.pEnableWallJump != 0) ? 1 : 0;
    }
    float wtVal = -1.0f;
    if (g_state.pWallTestTime && g_state.wtWritable) {
        wtVal = *g_state.pWallTestTime;
    }
    int jpBlocked = -1;
    if (g_state.pJetpackWallJnz && g_state.jpReadable) {
        jpBlocked = (g_state.pJetpackWallJnz[0] == 0x90 && g_state.pJetpackWallJnz[1] == 0x90) ? 1 : 0;
    }

    std::ostringstream os;
    os << "{\n"
       << "  \"initialized\": " << (g_state.initialized ? "true" : "false") << ",\n"
       << "  \"ok\": " << ((g_state.pEnableWallRun && g_state.pEnableWallJump) ? "true" : "false") << ",\n"
       << "  \"wallrun_found\": " << (g_state.pEnableWallRun ? "true" : "false") << ",\n"
       << "  \"walljump_found\": " << (g_state.pEnableWallJump ? "true" : "false") << ",\n"
       << "  \"walltesttime_found\": " << (g_state.pWallTestTime ? "true" : "false") << ",\n"
       << "  \"jetpack_patch_found\": " << (g_state.pJetpackWallJnz ? "true" : "false") << ",\n"
       << "  \"wallrun_rva\": \"" << fmtRva(g_state.pEnableWallRun) << "\",\n"
       << "  \"walljump_rva\": \"" << fmtRva(g_state.pEnableWallJump) << "\",\n"
       << "  \"walltesttime_rva\": \"" << fmtRva(g_state.pWallTestTime) << "\",\n"
       << "  \"jetpack_patch_rva\": \"" << fmtRva(g_state.pJetpackWallJnz) << "\",\n"
       << "  \"wallrun_enabled\": " << (wrVal == 1 ? "true" : "false") << ",\n"
       << "  \"walljump_enabled\": " << (wjVal == 1 ? "true" : "false") << ",\n"
       << "  \"jetpack_wall_recharge_blocked\": " << (jpBlocked == 1 ? "true" : "false") << ",\n"
       << "  \"wallrun_raw\": " << wrVal << ",\n"
       << "  \"walljump_raw\": " << wjVal << ",\n"
       << "  \"wall_test_time\": " << wtVal << ",\n"
       << "  \"original_wall_test_time\": " << g_state.originalWallTestTime << ",\n"
       << "  \"scan_ms\": " << g_state.scanMs << ",\n"
       << "  \"error\": \"" << JsonEscape(g_state.lastError) << "\"\n"
       << "}\n";

    const std::string text = os.str();
    fs::path tmpPath = statusPath;
    tmpPath += L".tmp";
    {
        std::ofstream f(tmpPath, std::ios::binary | std::ios::trunc);
        if (!f.is_open()) return;
        f.write(text.data(), (std::streamsize)text.size());
        if (!f.good()) return;
    }
    if (!MoveFileExW(tmpPath.c_str(), statusPath.c_str(), MOVEFILE_REPLACE_EXISTING)) {
        std::ofstream f(statusPath, std::ios::binary | std::ios::trunc);
        if (f.is_open()) {
            f.write(text.data(), (std::streamsize)text.size());
        }
        std::error_code ec;
        fs::remove(tmpPath, ec);
    }
}

bool EnsureInitializedLocked(uint8_t* overrideBase = nullptr) {
    if (g_state.initialized && !overrideBase) {
        return g_state.pEnableWallRun != nullptr || g_state.pEnableWallJump != nullptr;
    }

    const auto t0 = std::chrono::steady_clock::now();
    g_state.initialized = true;
    g_state.lastError.clear();

    uint8_t* base = overrideBase ? overrideBase : reinterpret_cast<uint8_t*>(GetModuleHandleW(nullptr));
    g_state.moduleBase = base;

    SectionSpan textSec{}, rdataSec{}, dataSec{};
    if (!FindPeSections(base, textSec, rdataSec, dataSec)) {
        g_state.lastError = "Failed to locate .text/.rdata/.data PE sections in host module.";
        return false;
    }

    const uint8_t* strWallRun = FindWideStringInSpan(rdataSec, L"1047.char.EnableWallRun");
    const uint8_t* strWallJump = FindWideStringInSpan(rdataSec, L"1047.char.EnableWallJump");
    const uint8_t* strWallTestTime = FindWideStringInSpan(rdataSec, L"1047.char.WallTestTime");

    if (!strWallRun && !strWallJump) {
        g_state.lastError = "Could not find 1047.char.EnableWallRun/EnableWallJump strings in .rdata.";
        return false;
    }

    // Single SIMD-accelerated pass over .text searching for 0x8D (LEA opcode)
    const uint8_t* cur = textSec.start + 1;
    const uint8_t* end = textSec.start + textSec.size - 6;

    while (cur < end) {
        if ((!strWallRun || g_state.pEnableWallRun) &&
            (!strWallJump || g_state.pEnableWallJump) &&
            (!strWallTestTime || g_state.pWallTestTime)) {
            break; // All found!
        }

        const void* hit = std::memchr(cur, 0x8D, (size_t)(end - cur));
        if (!hit) break;
        const auto* p8d = static_cast<const uint8_t*>(hit);
        const uint8_t rex = p8d[-1];
        const uint8_t modrm = p8d[1];

        if ((rex == 0x48 || rex == 0x4C) && (modrm & 0xC7) == 0x05) {
            int32_t disp = 0;
            std::memcpy(&disp, p8d + 2, sizeof(disp));
            const uint8_t* leaIp = p8d - 1;
            const uint8_t* target = leaIp + 7 + (intptr_t)disp;

            if (strWallRun && !g_state.pEnableWallRun && target == strWallRun) {
                g_state.pEnableWallRun = FindBackingGlobalBefore(leaIp, textSec, dataSec);
                g_state.wrWritable = g_state.pEnableWallRun && IsWritableAddress(g_state.pEnableWallRun, 1);
            } else if (strWallJump && !g_state.pEnableWallJump && target == strWallJump) {
                g_state.pEnableWallJump = FindBackingGlobalBefore(leaIp, textSec, dataSec);
                g_state.wjWritable = g_state.pEnableWallJump && IsWritableAddress(g_state.pEnableWallJump, 1);
            } else if (strWallTestTime && !g_state.pWallTestTime && target == strWallTestTime) {
                uint8_t* wtPtr = FindBackingGlobalBefore(leaIp, textSec, dataSec);
                if (wtPtr && IsReadableAddress(wtPtr, sizeof(float))) {
                    g_state.pWallTestTime = reinterpret_cast<float*>(wtPtr);
                    g_state.wtWritable = IsWritableAddress(wtPtr, sizeof(float));
                    if (!g_state.hasOriginalWallTestTime) {
                        g_state.originalWallTestTime = *g_state.pWallTestTime;
                        g_state.hasOriginalWallTestTime = true;
                    }
                }
            }
        }
        cur = p8d + 1;
    }

    // Also locate the unique 26-byte prefix before `75 21` (jnz +0x21) in Thruster recharge check:
    //   mov rax, [rbx+0x1028]; test rax, rax; jz +0x10;
    //   test byte [rax+0xBB0], 1 (bIsWallRunning); lea rdi, [rbx+0x1C00]; jnz +0x21
    static constexpr uint8_t kJetpackWallPrefix[26] = {
        0x48, 0x8B, 0x83, 0x28, 0x10, 0x00, 0x00,
        0x48, 0x85, 0xC0, 0x74, 0x10,
        0xF6, 0x80, 0xB0, 0x0B, 0x00, 0x00, 0x01,
        0x48, 0x8D, 0xBB, 0x00, 0x1C, 0x00, 0x00
    };
    if (!g_state.pJetpackWallJnz && textSec.size > 32) {
        const uint8_t* jcur = textSec.start;
        const uint8_t* jend = textSec.start + textSec.size - 28;
        while (jcur <= jend) {
            const void* jhit = std::memchr(jcur, 0xF6, (size_t)(jend - jcur + 1));
            if (!jhit) break;
            const auto* pf6 = static_cast<const uint8_t*>(jhit);
            if (pf6 >= textSec.start + 12 && (pf6 + 16) <= (textSec.start + textSec.size)) {
                const uint8_t* cand = pf6 - 12;
                if (std::memcmp(cand, kJetpackWallPrefix, sizeof(kJetpackWallPrefix)) == 0) {
                    const uint8_t* jnzPtr = cand + 26;
                    if ((jnzPtr[0] == 0x75 && jnzPtr[1] == 0x21) ||
                        (jnzPtr[0] == 0x90 && jnzPtr[1] == 0x90)) {
                        g_state.pJetpackWallJnz = const_cast<uint8_t*>(jnzPtr);
                        g_state.jpReadable = IsReadableAddress(g_state.pJetpackWallJnz, 2);
                        g_state.origJetpackJnz[0] = 0x75;
                        g_state.origJetpackJnz[1] = 0x21;
                        break;
                    }
                }
            }
            jcur = pf6 + 1;
        }
    }

    const auto t1 = std::chrono::steady_clock::now();
    g_state.scanMs = std::chrono::duration<double, std::milli>(t1 - t0).count();

    if (!g_state.pEnableWallRun || !g_state.pEnableWallJump) {
        std::ostringstream err;
        err << "Partial resolution: EnableWallRun=" << (g_state.pEnableWallRun ? "OK" : "MISSING")
            << ", EnableWallJump=" << (g_state.pEnableWallJump ? "OK" : "MISSING");
        g_state.lastError = err.str();
    }

    return g_state.pEnableWallRun != nullptr || g_state.pEnableWallJump != nullptr;
}

bool WriteBoolSafe(uint8_t* ptr, bool cachedWritable, bool value, const char* label) {
    if (!ptr) {
        g_state.lastError = std::string(label) + " pointer not resolved.";
        return false;
    }
    if (!cachedWritable) {
        g_state.lastError = std::string(label) + " address is not writable.";
        return false;
    }
    *ptr = value ? 1 : 0;
    return true;
}

bool WriteFloatSafe(float* ptr, bool cachedWritable, float value, const char* label) {
    if (!ptr) {
        g_state.lastError = std::string(label) + " pointer not resolved.";
        return false;
    }
    if (!cachedWritable) {
        g_state.lastError = std::string(label) + " address is not writable.";
        return false;
    }
    *ptr = value;
    return true;
}

bool PatchJetpackWallRechargeLocked(bool blockRecharge) {
    if (!g_state.pJetpackWallJnz || !g_state.jpReadable) {
        g_state.lastError = "JetpackWallRecharge patch site not resolved.";
        return false;
    }
    const uint16_t want = blockRecharge
        ? static_cast<uint16_t>(0x9090u)
        : static_cast<uint16_t>(
              static_cast<uint16_t>(g_state.origJetpackJnz[0]) |
              (static_cast<uint16_t>(g_state.origJetpackJnz[1]) << 8));

    uint16_t cur = 0;
    std::memcpy(&cur, g_state.pJetpackWallJnz, sizeof(cur));
    if (cur == want) {
        return true; // Already in desired state
    }

    DWORD oldProt = 0;
    if (!VirtualProtect(g_state.pJetpackWallJnz, 2, PAGE_EXECUTE_READWRITE, &oldProt)) {
        g_state.lastError = "VirtualProtect failed for JetpackWallRecharge patch.";
        return false;
    }
    // Atomic 2-byte write eliminates any torn-instruction live-toggle race (`90 21` / `75 90`).
    _InterlockedExchange16(
        reinterpret_cast<volatile short*>(g_state.pJetpackWallJnz),
        static_cast<short>(want));
    DWORD dummy = 0;
    VirtualProtect(g_state.pJetpackWallJnz, 2, oldProt, &dummy);
    FlushInstructionCache(GetCurrentProcess(), g_state.pJetpackWallJnz, 2);
    return true;
}

std::string Trim(const std::string& s) {
    size_t a = 0;
    while (a < s.size() && (unsigned char)s[a] <= ' ') ++a;
    size_t b = s.size();
    while (b > a && (unsigned char)s[b - 1] <= ' ') --b;
    return s.substr(a, b - a);
}

void ApplyCmdFileLocked() {
    const fs::path cmdPath = GetRuntimeDirLocked() / L"cmd.txt";
    std::ifstream f(cmdPath, std::ios::binary);
    if (!f.is_open()) return;

    std::string line;
    while (std::getline(f, line)) {
        line = Trim(line);
        if (line.empty() || line[0] == '#' || line[0] == ';') continue;
        const size_t eq = line.find('=');
        if (eq == std::string::npos) continue;
        const std::string key = Trim(line.substr(0, eq));
        const std::string val = Trim(line.substr(eq + 1));

        if (key == "wallrun") {
            const bool en = (val == "1" || val == "true" || val == "on");
            WriteBoolSafe(g_state.pEnableWallRun, g_state.wrWritable, en, "EnableWallRun");
        } else if (key == "walljump") {
            const bool en = (val == "1" || val == "true" || val == "on");
            WriteBoolSafe(g_state.pEnableWallJump, g_state.wjWritable, en, "EnableWallJump");
        } else if (key == "block_jetpack_recharge_on_wall") {
            const bool blk = (val == "1" || val == "true" || val == "on");
            PatchJetpackWallRechargeLocked(blk);
        } else if (key == "wall_test_time") {
            if (val == "default" || val == "reset") {
                if (g_state.hasOriginalWallTestTime && g_state.pWallTestTime) {
                    WriteFloatSafe(g_state.pWallTestTime, g_state.wtWritable, g_state.originalWallTestTime, "WallTestTime");
                }
            } else {
                char* endp = nullptr;
                const float fv = std::strtof(val.c_str(), &endp);
                if (endp != val.c_str() && std::isfinite(fv) && fv >= 0.01f && fv <= 2.0f) {
                    WriteFloatSafe(g_state.pWallTestTime, g_state.wtWritable, fv, "WallTestTime");
                }
            }
        }
    }
}

} // namespace

// ----------------------------------------------------------------------------
// Exported Lua-compatible C Entry Points (NEVER touch lua_State*!)
// ----------------------------------------------------------------------------

extern "C" __declspec(dllexport) int wr_init(void* /*lua_State*/) {
    std::lock_guard<std::mutex> lock(g_mutex);
    EnsureInitializedLocked();
    WriteStatusFileLocked();
    return 0;
}

extern "C" __declspec(dllexport) int wr_enable_wallrun(void* /*lua_State*/) {
    std::lock_guard<std::mutex> lock(g_mutex);
    if (EnsureInitializedLocked()) {
        WriteBoolSafe(g_state.pEnableWallRun, g_state.wrWritable, true, "EnableWallRun");
    }
    return 0;
}

extern "C" __declspec(dllexport) int wr_disable_wallrun(void* /*lua_State*/) {
    std::lock_guard<std::mutex> lock(g_mutex);
    if (EnsureInitializedLocked()) {
        WriteBoolSafe(g_state.pEnableWallRun, g_state.wrWritable, false, "EnableWallRun");
    }
    return 0;
}

extern "C" __declspec(dllexport) int wr_enable_walljump(void* /*lua_State*/) {
    std::lock_guard<std::mutex> lock(g_mutex);
    if (EnsureInitializedLocked()) {
        WriteBoolSafe(g_state.pEnableWallJump, g_state.wjWritable, true, "EnableWallJump");
    }
    return 0;
}

extern "C" __declspec(dllexport) int wr_disable_walljump(void* /*lua_State*/) {
    std::lock_guard<std::mutex> lock(g_mutex);
    if (EnsureInitializedLocked()) {
        WriteBoolSafe(g_state.pEnableWallJump, g_state.wjWritable, false, "EnableWallJump");
    }
    return 0;
}

extern "C" __declspec(dllexport) int wr_block_wall_jetpack_recharge(void* /*lua_State*/) {
    std::lock_guard<std::mutex> lock(g_mutex);
    if (EnsureInitializedLocked()) {
        PatchJetpackWallRechargeLocked(true);
    }
    return 0;
}

extern "C" __declspec(dllexport) int wr_allow_wall_jetpack_recharge(void* /*lua_State*/) {
    std::lock_guard<std::mutex> lock(g_mutex);
    if (EnsureInitializedLocked()) {
        PatchJetpackWallRechargeLocked(false);
    }
    return 0;
}

extern "C" __declspec(dllexport) int wr_apply_cmd(void* /*lua_State*/) {
    std::lock_guard<std::mutex> lock(g_mutex);
    if (EnsureInitializedLocked()) {
        ApplyCmdFileLocked();
    }
    return 0;
}

extern "C" __declspec(dllexport) int wr_status(void* /*lua_State*/) {
    std::lock_guard<std::mutex> lock(g_mutex);
    EnsureInitializedLocked();
    WriteStatusFileLocked();
    return 0;
}

// Non-Lua diagnostic entry point for offline PE-image unit testing
extern "C" __declspec(dllexport) int wr_test_on_mapped_image(
    uint8_t* mappedImage,
    uint64_t* outWallRunRva,
    uint64_t* outWallJumpRva,
    uint64_t* outWallTestTimeRva,
    double* outScanMs)
{
    std::lock_guard<std::mutex> lock(g_mutex);
    g_state = CVarAddresses{};
    const bool ok = EnsureInitializedLocked(mappedImage);
    const uintptr_t base = (uintptr_t)mappedImage;
    if (outWallRunRva)      *outWallRunRva      = g_state.pEnableWallRun  ? (uint64_t)((uintptr_t)g_state.pEnableWallRun  - base) : 0;
    if (outWallJumpRva)     *outWallJumpRva     = g_state.pEnableWallJump ? (uint64_t)((uintptr_t)g_state.pEnableWallJump - base) : 0;
    if (outWallTestTimeRva) *outWallTestTimeRva = g_state.pWallTestTime   ? (uint64_t)((uintptr_t)g_state.pWallTestTime   - base) : 0;
    if (outScanMs)          *outScanMs          = g_state.scanMs;
    return ok ? 1 : 0;
}

BOOL APIENTRY DllMain(HMODULE hModule, DWORD ul_reason_for_call, LPVOID /*lpReserved*/) {
    if (ul_reason_for_call == DLL_PROCESS_ATTACH) {
        g_hModule = hModule;
        DisableThreadLibraryCalls(hModule);
    }
    return TRUE;
}
