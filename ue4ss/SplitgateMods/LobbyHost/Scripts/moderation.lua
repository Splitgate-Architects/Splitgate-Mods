-- ============================================================================
-- LobbyHost Module 2: moderation.lua
-- EOS-ID Auto-Binding, Server-Kick + 3s Verify, Permanent & Temp EOS Bans,
-- Piqueserver Votekick (/y), Whitelist & Trusted, Lobby Privacy & /code,
-- Lock/Unlock, Timed Mute (/tm, /mute, /unmute), MOTD & Reports
--
-- Commands:
--   /players (/who), /say, /kick, /ban, /tempban (/tban), /unban,
--   /banlist (/bans), /votekick (/vk), /y (/yes), /cancel,
--   /togglevotekick (/tvk), /whitelist (/wl), /trust, /public, /private,
--   /privacy, /code [share], /lock, /unlock, /tm (/mute), /unmute, /report
-- ============================================================================

local Moderation = {
    _v2 = true,
}

local JOIN_POLICY_LABELS = {
    [1] = "Public",
    [2] = "Private (Invite-Only)",
    [3] = "Closed",
}

local State = {
    votekick_enabled = true,
    votekick = { active = false },
    votekick_cooldown_until = 0,
    active_mutes = {},
    kick_throttles = {},
    seen_session_humans = {},
    returning_roster = {},
    cached_spec_team_id = nil,
    next_ban_expiry = nil,
    last_periodic_at = 0,
    periodic_index = 0,
    privacy_apply_in_flight = false,
    privacy_job_id = 0,
    session_lobby_meta = {
        code = "",
        name = "",
        join_policy = 0,
    },
}

--------------------------------------------------------------------------------
-- 1. Low-Level Player / Team / Lobby Helpers (O(1), Zero FUniqueNetIdRepl)
--------------------------------------------------------------------------------

local function FindControllerForPS(Core, ps, isBot)
    if not Core.IsValidObj(ps) then return nil end
    local okO, owner = Core.SafeCall(ps, "GetOwner")
    if okO and Core.IsValidObj(owner) then return owner end
    if isBot then return nil end
    local pawn = Core.SafeGet(ps, "PawnPrivate")
    if Core.IsValidObj(pawn) then
        local ctrl = Core.SafeGet(pawn, "Controller")
        if Core.IsValidObj(ctrl) then return ctrl end
    end
    return nil
end

local function IsHostController(Core, pc)
    if not Core.IsValidObj(pc) then return false end
    local okL, isLocal = Core.SafeCall(pc, "IsLocalPlayerController")
    return okL and isLocal == true
end

local function ReadTeamIdField(t)
    return t.TeamID
end

local function GetPlayerTeamId(Core, psOrVm)
    local t = Core.SafeGet(psOrVm, "TeamID")
    if type(t) == "number" then return t end
    if t ~= nil then
        local ok, inner = pcall(ReadTeamIdField, t)
        if ok and type(inner) == "number" then return inner end
    end
    return -1
end

local function GetLobbyPlayerName(Core, lpvm)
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

local function GetActorKey(p)
    if type(p) == "table" then
        if type(p.eos_id) == "string" and #p.eos_id > 0 then return p.eos_id:lower() end
        if type(p.name) == "string" and #p.name > 0 then return "name:" .. p.name:lower() end
    end
    return "host"
end

local function FormatDurationShort(seconds)
    local s = math.max(0, math.floor(tonumber(seconds) or 0))
    if s < 60 then return string.format("%ds", s) end
    local m = math.floor(s / 60)
    if m < 60 then return string.format("%dm", m) end
    local h = math.floor(m / 60)
    local rm = m % 60
    if rm > 0 then return string.format("%dh %dm", h, rm) end
    return string.format("%dh", h)
end

local function EnrichWithEos(ctx, playerRec)
    if not playerRec or playerRec.is_bot then return playerRec end
    if ctx.EosLog and type(ctx.EosLog.Lookup) == "function" then
        local eosRec = ctx.EosLog.Lookup(playerRec.name, playerRec.eos_id)
        if eosRec then
            playerRec.eos_id = eosRec.eos_id or playerRec.eos_id or ""
            playerRec.platform = eosRec.platform or playerRec.platform or ""
        end
    end
    playerRec.eos_id = playerRec.eos_id or ""
    playerRec.platform = playerRec.platform or ""
    playerRec.tier = ctx.ResolveSenderTier(playerRec)
    playerRec.is_muted = Moderation.IsMuted(ctx, playerRec)
    return playerRec
end

function Moderation.GetSpectatorTeamId(ctx)
    if State.cached_spec_team_id ~= nil then
        return State.cached_spec_team_id
    end
    local Core = ctx.Core
    local lvm = ctx.Engine:GetGameLobbyVM(false)
    if Core.IsValidObj(lvm) then
        local specVM = Core.SafeGet(lvm, "Spectators")
        if Core.IsValidObj(specVM) then
            local tid = GetPlayerTeamId(Core, specVM)
            if tid >= 0 then
                State.cached_spec_team_id = tid
                return tid
            end
        end
    end
    local okLib, lib = pcall(StaticFindObject, "/Script/GameFramework1047.Default__GF1047TeamIdFunctionLibrary")
    if okLib and Core.IsValidObj(lib) then
        for _, fn in ipairs({ "GetSpectatorTeamId", "GetSpectatorTeam", "SpectatorTeamId" }) do
            local okR, res = Core.SafeCall(lib, fn)
            if okR and res ~= nil then
                if type(res) == "number" then
                    State.cached_spec_team_id = res
                    return res
                end
                local okI, inner = pcall(ReadTeamIdField, res)
                if okI and type(inner) == "number" then
                    State.cached_spec_team_id = inner
                    return inner
                end
            end
        end
    end
    State.cached_spec_team_id = 255
    return 255
end

function Moderation.GetLobbyPlayers(ctx)
    local Core = ctx.Core
    local list = {}
    local lobbyVM = ctx.Engine:GetGameLobbyVM()
    if not Core.IsValidObj(lobbyVM) then return list end

    local leaderLP = Core.SafeGet(lobbyVM, "LobbyLeader")
    local leaderAddr = Core.IsValidObj(leaderLP) and Core.GetAddressKey(leaderLP) or ""
    local seen = {}

    local function CollectFromTeamVM(tvm, teamDisp, teamLabel, isSpec)
        if not Core.IsValidObj(tvm) then return end
        local rawTid = GetPlayerTeamId(Core, tvm)
        local plArr = Core.SafeGet(tvm, "Players")
        if not plArr then return end
        for _, lpvm in ipairs(Core.SnapshotTArray(plArr)) do
            if Core.IsValidObj(lpvm) then
                local addr = Core.GetAddressKey(lpvm)
                if not seen[addr] then
                    seen[addr] = true
                    local name = GetLobbyPlayerName(Core, lpvm)
                    if #name > 0 then
                        local isHost = (Core.SafeGet(lpvm, "bIsLobbyLeader") == true)
                            or (#leaderAddr > 0 and addr == leaderAddr)
                        list[#list + 1] = EnrichWithEos(ctx, {
                            index = #list + 1,
                            ps = nil,
                            pc = nil,
                            lpvm = lpvm,
                            team_vm = tvm,
                            name = name,
                            unique_id = "NAME_" .. name:lower(),
                            eos_id = "",
                            platform = "",
                            team_raw = rawTid,
                            team_display = teamDisp,
                            team_label = teamLabel,
                            is_bot = false,
                            is_host = isHost,
                            is_spectator = isSpec,
                            in_lobby = true,
                        })
                    end
                end
            end
        end
    end

    local teamsArr = Core.SafeGet(lobbyVM, "Teams")
    if teamsArr then
        for ti, tvm in ipairs(Core.SnapshotTArray(teamsArr)) do
            CollectFromTeamVM(tvm, ti, "T" .. tostring(ti), false)
        end
    end
    CollectFromTeamVM(Core.SafeGet(lobbyVM, "FFATeam"), 0, "FFA", false)
    CollectFromTeamVM(Core.SafeGet(lobbyVM, "Spectators"), -1, "SPEC", true)

    local localLP = Core.SafeGet(lobbyVM, "LocalLobbyPlayer")
    if Core.IsValidObj(localLP) then
        local addr = Core.GetAddressKey(localLP)
        if not seen[addr] then
            local name = GetLobbyPlayerName(Core, localLP)
            if #name > 0 then
                seen[addr] = true
                list[#list + 1] = EnrichWithEos(ctx, {
                    index = #list + 1,
                    ps = nil,
                    pc = nil,
                    lpvm = localLP,
                    team_vm = nil,
                    name = name,
                    unique_id = "NAME_" .. name:lower(),
                    eos_id = "",
                    platform = "",
                    team_raw = -1,
                    team_display = -1,
                    team_label = "LOBBY",
                    is_bot = false,
                    is_host = (Core.SafeGet(localLP, "bIsLobbyLeader") == true) or (#leaderAddr > 0 and addr == leaderAddr),
                    is_spectator = false,
                    in_lobby = true,
                })
            end
        end
    end

    return list
end

function Moderation.GetConnectedPlayers(ctx, humansOnly, tickCount)
    local Core = ctx.Core
    local gs = ctx.Engine:GetGameState(false)
    if not Core.IsValidObj(gs) then
        return Moderation.GetLobbyPlayers(ctx)
    end

    local list = {}
    local zeroIdx = (ctx.config or {}).team_id_zero_indexed == true
    local specTeamId = Moderation.GetSpectatorTeamId(ctx)
    local idx = 0

    if type(ctx.GetTickPlayers) == "function" then
        local tickPlayers = ctx.GetTickPlayers(tickCount)
        for i = 1, #tickPlayers do
            local entry = tickPlayers[i]
            local isBot = (entry.is_bot == true)
            if not (humansOnly and isBot) then
                local ps = entry.ps
                idx = idx + 1
                local pc = FindControllerForPS(Core, ps, isBot)
                local teamRaw = GetPlayerTeamId(Core, ps)
                local isSpec = (Core.SafeGet(ps, "bIsSpectator") == true) or (teamRaw == specTeamId)
                local teamDisp = (not isSpec and zeroIdx and teamRaw >= 0) and (teamRaw + 1) or teamRaw
                local teamLabel = isSpec and "SPEC" or ((teamDisp >= 0) and ("T" .. tostring(teamDisp)) or "T?")
                list[#list + 1] = EnrichWithEos(ctx, {
                    index = idx,
                    ps = ps,
                    pc = pc,
                    lpvm = nil,
                    name = Core.GetPlayerNameSafe(ps),
                    unique_id = Core.GetSafePlayerId(ps),
                    eos_id = "",
                    platform = "",
                    team_raw = teamRaw,
                    team_display = teamDisp,
                    team_label = teamLabel,
                    is_bot = isBot,
                    is_host = (not isBot) and IsHostController(Core, pc) or false,
                    is_spectator = isSpec,
                    in_lobby = false,
                })
            end
        end
        return list
    end

    local arr = Core.SafeGet(gs, "PlayerArray")
    if not arr then return list end

    local snap = Core.SnapshotTArray(arr)
    for _, ps in ipairs(snap) do
        if Core.IsValidObj(ps) and not Core.IsCDO(ps) then
            local isBot = Core.IsBotPlayerState(ps)
            if not (humansOnly and isBot) then
                idx = idx + 1
                local pc = FindControllerForPS(Core, ps, isBot)
                local teamRaw = GetPlayerTeamId(Core, ps)
                local isSpec = (Core.SafeGet(ps, "bIsSpectator") == true) or (teamRaw == specTeamId)
                local teamDisp = (not isSpec and zeroIdx and teamRaw >= 0) and (teamRaw + 1) or teamRaw
                local teamLabel = isSpec and "SPEC" or ((teamDisp >= 0) and ("T" .. tostring(teamDisp)) or "T?")
                list[#list + 1] = EnrichWithEos(ctx, {
                    index = idx,
                    ps = ps,
                    pc = pc,
                    lpvm = nil,
                    name = Core.GetPlayerNameSafe(ps),
                    unique_id = Core.GetSafePlayerId(ps),
                    eos_id = "",
                    platform = "",
                    team_raw = teamRaw,
                    team_display = teamDisp,
                    team_label = teamLabel,
                    is_bot = isBot,
                    is_host = (not isBot) and IsHostController(Core, pc) or false,
                    is_spectator = isSpec,
                    in_lobby = false,
                })
            end
        end
    end
    return list
end

function Moderation.ResolveTarget(ctx, query)
    local Core = ctx.Core
    local q = Core.Trim(tostring(query or ""))
    if #q == 0 then return nil, "Missing target (<#id|name>)." end

    local players = Moderation.GetConnectedPlayers(ctx)
    if #players == 0 then return nil, "No connected players found." end

    local hashNum = q:match("^#(%d+)$") or q:match("^(%d+)$")
    if hashNum then
        local n = tonumber(hashNum)
        if n and players[n] then return players[n], nil end
        return nil, "No player at index #" .. tostring(hashNum) .. "."
    end

    local qLow = q:lower()
    for _, p in ipairs(players) do
        if (type(p.eos_id) == "string" and #p.eos_id > 0 and p.eos_id:lower() == qLow)
            or p.unique_id:lower() == qLow
            or p.name:lower() == qLow
        then
            return p, nil
        end
    end
    for _, p in ipairs(players) do
        if p.name:lower():find(qLow, 1, true) then
            return p, nil
        end
    end
    return nil, "Player '" .. q .. "' not found."
end

local function FindLobbyPlayerByName(ctx, targetName)
    local Core = ctx.Core
    local qLow = Core.Trim(tostring(targetName or "")):lower()
    local lobbyVM = ctx.Engine:GetGameLobbyVM()
    if #qLow == 0 or not Core.IsValidObj(lobbyVM) then return lobbyVM, nil end

    for _, p in ipairs(Moderation.GetLobbyPlayers(ctx)) do
        if p.name:lower() == qLow and Core.IsValidObj(p.lpvm) then
            return lobbyVM, p.lpvm
        end
    end
    return lobbyVM, nil
end

--------------------------------------------------------------------------------
-- 2. Auto-Bind EOS IDs to Persistent Lists (Banlist / Whitelist / Trusted)
--------------------------------------------------------------------------------

local function BindEosToPersistentLists(ctx, rec)
    if type(rec) ~= "table" or type(rec.name) ~= "string" or type(rec.eos_id) ~= "string" or #rec.eos_id == 0 then
        return
    end
    local nameLow = ctx.Core.Trim(rec.name):lower()
    if #nameLow == 0 then return end

    local changedBans = false
    for _, b in ipairs((ctx.banlist and ctx.banlist.bans) or {}) do
        if type(b) == "table" and ctx.Core.Trim(tostring(b.name or "")):lower() == nameLow then
            if type(b.eos_id) ~= "string" or #b.eos_id == 0 then
                b.eos_id = rec.eos_id
                if #tostring(rec.platform or "") > 0 then b.platform = rec.platform end
                changedBans = true
            end
        end
    end
    if changedBans then
        ctx.SaveBanlist()
        ctx.Log(string.format("[EOS] Bound ban entry '%s' -> %s.", rec.name, rec.eos_id))
    end

    local function BindPlayerList(listTbl, saveFn, label)
        local changed = false
        for i, entry in ipairs((listTbl and listTbl.players) or {}) do
            if type(entry) == "string" then
                if ctx.Core.Trim(entry):lower() == nameLow then
                    listTbl.players[i] = {
                        name = rec.name,
                        eos_id = rec.eos_id,
                        added_by = "auto_bind",
                        timestamp = os.date("!%Y-%m-%dT%H:%M:%SZ"),
                    }
                    changed = true
                end
            elseif type(entry) == "table" and ctx.Core.Trim(tostring(entry.name or "")):lower() == nameLow then
                if type(entry.eos_id) ~= "string" or #entry.eos_id == 0 then
                    entry.eos_id = rec.eos_id
                    changed = true
                end
            end
        end
        if changed then
            saveFn()
            ctx.Log(string.format("[EOS] Bound %s entry '%s' -> %s.", label, rec.name, rec.eos_id))
        end
    end

    BindPlayerList(ctx.whitelist, ctx.SaveWhitelist, "whitelist")
    BindPlayerList(ctx.trusted, ctx.SaveTrusted, "trusted")
end

--------------------------------------------------------------------------------
-- 3. Reliable Server-Kick + 3s Verification
--------------------------------------------------------------------------------

local function KickFromLobbyByName(ctx, targetName, knownLpvm)
    local Core = ctx.Core
    local lobbyVM = ctx.Engine:GetGameLobbyVM()
    if not Core.IsValidObj(lobbyVM) then return false end

    local lpvm = knownLpvm
    if not Core.IsValidObj(lpvm) then
        _, lpvm = FindLobbyPlayerByName(ctx, targetName)
    end
    if Core.IsValidObj(lpvm) then
        if Core.SafeCall(lobbyVM, "KickPlayer", lpvm) then
            ctx.DebugLog(string.format("[Kick] GameLobbyVM:KickPlayer('%s') succeeded.", tostring(targetName)))
            return true
        end
    end
    return false
end

local function IsTargetStillConnected(ctx, targetName, targetEos)
    local nLow = ctx.Core.Trim(tostring(targetName or "")):lower()
    local eLow = ctx.Core.Trim(tostring(targetEos or "")):lower()
    for _, p in ipairs(Moderation.GetConnectedPlayers(ctx)) do
        if not p.is_bot and not p.is_host then
            if #eLow > 0 and type(p.eos_id) == "string" and p.eos_id:lower() == eLow then
                return p
            end
            if #nLow > 0 and p.name:lower() == nLow then
                return p
            end
        end
    end
    return nil
end

function Moderation.KickPlayer(ctx, targetOrPc, reason, optName, optLpvm)
    local Core = ctx.Core
    local pc, targetName, targetEos, knownLpvm = nil, optName, "", optLpvm
    if type(targetOrPc) == "table" then
        if targetOrPc.is_host then return false, "Refusing to kick the host." end
        if targetOrPc.is_bot then return false, "Cannot kick a bot via player kick." end
        pc = targetOrPc.pc
        targetName = targetOrPc.name
        targetEos = targetOrPc.eos_id or ""
        knownLpvm = targetOrPc.lpvm
    else
        pc = targetOrPc
    end

    if Core.IsValidObj(pc) and IsHostController(Core, pc) then
        return false, "Refusing to kick the local host."
    end

    local msg = tostring(reason or (ctx.config.messages or {}).default_kick_reason or "Kicked by host.")
    local kickedLobby = (targetName or Core.IsValidObj(knownLpvm)) and KickFromLobbyByName(ctx, targetName, knownLpvm) or false

    local kickedMatch = false
    if Core.IsValidObj(pc) then
        -- Primary: native ServerKickForInactivity closes UNetConnection reliably server-side
        if Core.SafeCall(pc, "ServerKickForInactivity") then
            kickedMatch = true
        else
            local gm = ctx.Engine:GetGameMode(false)
            local session = Core.IsValidObj(gm) and Core.SafeGet(gm, "GameSession") or nil
            if Core.IsValidObj(session) and Core.SafeCall(session, "KickPlayer", pc, Core.MakeFText(msg)) then
                kickedMatch = true
            elseif Core.SafeCall(pc, "ClientWasKicked", Core.MakeFText(msg)) then
                kickedMatch = true
            elseif Core.SafeCall(pc, "ClientReturnToMainMenuWithTextReason", Core.MakeFText(msg)) then
                kickedMatch = true
            elseif Core.SafeCall(pc, "ClientReturnToMainMenu", msg) then
                kickedMatch = true
            end
        end
    end

    if not kickedMatch and not kickedLobby then
        return false, "All kick methods failed."
    end

    -- 3-second verification against PlayerArray / Lobby
    Core.DelayGameThread(3000, function()
        local rem = IsTargetStillConnected(ctx, targetName, targetEos)
        if not rem then return end

        ctx.ChatLocal(string.format("Kick verify WARNING: '%s' is still connected after 3s — retrying kick!",
            tostring(rem.name)))
        if Core.IsValidObj(rem.pc) and not IsHostController(Core, rem.pc) then
            Core.SafeCall(rem.pc, "ServerKickForInactivity")
            Core.SafeCall(rem.pc, "ClientWasKicked", Core.MakeFText(msg))
            Core.SafeCall(rem.pc, "K2_DestroyActor")
        end
        KickFromLobbyByName(ctx, rem.name, rem.lpvm)
    end)

    return true, nil
end

--------------------------------------------------------------------------------
-- 4. Permanent & Temporary EOS-Bans
--------------------------------------------------------------------------------

local function PruneExpiredBans(ctx, forceRescan)
    local bans = (ctx.banlist and ctx.banlist.bans) or {}
    if #bans == 0 then
        State.next_ban_expiry = 0
        return false
    end
    local now = os.time()
    if not forceRescan and State.next_ban_expiry ~= nil then
        if State.next_ban_expiry == 0 or now < State.next_ban_expiry then
            return false
        end
    end

    local hasExpired = false
    local minExp = 0
    for i = 1, #bans do
        local exp = tonumber(bans[i] and bans[i].expires_at)
        if exp and exp > 0 then
            if now >= exp then
                hasExpired = true
            elseif minExp == 0 or exp < minExp then
                minExp = exp
            end
        end
    end

    if not hasExpired then
        State.next_ban_expiry = minExp
        return false
    end

    local kept = {}
    minExp = 0
    for i = 1, #bans do
        local b = bans[i]
        local exp = tonumber(b and b.expires_at)
        if exp and exp > 0 and now >= exp then
            ctx.Log(string.format("[Ban] Expired temp-ban for '%s' (%s).", tostring(b.name), tostring(b.eos_id)))
        else
            if exp and exp > 0 and (minExp == 0 or exp < minExp) then
                minExp = exp
            end
            kept[#kept + 1] = b
        end
    end
    ctx.banlist.bans = kept
    State.next_ban_expiry = minExp
    ctx.SaveBanlist()
    return true
end

local function FindActiveBan(ctx, eosId, uid, name)
    PruneExpiredBans(ctx)
    local bans = (ctx.banlist and ctx.banlist.bans) or {}
    local eLow = ctx.Core.Trim(tostring(eosId or "")):lower()
    local uLow = ctx.Core.Trim(tostring(uid or "")):lower()
    local nLow = ctx.Core.Trim(tostring(name or "")):lower()

    -- 1) EOS ID match first (100% rename-proof)
    if #eLow > 0 then
        for i, b in ipairs(bans) do
            local be = ctx.Core.Trim(tostring(b.eos_id or "")):lower()
            if #be > 0 and (be == eLow or be == ("eos:" .. eLow)) then
                return b, i
            end
        end
    end

    -- 2) Unique ID or Name fallback
    for i, b in ipairs(bans) do
        local bu = ctx.Core.Trim(tostring(b.unique_id or "")):lower()
        local bn = ctx.Core.Trim(tostring(b.name or "")):lower()
        if (#uLow > 0 and bu == uLow) or (#nLow > 0 and bn == nLow) then
            return b, i
        end
    end
    return nil, nil
end

function Moderation.AddBan(ctx, opts)
    opts = opts or {}
    local target = opts.target
    local name = target and target.name or ctx.Core.Trim(tostring(opts.name or ""))
    local eosId = target and target.eos_id or tostring(opts.eos_id or "")
    local platform = target and target.platform or tostring(opts.platform or "")
    if #eosId == 0 and ctx.EosLog and type(ctx.EosLog.Lookup) == "function" then
        local rec = ctx.EosLog.Lookup(name, opts.eos_id)
        if rec then
            eosId = rec.eos_id or ""
            platform = (#platform > 0) and platform or (rec.platform or "")
        end
    end
    local uid = target and target.unique_id or ("NAME_" .. name:lower())
    local minutes = tonumber(opts.minutes)
    local expiresAt = (minutes and minutes > 0) and (os.time() + math.floor(minutes * 60)) or nil
    local reason = tostring(opts.reason or (ctx.config.messages or {}).default_ban_reason or "Banned by host.")

    ctx.banlist = ctx.banlist or { version = 1, bans = {} }
    ctx.banlist.bans = ctx.banlist.bans or {}

    local existing, idx = FindActiveBan(ctx, eosId, uid, name)
    local entry = {
        unique_id = uid,
        eos_id = eosId,
        name = name,
        platform = platform,
        reason = reason,
        timestamp = os.date("!%Y-%m-%dT%H:%M:%SZ"),
        expires_at = expiresAt,
    }
    if existing and idx then
        if #entry.eos_id == 0 then entry.eos_id = existing.eos_id or "" end
        if #entry.platform == 0 then entry.platform = existing.platform or "" end
        ctx.banlist.bans[idx] = entry
    else
        ctx.banlist.bans[#ctx.banlist.bans + 1] = entry
    end
    if expiresAt and (State.next_ban_expiry == nil or State.next_ban_expiry == 0 or expiresAt < State.next_ban_expiry) then
        State.next_ban_expiry = expiresAt
    end
    ctx.SaveBanlist()

    if target then
        Moderation.KickPlayer(ctx, target, "Banned: " .. reason)
    end
    return entry
end

--------------------------------------------------------------------------------
-- 5. Timed Mute (/tm, /mute, /unmute)
--------------------------------------------------------------------------------

local function PruneExpiredMutes()
    if next(State.active_mutes) == nil then return end
    local now = os.time()
    for k, m in pairs(State.active_mutes) do
        if m.expires_at and m.expires_at > 0 and now >= m.expires_at then
            State.active_mutes[k] = nil
        end
    end
end

function Moderation.IsMuted(ctx, senderCtx)
    if type(senderCtx) ~= "table" or senderCtx.is_local == true or senderCtx.is_host == true then
        return false
    end
    if next(State.active_mutes) == nil then return false end
    PruneExpiredMutes()
    local eLow = ctx.Core.Trim(tostring(senderCtx.eos_id or "")):lower()
    local nLow = ctx.Core.Trim(tostring(senderCtx.name or "")):lower()
    if #eLow > 0 and State.active_mutes[eLow] then return true end
    if #nLow > 0 and State.active_mutes["name:" .. nLow] then return true end
    for _, m in pairs(State.active_mutes) do
        if (#eLow > 0 and m.eos_id == eLow) or (#nLow > 0 and m.name_low == nLow) then
            return true
        end
    end
    return false
end

local function SetLobbyVoiceMute(ctx, targetName, knownLpvm, mutedBool)
    local Core = ctx.Core
    local lobbyVM = ctx.Engine:GetGameLobbyVM(false)
    if not Core.IsValidObj(lobbyVM) then return false end
    local lpvm = knownLpvm
    if not Core.IsValidObj(lpvm) then
        _, lpvm = FindLobbyPlayerByName(ctx, targetName)
    end
    if Core.IsValidObj(lpvm) then
        return Core.SafeCall(lobbyVM, "MutePlayer", lpvm, mutedBool == true) == true
    end
    return false
end

local function ClearPlayerMute(ctx, target)
    local eLow = ctx.Core.Trim(tostring(target.eos_id or "")):lower()
    local nLow = ctx.Core.Trim(tostring(target.name or "")):lower()
    if #eLow > 0 then State.active_mutes[eLow] = nil end
    if #nLow > 0 then State.active_mutes["name:" .. nLow] = nil end
    for k, m in pairs(State.active_mutes) do
        if (#eLow > 0 and m.eos_id == eLow) or (#nLow > 0 and m.name_low == nLow) then
            State.active_mutes[k] = nil
        end
    end
    SetLobbyVoiceMute(ctx, target.name, target.lpvm, false)
end

--------------------------------------------------------------------------------
-- 6. Lobby Privacy, Lobby Code & SetupScene Apply
--------------------------------------------------------------------------------

local function ReadLobbyMetaO1(ctx)
    local Core = ctx.Core
    local lvm = ctx.Engine:GetGameLobbyVM(false)
    local cfg = Core.IsValidObj(lvm) and Core.SafeGet(lvm, "LobbyConfig") or nil
    if not Core.IsValidObj(cfg) then
        local sub = ctx.Engine:GetPlayerDataSubsystem(false)
        cfg = Core.IsValidObj(sub) and Core.SafeGet(sub, "GameLobbyConfigVM") or nil
    end
    if Core.IsValidObj(cfg) then
        local code = Core.Trim(Core.ToLuaString(Core.SafeGet(cfg, "LobbyCode")))
        local name = Core.Trim(Core.ToLuaString(Core.SafeGet(cfg, "LobbyName")))
        local policy = tonumber(Core.SafeGet(cfg, "JoinPolicy")) or 0
        if #code > 0 then State.session_lobby_meta.code = code end
        if #name > 0 then State.session_lobby_meta.name = name end
        if policy > 0 then State.session_lobby_meta.join_policy = policy end
    end
end

local function FindLiveLobbyPlayButton(Core, logFn)
    local lw = Core.FindLiveLobbyWidgets(logFn)
    if lw and Core.IsValidObj(lw.play_button) then return lw.play_button end
    return Core.FindLiveWidgetOfAny({ "PortalWarsUILobbyPlayButtonWidget", "WBP_LobbyPlayButton_C" })
end

local function FindLiveSetupScene(Core, logFn)
    local lw = Core.FindLiveLobbyWidgets(logFn)
    if lw and Core.IsValidObj(lw.setup_scene) then return lw.setup_scene end
    local feSub = Core.FindFirstNonDefaultOf("PortalWarsUIFrontEndDataSubsystem")
    if Core.IsValidObj(feSub) then
        local sc = Core.SafeGet(feSub, "CustomGameLobbySetupScene")
        if Core.IsValidObj(sc) and not Core.IsTemplateWidget(sc) then return sc end
    end
    return Core.FindLiveWidgetOfAny({ "PortalWarsUICustomGameLobbySetupScene", "WBP_S_CustomLobbySetup_C" })
end

local function ApplyLobbyPrivacy(ctx, policyInt, onDone)
    local Core = ctx.Core
    local hostCtx = ctx.Engine:GetHostContext(true)
    if hostCtx == "match" then
        ctx.state.pending_privacy = policyInt
        local msg = string.format("Lobby privacy '%s' queued for next Lobby return.",
            tostring(JOIN_POLICY_LABELS[policyInt] or policyInt))
        if onDone then onDone(true, msg) end
        return true, msg
    elseif hostCtx ~= "lobby" then
        local errMsg = "Open Custom Lobby first to change privacy."
        if onDone then onDone(false, errMsg) end
        return false, errMsg
    end

    State.privacy_job_id = State.privacy_job_id + 1
    local jobId = State.privacy_job_id
    State.privacy_apply_in_flight = true

    local function CommitSetup(setupScene)
        if jobId ~= State.privacy_job_id then return end
        if not Core.IsValidObj(setupScene) then
            State.privacy_apply_in_flight = false
            if onDone then onDone(false, "Live SetupScene not available.") end
            return
        end

        local okDC, setupVM = Core.SafeCall(setupScene, "GetDataContext")
        if not (okDC and Core.IsValidObj(setupVM)) then
            setupVM = Core.FindFirstNonDefaultOf("PortalWarsUICustomGameLobbySetupViewModel")
        end
        local lobbyCfg = Core.IsValidObj(setupVM) and Core.SafeGet(setupVM, "GameLobbyConfig") or nil
        if not Core.IsValidObj(lobbyCfg) then
            State.privacy_apply_in_flight = false
            Core.SafeCall(setupScene, "CloseScene")
            if onDone then onDone(false, "SetupVM.GameLobbyConfig not valid.") end
            return
        end

        Core.SafeSet(lobbyCfg, "JoinPolicy", policyInt)
        Core.SafeCall(lobbyCfg, "K2_BroadcastFieldValueChanged", FName("JoinPolicy"))
        local okApply = Core.SafeCall(setupScene, "ApplyLobbyConfig")
        if okApply then
            State.session_lobby_meta.join_policy = policyInt
        end

        Core.DelayGameThread(220, function()
            if Core.IsValidObj(setupScene) then Core.SafeCall(setupScene, "CloseScene") end
            if jobId ~= State.privacy_job_id then return end
            State.privacy_apply_in_flight = false
            local label = JOIN_POLICY_LABELS[policyInt] or tostring(policyInt)
            if onDone then
                onDone(okApply == true, okApply and ("Lobby privacy set to " .. label .. ".") or "ApplyLobbyConfig failed.")
            end
        end)
    end

    local setupScene = FindLiveSetupScene(Core, ctx.Log)
    if Core.IsValidObj(setupScene) then
        CommitSetup(setupScene)
        return true, "Applying lobby privacy..."
    end

    local playBtn = FindLiveLobbyPlayButton(Core, ctx.Log)
    if Core.IsValidObj(playBtn) and Core.SafeCall(playBtn, "OpenLobbySetupScene") then
        Core.DelayGameThread(320, function()
            if jobId ~= State.privacy_job_id then return end
            CommitSetup(FindLiveSetupScene(Core, ctx.Log))
        end)
        return true, "Opening Setup to update privacy..."
    end

    State.privacy_apply_in_flight = false
    local errMsg = "Could not open Custom Lobby Setup."
    if onDone then onDone(false, errMsg) end
    return false, errMsg
end

--------------------------------------------------------------------------------
-- 7. Piqueserver Votekick (/votekick, /y, /cancel, /togglevotekick)
--------------------------------------------------------------------------------

local function CompleteVotekick(ctx, vk)
    State.votekick = { active = false }
    ctx.state.votekick = State.votekick

    local tempMin = math.max(1, math.floor(tonumber((ctx.config.votekick or {}).tempban_minutes) or 30))
    local reason = string.format("Votekicked (%s)", tostring(vk.reason or "majority vote"))
    local target = IsTargetStillConnected(ctx, vk.target_name, vk.target_eos)

    Moderation.AddBan(ctx, {
        target = target,
        name = vk.target_name,
        eos_id = vk.target_eos,
        platform = vk.target_platform or "",
        minutes = tempMin,
        reason = reason,
    })

    ctx.Broadcast(string.format("Votekick PASSED against '%s'! Kicked + %d-min temp-ban.",
        tostring(vk.target_name), tempMin))
    ctx.Core.RecordEvent(ctx.mod_name, "votekick_passed", {
        target = vk.target_name,
        eos_id = vk.target_eos,
        minutes = tempMin,
    })
end

function Moderation.CancelVotekick(ctx, reason)
    if not (State.votekick and State.votekick.active) then return false end
    local name = State.votekick.target_name
    State.votekick = { active = false }
    ctx.state.votekick = State.votekick
    ctx.Broadcast(string.format("Votekick against '%s' cancelled%s.",
        tostring(name), reason and (" (" .. tostring(reason) .. ")") or ""))
    return true
end

--------------------------------------------------------------------------------
-- 8. Reports, MOTD & Returning-Player Greetings
--------------------------------------------------------------------------------

local function AppendReportLog(ctx, reporter, target, reason)
    local line = string.format("[%s] map=%s reporter='%s' (%s) target='%s' (%s) reason=%s\n",
        os.date("%Y-%m-%d %H:%M:%S"),
        tostring(ctx.Engine:GetCurrentMapDisplayName() or "Lobby"),
        tostring(reporter and reporter.name or "?"),
        tostring(reporter and reporter.eos_id or ""),
        tostring(target and target.name or "?"),
        tostring(target and target.eos_id or ""),
        tostring(reason or ""))
    local f, err = io.open(ctx.mod_dir .. "reports.log", "ab")
    if not f then return false, err end
    f:write(line)
    f:close()
    return true, nil
end

local function SendJoinMotd(ctx, playerRec)
    local motd = (ctx.config and ctx.config.motd) or {}
    if motd.enabled == false then return end

    local lines = motd.lines or {}
    local targetObj = {
        name = playerRec.name,
        pc = playerRec.pc,
        eos_id = playerRec.eos_id,
        is_local = false,
    }

    local function Deliver(text)
        if motd.join_whisper ~= false then
            ctx.Whisper(targetObj, text)
        else
            ctx.Broadcast(text, { use_server_prefix = true })
        end
    end

    local key = GetActorKey(playerRec)
    local isReturning = (State.returning_roster[key] == true)
        or ctx.IsTrusted(playerRec.name, playerRec.eos_id)
        or ctx.IsWhitelisted(playerRec.name, playerRec.eos_id)

    if motd.returning_player_greeting ~= false and isReturning then
        Deliver(string.format("Welcome back, %s!", tostring(playerRec.name)))
    end
    State.returning_roster[key] = true

    for _, line in ipairs(lines) do
        local s = ctx.Core.Trim(tostring(line or ""))
        if #s > 0 then
            Deliver(s)
        end
    end
end

--------------------------------------------------------------------------------
-- 9. 500 ms O(1) Tick, OnTransition, Reload & Inspect
--------------------------------------------------------------------------------

function Moderation.Tick(ctx, tickCount, hostCtx)
    local now = os.clock()

    if hostCtx == "lobby" then
        ReadLobbyMetaO1(ctx)
        if ctx.state.pending_privacy and not State.privacy_apply_in_flight then
            local settle = tonumber((ctx.config.maps or {}).lobby_settle_seconds) or 0.6
            if (now - (ctx.state.lobby_returned_at or now)) >= settle then
                local pol = ctx.state.pending_privacy
                ctx.state.pending_privacy = nil
                ApplyLobbyPrivacy(ctx, pol, function(okP, msgP)
                    if okP then ctx.Broadcast(msgP) else ctx.ChatLocal("Privacy apply failed: " .. tostring(msgP)) end
                end)
            end
        end
    end

    PruneExpiredBans(ctx)
    PruneExpiredMutes()

    -- Check votekick timeout
    local vk = State.votekick
    if vk and vk.active and now >= (vk.ends_at or 0) then
        local cnt = 0
        for _ in pairs(vk.voters or {}) do cnt = cnt + 1 end
        State.votekick = { active = false }
        ctx.state.votekick = State.votekick
        ctx.Broadcast(string.format("Votekick against '%s' expired (%d/%d).",
            tostring(vk.target_name), cnt, vk.needed))
    end

    local players = Moderation.GetConnectedPlayers(ctx, true, tickCount)
    for _, p in ipairs(players) do
        if not p.is_bot and not p.is_host then
            local pKey = GetActorKey(p)

            -- Enforce active bans + lobby lock (3s per-player throttle)
            local ban = FindActiveBan(ctx, p.eos_id, p.unique_id, p.name)
            local lockedReject = (ctx.state.lobby_locked == true) and (not ctx.HasAdminAuthority(p))
            if ban or lockedReject then
                local lastK = State.kick_throttles[pKey] or 0
                if (now - lastK) >= 3.0 then
                    State.kick_throttles[pKey] = now
                    local reason = ban
                        and ("Banned: " .. tostring(ban.reason or (ctx.config.messages or {}).default_ban_reason or "Banned by host."))
                        or ((ctx.config.messages or {}).lobby_locked_reason or "Lobby is currently locked by the host.")
                    ctx.Log(string.format("[Enforce] Removing '%s' (%s) [%s]: %s",
                        p.name, #p.eos_id > 0 and p.eos_id or p.unique_id, hostCtx, reason))
                    Moderation.KickPlayer(ctx, p, reason)
                end
            elseif not State.seen_session_humans[pKey] then
                State.seen_session_humans[pKey] = true
                local pSnap = { name = p.name, pc = p.pc, eos_id = p.eos_id }
                ctx.Core.DelayGameThread(2500, function()
                    if IsTargetStillConnected(ctx, pSnap.name, pSnap.eos_id) then
                        SendJoinMotd(ctx, pSnap)
                    end
                end)
            end
        end
    end

    -- Periodic server announcements
    local motd = (ctx.config and ctx.config.motd) or {}
    local pInt = tonumber(motd.periodic_interval_seconds) or 0
    local pMsgs = motd.periodic_messages or {}
    if pInt > 0 and #pMsgs > 0 then
        if State.last_periodic_at == 0 then
            State.last_periodic_at = now
        elseif (now - State.last_periodic_at) >= pInt then
            State.last_periodic_at = now
            State.periodic_index = (State.periodic_index % #pMsgs) + 1
            local line = ctx.Core.Trim(tostring(pMsgs[State.periodic_index] or ""))
            if #line > 0 then
                ctx.Broadcast(line, { use_server_prefix = true })
            end
        end
    end
end

function Moderation.OnTransition(ctx, prevCtx, newCtx)
    State.kick_throttles = {}
    if newCtx == "none" or newCtx == "lobby" then
        State.cached_spec_team_id = nil
    end
    if newCtx == "none" then
        State.session_lobby_meta = { code = "", name = "", join_policy = 0 }
        State.seen_session_humans = {}
        State.returning_roster = {}
        if State.votekick and State.votekick.active then
            State.votekick = { active = false }
            ctx.state.votekick = State.votekick
        end
    end
end

function Moderation.Reload(ctx, reason)
    PruneExpiredBans(ctx, true)
    PruneExpiredMutes()
    local vkCfg = (ctx.config and ctx.config.votekick) or {}
    State.votekick_enabled = (vkCfg.enabled ~= false)
    return string.format("bans=%d wl=%d trust=%d vk=%s",
        #((ctx.banlist and ctx.banlist.bans) or {}),
        #((ctx.whitelist and ctx.whitelist.players) or {}),
        #((ctx.trusted and ctx.trusted.players) or {}),
        tostring(State.votekick_enabled))
end

function Moderation.GetInspectData(ctx)
    PruneExpiredBans(ctx)
    PruneExpiredMutes()
    local players = Moderation.GetConnectedPlayers(ctx)
    local playersOut = {}
    for _, p in ipairs(players) do
        playersOut[#playersOut + 1] = {
            id = p.index,
            name = p.name,
            team = p.team_label,
            tier = p.tier,
            eos_id = p.eos_id,
            platform = p.platform,
            bot = p.is_bot == true,
            host = p.is_host == true,
            muted = p.is_muted == true,
        }
    end
    local muteCount = 0
    for _ in pairs(State.active_mutes) do muteCount = muteCount + 1 end
    return {
        status = "active",
        lobby_locked = ctx.state.lobby_locked == true,
        lobby_code = State.session_lobby_meta.code,
        lobby_name = State.session_lobby_meta.name,
        join_policy = JOIN_POLICY_LABELS[State.session_lobby_meta.join_policy] or State.session_lobby_meta.join_policy,
        pending_privacy = ctx.state.pending_privacy,
        ban_count = #((ctx.banlist and ctx.banlist.bans) or {}),
        whitelist_count = #((ctx.whitelist and ctx.whitelist.players) or {}),
        trusted_count = #((ctx.trusted and ctx.trusted.players) or {}),
        active_mutes = muteCount,
        votekick_enabled = State.votekick_enabled == true,
        votekick_active = State.votekick and State.votekick.active == true or false,
        connected_count = #playersOut,
        players = playersOut,
    }
end

--------------------------------------------------------------------------------
-- 10. Command Registration (Blueprint §3 Modul 2)
--------------------------------------------------------------------------------

function Moderation.Register(ctx)
    local Core = ctx.Core
    State.votekick_enabled = ((ctx.config and ctx.config.votekick and ctx.config.votekick.enabled) ~= false)
    PruneExpiredBans(ctx, true)

    if ctx.EosLog and type(ctx.EosLog.SetDiscoverCallback) == "function" then
        ctx.EosLog.SetDiscoverCallback(BindEosToPersistentLists)
        if type(ctx.EosLog.ForEachDiscovered) == "function" then
            ctx.EosLog.ForEachDiscovered(function(rec)
                BindEosToPersistentLists(ctx, rec)
            end)
        end
    end

    -- /players (/who)
    ctx.RegisterCommand("players", function(_, senderCtx)
        local players = Moderation.GetConnectedPlayers(ctx)
        if #players == 0 then
            ctx.Whisper(senderCtx, "No connected players found.")
            return
        end
        local isHost = ctx.IsHostSender(senderCtx)
        local lockTag = ctx.state.lobby_locked and " [LOCKED]" or ""
        local shortItems = {}
        local hostLines = {}
        for _, p in ipairs(players) do
            local tags = {}
            if p.is_host then tags[#tags + 1] = "HOST"
            elseif ctx.HasAdminAuthority(p) then tags[#tags + 1] = "ADMIN"
            elseif ctx.IsTrusted(p.name, p.eos_id) then tags[#tags + 1] = "TRUSTED" end
            if p.is_bot then tags[#tags + 1] = "BOT" end
            if p.is_spectator then tags[#tags + 1] = "SPEC" end
            if p.is_muted then tags[#tags + 1] = "MUTED" end
            local tagStr = (#tags > 0) and ("[" .. table.concat(tags, ",") .. "]") or ""
            shortItems[#shortItems + 1] = string.format("#%d %s(%s)%s", p.index, p.name, p.team_label, tagStr)
            if isHost then
                local eosInfo = (#p.eos_id > 0) and (" | " .. p.eos_id) or ""
                local platInfo = (#p.platform > 0) and (" (" .. p.platform .. ")") or ""
                hostLines[#hostLines + 1] = string.format("#%d %s (%s)%s%s%s",
                    p.index, p.name, p.team_label, tagStr ~= "" and (" " .. tagStr) or "", eosInfo, platInfo)
            end
        end

        if isHost then
            ctx.ChatLocal(string.format("Players (%d)%s:\n%s", #players, lockTag, table.concat(hostLines, "\n")))
        else
            ctx.Whisper(senderCtx, string.format("Players (%d)%s: %s", #players, lockTag, table.concat(shortItems, ", ")))
        end
    end, {
        perm = "public",
        aliases = { "who" },
        usage = "/players",
        desc = "List connected players (Host also sees EOS-ID & platform)",
        module = "moderation",
    })

    -- /say <text>
    ctx.RegisterCommand("say", function(args, senderCtx)
        if #args < 1 then
            ctx.Whisper(senderCtx, "Usage: /say <message>")
            return
        end
        ctx.Broadcast(table.concat(args, " "), { use_server_prefix = true })
    end, {
        perm = "admin",
        usage = "/say <message>",
        desc = "Broadcast a server announcement with [Server] prefix",
        module = "moderation",
    })

    -- /kick <#id|name> [reason]
    ctx.RegisterCommand("kick", function(args, senderCtx)
        if #args < 1 then
            ctx.Whisper(senderCtx, "Usage: /kick <#id|name> [reason]")
            return
        end
        local target, err = Moderation.ResolveTarget(ctx, args[1])
        if not target then
            ctx.Whisper(senderCtx, "Kick failed: " .. tostring(err))
            return
        end
        local reason = (#args >= 2) and table.concat(args, " ", 2) or (ctx.config.messages or {}).default_kick_reason
        local ok, kerr = Moderation.KickPlayer(ctx, target, reason)
        if ok then
            ctx.Broadcast(string.format("Kicked '%s' (%s).", target.name, tostring(reason)))
        else
            ctx.ChatLocal("Kick failed for '" .. target.name .. "': " .. tostring(kerr))
        end
    end, {
        perm = "admin",
        usage = "/kick <#id|name> [reason]",
        desc = "Kick player from Lobby & Match with 3s verification",
        module = "moderation",
    })

    -- /ban <#id|name> [reason]
    ctx.RegisterCommand("ban", function(args, senderCtx)
        if #args < 1 then
            ctx.Whisper(senderCtx, "Usage: /ban <#id|name> [reason]")
            return
        end
        local target, err = Moderation.ResolveTarget(ctx, args[1])
        local rawTarget = Core.Trim(args[1])
        if not target and rawTarget:match("^#?%d+$") then
            ctx.Whisper(senderCtx, "Ban failed: " .. tostring(err))
            return
        end
        if target and target.is_host then
            ctx.Whisper(senderCtx, "Refusing to ban the host.")
            return
        end
        if target and target.is_bot then
            ctx.Whisper(senderCtx, "Cannot ban a bot.")
            return
        end
        local reason = (#args >= 2) and table.concat(args, " ", 2) or (ctx.config.messages or {}).default_ban_reason
        local eosArg = (not target and rawTarget:lower():sub(1, 4) == "eos:") and rawTarget:lower() or ""
        local entry = Moderation.AddBan(ctx, {
            target = target,
            name = (not target and #eosArg == 0) and rawTarget or "",
            eos_id = eosArg,
            reason = reason,
        })
        local eosNote = (#tostring(entry.eos_id or "") > 0) and (" [" .. entry.eos_id .. "]") or ""
        ctx.Broadcast(string.format("Banned '%s'%s: %s",
            tostring(#entry.name > 0 and entry.name or entry.eos_id), eosNote, tostring(reason)))
    end, {
        perm = "host",
        usage = "/ban <#id|name|eos:hex> [reason]",
        desc = "Permanent rename-proof EOS-ID ban + immediate kick",
        module = "moderation",
    })

    -- /tempban <#id|name> <min> [reason] (/tban)
    ctx.RegisterCommand("tempban", function(args, senderCtx)
        if #args < 2 then
            ctx.Whisper(senderCtx, "Usage: /tempban <#id|name> <minutes> [reason]")
            return
        end
        local minutes = tonumber(args[2])
        if not minutes or minutes <= 0 then
            ctx.Whisper(senderCtx, "Minutes must be a positive number. Usage: /tempban <#id|name> <minutes> [reason]")
            return
        end
        local target, err = Moderation.ResolveTarget(ctx, args[1])
        local rawTarget = Core.Trim(args[1])
        if not target and rawTarget:match("^#?%d+$") then
            ctx.Whisper(senderCtx, "Tempban failed: " .. tostring(err))
            return
        end
        if target and (target.is_host or target.is_bot) then
            ctx.Whisper(senderCtx, "Cannot tempban host or bot.")
            return
        end
        local reason = (#args >= 3) and table.concat(args, " ", 3) or (ctx.config.messages or {}).default_ban_reason
        local eosArg = (not target and rawTarget:lower():sub(1, 4) == "eos:") and rawTarget:lower() or ""
        local entry = Moderation.AddBan(ctx, {
            target = target,
            name = (not target and #eosArg == 0) and rawTarget or "",
            eos_id = eosArg,
            minutes = minutes,
            reason = reason,
        })
        ctx.Broadcast(string.format("Temp-banned '%s' for %d min: %s",
            tostring(#entry.name > 0 and entry.name or entry.eos_id), math.floor(minutes), tostring(reason)))
    end, {
        perm = "admin",
        aliases = { "tban" },
        usage = "/tempban <#id|name> <min> [reason]",
        desc = "Temporary EOS-ID ban with automatic expiration",
        module = "moderation",
    })

    -- /unban <name|eos_id>
    ctx.RegisterCommand("unban", function(args, senderCtx)
        if #args < 1 then
            ctx.ChatLocal("Usage: /unban <name|eos_id>")
            return
        end
        local q = Core.Trim(table.concat(args, " "))
        local _, idx = FindActiveBan(ctx, q, q, q)
        if not idx then
            ctx.ChatLocal("No ban entry matching '" .. q .. "'.")
            return
        end
        local removed = table.remove(ctx.banlist.bans, idx)
        ctx.SaveBanlist()
        ctx.ChatLocal(string.format("Unbanned '%s' (%s).", tostring(removed.name), tostring(removed.eos_id)))
    end, {
        perm = "host",
        usage = "/unban <name|eos_id>",
        desc = "Remove an entry from banlist.json",
        module = "moderation",
    })

    -- /banlist (/bans)
    ctx.RegisterCommand("banlist", function(_, senderCtx)
        PruneExpiredBans(ctx)
        local bans = (ctx.banlist and ctx.banlist.bans) or {}
        if #bans == 0 then
            ctx.ChatLocal("Banlist is empty.")
            return
        end
        local now = os.time()
        local lines = { string.format("Active Bans (%d):", #bans) }
        for i, b in ipairs(bans) do
            local exp = tonumber(b.expires_at)
            local durStr = (exp and exp > 0) and ("TEMP " .. FormatDurationShort(exp - now)) or "PERM"
            local eosStr = (#tostring(b.eos_id or "") > 0) and (" | " .. b.eos_id) or ""
            lines[#lines + 1] = string.format("%d) %s [%s]%s — %s",
                i, tostring(#tostring(b.name or "") > 0 and b.name or b.unique_id), durStr, eosStr, tostring(b.reason or ""))
        end
        ctx.ChatLocal(table.concat(lines, "\n"))
    end, {
        perm = "admin",
        aliases = { "bans" },
        usage = "/banlist",
        desc = "Show active permanent & temporary bans",
        module = "moderation",
    })

    -- /votekick <#id|name> [reason] (/vk)
    ctx.RegisterCommand("votekick", function(args, senderCtx)
        if not State.votekick_enabled then
            ctx.Whisper(senderCtx, "Votekick is currently disabled.")
            return
        end
        if State.votekick and State.votekick.active then
            ctx.Whisper(senderCtx, string.format("A votekick against '%s' is already in progress! Type /y to vote.",
                tostring(State.votekick.target_name)))
            return
        end
        local now = os.clock()
        if now < (State.votekick_cooldown_until or 0) then
            ctx.Whisper(senderCtx, string.format("Votekick on cooldown (%ds).", math.ceil(State.votekick_cooldown_until - now)))
            return
        end
        if #args < 1 then
            ctx.Whisper(senderCtx, "Usage: /votekick <#id|name> [reason]")
            return
        end

        local target, err = Moderation.ResolveTarget(ctx, args[1])
        if not target then
            ctx.Whisper(senderCtx, "Votekick failed: " .. tostring(err))
            return
        end
        if target.is_bot then
            ctx.Whisper(senderCtx, "Cannot votekick a bot.")
            return
        end
        if target.is_host or ctx.HasAdminAuthority(target) or ctx.IsTrusted(target.name, target.eos_id) then
            ctx.Whisper(senderCtx, "'" .. target.name .. "' is immune to votekick.")
            return
        end

        local initiatorKey = GetActorKey(senderCtx)
        local targetKey = GetActorKey(target)
        if initiatorKey == targetKey then
            ctx.Whisper(senderCtx, "You cannot votekick yourself.")
            return
        end

        local vkCfg = (ctx.config and ctx.config.votekick) or {}
        local ratio = tonumber(vkCfg.ratio) or 0.6
        local minVoters = math.max(2, math.floor(tonumber(vkCfg.min_voters) or 2))
        local dur = math.max(10, tonumber(vkCfg.duration_seconds) or 45)
        local cd = math.max(0, tonumber(vkCfg.cooldown_seconds) or 60)

        local humans = ctx.GetHumanCount()
        local needed = math.max(minVoters, math.ceil(math.max(1, humans - 1) * ratio))
        local reason = (#args >= 2) and table.concat(args, " ", 2) or "Votekick"

        State.votekick = {
            active = true,
            target_name = target.name,
            target_eos = target.eos_id or "",
            target_uid = target.unique_id or "",
            target_platform = target.platform or "",
            reason = reason,
            started_at = now,
            ends_at = now + dur,
            needed = needed,
            voters = { [initiatorKey] = true },
        }
        ctx.state.votekick = State.votekick
        State.votekick_cooldown_until = now + cd

        ctx.Broadcast(string.format("VOTEKICK '%s' (%s) started by %s [1/%d, %ds] — type /y to kick!",
            target.name, reason, tostring(senderCtx and senderCtx.name or "Player"), needed, math.floor(dur)))
    end, {
        perm = "public",
        block_when_muted = true,
        aliases = { "vk" },
        usage = "/votekick <#id|name> [reason]",
        desc = "Start a votekick (kick + 30m temp-ban on majority)",
        module = "moderation",
    })

    -- /y (/yes)
    ctx.RegisterCommand("y", function(_, senderCtx)
        local vk = State.votekick
        if not vk or not vk.active then
            ctx.Whisper(senderCtx, "No votekick is currently active.")
            return
        end
        local vKey = GetActorKey(senderCtx)
        if (#vk.target_eos > 0 and vKey == vk.target_eos:lower())
            or vKey == ("name:" .. tostring(vk.target_name):lower())
        then
            ctx.Whisper(senderCtx, "You cannot vote in your own votekick.")
            return
        end
        if vk.voters[vKey] then
            ctx.Whisper(senderCtx, "You have already voted.")
            return
        end
        vk.voters[vKey] = true

        local count = 0
        for _ in pairs(vk.voters) do count = count + 1 end
        ctx.Broadcast(string.format("%s voted YES to kick '%s' (%d/%d).",
            tostring(senderCtx and senderCtx.name or "Player"), vk.target_name, count, vk.needed))

        if count >= vk.needed then
            CompleteVotekick(ctx, vk)
        end
    end, {
        perm = "public",
        block_when_muted = true,
        aliases = { "yes" },
        usage = "/y",
        desc = "Vote YES in active votekick",
        module = "moderation",
    })

    -- /cancel
    ctx.RegisterCommand("cancel", function(_, senderCtx)
        local cancelledAny = false
        if Moderation.CancelVotekick(ctx, "by admin") then
            cancelledAny = true
        end
        local mapsRec = ctx.modules and ctx.modules.maps
        if mapsRec and mapsRec.status == "active" and type(mapsRec.mod.CancelVote) == "function" then
            if mapsRec.mod.CancelVote(ctx, "by admin") then
                cancelledAny = true
            end
        end
        if not cancelledAny then
            ctx.Whisper(senderCtx, "No active votekick or map vote to cancel.")
        end
    end, {
        perm = "admin",
        usage = "/cancel",
        desc = "Cancel active votekick or map vote",
        module = "moderation",
    })

    -- /togglevotekick (/tvk)
    ctx.RegisterCommand("togglevotekick", function()
        State.votekick_enabled = not State.votekick_enabled
        if not State.votekick_enabled then
            Moderation.CancelVotekick(ctx, "votekick disabled")
        end
        ctx.Broadcast("Votekick is now " .. (State.votekick_enabled and "ENABLED." or "DISABLED."))
    end, {
        perm = "admin",
        aliases = { "tvk" },
        usage = "/togglevotekick",
        desc = "Toggle votekick on/off for this session",
        module = "moderation",
    })

    -- Shared helper for /whitelist & /trust
    local function HandleRoleListCommand(listName, listTbl, saveFn, args, senderCtx, cmdPrefix)
        local sub = args[1] and Core.Trim(args[1]):lower() or "list"
        listTbl.players = listTbl.players or {}

        if sub == "list" then
            if #listTbl.players == 0 then
                ctx.ChatLocal(listName .. " list is empty.")
                return
            end
            local items = {}
            for _, entry in ipairs(listTbl.players) do
                if type(entry) == "string" then
                    items[#items + 1] = entry
                elseif type(entry) == "table" then
                    local eos = (#tostring(entry.eos_id or "") > 0) and (" [" .. entry.eos_id .. "]") or ""
                    items[#items + 1] = tostring(entry.name or "?") .. eos
                end
            end
            ctx.ChatLocal(string.format("%s (%d): %s", listName, #items, table.concat(items, ", ")))
            return
        end

        if sub == "add" then
            if #args < 2 then
                ctx.Whisper(senderCtx, "Usage: " .. cmdPrefix .. " add <#id|name>")
                return
            end
            local q = Core.Trim(table.concat(args, " ", 2))
            local target = Moderation.ResolveTarget(ctx, q)
            local targetName = target and target.name or q
            local targetEos = target and target.eos_id or ""
            if target and target.is_bot then
                ctx.Whisper(senderCtx, "Cannot add a bot to " .. listName .. ".")
                return
            end
            if #targetEos == 0 and ctx.EosLog and type(ctx.EosLog.Lookup) == "function" then
                local rec = ctx.EosLog.Lookup(targetName)
                if rec then targetEos = rec.eos_id or "" end
            end

            local lowN, lowE = targetName:lower(), targetEos:lower()
            for _, e in ipairs(listTbl.players) do
                local en = (type(e) == "table" and tostring(e.name or "") or tostring(e)):lower()
                local ee = (type(e) == "table" and tostring(e.eos_id or "") or ""):lower()
                if (#lowN > 0 and en == lowN) or (#lowE > 0 and ee == lowE) then
                    ctx.Whisper(senderCtx, "'" .. targetName .. "' is already in " .. listName .. ".")
                    return
                end
            end

            listTbl.players[#listTbl.players + 1] = {
                name = targetName,
                eos_id = targetEos,
                added_by = tostring(senderCtx and senderCtx.name or "Host"),
                timestamp = os.date("!%Y-%m-%dT%H:%M:%SZ"),
            }
            saveFn()
            ctx.Broadcast(string.format("Added '%s'%s to %s.",
                targetName, #targetEos > 0 and (" [" .. targetEos .. "]") or "", listName))
            return
        end

        if sub == "remove" or sub == "rem" or sub == "del" then
            if #args < 2 then
                ctx.Whisper(senderCtx, "Usage: " .. cmdPrefix .. " remove <#id|name|eos_id>")
                return
            end
            local q = Core.Trim(table.concat(args, " ", 2))
            local target = Moderation.ResolveTarget(ctx, q)
            local qLow = (target and target.name or q):lower()
            local eLow = (target and target.eos_id or ""):lower()
            for i, e in ipairs(listTbl.players) do
                local en = (type(e) == "table" and tostring(e.name or "") or tostring(e)):lower()
                local ee = (type(e) == "table" and tostring(e.eos_id or "") or ""):lower()
                if en == qLow or (#eLow > 0 and ee == eLow) or ee == q:lower() then
                    local removed = table.remove(listTbl.players, i)
                    saveFn()
                    local rName = type(removed) == "table" and tostring(removed.name or q) or tostring(removed)
                    ctx.Broadcast(string.format("Removed '%s' from %s.", rName, listName))
                    return
                end
            end
            ctx.Whisper(senderCtx, "'" .. q .. "' not found in " .. listName .. ".")
            return
        end

        ctx.Whisper(senderCtx, "Usage: " .. cmdPrefix .. " <add|remove|list> [#id|name]")
    end

    -- /whitelist (/wl)
    ctx.RegisterCommand("whitelist", function(args, senderCtx)
        ctx.whitelist = ctx.whitelist or { version = 1, players = {} }
        HandleRoleListCommand("Admin Whitelist", ctx.whitelist, ctx.SaveWhitelist, args, senderCtx, "/whitelist")
    end, {
        perm = "host",
        aliases = { "wl" },
        usage = "/whitelist <add|remove|list> [#id|name]",
        desc = "Manage Admin whitelist (EOS-ID backed)",
        module = "moderation",
    })

    -- /trust
    ctx.RegisterCommand("trust", function(args, senderCtx)
        ctx.trusted = ctx.trusted or { version = 1, players = {} }
        HandleRoleListCommand("Trusted", ctx.trusted, ctx.SaveTrusted, args, senderCtx, "/trust")
    end, {
        perm = "admin",
        usage = "/trust <add|remove|list> [#id|name]",
        desc = "Manage Trusted players (immune to votekick & AFK spec-kick)",
        module = "moderation",
    })

    -- /public, /private, /privacy
    local function HandlePrivacyChange(policyInt, senderCtx)
        local ok, msg = ApplyLobbyPrivacy(ctx, policyInt, function(doneOk, doneMsg)
            if doneOk then
                ctx.Broadcast(doneMsg)
            else
                ctx.Whisper(senderCtx, "Privacy change failed: " .. tostring(doneMsg))
            end
        end)
        if ok and ctx.Engine:GetHostContext(false) == "match" then
            ctx.Broadcast(msg)
        elseif not ok then
            ctx.Whisper(senderCtx, msg)
        end
    end

    ctx.RegisterCommand("public", function(_, senderCtx)
        HandlePrivacyChange(1, senderCtx)
    end, {
        perm = "host",
        usage = "/public",
        desc = "Set Custom Lobby privacy to Public",
        module = "moderation",
    })

    ctx.RegisterCommand("private", function(_, senderCtx)
        HandlePrivacyChange(2, senderCtx)
    end, {
        perm = "host",
        usage = "/private",
        desc = "Set Custom Lobby privacy to Private (Invite-Only)",
        module = "moderation",
    })

    ctx.RegisterCommand("privacy", function(args, senderCtx)
        ReadLobbyMetaO1(ctx)
        if #args < 1 then
            local cur = JOIN_POLICY_LABELS[State.session_lobby_meta.join_policy] or "Unknown"
            local pend = ctx.state.pending_privacy and (" | Pending=" .. tostring(JOIN_POLICY_LABELS[ctx.state.pending_privacy] or ctx.state.pending_privacy)) or ""
            ctx.ChatLocal("Lobby Privacy: " .. cur .. pend)
            return
        end
        local arg = Core.Trim(args[1]):lower()
        local pol = nil
        if arg == "public" or arg == "pub" or arg == "open" or arg == "1" then
            pol = 1
        elseif arg == "private" or arg == "priv" or arg == "invite" or arg == "inviteonly" or arg == "2" then
            pol = 2
        elseif arg == "closed" or arg == "close" or arg == "3" then
            pol = 3
        end
        if not pol then
            ctx.Whisper(senderCtx, "Usage: /privacy [public|private|closed]")
            return
        end
        HandlePrivacyChange(pol, senderCtx)
    end, {
        perm = "host",
        usage = "/privacy [public|private|closed]",
        desc = "Show or change Custom Lobby privacy",
        module = "moderation",
    })

    -- /code [share]
    ctx.RegisterCommand("code", function(args, senderCtx)
        ReadLobbyMetaO1(ctx)
        local sub = args[1] and Core.Trim(args[1]):lower() or ""
        local code = State.session_lobby_meta.code
        if #code == 0 then
            ctx.Whisper(senderCtx, "Lobby code not available yet (visit Custom Lobby first).")
            return
        end
        local pol = JOIN_POLICY_LABELS[State.session_lobby_meta.join_policy] or "?"
        local name = (#State.session_lobby_meta.name > 0) and (" | " .. State.session_lobby_meta.name) or ""
        local text = string.format("Lobby Code: %s | Privacy: %s%s", code, pol, name)
        if sub == "share" then
            if not ctx.HasTierPermission(senderCtx, "admin") then
                ctx.Whisper(senderCtx, "Permission denied: /code share requires Admin.")
                return
            end
            ctx.Broadcast(text)
        else
            ctx.Whisper(senderCtx, text)
        end
    end, {
        perm = "public",
        usage = "/code [share]",
        desc = "Show Lobby code privately or share it publicly (Admin)",
        module = "moderation",
    })

    -- /lock & /unlock
    ctx.RegisterCommand("lock", function()
        ctx.state.lobby_locked = true
        ctx.Broadcast("Lobby LOCKED. Newly joining non-admins will be rejected.")
    end, {
        perm = "host",
        usage = "/lock",
        desc = "Lock lobby against newly joining non-admins",
        module = "moderation",
    })

    ctx.RegisterCommand("unlock", function()
        ctx.state.lobby_locked = false
        ctx.Broadcast("Lobby UNLOCKED. Players may join freely.")
    end, {
        perm = "host",
        usage = "/unlock",
        desc = "Unlock lobby",
        module = "moderation",
    })

    -- /tm <#id|name> [min] (/mute) and /unmute <#id|name>
    ctx.RegisterCommand("tm", function(args, senderCtx)
        if #args < 1 then
            ctx.Whisper(senderCtx, "Usage: /tm <#id|name> [minutes]")
            return
        end
        local target, err = Moderation.ResolveTarget(ctx, args[1])
        if not target then
            ctx.Whisper(senderCtx, "Mute failed: " .. tostring(err))
            return
        end
        if target.is_host or target.is_bot then
            ctx.Whisper(senderCtx, "Cannot mute host or bot.")
            return
        end

        local defaultMin = tonumber((ctx.config.mute or {}).default_minutes) or 10
        local minutes = args[2] and tonumber(args[2]) or defaultMin
        if not minutes or minutes < 0 then
            ctx.Whisper(senderCtx, "Invalid minutes. Usage: /tm <#id|name> [minutes]")
            return
        end

        if minutes == 0 then
            ClearPlayerMute(ctx, target)
            ctx.Broadcast(string.format("Unmuted '%s'.", target.name))
            return
        end

        local key = GetActorKey(target)
        State.active_mutes[key] = {
            name = target.name,
            name_low = target.name:lower(),
            eos_id = (target.eos_id or ""):lower(),
            expires_at = os.time() + math.floor(minutes * 60),
        }
        SetLobbyVoiceMute(ctx, target.name, target.lpvm, true)
        ctx.Broadcast(string.format("Muted '%s' for %d min (voice + votes/commands).", target.name, math.floor(minutes)))
    end, {
        perm = "admin",
        aliases = { "mute" },
        usage = "/tm <#id|name> [min]",
        desc = "Timed mute: Lobby voice mute + command/vote mute (0 unmutes)",
        module = "moderation",
    })

    ctx.RegisterCommand("unmute", function(args, senderCtx)
        if #args < 1 then
            ctx.Whisper(senderCtx, "Usage: /unmute <#id|name>")
            return
        end
        local target, err = Moderation.ResolveTarget(ctx, args[1])
        if not target then
            -- Allow unmuting offline/renamed entry by name
            local qLow = Core.Trim(args[1]):lower()
            local removed = false
            for k, m in pairs(State.active_mutes) do
                if m.name_low == qLow or m.eos_id == qLow then
                    State.active_mutes[k] = nil
                    removed = true
                end
            end
            if removed then
                ctx.Broadcast("Unmuted '" .. args[1] .. "'.")
            else
                ctx.Whisper(senderCtx, "Unmute failed: " .. tostring(err))
            end
            return
        end
        ClearPlayerMute(ctx, target)
        ctx.Broadcast(string.format("Unmuted '%s'.", target.name))
    end, {
        perm = "admin",
        usage = "/unmute <#id|name>",
        desc = "Remove mute from player",
        module = "moderation",
    })

    -- /report <#id|name> <reason>
    ctx.RegisterCommand("report", function(args, senderCtx)
        if #args < 2 then
            ctx.Whisper(senderCtx, "Usage: /report <#id|name> <reason>")
            return
        end
        local target, err = Moderation.ResolveTarget(ctx, args[1])
        if not target then
            ctx.Whisper(senderCtx, "Report failed: " .. tostring(err))
            return
        end
        local reason = table.concat(args, " ", 2)
        local okW, errW = AppendReportLog(ctx, senderCtx, target, reason)
        if not okW then
            ctx.Whisper(senderCtx, "Could not save report (" .. tostring(errW) .. ").")
            return
        end
        ctx.Whisper(senderCtx, string.format("Report against '%s' logged. Thank you!", target.name))
        if not (senderCtx and senderCtx.is_local) then
            ctx.ChatLocal(string.format("[REPORT] %s reported '%s'%s: %s",
                tostring(senderCtx and senderCtx.name or "?"),
                target.name,
                #target.eos_id > 0 and (" [" .. target.eos_id .. "]") or "",
                reason))
        end
    end, {
        perm = "public",
        block_when_muted = true,
        usage = "/report <#id|name> <reason>",
        desc = "Report a player to the Host (logged to reports.log)",
        module = "moderation",
    })
end

return Moderation
