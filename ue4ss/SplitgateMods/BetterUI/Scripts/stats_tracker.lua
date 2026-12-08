-- ============================================================================
-- BetterUI Module: stats_tracker.lua
-- Decoupled, 100% O(1) in-match stat collector -> writes `local_stats.json`
--   - ZERO FindAllOf during active gameplay!
--   - Resolves GameState via cached LocalPlayerController -> GameplayStatics:GetGameState
--   - Combines:
--       1) LocalPS.ReplicatedStatsContainer (Damage, Score, KillsAndAssists)
--       2) HealthComponent.DeathInfo (Kills, Deaths, Headshots, Streaks,
--          Multikills, Kickoffs, Paybacks, Shutdowns, Flank/Portal kills)
--       3) GameState (GameVariant mode, MapData, RoundOutcomes / Placements)
-- ============================================================================

local StatsTracker = {}

local function EmptyBucket()
    return {
        matches_played = 0,
        wins = 0,
        losses = 0,
        draws = 0,
        time_played_seconds = 0,
        score = 0,
        damage = 0,
        kills = 0,
        deaths = 0,
        assists = 0,
        killstreaks = 0,
        kickoffs = 0,
        headshot_kills = 0,
        paybacks = 0,
        shutdowns = 0,
        multikill_double = 0,
        multikill_triple = 0,
        multikill_four_gone = 0,
        flank_kills = 0,
        kills_through = 0,
        portal_kills = 0,
    }
end

local function CreateDefaultStats(playerKey)
    return {
        version = 1,
        player_key = playerKey or "",
        updated_at = os.time(),
        totals = {
            overall = EmptyBucket(),
            by_category = {
                arena = EmptyBucket(),
                takedown = EmptyBucket(),
                royale = EmptyBucket(),
                other = EmptyBucket(),
            },
        },
        recent_matches = {},
    }
end

local function EnsureSchema(Core, data, playerKey)
    if type(data) ~= "table" then
        return CreateDefaultStats(playerKey)
    end
    data.version = data.version or 1
    if (not data.player_key or data.player_key == "") and playerKey and playerKey ~= "" then
        data.player_key = playerKey
    end
    data.totals = type(data.totals) == "table" and data.totals or {}
    local mergedOverall = Core.MergeDefaults(data.totals.overall or {}, EmptyBucket())
    data.totals.overall = mergedOverall
    data.totals.by_category = type(data.totals.by_category) == "table" and data.totals.by_category or {}
    for _, cat in ipairs({ "arena", "takedown", "royale", "other" }) do
        local mergedCat = Core.MergeDefaults(data.totals.by_category[cat] or {}, EmptyBucket())
        data.totals.by_category[cat] = mergedCat
    end
    if type(data.recent_matches) ~= "table" then
        data.recent_matches = {}
    end
    return data
end

local function AddMatchToBucket(bucket, m)
    bucket.matches_played = (bucket.matches_played or 0) + 1
    if m.outcome == "win" then
        bucket.wins = (bucket.wins or 0) + 1
    elseif m.outcome == "loss" then
        bucket.losses = (bucket.losses or 0) + 1
    else
        bucket.draws = (bucket.draws or 0) + 1
    end
    bucket.time_played_seconds = (bucket.time_played_seconds or 0) + (m.duration_sec or 0)
    bucket.score = (bucket.score or 0) + (m.score or 0)
    bucket.damage = (bucket.damage or 0) + (m.damage or 0)
    bucket.kills = (bucket.kills or 0) + (m.kills or 0)
    bucket.deaths = (bucket.deaths or 0) + (m.deaths or 0)
    bucket.assists = (bucket.assists or 0) + (m.assists or 0)
    bucket.killstreaks = (bucket.killstreaks or 0) + (m.killstreaks or 0)
    bucket.kickoffs = (bucket.kickoffs or 0) + (m.kickoffs or 0)
    bucket.headshot_kills = (bucket.headshot_kills or 0) + (m.headshot_kills or 0)
    bucket.paybacks = (bucket.paybacks or 0) + (m.paybacks or 0)
    bucket.shutdowns = (bucket.shutdowns or 0) + (m.shutdowns or 0)
    bucket.multikill_double = (bucket.multikill_double or 0) + (m.multikill_double or 0)
    bucket.multikill_triple = (bucket.multikill_triple or 0) + (m.multikill_triple or 0)
    bucket.multikill_four_gone = (bucket.multikill_four_gone or 0) + (m.multikill_four_gone or 0)
    bucket.flank_kills = (bucket.flank_kills or 0) + (m.flank_kills or 0)
    bucket.kills_through = (bucket.kills_through or 0) + (m.kills_through or 0)
    bucket.portal_kills = (bucket.portal_kills or 0) + (m.portal_kills or 0)
end

local function _readDeathState(di)
    return di.DeathState
end

local function _readPlayerTickInfo(ps)
    local psAddr = ps:GetAddress()
    local pawn = ps.PawnPrivate
    local tpIdx = nil
    local isDead = false
    if pawn and pawn:IsValid() then
        local repMove = pawn.RepMoveWithCharacterState
        if repMove ~= nil then
            local rawTp = repMove.TeleportMoveIndex
            if type(rawTp) == "number" then
                tpIdx = rawTp
            end
        end
        local hc = pawn.HealthComponent
        if hc and hc:IsValid() then
            local di = hc.DeathInfo
            if di ~= nil then
                local ds = di.DeathState
                if type(ds) == "number" and ds ~= 0 then
                    isDead = true
                end
            end
        end
    end
    return psAddr, pawn, tpIdx, isDead
end

function StatsTracker.New(opts)
    local self = {
        Core = opts.Core,
        Log = opts.Log or function() end,
        statsPath = opts.statsPath,
        onSaved = opts.onSaved,
        gsLib = nil,
        ascLib = nil,
        flowMgr = nil,
        match = nil,
        non_match_gs_addr = 0,
        lastSavedRevision = 0,
    }

    local function GetGameplayStatics()
        if self.Core.IsValidObj(self.gsLib) then return self.gsLib end
        local ok, lib = pcall(StaticFindObject, "/Script/Engine.Default__GameplayStatics")
        if ok and self.Core.IsValidObj(lib) then
            self.gsLib = lib
            return lib
        end
        return nil
    end

    local function GetAscLib()
        if self.Core.IsValidObj(self.ascLib) then return self.ascLib end
        local ok, lib = pcall(StaticFindObject, "/Script/GameplayAbilities.Default__AbilitySystemBlueprintLibrary")
        if ok and self.Core.IsValidObj(lib) then
            self.ascLib = lib
            return lib
        end
        return nil
    end

    local function ExtractPlayerStateFromActor(actor, depth)
        local Core = self.Core
        if not Core.IsValidObj(actor) or (depth or 0) > 4 then return nil end
        local okPS, isPS = pcall(function() return actor:IsA("/Script/Engine.PlayerState") end)
        if okPS and isPS then return actor end
        local ps = Core.SafeGet(actor, "PlayerState")
        if Core.IsValidObj(ps) then return ps end
        local inst = Core.SafeGet(actor, "Instigator")
        if Core.IsValidObj(inst) and inst ~= actor then
            local r = ExtractPlayerStateFromActor(inst, (depth or 0) + 1)
            if Core.IsValidObj(r) then return r end
        end
        local okO, owner = Core.SafeCall(actor, "GetOwner")
        if okO and Core.IsValidObj(owner) and owner ~= actor then
            local r = ExtractPlayerStateFromActor(owner, (depth or 0) + 1)
            if Core.IsValidObj(r) then return r end
        end
        return nil
    end

    local function ResolveKillerAndCause(pawn, victimPS)
        local Core = self.Core
        if not Core.IsValidObj(pawn) then return nil, false, false end
        local ascLib = GetAscLib()
        local hc = Core.SafeGet(pawn, "HealthComponent")
        local isHeadshot = false
        local isPortalCause = false
        local killerPS = nil

        if Core.IsValidObj(hc) then
            local di = Core.SafeGet(hc, "DeathInfo")
            if di ~= nil and Core.IsValidObj(ascLib) then
                local ch = nil
                pcall(function() ch = di.ContextHandle end)
                if ch ~= nil then
                    for _, fn in ipairs({
                        "EffectContextGetOriginalInstigatorActor",
                        "EffectContextGetInstigatorActor",
                        "EffectContextGetEffectCauser",
                    }) do
                        local okA, act = Core.SafeCall(ascLib, fn, ch)
                        if okA and Core.IsValidObj(act) then
                            local actLow = Core.GetObjFullName(act):lower()
                            if actLow:find("portal", 1, true) then
                                isPortalCause = true
                            end
                            if not Core.IsValidObj(killerPS) then
                                local kps = ExtractPlayerStateFromActor(act, 0)
                                if Core.IsValidObj(kps) and Core.GetAddress(kps) ~= Core.GetAddress(victimPS) then
                                    killerPS = kps
                                end
                            end
                        end
                    end
                    local okHR, hr = Core.SafeCall(ascLib, "EffectContextGetHitResult", ch)
                    if okHR and hr ~= nil then
                        local boneStr = Core.ToLuaString(Core.SafeGet(hr, "BoneName")):lower()
                        if boneStr:find("head", 1, true) then
                            isHeadshot = true
                        end
                    end
                end
            end
        end

        if not Core.IsValidObj(killerPS) then
            local okL, dmg = Core.SafeCall(pawn, "GetLastDamagedBy")
            if okL and Core.IsValidObj(dmg) then
                local kps = ExtractPlayerStateFromActor(dmg, 0)
                if Core.IsValidObj(kps) and Core.GetAddress(kps) ~= Core.GetAddress(victimPS) then
                    killerPS = kps
                end
            end
        end

        return killerPS, isHeadshot, isPortalCause
    end

    local function ClassifyModeAndMap(gs)
        local Core = self.Core
        local gv = Core.SafeGet(gs, "GameVariant")
        local gvFull = Core.IsValidObj(gv) and Core.GetObjFullName(gv) or ""
        local modeName = gvFull:match("%.([^%.]+)$") or gvFull:match("/([^/]+)$") or "Arena"
        modeName = modeName:gsub("^GV_", ""):gsub("_Default$", "")

        local low = gvFull:lower()
        local category = "arena"
        local isExcluded = false
        if low:find("practicerange", 1, true) or low:find("tutorial", 1, true) or low:find("race", 1, true) then
            isExcluded = true
        elseif low:find("takedown", 1, true) then
            category = "takedown"
        elseif low:find("royale", 1, true) or low:find("battleroyale", 1, true) then
            category = "royale"
        end

        local md = Core.SafeGet(gs, "MapData")
        local mdFull = Core.IsValidObj(md) and Core.GetObjFullName(md) or ""
        local mapName = mdFull:match("/MAP_([A-Za-z0-9_]+)/") or mdFull:match("MapData_([A-Za-z0-9_]+)") or "Unknown"

        return modeName, mapName, category, isExcluded
    end

    local function EvaluateSingleOutcome(expOut, localKey, localTeam)
        local Core = self.Core
        if not expOut then return nil end
        local winnersArr = Core.SafeGet(expOut, "Winners")
        if winnersArr == nil then return nil end
        local winners = Core.SnapshotTArray(winnersArr)
        if #winners == 0 then
            return "draw"
        end
        for _, part in ipairs(winners) do
            local wPS = Core.SafeGet(part, "Player")
            if Core.IsValidObj(wPS) and Core.GetAddress(wPS) == localKey then
                return "win"
            end
            local wTeam = Core.SafeGet(part, "TeamID")
            local wTid = wTeam and Core.SafeGet(wTeam, "TeamID") or nil
            if wTid ~= nil and wTid ~= 255 and localTeam ~= 255 and wTid == localTeam then
                return "win"
            end
        end
        return "loss"
    end

    local function DetermineOutcome(gs, localPS, matchState)
        local Core = self.Core
        local localKey = Core.IsValidObj(localPS) and Core.GetAddress(localPS) or matchState.local_ps_key
        local localTeam = Core.IsValidObj(localPS) and (Core.SafeGet(Core.SafeGet(localPS, "TeamID"), "TeamID") or 255) or matchState.local_team_id

        -- 1) Primary: inspect ALL RoundOutcomes across multi-round matches (e.g., 4-round Takedown)
        local oc = Core.IsValidObj(gs) and Core.SafeGet(gs, "RoundOutcomes") or nil
        local outcomesArr = oc and Core.SafeGet(oc, "Outcomes") or nil
        if outcomesArr ~= nil then
            local outcomes = Core.SnapshotTArray(outcomesArr)
            if #outcomes > 0 then
                local rWins, rLosses = 0, 0
                local lastRes = nil
                for _, outEntry in ipairs(outcomes) do
                    local expOut = Core.SafeGet(outEntry, "Outcome")
                    local res = EvaluateSingleOutcome(expOut, localKey, localTeam)
                    if res == "win" then
                        rWins = rWins + 1
                        lastRes = res
                    elseif res == "loss" then
                        rLosses = rLosses + 1
                        lastRes = res
                    elseif res == "draw" then
                        lastRes = lastRes or "draw"
                    end
                end
                if rWins > rLosses then return "win" end
                if rLosses > rWins then return "loss" end
                if lastRes then return lastRes end
            end
        end

        if matchState.cached_outcome then
            return matchState.cached_outcome
        end

        -- 2) Fallback: compare local/team score vs other players in PlayerArray
        if Core.IsValidObj(gs) then
            local pa = Core.SafeGet(gs, "PlayerArray")
            local players = pa and Core.SnapshotTArray(pa) or {}
            local bestOther = -1
            local localBest = matchState.score or 0
            local sawOther = false
            for _, ps in ipairs(players) do
                if Core.IsValidObj(ps) then
                    local psKey = Core.GetAddress(ps)
                    local tid = Core.SafeGet(Core.SafeGet(ps, "TeamID"), "TeamID") or 255
                    local sc = tonumber(Core.SafeGet(ps, "Score")) or 0
                    local rsc = Core.SafeGet(ps, "ReplicatedStatsContainer")
                    local itemsArr = rsc and Core.SafeGet(rsc, "Items") or nil
                    if itemsArr and Core.GetArrayNum(itemsArr) > 0 then
                        for _, it in ipairs(Core.SnapshotTArray(itemsArr)) do
                            local tag = Core.SafeGet(it, "ID")
                            if tag and Core.ToLuaString(Core.SafeGet(tag, "TagName")) == "GameStats.Player.Score" then
                                sc = tonumber(Core.SafeGet(it, "Value")) or sc
                                break
                            end
                        end
                    end
                    if psKey == localKey then
                        localBest = math.max(localBest, sc)
                    elseif tid ~= 255 and localTeam ~= 255 and tid == localTeam then
                        -- teammate
                    else
                        sawOther = true
                        if sc > bestOther then bestOther = sc end
                    end
                end
            end
            if sawOther and bestOther >= 0 then
                if localBest > bestOther then return "win" end
                if localBest == bestOther then return "draw" end
                return "loss"
            end
        end

        return "draw"
    end

    local function ReadReplicatedStats(localPS, m)
        local Core = self.Core
        if not Core.IsValidObj(localPS) or not m then return end
        local rsc = Core.SafeGet(localPS, "ReplicatedStatsContainer")
        local itemsArr = rsc and Core.SafeGet(rsc, "Items") or nil
        if itemsArr ~= nil and Core.GetArrayNum(itemsArr) > 0 then
            for _, entry in ipairs(Core.SnapshotTArray(itemsArr)) do
                local tag = Core.SafeGet(entry, "ID")
                local tagName = tag and Core.ToLuaString(Core.SafeGet(tag, "TagName")) or ""
                local val = tonumber(Core.SafeGet(entry, "Value")) or 0
                if tagName == "GameStats.Player.Damage" then
                    m.damage = math.max(m.damage, val)
                elseif tagName == "GameStats.Player.Score" then
                    m.score = math.max(m.score, val)
                elseif tagName == "GameStats.Player.KillsAndAssists" then
                    m.kills_and_assists = math.max(m.kills_and_assists, val)
                end
            end
        end
    end

    local function FlushMatch(reason, gs, localPS)
        local m = self.match
        if not m or m.flushed or m.is_excluded then return end
        if self.Core.IsValidObj(localPS) then
            ReadReplicatedStats(localPS, m)
        end
        m.flushed = true

        local durationSec = math.max(1, math.floor((os.clock() - m.started_at) + 0.5))
        local hadActivity = (m.kills > 0) or (m.deaths > 0) or (m.score > 0) or (m.damage > 0) or (m.kills_and_assists > 0)
        if not hadActivity or durationSec < 15 then
            self.Log(string.format("Match skipped on %s (duration=%ds, no tracked activity).", tostring(reason), durationSec))
            return
        end

        local Core = self.Core
        m.assists = math.max(0, math.floor((m.kills_and_assists or 0) - (m.kills or 0)))
        local outcome = DetermineOutcome(gs, localPS, m)
        local spm = (m.score or 0) / math.max(1.0, durationSec / 60.0)
        spm = math.floor(spm * 100.0 + 0.5) / 100.0

        local record = {
            timestamp = os.time(),
            map = m.map,
            mode = m.mode,
            category = m.category,
            duration_sec = durationSec,
            score = math.floor((m.score or 0) + 0.5),
            spm = spm,
            damage = math.floor((m.damage or 0) + 0.5),
            kills = m.kills or 0,
            deaths = m.deaths or 0,
            assists = m.assists or 0,
            killstreaks = m.killstreaks or 0,
            kickoffs = m.kickoffs or 0,
            headshot_kills = m.headshot_kills or 0,
            paybacks = m.paybacks or 0,
            shutdowns = m.shutdowns or 0,
            multikill_double = m.multikill_double or 0,
            multikill_triple = m.multikill_triple or 0,
            multikill_four_gone = m.multikill_four_gone or 0,
            flank_kills = m.flank_kills or 0,
            kills_through = m.kills_through or 0,
            portal_kills = m.portal_kills or 0,
            outcome = outcome,
        }

        local raw = Core.ReadJsonFile(self.statsPath)
        local stats = EnsureSchema(Core, raw, m.player_key)
        stats.updated_at = os.time()
        AddMatchToBucket(stats.totals.overall, record)
        local catBucket = stats.totals.by_category[m.category] or stats.totals.by_category.other
        AddMatchToBucket(catBucket, record)

        stats.recent_matches[#stats.recent_matches + 1] = record
        while #stats.recent_matches > 20 do
            table.remove(stats.recent_matches, 1)
        end

        local okW, errW = Core.WriteJsonFile(self.statsPath, stats)
        if okW then
            self.lastSavedRevision = self.lastSavedRevision + 1
            self.Log(string.format("Saved match [%s | %s | %s]: K/D/A=%d/%d/%d DMG=%d Score=%d SPM=%.1f (%ds) -> local_stats.json",
                tostring(record.mode), tostring(record.map), tostring(record.outcome),
                record.kills, record.deaths, record.assists, record.damage, record.score, record.spm, record.duration_sec))
            if self.onSaved then
                pcall(self.onSaved, stats)
            end
        else
            self.Log("ERROR saving local_stats.json: " .. tostring(errW))
        end
    end

    function self:LoadStats(playerKey)
        local raw = self.Core.ReadJsonFile(self.statsPath)
        return EnsureSchema(self.Core, raw, playerKey)
    end

    function self:EnsureInitialized(playerKey)
        local raw = self.Core.ReadJsonFile(self.statsPath)
        if type(raw) == "table" and type(raw.totals) == "table" then
            if (not raw.player_key or raw.player_key == "") and playerKey and playerKey ~= "" then
                raw.player_key = playerKey
                self.Core.WriteJsonFile(self.statsPath, EnsureSchema(self.Core, raw, playerKey))
            end
            return false, EnsureSchema(self.Core, raw, playerKey)
        end
        local fresh = CreateDefaultStats(playerKey)
        local okW = self.Core.WriteJsonFile(self.statsPath, fresh)
        if okW then
            self.lastSavedRevision = self.lastSavedRevision + 1
            self.Log("Created initial local_stats.json with zeroed baseline stats.")
        end
        return okW == true, fresh
    end

    function self:ResetStats(playerKey)
        local fresh = CreateDefaultStats(playerKey)
        local okW, errW = self.Core.WriteJsonFile(self.statsPath, fresh)
        if okW then
            self.lastSavedRevision = self.lastSavedRevision + 1
            self.Log("Reset local_stats.json cleanly.")
            if self.onSaved then
                pcall(self.onSaved, fresh)
            end
        else
            self.Log("ERROR resetting local_stats.json: " .. tostring(errW))
        end
        return okW == true, fresh
    end

    function self:GetLiveMatchSummary()
        local m = self.match
        if not m then return nil end
        local durationSec = math.max(0, math.floor((os.clock() - (m.started_at or os.clock())) + 0.5))
        local assists = math.max(0, math.floor((m.kills_and_assists or 0) - (m.kills or 0)))
        return {
            mode = m.mode,
            map = m.map,
            category = m.category,
            is_excluded = m.is_excluded,
            flushed = m.flushed,
            duration_sec = durationSec,
            score = math.floor((m.score or 0) + 0.5),
            damage = math.floor((m.damage or 0) + 0.5),
            kills_and_assists = m.kills_and_assists or 0,
            kills = m.kills or 0,
            deaths = m.deaths or 0,
            assists = assists,
            killstreaks = m.killstreaks or 0,
            kickoffs = m.kickoffs or 0,
            headshot_kills = m.headshot_kills or 0,
            paybacks = m.paybacks or 0,
            shutdowns = m.shutdowns or 0,
            multikill_double = m.multikill_double or 0,
            multikill_triple = m.multikill_triple or 0,
            multikill_four_gone = m.multikill_four_gone or 0,
            flank_kills = m.flank_kills or 0,
            portal_kills = m.portal_kills or 0,
        }
    end

    function self:Tick(inFrontEnd)
        local Core = self.Core
        if inFrontEnd then
            if self.match and not self.match.flushed then
                FlushMatch("returned_to_frontend", nil, nil)
            end
            self.match = nil
            return
        end

        local pc = Core.GetLocalPlayerController(false, self.Log)
        if not Core.IsValidObj(pc) then return end

        local gsLib = GetGameplayStatics()
        local gs = nil
        if Core.IsValidObj(gsLib) then
            local okG, fg = Core.SafeCall(gsLib, "GetGameState", pc)
            if okG and Core.IsValidObj(fg) then gs = fg end
        end
        if not Core.IsValidObj(gs) then return end

        local gsAddr = Core.GetAddress(gs)
        if gsAddr == self.non_match_gs_addr then
            return
        end
        if not self.match or self.match.gs_addr ~= gsAddr then
            local gsFull = Core.GetObjFullName(gs)
            if gsFull:find("MainMenuGameState", 1, true) then
                self.non_match_gs_addr = gsAddr
                if self.match and not self.match.flushed then
                    local flushPs = Core.SafeGet(pc, "PlayerState")
                    FlushMatch("mainmenu_gs", gs, flushPs)
                end
                self.match = nil
                return
            end
        end

        local localPS = Core.SafeGet(pc, "PlayerState")
        if not Core.IsValidObj(localPS) then return end

        if not self.match or self.match.gs_addr ~= gsAddr then
            if self.match and not self.match.flushed then
                FlushMatch("match_switched", nil, nil)
            end
            local modeName, mapName, category, isExcluded = ClassifyModeAndMap(gs)
            self.match = {
                gs_addr = gsAddr,
                started_at = os.clock(),
                last_stats_read_at = -10.0,
                mode = modeName,
                map = mapName,
                category = category,
                is_excluded = isExcluded,
                flushed = false,
                local_ps_key = Core.GetAddress(localPS),
                player_key = Core.GetStablePlayerKey(localPS),
                local_team_id = Core.SafeGet(Core.SafeGet(localPS, "TeamID"), "TeamID") or 255,
                score = 0,
                damage = 0,
                kills_and_assists = 0,
                kills = 0,
                deaths = 0,
                assists = 0,
                killstreaks = 0,
                kickoffs = 0,
                headshot_kills = 0,
                paybacks = 0,
                shutdowns = 0,
                multikill_double = 0,
                multikill_triple = 0,
                multikill_four_gone = 0,
                flank_kills = 0,
                kills_through = 0,
                portal_kills = 0,
                current_streak = 0,
                had_any_kill = false,
                last_kill_time = -10.0,
                multikill_chain = 0,
                tracked_dead = {},
                streaks = {},
                killed_by = {},
                last_tp_idx = {},
                last_tp_time = {},
            }
            if not isExcluded then
                self.Log(string.format("Match tracking started: %s on %s (category=%s)", modeName, mapName, category))
            end
        end

        local m = self.match
        if not m or m.flushed or m.is_excluded then return end

        local now = os.clock()
        m.local_ps_key = Core.GetAddress(localPS)
        m.local_team_id = Core.SafeGet(Core.SafeGet(localPS, "TeamID"), "TeamID") or m.local_team_id

        -- 1) Read authoritative LocalPS.ReplicatedStatsContainer every 3.0s (always forced in FlushMatch)
        if (now - (m.last_stats_read_at or -10.0)) >= 3.0 then
            m.last_stats_read_at = now
            ReadReplicatedStats(localPS, m)
        end

        -- 2) Track Kills / Deaths / Headshots / Streaks / Multikills / Portal Kills via DeathInfo (bundled pcall)
        local pa = Core.SafeGet(gs, "PlayerArray")
        if pa ~= nil and Core.GetArrayNum(pa) > 0 then
            for _, ps in ipairs(Core.SnapshotTArray(pa)) do
                if Core.IsValidObj(ps) then
                    local okInfo, psKey, pawn, tpIdx, isDeadNow = pcall(_readPlayerTickInfo, ps)
                    if okInfo and psKey and psKey ~= 0 then
                        if type(tpIdx) == "number" then
                            if m.last_tp_idx[psKey] ~= nil and m.last_tp_idx[psKey] ~= tpIdx then
                                m.last_tp_time[psKey] = now
                            end
                            m.last_tp_idx[psKey] = tpIdx
                        end

                    local wasDead = m.tracked_dead[psKey] == true
                    m.tracked_dead[psKey] = isDeadNow

                    if isDeadNow and not wasDead then
                        local victimPrevStreak = m.streaks[psKey] or 0
                        m.streaks[psKey] = 0

                        local killerPS, isHeadshot, isPortalCause = ResolveKillerAndCause(pawn, ps)
                        local killerKey = Core.IsValidObj(killerPS) and Core.GetAddress(killerPS) or nil

                        if killerKey then
                            m.streaks[killerKey] = (m.streaks[killerKey] or 0) + 1
                        end

                        if psKey == m.local_ps_key then
                            m.deaths = m.deaths + 1
                            m.current_streak = 0
                            m.multikill_chain = 0
                            if killerKey and killerKey ~= m.local_ps_key then
                                m.killed_by[killerKey] = (m.killed_by[killerKey] or 0) + 1
                            end
                        elseif killerKey == m.local_ps_key then
                            m.kills = m.kills + 1
                            if not m.had_any_kill then
                                m.kickoffs = m.kickoffs + 1
                            end
                            m.current_streak = m.current_streak + 1
                            if m.current_streak == 3 or (m.current_streak > 3 and (m.current_streak % 5) == 0) then
                                m.killstreaks = m.killstreaks + 1
                            end
                            if victimPrevStreak >= 3 then
                                m.shutdowns = m.shutdowns + 1
                            end
                            if (m.killed_by[psKey] or 0) > 0 then
                                m.paybacks = m.paybacks + 1
                                m.killed_by[psKey] = 0
                            end
                            if (now - m.last_kill_time) <= 4.0 then
                                m.multikill_chain = m.multikill_chain + 1
                            else
                                m.multikill_chain = 1
                            end
                            m.last_kill_time = now
                            if m.multikill_chain == 2 then
                                m.multikill_double = m.multikill_double + 1
                            elseif m.multikill_chain == 3 then
                                m.multikill_triple = m.multikill_triple + 1
                            elseif m.multikill_chain == 4 then
                                m.multikill_four_gone = m.multikill_four_gone + 1
                            end
                            if isHeadshot then
                                m.headshot_kills = m.headshot_kills + 1
                            end
                            local localTpAge = now - (m.last_tp_time[m.local_ps_key] or -99)
                            local victimTpAge = now - (m.last_tp_time[psKey] or -99)
                            if localTpAge <= 3.5 then
                                m.flank_kills = m.flank_kills + 1
                            end
                            if isPortalCause or victimTpAge <= 2.5 or localTpAge <= 2.5 then
                                m.portal_kills = m.portal_kills + 1
                            end
                        end

                        m.had_any_kill = true
                    end
                    end
                end
            end
        end

        -- 3) Cache multi-round outcomes & detect true MATCH end (NOT Round 1 end!)
        local oc = Core.SafeGet(gs, "RoundOutcomes")
        local outcomesArr = oc and Core.SafeGet(oc, "Outcomes") or nil
        if outcomesArr ~= nil then
            local cnt = Core.GetArrayNum(outcomesArr)
            if cnt and cnt > (m.last_outcome_count or 0) then
                m.last_outcome_count = cnt
                m.cached_outcome = DetermineOutcome(gs, localPS, m)
                local snapOut = Core.SnapshotTArray(outcomesArr)
                local lastOut = snapOut[#snapOut]
                local expOut = lastOut and Core.SafeGet(lastOut, "Outcome") or nil
                local tagObj = expOut and Core.SafeGet(expOut, "Tag") or nil
                local oTag = tagObj and Core.ToLuaString(Core.SafeGet(tagObj, "TagName")):lower() or ""
                self.Log(string.format("Round outcome #%d recorded (tag='%s', runningOutcome='%s') - continuing match tracking.",
                    cnt, oTag, tostring(m.cached_outcome)))
                if oTag:find("match", 1, true) and not oTag:find("round", 1, true) then
                    FlushMatch("match_outcome_tag", gs, localPS)
                    return
                end
            end
        end

        -- 4) Detect true Match End via CurrentExperienceBlock (PostGame / EndOfMatch) or ScoreMVPComponent
        local expTagObj = Core.SafeGet(gs, "CurrentExperienceBlock")
        local expTag = expTagObj and Core.ToLuaString(Core.SafeGet(expTagObj, "TagName")):lower() or ""
        if expTag:find("postgame", 1, true) or expTag:find("endofmatch", 1, true)
            or expTag:find("gameover", 1, true) or expTag:find("matchover", 1, true)
        then
            FlushMatch("postgame_phase", gs, localPS)
            return
        end

        if m.mvp_comp == nil then
            m.mvp_comp = false
            local mvpClass = StaticFindObject("/Script/GameFramework1047.GF1047ScoreMVPComponent")
            if Core.IsValidObj(mvpClass) then
                local okM, comp = Core.SafeCall(gs, "GetComponentByClass", mvpClass)
                if okM and Core.IsValidObj(comp) then
                    m.mvp_comp = comp
                end
            end
        end
        if Core.IsValidObj(m.mvp_comp) and Core.IsValidObj(Core.SafeGet(m.mvp_comp, "MVPSelectedPlayerState")) then
            FlushMatch("mvp_selected", gs, localPS)
        end
    end

    return self
end

return StatsTracker
