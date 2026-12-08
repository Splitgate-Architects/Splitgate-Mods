-- ============================================================================
-- BetterSpectator v2 Module: xray.lua
-- Wallhack / X-Ray team-colored outlines in Spectator Mode with ZERO leak!
--
-- Root-cause guarantees against post-spectator X-Ray persistence:
--   1) Hard spectator write guard: NEVER applies CustomDepth / cosmetic writes
--      unless `ctx.IsActivelySpectating()` is true AND `xray_enabled == true`.
--   2) Clean gameplay CDO baseline: reads `Default__GF1047PlayerTeamCosmeticComponent`
--      and `Default__GF1047TeamDataConfig` (Ally sv=1/tw=16, Enemy sv=2/tw=17,
--      TeamData[0..N]) so restoring after spectator exit NEVER writes back a
--      dirty spectator-mode through-walls stencil onto enemies!
--   3) Guaranteed `XRay.ForceRestoreAll(ctx, reason)` resets ALL tracked meshes/
--      cosmetics AND sweeps all currently live `PlayerArray` characters, while
--      preserving native teammate highlights during normal gameplay.
--   4) Bounded post-exit failsafe (`XRay.RunPostExitCleanupPass`) catches late-
--      respawning characters for ~5s after leaving Spectator Mode, then clears
--      `xray_dirty` back to O(1) idle.
--
-- Performance: Strictly O(1) pointer walks (ZERO FindAllOf calls!).
-- ============================================================================

local XRay = {}

local COSMETIC_MODE_ENEMIES_ONLY = 0
local COSMETIC_MODE_ALLIES_AND_ENEMIES = 2

local CachedTeamConfig = nil
local CachedCosmeticCDO = nil
local CachedCosmeticDefaults = nil
local CachedCosmeticCompClass = nil
local CachedMeshCompClass = nil
local CachedStencils = nil

local function IsTruthyFlag(v)
    return v == true or (type(v) == "number" and v ~= 0)
end

local function SafeSetBool(Core, obj, prop, val)
    local b = (val == true)
    if Core.SafeSet(obj, prop, b) then return true end
    return Core.SafeSet(obj, prop, b and 1 or 0)
end

local function ResolveTeamDataConfig(Core)
    if Core.IsValidObj(CachedTeamConfig) then return CachedTeamConfig end
    local ok, obj = pcall(StaticFindObject, "/Script/GameFramework1047.Default__GF1047TeamDataConfig")
    if ok and Core.IsValidObj(obj) then
        CachedTeamConfig = obj
        return obj
    end
    return nil
end

local function ResolveCosmeticCompClass(Core)
    if Core.IsValidObj(CachedCosmeticCompClass) then return CachedCosmeticCompClass end
    local ok, cls = pcall(StaticFindObject, "/Script/GameFramework1047.GF1047PlayerTeamCosmeticComponent")
    if ok and Core.IsValidObj(cls) then
        CachedCosmeticCompClass = cls
        return cls
    end
    return nil
end

local function ResolveCosmeticDefaults(Core)
    if CachedCosmeticDefaults then return CachedCosmeticDefaults end
    local defs = {
        CosmeticMode = COSMETIC_MODE_ENEMIES_ONLY,
        bShouldTick = true,
        ColoringRange = 10000.0,
        MaxAlliesForShowThroughWalls = 4,
        bShowThroughWallsWhenAllied = true,
        bShowThroughWallsWhenColored = false,
        bAlwaysRenderCustomDepth = false,
    }
    if not Core.IsValidObj(CachedCosmeticCDO) then
        local ok, obj = pcall(StaticFindObject, "/Script/GameFramework1047.Default__GF1047PlayerTeamCosmeticComponent")
        if ok and Core.IsValidObj(obj) then
            CachedCosmeticCDO = obj
        end
    end
    if Core.IsValidObj(CachedCosmeticCDO) then
        local cm = Core.SafeGet(CachedCosmeticCDO, "CosmeticMode")
        if type(cm) == "number" then defs.CosmeticMode = cm end
        local st = Core.SafeGet(CachedCosmeticCDO, "bShouldTick")
        if st ~= nil then defs.bShouldTick = IsTruthyFlag(st) end
        local cr = Core.SafeGet(CachedCosmeticCDO, "ColoringRange")
        if type(cr) == "number" and cr > 0 and cr < 40000.0 then defs.ColoringRange = cr end
        local ma = Core.SafeGet(CachedCosmeticCDO, "MaxAlliesForShowThroughWalls")
        if type(ma) == "number" and ma >= 0 and ma <= 16 then defs.MaxAlliesForShowThroughWalls = ma end
        local swa = Core.SafeGet(CachedCosmeticCDO, "bShowThroughWallsWhenAllied")
        if swa ~= nil then defs.bShowThroughWallsWhenAllied = IsTruthyFlag(swa) end
        local swc = Core.SafeGet(CachedCosmeticCDO, "bShowThroughWallsWhenColored")
        if swc ~= nil then defs.bShowThroughWallsWhenColored = IsTruthyFlag(swc) end
        local ard = Core.SafeGet(CachedCosmeticCDO, "bAlwaysRenderCustomDepth")
        if ard ~= nil then defs.bAlwaysRenderCustomDepth = IsTruthyFlag(ard) end
    end
    -- Hard guarantee: vanilla gameplay defaults must NEVER force colored/always through-walls!
    defs.bShowThroughWallsWhenColored = false
    defs.bAlwaysRenderCustomDepth = false
    CachedCosmeticDefaults = defs
    return defs
end

local function ResolveMeshCompClass(Core)
    if Core.IsValidObj(CachedMeshCompClass) then return CachedMeshCompClass end
    local ok, cls = pcall(StaticFindObject, "/Script/Engine.MeshComponent")
    if ok and Core.IsValidObj(cls) then
        CachedMeshCompClass = cls
        return cls
    end
    return nil
end

--- Reads Splitgate 2's native team StencilValue & ThroughWallsStencilValue entries once from UGF1047TeamDataConfig.
function XRay.ResolveStencilValues(ctx, forceRefresh)
    local Core = ctx.Core
    if CachedStencils and not forceRefresh then
        return CachedStencils
    end

    local result = {
        team1 = 18,
        team2 = 19,
        ally_sv = 1,
        ally_tw = 16,
        enemy_sv = 2,
        enemy_tw = 17,
        by_raw = {},
        through_walls_set = {
            [17] = true,
            [18] = true,
            [19] = true,
            [20] = true,
            [21] = true,
            [252] = true,
            [253] = true,
        },
        source = "fallback",
        raw_dump = {},
    }

    local cfg = ResolveTeamDataConfig(Core)
    if Core.IsValidObj(cfg) then
        local function ReadStencilPair(container)
            if container == nil then return nil, nil, "nil" end
            local tw = Core.SafeGet(container, "ThroughWallsStencilValue")
            local sv = Core.SafeGet(container, "StencilValue")
            local validTw = (type(tw) == "number" and tw > 0 and tw <= 255) and tw or nil
            local validSv = (type(sv) == "number" and sv > 0 and sv <= 255) and sv or nil
            return validSv, validTw, string.format("sv=%s,tw=%s", tostring(sv), tostring(tw))
        end

        local found1, found2 = nil, nil
        local tdArr = Core.SafeGet(cfg, "TeamData")
        if tdArr then
            local snap = Core.SnapshotTArray(tdArr)
            for idx, item in ipairs(snap) do
                local sv, tw, info = ReadStencilPair(item)
                local chosen = tw or sv
                if idx <= 8 or chosen then
                    result.raw_dump[#result.raw_dump + 1] = string.format("TeamData[%d](%s)", idx - 1, info)
                end
                if tw then
                    result.through_walls_set[tw] = true
                end
                if chosen then
                    result.by_raw[idx - 1] = chosen
                    if idx == 1 then found1 = chosen end
                    if idx == 2 then found2 = chosen end
                end
            end
        end

        local allySv, allyTw, allyInfo = ReadStencilPair(Core.SafeGet(cfg, "AllyData"))
        local enemySv, enemyTw, enemyInfo = ReadStencilPair(Core.SafeGet(cfg, "EnemyData"))
        result.raw_dump[#result.raw_dump + 1] = "Ally(" .. allyInfo .. ")"
        result.raw_dump[#result.raw_dump + 1] = "Enemy(" .. enemyInfo .. ")"

        if allySv then result.ally_sv = allySv end
        if allyTw then result.ally_tw = allyTw end
        if enemySv then result.enemy_sv = enemySv end
        if enemyTw then
            result.enemy_tw = enemyTw
            result.through_walls_set[enemyTw] = true
        end

        if found1 then
            result.team1 = found1
            result.source = "TeamData"
        elseif allyTw or allySv then
            result.team1 = allyTw or allySv
            result.source = "Ally/Enemy"
        end
        if found2 then
            result.team2 = found2
            result.source = "TeamData"
        elseif enemyTw or enemySv then
            result.team2 = enemyTw or enemySv
            if result.source == "fallback" then result.source = "Ally/Enemy" end
        end
    end

    local ov1 = tonumber(ctx.config.team1_stencil_value) or 0
    local ov2 = tonumber(ctx.config.team2_stencil_value) or 0
    if ov1 > 0 and ov1 <= 255 then
        result.team1 = math.floor(ov1)
        result.through_walls_set[result.team1] = true
        result.source = "config"
    end
    if ov2 > 0 and ov2 <= 255 then
        result.team2 = math.floor(ov2)
        result.through_walls_set[result.team2] = true
        result.source = "config"
    end

    if result.team1 == result.team2 then
        result.team2 = (result.team1 == 19) and 18 or 19
    end
    result.through_walls_set[result.team1] = true
    result.through_walls_set[result.team2] = true

    CachedStencils = result
    ctx.DebugLog(string.format("XRay stencils (%s): Team1=%d, Team2=%d, Ally=(%d/%d), Enemy=(%d/%d)",
        result.source, result.team1, result.team2, result.ally_sv, result.ally_tw, result.enemy_sv, result.enemy_tw))
    return result
end

function XRay.GetStencilForEntry(ctx, entry)
    local stencils = XRay.ResolveStencilValues(ctx, false)
    if entry.team_raw and stencils.by_raw[entry.team_raw] and entry.team_bucket and entry.team_bucket > 2 then
        return stencils.by_raw[entry.team_raw]
    end
    if entry.team_bucket == 2 then return stencils.team2 end
    if entry.team_bucket == 1 then return stencils.team1 end
    if entry.team_raw and stencils.by_raw[entry.team_raw] then
        return stencils.by_raw[entry.team_raw]
    end
    return stencils.team1
end

local function IsFirstPersonMesh(Core, char, meshComp)
    if not Core.IsValidObj(meshComp) then return true end
    local fpMesh = Core.IsValidObj(char) and Core.SafeGet(char, "FirstPersonMesh") or nil
    if Core.IsValidObj(fpMesh) and Core.GetAddressKey(fpMesh) == Core.GetAddressKey(meshComp) then
        return true
    end
    local full = Core.GetObjFullName(meshComp):lower()
    if full:find("firstperson", 1, true)
        or full:find("_fp_", 1, true)
        or full:find("weapon1p", 1, true)
        or full:find("1p_", 1, true)
    then
        return true
    end
    return false
end

--- Determines local player's current gameplay team ID (returns nil when spectating or unknown).
local function GetLocalGameplayTeamId(ctx)
    local Core = ctx.Core
    if ctx.state.is_spectating then return nil end
    local pc = ctx.GetLocalPC()
    if not Core.IsValidObj(pc) then return nil end
    local ps = Core.SafeGet(pc, "PlayerState")
    if not Core.IsValidObj(ps) then return nil end
    if IsTruthyFlag(Core.SafeGet(ps, "bIsSpectator")) or IsTruthyFlag(Core.SafeGet(ps, "bOnlySpectator")) then
        return nil
    end
    local myTeam = ctx.Slots.GetPlayerTeamId(Core, ps)
    local specTeamId = ctx.Slots.ResolveSpectatorTeamId(ctx)
    if myTeam >= 0 and myTeam ~= specTeamId then
        return myTeam
    end
    return nil
end

local function IsFriendlyTeam(localTeamId, targetTeamId)
    if type(localTeamId) ~= "number" or type(targetTeamId) ~= "number" then return false end
    return localTeamId >= 0 and targetTeamId >= 0 and localTeamId == targetTeamId
end

--- Restores a single mesh component cleanly.
--- When `forceCleanGameplay == true` (exiting Spectator Mode into gameplay), never
--- restores a dirty spectator-mode through-walls stencil onto enemies while keeping
--- native teammate highlights intact!
local function RestoreMeshClean(ctx, meshComp, tracked, stencils, isAlly, forceCleanGameplay)
    local Core = ctx.Core
    if not Core.IsValidObj(meshComp) or Core.IsCDO(meshComp) then return false end

    local curRender = IsTruthyFlag(Core.SafeGet(meshComp, "bRenderCustomDepth"))
    local curStencil = Core.SafeGet(meshComp, "CustomDepthStencilValue")
    local twSet = stencils and stencils.through_walls_set or {}
    local isDirtyThroughWalls = (type(curStencil) == "number" and twSet[curStencil] == true)
    local changed = false

    local desiredRender = false
    local desiredStencil = 0

    if forceCleanGameplay then
        if isAlly then
            -- Preserve native teammate highlight (AllyData sv=1 / tw=16) if active; strip team-spectator 18..21!
            if isDirtyThroughWalls then
                desiredRender = false
                desiredStencil = 0
            elseif tracked and not (type(tracked.orig_stencil) == "number" and twSet[tracked.orig_stencil]) then
                desiredRender = tracked.orig_render == true
                desiredStencil = tracked.orig_stencil or 0
            else
                -- Leave native ally stencil untouched
                desiredRender = curRender
                desiredStencil = type(curStencil) == "number" and curStencil or 0
            end
        else
            -- Enemy or FFA or unknown: NEVER leave through-walls outline active in normal gameplay!
            desiredRender = false
            desiredStencil = 0
        end
    else
        -- Toggled X-Ray OFF while still in Spectator Mode: restore clean pre-XRay state,
        -- but still refuse to write back our own through-walls stencil if orig was dirty.
        if tracked then
            local origDirty = (type(tracked.orig_stencil) == "number" and twSet[tracked.orig_stencil] == true)
            if origDirty then
                desiredRender = false
                desiredStencil = 0
            else
                desiredRender = tracked.orig_render == true
                desiredStencil = tracked.orig_stencil or 0
            end
        else
            desiredRender = false
            desiredStencil = 0
        end
    end

    if curRender ~= desiredRender then
        if not Core.SafeCall(meshComp, "SetRenderCustomDepth", desiredRender) then
            SafeSetBool(Core, meshComp, "bRenderCustomDepth", desiredRender)
        end
        changed = true
    end
    if curStencil ~= desiredStencil then
        if not Core.SafeCall(meshComp, "SetCustomDepthStencilValue", desiredStencil) then
            Core.SafeSet(meshComp, "CustomDepthStencilValue", desiredStencil)
        end
        changed = true
    end

    if tracked then
        SafeSetBool(Core, meshComp, "bNeverDistanceCull", tracked.orig_never_cull == true)
        SafeSetBool(Core, meshComp, "bAllowCullDistanceVolume", tracked.orig_allow_cdv ~= false)
        Core.SafeCall(meshComp, "SetCullDistance", tracked.orig_ld_draw or 0.0)
        Core.SafeSet(meshComp, "LDMaxDrawDistance", tracked.orig_ld_draw or 0.0)
        Core.SafeSet(meshComp, "CachedMaxDrawDistance", tracked.orig_cached_draw or 0.0)
        local restoreBounds = (type(tracked.orig_bounds) == "number" and tracked.orig_bounds > 0 and tracked.orig_bounds <= 5.0)
            and tracked.orig_bounds or 1.0
        if not Core.SafeCall(meshComp, "SetBoundsScale", restoreBounds) then
            Core.SafeSet(meshComp, "BoundsScale", restoreBounds)
        end
    elseif forceCleanGameplay then
        -- Untracked late-spawned mesh that still carries inflated bounds/cull flags
        local curBounds = Core.SafeGet(meshComp, "BoundsScale")
        if type(curBounds) == "number" and curBounds > 5.0 then
            if not Core.SafeCall(meshComp, "SetBoundsScale", 1.0) then
                Core.SafeSet(meshComp, "BoundsScale", 1.0)
            end
            SafeSetBool(Core, meshComp, "bNeverDistanceCull", false)
            SafeSetBool(Core, meshComp, "bAllowCullDistanceVolume", true)
            changed = true
        end
    end

    return changed
end

local function RestoreCosmeticClean(ctx, comp, tracked, forceCleanGameplay)
    local Core = ctx.Core
    if not Core.IsValidObj(comp) or Core.IsCDO(comp) then return false end

    local defs = ResolveCosmeticDefaults(Core)
    local changed = false

    local targetMode = defs.CosmeticMode
    local targetTick = defs.bShouldTick
    local targetRange = defs.ColoringRange
    local targetMaxAllies = defs.MaxAlliesForShowThroughWalls
    local targetShowAllied = defs.bShowThroughWallsWhenAllied
    local targetShowColored = false
    local targetAlwaysDepth = false

    if tracked then
        if type(tracked.CosmeticMode) == "number" then
            -- Never restore AlliesAndEnemies(2) in gameplay if CDO is EnemiesOnly(0)
            if forceCleanGameplay and tracked.CosmeticMode == COSMETIC_MODE_ALLIES_AND_ENEMIES then
                targetMode = defs.CosmeticMode
            else
                targetMode = tracked.CosmeticMode
            end
        end
        if tracked.bShouldTick ~= nil then
            targetTick = tracked.bShouldTick == true
        end
        if type(tracked.ColoringRange) == "number" and tracked.ColoringRange > 0 and tracked.ColoringRange < 40000.0 then
            targetRange = tracked.ColoringRange
        end
        if type(tracked.MaxAlliesForShowThroughWalls) == "number" and tracked.MaxAlliesForShowThroughWalls >= 0 and tracked.MaxAlliesForShowThroughWalls <= 16 then
            targetMaxAllies = tracked.MaxAlliesForShowThroughWalls
        end
        if tracked.bShowThroughWallsWhenAllied ~= nil then
            targetShowAllied = tracked.bShowThroughWallsWhenAllied == true
        end
    end

    local curColored = IsTruthyFlag(Core.SafeGet(comp, "bShowThroughWallsWhenColored"))
    local curAlways = IsTruthyFlag(Core.SafeGet(comp, "bAlwaysRenderCustomDepth"))
    local curRange = Core.SafeGet(comp, "ColoringRange")
    local curMode = Core.SafeGet(comp, "CosmeticMode")

    if tracked or curColored or curAlways or (type(curRange) == "number" and curRange >= 40000.0) or curMode == COSMETIC_MODE_ALLIES_AND_ENEMIES then
        Core.SafeSet(comp, "CosmeticMode", targetMode)
        SafeSetBool(Core, comp, "bShouldTick", targetTick)
        Core.SafeSet(comp, "ColoringRange", targetRange)
        Core.SafeSet(comp, "MaxAlliesForShowThroughWalls", targetMaxAllies)
        SafeSetBool(Core, comp, "bShowThroughWallsWhenAllied", targetShowAllied)
        SafeSetBool(Core, comp, "bShowThroughWallsWhenColored", targetShowColored)
        SafeSetBool(Core, comp, "bAlwaysRenderCustomDepth", targetAlwaysDepth)
        -- Keep tick enabled if vanilla expects it so UE5 refreshes native enemy/ally materials cleanly
        Core.SafeCall(comp, "SetComponentTickEnabled", targetTick)
        changed = true
    end

    return changed
end

local function ApplyMeshCustomDepth(ctx, meshComp, enable, stencilValue, teamRaw)
    local Core = ctx.Core
    if not Core.IsValidObj(meshComp) or Core.IsCDO(meshComp) then return false end

    local addr = Core.GetAddressKey(meshComp)
    local tracked = ctx.state.xray_meshes[addr]
    local boundsScale = math.max(1.0, math.min(50.0, tonumber(ctx.config.xray_bounds_scale) or 15.0))

    if enable then
        -- Hard write guard: never apply X-Ray unless actively spectating & enabled
        if not ctx.state.is_spectating or not ctx.state.xray_enabled then return false end

        if not tracked then
            local origRender = IsTruthyFlag(Core.SafeGet(meshComp, "bRenderCustomDepth"))
            local origStencil = Core.SafeGet(meshComp, "CustomDepthStencilValue")
            local origBounds = Core.SafeGet(meshComp, "BoundsScale")
            local origLD = Core.SafeGet(meshComp, "LDMaxDrawDistance")
            local origCachedDD = Core.SafeGet(meshComp, "CachedMaxDrawDistance")
            local origNeverCull = IsTruthyFlag(Core.SafeGet(meshComp, "bNeverDistanceCull"))
            local origAllowCDV = IsTruthyFlag(Core.SafeGet(meshComp, "bAllowCullDistanceVolume"))
            tracked = {
                mesh = meshComp,
                orig_render = origRender,
                orig_stencil = type(origStencil) == "number" and origStencil or 0,
                orig_bounds = (type(origBounds) == "number" and origBounds > 0 and origBounds <= 5.0) and origBounds or 1.0,
                orig_ld_draw = type(origLD) == "number" and origLD or 0.0,
                orig_cached_draw = type(origCachedDD) == "number" and origCachedDD or 0.0,
                orig_never_cull = origNeverCull,
                orig_allow_cdv = origAllowCDV,
                target_stencil = stencilValue,
                team_raw = teamRaw,
            }
            ctx.state.xray_meshes[addr] = tracked
        end
        tracked.target_stencil = stencilValue
        tracked.team_raw = teamRaw
        ctx.state.xray_dirty = true

        local curRender = IsTruthyFlag(Core.SafeGet(meshComp, "bRenderCustomDepth"))
        local curStencil = Core.SafeGet(meshComp, "CustomDepthStencilValue")
        if not curRender then
            if not Core.SafeCall(meshComp, "SetRenderCustomDepth", true) then
                SafeSetBool(Core, meshComp, "bRenderCustomDepth", true)
            end
        end
        if curStencil ~= stencilValue then
            if not Core.SafeCall(meshComp, "SetCustomDepthStencilValue", stencilValue) then
                Core.SafeSet(meshComp, "CustomDepthStencilValue", stencilValue)
            end
        end

        if not tracked.cull_patched or tracked.applied_bounds_scale ~= boundsScale then
            tracked.cull_patched = true
            tracked.applied_bounds_scale = boundsScale
            SafeSetBool(Core, meshComp, "bNeverDistanceCull", true)
            SafeSetBool(Core, meshComp, "bAllowCullDistanceVolume", false)
            Core.SafeCall(meshComp, "SetCullDistance", 0.0)
            Core.SafeSet(meshComp, "LDMaxDrawDistance", 0.0)
            Core.SafeSet(meshComp, "CachedMaxDrawDistance", 0.0)
            if not Core.SafeCall(meshComp, "SetBoundsScale", boundsScale) then
                Core.SafeSet(meshComp, "BoundsScale", boundsScale)
            end
        end
        return true
    else
        if tracked then
            local stencils = XRay.ResolveStencilValues(ctx, false)
            local localTeam = GetLocalGameplayTeamId(ctx)
            local isAlly = IsFriendlyTeam(localTeam, tracked.team_raw)
            RestoreMeshClean(ctx, meshComp, tracked, stencils, isAlly, not ctx.state.is_spectating)
            ctx.state.xray_meshes[addr] = nil
        end
        return true
    end
end

local function ApplyCosmeticComponent(ctx, comp, enable, teamRaw)
    local Core = ctx.Core
    if not Core.IsValidObj(comp) or Core.IsCDO(comp) then return false end

    local addr = Core.GetAddressKey(comp)
    local tracked = ctx.state.xray_cosmetics[addr]

    if enable then
        if not ctx.state.is_spectating or not ctx.state.xray_enabled then return false end

        if not tracked then
            local defs = ResolveCosmeticDefaults(Core)
            local rawRange = Core.SafeGet(comp, "ColoringRange")
            local rawMaxAllies = Core.SafeGet(comp, "MaxAlliesForShowThroughWalls")
            tracked = {
                comp = comp,
                team_raw = teamRaw,
                CosmeticMode = Core.SafeGet(comp, "CosmeticMode"),
                bShouldTick = IsTruthyFlag(Core.SafeGet(comp, "bShouldTick")),
                ColoringRange = (type(rawRange) == "number" and rawRange > 0 and rawRange < 40000.0) and rawRange or defs.ColoringRange,
                MaxAlliesForShowThroughWalls = (type(rawMaxAllies) == "number" and rawMaxAllies >= 0 and rawMaxAllies <= 16) and rawMaxAllies or defs.MaxAlliesForShowThroughWalls,
                bShowThroughWallsWhenAllied = IsTruthyFlag(Core.SafeGet(comp, "bShowThroughWallsWhenAllied")),
                bShowThroughWallsWhenColored = false,
                bAlwaysRenderCustomDepth = false,
            }
            ctx.state.xray_cosmetics[addr] = tracked
        end
        tracked.team_raw = teamRaw
        ctx.state.xray_dirty = true

        local xrayRange = math.max(50000.0, tonumber(ctx.config.xray_range) or 1000000.0)
        if tracked.applied_range ~= xrayRange then
            tracked.applied_range = xrayRange
            Core.SafeSet(comp, "CosmeticMode", COSMETIC_MODE_ALLIES_AND_ENEMIES)
            SafeSetBool(Core, comp, "bShouldTick", true)
            Core.SafeSet(comp, "ColoringRange", xrayRange)
            Core.SafeSet(comp, "MaxAlliesForShowThroughWalls", 32)
            SafeSetBool(Core, comp, "bShowThroughWallsWhenAllied", true)
            SafeSetBool(Core, comp, "bShowThroughWallsWhenColored", true)
            SafeSetBool(Core, comp, "bAlwaysRenderCustomDepth", true)
            Core.SafeCall(comp, "SetComponentTickEnabled", true)
        end
        return true
    else
        if tracked then
            RestoreCosmeticClean(ctx, comp, tracked, not ctx.state.is_spectating)
            ctx.state.xray_cosmetics[addr] = nil
        end
        return true
    end
end

--- Collects ALL 3P meshes & UGF1047PlayerTeamCosmeticComponents from a character
--- and all of its child/attached skin actors via O(1) property walks (ZERO FindAllOf!).
local function CollectCharacterMeshesAndCosmetics(Core, char)
    local meshes = {}
    local cosmetics = {}
    local seenMesh = {}
    local seenCos = {}
    local seenActors = {}

    local cosCls = ResolveCosmeticCompClass(Core)
    local meshCls = ResolveMeshCompClass(Core)

    local function AddMesh(m)
        if not Core.IsValidObj(m) or Core.IsCDO(m) then return end
        if IsFirstPersonMesh(Core, char, m) then return end
        local k = Core.GetAddressKey(m)
        if not seenMesh[k] then
            seenMesh[k] = true
            meshes[#meshes + 1] = m
        end
    end

    local function InspectActor(actor, depth)
        if depth > 3 or not Core.IsValidObj(actor) or Core.IsCDO(actor) then return end
        local aKey = Core.GetAddressKey(actor)
        if seenActors[aKey] then return end
        seenActors[aKey] = true

        AddMesh(Core.SafeGet(actor, "Mesh"))

        if Core.IsValidObj(cosCls) then
            local okC, comp = Core.SafeCall(actor, "GetComponentByClass", cosCls)
            if okC and Core.IsValidObj(comp) then
                local cKey = Core.GetAddressKey(comp)
                if not seenCos[cKey] then
                    seenCos[cKey] = true
                    cosmetics[#cosmetics + 1] = comp
                end
            end
        end

        if Core.IsValidObj(meshCls) then
            local okM, compArr = Core.SafeCall(actor, "K2_GetComponentsByClass", meshCls)
            if okM and compArr then
                for _, mc in ipairs(Core.SnapshotTArray(compArr)) do
                    AddMesh(mc)
                end
            end
        end

        local children = Core.SafeGet(actor, "Children")
        if children then
            for _, child in ipairs(Core.SnapshotTArray(children)) do
                if Core.IsValidObj(child) then
                    InspectActor(child, depth + 1)
                end
            end
        end

        local attArr = Core.SafeGet(actor, "SpawnedAttachmentsWithoutTypes")
        if attArr then
            for _, att in ipairs(Core.SnapshotTArray(attArr)) do
                if Core.IsValidObj(att) then
                    InspectActor(att, depth + 1)
                end
            end
        end
    end

    InspectActor(char, 0)
    return meshes, cosmetics
end

--- Applies team-colored through-walls X-Ray outlines to all active cached characters.
--- Returns `(playerCount, meshCount, cosmeticCount)`.
function XRay.ApplyAll(ctx)
    local Core = ctx.Core
    local isSpecNow = ctx.IsActivelySpectating and ctx.IsActivelySpectating() or false
    if not isSpecNow or not ctx.state.is_spectating or not ctx.state.xray_enabled then
        XRay.ForceRestoreAll(ctx, "apply_guard")
        return 0, 0, 0
    end

    -- Skip the currently viewed 1P pawn so we don't outline the camera's own character in 1P
    local hideViewedPawnAddr = ""
    if not ctx.state.thirdperson_active then
        local pc = ctx.GetLocalPC()
        if Core.IsValidObj(pc) then
            local okVT, vt = Core.SafeCall(pc, "GetViewTarget")
            if okVT and Core.IsValidObj(vt) and ctx.Slots.IsCharacterPawn(Core, vt) then
                hideViewedPawnAddr = Core.GetAddressKey(vt)
            end
        end
    end

    local now = os.clock()
    ctx.state.xray_pawn_cache = ctx.state.xray_pawn_cache or {}
    local pawnCache = ctx.state.xray_pawn_cache

    local pCount, mCount, cCount = 0, 0, 0
    local activeEntries = ctx.state.active_players or {}
    for _, entry in ipairs(activeEntries) do
        local pawn = entry.pawn
        if not Core.IsValidObj(pawn) and Core.IsValidObj(entry.ps) then
            pawn = ctx.Slots.ResolvePawnForPS(Core, entry.ps)
            if ctx.Slots.IsCharacterPawn(Core, pawn) then
                entry.pawn = pawn
                entry.pawn_addr = Core.GetAddressKey(pawn)
            else
                pawn = nil
            end
        end

        if Core.IsValidObj(pawn) then
            pCount = pCount + 1
            local pAddr = Core.GetAddressKey(pawn)
            local shouldOutline = (pAddr ~= hideViewedPawnAddr)
            local stencil = XRay.GetStencilForEntry(ctx, entry)
            local cached = pawnCache[pAddr]
            local meshes, cosmetics
            if cached and cached.pawn == pawn and (now - cached.scanned_at) < 5.0 then
                meshes, cosmetics = cached.meshes, cached.cosmetics
            else
                meshes, cosmetics = CollectCharacterMeshesAndCosmetics(Core, pawn)
                pawnCache[pAddr] = { pawn = pawn, meshes = meshes, cosmetics = cosmetics, scanned_at = now }
            end

            for _, comp in ipairs(cosmetics) do
                if ApplyCosmeticComponent(ctx, comp, shouldOutline, entry.team_raw) then
                    cCount = cCount + 1
                end
            end
            for _, m in ipairs(meshes) do
                if ApplyMeshCustomDepth(ctx, m, shouldOutline, stencil, entry.team_raw) then
                    mCount = mCount + 1
                end
            end
        end
    end

    for pAddr, rec in pairs(pawnCache) do
        if not Core.IsValidObj(rec.pawn) then pawnCache[pAddr] = nil end
    end
    for addr, rec in pairs(ctx.state.xray_meshes) do
        if not Core.IsValidObj(rec.mesh) then ctx.state.xray_meshes[addr] = nil end
    end
    for addr, rec in pairs(ctx.state.xray_cosmetics) do
        if not Core.IsValidObj(rec.comp) then ctx.state.xray_cosmetics[addr] = nil end
    end

    ctx.state.xray_last_stats = { players = pCount, meshes = mCount, cosmetics = cCount }
    return pCount, mCount, cCount
end

--- Fast O(1) enforcement on already-tracked meshes while actively spectating.
function XRay.EnforceFast(ctx)
    local Core = ctx.Core
    if not ctx.state.is_spectating or not ctx.state.xray_enabled then return end
    if ctx.IsActivelySpectating and not ctx.IsActivelySpectating() then return end

    local xrayRange = math.max(50000.0, tonumber(ctx.config.xray_range) or 1000000.0)
    for addr, rec in pairs(ctx.state.xray_cosmetics or {}) do
        if Core.IsValidObj(rec.comp) then
            local curRange = Core.SafeGet(rec.comp, "ColoringRange")
            if type(curRange) ~= "number" or curRange < xrayRange * 0.9 then
                Core.SafeSet(rec.comp, "ColoringRange", xrayRange)
            end
        else
            ctx.state.xray_cosmetics[addr] = nil
        end
    end

    for addr, rec in pairs(ctx.state.xray_meshes or {}) do
        if Core.IsValidObj(rec.mesh) and type(rec.target_stencil) == "number" and rec.target_stencil > 0 then
            local curRender = IsTruthyFlag(Core.SafeGet(rec.mesh, "bRenderCustomDepth"))
            local curStencil = Core.SafeGet(rec.mesh, "CustomDepthStencilValue")
            if not curRender then
                if not Core.SafeCall(rec.mesh, "SetRenderCustomDepth", true) then
                    SafeSetBool(Core, rec.mesh, "bRenderCustomDepth", true)
                end
            end
            if curStencil ~= rec.target_stencil then
                if not Core.SafeCall(rec.mesh, "SetCustomDepthStencilValue", rec.target_stencil) then
                    Core.SafeSet(rec.mesh, "CustomDepthStencilValue", rec.target_stencil)
                end
            end
        elseif not Core.IsValidObj(rec.mesh) then
            ctx.state.xray_meshes[addr] = nil
        end
    end
end

--- Sweeps ALL currently live character pawns in `GameState.PlayerArray` (O(1) pointer walk)
--- and strips any residual through-walls stencils/cosmetics while keeping native ally outlines intact.
local function SweepLiveCharactersClean(ctx, forceCleanGameplay)
    local Core = ctx.Core
    local gs = ctx.Engine:GetGameState(false)
    if not Core.IsValidObj(gs) then return 0, 0 end

    local pa = Core.SafeGet(gs, "PlayerArray")
    if not pa then return 0, 0 end

    local stencils = XRay.ResolveStencilValues(ctx, false)
    local localTeam = forceCleanGameplay and GetLocalGameplayTeamId(ctx) or nil
    local pc = ctx.GetLocalPC()
    local localPawn = Core.IsValidObj(pc) and (Core.SafeGet(pc, "AcknowledgedPawn") or Core.SafeGet(pc, "Pawn")) or nil
    local localPawnAddr = Core.IsValidObj(localPawn) and Core.GetAddressKey(localPawn) or ""

    local cleanedMeshes = 0
    local cleanedCos = 0

    for _, ps in ipairs(Core.SnapshotTArray(pa)) do
        if Core.IsValidObj(ps) and not Core.IsCDO(ps) then
            local pawn = ctx.Slots.ResolvePawnForPS(Core, ps)
            if Core.IsValidObj(pawn) and ctx.Slots.IsCharacterPawn(Core, pawn) then
                local pAddr = Core.GetAddressKey(pawn)
                local targetTeam = ctx.Slots.GetPlayerTeamId(Core, ps)
                local isAlly = (pAddr == localPawnAddr) or IsFriendlyTeam(localTeam, targetTeam)
                local meshes, cosmetics = CollectCharacterMeshesAndCosmetics(Core, pawn)

                for _, comp in ipairs(cosmetics) do
                    local cAddr = Core.GetAddressKey(comp)
                    local tracked = (ctx.state.xray_cosmetics or {})[cAddr]
                    if RestoreCosmeticClean(ctx, comp, tracked, forceCleanGameplay) then
                        cleanedCos = cleanedCos + 1
                    end
                    if ctx.state.xray_cosmetics then ctx.state.xray_cosmetics[cAddr] = nil end
                end

                for _, m in ipairs(meshes) do
                    local mAddr = Core.GetAddressKey(m)
                    local tracked = (ctx.state.xray_meshes or {})[mAddr]
                    if RestoreMeshClean(ctx, m, tracked, stencils, isAlly, forceCleanGameplay) then
                        cleanedMeshes = cleanedMeshes + 1
                    end
                    if ctx.state.xray_meshes then ctx.state.xray_meshes[mAddr] = nil end
                end
            end
        end
    end

    return cleanedMeshes, cleanedCos
end

--- Guaranteed transition cleanup: restores ALL tracked meshes/cosmetics, sweeps ALL currently
--- live `PlayerArray` characters, restores overhead indicator `bIsRevealed`/distances, and clears caches.
function XRay.ForceRestoreAll(ctx, reason)
    local Core = ctx.Core
    local stencils = XRay.ResolveStencilValues(ctx, false)
    local forceCleanGameplay = (ctx.state.is_spectating ~= true)
    local localTeam = forceCleanGameplay and GetLocalGameplayTeamId(ctx) or nil

    local restoredMeshes = 0
    local restoredCos = 0

    for addr, rec in pairs(ctx.state.xray_meshes or {}) do
        if Core.IsValidObj(rec.mesh) then
            local isAlly = IsFriendlyTeam(localTeam, rec.team_raw)
            if RestoreMeshClean(ctx, rec.mesh, rec, stencils, isAlly, forceCleanGameplay) then
                restoredMeshes = restoredMeshes + 1
            end
        end
        ctx.state.xray_meshes[addr] = nil
    end

    for addr, rec in pairs(ctx.state.xray_cosmetics or {}) do
        if Core.IsValidObj(rec.comp) then
            if RestoreCosmeticClean(ctx, rec.comp, rec, forceCleanGameplay) then
                restoredCos = restoredCos + 1
            end
        end
        ctx.state.xray_cosmetics[addr] = nil
    end

    -- Also sweep live characters currently in PlayerArray so untracked / respawned pawns are guaranteed clean
    local sweptM, sweptC = SweepLiveCharactersClean(ctx, forceCleanGameplay)
    restoredMeshes = restoredMeshes + sweptM
    restoredCos = restoredCos + sweptC

    -- Clear pawn scan cache so stale pointers are never reused
    ctx.state.xray_pawn_cache = {}
    ctx.state.xray_last_stats = { players = 0, meshes = 0, cosmetics = 0 }

    -- Ensure overhead indicator `bIsRevealed` and enemy visibility distances are also restored
    if ctx.Slots and ctx.Slots.RestorePlayerNameVisuals then
        if forceCleanGameplay then
            pcall(ctx.Slots.RestorePlayerNameVisuals, ctx)
        elseif ctx.Slots.ApplyPlayerNameVisuals then
            pcall(ctx.Slots.ApplyPlayerNameVisuals, ctx)
        end
    end

    if restoredMeshes > 0 or restoredCos > 0 then
        Core.RecordEvent("BetterSpectator", "xray_force_restore", {
            reason = tostring(reason or "restore"),
            gameplay_clean = forceCleanGameplay,
            meshes = restoredMeshes,
            cosmetics = restoredCos,
        })
        ctx.DebugLog(string.format("XRay.ForceRestoreAll(%s): meshes=%d, cosmetics=%d, gameplay_clean=%s",
            tostring(reason or "restore"), restoredMeshes, restoredCos, tostring(forceCleanGameplay)))
    end

    return restoredMeshes, restoredCos
end

-- Backwards-compatible alias
XRay.RestoreAll = XRay.ForceRestoreAll

--- Lightweight bounded post-exit cleanup pass for `xrayDirty` state (catches characters that
--- were dead or mid-respawn during the exact millisecond the local player left Spectator Mode).
function XRay.RunPostExitCleanupPass(ctx)
    if ctx.state.is_spectating then return 0, 0 end
    local mCnt, cCnt = SweepLiveCharactersClean(ctx, true)
    if ctx.Slots and ctx.Slots.RestorePlayerNameVisuals then
        pcall(ctx.Slots.RestorePlayerNameVisuals, ctx)
    end
    if mCnt > 0 or cCnt > 0 then
        ctx.DebugLog(string.format("Post-exit X-Ray cleanup caught residual state: meshes=%d, cosmetics=%d", mCnt, cCnt))
    end
    return mCnt, cCnt
end

function XRay.Toggle(ctx)
    local isSpecNow = ctx.IsActivelySpectating and ctx.IsActivelySpectating() or false
    if not isSpecNow or not ctx.state.is_spectating then
        return false
    end

    ctx.state.xray_enabled = not ctx.state.xray_enabled
    if ctx.state.xray_enabled then
        local st = XRay.ResolveStencilValues(ctx, false)
        local pCnt, mCnt, cCnt = XRay.ApplyAll(ctx)
        if ctx.Slots and ctx.Slots.ApplyPlayerNameVisuals then
            pcall(ctx.Slots.ApplyPlayerNameVisuals, ctx)
        end
        ctx.Feedback(string.format("X-Ray Outlines: ON (%d players, %d meshes, T1=%d/T2=%d)",
            pCnt, mCnt, st.team1, st.team2))
        ctx.DebugLog(string.format("XRay toggled ON: players=%d, meshes=%d, cosmetics=%d", pCnt, mCnt, cCnt))
    else
        XRay.ForceRestoreAll(ctx, "toggle_off")
        ctx.Feedback("X-Ray Outlines: OFF")
    end
    return true
end

function XRay.GetTrackedCounts(ctx)
    local mCnt, cCnt, pCnt = 0, 0, 0
    for _ in pairs(ctx.state.xray_meshes or {}) do mCnt = mCnt + 1 end
    for _ in pairs(ctx.state.xray_cosmetics or {}) do cCnt = cCnt + 1 end
    for _ in pairs(ctx.state.xray_pawn_cache or {}) do pCnt = pCnt + 1 end
    return { meshes = mCnt, cosmetics = cCnt, pawn_cache = pCnt }
end

function XRay.ResetCache()
    CachedStencils = nil
    CachedCosmeticDefaults = nil
end

return XRay
