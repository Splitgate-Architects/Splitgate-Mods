// ============================================================================
// BetterBots 2.0 Native Multithreaded Host AI Director (betterbots_director.cpp)
// Target: Splitgate 2 / Splitgate: Arena Reloaded (PortalWars2-Win64-Shipping)
//
// Architecture (100% Host-Only, Zero-Lua-ABI-Coupling, Zero-FPS-Drop):
//   - Loaded via Lua `package.loadlib(".../betterbots_director.dll", "bb_start")`
//     NEVER dereferences lua_State* — safe across Lua 5.1-5.4 & UE4SS v4!
//   - All worker threads run at THREAD_PRIORITY_BELOW_NORMAL with Win32 Event
//     wakeup (0.0 ms GameThread blocking, 0% CPU when idle or on non-hosts).
//   - Double-buffered orders (`orders_0.txt` / `orders_1.txt`) via atomic slot
//     index (zero per-tick .tmp/MoveFileExW NTFS stalls) & on-demand stats.json
//     (zero combat disk I/O spam).
//   - Precomputed Map-Portal-Graph (`maps/<MapName>.json`) blended with
//     Human Playbook Imitation Data (`maps/<MapName>_playbook.json`).
//   - BetterBots 2.0 Arena Combat Intelligence:
//       * Active Portal Counterplay (STATE_PORTAL_CLOSE, enemy portal threats,
//         friendly linked portal awareness)
//       * Shield/Armor-Break & Rapid-EHP-Loss Escape Portals
//       * Weapon-Aware Spacing & Movement (CQC / MID / PRECISION / POWER_SPLASH)
//       * Team Coordination (Anti-Conga-Line Flanking + 4.5s Trade-Fragging)
//       * 5.0s Short-Term Target Memory (no instant corner amnesia)
//       * Fun-First Skill Presets (human reaction, aim inertia & sway, burst control)
//
// Build (MSVC x64 Developer Command Prompt):
//   cl /nologo /O2 /MT /EHsc /std:c++17 /LD /DNDEBUG betterbots_director.cpp ^
//      /Fe:..\betterbots_director.dll
// ============================================================================

#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>
#include <process.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <ctime>
#include <filesystem>
#include <fstream>
#include <iomanip>
#include <limits>
#include <memory>
#include <mutex>
#include <sstream>
#include <string>
#include <thread>
#include <unordered_map>
#include <vector>

namespace fs = std::filesystem;

static constexpr float kPi = 3.14159265358979323846f;
static constexpr float kRadToDeg = 180.0f / kPi;
static constexpr float kDegToRad = kPi / 180.0f;

// ----------------------------------------------------------------------------
// Global Process State & Zero-Lua-ABI Synchronization
// ----------------------------------------------------------------------------

static HMODULE g_hModule = nullptr;
static std::mutex g_lifecycleMutex;
static HANDLE g_coordThreadHandle = nullptr;
static std::atomic<bool> g_started{ false };
static std::atomic<bool> g_stopRequested{ false };
static std::atomic<bool> g_snapDirty{ false };
static std::atomic<bool> g_mapDirty{ false };
static std::atomic<bool> g_cfgDirty{ false };
static std::atomic<bool> g_playbookDirty{ false };
static std::atomic<bool> g_statsReqDirty{ false };
static std::atomic<bool> g_ordersDirty{ false };
static std::atomic<int>  g_ordersSlot{ 0 };
static std::atomic<bool> g_statsDirty{ false };
static std::atomic<bool> g_mapReadyDirty{ false };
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
// Math & String Helpers
// ----------------------------------------------------------------------------

struct Vec3 {
    float x = 0.0f;
    float y = 0.0f;
    float z = 0.0f;

    Vec3 operator+(const Vec3& o) const { return { x + o.x, y + o.y, z + o.z }; }
    Vec3 operator-(const Vec3& o) const { return { x - o.x, y - o.y, z - o.z }; }
    Vec3 operator*(float s) const { return { x * s, y * s, z * s }; }
};

static inline float Dot3(const Vec3& a, const Vec3& b) {
    return a.x * b.x + a.y * b.y + a.z * b.z;
}

static inline float DistSq3(const Vec3& a, const Vec3& b) {
    float dx = a.x - b.x;
    float dy = a.y - b.y;
    float dz = a.z - b.z;
    return dx * dx + dy * dy + dz * dz;
}

static inline float Dist3(const Vec3& a, const Vec3& b) {
    return std::sqrt(DistSq3(a, b));
}

static inline float Dist2D(const Vec3& a, const Vec3& b) {
    float dx = a.x - b.x;
    float dy = a.y - b.y;
    return std::sqrt(dx * dx + dy * dy);
}

static inline float Len3(const Vec3& v) {
    return std::sqrt(v.x * v.x + v.y * v.y + v.z * v.z);
}

static inline Vec3 Normalize3(const Vec3& v) {
    float l = Len3(v);
    if (l < 1e-5f) return { 1.0f, 0.0f, 0.0f };
    float inv = 1.0f / l;
    return { v.x * inv, v.y * inv, v.z * inv };
}

static inline float NormalizeAngleDeg(float deg) {
    while (deg > 180.0f) deg -= 360.0f;
    while (deg < -180.0f) deg += 360.0f;
    return deg;
}

static inline float LerpAngleDeg(float cur, float target, float alpha) {
    float delta = NormalizeAngleDeg(target - cur);
    return NormalizeAngleDeg(cur + delta * std::clamp(alpha, 0.0f, 1.0f));
}

static inline void DirToYawPitch(const Vec3& dir, float& outYaw, float& outPitch) {
    float xy = std::sqrt(dir.x * dir.x + dir.y * dir.y);
    outYaw = std::atan2(dir.y, dir.x) * kRadToDeg;
    outPitch = std::atan2(dir.z, std::max(1e-4f, xy)) * kRadToDeg;
    outPitch = std::clamp(outPitch, -80.0f, 80.0f);
}

static inline uint32_t HashString32(const std::string& s) {
    uint32_t h = 2166136261u;
    for (unsigned char c : s) {
        h ^= (uint32_t)c;
        h *= 16777619u;
    }
    return h;
}

static inline uint64_t HashString64(const std::string& s, uint64_t seed = 0xCBF29CE484222325ULL) {
    uint64_t h = seed;
    for (unsigned char c : s) {
        h ^= (uint64_t)c;
        h *= 0x100000001B3ULL;
    }
    return h;
}

static inline uint64_t FinalizeHash64(uint64_t h) {
    h = (h ^ (h >> 30)) * 0xBF58476D1CE4E5B9ULL;
    h = (h ^ (h >> 27)) * 0x94D049BB133111EBULL;
    return h ^ (h >> 31);
}

static inline uint64_t MakeWallPairKey(int entryId, int exitId) {
    return (((uint64_t)(uint32_t)entryId) << 32) | (uint64_t)(uint32_t)exitId;
}

static std::string Trim(const std::string& s) {
    size_t a = 0;
    while (a < s.size() && (unsigned char)s[a] <= ' ') ++a;
    size_t b = s.size();
    while (b > a && (unsigned char)s[b - 1] <= ' ') --b;
    return s.substr(a, b - a);
}

static void SplitPipeInto(const std::string& line, std::vector<std::string>& out) {
    out.clear();
    size_t start = 0;
    while (true) {
        size_t pos = line.find('|', start);
        if (pos == std::string::npos) {
            out.emplace_back(line.data() + start, line.size() - start);
            break;
        }
        out.emplace_back(line.data() + start, pos - start);
        start = pos + 1;
    }
}

static std::vector<std::string> SplitPipe(const std::string& line) {
    std::vector<std::string> out;
    out.reserve(24);
    SplitPipeInto(line, out);
    return out;
}

static float ParseFloat(const std::string& s, float fallback = 0.0f) {
    if (s.empty()) return fallback;
    char* endp = nullptr;
    double v = std::strtod(s.c_str(), &endp);
    if (endp == s.c_str() || !std::isfinite(v)) return fallback;
    return (float)v;
}

static int ParseInt(const std::string& s, int fallback = 0) {
    if (s.empty()) return fallback;
    char* endp = nullptr;
    long v = std::strtol(s.c_str(), &endp, 10);
    if (endp == s.c_str()) return fallback;
    return (int)v;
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

// Atomic temp-rename write for rare persistent files (maps, stats, map_ready)
static bool WriteAllUtf8(const fs::path& path, const std::string& content) {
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
        fs::remove(tmp, ec);
        return f.good();
    }
    return true;
}

// Fast direct write for inactive double-buffered orders slot (no NTFS rename churn)
static bool WriteDirectUtf8(const fs::path& path, const std::string& content) {
    std::ofstream f(path, std::ios::binary | std::ios::trunc);
    if (!f.is_open()) return false;
    f.write(content.data(), (std::streamsize)content.size());
    return f.good();
}

static bool ReadAllUtf8(const fs::path& path, std::string& out) {
    std::ifstream f(path, std::ios::binary | std::ios::ate);
    if (!f.is_open()) return false;
    std::streamsize sz = f.tellg();
    if (sz <= 0) {
        out.clear();
        return true;
    }
    out.resize((size_t)sz);
    f.seekg(0, std::ios::beg);
    return (bool)f.read(out.data(), sz);
}

// ----------------------------------------------------------------------------
// Minimal Self-Contained JSON Parser (<2 ms cached Map-Portal-Graph/Playbook)
// ----------------------------------------------------------------------------

struct JsonVal {
    enum Type { Null, Bool, Number, String, Array, Object } type = Null;
    bool b = false;
    double num = 0.0;
    std::string str;
    std::vector<JsonVal> arr;
    std::unordered_map<std::string, JsonVal> obj;

    const JsonVal* Get(const std::string& k) const {
        if (type != Object) return nullptr;
        auto it = obj.find(k);
        return (it != obj.end()) ? &it->second : nullptr;
    }
    float AsFloat(float fb = 0.0f) const { return (type == Number) ? (float)num : fb; }
    int AsInt(int fb = 0) const { return (type == Number) ? (int)std::llround(num) : fb; }
    bool AsBool(bool fb = false) const { return (type == Bool) ? b : fb; }
    std::string AsString(const std::string& fb = "") const { return (type == String) ? str : fb; }
};

class MiniJsonParser {
public:
    explicit MiniJsonParser(const std::string& s) : m_s(s), m_i(0) {}

    bool Parse(JsonVal& out) {
        SkipWS();
        if (!ParseValue(out)) return false;
        SkipWS();
        return true;
    }

private:
    const std::string& m_s;
    size_t m_i;

    void SkipWS() {
        while (m_i < m_s.size() && (unsigned char)m_s[m_i] <= ' ') ++m_i;
    }

    bool ParseValue(JsonVal& out) {
        SkipWS();
        if (m_i >= m_s.size()) return false;
        char c = m_s[m_i];
        if (c == '{') return ParseObject(out);
        if (c == '[') return ParseArray(out);
        if (c == '"') { out.type = JsonVal::String; return ParseString(out.str); }
        if (c == 't' && m_s.compare(m_i, 4, "true") == 0) { out.type = JsonVal::Bool; out.b = true; m_i += 4; return true; }
        if (c == 'f' && m_s.compare(m_i, 5, "false") == 0) { out.type = JsonVal::Bool; out.b = false; m_i += 5; return true; }
        if (c == 'n' && m_s.compare(m_i, 4, "null") == 0) { out.type = JsonVal::Null; m_i += 4; return true; }
        if (c == '-' || (c >= '0' && c <= '9')) return ParseNumber(out);
        return false;
    }

    bool ParseString(std::string& out) {
        if (m_i >= m_s.size() || m_s[m_i] != '"') return false;
        ++m_i;
        out.clear();
        while (m_i < m_s.size()) {
            char c = m_s[m_i++];
            if (c == '"') return true;
            if (c == '\\') {
                if (m_i >= m_s.size()) return false;
                char e = m_s[m_i++];
                switch (e) {
                    case '"': out.push_back('"'); break;
                    case '\\': out.push_back('\\'); break;
                    case '/': out.push_back('/'); break;
                    case 'b': out.push_back('\b'); break;
                    case 'f': out.push_back('\f'); break;
                    case 'n': out.push_back('\n'); break;
                    case 'r': out.push_back('\r'); break;
                    case 't': out.push_back('\t'); break;
                    case 'u':
                        if (m_i + 4 <= m_s.size()) {
                            unsigned cp = (unsigned)std::strtoul(m_s.substr(m_i, 4).c_str(), nullptr, 16);
                            m_i += 4;
                            out.push_back(cp < 0x80 ? (char)cp : '?');
                        }
                        break;
                    default: out.push_back(e); break;
                }
            } else {
                out.push_back(c);
            }
        }
        return false;
    }

    bool ParseNumber(JsonVal& out) {
        size_t start = m_i;
        bool neg = false;
        if (m_s[m_i] == '-') { neg = true; ++m_i; }
        double val = 0.0;
        while (m_i < m_s.size() && m_s[m_i] >= '0' && m_s[m_i] <= '9') {
            val = val * 10.0 + (double)(m_s[m_i] - '0');
            ++m_i;
        }
        if (m_i < m_s.size() && m_s[m_i] == '.') {
            ++m_i;
            double frac = 0.1;
            while (m_i < m_s.size() && m_s[m_i] >= '0' && m_s[m_i] <= '9') {
                val += (double)(m_s[m_i] - '0') * frac;
                frac *= 0.1;
                ++m_i;
            }
        }
        if (m_i < m_s.size() && (m_s[m_i] == 'e' || m_s[m_i] == 'E')) {
            char* endp = nullptr;
            double v = std::strtod(m_s.c_str() + start, &endp);
            if (endp == m_s.c_str() + start) return false;
            m_i = (size_t)(endp - m_s.c_str());
            out.type = JsonVal::Number;
            out.num = v;
            return true;
        }
        if (m_i == start || (neg && m_i == start + 1)) return false;
        out.type = JsonVal::Number;
        out.num = neg ? -val : val;
        return true;
    }

    bool ParseArray(JsonVal& out) {
        ++m_i;
        out.type = JsonVal::Array;
        out.arr.clear();
        SkipWS();
        if (m_i < m_s.size() && m_s[m_i] == ']') { ++m_i; return true; }
        while (m_i < m_s.size()) {
            JsonVal elem;
            if (!ParseValue(elem)) return false;
            out.arr.push_back(std::move(elem));
            SkipWS();
            if (m_i < m_s.size() && m_s[m_i] == ',') { ++m_i; continue; }
            if (m_i < m_s.size() && m_s[m_i] == ']') { ++m_i; return true; }
            return false;
        }
        return false;
    }

    bool ParseObject(JsonVal& out) {
        ++m_i;
        out.type = JsonVal::Object;
        out.obj.clear();
        SkipWS();
        if (m_i < m_s.size() && m_s[m_i] == '}') { ++m_i; return true; }
        while (m_i < m_s.size()) {
            SkipWS();
            std::string key;
            if (!ParseString(key)) return false;
            SkipWS();
            if (m_i >= m_s.size() || m_s[m_i] != ':') return false;
            ++m_i;
            JsonVal val;
            if (!ParseValue(val)) return false;
            out.obj.emplace(std::move(key), std::move(val));
            SkipWS();
            if (m_i < m_s.size() && m_s[m_i] == ',') { ++m_i; continue; }
            if (m_i < m_s.size() && m_s[m_i] == '}') { ++m_i; return true; }
            return false;
        }
        return false;
    }
};

// ----------------------------------------------------------------------------
// Domain Data Structures: Map-Portal-Graph, Human Playbook, FSM & Orders
// ----------------------------------------------------------------------------

struct PortalWallNode {
    int id = 0;
    std::string objPath;
    Vec3 pos{};
    Vec3 normal{ 1.0f, 0.0f, 0.0f };
    Vec3 extents{ 100.0f, 100.0f, 120.0f };
    float heightAboveFloor = 0.0f;
    bool doubleSided = false;
    bool launchWall = false;
    bool validForAI = true;
    bool isHighground = false;
    float peekScore = 0.0f;
    float objScore = 0.0f;
    float escapeScore = 0.0f;
    std::vector<int> flankTargets;
    std::vector<int> shortcuts;
};

struct AnchorPoint {
    Vec3 pos{};
    int team = -1;
    std::string label;
};

struct MapPortalGraph {
    std::string mapName;
    std::string rawMapPath;
    Vec3 mapCentroid{};
    float medianZ = 0.0f;
    float mapRadius = 2500.0f;
    bool loadedFromCache = false;
    double loadOrBuildMs = 0.0;

    std::vector<PortalWallNode> walls;
    std::vector<AnchorPoint> spawns;
    std::vector<AnchorPoint> objectives;

    std::vector<int> peekWallIds;
    std::vector<int> objectiveWallIds;
    std::vector<int> escapeWallIds;
};

struct PlaybookHotspot {
    Vec3 pos{};
    Vec3 aimDir{};
    int kills = 0;
    float score = 0.0f;
};

struct HumanPlaybookData {
    std::string mapName;
    std::unordered_map<uint64_t, float> pairScores;
    std::unordered_map<int, std::vector<std::pair<int, float>>> byEntry;
    std::vector<PlaybookHotspot> hotspots;
    int pairCount = 0;
    bool loaded = false;

    void Clear() {
        mapName.clear();
        pairScores.clear();
        byEntry.clear();
        hotspots.clear();
        pairCount = 0;
        loaded = false;
    }

    float GetPairBonus(int entryId, int exitId, float blendWeight) const {
        if (!loaded || blendWeight <= 0.001f) return 0.0f;
        auto it = pairScores.find(MakeWallPairKey(entryId, exitId));
        if (it == pairScores.end()) return 0.0f;
        return std::min(4.5f, it->second * 0.45f) * blendWeight;
    }
};

enum BrainMode : int {
    MODE_VANILLA = 0,
    MODE_HYBRID = 1,
    MODE_CUSTOM_CPP = 2,
};

static const char* BrainModeName(int m) {
    switch (m) {
        case MODE_CUSTOM_CPP: return "custom_cpp";
        case MODE_HYBRID:     return "hybrid";
        default:              return "vanilla_unlocked";
    }
}

enum WeaponClass : int {
    WEAPON_MID = 0,
    WEAPON_CQC = 1,
    WEAPON_PRECISION = 2,
    WEAPON_POWER_SPLASH = 3,
};

enum LodTier : int {
    LOD_HOT = 0,
    LOD_WARM = 1,
    LOD_COLD = 2,
};

enum BotFsmState : int {
    STATE_NONE = 0,
    STATE_ROAM_PATROL = 1,
    STATE_OBJECTIVE_PUSH = 2,
    STATE_OBJECTIVE_DEFEND = 3,
    STATE_ENGAGE_STRAFE = 4,
    STATE_PORTAL_FLANK = 5,
    STATE_PORTAL_PEEK = 6,
    STATE_PORTAL_ESCAPE = 7,
    STATE_PORTAL_SHORTCUT = 8,
    STATE_RELOAD_COVER = 9,
    STATE_UNSTUCK_RECOVERY = 10,
    STATE_PORTAL_CLOSE = 11,
};

static const char* FsmStateName(int s) {
    switch (s) {
        case STATE_ROAM_PATROL:      return "ROAM_PATROL";
        case STATE_OBJECTIVE_PUSH:   return "OBJECTIVE_PUSH";
        case STATE_OBJECTIVE_DEFEND: return "OBJECTIVE_DEFEND";
        case STATE_ENGAGE_STRAFE:    return "ENGAGE_STRAFE";
        case STATE_PORTAL_FLANK:     return "PORTAL_FLANK";
        case STATE_PORTAL_PEEK:      return "PORTAL_PEEK";
        case STATE_PORTAL_ESCAPE:    return "PORTAL_ESCAPE";
        case STATE_PORTAL_SHORTCUT:  return "PORTAL_SHORTCUT";
        case STATE_RELOAD_COVER:     return "RELOAD_COVER";
        case STATE_UNSTUCK_RECOVERY: return "UNSTUCK_RECOVERY";
        case STATE_PORTAL_CLOSE:     return "PORTAL_CLOSE";
        default:                     return "NONE";
    }
}

static const char* HybridPlayName(int s) {
    switch (s) {
        case STATE_PORTAL_FLANK:    return "FLANK";
        case STATE_PORTAL_PEEK:     return "PEEK";
        case STATE_PORTAL_ESCAPE:   return "ESCAPE";
        case STATE_PORTAL_SHORTCUT: return "SHORTCUT";
        case STATE_PORTAL_CLOSE:    return "CLOSE_PORTAL";
        default:                    return "NONE";
    }
}

struct ActorState {
    std::string key;
    bool isBot = false;
    bool alive = false;
    int team = 0;
    float hp = 100.0f;
    float maxHp = 100.0f;
    Vec3 pos{};
    Vec3 vel{};
    Vec3 look{ 1.0f, 0.0f, 0.0f };
    int ammo = 24;
    bool isReloading = false;
    float armor = 0.0f;
    float maxArmor = 0.0f;
    float bonusHp = 0.0f;
    int weaponClass = WEAPON_MID;
};

struct LiveObjective {
    Vec3 pos{};
    int team = -1;
};

struct LivePortal {
    int wallId = -1;
    int team = -1;
    bool isLinked = false;
    int linkedWallId = -1;
    bool ownerIsBot = false;
    Vec3 pos{};
};

struct RecentDeathEvent {
    int team = -1;
    Vec3 pos{};
    std::string killerKey;
    double timestamp = 0.0;
};

struct LosFeedback {
    std::string botKey;
    std::string enemyKey;
    bool visible = false;
};

struct MatchSnapshot {
    uint64_t seq = 0;
    double matchTime = 0.0;
    bool isFFA = false;
    std::vector<ActorState> actors;
    std::vector<LiveObjective> objectives;
    std::vector<LivePortal> portals;
    std::vector<RecentDeathEvent> deaths;
    std::vector<LosFeedback> losResults;
};

struct LosRequest {
    std::string botKey;
    std::string enemyKey;
    Vec3 botEye{};
    Vec3 enemyEye{};
};

struct BotPersistentMemory {
    int fsmState = STATE_ROAM_PATROL;
    double stateEnterTime = 0.0;

    // Patrol & unstuck watchdog
    int patrolIdx = -1;
    Vec3 lastMoveCheckPos{};
    double lastMoveProgressTime = 0.0;
    double unstuckUntil = 0.0;
    int unstuckDir = 1;

    // Combat aim, reaction, strafe & 5.0s short-term target memory
    std::string lastTargetKey;
    double targetAcquiredTime = 0.0;
    std::string memEnemyKey;
    Vec3 memEnemyPos{};
    Vec3 memEnemyVel{};
    double memEnemyTime = -100.0;

    float curAimYaw = 0.0f;
    float curAimPitch = 0.0f;
    bool hasAimInit = false;
    int strafeSign = 1;
    double nextStrafeFlipTime = 0.0;
    double nextJumpTime = 0.0;
    double reloadUntil = 0.0;

    // Shield/Armor-break & rapid EHP drop tracking
    float prevArmor = 0.0f;
    float prevBonusHp = 0.0f;
    float ehpWindowVal = 100.0f;
    double ehpWindowTime = -100.0;
    double lastEscapeEventTime = -100.0;

    // Multi-step portal play state (0=aim entry+left, 1=aim exit+right, 2=walk through entry)
    int activeEntryWallId = -1;
    int activeExitWallId = -1;
    int portalStep = 0;
    double portalStepStart = 0.0;
    Vec3 portalGoalBeyond{};
    Vec3 portalFocusPos{};
    double nextPortalPlayTime = 0.0;
    double nextPortalCloseTime = 0.0;

    // Hybrid tactical survival hysteresis
    bool evadeMode = false;

    // Last match time this bot was seen (used for periodic 60s inactive TTL pruning)
    double lastSeenTime = 0.0;
};

struct BotOrder {
    std::string botKey;
    int lodTier = LOD_COLD;
    int fsmState = STATE_NONE;
    int entryWallId = -1;
    int exitWallId = -1;
    Vec3 goalBeyond{};
    Vec3 focusPos{};
    bool hasFocus = false;
    float score = 0.0f;

    // Actuator commands
    Vec3 moveTarget{};
    bool hasMoveTarget = false;
    float aimYaw = 0.0f;
    float aimPitch = 0.0f;
    bool hasAim = false;
    bool fire = false;
    bool reload = false;
    int portalCmd = 0; // 0=none, 1=LeftPortal, 2=RightPortal, 3=CloseOrReplaceEnemyPortal
    bool melee = false;
    bool jump = false;
    bool crouch = false;
    float strafeX = 0.0f;
    float strafeY = 0.0f;
    int moveCadenceMs = 400;

    // Hybrid tactical extensions
    std::string targetKey;
    int desiredRole = 0;    // 0=SearchAndDestroy, 3=Evade
    int engageAction = 0;   // 0=none, 1=HUNT_FOCUS, 2=DUEL_LOCK, 3=LOW_HP_EVADE, 4=CLOSE_PORTAL
    bool shieldEscapeEvent = false;
};

struct DirectorConfig {
    int brainMode = MODE_HYBRID;
    bool portalGraphEnabled = true;
    bool portalPeekEnabled = true;
    bool portalEscapeEnabled = true;
    bool portalShortcutEnabled = true;
    bool portalCounterplayEnabled = true;
    bool aiLodEnabled = true;
    bool playbookEnabled = true;
    float playbookBlendWeight = 0.45f;
    float portalFlankCooldownSec = 3.0f;
    float wallTeamCooldownSec = 2.5f;
    float escapeHpFraction = 0.42f;
    float humanFocusWeight = 0.85f;
    float hotRadius = 2800.0f;
    float warmRadius = 5600.0f;
    int maxHotBots = 8;

    // Human-like skill & budgeted LOS knobs
    float aimReactionMs = 165.0f;
    float aimSmoothing = 0.72f;
    float burstControl = 0.75f;
    float portalAggression = 0.70f;
    float strafeIntensity = 0.80f;
    int losBudgetPerTick = 5;
    float unstuckTimeoutSec = 1.5f;
    int hotMoveCadenceMs = 200;
    int warmMoveCadenceMs = 400;
    int coldMoveCadenceMs = 750;
};

// ----------------------------------------------------------------------------
// Low-Priority Worker Pool (THREAD_PRIORITY_BELOW_NORMAL -> Zero FPS Drops)
// ----------------------------------------------------------------------------

class ComputePool {
public:
    explicit ComputePool(int numWorkers) : m_stop(false), m_epoch(0), m_doneCount(0), m_totalTasks(0) {
        int n = std::max(1, std::min(numWorkers, 4));
        m_threads.reserve((size_t)n);
        for (int i = 0; i < n; ++i) {
            m_threads.emplace_back([this, i]() { WorkerLoop(i); });
        }
    }

    ~ComputePool() {
        {
            std::lock_guard<std::mutex> lk(m_mtx);
            m_stop = true;
            ++m_epoch;
        }
        m_cvWork.notify_all();
        for (auto& t : m_threads) {
            if (t.joinable()) t.join();
        }
    }

    template <typename Fn>
    void ParallelFor(int count, Fn&& fn) {
        if (count <= 0) return;
        if (count <= 4 || m_threads.size() <= 1) {
            for (int i = 0; i < count; ++i) fn(i);
            return;
        }
        using FnType = std::remove_reference_t<Fn>;
        FnType* fnObj = &fn;
        auto thunk = [](void* ctx, int idx) {
            (*static_cast<FnType*>(ctx))(idx);
        };
        {
            std::lock_guard<std::mutex> lk(m_mtx);
            m_thunk = thunk;
            m_ctx = fnObj;
            m_nextIndex.store(0, std::memory_order_relaxed);
            m_totalTasks = count;
            m_doneCount = 0;
            ++m_epoch;
        }
        m_cvWork.notify_all();

        std::unique_lock<std::mutex> lk(m_mtx);
        m_cvDone.wait(lk, [this]() { return m_doneCount >= (int)m_threads.size(); });
        m_thunk = nullptr;
        m_ctx = nullptr;
    }

private:
    void WorkerLoop(int /*idx*/) {
        SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_BELOW_NORMAL);
        uint64_t seenEpoch = 0;
        while (true) {
            void (*thunk)(void*, int) = nullptr;
            void* ctx = nullptr;
            int total = 0;
            {
                std::unique_lock<std::mutex> lk(m_mtx);
                m_cvWork.wait(lk, [this, seenEpoch]() { return m_stop || m_epoch != seenEpoch; });
                if (m_stop) return;
                seenEpoch = m_epoch;
                thunk = m_thunk;
                ctx = m_ctx;
                total = m_totalTasks;
            }
            if (thunk) {
                while (true) {
                    int idx = m_nextIndex.fetch_add(1, std::memory_order_relaxed);
                    if (idx >= total) break;
                    thunk(ctx, idx);
                }
            }
            {
                std::lock_guard<std::mutex> lk(m_mtx);
                ++m_doneCount;
                if (m_doneCount >= (int)m_threads.size()) m_cvDone.notify_one();
            }
        }
    }

    std::vector<std::thread> m_threads;
    std::mutex m_mtx;
    std::condition_variable m_cvWork;
    std::condition_variable m_cvDone;
    bool m_stop;
    uint64_t m_epoch;
    int m_doneCount;
    int m_totalTasks;
    std::atomic<int> m_nextIndex{ 0 };
    void (*m_thunk)(void*, int) = nullptr;
    void* m_ctx = nullptr;
};

// ----------------------------------------------------------------------------
// BetterBots 2.0 C++ Director & Smarter Arena Combat Engine
// ----------------------------------------------------------------------------

class BetterBotsDirector {
public:
    fs::path modDir;
    fs::path mapsDir;
    fs::path runtimeDir;
    fs::path mapReqFile;
    fs::path mapRawFile;
    fs::path mapReadyFile;
    fs::path snapFile;
    fs::path ordersFile0;
    fs::path ordersFile1;
    fs::path cfgFile;
    fs::path statsFile;
    fs::path logFile;

    DirectorConfig cfg;
    MapPortalGraph graph;
    HumanPlaybookData playbook;
    bool hasGraph = false;

    // Per-match persistent bot memory, LOS cache (uint64_t hash key), trade-frag memory & anti-clumping
    std::unordered_map<std::string, BotPersistentMemory> botMem;
    std::unordered_map<uint64_t, double> teamWallCooldown;
    std::unordered_map<int, double> globalWallCooldown;
    std::unordered_map<uint64_t, std::pair<bool, double>> losCache;
    std::vector<RecentDeathEvent> activeRecentDeaths;
    double lastMatchTime = -1.0;
    double matchDurationSec = 0.0;
    int losRoundRobinCursor = 0;
    size_t logBytesWritten = 0;
    static constexpr size_t kMaxLogBytes = 1024u * 1024u; // 1 MB cap

    // Telemetry stats
    uint64_t snapshotsProcessed = 0;
    uint64_t ordersSeq = 0;
    uint64_t totalFlanks = 0;
    uint64_t totalPeeks = 0;
    uint64_t totalEscapes = 0;
    uint64_t totalShortcuts = 0;
    uint64_t totalPortalCloses = 0;
    uint64_t totalShieldEscapes = 0;
    uint64_t totalClumpBlocks = 0;
    uint64_t totalUnstuckRecoveries = 0;
    uint64_t totalLosRequests = 0;
    int lastHotCount = 0;
    int lastWarmCount = 0;
    int lastColdCount = 0;
    int lastBotCount = 0;
    int lastHumanCount = 0;
    int lastLivePortalCount = 0;
    double lastComputeUs = 0.0;
    double avgComputeUs = 0.0;
    double maxComputeUs = 0.0;
    int workerCount = 2;

    std::unique_ptr<ComputePool> pool;

    void InitLogFile() {
        std::ofstream f(logFile, std::ios::binary | std::ios::trunc);
        logBytesWritten = 0;
    }

    void Log(const std::string& msg) {
        std::time_t t = std::time(nullptr);
        std::tm tmBuf{};
        localtime_s(&tmBuf, &t);
        char ts[32];
        int tsLen = std::snprintf(ts, sizeof(ts), "[%02d:%02d:%02d] ", tmBuf.tm_hour, tmBuf.tm_min, tmBuf.tm_sec);
        if (tsLen < 0) tsLen = 0;
        const size_t entryLen = (size_t)tsLen + msg.size() + 2;

        std::ios::openmode mode = std::ios::binary | std::ios::app;
        if (logBytesWritten + entryLen > kMaxLogBytes) {
            mode = std::ios::binary | std::ios::trunc;
            logBytesWritten = 0;
        }
        std::ofstream f(logFile, mode);
        if (f.is_open()) {
            if (mode == (std::ios::binary | std::ios::trunc)) {
                static const char kCapHdr[] = "[LOG] Truncated at 1 MB cap\r\n";
                f.write(kCapHdr, (std::streamsize)(sizeof(kCapHdr) - 1));
                logBytesWritten += (sizeof(kCapHdr) - 1);
            }
            f.write(ts, tsLen);
            f.write(msg.data(), (std::streamsize)msg.size());
            f.write("\r\n", 2);
            logBytesWritten += entryLen;
        }
    }

    void ResetMatchState() {
        botMem.clear();
        teamWallCooldown.clear();
        globalWallCooldown.clear();
        losCache.clear();
        activeRecentDeaths.clear();
        lastMatchTime = -1.0;
        matchDurationSec = 0.0;
        losRoundRobinCursor = 0;
    }

    void PruneStaleCaches(double nowTime) {
        for (auto it = losCache.begin(); it != losCache.end(); ) {
            const double age = nowTime - it->second.second;
            if (age > 5.0 || age < -1.0) {
                it = losCache.erase(it);
            } else {
                ++it;
            }
        }
        for (auto it = botMem.begin(); it != botMem.end(); ) {
            const double inactive = nowTime - it->second.lastSeenTime;
            if (it->second.lastSeenTime > 0.0 && (inactive > 60.0 || inactive < -1.0)) {
                it = botMem.erase(it);
            } else {
                ++it;
            }
        }
        for (auto it = teamWallCooldown.begin(); it != teamWallCooldown.end(); ) {
            if (it->second <= nowTime) it = teamWallCooldown.erase(it);
            else ++it;
        }
        for (auto it = globalWallCooldown.begin(); it != globalWallCooldown.end(); ) {
            if (it->second <= nowTime) it = globalWallCooldown.erase(it);
            else ++it;
        }
    }

    static inline uint64_t MakeTeamWallKey(int team, int wallId) {
        return (((uint64_t)(uint32_t)(team + 1024)) << 32) | (uint64_t)(uint32_t)wallId;
    }

    static inline uint64_t MakeLosKey(const std::string& botKey, const std::string& enemyKey) {
        uint64_t h = HashString64(botKey, 0xCBF29CE484222325ULL);
        h ^= (uint64_t)'|';
        h *= 0x100000001B3ULL;
        h = HashString64(enemyKey, h);
        return FinalizeHash64(h);
    }

    static inline uint64_t MakeTeamEnemyKey(int team, const std::string& enemyKey) {
        uint64_t h = 0xCBF29CE484222325ULL ^ (uint64_t)(uint32_t)(team + 1024);
        h *= 0x100000001B3ULL;
        h = HashString64(enemyKey, h);
        return FinalizeHash64(h);
    }

    // ------------------------------------------------------------------------
    // Config Loader (_runtime/director_cfg.txt)
    // ------------------------------------------------------------------------

    void LoadConfigFromDisk() {
        std::string raw;
        if (!ReadAllUtf8(cfgFile, raw)) return;
        std::istringstream ss(raw);
        std::string line;
        while (std::getline(ss, line)) {
            line = Trim(line);
            if (line.empty() || line[0] == '#') continue;
            size_t eq = line.find('=');
            if (eq == std::string::npos) continue;
            std::string k = Trim(line.substr(0, eq));
            std::string v = Trim(line.substr(eq + 1));

            if (k == "brain_mode") {
                if (v == "custom_cpp" || v == "custom" || v == "2") cfg.brainMode = MODE_CUSTOM_CPP;
                else if (v == "hybrid" || v == "1") cfg.brainMode = MODE_HYBRID;
                else cfg.brainMode = MODE_VANILLA;
            }
            else if (k == "portal_graph_enabled") cfg.portalGraphEnabled = (v == "1" || v == "true");
            else if (k == "portal_peek_enabled") cfg.portalPeekEnabled = (v == "1" || v == "true");
            else if (k == "portal_escape_enabled") cfg.portalEscapeEnabled = (v == "1" || v == "true");
            else if (k == "portal_shortcut_enabled") cfg.portalShortcutEnabled = (v == "1" || v == "true");
            else if (k == "portal_counterplay_enabled") cfg.portalCounterplayEnabled = (v == "1" || v == "true");
            else if (k == "ai_lod_enabled") cfg.aiLodEnabled = (v == "1" || v == "true");
            else if (k == "playbook_enabled") cfg.playbookEnabled = (v == "1" || v == "true");
            else if (k == "playbook_blend_weight") cfg.playbookBlendWeight = std::clamp(ParseFloat(v, 0.45f), 0.0f, 1.0f);
            else if (k == "portal_flank_cooldown_s") cfg.portalFlankCooldownSec = std::max(1.0f, ParseFloat(v, 3.0f));
            else if (k == "wall_team_cooldown_s") cfg.wallTeamCooldownSec = std::max(1.0f, ParseFloat(v, 2.5f));
            else if (k == "escape_hp_fraction") cfg.escapeHpFraction = std::clamp(ParseFloat(v, 0.42f), 0.1f, 0.8f);
            else if (k == "human_focus_weight") cfg.humanFocusWeight = std::clamp(ParseFloat(v, 0.85f), 0.0f, 2.5f);
            else if (k == "hot_radius") cfg.hotRadius = std::max(500.0f, ParseFloat(v, 2800.0f));
            else if (k == "warm_radius") cfg.warmRadius = std::max(cfg.hotRadius + 400.0f, ParseFloat(v, 5600.0f));
            else if (k == "max_hot_bots") cfg.maxHotBots = std::clamp(ParseInt(v, 8), 2, 24);
            else if (k == "aim_reaction_ms") cfg.aimReactionMs = std::clamp(ParseFloat(v, 165.0f), 40.0f, 600.0f);
            else if (k == "aim_smoothing") cfg.aimSmoothing = std::clamp(ParseFloat(v, 0.72f), 0.1f, 0.95f);
            else if (k == "burst_control") cfg.burstControl = std::clamp(ParseFloat(v, 0.75f), 0.0f, 1.0f);
            else if (k == "portal_aggression") cfg.portalAggression = std::clamp(ParseFloat(v, 0.70f), 0.0f, 1.0f);
            else if (k == "strafe_intensity") cfg.strafeIntensity = std::clamp(ParseFloat(v, 0.80f), 0.0f, 1.0f);
            else if (k == "los_budget_per_tick") cfg.losBudgetPerTick = std::clamp(ParseInt(v, 5), 1, 12);
            else if (k == "unstuck_timeout_s") cfg.unstuckTimeoutSec = std::clamp(ParseFloat(v, 1.5f), 0.8f, 5.0f);
            else if (k == "hot_move_cadence_ms") cfg.hotMoveCadenceMs = std::clamp(ParseInt(v, 200), 100, 600);
            else if (k == "warm_move_cadence_ms") cfg.warmMoveCadenceMs = std::clamp(ParseInt(v, 400), 200, 1000);
            else if (k == "cold_move_cadence_ms") cfg.coldMoveCadenceMs = std::clamp(ParseInt(v, 750), 350, 2000);
        }
        Log(std::string("Config loaded: mode=") + BrainModeName(cfg.brainMode)
            + ", reaction=" + std::to_string((int)cfg.aimReactionMs) + "ms"
            + ", losK=" + std::to_string(cfg.losBudgetPerTick)
            + ", portalAggr=" + std::to_string(cfg.portalAggression)
            + ", pbBlend=" + std::to_string(cfg.playbookBlendWeight));
    }

    // ------------------------------------------------------------------------
    // Human Playbook Loader (maps/<MapName>_playbook.json)
    // ------------------------------------------------------------------------

    void LoadPlaybookForCurrentMap() {
        playbook.Clear();
        if (graph.mapName.empty()) return;
        fs::path pbPath = mapsDir / (graph.mapName + "_playbook.json");
        std::string raw;
        if (!ReadAllUtf8(pbPath, raw) || raw.empty()) return;

        JsonVal root;
        MiniJsonParser parser(raw);
        if (!parser.Parse(root) || root.type != JsonVal::Object) return;

        playbook.mapName = graph.mapName;
        if (auto* pArr = root.Get("portal_pairs"); pArr && pArr->type == JsonVal::Array) {
            for (const auto& elem : pArr->arr) {
                if (elem.type != JsonVal::Object) continue;
                int eId = elem.Get("entry") ? elem.Get("entry")->AsInt(-1) : -1;
                int xId = elem.Get("exit") ? elem.Get("exit")->AsInt(-1) : -1;
                float sc = elem.Get("score") ? elem.Get("score")->AsFloat(0.0f) : 0.0f;
                if (eId >= 0 && xId >= 0 && eId != xId && sc > 0.1f
                    && eId < (int)graph.walls.size() && xId < (int)graph.walls.size()) {
                    playbook.pairScores[MakeWallPairKey(eId, xId)] = sc;
                    playbook.byEntry[eId].push_back({ xId, sc });
                    ++playbook.pairCount;
                }
            }
            for (auto& kv : playbook.byEntry) {
                std::sort(kv.second.begin(), kv.second.end(),
                    [](const std::pair<int, float>& a, const std::pair<int, float>& b) { return a.second > b.second; });
            }
        }
        if (auto* hArr = root.Get("hotspots"); hArr && hArr->type == JsonVal::Array) {
            for (const auto& elem : hArr->arr) {
                if (elem.type != JsonVal::Object) continue;
                PlaybookHotspot hs;
                hs.pos.x = elem.Get("x") ? elem.Get("x")->AsFloat(0.0f) : 0.0f;
                hs.pos.y = elem.Get("y") ? elem.Get("y")->AsFloat(0.0f) : 0.0f;
                hs.pos.z = elem.Get("z") ? elem.Get("z")->AsFloat(0.0f) : 0.0f;
                hs.aimDir.x = elem.Get("aim_x") ? elem.Get("aim_x")->AsFloat(0.0f) : 0.0f;
                hs.aimDir.y = elem.Get("aim_y") ? elem.Get("aim_y")->AsFloat(0.0f) : 0.0f;
                hs.kills = elem.Get("kills") ? elem.Get("kills")->AsInt(1) : 1;
                hs.score = elem.Get("score") ? elem.Get("score")->AsFloat(1.0f) : 1.0f;
                if (hs.score > 0.1f) playbook.hotspots.push_back(hs);
            }
        }
        playbook.loaded = (playbook.pairCount > 0 || !playbook.hotspots.empty());
        if (playbook.loaded) {
            Log("Loaded Human Playbook '" + graph.mapName + "' (" + std::to_string(playbook.pairCount)
                + " pairs, " + std::to_string(playbook.hotspots.size()) + " hotspots).");
        }
    }

    // ------------------------------------------------------------------------
    // Map-Portal-Graph Precomputation, Save & <2 ms Load
    // ------------------------------------------------------------------------

    void ComputeGraphRelationships(MapPortalGraph& g) {
        const size_t nWalls = g.walls.size();
        g.peekWallIds.clear();
        g.objectiveWallIds.clear();
        g.escapeWallIds.clear();
        if (nWalls == 0) return;

        Vec3 sum{};
        std::vector<float> zVals;
        zVals.reserve(nWalls + g.spawns.size());
        for (const auto& w : g.walls) { sum = sum + w.pos; zVals.push_back(w.pos.z); }
        for (const auto& sp : g.spawns) { zVals.push_back(sp.pos.z); }
        g.mapCentroid = sum * (1.0f / (float)nWalls);
        std::sort(zVals.begin(), zVals.end());
        g.medianZ = zVals[zVals.size() / 2];

        float maxR = 1200.0f;
        for (const auto& w : g.walls) {
            float d = Dist3(w.pos, g.mapCentroid);
            if (d > maxR) maxR = d;
        }
        g.mapRadius = maxR;

        for (size_t i = 0; i < nWalls; ++i) {
            auto& w = g.walls[i];
            w.normal = Normalize3(w.normal);
            w.heightAboveFloor = w.pos.z - g.medianZ;
            w.isHighground = (w.heightAboveFloor >= 200.0f);

            int visibleTargets = 0;
            for (const auto& sp : g.spawns) {
                float d = Dist3(w.pos, sp.pos);
                if (d >= 550.0f && d <= 4200.0f) {
                    Vec3 dir = Normalize3(sp.pos - w.pos);
                    float facing = Dot3(dir, w.normal);
                    if (w.doubleSided) facing = std::fabs(facing);
                    if (facing > 0.30f) ++visibleTargets;
                }
            }
            {
                Vec3 toCenter = Normalize3(g.mapCentroid - w.pos);
                float fCenter = Dot3(toCenter, w.normal);
                if (w.doubleSided) fCenter = std::fabs(fCenter);
                float elevBonus = std::clamp((w.heightAboveFloor + 100.0f) / 350.0f, 0.0f, 2.5f);
                w.peekScore = elevBonus * 3.0f + (float)visibleTargets * 0.45f + std::max(0.0f, fCenter) * 2.0f;
            }

            float bestObj = 0.0f;
            if (!g.objectives.empty()) {
                for (const auto& obj : g.objectives) {
                    float d = Dist3(w.pos, obj.pos);
                    if (d >= 250.0f && d <= 2600.0f) {
                        Vec3 dir = Normalize3(obj.pos - w.pos);
                        float f = Dot3(dir, w.normal);
                        if (w.doubleSided) f = std::fabs(f);
                        float sc = (1.0f - d / 2800.0f) * 3.0f + std::max(0.0f, f) * 2.0f;
                        if (sc > bestObj) bestObj = sc;
                    }
                }
            } else {
                float d = Dist3(w.pos, g.mapCentroid);
                Vec3 dir = Normalize3(g.mapCentroid - w.pos);
                float f = Dot3(dir, w.normal);
                if (w.doubleSided) f = std::fabs(f);
                bestObj = std::max(0.0f, 1.0f - d / (g.mapRadius * 1.1f)) * 2.5f + std::max(0.0f, f) * 2.0f;
            }
            w.objScore = bestObj;

            float distFromCenter = Dist3(w.pos, g.mapCentroid);
            float normDist = std::clamp(distFromCenter / std::max(1000.0f, g.mapRadius), 0.0f, 1.2f);
            w.escapeScore = normDist * 4.0f + (w.isHighground ? 1.2f : 0.0f) + (w.launchWall ? 0.8f : 0.0f);
        }

        for (size_t i = 0; i < nWalls; ++i) {
            auto& wi = g.walls[i];
            wi.flankTargets.clear();
            wi.shortcuts.clear();
            if (!wi.validForAI) continue;

            std::vector<std::pair<float, int>> flankCands, shortCands;
            flankCands.reserve(nWalls);
            shortCands.reserve(nWalls);
            Vec3 radialI = Normalize3(wi.pos - g.mapCentroid);

            for (size_t j = 0; j < nWalls; ++j) {
                if (i == j) continue;
                const auto& wj = g.walls[j];
                if (!wj.validForAI) continue;
                float d = Dist3(wi.pos, wj.pos);
                if (d < 850.0f) continue;

                if (d <= 5800.0f) {
                    Vec3 radialJ = Normalize3(wj.pos - g.mapCentroid);
                    float angDiff = 1.0f - Dot3(radialI, radialJ);
                    float distSweet = 1.0f - std::fabs(d - 2400.0f) / 3600.0f;
                    float sc = angDiff * 2.2f + std::max(0.0f, distSweet) * 2.0f + wj.objScore * 0.6f + (wj.isHighground ? 0.8f : 0.0f);
                    flankCands.push_back({ sc, wj.id });
                }
                if (d >= 2000.0f) {
                    shortCands.push_back({ (d / 1000.0f) * 1.5f + wj.objScore * 0.8f, wj.id });
                }
            }

            auto sortDesc = [](const std::pair<float, int>& a, const std::pair<float, int>& b) { return a.first > b.first; };
            std::sort(flankCands.begin(), flankCands.end(), sortDesc);
            std::sort(shortCands.begin(), shortCands.end(), sortDesc);
            for (size_t k = 0; k < std::min<size_t>(5, flankCands.size()); ++k) wi.flankTargets.push_back(flankCands[k].second);
            for (size_t k = 0; k < std::min<size_t>(4, shortCands.size()); ++k) wi.shortcuts.push_back(shortCands[k].second);
        }

        std::vector<std::pair<float, int>> peeks, objs, escapes;
        for (const auto& w : g.walls) {
            if (!w.validForAI) continue;
            if (w.isHighground || w.peekScore >= 3.2f) peeks.push_back({ w.peekScore, w.id });
            if (w.objScore >= 1.5f) objs.push_back({ w.objScore, w.id });
            escapes.push_back({ w.escapeScore, w.id });
        }
        auto sortDesc = [](const std::pair<float, int>& a, const std::pair<float, int>& b) { return a.first > b.first; };
        std::sort(peeks.begin(), peeks.end(), sortDesc);
        std::sort(objs.begin(), objs.end(), sortDesc);
        std::sort(escapes.begin(), escapes.end(), sortDesc);
        for (size_t k = 0; k < std::min<size_t>(24, peeks.size()); ++k) g.peekWallIds.push_back(peeks[k].second);
        for (size_t k = 0; k < std::min<size_t>(24, objs.size()); ++k) g.objectiveWallIds.push_back(objs[k].second);
        for (size_t k = 0; k < std::min<size_t>(20, escapes.size()); ++k) g.escapeWallIds.push_back(escapes[k].second);
    }

    bool SaveGraphJson(const MapPortalGraph& g, const fs::path& outPath) {
        std::ostringstream js;
        js << std::fixed << std::setprecision(2);
        js << "{\n"
           << "  \"version\": 1,\n"
           << "  \"map_name\": \"" << JsonEscape(g.mapName) << "\",\n"
           << "  \"raw_map_path\": \"" << JsonEscape(g.rawMapPath) << "\",\n"
           << "  \"centroid\": [" << g.mapCentroid.x << ", " << g.mapCentroid.y << ", " << g.mapCentroid.z << "],\n"
           << "  \"median_z\": " << g.medianZ << ",\n"
           << "  \"map_radius\": " << g.mapRadius << ",\n";

        auto writeIntArr = [&](const char* key, const std::vector<int>& v) {
            js << "  \"" << key << "\": [";
            for (size_t i = 0; i < v.size(); ++i) { if (i > 0) js << ", "; js << v[i]; }
            js << "],\n";
        };
        writeIntArr("peek_walls", g.peekWallIds);
        writeIntArr("objective_walls", g.objectiveWallIds);
        writeIntArr("escape_walls", g.escapeWallIds);

        js << "  \"spawns\": [";
        for (size_t i = 0; i < g.spawns.size(); ++i) {
            if (i > 0) js << ", ";
            const auto& s = g.spawns[i];
            js << "[" << s.pos.x << ", " << s.pos.y << ", " << s.pos.z << ", " << s.team << "]";
        }
        js << "],\n  \"objectives\": [";
        for (size_t i = 0; i < g.objectives.size(); ++i) {
            if (i > 0) js << ", ";
            const auto& o = g.objectives[i];
            js << "{\"p\":[" << o.pos.x << "," << o.pos.y << "," << o.pos.z << "],\"l\":\"" << JsonEscape(o.label) << "\"}";
        }
        js << "],\n  \"walls\": [\n";
        for (size_t i = 0; i < g.walls.size(); ++i) {
            const auto& w = g.walls[i];
            js << "    {\"id\":" << w.id
               << ",\"path\":\"" << JsonEscape(w.objPath) << "\""
               << ",\"p\":[" << w.pos.x << "," << w.pos.y << "," << w.pos.z << "]"
               << ",\"n\":[" << w.normal.x << "," << w.normal.y << "," << w.normal.z << "]"
               << ",\"e\":[" << w.extents.x << "," << w.extents.y << "," << w.extents.z << "]"
               << ",\"hz\":" << w.heightAboveFloor
               << ",\"ds\":" << (w.doubleSided ? "true" : "false")
               << ",\"ln\":" << (w.launchWall ? "true" : "false")
               << ",\"ai\":" << (w.validForAI ? "true" : "false")
               << ",\"hg\":" << (w.isHighground ? "true" : "false")
               << ",\"ps\":" << w.peekScore
               << ",\"os\":" << w.objScore
               << ",\"es\":" << w.escapeScore
               << ",\"flank\":[";
            for (size_t k = 0; k < w.flankTargets.size(); ++k) { if (k > 0) js << ","; js << w.flankTargets[k]; }
            js << "],\"short\":[";
            for (size_t k = 0; k < w.shortcuts.size(); ++k) { if (k > 0) js << ","; js << w.shortcuts[k]; }
            js << "]}";
            if (i + 1 < g.walls.size()) js << ",";
            js << "\n";
        }
        js << "  ]\n}\n";
        return WriteAllUtf8(outPath, js.str());
    }

    bool LoadGraphJson(const fs::path& path, MapPortalGraph& out) {
        auto t0 = std::chrono::steady_clock::now();
        std::string raw;
        if (!ReadAllUtf8(path, raw) || raw.empty()) return false;
        JsonVal root;
        MiniJsonParser parser(raw);
        if (!parser.Parse(root) || root.type != JsonVal::Object) return false;

        MapPortalGraph g;
        if (auto* v = root.Get("map_name")) g.mapName = v->AsString();
        if (auto* v = root.Get("raw_map_path")) g.rawMapPath = v->AsString();
        if (auto* v = root.Get("median_z")) g.medianZ = v->AsFloat();
        if (auto* v = root.Get("map_radius")) g.mapRadius = v->AsFloat(2500.0f);
        if (auto* c = root.Get("centroid"); c && c->type == JsonVal::Array && c->arr.size() >= 3) {
            g.mapCentroid = { c->arr[0].AsFloat(), c->arr[1].AsFloat(), c->arr[2].AsFloat() };
        }
        auto readIntVec = [&](const char* key, std::vector<int>& dst) {
            if (auto* a = root.Get(key); a && a->type == JsonVal::Array) {
                dst.reserve(a->arr.size());
                for (const auto& elem : a->arr) dst.push_back(elem.AsInt(-1));
            }
        };
        readIntVec("peek_walls", g.peekWallIds);
        readIntVec("objective_walls", g.objectiveWallIds);
        readIntVec("escape_walls", g.escapeWallIds);

        if (auto* spArr = root.Get("spawns"); spArr && spArr->type == JsonVal::Array) {
            for (const auto& sp : spArr->arr) {
                if (sp.type == JsonVal::Array && sp.arr.size() >= 3) {
                    AnchorPoint ap;
                    ap.pos = { sp.arr[0].AsFloat(), sp.arr[1].AsFloat(), sp.arr[2].AsFloat() };
                    ap.team = (sp.arr.size() >= 4) ? sp.arr[3].AsInt(-1) : -1;
                    g.spawns.push_back(ap);
                }
            }
        }
        if (auto* objArr = root.Get("objectives"); objArr && objArr->type == JsonVal::Array) {
            for (const auto& o : objArr->arr) {
                if (auto* p = o.Get("p"); p && p->type == JsonVal::Array && p->arr.size() >= 3) {
                    AnchorPoint ap;
                    ap.pos = { p->arr[0].AsFloat(), p->arr[1].AsFloat(), p->arr[2].AsFloat() };
                    if (auto* l = o.Get("l")) ap.label = l->AsString();
                    g.objectives.push_back(ap);
                }
            }
        }
        if (auto* wArr = root.Get("walls"); wArr && wArr->type == JsonVal::Array) {
            g.walls.reserve(wArr->arr.size());
            for (const auto& wj : wArr->arr) {
                if (wj.type != JsonVal::Object) continue;
                PortalWallNode w;
                if (auto* v = wj.Get("id")) w.id = v->AsInt((int)g.walls.size());
                if (auto* v = wj.Get("path")) w.objPath = v->AsString();
                if (auto* p = wj.Get("p"); p && p->type == JsonVal::Array && p->arr.size() >= 3)
                    w.pos = { p->arr[0].AsFloat(), p->arr[1].AsFloat(), p->arr[2].AsFloat() };
                if (auto* n = wj.Get("n"); n && n->type == JsonVal::Array && n->arr.size() >= 3)
                    w.normal = Normalize3({ n->arr[0].AsFloat(), n->arr[1].AsFloat(), n->arr[2].AsFloat() });
                if (auto* e = wj.Get("e"); e && e->type == JsonVal::Array && e->arr.size() >= 3)
                    w.extents = { e->arr[0].AsFloat(), e->arr[1].AsFloat(), e->arr[2].AsFloat() };
                if (auto* v = wj.Get("hz")) w.heightAboveFloor = v->AsFloat();
                if (auto* v = wj.Get("ds")) w.doubleSided = v->AsBool();
                if (auto* v = wj.Get("ln")) w.launchWall = v->AsBool();
                if (auto* v = wj.Get("ai")) w.validForAI = v->AsBool(true);
                if (auto* v = wj.Get("hg")) w.isHighground = v->AsBool();
                if (auto* v = wj.Get("ps")) w.peekScore = v->AsFloat();
                if (auto* v = wj.Get("os")) w.objScore = v->AsFloat();
                if (auto* v = wj.Get("es")) w.escapeScore = v->AsFloat();
                if (auto* fl = wj.Get("flank"); fl && fl->type == JsonVal::Array)
                    for (const auto& elem : fl->arr) w.flankTargets.push_back(elem.AsInt(-1));
                if (auto* sh = wj.Get("short"); sh && sh->type == JsonVal::Array)
                    for (const auto& elem : sh->arr) w.shortcuts.push_back(elem.AsInt(-1));
                g.walls.push_back(std::move(w));
            }
        }
        if (g.walls.empty()) return false;

        auto t1 = std::chrono::steady_clock::now();
        g.loadedFromCache = true;
        g.loadOrBuildMs = std::chrono::duration<double, std::milli>(t1 - t0).count();
        out = std::move(g);
        return true;
    }

    void PublishMapReady() {
        std::ostringstream ss;
        ss << std::fixed << std::setprecision(1);
        ss << "META|" << graph.mapName
           << "|" << (graph.loadedFromCache ? "CACHE" : "SCANNED")
           << "|" << graph.walls.size()
           << "|" << graph.peekWallIds.size()
           << "|" << graph.objectiveWallIds.size()
           << "|" << graph.escapeWallIds.size()
           << "|" << std::setprecision(3) << graph.loadOrBuildMs << "\n";
        ss << std::setprecision(1);
        for (const auto& w : graph.walls) {
            ss << "W|" << w.id << "|" << w.objPath
               << "|" << w.pos.x << "|" << w.pos.y << "|" << w.pos.z
               << "|" << w.normal.x << "|" << w.normal.y << "|" << w.normal.z << "\n";
        }
        WriteAllUtf8(mapReadyFile, ss.str());
        g_mapReadyDirty.store(true, std::memory_order_release);
    }

    void HandleMapRequest() {
        std::string reqRaw;
        if (!ReadAllUtf8(mapReqFile, reqRaw)) return;
        reqRaw = Trim(reqRaw);
        if (reqRaw.empty()) return;
        auto parts = SplitPipe(reqRaw);
        if (parts.size() < 2) return;
        std::string action = Trim(parts[0]);
        std::string mapName = Trim(parts[1]);
        if (mapName.empty()) return;

        fs::path cacheFile = mapsDir / (mapName + ".json");
        if (action == "LOAD") {
            MapPortalGraph loaded;
            if (LoadGraphJson(cacheFile, loaded)) {
                graph = std::move(loaded);
                hasGraph = true;
                ResetMatchState();
                LoadPlaybookForCurrentMap();
                PublishMapReady();
                PublishStats();
                Log("Loaded cached Map-Portal-Graph '" + graph.mapName + "' (" + std::to_string(graph.walls.size()) + " walls).");
            } else {
                WriteAllUtf8(mapReadyFile, "MISS|" + mapName + "\n");
                g_mapReadyDirty.store(true, std::memory_order_release);
            }
            return;
        }
        if (action == "BUILD") {
            auto t0 = std::chrono::steady_clock::now();
            std::string rawData;
            if (!ReadAllUtf8(mapRawFile, rawData) || rawData.empty()) return;
            MapPortalGraph built;
            built.mapName = mapName;
            built.loadedFromCache = false;
            std::istringstream ss(rawData);
            std::string line;
            while (std::getline(ss, line)) {
                line = Trim(line);
                if (line.empty()) continue;
                auto p = SplitPipe(line);
                if (p.empty()) continue;
                if (p[0] == "MAP" && p.size() >= 3) {
                    built.mapName = p[1]; built.rawMapPath = p[2];
                } else if (p[0] == "W" && p.size() >= 15) {
                    PortalWallNode w;
                    w.id = (int)built.walls.size();
                    w.objPath = p[2];
                    w.pos = { ParseFloat(p[3]), ParseFloat(p[4]), ParseFloat(p[5]) };
                    w.normal = Normalize3({ ParseFloat(p[6], 1.0f), ParseFloat(p[7]), ParseFloat(p[8]) });
                    w.extents = { ParseFloat(p[9], 100.0f), ParseFloat(p[10], 100.0f), ParseFloat(p[11], 120.0f) };
                    w.doubleSided = (p[12] == "1");
                    w.launchWall = (p[13] == "1");
                    w.validForAI = (p[14] != "0");
                    built.walls.push_back(std::move(w));
                } else if (p[0] == "S" && p.size() >= 5) {
                    AnchorPoint sp;
                    sp.pos = { ParseFloat(p[1]), ParseFloat(p[2]), ParseFloat(p[3]) };
                    sp.team = ParseInt(p[4], -1);
                    built.spawns.push_back(sp);
                } else if (p[0] == "O" && p.size() >= 5) {
                    AnchorPoint ob;
                    ob.pos = { ParseFloat(p[1]), ParseFloat(p[2]), ParseFloat(p[3]) };
                    ob.label = p[4];
                    built.objectives.push_back(ob);
                }
            }
            ComputeGraphRelationships(built);
            auto t1 = std::chrono::steady_clock::now();
            built.loadOrBuildMs = std::chrono::duration<double, std::milli>(t1 - t0).count();
            SaveGraphJson(built, cacheFile);
            graph = std::move(built);
            hasGraph = !graph.walls.empty();
            ResetMatchState();
            LoadPlaybookForCurrentMap();
            PublishMapReady();
            PublishStats();
        }
    }

    // ------------------------------------------------------------------------
    // Snapshot Parser (Actors + Objectives + Live Portals + Deaths + LOS)
    // ------------------------------------------------------------------------

    bool ParseSnapshot(MatchSnapshot& out) {
        std::string raw;
        if (!ReadAllUtf8(snapFile, raw) || raw.empty()) return false;

        std::istringstream ss(raw);
        std::string line;
        std::vector<std::string> p;
        p.reserve(24);
        while (std::getline(ss, line)) {
            line = Trim(line);
            if (line.empty()) continue;
            SplitPipeInto(line, p);
            if (p.empty()) continue;
            if (p[0] == "H" && p.size() >= 4) {
                out.seq = (uint64_t)std::strtoull(p[1].c_str(), nullptr, 10);
                out.matchTime = ParseFloat(p[2], 0.0f);
                out.isFFA = (p[3] == "1");
            } else if (p[0] == "A" && p.size() >= 16) {
                ActorState a;
                a.key = p[1];
                a.isBot = (p[2] == "1");
                a.alive = (p[3] == "1");
                a.team = ParseInt(p[4], 0);
                a.hp = ParseFloat(p[5], 100.0f);
                a.maxHp = std::max(1.0f, ParseFloat(p[6], 100.0f));
                a.pos = { ParseFloat(p[7]), ParseFloat(p[8]), ParseFloat(p[9]) };
                a.vel = { ParseFloat(p[10]), ParseFloat(p[11]), ParseFloat(p[12]) };
                a.look = Normalize3({ ParseFloat(p[13], 1.0f), ParseFloat(p[14]), ParseFloat(p[15]) });
                if (p.size() >= 18) {
                    a.ammo = ParseInt(p[16], 24);
                    a.isReloading = (p[17] == "1");
                }
                if (p.size() >= 22) {
                    a.armor = std::max(0.0f, ParseFloat(p[18], 0.0f));
                    a.maxArmor = std::max(0.0f, ParseFloat(p[19], 0.0f));
                    a.bonusHp = std::max(0.0f, ParseFloat(p[20], 0.0f));
                    a.weaponClass = std::clamp(ParseInt(p[21], WEAPON_MID), 0, 3);
                }
                out.actors.push_back(std::move(a));
            } else if (p[0] == "O" && p.size() >= 5) {
                LiveObjective o;
                o.pos = { ParseFloat(p[1]), ParseFloat(p[2]), ParseFloat(p[3]) };
                o.team = ParseInt(p[4], -1);
                out.objectives.push_back(o);
            } else if (p[0] == "P" && p.size() >= 9) {
                LivePortal lp;
                lp.wallId = ParseInt(p[1], -1);
                lp.team = ParseInt(p[2], -1);
                lp.isLinked = (p[3] == "1");
                lp.linkedWallId = ParseInt(p[4], -1);
                lp.ownerIsBot = (p[5] == "1");
                lp.pos = { ParseFloat(p[6]), ParseFloat(p[7]), ParseFloat(p[8]) };
                if (lp.wallId >= 0) out.portals.push_back(lp);
            } else if (p[0] == "D" && p.size() >= 6) {
                RecentDeathEvent de;
                de.team = ParseInt(p[1], -1);
                de.pos = { ParseFloat(p[2]), ParseFloat(p[3]), ParseFloat(p[4]) };
                de.killerKey = p[5];
                de.timestamp = out.matchTime;
                out.deaths.push_back(std::move(de));
            } else if (p[0] == "LOS" && p.size() >= 4) {
                LosFeedback lf;
                lf.botKey = p[1];
                lf.enemyKey = p[2];
                lf.visible = (p[3] == "1");
                out.losResults.push_back(std::move(lf));
            }
        }
        return !out.actors.empty();
    }

    int FindBestEntryWall(const Vec3& botPos, int team, double nowTime, float maxDist) const {
        if (!hasGraph || graph.walls.empty()) return -1;
        int bestId = -1;
        float bestScore = -1e9f;
        const float maxDistSq = maxDist * maxDist;

        for (const auto& w : graph.walls) {
            if (!w.validForAI) continue;
            float dSq = DistSq3(botPos, w.pos);
            if (dSq > maxDistSq || dSq < 6400.0f) continue;
            float dz = std::fabs(w.pos.z - botPos.z);
            if (dz > 550.0f) continue;

            Vec3 toBot = Normalize3(botPos - w.pos);
            float facing = Dot3(toBot, w.normal);
            if (w.doubleSided) facing = std::fabs(facing);
            if (facing < 0.10f) continue;

            auto itCd = teamWallCooldown.find(MakeTeamWallKey(team, w.id));
            if (itCd != teamWallCooldown.end() && itCd->second > nowTime) continue;

            float d = std::sqrt(dSq);
            float sc = (1.0f - d / maxDist) * 3.0f + facing * 1.5f - (dz / 550.0f) * 0.8f;
            if (cfg.playbookEnabled && playbook.loaded && playbook.byEntry.count(w.id)) {
                sc += 0.65f * cfg.playbookBlendWeight;
            }
            if (sc > bestScore) { bestScore = sc; bestId = w.id; }
        }
        return bestId;
    }

    // Active Portal Threat Detection: finds closest dangerous enemy portal near bot
    int FindThreateningEnemyPortal(const ActorState& bot, const MatchSnapshot& snap, float maxRange) const {
        if (!cfg.portalCounterplayEnabled || snap.portals.empty()) return -1;
        int bestIdx = -1;
        float bestScore = -1e9f;
        const float maxRSq = maxRange * maxRange;
        for (int i = 0; i < (int)snap.portals.size(); ++i) {
            const auto& p = snap.portals[i];
            if (p.wallId < 0 || p.wallId >= (int)graph.walls.size()) continue;
            bool isEnemyPortal = snap.isFFA ? (!p.ownerIsBot || DistSq3(bot.pos, p.pos) > 40000.0f)
                                            : (p.team >= 0 && p.team != bot.team);
            if (!isEnemyPortal) continue;
            float dSq = DistSq3(bot.pos, p.pos);
            if (dSq > maxRSq || dSq < 9000.0f) continue;
            float d = std::sqrt(dSq);
            float sc = (1.0f - d / maxRange) * 3.2f + (p.isLinked ? 1.8f : 0.4f);
            // Enemy portal behind/beside bot is extra threatening!
            Vec3 toPortal = Normalize3(p.pos - bot.pos);
            float frontDot = Dot3(toPortal, bot.look);
            if (frontDot < 0.1f) sc += 0.8f;
            if (sc > bestScore) { bestScore = sc; bestIdx = i; }
        }
        return bestIdx;
    }

    // Helper: pick best portal play (Escape / Flank / Peek / Shortcut) blended with Human Playbook
    void EvaluatePortalPlayForBot(
        const ActorState& bot, int lod, int nearestEnemyIdx, float distEnemy,
        const Vec3* overrideTargetPos, bool shieldBreakEscape, bool teammateFlankBoost,
        const MatchSnapshot& snap, double nowTime, BotOrder& ord
    ) const {
        if (!cfg.portalGraphEnabled || !hasGraph || graph.walls.size() < 2) return;

        float entryMaxDist = (lod == LOD_HOT) ? 1800.0f : 1500.0f;
        int entryId = FindBestEntryWall(bot.pos, bot.team, nowTime, entryMaxDist);
        if (entryId < 0 || entryId >= (int)graph.walls.size()) return;
        const auto& entryW = graph.walls[entryId];
        const float maxEhp = std::max(1.0f, bot.maxHp + bot.maxArmor + std::max(0.0f, bot.bonusHp));
        const float ehpFrac = (bot.hp + bot.armor + bot.bonusHp) / maxEhp;
        const float pbWeight = cfg.playbookEnabled ? cfg.playbookBlendWeight : 0.0f;

        // 1) Low-HP OR Shield-Break Escape Portal
        if (cfg.portalEscapeEnabled && (shieldBreakEscape || ehpFrac <= cfg.escapeHpFraction)
            && nearestEnemyIdx >= 0 && distEnemy <= 2600.0f) {
            const auto& enemy = snap.actors[nearestEnemyIdx];
            int bestExit = -1;
            float bestEsc = -1e9f;
            for (int wId : graph.escapeWallIds) {
                if (wId == entryId || wId < 0 || wId >= (int)graph.walls.size()) continue;
                const auto& w = graph.walls[wId];
                if (!w.validForAI) continue;
                auto itCd = teamWallCooldown.find(MakeTeamWallKey(bot.team, wId));
                if (itCd != teamWallCooldown.end() && itCd->second > nowTime) continue;
                float dEnemy = Dist3(w.pos, enemy.pos);
                if (dEnemy < 1550.0f) continue;
                float sc = w.escapeScore + (dEnemy / 1000.0f) * 1.5f + playbook.GetPairBonus(entryId, wId, pbWeight) * 0.5f;
                if (sc > bestEsc) { bestEsc = sc; bestExit = wId; }
            }
            if (bestExit >= 0) {
                const auto& exW = graph.walls[bestExit];
                ord.fsmState = STATE_PORTAL_ESCAPE;
                ord.entryWallId = entryId;
                ord.exitWallId = bestExit;
                ord.goalBeyond = exW.pos + exW.normal * 180.0f;
                ord.focusPos = exW.pos;
                ord.hasFocus = true;
                ord.score = bestEsc + (shieldBreakEscape ? 14.0f : 10.0f);
                return;
            }
        }

        const Vec3 enemyPos = (nearestEnemyIdx >= 0) ? snap.actors[nearestEnemyIdx].pos
                            : (overrideTargetPos ? *overrideTargetPos : Vec3{});
        const Vec3 enemyLook = (nearestEnemyIdx >= 0) ? snap.actors[nearestEnemyIdx].look : Vec3{ 1.0f, 0.0f, 0.0f };
        const bool hasEnemyPos = (nearestEnemyIdx >= 0 || overrideTargetPos != nullptr);

        // 2) Portal Flank (boosted by Human Playbook + Anti-Conga-Line Teammate Flank + CQC weapons)
        if (lod <= LOD_WARM && hasEnemyPos && cfg.portalAggression > 0.15f) {
            int bestFlank = -1;
            float bestFlankScore = -1e9f;
            float weaponFlankBias = (bot.weaponClass == WEAPON_CQC) ? 0.95f
                                  : ((bot.weaponClass == WEAPON_PRECISION) ? -0.35f : 0.0f);
            float teamFlankBonus = teammateFlankBoost ? 1.85f : 0.0f;

            auto evalExit = [&](int wId) {
                if (wId == entryId || wId < 0 || wId >= (int)graph.walls.size()) return;
                const auto& w = graph.walls[wId];
                if (!w.validForAI) return;
                auto itCd = teamWallCooldown.find(MakeTeamWallKey(bot.team, wId));
                if (itCd != teamWallCooldown.end() && itCd->second > nowTime) return;
                float dEnemy = Dist3(w.pos, enemyPos);
                if (dEnemy < 350.0f || dEnemy > 3000.0f) return;
                Vec3 enemyToWall = Normalize3(w.pos - enemyPos);
                float behindFactor = -Dot3(enemyToWall, enemyLook);
                Vec3 wallToEnemy = Normalize3(enemyPos - w.pos);
                float wallFacesEnemy = Dot3(wallToEnemy, w.normal);
                if (w.doubleSided) wallFacesEnemy = std::fabs(wallFacesEnemy);
                if (wallFacesEnemy < 0.15f) return;
                float pbBonus = playbook.GetPairBonus(entryId, wId, pbWeight);
                float sc = behindFactor * 3.0f + wallFacesEnemy * 2.0f + (1.0f - dEnemy / 3100.0f) * 2.2f
                         + (w.isHighground ? 1.0f : 0.0f) + weaponFlankBias + teamFlankBonus + pbBonus;
                if (sc > bestFlankScore) { bestFlankScore = sc; bestFlank = wId; }
            };
            for (int wId : entryW.flankTargets) evalExit(wId);
            for (int wId : graph.objectiveWallIds) evalExit(wId);
            if (pbWeight > 0.001f) {
                auto itPb = playbook.byEntry.find(entryId);
                if (itPb != playbook.byEntry.end()) {
                    for (const auto& pr : itPb->second) evalExit(pr.first);
                }
            }

            float threshold = 2.6f - cfg.portalAggression * 1.15f;
            if (bestFlank >= 0 && bestFlankScore > threshold) {
                const auto& exW = graph.walls[bestFlank];
                ord.fsmState = STATE_PORTAL_FLANK;
                ord.entryWallId = entryId;
                ord.exitWallId = bestFlank;
                ord.goalBeyond = exW.pos + exW.normal * 180.0f;
                ord.focusPos = enemyPos;
                ord.hasFocus = true;
                ord.score = bestFlankScore;
                return;
            }
        }

        // 3) High-Ground Portal Peek (boosted for Precision/Power weapons & Playbook pairs)
        if (cfg.portalPeekEnabled && lod <= LOD_WARM && hasEnemyPos && distEnemy >= 750.0f) {
            int bestPeek = -1;
            float bestPeekScore = -1e9f;
            float weaponPeekBias = (bot.weaponClass == WEAPON_PRECISION) ? 1.60f
                                 : ((bot.weaponClass == WEAPON_POWER_SPLASH) ? 1.35f
                                 : ((bot.weaponClass == WEAPON_CQC) ? -0.90f : 0.0f));
            auto evalPeek = [&](int wId) {
                if (wId == entryId || wId < 0 || wId >= (int)graph.walls.size()) return;
                const auto& w = graph.walls[wId];
                if (!w.validForAI) return;
                auto itCd = teamWallCooldown.find(MakeTeamWallKey(bot.team, wId));
                if (itCd != teamWallCooldown.end() && itCd->second > nowTime) return;
                float dEnemy = Dist3(w.pos, enemyPos);
                if (dEnemy < 620.0f || dEnemy > 4000.0f) return;
                Vec3 dirToEnemy = Normalize3(enemyPos - w.pos);
                float facing = Dot3(dirToEnemy, w.normal);
                if (w.doubleSided) facing = std::fabs(facing);
                if (facing < 0.32f) return;
                float elevAdv = std::clamp((w.pos.z - enemyPos.z) / 250.0f, -0.5f, 2.5f);
                float pbBonus = playbook.GetPairBonus(entryId, wId, pbWeight);
                float sc = w.peekScore * 0.5f + facing * 2.5f + elevAdv * 1.8f + weaponPeekBias + pbBonus;
                if (sc > bestPeekScore) { bestPeekScore = sc; bestPeek = wId; }
            };
            for (int wId : graph.peekWallIds) evalPeek(wId);
            if (pbWeight > 0.001f) {
                auto itPb = playbook.byEntry.find(entryId);
                if (itPb != playbook.byEntry.end()) {
                    for (const auto& pr : itPb->second) evalPeek(pr.first);
                }
            }
            if (bestPeek >= 0 && bestPeekScore > 2.35f) {
                const auto& exW = graph.walls[bestPeek];
                ord.fsmState = STATE_PORTAL_PEEK;
                ord.entryWallId = entryId;
                ord.exitWallId = bestPeek;
                ord.goalBeyond = exW.pos + exW.normal * 160.0f;
                ord.focusPos = enemyPos;
                ord.hasFocus = true;
                ord.score = bestPeekScore;
                return;
            }
        }

        // 4) Cross-Map Shortcut toward Objective, Playbook Rotation, or Distant Combat
        if (cfg.portalShortcutEnabled) {
            Vec3 targetPos = graph.mapCentroid;
            bool hasTarget = false;
            if (!snap.objectives.empty()) { targetPos = snap.objectives[0].pos; hasTarget = true; }
            else if (hasEnemyPos && distEnemy >= 2300.0f) { targetPos = enemyPos; hasTarget = true; }
            if (hasTarget) {
                float curDist = Dist3(bot.pos, targetPos);
                if (curDist >= 2100.0f) {
                    int bestShort = -1;
                    float bestGain = 650.0f;
                    auto evalShort = [&](int wId) {
                        if (wId == entryId || wId < 0 || wId >= (int)graph.walls.size()) return;
                        const auto& w = graph.walls[wId];
                        if (!w.validForAI) return;
                        auto itCd = teamWallCooldown.find(MakeTeamWallKey(bot.team, wId));
                        if (itCd != teamWallCooldown.end() && itCd->second > nowTime) return;
                        float newDist = Dist3(w.pos, targetPos);
                        float gain = (curDist - newDist) + playbook.GetPairBonus(entryId, wId, pbWeight) * 260.0f;
                        if (gain > bestGain) { bestGain = gain; bestShort = wId; }
                    };
                    for (int wId : entryW.shortcuts) evalShort(wId);
                    if (pbWeight > 0.001f) {
                        auto itPb = playbook.byEntry.find(entryId);
                        if (itPb != playbook.byEntry.end()) {
                            for (const auto& pr : itPb->second) evalShort(pr.first);
                        }
                    }
                    if (bestShort >= 0) {
                        const auto& exW = graph.walls[bestShort];
                        ord.fsmState = STATE_PORTAL_SHORTCUT;
                        ord.entryWallId = entryId;
                        ord.exitWallId = bestShort;
                        ord.goalBeyond = exW.pos + exW.normal * 180.0f;
                        ord.focusPos = targetPos;
                        ord.hasFocus = false;
                        ord.score = bestGain / 1000.0f;
                    }
                }
            }
        }
    }

    // ------------------------------------------------------------------------
    // Main Multithreaded Tick Evaluation (Hybrid & Custom C++ Modes)
    // ------------------------------------------------------------------------

    void ProcessSnapshot() {
        MatchSnapshot snap;
        if (!ParseSnapshot(snap)) return;

        auto t0 = std::chrono::steady_clock::now();

        if (lastMatchTime > 0.0 && snap.matchTime + 2.0 < lastMatchTime) {
            ResetMatchState();
        }
        lastMatchTime = snap.matchTime;
        matchDurationSec = std::max(matchDurationSec, snap.matchTime);
        const double nowTime = snap.matchTime;
        lastLivePortalCount = (int)snap.portals.size();

        // Ingest fresh budgeted LOS results from GameThread
        for (const auto& lf : snap.losResults) {
            losCache[MakeLosKey(lf.botKey, lf.enemyKey)] = { lf.visible, nowTime };
        }

        // Update 4.5s rolling window of recent deaths for Trade-Fragging
        for (const auto& d : snap.deaths) {
            activeRecentDeaths.push_back(d);
        }
        activeRecentDeaths.erase(
            std::remove_if(activeRecentDeaths.begin(), activeRecentDeaths.end(),
                [nowTime](const RecentDeathEvent& d) { return (nowTime - d.timestamp) > 4.5; }),
            activeRecentDeaths.end()
        );

        // Partition humans & bots
        std::vector<int> humanIndices, botIndices;
        humanIndices.reserve(snap.actors.size());
        botIndices.reserve(snap.actors.size());
        for (int i = 0; i < (int)snap.actors.size(); ++i) {
            if (snap.actors[i].isBot) botIndices.push_back(i);
            else humanIndices.push_back(i);
        }

        const int numBots = (int)botIndices.size();
        lastBotCount = numBots;
        lastHumanCount = (int)humanIndices.size();

        // Ensure persistent memory slots exist before parallel phase (thread-safe!)
        std::vector<BotPersistentMemory*> botMemPtrs((size_t)numBots, nullptr);
        for (int b = 0; b < numBots; ++b) {
            auto& mem = botMem[snap.actors[botIndices[b]].key];
            mem.lastSeenTime = nowTime;
            botMemPtrs[b] = &mem;
        }

        auto isEnemy = [&](const ActorState& a, const ActorState& b) -> bool {
            if (!b.alive) return false;
            if (snap.isFFA) return a.key != b.key;
            return a.team != b.team;
        };

        // Step 1: Human-Relevance AI-LOD, Target Scoring, Trade-Fragging & Anti-Conga-Line Assignment
        struct BotRel {
            int botSlot = 0;
            int actorIdx = 0;
            float distHuman = 1e9f;
            float distEnemy = 1e9f;
            int nearestEnemyIdx = -1;
            bool hasFreshLos = false;
            bool losVisible = false;
            bool isSecondaryFlanker = false;
            Vec3 primaryTeammateApproach{};
            bool hasTradeDeath = false;
            Vec3 tradeDeathPos{};
            int lod = LOD_COLD;
        };
        std::vector<BotRel> rels((size_t)numBots);

        // Track first frontal engager per (team, enemyKey) for anti-conga-line flanking
        struct EngagerInfo {
            std::string botKey;
            Vec3 approachDir{};
        };
        std::unordered_map<uint64_t, EngagerInfo> frontalEngagers;

        for (int b = 0; b < numBots; ++b) {
            int aIdx = botIndices[b];
            const auto& bot = snap.actors[aIdx];
            BotRel r;
            r.botSlot = b;
            r.actorIdx = aIdx;

            if (bot.alive) {
                for (int hIdx : humanIndices) {
                    const auto& hum = snap.actors[hIdx];
                    if (!hum.alive) continue;
                    float d = Dist3(bot.pos, hum.pos);
                    if (d < r.distHuman) r.distHuman = d;
                }

                // Check recent friendly death nearby for 4.5s Trade-Fragging
                std::string tradeKillerKey;
                if (!snap.isFFA) {
                    float bestDeathDist = 2200.0f;
                    for (const auto& de : activeRecentDeaths) {
                        if (de.team == bot.team) {
                            float dd = Dist3(bot.pos, de.pos);
                            if (dd < bestDeathDist) {
                                bestDeathDist = dd;
                                r.hasTradeDeath = true;
                                r.tradeDeathPos = de.pos;
                                tradeKillerKey = de.killerKey;
                            }
                        }
                    }
                }

                const BotPersistentMemory& memPrev = *botMemPtrs[b];
                float bestTargetScore = -1e9f;
                for (int j = 0; j < (int)snap.actors.size(); ++j) {
                    if (j == aIdx) continue;
                    const auto& other = snap.actors[j];
                    if (!isEnemy(bot, other)) continue;
                    float d = Dist3(bot.pos, other.pos);
                    float oMaxEhp = std::max(1.0f, other.maxHp + other.maxArmor);
                    float oHpFrac = std::clamp((other.hp + other.armor) / oMaxEhp, 0.0f, 1.0f);

                    float sc = -(d / 950.0f);
                    if (d < 650.0f) sc += 3.0f;
                    if (oHpFrac < 0.50f && d < 2600.0f) sc += (1.0f - oHpFrac) * 2.1f;
                    bool hasVis = false;
                    auto itL = losCache.find(MakeLosKey(bot.key, other.key));
                    if (itL != losCache.end() && (nowTime - itL->second.second) <= 0.75 && itL->second.first) {
                        hasVis = true;
                        sc += 1.6f;
                    }
                    if (!other.isBot) {
                        if (d < 3800.0f) sc += cfg.humanFocusWeight * 1.45f;
                        if (hasVis && d < 3200.0f) sc += cfg.humanFocusWeight * 1.65f;
                        if (d < 1600.0f) sc += cfg.humanFocusWeight * 1.25f;
                    }
                    if (!tradeKillerKey.empty() && other.key == tradeKillerKey && d < 3000.0f) {
                        sc += 2.4f; // Trade-frag priority!
                    }
                    if (!memPrev.lastTargetKey.empty() && other.key == memPrev.lastTargetKey && d < 2500.0f) {
                        sc += 0.85f;
                    }
                    if (sc > bestTargetScore) {
                        bestTargetScore = sc;
                        r.distEnemy = d;
                        r.nearestEnemyIdx = j;
                    }
                }
                if (r.nearestEnemyIdx >= 0) {
                    const auto& enemy = snap.actors[r.nearestEnemyIdx];
                    auto itL = losCache.find(MakeLosKey(bot.key, enemy.key));
                    if (itL != losCache.end() && (nowTime - itL->second.second) <= 0.75) {
                        r.hasFreshLos = true;
                        r.losVisible = itL->second.first;
                    }
                    // Register/check Anti-Conga-Line frontal engager
                    if (!snap.isFFA && r.distEnemy < 2600.0f) {
                        const uint64_t teKey = MakeTeamEnemyKey(bot.team, enemy.key);
                        auto itE = frontalEngagers.find(teKey);
                        if (itE == frontalEngagers.end()) {
                            frontalEngagers[teKey] = { bot.key, Normalize3(enemy.pos - bot.pos) };
                        } else if (itE->second.botKey != bot.key) {
                            r.isSecondaryFlanker = true;
                            r.primaryTeammateApproach = itE->second.approachDir;
                        }
                    }
                }
            }
            rels[b] = r;
        }

        std::vector<int> ranked(numBots);
        for (int b = 0; b < numBots; ++b) ranked[b] = b;
        std::sort(ranked.begin(), ranked.end(), [&](int a, int b) {
            float sa = std::min(rels[a].distHuman, rels[a].distEnemy * 1.35f);
            float sb = std::min(rels[b].distHuman, rels[b].distEnemy * 1.35f);
            return sa < sb;
        });

        int hotCnt = 0, warmCnt = 0, coldCnt = 0;
        const bool isLargeLobby = (numBots >= 14);
        const int effectiveMaxHot = isLargeLobby ? std::min(cfg.maxHotBots, 6) : cfg.maxHotBots;
        std::vector<int> hotSlots, warmSlots;
        for (int slot : ranked) {
            auto& r = rels[slot];
            const auto& bot = snap.actors[r.actorIdx];
            if (!bot.alive) { r.lod = LOD_COLD; ++coldCnt; continue; }
            if (!cfg.aiLodEnabled) { r.lod = LOD_HOT; ++hotCnt; hotSlots.push_back(slot); continue; }
            bool nearHuman = (r.distHuman <= cfg.hotRadius);
            bool closeFight = (r.distEnemy <= 1250.0f);
            if ((nearHuman || closeFight) && hotCnt < effectiveMaxHot) {
                r.lod = LOD_HOT; ++hotCnt; hotSlots.push_back(slot);
            } else if (r.distHuman <= cfg.warmRadius || r.distEnemy <= 2800.0f) {
                r.lod = LOD_WARM; ++warmCnt; warmSlots.push_back(slot);
            } else {
                r.lod = LOD_COLD; ++coldCnt;
            }
        }
        lastHotCount = hotCnt;
        lastWarmCount = warmCnt;
        lastColdCount = coldCnt;

        // Step 2: Select <= K Budgeted LOS Trace Candidates (strictly Hot-Tier prioritized)
        std::vector<LosRequest> losReqs;
        if ((cfg.brainMode == MODE_CUSTOM_CPP || cfg.brainMode == MODE_HYBRID) && cfg.losBudgetPerTick > 0) {
            std::vector<int> candidateSlots;
            candidateSlots.insert(candidateSlots.end(), hotSlots.begin(), hotSlots.end());
            if ((int)candidateSlots.size() < cfg.losBudgetPerTick) {
                candidateSlots.insert(candidateSlots.end(), warmSlots.begin(), warmSlots.end());
            }
            const int nCand = (int)candidateSlots.size();
            if (nCand > 0) {
                int budget = std::min(cfg.losBudgetPerTick, nCand);
                for (int i = 0; i < budget; ++i) {
                    int slot = candidateSlots[(losRoundRobinCursor + i) % nCand];
                    const auto& r = rels[slot];
                    if (r.nearestEnemyIdx < 0) continue;
                    const auto& bot = snap.actors[r.actorIdx];
                    const auto& enemy = snap.actors[r.nearestEnemyIdx];
                    LosRequest lr;
                    lr.botKey = bot.key;
                    lr.enemyKey = enemy.key;
                    lr.botEye = { bot.pos.x, bot.pos.y, bot.pos.z + 64.0f };
                    lr.enemyEye = { enemy.pos.x, enemy.pos.y, enemy.pos.z + 52.0f };
                    losReqs.push_back(std::move(lr));
                }
                losRoundRobinCursor = (losRoundRobinCursor + budget) % nCand;
                totalLosRequests += (uint64_t)losReqs.size();
            }
        }

        // Step 3: Parallel Bot Brain Evaluation (Hybrid OR Full Custom C++ FSM)
        std::vector<BotOrder> orders((size_t)numBots);
        std::atomic<uint32_t> unstuckTriggeredThisTick{ 0 };
        std::atomic<uint32_t> portalClosesThisTick{ 0 };
        std::atomic<uint32_t> shieldEscapesThisTick{ 0 };

        auto evalBot = [&](int b) {
            const auto& r = rels[b];
            const auto& bot = snap.actors[r.actorIdx];
            BotPersistentMemory& mem = *botMemPtrs[b];
            BotOrder ord;
            ord.botKey = bot.key;
            ord.lodTier = r.lod;
            ord.fsmState = STATE_NONE;
            ord.moveCadenceMs = (r.lod == LOD_HOT) ? cfg.hotMoveCadenceMs
                              : ((r.lod == LOD_WARM) ? cfg.warmMoveCadenceMs : cfg.coldMoveCadenceMs);

            if (!bot.alive || cfg.brainMode == MODE_VANILLA) {
                mem.activeEntryWallId = -1;
                mem.activeExitWallId = -1;
                mem.portalStep = 0;
                mem.prevArmor = bot.armor;
                mem.prevBonusHp = bot.bonusHp;
                orders[b] = std::move(ord);
                return;
            }

            // Track EHP, Armor/Shield-Break & Rapid-EHP-Loss (>35% EHP in <=0.75s)
            const float curEhp = bot.hp + bot.armor + bot.bonusHp;
            const float maxEhp = std::max(1.0f, bot.maxHp + bot.maxArmor + std::max(0.0f, bot.bonusHp));
            const float ehpFrac = curEhp / maxEhp;

            if (mem.ehpWindowTime < 0.0 || (nowTime - mem.ehpWindowTime) > 0.75 || curEhp > mem.ehpWindowVal) {
                mem.ehpWindowVal = curEhp;
                mem.ehpWindowTime = nowTime;
            }
            bool armorBroke = (mem.prevArmor > 1.0f && bot.armor <= 0.5f)
                           || (mem.prevBonusHp > 1.0f && bot.bonusHp <= 0.5f);
            bool rapidDrop = ((mem.ehpWindowVal - curEhp) / maxEhp >= 0.35f) && (ehpFrac <= 0.65f);
            bool enemyThreat = (r.nearestEnemyIdx >= 0 && r.distEnemy < 2600.0f);
            bool shieldBreakNow = (armorBroke || rapidDrop) && enemyThreat && ((nowTime - mem.lastEscapeEventTime) >= 6.0);
            mem.prevArmor = bot.armor;
            mem.prevBonusHp = bot.bonusHp;

            // Update 5.0s Short-Term Enemy Memory whenever enemy is visible or very close
            if (r.nearestEnemyIdx >= 0 && ((r.hasFreshLos && r.losVisible) || r.distEnemy < 1050.0f)) {
                const auto& enemy = snap.actors[r.nearestEnemyIdx];
                mem.memEnemyKey = enemy.key;
                mem.memEnemyPos = enemy.pos;
                mem.memEnemyVel = enemy.vel;
                mem.memEnemyTime = nowTime;
            }
            bool hasRecentMemory = (!mem.memEnemyKey.empty() && (nowTime - mem.memEnemyTime) <= 5.0);
            Vec3 memPredPos = mem.memEnemyPos + mem.memEnemyVel * 0.40f;

            // ---- MODE_HYBRID (Pro Tactical Director + Native 1047 Combat/Portals) ----
            if (cfg.brainMode == MODE_HYBRID) {
                if ((ehpFrac <= cfg.escapeHpFraction || shieldBreakNow) && enemyThreat) {
                    mem.evadeMode = true;
                } else if (ehpFrac >= 0.72f || !enemyThreat) {
                    mem.evadeMode = false;
                }

                // Active Enemy Portal Counterplay (when not in immediate point-blank gunfight)
                if (cfg.portalCounterplayEnabled && !mem.evadeMode && nowTime >= mem.nextPortalCloseTime
                    && (r.nearestEnemyIdx < 0 || r.distEnemy > 650.0f)) {
                    int epIdx = FindThreateningEnemyPortal(bot, snap, 1800.0f);
                    if (epIdx >= 0) {
                        const auto& ep = snap.portals[epIdx];
                        ord.fsmState = STATE_PORTAL_CLOSE;
                        ord.entryWallId = ep.wallId;
                        ord.focusPos = ep.pos;
                        ord.hasFocus = true;
                        ord.portalCmd = 3;
                        ord.engageAction = 4; // CLOSE_PORTAL
                        mem.nextPortalCloseTime = nowTime + 5.0;
                        portalClosesThisTick.fetch_add(1, std::memory_order_relaxed);
                        orders[b] = std::move(ord);
                        return;
                    }
                }

                if (r.nearestEnemyIdx >= 0) {
                    const auto& enemy = snap.actors[r.nearestEnemyIdx];
                    mem.lastTargetKey = enemy.key;
                    ord.targetKey = enemy.key;

                    if (mem.evadeMode) {
                        ord.desiredRole = 3;   // EAIF1047CombatRoles::Evade
                        ord.engageAction = 3;  // LOW_HP_EVADE
                        Vec3 awayDir = Normalize3(bot.pos - enemy.pos);
                        Vec3 sideDir = Normalize3({ -awayDir.y, awayDir.x, 0.0f });
                        float sideSign = ((HashString32(bot.key) & 1u) ? 1.0f : -1.0f);
                        ord.moveTarget = bot.pos + awayDir * 950.0f + sideDir * (350.0f * sideSign);
                        ord.hasMoveTarget = true;

                        if (cfg.portalGraphEnabled && cfg.portalEscapeEnabled && hasGraph) {
                            EvaluatePortalPlayForBot(bot, r.lod, r.nearestEnemyIdx, r.distEnemy, nullptr,
                                shieldBreakNow, false, snap, nowTime, ord);
                            if (ord.fsmState == STATE_PORTAL_ESCAPE && shieldBreakNow) {
                                ord.shieldEscapeEvent = true;
                                mem.lastEscapeEventTime = nowTime;
                                shieldEscapesThisTick.fetch_add(1, std::memory_order_relaxed);
                            }
                        }
                    } else {
                        ord.desiredRole = 0; // SearchAndDestroy
                        bool inActiveDuel = (r.hasFreshLos && r.losVisible && r.distEnemy <= 3400.0f)
                                         || (r.distEnemy <= 1150.0f);
                        if (inActiveDuel) {
                            ord.engageAction = 2; // DUEL_LOCK
                            ord.hasFocus = false;
                        } else {
                            ord.engageAction = 1; // HUNT_FOCUS
                            // Anti-conga-line flanking offset when teammate already engages target frontally
                            Vec3 movePt = enemy.pos + enemy.vel * 0.35f;
                            if (r.isSecondaryFlanker) {
                                Vec3 perp = Normalize3({ -r.primaryTeammateApproach.y, r.primaryTeammateApproach.x, 0.0f });
                                float fSign = ((HashString32(bot.key) & 1u) ? 1.0f : -1.0f);
                                movePt = enemy.pos + perp * (520.0f * fSign);
                            } else if (r.hasTradeDeath) {
                                movePt = r.tradeDeathPos;
                            } else if (hasRecentMemory) {
                                movePt = memPredPos;
                            }
                            ord.moveTarget = movePt;
                            ord.hasMoveTarget = true;
                            ord.hasFocus = false;

                            if (mem.nextPortalPlayTime <= nowTime && cfg.portalGraphEnabled && hasGraph
                                && r.distEnemy >= 1050.0f && (!isLargeLobby || r.lod == LOD_HOT)) {
                                EvaluatePortalPlayForBot(bot, r.lod, r.nearestEnemyIdx, r.distEnemy,
                                    hasRecentMemory ? &memPredPos : nullptr, false, r.isSecondaryFlanker, snap, nowTime, ord);
                            }
                        }
                    }
                } else {
                    ord.desiredRole = 0;
                    ord.engageAction = 0;
                    if (hasRecentMemory) {
                        ord.moveTarget = memPredPos;
                        ord.hasMoveTarget = true;
                    } else if (r.hasTradeDeath) {
                        ord.moveTarget = r.tradeDeathPos;
                        ord.hasMoveTarget = true;
                    }
                    if (mem.nextPortalPlayTime <= nowTime && cfg.portalGraphEnabled && hasGraph) {
                        EvaluatePortalPlayForBot(bot, r.lod, -1, 3000.0f,
                            hasRecentMemory ? &memPredPos : nullptr, false, false, snap, nowTime, ord);
                    }
                }

                orders[b] = std::move(ord);
                return;
            }

            // ---- MODE_CUSTOM_CPP (Full Utility-AI / FSM Brain) ----
            const uint32_t botSeed = HashString32(bot.key);
            if (!mem.hasAimInit) {
                DirToYawPitch(bot.look, mem.curAimYaw, mem.curAimPitch);
                mem.hasAimInit = true;
                mem.lastMoveCheckPos = bot.pos;
                mem.lastMoveProgressTime = nowTime;
                mem.strafeSign = (botSeed & 1u) ? 1 : -1;
            }

            // A) Unstuck Watchdog (> unstuckTimeoutSec stationary)
            if (Dist2D(bot.pos, mem.lastMoveCheckPos) >= 48.0f) {
                mem.lastMoveCheckPos = bot.pos;
                mem.lastMoveProgressTime = nowTime;
            } else if (mem.unstuckUntil <= nowTime
                       && (nowTime - mem.lastMoveProgressTime) >= cfg.unstuckTimeoutSec
                       && mem.fsmState != STATE_OBJECTIVE_DEFEND) {
                mem.unstuckUntil = nowTime + 1.15;
                mem.unstuckDir = -mem.unstuckDir;
                if (mem.unstuckDir == 0) mem.unstuckDir = 1;
                mem.lastMoveProgressTime = nowTime;
                mem.activeEntryWallId = -1;
                mem.portalStep = 0;
                if (!graph.spawns.empty()) {
                    mem.patrolIdx = (int)((botSeed + (uint32_t)(nowTime * 7.0)) % graph.spawns.size());
                }
                unstuckTriggeredThisTick.fetch_add(1, std::memory_order_relaxed);
            }

            if (mem.unstuckUntil > nowTime) {
                ord.fsmState = STATE_UNSTUCK_RECOVERY;
                Vec3 rightVec = Normalize3({ -bot.look.y, bot.look.x, 0.0f });
                Vec3 escapeMove = bot.pos + rightVec * (380.0f * (float)mem.unstuckDir) - bot.look * 220.0f;
                ord.moveTarget = escapeMove;
                ord.hasMoveTarget = true;
                ord.jump = true;
                ord.strafeX = (float)mem.unstuckDir;
                ord.strafeY = -0.5f;
                ord.moveCadenceMs = 150;
                float ty, tp;
                DirToYawPitch(escapeMove - bot.pos, ty, tp);
                mem.curAimYaw = LerpAngleDeg(mem.curAimYaw, ty, 0.35f);
                mem.curAimPitch = LerpAngleDeg(mem.curAimPitch, 0.0f, 0.35f);
                ord.aimYaw = mem.curAimYaw;
                ord.aimPitch = mem.curAimPitch;
                ord.hasAim = true;
                mem.fsmState = STATE_UNSTUCK_RECOVERY;
                orders[b] = std::move(ord);
                return;
            }

            // B) Continue an in-progress 2-step Portal Maneuver
            if (mem.activeEntryWallId >= 0 && mem.activeExitWallId >= 0
                && mem.activeEntryWallId < (int)graph.walls.size()
                && mem.activeExitWallId < (int)graph.walls.size()) {
                const auto& entryW = graph.walls[mem.activeEntryWallId];
                const auto& exitW = graph.walls[mem.activeExitWallId];
                double stepElapsed = nowTime - mem.portalStepStart;
                bool teleportedNearExit = (Dist3(bot.pos, exitW.pos) < 420.0f);

                if (teleportedNearExit || stepElapsed > 3.0) {
                    mem.activeEntryWallId = -1;
                    mem.activeExitWallId = -1;
                    mem.portalStep = 0;
                } else {
                    ord.fsmState = mem.fsmState;
                    ord.entryWallId = mem.activeEntryWallId;
                    ord.exitWallId = mem.activeExitWallId;
                    ord.goalBeyond = mem.portalGoalBeyond;
                    ord.focusPos = mem.portalFocusPos;
                    ord.hasFocus = true;

                    if (mem.portalStep == 0) {
                        float ty, tp;
                        DirToYawPitch(entryW.pos - Vec3{ bot.pos.x, bot.pos.y, bot.pos.z + 60.0f }, ty, tp);
                        mem.curAimYaw = LerpAngleDeg(mem.curAimYaw, ty, 0.65f);
                        mem.curAimPitch = LerpAngleDeg(mem.curAimPitch, tp, 0.65f);
                        ord.aimYaw = mem.curAimYaw;
                        ord.aimPitch = mem.curAimPitch;
                        ord.hasAim = true;
                        ord.moveTarget = entryW.pos + entryW.normal * 220.0f;
                        ord.hasMoveTarget = true;
                        if (std::fabs(NormalizeAngleDeg(ty - mem.curAimYaw)) < 18.0f || stepElapsed > 0.35) {
                            ord.portalCmd = 1; // LeftPortal
                            mem.portalStep = 1;
                            mem.portalStepStart = nowTime;
                        }
                    } else if (mem.portalStep == 1) {
                        float ty, tp;
                        DirToYawPitch(exitW.pos - Vec3{ bot.pos.x, bot.pos.y, bot.pos.z + 60.0f }, ty, tp);
                        mem.curAimYaw = LerpAngleDeg(mem.curAimYaw, ty, 0.65f);
                        mem.curAimPitch = LerpAngleDeg(mem.curAimPitch, tp, 0.65f);
                        ord.aimYaw = mem.curAimYaw;
                        ord.aimPitch = mem.curAimPitch;
                        ord.hasAim = true;
                        ord.moveTarget = entryW.pos + entryW.normal * 160.0f;
                        ord.hasMoveTarget = true;
                        if (std::fabs(NormalizeAngleDeg(ty - mem.curAimYaw)) < 18.0f || stepElapsed > 0.35) {
                            ord.portalCmd = 2; // RightPortal
                            mem.portalStep = 2;
                            mem.portalStepStart = nowTime;
                        }
                    } else {
                        Vec3 walkThrough = entryW.pos - entryW.normal * 90.0f;
                        ord.moveTarget = walkThrough;
                        ord.hasMoveTarget = true;
                        ord.moveCadenceMs = 150;
                        float ty, tp;
                        DirToYawPitch(entryW.pos - bot.pos, ty, tp);
                        mem.curAimYaw = LerpAngleDeg(mem.curAimYaw, ty, 0.45f);
                        mem.curAimPitch = LerpAngleDeg(mem.curAimPitch, 0.0f, 0.45f);
                        ord.aimYaw = mem.curAimYaw;
                        ord.aimPitch = mem.curAimPitch;
                        ord.hasAim = true;
                    }
                    orders[b] = std::move(ord);
                    return;
                }
            }

            // C) Active Enemy Portal Counterplay (STATE_PORTAL_CLOSE)
            if (cfg.portalCounterplayEnabled && ehpFrac > 0.38f && nowTime >= mem.nextPortalCloseTime
                && (r.nearestEnemyIdx < 0 || r.distEnemy > 500.0f)) {
                int epIdx = FindThreateningEnemyPortal(bot, snap, 1850.0f);
                if (epIdx >= 0) {
                    const auto& ep = snap.portals[epIdx];
                    ord.fsmState = STATE_PORTAL_CLOSE;
                    mem.fsmState = STATE_PORTAL_CLOSE;
                    ord.entryWallId = ep.wallId;
                    ord.focusPos = ep.pos;
                    ord.hasFocus = true;
                    float ty, tp;
                    DirToYawPitch(ep.pos - Vec3{ bot.pos.x, bot.pos.y, bot.pos.z + 60.0f }, ty, tp);
                    mem.curAimYaw = LerpAngleDeg(mem.curAimYaw, ty, 0.72f);
                    mem.curAimPitch = LerpAngleDeg(mem.curAimPitch, tp, 0.72f);
                    ord.aimYaw = mem.curAimYaw;
                    ord.aimPitch = mem.curAimPitch;
                    ord.hasAim = true;
                    ord.portalCmd = 3; // Close / Replace enemy portal
                    ord.strafeX = (float)mem.strafeSign * 0.65f;
                    ord.strafeY = -0.25f;
                    mem.nextPortalCloseTime = nowTime + 4.8;
                    portalClosesThisTick.fetch_add(1, std::memory_order_relaxed);
                    orders[b] = std::move(ord);
                    return;
                }
            }

            // D) Reload & Cover State
            if (bot.isReloading || bot.ammo <= 0 || mem.reloadUntil > nowTime) {
                if (bot.ammo <= 0 && mem.reloadUntil <= nowTime) {
                    mem.reloadUntil = nowTime + 1.35;
                    ord.reload = true;
                }
                ord.fsmState = STATE_RELOAD_COVER;
                mem.fsmState = STATE_RELOAD_COVER;
                Vec3 retreatDir = (r.nearestEnemyIdx >= 0)
                    ? Normalize3(bot.pos - snap.actors[r.nearestEnemyIdx].pos)
                    : Vec3{ -bot.look.x, -bot.look.y, 0.0f };
                Vec3 rightVec = Normalize3({ -retreatDir.y, retreatDir.x, 0.0f });
                ord.moveTarget = bot.pos + retreatDir * 420.0f + rightVec * (240.0f * (float)mem.strafeSign);
                ord.hasMoveTarget = true;
                ord.strafeX = (float)mem.strafeSign * 0.7f;
                ord.strafeY = -0.6f;
                if (r.nearestEnemyIdx >= 0) {
                    float ty, tp;
                    DirToYawPitch(snap.actors[r.nearestEnemyIdx].pos - bot.pos, ty, tp);
                    mem.curAimYaw = LerpAngleDeg(mem.curAimYaw, ty, 0.25f);
                    mem.curAimPitch = LerpAngleDeg(mem.curAimPitch, tp, 0.25f);
                    ord.aimYaw = mem.curAimYaw;
                    ord.aimPitch = mem.curAimPitch;
                    ord.hasAim = true;
                }
                orders[b] = std::move(ord);
                return;
            }

            // E) Portal Plays (Shield-Break Escape bypasses normal flank cooldown!)
            if ((shieldBreakNow || mem.nextPortalPlayTime <= nowTime) && cfg.portalGraphEnabled && hasGraph) {
                BotOrder portalCand = ord;
                EvaluatePortalPlayForBot(bot, r.lod, r.nearestEnemyIdx, r.distEnemy,
                    hasRecentMemory ? &memPredPos : nullptr, shieldBreakNow, r.isSecondaryFlanker,
                    snap, nowTime, portalCand);
                if (portalCand.fsmState >= STATE_PORTAL_FLANK && portalCand.fsmState <= STATE_PORTAL_SHORTCUT) {
                    bool okToPortal = (portalCand.fsmState == STATE_PORTAL_ESCAPE)
                                   || (portalCand.fsmState == STATE_PORTAL_SHORTCUT)
                                   || (r.distEnemy >= 520.0f);
                    if (okToPortal) {
                        if (portalCand.fsmState == STATE_PORTAL_ESCAPE && shieldBreakNow) {
                            portalCand.shieldEscapeEvent = true;
                            mem.lastEscapeEventTime = nowTime;
                            shieldEscapesThisTick.fetch_add(1, std::memory_order_relaxed);
                        }
                        orders[b] = std::move(portalCand);
                        return;
                    }
                }
            }

            // F) Weapon-Aware Combat Engagement (`ENGAGE_STRAFE`)
            bool canEngage = false;
            if (r.nearestEnemyIdx >= 0 && r.lod <= LOD_WARM) {
                if (r.hasFreshLos) canEngage = r.losVisible;
                else canEngage = (r.distEnemy <= 1150.0f);
            }

            if (canEngage) {
                const auto& enemy = snap.actors[r.nearestEnemyIdx];
                ord.fsmState = STATE_ENGAGE_STRAFE;
                mem.fsmState = STATE_ENGAGE_STRAFE;

                if (mem.lastTargetKey != enemy.key) {
                    mem.lastTargetKey = enemy.key;
                    mem.targetAcquiredTime = nowTime;
                }

                // Human-like lead + subtle sinusoidal aim sway (fun & fair, NOT aimbot snapping)
                float projSpeed = (bot.weaponClass == WEAPON_POWER_SPLASH) ? 3800.0f : 9500.0f;
                float leadTime = std::clamp(r.distEnemy / projSpeed, 0.0f, 0.28f);
                float aimZOff = (bot.weaponClass == WEAPON_POWER_SPLASH) ? 12.0f : 44.0f; // splash aims lower near feet
                Vec3 aimTarget = {
                    enemy.pos.x + enemy.vel.x * leadTime,
                    enemy.pos.y + enemy.vel.y * leadTime,
                    enemy.pos.z + aimZOff
                };
                Vec3 eyePos = { bot.pos.x, bot.pos.y, bot.pos.z + 60.0f };
                float targetYaw, targetPitch;
                DirToYawPitch(aimTarget - eyePos, targetYaw, targetPitch);

                float phase = (float)(nowTime * 3.7 + (double)(botSeed % 97));
                float swayAmp = (0.9f + (r.distEnemy / 3000.0f) * 1.4f) * (0.45f + cfg.aimSmoothing * 0.55f);
                targetYaw = NormalizeAngleDeg(targetYaw + std::sin(phase) * swayAmp);
                targetPitch = std::clamp(targetPitch + std::cos(phase * 1.3f) * (swayAmp * 0.55f), -75.0f, 75.0f);

                float lodSpeed = (r.lod == LOD_HOT) ? 1.0f : 0.65f;
                float smoothAlpha = std::clamp((1.05f - cfg.aimSmoothing * 0.72f) * lodSpeed, 0.14f, 0.85f);
                mem.curAimYaw = LerpAngleDeg(mem.curAimYaw, targetYaw, smoothAlpha);
                mem.curAimPitch = LerpAngleDeg(mem.curAimPitch, targetPitch, smoothAlpha);
                ord.aimYaw = mem.curAimYaw;
                ord.aimPitch = mem.curAimPitch;
                ord.hasAim = true;

                double reactionSec = (double)cfg.aimReactionMs / 1000.0;
                float aimErr = std::fabs(NormalizeAngleDeg(targetYaw - mem.curAimYaw))
                             + std::fabs(targetPitch - mem.curAimPitch);
                bool reacted = (nowTime - mem.targetAcquiredTime) >= reactionSec;
                float alignTol = (r.distEnemy < 600.0f || bot.weaponClass == WEAPON_CQC) ? 22.0f
                               : ((bot.weaponClass == WEAPON_PRECISION) ? 9.5f : 12.0f);
                bool aligned = (aimErr <= alignTol);

                if (r.distEnemy <= 235.0f && reacted && bot.weaponClass != WEAPON_POWER_SPLASH) {
                    ord.melee = true;
                } else if (reacted && aligned) {
                    if (bot.weaponClass == WEAPON_CQC || r.distEnemy <= 900.0f || cfg.burstControl < 0.2f) {
                        ord.fire = true;
                    } else {
                        double cycle = std::fmod(nowTime + (double)(botSeed % 13) * 0.1, 0.66);
                        ord.fire = (cycle < (0.66 - 0.24 * cfg.burstControl));
                    }
                }

                // Weapon-Aware Spacing & Anti-Conga-Line Strafing
                if (nowTime >= mem.nextStrafeFlipTime) {
                    mem.strafeSign = -mem.strafeSign;
                    double flipDur = 0.50 + (double)((botSeed + (uint32_t)(nowTime * 5.0)) % 7) * 0.10;
                    mem.nextStrafeFlipTime = nowTime + flipDur;
                }

                Vec3 toEnemy = Normalize3(enemy.pos - bot.pos);
                Vec3 rightVec = Normalize3({ -toEnemy.y, toEnemy.x, 0.0f });
                float fwdPush = 0.10f;
                if (bot.weaponClass == WEAPON_CQC) {
                    if (r.distEnemy > 620.0f) fwdPush = 0.90f;
                    else if (r.distEnemy < 220.0f) fwdPush = -0.45f;
                    else fwdPush = 0.45f;
                } else if (bot.weaponClass == WEAPON_PRECISION) {
                    if (r.distEnemy > 2400.0f) fwdPush = 0.55f;
                    else if (r.distEnemy < 950.0f) fwdPush = -0.80f;
                    else fwdPush = -0.10f;
                } else if (bot.weaponClass == WEAPON_POWER_SPLASH) {
                    if (r.distEnemy > 1950.0f) fwdPush = 0.60f;
                    else if (r.distEnemy < 560.0f) fwdPush = -0.90f;
                    else fwdPush = 0.0f;
                } else {
                    if (r.distEnemy > 1550.0f) fwdPush = 0.75f;
                    else if (r.distEnemy < 460.0f) fwdPush = -0.65f;
                    else fwdPush = 0.15f;
                }

                float strafeMag = std::clamp(cfg.strafeIntensity, 0.25f, 1.0f);
                // Secondary teammate flanker biases strafe wider to split the enemy's crosshair
                float flankBias = r.isSecondaryFlanker ? 1.15f : 1.0f;
                ord.strafeX = std::clamp((float)mem.strafeSign * strafeMag * flankBias, -1.0f, 1.0f);
                ord.strafeY = fwdPush;
                ord.moveTarget = bot.pos + rightVec * (340.0f * ord.strafeX) + toEnemy * (380.0f * fwdPush);
                ord.hasMoveTarget = true;

                // Weapon-aware evasive jumps / aggressive slides
                if (r.lod == LOD_HOT && cfg.strafeIntensity >= 0.35f && nowTime >= mem.nextJumpTime) {
                    uint32_t roll = (botSeed + (uint32_t)(nowTime * 10.0)) % 10u;
                    if (bot.weaponClass == WEAPON_CQC && fwdPush > 0.5f && roll < 4u) {
                        ord.crouch = true; // Aggressive CQC slide-in!
                    } else if (bot.weaponClass == WEAPON_POWER_SPLASH && roll < 5u) {
                        ord.jump = true;   // High-angle rocket jump-shot!
                    } else if (roll < 3u) {
                        ord.jump = true;
                    } else if (roll == 3u && r.distEnemy > 600.0f) {
                        ord.crouch = true;
                    }
                    mem.nextJumpTime = nowTime + ((bot.weaponClass == WEAPON_CQC) ? 1.05 : 1.35);
                }

                orders[b] = std::move(ord);
                return;
            }

            // G) Objective Push / Defend
            if (!snap.objectives.empty()) {
                int bestObjIdx = 0;
                float bestObjScore = -1e9f;
                for (int oi = 0; oi < (int)snap.objectives.size(); ++oi) {
                    const auto& ob = snap.objectives[oi];
                    float d = Dist3(bot.pos, ob.pos);
                    bool friendlyOwned = (!snap.isFFA && ob.team == bot.team);
                    float sc = (friendlyOwned ? 1.5f : 3.2f) - (d / 2500.0f) + (float)((botSeed + oi) % 3) * 0.25f;
                    if (sc > bestObjScore) { bestObjScore = sc; bestObjIdx = oi; }
                }
                const auto& obj = snap.objectives[bestObjIdx];
                float dObj = Dist3(bot.pos, obj.pos);
                bool friendlyOwned = (!snap.isFFA && obj.team == bot.team);

                if (friendlyOwned && dObj <= 950.0f) {
                    ord.fsmState = STATE_OBJECTIVE_DEFEND;
                    mem.fsmState = STATE_OBJECTIVE_DEFEND;
                    float ang = (float)((botSeed % 360) * kDegToRad) + (float)(nowTime * 0.25);
                    ord.moveTarget = { obj.pos.x + std::cos(ang) * 420.0f, obj.pos.y + std::sin(ang) * 420.0f, obj.pos.z };
                    ord.hasMoveTarget = true;
                } else {
                    ord.fsmState = STATE_OBJECTIVE_PUSH;
                    mem.fsmState = STATE_OBJECTIVE_PUSH;
                    ord.moveTarget = obj.pos;
                    ord.hasMoveTarget = true;
                }

                Vec3 lookDir = hasRecentMemory ? (memPredPos - bot.pos)
                             : ((r.nearestEnemyIdx >= 0 && r.distEnemy < 2400.0f)
                                ? (snap.actors[r.nearestEnemyIdx].pos - bot.pos)
                                : (ord.moveTarget - bot.pos));
                float ty, tp;
                DirToYawPitch(lookDir, ty, tp);
                float alpha = (r.lod == LOD_HOT) ? 0.45f : ((r.lod == LOD_WARM) ? 0.30f : 0.18f);
                mem.curAimYaw = LerpAngleDeg(mem.curAimYaw, ty, alpha);
                mem.curAimPitch = LerpAngleDeg(mem.curAimPitch, std::clamp(tp, -25.0f, 25.0f), alpha);
                ord.aimYaw = mem.curAimYaw;
                ord.aimPitch = mem.curAimPitch;
                ord.hasAim = true;
                orders[b] = std::move(ord);
                return;
            }

            // H) Roam / Trade-Frag / Short-Term Memory Hunt / Human Playbook Hotspot Patrol
            ord.fsmState = STATE_ROAM_PATROL;
            mem.fsmState = STATE_ROAM_PATROL;

            if (r.hasTradeDeath) {
                ord.moveTarget = r.tradeDeathPos;
                ord.hasMoveTarget = true;
            } else if (hasRecentMemory) {
                // Chase last-known enemy corner instead of instant amnesia!
                ord.moveTarget = memPredPos;
                ord.hasMoveTarget = true;
            } else if (r.nearestEnemyIdx >= 0 && r.lod <= LOD_WARM) {
                Vec3 huntPt = snap.actors[r.nearestEnemyIdx].pos;
                if (r.isSecondaryFlanker) {
                    Vec3 perp = Normalize3({ -r.primaryTeammateApproach.y, r.primaryTeammateApproach.x, 0.0f });
                    float fSign = ((botSeed & 1u) ? 1.0f : -1.0f);
                    huntPt = huntPt + perp * (480.0f * fSign);
                }
                ord.moveTarget = huntPt;
                ord.hasMoveTarget = true;
            } else if (cfg.playbookEnabled && playbook.loaded && !playbook.hotspots.empty() && ((botSeed % 3u) == 0u)) {
                size_t hsIdx = (size_t)((botSeed + (uint32_t)(nowTime * 0.25)) % playbook.hotspots.size());
                ord.moveTarget = playbook.hotspots[hsIdx].pos;
                ord.hasMoveTarget = true;
            } else if (!graph.spawns.empty()) {
                if (mem.patrolIdx < 0 || mem.patrolIdx >= (int)graph.spawns.size()
                    || Dist2D(bot.pos, graph.spawns[mem.patrolIdx].pos) < 320.0f) {
                    mem.patrolIdx = (int)((botSeed + (uint32_t)(nowTime * 1.7) + (uint32_t)b * 3u) % graph.spawns.size());
                }
                ord.moveTarget = graph.spawns[mem.patrolIdx].pos;
                ord.hasMoveTarget = true;
            } else {
                ord.moveTarget = graph.mapCentroid;
                ord.hasMoveTarget = true;
            }

            Vec3 lookVec = hasRecentMemory ? (memPredPos - bot.pos) : (ord.moveTarget - bot.pos);
            float ty, tp;
            DirToYawPitch(lookVec, ty, tp);
            float alpha = (r.lod == LOD_HOT) ? 0.42f : ((r.lod == LOD_WARM) ? 0.26f : 0.16f);
            mem.curAimYaw = LerpAngleDeg(mem.curAimYaw, ty, alpha);
            mem.curAimPitch = LerpAngleDeg(mem.curAimPitch, std::clamp(tp, -22.0f, 22.0f), alpha);
            ord.aimYaw = mem.curAimYaw;
            ord.aimPitch = mem.curAimPitch;
            ord.hasAim = true;
            orders[b] = std::move(ord);
        };

        if (pool && numBots > 4) {
            pool->ParallelFor(numBots, evalBot);
        } else {
            for (int b = 0; b < numBots; ++b) evalBot(b);
        }

        totalUnstuckRecoveries += (uint64_t)unstuckTriggeredThisTick.load(std::memory_order_relaxed);
        totalPortalCloses += (uint64_t)portalClosesThisTick.load(std::memory_order_relaxed);
        totalShieldEscapes += (uint64_t)shieldEscapesThisTick.load(std::memory_order_relaxed);

        // Step 4: Team Anti-Clumping Resolution for Newly Initiated Portal Plays
        std::vector<int> newPortalSlots;
        newPortalSlots.reserve((size_t)numBots);
        for (int b = 0; b < numBots; ++b) {
            auto& ord = orders[b];
            auto& mem = *botMemPtrs[b];
            bool isPortalState = (ord.fsmState >= STATE_PORTAL_FLANK && ord.fsmState <= STATE_PORTAL_SHORTCUT);
            bool isNewPlay = isPortalState && (mem.activeEntryWallId < 0);
            if (isNewPlay) newPortalSlots.push_back(b);
        }
        std::sort(newPortalSlots.begin(), newPortalSlots.end(), [&](int a, int b) {
            return orders[a].score > orders[b].score;
        });

        float scaledPortalCd = cfg.portalFlankCooldownSec * (1.35f - cfg.portalAggression * 0.55f);
        if (isLargeLobby) scaledPortalCd = std::max(scaledPortalCd, 4.5f);
        const double globalWallCdSec = snap.isFFA ? std::max(1.8, (double)cfg.wallTeamCooldownSec * 0.75) : 1.25;
        for (int slot : newPortalSlots) {
            auto& ord = orders[slot];
            auto& mem = *botMemPtrs[slot];
            int team = snap.actors[rels[slot].actorIdx].team;
            uint64_t kEntry = MakeTeamWallKey(team, ord.entryWallId);
            uint64_t kExit = MakeTeamWallKey(team, ord.exitWallId);

            bool busy = (teamWallCooldown.count(kEntry) && teamWallCooldown[kEntry] > nowTime)
                     || (teamWallCooldown.count(kExit) && teamWallCooldown[kExit] > nowTime)
                     || (globalWallCooldown.count(ord.entryWallId) && globalWallCooldown[ord.entryWallId] > nowTime)
                     || (globalWallCooldown.count(ord.exitWallId) && globalWallCooldown[ord.exitWallId] > nowTime);
            if (busy && ord.fsmState != STATE_PORTAL_ESCAPE) {
                ord.fsmState = (cfg.brainMode == MODE_HYBRID) ? STATE_NONE : STATE_ROAM_PATROL;
                ord.entryWallId = -1;
                ord.exitWallId = -1;
                ++totalClumpBlocks;
                continue;
            }

            teamWallCooldown[kEntry] = nowTime + cfg.wallTeamCooldownSec;
            teamWallCooldown[kExit] = nowTime + cfg.wallTeamCooldownSec;
            globalWallCooldown[ord.entryWallId] = nowTime + globalWallCdSec;
            globalWallCooldown[ord.exitWallId] = nowTime + globalWallCdSec;
            mem.nextPortalPlayTime = nowTime + std::max(2.0f, scaledPortalCd);

            if (cfg.brainMode == MODE_CUSTOM_CPP) {
                mem.fsmState = ord.fsmState;
                mem.activeEntryWallId = ord.entryWallId;
                mem.activeExitWallId = ord.exitWallId;
                mem.portalStep = 0;
                mem.portalStepStart = nowTime;
                mem.portalGoalBeyond = ord.goalBeyond;
                mem.portalFocusPos = ord.focusPos;

                const auto& entryW = graph.walls[ord.entryWallId];
                const auto& actor = snap.actors[rels[slot].actorIdx];
                float ty, tp;
                DirToYawPitch(entryW.pos - Vec3{ actor.pos.x, actor.pos.y, actor.pos.z + 60.0f }, ty, tp);
                mem.curAimYaw = ty;
                mem.curAimPitch = tp;
                ord.aimYaw = ty;
                ord.aimPitch = tp;
                ord.hasAim = true;
                ord.moveTarget = entryW.pos + entryW.normal * 200.0f;
                ord.hasMoveTarget = true;
                ord.portalCmd = 1;
            }

            switch (ord.fsmState) {
                case STATE_PORTAL_FLANK:    ++totalFlanks; break;
                case STATE_PORTAL_PEEK:     ++totalPeeks; break;
                case STATE_PORTAL_ESCAPE:   ++totalEscapes; break;
                case STATE_PORTAL_SHORTCUT: ++totalShortcuts; break;
                default: break;
            }
        }

        auto t1 = std::chrono::steady_clock::now();
        double computeUs = std::chrono::duration<double, std::micro>(t1 - t0).count();
        ++snapshotsProcessed;
        if ((snapshotsProcessed % 100u) == 0u) {
            PruneStaleCaches(nowTime);
        }
        lastComputeUs = computeUs;
        if (snapshotsProcessed == 1) avgComputeUs = computeUs;
        else avgComputeUs = avgComputeUs * 0.90 + computeUs * 0.10;
        if (computeUs > maxComputeUs) maxComputeUs = computeUs;

        // Step 5: Emit Compact Orders to Inactive Double-Buffer Slot (zero .tmp rename stalls!)
        ++ordersSeq;
        std::ostringstream os;
        os << std::fixed << std::setprecision(1);
        os << "H|" << ordersSeq << "|" << snap.seq
           << "|" << hotCnt << "|" << warmCnt << "|" << coldCnt
           << "|" << std::setprecision(2) << computeUs
           << "|" << BrainModeName(cfg.brainMode) << "\n";
        os << std::setprecision(1);

        for (const auto& ord : orders) {
            const char* stateLabel = (cfg.brainMode == MODE_HYBRID)
                ? HybridPlayName(ord.fsmState)
                : FsmStateName(ord.fsmState);
            os << "O|" << ord.botKey
               << "|" << ord.lodTier
               << "|" << stateLabel
               << "|" << ord.entryWallId
               << "|" << ord.exitWallId
               << "|" << ord.goalBeyond.x << "|" << ord.goalBeyond.y << "|" << ord.goalBeyond.z
               << "|" << (ord.hasFocus ? 1 : 0)
               << "|" << ord.focusPos.x << "|" << ord.focusPos.y << "|" << ord.focusPos.z
               << "|" << (ord.hasMoveTarget ? 1 : 0)
               << "|" << ord.moveTarget.x << "|" << ord.moveTarget.y << "|" << ord.moveTarget.z
               << "|" << (ord.hasAim ? 1 : 0)
               << "|" << ord.aimYaw << "|" << ord.aimPitch
               << "|" << (ord.fire ? 1 : 0)
               << "|" << (ord.reload ? 1 : 0)
               << "|" << ord.portalCmd
               << "|" << (ord.melee ? 1 : 0)
               << "|" << (ord.jump ? 1 : 0)
               << "|" << (ord.crouch ? 1 : 0)
               << "|" << std::setprecision(2) << ord.strafeX << "|" << ord.strafeY
               << "|" << ord.moveCadenceMs
               << "|" << ord.targetKey
               << "|" << ord.desiredRole
               << "|" << ord.engageAction
               << "|" << (ord.shieldEscapeEvent ? 1 : 0) << "\n" << std::setprecision(1);
        }

        for (const auto& lr : losReqs) {
            os << "L|" << lr.botKey << "|" << lr.enemyKey
               << "|" << lr.botEye.x << "|" << lr.botEye.y << "|" << lr.botEye.z
               << "|" << lr.enemyEye.x << "|" << lr.enemyEye.y << "|" << lr.enemyEye.z << "\n";
        }

        int nextSlot = 1 - g_ordersSlot.load(std::memory_order_acquire);
        const fs::path& dst = (nextSlot == 0) ? ordersFile0 : ordersFile1;
        if (WriteDirectUtf8(dst, os.str())) {
            g_ordersSlot.store(nextSlot, std::memory_order_release);
            g_ordersDirty.store(true, std::memory_order_release);
        }
        // NOTE: Zero combat stats.json disk writes! Published strictly on-demand via bb_request_stats().
    }

    void PublishStats() {
        double mins = std::max(0.05, matchDurationSec / 60.0);
        uint64_t totalPlays = totalFlanks + totalPeeks + totalEscapes + totalShortcuts + totalPortalCloses;
        double playsPerMin = (double)totalPlays / mins;

        std::ostringstream js;
        js << std::fixed << std::setprecision(2);
        js << "{\n"
           << "  \"brain_mode\": \"" << BrainModeName(cfg.brainMode) << "\",\n"
           << "  \"map_name\": \"" << JsonEscape(graph.mapName) << "\",\n"
           << "  \"has_graph\": " << (hasGraph ? "true" : "false") << ",\n"
           << "  \"loaded_from_cache\": " << (graph.loadedFromCache ? "true" : "false") << ",\n"
           << "  \"graph_load_ms\": " << graph.loadOrBuildMs << ",\n"
           << "  \"wall_count\": " << graph.walls.size() << ",\n"
           << "  \"peek_wall_count\": " << graph.peekWallIds.size() << ",\n"
           << "  \"objective_wall_count\": " << graph.objectiveWallIds.size() << ",\n"
           << "  \"escape_wall_count\": " << graph.escapeWallIds.size() << ",\n"
           << "  \"playbook_loaded\": " << (playbook.loaded ? "true" : "false") << ",\n"
           << "  \"playbook_pairs\": " << playbook.pairCount << ",\n"
           << "  \"playbook_hotspots\": " << playbook.hotspots.size() << ",\n"
           << "  \"worker_threads\": " << workerCount << ",\n"
           << "  \"snapshots_processed\": " << snapshotsProcessed << ",\n"
           << "  \"match_duration_s\": " << matchDurationSec << ",\n"
           << "  \"last_compute_us\": " << lastComputeUs << ",\n"
           << "  \"avg_compute_us\": " << avgComputeUs << ",\n"
           << "  \"max_compute_us\": " << maxComputeUs << ",\n"
           << "  \"bot_count\": " << lastBotCount << ",\n"
           << "  \"human_count\": " << lastHumanCount << ",\n"
           << "  \"live_portals\": " << lastLivePortalCount << ",\n"
           << "  \"hot_bots\": " << lastHotCount << ",\n"
           << "  \"warm_bots\": " << lastWarmCount << ",\n"
           << "  \"cold_bots\": " << lastColdCount << ",\n"
           << "  \"plays_flank\": " << totalFlanks << ",\n"
           << "  \"plays_peek\": " << totalPeeks << ",\n"
           << "  \"plays_escape\": " << totalEscapes << ",\n"
           << "  \"plays_shortcut\": " << totalShortcuts << ",\n"
           << "  \"plays_portal_close\": " << totalPortalCloses << ",\n"
           << "  \"plays_shield_escape\": " << totalShieldEscapes << ",\n"
           << "  \"plays_total\": " << totalPlays << ",\n"
           << "  \"portal_maneuvers_per_min\": " << playsPerMin << ",\n"
           << "  \"clump_blocks\": " << totalClumpBlocks << ",\n"
           << "  \"unstuck_recoveries\": " << totalUnstuckRecoveries << ",\n"
           << "  \"los_requests_total\": " << totalLosRequests << "\n"
           << "}\n";
        WriteAllUtf8(statsFile, js.str());
        g_statsDirty.store(true, std::memory_order_release);
    }

    void Run() {
        std::error_code ec;
        fs::create_directories(mapsDir, ec);
        fs::create_directories(runtimeDir, ec);
        InitLogFile();

        unsigned hw = std::thread::hardware_concurrency();
        workerCount = std::clamp((int)(hw / 4), 2, 4);
        pool = std::make_unique<ComputePool>(workerCount);

        LoadConfigFromDisk();
        PublishStats();
        Log("BetterBots 2.0 C++ Director started (workers=" + std::to_string(workerCount)
            + ", prio=BELOW_NORMAL, mode=" + BrainModeName(cfg.brainMode) + ").");

        HANDLE wakeEv = EnsureWakeEvent();
        while (!g_stopRequested.load(std::memory_order_acquire)) {
            bool didWork = false;
            if (g_cfgDirty.exchange(false, std::memory_order_acq_rel)) {
                LoadConfigFromDisk();
                PublishStats();
                didWork = true;
            }
            if (g_mapDirty.exchange(false, std::memory_order_acq_rel)) {
                HandleMapRequest();
                didWork = true;
            }
            if (g_playbookDirty.exchange(false, std::memory_order_acq_rel)) {
                LoadPlaybookForCurrentMap();
                PublishStats();
                didWork = true;
            }
            if (g_snapDirty.exchange(false, std::memory_order_acq_rel)) {
                ProcessSnapshot();
                didWork = true;
            }
            if (g_statsReqDirty.exchange(false, std::memory_order_acq_rel)) {
                PublishStats();
                didWork = true;
            }
            if (!didWork) {
                if (wakeEv != nullptr) WaitForSingleObject(wakeEv, 250);
                else Sleep(25);
            }
        }

        pool.reset();
        Log("BetterBots 2.0 C++ Director stopped cleanly.");
    }
};

// ----------------------------------------------------------------------------
// Module Path Resolution & Low-Priority Coordinator Thread
// ----------------------------------------------------------------------------

static fs::path ResolveModDirFromModule() {
    wchar_t buf[MAX_PATH * 4]{};
    DWORD len = GetModuleFileNameW(g_hModule, buf, (DWORD)(sizeof(buf) / sizeof(buf[0])));
    if (len > 0) return fs::path(std::wstring(buf, len)).parent_path();
    return fs::current_path();
}

static unsigned __stdcall CoordinatorThreadProc(void* /*param*/) {
    SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_BELOW_NORMAL);
    BetterBotsDirector dir;
    dir.modDir = ResolveModDirFromModule();
    dir.mapsDir = dir.modDir / L"maps";
    dir.runtimeDir = dir.modDir / L"_runtime";
    dir.mapReqFile = dir.runtimeDir / L"map_req.txt";
    dir.mapRawFile = dir.runtimeDir / L"map_raw.txt";
    dir.mapReadyFile = dir.runtimeDir / L"map_ready.txt";
    dir.snapFile = dir.runtimeDir / L"snapshot.txt";
    dir.ordersFile0 = dir.runtimeDir / L"orders_0.txt";
    dir.ordersFile1 = dir.runtimeDir / L"orders_1.txt";
    dir.cfgFile = dir.runtimeDir / L"director_cfg.txt";
    dir.statsFile = dir.runtimeDir / L"stats.json";
    dir.logFile = dir.runtimeDir / L"director_native.log";
    dir.Run();
    g_started.store(false, std::memory_order_release);
    return 0;
}

// ----------------------------------------------------------------------------
// Zero-Lua-ABI Exported C Entry Points (NEVER dereference lua_State*!)
// Call boolean/flag queries from Lua as `fn(1)` -> returns `1` (truthy) or `nil`.
// ----------------------------------------------------------------------------

extern "C" __declspec(dllexport) int bb_start(void* /*lua_State*/) {
    std::lock_guard<std::mutex> lk(g_lifecycleMutex);
    if (g_coordThreadHandle != nullptr) {
        if (WaitForSingleObject(g_coordThreadHandle, 0) == WAIT_OBJECT_0) {
            CloseHandle(g_coordThreadHandle);
            g_coordThreadHandle = nullptr;
        } else if (g_started.load(std::memory_order_acquire)) {
            return 0;
        }
    }
    if (g_started.load(std::memory_order_acquire)) return 0;

    EnsureWakeEvent();
    g_stopRequested.store(false, std::memory_order_release);
    g_started.store(true, std::memory_order_release);
    uintptr_t th = _beginthreadex(nullptr, 0, CoordinatorThreadProc, nullptr, 0, nullptr);
    if (th != 0) {
        g_coordThreadHandle = reinterpret_cast<HANDLE>(th);
    } else {
        g_started.store(false, std::memory_order_release);
    }
    return 0;
}

extern "C" __declspec(dllexport) int bb_stop(void* /*lua_State*/) {
    std::lock_guard<std::mutex> lk(g_lifecycleMutex);
    g_stopRequested.store(true, std::memory_order_release);
    SignalWakeEvent();
    if (g_coordThreadHandle != nullptr) {
        WaitForSingleObject(g_coordThreadHandle, 3000);
        CloseHandle(g_coordThreadHandle);
        g_coordThreadHandle = nullptr;
    }
    HANDLE ev = g_wakeEvent.exchange(nullptr, std::memory_order_acq_rel);
    if (ev != nullptr) {
        CloseHandle(ev);
    }
    g_started.store(false, std::memory_order_release);
    return 0;
}

extern "C" __declspec(dllexport) int bb_notify_snapshot(void* /*lua_State*/) {
    g_snapDirty.store(true, std::memory_order_release);
    SignalWakeEvent();
    return 0;
}

extern "C" __declspec(dllexport) int bb_notify_map(void* /*lua_State*/) {
    g_mapDirty.store(true, std::memory_order_release);
    SignalWakeEvent();
    return 0;
}

extern "C" __declspec(dllexport) int bb_notify_config(void* /*lua_State*/) {
    g_cfgDirty.store(true, std::memory_order_release);
    SignalWakeEvent();
    return 0;
}

extern "C" __declspec(dllexport) int bb_notify_playbook(void* /*lua_State*/) {
    g_playbookDirty.store(true, std::memory_order_release);
    SignalWakeEvent();
    return 0;
}

extern "C" __declspec(dllexport) int bb_request_stats(void* /*lua_State*/) {
    g_statsReqDirty.store(true, std::memory_order_release);
    SignalWakeEvent();
    return 0;
}

extern "C" __declspec(dllexport) int bb_has_orders(void* /*lua_State*/) {
    return g_ordersDirty.exchange(false, std::memory_order_acq_rel) ? 1 : 0;
}

extern "C" __declspec(dllexport) int bb_get_orders_slot(void* /*lua_State*/) {
    return (g_ordersSlot.load(std::memory_order_acquire) != 0) ? 1 : 0;
}

extern "C" __declspec(dllexport) int bb_has_stats(void* /*lua_State*/) {
    return g_statsDirty.exchange(false, std::memory_order_acq_rel) ? 1 : 0;
}

extern "C" __declspec(dllexport) int bb_has_map_ready(void* /*lua_State*/) {
    return g_mapReadyDirty.exchange(false, std::memory_order_acq_rel) ? 1 : 0;
}

extern "C" __declspec(dllexport) int bb_ram_test_true(void* /*lua_State*/) {
    return 1;
}

extern "C" __declspec(dllexport) int bb_ram_test_false(void* /*lua_State*/) {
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
