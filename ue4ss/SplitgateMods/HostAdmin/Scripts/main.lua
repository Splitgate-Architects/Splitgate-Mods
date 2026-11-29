-- ============================================================================
-- HostAdmin (SplitgateMods - Core Command Bus Provider & Moderation)
-- Owns:
--   - Central O(1) TextChatVM listener & cross-VM HostBus dispatcher
--   - Central permissions / whitelist (`whitelist.json`, `admin_unique_ids`,
--     `command_permissions`, `IsHostSender`)
--   - Central `!help`, `!mods`, `!reload` (aggregates all active Host* mods)
--   - Moderation & lobby management (`moderation.lua`, `banlist.json`)
-- ============================================================================

local MOD_NAME = "HostAdmin"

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

local DEFAULT_CONFIG = {
    enabled = true,
    command_prefix = "!",
    debug_logging = false,
    monitor_interval_ms = 500,
    chat_feedback = true,
    notify_denied = true,
    chat_channel = "UI.Chat.Text.Channel.Lobby",
    team_id_zero_indexed = false,
    admin_unique_ids = {},
    command_permissions = {},
    keybinds = {
        enabled = false,
        inspect = "F4",
        next_map = "F5",
        restart_match = "F6",
        dump_players = "F8",
    },
    messages = {
        chat_prefix = "[HostAdmin] ",
        default_kick_reason = "Kicked by host.",
        default_ban_reason = "Banned by host.",
        lobby_locked_reason = "Lobby is currently locked by the host.",
    },
}

local Moderation = require("moderation")
local Ctx = nil

local function ResolveSenderForBus(senderName)
    if not Ctx then return nil end
    local low = Core.Trim(tostring(senderName or "")):lower()
    if #low == 0 then return nil end
    for _, p in ipairs(Moderation.GetConnectedPlayers(Ctx)) do
        if p.name:lower() == low then
            return p
        end
    end
    return nil
end

local Bus = Core.CreateHostBus({
    mod_name = MOD_NAME,
    mod_dir = MOD_DIR,
    is_primary_provider = true,
    log = Log,
    resolve_sender = ResolveSenderForBus,
    on_reload = function(reason)
        if Ctx then Ctx.ReloadConfigs(reason) end
    end,
    get_status_summary = function()
        if not Ctx then return "" end
        return string.format("bans=%d, whitelist=%d",
            #((Ctx.banlist and Ctx.banlist.bans) or {}),
            #((Ctx.whitelist and Ctx.whitelist.players) or {}))
    end,
})

Ctx = {
    Core = Core,
    Engine = Bus.Engine,
    Bus = Bus,
    Log = Log,
    mod_dir = MOD_DIR,
    config = {},
    banlist = { version = 1, bans = {} },
    whitelist = { version = 1, players = {} },
    state = {
        lobby_locked = false,
        saved_teams = {},
    },
}

-- Delegate shared bus & permission methods onto Ctx for clean module ergonomics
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

function Ctx.SaveWhitelist()
    local clean = {}
    for _, entry in ipairs((Ctx.whitelist and Ctx.whitelist.players) or {}) do
        if type(entry) == "string" then
            local n = Core.Trim(entry)
            if #n > 0 then
                clean[#clean + 1] = { name = n, added_by = "config", timestamp = os.date("!%Y-%m-%dT%H:%M:%SZ") }
            end
        elseif type(entry) == "table" then
            local n = Core.Trim(tostring(entry.name or ""))
            if #n > 0 then
                clean[#clean + 1] = {
                    name = n,
                    added_by = tostring(entry.added_by or "host"),
                    timestamp = tostring(entry.timestamp or ""),
                }
            end
        end
    end
    local ok, err = Core.WriteJsonFile(MOD_DIR .. "whitelist.json", {
        version = 1,
        players = clean,
    })
    if not ok then
        Log("ERROR saving whitelist.json: " .. tostring(err))
    end
    -- Immediately sync updated whitelist across all active Host* sub-mods
    Bus.PublishConfig(Ctx.config, Ctx.whitelist)
    Bus.PublishStatus()
end

function Ctx.SaveBanlist()
    local cleanBans = {}
    for _, b in ipairs((Ctx.banlist and Ctx.banlist.bans) or {}) do
        if type(b) == "table" then
            cleanBans[#cleanBans + 1] = {
                unique_id = tostring(b.unique_id or ""),
                name = tostring(b.name or ""),
                reason = tostring(b.reason or ""),
                timestamp = tostring(b.timestamp or ""),
            }
        end
    end
    local ok, err = Core.WriteJsonFile(MOD_DIR .. "banlist.json", {
        version = 1,
        bans = cleanBans,
    })
    if not ok then
        Log("ERROR saving banlist.json: " .. tostring(err))
    end
    Bus.PublishStatus()
end

function Ctx.ReloadConfigs(reason)
    Ctx.config = Core.LoadJsonConfig(MOD_DIR .. "config.json", DEFAULT_CONFIG, Log)
    Ctx.banlist = Core.LoadJsonConfig(
        MOD_DIR .. "banlist.json",
        { version = 1, bans = {} },
        Log
    )
    Ctx.whitelist = Core.LoadJsonConfig(
        MOD_DIR .. "whitelist.json",
        { version = 1, players = {} },
        Log
    )
    Bus.PublishConfig(Ctx.config, Ctx.whitelist)
    Bus.PublishStatus()
    if reason == "startup" then
        Log(string.format("Configs loaded (bans=%d, whitelist=%d).",
            #(Ctx.banlist.bans or {}), #(Ctx.whitelist.players or {})))
    end
end

local function RegisterKeyBinds()
    local kb = Ctx.config.keybinds
    if not (kb and kb.enabled) then return end
    local bindings = {
        { key = kb.inspect or "F4",       cmd = "inspect" },
        { key = kb.next_map or "F5",      cmd = "nextmap" },
        { key = kb.restart_match or "F6", cmd = "restart" },
        { key = kb.dump_players or "F8",  cmd = "players" },
    }
    for _, b in ipairs(bindings) do
        local kc = Core.ResolveKeyEnum(b.key)
        if kc then
            local targetCmd = b.cmd
            pcall(function()
                RegisterKeyBind(kc, function()
                    ExecuteInGameThread(function()
                        pcall(Bus.DispatchCommand, targetCmd, {}, {
                            is_keybind = true,
                            is_host = true,
                            is_whitelisted = true,
                            name = "Hotkey",
                            unique_id = "",
                        })
                    end)
                end)
            end)
        end
    end
end

-- Initialize Core Bus + Moderation
Log("Initializing HostAdmin (Core Command Bus + Moderation)...")
Ctx.ReloadConfigs("startup")

local okMod, errMod = pcall(Moderation.Register, Ctx)
if not okMod then
    Log("ERROR initializing moderation: " .. tostring(errMod))
end

Bus.PublishManifest()
local consoleCount = Bus.RegisterConsoleCommands("ha_")
Log("Registered " .. tostring(consoleCount) .. " console commands (ha_help, ha_mods, ha_reload, ha_players, ha_whitelist, ...).")
RegisterKeyBinds()

-- Single lightweight periodic monitor loop (100% single-threaded GameThread, O(1), ZERO FindAllOf!)
local interval = math.max(200, tonumber(Ctx.config.monitor_interval_ms) or 500)
Core.LoopGameThread(interval, function()
    if not Ctx.config.enabled then
        -- Still publish centralized ChatBus events for client mods (BetterUI, BetterMusic, BetterSpectator, BotChatter)
        pcall(Bus.PublishChatOnly)
        return false
    end

    -- 1) Moderation ban/lock sweep (O(1) skip when unlocked and no bans)
    pcall(Moderation.EnforceSweep, Ctx)

    -- 2) Central TextChatVM listener & cross-VM HostBus/ChatBus dispatcher (ONLY listener across all mods!)
    pcall(Bus.PollTick)
    return false
end)

Log("HostAdmin ready! Type '!help' in chat or 'ha_help' in UE4SS console.")
