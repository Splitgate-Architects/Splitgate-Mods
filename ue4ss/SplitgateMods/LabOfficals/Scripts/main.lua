-- =============================================================================
-- LabOfficals - Unlock "The Lab" Map Editor on Official Maps
-- Target: Splitgate 2 / Splitgate: Arena Reloaded (UE 5.5.4 / RE-UE4SS v4.0.0)
-- Architecture: Reborn Core v2.0.0 + Zero-Lua-ABI Native Sidecar DLL
--
-- Root Cause Fixed:
--   UCF1047EditTimeSpawnSelectionComponent::ChoosePlayerStart queries
--   UGF1047ActorCacheSubsystem::GetActorsOfClass(ACF1047EditTimePlayerStart).
--   Official Arena/Onslaught/BR maps have 0 ACF1047EditTimePlayerStart actors
--   (they have AGF1047PlayerStart actors instead), causing ChoosePlayerStart
--   to return nullptr -> no BP_EditPawn_C -> PC enters NAME_Spectating ->
--   UCF1047EditToolsComponent calls ClientSetEditMode(false, true) 2ms later.
--
--   labofficals_native.dll installs a surgical 5-byte call-site hook on that
--   GetActorsOfClass call (dynamically resolved, zero hardcoded RVAs) that
--   falls back to AGF1047PlayerStart / APlayerStart ONLY when the map has 0
--   ACF1047EditTimePlayerStart actors. All 4 Canvas maps and Play-Test mode
--   stay 100% vanilla, and saved World.cf1047 preserves official
--   metaData.mapDataAssetName (e.g. "MapData_Eden") for P2P Custom Games.
-- =============================================================================

local MOD_NAME = "LabOfficals"
local MOD_VERSION = "1.0.0"

local function BootstrapShared()
    local base = nil
    for entry in (package.path or ""):gmatch("[^;]+") do
        local norm = entry:gsub("\\", "/")
        local root = norm:match("^(.-/SplitgateMods)/" .. MOD_NAME .. "/[Ss]cripts/")
            or norm:match("^(.-/Mods)/" .. MOD_NAME .. "/[Ss]cripts/")
        if root and #root > 0 then base = root; break end
    end
    base = base or "SplitgateMods"
    package.path = base .. "/shared/?.lua;" .. base .. "/" .. MOD_NAME .. "/Scripts/?.lua;" .. (package.path or "")
    return base .. "/" .. MOD_NAME .. "/"
end

local MOD_DIR = BootstrapShared()
local MOD_DIR_NORM = MOD_DIR:gsub("\\", "/")
if not MOD_DIR_NORM:match("/$") then MOD_DIR_NORM = MOD_DIR_NORM .. "/" end

local CONFIG_PATH = MOD_DIR_NORM .. "config.json"
local NATIVE_STATUS_PATH = MOD_DIR_NORM .. "_runtime/status.json"
local NATIVE_DLL_PATH = (MOD_DIR_NORM .. "labofficals_native.dll"):gsub("/", "\\")

local Core = require("sg2_core")

local function Log(msg)
    print("[" .. MOD_NAME .. "] " .. tostring(msg) .. "\n")
end

local EngineCtx = Core.CreateEngineContext(Log)

-- -----------------------------------------------------------------------------
-- 1. Configuration
-- -----------------------------------------------------------------------------
local FALLBACK_CONFIG = {
    enabled = true,
    unlock_builder_tools = true,
    unlock_movement = true,
    unlock_build_bounds = true,
    unlock_save_official = true,
    unlock_canvas_picker = false,
    default_bounds_extent = 25600,
    debug_logging = false,
}

local Config = {}

local function LoadConfig()
    Config = Core.LoadJsonConfig(CONFIG_PATH, FALLBACK_CONFIG, Log) or {}
    for k, v in pairs(FALLBACK_CONFIG) do
        if Config[k] == nil then
            Config[k] = v
        end
    end
    return Config
end

local function DebugLog(msg)
    if Config.debug_logging then
        Log("[DEBUG] " .. tostring(msg))
    end
end

-- -----------------------------------------------------------------------------
-- 2. Zero-Lua-ABI Native Sidecar DLL Bridge (`package.loadlib`)
-- -----------------------------------------------------------------------------
local Native = {
    loaded = false,
    failed = false,
    loadError = "",
    fnInit = nil,
    fnEnable = nil,
    fnDisable = nil,
    fnStatus = nil,
    fnShutdown = nil,
    lastStatus = nil,
}

local function ReadNativeStatus()
    local st = Core.ReadJsonFile(NATIVE_STATUS_PATH)
    if type(st) == "table" then
        Native.lastStatus = st
        return st
    end
    return Native.lastStatus
end

local function InitNativeBridge()
    if Native.loaded then return true end
    if Native.failed then return false end

    if not Core.FileExists(NATIVE_DLL_PATH) then
        Native.failed = true
        Native.loadError = "Missing native DLL: " .. tostring(NATIVE_DLL_PATH)
        Log("ERROR: " .. Native.loadError)
        Core.RecordEvent(MOD_NAME, "Native DLL missing", { path = NATIVE_DLL_PATH })
        return false
    end

    local fInit, errInit = package.loadlib(NATIVE_DLL_PATH, "lo_init")
    local fEnable, errEnable = package.loadlib(NATIVE_DLL_PATH, "lo_enable")
    local fDisable, errDisable = package.loadlib(NATIVE_DLL_PATH, "lo_disable")
    local fStatus, errStatus = package.loadlib(NATIVE_DLL_PATH, "lo_status")
    local fShutdown = package.loadlib(NATIVE_DLL_PATH, "lo_shutdown")

    if type(fInit) ~= "function" or type(fEnable) ~= "function" or type(fDisable) ~= "function" then
        Native.failed = true
        Native.loadError = tostring(errInit or errEnable or errDisable or errStatus or "package.loadlib failed")
        Log("ERROR: Failed to load labofficals_native.dll exports: " .. Native.loadError)
        Core.RecordEvent(MOD_NAME, "Native DLL load failed", { error = Native.loadError })
        return false
    end

    Native.fnInit = fInit
    Native.fnEnable = fEnable
    Native.fnDisable = fDisable
    Native.fnStatus = fStatus
    Native.fnShutdown = fShutdown
    Native.loaded = true
    Native.loadError = ""

    local okCall, callErr = pcall(Native.fnInit)
    if not okCall then
        Native.failed = true
        Native.loaded = false
        Native.loadError = tostring(callErr)
        Log("ERROR: lo_init threw: " .. Native.loadError)
        return false
    end

    local st = ReadNativeStatus()
    if st and st.ok then
        Log(string.format(
            "Native hook active (scan=%.2fms | call=%s | getActors=%s | gfStart=%s)",
            tonumber(st.scan_ms) or 0,
            tostring(st.choose_player_start_call_rva),
            tostring(st.get_actors_of_class_rva),
            tostring(st.gf_player_start_class_rva)))
        Core.RecordEvent(MOD_NAME, "Native ChoosePlayerStart hook installed", {
            scan_ms = st.scan_ms,
            call_rva = st.choose_player_start_call_rva,
            gf_start_rva = st.gf_player_start_class_rva,
        })
        return true
    else
        Native.loadError = tostring((st and st.error) or "lo_init returned ok=false")
        Log("WARNING: Native hook init failed: " .. Native.loadError)
        Core.RecordEvent(MOD_NAME, "Native hook init failed", { error = Native.loadError })
        return false
    end
end

local function ShouldNativeHookBeEnabled()
    return (Config.enabled == true) and (Config.unlock_movement == true or Config.unlock_builder_tools == true)
end

local function SyncNativeHookState()
    if not Native.loaded and not Native.failed then
        InitNativeBridge()
    end
    if not Native.loaded then return false end

    local wantEnable = ShouldNativeHookBeEnabled()
    if wantEnable and Native.fnEnable then
        pcall(Native.fnEnable)
    elseif (not wantEnable) and Native.fnDisable then
        pcall(Native.fnDisable)
    end
    local st = ReadNativeStatus()
    return (st and st.ok == true) or false
end

local function RefreshNativeStatus()
    if Native.loaded and Native.fnStatus then
        pcall(Native.fnStatus)
    end
    return ReadNativeStatus()
end

-- -----------------------------------------------------------------------------
-- 3. Safe Reflection Helpers
-- -----------------------------------------------------------------------------
local function SafeFullName(obj)
    if not Core.IsValidObj(obj) then return nil end
    local ok, s = pcall(function() return obj:GetFullName() end)
    return ok and s or nil
end

local function SafeClassName(obj)
    if not Core.IsValidObj(obj) then return nil end
    local ok, s = pcall(function()
        local cls = obj:GetClass()
        return cls and cls:GetFName():ToString() or nil
    end)
    return ok and s or nil
end

local function SafeFName(val)
    if val == nil then return nil end
    if type(val) == "string" then return val end
    local ok, s = pcall(function() return val:ToString() end)
    return ok and s or tostring(val)
end

local function SafeVec(v)
    if not v then return nil end
    local ok, res = pcall(function()
        return {
            x = math.floor((tonumber(v.X) or 0) * 100) / 100,
            y = math.floor((tonumber(v.Y) or 0) * 100) / 100,
            z = math.floor((tonumber(v.Z) or 0) * 100) / 100,
        }
    end)
    return ok and res or nil
end

local function SafeActorLoc(actor)
    if not Core.IsValidObj(actor) then return nil end
    local ok, loc = Core.SafeCall(actor, "K2_GetActorLocation")
    if ok and loc then return SafeVec(loc) end
    return nil
end

-- -----------------------------------------------------------------------------
-- 4. O(1) Lab Context Detection (Zero FindAllOf in Polling Loop!)
-- -----------------------------------------------------------------------------
local State = {
    inLab = false,
    isOfficialMap = false,
    mapPath = "",
    mapDataName = "",
    sessionApplied = false,
    sessionNotified = false,
    boundsAdjusted = false,
    saveGuardApplied = false,
    lastPawnClass = nil,
    lastEditMode = nil,
    lastSaveAllowed = nil,
    lastSnapshot = nil,
}

local function DetectLabContextO1()
    local world = EngineCtx:GetWorld()
    if not Core.IsValidObj(world) then
        return { valid = false, inLab = false, isCanvas = false, isOfficial = false, mapPath = "", mapDataName = "", gameVariant = "" }
    end

    local mapPath = SafeFullName(world) or ""
    local gs = EngineCtx:GetGameState()
    local gvFull = ""
    local mapDataName = ""

    if Core.IsValidObj(gs) then
        local gv = Core.SafeGet(gs, "GameVariant")
        if Core.IsValidObj(gv) then
            gvFull = SafeFullName(gv) or ""
        end
        local md = Core.SafeGet(gs, "MapData")
        if Core.IsValidObj(md) then
            local mdFull = SafeFullName(md) or ""
            mapDataName = mdFull:match("([^%.]+)$") or mdFull
        end
    end

    local inLab = (gvFull:find("GV_Creative", 1, true) ~= nil)
    local isCanvas = (mapPath:find("MAP_Creative_", 1, true) ~= nil)
        or (mapDataName:find("MapData_Creative_", 1, true) ~= nil)
    local isFrontend = (mapPath:find("MainMenu", 1, true) ~= nil)
        or (mapPath:find("Frontend", 1, true) ~= nil)
    local isOfficial = inLab and (not isCanvas) and (not isFrontend)

    return {
        valid = true,
        world = world,
        gs = gs,
        inLab = inLab,
        isCanvas = isCanvas,
        isOfficial = isOfficial,
        mapPath = mapPath,
        mapDataName = mapDataName,
        gameVariant = gvFull,
    }
end

-- O(1) controller component lookup via StaticFindObject + GetComponentByClass
local CachedClasses = {
    editState = nil,
    editTools = nil,
}

local function GetCachedClass(key, fullPath)
    if CachedClasses[key] and Core.IsValidObj(CachedClasses[key]) then
        return CachedClasses[key]
    end
    local ok, cls = pcall(StaticFindObject, fullPath)
    if ok and Core.IsValidObj(cls) then
        CachedClasses[key] = cls
        return cls
    end
    return nil
end

local function GetControllerEditComponentsO1(pc)
    if not Core.IsValidObj(pc) then return nil, nil end
    local editState, editTools = nil, nil
    local clsES = GetCachedClass("editState", "/Script/CreativeFramework1047.CF1047EditStateComponent")
    if clsES then
        local ok, comp = Core.SafeCall(pc, "GetComponentByClass", clsES)
        if ok and Core.IsValidObj(comp) then editState = comp end
    end
    local clsET = GetCachedClass("editTools", "/Script/CreativeFramework1047.CF1047EditToolsComponent")
    if clsET then
        local ok, comp = Core.SafeCall(pc, "GetComponentByClass", clsET)
        if ok and Core.IsValidObj(comp) then editTools = comp end
    end
    return editState, editTools
end

-- -----------------------------------------------------------------------------
-- 5. Official Map Lab Runtime Enhancer (Bounds + Save Guard, O(1))
-- -----------------------------------------------------------------------------
local function ApplyOfficialLabEnhancements(ctx, forceLog)
    if not Config.enabled then return false end
    local pc = Core.GetLocalPlayerController(false, Log)
    if not Core.IsValidObj(pc) then return false end

    local pawn = Core.SafeGet(pc, "AcknowledgedPawn")
    if not Core.IsValidObj(pawn) then
        pawn = Core.SafeGet(pc, "Pawn")
    end

    local pawnClass = SafeClassName(pawn)
    State.lastPawnClass = pawnClass

    local editState, editTools = GetControllerEditComponentsO1(pc)
    local saveAllowed = nil
    local isHudShown = nil
    local isSpectating = nil

    if Core.IsValidObj(editState) then
        local settings = Core.SafeGet(editState, "EditStateSettings")
        if Core.IsValidObj(settings) then
            saveAllowed = Core.SafeGet(settings, "bCurrentWorldSaveAllowed")
            if Config.unlock_save_official and saveAllowed == false then
                local okSet = Core.SafeSet(settings, "bCurrentWorldSaveAllowed", true)
                if okSet then
                    saveAllowed = true
                    State.saveGuardApplied = true
                    Log("Forced EditStateSettings.bCurrentWorldSaveAllowed = true on official map.")
                    Core.RecordEvent(MOD_NAME, "Forced bCurrentWorldSaveAllowed = true", { map = ctx.mapDataName })
                end
            end
        end
    end

    if Core.IsValidObj(editTools) then
        local fn = Core.SafeGet(editTools, "EditToolsFieldNotifies")
        if Core.IsValidObj(fn) then
            isHudShown = Core.SafeGet(fn, "bIsEditingHUDShown")
            isSpectating = Core.SafeGet(fn, "bIsSpectating")
        end
    end

    State.lastSaveAllowed = saveAllowed
    State.lastEditMode = (isHudShown == true and isSpectating ~= true)

    -- Bounds guard: UCF1047SpectatorPawnMovement defaults to (1e6, 1e6, 5e5) cm,
    -- so only expand if any axis is smaller than configured default_bounds_extent.
    local boundsExpanded = false
    if Config.unlock_build_bounds and Core.IsValidObj(pawn) then
        local moveComp = Core.SafeGet(pawn, "MovementComponent")
        if Core.IsValidObj(moveComp) then
            local wb = Core.SafeGet(moveComp, "WorldBounds")
            local targetExt = tonumber(Config.default_bounds_extent) or 25600
            if wb and targetExt > 0 then
                local curX = tonumber(wb.X) or 0
                local curY = tonumber(wb.Y) or 0
                local curZ = tonumber(wb.Z) or 0
                if curX < targetExt or curY < targetExt or curZ < targetExt then
                    local okW = pcall(function()
                        wb.X = math.max(curX, targetExt)
                        wb.Y = math.max(curY, targetExt)
                        wb.Z = math.max(curZ, targetExt)
                        moveComp.WorldBounds = wb
                    end)
                    if okW then
                        boundsExpanded = true
                        State.boundsAdjusted = true
                        DebugLog(string.format("Expanded SpectatorPawnMovement.WorldBounds to >= %.0f", targetExt))
                    end
                end
            end
        end
    end

    local editPawnReady = Core.IsValidObj(pawn) and (pawnClass ~= nil)
    if editPawnReady and not State.sessionApplied then
        State.sessionApplied = true
        local st = RefreshNativeStatus()
        local hits = (st and tonumber(st.fallback_hits)) or 0
        local kind = (st and st.last_fallback_kind) or "none"
        local cnt = (st and tonumber(st.last_fallback_count)) or 0
        local label = (ctx.mapDataName ~= "" and ctx.mapDataName) or ctx.mapPath

        Log(string.format(
            "Official Map Lab ACTIVE: map=%s | pawn=%s | hud=%s | save=%s | nativeFallback=%s(%d, hits=%d)",
            tostring(label), tostring(pawnClass), tostring(isHudShown),
            tostring(saveAllowed), tostring(kind), cnt, hits))

        Core.RecordEvent(MOD_NAME, "Official Map Lab active: " .. tostring(label), {
            map = ctx.mapDataName,
            pawn = pawnClass,
            hud_shown = isHudShown,
            save_allowed = saveAllowed,
            fallback_kind = kind,
            fallback_count = cnt,
            fallback_hits = hits,
            bounds_expanded = boundsExpanded,
        })

        if not State.sessionNotified then
            State.sessionNotified = true
            Core.ChatLocal(MOD_NAME, string.format(
                "Unlocked The Lab on %s (%s x%d | Save=%s)",
                tostring(label), tostring(kind), cnt, tostring(saveAllowed)), { always_show = true })
        end
    elseif forceLog then
        Log(string.format(
            "Apply check: map=%s | pawn=%s | editState=%s | editTools=%s | hud=%s | save=%s",
            tostring(ctx.mapDataName), tostring(pawnClass),
            tostring(Core.IsValidObj(editState)), tostring(Core.IsValidObj(editTools)),
            tostring(isHudShown), tostring(saveAllowed)))
    end

    return editPawnReady
end

-- -----------------------------------------------------------------------------
-- 6. Diagnostic Snapshot (Deep FindAllOf ONLY on `/laboff diff` or `/inspect`)
-- -----------------------------------------------------------------------------
local function CountLiveActors(className, maxSamples)
    maxSamples = maxSamples or 3
    local list = FindAllOf(className)
    if not list then return 0, {} end
    local count = 0
    local samples = {}
    for _, obj in ipairs(list) do
        if Core.IsValidObj(obj) and not Core.IsCDO(obj) then
            count = count + 1
            if #samples < maxSamples then
                samples[#samples + 1] = {
                    name = SafeFullName(obj),
                    class = SafeClassName(obj),
                    loc = SafeActorLoc(obj),
                }
            end
        end
    end
    return count, samples
end

local function FindFirstLive(className)
    local list = FindAllOf(className)
    if not list then return nil, 0 end
    local count = 0
    local first = nil
    for _, obj in ipairs(list) do
        if Core.IsValidObj(obj) and not Core.IsCDO(obj) then
            count = count + 1
            if not first then first = obj end
        end
    end
    return first, count
end

local function CaptureSnapshot(deep)
    local ctx = DetectLabContextO1()
    local nativeSt = RefreshNativeStatus()

    local snap = {
        mod = MOD_NAME,
        version = MOD_VERSION,
        timestamp = os.date("%Y-%m-%d %H:%M:%S"),
        deep = deep == true,
        config = Config,
        native = nativeSt or { loaded = Native.loaded, error = Native.loadError },
        context = {
            in_lab = ctx.inLab,
            is_canvas = ctx.isCanvas,
            is_official = ctx.isOfficial,
            map_path = ctx.mapPath,
            map_data_name = ctx.mapDataName,
            game_variant = ctx.gameVariant,
            session_applied = State.sessionApplied,
            bounds_adjusted = State.boundsAdjusted,
            save_guard_applied = State.saveGuardApplied,
        },
        player = {},
        creative = {},
    }

    local pc = Core.GetLocalPlayerController(false, Log)
    if Core.IsValidObj(pc) then
        local pawn = Core.SafeGet(pc, "AcknowledgedPawn")
        if not Core.IsValidObj(pawn) then pawn = Core.SafeGet(pc, "Pawn") end
        local okVT, vt = Core.SafeCall(pc, "GetViewTarget")
        snap.player = {
            pc_class = SafeClassName(pc),
            state_name = SafeFName(Core.SafeGet(pc, "StateName")),
            pawn_class = SafeClassName(pawn),
            pawn_loc = SafeActorLoc(pawn),
            view_target_class = (okVT and SafeClassName(vt)) or nil,
            view_target_loc = (okVT and SafeActorLoc(vt)) or nil,
            show_mouse_cursor = Core.SafeGet(pc, "bShowMouseCursor"),
        }

        if Core.IsValidObj(pawn) then
            local mc = Core.SafeGet(pawn, "MovementComponent")
            if Core.IsValidObj(mc) then
                snap.player.movement_class = SafeClassName(mc)
                snap.player.world_bounds = SafeVec(Core.SafeGet(mc, "WorldBounds"))
            end
        end

        local editState, editTools = GetControllerEditComponentsO1(pc)
        snap.creative.edit_state_present = Core.IsValidObj(editState)
        snap.creative.edit_tools_present = Core.IsValidObj(editTools)

        if Core.IsValidObj(editState) then
            local settings = Core.SafeGet(editState, "EditStateSettings")
            if Core.IsValidObj(settings) then
                snap.creative.save_allowed = Core.SafeGet(settings, "bCurrentWorldSaveAllowed")
                snap.creative.world_name = SafeFName(Core.SafeGet(settings, "CurrentWorldName"))
                snap.creative.world_id = SafeFName(Core.SafeGet(settings, "CurrentWorldId"))
            end
        end

        if Core.IsValidObj(editTools) then
            local fn = Core.SafeGet(editTools, "EditToolsFieldNotifies")
            if Core.IsValidObj(fn) then
                snap.creative.hud_shown = Core.SafeGet(fn, "bIsEditingHUDShown")
                snap.creative.is_spectating = Core.SafeGet(fn, "bIsSpectating")
                snap.creative.selected_count = Core.SafeGet(fn, "SelectedActorCount")
            end
        end
    end

    if deep then
        local cEditStarts, sEditStarts = CountLiveActors("CF1047EditTimePlayerStart", 4)
        local cGFStarts, sGFStarts = CountLiveActors("GF1047PlayerStart", 4)
        local cPlayable, sPlayable = CountLiveActors("GF1047PlayableAreaVolume", 4)
        local cOob, sOob = CountLiveActors("GF1047OutOfBoundsVolume", 4)
        local reg, cReg = FindFirstLive("CC1047ObjectRegistry")

        snap.world_actors = {
            edit_time_player_starts = { count = cEditStarts, samples = sEditStarts },
            gf_player_starts = { count = cGFStarts, samples = sGFStarts },
            playable_area_volumes = { count = cPlayable, samples = sPlayable },
            out_of_bounds_volumes = { count = cOob, samples = sOob },
        }
        snap.creative.object_registry_count = cReg
        if Core.IsValidObj(reg) then
            local okB, budget = Core.SafeCall(reg, "GetBudgetUsage")
            snap.creative.budget_usage = okB and budget or nil
        end
    end

    State.lastSnapshot = snap
    return snap
end

-- -----------------------------------------------------------------------------
-- 7. Event-Driven Transition Handler + Bounded Initialization Watcher (0 Hz Idle)
-- -----------------------------------------------------------------------------
local TransitionWatchGen = 0

local function ResetLabSessionState()
    if State.inLab then
        DebugLog("Exited The Lab (was " .. tostring(State.mapDataName) .. "). Resetting session state.")
    end
    State.inLab = false
    State.isOfficialMap = false
    State.mapPath = ""
    State.mapDataName = ""
    State.sessionApplied = false
    State.sessionNotified = false
    State.boundsAdjusted = false
    State.saveGuardApplied = false
    State.lastPawnClass = nil
    State.lastEditMode = nil
    State.lastSaveAllowed = nil
end

local function OnTickO1()
    local ctx = DetectLabContextO1()
    if not ctx.valid or not ctx.inLab then
        ResetLabSessionState()
        return ctx.valid -- return true to stop watcher once non-Lab world is confirmed
    end

    if (not State.inLab) or (ctx.mapPath ~= State.mapPath) then
        State.inLab = true
        State.isOfficialMap = ctx.isOfficial
        State.mapPath = ctx.mapPath
        State.mapDataName = ctx.mapDataName
        State.sessionApplied = false
        State.sessionNotified = false
        State.boundsAdjusted = false
        State.saveGuardApplied = false
        DebugLog("Entered The Lab: map=" .. tostring(ctx.mapDataName) .. " | official=" .. tostring(ctx.isOfficial))
    end

    if ctx.isOfficial and Config.enabled and not State.sessionApplied then
        ApplyOfficialLabEnhancements(ctx, false)
    end

    if not Config.enabled or not ctx.isOfficial or State.sessionApplied then
        return true
    end
    return false
end

local function StartLabTransitionWatcher()
    TransitionWatchGen = TransitionWatchGen + 1
    local myGen = TransitionWatchGen
    local attempts = 0
    Core.LoopGameThread(500, function()
        if myGen ~= TransitionWatchGen then return true end
        attempts = attempts + 1
        local done = OnTickO1()
        if done or attempts >= 16 then
            return true
        end
        return false
    end)
end

-- -----------------------------------------------------------------------------
-- 8. Reborn Core v2.0.0 Slash Commands, Reload & Inspect
-- -----------------------------------------------------------------------------
local function HandleCommand(args, cmdCtx)
    local sub = (args and args[1] and tostring(args[1]):lower()) or "status"
    local function Reply(msg)
        if cmdCtx and type(cmdCtx.reply) == "function" then
            cmdCtx.reply(msg)
        else
            Core.ChatLocal(MOD_NAME, msg, { always_show = true })
        end
    end

    if sub == "status" or sub == "info" then
        local snap = CaptureSnapshot(false)
        local n = snap.native or {}
        local mapLabel = (snap.context.map_data_name ~= "" and snap.context.map_data_name)
            or (snap.context.in_lab and "Lab" or "Menu")
        local msg = string.format(
            "v%s | enabled=%s | native=%s(hook=%s, hits=%d, last=%s x%d) | map=%s(official=%s) | pawn=%s | hud=%s | save=%s",
            MOD_VERSION,
            tostring(Config.enabled),
            tostring(n.ok),
            tostring(n.hook_enabled),
            tonumber(n.fallback_hits) or 0,
            tostring(n.last_fallback_kind or "none"),
            tonumber(n.last_fallback_count) or 0,
            tostring(mapLabel),
            tostring(snap.context.is_official),
            tostring(snap.player.pawn_class or "nil"),
            tostring(snap.creative.hud_shown),
            tostring(snap.creative.save_allowed))
        Reply(msg)
        Log(msg)
        return

    elseif sub == "apply" then
        SyncNativeHookState()
        local ctx = DetectLabContextO1()
        if ctx.isOfficial then
            State.sessionApplied = false
            ApplyOfficialLabEnhancements(ctx, true)
            Reply("Re-applied LabOfficals hook & Official Map Lab state.")
        else
            local st = RefreshNativeStatus()
            Reply(string.format(
                "Native hook synced (enabled=%s, ok=%s). Open an Official Map in The Lab to edit.",
                tostring(st and st.hook_enabled), tostring(st and st.ok)))
        end
        return

    elseif sub == "toggle" then
        Config.enabled = not Config.enabled
        SyncNativeHookState()
        local st = RefreshNativeStatus()
        Reply(string.format(
            "LabOfficals %s (native hook_enabled=%s).",
            Config.enabled and "ENABLED" or "DISABLED",
            tostring(st and st.hook_enabled)))
        Core.RecordEvent(MOD_NAME, "Toggled enabled=" .. tostring(Config.enabled))
        return

    elseif sub == "diff" then
        local snap = CaptureSnapshot(true)
        local outPath = Core.ResolveInspectDir() .. "inspect_" .. MOD_NAME .. ".json"
        Core.WriteJsonFile(outPath, snap)
        local wa = snap.world_actors or {}
        local msg = string.format(
            "Diff saved -> _inspect/inspect_%s.json | map=%s | pawn=%s | editStarts=%d | gfStarts=%d | hud=%s | save=%s",
            MOD_NAME,
            tostring(snap.context.map_data_name),
            tostring(snap.player.pawn_class or "nil"),
            (wa.edit_time_player_starts and wa.edit_time_player_starts.count) or -1,
            (wa.gf_player_starts and wa.gf_player_starts.count) or -1,
            tostring(snap.creative.hud_shown),
            tostring(snap.creative.save_allowed))
        Reply(msg)
        Log(msg)
        return
    end

    Reply("Usage: /laboff [status|apply|toggle|diff] (or /reload LabOfficals, /inspect LabOfficals [diff])")
end

local function OnReload(reason)
    LoadConfig()
    SyncNativeHookState()
    local ctx = DetectLabContextO1()
    if ctx.isOfficial and Config.enabled then
        State.sessionApplied = false
        ApplyOfficialLabEnhancements(ctx, true)
    end
    local st = RefreshNativeStatus()
    local summary = string.format("enabled=%s, native=%s, hook=%s",
        tostring(Config.enabled), tostring(st and st.ok), tostring(st and st.hook_enabled))
    Log("Reloaded (" .. tostring(reason) .. "): " .. summary)
    Core.RecordEvent(MOD_NAME, "Reloaded: " .. summary)
    return summary
end

local function OnInspect(modeArg)
    local deep = (type(modeArg) == "string" and (modeArg:lower() == "diff" or modeArg:lower() == "deep"))
    return CaptureSnapshot(deep)
end

-- -----------------------------------------------------------------------------
-- 9. Bootstrap (Single-Threaded GameThread ONLY)
-- -----------------------------------------------------------------------------
LoadConfig()
InitNativeBridge()
SyncNativeHookState()

Core.RegisterCommand(MOD_NAME, "laboff", HandleCommand, {
    aliases = { "labofficals" },
    usage = "/laboff [status|apply|toggle|diff]",
    description = "Unlock The Lab map editor on Official Maps",
})
Core.RegisterReload(MOD_NAME, OnReload)
Core.RegisterInspect(MOD_NAME, OnInspect)

-- Event-driven world transition hook + initial boot check (0 Hz permanent polling!)
Core.OnWorldTransition(MOD_NAME, function()
    ResetLabSessionState()
    StartLabTransitionWatcher()
end)
StartLabTransitionWatcher()

Log(string.format("Initialized %s v%s (Reborn Core v2.0.0 | enabled=%s | native=%s)",
    MOD_NAME, MOD_VERSION, tostring(Config.enabled), tostring(Native.loaded)))
Core.RecordEvent(MOD_NAME, "Initialized v" .. MOD_VERSION, {
    enabled = Config.enabled,
    native_loaded = Native.loaded,
})
