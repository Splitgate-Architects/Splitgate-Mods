-- ============================================================================
-- BetterPerf (SplitgateMods) — 100% Standalone Client Performance & Scalability Mod
-- Target: Splitgate 2 / Splitgate: Arena Reloaded (PortalWars2, UE 5.5.4)
--
-- Features:
--   1. Instant RAM-only Map-Builder Scalability Tiers:
--      `off` | `ultra` | `high` | `medium` | `low` | `extralow`
--      (NEVER touches Super Resolution, Resolution, Anti-Aliasing, VSync, or
--      saved GameUserSettings on disk!)
--   2. Hidden Engine/1047 Optimizations in `extralow` (not in Settings menu)
--   3. Zero-Freeze CVar-Diffing + Automatic Post-Write Readback & LOCKED Blacklist
--   4. ARF1047CVarController Re-Apply (1.5s + 4.5s follow-up after WorldTransition)
--   5. Guaranteed Shipping UProperty Fallbacks (postprocess.lua)
--   6. LabBudget 10k+ Custom-Map Optimizer via UCC1047ObjectRegistry (custom_maps.lua)
--   7. Verified Cosmetic Tick Census with Do-Not-Throttle Guard (cosmetics.lua)
--   8. LobbyHost/performance.lua Coexistence (SG2_BETTERPERF_ACTIVE / PRESET)
--   9. Custom Preset Export/Import (BetterPerf/presets/*.json)
--  10. Reborn Core v2.1.0: /bperf (/bp, /betterperf), /bench [tierA] [tierB] [sec]
-- ============================================================================

local MOD_NAME = "BetterPerf"
local VERSION = "1.2.2"

local function BootstrapShared()
    local base = nil
    for entry in (package.path or ""):gmatch("[^;]+") do
        local norm = entry:gsub("\\", "/")
        local root = norm:match("^(.-/SplitgateMods)/" .. MOD_NAME .. "/[Ss]cripts/")
            or norm:match("^(.-/Mods)/" .. MOD_NAME .. "/[Ss]cripts/")
        if root and #root > 0 then base = root; break end
    end
    base = base or "SplitgateMods"
    package.path = base .. "/shared/?.lua;" .. base .. "/" .. MOD_NAME .. "/Scripts/?.lua;" .. (package.path or "")
    return base .. "/" .. MOD_NAME .. "/"
end

local MOD_DIR = BootstrapShared()
local Core = require("sg2_core")
local PostProcess = require("postprocess")
local CustomMaps = require("custom_maps")
local Cosmetics = require("cosmetics")

local function Log(msg)
    print("[" .. MOD_NAME .. "] " .. tostring(msg) .. "\n")
end

local EngineCtx = Core.CreateEngineContext(Log)

--------------------------------------------------------------------------------
-- 1. Config & Preset Normalization
--------------------------------------------------------------------------------

local PRESET_ALIASES = {
    off       = "off",
    vanilla   = "off",
    default   = "off",
    reset     = "off",
    ultra     = "ultra",
    epic      = "ultra",
    ["3"]     = "ultra",
    high      = "high",
    ["2"]     = "high",
    medium    = "medium",
    med       = "medium",
    ["1"]     = "medium",
    low       = "low",
    ["0"]     = "low",
    extralow  = "extralow",
    extra_low = "extralow",
    xlow      = "extralow",
    potato    = "extralow",
    competitive = "extralow",
    esports   = "extralow",
}

local SCALABILITY_LEVELS = {
    ultra    = 3,
    high     = 2,
    medium   = 1,
    low      = 0,
    extralow = 0,
}

-- 9 UE5 Scalability groups (ResolutionQuality & AntiAliasingQuality intentionally excluded!)
local SCALABILITY_CVARS = {
    "sg.ViewDistanceQuality",
    "sg.ShadowQuality",
    "sg.PostProcessQuality",
    "sg.EffectsQuality",
    "sg.TextureQuality",
    "sg.FoliageQuality",
    "sg.ReflectionQuality",
    "sg.ShadingQuality",
    "sg.GlobalIlluminationQuality",
}

local FALLBACK_CONFIG = {
    enabled = true,
    preset = "off",
    save_preset_on_command = false,
    streaming_pool_mb = 0,
    reapply_delay_ms = 1500,
    debug_logging = false,
    postprocess = {
        enabled = "auto",
        disable_custom_lens_flare = true,
    },
    custom_maps = {
        enabled = false,
        protect_edit_mode = true,
        small_extent_max = 250,
        medium_extent_max = 600,
        min_lights_for_shadow_cap = 12,
        excess_light_max_draw_distance = 5000,
    },
    cosmetics = {
        enabled = "auto",
    },
    bench = {
        default_seconds = 10,
        settle_seconds = 2.0,
        sample_interval_ms = 50,
    },
    cvar_overrides = {},
}

local PRESETS_DIR = MOD_DIR .. "presets/"
local PRESETS_INDEX_PATH = PRESETS_DIR .. "index.json"

local RESERVED_PRESET_NAMES = {
    index = true,
    status = true,
    preset = true,
    tier = true,
    save = true,
    export = true,
    load = true,
    import = true,
    presets = true,
    list = true,
    delete = true,
    remove = true,
    custommaps = true,
    cm = true,
    cosmetics = true,
    cos = true,
    cvars = true,
    stop = true,
    cancel = true,
}

for k, _ in pairs(PRESET_ALIASES) do
    RESERVED_PRESET_NAMES[k] = true
end

local Config = {}

local function DebugLog(msg)
    if Config.debug_logging == true then
        Log("[Debug] " .. tostring(msg))
    end
end

local function NormalizePreset(p)
    local s = Core.Trim(tostring(p or "")):lower()
    return PRESET_ALIASES[s]
end

local function SanitizeCustomPresetName(raw)
    local clean = Core.Trim(tostring(raw or "")):lower():gsub("[^a-z0-9_%-]", "")
    if #clean > 32 then
        clean = clean:sub(1, 32)
    end
    if #clean == 0 then
        return nil, "Preset name must use [a-z0-9_-] (1-32 chars)."
    end
    if RESERVED_PRESET_NAMES[clean] then
        return nil, "Name '" .. clean .. "' is reserved."
    end
    return clean, nil
end

local function LoadConfig()
    Config = Core.LoadJsonConfig(MOD_DIR .. "config.json", FALLBACK_CONFIG, Log)
    local builtIn = NormalizePreset(Config.preset)
    if builtIn then
        Config.preset = builtIn
    else
        local clean = SanitizeCustomPresetName(Config.preset)
        if clean and Core.FileExists(PRESETS_DIR .. clean .. ".json") then
            Config.preset = clean
        else
            Config.preset = "off"
        end
    end
    return Config
end

local function SaveConfig()
    return Core.WriteJsonFile(MOD_DIR .. "config.json", Config)
end

--------------------------------------------------------------------------------
-- 2. Runtime State & Coexistence Guards
--------------------------------------------------------------------------------

local State = {
    active_preset = "off",
    active_preset_kind = "builtin", -- "builtin" | "custom"
    active_custom_data = nil,
    initial_applied = false,
    transition_gen = 0,
    last_apply_reason = "none",
    last_apply_clock = 0,

    original_sg = {},
    original_hidden = {},
    applied_hidden_names = {},
    locked_cvars = {},
    cvar_records = {},

    cvar_writes = 0,
    cvar_diff_skips = 0,
    cvar_locked_hits = 0,

    last_pp_result = {},
    last_cm_result = {},
    last_cos_result = {},
}

local Telemetry = {
    sub_lib = nil,
    stat_sub_class = nil,
    stat_sub = nil,
    stat_sub_scanned = false,
    stat_fn_name = nil,
}

local Bench = {
    active = false,
    gen = 0,
    orig_preset = "off",
    preset_a = "extralow",
    preset_b = "off",
    duration_sec = 10,
    phase = "idle",
    last_report_path = nil,
    last_summary = nil,
}

local function SyncCoexistenceVars(effectivePreset, isBenchRunning)
    local active = (Config.enabled ~= false) and (effectivePreset ~= "off" or isBenchRunning == true)
    local presetTag = isBenchRunning and ("bench:" .. tostring(effectivePreset)) or tostring(effectivePreset)
    Core.SetSharedVar("SG2_BETTERPERF_ACTIVE", active)
    Core.SetSharedVar("SG2_BETTERPERF_PRESET", presetTag)
end

-- Protected CVars: Resolution / Super Resolution / AA, Portal Core, Bot-Nerf, Host-Only LobbyHost, Placebo
local FORBIDDEN_EXACT = {
    -- Super Resolution / Resolution / Anti-Aliasing (NEVER override user's display/upscaling choice)
    ["sg.resolutionquality"] = true,
    ["sg.antialiasingquality"] = true,
    ["r.screenpercentage"] = true,
    ["r.antialiasingmethod"] = true,

    -- Portal / Outline core
    ["portal.buffercomposition"] = true,
    ["r.allowglobalclipplane"] = true,
    ["r.customdepth"] = true,

    -- Forbidden bot nerf & LobbyHost host-only CVars
    ["1047.ai.htntimebudget"] = true,
    ["a.parallelanimevaluation"] = true,
    ["a.parallelanimupdate"] = true,
    ["a.budget.enabled"] = true,
    ["a.budget.budgetms"] = true,
    ["significance.budget.character"] = true,
    ["1047.net.portalreplicationviewdistance"] = true,

    -- Already disabled / cheat-locked placebos
    ["r.raytracing"] = true,
    ["r.shadow.virtual.enable"] = true,
    ["r.generatemeshdistancefields"] = true,
    ["r.fog"] = true,
    ["r.atmosphere"] = true,
    ["r.skyatmosphere"] = true,
    ["r.forcelod"] = true,
    ["r.hzbocclusion"] = true,
    ["r.allowocclusionqueries"] = true,
}

local FORBIDDEN_PREFIXES = {
    "r.dynamicres.",
    "r.tsr.",
    "r.ngx.",
    "r.fsr",
    "r.nanite",
    "r.lumen.",
    "r.showflag.",
}

local function IsForbiddenCVar(name)
    local low = tostring(name or ""):lower()
    if #low == 0 then return true end
    if FORBIDDEN_EXACT[low] then return true end
    for i = 1, #FORBIDDEN_PREFIXES do
        local p = FORBIDDEN_PREFIXES[i]
        if low:sub(1, #p) == p then
            return true
        end
    end
    return false
end

--------------------------------------------------------------------------------
-- 3. Zero-Freeze CVar-Diff & Automatic Readback-Verify Engine
--------------------------------------------------------------------------------

local function IsTruthy(v)
    return v == true or (type(v) == "number" and v ~= 0)
end

local function FormatCVarNumber(v)
    if type(v) ~= "number" then return tostring(v) end
    if math.floor(v) == v then
        return tostring(math.floor(v))
    end
    return string.format("%.3f", v):gsub("0+$", ""):gsub("%.$", "")
end

local function ReadCVarValue(ksl, name, kind)
    if not Core.IsValidObj(ksl) then return false, nil end
    if kind == "float" then
        local ok, val = Core.SafeCall(ksl, "GetConsoleVariableFloatValue", name)
        if ok and type(val) == "number" then return true, val end
    elseif kind == "bool" then
        local ok, val = Core.SafeCall(ksl, "GetConsoleVariableBoolValue", name)
        if ok and val ~= nil then return true, val end
    else
        local ok, val = Core.SafeCall(ksl, "GetConsoleVariableIntValue", name)
        if ok and type(val) == "number" then return true, val end
    end
    return false, nil
end

local function ValuesMatch(expected, actual, kind)
    if actual == nil then return false end
    if kind == "float" then
        local e = tonumber(expected)
        local a = tonumber(actual)
        if e and a then return math.abs(e - a) <= 0.015 end
    elseif kind == "bool" then
        return IsTruthy(expected) == IsTruthy(actual)
    else
        local e = tonumber(expected)
        local a = tonumber(actual)
        if e and a then return math.floor(e + 0.5) == math.floor(a + 0.5) end
    end
    return tostring(expected) == tostring(actual)
end

local function ExecConsoleCommandSafe(cmdStr)
    local ksl = EngineCtx:GetKismetSystemLibrary()
    local world = EngineCtx:GetWorld(false)
    local pc = Core.GetLocalPlayerController(false, Log)
    local worldCtx = Core.IsValidObj(world) and world or pc

    if Core.IsValidObj(ksl) and Core.IsValidObj(worldCtx) then
        local ok = Core.SafeCall(ksl, "ExecuteConsoleCommand", worldCtx, cmdStr, pc)
        if ok then return true, "KSL" end
        local ok2 = Core.SafeCall(ksl, "ExecuteConsoleCommand", worldCtx, cmdStr, nil)
        if ok2 then return true, "KSL(nilPC)" end
    end

    if Core.IsValidObj(pc) then
        local okPC = Core.SafeCall(pc, "ConsoleCommand", cmdStr, false)
        if okPC then return true, "PC.ConsoleCommand" end
    end
    return false, "unavailable"
end

local function UpdateCVarRecord(name, kind, origVal, targetVal, readbackVal, status, execVia, clamped)
    local rec = {
        name = name,
        kind = kind,
        original = origVal,
        target = targetVal,
        readback = readbackVal,
        status = status,
        exec_via = execVia,
    }
    if clamped then
        rec.clamped = true
    end
    State.cvar_records[name] = rec
end

local function CaptureOriginalsIfNeeded(ksl, list, store)
    if not Core.IsValidObj(ksl) then return end
    for i = 1, #list do
        local entry = list[i]
        local name = (type(entry) == "table") and entry.name or entry
        local kind = (type(entry) == "table") and (entry.kind or "int") or "int"
        if store[name] == nil then
            local ok, val = ReadCVarValue(ksl, name, kind)
            if ok and val ~= nil then
                store[name] = { kind = kind, value = val }
            end
        end
    end
end

local function SetCVarVerified(name, targetVal, kind, isRestore, dir, origTable, clampBaseline)
    origTable = origTable or State.original_hidden
    local origRec = origTable[name]
    local origVal = origRec and origRec.value or nil

    if IsForbiddenCVar(name) then
        UpdateCVarRecord(name, kind or "int", origVal, targetVal, nil, "BLOCKED", "GUARD")
        return false, "BLOCKED"
    end

    kind = kind or "int"
    local lockedInfo = State.locked_cvars[name]
    if lockedInfo then
        State.cvar_locked_hits = State.cvar_locked_hits + 1
        UpdateCVarRecord(name, kind, origVal, targetVal, lockedInfo.actual, "LOCKED", "BLACKLIST")
        return false, "LOCKED"
    end

    local ksl = EngineCtx:GetKismetSystemLibrary()
    if not Core.IsValidObj(ksl) then
        UpdateCVarRecord(name, kind, origVal, targetVal, nil, "NO_KSL", "unavailable")
        return false, "NO_KSL"
    end

    local okCur, curVal = ReadCVarValue(ksl, name, kind)
    if okCur and curVal ~= nil and origTable[name] == nil then
        origTable[name] = { kind = kind, value = curVal }
        origVal = curVal
    end

    -- Monotonic clamping against current post-scalability baseline (so extralow never raises a value above Low!)
    local clamped = false
    if not isRestore and (dir == "min" or dir == "max") then
        local cmpBase = (clampBaseline ~= nil) and clampBaseline or curVal
        if type(cmpBase) == "number" and type(targetVal) == "number" then
            if dir == "min" and targetVal > cmpBase then
                targetVal = cmpBase
                clamped = true
            elseif dir == "max" and targetVal < cmpBase then
                targetVal = cmpBase
                clamped = true
            end
        end
    end

    if okCur and curVal ~= nil and ValuesMatch(targetVal, curVal, kind) then
        State.cvar_diff_skips = State.cvar_diff_skips + 1
        local statusTag = isRestore and "RESTORED(diff-skip)" or "DIFF_SKIP"
        UpdateCVarRecord(name, kind, origVal, targetVal, curVal, statusTag, "DIFF_SKIP", clamped)
        return true, statusTag
    end

    local valStr = (kind == "bool") and (IsTruthy(targetVal) and "1" or "0") or FormatCVarNumber(targetVal)
    State.cvar_writes = State.cvar_writes + 1
    local okExec, via = ExecConsoleCommandSafe(name .. " " .. valStr)
    if not okExec then
        UpdateCVarRecord(name, kind, origVal, targetVal, curVal, "EXEC_FAILED", via, clamped)
        return false, "EXEC_FAILED"
    end

    local okAfter, afterVal = ReadCVarValue(ksl, name, kind)
    if okAfter and afterVal ~= nil then
        if ValuesMatch(targetVal, afterVal, kind) then
            local statusTag = isRestore and "RESTORED" or "OK"
            UpdateCVarRecord(name, kind, origVal, targetVal, afterVal, statusTag, via, clamped)
            return true, statusTag
        else
            State.locked_cvars[name] = {
                expected = targetVal,
                actual = afterVal,
                reason = "readback_mismatch",
            }
            State.cvar_locked_hits = State.cvar_locked_hits + 1
            UpdateCVarRecord(name, kind, origVal, targetVal, afterVal, "LOCKED", via, clamped)
            DebugLog(string.format("Auto-blacklisted LOCKED Shipping CVar %s (wanted=%s, got=%s)",
                name, valStr, FormatCVarNumber(afterVal)))
            return false, "LOCKED"
        end
    end

    UpdateCVarRecord(name, kind, origVal, targetVal, nil, "UNVERIFIED", via, clamped)
    return true, "UNVERIFIED"
end

--------------------------------------------------------------------------------
-- 4. Hidden Extra-Low CVars (Things NOT Exposed in In-Game Video Settings!)
--------------------------------------------------------------------------------

local EXTRALOW_HIDDEN_CVARS = {
    -- Hidden lighting / post-process / portal / UI-blur / VFX optimizations
    { name = "r.VolumetricFog",                                      value = 0,   kind = "int",   dir = "min" },
    { name = "r.MotionBlurQuality",                                  value = 0,   kind = "int",   dir = "min" },
    { name = "r.BloomQuality",                                       value = 0,   kind = "int",   dir = "min" },
    { name = "r.LensFlareQuality",                                   value = 0,   kind = "int",   dir = "min" },
    { name = "r.SceneColorFringeQuality",                            value = 0,   kind = "int",   dir = "min" },
    { name = "r.DepthOfFieldQuality",                                value = 0,   kind = "int",   dir = "min" },
    { name = "r.AmbientOcclusionLevels",                             value = 0,   kind = "int",   dir = "min" },
    { name = "r.SSR.Quality",                                        value = 0,   kind = "int",   dir = "min" },
    { name = "r.LightShaftQuality",                                  value = 0,   kind = "int",   dir = "min" },
    { name = "r.RefractionQuality",                                  value = 0,   kind = "int",   dir = "min" },
    { name = "r.ContactShadows",                                     value = 0,   kind = "int",   dir = "min" },
    { name = "r.CapsuleShadows",                                     value = 0,   kind = "int",   dir = "min" },

    -- 1047 portal, UI, lighting, cosmetics & FX budgets
    { name = "portal.features.DynamicShadows",                       value = 0,   kind = "int",   dir = "min" },
    { name = "portal.features.AO",                                   value = 0,   kind = "int",   dir = "min" },
    { name = "portal.features.SSR",                                  value = 0,   kind = "int",   dir = "min" },
    { name = "umg.MaxPostBufferBlurStrength",                        value = 0,   kind = "int",   dir = "min" },
    { name = "1047.lighting.DisableILCForSmallObjects",              value = 1,   kind = "int",   dir = "max" },
    { name = "1047.cosmetics.DisableThirdPersonWeaponAnimations",    value = 1,   kind = "int",   dir = "max" },
    { name = "1047.cosmetics.DisableThirdPersonFireAnimation",       value = 1,   kind = "int",   dir = "max" },
    { name = "1047.cosmetics.ThirdPersonUsePickupMeshes",            value = 1,   kind = "int",   dir = "max" },
    { name = "1047.cosmetics.3p.ShadowsMode",                        value = 0,   kind = "int",   dir = "min" },
    { name = "1047.cosmetics.AttachmentDropThirdPersonMaxDistance",  value = 0,   kind = "int",   dir = "min" },
    { name = "1047.UI.WidgetRenderer.TimeScale",                     value = 0.5, kind = "float", dir = "min" },
    { name = "1047.UI.WidgetRenderer.ResolutionScale",               value = 0.4, kind = "float", dir = "min" },
    { name = "fx.Niagara.QualityLevel",                              value = 0,   kind = "int",   dir = "min" },
    { name = "fx.Budget.Enabled",                                    value = 1,   kind = "int",   dir = "max" },
    { name = "fx.Budget.GameThread",                                 value = 0.5, kind = "float", dir = "min" },
    { name = "fx.Budget.RenderThread",                               value = 0.6, kind = "float", dir = "min" },
}

local function InferOverrideKind(val)
    if type(val) == "boolean" then return "bool" end
    if type(val) == "number" then
        if math.floor(val) ~= val then return "float" end
        return "int"
    end
    return "int"
end

local function ResolveStreamingPoolMB()
    local n = tonumber(Config.streaming_pool_mb)
    if n ~= nil and n > 0 then
        return math.floor(n)
    end
    return 0
end

local function BuildExtraCVars(preset)
    local list = {}
    local idx = {}
    if preset == "off" or Config.enabled == false then
        return list, idx
    end

    if preset == "extralow" then
        for i = 1, #EXTRALOW_HIDDEN_CVARS do
            local e = EXTRALOW_HIDDEN_CVARS[i]
            idx[e.name] = #list + 1
            list[#list + 1] = { name = e.name, value = e.value, kind = e.kind, dir = e.dir }
        end
    end

    local poolMb = ResolveStreamingPoolMB()
    if poolMb > 0 then
        idx["r.Streaming.PoolSize"] = #list + 1
        list[#list + 1] = { name = "r.Streaming.PoolSize", value = poolMb, kind = "int", dir = "exact" }
    end

    if type(Config.cvar_overrides) == "table" then
        local overrideKeys = {}
        for k, _ in pairs(Config.cvar_overrides) do
            overrideKeys[#overrideKeys + 1] = tostring(k)
        end
        table.sort(overrideKeys)
        for i = 1, #overrideKeys do
            local k = overrideKeys[i]
            local v = Config.cvar_overrides[k]
            if type(v) == "number" or type(v) == "boolean" then
                local existing = idx[k]
                local kind = InferOverrideKind(v)
                if existing then
                    list[existing].value = v
                    list[existing].kind = kind
                    list[existing].dir = "exact"
                else
                    idx[k] = #list + 1
                    list[#list + 1] = { name = k, value = v, kind = kind, dir = "exact" }
                end
            end
        end
    end

    return list, idx
end

--------------------------------------------------------------------------------
-- 4B. Custom Preset Export / Import System (BetterPerf/presets/*.json)
--------------------------------------------------------------------------------

local function SavePresetIndex(list)
    Core.EnsureDir(PRESETS_DIR)
    return Core.WriteJsonFile(PRESETS_INDEX_PATH, { presets = list or {} })
end

local function LoadPresetIndex()
    local raw = nil
    if Core.FileExists(PRESETS_INDEX_PATH) then
        raw = Core.ReadJsonFile(PRESETS_INDEX_PATH)
    end
    local seen = {}
    local list = {}
    local changed = false
    local items = (type(raw) == "table" and type(raw.presets) == "table") and raw.presets or {}
    for i = 1, #items do
        local clean = SanitizeCustomPresetName(items[i])
        if clean and not seen[clean] then
            if Core.FileExists(PRESETS_DIR .. clean .. ".json") then
                seen[clean] = true
                list[#list + 1] = clean
            else
                changed = true
            end
        else
            changed = true
        end
    end
    table.sort(list)
    if changed or not Core.FileExists(PRESETS_INDEX_PATH) then
        SavePresetIndex(list)
    end
    return list
end

local function AddPresetToIndex(cleanName)
    local list = LoadPresetIndex()
    for i = 1, #list do
        if list[i] == cleanName then
            return list
        end
    end
    list[#list + 1] = cleanName
    table.sort(list)
    SavePresetIndex(list)
    return list
end

local function RemovePresetFromIndex(cleanName)
    local list = LoadPresetIndex()
    local out = {}
    for i = 1, #list do
        if list[i] ~= cleanName then
            out[#out + 1] = list[i]
        end
    end
    SavePresetIndex(out)
    return out
end

local function LoadCustomPresetFile(rawName)
    local clean, err = SanitizeCustomPresetName(rawName)
    if not clean then return nil, nil, nil, err end
    local path = PRESETS_DIR .. clean .. ".json"
    if not Core.FileExists(path) then
        return nil, clean, path, "Custom preset '" .. clean .. "' not found."
    end
    local data, readErr = Core.ReadJsonFile(path)
    if type(data) ~= "table" or (type(data.scalability) ~= "table" and type(data.cvars) ~= "table") then
        return nil, clean, path, "Invalid preset JSON: " .. tostring(readErr or "missing scalability/cvars")
    end
    AddPresetToIndex(clean)
    return data, clean, path, nil
end

local function ResolvePresetTarget(rawName)
    local builtIn = NormalizePreset(rawName)
    if builtIn then
        return { kind = "builtin", name = builtIn }
    end
    local data, clean, path, err = LoadCustomPresetFile(rawName)
    if data then
        return { kind = "custom", name = clean, data = data, path = path }
    end
    return nil, err
end

local function ExportCustomPreset(rawName)
    local clean, err = SanitizeCustomPresetName(rawName)
    if not clean then return false, nil, nil, err end

    local ksl = EngineCtx:GetKismetSystemLibrary()
    if not Core.IsValidObj(ksl) then
        return false, nil, nil, "KismetSystemLibrary unavailable."
    end

    local sgMap = {}
    for i = 1, #SCALABILITY_CVARS do
        local name = SCALABILITY_CVARS[i]
        local ok, val = ReadCVarValue(ksl, name, "int")
        if ok and type(val) == "number" then
            sgMap[name] = math.floor(val + 0.5)
        end
    end

    local cvarMap = {}
    for i = 1, #EXTRALOW_HIDDEN_CVARS do
        local entry = EXTRALOW_HIDDEN_CVARS[i]
        if not IsForbiddenCVar(entry.name) then
            local ok, val = ReadCVarValue(ksl, entry.name, entry.kind)
            if ok and val ~= nil then
                cvarMap[entry.name] = val
            end
        end
    end

    if ResolveStreamingPoolMB() > 0 or State.applied_hidden_names["r.Streaming.PoolSize"] then
        local okP, valP = ReadCVarValue(ksl, "r.Streaming.PoolSize", "int")
        if okP and type(valP) == "number" then
            cvarMap["r.Streaming.PoolSize"] = math.floor(valP + 0.5)
        end
    end

    if type(Config.cvar_overrides) == "table" then
        for k, v in pairs(Config.cvar_overrides) do
            local ks = tostring(k)
            if not IsForbiddenCVar(ks) and (type(v) == "number" or type(v) == "boolean") then
                local okO, valO = ReadCVarValue(ksl, ks, InferOverrideKind(v))
                if okO and valO ~= nil then
                    cvarMap[ks] = valO
                end
            end
        end
    end

    local ppData = PostProcess.GetInspectData()
    local cmData = CustomMaps.GetInspectData()
    local cosData = Cosmetics.GetInspectData()

    local ppActive = ((ppData.pp_volumes_modified or 0) > 0)
        or (ppData.custom_lens_flare_modified == true)
        or (State.active_preset_kind == "builtin" and State.active_preset == "extralow" and Config.postprocess.enabled ~= false)
        or (State.active_preset_kind == "custom" and State.active_custom_data
            and type(State.active_custom_data.modules) == "table" and State.active_custom_data.modules.postprocess == true)

    local cmActive = false
    if cmData.is_custom_map and not cmData.edit_mode_protected then
        cmActive = ((cmData.meshes_modified or 0) > 0) or (cmData.pass_in_progress == true)
    elseif State.active_preset_kind == "custom" and State.active_custom_data and type(State.active_custom_data.modules) == "table" then
        cmActive = (State.active_custom_data.modules.custom_maps == true)
    else
        cmActive = (Config.custom_maps.enabled == true)
            or (Config.custom_maps.enabled ~= false and State.active_preset_kind == "builtin" and State.active_preset == "extralow")
    end

    local cosActive = (cosData.active == true)
        or (Config.cosmetics.enabled == true)
        or (Config.cosmetics.enabled ~= false and State.active_preset_kind == "builtin" and State.active_preset == "extralow")

    local payload = {
        format_version = 1,
        name = clean,
        created_utc = os.date("!%Y-%m-%dT%H:%M:%SZ"),
        base_preset = State.active_preset,
        scalability = sgMap,
        cvars = cvarMap,
        modules = {
            postprocess = ppActive == true,
            custom_maps = cmActive == true,
            cosmetics = cosActive == true,
        },
    }

    Core.EnsureDir(PRESETS_DIR)
    local outPath = PRESETS_DIR .. clean .. ".json"
    local okW, writeErr = Core.WriteJsonFile(outPath, payload)
    if not okW then
        return false, clean, outPath, tostring(writeErr)
    end
    AddPresetToIndex(clean)
    Core.RecordEvent(MOD_NAME, "export_preset", { name = clean, base = State.active_preset })
    return true, clean, outPath, nil
end

local function DeleteCustomPreset(rawName)
    local clean, err = SanitizeCustomPresetName(rawName)
    if not clean then return false, nil, err end
    local path = PRESETS_DIR .. clean .. ".json"
    if not Core.FileExists(path) then
        RemovePresetFromIndex(clean)
        return false, clean, "Custom preset '" .. clean .. "' not found."
    end
    local okRm, rmErr = os.remove(path)
    if not okRm then
        return false, clean, "Could not delete file: " .. tostring(rmErr)
    end
    RemovePresetFromIndex(clean)
    Core.RecordEvent(MOD_NAME, "delete_preset", { name = clean })
    return true, clean, nil
end

local function BuildEffectiveModuleCfg(baseCfg, modOverride)
    local copy = Core.DeepCopy(type(baseCfg) == "table" and baseCfg or {})
    if type(modOverride) == "boolean" then
        copy.enabled = modOverride
    end
    return copy
end

--------------------------------------------------------------------------------
-- 5. ApplyPreset (Two-Stage Ordered: Scalability Tiers / Custom + Modules)
--------------------------------------------------------------------------------

local function TallyResult(ok, status, counts)
    if status == "OK" then
        counts.ok = counts.ok + 1
    elseif status == "DIFF_SKIP" then
        counts.diff_skip = counts.diff_skip + 1
    elseif status == "LOCKED" then
        counts.locked = counts.locked + 1
    elseif ok then
        counts.ok = counts.ok + 1
    end
end

local function BuildCustomCVarList(customData)
    local list = {}
    local idx = {}
    local raw = (type(customData) == "table" and type(customData.cvars) == "table") and customData.cvars or {}
    local keys = {}
    for k, _ in pairs(raw) do
        keys[#keys + 1] = tostring(k)
    end
    table.sort(keys)
    for i = 1, #keys do
        local name = keys[i]
        local v = raw[name]
        if type(v) == "number" or type(v) == "boolean" then
            idx[name] = #list + 1
            list[#list + 1] = { name = name, value = v, kind = InferOverrideKind(v), dir = "exact" }
        end
    end
    return list, idx
end

local function ApplyPreset(presetOrTarget, reason, opts)
    opts = opts or {}
    local target = nil
    if Config.enabled == false then
        target = { kind = "builtin", name = "off" }
    elseif type(presetOrTarget) == "table" and type(presetOrTarget.kind) == "string" then
        target = presetOrTarget
    elseif opts.use_cached_custom and State.active_preset_kind == "custom"
        and State.active_custom_data ~= nil and presetOrTarget == State.active_preset
    then
        target = { kind = "custom", name = State.active_preset, data = State.active_custom_data }
    else
        target = ResolvePresetTarget(presetOrTarget) or { kind = "builtin", name = "off" }
    end

    local norm = target.name
    State.active_preset = norm
    State.active_preset_kind = target.kind
    State.active_custom_data = (target.kind == "custom") and target.data or nil
    State.last_apply_reason = tostring(reason or "apply")
    State.last_apply_clock = os.clock()

    local coexistTag = (target.kind == "custom") and ("custom:" .. norm) or norm
    SyncCoexistenceVars(coexistTag, Bench.active)

    local ksl = EngineCtx:GetKismetSystemLibrary()
    local counts = { ok = 0, diff_skip = 0, locked = 0 }

    -- Capture baseline pre-mod originals BEFORE touching any Scalability or hidden CVars
    CaptureOriginalsIfNeeded(ksl, SCALABILITY_CVARS, State.original_sg)
    CaptureOriginalsIfNeeded(ksl, EXTRALOW_HIDDEN_CVARS, State.original_hidden)

    local targetList, targetIdx
    if target.kind == "custom" then
        targetList, targetIdx = BuildCustomCVarList(target.data)
    else
        targetList, targetIdx = BuildExtraCVars(norm)
    end
    CaptureOriginalsIfNeeded(ksl, targetList, State.original_hidden)

    local ppCfgEff = Config.postprocess
    local cmCfgEff = Config.custom_maps
    local cosCfgEff = Config.cosmetics

    if target.kind == "builtin" and norm == "off" then
        -- Stage A1: Restore all 9 sg.* Scalability groups to pre-mod user originals
        for i = 1, #SCALABILITY_CVARS do
            local sgName = SCALABILITY_CVARS[i]
            local orig = State.original_sg[sgName]
            if orig and orig.value ~= nil then
                local ok, st = SetCVarVerified(sgName, orig.value, orig.kind, true, "exact", State.original_sg)
                TallyResult(ok, st, counts)
            end
        end

        -- Stage A2: Restore any previously applied hidden CVars
        local toRestore = {}
        for name, _ in pairs(State.applied_hidden_names) do
            toRestore[#toRestore + 1] = name
        end
        table.sort(toRestore)
        for i = 1, #toRestore do
            local name = toRestore[i]
            local orig = State.original_hidden[name]
            if orig and orig.value ~= nil then
                SetCVarVerified(name, orig.value, orig.kind, true, "exact", State.original_hidden)
            else
                State.cvar_records[name] = nil
            end
            State.applied_hidden_names[name] = nil
        end
    else
        -- Stage A1: Restore any hidden CVars no longer in targetList BEFORE setting sg.*
        local toRemove = {}
        for name, _ in pairs(State.applied_hidden_names) do
            if not targetIdx[name] then
                toRemove[#toRemove + 1] = name
            end
        end
        table.sort(toRemove)
        for i = 1, #toRemove do
            local name = toRemove[i]
            local orig = State.original_hidden[name]
            if orig and orig.value ~= nil then
                SetCVarVerified(name, orig.value, orig.kind, true, "exact", State.original_hidden)
            else
                State.cvar_records[name] = nil
            end
            State.applied_hidden_names[name] = nil
        end

        -- Stage A2: Apply UE5 Scalability tier (built-in uniform OR custom per-group 0..3)
        if target.kind == "custom" then
            local sgMap = (type(target.data) == "table" and type(target.data.scalability) == "table") and target.data.scalability or {}
            for i = 1, #SCALABILITY_CVARS do
                local sgName = SCALABILITY_CVARS[i]
                local lvl = tonumber(sgMap[sgName])
                if lvl ~= nil then
                    lvl = math.max(0, math.min(3, math.floor(lvl + 0.5)))
                    local ok, st = SetCVarVerified(sgName, lvl, "int", false, "exact", State.original_sg)
                    TallyResult(ok, st, counts)
                end
            end

            local mods = (type(target.data) == "table" and type(target.data.modules) == "table") and target.data.modules or {}
            ppCfgEff = BuildEffectiveModuleCfg(Config.postprocess, mods.postprocess)
            cmCfgEff = BuildEffectiveModuleCfg(Config.custom_maps, mods.custom_maps)
            cosCfgEff = BuildEffectiveModuleCfg(Config.cosmetics, mods.cosmetics)
        else
            local sgLevel = SCALABILITY_LEVELS[norm]
            if sgLevel ~= nil then
                for i = 1, #SCALABILITY_CVARS do
                    local sgName = SCALABILITY_CVARS[i]
                    local ok, st = SetCVarVerified(sgName, sgLevel, "int", false, "exact", State.original_sg)
                    TallyResult(ok, st, counts)
                end
            end
        end

        -- Stage A3: Apply hidden / custom CVars AFTER sg.*
        for i = 1, #targetList do
            local item = targetList[i]
            State.applied_hidden_names[item.name] = true
            local ok, st = SetCVarVerified(item.name, item.value, item.kind, false, item.dir, State.original_hidden)
            TallyResult(ok, st, counts)
        end
    end

    -- Stage B: Submodules
    State.last_pp_result = PostProcess.Apply(norm, ppCfgEff)
    State.last_cm_result = CustomMaps.Apply(norm, cmCfgEff)
    State.last_cos_result = Cosmetics.Apply(norm, cosCfgEff)

    State.initial_applied = true

    if not opts.quiet_event then
        Core.RecordEvent(MOD_NAME, "apply_preset", {
            preset = norm,
            kind = target.kind,
            reason = State.last_apply_reason,
            ok = counts.ok,
            diff_skip = counts.diff_skip,
            locked = counts.locked,
            pp_mod = State.last_pp_result.pp_modified or 0,
            cm_mod = State.last_cm_result.meshes_modified or 0,
            cos_mod = State.last_cos_result.throttled or 0,
        })
    end

    DebugLog(string.format("Applied %s preset='%s' (%s): OK=%d DIFF_SKIP=%d LOCKED=%d",
        target.kind, norm, State.last_apply_reason, counts.ok, counts.diff_skip, counts.locked))

    return {
        preset = norm,
        kind = target.kind,
        ok = counts.ok,
        diff_skip = counts.diff_skip,
        locked = counts.locked,
    }
end

--------------------------------------------------------------------------------
-- 6. Native Telemetry Reader (UGF1047PerformanceStatSubsystem, O(1))
--------------------------------------------------------------------------------

local function StaticFindSafe(path)
    local ok, obj = pcall(StaticFindObject, path)
    if ok and Core.IsValidObj(obj) then return obj end
    return nil
end

local function ResolvePerfStatSubsystem()
    if Core.IsValidObj(Telemetry.stat_sub) then
        return Telemetry.stat_sub
    end
    if Telemetry.stat_sub_scanned then
        return nil
    end

    local pc = Core.GetLocalPlayerController(false)
    local gs = EngineCtx:GetGameState(false)
    local world = EngineCtx:GetWorld(false)
    local lp = Core.GetLocalPlayer(false)
    local ctxObj = Core.IsValidObj(pc) and pc
        or (Core.IsValidObj(gs) and gs
        or (Core.IsValidObj(world) and world or lp))

    if Core.IsValidObj(ctxObj) then
        if not Core.IsValidObj(Telemetry.sub_lib) then
            Telemetry.sub_lib = StaticFindSafe("/Script/Engine.Default__SubsystemBlueprintLibrary")
        end
        if not Core.IsValidObj(Telemetry.stat_sub_class) then
            Telemetry.stat_sub_class = StaticFindSafe("/Script/GameFramework1047.GF1047PerformanceStatSubsystem")
        end
        if Core.IsValidObj(Telemetry.sub_lib) and Core.IsValidObj(Telemetry.stat_sub_class) then
            local okS, sub = Core.SafeCall(Telemetry.sub_lib, "GetGameInstanceSubsystem", ctxObj, Telemetry.stat_sub_class)
            if okS and Core.IsValidObj(sub) then
                Telemetry.stat_sub = sub
                Telemetry.stat_sub_scanned = true
                return sub
            end
        end
    end

    Telemetry.stat_sub_scanned = true
    return nil
end

local function ReadPerfStatMs(sub, enumId)
    if not Core.IsValidObj(sub) or Telemetry.stat_fn_name == false then
        return nil
    end

    local val = nil
    if Telemetry.stat_fn_name then
        local ok, res = Core.SafeCall(sub, Telemetry.stat_fn_name, enumId)
        if ok and type(res) == "number" then val = res end
    else
        for _, candidate in ipairs({ "GetStat", "GetCachedStat" }) do
            local ok, res = Core.SafeCall(sub, candidate, enumId)
            if ok and type(res) == "number" then
                Telemetry.stat_fn_name = candidate
                val = res
                break
            end
        end
        if not Telemetry.stat_fn_name then
            Telemetry.stat_fn_name = false
            return nil
        end
    end

    if type(val) ~= "number" then return nil end
    if enumId >= 2 and enumId <= 7 and val > 0 and val < 0.5 then
        val = val * 1000.0
    end
    return val
end

local function SampleLiveTelemetry()
    local sub = ResolvePerfStatSubsystem()
    if not Core.IsValidObj(sub) then return nil end
    return {
        client_fps = ReadPerfStatMs(sub, 0),
        idle_ms = ReadPerfStatMs(sub, 2),
        frame_ms = ReadPerfStatMs(sub, 3),
        gt_ms = ReadPerfStatMs(sub, 4),
        rt_ms = ReadPerfStatMs(sub, 5),
        rhi_ms = ReadPerfStatMs(sub, 6),
        gpu_ms = ReadPerfStatMs(sub, 7),
    }
end

local function ClassifyBottleneck(gtMs, rtMs, gpuMs)
    local topVal, secondVal = 0.0, 0.0
    local topName = nil
    if type(gtMs) == "number" and gtMs > 0 then
        topVal, topName = gtMs, "GameThread"
    end
    if type(rtMs) == "number" and rtMs > 0 then
        if rtMs > topVal then
            secondVal = topVal
            topVal, topName = rtMs, "RenderThread"
        elseif rtMs > secondVal then
            secondVal = rtMs
        end
    end
    if type(gpuMs) == "number" and gpuMs > 0 then
        if gpuMs > topVal then
            secondVal = topVal
            topVal, topName = gpuMs, "GPU"
        elseif gpuMs > secondVal then
            secondVal = gpuMs
        end
    end
    if not topName then return "N/A" end
    if secondVal > 0 and topVal > 0 and ((topVal - secondVal) / topVal) <= 0.10 then
        return "Balanced"
    end
    return topName
end

--------------------------------------------------------------------------------
-- 7. /bench A/B Benchmark Engine (Any Two Tiers: e.g. extralow vs off or ultra)
--------------------------------------------------------------------------------

local function FmtNum(v, dec)
    if type(v) ~= "number" then return "n/a" end
    return string.format("%." .. tostring(dec or 1) .. "f", v)
end

local function PctDelta(baseVal, newVal)
    if type(baseVal) ~= "number" or type(newVal) ~= "number" or baseVal == 0 then
        return "n/a"
    end
    local pct = ((newVal - baseVal) / baseVal) * 100.0
    return string.format("%+.1f%%", pct)
end

local function AbortBenchmark(reasonMsg)
    if not Bench.active then return end
    Bench.active = false
    Bench.phase = "aborted"
    Bench.gen = Bench.gen + 1
    local restoreTarget = Bench.orig_target or Bench.orig_preset or Config.preset or "off"
    ApplyPreset(restoreTarget, "bench_abort", { quiet_event = true, use_cached_custom = true })
    if reasonMsg then
        Core.ChatLocal(MOD_NAME, "[Bench] " .. tostring(reasonMsg), { always_show = true })
    end
end

local function RunBenchPhase(phaseName, presetTarget, durationSec, settleMs, sampleMs, myGen, onComplete)
    if not Bench.active or Bench.gen ~= myGen then return end
    local presetName = (type(presetTarget) == "table") and presetTarget.name or tostring(presetTarget)
    Bench.phase = phaseName
    ApplyPreset(presetTarget, "bench_" .. phaseName, { quiet_event = true })
    SyncCoexistenceVars(presetName, true)

    Core.DelayGameThread(settleMs, function()
        if not Bench.active or Bench.gen ~= myGen then return end

        local function BeginSampling()
            if not Bench.active or Bench.gen ~= myGen then return end

            local ksl = EngineCtx:GetKismetSystemLibrary()
            local startClock = os.clock()
            local prevClock = startClock
            local startFrame = nil
            local prevFrame = nil
            if Core.IsValidObj(ksl) then
                local okF, fc = Core.SafeCall(ksl, "GetFrameCount")
                if okF and type(fc) == "number" then
                    startFrame = fc
                    prevFrame = fc
                end
            end

            local frameMsSamples = {}
            local sumFrame, cntFrame = 0.0, 0
            local sumIdle, cntIdle = 0.0, 0
            local sumGt, cntGt = 0.0, 0
            local sumRt, cntRt = 0.0, 0
            local sumRhi, cntRhi = 0.0, 0
            local sumGpu, cntGpu = 0.0, 0
            local sumCfps, cntCfps = 0.0, 0

            Core.LoopGameThread(sampleMs, function()
                if not Bench.active or Bench.gen ~= myGen then
                    return true
                end

                local now = os.clock()
                local curFrame = nil
                if Core.IsValidObj(ksl) then
                    local okF, fc = Core.SafeCall(ksl, "GetFrameCount")
                    if okF and type(fc) == "number" then curFrame = fc end
                end

                local tel = SampleLiveTelemetry()
                local sampleFrameMs = nil
                if tel and type(tel.frame_ms) == "number" and tel.frame_ms > 0 then
                    sampleFrameMs = tel.frame_ms
                elseif curFrame and prevFrame and (curFrame - prevFrame) > 0 and (now - prevClock) > 0.001 then
                    sampleFrameMs = ((now - prevClock) * 1000.0) / (curFrame - prevFrame)
                end

                if sampleFrameMs and sampleFrameMs > 0 then
                    frameMsSamples[#frameMsSamples + 1] = sampleFrameMs
                    sumFrame = sumFrame + sampleFrameMs
                    cntFrame = cntFrame + 1
                end

                if tel then
                    if type(tel.idle_ms) == "number" and tel.idle_ms >= 0 then
                        sumIdle = sumIdle + tel.idle_ms
                        cntIdle = cntIdle + 1
                    end
                    if type(tel.gt_ms) == "number" and tel.gt_ms > 0 then
                        sumGt = sumGt + tel.gt_ms
                        cntGt = cntGt + 1
                    end
                    if type(tel.rt_ms) == "number" and tel.rt_ms > 0 then
                        sumRt = sumRt + tel.rt_ms
                        cntRt = cntRt + 1
                    end
                    if type(tel.rhi_ms) == "number" and tel.rhi_ms > 0 then
                        sumRhi = sumRhi + tel.rhi_ms
                        cntRhi = cntRhi + 1
                    end
                    if type(tel.gpu_ms) == "number" and tel.gpu_ms > 0 then
                        sumGpu = sumGpu + tel.gpu_ms
                        cntGpu = cntGpu + 1
                    end
                    if type(tel.client_fps) == "number" and tel.client_fps > 0 then
                        sumCfps = sumCfps + tel.client_fps
                        cntCfps = cntCfps + 1
                    end
                end

                prevClock = now
                if curFrame then prevFrame = curFrame end

                if (now - startClock) >= durationSec then
                    local totalDt = math.max(0.01, now - startClock)
                    local avgFps = nil
                    if startFrame and curFrame and curFrame > startFrame then
                        avgFps = (curFrame - startFrame) / totalDt
                    elseif cntCfps > 0 then
                        avgFps = sumCfps / cntCfps
                    elseif cntFrame > 0 then
                        avgFps = 1000.0 / (sumFrame / cntFrame)
                    end

                    local low1Fps = nil
                    if #frameMsSamples > 0 then
                        table.sort(frameMsSamples, function(a, b) return a > b end)
                        local topN = math.max(1, math.ceil(#frameMsSamples * 0.01))
                        local worstSum = 0.0
                        for i = 1, topN do
                            worstSum = worstSum + frameMsSamples[i]
                        end
                        local worstAvgMs = worstSum / topN
                        if worstAvgMs > 0 then
                            low1Fps = 1000.0 / worstAvgMs
                        end
                    end

                    local avgIdle = cntIdle > 0 and (sumIdle / cntIdle) or nil
                    local avgGt = cntGt > 0 and (sumGt / cntGt) or nil
                    local avgRt = cntRt > 0 and (sumRt / cntRt) or nil
                    local avgRhi = cntRhi > 0 and (sumRhi / cntRhi) or nil
                    local avgGpu = cntGpu > 0 and (sumGpu / cntGpu) or nil
                    local avgFm = cntFrame > 0 and (sumFrame / cntFrame) or nil
                    local maxThreadMs = math.max(avgGt or 0, avgRt or 0, avgRhi or 0, avgGpu or 0)
                    local effectiveFps = (maxThreadMs > 0) and (1000.0 / maxThreadMs) or nil

                    onComplete({
                        preset = presetName,
                        elapsed_sec = tonumber(string.format("%.2f", totalDt)),
                        samples = #frameMsSamples,
                        avg_fps = avgFps and tonumber(string.format("%.1f", avgFps)) or nil,
                        effective_fps = effectiveFps and tonumber(string.format("%.1f", effectiveFps)) or nil,
                        low_1pct_fps = low1Fps and tonumber(string.format("%.1f", low1Fps)) or nil,
                        frame_ms = avgFm and tonumber(string.format("%.2f", avgFm)) or nil,
                        idle_ms = avgIdle and tonumber(string.format("%.2f", avgIdle)) or nil,
                        gt_ms = avgGt and tonumber(string.format("%.2f", avgGt)) or nil,
                        rt_ms = avgRt and tonumber(string.format("%.2f", avgRt)) or nil,
                        rhi_ms = avgRhi and tonumber(string.format("%.2f", avgRhi)) or nil,
                        gpu_ms = avgGpu and tonumber(string.format("%.2f", avgGpu)) or nil,
                        bottleneck = ClassifyBottleneck(avgGt, avgRt, avgGpu),
                        custom_maps = CustomMaps.GetInspectData(),
                        cosmetics = Cosmetics.GetInspectData(),
                    })
                    return true
                end
                return false
            end, { tag = "BetterPerf:Bench", no_stagger = true })
        end

        local cmData = CustomMaps.GetInspectData()
        if cmData and cmData.pass_in_progress == true then
            local waitStart = os.clock()
            Core.LoopGameThread(100, function()
                if not Bench.active or Bench.gen ~= myGen then
                    return true
                end
                local curCm = CustomMaps.GetInspectData()
                if (curCm and curCm.pass_in_progress ~= true) or (os.clock() - waitStart) >= 15.0 then
                    BeginSampling()
                    return true
                end
                return false
            end, { tag = "BetterPerf:BenchWait", no_stagger = true })
        else
            BeginSampling()
        end
    end)
end

local function StartBenchmark(targetA, targetB, durationSec)
    if Bench.active then
        Core.ChatLocal(MOD_NAME, "[Bench] Benchmark already running (phase=" .. tostring(Bench.phase) .. "). Use /bench stop to abort.", { always_show = true })
        return
    end
    if Config.enabled == false then
        Core.ChatLocal(MOD_NAME, "[Bench] BetterPerf is disabled in config.json.", { always_show = true })
        return
    end

    local presetA = (type(targetA) == "table") and targetA.name or tostring(targetA)
    local presetB = (type(targetB) == "table") and targetB.name or tostring(targetB)

    Bench.active = true
    Bench.gen = Bench.gen + 1
    local myGen = Bench.gen
    Bench.orig_preset = State.active_preset
    Bench.orig_target = (State.active_preset_kind == "custom" and State.active_custom_data)
        and { kind = "custom", name = State.active_preset, data = State.active_custom_data }
        or { kind = "builtin", name = State.active_preset }
    Bench.preset_a = presetA
    Bench.preset_b = presetB
    Bench.duration_sec = durationSec

    local benchCfg = type(Config.bench) == "table" and Config.bench or {}
    local settleMs = math.max(500, math.floor((tonumber(benchCfg.settle_seconds) or 2.0) * 1000))
    local sampleMs = math.max(16, math.floor(tonumber(benchCfg.sample_interval_ms) or 50))

    Core.ChatLocal(MOD_NAME, string.format(
        "[Bench] Starting A/B benchmark: '%s' vs '%s' (%ds each + %.1fs settle). Keep game focused & camera steady...",
        presetA, presetB, durationSec, settleMs / 1000.0), { always_show = true })

    Core.RecordEvent(MOD_NAME, "bench_start", {
        preset_a = presetA,
        preset_b = presetB,
        duration_sec = durationSec,
        map = EngineCtx:GetCurrentMapPath() or "",
    })

    RunBenchPhase("phase_a_" .. presetA, targetA, durationSec, settleMs, sampleMs, myGen, function(resA)
        if not Bench.active or Bench.gen ~= myGen then return end
        local phaseACustomMaps = resA.custom_maps
        local phaseACosmetics = resA.cosmetics
        resA.custom_maps = nil
        resA.cosmetics = nil

        Core.ChatLocal(MOD_NAME, string.format(
            "[Bench] Phase A (%s) done: Avg=%s FPS (Eff=%s) | 1%%Low=%s | GT=%sms GPU=%sms Idle=%sms. Switching to '%s'...",
            presetA, FmtNum(resA.avg_fps, 1), FmtNum(resA.effective_fps, 1), FmtNum(resA.low_1pct_fps, 1),
            FmtNum(resA.gt_ms, 2), FmtNum(resA.gpu_ms, 2), FmtNum(resA.idle_ms, 1), presetB), { always_show = true })

        RunBenchPhase("phase_b_" .. presetB, targetB, durationSec, settleMs, sampleMs, myGen, function(resB)
            if not Bench.active or Bench.gen ~= myGen then return end
            resB.custom_maps = nil
            resB.cosmetics = nil

            Bench.active = false
            Bench.phase = "complete"
            local restorePreset = Bench.orig_target or Bench.orig_preset or Config.preset or "off"
            ApplyPreset(restorePreset, "bench_complete", { quiet_event = true, use_cached_custom = true })

            local summaryText = string.format(
                "[Bench %s vs %s | %ds]\nAvg FPS: %s -> %s (%s) | Eff FPS: %s -> %s (%s) | 1%% Low: %s -> %s (%s)\nGPU: %s -> %s ms (%s) | GT: %s -> %s ms (%s) | RT: %s -> %s ms | Idle: %s / %s ms",
                presetA, presetB, durationSec,
                FmtNum(resB.avg_fps, 1), FmtNum(resA.avg_fps, 1), PctDelta(resB.avg_fps, resA.avg_fps),
                FmtNum(resB.effective_fps, 1), FmtNum(resA.effective_fps, 1), PctDelta(resB.effective_fps, resA.effective_fps),
                FmtNum(resB.low_1pct_fps, 1), FmtNum(resA.low_1pct_fps, 1), PctDelta(resB.low_1pct_fps, resA.low_1pct_fps),
                FmtNum(resB.gpu_ms, 2), FmtNum(resA.gpu_ms, 2), PctDelta(resB.gpu_ms, resA.gpu_ms),
                FmtNum(resB.gt_ms, 2), FmtNum(resA.gt_ms, 2), PctDelta(resB.gt_ms, resA.gt_ms),
                FmtNum(resB.rt_ms, 2), FmtNum(resA.rt_ms, 2),
                FmtNum(resB.idle_ms, 1), FmtNum(resA.idle_ms, 1)
            )
            if (resA.idle_ms or 0) > 5.0 or (resB.idle_ms or 0) > 5.0 then
                summaryText = summaryText .. string.format(
                    "\n[Warn] Frame-cap/unfocused window detected (Idle=%s/%sms) — keep game focused for uncapped FPS.",
                    FmtNum(resB.idle_ms, 1), FmtNum(resA.idle_ms, 1))
            end

            local inspectDir = Core.ResolveInspectDir()
            Core.EnsureDir(inspectDir)
            local outPath = inspectDir .. "bench_BetterPerf.json"
            local report = {
                mod = MOD_NAME,
                version = VERSION,
                timestamp_utc = os.date("!%Y-%m-%dT%H:%M:%SZ"),
                map_path = EngineCtx:GetCurrentMapPath() or "",
                preset_a = presetA,
                preset_b = presetB,
                duration_sec = durationSec,
                settle_ms = settleMs,
                baseline = resB,
                target = resA,
                deltas = {
                    avg_fps_pct = PctDelta(resB.avg_fps, resA.avg_fps),
                    effective_fps_pct = PctDelta(resB.effective_fps, resA.effective_fps),
                    low_1pct_fps_pct = PctDelta(resB.low_1pct_fps, resA.low_1pct_fps),
                    gpu_ms_pct = PctDelta(resB.gpu_ms, resA.gpu_ms),
                    gt_ms_pct = PctDelta(resB.gt_ms, resA.gt_ms),
                    rt_ms_pct = PctDelta(resB.rt_ms, resA.rt_ms),
                },
                custom_maps = phaseACustomMaps or CustomMaps.GetInspectData(),
                cosmetics = phaseACosmetics or Cosmetics.GetInspectData(),
            }
            Core.WriteJsonFile(outPath, report)

            Bench.last_report_path = outPath
            Bench.last_summary = report.deltas

            Core.RecordEvent(MOD_NAME, "bench_complete", {
                preset_a = presetA,
                preset_b = presetB,
                baseline_fps = resB.avg_fps,
                target_fps = resA.avg_fps,
                effective_delta = report.deltas.effective_fps_pct,
                delta = report.deltas.avg_fps_pct,
                report_path = outPath,
            })

            Core.ChatLocal(MOD_NAME, summaryText .. "\nSaved -> _inspect/bench_BetterPerf.json", { always_show = true })
        end)
    end)
end

--------------------------------------------------------------------------------
-- 8. Inspect & Audit Helpers
--------------------------------------------------------------------------------

local function BuildCVarAudit()
    local counts = { OK = 0, DIFF_SKIP = 0, LOCKED = 0, RESTORED = 0, UNVERIFIED = 0, OTHER = 0 }
    local lockedList = {}
    local entries = {}

    local keys = {}
    for name, _ in pairs(State.cvar_records) do
        keys[#keys + 1] = name
    end
    table.sort(keys)

    for i = 1, #keys do
        local rec = State.cvar_records[keys[i]]
        entries[#entries + 1] = rec
        local st = tostring(rec.status or "")
        if st == "OK" then
            counts.OK = counts.OK + 1
        elseif st == "DIFF_SKIP" then
            counts.DIFF_SKIP = counts.DIFF_SKIP + 1
        elseif st == "LOCKED" then
            counts.LOCKED = counts.LOCKED + 1
            lockedList[#lockedList + 1] = rec.name
        elseif st == "RESTORED" or st == "RESTORED(diff-skip)" then
            counts.RESTORED = counts.RESTORED + 1
        elseif st == "UNVERIFIED" then
            counts.UNVERIFIED = counts.UNVERIFIED + 1
        else
            counts.OTHER = counts.OTHER + 1
        end
    end

    return counts, lockedList, entries
end

local function ReadLiveScalabilitySnapshot()
    local ksl = EngineCtx:GetKismetSystemLibrary()
    if not Core.IsValidObj(ksl) then return nil end
    local snap = {}
    for i = 1, #SCALABILITY_CVARS do
        local name = SCALABILITY_CVARS[i]
        local ok, val = ReadCVarValue(ksl, name, "int")
        if ok then snap[name] = val end
    end
    return snap
end

--------------------------------------------------------------------------------
-- 9. Reborn Core v2.1.0 Registration (/bperf, /bench, Reload, Inspect, Transition)
--------------------------------------------------------------------------------

LoadConfig()
PostProcess.Init({ Core = Core, Engine = EngineCtx, Log = Log, DebugLog = DebugLog })
CustomMaps.Init({ Core = Core, Engine = EngineCtx, Log = Log, DebugLog = DebugLog })
Cosmetics.Init({ Core = Core, Engine = EngineCtx, Log = Log, DebugLog = DebugLog })
SyncCoexistenceVars(Config.enabled == false and "off" or Config.preset, false)

local function SwitchPresetFromCommand(resolvedTarget)
    if Bench.active then
        AbortBenchmark("Aborted due to manual tier switch.")
    end
    Config.enabled = true
    if Config.save_preset_on_command == true then
        Config.preset = resolvedTarget.name
        SaveConfig()
    end
    local res = ApplyPreset(resolvedTarget, "command:/bperf")
    local sgTag = (res.kind == "custom") and "custom"
        or ((SCALABILITY_LEVELS[res.preset] ~= nil) and ("sg=" .. tostring(SCALABILITY_LEVELS[res.preset])) or "user-baseline")
    Core.ChatLocal(MOD_NAME, string.format(
        "Preset -> %s (%s) | OK=%d Skip=%d Locked=%d | PP=%d CM=%d Cos=%d (RAM-only)",
        res.preset, sgTag, res.ok, res.diff_skip, res.locked,
        State.last_pp_result.pp_modified or 0,
        State.last_cm_result.meshes_modified or 0,
        State.last_cos_result.throttled or 0), { always_show = true })
end

Core.RegisterCommand(MOD_NAME, "bperf", function(args)
    local sub = Core.Trim(tostring((args and args[1]) or "status")):lower()

    -- Direct shorthand: `/bp ultra`, `/bp high`, ..., OR `/bp <custom_preset_name>`
    local directBuiltin = NormalizePreset(sub)
    if directBuiltin then
        SwitchPresetFromCommand({ kind = "builtin", name = directBuiltin })
        return
    end
    if not RESERVED_PRESET_NAMES[sub] then
        local customTarget = ResolvePresetTarget(sub)
        if customTarget then
            SwitchPresetFromCommand(customTarget)
            return
        end
    end

    if sub == "status" then
        local counts, lockedList = BuildCVarAudit()
        local pp = PostProcess.GetInspectData()
        local cm = CustomMaps.GetInspectData()
        local cos = Cosmetics.GetInspectData()
        local coexActive = Core.GetSharedVar("SG2_BETTERPERF_ACTIVE")
        Core.ChatLocal(MOD_NAME, string.format(
            "Preset=%s (%s, startup=%s) | CVars: OK=%d Skip=%d Locked=%d | PP=%d/%d | CustomMap=%s (meshes=%d, editGuard=%s) | Cosmetics=%d | Coexist=%s",
            tostring(State.active_preset), tostring(State.active_preset_kind), tostring(Config.preset),
            counts.OK, counts.DIFF_SKIP, #lockedList,
            pp.pp_volumes_modified or 0, pp.pp_volumes_scanned or 0,
            tostring(cm.is_custom_map), cm.meshes_modified or 0, tostring(cm.edit_mode_protected),
            cos.throttled_count or 0, tostring(coexActive == true)), { always_show = true })
        return
    end

    if sub == "preset" or sub == "tier" then
        local target, err = ResolvePresetTarget((args and args[2]) or "")
        if not target then
            Core.ChatLocal(MOD_NAME, tostring(err or "Usage: /bp <off|ultra|high|medium|low|extralow|custom_name>"), { always_show = true })
            return
        end
        SwitchPresetFromCommand(target)
        return
    end

    if sub == "export" or sub == "save" then
        local rawName = Core.Trim(tostring((args and args[2]) or ""))
        if #rawName == 0 then
            if sub == "save" then
                Config.preset = State.active_preset
                Config.enabled = true
                SaveConfig()
                Core.ChatLocal(MOD_NAME, "Saved startup preset -> '" .. tostring(Config.preset) .. "' in BetterPerf/config.json.", { always_show = true })
            else
                Core.ChatLocal(MOD_NAME, "Usage: /bp export <name>  (saves current live graphics/CVar state to BetterPerf/presets/<name>.json)", { always_show = true })
            end
            return
        end
        local okExp, cleanName, outPath, err = ExportCustomPreset(rawName)
        if okExp then
            Core.ChatLocal(MOD_NAME, string.format(
                "Exported live settings -> '%s' (presets/%s.json). Load anytime with /bp %s or /bp load %s",
                cleanName, cleanName, cleanName, cleanName), { always_show = true })
        else
            Core.ChatLocal(MOD_NAME, "Export failed: " .. tostring(err), { always_show = true })
        end
        return
    end

    if sub == "load" or sub == "import" then
        local rawName = Core.Trim(tostring((args and args[2]) or ""))
        if #rawName == 0 then
            Core.ChatLocal(MOD_NAME, "Usage: /bp load <name>  (loads BetterPerf/presets/<name>.json)", { always_show = true })
            return
        end
        local data, cleanName, _, err = LoadCustomPresetFile(rawName)
        if not data then
            Core.ChatLocal(MOD_NAME, "Load failed: " .. tostring(err), { always_show = true })
            return
        end
        SwitchPresetFromCommand({ kind = "custom", name = cleanName, data = data })
        return
    end

    if sub == "presets" or sub == "list" then
        local customList = LoadPresetIndex()
        local customStr = (#customList > 0) and table.concat(customList, ", ") or "none (use /bp export <name>)"
        Core.ChatLocal(MOD_NAME, string.format(
            "Built-in: off, ultra, high, medium, low, extralow\nCustom (presets/*.json): %s\nActive: %s (%s) | Startup default: %s",
            customStr, tostring(State.active_preset), tostring(State.active_preset_kind), tostring(Config.preset)), { always_show = true })
        return
    end

    if sub == "delete" or sub == "remove" then
        local rawName = Core.Trim(tostring((args and args[2]) or ""))
        if #rawName == 0 then
            Core.ChatLocal(MOD_NAME, "Usage: /bp delete <name>", { always_show = true })
            return
        end
        local okDel, cleanName, err = DeleteCustomPreset(rawName)
        if okDel then
            if Config.preset == cleanName then
                Config.preset = "off"
                SaveConfig()
            end
            if State.active_preset_kind == "custom" and State.active_preset == cleanName then
                ApplyPreset("off", "preset_deleted")
            end
            Core.ChatLocal(MOD_NAME, "Deleted custom preset '" .. tostring(cleanName) .. "'.", { always_show = true })
        else
            Core.ChatLocal(MOD_NAME, "Delete failed: " .. tostring(err), { always_show = true })
        end
        return
    end

    if sub == "default" then
        local rawName = Core.Trim(tostring((args and args[2]) or ""))
        if #rawName == 0 then
            Core.ChatLocal(MOD_NAME, "Current startup default: '" .. tostring(Config.preset) .. "'. Usage: /bp default <off|tier|custom_name>", { always_show = true })
            return
        end
        local target, err = ResolvePresetTarget(rawName)
        if not target then
            Core.ChatLocal(MOD_NAME, "Default failed: " .. tostring(err or "unknown preset"), { always_show = true })
            return
        end
        Config.preset = target.name
        Config.enabled = true
        SaveConfig()
        Core.ChatLocal(MOD_NAME, "Startup default set -> '" .. tostring(Config.preset) .. "' (" .. target.kind .. ").", { always_show = true })
        return
    end

    if sub == "custommaps" or sub == "cm" then
        local mode = Core.Trim(tostring((args and args[2]) or "")):lower()
        if mode ~= "on" and mode ~= "off" and mode ~= "auto" then
            Core.ChatLocal(MOD_NAME, "Usage: /bp custommaps <auto|on|off> (currently: " .. tostring(Config.custom_maps.enabled) .. ")", { always_show = true })
            return
        end
        Config.custom_maps.enabled = (mode == "auto") and "auto" or (mode == "on")
        SaveConfig()
        State.last_cm_result = CustomMaps.Apply(State.active_preset, Config.custom_maps)
        Core.RecordEvent(MOD_NAME, "toggle_custommaps", { mode = Config.custom_maps.enabled })
        Core.ChatLocal(MOD_NAME, "CustomMaps pass -> " .. tostring(Config.custom_maps.enabled), { always_show = true })
        return
    end

    if sub == "cosmetics" or sub == "cos" then
        local mode = Core.Trim(tostring((args and args[2]) or "")):lower()
        if mode ~= "on" and mode ~= "off" and mode ~= "auto" then
            Core.ChatLocal(MOD_NAME, "Usage: /bp cosmetics <auto|on|off> (currently: " .. tostring(Config.cosmetics.enabled) .. ")", { always_show = true })
            return
        end
        Config.cosmetics.enabled = (mode == "auto") and "auto" or (mode == "on")
        SaveConfig()
        State.last_cos_result = Cosmetics.Apply(State.active_preset, Config.cosmetics)
        Core.RecordEvent(MOD_NAME, "toggle_cosmetics", { mode = Config.cosmetics.enabled })
        Core.ChatLocal(MOD_NAME, "Cosmetic tick census -> " .. tostring(Config.cosmetics.enabled), { always_show = true })
        return
    end

    if sub == "cvars" then
        local counts, lockedList = BuildCVarAudit()
        local lockedStr = #lockedList > 0 and table.concat(lockedList, ", ") or "none"
        Core.ChatLocal(MOD_NAME, string.format(
            "CVar Readback Audit: OK=%d | DIFF_SKIP=%d | LOCKED=%d | RESTORED=%d | UNVERIFIED=%d | Writes=%d | Locked=[%s] (full list -> /inspect BetterPerf)",
            counts.OK, counts.DIFF_SKIP, #lockedList, counts.RESTORED, counts.UNVERIFIED, State.cvar_writes, lockedStr), { always_show = true })
        return
    end

    Core.ChatLocal(MOD_NAME, "Usage: /bp <off|ultra|high|medium|low|extralow|custom> | /bp [export <name>|load <name>|presets|delete <name>|default <name>|status|cvars]", { always_show = true })
end, {
    aliases = { "bp", "betterperf" },
    usage = "/bp <tier|custom> | /bp [export <name>|load <name>|presets|delete <name>|default <name>|status|custommaps|cosmetics|cvars]",
    description = "Switch UE5 scalability tiers in RAM and export/import custom presets (BetterPerf/presets/*.json)",
})

Core.RegisterCommand(MOD_NAME, "bench", function(args)
    local a1 = Core.Trim(tostring((args and args[1]) or "")):lower()
    local a2 = Core.Trim(tostring((args and args[2]) or "")):lower()
    local a3 = Core.Trim(tostring((args and args[3]) or "")):lower()

    if a1 == "stop" or a1 == "cancel" then
        if Bench.active then
            AbortBenchmark("Stopped by user.")
        else
            Core.ChatLocal(MOD_NAME, "[Bench] No benchmark is currently running.", { always_show = true })
        end
        return
    end

    if a1 == "status" then
        Core.ChatLocal(MOD_NAME, string.format("[Bench] active=%s phase=%s (%s vs %s)",
            tostring(Bench.active), tostring(Bench.phase), tostring(Bench.preset_a), tostring(Bench.preset_b)), { always_show = true })
        return
    end

    local defaultSec = math.max(3, math.min(60, math.floor(tonumber((Config.bench or {}).default_seconds) or 10)))
    local targetA = (State.active_preset ~= "off")
        and ((State.active_preset_kind == "custom" and State.active_custom_data)
            and { kind = "custom", name = State.active_preset, data = State.active_custom_data }
            or { kind = "builtin", name = State.active_preset })
        or { kind = "builtin", name = "extralow" }
    local targetB = { kind = "builtin", name = "off" }
    local durationSec = defaultSec

    if #a1 > 0 then
        local num1 = tonumber(a1)
        if num1 then
            durationSec = math.max(3, math.min(60, math.floor(num1)))
        else
            local p1, err1 = ResolvePresetTarget(a1)
            if not p1 then
                Core.ChatLocal(MOD_NAME, tostring(err1 or "Usage: /bench [tier_or_custom] [baseline] [seconds] | /bench stop"), { always_show = true })
                return
            end
            targetA = p1
            if #a2 > 0 then
                local num2 = tonumber(a2)
                if num2 then
                    durationSec = math.max(3, math.min(60, math.floor(num2)))
                else
                    local p2, err2 = ResolvePresetTarget(a2)
                    if not p2 then
                        Core.ChatLocal(MOD_NAME, tostring(err2 or "Usage: /bench [presetA] [presetB] [seconds]"), { always_show = true })
                        return
                    end
                    targetB = p2
                    if #a3 > 0 and tonumber(a3) then
                        durationSec = math.max(3, math.min(60, math.floor(tonumber(a3))))
                    end
                end
            end
        end
    end

    if targetA.name == targetB.name and targetA.kind == targetB.kind then
        Core.ChatLocal(MOD_NAME, "[Bench] Pick two different presets/tiers to compare (e.g. /bench extralow ultra).", { always_show = true })
        return
    end

    StartBenchmark(targetA, targetB, durationSec)
end, {
    usage = "/bench [tier_or_custom] [baseline] [seconds]",
    description = "Run A/B FPS & frame-time benchmark between any two tiers or custom presets",
})

Core.RegisterReload(MOD_NAME, function(reason)
    if Bench.active then
        AbortBenchmark("Aborted due to reload (" .. tostring(reason) .. ").")
    end
    LoadConfig()
    if Config.enabled == false then
        ApplyPreset("off", "reload_disabled:" .. tostring(reason or "reload"))
        return "disabled (restored off)"
    end
    local target = State.initial_applied and State.active_preset or Config.preset
    if target == "off" and not State.initial_applied then
        SyncCoexistenceVars("off", false)
        return "tier=off (user settings untouched)"
    end
    local res = ApplyPreset(target, "reload:" .. tostring(reason or "reload"))
    return string.format("preset=%s (%s, OK=%d, Skip=%d, Locked=%d)", res.preset, res.kind, res.ok, res.diff_skip, res.locked)
end)

Core.RegisterInspect(MOD_NAME, function()
    local counts, lockedList, entries = BuildCVarAudit()
    return {
        version = VERSION,
        enabled = Config.enabled ~= false,
        active_preset = State.active_preset,
        active_preset_kind = State.active_preset_kind,
        saved_startup_preset = Config.preset,
        custom_presets = LoadPresetIndex(),
        last_apply_reason = State.last_apply_reason,
        streaming_pool_mb_effective = ResolveStreamingPoolMB(),
        scalability_live = ReadLiveScalabilitySnapshot(),
        coexistence = {
            SG2_BETTERPERF_ACTIVE = Core.GetSharedVar("SG2_BETTERPERF_ACTIVE"),
            SG2_BETTERPERF_PRESET = Core.GetSharedVar("SG2_BETTERPERF_PRESET"),
        },
        config = Core.DeepCopy(Config),
        cvars = {
            writes = State.cvar_writes,
            diff_skips = State.cvar_diff_skips,
            locked_hits = State.cvar_locked_hits,
            summary = counts,
            locked_list = lockedList,
            entries = entries,
        },
        postprocess = PostProcess.GetInspectData(),
        custom_maps = CustomMaps.GetInspectData(),
        cosmetics = Cosmetics.GetInspectData(),
        bench = {
            active = Bench.active,
            phase = Bench.phase,
            last_report_path = Bench.last_report_path,
            last_summary = Bench.last_summary,
        },
        telemetry = SampleLiveTelemetry(),
    }
end)

Core.OnWorldTransition(MOD_NAME, function(info)
    State.transition_gen = State.transition_gen + 1
    local myGen = State.transition_gen

    if Bench.active then
        AbortBenchmark("World changed — benchmark aborted & preset restored.")
    end

    PostProcess.OnWorldTransition()
    CustomMaps.OnWorldTransition()
    Cosmetics.OnWorldTransition()

    local delayMs = math.max(250, math.floor(tonumber(Config.reapply_delay_ms) or 1500))
    Core.DelayGameThread(delayMs, function()
        if myGen ~= State.transition_gen or Bench.active then return end
        if Config.enabled == false or (State.active_preset_kind == "builtin" and State.active_preset == "off") then return end
        ApplyPreset(State.active_preset, "world_transition:" .. tostring(info and info.new_ctx or "unknown"), { use_cached_custom = true })
    end)

    -- One-shot delayed follow-up for late-streaming sublevels / Creative actors / Play-Mode spawn
    Core.DelayGameThread(4500, function()
        if myGen ~= State.transition_gen or Bench.active then return end
        if Config.enabled == false or (State.active_preset_kind == "builtin" and State.active_preset == "off") then return end
        local pp = PostProcess.GetInspectData()
        local cm = CustomMaps.GetInspectData()
        local needPP = ((pp.pp_volumes_scanned or 0) == 0)
        local needCM = (cm.is_custom_map == true and (cm.meshes_modified or 0) == 0)
        if needPP or needCM then
            local mods = (State.active_preset_kind == "custom" and State.active_custom_data and type(State.active_custom_data.modules) == "table")
                and State.active_custom_data.modules or nil
            local ppCfgEff = mods and BuildEffectiveModuleCfg(Config.postprocess, mods.postprocess) or Config.postprocess
            local cmCfgEff = mods and BuildEffectiveModuleCfg(Config.custom_maps, mods.custom_maps) or Config.custom_maps
            local cosCfgEff = mods and BuildEffectiveModuleCfg(Config.cosmetics, mods.cosmetics) or Config.cosmetics
            if needPP then
                State.last_pp_result = PostProcess.Apply(State.active_preset, ppCfgEff)
            end
            if needCM then
                State.last_cm_result = CustomMaps.Apply(State.active_preset, cmCfgEff)
            end
            State.last_cos_result = Cosmetics.Apply(State.active_preset, cosCfgEff)
            DebugLog(string.format("World-transition follow-up pass: PP=%d/%d CM=%d Cos=%d",
                State.last_pp_result.pp_modified or 0, PostProcess.GetInspectData().pp_volumes_scanned or 0,
                State.last_cm_result.meshes_modified or 0, State.last_cos_result.throttled or 0))
        end
    end)
end)

-- Startup: read-only baseline capture when preset=="off" (0 writes, 0 changes to user settings!)
Core.DelayGameThread(2500, function()
    local ksl = EngineCtx:GetKismetSystemLibrary()
    if Core.IsValidObj(ksl) then
        CaptureOriginalsIfNeeded(ksl, SCALABILITY_CVARS, State.original_sg)
        CaptureOriginalsIfNeeded(ksl, EXTRALOW_HIDDEN_CVARS, State.original_hidden)
    end

    if Config.enabled == false or Config.preset == "off" then
        State.active_preset = "off"
        SyncCoexistenceVars("off", false)
        return
    end

    if not Core.IsValidObj(ksl) then
        Core.DelayGameThread(3000, function()
            if Config.enabled ~= false and Config.preset ~= "off" and not Bench.active then
                ApplyPreset(Config.preset, "startup-retry")
            end
        end)
        return
    end
    ApplyPreset(Config.preset, "startup")
end)

Log(string.format("Loaded v%s (startup_tier=%s, RAM-only mode).",
    VERSION, tostring(Config.preset)))
