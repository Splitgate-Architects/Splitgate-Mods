-- ============================================================================
-- LobbyHost v2.0 (SplitgateMods — Unified Listen-Server Host Suite)
-- 100% Host-Only | 100% Standalone (shared/sg2_core.lua + shared/json.lua)
--
-- Modules (v2.0 Complete):
--   - maps.lua          (Maps, Gamemodes, MapLoader Custom Maps, Voting, RTV)
--   - moderation.lua    (EOS-Bans, Kick+Verify, Votekick, Whitelist/Trust, Privacy, Mute)
--   - match_control.lua (Spectator, 2-Tier AFK, /time, Teams, Bots, /kd)
--   - mutators.lua      (Replicated GAS Mutators, Presets, 0.000 ms Vanilla Early-Out)
--   - performance.lua   (Zero-Freeze CVar-Diff, Telemetry, Human-Only BW, Hitbox-Safe)
--   - spawner.lua       (Runtime Prop & Physics Spawner, Iris/Push-Model Replicated)
--   - eos_log.lua       (Incremental O(1) PortalWars2.log EOS-ID Reader)
--   - Hybrid Command Router (local `/` via Reborn Core + 1 ChatBusSubscriber
--     for remote players, including remote `/help` for unmodded clients)
--   - Single O(1) 250 ms GameThread loop across all submodules
--   - 4-Tier Hierarchical Permissions: Public < Trusted < Admin < Host
--   - Smart Chat Split: ChatLocal (0 RPCs) / Whisper / Public Broadcast
--   - Reborn Core Integration: RegisterCommand, RegisterReload, RegisterInspect,
--     RecordEvent
-- ============================================================================

local MOD_NAME = "LobbyHost"

local function BootstrapShared()
    local base = nil
    for entry in (package.path or ""):gmatch("[^;]+") do
        local norm = entry:gsub("\\", "/")
        local root = norm:match("^(.-/SplitgateMods)/" .. MOD_NAME .. "/[Ss]cripts/")
            or norm:match("^(.-/Mods)/" .. MOD_NAME .. "/[Ss]cripts/")
        if root and #root > 0 then
            base = root
            break
        end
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
    version = 2,
    enabled = true,
    debug_logging = false,
    monitor_interval_ms = 250,
    allow_remote_commands = true,
    allow_legacy_remote_bang = false,
    chat_feedback = true,
    notify_denied = true,
    chat_channel = "UI.Chat.Text.Channel.Lobby",
    team_id_zero_indexed = false,
    admin_unique_ids = {},
    command_permissions = {},
    modules = {
        maps = true,
        moderation = true,
        match_control = true,
        mutators = true,
        performance = true,
        spawner = {
            enabled = true,
            max_spawned_objects = 30,
            allow_raw_mesh_paths = false,
            default_forward_offset = 220.0,
            default_height_offset = 65.0,
            min_scale = 0.25,
            max_scale = 5.0,
            spawn_cooldown_sec = 0.5,
            auto_clear_on_transition = true,
            public_announce_spawns = false,
            default_physics_actor_class = "movable_sma",
            default_static_actor_class = "movable_sma",
        },
    },
    messages = {
        chat_prefix = "[LobbyHost] ",
        server_prefix = "[Server] ",
        default_kick_reason = "Kicked by host.",
        default_ban_reason = "Banned by host.",
        lobby_locked_reason = "Lobby is currently locked by the host.",
    },
    maps = {
        vote_duration_seconds = 30,
        rtv_ratio = 0.6,
        rtv_min_humans = 1,
        rtv_cooldown_seconds = 30,
        extend_minutes = 5,
        lobby_settle_seconds = 0.6,
        lobby_launch_delay_seconds = 0.5,
        auto_rotation_delay_seconds = 1.5,
        prematch_shorten_seconds = 3,
        skip_winner_screen = "on_switch",
        max_nominations = 3,
        include_maploader_custom_maps = true,
    },
    motd = {
        enabled = true,
        join_whisper = true,
        lines = {
            "Welcome to the lobby! Type /help for available commands.",
        },
        periodic_interval_seconds = 0,
        periodic_messages = {},
        returning_player_greeting = true,
    },
    votekick = {
        enabled = true,
        ratio = 0.6,
        min_voters = 2,
        duration_seconds = 45,
        tempban_minutes = 30,
        cooldown_seconds = 60,
    },
    mute = {
        default_minutes = 10,
    },
    afk = {
        enabled = true,
        warn_seconds = 45,
        spec_seconds = 75,
        kick_spec_seconds = 0,
        immune_trusted = true,
    },
    team = {
        auto_balance = false,
        register_local_spec_command = false,
    },
}

local EngineCtx = Core.CreateEngineContext(Log)

local Ctx = {
    Core = Core,
    Engine = EngineCtx,
    Log = Log,
    mod_name = MOD_NAME,
    mod_dir = MOD_DIR,
    mods_root = Core.ResolveModsRoot(),
    config = {},
    banlist = { version = 1, bans = {} },
    whitelist = { version = 1, players = {} },
    trusted = { version = 1, players = {} },
    playlists_cfg = {},
    maps_cfg = {}, -- Legacy alias kept synced only if needed
    modules = {},
    state = {
        lobby_locked = false,
        pending_privacy = nil,
        saved_teams = {},
        pending_lobby_travel = nil,
        pending_next_mode = nil,
        auto_was_in_match = false,
        lobby_returned_at = 0,
        travel_cooldown_until = 0,
        votekick = { active = false },
        vote = {
            active = false,
            id = 0,
            ends_at = 0,
            is_in_match = false,
            options = {},
            votes = {},
        },
        rtv_voters = {},
        rtv_cooldown_until = 0,
        nominations = {},
        last_host_ctx = "none",
        last_world_key = "none",
    },
}

function Ctx.DebugLog(msg)
    if Ctx.config and Ctx.config.debug_logging == true then
        Log("[DEBUG] " .. tostring(msg))
    end
end

--------------------------------------------------------------------------------
-- 1. 4-Tier Hierarchical Permissions (Public < Trusted < Admin < Host)
--------------------------------------------------------------------------------

local TIER_RANK = {
    public = 1,
    trusted = 2,
    admin = 3,
    host = 4,
}

function Ctx.NormalizeTier(raw)
    if type(raw) ~= "string" then return "admin" end
    local t = Core.Trim(raw):lower()
    if t == "public" or t == "all" or t == "everyone" then return "public" end
    if t == "trusted" or t == "vip" then return "trusted" end
    if t == "admin" or t == "whitelist" or t == "mod" then return "admin" end
    if t == "host" or t == "host_only" or t == "owner" then return "host" end
    return "admin"
end

local function MatchPlayerListEntry(entry, nameLow, idLow)
    if type(entry) == "string" then
        local s = Core.Trim(entry):lower()
        return #s > 0 and (s == nameLow or s == idLow)
    elseif type(entry) == "table" then
        local en = Core.Trim(tostring(entry.name or "")):lower()
        local eu = Core.Trim(tostring(entry.unique_id or "")):lower()
        local ee = Core.Trim(tostring(entry.eos_id or "")):lower()
        if #nameLow > 0 and en == nameLow then return true end
        if #idLow > 0 and (eu == idLow or ee == idLow) then return true end
    end
    return false
end

function Ctx.IsWhitelisted(name, eosOrUid)
    local nameLow = Core.Trim(tostring(name or "")):lower()
    local idLow = Core.Trim(tostring(eosOrUid or "")):lower()
    if #nameLow == 0 and #idLow == 0 then return false end
    for _, entry in ipairs((Ctx.whitelist and Ctx.whitelist.players) or {}) do
        if MatchPlayerListEntry(entry, nameLow, idLow) then
            return true
        end
    end
    return false
end

function Ctx.IsTrusted(name, eosOrUid)
    local nameLow = Core.Trim(tostring(name or "")):lower()
    local idLow = Core.Trim(tostring(eosOrUid or "")):lower()
    if #nameLow == 0 and #idLow == 0 then return false end
    for _, entry in ipairs((Ctx.trusted and Ctx.trusted.players) or {}) do
        if MatchPlayerListEntry(entry, nameLow, idLow) then
            return true
        end
    end
    return false
end

function Ctx.IsAdminUniqueId(uid, name)
    local idLow = Core.Trim(tostring(uid or "")):lower()
    local nameLow = Core.Trim(tostring(name or "")):lower()
    for _, v in ipairs((Ctx.config and Ctx.config.admin_unique_ids) or {}) do
        local s = Core.Trim(tostring(v or "")):lower()
        if #s > 0 and ((#idLow > 0 and s == idLow) or (#nameLow > 0 and s == nameLow)) then
            return true
        end
    end
    return Ctx.IsWhitelisted(name, uid)
end

function Ctx.IsHostSender(senderCtx)
    if type(senderCtx) ~= "table" then return false end
    if senderCtx.is_local == true then return true end
    if senderCtx.is_host == true then return true end
    local uid = senderCtx.eos_id or senderCtx.unique_id or ""
    if #tostring(uid) > 0 then
        for _, v in ipairs((Ctx.config and Ctx.config.admin_unique_ids) or {}) do
            if tostring(v):lower() == tostring(uid):lower() then return true end
        end
    end
    return false
end

function Ctx.HasAdminAuthority(senderCtx)
    if Ctx.IsHostSender(senderCtx) then return true end
    if type(senderCtx) == "table" then
        if senderCtx.is_whitelisted == true or senderCtx.is_admin == true then return true end
        if Ctx.IsWhitelisted(senderCtx.name, senderCtx.eos_id or senderCtx.unique_id) then return true end
    end
    return false
end

function Ctx.ResolveSenderTier(senderCtx)
    if Ctx.IsHostSender(senderCtx) then return "host" end
    if Ctx.HasAdminAuthority(senderCtx) then return "admin" end
    if type(senderCtx) == "table" then
        if senderCtx.is_trusted == true then return "trusted" end
        if Ctx.IsTrusted(senderCtx.name, senderCtx.eos_id or senderCtx.unique_id) then return "trusted" end
    end
    return "public"
end

function Ctx.GetRequiredTier(cmdName, defaultTier)
    local overrides = Ctx.config and Ctx.config.command_permissions
    if type(overrides) == "table" and type(overrides[cmdName]) == "string" then
        return Ctx.NormalizeTier(overrides[cmdName])
    end
    return Ctx.NormalizeTier(defaultTier or "admin")
end

function Ctx.HasTierPermission(senderCtx, tier)
    local req = Ctx.NormalizeTier(tier or "admin")
    local have = Ctx.ResolveSenderTier(senderCtx)
    return (TIER_RANK[have] or 1) >= (TIER_RANK[req] or 3)
end

function Ctx.IsSenderMuted(senderCtx)
    local modRec = Ctx.modules and Ctx.modules.moderation
    if modRec and modRec.status == "active" and type(modRec.mod) == "table" and type(modRec.mod.IsMuted) == "function" then
        local ok, muted = pcall(modRec.mod.IsMuted, Ctx, senderCtx)
        if ok and muted == true then return true end
    end
    return false
end

--------------------------------------------------------------------------------
-- 2. Smart Chat Split (ChatLocal / Whisper / Public Broadcast)
--------------------------------------------------------------------------------

local function GetChatPrefix(useServerPrefix)
    local msgs = Ctx.config and Ctx.config.messages or {}
    if useServerPrefix then
        local sp = msgs.server_prefix
        if type(sp) == "string" and #sp > 0 then return sp end
        return "[Server] "
    end
    local cp = msgs.chat_prefix
    if type(cp) == "string" and #cp > 0 then return cp end
    return "[LobbyHost] "
end

local function GetChatChannel()
    local ch = Ctx.config and Ctx.config.chat_channel
    if type(ch) == "string" and #ch > 0 then return ch end
    return "UI.Chat.Text.Channel.Lobby"
end

--- Host-only private chat output (0 RPCs).
function Ctx.ChatLocal(msg)
    local text = tostring(msg or "")
    Log(text)
    Core.ChatLocal(MOD_NAME, text, { always_show = true })
    return true
end

--- Targeted whisper to a single sender (ChatLocal for Host, ClientSendChatMessage for Remote, Lobby fallback).
function Ctx.Whisper(senderCtx, msg)
    local text = tostring(msg or "")
    if type(senderCtx) ~= "table" or senderCtx.is_local == true then
        return Ctx.ChatLocal(text)
    end
    local hc = EngineCtx:GetHostContext(false)
    if hc ~= "match" and hc ~= "lobby" then
        return false
    end
    Log(string.format("[Whisper->%s] %s", tostring(senderCtx.name or "?"), text))
    if Ctx.config.chat_feedback == false then return false end

    local pfx = GetChatPrefix(false)
    local chan = GetChatChannel()
    if Core.IsValidObj(senderCtx.pc) then
        if EngineCtx:SendPlayerChat(senderCtx.pc, nil, pfx .. text, chan) then
            return true
        end
    end
    -- Fallback in Custom Lobby (no remote PlayerController exists yet)
    local tag = "@" .. tostring(senderCtx.name or "Player") .. " "
    return EngineCtx:BroadcastLobbyChat(nil, pfx .. tag .. text, chan)
end

--- Public Host Broadcast to all connected players (in-match MulticastChatMessage or Custom Lobby chat).
function Ctx.Broadcast(msg, opts)
    local text = tostring(msg or "")
    local hc = EngineCtx:GetHostContext(false)
    if hc ~= "match" and hc ~= "lobby" then
        return false
    end
    Log(text)
    if Ctx.config.chat_feedback == false then return false end
    local pfx = GetChatPrefix(opts and opts.use_server_prefix == true)
    local chan = GetChatChannel()
    if not EngineCtx:BroadcastLobbyChat(nil, pfx .. text, chan) then
        Core.ChatLocal(MOD_NAME, text, { always_show = true })
        return false
    end
    return true
end

function Ctx.Notify(msg)
    return Ctx.Broadcast(msg)
end

function Ctx.NotifyLines(lines)
    if type(lines) ~= "table" then return end
    for _, line in ipairs(lines) do
        Ctx.Broadcast(line)
    end
end

function Ctx.Reply(senderCtx, msg)
    return Ctx.Whisper(senderCtx, msg)
end

--------------------------------------------------------------------------------
-- 3. Connected Players Fallback (Standalone even when moderation.lua is off)
--------------------------------------------------------------------------------

local function GetLobbyPlayerNameFallback(lpvm)
    if not Core.IsValidObj(lpvm) then return "" end
    local pvm = Core.SafeGet(lpvm, "PlayerVM")
    if Core.IsValidObj(pvm) then
        local u = Core.Trim(Core.ToLuaString(Core.SafeGet(pvm, "UserName")))
        if #u > 0 then return u end
        local p = Core.Trim(Core.ToLuaString(Core.SafeGet(pvm, "PlatformUserName")))
        if #p > 0 then return p end
    end
    return Core.Trim(Core.ToLuaString(Core.SafeGet(lpvm, "DisplayName")))
end

function Ctx.GetConnectedPlayers(humansOnly, tickCount)
    local modRec = Ctx.modules and Ctx.modules.moderation
    if modRec and modRec.status == "active" and type(modRec.mod) == "table"
        and type(modRec.mod.GetConnectedPlayers) == "function"
    then
        local ok, res = pcall(modRec.mod.GetConnectedPlayers, Ctx, humansOnly, tickCount)
        if ok and type(res) == "table" then return res end
    end

    local hostCtx = EngineCtx:GetHostContext(false)
    if hostCtx == "match" then
        local raw = Core.GetConnectedMatchPlayers(EngineCtx)
        local out = {}
        for i, p in ipairs(raw) do
            out[#out + 1] = {
                index = i,
                ps = p.ps,
                pc = p.pc,
                name = p.name,
                unique_id = p.unique_id,
                eos_id = "",
                is_bot = p.is_bot == true,
                is_host = p.is_host == true,
            }
        end
        return out
    elseif hostCtx == "lobby" then
        local out = {}
        local lvm = EngineCtx:GetGameLobbyVM(false)
        if not Core.IsValidObj(lvm) then return out end
        local leaderLP = Core.SafeGet(lvm, "LobbyLeader")
        local leaderAddr = Core.IsValidObj(leaderLP) and Core.GetAddressKey(leaderLP) or ""
        local seen = {}

        local function CollectTeam(tvm)
            if not Core.IsValidObj(tvm) then return end
            local plArr = Core.SafeGet(tvm, "Players")
            if not plArr then return end
            for _, lpvm in ipairs(Core.SnapshotTArray(plArr)) do
                if Core.IsValidObj(lpvm) then
                    local addr = Core.GetAddressKey(lpvm)
                    if not seen[addr] then
                        seen[addr] = true
                        local name = GetLobbyPlayerNameFallback(lpvm)
                        if #name > 0 then
                            local isHost = (Core.SafeGet(lpvm, "bIsLobbyLeader") == true)
                                or (#leaderAddr > 0 and addr == leaderAddr)
                            out[#out + 1] = {
                                index = #out + 1,
                                lpvm = lpvm,
                                name = name,
                                unique_id = "NAME_" .. name:lower(),
                                eos_id = "",
                                is_bot = false,
                                is_host = isHost,
                                in_lobby = true,
                            }
                        end
                    end
                end
            end
        end

        local teamsArr = Core.SafeGet(lvm, "Teams")
        if teamsArr then
            for _, tvm in ipairs(Core.SnapshotTArray(teamsArr)) do
                CollectTeam(tvm)
            end
        end
        CollectTeam(Core.SafeGet(lvm, "FFATeam"))
        CollectTeam(Core.SafeGet(lvm, "Spectators"))
        return out
    end

    return {}
end

function Ctx.GetHumanCount()
    local count = 0
    for _, p in ipairs(Ctx.GetConnectedPlayers()) do
        if not p.is_bot then
            count = count + 1
        end
    end
    if count == 0 and EngineCtx:GetHostContext(false) ~= "none" then
        count = 1
    end
    return count
end

--------------------------------------------------------------------------------
-- 4. Config Persistence & Reload
--------------------------------------------------------------------------------

function Ctx.SaveWhitelist()
    local clean = {}
    for _, entry in ipairs((Ctx.whitelist and Ctx.whitelist.players) or {}) do
        if type(entry) == "string" then
            local n = Core.Trim(entry)
            if #n > 0 then
                clean[#clean + 1] = {
                    name = n,
                    eos_id = "",
                    added_by = "config",
                    timestamp = os.date("!%Y-%m-%dT%H:%M:%SZ"),
                }
            end
        elseif type(entry) == "table" then
            local n = Core.Trim(tostring(entry.name or ""))
            local eos = Core.Trim(tostring(entry.eos_id or ""))
            if #n > 0 or #eos > 0 then
                clean[#clean + 1] = {
                    name = n,
                    eos_id = eos,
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
    if not ok then Log("ERROR saving whitelist.json: " .. tostring(err)) end
end

function Ctx.SaveBanlist()
    local cleanBans = {}
    for _, b in ipairs((Ctx.banlist and Ctx.banlist.bans) or {}) do
        if type(b) == "table" then
            cleanBans[#cleanBans + 1] = {
                unique_id = tostring(b.unique_id or ""),
                eos_id = tostring(b.eos_id or ""),
                name = tostring(b.name or ""),
                platform = tostring(b.platform or ""),
                reason = tostring(b.reason or ""),
                timestamp = tostring(b.timestamp or ""),
                expires_at = b.expires_at,
            }
        end
    end
    local ok, err = Core.WriteJsonFile(MOD_DIR .. "banlist.json", {
        version = 1,
        bans = cleanBans,
    })
    if not ok then Log("ERROR saving banlist.json: " .. tostring(err)) end
end

function Ctx.SaveTrusted()
    local clean = {}
    for _, entry in ipairs((Ctx.trusted and Ctx.trusted.players) or {}) do
        if type(entry) == "string" then
            local n = Core.Trim(entry)
            if #n > 0 then
                clean[#clean + 1] = {
                    name = n,
                    eos_id = "",
                    added_by = "host",
                    timestamp = os.date("!%Y-%m-%dT%H:%M:%SZ"),
                }
            end
        elseif type(entry) == "table" then
            local n = Core.Trim(tostring(entry.name or ""))
            local eos = Core.Trim(tostring(entry.eos_id or ""))
            if #n > 0 or #eos > 0 then
                clean[#clean + 1] = {
                    name = n,
                    eos_id = eos,
                    added_by = tostring(entry.added_by or "host"),
                    timestamp = tostring(entry.timestamp or ""),
                }
            end
        end
    end
    local ok, err = Core.WriteJsonFile(MOD_DIR .. "trusted.json", {
        version = 1,
        players = clean,
    })
    if not ok then Log("ERROR saving trusted.json: " .. tostring(err)) end
end

function Ctx.SaveConfig()
    local ok, err = Core.WriteJsonFile(MOD_DIR .. "config.json", Ctx.config or DEFAULT_CONFIG)
    if not ok then
        Log("ERROR saving config.json: " .. tostring(err))
        return false, err
    end
    return true
end

function Ctx.ReloadConfigs(reason)
    Ctx.config = Core.LoadJsonConfig(MOD_DIR .. "config.json", DEFAULT_CONFIG, Log)
    Ctx.banlist = Core.LoadJsonConfig(MOD_DIR .. "banlist.json", { version = 1, bans = {} }, Log)
    Ctx.whitelist = Core.LoadJsonConfig(MOD_DIR .. "whitelist.json", { version = 1, players = {} }, Log)
    Ctx.trusted = Core.LoadJsonConfig(MOD_DIR .. "trusted.json", { version = 1, players = {} }, Log)
    if reason == "startup" then
        Log(string.format("Loaded core configs (bans=%d, whitelist=%d, trusted=%d).",
            #(Ctx.banlist.bans or {}), #(Ctx.whitelist.players or {}), #(Ctx.trusted.players or {})))
    end
end

--------------------------------------------------------------------------------
-- 5. Hybrid Command Router (Local `/` via Reborn Core + Remote ChatBus + `/help`)
--------------------------------------------------------------------------------

local CommandRegistry = {}
local RemoteCommands = {}
local RemoteAliases = {}

function Ctx.RegisterCommand(name, handler, opts)
    opts = opts or {}
    local key = Core.Trim(tostring(name or "")):gsub("^[/!]+", ""):lower()
    if #key == 0 or type(handler) ~= "function" then return end

    local tierDefault = Ctx.NormalizeTier(opts.perm or "admin")

    -- Support legacy v1 `alias_of` registrations
    if opts.alias_of then
        local target = Core.Trim(tostring(opts.alias_of)):gsub("^[/!]+", ""):lower()
        RemoteCommands[key] = {
            handler = handler,
            perm = tierDefault,
            block_when_muted = (opts.block_when_muted == true),
            module = opts.module or "core",
        }
        RemoteAliases[key] = target
        return
    end

    local cleanAliases = {}
    if type(opts.aliases) == "table" then
        for _, al in ipairs(opts.aliases) do
            local k = Core.Trim(tostring(al or "")):gsub("^[/!]+", ""):lower()
            if #k > 0 and k ~= key then
                cleanAliases[#cleanAliases + 1] = k
            end
        end
    end
    -- Preserve v1 alias conventions when legacy modules register
    if key == "whitelist" and #cleanAliases == 0 then
        cleanAliases = { "wl" }
    elseif key == "mapdirect" and #cleanAliases == 0 then
        cleanAliases = { "mapsolo" }
    end

    local rec = {
        name = key,
        handler = handler,
        perm = tierDefault,
        aliases = cleanAliases,
        usage = tostring(opts.usage or ("/" .. key)),
        desc = tostring(opts.desc or ""),
        module = tostring(opts.module or "core"),
        hide_in_remote_help = (opts.hide_in_remote_help == true),
        block_when_muted = (opts.block_when_muted == true),
        local_only = (opts.local_only == true),
        remote_only = (opts.remote_only == true),
    }
    CommandRegistry[key] = rec

    if not rec.local_only then
        RemoteCommands[key] = rec
        for _, al in ipairs(cleanAliases) do
            RemoteAliases[al] = key
        end
    end

    if not rec.remote_only then
        Core.RegisterCommand(MOD_NAME, key, function(args, cmdCtx)
            local hostCtx = EngineCtx:GetHostContext(true)
            if hostCtx ~= "match" and hostCtx ~= "lobby" then
                Core.ChatLocal(MOD_NAME, "Host-only: /" .. key .. " is only available when you are the Listen-Server Host or Custom Lobby Leader.", { always_show = true })
                return
            end
            local senderCtx = {
                name = (cmdCtx and cmdCtx.sender and #tostring(cmdCtx.sender.name or "") > 0 and cmdCtx.sender.name) or "Host",
                is_local = true,
                is_host = true,
                is_whitelisted = true,
                is_admin = true,
                is_trusted = true,
                tier = "host",
                unique_id = "",
                eos_id = "",
                pc = EngineCtx:GetHostPlayerController(false),
            }
            Core.RecordEvent(MOD_NAME, "cmd_" .. key, { args = table.concat(args or {}, " ") })
            handler(args or {}, senderCtx)
        end, {
            aliases = (#cleanAliases > 0) and cleanAliases or nil,
            usage = rec.usage,
            description = rec.desc,
            debugOnly = (opts.debug_only == true),
        })
    end
end

local function ResolveRemoteSender(senderName)
    local clean = Core.Trim(tostring(senderName or ""))
    local low = clean:lower()
    if #low == 0 then return nil end

    for _, p in ipairs(Ctx.GetConnectedPlayers()) do
        if type(p.name) == "string" and p.name:lower() == low then
            local copy = {}
            for k, v in pairs(p) do copy[k] = v end
            copy.is_local = false
            copy.is_host = false
            if (not copy.eos_id or #copy.eos_id == 0) and Ctx.EosLog and type(Ctx.EosLog.Lookup) == "function" then
                local rec = Ctx.EosLog.Lookup(clean)
                if rec then
                    copy.eos_id = rec.eos_id or ""
                    copy.platform = rec.platform or ""
                end
            end
            return copy
        end
    end
    local eosRec = (Ctx.EosLog and type(Ctx.EosLog.Lookup) == "function") and Ctx.EosLog.Lookup(clean) or nil
    return {
        name = clean,
        is_local = false,
        is_host = false,
        unique_id = "NAME_" .. low,
        eos_id = eosRec and eosRec.eos_id or "",
        platform = eosRec and eosRec.platform or "",
        pc = nil,
    }
end

local function HandleRemoteHelp(args, senderCtx)
    local query = Core.Trim(tostring((args and args[1]) or "")):gsub("^[/!]+", ""):lower()
    if #query > 0 then
        local canonical = RemoteAliases[query] or query
        local rec = CommandRegistry[canonical] or RemoteCommands[canonical]
        if not rec or rec.local_only then
            Ctx.Whisper(senderCtx, "Unknown command '/" .. query .. "'. Type /help for available commands.")
            return
        end
        local reqTier = Ctx.GetRequiredTier(canonical, rec.perm)
        if not Ctx.HasTierPermission(senderCtx, reqTier) then
            Ctx.Whisper(senderCtx, "You do not have permission to use /" .. canonical .. ".")
            return
        end
        local alStr = (#(rec.aliases or {}) > 0) and (" (aliases: /" .. table.concat(rec.aliases, ", /") .. ")") or ""
        local descStr = (#rec.desc > 0) and (" — " .. rec.desc) or ""
        Ctx.Whisper(senderCtx, rec.usage .. alStr .. descStr)
        return
    end

    local allowed = {}
    for cmdName, rec in pairs(CommandRegistry) do
        if not rec.local_only and not rec.hide_in_remote_help then
            local reqTier = Ctx.GetRequiredTier(cmdName, rec.perm)
            if Ctx.HasTierPermission(senderCtx, reqTier) then
                if cmdName == "vote" then
                    allowed[#allowed + 1] = "/vote (/1-/4)"
                else
                    allowed[#allowed + 1] = "/" .. cmdName
                end
            end
        end
    end
    table.sort(allowed)

    local tier = Ctx.ResolveSenderTier(senderCtx)
    if #allowed == 0 then
        Ctx.Whisper(senderCtx, "No commands available for your tier (" .. tier .. ").")
        return
    end

    -- Split cleanly into ~130 char chunks so nothing gets truncated in Whisper/Chat
    local chunks = {}
    local cur = string.format("Commands [%s]: ", tier)
    for idx, item in ipairs(allowed) do
        local sep = (idx == 1 or cur:sub(-2) == ": ") and "" or ", "
        if #cur + #sep + #item > 140 then
            chunks[#chunks + 1] = cur
            cur = item
        else
            cur = cur .. sep .. item
        end
    end
    if #cur > 0 then chunks[#chunks + 1] = cur end
    for _, c in ipairs(chunks) do
        Ctx.Whisper(senderCtx, c)
    end
    Ctx.Whisper(senderCtx, "Tip: /help <command> for details.")
end

local RemoteChatBus = nil

local function OnRemoteChatEntry(entry)
    if type(entry) ~= "table" or entry.is_local == true then return end
    if Ctx.config.enabled == false or Ctx.config.allow_remote_commands == false then return end

    local hostCtx = EngineCtx:GetHostContext(false)
    if hostCtx ~= "match" and hostCtx ~= "lobby" then return end

    local msg = Core.Trim(tostring(entry.msg or ""))
    if #msg < 2 then return end

    -- Ignore echoed server/host messages
    local cp = GetChatPrefix(false)
    local sp = GetChatPrefix(true)
    if (#cp > 0 and msg:sub(1, #cp) == cp) or (#sp > 0 and msg:sub(1, #sp) == sp) then
        return
    end

    local pfx = msg:sub(1, 1)
    if pfx ~= "/" then
        if not (pfx == "!" and Ctx.config.allow_legacy_remote_bang == true) then
            return
        end
    end

    local tokens = Core.SplitArgs(msg:sub(2))
    if #tokens == 0 then return end

    local rawCmd = tokens[1]:lower()
    local senderCtx = ResolveRemoteSender(entry.sender)
    if not senderCtx then return end

    local args = {}
    for i = 2, #tokens do args[#args + 1] = tokens[i] end

    if rawCmd == "help" then
        Core.RecordEvent(MOD_NAME, "remote_cmd_help", { sender = senderCtx.name })
        HandleRemoteHelp(args, senderCtx)
        return
    end

    local cmd = RemoteAliases[rawCmd] or rawCmd
    local rec = RemoteCommands[cmd]
    if not rec then return end

    if rec.block_when_muted and Ctx.IsSenderMuted(senderCtx) then
        Ctx.Whisper(senderCtx, "You are currently muted and cannot use /" .. cmd .. ".")
        return
    end

    local reqTier = Ctx.GetRequiredTier(cmd, rec.perm)
    if not Ctx.HasTierPermission(senderCtx, reqTier) then
        if Ctx.config.notify_denied ~= false then
            Ctx.Whisper(senderCtx, string.format("Permission denied for /%s (requires %s).", cmd, reqTier))
        end
        return
    end

    Core.RecordEvent(MOD_NAME, "remote_cmd_" .. cmd, { sender = senderCtx.name })
    local okCall, errCall = pcall(rec.handler, args, senderCtx)
    if not okCall then
        Log(string.format("ERROR in remote /%s by %s: %s", cmd, tostring(senderCtx.name), tostring(errCall)))
    end
end

--------------------------------------------------------------------------------
-- 6. Modular Loader (with clean Guards/Stubs for Steps 2-4)
--------------------------------------------------------------------------------

local MODULE_DEFS = {
    { key = "eos_log",       file = "eos_log.lua",       toggle = nil,             step = 2, optional_helper = true },
    { key = "maps",          file = "maps.lua",          toggle = "maps",          step = 1 },
    { key = "moderation",    file = "moderation.lua",    toggle = "moderation",    step = 2 },
    { key = "match_control", file = "match_control.lua", toggle = "match_control", step = 3 },
    { key = "mutators",      file = "mutators.lua",      toggle = "mutators",      step = 4 },
    { key = "performance",   file = "performance.lua",   toggle = "performance",   step = 4 },
    { key = "spawner",       file = "spawner.lua",       toggle = "spawner",       step = 5 },
}

local function LoadSingleModule(def)
    local modToggles = Ctx.config.modules or {}
    local isEnabled = true
    if def.toggle ~= nil then
        local toggleVal = modToggles[def.toggle]
        if type(toggleVal) == "table" then
            isEnabled = (toggleVal.enabled ~= false)
        else
            isEnabled = (toggleVal ~= false)
        end
    end
    if not isEnabled then
        Ctx.modules[def.key] = { status = "disabled", step = def.step }
        Log(string.format("Module '%s' disabled in config.json.", def.key))
        return
    end
    if not Core.FileExists(MOD_DIR .. "Scripts/" .. def.file) then
        Ctx.modules[def.key] = { status = "stub_pending", step = def.step }
        Log(string.format("Module '%s' pending (Step %d stub — %s not created yet).", def.key, def.step, def.file))
        return
    end

    local okReq, modOrErr = pcall(require, def.key)
    if not okReq or type(modOrErr) ~= "table" then
        Ctx.modules[def.key] = { status = "error", error = tostring(modOrErr), step = def.step }
        Log(string.format("ERROR requiring module '%s': %s", def.key, tostring(modOrErr)))
        return
    end

    if type(modOrErr.Register) == "function" then
        local okReg, errReg = pcall(modOrErr.Register, Ctx)
        if not okReg then
            Ctx.modules[def.key] = { status = "error", error = tostring(errReg), mod = modOrErr, step = def.step }
            Log(string.format("ERROR registering module '%s': %s", def.key, tostring(errReg)))
            return
        end
    end

    Ctx.modules[def.key] = { status = "active", mod = modOrErr, step = def.step }
end

local function LoadModules()
    for _, def in ipairs(MODULE_DEFS) do
        LoadSingleModule(def)
    end
end

local function CallModuleMethod(modKey, fnName, ...)
    local rec = Ctx.modules[modKey]
    if not rec or rec.status ~= "active" or type(rec.mod) ~= "table" then return false end
    local fn = rec.mod[fnName]
    if type(fn) ~= "function" then return false end
    local ok, r1, r2 = pcall(fn, ...)
    if not ok then
        Ctx.DebugLog(string.format("Module '%s.%s' error: %s", modKey, fnName, tostring(r1)))
        return false
    end
    return true, r1, r2
end

--------------------------------------------------------------------------------
-- 7. Startup, Reborn Core Reload/Inspect & Single 250 ms O(1) GameThread Loop
--------------------------------------------------------------------------------

Log("Initializing LobbyHost v2.0...")
Ctx.ReloadConfigs("startup")
LoadModules()

Core.RegisterReload(MOD_NAME, function(reason)
    Ctx.ReloadConfigs(reason or "reload")
    local parts = {}
    for _, def in ipairs(MODULE_DEFS) do
        local rec = Ctx.modules[def.key]
        if rec and rec.status == "error" then
            package.loaded[def.key] = nil
            LoadSingleModule(def)
            local after = Ctx.modules[def.key]
            if after and after.status == "active" then
                parts[#parts + 1] = def.key .. "=RECOVERED"
            else
                parts[#parts + 1] = def.key .. "=ERR"
            end
        elseif rec and rec.status == "active" and type(rec.mod) == "table" and type(rec.mod.Reload) == "function" then
            local okR, resR
            -- Support v1 performance.lua signature Perf.Reload(reason) vs v2 Mod.Reload(ctx, reason)
            if def.key == "performance" and not rec.mod._v2 then
                okR, resR = pcall(rec.mod.Reload, reason or "reload")
            else
                okR, resR = pcall(rec.mod.Reload, Ctx, reason or "reload")
            end
            if okR and type(resR) == "string" and #resR > 0 then
                parts[#parts + 1] = def.key .. "=(" .. resR .. ")"
            elseif not okR then
                parts[#parts + 1] = def.key .. "=ERR"
            end
        end
    end
    Core.RunLuaGC(false)
    local summary = string.format("bans=%d, wl=%d, trusted=%d%s",
        #((Ctx.banlist and Ctx.banlist.bans) or {}),
        #((Ctx.whitelist and Ctx.whitelist.players) or {}),
        #((Ctx.trusted and Ctx.trusted.players) or {}),
        #parts > 0 and (", " .. table.concat(parts, ", ")) or "")
    Core.RecordEvent(MOD_NAME, "reload", { summary = summary })
    return summary
end)

local INSPECT_MODE_ALIASES = {
    maps = "maps",
    map = "maps",
    mod = "moderation",
    moderation = "moderation",
    match = "match_control",
    match_control = "match_control",
    hud = "match_control",
    mutators = "mutators",
    mutator = "mutators",
    perf = "performance",
    performance = "performance",
    spawner = "spawner",
    spawn = "spawner",
    props = "spawner",
}

Core.RegisterInspect(MOD_NAME, function(modeArg)
    local mode = Core.Trim(tostring(modeArg or "")):lower()
    local targetMod = INSPECT_MODE_ALIASES[mode]

    local moduleStates = {}
    for _, def in ipairs(MODULE_DEFS) do
        local rec = Ctx.modules[def.key]
        moduleStates[def.key] = rec and rec.status or "unloaded"
    end

    local hostCtx = EngineCtx:GetHostContext(false)
    local cmdCount = 0
    for _ in pairs(CommandRegistry) do cmdCount = cmdCount + 1 end

    local out = {
        version = "2.0",
        config = {
            enabled = Ctx.config.enabled ~= false,
            monitor_interval_ms = tonumber(Ctx.config.monitor_interval_ms) or 250,
            allow_remote_commands = Ctx.config.allow_remote_commands ~= false,
            allow_legacy_remote_bang = Ctx.config.allow_legacy_remote_bang == true,
            chat_feedback = Ctx.config.chat_feedback ~= false,
        },
        core = {
            host_context = hostCtx,
            world_key = Ctx.state.last_world_key,
            registered_commands = cmdCount,
            modules = moduleStates,
        },
    }

    local function IncludeMod(modKey)
        return (targetMod == nil) or (targetMod == modKey)
    end

    local function StatusFallback(modKey)
        local rec = Ctx.modules[modKey]
        return {
            status = moduleStates[modKey],
            error = (rec and rec.status == "error") and rec.error or nil,
        }
    end

    if IncludeMod("maps") then
        local okM, snapM = CallModuleMethod("maps", "GetInspectData", Ctx, mode)
        out.maps = okM and snapM or StatusFallback("maps")
    end

    if IncludeMod("moderation") then
        local okEos, snapEos = CallModuleMethod("eos_log", "GetInspectData", Ctx, mode)
        out.eos_log = okEos and snapEos or StatusFallback("eos_log")
        local modRec = Ctx.modules.moderation
        if modRec and modRec.status == "active" then
            if type(modRec.mod.GetInspectData) == "function" then
                local okD, snapD = CallModuleMethod("moderation", "GetInspectData", Ctx, mode)
                out.moderation = okD and snapD or { status = "active" }
            else
                local connected = Ctx.GetConnectedPlayers()
                local playersOut = {}
                for _, p in ipairs(connected) do
                    playersOut[#playersOut + 1] = {
                        id = p.id or p.index,
                        name = p.name,
                        team = p.team,
                        bot = p.is_bot == true,
                        host = p.is_host == true,
                    }
                end
                out.moderation = {
                    status = "active (v1 compat)",
                    lobby_locked = Ctx.state.lobby_locked == true,
                    ban_count = #((Ctx.banlist and Ctx.banlist.bans) or {}),
                    whitelist_count = #((Ctx.whitelist and Ctx.whitelist.players) or {}),
                    connected_count = #playersOut,
                    players = playersOut,
                }
            end
        else
            out.moderation = StatusFallback("moderation")
        end
    end

    if IncludeMod("match_control") then
        local okMC, snapMC = CallModuleMethod("match_control", "GetInspectData", Ctx, mode)
        out.match_control = okMC and snapMC or StatusFallback("match_control")
    end

    if IncludeMod("mutators") then
        local okMut, snapMut = CallModuleMethod("mutators", "GetInspectData", Ctx, mode)
        out.mutators = okMut and snapMut or StatusFallback("mutators")
    end

    if IncludeMod("performance") then
        local perfRec = Ctx.modules.performance
        if perfRec and perfRec.status == "active" and type(perfRec.mod.GetInspectData) == "function" then
            local okP, snapP
            if perfRec.mod._v2 then
                okP, snapP = CallModuleMethod("performance", "GetInspectData", Ctx, mode)
            else
                okP, snapP = pcall(perfRec.mod.GetInspectData)
            end
            out.performance = okP and snapP or { status = "active" }
        else
            out.performance = StatusFallback("performance")
        end
    end

    if IncludeMod("spawner") then
        local okSp, snapSp = CallModuleMethod("spawner", "GetInspectData", Ctx, mode)
        out.spawner = okSp and snapSp or StatusFallback("spawner")
    end

    return out
end)

local function ComputeWorldKey(hostCtx)
    if hostCtx == "match" then
        local gs = EngineCtx:GetGameState(false)
        return "match:" .. (Core.IsValidObj(gs) and Core.GetAddressKey(gs) or "0")
    elseif hostCtx == "lobby" then
        local lvm = EngineCtx:GetGameLobbyVM(false)
        return "lobby:" .. (Core.IsValidObj(lvm) and Core.GetAddressKey(lvm) or "0")
    end
    return "none"
end

local TickPlayerCache = {
    tick = -1,
    gs_addr = "",
    list = {},
    ps_meta = {},
}
local _emptyTickPlayers = {}

Ctx._current_tick = 0
Ctx._in_tick = false

function Ctx.ClearTickPlayerCache()
    TickPlayerCache.tick = -1
    TickPlayerCache.gs_addr = ""
    for i = #TickPlayerCache.list, 1, -1 do
        TickPlayerCache.list[i] = nil
    end
    TickPlayerCache.ps_meta = {}
end

function Ctx.GetTickPlayers(reqTick)
    local gs = EngineCtx:GetGameState(false)
    if not Core.IsValidObj(gs) then
        return _emptyTickPlayers
    end
    local gsAddr = Core.GetAddressKey(gs)
    if gsAddr ~= TickPlayerCache.gs_addr then
        TickPlayerCache.ps_meta = {}
        for i = #TickPlayerCache.list, 1, -1 do
            TickPlayerCache.list[i] = nil
        end
        TickPlayerCache.tick = -1
        TickPlayerCache.gs_addr = gsAddr
    end

    local t = reqTick or Ctx._current_tick
    if TickPlayerCache.tick == t and t > 0 then
        return TickPlayerCache.list
    end

    local pa = Core.SafeGet(gs, "PlayerArray")
    if pa == nil then
        for i = #TickPlayerCache.list, 1, -1 do
            TickPlayerCache.list[i] = nil
        end
        TickPlayerCache.tick = t
        return TickPlayerCache.list
    end

    local snap = Core.SnapshotTArray(pa)
    local list = TickPlayerCache.list
    local psMeta = TickPlayerCache.ps_meta
    local outCount = 0

    for i = 1, #snap do
        local ps = snap[i]
        if Core.IsValidObj(ps) then
            local addr = Core.GetAddressKey(ps)
            local meta = psMeta[addr]
            if not meta then
                local isCdo = Core.IsCDO(ps)
                meta = {
                    is_cdo = isCdo,
                    is_bot = (not isCdo) and Core.IsBotPlayerState(ps) or false,
                    pawn_addr = 0,
                    health_comp = nil,
                }
                psMeta[addr] = meta
            end
            if not meta.is_cdo then
                local pawn = Core.SafeGet(ps, "PawnPrivate")
                local hasPawn = Core.IsValidObj(pawn)
                if hasPawn then
                    local pAddr = Core.GetAddress(pawn)
                    if pAddr ~= meta.pawn_addr or not Core.IsValidObj(meta.health_comp) then
                        meta.pawn_addr = pAddr
                        meta.health_comp = Core.SafeGet(pawn, "HealthComponent")
                    end
                else
                    meta.pawn_addr = 0
                    meta.health_comp = nil
                    pawn = nil
                end

                outCount = outCount + 1
                local entry = list[outCount]
                if not entry then
                    entry = {}
                    list[outCount] = entry
                end
                entry.ps = ps
                entry.addr = addr
                entry.is_bot = meta.is_bot
                entry.is_cdo = false
                entry.pawn = pawn
                entry.health_comp = meta.health_comp
            end
        end
    end

    for i = outCount + 1, #list do
        list[i] = nil
    end
    TickPlayerCache.tick = t
    return list
end

local tickCount = 0
local interval = math.max(150, tonumber(Ctx.config.monitor_interval_ms) or 250)

Core.OnWorldTransition(MOD_NAME, function(_info)
    Ctx.ClearTickPlayerCache()
end)

Core.LoopGameThread(interval, function()
    tickCount = tickCount + 1
    Ctx._current_tick = tickCount
    if Ctx.config.enabled == false then
        return false
    end

    local hostCtx = EngineCtx:GetHostContext(false)
    local worldKey = ComputeWorldKey(hostCtx)

    if hostCtx ~= Ctx.state.last_host_ctx or worldKey ~= Ctx.state.last_world_key then
        local prevCtx = Ctx.state.last_host_ctx
        local prevKey = Ctx.state.last_world_key
        Ctx.state.last_host_ctx = hostCtx
        Ctx.state.last_world_key = worldKey
        Ctx.ClearTickPlayerCache()

        for _, def in ipairs(MODULE_DEFS) do
            CallModuleMethod(def.key, "OnTransition", Ctx, prevCtx, hostCtx, prevKey, worldKey)
        end

        -- Allow v1 performance.lua to cleanly restore CVars when returning to menu ("none")
        if hostCtx == "none" and prevCtx == "match" then
            local perfRec = Ctx.modules.performance
            if perfRec and perfRec.status == "active" and not perfRec.mod._v2 and type(perfRec.mod.Tick) == "function" then
                pcall(perfRec.mod.Tick)
            end
        end

        if prevCtx == "match" or prevCtx == "lobby" then
            Core.RunLuaGC(false)
        end
    end

    if hostCtx ~= "match" and hostCtx ~= "lobby" then
        return false
    end

    Ctx._in_tick = true
    -- 250 ms: Remote ChatBus + Maps (strictly O(1))
    if Ctx.config.allow_remote_commands ~= false then
        if not RemoteChatBus then
            RemoteChatBus = Core.CreateChatBusSubscriber({ mod_name = MOD_NAME, engine = EngineCtx })
        end
        pcall(RemoteChatBus.Poll, OnRemoteChatEntry)
    end

    CallModuleMethod("maps", "Tick", Ctx, tickCount, hostCtx)

    -- 500 ms: Moderation, Match Control, Mutators
    if (tickCount % 2) == 0 then
        local modRec = Ctx.modules.moderation
        if modRec and modRec.status == "active" then
            if type(modRec.mod.Tick) == "function" then
                CallModuleMethod("moderation", "Tick", Ctx, tickCount, hostCtx)
            elseif type(modRec.mod.EnforceSweep) == "function" then
                pcall(modRec.mod.EnforceSweep, Ctx)
            end
        end
        CallModuleMethod("match_control", "Tick", Ctx, tickCount, hostCtx)
        CallModuleMethod("mutators", "Tick", Ctx, tickCount, hostCtx)
    end

    -- 1000 ms: Performance
    if (tickCount % 4) == 0 then
        local perfRec = Ctx.modules.performance
        if perfRec and perfRec.status == "active" and type(perfRec.mod.Tick) == "function" then
            if perfRec.mod._v2 then
                CallModuleMethod("performance", "Tick", Ctx, tickCount, hostCtx)
            else
                pcall(perfRec.mod.Tick)
            end
        end
    end

    -- 2000 ms: Incremental EOS Log Reader
    if (tickCount % 8) == 0 then
        CallModuleMethod("eos_log", "Tick", Ctx, tickCount, hostCtx)
    end

    Ctx._in_tick = false
    return false
end)

Log("LobbyHost v2.0 Core ready! (/help LobbyHost | /reload LobbyHost | /inspect LobbyHost)")
