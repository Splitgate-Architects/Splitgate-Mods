-- ============================================================================
-- LabBudget (SplitgateMods)
-- Raises "The Lab" Map Editor budget cap (default 5,000 -> 10,000) via JSON config.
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
    enable_reload_hotkey = true,
    reload_hotkey = "F7",
    debug_logging = false,
}

local Config = {}

local function LoadConfig()
    Config = Core.LoadJsonConfig(MOD_DIR .. "config.json", FALLBACK_CONFIG, Log)
end

local function ApplyBudget(reason)
    if not Config.enabled then
        return false
    end
    local target = math.floor(tonumber(Config.budget_limit) or 10000)
    if target < 100 then target = 5000 end

    local ok, cfg = pcall(StaticFindObject, "/Script/CreativeCore1047.Default__CC1047Config")
    if not (ok and Core.IsValidObj(cfg)) then
        cfg = Core.FindFirstNonDefaultOf("CC1047Config")
    end
    if not Core.IsValidObj(cfg) then
        if Config.debug_logging then
            Log("CC1047Config not loaded yet (" .. tostring(reason) .. ").")
        end
        return false
    end

    local before = Core.SafeGet(cfg, "BudgetLimit")
    local okSet, err = Core.SafeSet(cfg, "BudgetLimit", target)
    if okSet then
        local after = Core.SafeGet(cfg, "BudgetLimit")
        Log(string.format("Applied Map Editor budget (%s): %s -> %s", tostring(reason), tostring(before), tostring(after)))
        return true
    end
    Log("WARNING: Failed setting CC1047Config.BudgetLimit: " .. tostring(err))
    return false
end

LoadConfig()

-- Console command: labbudget_reload
pcall(function()
    RegisterConsoleCommandHandler("labbudget_reload", function()
        ExecuteInGameThread(function()
            LoadConfig()
            ApplyBudget("console reload")
        end)
        return true
    end)
end)

-- Optional reload hotkey (default F7)
if Config.enable_reload_hotkey then
    local keyCode = Core.ResolveKeyEnum(Config.reload_hotkey or "F7")
    if keyCode then
        pcall(function()
            RegisterKeyBind(keyCode, function()
                ExecuteInGameThread(function()
                    LoadConfig()
                    ApplyBudget("hotkey " .. tostring(Config.reload_hotkey or "F7"))
                end)
            end)
        end)
    end
end

-- Auto-apply shortly after startup (with retry if CreativeCore1047 loads late)
Core.DelayGameThread(3000, function()
    if not ApplyBudget("startup") then
        Core.DelayGameThread(6000, function()
            ApplyBudget("startup-retry")
        end)
    end
end)

Log("Ready (budget_limit=" .. tostring(Config.budget_limit) .. ", console='labbudget_reload').")
