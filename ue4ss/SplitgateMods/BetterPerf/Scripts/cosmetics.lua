-- ============================================================================
-- BetterPerf Module: cosmetics.lua
-- Verified Cosmetic Tick Census (Strict Allowlist + Do-Not-Throttle Guard)
-- Target: Splitgate 2 / Splitgate: Arena Reloaded (UE 5.5.4)
--
-- Runs ONCE after OnWorldTransition / preset change (NEVER in a polling loop!).
-- Allowlist:
--   1. APortalWarsUltraDynamicSky                     -> 0.15s
--   2. AGF1047InstancedMeshMover / SplineMeshMover    -> 0.08s + bOnlyUpdateWhenVisible=true
--   3. UGF1047CrowdSubsystem.CrowdActors (NO audio!)  -> 0.10s
--   4. BP_LIT_* (LightFixture/ShaderLight/FogPlane/EmissiveFixture_V2) -> 0.10s
--   5. AGF1047EyeTrackingActor                        -> 0.10s
--   6. BP_Celebration_Fireworks_C (potato ONLY)       -> 0.15s
-- ============================================================================

local Cosmetics = {}

local Core = nil
local EngineCtx = nil
local Log = function() end
local DebugLog = function() end

local State = {
    sub_lib = nil,
    crowd_sub_class = nil,
    ak_comp_class = nil,
    crowd_emitter_class = nil,

    active = false,
    throttled_count = 0,
    skipped_unsafe_count = 0,
    class_counts = {},

    originals = {},
}

--------------------------------------------------------------------------------
-- Zero-Closure Helpers
--------------------------------------------------------------------------------

local function _getField(s, k)
    return s[k]
end

local function _setField(s, k, v)
    s[k] = v
end

local function SafeGetField(s, k)
    if s == nil then return nil end
    local ok, v = pcall(_getField, s, k)
    if ok then return v end
    return nil
end

local function SafeSetField(s, k, v)
    if s == nil then return false end
    local ok = pcall(_setField, s, k, v)
    return ok == true
end

local function IsTruthy(v)
    return v == true or (type(v) == "number" and v ~= 0)
end

local function StaticFindSafe(path)
    local ok, obj = pcall(StaticFindObject, path)
    if ok and Core.IsValidObj(obj) then return obj end
    return nil
end

local function EnsureClasses()
    if not Core.IsValidObj(State.sub_lib) then
        State.sub_lib = StaticFindSafe("/Script/Engine.Default__SubsystemBlueprintLibrary")
    end
    if not Core.IsValidObj(State.crowd_sub_class) then
        State.crowd_sub_class = StaticFindSafe("/Script/GameFramework1047.GF1047CrowdSubsystem")
    end
    if not Core.IsValidObj(State.ak_comp_class) then
        State.ak_comp_class = StaticFindSafe("/Script/AudioFramework1047.AF1047AkComponent")
    end
    if not Core.IsValidObj(State.crowd_emitter_class) then
        State.crowd_emitter_class = StaticFindSafe("/Script/GameFramework1047.GF1047CrowdEmitter")
    end
end

--------------------------------------------------------------------------------
-- Hard Do-Not-Throttle Safety Guard
--------------------------------------------------------------------------------

local FORBIDDEN_SUBSTRINGS = {
    "portalwarsc",
    "character",
    "gf1047portal",
    "portalwall",
    "levelportal",
    "projectile",
    "grenade",
    "grapplinghook",
    "vehicle",
    "gameplaycuenotify",
    "akcomponent",
    "crowdemitter",
    "obstruction",
    "gamestate",
    "playerstate",
    "tickmanager",
    "playercontroller",
    "aicontroller",
    "playerstart",
    "objective",
    "weapon",
    "itempickup",
    "itempad",
}

local function IsUnsafeToThrottle(actor, audioCompAddr)
    if not Core.IsValidObj(actor) or Core.IsCDO(actor) then
        return true
    end

    local addr = Core.GetAddress(actor)
    if addr == 0 then return true end
    if audioCompAddr and addr == audioCompAddr then return true end

    -- Never throttle replicated gameplay actors
    local bRep = Core.SafeGet(actor, "bReplicates")
    if IsTruthy(bRep) then
        return true
    end

    -- Never throttle CrowdEmitter or any actor carrying audio components
    if Core.IsValidObj(State.crowd_emitter_class) and Core.IsA(actor, State.crowd_emitter_class) then
        return true
    end
    if Core.IsValidObj(Core.SafeGet(actor, "AudioComponent")) then
        return true
    end
    if Core.IsValidObj(State.ak_comp_class) then
        local okAk, akComp = Core.SafeCall(actor, "GetComponentByClass", State.ak_comp_class)
        if okAk and Core.IsValidObj(akComp) then
            return true
        end
    end

    local full = Core.GetObjFullName(actor):lower()
    for i = 1, #FORBIDDEN_SUBSTRINGS do
        if full:find(FORBIDDEN_SUBSTRINGS[i], 1, true) ~= nil then
            return true
        end
    end
    return false
end

--------------------------------------------------------------------------------
-- TickInterval Read / Write / Restore
--------------------------------------------------------------------------------

local function ReadTickInterval(actor)
    local ok, val = Core.SafeCall(actor, "GetActorTickInterval")
    if ok and type(val) == "number" then
        return val
    end
    local pat = Core.SafeGet(actor, "PrimaryActorTick")
    local ti = SafeGetField(pat, "TickInterval")
    if type(ti) == "number" then return ti end
    return nil
end

local function WriteTickInterval(actor, interval)
    local ok = Core.SafeCall(actor, "SetActorTickInterval", interval)
    if ok then return true end
    local pat = Core.SafeGet(actor, "PrimaryActorTick")
    if pat ~= nil and SafeSetField(pat, "TickInterval", interval) then
        Core.SafeSet(actor, "PrimaryActorTick", pat)
        return true
    end
    return false
end

local function SaveAndThrottle(actor, tag, interval, setOnlyVisible)
    local addr = Core.GetAddress(actor)
    if addr == 0 then return false end

    local rec = State.originals[addr]
    if not rec then
        rec = {
            actor = actor,
            tag = tag,
            orig_tick_interval = ReadTickInterval(actor),
            orig_only_visible = setOnlyVisible and Core.SafeGet(actor, "bOnlyUpdateWhenVisible") or nil,
            had_only_visible = setOnlyVisible == true,
            modified = false,
        }
        State.originals[addr] = rec
    end

    local okWrite = WriteTickInterval(actor, interval)
    if setOnlyVisible then
        local curVis = Core.SafeGet(actor, "bOnlyUpdateWhenVisible")
        if type(curVis) == "number" then
            Core.SafeSet(actor, "bOnlyUpdateWhenVisible", 1)
        else
            Core.SafeSet(actor, "bOnlyUpdateWhenVisible", true)
        end
    end

    if okWrite then
        rec.modified = true
        State.class_counts[tag] = (State.class_counts[tag] or 0) + 1
        return true
    end
    return false
end

local function RestoreRecord(rec)
    if not rec or not rec.modified then return false end
    local actor = rec.actor
    if not Core.IsValidObj(actor) then
        rec.modified = false
        return false
    end
    if type(rec.orig_tick_interval) == "number" then
        WriteTickInterval(actor, rec.orig_tick_interval)
    end
    if rec.had_only_visible and rec.orig_only_visible ~= nil then
        Core.SafeSet(actor, "bOnlyUpdateWhenVisible", rec.orig_only_visible)
    end
    rec.modified = false
    return true
end

function Cosmetics.Restore()
    if not Core then return 0 end
    local restored = 0
    for addr, rec in pairs(State.originals) do
        if RestoreRecord(rec) then restored = restored + 1 end
        if not Core.IsValidObj(rec.actor) then State.originals[addr] = nil end
    end
    State.active = false
    State.throttled_count = 0
    State.skipped_unsafe_count = 0
    State.class_counts = {}
    return restored
end

--------------------------------------------------------------------------------
-- Apply Census Pass
--------------------------------------------------------------------------------

local function ShouldRunForPreset(preset, cosCfg)
    if preset == "off" then return false end
    if type(cosCfg) ~= "table" then
        return (preset == "extralow")
    end
    if cosCfg.enabled == false then return false end
    if cosCfg.enabled == true then return true end
    -- "auto" mode: active in extralow so ultra/high/medium/low stay true to UE5 scalability
    return (preset == "extralow")
end

local function ProcessList(objs, tag, interval, setOnlyVisible, audioCompAddr)
    if type(objs) ~= "table" then return 0 end
    local count = 0
    for i = 1, #objs do
        local actor = objs[i]
        if Core.IsValidObj(actor) and not Core.IsCDO(actor) then
            if IsUnsafeToThrottle(actor, audioCompAddr) then
                State.skipped_unsafe_count = State.skipped_unsafe_count + 1
            elseif SaveAndThrottle(actor, tag, interval, setOnlyVisible) then
                count = count + 1
            end
        end
    end
    return count
end

local function FindAllSafe(className)
    local ok, objs = pcall(FindAllOf, className)
    if ok and type(objs) == "table" then return objs end
    return nil
end

function Cosmetics.Apply(preset, cosCfg)
    if not Core then return { active = false } end
    EnsureClasses()

    if not ShouldRunForPreset(preset, cosCfg) then
        Cosmetics.Restore()
        return { active = false, reason = preset == "off" and "off" or "disabled_for_preset" }
    end

    State.active = true
    State.throttled_count = 0
    State.skipped_unsafe_count = 0
    State.class_counts = {}

    local total = 0

    -- 1. APortalWarsUltraDynamicSky -> 0.15s
    total = total + ProcessList(FindAllSafe("PortalWarsUltraDynamicSky"), "UltraDynamicSky", 0.15, false, nil)

    -- 2. AGF1047InstancedMeshMover & AGF1047SplineMeshMover -> 0.08s + bOnlyUpdateWhenVisible=true
    total = total + ProcessList(FindAllSafe("GF1047InstancedMeshMover"), "InstancedMeshMover", 0.08, true, nil)
    total = total + ProcessList(FindAllSafe("GF1047SplineMeshMover"), "SplineMeshMover", 0.08, true, nil)

    -- 3. UGF1047CrowdSubsystem.CrowdActors -> 0.10s (strictly excluding audio!)
    local world = EngineCtx and EngineCtx:GetWorld(false) or nil
    if Core.IsValidObj(world) and Core.IsValidObj(State.sub_lib) and Core.IsValidObj(State.crowd_sub_class) then
        local okSub, crowdSub = Core.SafeCall(State.sub_lib, "GetWorldSubsystem", world, State.crowd_sub_class)
        if okSub and Core.IsValidObj(crowdSub) and not Core.IsCDO(crowdSub) then
            local audioComp = Core.SafeGet(crowdSub, "CrowdAudioComponent")
            local audioAddr = Core.IsValidObj(audioComp) and Core.GetAddress(audioComp) or nil
            local crowdArr = Core.SafeGet(crowdSub, "CrowdActors")
            if crowdArr ~= nil then
                local crowdActors = Core.SnapshotTArray(crowdArr)
                total = total + ProcessList(crowdActors, "CrowdActors", 0.10, false, audioAddr)
            end
        end
    end

    -- 4. BP_LIT_* decorative light/fog/emissive fixtures -> 0.10s
    total = total + ProcessList(FindAllSafe("BP_LIT_LightFixtureBase_C"), "BP_LIT_LightFixtureBase", 0.10, false, nil)
    total = total + ProcessList(FindAllSafe("BP_LIT_ShaderLight_C"), "BP_LIT_ShaderLight", 0.10, false, nil)
    total = total + ProcessList(FindAllSafe("BP_LIT_FogPlane_C"), "BP_LIT_FogPlane", 0.10, false, nil)
    total = total + ProcessList(FindAllSafe("BP_LIT_EmissiveFixture_V2__C"), "BP_LIT_EmissiveFixture_V2", 0.10, false, nil)

    -- 5. AGF1047EyeTrackingActor -> 0.10s
    total = total + ProcessList(FindAllSafe("GF1047EyeTrackingActor"), "EyeTrackingActor", 0.10, false, nil)

    -- 6. BP_Celebration_Fireworks_C -> extralow ONLY (0.15s)
    if preset == "extralow" then
        total = total + ProcessList(FindAllSafe("BP_Celebration_Fireworks_C"), "Fireworks", 0.15, false, nil)
    else
        for _, rec in pairs(State.originals) do
            if rec.tag == "Fireworks" and rec.modified then
                RestoreRecord(rec)
            end
        end
    end

    State.throttled_count = total
    DebugLog(string.format("Cosmetics census (%s): throttled=%d, skipped_unsafe=%d",
        tostring(preset), total, State.skipped_unsafe_count))

    return {
        active = true,
        throttled = total,
        skipped_unsafe = State.skipped_unsafe_count,
        by_class = State.class_counts,
    }
end

--------------------------------------------------------------------------------
-- Public Lifecycle & Inspect
--------------------------------------------------------------------------------

function Cosmetics.Init(ctx)
    Core = ctx.Core
    EngineCtx = ctx.Engine
    Log = ctx.Log or Log
    DebugLog = ctx.DebugLog or DebugLog
end

function Cosmetics.OnWorldTransition()
    State.originals = {}
    State.active = false
    State.throttled_count = 0
    State.skipped_unsafe_count = 0
    State.class_counts = {}
end

function Cosmetics.GetInspectData()
    return {
        active = State.active,
        throttled_count = State.throttled_count,
        skipped_unsafe_count = State.skipped_unsafe_count,
        by_class = State.class_counts,
    }
end

return Cosmetics
