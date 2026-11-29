-- ============================================================================
-- HostMutators (SplitgateMods - Replicated GAS Mutators & Movement Overrides)
-- Standalone Host mod connected to the central Core.HostBus (HostAdmin).
-- If HostAdmin is disabled (: 0), automatically falls back to Host-only mode.
--
-- Commands: !grav, !speed, !jump, !jetpack, !damage, !hp, !wallrun, !walljump,
--           !resetmods, !mode, !time, !bots, !limit
-- ============================================================================

local MOD_NAME = "HostMutators"

local function BootstrapShared()
    local base = nil
    for entry in (package.path or ""):gmatch("[^;]+") do
        local norm = entry:gsub("\\", "/")
        local root = norm:match("^(.-/SplitgateMods)/" .. MOD_NAME .. "/[Ss]cripts/")
            or norm:match("^(.-/Mods)/" .. MOD_NAME .. "/[Ss]cripts/")
        if root and #root > 0 then base = root; break end
    end
    base = base or "SplitgateMods"
    package.path = base .. "/shared/?.lua;"
        .. base .. "/" .. MOD_NAME .. "/Scripts/?.lua;"
        .. (package.path or "")
    return base .. "/" .. MOD_NAME .. "/"
end

local MOD_DIR = BootstrapShared()
local Core = require("sg2_core")

local function Log(msg)
    print("[" .. MOD_NAME .. "] " .. tostring(msg) .. "\n")
end

local Mutators = require("mutators")
local Ctx = nil

local function CountPresets(tbl)
    local n = 0
    for _ in pairs(tbl or {}) do n = n + 1 end
    return n
end

local Bus = Core.CreateHostBus({
    mod_name = MOD_NAME,
    mod_dir = MOD_DIR,
    is_primary_provider = false,
    log = Log,
    on_reload = function(reason)
        if Ctx then Ctx.ReloadConfigs(reason) end
    end,
    get_status_summary = function()
        if not Ctx then return "" end
        return string.format("presets=%d", CountPresets(Ctx.mutators_cfg and Ctx.mutators_cfg.presets))
    end,
})

Ctx = {
    Core = Core,
    Engine = Bus.Engine,
    Bus = Bus,
    Log = Log,
    mod_dir = MOD_DIR,
    mutators_cfg = {},
    state = {
        gravity_multiplier = 1.0,
        speed_multiplier = 1.0,
        jump_multiplier = 1.0,
        jetpack_multiplier = 1.0,
        damage_multiplier = 1.0,
        max_health = nil,
        wallrun_enabled = nil,
        walljump_enabled = nil,
        base_thruster = {},
        last_gs_addr = "",
    },
}

-- Delegate shared bus & permission methods onto Ctx
Ctx.Notify            = Bus.Notify
Ctx.NotifyLines       = Bus.NotifyLines
Ctx.Reply             = Bus.Reply
Ctx.IsAdminUniqueId   = Bus.IsAdminUniqueId
Ctx.IsWhitelisted     = Bus.IsWhitelisted
Ctx.IsHostSender      = Bus.IsHostSender
Ctx.HasAdminAuthority = Bus.HasAdminAuthority
Ctx.GetRequiredTier   = Bus.GetRequiredTier
Ctx.HasTierPermission = Bus.HasTierPermission
Ctx.RegisterCommand   = Bus.RegisterCommand

function Ctx.ReloadConfigs(reason)
    Ctx.mutators_cfg = Core.LoadJsonConfig(
        MOD_DIR .. "mutators.json",
        { base_gravity_z = -980.0, default_max_walk_speed = 600.0, presets = {} },
        Log
    )
    Bus.PublishStatus()
    if reason == "startup" or reason == "bus_reload" then
        Log(string.format("Loaded mutators.json (%d presets).", CountPresets(Ctx.mutators_cfg.presets)))
    end
end

-- Initialize
Log("Initializing HostMutators (SplitgateMods)...")
Ctx.ReloadConfigs("startup")

local okReg, errReg = pcall(Mutators.Register, Ctx)
if not okReg then
    Log("ERROR registering HostMutators commands: " .. tostring(errReg))
end

Bus.PublishManifest()
local consoleCount = Bus.RegisterConsoleCommands("ha_")
Log("Registered " .. tostring(consoleCount) .. " console commands (ha_grav, ha_speed, ha_jump, ha_mode, ha_resetmods, ...).")

-- Lightweight O(1) GameThread poll loop (IPC command queue + respawn GAS attribute enforcement)
local pollCounter = 0
Core.LoopGameThread(200, function()
    -- 1) O(1) HostBus IPC poll (single SharedVariable integer check when idle)
    pcall(Bus.PollTick)

    -- 2) Maintain custom GAS mutators across respawns (~400ms, O(1) early-return when all 1.0x)
    pollCounter = pollCounter + 1
    if (pollCounter % 2) == 0 then
        local gsAddr = Ctx.Engine.cache.gs_addr or ""
        if gsAddr ~= Ctx.state.last_gs_addr then
            Ctx.state.last_gs_addr = gsAddr
            Ctx.state.base_thruster = {}
        end
        pcall(Mutators.MaintainTick, Ctx)
    end
    return false
end)

Log("HostMutators ready!")
