-- ============================================================================
-- MapLoader (SplitgateMods) — Drop-in .bin Community Map Loader Mod
-- Target: Splitgate 2 / Splitgate: Arena Reloaded (PortalWars2, UE 5.5.4)
--
-- Features:
--   - Zero-friction drag-and-drop: place .bin files in SplitgateMods/MapLoader/maps/
--   - Zero CloudSave pollution: never touches CloudSaveManifest.json or .pak files
--   - Works for brand-new players (no OwnerId / Map Creator save slot needed)
--   - Full P2P host compatibility: uses Splitgate 2's native BakedUgc pipeline &
--     P2P custom-map streaming so unmodded clients join and play immediately
--   - O(1) GameThread auto hot-reload when opening the Community map tab
--     (0 FindAllOf, 0 work in-match)
--   - Reborn Core: `/reload MapLoader` (`F10`) & `/inspect MapLoader`
-- ============================================================================

local MOD_NAME = "MapLoader"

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
local RUNTIME_DIR = MOD_DIR_NORM .. "_runtime/"
local CMD_PATH = RUNTIME_DIR .. "cmd.txt"
local STATUS_PATH = RUNTIME_DIR .. "status.json"
local NATIVE_DLL_PATH = (MOD_DIR_NORM .. "maploader_native.dll"):gsub("/", "\\")

local Core = require("sg2_core")
local EngineCtx = Core.CreateEngineContext(function(msg)
    print("[" .. MOD_NAME .. "] " .. tostring(msg) .. "\n")
end)

local function Log(msg)
    print("[" .. MOD_NAME .. "] " .. tostring(msg) .. "\n")
end

--------------------------------------------------------------------------------
-- 1. Configuration
--------------------------------------------------------------------------------

local FALLBACK_CONFIG = {
    enabled = true,
    -- Relative to SplitgateMods/MapLoader/ (e.g. "maps") or any absolute path (e.g. "D:/SplitgateMaps")
    maps_folder = "maps",
    -- false = replace the 17 stock baked maps in the Community tab; true = merge custom + 17 stock maps
    keep_baked_maps = false,
    -- Automatically detect new/updated/removed .bin files whenever opening the Community tab (O(1))
    auto_reload_on_tab_open = true,
    -- Scan subfolders inside maps_folder recursively
    scan_subfolders = true,
    -- Fallback author name when info.json is missing/empty and fallback_author_to_filename is false
    default_author = "Community",
    -- Optional: if true, uses the first subfolder name under maps_folder as AuthorDisplayName
    use_subfolder_as_author = false,
    -- If true (default), falls back to the .bin filename (without .bin) for AuthorDisplayName when info.json has no author;
    -- if false, falls back to default_author instead
    fallback_author_to_filename = true,
    debug_logging = false,
}

local Config = {}
local LastError = nil

local function DebugLog(msg)
    if Config.debug_logging then
        Log("[DEBUG] " .. tostring(msg))
    end
end

local function LoadConfig()
    local cfg = Core.LoadJsonConfig(CONFIG_PATH, FALLBACK_CONFIG, Log)
    Config = cfg or Core.DeepCopy(FALLBACK_CONFIG)
    local migrated = false
    if Config.enable_reload_hotkey ~= nil then
        Config.enable_reload_hotkey = nil
        migrated = true
    end
    if Config.reload_hotkey ~= nil then
        Config.reload_hotkey = nil
        migrated = true
    end
    if migrated then
        Core.WriteJsonFile(CONFIG_PATH, Config)
        Log("Removed legacy reload_hotkey from MapLoader/config.json (handled by F10 / /reload).")
    end
    return Config
end

local function ResolveMapsDir()
    local raw = Core.Trim(tostring(Config.maps_folder or "maps"))
    if #raw == 0 then raw = "maps" end
    local norm = raw:gsub("\\", "/")
    -- Absolute Windows drive path (e.g. "C:/..." or "D:/...") or UNC ("//...")
    if norm:match("^[A-Za-z]:/") or norm:match("^//") then
        return norm:gsub("/+$", "")
    end
    -- Relative to SplitgateMods/MapLoader/
    local rel = norm:gsub("^%./+", ""):gsub("^/+", ""):gsub("/+$", "")
    return (MOD_DIR_NORM .. rel):gsub("/+$", "")
end

--------------------------------------------------------------------------------
-- 2. Native Helper Bridge (Zero Lua ABI Coupling via package.loadlib)
--------------------------------------------------------------------------------

local Native = {
    loaded = false,
    failed = false,
    fn_init = nil,
    fn_sync = nil,
    fn_reload = nil,
    fn_refresh_ui = nil,
    fn_restore = nil,
    last_status = nil,
}

local function LoadNativeDll()
    if Native.loaded then return true end
    if Native.failed then return false end

    if not Core.FileExists(NATIVE_DLL_PATH) then
        Native.failed = true
        Log("ERROR: Missing native helper DLL: " .. tostring(NATIVE_DLL_PATH))
        return false
    end

    local fnInit, errInit = package.loadlib(NATIVE_DLL_PATH, "ml_init")
    local fnSync, errSync = package.loadlib(NATIVE_DLL_PATH, "ml_sync")
    local fnReload, errReload = package.loadlib(NATIVE_DLL_PATH, "ml_reload")
    local fnRefresh, errRefresh = package.loadlib(NATIVE_DLL_PATH, "ml_refresh_ui")
    local fnRestore, errRestore = package.loadlib(NATIVE_DLL_PATH, "ml_restore")

    if type(fnInit) ~= "function" or type(fnSync) ~= "function" or type(fnReload) ~= "function" then
        Native.failed = true
        Log("ERROR: Failed to load maploader_native.dll exports: "
            .. tostring(errInit or errSync or errReload or errRefresh or errRestore))
        return false
    end

    Native.fn_init = fnInit
    Native.fn_sync = fnSync
    Native.fn_reload = fnReload
    Native.fn_refresh_ui = fnRefresh
    Native.fn_restore = fnRestore
    Native.loaded = true

    -- Run one-shot dynamic PE resolver & install ResolveSavePath absolute-path hook
    local okCall, errCall = pcall(Native.fn_init)
    if not okCall then
        Log("ERROR: ml_init threw: " .. tostring(errCall))
        Native.failed = true
        Native.loaded = false
        return false
    end

    local st = Core.ReadJsonFile(STATUS_PATH)
    Native.last_status = st
    if type(st) == "table" and st.ok then
        Log(string.format(
            "Native helper ready in %.1f ms (hook=%s, ResolveSavePath=%s, LoadManifest=%s, offset=0x%X)",
            tonumber(st.scan_ms) or 0,
            tostring(st.hook_installed),
            tostring(st.resolve_save_path_rva),
            tostring(st.load_manifest_rva),
            tonumber(st.baked_manifest_offset) or 0
        ))
        return true
    else
        Log("ERROR: maploader_native.dll init failed: " .. tostring(st and st.error or "unknown"))
        Native.failed = true
        Native.loaded = false
        return false
    end
end

local function WriteCmdFile(csSub, provider, forceReload)
    local csAddr = Core.IsValidObj(csSub) and Core.GetAddressKey(csSub) or "0x0"
    local provAddr = Core.IsValidObj(provider) and Core.GetAddressKey(provider) or "0x0"
    local lines = {
        "maps_dir=" .. ResolveMapsDir(),
        "keep_baked_maps=" .. (Config.keep_baked_maps and "1" or "0"),
        "scan_subfolders=" .. (Config.scan_subfolders ~= false and "1" or "0"),
        "use_subfolder_as_author=" .. (Config.use_subfolder_as_author and "1" or "0"),
        "fallback_author_to_filename=" .. (Config.fallback_author_to_filename ~= false and "1" or "0"),
        "default_author=" .. tostring(Config.default_author or "Community"),
        "cloudsave_addr=" .. csAddr,
        "provider_addr=" .. provAddr,
        "force=" .. (forceReload and "1" or "0"),
    }
    return Core.WriteFile(CMD_PATH, table.concat(lines, "\n") .. "\n")
end

local function ReadNativeStatus()
    local st = Core.ReadJsonFile(STATUS_PATH)
    if type(st) == "table" then
        Native.last_status = st
    end
    return Native.last_status
end

--------------------------------------------------------------------------------
-- 3. O(1) Engine & MapBrowser UI Accessors (ZERO FindAllOf!)
--------------------------------------------------------------------------------

local CachedSubLib = nil
local CachedCloudSaveClass = nil
local CachedCloudSaveSub = nil

local function GetCloudSaveSubsystem()
    if Core.IsValidObj(CachedCloudSaveSub) then
        return CachedCloudSaveSub
    end

    local pc = Core.GetLocalPlayerController(false, DebugLog)
    local lp = Core.GetLocalPlayer(false, DebugLog)
    local ctxObj = Core.IsValidObj(pc) and pc or lp
    if not Core.IsValidObj(ctxObj) then
        return nil
    end

    if not Core.IsValidObj(CachedSubLib) then
        local okL, lib = pcall(StaticFindObject, "/Script/Engine.Default__SubsystemBlueprintLibrary")
        if okL and Core.IsValidObj(lib) then CachedSubLib = lib end
    end
    if not Core.IsValidObj(CachedCloudSaveClass) then
        local okC, cls = pcall(StaticFindObject, "/Script/OnlineFramework1047.OF1047CloudSaveSubsystem")
        if okC and Core.IsValidObj(cls) then CachedCloudSaveClass = cls end
    end

    if Core.IsValidObj(CachedSubLib) and Core.IsValidObj(CachedCloudSaveClass) then
        local okS, sub = Core.SafeCall(CachedSubLib, "GetGameInstanceSubsystem", ctxObj, CachedCloudSaveClass)
        if okS and Core.IsValidObj(sub) and not Core.IsCDO(sub) then
            CachedCloudSaveSub = sub
            DebugLog("Cached UOF1047CloudSaveSubsystem @ " .. Core.GetAddressKey(sub))
            return sub
        end
    end

    return nil
end

-- O(1) SceneManager walk to find live WBP_S_MapBrowser_C when open (0 FindAllOf, 0 Core.IsA!)
local CachedSceneRootAddr = 0
local CachedMapBrowserScene = nil
local CachedBrowserFp = ""
local SceneClassCache = {}    -- [numAddr] = "browser" | "template" | "other"
local SceneSubStackCache = {} -- [numAddr] = subStackObj | false
local LastSceneFingerprint = ""
local _seenScenes = {}
local _visitFoundScene = nil

local function ResetSceneBrowserCache()
    CachedSceneRootAddr = 0
    CachedMapBrowserScene = nil
    CachedBrowserFp = ""
    SceneClassCache = {}
    SceneSubStackCache = {}
    LastSceneFingerprint = ""
end

local function ClassifySceneO1(scene, k)
    local cached = SceneClassCache[k]
    if cached ~= nil then
        return cached
    end
    local full = Core.GetObjFullName(scene)
    local kind = "other"
    if full:find("Default__", 1, true) ~= nil
        or full:find("BlueprintGeneratedClass ", 1, true) ~= nil
        or full:find("WidgetBlueprintGeneratedClass ", 1, true) ~= nil
        or (full:find(":WidgetTree.", 1, true) ~= nil and full:find("/Engine/Transient.", 1, true) == nil)
    then
        kind = "template"
    elseif full:find("WBP_S_MapBrowser_C", 1, true) ~= nil
        or full:find("PortalWarsUIMapBrowserScene", 1, true) ~= nil
    then
        kind = "browser"
    end
    SceneClassCache[k] = kind
    return kind
end

local function VisitScene(scene, depth)
    if _visitFoundScene ~= nil or depth > 4 or not Core.IsValidObj(scene) then
        return
    end
    local k = Core.GetAddress(scene)
    if k == 0 or _seenScenes[k] then return end
    _seenScenes[k] = true

    local kind = ClassifySceneO1(scene, k)
    if kind == "template" then
        return
    elseif kind == "browser" then
        _visitFoundScene = scene
        return
    end

    local subStack = SceneSubStackCache[k]
    if subStack == nil then
        local ss = Core.SafeGet(scene, "SceneStackWidget")
        subStack = Core.IsValidObj(ss) and ss or false
        SceneSubStackCache[k] = subStack
    end
    if subStack ~= false and Core.IsValidObj(subStack) then
        local subArr = Core.SafeGet(subStack, "SortedScenes")
        if subArr ~= nil then
            local nSub = Core.GetArrayNum(subArr)
            if nSub == nil or nSub > 0 then
                for _, sub in ipairs(Core.SnapshotTArray(subArr)) do
                    VisitScene(sub, depth + 1)
                    if _visitFoundScene ~= nil then return end
                end
            end
        end
    end
end

local function _readSubStackSig(sceneAddr)
    local ss = (sceneAddr ~= 0) and SceneSubStackCache[sceneAddr] or nil
    if not ss or ss == false or not Core.IsValidObj(ss) then
        return "0"
    end
    local subArr = Core.SafeGet(ss, "SortedScenes")
    local nSub = (subArr and Core.GetArrayNum(subArr)) or 0
    if nSub <= 0 then return "0" end
    local s1 = Core.GetAddress(subArr[1])
    local sN = (nSub > 1) and Core.GetAddress(subArr[nSub]) or s1
    local d2 = "0"
    local ss2 = (sN ~= 0) and SceneSubStackCache[sN] or nil
    if ss2 and ss2 ~= false and Core.IsValidObj(ss2) then
        local sub2 = Core.SafeGet(ss2, "SortedScenes")
        local n2 = (sub2 and Core.GetArrayNum(sub2)) or 0
        if n2 > 0 then
            d2 = tostring(n2) .. "," .. tostring(Core.GetAddress(sub2[n2]))
        end
    end
    return tostring(nSub) .. "," .. tostring(s1) .. "," .. tostring(sN) .. "," .. d2
end

local function _readArrayEnds(arr, n)
    if n <= 0 then return 0, 0, "0", "0" end
    local a = arr[1]
    local b = (n > 1) and arr[n] or a
    local a1 = Core.GetAddress(a)
    local aN = Core.GetAddress(b)
    local sub1 = _readSubStackSig(a1)
    local subN = (aN ~= a1) and _readSubStackSig(aN) or sub1
    return a1, aN, sub1, subN
end

local function ComputeScenesFingerprint(root)
    local layersArr = Core.SafeGet(root, "SortedSceneLayers")
    if layersArr == nil then return "" end
    local nLayers = Core.GetArrayNum(layersArr)
    if not nLayers or nLayers <= 0 then return "0" end
    local fp = tostring(nLayers)
    for _, layer in ipairs(Core.SnapshotTArray(layersArr)) do
        if Core.IsValidObj(layer) then
            local stacksArr = Core.SafeGet(layer, "SortedSceneStacks")
            local nStacks = stacksArr and Core.GetArrayNum(stacksArr) or 0
            fp = fp .. "|" .. tostring(nStacks)
            if stacksArr and nStacks > 0 then
                for _, stack in ipairs(Core.SnapshotTArray(stacksArr)) do
                    if Core.IsValidObj(stack) then
                        local scenesArr = Core.SafeGet(stack, "SortedScenes")
                        local nScenes = scenesArr and Core.GetArrayNum(scenesArr) or 0
                        if nScenes > 0 then
                            local okE, a1, aN, sub1, subN = pcall(_readArrayEnds, scenesArr, nScenes)
                            if okE then
                                fp = fp .. ":" .. tostring(nScenes) .. ":" .. tostring(a1) .. ":" .. tostring(aN)
                                    .. "+" .. tostring(sub1) .. "+" .. tostring(subN)
                                if nScenes > 2 then
                                    return "" -- >2 scenes in stack: fall back to cached full walk
                                end
                            else
                                return ""
                            end
                        else
                            fp = fp .. ":0"
                        end
                    end
                end
            end
        end
    end
    return fp
end

local function FindLiveMapBrowserScene()
    local pc = Core.GetLocalPlayerController(false)
    if not Core.IsValidObj(pc) then return nil, nil end
    local hud = Core.SafeGet(pc, "MyHUD")
    if not Core.IsValidObj(hud) then return nil, nil end
    local sm = Core.SafeGet(hud, "SceneManager")
    if not Core.IsValidObj(sm) then return nil, nil end
    local root = Core.SafeGet(sm, "SceneRoot")
    if not Core.IsValidObj(root) then return nil, nil end

    local rootAddr = Core.GetAddress(root)
    if rootAddr ~= 0 and rootAddr ~= CachedSceneRootAddr then
        local hadPrev = (CachedSceneRootAddr ~= 0)
        ResetSceneBrowserCache()
        CachedSceneRootAddr = rootAddr
        if hadPrev then
            Core.RunLuaGC(false)
        end
    end

    -- Compute O(1) SortedScenes fingerprint (covers depth 0, 1 & 2 sub-stacks)
    local fp = ComputeScenesFingerprint(root)

    -- 1) True O(1) cache hit ONLY while cached MapBrowser is valid, visible, AND scene stack unchanged
    if Core.IsValidObj(CachedMapBrowserScene) then
        local okVis, visRes = Core.SafeCall(CachedMapBrowserScene, "IsVisible")
        if (not okVis or visRes ~= false) and (fp ~= "" and fp == CachedBrowserFp) then
            return CachedMapBrowserScene, Core.SafeGet(CachedMapBrowserScene, "DataContext")
        end
        CachedMapBrowserScene = nil
        CachedBrowserFp = ""
        LastSceneFingerprint = ""
    else
        CachedMapBrowserScene = nil
        CachedBrowserFp = ""
    end

    -- 2) Skip full walk when scene stack hasn't changed since last miss
    if fp ~= "" and fp == LastSceneFingerprint then
        return nil, nil
    end

    for k in pairs(_seenScenes) do
        _seenScenes[k] = nil
    end
    _visitFoundScene = nil

    local layersArr = Core.SafeGet(root, "SortedSceneLayers")
    if layersArr ~= nil then
        local nLayers = Core.GetArrayNum(layersArr)
        if nLayers == nil or nLayers > 0 then
            for _, layer in ipairs(Core.SnapshotTArray(layersArr)) do
                if Core.IsValidObj(layer) then
                    local stacksArr = Core.SafeGet(layer, "SortedSceneStacks")
                    if stacksArr ~= nil then
                        local nStacks = Core.GetArrayNum(stacksArr)
                        if nStacks == nil or nStacks > 0 then
                            for _, stack in ipairs(Core.SnapshotTArray(stacksArr)) do
                                if Core.IsValidObj(stack) then
                                    local scenesArr = Core.SafeGet(stack, "SortedScenes")
                                    if scenesArr ~= nil then
                                        local nScenes = Core.GetArrayNum(scenesArr)
                                        if nScenes == nil or nScenes > 0 then
                                            for _, scene in ipairs(Core.SnapshotTArray(scenesArr)) do
                                                VisitScene(scene, 0)
                                                if _visitFoundScene ~= nil then break end
                                            end
                                        end
                                    end
                                end
                                if _visitFoundScene ~= nil then break end
                            end
                        end
                    end
                end
                if _visitFoundScene ~= nil then break end
            end
        end
    end

    CachedMapBrowserScene = _visitFoundScene
    if not Core.IsValidObj(_visitFoundScene) then
        CachedBrowserFp = ""
        if fp ~= "" then
            LastSceneFingerprint = fp
        end
        return nil, nil
    end
    CachedBrowserFp = fp
    LastSceneFingerprint = ""

    local vm = Core.SafeGet(_visitFoundScene, "DataContext")
    if not Core.IsValidObj(vm) then
        return _visitFoundScene, nil
    end
    return _visitFoundScene, vm
end

-- EPortalWarsUIMapBrowserProviderType::UGCCommunity == 3
local PROVIDER_TYPE_UGC_COMMUNITY = 3

local function GetMapBrowserCommunityState()
    local scene, vm = FindLiveMapBrowserScene()
    if not Core.IsValidObj(scene) or not Core.IsValidObj(vm) then
        return false, nil, nil, nil
    end

    -- Check scene visibility so hidden/pooled scenes don't false-trigger
    local isVis = true
    local okVis, visRes = Core.SafeCall(scene, "IsVisible")
    if okVis and visRes == false then
        isVis = false
    end

    local provType = Core.SafeGet(vm, "SelectedProviderType")
    local commProv = Core.SafeGet(vm, "UGCCommunityProvider")
    if not Core.IsValidObj(commProv) then
        local selProv = Core.SafeGet(vm, "SelectedProvider")
        if Core.IsValidObj(selProv) and provType == PROVIDER_TYPE_UGC_COMMUNITY then
            commProv = selProv
        end
    end

    local isCommunityActive = isVis and (provType == PROVIDER_TYPE_UGC_COMMUNITY)
    return isCommunityActive, scene, vm, commProv
end

--------------------------------------------------------------------------------
-- 4. Core Sync / Reload / Restore Operations (GameThread Only!)
--------------------------------------------------------------------------------

local State = {
    initial_applied = false,
    was_community_open = false,
    last_reload_time = -100.0,
    watcher_active = false,
    in_match = false,
    last_match_check = 0.0,
}

local EnsureWatcherRunning -- forward declaration

local function PerformSync(reason, forceReload, reloadConfigFirst)
    if reloadConfigFirst then
        LoadConfig()
        if Config.enabled and Config.auto_reload_on_tab_open and EnsureWatcherRunning then
            EnsureWatcherRunning()
        end
    end

    local csSub = GetCloudSaveSubsystem()
    if not Core.IsValidObj(csSub) then
        if forceReload then
            Log("Cannot reload yet (" .. tostring(reason) .. "): UOF1047CloudSaveSubsystem not ready.")
        end
        return false, "CloudSaveSubsystem not ready"
    end

    if not LoadNativeDll() then
        LastError = "maploader_native.dll failed to load"
        Core.RecordEvent(MOD_NAME, LastError)
        return false, LastError
    end

    -- If mod was disabled in config.json on reload, restore original stock baked maps cleanly
    if not Config.enabled then
        local _, _, _, commProv = GetMapBrowserCommunityState()
        WriteCmdFile(csSub, commProv, true)
        if Native.fn_restore then
            pcall(Native.fn_restore)
        end
        local st = ReadNativeStatus()
        local msg = "Disabled in config.json — restored stock BakedUgc maps ("
            .. tostring(st and st.manifest_applied_count or 0) .. " maps)."
        Log(msg)
        Core.RecordEvent(MOD_NAME, msg)
        return true, "disabled (stock restored)"
    end

    local isCommOpen, _, _, commProv = GetMapBrowserCommunityState()
    -- Only pass provider pointer for live UI refresh when MapBrowser is currently open
    local refreshTarget = Core.IsValidObj(commProv) and commProv or nil

    WriteCmdFile(csSub, refreshTarget, forceReload)

    local fn = forceReload and Native.fn_reload or Native.fn_sync
    local okCall, errCall = pcall(fn)
    if not okCall then
        LastError = "Native sync error (" .. tostring(reason) .. "): " .. tostring(errCall)
        Log("ERROR in " .. LastError)
        Core.RecordEvent(MOD_NAME, LastError)
        return false, LastError
    end

    local st = ReadNativeStatus()
    if type(st) ~= "table" then
        LastError = "status.json unreadable after native sync"
        Log("WARNING: " .. LastError)
        Core.RecordEvent(MOD_NAME, LastError)
        return false, LastError
    end

    if not st.load_ok then
        LastError = "MapLoader sync failed (" .. tostring(reason) .. "): " .. tostring(st.error)
        Log("ERROR: " .. LastError)
        Core.RecordEvent(MOD_NAME, LastError)
        return false, LastError
    end

    State.initial_applied = true
    State.last_reload_time = os.clock()

    if st.noop then
        DebugLog(string.format("No changes detected in maps folder (%s, %.2f ms).", tostring(reason), tonumber(st.op_ms) or 0))
        return true, string.format("%d custom maps (unchanged)", tonumber(st.custom_count) or 0)
    end

    local modeLabel = st.keep_baked_maps
        and string.format("%d custom + %d stock = %d total",
            tonumber(st.custom_count) or 0,
            tonumber(st.pak_baked_count) or 0,
            tonumber(st.manifest_applied_count) or 0)
        or string.format("%d custom (stock baked maps hidden)",
            tonumber(st.manifest_applied_count) or 0)

    local uiTag = st.ui_refreshed and " [UI refreshed live]" or (isCommOpen and " [Community tab open]" or "")
    local skipTag = (tonumber(st.skipped_count) or 0) > 0
        and string.format(" (skipped %d empty/locked)", tonumber(st.skipped_count))
        or ""

    Log(string.format("Loaded %s from '%s' in %.2f ms [%s]%s%s",
        modeLabel,
        tostring(st.maps_dir or ResolveMapsDir()),
        tonumber(st.op_ms) or 0,
        tostring(reason),
        skipTag,
        uiTag
    ))
    Core.RecordEvent(MOD_NAME, "Loaded " .. modeLabel .. " [" .. tostring(reason) .. "]", {
        op_ms = tonumber(st.op_ms) or 0,
        ui_refreshed = st.ui_refreshed == true,
    })

    if Config.debug_logging and type(st.maps) == "table" then
        for i, m in ipairs(st.maps) do
            Log(string.format("  #%d: %s | Author: %s | %.1f KB | %s",
                i, tostring(m.name), tostring(m.author), (tonumber(m.size) or 0) / 1024.0, tostring(m.rel)))
        end
    end

    return true, modeLabel
end

--------------------------------------------------------------------------------
-- 5. Reborn Core Inspect Snapshot (`/inspect MapLoader`)
--------------------------------------------------------------------------------

local function BuildInspectSnapshot()
    local st = ReadNativeStatus() or {}
    local csSub = GetCloudSaveSubsystem()
    local isComm, scene, vm, commProv = GetMapBrowserCommunityState()

    local mapsList = {}
    if type(st.maps) == "table" then
        for _, m in ipairs(st.maps) do
            mapsList[#mapsList + 1] = {
                name = m.name,
                author = m.author,
                rel = m.rel,
                size_kb = math.floor(((tonumber(m.size) or 0) / 1024.0) * 10 + 0.5) / 10,
                file_id = m.file_id,
                from_info_json = m.from_info_json == true,
            }
        end
    end

    local commState = nil
    if Core.IsValidObj(commProv) then
        local curEntries = Core.SafeGet(commProv, "CurrentPageEntries")
        commState = {
            valid = true,
            current_page = Core.SafeGet(commProv, "CurrentPage"),
            total_pages = Core.SafeGet(commProv, "TotalPages"),
            current_page_entries = curEntries and Core.GetArrayNum(curEntries) or -1,
            is_loading = Core.SafeGet(commProv, "bIsLoading"),
        }
    end

    return {
        config = {
            enabled = Config.enabled ~= false,
            maps_folder = ResolveMapsDir(),
            keep_baked_maps = Config.keep_baked_maps == true,
            auto_reload_on_tab_open = Config.auto_reload_on_tab_open ~= false,
            scan_subfolders = Config.scan_subfolders ~= false,
            default_author = Config.default_author,
            use_subfolder_as_author = Config.use_subfolder_as_author == true,
            fallback_author_to_filename = Config.fallback_author_to_filename ~= false,
        },
        native = {
            loaded = Native.loaded == true,
            failed = Native.failed == true,
            ok = st.ok == true,
            hook_installed = st.hook_installed == true,
            baked_manifest_offset = st.baked_manifest_offset,
            resolve_save_path_rva = st.resolve_save_path_rva,
            load_manifest_rva = st.load_manifest_rva,
            manifest_path = st.manifest_path,
            native_error = st.error,
        },
        maps = {
            custom_count = tonumber(st.custom_count) or 0,
            pak_baked_count = tonumber(st.pak_baked_count) or 0,
            manifest_applied_count = tonumber(st.manifest_applied_count) or 0,
            skipped_count = tonumber(st.skipped_count) or 0,
            items = mapsList,
        },
        engine = {
            cloudsave_subsystem_valid = Core.IsValidObj(csSub),
            map_browser_open = Core.IsValidObj(scene),
            map_browser_vm_valid = Core.IsValidObj(vm),
            selected_provider_type = Core.IsValidObj(vm) and Core.SafeGet(vm, "SelectedProviderType") or nil,
            community_tab_active = isComm == true,
            community_provider = commState,
            initial_applied = State.initial_applied == true,
            watcher_active = State.watcher_active == true,
        },
        last_error = LastError,
    }
end

--------------------------------------------------------------------------------
-- 6. Single-Threaded O(1) GameThread Bootstrap & Reborn Core Registration
--------------------------------------------------------------------------------

LoadConfig()

Core.RegisterReload(MOD_NAME, function(reason)
    local ok, detail = PerformSync("reload:" .. tostring(reason or "reload"), true, true)
    return ok and tostring(detail) or ("failed: " .. tostring(detail))
end)

Core.RegisterInspect(MOD_NAME, function()
    return BuildInspectSnapshot()
end)

Core.OnWorldTransition(MOD_NAME, function(_info)
    ResetSceneBrowserCache()
    State.in_match = false
    State.last_match_check = 0.0
    State.was_community_open = false
end)

Core.RecordEvent(MOD_NAME, "Initialized", {
    enabled = Config.enabled ~= false,
    keep_baked_maps = Config.keep_baked_maps == true,
    maps_folder = ResolveMapsDir(),
})

Log("Initialized v1.1.0 (enabled=" .. tostring(Config.enabled)
    .. ", keep_baked_maps=" .. tostring(Config.keep_baked_maps)
    .. ", auto_reload_on_tab_open=" .. tostring(Config.auto_reload_on_tab_open)
    .. ", maps_folder='" .. ResolveMapsDir() .. "' | /reload MapLoader, /inspect MapLoader)")

-- Single-threaded GameThread loop (AI_RULES.md compliant: zero LoopAsync, zero FindAllOf!)
EnsureWatcherRunning = function()
    if State.watcher_active then return end
    State.watcher_active = true
    Core.LoopGameThread(350, function()
        if Native.failed then
            State.watcher_active = false
            return true -- Stop timer permanently on unrecoverable native error
        end

        -- 1) One-time boot load once UOF1047CloudSaveSubsystem is ready
        if not State.initial_applied then
            if not Config.enabled then
                Log("Mod disabled in config.json; watcher stopped (0% CPU).")
                State.watcher_active = false
                return true
            end
            local csSub = GetCloudSaveSubsystem()
            if Core.IsValidObj(csSub) then
                PerformSync("startup", true, false)
                if not Config.auto_reload_on_tab_open then
                    DebugLog("auto_reload_on_tab_open=false; stopping background watcher (0% CPU).")
                    State.watcher_active = false
                    return true
                end
            end
            return false
        end

        -- 2) If auto-reload is disabled, stop timer completely (0% CPU!)
        if not Config.enabled or not Config.auto_reload_on_tab_open then
            State.watcher_active = false
            return true
        end

        -- 3) Skip completely during active gameplay (throttled to ~1000ms in match)
        if State.in_match then
            local nowMatch = os.clock()
            if (nowMatch - State.last_match_check) < 1.0 then
                return false
            end
            State.last_match_check = nowMatch
        end
        if Core.IsValidObj(EngineCtx:GetGameState(false)) then
            State.in_match = true
            State.last_match_check = os.clock()
            State.was_community_open = false
            return false
        end
        State.in_match = false

        -- 4) FrontEnd O(1) SceneManager check for Community map-selection tab open
        local isCommOpen = GetMapBrowserCommunityState()
        if isCommOpen and not State.was_community_open then
            State.was_community_open = true
            -- Debounce slightly against rapid toggle spam (0.4s)
            if (os.clock() - State.last_reload_time) >= 0.4 then
                PerformSync("community tab open", false, false)
            end
        elseif not isCommOpen then
            State.was_community_open = false
        end

        return false
    end)
end

EnsureWatcherRunning()
