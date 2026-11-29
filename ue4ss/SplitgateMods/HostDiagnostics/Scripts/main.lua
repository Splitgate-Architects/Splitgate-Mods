-- ============================================================================
-- HostDiagnostics (SplitgateMods - Developer & Debug Inspection Tools)
-- Disabled by default (`HostDiagnostics : 0` in mods.txt).
-- Standalone Host mod connected to the central Core.HostBus (HostAdmin).
-- If HostAdmin is disabled (: 0), automatically falls back to Host-only mode.
--
-- Chat commands:    !inspect [deep|lobby]
-- Console commands: ha_inspect, ha_inspect_deep, ha_inspect_lobby,
--                   ha_test_servertravel
-- ============================================================================

local MOD_NAME = "HostDiagnostics"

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

local Diagnostics = require("diagnostics")

local Bus = Core.CreateHostBus({
    mod_name = MOD_NAME,
    mod_dir = MOD_DIR,
    is_primary_provider = false,
    log = Log,
    get_status_summary = function()
        return "diag=on"
    end,
})

local Ctx = {
    Core = Core,
    Engine = Bus.Engine,
    Bus = Bus,
    Log = Log,
    mod_dir = MOD_DIR,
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

-- Initialize
Log("Initializing HostDiagnostics (SplitgateMods)...")

local okReg, errReg = pcall(Diagnostics.Register, Ctx)
if not okReg then
    Log("ERROR registering HostDiagnostics commands: " .. tostring(errReg))
end

Bus.PublishManifest()
local consoleCount = Bus.RegisterConsoleCommands("ha_")
Log("Registered " .. tostring(consoleCount) .. " bus console command(s) + ha_inspect_deep, ha_inspect_lobby, ha_test_servertravel.")

-- Lightweight O(1) GameThread IPC poll loop (zero Unreal calls when idle)
Core.LoopGameThread(200, function()
    pcall(Bus.PollTick)
    return false
end)

Log("HostDiagnostics ready!")
