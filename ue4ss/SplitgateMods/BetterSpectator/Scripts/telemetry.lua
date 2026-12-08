-- ============================================================================
-- BetterSpectator v2 Module: telemetry.lua
-- Optional OBS / Broadcast Live Telemetry Exporter (DISABLED BY DEFAULT!)
--
-- Writes a compact JSON snapshot to:
--   `SplitgateMods/BetterSpectator/_live/match_state.json`
-- ONLY when `config.obs_export.enabled == true` AND actively spectating AND
-- (when `only_on_change == true`) the serialized match state actually changed.
--
-- Performance:
--   - 0 disk I/O and 0 allocations when `obs_export.enabled == false` or idle
--   - Strictly O(1) cached GameState / MatchStatusVM / RoundTimerComponent reads
--     (ZERO FindAllOf!)
-- ============================================================================

local Telemetry = {}

local CachedRoundTimerClass = nil

local function GetRoundTimerClass(Core)
    if Core.IsValidObj(CachedRoundTimerClass) then return CachedRoundTimerClass end
    local ok, cls = pcall(StaticFindObject, "/Script/GameFramework1047.GF1047RoundTimerComponent")
    if ok and Core.IsValidObj(cls) then
        CachedRoundTimerClass = cls
        return cls
    end
    return nil
end

local function ReadRemainingTimerSecondsO1(ctx)
    local Core = ctx.Core
    local gs = ctx.Engine:GetGameState(false)
    if not Core.IsValidObj(gs) then return nil end

    local rtCls = GetRoundTimerClass(Core)
    if Core.IsValidObj(rtCls) then
        local okC, comp = Core.SafeCall(gs, "GetComponentByClass", rtCls)
        if okC and Core.IsValidObj(comp) then
            local td = Core.SafeGet(comp, "TimerData")
            if td ~= nil then
                local endTime = tonumber(Core.SafeGet(td, "EndTime"))
                if endTime and endTime > 0 then
                    local okT, curT = Core.SafeCall(comp, "GetCurrentTime")
                    if not (okT and type(curT) == "number") then
                        local okS, srvT = Core.SafeCall(gs, "GetServerWorldTimeSeconds")
                        if okS and type(srvT) == "number" then curT = srvT end
                    end
                    if type(curT) == "number" then
                        return math.max(0, math.floor((endTime - curT) + 0.5))
                    end
                end
            end
        end
    end

    local rem = Core.SafeGet(gs, "RemainingTime")
    if type(rem) == "number" and rem >= 0 then
        return math.floor(rem + 0.5)
    end
    return nil
end

local function ReadTeamScoresO1(ctx)
    local Core = ctx.Core
    local scores = {}
    local uiCache = ctx.Slots.CollectSceneWidgetsO1(ctx, false)
    if uiCache and Core.IsValidObj(uiCache.match_status_vm) then
        local tArr = Core.SafeGet(uiCache.match_status_vm, "TeamVMs")
        if tArr then
            for idx, tvm in ipairs(Core.SnapshotTArray(tArr)) do
                if Core.IsValidObj(tvm) then
                    local tid = ctx.Slots.GetPlayerTeamId(Core, tvm)
                    local gsScore = tonumber(Core.SafeGet(tvm, "GameScore")) or 0
                    local rdScore = tonumber(Core.SafeGet(tvm, "RoundScore")) or 0
                    local aliveCnt = tonumber(Core.SafeGet(tvm, "AlivePlayerCount")) or 0
                    scores[#scores + 1] = {
                        team_index = idx,
                        team_id = tid,
                        game_score = gsScore,
                        round_score = rdScore,
                        alive = aliveCnt,
                    }
                end
            end
        end
    end
    return scores
end

local function EnsureTelemetryState(ctx)
    if not ctx.state.telemetry then
        ctx.state.telemetry = {
            last_tick_clock = 0.0,
            last_write_clock = 0.0,
            last_payload = "",
            writes = 0,
            path = ctx.mod_dir .. "_live/match_state.json",
        }
    end
    return ctx.state.telemetry
end

function Telemetry.Reset(ctx)
    local t = EnsureTelemetryState(ctx)
    t.last_payload = ""
    t.last_tick_clock = 0.0
end

function Telemetry.Tick(ctx)
    local obsCfg = ctx.config and ctx.config.obs_export
    if type(obsCfg) ~= "table" or obsCfg.enabled ~= true then
        return false
    end
    if not ctx.state.is_spectating then
        return false
    end

    local t = EnsureTelemetryState(ctx)
    local now = os.clock()
    local intervalSec = math.max(0.2, (tonumber(obsCfg.interval_ms) or 500) / 1000.0)
    if (now - (t.last_tick_clock or 0.0)) < intervalSec then
        return false
    end
    t.last_tick_clock = now

    local Core = ctx.Core
    local mapKey, mapDisplay = ctx.Camera.ResolveMapKey(ctx)
    local timerSec = ReadRemainingTimerSecondsO1(ctx)
    local teamScores = ReadTeamScoresO1(ctx)
    local carriers = (ctx.state.director and ctx.state.director.objective_carriers) or {}

    local roster = {}
    local spectated = nil
    local lockedAddr = ctx.state.locked_ps_addr or ""

    for _, entry in ipairs(ctx.Slots.GetOrderedSlots(ctx)) do
        local st = ctx.Director and ctx.Director.GetPlayerStats(ctx, entry.ps_addr) or {}
        local objInfo = carriers[entry.ps_addr]
        local row = {
            slot_index = entry.slot,
            slot_label = entry.slot_label,
            name = entry.base_name,
            team = entry.team_bucket,
            team_raw = entry.team_raw,
            team_label = entry.team_label,
            alive = entry.is_alive == true,
            is_bot = entry.is_bot == true,
            kills = st.kills or 0,
            deaths = st.deaths or 0,
            assists = st.assists or 0,
            score = math.floor((st.score or 0) + 0.5),
            killstreak = st.streak or 0,
            hp = type(entry.hp) == "number" and math.floor(entry.hp + 0.5) or 0,
            max_hp = type(entry.max_hp) == "number" and math.floor(entry.max_hp + 0.5) or 100,
            shield = type(entry.shield) == "number" and math.floor(entry.shield + 0.5) or 0,
            has_objective = (objInfo ~= nil),
            objective_label = objInfo and objInfo.label or "",
        }
        roster[#roster + 1] = row
        if #lockedAddr > 0 and entry.ps_addr == lockedAddr then
            spectated = row
        end
    end

    local payloadTbl = {
        map_key = mapKey,
        map_name = mapDisplay,
        timer_remaining_sec = timerSec,
        camera_mode = ctx.Camera.GetCameraModeName(ctx),
        xray_enabled = ctx.state.xray_enabled == true,
        autodirector_enabled = ctx.state.autodirector_enabled == true,
        team_scores = teamScores,
        spectated = spectated,
        roster = roster,
    }

    local okEnc, encoded = pcall(Core.json.encode, payloadTbl, false)
    if not okEnc or type(encoded) ~= "string" then
        return false
    end

    if obsCfg.only_on_change ~= false and encoded == t.last_payload then
        return false
    end

    Core.EnsureDir(ctx.mod_dir .. "_live/")
    local okW = Core.WriteFile(t.path, encoded)
    if okW then
        t.last_payload = encoded
        t.last_write_clock = now
        t.writes = (t.writes or 0) + 1
        return true
    end
    return false
end

function Telemetry.BuildInspectSummary(ctx)
    local obsCfg = type(ctx.config.obs_export) == "table" and ctx.config.obs_export or {}
    local t = EnsureTelemetryState(ctx)
    return {
        enabled = obsCfg.enabled == true,
        interval_ms = tonumber(obsCfg.interval_ms) or 500,
        only_on_change = obsCfg.only_on_change ~= false,
        writes = t.writes or 0,
        last_write_clock = t.last_write_clock or 0.0,
        path = t.path,
    }
end

return Telemetry
