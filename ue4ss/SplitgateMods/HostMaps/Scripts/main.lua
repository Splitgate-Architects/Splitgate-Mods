-- ============================================================================
-- HostMaps (SplitgateMods - Map Rotation, Auto-Lobby-Playlist & Voting)
-- Standalone Host mod connected to the central Core.HostBus (HostAdmin).
-- If HostAdmin is disabled (: 0), automatically falls back to Host-only mode.
--
-- Commands: !map, !mapdirect, !mapsolo, !autoplaylist, !nextmap,
--           !start, !restart, !endmatch, !vote, !1, !2, !3
-- ============================================================================

local MOD_NAME = "HostMaps"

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

math.randomseed(os.time())

local function Log(msg)
    print("[" .. MOD_NAME .. "] " .. tostring(msg) .. "\n")
end

local Maps = require("maps")
local Ctx = nil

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
        return string.format("maps=%d", #((Ctx.maps_cfg and Ctx.maps_cfg.maps) or {}))
    end,
})

Ctx = {
    Core = Core,
    Engine = Bus.Engine,
    Bus = Bus,
    Log = Log,
    mod_dir = MOD_DIR,
    maps_cfg = {},
    state = {
        pending_lobby_travel = nil,
        auto_was_in_match = false,
        travel_cooldown_until = 0,
        vote = { active = false, id = 0, options = {}, votes = {} },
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

function Ctx.SaveMapsConfig()
    local cleanMaps = {}
    for _, m in ipairs((Ctx.maps_cfg and Ctx.maps_cfg.maps) or {}) do
        if type(m) == "table" then
            local copy = {}
            for _, k in ipairs({ "name", "category", "type", "path", "options", "map_data", "max_players" }) do
                if m[k] ~= nil then copy[k] = m[k] end
            end
            cleanMaps[#cleanMaps + 1] = copy
        end
    end
    local catIndices = {}
    if type(Ctx.maps_cfg.category_indices) == "table" then
        for k, v in pairs(Ctx.maps_cfg.category_indices) do
            if type(v) == "number" then catIndices[tostring(k)] = v end
        end
    end
    local payload = {
        version = Ctx.maps_cfg.version or 2,
        current_index = Ctx.maps_cfg.current_index or 1,
        category_indices = catIndices,
        travel_mode = Ctx.maps_cfg.travel_mode or "lobby",
        auto_playlist = (Ctx.maps_cfg.auto_playlist == true),
        auto_playlist_vote = (Ctx.maps_cfg.auto_playlist_vote == true),
        vote_duration_seconds = Ctx.maps_cfg.vote_duration_seconds or 30,
        endmatch_travel_delay_seconds = Ctx.maps_cfg.endmatch_travel_delay_seconds or 6,
        maps = cleanMaps,
    }
    local ok, err = Core.WriteJsonFile(MOD_DIR .. "maps.json", payload)
    if not ok then Log("ERROR saving maps.json: " .. tostring(err)) end
    Bus.PublishStatus()
end

function Ctx.ReloadConfigs(reason)
    Ctx.maps_cfg = Core.LoadJsonConfig(
        MOD_DIR .. "maps.json",
        { version = 2, current_index = 1, vote_duration_seconds = 30, endmatch_travel_delay_seconds = 6, maps = {} },
        Log
    )
    Bus.PublishStatus()
    if reason == "startup" or reason == "bus_reload" then
        Log(string.format("Loaded maps.json (%d maps, mode=%s, auto_playlist=%s).",
            #(Ctx.maps_cfg.maps or {}),
            tostring(Ctx.maps_cfg.travel_mode or "lobby"),
            tostring(Ctx.maps_cfg.auto_playlist == true)))
    end
end

-- Initialize
Log("Initializing HostMaps (SplitgateMods)...")
Ctx.ReloadConfigs("startup")

local okReg, errReg = pcall(Maps.Register, Ctx)
if not okReg then
    Log("ERROR registering HostMaps commands: " .. tostring(errReg))
end

Bus.PublishManifest()
local consoleCount = Bus.RegisterConsoleCommands("ha_")
Log("Registered " .. tostring(consoleCount) .. " console commands (ha_map, ha_nextmap, ha_vote, ha_start, ...).")

-- Lightweight O(1) GameThread poll loop (IPC command queue + Auto-Lobby-Playlist + Auto-Server)
local pollCounter = 0
Core.LoopGameThread(200, function()
    -- 1) O(1) HostBus IPC poll (single SharedVariable integer check when idle)
    pcall(Bus.PollTick)

    -- 2) Auto-Lobby-Playlist & Auto-Server (check every ~400ms, strictly O(1))
    pollCounter = pollCounter + 1
    if (pollCounter % 2) == 0 then
        if Ctx.state.pending_lobby_travel then
            pcall(Maps.PollAutoLobbyTravel, Ctx)
        end
        pcall(Maps.PollAutoServer, Ctx)
    end
    return false
end)

Log("HostMaps ready!")
