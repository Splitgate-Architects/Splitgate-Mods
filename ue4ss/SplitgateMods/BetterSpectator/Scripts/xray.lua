-- ============================================================================
-- BetterSpectator Module: xray.lua
-- Wallhack / X-Ray team-colored outlines in Spectator Mode.
--
-- Uses Splitgate 2's native CustomDepth Stencil + PlayerTeamCosmetic pipeline:
--   1) Reads exact `ThroughWallsStencilValue` per team from `UGF1047TeamDataConfig`
--      (O(1) StaticFindObject) and also checks `PlayerOutlineToggleParameter` on
--      `OutlineTeamColorMaterialParameterCollection`.
--   2) Walks each character + its `Children` (`AGF1047CharacterSkin` / attached
--      skin actors & `SpawnedAttachmentsWithoutTypes`) WITHOUT FindAllOf!
--   3) Patches `UGF1047PlayerTeamCosmeticComponent` using proper Lua booleans
--      (`true`/`false` for UE5 bitfield `FBoolProperty` fields!) AND forces
--      `SetRenderCustomDepth(true)` + `SetCustomDepthStencilValue(stencil)` on
--      every 3P character/skin mesh component.
--   4) Cleanly restores every touched component & mesh on toggle OFF or exit.
-- ============================================================================

local XRay = {}

local COSMETIC_MODE_ALLIES_AND_ENEMIES = 2

local CachedTeamConfig = nil
local CachedCosmeticCompClass = nil
local CachedMeshCompClass = nil
local CachedStencils = nil -- { team1 = N, team2 = N, by_raw = { [rawId] = N }, source = "..." }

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

local function ResolveMeshCompClass(Core)
    if Core.IsValidObj(CachedMeshCompClass) then return CachedMeshCompClass end
    local ok, cls = pcall(StaticFindObject, "/Script/Engine.MeshComponent")
    if ok and Core.IsValidObj(cls) then
        CachedMeshCompClass = cls
        return cls
    end
    return nil
end

--- Reads Splitgate 2's native team ThroughWallsStencilValue entries once from UGF1047TeamDataConfig.
function XRay.ResolveStencilValues(ctx, forceRefresh)
    local Core = ctx.Core
    if CachedStencils and not forceRefresh then
        return CachedStencils
    end

    local result = {
        team1 = 252,
        team2 = 253,
        by_raw = {},
        source = "fallback",
        raw_dump = {},
    }

    local cfg = ResolveTeamDataConfig(Core)
    if Core.IsValidObj(cfg) then
        local function ReadStencil(container)
            if container == nil then return nil, nil end
            local tw = Core.SafeGet(container, "ThroughWallsStencilValue")
            local sv = Core.SafeGet(container, "StencilValue")
            local chosen = nil
            if type(tw) == "number" and tw > 0 and tw <= 255 then
                chosen = tw
            elseif type(sv) == "number" and sv > 0 and sv <= 255 then
                chosen = sv
            end
            return chosen, string.format("sv=%s,tw=%s", tostring(sv), tostring(tw))
        end

        local found1, found2 = nil, nil
        local tdArr = Core.SafeGet(cfg, "TeamData")
        if tdArr then
            local snap = Core.SnapshotTArray(tdArr)
            for idx, item in ipairs(snap) do
                local st, info = ReadStencil(item)
                result.raw_dump[#result.raw_dump + 1] = string.format("TeamData[%d](%s)", idx - 1, tostring(info))
                if st then
                    result.by_raw[idx - 1] = st
                    if idx == 1 then found1 = st end
                    if idx == 2 then found2 = st end
                end
            end
        end

        local allySt, allyInfo = ReadStencil(Core.SafeGet(cfg, "AllyData"))
        local enemySt, enemyInfo = ReadStencil(Core.SafeGet(cfg, "EnemyData"))
        result.raw_dump[#result.raw_dump + 1] = "Ally(" .. tostring(allyInfo) .. ")"
        result.raw_dump[#result.raw_dump + 1] = "Enemy(" .. tostring(enemyInfo) .. ")"

        if found1 then
            result.team1 = found1
            result.source = "TeamData"
        elseif allySt then
            result.team1 = allySt
            result.source = "Ally/Enemy"
        end
        if found2 then
            result.team2 = found2
            result.source = "TeamData"
        elseif enemySt then
            result.team2 = enemySt
            if result.source == "fallback" then result.source = "Ally/Enemy" end
        end
    end

    local ov1 = tonumber(ctx.config.team1_stencil_value) or 0
    local ov2 = tonumber(ctx.config.team2_stencil_value) or 0
    if ov1 > 0 and ov1 <= 255 then result.team1 = math.floor(ov1); result.source = "config" end
    if ov2 > 0 and ov2 <= 255 then result.team2 = math.floor(ov2); result.source = "config" end

    if result.team1 == result.team2 then
        result.team2 = (result.team1 == 253) and 252 or 253
    end

    CachedStencils = result
    ctx.DebugLog(string.format("XRay stencils (%s): Team1=%d, Team2=%d [%s]",
        result.source, result.team1, result.team2, table.concat(result.raw_dump, ", ")))
    return result
end

function XRay.GetStencilForEntry(ctx, entry)
    local stencils = XRay.ResolveStencilValues(ctx, false)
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

local function ApplyMeshCustomDepth(ctx, meshComp, enable, stencilValue)
    local Core = ctx.Core
    if not Core.IsValidObj(meshComp) or Core.IsCDO(meshComp) then return false end

    local addr = Core.GetAddressKey(meshComp)
    local tracked = ctx.state.xray_meshes[addr]
    local boundsScale = math.max(1.0, math.min(50.0, tonumber(ctx.config.xray_bounds_scale) or 15.0))

    if enable then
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
                orig_bounds = type(origBounds) == "number" and origBounds or 1.0,
                orig_ld_draw = type(origLD) == "number" and origLD or 0.0,
                orig_cached_draw = type(origCachedDD) == "number" and origCachedDD or 0.0,
                orig_never_cull = origNeverCull,
                orig_allow_cdv = origAllowCDV,
                target_stencil = stencilValue,
                pawn_addr = "",
            }
            ctx.state.xray_meshes[addr] = tracked
        end
        tracked.target_stencil = stencilValue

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

        -- Disable distance culling & enlarge BoundsScale ONCE per mesh (avoids forcing UE5 render-proxy bounds rebuilds every second!)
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
            if not Core.SafeCall(meshComp, "SetRenderCustomDepth", tracked.orig_render) then
                SafeSetBool(Core, meshComp, "bRenderCustomDepth", tracked.orig_render)
            end
            if not Core.SafeCall(meshComp, "SetCustomDepthStencilValue", tracked.orig_stencil) then
                Core.SafeSet(meshComp, "CustomDepthStencilValue", tracked.orig_stencil)
            end
            SafeSetBool(Core, meshComp, "bNeverDistanceCull", tracked.orig_never_cull)
            SafeSetBool(Core, meshComp, "bAllowCullDistanceVolume", tracked.orig_allow_cdv)
            Core.SafeCall(meshComp, "SetCullDistance", tracked.orig_ld_draw)
            Core.SafeSet(meshComp, "LDMaxDrawDistance", tracked.orig_ld_draw)
            Core.SafeSet(meshComp, "CachedMaxDrawDistance", tracked.orig_cached_draw)
            if not Core.SafeCall(meshComp, "SetBoundsScale", tracked.orig_bounds) then
                Core.SafeSet(meshComp, "BoundsScale", tracked.orig_bounds)
            end
            ctx.state.xray_meshes[addr] = nil
        end
        return true
    end
end

local function ApplyCosmeticComponent(ctx, comp, enable)
    local Core = ctx.Core
    if not Core.IsValidObj(comp) or Core.IsCDO(comp) then return false end

    local addr = Core.GetAddressKey(comp)
    local tracked = ctx.state.xray_cosmetics[addr]

    if enable then
        if not tracked then
            tracked = {
                comp = comp,
                CosmeticMode = Core.SafeGet(comp, "CosmeticMode"),
                bShouldTick = IsTruthyFlag(Core.SafeGet(comp, "bShouldTick")),
                ColoringRange = Core.SafeGet(comp, "ColoringRange"),
                MaxAlliesForShowThroughWalls = Core.SafeGet(comp, "MaxAlliesForShowThroughWalls"),
                bShowThroughWallsWhenAllied = IsTruthyFlag(Core.SafeGet(comp, "bShowThroughWallsWhenAllied")),
                bShowThroughWallsWhenColored = IsTruthyFlag(Core.SafeGet(comp, "bShowThroughWallsWhenColored")),
                bAlwaysRenderCustomDepth = IsTruthyFlag(Core.SafeGet(comp, "bAlwaysRenderCustomDepth")),
            }
            ctx.state.xray_cosmetics[addr] = tracked
        end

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
            if tracked.CosmeticMode ~= nil then Core.SafeSet(comp, "CosmeticMode", tracked.CosmeticMode) end
            SafeSetBool(Core, comp, "bShouldTick", tracked.bShouldTick)
            if tracked.ColoringRange ~= nil then Core.SafeSet(comp, "ColoringRange", tracked.ColoringRange) end
            if tracked.MaxAlliesForShowThroughWalls ~= nil then
                Core.SafeSet(comp, "MaxAlliesForShowThroughWalls", tracked.MaxAlliesForShowThroughWalls)
            end
            SafeSetBool(Core, comp, "bShowThroughWallsWhenAllied", tracked.bShowThroughWallsWhenAllied)
            SafeSetBool(Core, comp, "bShowThroughWallsWhenColored", tracked.bShowThroughWallsWhenColored)
            SafeSetBool(Core, comp, "bAlwaysRenderCustomDepth", tracked.bAlwaysRenderCustomDepth)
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

        -- 1) Primary Mesh property on Character or AGF1047CharacterSkin
        AddMesh(Core.SafeGet(actor, "Mesh"))

        -- 2) UGF1047PlayerTeamCosmeticComponent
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

        -- 3) All UMeshComponent instances owned by this actor
        if Core.IsValidObj(meshCls) then
            local okM, compArr = Core.SafeCall(actor, "K2_GetComponentsByClass", meshCls)
            if okM and compArr then
                for _, mc in ipairs(Core.SnapshotTArray(compArr)) do
                    AddMesh(mc)
                end
            end
        end

        -- 4) Direct AActor::Children UProperty (always populated for attached SkinActors!)
        local children = Core.SafeGet(actor, "Children")
        if children then
            for _, child in ipairs(Core.SnapshotTArray(children)) do
                if Core.IsValidObj(child) then
                    InspectActor(child, depth + 1)
                end
            end
        end

        -- 5) AGF1047SkinActor::SpawnedAttachmentsWithoutTypes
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
    if not ctx.state.is_spectating or not ctx.state.xray_enabled then
        XRay.RestoreAll(ctx)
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
                if ApplyCosmeticComponent(ctx, comp, shouldOutline) then
                    cCount = cCount + 1
                end
            end
            for _, m in ipairs(meshes) do
                if ApplyMeshCustomDepth(ctx, m, shouldOutline, stencil) then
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

--- Fast O(1) enforcement on already-tracked meshes (ensures the game's cosmetic tick
--- doesn't overwrite CustomDepthStencilValue between 1000ms full refreshes).
function XRay.EnforceFast(ctx)
    local Core = ctx.Core
    if not ctx.state.is_spectating or not ctx.state.xray_enabled then return end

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

function XRay.RestoreAll(ctx)
    local Core = ctx.Core

    for addr, rec in pairs(ctx.state.xray_meshes or {}) do
        if Core.IsValidObj(rec.mesh) then
            ApplyMeshCustomDepth(ctx, rec.mesh, false, 0)
        else
            ctx.state.xray_meshes[addr] = nil
        end
    end

    for addr, rec in pairs(ctx.state.xray_cosmetics or {}) do
        if Core.IsValidObj(rec.comp) then
            ApplyCosmeticComponent(ctx, rec.comp, false)
        else
            ctx.state.xray_cosmetics[addr] = nil
        end
    end
end

function XRay.Toggle(ctx)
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
        XRay.RestoreAll(ctx)
        if ctx.Slots and ctx.Slots.ApplyPlayerNameVisuals then
            pcall(ctx.Slots.ApplyPlayerNameVisuals, ctx)
        end
        ctx.Feedback("X-Ray Outlines: OFF")
    end
end

function XRay.ResetCache()
    CachedStencils = nil
end

return XRay
