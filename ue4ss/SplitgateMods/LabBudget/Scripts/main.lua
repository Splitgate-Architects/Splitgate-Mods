-- ============================================================================
-- LabBudget (SplitgateMods)
-- Raises "The Lab" Map Editor budget cap (default 5,000 -> 10,000) via JSON config.
-- Reborn Core: `/reload LabBudget` (`F10`), `/inspect LabBudget`
-- ============================================================================

local MOD_NAME = "LabBudget"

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

local function Log(msg)
    print("[" .. MOD_NAME .. "] " .. tostring(msg) .. "\n")
end

local FALLBACK_CONFIG = {
    enabled = true,
    budget_limit = 10000,
    debug_logging = false,
}

local Config = {}
local EngineCtx = nil
local LastAppliedBefore = nil
local LastAppliedAfter = nil
local LastError = nil

local function LoadConfig()
    Config = Core.LoadJsonConfig(MOD_DIR .. "config.json", FALLBACK_CONFIG, Log)
    local migrated = false
    if Config.enable_reload_hotkey ~= nil then
        Config.enable_reload_hotkey = nil
        migrated = true
    end
    if Config.reload_hotkey ~= nil then
        Config.reload_hotkey = nil
        migrated = true
    end
    if migrated then
        Core.WriteJsonFile(MOD_DIR .. "config.json", Config)
        Log("Removed legacy reload_hotkey from LabBudget/config.json (handled by F10 / /reload).")
    end
end

local function ResolveBudgetConfigObj()
    local ok, cfg = pcall(StaticFindObject, "/Script/CreativeCore1047.Default__CC1047Config")
    if ok and Core.IsValidObj(cfg) then return cfg end
    return Core.FindFirstNonDefaultOf("CC1047Config")
end

local function ApplyBudget(reason)
    if not Config.enabled then
        return false, "disabled"
    end
    local target = math.floor(tonumber(Config.budget_limit) or 10000)
    if target < 100 then target = 5000 end

    local cfg = ResolveBudgetConfigObj()
    if not Core.IsValidObj(cfg) then
        if Config.debug_logging then
            Log("CC1047Config not loaded yet (" .. tostring(reason) .. ").")
        end
        return false, "CC1047Config not loaded"
    end

    local before = Core.SafeGet(cfg, "BudgetLimit")
    local okSet, err = Core.SafeSet(cfg, "BudgetLimit", target)
    if okSet then
        local after = Core.SafeGet(cfg, "BudgetLimit")
        LastAppliedBefore = before
        LastAppliedAfter = after
        Log(string.format("Applied Map Editor budget (%s): %s -> %s", tostring(reason), tostring(before), tostring(after)))
        Core.RecordEvent(MOD_NAME, string.format("Applied budget (%s): %s -> %s", tostring(reason), tostring(before), tostring(after)))
        return true, tostring(before) .. " -> " .. tostring(after)
    end
    LastError = "Failed setting CC1047Config.BudgetLimit: " .. tostring(err)
    Log("WARNING: " .. LastError)
    Core.RecordEvent(MOD_NAME, LastError)
    return false, LastError
end

local function BuildInspectSnapshot()
    if not EngineCtx then
        EngineCtx = Core.CreateEngineContext(Log)
    end
    local cfgObj = ResolveBudgetConfigObj()
    local liveBudget = Core.IsValidObj(cfgObj) and Core.SafeGet(cfgObj, "BudgetLimit") or nil
    local mapPath = EngineCtx:GetCurrentMapPath() or ""
    local isLabActive = (mapPath:lower():find("mapcreator", 1, true) ~= nil)
        or (mapPath:lower():find("creative", 1, true) ~= nil)
    return {
        config = {
            enabled = Config.enabled ~= false,
            budget_limit = math.floor(tonumber(Config.budget_limit) or 10000),
            debug_logging = Config.debug_logging == true,
        },
        state = {
            config_obj_valid = Core.IsValidObj(cfgObj),
            config_obj_name = Core.IsValidObj(cfgObj) and Core.GetObjFullName(cfgObj) or nil,
            live_budget_limit = liveBudget,
            last_applied_before = LastAppliedBefore,
            last_applied_after = LastAppliedAfter,
            lab_active = isLabActive,
            current_map = mapPath,
        },
        last_error = LastError,
    }
end

LoadConfig()

Core.RegisterReload(MOD_NAME, function(reason)
    LoadConfig()
    local ok, detail = ApplyBudget("reload:" .. tostring(reason or "reload"))
    return ok and ("budget " .. tostring(detail)) or tostring(detail)
end)

Core.RegisterInspect(MOD_NAME, function()
    return BuildInspectSnapshot()
end)

-- Auto-apply shortly after startup (with retry if CreativeCore1047 loads late)
Core.DelayGameThread(3000, function()
    if not ApplyBudget("startup") then
        Core.DelayGameThread(6000, function()
            ApplyBudget("startup-retry")
        end)
    end
end)

Core.RecordEvent(MOD_NAME, "Initialized", { budget_limit = Config.budget_limit })
Log("Ready (budget_limit=" .. tostring(Config.budget_limit) .. " | /reload LabBudget, /inspect LabBudget).")
