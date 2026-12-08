-- ============================================================================
-- BetterPerf Module: custom_maps.lua
-- LabBudget 10,000+ Block Custom-Map Optimizer (STRICT ZERO FindAllOf!)
-- Target: Splitgate 2 / Splitgate: Arena Reloaded (UE 5.5.4)
--
-- Features:
--   1. O(1) world subsystem lookup via UCC1047ObjectRegistry (exists only on Lab/Custom maps)
--   2. Strict Edit-Mode protection (ACF1047EditPawn / UCF1047EditToolsComponent)
--   3. Single-pass PersistentHandleMap snapshot (no nested ForEach)
--   4. Bounds-based Draw-Distance / Shadow / Occluder tuning (large walls/floors
--      keep LDMaxDrawDistance=0 & bUseAsOccluder=true)
--   5. Strict exclusion list for portals, portal walls, spawns, objectives, pads & volumes
--   6. Creative Light excess-shadow cap (>12 lights in potato preset)
--   7. Full original-value cache for lossless `vanilla` / `/bench` restore
-- ============================================================================

local CustomMaps = {}

local Core = nil
local EngineCtx = nil
local Log = function() end
local DebugLog = function() end

local State = {
    sub_lib = nil,
    registry_class = nil,
    static_mesh_comp_class = nil,
    edit_pawn_class = nil,
    edit_tools_class = nil,
    character_class = nil,
    creative_light_class = nil,
    stretching_mesh_class = nil,

    exclusion_classes = nil,

    is_custom_map = false,
    edit_mode_protected = false,
    edit_mode_reason = "none",
    local_pawn_class = "",
    registry_actor_count = 0,
    excluded_count = 0,
    bounds_method = "none",

    counts = {
        small = 0,
        medium = 0,
        large = 0,
        meshes_modified = 0,
        lights_total = 0,
        lights_capped = 0,
    },

    pass_gen = 0,
    pass_in_progress = false,
    pass_processed = 0,
    pass_loop_handle = nil,
    registry_class_top = {},

    mesh_originals = {},
    light_originals = {},
}

local SYNC_BATCH_THRESHOLD = 64
local MAX_CHUNK_PER_TICK = 64
local TICK_BUDGET_SEC = 0.002

-- Zero-alloc scratch tables for bounds calls
local _scratchOrigin = { X = 0.0, Y = 0.0, Z = 0.0 }
local _scratchExtent = { X = 0.0, Y = 0.0, Z = 0.0 }
local _scratchRadius = { 0.0 }

--------------------------------------------------------------------------------
-- Zero-Closure Helpers & TMap Snapshot
--------------------------------------------------------------------------------

local function _getField(s, k)
    return s[k]
end

local function SafeGetField(s, k)
    if s == nil then return nil end
    local ok, v = pcall(_getField, s, k)
    if ok then return v end
    return nil
end

local function _unwrapElem(elem)
    if elem and elem.get then return elem:get() end
    return elem
end

local function IsTruthy(v)
    return v == true or (type(v) == "number" and v ~= 0)
end

local function SafeSetBoolOrBit(obj, propName, boolVal)
    if not Core.IsValidObj(obj) then return false end
    local cur = Core.SafeGet(obj, propName)
    if type(cur) == "number" then
        return Core.SafeSet(obj, propName, boolVal and 1 or 0) == true
    end
    local ok = Core.SafeSet(obj, propName, boolVal == true)
    if ok then return true end
    return Core.SafeSet(obj, propName, boolVal and 1 or 0) == true
end

local function StaticFindSafe(path)
    local ok, obj = pcall(StaticFindObject, path)
    if ok and Core.IsValidObj(obj) then return obj end
    return nil
end

local _tmapOut = nil
local _tmapUseKey = false

local function _tmapForEachCb(k, v)
    local elem = _tmapUseKey and k or v
    local okU, unwrapped = pcall(_unwrapElem, elem)
    _tmapOut[#_tmapOut + 1] = okU and unwrapped or elem
end

local function _tmapRunForEach(m)
    if m.ForEach == nil then error("no ForEach") end
    m:ForEach(_tmapForEachCb)
end

local function SnapshotTMapActors(tmap, useKey)
    local out = {}
    if tmap == nil then return out end
    local prevOut, prevKey = _tmapOut, _tmapUseKey
    _tmapOut = out
    _tmapUseKey = (useKey == true)
    pcall(_tmapRunForEach, tmap)
    _tmapOut = prevOut
    _tmapUseKey = prevKey
    return out
end

--------------------------------------------------------------------------------
-- Class Cache & Registry Resolution (Zero FindAllOf)
--------------------------------------------------------------------------------

local EXCLUDED_SUBSTRINGS = {
    "gf1047portal",
    "portalwall",
    "levelportal",
    "portalskin",
    "playerstart",
    "controllerstart",
    "objective",
    "itempad",
    "weaponpad",
    "equipmentpad",
    "jumppad",
    "boostpad",
    "conveyorbelt",
    "vehiclespawner",
    "portalwarschest",
    "itempickup",
    "volume",
    "character",
    "editpawn",
}

local function EnsureClasses()
    if not Core.IsValidObj(State.sub_lib) then
        State.sub_lib = StaticFindSafe("/Script/Engine.Default__SubsystemBlueprintLibrary")
    end
    if not Core.IsValidObj(State.registry_class) then
        State.registry_class = StaticFindSafe("/Script/CreativeCore1047.CC1047ObjectRegistry")
    end
    if not Core.IsValidObj(State.static_mesh_comp_class) then
        State.static_mesh_comp_class = StaticFindSafe("/Script/Engine.StaticMeshComponent")
    end
    if not Core.IsValidObj(State.edit_pawn_class) then
        State.edit_pawn_class = StaticFindSafe("/Script/CreativeFramework1047.CF1047EditPawn")
    end
    if not Core.IsValidObj(State.edit_tools_class) then
        State.edit_tools_class = StaticFindSafe("/Script/CreativeFramework1047.CF1047EditToolsComponent")
    end
    if not Core.IsValidObj(State.character_class) then
        State.character_class = StaticFindSafe("/Script/Engine.Character")
    end
    if not Core.IsValidObj(State.creative_light_class) then
        State.creative_light_class = StaticFindSafe("/Script/GameFramework1047.GF1047CreativeLightBase")
    end
    if not Core.IsValidObj(State.stretching_mesh_class) then
        State.stretching_mesh_class = StaticFindSafe("/Script/RenderFramework1047.RF1047StretchingStaticMeshComponent")
    end
    if not State.exclusion_classes then
        local paths = {
            "/Script/Engine.Volume",
            "/Script/GameFramework1047.GF1047Volume",
            "/Script/GameFramework1047.GF1047PlayerStart",
            "/Script/CreativeFramework1047.CF1047PlayerStart",
            "/Script/CreativeFramework1047.CF1047EditTimePlayerStart",
            "/Script/CreativeFramework1047.CF1047PlayTimePlayerStart",
            "/Script/GameFramework1047.GF1047ObjectiveBase",
            "/Script/GameFramework1047.GF1047ItemPad",
            "/Script/GameFramework1047.GF1047EquipmentPad",
            "/Script/GameFramework1047.GF1047PortalWall",
            "/Script/GameFramework1047.GF1047LevelPortal",
        }
        State.exclusion_classes = {}
        for i = 1, #paths do
            local cls = StaticFindSafe(paths[i])
            if Core.IsValidObj(cls) then
                State.exclusion_classes[#State.exclusion_classes + 1] = cls
            end
        end
    end
end

local function ResolveObjectRegistry()
    EnsureClasses()
    local world = EngineCtx and EngineCtx:GetWorld(false) or nil
    if not Core.IsValidObj(world) then return nil end
    if not Core.IsValidObj(State.sub_lib) or not Core.IsValidObj(State.registry_class) then
        return nil
    end
    local ok, sub = Core.SafeCall(State.sub_lib, "GetWorldSubsystem", world, State.registry_class)
    if ok and Core.IsValidObj(sub) and not Core.IsCDO(sub) then
        return sub
    end
    return nil
end

local function IsEditModeActive()
    EnsureClasses()
    State.local_pawn_class = ""
    local pc = Core.GetLocalPlayerController(false)
    if not Core.IsValidObj(pc) then
        local mapPath = (EngineCtx and EngineCtx:GetCurrentMapPath() or ""):lower()
        if mapPath:find("mapcreator", 1, true) ~= nil then
            return true, "no_pc_mapcreator"
        end
        return false, "no_pc"
    end

    local pawn = Core.SafeGet(pc, "AcknowledgedPawn")
    if not Core.IsValidObj(pawn) then
        pawn = Core.SafeGet(pc, "Pawn")
    end
    if not Core.IsValidObj(pawn) then
        pawn = Core.SafeGet(pc, "Character")
    end
    if not Core.IsValidObj(pawn) then
        local ps = Core.SafeGet(pc, "PlayerState")
        if Core.IsValidObj(ps) then
            pawn = Core.SafeGet(ps, "PawnPrivate")
        end
    end
    if not Core.IsValidObj(pawn) and EngineCtx then
        local gsLib = EngineCtx:GetGameplayStatics()
        local w = EngineCtx:GetWorld(false)
        if Core.IsValidObj(gsLib) and Core.IsValidObj(w) then
            local okP, gp = Core.SafeCall(gsLib, "GetPlayerPawn", w, 0)
            if okP and Core.IsValidObj(gp) then
                pawn = gp
            end
        end
    end
    if Core.IsValidObj(pawn) then
        local pFull = Core.GetObjFullName(pawn)
        State.local_pawn_class = pFull
        local pLow = pFull:lower()
        if (Core.IsValidObj(State.edit_pawn_class) and Core.IsA(pawn, State.edit_pawn_class))
            or pLow:find("cf1047editpawn", 1, true) ~= nil
        then
            return true, "edit_pawn"
        end
        if (Core.IsValidObj(State.character_class) and Core.IsA(pawn, State.character_class))
            or pLow:find("bp_character", 1, true) ~= nil
            or pLow:find("portalwarscharacter", 1, true) ~= nil
        then
            return false, "play_character"
        end
    end

    if Core.IsValidObj(State.edit_tools_class) then
        local okC, comp = Core.SafeCall(pc, "GetComponentByClass", State.edit_tools_class)
        if okC and Core.IsValidObj(comp) then
            local fn = Core.SafeGet(comp, "EditToolsFieldNotifies")
            if Core.IsValidObj(fn) then
                local shown = Core.SafeGet(fn, "bIsEditingHUDShown")
                local spectating = Core.SafeGet(fn, "bIsSpectating")
                if shown ~= nil then
                    local isEditing = IsTruthy(shown) and not IsTruthy(spectating)
                    return isEditing, isEditing and "edit_hud_shown" or "edit_hud_hidden"
                end
            end
        end
    end

    return false, "no_edit_pawn"
end

local function IsExcludedName(fullLow)
    for i = 1, #EXCLUDED_SUBSTRINGS do
        if fullLow:find(EXCLUDED_SUBSTRINGS[i], 1, true) ~= nil then
            return true
        end
    end
    return false
end

local function IsExcludedActor(actor)
    if State.exclusion_classes then
        for i = 1, #State.exclusion_classes do
            if Core.IsA(actor, State.exclusion_classes[i]) then
                return true
            end
        end
    end
    return IsExcludedName(Core.GetObjFullName(actor):lower())
end

--------------------------------------------------------------------------------
-- Bounds Measurement (Conservative Large-Wall Fallback = 9999 uu)
--------------------------------------------------------------------------------

local function ReadVecMaxAbs(vec)
    if vec == nil then return nil end
    local x = SafeGetField(vec, "X")
    local y = SafeGetField(vec, "Y")
    local z = SafeGetField(vec, "Z")
    if type(x) == "number" and type(y) == "number" and type(z) == "number" then
        local m = math.max(math.abs(x), math.abs(y), math.abs(z))
        if m > 0 then return m end
    end
    return nil
end

local function MeasureMaxExtent(comp, actor, ksl)
    -- 1. Stretching mesh component explicit StretchedSize (half-extent)
    if (Core.IsValidObj(State.stretching_mesh_class) and Core.IsA(comp, State.stretching_mesh_class))
        or Core.SafeGet(comp, "StretchedSize") ~= nil
    then
        local sz = Core.SafeGet(comp, "StretchedSize")
        local m = ReadVecMaxAbs(sz)
        if m ~= nil then
            State.bounds_method = "StretchedSize"
            return m * 0.5
        end
    end

    -- 2. KSL:GetComponentBounds
    if Core.IsValidObj(ksl) then
        _scratchOrigin.X, _scratchOrigin.Y, _scratchOrigin.Z = 0.0, 0.0, 0.0
        _scratchExtent.X, _scratchExtent.Y, _scratchExtent.Z = 0.0, 0.0, 0.0
        _scratchRadius[1] = 0.0
        local ok1 = Core.SafeCall(ksl, "GetComponentBounds", comp, _scratchOrigin, _scratchExtent, 0.0)
        if ok1 then
            local m = ReadVecMaxAbs(_scratchExtent)
            if m ~= nil then
                State.bounds_method = "KSL:GetComponentBounds"
                return m
            end
        end
        local ok2 = Core.SafeCall(ksl, "GetComponentBounds", comp, _scratchOrigin, _scratchExtent, _scratchRadius)
        if ok2 then
            local m = ReadVecMaxAbs(_scratchExtent)
            if m ~= nil then
                State.bounds_method = "KSL:GetComponentBounds"
                return m
            end
        end
    end

    -- 3. AActor:GetActorBounds(bOnlyCollidingComponents, Origin, BoxExtent, bIncludeFromChildActors)
    if Core.IsValidObj(actor) then
        _scratchOrigin.X, _scratchOrigin.Y, _scratchOrigin.Z = 0.0, 0.0, 0.0
        _scratchExtent.X, _scratchExtent.Y, _scratchExtent.Z = 0.0, 0.0, 0.0
        local okA = Core.SafeCall(actor, "GetActorBounds", false, _scratchOrigin, _scratchExtent, false)
        if okA then
            local m = ReadVecMaxAbs(_scratchExtent)
            if m ~= nil then
                State.bounds_method = "Actor:GetActorBounds"
                return m
            end
        end
    end

    -- 4. Conservative fallback: treat unknown-size meshes as large walls so they are NEVER culled
    return 9999.0
end

--------------------------------------------------------------------------------
-- Mesh & Light Originals + Restore
--------------------------------------------------------------------------------

local function SaveMeshOriginals(addr, comp)
    local rec = State.mesh_originals[addr]
    if rec then return rec end
    rec = {
        comp = comp,
        bCastDynamicShadow = Core.SafeGet(comp, "bCastDynamicShadow"),
        bCastContactShadow = Core.SafeGet(comp, "bCastContactShadow"),
        bVisibleInReflectionCaptures = Core.SafeGet(comp, "bVisibleInReflectionCaptures"),
        LDMaxDrawDistance = Core.SafeGet(comp, "LDMaxDrawDistance"),
        CachedMaxDrawDistance = Core.SafeGet(comp, "CachedMaxDrawDistance"),
        bUseAsOccluder = Core.SafeGet(comp, "bUseAsOccluder"),
        modified = false,
    }
    State.mesh_originals[addr] = rec
    return rec
end

local function RestoreMeshRec(rec)
    if not rec or not rec.modified then return false end
    local comp = rec.comp
    if not Core.IsValidObj(comp) then
        rec.modified = false
        return false
    end
    if rec.bCastDynamicShadow ~= nil then
        SafeSetBoolOrBit(comp, "bCastDynamicShadow", IsTruthy(rec.bCastDynamicShadow))
    end
    if rec.bCastContactShadow ~= nil then
        SafeSetBoolOrBit(comp, "bCastContactShadow", IsTruthy(rec.bCastContactShadow))
    end
    if rec.bVisibleInReflectionCaptures ~= nil then
        SafeSetBoolOrBit(comp, "bVisibleInReflectionCaptures", IsTruthy(rec.bVisibleInReflectionCaptures))
    end
    if rec.bUseAsOccluder ~= nil then
        SafeSetBoolOrBit(comp, "bUseAsOccluder", IsTruthy(rec.bUseAsOccluder))
    end
    if type(rec.LDMaxDrawDistance) == "number" then
        Core.SafeCall(comp, "SetCullDistance", rec.LDMaxDrawDistance)
        Core.SafeSet(comp, "LDMaxDrawDistance", rec.LDMaxDrawDistance)
    end
    if type(rec.CachedMaxDrawDistance) == "number" then
        Core.SafeSet(comp, "CachedMaxDrawDistance", rec.CachedMaxDrawDistance)
    end
    rec.modified = false
    return true
end

local function SaveLightOriginals(addr, lightComp)
    local rec = State.light_originals[addr]
    if rec then return rec end
    rec = {
        comp = lightComp,
        CastShadows = Core.SafeGet(lightComp, "CastShadows"),
        CastDynamicShadows = Core.SafeGet(lightComp, "CastDynamicShadows"),
        MaxDrawDistance = Core.SafeGet(lightComp, "MaxDrawDistance"),
        modified = false,
    }
    State.light_originals[addr] = rec
    return rec
end

local function RestoreLightRec(rec)
    if not rec or not rec.modified then return false end
    local comp = rec.comp
    if not Core.IsValidObj(comp) then
        rec.modified = false
        return false
    end
    if rec.CastShadows ~= nil then
        SafeSetBoolOrBit(comp, "CastShadows", IsTruthy(rec.CastShadows))
    end
    if rec.CastDynamicShadows ~= nil then
        SafeSetBoolOrBit(comp, "CastDynamicShadows", IsTruthy(rec.CastDynamicShadows))
    end
    if type(rec.MaxDrawDistance) == "number" then
        Core.SafeSet(comp, "MaxDrawDistance", rec.MaxDrawDistance)
    end
    rec.modified = false
    return true
end

local function _tryCancelHandle(h)
    if type(h) == "table" and type(h.cancel) == "function" then
        h:cancel()
    elseif type(CancelDelayedAction) == "function" then
        CancelDelayedAction(h)
    end
end

local function CancelPassLoop()
    State.pass_gen = State.pass_gen + 1
    State.pass_in_progress = false
    if State.pass_loop_handle ~= nil then
        pcall(_tryCancelHandle, State.pass_loop_handle)
        State.pass_loop_handle = nil
    end
end

function CustomMaps.Restore()
    if not Core then return 0 end
    CancelPassLoop()
    local restored = 0
    for addr, rec in pairs(State.mesh_originals) do
        if RestoreMeshRec(rec) then restored = restored + 1 end
        if not Core.IsValidObj(rec.comp) then State.mesh_originals[addr] = nil end
    end
    for addr, rec in pairs(State.light_originals) do
        if RestoreLightRec(rec) then restored = restored + 1 end
        if not Core.IsValidObj(rec.comp) then State.light_originals[addr] = nil end
    end
    State.counts.meshes_modified = 0
    State.counts.lights_capped = 0
    return restored
end

--------------------------------------------------------------------------------
-- Apply Custom Map Pass
--------------------------------------------------------------------------------

local function ResetPassCounters()
    State.counts.small = 0
    State.counts.medium = 0
    State.counts.large = 0
    State.counts.meshes_modified = 0
    State.counts.lights_total = 0
    State.counts.lights_capped = 0
    State.excluded_count = 0
    State.registry_actor_count = 0
    State.pass_processed = 0
    State.registry_class_top = {}
end

local function BuildTopClasses(classCounts)
    local arr = {}
    for clsName, cnt in pairs(classCounts) do
        arr[#arr + 1] = { class_name = clsName, count = cnt }
    end
    table.sort(arr, function(a, b)
        return a.count > b.count
    end)
    local top = {}
    local limit = math.min(8, #arr)
    for i = 1, limit do
        top[i] = arr[i]
    end
    return top
end

local function SetDrawCullDistance(comp, dist)
    Core.SafeCall(comp, "SetCullDistance", dist)
    Core.SafeSet(comp, "LDMaxDrawDistance", dist)
    Core.SafeSet(comp, "CachedMaxDrawDistance", dist)
end

local function ShouldApplyForPreset(preset, cmCfg)
    if preset == "off" then return false, "off" end
    if type(cmCfg) ~= "table" then
        return (preset == "extralow"), (preset == "extralow") and "auto_extralow" or "auto_off"
    end
    if cmCfg.enabled == false then return false, "disabled" end
    if cmCfg.enabled == true then return true, "forced_on" end
    -- "auto": active only in extralow so ultra/high/medium/low stay true to UE5 scalability
    return (preset == "extralow"), (preset == "extralow") and "auto_extralow" or "auto_off"
end

local function ApplyLightsPass(lightActors, cmCfg)
    State.counts.lights_total = #lightActors
    local threshold = math.max(1, math.floor(tonumber(cmCfg.min_lights_for_shadow_cap) or 12))
    local maxLightDist = tonumber(cmCfg.excess_light_max_draw_distance) or 5000.0

    if #lightActors <= threshold then
        for _, rec in pairs(State.light_originals) do
            RestoreLightRec(rec)
        end
        State.counts.lights_capped = 0
        return 0
    end

    -- Sort descending by Radius (or Brightness) so the primary 12 lights keep shadows
    table.sort(lightActors, function(a, b)
        return a.score > b.score
    end)

    local capped = 0
    for i = 1, #lightActors do
        local entry = lightActors[i]
        local comp = entry.comp
        local addr = entry.addr
        if i <= threshold then
            local existing = State.light_originals[addr]
            if existing then RestoreLightRec(existing) end
        else
            local rec = SaveLightOriginals(addr, comp)
            SafeSetBoolOrBit(comp, "CastShadows", false)
            SafeSetBoolOrBit(comp, "CastDynamicShadows", false)
            Core.SafeSet(comp, "MaxDrawDistance", maxLightDist)
            rec.modified = true
            capped = capped + 1
        end
    end
    State.counts.lights_capped = capped
    return capped
end

local function AppendUniqueComp(out, localSeen, comp)
    if not Core.IsValidObj(comp) or Core.IsCDO(comp) then return end
    local cAddr = Core.GetAddress(comp)
    if cAddr == 0 or localSeen[cAddr] then return end
    localSeen[cAddr] = true
    out[#out + 1] = comp
end

local function ResolveMeshComponents(obj, outList)
    local n = #outList
    for i = n, 1, -1 do outList[i] = nil end
    local localSeen = {}

    -- Fast O(1) property path (AStaticMeshActor / ACC1047MaterialSwapActor): return immediately
    local direct = Core.SafeGet(obj, "StaticMeshComponent")
    if Core.IsValidObj(direct) then
        AppendUniqueComp(outList, localSeen, direct)
        if #outList > 0 then
            return outList
        end
    end

    if Core.IsValidObj(State.static_mesh_comp_class) then
        -- Proven singular UActor::GetComponentByClass across Splitgate 2 Shipping builds
        local okOne, oneComp = Core.SafeCall(obj, "GetComponentByClass", State.static_mesh_comp_class)
        if okOne and Core.IsValidObj(oneComp) then
            AppendUniqueComp(outList, localSeen, oneComp)
        end

        -- Multi-mesh Blueprints fallback only if K2_GetComponentsByClass exists and nothing resolved yet
        if #outList == 0 then
            local okC, comps = Core.SafeCall(obj, "K2_GetComponentsByClass", State.static_mesh_comp_class)
            if okC and comps ~= nil then
                local compList = Core.SnapshotTArray(comps)
                for c = 1, #compList do
                    AppendUniqueComp(outList, localSeen, compList[c])
                end
            end
        end
    end

    return outList
end

local function ProcessMeshComponent(comp, actor, passCtx)
    if not Core.IsValidObj(comp) or Core.IsCDO(comp) then return end
    local cAddr = Core.GetAddress(comp)
    if cAddr == 0 or passCtx.seenComps[cAddr] then return end
    passCtx.seenComps[cAddr] = true

    local cFull = Core.GetObjFullName(comp):lower()
    if cFull:find("boundsvisualmesh", 1, true) ~= nil
        or cFull:find("collision", 1, true) ~= nil
        or cFull:find("trigger", 1, true) ~= nil
        or cFull:find("editor", 1, true) ~= nil
    then
        return
    end

    local maxExt = MeasureMaxExtent(comp, actor, passCtx.ksl)
    if maxExt <= passCtx.smallMax then
        State.counts.small = State.counts.small + 1
        local rec = SaveMeshOriginals(cAddr, comp)
        SafeSetBoolOrBit(comp, "bCastDynamicShadow", false)
        SafeSetBoolOrBit(comp, "bCastContactShadow", false)
        SafeSetBoolOrBit(comp, "bVisibleInReflectionCaptures", false)
        SafeSetBoolOrBit(comp, "bUseAsOccluder", false)
        SetDrawCullDistance(comp, 4500.0)
        rec.modified = true
        passCtx.modCount = passCtx.modCount + 1
    elseif maxExt <= passCtx.medMax then
        State.counts.medium = State.counts.medium + 1
        local rec = SaveMeshOriginals(cAddr, comp)
        SafeSetBoolOrBit(comp, "bCastDynamicShadow", false)
        SafeSetBoolOrBit(comp, "bCastContactShadow", false)
        SafeSetBoolOrBit(comp, "bVisibleInReflectionCaptures", false)
        SetDrawCullDistance(comp, 9000.0)
        rec.modified = true
        passCtx.modCount = passCtx.modCount + 1
    else
        -- Large walls & floors: skip all mutations so occluders/shadows remain 100% untouched (0 writes)
        State.counts.large = State.counts.large + 1
    end
end

local function ClassifyObjRole(obj, clsPrefix, passCtx)
    local cached = passCtx.classRoleCache[clsPrefix]
    if cached ~= nil then
        return cached
    end

    local role = "actor"
    local clsLow = clsPrefix:lower()
    local isDirect = (Core.IsValidObj(State.static_mesh_comp_class) and Core.IsA(obj, State.static_mesh_comp_class))
        or (clsLow:find("staticmeshcomponent", 1, true) ~= nil)

    if isDirect then
        role = "direct_mesh"
    elseif IsExcludedActor(obj) or IsExcludedName(clsLow) then
        role = "excluded"
    elseif (Core.IsValidObj(State.creative_light_class) and Core.IsA(obj, State.creative_light_class))
        or clsLow:find("creativelight", 1, true) ~= nil
    then
        role = "light"
    end

    passCtx.classRoleCache[clsPrefix] = role
    return role
end

local function ProcessRegistrySlice(uniqueObjects, startIdx, maxEndIdx, passCtx, deadlineClock)
    local compScratch = passCtx.compScratch
    local lastIdx = startIdx - 1
    for i = startIdx, maxEndIdx do
        local obj = uniqueObjects[i]
        if Core.IsValidObj(obj) and not Core.IsCDO(obj) then
            local full = Core.GetObjFullName(obj)
            local clsPrefix = full:match("^([^ ]+)") or "unknown"
            passCtx.classCounts[clsPrefix] = (passCtx.classCounts[clsPrefix] or 0) + 1
            local fullLow = full:lower()
            local role = ClassifyObjRole(obj, clsPrefix, passCtx)

            if role == "excluded" or IsExcludedName(fullLow) then
                State.excluded_count = State.excluded_count + 1
            elseif role == "direct_mesh" then
                local okO, owner = Core.SafeCall(obj, "GetOwner")
                if okO and Core.IsValidObj(owner) and IsExcludedActor(owner) then
                    State.excluded_count = State.excluded_count + 1
                else
                    ProcessMeshComponent(obj, Core.IsValidObj(owner) and owner or nil, passCtx)
                end
            elseif role == "light" then
                local lightComp = Core.SafeGet(obj, "LightInstance")
                if Core.IsValidObj(lightComp) then
                    local cAddr = Core.GetAddress(lightComp)
                    if cAddr ~= 0 then
                        local rad = tonumber(Core.SafeGet(obj, "Radius")) or 0
                        local brt = tonumber(Core.SafeGet(obj, "Brightness")) or 0
                        passCtx.lightActors[#passCtx.lightActors + 1] = {
                            addr = cAddr,
                            comp = lightComp,
                            score = (rad > 0) and rad or brt,
                        }
                    end
                end
            else
                ResolveMeshComponents(obj, compScratch)
                for c = 1, #compScratch do
                    ProcessMeshComponent(compScratch[c], obj, passCtx)
                end
            end
        end

        lastIdx = i
        if deadlineClock and ((i - startIdx) % 4 == 3) and os.clock() >= deadlineClock then
            break
        end
    end
    State.pass_processed = lastIdx
    State.counts.meshes_modified = passCtx.modCount
    return lastIdx
end

local function FinalizePass(preset, uniqueObjects, passCtx)
    State.counts.meshes_modified = passCtx.modCount
    local cappedLights = ApplyLightsPass(passCtx.lightActors, passCtx.cmCfg)
    State.registry_class_top = BuildTopClasses(passCtx.classCounts)
    State.pass_in_progress = false
    State.pass_loop_handle = nil

    DebugLog(string.format(
        "CustomMap pass (%s): objects=%d excluded=%d meshes=%d (S=%d M=%d L=%d) lights=%d (capped=%d)",
        tostring(preset), #uniqueObjects, State.excluded_count, passCtx.modCount,
        State.counts.small, State.counts.medium, State.counts.large,
        #passCtx.lightActors, cappedLights))
    return cappedLights
end

function CustomMaps.Apply(preset, cmCfg)
    if not Core then return { active = false } end

    local registry = ResolveObjectRegistry()
    if not Core.IsValidObj(registry) then
        CancelPassLoop()
        State.is_custom_map = false
        State.edit_mode_protected = false
        ResetPassCounters()
        return { active = false, reason = "not_custom_map" }
    end

    State.is_custom_map = true

    local shouldApply, applyReason = ShouldApplyForPreset(preset, cmCfg)
    if not shouldApply then
        State.edit_mode_protected = false
        State.edit_mode_reason = applyReason
        CustomMaps.Restore()
        return { active = false, reason = applyReason }
    end

    local protectEdit = (cmCfg.protect_edit_mode ~= false)
    local isEditMode, editReason = IsEditModeActive()
    State.edit_mode_reason = editReason or "unknown"
    if protectEdit and isEditMode then
        State.edit_mode_protected = true
        CustomMaps.Restore()
        DebugLog("CustomMap pass paused: Lab Edit-Mode detected (" .. tostring(editReason) .. ").")
        return { active = false, edit_mode_protected = true, edit_mode_reason = editReason }
    end
    State.edit_mode_protected = false

    CancelPassLoop()

    -- Snapshot objects from PersistentHandleMap (O(1) subsystem, 0 FindAllOf)
    local rawActors = SnapshotTMapActors(Core.SafeGet(registry, "PersistentHandleMap"), false)
    if #rawActors == 0 then
        rawActors = SnapshotTMapActors(Core.SafeGet(registry, "PersistentHandleMapReverse"), true)
    end

    ResetPassCounters()

    local seenActors = {}
    local uniqueObjects = {}
    for i = 1, #rawActors do
        local a = rawActors[i]
        if Core.IsValidObj(a) and not Core.IsCDO(a) then
            local addr = Core.GetAddress(a)
            if addr ~= 0 and not seenActors[addr] then
                seenActors[addr] = true
                uniqueObjects[#uniqueObjects + 1] = a
            end
        end
    end

    State.registry_actor_count = #uniqueObjects
    if #uniqueObjects == 0 then
        return { active = true, actors = 0, meshes_modified = 0 }
    end

    local passCtx = {
        cmCfg = type(cmCfg) == "table" and cmCfg or {},
        smallMax = tonumber(cmCfg.small_extent_max) or 250.0,
        medMax = tonumber(cmCfg.medium_extent_max) or 600.0,
        ksl = EngineCtx:GetKismetSystemLibrary(),
        seenComps = {},
        compScratch = {},
        lightActors = {},
        classCounts = {},
        classRoleCache = {},
        modCount = 0,
    }

    if #uniqueObjects <= SYNC_BATCH_THRESHOLD then
        ProcessRegistrySlice(uniqueObjects, 1, #uniqueObjects, passCtx, nil)
        local cappedLights = FinalizePass(preset, uniqueObjects, passCtx)
        return {
            active = true,
            actors = #uniqueObjects,
            excluded = State.excluded_count,
            meshes_modified = passCtx.modCount,
            lights_capped = cappedLights,
        }
    end

    -- Large map (>64 objects): strict 2ms GameThread budget per slice to avoid hitches
    local myGen = State.pass_gen
    State.pass_in_progress = true
    local firstCap = math.min(#uniqueObjects, MAX_CHUNK_PER_TICK)
    local firstDone = ProcessRegistrySlice(uniqueObjects, 1, firstCap, passCtx, os.clock() + TICK_BUDGET_SEC)
    State.registry_class_top = BuildTopClasses(passCtx.classCounts)

    local nextIdx = firstDone + 1
    if nextIdx > #uniqueObjects then
        local cappedLights = FinalizePass(preset, uniqueObjects, passCtx)
        return {
            active = true,
            actors = #uniqueObjects,
            excluded = State.excluded_count,
            meshes_modified = passCtx.modCount,
            lights_capped = cappedLights,
        }
    end

    State.pass_loop_handle = Core.LoopGameThread(50, function()
        if myGen ~= State.pass_gen then
            return true
        end
        if nextIdx > #uniqueObjects then
            FinalizePass(preset, uniqueObjects, passCtx)
            return true
        end
        local maxEnd = math.min(#uniqueObjects, nextIdx + MAX_CHUNK_PER_TICK - 1)
        local lastDone = ProcessRegistrySlice(uniqueObjects, nextIdx, maxEnd, passCtx, os.clock() + TICK_BUDGET_SEC)
        nextIdx = lastDone + 1
        if nextIdx > #uniqueObjects then
            FinalizePass(preset, uniqueObjects, passCtx)
            return true
        end
        State.registry_class_top = BuildTopClasses(passCtx.classCounts)
        return false
    end, { no_stagger = true })

    return {
        active = true,
        async_chunked = true,
        actors = #uniqueObjects,
        excluded = State.excluded_count,
        meshes_modified = passCtx.modCount,
        lights_capped = 0,
    }
end

--------------------------------------------------------------------------------
-- Public Lifecycle & Inspect
--------------------------------------------------------------------------------

function CustomMaps.Init(ctx)
    Core = ctx.Core
    EngineCtx = ctx.Engine
    Log = ctx.Log or Log
    DebugLog = ctx.DebugLog or DebugLog
end

function CustomMaps.OnWorldTransition()
    CancelPassLoop()
    State.mesh_originals = {}
    State.light_originals = {}
    State.is_custom_map = false
    State.edit_mode_protected = false
    State.edit_mode_reason = "none"
    State.local_pawn_class = ""
    State.bounds_method = "none"
    ResetPassCounters()
end

function CustomMaps.GetInspectData()
    return {
        is_custom_map = State.is_custom_map,
        edit_mode_protected = State.edit_mode_protected,
        edit_mode_reason = State.edit_mode_reason,
        local_pawn_class = State.local_pawn_class,
        registry_actors = State.registry_actor_count,
        pass_in_progress = State.pass_in_progress,
        pass_processed = State.pass_processed,
        registry_class_top = State.registry_class_top,
        excluded_actors = State.excluded_count,
        bounds_method = State.bounds_method,
        small_meshes = State.counts.small,
        medium_meshes = State.counts.medium,
        large_meshes = State.counts.large,
        meshes_modified = State.counts.meshes_modified,
        creative_lights_total = State.counts.lights_total,
        creative_lights_capped = State.counts.lights_capped,
    }
end

return CustomMaps
