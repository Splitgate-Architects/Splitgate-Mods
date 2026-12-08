-- ============================================================================
-- BetterPerf Module: postprocess.lua
-- Guaranteed Shipping UProperty Fallbacks for Splitgate 2 (UE 5.5.4)
--
-- Covers:
--   1. UCore1047LocalSettings / UGameUserSettings (STRICTLY READ-ONLY diagnostics;
--      never modifies user's saved Video/Resolution/Super-Resolution settings!)
--   2. APostProcessVolume & UPostProcessComponent (incl. ABP_PostProcessVolume_C.PostProcess)
--   3. UCustomLensFlareSubsystem.PostProcessAsset (DataAsset intensity fields)
--   4. APortalWarsWorldSettings / AWorldSettings (diagnostic only)
--
-- Active in `extralow` (when `postprocess.enabled == "auto"`), or whenever `true`.
-- All mutations cache exact original values for lossless `off` / `ultra..low` restore.
-- ============================================================================

local PostProcess = {}

local Core = nil
local EngineCtx = nil
local Log = function() end
local DebugLog = function() end

local State = {
    gus_cdo = nil,
    gus_obj = nil,

    sub_lib = nil,
    clf_sub_class = nil,
    clf_sub = nil,
    clf_orig = {},
    clf_modified = false,

    pp_originals = {},
    pp_last_scan_count = 0,
    pp_modified_count = 0,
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
    local ok, val = pcall(_getField, s, k)
    if ok then return val end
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

local function SafeSetStructBoolOrBit(s, fieldName, boolVal)
    if s == nil then return false end
    local cur = SafeGetField(s, fieldName)
    if type(cur) == "number" then
        return SafeSetField(s, fieldName, boolVal and 1 or 0)
    end
    local ok = SafeSetField(s, fieldName, boolVal == true)
    if ok then return true end
    return SafeSetField(s, fieldName, boolVal and 1 or 0)
end

local function StaticFindSafe(path)
    local ok, obj = pcall(StaticFindObject, path)
    if ok and Core.IsValidObj(obj) then return obj end
    return nil
end

--------------------------------------------------------------------------------
-- 1. UCore1047LocalSettings / UGameUserSettings (Strictly Read-Only)
--------------------------------------------------------------------------------

local function ResolveGameUserSettings()
    if Core.IsValidObj(State.gus_obj) then
        return State.gus_obj
    end
    if not Core.IsValidObj(State.gus_cdo) then
        State.gus_cdo = StaticFindSafe("/Script/Engine.Default__GameUserSettings")
            or StaticFindSafe("/Script/Core1047.Default__Core1047LocalSettings")
    end
    if Core.IsValidObj(State.gus_cdo) then
        local ok, gus = Core.SafeCall(State.gus_cdo, "GetGameUserSettings")
        if ok and Core.IsValidObj(gus) then
            State.gus_obj = gus
            return gus
        end
    end
    local cdoLocal = StaticFindSafe("/Script/Core1047.Default__Core1047LocalSettings")
    if Core.IsValidObj(cdoLocal) then
        local ok2, gus2 = Core.SafeCall(cdoLocal, "GetGameUserSettings")
        if ok2 and Core.IsValidObj(gus2) then
            State.gus_obj = gus2
            return gus2
        end
    end
    return nil
end

local function ReadGusSnapshot(gus)
    if not Core.IsValidObj(gus) then return nil end
    local function callNum(fn)
        local ok, v = Core.SafeCall(gus, fn)
        if ok and type(v) == "number" then return v end
        return nil
    end
    local okVs, vs = Core.SafeCall(gus, "IsVSyncEnabled")
    local okDr, dr = Core.SafeCall(gus, "IsDynamicResolutionEnabled")
    local okFl, fl = Core.SafeCall(gus, "GetFrameRateLimit")
    return {
        vsync = okVs and IsTruthy(vs) or IsTruthy(Core.SafeGet(gus, "bUseVSync")),
        dynamic_res = okDr and IsTruthy(dr) or IsTruthy(Core.SafeGet(gus, "bUseDynamicResolution")),
        frame_rate_limit = (okFl and type(fl) == "number") and fl or Core.SafeGet(gus, "FrameRateLimit"),
        shadow_quality = callNum("GetShadowQuality"),
        post_processing_quality = callNum("GetPostProcessingQuality"),
        visual_effect_quality = callNum("GetVisualEffectQuality"),
        foliage_quality = callNum("GetFoliageQuality"),
        shading_quality = callNum("GetShadingQuality"),
    }
end

--------------------------------------------------------------------------------
-- 2. APostProcessVolume + UPostProcessComponent (FPostProcessSettings)
--------------------------------------------------------------------------------

local PP_FIELD_SPECS = {
    { ovr = "bOverride_MotionBlurAmount",               val = "MotionBlurAmount" },
    { ovr = "bOverride_MotionBlurMax",                  val = "MotionBlurMax" },
    { ovr = "bOverride_LensFlareIntensity",             val = "LensFlareIntensity" },
    { ovr = "bOverride_VignetteIntensity",              val = "VignetteIntensity" },
    { ovr = "bOverride_SceneFringeIntensity",           val = "SceneFringeIntensity" },
    { ovr = "bOverride_FilmGrainIntensity",             val = "FilmGrainIntensity" },
    { ovr = "bOverride_GrainIntensity",                 val = "GrainIntensity" },
    { ovr = "bOverride_BloomIntensity",                 val = "BloomIntensity" },
    { ovr = "bOverride_AmbientOcclusionIntensity",      val = "AmbientOcclusionIntensity" },
    { ovr = "bOverride_ScreenSpaceReflectionIntensity", val = "ScreenSpaceReflectionIntensity" },
}

local function CollectLivePostProcessTargets()
    local targets = {}
    local seen = {}

    local function collectClass(clsName)
        local ok, objs = pcall(FindAllOf, clsName)
        if not ok or type(objs) ~= "table" then return end
        for i = 1, #objs do
            local obj = objs[i]
            if Core.IsValidObj(obj) and not Core.IsCDO(obj) then
                local addr = Core.GetAddress(obj)
                if addr ~= 0 and not seen[addr] then
                    local settings = Core.SafeGet(obj, "Settings")
                    if settings ~= nil then
                        seen[addr] = true
                        targets[#targets + 1] = {
                            addr = addr,
                            obj = obj,
                            settings = settings,
                        }
                    end
                end
            end
        end
    end

    collectClass("PostProcessVolume")
    collectClass("PostProcessComponent")
    State.pp_last_scan_count = #targets
    return targets
end

local function SavePPOriginals(addr, obj, settings)
    local rec = State.pp_originals[addr]
    if rec then return rec end
    local fields = {}
    for i = 1, #PP_FIELD_SPECS do
        local spec = PP_FIELD_SPECS[i]
        fields[spec.ovr] = SafeGetField(settings, spec.ovr)
        fields[spec.val] = SafeGetField(settings, spec.val)
    end
    rec = {
        obj = obj,
        fields = fields,
        modified = false,
    }
    State.pp_originals[addr] = rec
    return rec
end

local function RestorePPTarget(rec)
    if not rec or not Core.IsValidObj(rec.obj) then return false end
    local settings = Core.SafeGet(rec.obj, "Settings")
    if settings == nil then return false end
    local fields = rec.fields
    local restored = false
    for i = 1, #PP_FIELD_SPECS do
        local spec = PP_FIELD_SPECS[i]
        local origOvr = fields[spec.ovr]
        local origVal = fields[spec.val]
        if origOvr ~= nil then
            SafeSetStructBoolOrBit(settings, spec.ovr, IsTruthy(origOvr))
            restored = true
        end
        if origVal ~= nil then
            SafeSetField(settings, spec.val, origVal)
            restored = true
        end
    end
    Core.SafeSet(rec.obj, "Settings", settings)
    rec.modified = false
    return restored
end

local function RestoreAllPostProcessVolumes()
    local restoredCount = 0
    for addr, rec in pairs(State.pp_originals) do
        if rec.modified and RestorePPTarget(rec) then
            restoredCount = restoredCount + 1
        end
        if not Core.IsValidObj(rec.obj) then
            State.pp_originals[addr] = nil
        end
    end
    State.pp_modified_count = 0
    return restoredCount
end

local function ApplyPostProcessVolumes(shouldApply)
    if not shouldApply then
        return RestoreAllPostProcessVolumes()
    end

    local targets = CollectLivePostProcessTargets()
    local modCount = 0
    for i = 1, #targets do
        local t = targets[i]
        local rec = SavePPOriginals(t.addr, t.obj, t.settings)
        local s = t.settings

        for j = 1, #PP_FIELD_SPECS do
            local spec = PP_FIELD_SPECS[j]
            SafeSetStructBoolOrBit(s, spec.ovr, true)
            SafeSetField(s, spec.val, 0.0)
        end

        Core.SafeSet(t.obj, "Settings", s)
        rec.modified = true
        modCount = modCount + 1
    end

    State.pp_modified_count = modCount
    DebugLog(string.format("PostProcess pass: %d/%d volumes/components zeroed.", modCount, #targets))
    return modCount
end

--------------------------------------------------------------------------------
-- 3. UCustomLensFlareSubsystem
--------------------------------------------------------------------------------

local function ResolveCustomLensFlareSub()
    if Core.IsValidObj(State.clf_sub) then
        return State.clf_sub
    end
    if not Core.IsValidObj(State.sub_lib) then
        State.sub_lib = StaticFindSafe("/Script/Engine.Default__SubsystemBlueprintLibrary")
    end
    if not Core.IsValidObj(State.clf_sub_class) then
        State.clf_sub_class = StaticFindSafe("/Script/RenderFramework1047.CustomLensFlareSubsystem")
    end
    if Core.IsValidObj(State.sub_lib) and Core.IsValidObj(State.clf_sub_class) then
        local ok, sub = Core.SafeCall(State.sub_lib, "GetEngineSubsystem", State.clf_sub_class)
        if ok and Core.IsValidObj(sub) then
            State.clf_sub = sub
            return sub
        end
    end
    return nil
end

local CLF_FIELDS = { "Intensity", "GhostIntensity", "HaloIntensity", "GlareIntensity" }

local function RestoreCustomLensFlare()
    if not State.clf_modified then return false end
    local restored = 0
    for addr, rec in pairs(State.clf_orig) do
        if rec and Core.IsValidObj(rec.asset) then
            for i = 1, #CLF_FIELDS do
                local f = CLF_FIELDS[i]
                if rec.vals[f] ~= nil then
                    Core.SafeSet(rec.asset, f, rec.vals[f])
                end
            end
            restored = restored + 1
        else
            State.clf_orig[addr] = nil
        end
    end
    State.clf_modified = false
    return restored > 0
end

local function ApplyCustomLensFlare(shouldApply, ppCfg)
    if not shouldApply or type(ppCfg) ~= "table" or ppCfg.disable_custom_lens_flare == false then
        return RestoreCustomLensFlare()
    end
    local sub = ResolveCustomLensFlareSub()
    if not Core.IsValidObj(sub) then return false end
    local asset = Core.SafeGet(sub, "PostProcessAsset")
    if not Core.IsValidObj(asset) then return false end

    local addr = Core.GetAddress(asset)
    if addr == 0 then return false end
    if not State.clf_orig[addr] then
        local vals = {}
        for i = 1, #CLF_FIELDS do
            local f = CLF_FIELDS[i]
            vals[f] = Core.SafeGet(asset, f)
        end
        State.clf_orig[addr] = { asset = asset, vals = vals }
    end

    for i = 1, #CLF_FIELDS do
        Core.SafeSet(asset, CLF_FIELDS[i], 0.0)
    end
    State.clf_modified = true
    return true
end

--------------------------------------------------------------------------------
-- 4. APortalWarsWorldSettings (Strictly Read-Only Diagnostics)
--------------------------------------------------------------------------------

local function ResolveWorldSettings()
    local world = EngineCtx and EngineCtx:GetWorld(false) or nil
    if not Core.IsValidObj(world) then return nil end
    local ok, ws = Core.SafeCall(world, "K2_GetWorldSettings")
    if ok and Core.IsValidObj(ws) then return ws end
    return nil
end

--------------------------------------------------------------------------------
-- Public Lifecycle
--------------------------------------------------------------------------------

local function ShouldApplyForPreset(preset, ppCfg)
    if preset == "off" then return false end
    if type(ppCfg) ~= "table" then return (preset == "extralow") end
    if ppCfg.enabled == false then return false end
    if ppCfg.enabled == true then return true end
    -- "auto": active only in extralow so ultra/high/medium/low stay true to UE5 scalability
    return (preset == "extralow")
end

function PostProcess.Init(ctx)
    Core = ctx.Core
    EngineCtx = ctx.Engine
    Log = ctx.Log or Log
    DebugLog = ctx.DebugLog or DebugLog
end

function PostProcess.Apply(preset, ppCfg)
    if not Core then return {} end
    local shouldApply = ShouldApplyForPreset(preset, ppCfg)
    if not shouldApply then
        PostProcess.Restore()
        return { pp_modified = 0, pp_scanned = State.pp_last_scan_count, custom_lens_flare = false }
    end
    local ppCount = ApplyPostProcessVolumes(true)
    local clfApplied = ApplyCustomLensFlare(true, ppCfg)
    return {
        pp_modified = ppCount,
        pp_scanned = State.pp_last_scan_count,
        custom_lens_flare = clfApplied,
    }
end

function PostProcess.Restore()
    if not Core then return end
    RestoreAllPostProcessVolumes()
    RestoreCustomLensFlare()
end

function PostProcess.OnWorldTransition()
    State.pp_originals = {}
    State.pp_last_scan_count = 0
    State.pp_modified_count = 0
end

function PostProcess.GetInspectData()
    local gus = ResolveGameUserSettings()
    local ws = ResolveWorldSettings()
    return {
        pp_volumes_scanned = State.pp_last_scan_count,
        pp_volumes_modified = State.pp_modified_count,
        custom_lens_flare_modified = State.clf_modified,
        game_user_settings_read_only = ReadGusSnapshot(gus),
        world_settings_read_only = Core.IsValidObj(ws) and {
            volumetric_lightmap_loading_range = Core.SafeGet(ws, "VolumetricLightmapLoadingRange"),
            visibility_inner_intensity_override = Core.SafeGet(ws, "VisibilityInnerIntensityOverride"),
            outline_intensity_override = Core.SafeGet(ws, "OutlineIntensityOverride"),
            visor_intensity_override = Core.SafeGet(ws, "VisorIntensityOverride"),
        } or nil,
    }
end

return PostProcess
