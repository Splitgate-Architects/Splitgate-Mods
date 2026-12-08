-- ============================================================================
-- LobbyHost Module 3: match_control.lua
-- Spectator Switching (/forcespec, Remote-/spec, /play + PawnData protection),
-- 2-Stage AFK System, Match Timer (/time set|add|remove mm:ss, /timeleft),
-- Match Pause (/pause [on|off], /unpause), Team Management (/balance, /shuffle,
-- /team, /swap), Live Bot Spawning (/bot set|add|remove|clear), and Stats (/kd).
-- ============================================================================

local MatchControl = {
    _v2 = true,
}

local TransientCache = {
    round_timer_class = nil,
    timer_base_class = nil,
    round_timer_comp = nil,
    gameplay_statics_cdo = nil,
    respawn_comp_class = nil,
    timed_respawn_class = nil,
    bot_spawner_cdo = nil,
    bot_spawner_comp = nil,
    bot_options_obj = nil,
    asc_lib = nil,
    saved_pawn_data = {},
    fallback_pawn_data = nil,
    saved_respawn_flags = {},
    forced_spectators = {},
    afk_track = {},
    stats_track = {},
    match_paused = false,
    pause_started_game_time = nil,
    saved_time_dilation = nil,
    saved_min_time_dilation = nil,
    auto_balance_imbalance_since = 0,
    last_afk_sweep_at = 0,
    last_auto_balance_at = 0,
    fallback_spec_team_id = nil,
}

local function ResetMatchTransientCaches(ctx)
    TransientCache.round_timer_class = nil
    TransientCache.timer_base_class = nil
    TransientCache.round_timer_comp = nil
    TransientCache.gameplay_statics_cdo = nil
    TransientCache.respawn_comp_class = nil
    TransientCache.timed_respawn_class = nil
    TransientCache.bot_spawner_cdo = nil
    TransientCache.bot_spawner_comp = nil
    TransientCache.bot_options_obj = nil
    TransientCache.asc_lib = nil
    TransientCache.saved_pawn_data = {}
    TransientCache.fallback_pawn_data = nil
    TransientCache.saved_respawn_flags = {}
    TransientCache.forced_spectators = {}
    TransientCache.afk_track = {}
    TransientCache.stats_track = {}
    TransientCache.match_paused = false
    TransientCache.pause_started_game_time = nil
    TransientCache.saved_time_dilation = nil
    TransientCache.saved_min_time_dilation = nil
    TransientCache.auto_balance_imbalance_since = 0
    TransientCache.last_afk_sweep_at = 0
    TransientCache.last_auto_balance_at = 0
    TransientCache.fallback_spec_team_id = nil
    if ctx and ctx.state then
        ctx.state.saved_teams = {}
    end
end

--------------------------------------------------------------------------------
-- 1. Core Helpers & Moderation Bridge
--------------------------------------------------------------------------------

local function IsTruthy(v)
    return v == true or (type(v) == "number" and v ~= 0)
end

local function SafeSetUint8OrBool(Core, obj, propName, boolVal)
    if not Core.IsValidObj(obj) then return false end
    local cur = Core.SafeGet(obj, propName)
    if type(cur) == "number" then
        return Core.SafeSet(obj, propName, boolVal and 1 or 0)
    end
    if Core.SafeSet(obj, propName, boolVal == true) then
        return true
    end
    return Core.SafeSet(obj, propName, boolVal and 1 or 0)
end

local function GetConnectedPlayers(ctx, humansOnly, tickCount)
    local modRec = ctx.modules and ctx.modules.moderation
    if modRec and modRec.status == "active" and type(modRec.mod) == "table"
        and type(modRec.mod.GetConnectedPlayers) == "function"
    then
        local ok, res = pcall(modRec.mod.GetConnectedPlayers, ctx, humansOnly, tickCount)
        if ok and type(res) == "table" then return res end
    end
    return ctx.GetConnectedPlayers(humansOnly, tickCount)
end

local function ResolveTarget(ctx, query)
    local Core = ctx.Core
    local modRec = ctx.modules and ctx.modules.moderation
    if modRec and modRec.status == "active" and type(modRec.mod) == "table"
        and type(modRec.mod.ResolveTarget) == "function"
    then
        local ok, t, err = pcall(modRec.mod.ResolveTarget, ctx, query)
        if ok then return t, err end
    end

    local q = Core.Trim(tostring(query or ""))
    if #q == 0 then return nil, "Missing target (<#id|name>)." end
    local players = GetConnectedPlayers(ctx)
    if #players == 0 then return nil, "No connected players found." end

    local hashNum = q:match("^#(%d+)$") or q:match("^(%d+)$")
    if hashNum then
        local idx = tonumber(hashNum)
        if idx and players[idx] then return players[idx], nil end
        return nil, "No player at index #" .. tostring(hashNum) .. "."
    end

    local qLow = q:lower()
    for _, p in ipairs(players) do
        if (type(p.eos_id) == "string" and #p.eos_id > 0 and p.eos_id:lower() == qLow)
            or (type(p.unique_id) == "string" and p.unique_id:lower() == qLow)
            or (type(p.name) == "string" and p.name:lower() == qLow)
        then
            return p, nil
        end
    end
    for _, p in ipairs(players) do
        if type(p.name) == "string" and p.name:lower():find(qLow, 1, true) then
            return p, nil
        end
    end
    return nil, "Player '" .. q .. "' not found."
end

local function ReadTeamIdField(t)
    return t.TeamID
end

local function ReadPlayerTeamId(Core, psOrVm)
    if not Core.IsValidObj(psOrVm) then return -1 end
    local t = Core.SafeGet(psOrVm, "TeamID")
    if type(t) == "number" then return t end
    if t ~= nil then
        local ok, inner = pcall(ReadTeamIdField, t)
        if ok and type(inner) == "number" then return inner end
    end
    return -1
end

local function WritePlayerTeamId(Core, ps, teamId)
    if not Core.IsValidObj(ps) then return false end
    local num = math.floor(tonumber(teamId) or 0)
    local oldTeam = ReadPlayerTeamId(Core, ps)

    local function Applied()
        return ReadPlayerTeamId(Core, ps) == num
    end

    local calls = {
        { "SetTeam", { TeamID = num } },
        { "SetTeamId", { TeamID = num } },
        { "ChangeTeam", { TeamID = num } },
        { "SetTeam", num },
        { "SetTeamId", num },
    }
    for _, c in ipairs(calls) do
        Core.SafeCall(ps, c[1], c[2])
        if Applied() then break end
    end

    if not Applied() then
        local cur = Core.SafeGet(ps, "TeamID")
        if cur ~= nil then
            local okMut = pcall(function() cur.TeamID = num end)
            if okMut then
                Core.SafeSet(ps, "TeamID", cur)
            end
        end
        if not Applied() then
            Core.SafeSet(ps, "TeamID", { TeamID = num })
        end
    end

    if oldTeam ~= num then
        if not Core.SafeCall(ps, "OnRep_TeamID", { TeamID = oldTeam }) then
            Core.SafeCall(ps, "OnRep_TeamID")
        end
    end
    Core.SafeCall(ps, "ForceNetUpdate")
    return Applied()
end

local function GetSpectatorTeamId(ctx)
    local Core = ctx.Core
    local modRec = ctx.modules and ctx.modules.moderation
    if modRec and modRec.status == "active" and type(modRec.mod) == "table"
        and type(modRec.mod.GetSpectatorTeamId) == "function"
    then
        local ok, tid = pcall(modRec.mod.GetSpectatorTeamId, ctx)
        if ok and type(tid) == "number" then return tid end
    end

    if TransientCache.fallback_spec_team_id ~= nil then
        return TransientCache.fallback_spec_team_id
    end

    local lvm = ctx.Engine:GetGameLobbyVM(false)
    if Core.IsValidObj(lvm) then
        local specVM = Core.SafeGet(lvm, "Spectators")
        if Core.IsValidObj(specVM) then
            local tid = ReadPlayerTeamId(Core, specVM)
            if tid >= 0 then
                TransientCache.fallback_spec_team_id = tid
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
                    TransientCache.fallback_spec_team_id = res
                    return res
                end
                local okI, inner = pcall(ReadTeamIdField, res)
                if okI and type(inner) == "number" then
                    TransientCache.fallback_spec_team_id = inner
                    return inner
                end
            end
        end
    end
    TransientCache.fallback_spec_team_id = 255
    return 255
end

local function PlayerKey(Core, p)
    if type(p) ~= "table" then return "" end
    if type(p.eos_id) == "string" and #p.eos_id > 0 then return p.eos_id:lower() end
    if type(p.unique_id) == "string" and #p.unique_id > 0 and p.unique_id ~= "Unknown" then
        return p.unique_id:lower()
    end
    if Core.IsValidObj(p.ps) then return Core.GetAddressKey(p.ps) end
    if Core.IsValidObj(p.lpvm) then return Core.GetAddressKey(p.lpvm) end
    return "name:" .. tostring(p.name or ""):lower()
end

local function ResolveSenderAsPlayer(ctx, senderCtx)
    if type(senderCtx) ~= "table" then return nil end
    local sName = ctx.Core.Trim(tostring(senderCtx.name or "")):lower()
    local sEos = ctx.Core.Trim(tostring(senderCtx.eos_id or "")):lower()
    local players = GetConnectedPlayers(ctx)
    for _, p in ipairs(players) do
        if senderCtx.is_local == true and p.is_host then
            return p
        end
        if #sEos > 0 and type(p.eos_id) == "string" and p.eos_id:lower() == sEos then
            return p
        end
        if #sName > 0 and type(p.name) == "string" and p.name:lower() == sName then
            return p
        end
    end
    return nil
end

local function ReadExperienceBlockTag(ctx)
    local Core = ctx.Core
    local gs = ctx.Engine:GetGameState(false)
    if Core.IsValidObj(gs) then
        local expTag = Core.SafeGet(gs, "CurrentExperienceBlock")
        if expTag ~= nil then
            local tn = Core.SafeGet(expTag, "TagName")
            local s = Core.Trim(Core.ToLuaString(tn or expTag))
            if #s > 0 and s ~= "None" then return s end
        end
    end
    local gm = ctx.Engine:GetGameMode(false)
    local esm = Core.IsValidObj(gm) and Core.SafeGet(gm, "ExperienceStateMachine") or nil
    if Core.IsValidObj(esm) then
        local okT, curTag = Core.SafeCall(esm, "GetCurrentExperienceBlockTag")
        if okT and curTag ~= nil then
            local tn = Core.SafeGet(curTag, "TagName")
            local s = Core.Trim(Core.ToLuaString(tn or curTag))
            if #s > 0 and s ~= "None" then return s end
        end
    end
    return ""
end

local NON_PLAY_BLOCKS = {
    "pregame", "pre_game", "prematch", "pre_match",
    "preround", "pre_round", "warmup", "countdown", "waitingto",
    "postgame", "post_game", "postmatch", "post_match",
    "postround", "intermission", "outro", "endofmatch",
}

local function IsActiveGameplayPhase(ctx)
    local Core = ctx.Core
    local gm = ctx.Engine:GetGameMode(false)
    if not Core.IsValidObj(gm) then return false end
    local esm = Core.SafeGet(gm, "ExperienceStateMachine")
    if Core.IsValidObj(esm) then
        local okEnd, hasEnded = Core.SafeCall(esm, "HasMatchEnded")
        if okEnd and hasEnded == true then return false end
    end
    local tagLow = ReadExperienceBlockTag(ctx):lower()
    if #tagLow > 0 then
        for i = 1, #NON_PLAY_BLOCKS do
            if tagLow:find(NON_PLAY_BLOCKS[i], 1, true) then
                return false
            end
        end
    end
    return true
end

--------------------------------------------------------------------------------
-- 2. Lobby & Team Slot Resolution + Lobby Mirror
--------------------------------------------------------------------------------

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

local function FindLobbyPlayerInTeam(Core, teamVM, nameLow)
    if not Core.IsValidObj(teamVM) then return nil end
    local arr = Core.SafeGet(teamVM, "Players")
    if not arr then return nil end
    for _, lpvm in ipairs(Core.SnapshotTArray(arr)) do
        if Core.IsValidObj(lpvm) and GetLobbyPlayerName(Core, lpvm):lower() == nameLow then
            return lpvm
        end
    end
    return nil
end

local function MirrorLobbyTeam(ctx, playerName, targetSpecOrSlotOrTeamId)
    local Core = ctx.Core
    local lvm = ctx.Engine:GetGameLobbyVM(false)
    if not Core.IsValidObj(lvm) then return false end

    local nameLow = Core.Trim(tostring(playerName or "")):lower()
    if #nameLow == 0 then return false end

    local teamsArr = Core.SafeGet(lvm, "Teams")
    local teamVMs = teamsArr and Core.SnapshotTArray(teamsArr) or {}
    local specVM = Core.SafeGet(lvm, "Spectators")
    local ffaVM = Core.SafeGet(lvm, "FFATeam")

    local foundLPVM = nil
    for _, tvm in ipairs(teamVMs) do
        foundLPVM = FindLobbyPlayerInTeam(Core, tvm, nameLow)
        if foundLPVM then break end
    end
    if not foundLPVM then foundLPVM = FindLobbyPlayerInTeam(Core, ffaVM, nameLow) end
    if not foundLPVM then foundLPVM = FindLobbyPlayerInTeam(Core, specVM, nameLow) end
    if not Core.IsValidObj(foundLPVM) then return false end

    local destVM = nil
    if targetSpecOrSlotOrTeamId == "spec" then
        destVM = specVM
    elseif targetSpecOrSlotOrTeamId == "ffa" then
        destVM = Core.IsValidObj(ffaVM) and ffaVM or teamVMs[1]
    elseif type(targetSpecOrSlotOrTeamId) == "number" then
        local tid = math.floor(targetSpecOrSlotOrTeamId)
        for _, tvm in ipairs(teamVMs) do
            if Core.IsValidObj(tvm) and ReadPlayerTeamId(Core, tvm) == tid then
                destVM = tvm
                break
            end
        end
        if not destVM then
            if tid == 1 or tid == 2 then
                destVM = teamVMs[tid]
            end
        end
        if not destVM and Core.IsValidObj(specVM) and ReadPlayerTeamId(Core, specVM) == tid then
            destVM = specVM
        end
    end

    if not Core.IsValidObj(destVM) then return false end
    local okMove = Core.SafeCall(lvm, "AddOrMovePlayerToTeamAsync", foundLPVM, destVM)
    if not okMove then
        okMove = Core.SafeCall(lvm, "AddOrMovePlayerToTeamAsync", destVM, foundLPVM)
    end
    return okMove == true
end

local function ResolveTeamSlots(ctx)
    local Core = ctx.Core
    local specTeamId = GetSpectatorTeamId(ctx)
    local zeroIdx = (ctx.config or {}).team_id_zero_indexed == true

    local lvm = ctx.Engine:GetGameLobbyVM(false)
    local teamsArr = Core.IsValidObj(lvm) and Core.SafeGet(lvm, "Teams") or nil
    local teamVMs = teamsArr and Core.SnapshotTArray(teamsArr) or {}

    local lobbyIds = {}
    for _, tvm in ipairs(teamVMs) do
        if Core.IsValidObj(tvm) then
            local tid = ReadPlayerTeamId(Core, tvm)
            if tid >= 0 and tid ~= specTeamId then
                lobbyIds[#lobbyIds + 1] = tid
            end
        end
    end

    local players = GetConnectedPlayers(ctx)
    local seenMap = {}
    local seenList = {}
    for _, p in ipairs(players) do
        local tr = p.team_raw
        if type(tr) == "number" and tr >= 0 and tr ~= specTeamId and not seenMap[tr] then
            seenMap[tr] = true
            seenList[#seenList + 1] = tr
        end
    end
    table.sort(seenList)

    local isFFA = false
    if #seenList > 2 then
        isFFA = true
    elseif #lobbyIds == 0 and Core.IsValidObj(lvm) and Core.IsValidObj(Core.SafeGet(lvm, "FFATeam")) then
        isFFA = true
    end

    local t1, t2
    if #lobbyIds >= 2 then
        t1, t2 = lobbyIds[1], lobbyIds[2]
    elseif #seenList >= 2 then
        t1, t2 = seenList[1], seenList[2]
    elseif #lobbyIds == 1 then
        t1 = lobbyIds[1]
        t2 = (t1 == 0) and 1 or (t1 + 1)
    elseif #seenList == 1 then
        if seenList[1] == 0 then
            t1, t2 = 0, 1
        elseif seenList[1] == 1 then
            if zeroIdx then t1, t2 = 0, 1 else t1, t2 = 1, 2 end
        else
            t1, t2 = seenList[1], seenList[1] + 1
        end
    else
        if zeroIdx then t1, t2 = 0, 1 else t1, t2 = 1, 2 end
    end

    return {
        t1 = t1,
        t2 = t2,
        spec = specTeamId,
        is_ffa = isFFA,
        lobby_ids = lobbyIds,
        players = players,
    }
end

local function FormatTeamLabel(ctx, teamRaw, slots)
    if teamRaw == slots.spec then return "Spectator" end
    if teamRaw == slots.t1 then return "Team 1" end
    if teamRaw == slots.t2 then return "Team 2" end
    local zeroIdx = (ctx.config or {}).team_id_zero_indexed == true
    local disp = (zeroIdx and teamRaw >= 0) and (teamRaw + 1) or teamRaw
    return "Team " .. tostring(disp)
end

local function CountTeamMembers(players, slots)
    local c1, c2 = 0, 0
    for _, p in ipairs(players) do
        if p.team_raw == slots.t1 then
            c1 = c1 + 1
        elseif p.team_raw == slots.t2 then
            c2 = c2 + 1
        end
    end
    return c1, c2
end

--------------------------------------------------------------------------------
-- 3. Spectator Switching (/forcespec, Remote-/spec, /play + PawnData Guard)
--------------------------------------------------------------------------------

local function FindControllerForPS(Core, ps, isBot)
    if not Core.IsValidObj(ps) then return nil end
    local okO, owner = Core.SafeCall(ps, "GetOwner")
    if okO and Core.IsValidObj(owner) then return owner end
    if not isBot then
        local pawn = Core.SafeGet(ps, "PawnPrivate")
        if Core.IsValidObj(pawn) then
            local ctrl = Core.SafeGet(pawn, "Controller")
            if Core.IsValidObj(ctrl) then return ctrl end
        end
    end
    return nil
end

local function EnsurePawnDataForPS(Core, gs, ps, pKey)
    if not Core.IsValidObj(ps) then return false end
    local curPD = Core.SafeGet(ps, "CurrentPawnData")
    local nextPD = Core.SafeGet(ps, "NextPawnData")
    if Core.IsValidObj(curPD) and not Core.IsCDO(curPD) then
        TransientCache.saved_pawn_data[pKey] = curPD
        TransientCache.fallback_pawn_data = curPD
        return true
    end
    if Core.IsValidObj(nextPD) and not Core.IsCDO(nextPD) then
        TransientCache.saved_pawn_data[pKey] = nextPD
        TransientCache.fallback_pawn_data = nextPD
        return true
    end

    local pd = TransientCache.saved_pawn_data[pKey]
    if not Core.IsValidObj(pd) then pd = TransientCache.fallback_pawn_data end
    if not Core.IsValidObj(pd) and Core.IsValidObj(gs) then
        local arr = Core.SafeGet(gs, "PlayerArray")
        if arr then
            for _, other in ipairs(Core.SnapshotTArray(arr)) do
                if Core.IsValidObj(other) and not Core.IsCDO(other) then
                    local opd = Core.SafeGet(other, "CurrentPawnData")
                    if not Core.IsValidObj(opd) then opd = Core.SafeGet(other, "NextPawnData") end
                    if Core.IsValidObj(opd) and not Core.IsCDO(opd) then
                        pd = opd
                        TransientCache.fallback_pawn_data = opd
                        break
                    end
                end
            end
        end
    end

    if Core.IsValidObj(pd) then
        Core.SafeSet(ps, "NextPawnData", pd)
        Core.SafeSet(ps, "CurrentPawnData", pd)
        Core.SafeCall(ps, "SetPawnData", pd)
        return true
    end
    return false
end

local function GetRespawnComponent(Core, ps)
    if not Core.IsValidObj(ps) then return nil end
    for _, pair in ipairs({
        { "respawn_comp_class", "/Script/GameFramework1047.GF1047RespawnComponent" },
        { "timed_respawn_class", "/Script/GameFramework1047.GF1047TimedRespawnComponent" },
    }) do
        local cacheKey, clsPath = pair[1], pair[2]
        if not Core.IsValidObj(TransientCache[cacheKey]) then
            local ok, cls = pcall(StaticFindObject, clsPath)
            if ok and Core.IsValidObj(cls) then
                TransientCache[cacheKey] = cls
            end
        end
        if Core.IsValidObj(TransientCache[cacheKey]) then
            local okC, comp = Core.SafeCall(ps, "GetComponentByClass", TransientCache[cacheKey])
            if okC and Core.IsValidObj(comp) then
                return comp
            end
        end
    end
    return nil
end

local function SetRespawnBlocked(Core, ps, blocked)
    local rc = GetRespawnComponent(Core, ps)
    if not Core.IsValidObj(rc) then return false end
    local psAddr = Core.GetAddressKey(ps)

    if blocked then
        if not TransientCache.saved_respawn_flags[psAddr] then
            TransientCache.saved_respawn_flags[psAddr] = {
                auto = Core.SafeGet(rc, "bAutoRespawn"),
                bots = Core.SafeGet(rc, "bAutoRespawnBots"),
            }
        end
        SafeSetUint8OrBool(Core, rc, "bAutoRespawn", false)
        SafeSetUint8OrBool(Core, rc, "bAutoRespawnBots", false)
        SafeSetUint8OrBool(Core, rc, "bReadyToRespawn", false)
        SafeSetUint8OrBool(Core, rc, "bIsForceRespawning", false)
        SafeSetUint8OrBool(Core, rc, "bInjunctionsBlockRespawn", true)
        SafeSetUint8OrBool(Core, rc, "bInjunctionsHideRespawnInformation", true)
        Core.SafeCall(rc, "SetComponentTickEnabled", false)
        Core.SafeCall(rc, "Deactivate")
    else
        local saved = TransientCache.saved_respawn_flags[psAddr]
        TransientCache.saved_respawn_flags[psAddr] = nil
        local restoreAuto = (saved and saved.auto ~= nil) and IsTruthy(saved.auto) or true
        local restoreBots = (saved and saved.bots ~= nil) and IsTruthy(saved.bots) or true
        SafeSetUint8OrBool(Core, rc, "bInjunctionsBlockRespawn", false)
        SafeSetUint8OrBool(Core, rc, "bInjunctionsHideRespawnInformation", false)
        SafeSetUint8OrBool(Core, rc, "bAutoRespawn", restoreAuto)
        SafeSetUint8OrBool(Core, rc, "bAutoRespawnBots", restoreBots)
        Core.SafeCall(rc, "SetComponentTickEnabled", true)
        Core.SafeCall(rc, "Activate", true)
    end
    return true
end

local function DestroyLivePawnWithoutKill(Core, ps, pc)
    local pawn = Core.IsValidObj(pc) and Core.SafeGet(pc, "Pawn") or nil
    if not Core.IsValidObj(pawn) and Core.IsValidObj(ps) then
        pawn = Core.SafeGet(ps, "PawnPrivate")
    end
    if Core.IsValidObj(pc) then
        Core.SafeCall(pc, "UnPossess")
    end
    if Core.IsValidObj(pawn) and not Core.IsCDO(pawn) then
        local fullLow = Core.GetObjFullName(pawn):lower()
        if not fullLow:find("spectator", 1, true) then
            Core.SafeCall(pawn, "K2_DestroyActor")
            return true
        end
    end
    return false
end

local function RespawnForTeamChange(ctx, p)
    local Core = ctx.Core
    if not p or not Core.IsValidObj(p.ps) then return end
    local gs = ctx.Engine:GetGameState(false)
    local gm = ctx.Engine:GetGameMode(false)
    local key = PlayerKey(Core, p)
    EnsurePawnDataForPS(Core, gs, p.ps, key)

    local pc = p.pc
    local pawn = Core.IsValidObj(pc) and Core.SafeGet(pc, "Pawn") or Core.SafeGet(p.ps, "PawnPrivate")
    if not Core.IsValidObj(pc) then
        pc = FindControllerForPS(Core, p.ps, p.is_bot == true)
        if not Core.IsValidObj(pc) and Core.IsValidObj(pawn) then
            local ctrl = Core.SafeGet(pawn, "Controller")
            if Core.IsValidObj(ctrl) then pc = ctrl end
        end
    end

    if Core.IsValidObj(pc) and Core.IsValidObj(pawn) and not Core.IsCDO(pawn) then
        local fullLow = Core.GetObjFullName(pawn):lower()
        if not fullLow:find("spectator", 1, true) then
            Core.SafeCall(pc, "UnPossess")
            Core.SafeCall(pawn, "K2_DestroyActor")
            if Core.IsValidObj(gm) then
                Core.SafeCall(gm, "RestartPlayer", pc)
            end
        end
    end
end

local function MoveToSpectator(ctx, target, reasonTag)
    local Core = ctx.Core
    local hostCtx = ctx.Engine:GetHostContext(true)

    if hostCtx == "lobby" then
        if MirrorLobbyTeam(ctx, target.name, "spec") then
            return true, string.format("Moved '%s' to Spectators%s.",
                tostring(target.name), reasonTag and (" (" .. reasonTag .. ")") or "")
        end
        return false, "Could not move player to Spectators in Lobby."
    end

    if hostCtx ~= "match" then
        return false, "Must be in a match or Custom Lobby."
    end

    local ps = target.ps
    if not Core.IsValidObj(ps) then
        return false, "Target PlayerState invalid."
    end

    local pc = target.pc
    if not Core.IsValidObj(pc) then
        pc = FindControllerForPS(Core, ps, target.is_bot == true)
    end

    local slots = ResolveTeamSlots(ctx)
    local specTeamId = slots.spec
    local key = PlayerKey(Core, target)
    local psAddr = Core.GetAddressKey(ps)
    local curTeam = ReadPlayerTeamId(Core, ps)
    local alreadySpec = (TransientCache.forced_spectators[psAddr] == true)
        or IsTruthy(Core.SafeGet(ps, "bIsSpectator"))
        or (curTeam == specTeamId)
    if alreadySpec then
        return false, "'" .. tostring(target.name) .. "' is already spectating."
    end

    ctx.state.saved_teams = ctx.state.saved_teams or {}
    if curTeam >= 0 and curTeam ~= specTeamId then
        ctx.state.saved_teams[key] = curTeam
    end

    local gs = ctx.Engine:GetGameState(false)
    EnsurePawnDataForPS(Core, gs, ps, key)

    -- Block auto-respawn + mark forced spectator BEFORE removing the pawn (NEVER call StartSpectatingOnly or Kill!)
    SetRespawnBlocked(Core, ps, true)
    TransientCache.forced_spectators[psAddr] = true

    WritePlayerTeamId(Core, ps, specTeamId)
    Core.SafeCall(ps, "SetIsSpectator", true)
    SafeSetUint8OrBool(Core, ps, "bIsSpectator", true)
    Core.SafeCall(ps, "SetIsOnlyASpectator", true)
    SafeSetUint8OrBool(Core, ps, "bOnlySpectator", true)

    DestroyLivePawnWithoutKill(Core, ps, pc)

    if Core.IsValidObj(pc) then
        Core.SafeCall(pc, "ChangeState", FName("Spectating"))
        Core.SafeCall(pc, "ClientGotoState", FName("Spectating"))
        Core.SafeCall(pc, "ForceNetUpdate")
    end
    Core.SafeCall(ps, "ForceNetUpdate")

    MirrorLobbyTeam(ctx, target.name, "spec")

    local afkRec = TransientCache.afk_track[key]
    if afkRec then
        afkRec.spec_since = os.clock()
        afkRec.warned = false
    end

    return true, string.format("Moved '%s' to Spectator%s.",
        tostring(target.name), reasonTag and (" (" .. reasonTag .. ")") or "")
end

local function MoveToPlay(ctx, target, explicitTeamArg)
    local Core = ctx.Core
    local hostCtx = ctx.Engine:GetHostContext(true)
    local slots = ResolveTeamSlots(ctx)

    local requestedSlot = nil
    if type(explicitTeamArg) == "string" and #Core.Trim(explicitTeamArg) > 0 then
        local t = Core.Trim(explicitTeamArg):lower()
        if t == "1" or t == "t1" or t == "team1" then
            requestedSlot = 1
        elseif t == "2" or t == "t2" or t == "team2" then
            requestedSlot = 2
        else
            return false, "Invalid team '" .. tostring(explicitTeamArg) .. "'. Use 1 or 2."
        end
    end

    if hostCtx == "lobby" then
        local dest = nil
        if slots.is_ffa then
            dest = "ffa"
        elseif requestedSlot == 1 then
            dest = slots.t1
        elseif requestedSlot == 2 then
            dest = slots.t2
        else
            local c1, c2 = CountTeamMembers(slots.players, slots)
            dest = (c1 <= c2) and slots.t1 or slots.t2
        end
        if MirrorLobbyTeam(ctx, target.name, dest) then
            return true, string.format("Moved '%s' to %s.",
                tostring(target.name),
                dest == "ffa" and "FFA" or FormatTeamLabel(ctx, dest, slots))
        end
        return false, "Could not move player back to play in Lobby."
    end

    if hostCtx ~= "match" then
        return false, "Must be in a match or Custom Lobby."
    end

    local ps = target.ps
    if not Core.IsValidObj(ps) then
        return false, "Target PlayerState invalid."
    end

    local pc = target.pc
    if not Core.IsValidObj(pc) then
        pc = FindControllerForPS(Core, ps, target.is_bot == true)
    end
    if not Core.IsValidObj(pc) then
        return false, "Target PlayerController not found."
    end

    local psAddr = Core.GetAddressKey(ps)
    local curTeam = ReadPlayerTeamId(Core, ps)
    local isSpec = (TransientCache.forced_spectators[psAddr] == true)
        or IsTruthy(Core.SafeGet(ps, "bIsSpectator"))
        or IsTruthy(Core.SafeGet(ps, "bOnlySpectator"))
        or (curTeam == slots.spec)
    if not isSpec then
        return false, "'" .. tostring(target.name) .. "' is already playing."
    end

    local key = PlayerKey(Core, target)
    local saved = ctx.state.saved_teams and ctx.state.saved_teams[key] or nil
    local targetTeamId = nil
    if requestedSlot == 1 then
        targetTeamId = slots.t1
    elseif requestedSlot == 2 then
        targetTeamId = slots.t2
    elseif type(saved) == "number" and saved >= 0 and saved ~= slots.spec then
        targetTeamId = saved
    elseif slots.is_ffa then
        targetTeamId = slots.t1
    else
        local c1, c2 = CountTeamMembers(slots.players, slots)
        targetTeamId = (c1 <= c2) and slots.t1 or slots.t2
    end

    TransientCache.forced_spectators[psAddr] = nil
    SetRespawnBlocked(Core, ps, false)

    Core.SafeCall(ps, "SetIsSpectator", false)
    Core.SafeCall(ps, "SetIsOnlyASpectator", false)
    SafeSetUint8OrBool(Core, ps, "bIsSpectator", false)
    SafeSetUint8OrBool(Core, ps, "bOnlySpectator", false)

    WritePlayerTeamId(Core, ps, targetTeamId)

    local gs = ctx.Engine:GetGameState(false)
    EnsurePawnDataForPS(Core, gs, ps, key)

    Core.SafeCall(pc, "ChangeState", FName("Playing"))
    Core.SafeCall(pc, "ClientGotoState", FName("Playing"))
    Core.SafeCall(ps, "ForceNetUpdate")
    Core.SafeCall(pc, "ForceNetUpdate")

    local gm = ctx.Engine:GetGameMode(true)
    if Core.IsValidObj(gm) then
        Core.SafeCall(gm, "RestartPlayer", pc)
        Core.DelayGameThread(300, function()
            if ctx.Engine:GetHostContext(false) ~= "match" then return end
            if not Core.IsValidObj(ps) or not Core.IsValidObj(pc) then return end
            if TransientCache.forced_spectators[psAddr] == true then return end
            if IsTruthy(Core.SafeGet(ps, "bIsSpectator")) then return end
            local pawn = Core.SafeGet(ps, "PawnPrivate")
            if not Core.IsValidObj(pawn) then
                local liveGM = ctx.Engine:GetGameMode(false)
                if Core.IsValidObj(liveGM) then
                    EnsurePawnDataForPS(Core, ctx.Engine:GetGameState(false), ps, key)
                    Core.SafeCall(liveGM, "RestartPlayer", pc)
                end
            end
        end)
    end

    MirrorLobbyTeam(ctx, target.name, slots.is_ffa and "ffa" or targetTeamId)

    local afkRec = TransientCache.afk_track[key]
    if afkRec then
        afkRec.spec_since = nil
        afkRec.last_active_at = os.clock()
        afkRec.warned = false
    end

    return true, string.format("Moved '%s' into play (%s).",
        tostring(target.name), slots.is_ffa and "FFA" or FormatTeamLabel(ctx, targetTeamId, slots))
end

--------------------------------------------------------------------------------
-- 4. Match Timer (/time set|add & /timeleft) — Strictly O(1)
--------------------------------------------------------------------------------

local function GetRoundTimerClass(Core)
    if Core.IsValidObj(TransientCache.round_timer_class) then return TransientCache.round_timer_class end
    local ok, cls = pcall(StaticFindObject, "/Script/GameFramework1047.GF1047RoundTimerComponent")
    if ok and Core.IsValidObj(cls) then TransientCache.round_timer_class = cls; return cls end
    return nil
end

local function GetTimerBaseClass(Core)
    if Core.IsValidObj(TransientCache.timer_base_class) then return TransientCache.timer_base_class end
    local ok, cls = pcall(StaticFindObject, "/Script/GameFramework1047.GF1047TimerComponentBase")
    if ok and Core.IsValidObj(cls) then TransientCache.timer_base_class = cls; return cls end
    return nil
end

local function ResolveWorldTimeSeconds(ctx, gs)
    local Core = ctx.Core
    if Core.IsValidObj(gs) then
        local okSrv, srvT = Core.SafeCall(gs, "GetServerWorldTimeSeconds")
        if okSrv and type(srvT) == "number" then return srvT end
    end
    local world = ctx.Engine:GetWorld(false)
    if Core.IsValidObj(world) then
        local okWT, wt = Core.SafeCall(world, "GetTimeSeconds")
        if okWT and type(wt) == "number" then return wt end
        local ts = Core.SafeGet(world, "TimeSeconds")
        if type(ts) == "number" then return ts end
    end
    return nil
end

local function SetStructBoolField(td, fieldName, boolVal)
    local bv = (boolVal == true)
    -- IMPORTANT: Always pass Lua boolean FIRST! In UE4SS, Lua number `0` is truthy
    -- under lua_toboolean() and would silently set a UE5 FBoolProperty bitfield to TRUE!
    local ok = pcall(function() td[fieldName] = bv end)
    if ok then return true end
    return pcall(function() td[fieldName] = bv and 1 or 0 end)
end

local function GetGameplayStaticsCDO(Core)
    if Core.IsValidObj(TransientCache.gameplay_statics_cdo) then
        return TransientCache.gameplay_statics_cdo
    end
    local ok, cdo = pcall(StaticFindObject, "/Script/Engine.Default__GameplayStatics")
    if ok and Core.IsValidObj(cdo) then
        TransientCache.gameplay_statics_cdo = cdo
        return cdo
    end
    return nil
end

local function ScoreTimerCandidate(Core, gsAddr, comp, td, curTime, isRound)
    local endTime = tonumber(Core.SafeGet(td, "EndTime")) or 0
    local isEnded = IsTruthy(Core.SafeGet(td, "bHasEnded"))
    local isPaused = IsTruthy(Core.SafeGet(td, "bIsPaused"))
    local rem = (type(curTime) == "number") and (endTime - curTime) or 0
    local score = 0
    if isRound then score = score + 100 end
    if not isEnded then score = score + 50 end
    if endTime > 0 and rem > 0 then score = score + 30 end
    if not isPaused then score = score + 20 end
    local okO, owner = Core.SafeCall(comp, "GetOwner")
    if okO and Core.IsValidObj(owner) and gsAddr ~= "" and Core.GetAddressKey(owner) == gsAddr then
        score = score + 10
    end
    return score, endTime, isEnded, isPaused
end

local function GetActiveTimerComponents(ctx, allowFallbackScan)
    local Core = ctx.Core
    local gs = ctx.Engine:GetGameState(allowFallbackScan == true)
    if not Core.IsValidObj(gs) then return nil, {}, "No active match GameState." end

    local gsAddr = Core.GetAddressKey(gs)
    local gm = ctx.Engine:GetGameMode(false)
    local fallbackTime = ResolveWorldTimeSeconds(ctx, gs)
    local list = {}
    local seen = {}

    local function TryAddComp(comp, clsObj)
        if not Core.IsValidObj(comp) or Core.IsCDO(comp) then return end
        local addr = Core.GetAddressKey(comp)
        if seen[addr] then return end
        local okT, tVal = Core.SafeCall(comp, "GetCurrentTime")
        local curTime = (okT and type(tVal) == "number") and tVal or fallbackTime
        local td = Core.SafeGet(comp, "TimerData")
        if td ~= nil then
            seen[addr] = true
            local isRound = (clsObj ~= nil and clsObj == TransientCache.round_timer_class)
                or Core.IsA(comp, "/Script/GameFramework1047.GF1047RoundTimerComponent")
            local score, endTime, isEnded, isPaused = ScoreTimerCandidate(Core, gsAddr, comp, td, curTime, isRound)
            list[#list + 1] = {
                comp = comp,
                td = td,
                cur_time = curTime,
                is_round = isRound,
                score = score,
                end_time = endTime,
                is_ended = isEnded,
                is_paused = isPaused,
            }
        end
    end

    -- Reuse cached component ONLY if it is still valid AND actively running (or if fallback scans are disallowed)
    if Core.IsValidObj(TransientCache.round_timer_comp) then
        TryAddComp(TransientCache.round_timer_comp, nil)
        if #list == 1 and allowFallbackScan == true then
            local c = list[1]
            if c.is_ended or c.end_time <= 0 then
                -- Cached timer is finished/dead (e.g. PreGame phase timer) -> rescan for active match timer
                TransientCache.round_timer_comp = nil
            end
        end
    end

    local needScan = (#list == 0) or (allowFallbackScan == true and not Core.IsValidObj(TransientCache.round_timer_comp))
    if needScan then
        for _, clsFn in ipairs({ GetRoundTimerClass, GetTimerBaseClass }) do
            local cls = clsFn(Core)
            if Core.IsValidObj(cls) then
                for _, ownerActor in ipairs({ gs, gm }) do
                    if Core.IsValidObj(ownerActor) then
                        local okG, comp = Core.SafeCall(ownerActor, "GetComponentByClass", cls)
                        if okG and Core.IsValidObj(comp) then
                            TryAddComp(comp, cls)
                        end
                    end
                end
                local okComps, comps = Core.SafeCall(gs, "K2_GetComponentsByClass", cls)
                if okComps and comps then
                    for _, comp in ipairs(Core.SnapshotTArray(comps)) do
                        TryAddComp(comp, cls)
                    end
                end
            end
        end
    end

    -- When explicitly requested by /time, /timeleft, or /pause, scan if no live non-ended RoundTimer was found yet
    local hasLiveRound = false
    for _, item in ipairs(list) do
        if item.is_round and not item.is_ended and item.end_time > 0 then
            hasLiveRound = true
            break
        end
    end
    if allowFallbackScan == true and not hasLiveRound then
        for _, className in ipairs({ "GF1047RoundTimerComponent", "GF1047TimerComponentBase" }) do
            local okF, allComps = pcall(FindAllOf, className)
            if okF and type(allComps) == "table" then
                for _, comp in ipairs(allComps) do
                    TryAddComp(comp, nil)
                end
            end
        end
    end

    if #list == 0 then
        return gs, {}, "No active RoundTimerComponent found."
    end

    table.sort(list, function(a, b)
        if a.score ~= b.score then return a.score > b.score end
        return a.end_time > b.end_time
    end)

    -- Cache the highest-priority live timer component
    if list[1] and not list[1].is_ended and list[1].end_time > 0 then
        TransientCache.round_timer_comp = list[1].comp
    elseif list[1] and not Core.IsValidObj(TransientCache.round_timer_comp) then
        TransientCache.round_timer_comp = list[1].comp
    end

    return gs, list, nil
end

local function FormatClockMMSS(totalSec)
    local s = math.max(0, math.floor(tonumber(totalSec) or 0))
    local mins = math.floor(s / 60)
    local rem = s % 60
    return string.format("%02d:%02d", mins, rem)
end

-- Parses duration syntax with mm:ss as primary format:
--   `12:30` (12m 30s), `2:00` (2m), `0:45` (45s), `-1:30`,
--   plus convenient shortcuts: `12` (12m), `90s`, `5m`, `1m30s`
local function ParseDurationSeconds(raw)
    local s = tostring(raw or ""):gsub("%s+", ""):lower()
    if #s == 0 then return nil, "Missing duration (format: mm:ss, e.g. 12:30 or 2:00)." end

    local sign = 1
    if s:sub(1, 1) == "-" then
        sign = -1
        s = s:sub(2)
    elseif s:sub(1, 1) == "+" then
        s = s:sub(2)
    end
    if #s == 0 then return nil, "Invalid duration (format: mm:ss, e.g. 12:30 or 2:00)." end

    local mm, ss = s:match("^(%d+):(%d+)$")
    if mm and ss then
        return sign * ((tonumber(mm) * 60) + tonumber(ss)), nil
    end

    local mPart, sPart = s:match("^(%d+)m(%d+)s?$")
    if mPart and sPart then
        return sign * ((tonumber(mPart) * 60) + tonumber(sPart)), nil
    end

    local secOnly = s:match("^(%d+%.?%d*)s$")
    if secOnly then
        return sign * math.floor(tonumber(secOnly) + 0.5), nil
    end

    local minOnly = s:match("^(%d+%.?%d*)m$")
    if minOnly then
        return sign * math.floor((tonumber(minOnly) * 60) + 0.5), nil
    end

    local num = tonumber(s)
    if num then
        -- Bare number defaults to minutes (e.g. `12` -> `12:00`)
        return sign * math.floor((num * 60) + 0.5), nil
    end

    return nil, "Invalid duration (examples: 12:30, 2:00, 0:45, 90s)."
end

function MatchControl.ReadTimeLeft(ctx, allowFallbackScan)
    local Core = ctx.Core
    local _, timers, err = GetActiveTimerComponents(ctx, allowFallbackScan == true)
    if #timers == 0 then
        return false, err or "No active timer."
    end

    local best = timers[1]
    if type(best.cur_time) ~= "number" then
        return false, "Timer current time unavailable."
    end

    local endTime = tonumber(Core.SafeGet(best.td, "EndTime")) or 0
    local hasEnded = IsTruthy(Core.SafeGet(best.td, "bHasEnded"))
    local isPaused = IsTruthy(Core.SafeGet(best.td, "bIsPaused")) or (TransientCache.match_paused == true)
    local isOT = IsTruthy(Core.SafeGet(best.comp, "bIsOvertime"))
    local isSD = IsTruthy(Core.SafeGet(best.comp, "bIsSuddenDeath"))

    local rem = hasEnded and 0 or math.max(0, math.floor(endTime - best.cur_time + 0.5))
    local tags = {}
    if isPaused then tags[#tags + 1] = "PAUSED" end
    if isOT then tags[#tags + 1] = "OVERTIME" end
    if isSD then tags[#tags + 1] = "SUDDEN DEATH" end
    if hasEnded then tags[#tags + 1] = "ENDED" end
    local tagStr = (#tags > 0) and (" [" .. table.concat(tags, ", ") .. "]") or ""

    return true, string.format("Time remaining: %s%s", FormatClockMMSS(rem), tagStr), rem
end

function MatchControl.SetOrAddMatchTime(ctx, op, rawDuration)
    local Core = ctx.Core
    if ctx.Engine:GetHostContext(true) ~= "match" then
        return false, "/time requires an active match."
    end

    local secs, pErr = ParseDurationSeconds(rawDuration)
    if not secs then return false, pErr end

    if op == "remove" then
        secs = -math.abs(secs)
    elseif op == "set" and secs < 0 then
        return false, "/time set requires a non-negative duration (e.g. /time set 12:30)."
    end

    local gs, timers, tErr = GetActiveTimerComponents(ctx, true)
    if #timers == 0 then
        return false, tErr or "No active RoundTimer found."
    end

    -- Target live active timer(s): never revive an already-ended PreGame timer if a live one exists
    local targets = {}
    for _, t in ipairs(timers) do
        if not t.is_ended and t.end_time > 0 then
            targets[#targets + 1] = t
        end
    end
    if #targets == 0 then
        targets[1] = timers[1]
    end

    local updated = 0
    local newRemaining = nil
    local keepPaused = (TransientCache.match_paused == true)
    for _, t in ipairs(targets) do
        if type(t.cur_time) == "number" then
            local curEnd = tonumber(Core.SafeGet(t.td, "EndTime")) or math.floor(t.cur_time)
            local targetEnd = (op == "set")
                and math.floor(t.cur_time + secs)
                or math.max(math.floor(t.cur_time), math.floor(curEnd + secs))

            local okMut = pcall(function() t.td.EndTime = targetEnd end)
            if okMut then
                local endedFlag = ((targetEnd - t.cur_time) <= 0)
                SetStructBoolField(t.td, "bHasEnded", endedFlag)
                SetStructBoolField(t.td, "bIsPaused", keepPaused)
                if not keepPaused then
                    pcall(function() t.td.TotalPauseTime = 0.0 end)
                    pcall(function() t.td.PauseStartTime = 0.0 end)
                end
                Core.SafeSet(t.comp, "TimerData", t.td)
                Core.SafeCall(t.comp, "OnRep_TimerData")
                updated = updated + 1
                if newRemaining == nil then
                    newRemaining = math.max(0, math.floor(targetEnd - t.cur_time + 0.5))
                end
            end
        end
    end

    if updated == 0 then
        return false, "Could not update any RoundTimer component."
    end

    local remFinal = newRemaining or math.max(0, secs)
    if Core.SafeGet(gs, "RemainingTime") ~= nil then
        Core.SafeSet(gs, "RemainingTime", remFinal)
    end
    if Core.SafeGet(gs, "ServerDefaultTimerBaseTime") ~= nil then
        local wTime = ResolveWorldTimeSeconds(ctx, gs)
        if type(wTime) == "number" then
            Core.SafeSet(gs, "ServerDefaultTimerBaseTime", wTime + remFinal)
        end
    end

    Core.SafeCall(gs, "ForceNetUpdate")
    if op == "set" then
        return true, string.format("Match timer set to %s.", FormatClockMMSS(remFinal))
    end
    local signPrefix = (secs >= 0) and "+" or "-"
    return true, string.format("Match timer adjusted by %s%s -> %s remaining.",
        signPrefix, FormatClockMMSS(math.abs(secs)), FormatClockMMSS(remFinal))
end

-- Chat-safe Match Pause using replicated Global TimeDilation (0.001x) + RoundTimer pause.
-- NEVER calls UGameplayStatics::SetGamePaused(), which freezes Slate/TextChat input and soft-locks the lobby!
local PAUSE_TIME_DILATION = 0.001

function MatchControl.SetMatchPaused(ctx, wantPause, silent)
    local Core = ctx.Core
    if not silent and ctx.Engine:GetHostContext(true) ~= "match" then
        return false, "/pause requires an active match."
    end

    local world = ctx.Engine:GetWorld(true)
    local gs = ctx.Engine:GetGameState(false)
    local ws = ctx.Engine:GetWorldSettings()
    local gps = GetGameplayStaticsCDO(Core)

    if wantPause then
        if TransientCache.match_paused == true then
            return true, "Match is already paused. Type /unpause to resume."
        end

        local curGameTime = ResolveWorldTimeSeconds(ctx, gs)
        TransientCache.pause_started_game_time = curGameTime

        if Core.IsValidObj(ws) then
            if TransientCache.saved_time_dilation == nil then
                local curTd = tonumber(Core.SafeGet(ws, "TimeDilation"))
                TransientCache.saved_time_dilation = (curTd and curTd > 0.01) and curTd or 1.0
            end
            if TransientCache.saved_min_time_dilation == nil then
                TransientCache.saved_min_time_dilation = tonumber(Core.SafeGet(ws, "MinGlobalTimeDilation"))
            end
            if TransientCache.saved_min_time_dilation and TransientCache.saved_min_time_dilation > PAUSE_TIME_DILATION then
                Core.SafeSet(ws, "MinGlobalTimeDilation", PAUSE_TIME_DILATION)
            end
        end

        local dilationApplied = false
        if Core.IsValidObj(gps) and Core.IsValidObj(world) then
            if Core.SafeCall(gps, "SetGlobalTimeDilation", world, PAUSE_TIME_DILATION) then
                dilationApplied = true
            end
        end
        if Core.IsValidObj(ws) then
            local liveTd = tonumber(Core.SafeGet(ws, "TimeDilation"))
            if not liveTd or liveTd > (PAUSE_TIME_DILATION * 5.0) then
                if Core.SafeSet(ws, "TimeDilation", PAUSE_TIME_DILATION) then
                    dilationApplied = true
                end
            end
            Core.SafeCall(ws, "ForceNetUpdate")
        end

        -- Pause active RoundTimerComponent(s) cleanly as well
        local _, timers = GetActiveTimerComponents(ctx, true)
        for _, t in ipairs(timers) do
            if not t.is_ended and t.end_time > 0 then
                Core.SafeCall(t.comp, "PauseTimer")
                SetStructBoolField(t.td, "bIsPaused", true)
                if type(t.cur_time) == "number" then
                    pcall(function() t.td.PauseStartTime = t.cur_time end)
                end
                Core.SafeSet(t.comp, "TimerData", t.td)
                Core.SafeCall(t.comp, "OnRep_TimerData")
            end
        end
        if Core.IsValidObj(gs) then Core.SafeCall(gs, "ForceNetUpdate") end

        TransientCache.match_paused = true

        if dilationApplied then
            return true, "Match PAUSED (time frozen, chat stays active). Type /unpause to resume."
        end
        return true, "Timer PAUSED (TimeDilation unavailable). Type /unpause to resume."
    else
        local restoreTd = tonumber(TransientCache.saved_time_dilation) or 1.0
        if restoreTd <= 0.01 then restoreTd = 1.0 end

        if Core.IsValidObj(gps) and Core.IsValidObj(world) then
            Core.SafeCall(gps, "SetGlobalTimeDilation", world, restoreTd)
        end
        if Core.IsValidObj(ws) then
            Core.SafeSet(ws, "TimeDilation", restoreTd)
            if type(TransientCache.saved_min_time_dilation) == "number" then
                Core.SafeSet(ws, "MinGlobalTimeDilation", TransientCache.saved_min_time_dilation)
            end
            Core.SafeCall(ws, "ForceNetUpdate")
        end

        local curGameTime = ResolveWorldTimeSeconds(ctx, gs)
        local driftedGameSec = 0
        if type(curGameTime) == "number" and type(TransientCache.pause_started_game_time) == "number" then
            driftedGameSec = math.max(0, curGameTime - TransientCache.pause_started_game_time)
        end

        local _, timers = GetActiveTimerComponents(ctx, true)
        for _, t in ipairs(timers) do
            if not t.is_ended and t.end_time > 0 then
                local okNative = Core.SafeCall(t.comp, "UnpauseTimer") or Core.SafeCall(t.comp, "ResumeTimer")
                SetStructBoolField(t.td, "bIsPaused", false)
                -- Only compensate if WorldTime actually drifted while paused
                if not okNative and driftedGameSec > 0.5 then
                    local curEnd = tonumber(Core.SafeGet(t.td, "EndTime")) or 0
                    if curEnd > 0 then
                        pcall(function() t.td.EndTime = math.floor(curEnd + driftedGameSec + 0.5) end)
                    end
                end
                pcall(function() t.td.PauseStartTime = 0.0 end)
                Core.SafeSet(t.comp, "TimerData", t.td)
                Core.SafeCall(t.comp, "OnRep_TimerData")
            end
        end
        if Core.IsValidObj(gs) then Core.SafeCall(gs, "ForceNetUpdate") end

        TransientCache.match_paused = false
        TransientCache.pause_started_game_time = nil
        TransientCache.saved_time_dilation = nil
        TransientCache.saved_min_time_dilation = nil
        return true, "Match RESUMED."
    end
end

--------------------------------------------------------------------------------
-- 5. Live Bot Spawning (/spawnbots, /addbot, /removebot) — Strictly O(1)
--------------------------------------------------------------------------------

local function ResolveBotControlObjects(ctx)
    local Core = ctx.Core
    local gs = ctx.Engine:GetGameState(true)
    if not Core.IsValidObj(gs) then
        return nil, nil, nil, "No active match GameState."
    end

    -- 1) BotSpawning Options via GameState.OptionContainer.Options (O(1))
    local botOpt = Core.IsValidObj(TransientCache.bot_options_obj) and TransientCache.bot_options_obj or nil
    if not botOpt then
        local oc = Core.SafeGet(gs, "OptionContainer")
        local arr = Core.IsValidObj(oc) and Core.SafeGet(oc, "Options") or nil
        if arr then
            for _, opt in ipairs(Core.SnapshotTArray(arr)) do
                if Core.IsValidObj(opt) then
                    local okIs, isBotOpt = pcall(function() return opt:IsA("/Script/AIFramework1047.AIF1047GameOptions_BotSpawning") end)
                    if okIs and isBotOpt then
                        botOpt = opt
                        TransientCache.bot_options_obj = opt
                        break
                    end
                    if Core.SafeGet(opt, "MaxBots") ~= nil and Core.SafeGet(opt, "bSpawnCustomAmountOfBots") ~= nil then
                        botOpt = opt
                        TransientCache.bot_options_obj = opt
                        break
                    end
                end
            end
        end
    end

    -- 2) BotSpawningComponent via CDO:FindBotSpawningComponent(gs, false) (O(1))
    if not Core.IsValidObj(TransientCache.bot_spawner_cdo) then
        local okDef, defSp = pcall(StaticFindObject, "/Script/AIFramework1047.Default__AIF1047BotSpawningComponent")
        if okDef and Core.IsValidObj(defSp) then
            TransientCache.bot_spawner_cdo = defSp
        end
    end

    local spawner = Core.IsValidObj(TransientCache.bot_spawner_comp) and TransientCache.bot_spawner_comp or nil
    if not spawner and Core.IsValidObj(TransientCache.bot_spawner_cdo) then
        local okF, found = Core.SafeCall(TransientCache.bot_spawner_cdo, "FindBotSpawningComponent", gs, false)
        if okF and Core.IsValidObj(found) then
            spawner = found
            TransientCache.bot_spawner_comp = found
        end
    end

    return gs, botOpt, spawner, nil
end

local function CountLiveBots(Core, spawner)
    if not Core.IsValidObj(spawner) then return 0 end
    local bl = Core.SafeGet(spawner, "SpawnedBotList")
    if not bl then return 0 end
    local cnt = 0
    for _, bc in ipairs(Core.SnapshotTArray(bl)) do
        if Core.IsValidObj(bc) then cnt = cnt + 1 end
    end
    return cnt
end

function MatchControl.SetBotTargetCount(ctx, targetCount)
    local Core = ctx.Core
    if ctx.Engine:GetHostContext(true) ~= "match" then
        return false, "Bot commands require an active match."
    end

    local count = math.floor(tonumber(targetCount) or -1)
    if count < 0 or count > 64 then
        return false, "Bot count must be between 0 and 64."
    end

    local gs, botOpt, spawner, err = ResolveBotControlObjects(ctx)
    if not Core.IsValidObj(gs) then return false, err end

    if not Core.IsValidObj(spawner) then
        return false, "This gamemode has no BotSpawningComponent on GameState (cannot spawn bots live)."
    end

    local optStatus = "no_opt"
    if Core.IsValidObj(botOpt) then
        SafeSetUint8OrBool(Core, botOpt, "bEnabled", count > 0)
        SafeSetUint8OrBool(Core, botOpt, "bSpawnCustomAmountOfBots", true)
        Core.SafeSet(botOpt, "MaxBots", count)
        optStatus = "MaxBots=" .. tostring(count)
    end

    SafeSetUint8OrBool(Core, spawner, "bEnableAI", count > 0)

    local existing = CountLiveBots(Core, spawner)
    local delta = count - existing
    local actionMsg = optStatus

    if count == 0 and existing > 0 then
        if Core.SafeCall(spawner, "RemoveAllBots", true) then
            actionMsg = actionMsg .. ", RemoveAllBots(" .. existing .. ")"
        end
    elseif delta > 0 then
        local spawned = 0
        for _ = 1, delta do
            if Core.SafeCall(spawner, "SpawnOneBot") then
                spawned = spawned + 1
            else
                break
            end
        end
        actionMsg = actionMsg .. ", +" .. tostring(spawned) .. " spawned"
    elseif delta < 0 then
        local removed = 0
        for _ = 1, (-delta) do
            if Core.SafeCall(spawner, "RemoveOneBot") then
                removed = removed + 1
            else
                break
            end
        end
        actionMsg = actionMsg .. ", -" .. tostring(removed) .. " removed"
    end

    Core.SafeCall(gs, "ForceNetUpdate")
    local after = CountLiveBots(Core, spawner)
    return true, string.format("Bots set to %d (was %d, now %d | %s).", count, existing, after, actionMsg)
end

function MatchControl.AdjustBotCount(ctx, delta)
    local Core = ctx.Core
    if ctx.Engine:GetHostContext(true) ~= "match" then
        return false, "Bot commands require an active match."
    end
    local _, _, spawner, err = ResolveBotControlObjects(ctx)
    if err then return false, err end
    if not Core.IsValidObj(spawner) then
        return false, "This gamemode has no BotSpawningComponent on GameState (cannot adjust bots live)."
    end
    local existing = CountLiveBots(Core, spawner)
    local target = math.max(0, math.min(64, existing + delta))
    return MatchControl.SetBotTargetCount(ctx, target)
end

--------------------------------------------------------------------------------
-- 6. Team Management (/balance, /shuffle, /team, /swap)
--------------------------------------------------------------------------------

function MatchControl.BalanceTeams(ctx)
    local Core = ctx.Core
    local hostCtx = ctx.Engine:GetHostContext(true)
    if hostCtx ~= "match" and hostCtx ~= "lobby" then
        return false, "Must be in a match or Custom Lobby."
    end

    local slots = ResolveTeamSlots(ctx)
    if slots.is_ffa then
        return false, "Cannot balance teams in a Free-For-All mode."
    end

    local t1List, t2List = {}, {}
    for _, p in ipairs(slots.players) do
        if p.team_raw == slots.t1 then
            t1List[#t1List + 1] = p
        elseif p.team_raw == slots.t2 then
            t2List[#t2List + 1] = p
        end
    end

    local diff = math.abs(#t1List - #t2List)
    if diff <= 1 then
        return false, string.format("Teams already balanced (Team 1: %d, Team 2: %d).", #t1List, #t2List)
    end

    local function SortMovableLast(list)
        table.sort(list, function(a, b)
            local aRank = (a.is_bot and 1) or ((not a.is_host) and 2) or 3
            local bRank = (b.is_bot and 1) or ((not b.is_host) and 2) or 3
            if aRank ~= bRank then return aRank < bRank end
            return (a.index or 0) > (b.index or 0)
        end)
    end

    local fromList = (#t1List > #t2List) and t1List or t2List
    local toTeam = (#t1List > #t2List) and slots.t2 or slots.t1
    local movesNeeded = math.floor(diff / 2)
    SortMovableLast(fromList)

    local movedNames = {}
    local gs = (hostCtx == "match") and ctx.Engine:GetGameState(false) or nil
    for i = 1, movesNeeded do
        local p = fromList[i]
        if not p then break end
        if hostCtx == "lobby" then
            if MirrorLobbyTeam(ctx, p.name, toTeam) then
                movedNames[#movedNames + 1] = p.name
            end
        elseif Core.IsValidObj(p.ps) then
            if WritePlayerTeamId(Core, p.ps, toTeam) then
                RespawnForTeamChange(ctx, p)
                MirrorLobbyTeam(ctx, p.name, toTeam)
                movedNames[#movedNames + 1] = p.name
            end
        end
    end

    if #movedNames == 0 then
        return false, "Could not move any players to balance teams."
    end
    if Core.IsValidObj(gs) then Core.SafeCall(gs, "ForceNetUpdate") end
    return true, string.format("Teams balanced (%d moved -> %s to %s).",
        #movedNames, table.concat(movedNames, ", "), FormatTeamLabel(ctx, toTeam, slots))
end

function MatchControl.ShuffleTeams(ctx)
    local Core = ctx.Core
    local hostCtx = ctx.Engine:GetHostContext(true)
    if hostCtx ~= "match" and hostCtx ~= "lobby" then
        return false, "Must be in a match or Custom Lobby."
    end

    local slots = ResolveTeamSlots(ctx)
    if slots.is_ffa then
        return false, "Cannot shuffle teams in a Free-For-All mode."
    end

    if hostCtx == "lobby" then
        local lvm = ctx.Engine:GetGameLobbyVM(false)
        if Core.IsValidObj(lvm) and Core.SafeCall(lvm, "RandomizeTeamsAsync") then
            return true, "Teams shuffled in Custom Lobby!"
        end
    end

    local humans, bots = {}, {}
    for _, p in ipairs(slots.players) do
        local isSpec = p.is_spectator or (p.team_raw == slots.spec)
        if not isSpec then
            if p.is_bot then bots[#bots + 1] = p else humans[#humans + 1] = p end
        end
    end

    local function ShuffleArray(arr)
        for i = #arr, 2, -1 do
            local j = math.random(i)
            arr[i], arr[j] = arr[j], arr[i]
        end
    end
    ShuffleArray(humans)
    ShuffleArray(bots)

    local combined = {}
    for _, h in ipairs(humans) do combined[#combined + 1] = h end
    for _, b in ipairs(bots) do combined[#combined + 1] = b end
    if #combined < 2 then
        return false, "Need at least 2 active players to shuffle teams."
    end

    local startOffset = math.random(0, 1)
    local moved = 0
    for idx, p in ipairs(combined) do
        local targetTeam = (((idx - 1 + startOffset) % 2) == 0) and slots.t1 or slots.t2
        if hostCtx == "lobby" then
            if MirrorLobbyTeam(ctx, p.name, targetTeam) then moved = moved + 1 end
        elseif Core.IsValidObj(p.ps) then
            if WritePlayerTeamId(Core, p.ps, targetTeam) then
                RespawnForTeamChange(ctx, p)
                MirrorLobbyTeam(ctx, p.name, targetTeam)
                moved = moved + 1
            end
        end
    end

    local gs = (hostCtx == "match") and ctx.Engine:GetGameState(false) or nil
    if Core.IsValidObj(gs) then Core.SafeCall(gs, "ForceNetUpdate") end
    return true, string.format("Shuffled %d players across Team 1 and Team 2!", moved)
end

function MatchControl.SetPlayerTeamCommand(ctx, target, teamToken)
    local Core = ctx.Core
    local tok = Core.Trim(tostring(teamToken or "")):lower()
    if tok == "spec" or tok == "spectator" or tok == "spectators" then
        return MoveToSpectator(ctx, target, "Team change")
    end

    local slotIdx = (tok == "1" or tok == "t1" or tok == "team1") and 1
        or ((tok == "2" or tok == "t2" or tok == "team2") and 2 or nil)
    if not slotIdx then
        return false, "Invalid team '" .. tostring(teamToken) .. "'. Use 1, 2, or spec."
    end

    local hostCtx = ctx.Engine:GetHostContext(true)
    if hostCtx ~= "match" and hostCtx ~= "lobby" then
        return false, "Must be in a match or Custom Lobby."
    end

    local slots = ResolveTeamSlots(ctx)
    if slots.is_ffa then
        return false, "Cannot assign Team 1/2 in a Free-For-All mode (use 'spec' instead)."
    end
    local targetTeamId = (slotIdx == 1) and slots.t1 or slots.t2

    if target.is_spectator or target.team_raw == slots.spec then
        return MoveToPlay(ctx, target, tostring(slotIdx))
    end

    if hostCtx == "lobby" then
        if MirrorLobbyTeam(ctx, target.name, targetTeamId) then
            return true, string.format("Moved '%s' to Team %d.", tostring(target.name), slotIdx)
        end
        return false, "Failed to move player in Custom Lobby."
    end

    if Core.IsValidObj(target.ps) and WritePlayerTeamId(Core, target.ps, targetTeamId) then
        RespawnForTeamChange(ctx, target)
        MirrorLobbyTeam(ctx, target.name, targetTeamId)
        local gs = ctx.Engine:GetGameState(false)
        if Core.IsValidObj(gs) then Core.SafeCall(gs, "ForceNetUpdate") end
        return true, string.format("Moved '%s' to Team %d.", tostring(target.name), slotIdx)
    end
    return false, "Failed to change team on PlayerState."
end

function MatchControl.SwapPlayers(ctx, pA, pB)
    local Core = ctx.Core
    local hostCtx = ctx.Engine:GetHostContext(true)
    if hostCtx ~= "match" and hostCtx ~= "lobby" then
        return false, "Must be in a match or Custom Lobby."
    end

    if PlayerKey(Core, pA) == PlayerKey(Core, pB) and pA.name == pB.name then
        return false, "Cannot swap a player with themselves."
    end

    local slots = ResolveTeamSlots(ctx)
    local tA = pA.team_raw
    local tB = pB.team_raw
    local aSpec = (pA.is_spectator == true) or (tA == slots.spec)
    local bSpec = (pB.is_spectator == true) or (tB == slots.spec)

    if tA == tB and aSpec == bSpec then
        return false, string.format("'%s' and '%s' are already on the same team.", tostring(pA.name), tostring(pB.name))
    end

    local function ApplyRawOrSpec(p, destTeam, destIsSpec)
        if destIsSpec then
            return MoveToSpectator(ctx, p, "Swap")
        elseif p.is_spectator or p.team_raw == slots.spec then
            local slotArg = (destTeam == slots.t2) and "2" or "1"
            return MoveToPlay(ctx, p, slotArg)
        elseif hostCtx == "lobby" then
            return MirrorLobbyTeam(ctx, p.name, destTeam)
        elseif Core.IsValidObj(p.ps) and WritePlayerTeamId(Core, p.ps, destTeam) then
            RespawnForTeamChange(ctx, p)
            MirrorLobbyTeam(ctx, p.name, destTeam)
            return true
        end
        return false
    end

    local okA = ApplyRawOrSpec(pA, tB, bSpec)
    local okB = ApplyRawOrSpec(pB, tA, aSpec)
    if not okA and not okB then
        return false, "Swap failed."
    end

    local gs = (hostCtx == "match") and ctx.Engine:GetGameState(false) or nil
    if Core.IsValidObj(gs) then Core.SafeCall(gs, "ForceNetUpdate") end

    return true, string.format("Swapped teams: '%s' (%s) <-> '%s' (%s).",
        tostring(pA.name), bSpec and "Spectator" or FormatTeamLabel(ctx, tB, slots),
        tostring(pB.name), aSpec and "Spectator" or FormatTeamLabel(ctx, tA, slots))
end

--------------------------------------------------------------------------------
-- 7. Live Stats Tracking & /kd
--------------------------------------------------------------------------------

local function GetAscLib(Core)
    if Core.IsValidObj(TransientCache.asc_lib) then return TransientCache.asc_lib end
    local ok, lib = pcall(StaticFindObject, "/Script/GameplayAbilities.Default__AbilitySystemBlueprintLibrary")
    if ok and Core.IsValidObj(lib) then
        TransientCache.asc_lib = lib
        return lib
    end
    return nil
end

local function ExtractPlayerStateFromActor(Core, actor, depth)
    if not Core.IsValidObj(actor) or (depth or 0) > 4 then return nil end
    if Core.IsA(actor, "/Script/Engine.PlayerState") then return actor end
    local ps = Core.SafeGet(actor, "PlayerState")
    if Core.IsValidObj(ps) then return ps end
    local inst = Core.SafeGet(actor, "Instigator")
    if Core.IsValidObj(inst) and inst ~= actor then
        local r = ExtractPlayerStateFromActor(Core, inst, (depth or 0) + 1)
        if Core.IsValidObj(r) then return r end
    end
    local okO, owner = Core.SafeCall(actor, "GetOwner")
    if okO and Core.IsValidObj(owner) and owner ~= actor then
        local r = ExtractPlayerStateFromActor(Core, owner, (depth or 0) + 1)
        if Core.IsValidObj(r) then return r end
    end
    return nil
end

local function ReadDeathStateField(di)
    return di.DeathState
end

local function ReadContextHandleField(di)
    return di.ContextHandle
end

local function ResolveKillerPS(Core, pawn, victimPS)
    if not Core.IsValidObj(pawn) then return nil end
    local hc = Core.SafeGet(pawn, "HealthComponent")
    local ascLib = GetAscLib(Core)
    if Core.IsValidObj(hc) and Core.IsValidObj(ascLib) then
        local di = Core.SafeGet(hc, "DeathInfo")
        if di ~= nil then
            local okCH, ch = pcall(ReadContextHandleField, di)
            if okCH and ch ~= nil then
                for _, fn in ipairs({
                    "EffectContextGetOriginalInstigatorActor",
                    "EffectContextGetInstigatorActor",
                    "EffectContextGetEffectCauser",
                }) do
                    local okA, act = Core.SafeCall(ascLib, fn, ch)
                    if okA and Core.IsValidObj(act) then
                        local kps = ExtractPlayerStateFromActor(Core, act, 0)
                        if Core.IsValidObj(kps) and Core.GetAddressKey(kps) ~= Core.GetAddressKey(victimPS) then
                            return kps
                        end
                    end
                end
            end
        end
    end
    local okL, dmg = Core.SafeCall(pawn, "GetLastDamagedBy")
    if okL and Core.IsValidObj(dmg) then
        local kps = ExtractPlayerStateFromActor(Core, dmg, 0)
        if Core.IsValidObj(kps) and Core.GetAddressKey(kps) ~= Core.GetAddressKey(victimPS) then
            return kps
        end
    end
    return nil
end

local function ReadReplicatedStats(Core, ps)
    local out = {
        damage = 0,
        score = 0,
        kills_and_assists = 0,
        kills = 0,
        deaths = 0,
        assists = 0,
    }
    if not Core.IsValidObj(ps) then return out end

    local psScore = tonumber(Core.SafeGet(ps, "Score"))
    if psScore and psScore > out.score then
        out.score = math.floor(psScore)
    end

    local rsc = Core.SafeGet(ps, "ReplicatedStatsContainer")
    local itemsArr = rsc and Core.SafeGet(rsc, "Items") or nil
    if not itemsArr then return out end

    for _, entry in ipairs(Core.SnapshotTArray(itemsArr)) do
        local tag = Core.SafeGet(entry, "ID")
        local tagName = tag and Core.ToLuaString(Core.SafeGet(tag, "TagName")) or ""
        local val = math.floor(tonumber(Core.SafeGet(entry, "Value")) or 0)
        if tagName == "GameStats.Player.Damage" then
            out.damage = math.max(out.damage, val)
        elseif tagName == "GameStats.Player.Score" then
            out.score = math.max(out.score, val)
        elseif tagName == "GameStats.Player.KillsAndAssists" then
            out.kills_and_assists = math.max(out.kills_and_assists, val)
        elseif tagName == "GameStats.Player.Kills" then
            out.kills = math.max(out.kills, val)
        elseif tagName == "GameStats.Player.Deaths" then
            out.deaths = math.max(out.deaths, val)
        elseif tagName == "GameStats.Player.Assists" then
            out.assists = math.max(out.assists, val)
        end
    end
    return out
end

function MatchControl.GetPlayerStats(ctx, p)
    local Core = ctx.Core
    local rsc = ReadReplicatedStats(Core, p and p.ps or nil)
    local key = (p and Core.IsValidObj(p.ps)) and Core.GetAddressKey(p.ps) or ""
    local tracked = (#key > 0) and TransientCache.stats_track[key] or nil

    local kills = math.max(rsc.kills, tracked and tracked.kills or 0)
    local deaths = math.max(rsc.deaths, tracked and tracked.deaths or 0)
    local assists = math.max(rsc.assists, math.max(0, rsc.kills_and_assists - kills))
    local ratio = (deaths > 0) and (kills / deaths) or kills

    return {
        kills = kills,
        deaths = deaths,
        assists = assists,
        kills_and_assists = math.max(rsc.kills_and_assists, kills + assists),
        damage = rsc.damage,
        score = rsc.score,
        ratio = ratio,
    }
end

--------------------------------------------------------------------------------
-- 8. O(1) Match Tick: Stats Deaths + 2-Stage AFK + Auto-Balance
--------------------------------------------------------------------------------

local function UpdateStatsAndPawnCache(ctx, gs, tickCount)
    local Core = ctx.Core
    if type(ctx.GetTickPlayers) ~= "function" then return end

    local tickPlayers = ctx.GetTickPlayers(tickCount)
    for i = 1, #tickPlayers do
        local entry = tickPlayers[i]
        local ps = entry.ps
        local psKey = entry.addr
        local st = TransientCache.stats_track[psKey]
        if not st then
            st = { dead_now = false, kills = 0, deaths = 0 }
            TransientCache.stats_track[psKey] = st
        end

        -- Opportunistically cache fallback PawnData from any live player
        if not Core.IsValidObj(TransientCache.fallback_pawn_data) then
            local pd = Core.SafeGet(ps, "CurrentPawnData")
            if not Core.IsValidObj(pd) then pd = Core.SafeGet(ps, "NextPawnData") end
            if Core.IsValidObj(pd) and not Core.IsCDO(pd) then
                TransientCache.fallback_pawn_data = pd
            end
        end

        local pawn = entry.pawn

        -- Anti-respawn spectator enforcement (O(1)): prevent TimedRespawnComponent from pulling forced spectators back in
        if TransientCache.forced_spectators[psKey] == true then
            local rc = GetRespawnComponent(Core, ps)
            if Core.IsValidObj(rc) and IsTruthy(Core.SafeGet(rc, "bAutoRespawn")) then
                SetRespawnBlocked(Core, ps, true)
            end
            if Core.IsValidObj(pawn) and not Core.IsCDO(pawn) then
                local fullLow = Core.GetObjFullName(pawn):lower()
                if not fullLow:find("spectator", 1, true) then
                    local pc = FindControllerForPS(Core, ps, entry.is_bot == true)
                    DestroyLivePawnWithoutKill(Core, ps, pc)
                    Core.SafeCall(ps, "SetIsSpectator", true)
                    SafeSetUint8OrBool(Core, ps, "bIsSpectator", true)
                    if Core.IsValidObj(pc) then
                        Core.SafeCall(pc, "ChangeState", FName("Spectating"))
                        Core.SafeCall(pc, "ClientGotoState", FName("Spectating"))
                        Core.SafeCall(pc, "ForceNetUpdate")
                    end
                    Core.SafeCall(ps, "ForceNetUpdate")
                    pawn = nil
                end
            end
        end

        local isDeadNow = false
        local hc = entry.health_comp
        if Core.IsValidObj(pawn) and Core.IsValidObj(hc) then
            local di = Core.SafeGet(hc, "DeathInfo")
            if di ~= nil then
                local okDs, ds = pcall(ReadDeathStateField, di)
                if okDs and type(ds) == "number" and ds ~= 0 then
                    isDeadNow = true
                end
            end
        end

        local wasDead = (st.dead_now == true)
        st.dead_now = isDeadNow
        if isDeadNow and not wasDead then
            st.deaths = st.deaths + 1
            local kps = ResolveKillerPS(Core, pawn, ps)
            if Core.IsValidObj(kps) then
                local kKey = Core.GetAddressKey(kps)
                local kt = TransientCache.stats_track[kKey]
                if not kt then
                    kt = { dead_now = false, kills = 0, deaths = 0 }
                    TransientCache.stats_track[kKey] = kt
                end
                kt.kills = kt.kills + 1
            end
        end
    end
end

local function RunAfkSweep(ctx, gs, now, tickCount)
    local Core = ctx.Core
    local afkCfg = ctx.config and ctx.config.afk or {}
    if afkCfg.enabled == false then return end

    local warnSec = tonumber(afkCfg.warn_seconds) or 45
    local specSec = tonumber(afkCfg.spec_seconds) or 75
    local kickSpecSec = tonumber(afkCfg.kick_spec_seconds) or 0
    local immuneTrusted = (afkCfg.immune_trusted ~= false)

    local players = GetConnectedPlayers(ctx, true, tickCount)
    local specTeamId = GetSpectatorTeamId(ctx)

    for _, p in ipairs(players) do
        local isImmune = p.is_bot or p.is_host
            or p.tier == "host" or p.tier == "admin"
            or (immuneTrusted and p.tier == "trusted")

        if not isImmune and Core.IsValidObj(p.ps) then
            local key = PlayerKey(Core, p)
            local rec = TransientCache.afk_track[key]
            if not rec then
                rec = {
                    last_active_at = now,
                    warned = false,
                    spec_since = nil,
                    x = nil, y = nil, z = nil,
                    yaw = nil, pitch = nil,
                    stats_sum = nil,
                }
                TransientCache.afk_track[key] = rec
            end

            local isSpec = IsTruthy(Core.SafeGet(p.ps, "bIsSpectator")) or (p.team_raw == specTeamId)
            if isSpec then
                rec.spec_since = rec.spec_since or now
                if kickSpecSec > 0 and (now - rec.spec_since) >= kickSpecSec then
                    rec.spec_since = now + 999
                    local modRec = ctx.modules and ctx.modules.moderation
                    if modRec and modRec.status == "active" and type(modRec.mod) == "table"
                        and type(modRec.mod.KickPlayer) == "function"
                    then
                        local okK = pcall(modRec.mod.KickPlayer, ctx, p, "Kicked for AFK in Spectator.", p.name)
                        if okK then
                            ctx.Broadcast(string.format("Kicked '%s' (AFK in Spectator).", tostring(p.name)),
                                { use_server_prefix = true })
                        end
                    end
                end
            else
                rec.spec_since = nil
                local movedOrActed = false
                local pawn = Core.SafeGet(p.ps, "PawnPrivate")

                if Core.IsValidObj(pawn) then
                    local okLoc, loc = Core.SafeCall(pawn, "K2_GetActorLocation")
                    if okLoc and loc ~= nil then
                        local x = tonumber(loc.X or loc.x) or 0
                        local y = tonumber(loc.Y or loc.y) or 0
                        local z = tonumber(loc.Z or loc.z) or 0
                        if rec.x == nil then
                            rec.x, rec.y, rec.z = x, y, z
                        else
                            local distSq = ((x - rec.x) ^ 2) + ((y - rec.y) ^ 2) + ((z - rec.z) ^ 2)
                            if distSq > (15.0 * 15.0) then
                                rec.x, rec.y, rec.z = x, y, z
                                movedOrActed = true
                            end
                        end
                    end

                    local okRot, rot = Core.SafeCall(pawn, "GetControlRotation")
                    if not okRot then
                        okRot, rot = Core.SafeCall(pawn, "K2_GetActorRotation")
                    end
                    if okRot and rot ~= nil then
                        local yaw = tonumber(rot.Yaw or rot.yaw) or 0
                        local pitch = tonumber(rot.Pitch or rot.pitch) or 0
                        if rec.yaw == nil then
                            rec.yaw, rec.pitch = yaw, pitch
                        else
                            if math.abs(yaw - rec.yaw) > 2.0 or math.abs(pitch - rec.pitch) > 2.0 then
                                rec.yaw, rec.pitch = yaw, pitch
                                movedOrActed = true
                            end
                        end
                    end
                else
                    -- Awaiting respawn: do not count respawn wait toward AFK
                    movedOrActed = true
                end

                if movedOrActed then
                    rec.stats_sum = nil
                    rec.last_active_at = now
                    rec.warned = false
                else
                    -- Only read ReplicatedStatsContainer when stationary (avoids TArray snapshot while moving!)
                    local rsc = ReadReplicatedStats(Core, p.ps)
                    local sSum = rsc.damage + rsc.score + (rsc.kills_and_assists * 100)
                    if rec.stats_sum == nil then
                        rec.stats_sum = sSum
                    elseif sSum ~= rec.stats_sum then
                        rec.stats_sum = sSum
                        movedOrActed = true
                        rec.last_active_at = now
                        rec.warned = false
                    end
                end

                if not movedOrActed then
                    local idle = now - (rec.last_active_at or now)
                    if specSec > 0 and idle >= specSec then
                        local okSpec = MoveToSpectator(ctx, p, "AFK")
                        if okSpec then
                            ctx.Broadcast(string.format("'%s' was moved to Spectator (AFK %ds).",
                                tostring(p.name), math.floor(idle)), { use_server_prefix = true })
                        end
                    elseif warnSec > 0 and idle >= warnSec and not rec.warned then
                        rec.warned = true
                        local rem = math.max(5, math.floor(specSec - idle))
                        ctx.Whisper(p, string.format("AFK warning: move within %ds or you will be moved to Spectator.", rem))
                    end
                end
            end
        end
    end
end

local function RunAutoBalanceSweep(ctx, now)
    local teamCfg = ctx.config and ctx.config.team or {}
    if teamCfg.auto_balance ~= true then
        TransientCache.auto_balance_imbalance_since = 0
        return
    end

    local slots = ResolveTeamSlots(ctx)
    if slots.is_ffa then
        TransientCache.auto_balance_imbalance_since = 0
        return
    end

    local c1, c2 = CountTeamMembers(slots.players, slots)
    if math.abs(c1 - c2) < 2 then
        TransientCache.auto_balance_imbalance_since = 0
        return
    end

    if TransientCache.auto_balance_imbalance_since == 0 then
        TransientCache.auto_balance_imbalance_since = now
        return
    end

    if (now - TransientCache.auto_balance_imbalance_since) >= 10.0 then
        TransientCache.auto_balance_imbalance_since = now
        local ok, msg = MatchControl.BalanceTeams(ctx)
        if ok then
            ctx.Broadcast("[Auto-Balance] " .. msg, { use_server_prefix = true })
        end
    end
end

function MatchControl.Tick(ctx, tickCount, hostCtx)
    if hostCtx ~= "match" then return end
    local gs = ctx.Engine:GetGameState(false)
    if not ctx.Core.IsValidObj(gs) then return end

    UpdateStatsAndPawnCache(ctx, gs, tickCount)

    if not IsActiveGameplayPhase(ctx) then
        return
    end

    if TransientCache.match_paused == true then
        return
    end

    local now = os.clock()
    if (now - (TransientCache.last_afk_sweep_at or 0)) >= 0.95 then
        TransientCache.last_afk_sweep_at = now
        RunAfkSweep(ctx, gs, now, tickCount)
    end

    if (now - (TransientCache.last_auto_balance_at or 0)) >= 1.95 then
        TransientCache.last_auto_balance_at = now
        RunAutoBalanceSweep(ctx, now)
    end
end

function MatchControl.OnTransition(ctx, prevCtx, newCtx, prevKey, newKey)
    if newCtx == "none" or prevKey ~= newKey then
        if TransientCache.match_paused == true then
            pcall(MatchControl.SetMatchPaused, ctx, false, true)
        end
        ResetMatchTransientCaches(ctx)
    end
end

function MatchControl.Reload(ctx, reason)
    local afkEnabled = ((ctx.config and ctx.config.afk or {}).enabled ~= false)
    local autoBal = ((ctx.config and ctx.config.team or {}).auto_balance == true)
    return string.format("afk=%s, auto_bal=%s", afkEnabled and "on" or "off", autoBal and "on" or "off")
end

local function CollectHudDiagnostic(ctx)
    local Core = ctx.Core
    local gs = ctx.Engine:GetGameState(true)
    local gm = ctx.Engine:GetGameMode(false)
    local _, botOpt, spawner = ResolveBotControlObjects(ctx)

    local diag = {
        server = {
            player_array_raw = 0,
            player_array_valid = 0,
            player_array_invalid = 0,
            humans = 0,
            bots = 0,
            inactive_players = 0,
            spawned_bot_list = Core.IsValidObj(spawner) and CountLiveBots(Core, spawner) or 0,
            max_bots_option = Core.IsValidObj(botOpt) and Core.SafeGet(botOpt, "MaxBots") or nil,
        },
        match_status_vms = {},
        hud_widgets = {},
    }

    if Core.IsValidObj(gs) then
        local pa = Core.SafeGet(gs, "PlayerArray")
        if pa then
            local snap = Core.SnapshotTArray(pa)
            diag.server.player_array_raw = #snap
            for _, ps in ipairs(snap) do
                if Core.IsValidObj(ps) and not Core.IsCDO(ps) then
                    diag.server.player_array_valid = diag.server.player_array_valid + 1
                    if Core.IsBotPlayerState(ps) then
                        diag.server.bots = diag.server.bots + 1
                    else
                        diag.server.humans = diag.server.humans + 1
                    end
                else
                    diag.server.player_array_invalid = diag.server.player_array_invalid + 1
                end
            end
        end
    end

    if Core.IsValidObj(gm) then
        local ia = Core.SafeGet(gm, "InactivePlayerArray")
        if ia then
            diag.server.inactive_players = Core.GetArrayNum(ia) or 0
        end
    end

    local okVms, vms = pcall(FindAllOf, "PortalWarsUIMatchStatusViewModel")
    if okVms and type(vms) == "table" then
        for _, vm in ipairs(vms) do
            if Core.IsValidObj(vm) and not Core.IsCDO(vm) then
                local vmInfo = {
                    full_name = Core.GetObjFullName(vm),
                    b_is_ffa = Core.SafeGet(vm, "bIsFreeForAll"),
                    scoreboard_type = Core.SafeGet(vm, "ScoreboardType"),
                    team_vm_count = 0,
                    spectator_vm_players = 0,
                    teams = {},
                }
                local specVm = Core.SafeGet(vm, "SpectatorTeamVM")
                if Core.IsValidObj(specVm) then
                    local spArr = Core.SafeGet(specVm, "TeamPlayerVMs")
                    if spArr then vmInfo.spectator_vm_players = Core.GetArrayNum(spArr) or 0 end
                end
                local teamArr = Core.SafeGet(vm, "TeamVMs")
                if teamArr then
                    local tSnap = Core.SnapshotTArray(teamArr)
                    vmInfo.team_vm_count = #tSnap
                    for _, tvm in ipairs(tSnap) do
                        if Core.IsValidObj(tvm) then
                            local tidStruct = Core.SafeGet(tvm, "TeamID")
                            local tid = (type(tidStruct) == "number") and tidStruct
                                or (tidStruct ~= nil and tonumber(Core.SafeGet(tidStruct, "TeamID"))) or -1
                            local tEntry = {
                                team_id = tid,
                                alive_count = Core.SafeGet(tvm, "AlivePlayerCount"),
                                player_vm_count = 0,
                                valid_ps_count = 0,
                                stale_ps_count = 0,
                            }
                            local pArr = Core.SafeGet(tvm, "TeamPlayerVMs")
                            if pArr then
                                local pSnap = Core.SnapshotTArray(pArr)
                                tEntry.player_vm_count = #pSnap
                                for _, pvm in ipairs(pSnap) do
                                    if Core.IsValidObj(pvm) then
                                        local ips = Core.SafeGet(pvm, "InternalPlayerState")
                                        if Core.IsValidObj(ips) and not Core.IsCDO(ips) then
                                            tEntry.valid_ps_count = tEntry.valid_ps_count + 1
                                        else
                                            tEntry.stale_ps_count = tEntry.stale_ps_count + 1
                                        end
                                    else
                                        tEntry.stale_ps_count = tEntry.stale_ps_count + 1
                                    end
                                end
                            end
                            vmInfo.teams[#vmInfo.teams + 1] = tEntry
                        end
                    end
                end
                diag.match_status_vms[#diag.match_status_vms + 1] = vmInfo
            end
        end
    end

    for _, clsName in ipairs({
        "PortalWarsUIMatchStatusHUDWidget",
        "PortalWarsUIMatchStatusTeamHUDWidget",
        "PortalWarsUIMatchStatusPlayerHUDWidget",
        "PortalWarsUIScoreboardHUDWidget",
    }) do
        local totalW, visibleW = 0, 0
        local okW, widgets = pcall(FindAllOf, clsName)
        if okW and type(widgets) == "table" then
            for _, w in ipairs(widgets) do
                if Core.IsValidObj(w) and not Core.IsCDO(w) then
                    totalW = totalW + 1
                    local okVis, vis = Core.SafeCall(w, "GetVisibility")
                    -- ESlateVisibility: 0=Visible, 1=Collapsed, 2=Hidden, 3=HitTestInvisible, 4=SelfHitTestInvisible
                    if okVis and (vis == 0 or vis == 3 or vis == 4) then
                        visibleW = visibleW + 1
                    end
                end
            end
        end
        diag.hud_widgets[clsName] = { total = totalW, visible = visibleW }
    end

    return diag
end

function MatchControl.GetInspectData(ctx, mode)
    local slots = ResolveTeamSlots(ctx)
    local c1, c2 = CountTeamMembers(slots.players, slots)
    local _, timeStr, remSec = MatchControl.ReadTimeLeft(ctx, false)
    local _, _, spawner = ResolveBotControlObjects(ctx)

    local botCount = ctx.Core.IsValidObj(spawner) and CountLiveBots(ctx.Core, spawner) or 0
    local specs = {}
    for _, p in ipairs(slots.players) do
        if p.is_spectator or p.team_raw == slots.spec then
            specs[#specs + 1] = p.name
        end
    end

    local out = {
        status = "active",
        active_gameplay = (ctx.Engine:GetHostContext(false) == "match") and IsActiveGameplayPhase(ctx) or false,
        match_paused = TransientCache.match_paused == true,
        afk_enabled = ((ctx.config and ctx.config.afk or {}).enabled ~= false),
        auto_balance = ((ctx.config and ctx.config.team or {}).auto_balance == true),
        is_ffa = slots.is_ffa,
        team1_id = slots.t1,
        team2_id = slots.t2,
        spectator_team_id = slots.spec,
        team1_count = c1,
        team2_count = c2,
        spectators = specs,
        live_bots = botCount,
        bot_spawner_valid = ctx.Core.IsValidObj(spawner),
        time_left = remSec,
        time_status = timeStr,
    }
    if mode == "hud" then
        out.hud_diagnostic = CollectHudDiagnostic(ctx)
    end
    return out
end

--------------------------------------------------------------------------------
-- 9. Command Registration (Blueprint §3 Module 3)
--------------------------------------------------------------------------------

function MatchControl.Register(ctx)
    local Core = ctx.Core

    local function HandleSpecCommand(args, senderCtx, cmdLabel)
        local target = nil
        if #args >= 1 then
            local q = Core.Trim(table.concat(args, " "))
            local resolved, err = ResolveTarget(ctx, q)
            if not resolved then
                ctx.Whisper(senderCtx, err)
                return
            end
            local caller = ResolveSenderAsPlayer(ctx, senderCtx)
            local isSelf = caller and (PlayerKey(Core, caller) == PlayerKey(Core, resolved))
            if not isSelf and not ctx.HasTierPermission(senderCtx, "admin") then
                ctx.Whisper(senderCtx, "Moving other players to Spectator requires Admin permission.")
                return
            end
            target = resolved
        else
            target = ResolveSenderAsPlayer(ctx, senderCtx)
            if not target then
                ctx.Whisper(senderCtx, string.format("Usage: %s <#id|name> (or run inside a match/lobby for self).", cmdLabel))
                return
            end
        end

        local ok, msg = MoveToSpectator(ctx, target, nil)
        if ok then
            ctx.Broadcast(msg)
        else
            ctx.Whisper(senderCtx, msg)
        end
    end

    -- /forcespec (Always local + remote; never collides with BetterSpectator's local /spec)
    ctx.RegisterCommand("forcespec", function(args, senderCtx)
        HandleSpecCommand(args, senderCtx, "/forcespec")
    end, {
        perm = "public",
        block_when_muted = true,
        usage = "/forcespec [#id|name]",
        desc = "Move yourself (Public) or another player (Admin) to Spectator",
        module = "match_control",
    })

    -- /spec (Remote always enabled; local only when config.team.register_local_spec_command == true)
    local registerLocalSpec = ((ctx.config and ctx.config.team or {}).register_local_spec_command == true)
    ctx.RegisterCommand("spec", function(args, senderCtx)
        HandleSpecCommand(args, senderCtx, "/spec")
    end, {
        perm = "public",
        block_when_muted = true,
        remote_only = (not registerLocalSpec),
        usage = "/spec [#id|name]",
        desc = "Move yourself (Public) or another player (Admin) to Spectator",
        module = "match_control",
    })

    -- /play [#id|name] [1|2]
    ctx.RegisterCommand("play", function(args, senderCtx)
        local target = nil
        local teamArg = nil

        if #args >= 1 then
            local a1 = Core.Trim(args[1])
            if (a1 == "1" or a1 == "2" or a1:lower() == "t1" or a1:lower() == "t2") and #args == 1 then
                teamArg = a1
                target = ResolveSenderAsPlayer(ctx, senderCtx)
            else
                local last = Core.Trim(args[#args])
                if #args >= 2 and (last == "1" or last == "2" or last:lower() == "t1" or last:lower() == "t2") then
                    teamArg = last
                    local q = Core.Trim(table.concat(args, " ", 1, #args - 1))
                    local res, err = ResolveTarget(ctx, q)
                    if not res then ctx.Whisper(senderCtx, err); return end
                    target = res
                else
                    local q = Core.Trim(table.concat(args, " "))
                    local res, err = ResolveTarget(ctx, q)
                    if not res then ctx.Whisper(senderCtx, err); return end
                    target = res
                end

                local caller = ResolveSenderAsPlayer(ctx, senderCtx)
                local isSelf = caller and (PlayerKey(Core, caller) == PlayerKey(Core, target))
                if not isSelf and not ctx.HasTierPermission(senderCtx, "admin") then
                    ctx.Whisper(senderCtx, "Moving other players into play requires Admin permission.")
                    return
                end
            end
        else
            target = ResolveSenderAsPlayer(ctx, senderCtx)
        end

        if not target then
            ctx.Whisper(senderCtx, "Usage: /play [#id|name] [1|2]")
            return
        end

        local ok, msg = MoveToPlay(ctx, target, teamArg)
        if ok then
            ctx.Broadcast(msg)
        else
            ctx.Whisper(senderCtx, msg)
        end
    end, {
        perm = "public",
        usage = "/play [#id|name] [1|2]",
        desc = "Return yourself (Public) or a Spectator (Admin) into active play",
        module = "match_control",
    })

    -- /time <set|add|remove> <mm:ss>
    ctx.RegisterCommand("time", function(args, senderCtx)
        if #args < 1 then
            local ok, msg = MatchControl.ReadTimeLeft(ctx, true)
            ctx.Whisper(senderCtx, (ok and msg .. " | " or "") .. "Usage: /time <set|add|remove> <mm:ss> (e.g. /time set 12:30, /time add 2:00)")
            return
        end
        local sub = Core.Trim(args[1]):lower()
        if sub == "set" or sub == "add" or sub == "remove" or sub == "sub" or sub == "rem" then
            local normOp = (sub == "sub" or sub == "rem") and "remove" or sub
            if #args < 2 then
                ctx.Whisper(senderCtx, string.format("Usage: /time %s <mm:ss> (e.g. /time %s 2:00)", normOp, normOp))
                return
            end
            local ok, msg = MatchControl.SetOrAddMatchTime(ctx, normOp, args[2])
            if ok then ctx.Broadcast(msg) else ctx.Whisper(senderCtx, msg) end
            return
        end
        -- Convenience shorthand: `/time 12:30` -> `/time set 12:30`
        local ok, msg = MatchControl.SetOrAddMatchTime(ctx, "set", args[1])
        if ok then ctx.Broadcast(msg) else ctx.Whisper(senderCtx, msg) end
    end, {
        perm = "admin",
        usage = "/time <set|add|remove> <mm:ss>",
        desc = "Set, add, or remove match time in mm:ss (e.g. /time set 12:30, /time add 2:00)",
        module = "match_control",
    })

    -- /pause
    ctx.RegisterCommand("pause", function(_, senderCtx)
        local ok, msg = MatchControl.SetMatchPaused(ctx, true, false)
        if ok then ctx.Broadcast(msg) else ctx.Whisper(senderCtx, msg) end
    end, {
        perm = "admin",
        usage = "/pause",
        desc = "Pause the active match (time & timer)",
        module = "match_control",
    })

    -- /unpause
    ctx.RegisterCommand("unpause", function(_, senderCtx)
        local ok, msg = MatchControl.SetMatchPaused(ctx, false, false)
        if ok then ctx.Broadcast(msg) else ctx.Whisper(senderCtx, msg) end
    end, {
        perm = "admin",
        usage = "/unpause",
        desc = "Resume a paused match",
        module = "match_control",
    })

    -- /timeleft (/tl)
    ctx.RegisterCommand("timeleft", function(_, senderCtx)
        local _, msg = MatchControl.ReadTimeLeft(ctx, true)
        ctx.Whisper(senderCtx, msg)
    end, {
        perm = "public",
        aliases = { "tl" },
        usage = "/timeleft",
        desc = "Show remaining match time",
        module = "match_control",
    })

    -- /balance [auto <on|off>] (/bal)
    ctx.RegisterCommand("balance", function(args, senderCtx)
        if args[1] and Core.Trim(args[1]):lower() == "auto" then
            local mode = args[2] and Core.Trim(args[2]):lower() or ""
            ctx.config.team = ctx.config.team or {}
            if mode == "on" or mode == "true" or mode == "1" then
                ctx.config.team.auto_balance = true
            elseif mode == "off" or mode == "false" or mode == "0" then
                ctx.config.team.auto_balance = false
            else
                local cur = ctx.config.team.auto_balance == true
                ctx.Whisper(senderCtx, string.format("Auto-balance is currently %s. Usage: /balance auto <on|off>",
                    cur and "ON" or "OFF"))
                return
            end
            ctx.SaveConfig()
            ctx.Broadcast("Auto-balance set to " .. (ctx.config.team.auto_balance and "ON." or "OFF."))
            return
        end

        local ok, msg = MatchControl.BalanceTeams(ctx)
        if ok then ctx.Broadcast(msg) else ctx.Whisper(senderCtx, msg) end
    end, {
        perm = "admin",
        aliases = { "bal" },
        usage = "/balance [auto <on|off>]",
        desc = "Balance Team 1 & Team 2 or toggle auto-balance",
        module = "match_control",
    })

    -- /shuffle (/scramble)
    ctx.RegisterCommand("shuffle", function(_, senderCtx)
        local ok, msg = MatchControl.ShuffleTeams(ctx)
        if ok then ctx.Broadcast(msg) else ctx.Whisper(senderCtx, msg) end
    end, {
        perm = "admin",
        aliases = { "scramble" },
        usage = "/shuffle",
        desc = "Randomize teams across all active players",
        module = "match_control",
    })

    -- /team <#id|name> <1|2|spec>
    ctx.RegisterCommand("team", function(args, senderCtx)
        if #args < 2 then
            ctx.Whisper(senderCtx, "Usage: /team <#id|name> <1|2|spec>")
            return
        end
        local teamTok = args[#args]
        local q = Core.Trim(table.concat(args, " ", 1, #args - 1))
        local target, err = ResolveTarget(ctx, q)
        if not target then
            ctx.Whisper(senderCtx, err)
            return
        end
        local ok, msg = MatchControl.SetPlayerTeamCommand(ctx, target, teamTok)
        if ok then ctx.Broadcast(msg) else ctx.Whisper(senderCtx, msg) end
    end, {
        perm = "admin",
        usage = "/team <#id|name> <1|2|spec>",
        desc = "Move a player to Team 1, Team 2, or Spectator",
        module = "match_control",
    })

    -- /swap <#id|A> <#id|B>
    ctx.RegisterCommand("swap", function(args, senderCtx)
        if #args < 2 then
            ctx.Whisper(senderCtx, "Usage: /swap <#id|playerA> <#id|playerB>")
            return
        end
        local pA, errA = ResolveTarget(ctx, args[1])
        if not pA then
            ctx.Whisper(senderCtx, "First player: " .. tostring(errA))
            return
        end
        local qB = Core.Trim(table.concat(args, " ", 2))
        local pB, errB = ResolveTarget(ctx, qB)
        if not pB then
            ctx.Whisper(senderCtx, "Second player: " .. tostring(errB))
            return
        end
        local ok, msg = MatchControl.SwapPlayers(ctx, pA, pB)
        if ok then ctx.Broadcast(msg) else ctx.Whisper(senderCtx, msg) end
    end, {
        perm = "admin",
        usage = "/swap <#id|A> <#id|B>",
        desc = "Swap teams of two players",
        module = "match_control",
    })

    -- /bot <set|add|remove|clear> [count] (unified primary bot command)
    ctx.RegisterCommand("bot", function(args, senderCtx)
        if #args < 1 then
            local _, _, spawner = ResolveBotControlObjects(ctx)
            local cur = Core.IsValidObj(spawner) and CountLiveBots(Core, spawner) or 0
            ctx.Whisper(senderCtx, string.format("Live bots: %d. Usage: /bot <set|add|remove|clear> [0-64]", cur))
            return
        end
        local sub = Core.Trim(args[1]):lower()
        if sub == "status" or sub == "count" or sub == "list" then
            local _, _, spawner = ResolveBotControlObjects(ctx)
            local cur = Core.IsValidObj(spawner) and CountLiveBots(Core, spawner) or 0
            ctx.Whisper(senderCtx, string.format("Live bots: %d. Usage: /bot <set|add|remove|clear> [0-64]", cur))
            return
        elseif sub == "clear" or sub == "off" or sub == "none" then
            local ok, msg = MatchControl.SetBotTargetCount(ctx, 0)
            if ok then ctx.Broadcast(msg) else ctx.Whisper(senderCtx, msg) end
            return
        elseif sub == "set" then
            if #args < 2 then
                ctx.Whisper(senderCtx, "Usage: /bot set <0-64>")
                return
            end
            local ok, msg = MatchControl.SetBotTargetCount(ctx, args[2])
            if ok then ctx.Broadcast(msg) else ctx.Whisper(senderCtx, msg) end
            return
        elseif sub == "add" or sub == "spawn" or sub == "+" then
            local n = args[2] and math.floor(tonumber(args[2]) or -1) or 1
            if n < 1 or n > 64 then
                ctx.Whisper(senderCtx, "Usage: /bot add [1-64]")
                return
            end
            local ok, msg = MatchControl.AdjustBotCount(ctx, n)
            if ok then ctx.Broadcast(msg) else ctx.Whisper(senderCtx, msg) end
            return
        elseif sub == "remove" or sub == "rem" or sub == "del" or sub == "rm" or sub == "-" then
            local n = args[2] and math.floor(tonumber(args[2]) or -1) or 1
            if n < 1 or n > 64 then
                ctx.Whisper(senderCtx, "Usage: /bot remove [1-64]")
                return
            end
            local ok, msg = MatchControl.AdjustBotCount(ctx, -n)
            if ok then ctx.Broadcast(msg) else ctx.Whisper(senderCtx, msg) end
            return
        end

        -- Shorthand: `/bot 8` -> `/bot set 8`
        local directNum = tonumber(sub)
        if directNum ~= nil then
            local ok, msg = MatchControl.SetBotTargetCount(ctx, directNum)
            if ok then ctx.Broadcast(msg) else ctx.Whisper(senderCtx, msg) end
            return
        end

        ctx.Whisper(senderCtx, "Usage: /bot <set|add|remove|clear> [0-64]")
    end, {
        perm = "admin",
        usage = "/bot <set|add|remove|clear> [count]",
        desc = "Manage bots live: /bot set <0-64>, /bot add [n], /bot remove [n], /bot clear",
        module = "match_control",
    })

    -- Legacy/alias bot commands (full 0-64 range, kept for convenience)
    ctx.RegisterCommand("spawnbots", function(args, senderCtx)
        if #args < 1 then
            local _, _, spawner = ResolveBotControlObjects(ctx)
            local cur = Core.IsValidObj(spawner) and CountLiveBots(Core, spawner) or 0
            ctx.Whisper(senderCtx, string.format("Live bots: %d. Usage: /bot set <0-64> (or /spawnbots <0-64>)", cur))
            return
        end
        local ok, msg = MatchControl.SetBotTargetCount(ctx, args[1])
        if ok then ctx.Broadcast(msg) else ctx.Whisper(senderCtx, msg) end
    end, {
        perm = "admin",
        usage = "/spawnbots <0-64>",
        desc = "Alias for /bot set <0-64>",
        module = "match_control",
        hide_in_remote_help = true,
    })

    ctx.RegisterCommand("addbot", function(args, senderCtx)
        local n = args[1] and math.floor(tonumber(args[1]) or -1) or 1
        if n < 1 or n > 64 then
            ctx.Whisper(senderCtx, "Usage: /bot add [1-64] (or /addbot [1-64])")
            return
        end
        local ok, msg = MatchControl.AdjustBotCount(ctx, n)
        if ok then ctx.Broadcast(msg) else ctx.Whisper(senderCtx, msg) end
    end, {
        perm = "admin",
        aliases = { "addbots", "botadd", "botsadd" },
        usage = "/addbot [1-64]",
        desc = "Alias for /bot add [1-64]",
        module = "match_control",
        hide_in_remote_help = true,
    })

    ctx.RegisterCommand("removebot", function(args, senderCtx)
        local n = args[1] and math.floor(tonumber(args[1]) or -1) or 1
        if n < 1 or n > 64 then
            ctx.Whisper(senderCtx, "Usage: /bot remove [1-64] (or /removebot [1-64])")
            return
        end
        local ok, msg = MatchControl.AdjustBotCount(ctx, -n)
        if ok then ctx.Broadcast(msg) else ctx.Whisper(senderCtx, msg) end
    end, {
        perm = "admin",
        aliases = { "removebots", "botremove", "botsremove" },
        usage = "/removebot [1-64]",
        desc = "Alias for /bot remove [1-64]",
        module = "match_control",
        hide_in_remote_help = true,
    })

    -- /kd [player] (/stats, /ratio)
    ctx.RegisterCommand("kd", function(args, senderCtx)
        if ctx.Engine:GetHostContext(false) ~= "match" then
            ctx.Whisper(senderCtx, "/kd is only available during a match.")
            return
        end
        local target = nil
        if #args >= 1 then
            local q = Core.Trim(table.concat(args, " "))
            local res, err = ResolveTarget(ctx, q)
            if not res then
                ctx.Whisper(senderCtx, err)
                return
            end
            target = res
        else
            target = ResolveSenderAsPlayer(ctx, senderCtx)
        end

        if not target or not Core.IsValidObj(target.ps) then
            ctx.Whisper(senderCtx, "Could not resolve target PlayerState for stats.")
            return
        end

        local s = MatchControl.GetPlayerStats(ctx, target)
        ctx.Whisper(senderCtx, string.format("%s: K/D/A %d/%d/%d (K/D: %.2f) | DMG: %d | Score: %d",
            tostring(target.name or "?"), s.kills, s.deaths, s.assists, s.ratio, s.damage, s.score))
    end, {
        perm = "public",
        aliases = { "stats", "ratio" },
        usage = "/kd [player]",
        desc = "Show live Kills, Deaths, Assists, K/D ratio, Damage & Score",
        module = "match_control",
    })
end

return MatchControl
