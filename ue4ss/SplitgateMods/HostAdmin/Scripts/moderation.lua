-- ============================================================================
-- HostAdmin Module: moderation.lua
-- Commands (Lobby + Match): !players, !whitelist (!wl), !kick, !ban, !unban,
--                           !lock, !unlock, !team, !spec, !play
-- ============================================================================

local Moderation = {}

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

local function GetPlayerTeamId(Core, ps)
    local t = Core.SafeGet(ps, "TeamID")
    if type(t) == "number" then return t end
    if t ~= nil then
        local ok, inner = pcall(function() return t.TeamID end)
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

function Moderation.GetSpectatorTeamId(ctx)
    local Core = ctx.Core
    local lvm = ctx.Engine:GetGameLobbyVM()
    if Core.IsValidObj(lvm) then
        local specVM = Core.SafeGet(lvm, "Spectators")
        if Core.IsValidObj(specVM) then
            local tid = GetPlayerTeamId(Core, specVM)
            if tid >= 0 then return tid end
        end
    end
    local okLib, lib = pcall(StaticFindObject, "/Script/GameFramework1047.Default__GF1047TeamIdFunctionLibrary")
    if okLib and Core.IsValidObj(lib) then
        for _, fn in ipairs({ "GetSpectatorTeamId", "GetSpectatorTeam", "SpectatorTeamId" }) do
            local okR, res = Core.SafeCall(lib, fn)
            if okR and res ~= nil then
                if type(res) == "number" then return res end
                local okI, inner = pcall(function() return res.TeamID end)
                if okI and type(inner) == "number" then return inner end
            end
        end
    end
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
                        list[#list + 1] = {
                            index = #list + 1,
                            ps = nil,
                            pc = nil,
                            lpvm = lpvm,
                            team_vm = tvm,
                            name = name,
                            unique_id = "NAME_" .. name:lower(),
                            team_raw = rawTid,
                            team_display = teamDisp,
                            team_label = teamLabel,
                            is_bot = false,
                            is_host = isHost,
                            is_spectator = isSpec,
                            in_lobby = true,
                        }
                    end
                end
            end
        end
    end

    -- Walk Teams[], FFATeam, and Spectators directly (avoids out-param issues on GetAllPlayerVMs!)
    local teamsArr = Core.SafeGet(lobbyVM, "Teams")
    if teamsArr then
        for ti, tvm in ipairs(Core.SnapshotTArray(teamsArr)) do
            CollectFromTeamVM(tvm, ti, "T" .. tostring(ti), false)
        end
    end
    CollectFromTeamVM(Core.SafeGet(lobbyVM, "FFATeam"), 0, "FFA", false)
    CollectFromTeamVM(Core.SafeGet(lobbyVM, "Spectators"), -1, "SPEC", true)

    -- Fallback: ensure LocalLobbyPlayer is always included if none of the team arrays had it
    local localLP = Core.SafeGet(lobbyVM, "LocalLobbyPlayer")
    if Core.IsValidObj(localLP) then
        local addr = Core.GetAddressKey(localLP)
        if not seen[addr] then
            local name = GetLobbyPlayerName(Core, localLP)
            if #name > 0 then
                seen[addr] = true
                list[#list + 1] = {
                    index = #list + 1,
                    ps = nil,
                    pc = nil,
                    lpvm = localLP,
                    team_vm = nil,
                    name = name,
                    unique_id = "NAME_" .. name:lower(),
                    team_raw = -1,
                    team_display = -1,
                    team_label = "LOBBY",
                    is_bot = false,
                    is_host = (Core.SafeGet(localLP, "bIsLobbyLeader") == true) or (#leaderAddr > 0 and addr == leaderAddr),
                    is_spectator = false,
                    in_lobby = true,
                }
            end
        end
    end

    return list
end

function Moderation.GetConnectedPlayers(ctx)
    local Core = ctx.Core
    local gs = ctx.Engine:GetGameState(false)
    if not Core.IsValidObj(gs) then
        return Moderation.GetLobbyPlayers(ctx)
    end

    local list = {}
    local arr = Core.SafeGet(gs, "PlayerArray")
    if not arr then return list end

    local snap = Core.SnapshotTArray(arr)
    local zeroIdx = (ctx.config or {}).team_id_zero_indexed == true
    local specTeamId = Moderation.GetSpectatorTeamId(ctx)
    local idx = 0
    for _, ps in ipairs(snap) do
        if Core.IsValidObj(ps) then
            idx = idx + 1
            local isBot = Core.IsBotPlayerState(ps)
            local pc = FindControllerForPS(Core, ps, isBot)
            local teamRaw = GetPlayerTeamId(Core, ps)
            local isSpec = (Core.SafeGet(ps, "bIsSpectator") == true) or (teamRaw == specTeamId)
            local teamDisp = (not isSpec and zeroIdx and teamRaw >= 0) and (teamRaw + 1) or teamRaw
            local teamLabel = isSpec and "SPEC" or ((teamDisp >= 0) and ("T" .. tostring(teamDisp)) or "T?")
            list[#list + 1] = {
                index = idx,
                ps = ps,
                pc = pc,
                lpvm = nil,
                name = Core.GetPlayerNameSafe(ps),
                unique_id = Core.GetSafePlayerId(ps),
                team_raw = teamRaw,
                team_display = teamDisp,
                team_label = teamLabel,
                is_bot = isBot,
                is_host = (not isBot) and IsHostController(Core, pc) or false,
                is_spectator = isSpec,
                in_lobby = false,
            }
        end
    end
    return list
end

function Moderation.ResolveTarget(ctx, query)
    local Core = ctx.Core
    local q = Core.Trim(query or "")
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
        if p.unique_id:lower() == qLow or p.name:lower() == qLow then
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
    if #qLow == 0 then return nil, nil end

    local lobbyVM = ctx.Engine:GetGameLobbyVM()
    if not Core.IsValidObj(lobbyVM) then return nil, nil end

    for _, p in ipairs(Moderation.GetLobbyPlayers(ctx)) do
        if p.name:lower() == qLow and Core.IsValidObj(p.lpvm) then
            return lobbyVM, p.lpvm
        end
    end
    return lobbyVM, nil
end

function Moderation.MoveLobbyPlayerToTeam(ctx, lobbyVM, lpvm, targetTeamVM)
    local Core = ctx.Core
    if not (Core.IsValidObj(lobbyVM) and Core.IsValidObj(lpvm) and Core.IsValidObj(targetTeamVM)) then
        return false, "Lobby VM, player VM, or team VM is invalid."
    end
    -- Verified signature from UE4SS.log:
    -- AddOrMovePlayerToTeamAsync(ObjectProperty PlayerToAdd, StructProperty TeamToAddTo)
    local teamStruct = Core.SafeGet(targetTeamVM, "TeamID")
    local rawTid = GetPlayerTeamId(Core, targetTeamVM)
    local ok1, err1 = false, nil
    if teamStruct ~= nil then
        ok1, err1 = Core.SafeCall(lobbyVM, "AddOrMovePlayerToTeamAsync", lpvm, teamStruct)
    end
    if not ok1 and rawTid >= 0 then
        ok1, err1 = Core.SafeCall(lobbyVM, "AddOrMovePlayerToTeamAsync", lpvm, { TeamID = rawTid })
    end
    if ok1 then
        ctx.Log(string.format("MoveLobbyPlayerToTeam: AddOrMovePlayerToTeamAsync(player, TeamID=%d) succeeded.", rawTid))
        return true, nil
    end
    ctx.Log("MoveLobbyPlayerToTeam failed (TeamID=" .. tostring(rawTid) .. "): " .. tostring(err1))
    return false, "AddOrMovePlayerToTeamAsync failed."
end

function Moderation.KickFromLobbyByName(ctx, targetName, knownLpvm)
    local Core = ctx.Core
    local lobbyVM = ctx.Engine:GetGameLobbyVM()
    if not Core.IsValidObj(lobbyVM) then return false end

    local lpvm = knownLpvm
    if not Core.IsValidObj(lpvm) then
        _, lpvm = FindLobbyPlayerByName(ctx, targetName)
    end
    if Core.IsValidObj(lpvm) then
        if Core.SafeCall(lobbyVM, "KickPlayer", lpvm) then
            ctx.Log(string.format("Removed '%s' from Custom Lobby via GameLobbyVM:KickPlayer.", tostring(targetName)))
            return true
        end
    end
    return false
end

function Moderation.KickController(ctx, pc, reason, targetName, knownLpvm)
    local Core = ctx.Core
    local kickedLobby = false
    if targetName or Core.IsValidObj(knownLpvm) then
        kickedLobby = Moderation.KickFromLobbyByName(ctx, targetName, knownLpvm)
    end
    if not Core.IsValidObj(pc) then
        if kickedLobby then return true, nil end
        return false, "PlayerController not valid"
    end
    if IsHostController(Core, pc) then return false, "Refusing to kick the local host." end

    local msg = tostring(reason or (ctx.config.messages or {}).default_kick_reason or "Kicked by host.")
    local gm = ctx.Engine:GetGameMode()
    if Core.IsValidObj(gm) then
        local session = Core.SafeGet(gm, "GameSession")
        if Core.IsValidObj(session) then
            if Core.SafeCall(session, "KickPlayer", pc, Core.MakeFText(msg)) then
                return true, nil
            end
        end
    end
    if Core.SafeCall(pc, "ClientReturnToMainMenuWithTextReason", Core.MakeFText(msg)) then return true, nil end
    if Core.SafeCall(pc, "ClientReturnToMainMenu", msg) then return true, nil end
    if Core.SafeCall(pc, "K2_DestroyActor") then return true, nil end
    if kickedLobby then return true, nil end
    return false, "All kick methods failed."
end

local function FindBan(ctx, uid, name)
    local bans = (ctx.banlist and ctx.banlist.bans) or {}
    local uLow = (uid or ""):lower()
    local nLow = (name or ""):lower()
    for i, b in ipairs(bans) do
        local bu = tostring(b.unique_id or ""):lower()
        local bn = tostring(b.name or ""):lower()
        if (#uLow > 0 and bu == uLow) or (#nLow > 0 and bn == nLow) then
            return b, i
        end
    end
    return nil, nil
end

local function FindWhitelistEntry(ctx, nameOrQuery)
    local players = (ctx.whitelist and ctx.whitelist.players) or {}
    local qLow = ctx.Core.Trim(tostring(nameOrQuery or "")):lower()
    if #qLow == 0 then return nil, nil end
    for i, entry in ipairs(players) do
        local en = (type(entry) == "table") and ctx.Core.Trim(tostring(entry.name or "")):lower()
            or ctx.Core.Trim(tostring(entry or "")):lower()
        if en == qLow then
            return entry, i
        end
    end
    return nil, nil
end

function Moderation.EnforceSweep(ctx)
    local bans = (ctx.banlist and ctx.banlist.bans) or {}
    if not ctx.state.lobby_locked and #bans == 0 then return end

    local hostCtx = ctx.Engine:GetHostContext(false)
    if hostCtx == "none" then return end

    local players = Moderation.GetConnectedPlayers(ctx)
    for _, p in ipairs(players) do
        if not p.is_host and not p.is_bot then
            local ban = FindBan(ctx, p.unique_id, p.name)
            if ban then
                local reason = "Banned: " .. tostring(ban.reason or (ctx.config.messages or {}).default_ban_reason or "Banned by host.")
                ctx.Log(string.format("Auto-kicking banned player '%s' (%s) [%s].", p.name, p.unique_id, hostCtx))
                Moderation.KickController(ctx, p.pc, reason, p.name, p.lpvm)
            elseif ctx.state.lobby_locked and not ctx.IsAdminUniqueId(p.unique_id, p.name) then
                local reason = (ctx.config.messages or {}).lobby_locked_reason or "Lobby is locked by the host."
                ctx.Log(string.format("Rejected player '%s' (%s) because lobby is locked [%s].", p.name, p.unique_id, hostCtx))
                Moderation.KickController(ctx, p.pc, reason, p.name, p.lpvm)
            end
        end
    end
end

local function PickBalancedTeamNumber(ctx)
    local players = Moderation.GetConnectedPlayers(ctx)
    local c1, c2 = 0, 0
    for _, p in ipairs(players) do
        if not p.is_spectator then
            if p.team_display == 1 then c1 = c1 + 1
            elseif p.team_display == 2 then c2 = c2 + 1 end
        end
    end
    return (c1 <= c2) and 1 or 2
end

local function PickLobbyPlayTeamVM(Core, lobbyVM, preferredTeamNum)
    local teamsArr = Core.SafeGet(lobbyVM, "Teams")
    local teams = teamsArr and Core.SnapshotTArray(teamsArr) or {}
    if #teams > 0 then
        if preferredTeamNum and teams[preferredTeamNum] and Core.IsValidObj(teams[preferredTeamNum]) then
            return teams[preferredTeamNum], "Team " .. tostring(preferredTeamNum)
        end
        local bestVM, bestIdx, bestCnt = nil, 1, 9999
        for i, tvm in ipairs(teams) do
            if Core.IsValidObj(tvm) then
                local pl = Core.SafeGet(tvm, "Players")
                local cnt = pl and #Core.SnapshotTArray(pl) or 0
                if cnt < bestCnt then
                    bestCnt = cnt
                    bestVM = tvm
                    bestIdx = i
                end
            end
        end
        if Core.IsValidObj(bestVM) then
            return bestVM, "Team " .. tostring(bestIdx)
        end
    end
    local ffaVM = Core.SafeGet(lobbyVM, "FFATeam")
    if Core.IsValidObj(ffaVM) then
        return ffaVM, "FFA"
    end
    return nil, nil
end

local function SetMatchTeamId(Core, ps, internalId)
    if Core.SafeCall(ps, "SetTeam", { TeamID = internalId }) then return true end
    local ts = Core.SafeGet(ps, "TeamID")
    if ts ~= nil then
        pcall(function() ts.TeamID = internalId end)
        if Core.SafeCall(ps, "SetTeam", ts) then return true end
        if Core.SafeSet(ps, "TeamID", ts) then return true end
    end
    return false
end

function Moderation.SetPlayerSpectate(ctx, target, wantSpectate, preferredTeamNum)
    local Core = ctx.Core
    if not target then return false, "Target player not found." end
    if target.is_bot then return false, "Cannot switch a bot to/from spectator." end

    -- Case 1: Custom Lobby (not currently in a match)
    if not Core.IsValidObj(target.ps) then
        local lobbyVM = ctx.Engine:GetGameLobbyVM()
        if not Core.IsValidObj(lobbyVM) then
            return false, "Custom Lobby ViewModel not active."
        end
        local lpvm = target.lpvm
        if not Core.IsValidObj(lpvm) then
            _, lpvm = FindLobbyPlayerByName(ctx, target.name)
        end
        if not Core.IsValidObj(lpvm) then
            return false, "Player '" .. tostring(target.name) .. "' not found in Custom Lobby."
        end

        if wantSpectate then
            local specVM = Core.SafeGet(lobbyVM, "Spectators")
            if not Core.IsValidObj(specVM) then
                return false, "Spectators slot is not available in this lobby."
            end
            local ok, err = Moderation.MoveLobbyPlayerToTeam(ctx, lobbyVM, lpvm, specVM)
            if ok then return true, string.format("Moved '%s' to Spectators (Lobby).", target.name) end
            return false, err
        else
            local playVM, label = PickLobbyPlayTeamVM(Core, lobbyVM, preferredTeamNum)
            if not Core.IsValidObj(playVM) then
                return false, "No active play team found in this lobby."
            end
            local ok, err = Moderation.MoveLobbyPlayerToTeam(ctx, lobbyVM, lpvm, playVM)
            if ok then return true, string.format("Moved '%s' to %s (Lobby).", target.name, tostring(label)) end
            return false, err
        end
    end

    -- Case 2: Live Match
    local ps = target.ps
    local pc = target.pc
    if not Core.IsValidObj(pc) then
        pc = FindControllerForPS(Core, ps, false)
    end
    local key = target.name:lower()
    local zeroIdx = (ctx.config or {}).team_id_zero_indexed == true
    local specTeamId = Moderation.GetSpectatorTeamId(ctx)

    -- Also mirror the change in Custom Lobby VM so it persists across matches!
    local lobbyVM, lpvm = FindLobbyPlayerByName(ctx, target.name)

    if wantSpectate then
        if target.team_raw and target.team_raw >= 0 and target.team_raw ~= specTeamId then
            ctx.state.saved_teams[key] = target.team_display
        end

        -- Unpossess & remove current live character pawn
        local pawn = Core.SafeGet(ps, "PawnPrivate")
        if not Core.IsValidObj(pawn) and Core.IsValidObj(pc) then
            pawn = Core.SafeGet(pc, "AcknowledgedPawn")
        end
        if Core.IsValidObj(pc) then
            Core.SafeCall(pc, "UnPossess")
        end
        if Core.IsValidObj(pawn) then
            Core.SafeCall(pawn, "K2_DestroyActor")
        end

        -- Switch PlayerState + Controller to Spectator
        local teamOk = SetMatchTeamId(Core, ps, specTeamId)
        Core.SafeSet(ps, "bIsSpectator", true)
        Core.SafeCall(ps, "SetIsSpectator", true)
        local stateOk = false
        if Core.IsValidObj(pc) then
            if Core.SafeCall(pc, "ChangeState", FName("Spectating")) then stateOk = true end
            Core.SafeCall(pc, "ClientGotoState", FName("Spectating"))
            Core.SafeCall(pc, "StartSpectatingOnly")
        end
        Core.SafeCall(ps, "ForceNetUpdate")

        if Core.IsValidObj(lobbyVM) and Core.IsValidObj(lpvm) then
            local specVM = Core.SafeGet(lobbyVM, "Spectators")
            if Core.IsValidObj(specVM) then
                Moderation.MoveLobbyPlayerToTeam(ctx, lobbyVM, lpvm, specVM)
            end
        end

        ctx.Log(string.format("[Spectate] '%s' -> SPEC (specTeamId=%d, teamOk=%s, stateOk=%s)",
            target.name, specTeamId, tostring(teamOk), tostring(stateOk)))
        if teamOk or stateOk then
            return true, string.format("'%s' is now Spectating.", target.name)
        end
        return false, "Failed to switch '" .. target.name .. "' to Spectator (see UE4SS.log)."
    else
        local chosenTeam = preferredTeamNum or ctx.state.saved_teams[key] or PickBalancedTeamNumber(ctx)
        if chosenTeam ~= 1 and chosenTeam ~= 2 then chosenTeam = PickBalancedTeamNumber(ctx) end
        local internalId = zeroIdx and (chosenTeam - 1) or chosenTeam

        Core.SafeSet(ps, "bIsSpectator", false)
        Core.SafeSet(ps, "bOnlySpectator", false)
        Core.SafeCall(ps, "SetIsSpectator", false)
        Core.SafeCall(ps, "SetIsOnlyASpectator", false)
        local teamOk = SetMatchTeamId(Core, ps, internalId)

        local spawnOk = false
        if Core.IsValidObj(pc) then
            Core.SafeCall(pc, "ChangeState", FName("Playing"))
            Core.SafeCall(pc, "ClientGotoState", FName("Playing"))
            local gm = ctx.Engine:GetGameMode(true)
            if Core.IsValidObj(gm) then
                if Core.SafeCall(gm, "RestartPlayer", pc) then spawnOk = true end
            end
            if not spawnOk then
                if Core.SafeCall(pc, "ServerRestartPlayer") then spawnOk = true end
            end
        end
        Core.SafeCall(ps, "ForceNetUpdate")

        if Core.IsValidObj(lobbyVM) and Core.IsValidObj(lpvm) then
            local playVM = PickLobbyPlayTeamVM(Core, lobbyVM, chosenTeam)
            if Core.IsValidObj(playVM) then
                Moderation.MoveLobbyPlayerToTeam(ctx, lobbyVM, lpvm, playVM)
            end
        end

        ctx.Log(string.format("[Play] '%s' -> Team %d (raw=%d, teamOk=%s, spawnOk=%s)",
            target.name, chosenTeam, internalId, tostring(teamOk), tostring(spawnOk)))
        if teamOk or spawnOk then
            return true, string.format("'%s' returned to play on Team %d.", target.name, chosenTeam)
        end
        return false, "Failed to return '" .. target.name .. "' to play (see UE4SS.log)."
    end
end

local function ResolveSelfOrTarget(ctx, args, senderCtx, cmdLabel)
    local Core = ctx.Core
    -- No args -> act on sender (public!)
    if #args == 0 then
        if senderCtx and #tostring(senderCtx.name or "") > 0 then
            local found = Moderation.ResolveTarget(ctx, senderCtx.name)
            if found then return found, nil, true end
        end
        return nil, "Could not resolve your player in this session.", true
    end

    -- Specifying another player requires Whitelist / Host permission
    local target, err = Moderation.ResolveTarget(ctx, args[1])
    if not target then return nil, err, false end

    local isSelf = senderCtx and target.name:lower() == tostring(senderCtx.name or ""):lower()
    if not isSelf and not ctx.HasTierPermission(senderCtx, "whitelist") then
        return nil, string.format("No permission to use %s on other players (Host / Whitelist only).", cmdLabel), false
    end
    return target, nil, isSelf
end

function Moderation.Register(ctx)
    local Core = ctx.Core

    ctx.RegisterCommand("players", function()
        local hostCtx = ctx.Engine:GetHostContext(false)
        local players = Moderation.GetConnectedPlayers(ctx)
        if #players == 0 then
            ctx.Notify("No connected players found.")
            return
        end
        local ctxLabel = (hostCtx == "lobby") and "Lobby" or "Match"
        ctx.Log(string.format("=== Connected %s Players (%d) | Lobby Locked: %s ===", ctxLabel, #players, tostring(ctx.state.lobby_locked)))
        local chatItems = {}
        for _, p in ipairs(players) do
            local tags = {}
            if p.is_host then tags[#tags + 1] = "HOST" end
            if p.is_bot then tags[#tags + 1] = "BOT" end
            if not p.is_host and ctx.IsAdminUniqueId(p.unique_id, p.name) then tags[#tags + 1] = "WL" end
            local tagStr = (#tags > 0) and ("[" .. table.concat(tags, ",") .. "]") or ""
            local teamShort = p.team_label or ((p.team_display and p.team_display >= 0) and ("T" .. tostring(p.team_display)) or "T?")
            ctx.Log(string.format("  #%d | %s %s | Team: %s | Id: %s", p.index, p.name, tagStr, teamShort, p.unique_id))
            chatItems[#chatItems + 1] = string.format("#%d %s%s(%s)", p.index, p.name, #tagStr > 0 and (" " .. tagStr) or "", teamShort)
        end
        local lockTag = ctx.state.lobby_locked and " [LOCKED]" or ""
        ctx.Notify(string.format("%s Players (%d)%s: %s", ctxLabel, #players, lockTag, table.concat(chatItems, ", ")))
    end, { perm = "public", context = "both", desc = "List connected players" })

    local function HandleWhitelist(args, senderCtx)
        local sub = args[1] and Core.Trim(args[1]):lower() or "list"
        ctx.whitelist = ctx.whitelist or { version = 1, players = {} }
        ctx.whitelist.players = ctx.whitelist.players or {}

        if sub == "list" or sub == "ls" then
            local names = {}
            for _, entry in ipairs(ctx.whitelist.players) do
                local n = (type(entry) == "table") and tostring(entry.name or "") or tostring(entry or "")
                if #n > 0 then names[#names + 1] = n end
            end
            for _, legacy in ipairs((ctx.config and ctx.config.admin_unique_ids) or {}) do
                local s = Core.Trim(tostring(legacy or ""))
                if #s > 0 then names[#names + 1] = s .. "(cfg)" end
            end
            if #names == 0 then
                ctx.Notify("Whitelist is empty. Use !whitelist add <#id|name>.")
            else
                ctx.Notify(string.format("Whitelisted (%d): %s", #names, table.concat(names, ", ")))
            end
            return
        end

        if sub == "add" then
            if #args < 2 then
                ctx.Notify("Usage: !whitelist add <#id|playerName>")
                return
            end
            local query = Core.Trim(table.concat(args, " ", 2))
            local target = Moderation.ResolveTarget(ctx, query)
            local targetName = (target and not target.is_bot) and target.name or query
            if target and target.is_bot then
                ctx.Notify("Cannot whitelist a bot ('" .. target.name .. "').")
                return
            end
            if target and target.is_host then
                ctx.Notify("'" .. target.name .. "' is already the Host (full access).")
                return
            end
            if FindWhitelistEntry(ctx, targetName) then
                ctx.Notify("'" .. targetName .. "' is already whitelisted.")
                return
            end
            ctx.whitelist.players[#ctx.whitelist.players + 1] = {
                name = targetName,
                added_by = tostring(senderCtx and senderCtx.name or "Host"),
                timestamp = os.date("!%Y-%m-%dT%H:%M:%SZ"),
            }
            ctx.SaveWhitelist()
            ctx.Notify("Added '" .. targetName .. "' to command whitelist.")
            return
        end

        if sub == "remove" or sub == "rem" or sub == "del" then
            if #args < 2 then
                ctx.Notify("Usage: !whitelist remove <#id|playerName>")
                return
            end
            local query = Core.Trim(table.concat(args, " ", 2))
            local target = Moderation.ResolveTarget(ctx, query)
            local lookup = target and target.name or query
            local entry, idx = FindWhitelistEntry(ctx, lookup)
            if not idx then
                ctx.Notify("'" .. lookup .. "' is not on the whitelist.")
                return
            end
            local removedName = (type(entry) == "table") and tostring(entry.name) or tostring(entry)
            table.remove(ctx.whitelist.players, idx)
            ctx.SaveWhitelist()
            ctx.Notify("Removed '" .. removedName .. "' from command whitelist.")
            return
        end

        ctx.Notify("Usage: !whitelist <add|remove|list> [#id|name]")
    end

    ctx.RegisterCommand("whitelist", HandleWhitelist, { perm = "host_only", context = "both", desc = "Manage command whitelist (add/remove/list)" })
    ctx.RegisterCommand("wl", HandleWhitelist, { perm = "host_only", context = "both", alias_of = "whitelist" })

    ctx.RegisterCommand("kick", function(args)
        if #args < 1 then ctx.Notify("Usage: !kick <#id|name> [reason]"); return end
        local target, err = Moderation.ResolveTarget(ctx, args[1])
        if not target then ctx.Notify("Kick failed: " .. tostring(err)); return end
        if target.is_host then ctx.Notify("Refusing to kick the host."); return end
        local reason = (#args >= 2) and table.concat(args, " ", 2) or (ctx.config.messages or {}).default_kick_reason
        local ok, kerr = Moderation.KickController(ctx, target.pc, reason, target.name, target.lpvm)
        if ok then
            ctx.Notify(string.format("Kicked '%s' (%s).", target.name, tostring(reason)))
        else
            ctx.Notify("Kick failed: " .. tostring(kerr))
        end
    end, { perm = "whitelist", context = "both", desc = "Kick a player (Lobby & Match)" })

    ctx.RegisterCommand("ban", function(args)
        if #args < 1 then ctx.Notify("Usage: !ban <#id|name> [reason]"); return end
        local target, err = Moderation.ResolveTarget(ctx, args[1])
        local targetName = target and target.name or Core.Trim(args[1])
        if target and target.is_host then ctx.Notify("Refusing to ban the host."); return end
        if not target and targetName:match("^#?%d+$") then
            ctx.Notify("Ban failed: " .. tostring(err))
            return
        end
        local reason = (#args >= 2) and table.concat(args, " ", 2) or (ctx.config.messages or {}).default_ban_reason
        ctx.banlist.bans = ctx.banlist.bans or {}
        local stableId = "NAME_" .. targetName:lower()
        if not FindBan(ctx, stableId, targetName) then
            ctx.banlist.bans[#ctx.banlist.bans + 1] = {
                unique_id = stableId,
                name = targetName,
                reason = reason,
                timestamp = os.date("!%Y-%m-%dT%H:%M:%SZ"),
            }
            ctx.SaveBanlist()
        end
        if target then
            Moderation.KickController(ctx, target.pc, "Banned: " .. tostring(reason), target.name, target.lpvm)
            ctx.Notify(string.format("Banned '%s' (removed from match & lobby): %s", target.name, tostring(reason)))
        else
            ctx.Notify(string.format("Banned '%s' (offline ban saved): %s", targetName, tostring(reason)))
        end
    end, { perm = "host_only", context = "both", desc = "Ban a player (Lobby & Match)" })

    ctx.RegisterCommand("unban", function(args)
        if #args < 1 then ctx.Notify("Usage: !unban <name>"); return end
        local q = Core.Trim(table.concat(args, " "))
        local _, idx = FindBan(ctx, q, q)
        if not idx then
            ctx.Notify("No ban entry matching '" .. q .. "'.")
            return
        end
        local removed = table.remove(ctx.banlist.bans, idx)
        ctx.SaveBanlist()
        ctx.Notify(string.format("Unbanned '%s'.", tostring(removed.name)))
    end, { perm = "host_only", context = "both", desc = "Unban a player" })

    ctx.RegisterCommand("lock", function()
        ctx.state.lobby_locked = true
        ctx.Notify("Lobby LOCKED. Newly joining players will be automatically rejected.")
    end, { perm = "host_only", context = "both", desc = "Lock lobby" })

    ctx.RegisterCommand("unlock", function()
        ctx.state.lobby_locked = false
        ctx.Notify("Lobby UNLOCKED. Players may join freely.")
    end, { perm = "host_only", context = "both", desc = "Unlock lobby" })

    ctx.RegisterCommand("team", function(args)
        if #args < 2 then ctx.Notify("Usage: !team <#id|name> <1|2|spec>"); return end
        local target, err = Moderation.ResolveTarget(ctx, args[1])
        if not target then ctx.Notify("Team change failed: " .. tostring(err)); return end
        local dest = Core.Trim(args[2]):lower()
        if dest == "spec" or dest == "spectate" or dest == "spectator" then
            local okS, msgS = Moderation.SetPlayerSpectate(ctx, target, true, nil)
            ctx.Notify(msgS or (okS and "Moved to Spectators." or "Failed moving to Spectators."))
            return
        end

        local tNum = tonumber(dest)
        if not tNum or (tNum ~= 1 and tNum ~= 2) then
            ctx.Notify("Invalid team. Usage: !team <#id|name> <1|2|spec>")
            return
        end

        if not Core.IsValidObj(target.ps) then
            local lobbyVM = ctx.Engine:GetGameLobbyVM()
            local lpvm = target.lpvm
            if not Core.IsValidObj(lpvm) then _, lpvm = FindLobbyPlayerByName(ctx, target.name) end
            local playVM, label = Core.IsValidObj(lobbyVM) and PickLobbyPlayTeamVM(Core, lobbyVM, tNum) or nil, nil
            local okM, errM = Moderation.MoveLobbyPlayerToTeam(ctx, lobbyVM, lpvm, playVM)
            if okM then
                ctx.Notify(string.format("Moved '%s' to %s (Lobby).", target.name, tostring(label or ("Team " .. tNum))))
            else
                ctx.Notify("Team change failed: " .. tostring(errM))
            end
            return
        end

        local internalId = ((ctx.config or {}).team_id_zero_indexed == true) and (tNum - 1) or tNum
        local ok = SetMatchTeamId(Core, target.ps, internalId)
        if ok then
            Core.SafeCall(target.ps, "ForceNetUpdate")
            local lobbyVM, lpvm = FindLobbyPlayerByName(ctx, target.name)
            if Core.IsValidObj(lobbyVM) and Core.IsValidObj(lpvm) then
                local playVM = PickLobbyPlayTeamVM(Core, lobbyVM, tNum)
                if Core.IsValidObj(playVM) then Moderation.MoveLobbyPlayerToTeam(ctx, lobbyVM, lpvm, playVM) end
            end
            ctx.Notify(string.format("Moved '%s' to Team %d.", target.name, tNum))
        else
            ctx.Notify("Failed changing team for '" .. target.name .. "'.")
        end
    end, { perm = "whitelist", context = "both", desc = "Move player to team 1, 2, or spec" })

    ctx.RegisterCommand("spec", function(args, senderCtx)
        local target, err = ResolveSelfOrTarget(ctx, args, senderCtx, "!spec")
        if not target then ctx.Notify("Spectate failed: " .. tostring(err)); return end
        local ok, msg = Moderation.SetPlayerSpectate(ctx, target, true, nil)
        ctx.Notify(msg or (ok and ("'" .. target.name .. "' is now Spectating.") or "Failed to switch to Spectator."))
    end, { perm = "public", context = "both", desc = "Switch to Spectator (!spec [#id|name])" })

    ctx.RegisterCommand("play", function(args, senderCtx)
        local target, err = nil, nil
        local preferredTeam = nil
        if #args == 0 then
            target, err = ResolveSelfOrTarget(ctx, {}, senderCtx, "!play")
        elseif #args == 1 and (args[1] == "1" or args[1] == "2") then
            preferredTeam = tonumber(args[1])
            target, err = ResolveSelfOrTarget(ctx, {}, senderCtx, "!play")
        else
            target, err = ResolveSelfOrTarget(ctx, { args[1] }, senderCtx, "!play")
            if args[2] == "1" or args[2] == "2" then
                preferredTeam = tonumber(args[2])
            end
        end
        if not target then ctx.Notify("Play failed: " .. tostring(err)); return end
        local ok, msg = Moderation.SetPlayerSpectate(ctx, target, false, preferredTeam)
        ctx.Notify(msg or (ok and ("'" .. target.name .. "' returned to play.") or "Failed to return to play."))
    end, { perm = "public", context = "both", desc = "Return from Spectator to Play (!play [1|2] or !play <#id|name> [1|2])" })
end

return Moderation
