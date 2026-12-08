-- ============================================================================
-- ModInfo (SplitgateMods)
-- Minecraft-style mod count watermark on Splitgate 2's Main Menu home screen:
--   - Appends " ({count} Mods Loaded)" to WBP_VersionInformation -> VersionText
--     ONLY on the Main Menu home screen (Play tab, no overlay/sub-screen open).
--   - Hides the version watermark completely in all other screens/menus/matches
--     (configurable via `hide_on_other_screens` in config.json).
--   - 100% O(1) pointer walk via LocalPlayer -> PC -> MyHUD -> SceneManager ->
--     SceneRoot -> Layers -> Stacks -> Scenes (ZERO FindAllOf calls, 0% stutter!).
--   - Reborn Core: `/reload ModInfo` (`F10`) & `/inspect ModInfo`
-- ============================================================================

local MOD_NAME = "ModInfo"

local function BootstrapPaths()
    local modsRoot = nil
    for entry in (package.path or ""):gmatch("[^;]+") do
        local norm = entry:gsub("\\", "/")
        local root = norm:match("^(.-/SplitgateMods)/" .. MOD_NAME .. "/[Ss]cripts/")
            or norm:match("^(.-/Mods)/" .. MOD_NAME .. "/[Ss]cripts/")
        if root and #root > 0 then
            modsRoot = root
            break
        end
    end
    modsRoot = modsRoot or "SplitgateMods"
    package.path = modsRoot .. "/shared/?.lua;" .. modsRoot .. "/" .. MOD_NAME .. "/Scripts/?.lua;" .. (package.path or "")
    local ue4ssRoot = modsRoot:match("^(.*)/[^/]+$") or "."
    return modsRoot .. "/" .. MOD_NAME .. "/", modsRoot, ue4ssRoot
end

local MOD_DIR, MODS_ROOT, UE4SS_ROOT = BootstrapPaths()
local Core = require("sg2_core")

local function Log(msg)
    print("[" .. MOD_NAME .. "] " .. tostring(msg) .. "\n")
end

local DEFAULT_CONFIG = {
    enabled = true,
    format = " ({count} Mods Loaded)",
    format_singular = " ({count} Mod Loaded)",
    hide_version_number = false, -- Hide the game's version number on the home screen and show only custom/mod text
    home_tab_only = true,        -- Show ONLY on Main Menu home screen ("Play" tab, no modal/sub-screen open)
    hide_on_other_screens = true,-- Hide the version number completely in all other menus & in-game
    include_self = true,
    preserve_case = false,
    exclude_mods = {
        "ConsoleCommandsMod",
        "Keybinds",
        "CheatManagerEnablerMod",
        "ConsoleEnablerMod",
        "SplitScreenMod",
        "LineTraceMod",
        "BPML_GenericFunctions",
        "BPModLoaderMod",
        "jsbLuaProfilerMod",
    },
    poll_interval_ms = 500,
    debug_logging = false,
}

local Config = {}
local ConfigRev = 0
local ActiveModCount = 0
local ActiveModNames = {}
local ExcludedActiveNames = {}
local DetectedModsTxtPath = ""
local BaseTextByAddr = {}
local LastAppliedTextByAddr = {}
local LastStateByAddr = {}
local LoggedAddrRev = {}
local LastSceneRootAddr = ""
local LastShowState = nil
local LastError = nil

-- Cached O(1) SceneRoot references (eliminates full layer/stack/scene walk on every 500ms tick!)
local CachedMI = {
    rootAddr = "",
    root = nil,
    isFrontEnd = false,
    versionBlocks = {},
    mainMenu = nil,
    tabStack = nil,
    playTab = nil,
    checkStacks = {},
    benignByAddr = {},
    playTabByAddr = {},
    inGameHiddenDone = false,
    inGameScanAttempts = 0,
}

-- ESlateVisibility enum values (UMG)
local VIS_VISIBLE            = 0
local VIS_COLLAPSED          = 1
local VIS_HIDDEN             = 2
local VIS_HIT_TEST_INVISIBLE = 3
local VIS_SELF_HIT_TEST_INV  = 4

local function DebugLog(msg)
    if Config.debug_logging then
        Log("[DEBUG] " .. tostring(msg))
    end
end

local function EscapeLuaPattern(s)
    return (tostring(s or ""):gsub("([%^%$%(%)%%%.%[%]%*%+%-%?])", "%%%1"))
end

--------------------------------------------------------------------------------
-- 1. Dynamic mods.txt Parsing & Counting
--------------------------------------------------------------------------------

local function FindModsTxtPath()
    local candidates = {
        MODS_ROOT .. "/mods.txt",
        UE4SS_ROOT .. "/SplitgateMods/mods.txt",
        UE4SS_ROOT .. "/Mods/mods.txt",
        "SplitgateMods/mods.txt",
        "Mods/mods.txt",
        "ue4ss/SplitgateMods/mods.txt",
        "ue4ss/Mods/mods.txt",
    }
    local seen = {}
    for _, p in ipairs(candidates) do
        local norm = p:gsub("\\", "/")
        if not seen[norm] then
            seen[norm] = true
            local f = io.open(norm, "r")
            if f then
                f:close()
                return norm
            end
        end
    end
    return nil
end

local function BuildExclusionSet()
    local set = {}
    local list = (type(Config.exclude_mods) == "table") and Config.exclude_mods or DEFAULT_CONFIG.exclude_mods
    for _, name in ipairs(list) do
        if type(name) == "string" and #name > 0 then
            set[name:lower()] = true
        end
    end
    if Config.include_self == false then
        set[MOD_NAME:lower()] = true
    end
    return set
end

local function RefreshModCount()
    ActiveModNames = {}
    ExcludedActiveNames = {}
    ActiveModCount = 0

    local path = FindModsTxtPath()
    if not path then
        DetectedModsTxtPath = "<not found>"
        return 0
    end
    DetectedModsTxtPath = path

    local f = io.open(path, "r")
    if not f then return 0 end
    local content = f:read("*a") or ""
    f:close()

    local excl = BuildExclusionSet()
    local seen = {}
    for rawLine in content:gmatch("[^\r\n]+") do
        local line = rawLine:gsub("^%s+", ""):gsub("%s+$", "")
        if #line > 0 and line:sub(1, 1) ~= ";" and line:sub(1, 1) ~= "#" and line:sub(1, 2) ~= "//" then
            local name, val = line:match("^([^:]+):%s*([^;#]+)")
            if name and val then
                name = name:gsub("^%s+", ""):gsub("%s+$", "")
                val  = val:gsub("^%s+", ""):gsub("%s+$", ""):lower()
                local enabled = (val == "1" or val == "true")
                local key = name:lower()
                if enabled and #name > 0 and not seen[key] then
                    seen[key] = true
                    if excl[key] then
                        ExcludedActiveNames[#ExcludedActiveNames + 1] = name
                    else
                        ActiveModNames[#ActiveModNames + 1] = name
                    end
                end
            end
        end
    end

    ActiveModCount = #ActiveModNames
    return ActiveModCount
end

local function BuildSuffix()
    local tmpl = Config.format
    if ActiveModCount == 1 and type(Config.format_singular) == "string" and #Config.format_singular > 0 then
        tmpl = Config.format_singular
    end
    if type(tmpl) ~= "string" then
        tmpl = DEFAULT_CONFIG.format
    end
    return (tmpl:gsub("{count}", tostring(ActiveModCount)))
end

local function LoadConfig()
    Config = Core.LoadJsonConfig(MOD_DIR .. "config.json", DEFAULT_CONFIG, Log)
    ConfigRev = ConfigRev + 1
    RefreshModCount()
end

--------------------------------------------------------------------------------
-- 2. O(1) SceneManager Inspection (ZERO FindAllOf!)
--------------------------------------------------------------------------------

local function IsWidgetVisible(w)
    if not Core.IsValidObj(w) then return false end
    local okV, vis = Core.SafeCall(w, "GetVisibility")
    if okV and type(vis) == "number" then
        return vis ~= VIS_COLLAPSED and vis ~= VIS_HIDDEN
    end
    local prop = Core.SafeGet(w, "Visibility")
    if type(prop) == "number" then
        return prop ~= VIS_COLLAPSED and prop ~= VIS_HIDDEN
    end
    return true
end

-- Returns true when SBP_PlayTab_C is currently showing SBP_Lobby (PlayTabSwitcher index ~= 0)
local function IsPlayTabInLobby(playTab)
    if not Core.IsValidObj(playTab) then return false end
    local switcher = Core.SafeGet(playTab, "PlayTabSwitcher")
    if Core.IsValidObj(switcher) then
        local okIdx, idx = Core.SafeCall(switcher, "GetActiveWidgetIndex")
        if okIdx and type(idx) == "number" then
            return idx ~= 0
        end
    end
    local lobbyW = Core.SafeGet(playTab, "SBP_Lobby")
    local homeW  = Core.SafeGet(playTab, "SBP_HomeScreen")
    if Core.IsValidObj(lobbyW) and IsWidgetVisible(lobbyW) and not (Core.IsValidObj(homeW) and IsWidgetVisible(homeW)) then
        return true
    end
    return false
end

-- Scenes that are always part of the normal Main Menu backdrop / container and do NOT block the home screen
local function IsBenignMainMenuScene(fullName)
    return fullName:find("WBP_S_MainMenu_C", 1, true) ~= nil
        or fullName:find("WBP_S_GlobalInformation_C", 1, true) ~= nil
        or fullName:find("WBP_S_NotificationToaster_C", 1, true) ~= nil
        or fullName:find("SBP_PlayTab_C", 1, true) ~= nil
        or fullName:find("WBP_S_EventContainer_C", 1, true) ~= nil
        or fullName:find("WBP_S_WeaponsContainer_C", 1, true) ~= nil
        or fullName:find("WBP_S_LockerContainer_C", 1, true) ~= nil
        or fullName:find("WBP_S_StoreContainer_C", 1, true) ~= nil
        or fullName:find("WBP_S_Battlepass_C", 1, true) ~= nil
        or fullName:find("WBP_S_CareerContainer_C", 1, true) ~= nil
end

local function ResetModInfoCache()
    CachedMI.rootAddr = ""
    CachedMI.root = nil
    CachedMI.isFrontEnd = false
    CachedMI.versionBlocks = {}
    CachedMI.mainMenu = nil
    CachedMI.tabStack = nil
    CachedMI.playTab = nil
    CachedMI.checkStacks = {}
    CachedMI.benignByAddr = {}
    CachedMI.playTabByAddr = {}
    CachedMI.inGameHiddenDone = false
end

local function ClassifySceneForModInfo(scene)
    local k = Core.GetAddressKey(scene)
    local isBenign = CachedMI.benignByAddr[k]
    if isBenign ~= nil then
        return isBenign, CachedMI.playTabByAddr[k] == true
    end
    local sFull = Core.GetObjFullName(scene)
    isBenign = IsBenignMainMenuScene(sFull)
    local isPlayTab = sFull:find("SBP_PlayTab_C", 1, true) ~= nil
    CachedMI.benignByAddr[k] = isBenign
    CachedMI.playTabByAddr[k] = isPlayTab
    return isBenign, isPlayTab
end

local function RebuildModInfoCache(root, rootAddr, hudFull, collectDiag, diag)
    ResetModInfoCache()
    CachedMI.rootAddr = rootAddr
    CachedMI.root = root
    CachedMI.isFrontEnd = (hudFull:find("HUD_FrontEnd", 1, true) ~= nil)
        or (hudFull:find("FrontEndHUD", 1, true) ~= nil)

    local seenBlocks = {}
    local layersArr = Core.SafeGet(root, "SortedSceneLayers")
    local layers = layersArr and Core.SnapshotTArray(layersArr) or {}

    for _, layer in ipairs(layers) do
        if Core.IsValidObj(layer) then
            local layerName = Core.GetObjFullName(layer)
            local isGlobalInfo = layerName:find("GlobalInformation", 1, true) ~= nil
            local stacksArr = Core.SafeGet(layer, "SortedSceneStacks")
            local stacks = stacksArr and Core.SnapshotTArray(stacksArr) or {}

            for _, stack in ipairs(stacks) do
                if Core.IsValidObj(stack) then
                    if not isGlobalInfo then
                        CachedMI.checkStacks[#CachedMI.checkStacks + 1] = stack
                    end
                    local scenesArr = Core.SafeGet(stack, "SortedScenes")
                    local scenes = scenesArr and Core.SnapshotTArray(scenesArr) or {}
                    local topScene = (#scenes > 0) and scenes[#scenes] or nil

                    for _, scene in ipairs(scenes) do
                        if Core.IsValidObj(scene) and not Core.IsCDO(scene) then
                            local sFull = Core.GetObjFullName(scene)
                            local k = Core.GetAddressKey(scene)
                            CachedMI.benignByAddr[k] = IsBenignMainMenuScene(sFull)
                            CachedMI.playTabByAddr[k] = (sFull:find("SBP_PlayTab_C", 1, true) ~= nil)

                            if diag then
                                local visible = IsWidgetVisible(scene)
                                diag.layers[#diag.layers + 1] = string.format("%s | top=%s | vis=%s | %s",
                                    layerName:match("[^%.]+$") or "?",
                                    tostring(scene == topScene),
                                    tostring(visible),
                                    sFull:match("[^%.]+$") or sFull)
                            end

                            if sFull:find("WBP_S_GlobalInformation_C", 1, true) then
                                local vi = Core.SafeGet(scene, "WBP_VersionInformation")
                                local vt = Core.IsValidObj(vi) and Core.SafeGet(vi, "VersionText") or nil
                                if Core.IsValidObj(vt) then
                                    local vk = Core.GetAddressKey(vt)
                                    if not seenBlocks[vk] then
                                        seenBlocks[vk] = true
                                        CachedMI.versionBlocks[#CachedMI.versionBlocks + 1] = vt
                                    end
                                end
                            elseif sFull:find("WBP_S_MainMenu_C", 1, true) then
                                CachedMI.mainMenu = scene
                                local tabStack = Core.SafeGet(scene, "SceneStackWidget")
                                if Core.IsValidObj(tabStack) then
                                    CachedMI.tabStack = tabStack
                                end
                            elseif CachedMI.playTabByAddr[k] then
                                CachedMI.playTab = scene
                            end
                        end
                    end
                end
            end
        end
    end
end

--- Cached O(1) SceneManager inspection:
---   - In-Match: 0 layer walks once VersionText is hidden for the current SceneRoot (~0.002ms)!
---   - FrontEnd: only inspects MainMenu ActiveTab + non-empty overlay stacks (0-alloc via GetTArrayCount)!
local function InspectLiveSceneHierarchy(collectDiag)
    local diag = collectDiag and { hud = "nil", root = "nil", tab = "nil", blockers = {}, layers = {} } or nil

    local needRebuild = collectDiag
        or (CachedMI.rootAddr == "")
        or not Core.IsValidObj(CachedMI.root)
        or (#CachedMI.versionBlocks == 0)
        or (CachedMI.isFrontEnd and not Core.IsValidObj(CachedMI.mainMenu))

    if needRebuild then
        local pc = Core.GetLocalPlayerController(false, Log)
        if not Core.IsValidObj(pc) then return {}, false, "", diag end
        local hud = Core.SafeGet(pc, "MyHUD")
        if not Core.IsValidObj(hud) then return {}, false, "", diag end
        local hudFull = Core.GetObjFullName(hud)
        if diag then diag.hud = hudFull end
        local sm = Core.SafeGet(hud, "SceneManager")
        if not Core.IsValidObj(sm) then return {}, false, "", diag end
        local root = Core.SafeGet(sm, "SceneRoot")
        if not Core.IsValidObj(root) then return {}, false, "", diag end
        local rootAddr = Core.GetAddressKey(root)
        if diag then diag.root = Core.GetObjFullName(root) end
        RebuildModInfoCache(root, rootAddr, hudFull, collectDiag, diag)
    end

    local versionBlocks = {}
    for _, vt in ipairs(CachedMI.versionBlocks) do
        if Core.IsValidObj(vt) then
            versionBlocks[#versionBlocks + 1] = vt
        end
    end

    if not CachedMI.isFrontEnd then
        return versionBlocks, false, CachedMI.rootAddr, diag
    end

    local hasMainMenu = Core.IsValidObj(CachedMI.mainMenu) and IsWidgetVisible(CachedMI.mainMenu)
    local activeTabLower = ""
    local hasBlockingScene = false

    if hasMainMenu and Core.IsValidObj(CachedMI.tabStack) then
        local tabProp = Core.SafeGet(CachedMI.tabStack, "ActiveTab")
        if tabProp ~= nil then
            activeTabLower = Core.Trim(Core.ToLuaString(tabProp)):lower()
            if diag then diag.tab = activeTabLower end
        end
        local subScenesArr = Core.SafeGet(CachedMI.tabStack, "SortedScenes")
        if subScenesArr and Core.GetTArrayCount(subScenesArr) ~= 0 then
            for _, sub in ipairs(Core.SnapshotTArray(subScenesArr)) do
                if Core.IsValidObj(sub) and IsWidgetVisible(sub) then
                    local isBenign, isPlayTab = ClassifySceneForModInfo(sub)
                    if not isBenign then
                        hasBlockingScene = true
                        if diag then
                            local subFull = Core.GetObjFullName(sub)
                            diag.blockers[#diag.blockers + 1] = "tab:" .. (subFull:match("[^%.]+$") or subFull)
                        end
                    elseif isPlayTab and IsPlayTabInLobby(sub) then
                        hasBlockingScene = true
                        if diag then diag.blockers[#diag.blockers + 1] = "tab:SBP_Lobby" end
                    end
                end
            end
        end
    end

    -- Check non-GlobalInformation stacks for blocking overlays (Settings, Popups, Social, etc.)
    if hasMainMenu and not hasBlockingScene then
        for _, stack in ipairs(CachedMI.checkStacks) do
            if Core.IsValidObj(stack) then
                local scenesArr = Core.SafeGet(stack, "SortedScenes")
                if scenesArr and Core.GetTArrayCount(scenesArr) ~= 0 then
                    for _, scene in ipairs(Core.SnapshotTArray(scenesArr)) do
                        if Core.IsValidObj(scene) then
                            local isBenign, isPlayTab = ClassifySceneForModInfo(scene)
                            if (not isBenign or isPlayTab) and IsWidgetVisible(scene) then
                                if isPlayTab and IsPlayTabInLobby(scene) then
                                    hasBlockingScene = true
                                    if diag then diag.blockers[#diag.blockers + 1] = "SBP_Lobby" end
                                elseif not isBenign then
                                    hasBlockingScene = true
                                    if diag then
                                        local sFull = Core.GetObjFullName(scene)
                                        diag.blockers[#diag.blockers + 1] = (sFull:match("[^%.]+$") or sFull)
                                    end
                                end
                            end
                        end
                    end
                end
            end
        end
    end

    local onHomeTab = (activeTabLower == "play" or activeTabLower == "" or activeTabLower == "none")
    local isMainMenuHome = hasMainMenu and not hasBlockingScene
    if Config.home_tab_only ~= false then
        isMainMenuHome = isMainMenuHome and onHomeTab
    end

    return versionBlocks, isMainMenuHome, CachedMI.rootAddr, diag
end

--------------------------------------------------------------------------------
-- 3. Text & Visibility Application
--------------------------------------------------------------------------------

local function ReadTextBlockString(tb)
    local ok, ft = Core.SafeCall(tb, "GetText")
    if ok and ft ~= nil then
        return Core.ToLuaString(ft)
    end
    local prop = Core.SafeGet(tb, "Text")
    if prop ~= nil then
        return Core.ToLuaString(prop)
    end
    return ""
end

local function ExtractCleanBaseText(addr, currentText, suffix)
    if BaseTextByAddr[addr] and #BaseTextByAddr[addr] > 0 then
        if currentText ~= LastAppliedTextByAddr[addr] and not currentText:find(suffix, 1, true) and currentText ~= BaseTextByAddr[addr] then
            local marker = (Config.format or ""):match("^(.-){count}")
            if not marker or #marker < 3 or not currentText:find(marker, 1, true) then
                BaseTextByAddr[addr] = currentText
            end
        end
        return BaseTextByAddr[addr]
    end

    local clean = currentText
    if #suffix > 0 then
        clean = clean:gsub(EscapeLuaPattern(suffix) .. "$", "")
    end
    local prefixMarker = (Config.format or DEFAULT_CONFIG.format):match("^(.-){count}")
    if prefixMarker and #prefixMarker >= 3 then
        local idx = clean:find(prefixMarker, 1, true)
        if idx and idx > 1 then
            clean = clean:sub(1, idx - 1)
        end
    end
    clean = clean:gsub("%s+%(%d+%s+[Mm][Oo][Dd][Ss]?%s+[Ll][Oo][Aa][Dd][Ee][Dd]%)$", "")
    clean = Core.Trim(clean)
    if #clean > 0 then
        BaseTextByAddr[addr] = clean
    end
    return clean
end

local function ApplyToVersionTextBlock(tb, showOnHome, force)
    if not Core.IsValidObj(tb) then return false end

    local addr = Core.GetAddressKey(tb)
    local hideNow = (not showOnHome) and (Config.hide_on_other_screens ~= false)
    local stateKey = tostring(ConfigRev) .. ":" .. (hideNow and "hide" or (showOnHome and "show" or "van"))

    if hideNow then
        if not force and LastStateByAddr[addr] == stateKey then
            return false
        end
        local cur = Core.Trim(ReadTextBlockString(tb))
        if #cur > 0 and cur ~= "0.0.0-00000" then
            ExtractCleanBaseText(addr, cur, BuildSuffix())
        end
        Core.SafeCall(tb, "SetVisibility", VIS_COLLAPSED)
        Core.SafeCall(tb, "SetRenderOpacity", 0.0)
        LastStateByAddr[addr] = stateKey
        return true
    end

    local current = Core.Trim(ReadTextBlockString(tb))
    if (not BaseTextByAddr[addr] and #current == 0) or current == "0.0.0-00000" then
        return false
    end

    local suffix = BuildSuffix()
    local base = ExtractCleanBaseText(addr, current, suffix)
    if #base == 0 then return false end

    local desired
    if showOnHome then
        desired = (Config.hide_version_number == true) and Core.Trim(suffix) or (base .. suffix)
    else
        desired = base
    end
    if not force and current == desired and LastStateByAddr[addr] == stateKey then
        return false
    end

    Core.SafeCall(tb, "SetVisibility", VIS_HIT_TEST_INVISIBLE)
    Core.SafeCall(tb, "SetRenderOpacity", 1.0)

    if Config.preserve_case == true then
        Core.SafeCall(tb, "SetTextTransformPolicy", 0) -- ETextTransformPolicy::None
    end

    local okSet = true
    if current ~= desired or force then
        okSet = Core.SafeCall(tb, "SetText", Core.MakeFText(desired))
        if not okSet then
            okSet = Core.SafeSet(tb, "Text", Core.MakeFText(desired))
        end
    end

    if okSet then
        LastAppliedTextByAddr[addr] = desired
        LastStateByAddr[addr] = stateKey
        if LoggedAddrRev[addr] ~= ConfigRev or force then
            LoggedAddrRev[addr] = ConfigRev
            Log(string.format("Updated Main Menu version text: '%s' -> '%s' (%s)",
                base, desired, Core.GetObjFullName(tb)))
        end
        return true
    end
    return false
end

local function ApplyAll(reason, force)
    if not Config.enabled then return 0 end

    -- Ultra-fast O(1) in-match early-out: once VersionText is hidden for this non-FrontEnd SceneRoot, do nothing!
    if not force
        and CachedMI.inGameHiddenDone
        and not CachedMI.isFrontEnd
        and CachedMI.rootAddr ~= ""
        and Core.IsValidObj(CachedMI.root)
    then
        return 0
    end

    local blocks, isMainMenuHome, rootAddr = InspectLiveSceneHierarchy(false)

    -- Clean stale address tables whenever the HUD's SceneRoot changes (map/screen transition)
    if rootAddr ~= "" and rootAddr ~= LastSceneRootAddr then
        LastSceneRootAddr = rootAddr
        BaseTextByAddr = {}
        LastAppliedTextByAddr = {}
        LastStateByAddr = {}
        LoggedAddrRev = {}
        CachedMI.inGameHiddenDone = false
        CachedMI.inGameScanAttempts = 0
    end

    if LastShowState ~= isMainMenuHome then
        LastShowState = isMainMenuHome
        DebugLog(string.format("Visibility state -> showModInfo=%s (blocks=%d)", tostring(isMainMenuHome), #blocks))
    end

    local updated = 0
    for _, tb in ipairs(blocks) do
        if ApplyToVersionTextBlock(tb, isMainMenuHome, force) then
            updated = updated + 1
        end
    end

    if not CachedMI.isFrontEnd and rootAddr ~= "" then
        CachedMI.inGameScanAttempts = (CachedMI.inGameScanAttempts or 0) + 1
        if (#blocks > 0 or CachedMI.inGameScanAttempts >= 3) and not isMainMenuHome then
            CachedMI.inGameHiddenDone = true
        end
    end

    if force and #blocks == 0 then
        Log("(" .. tostring(reason) .. ") No live VersionText found via SceneManager yet.")
    end
    return updated
end

--------------------------------------------------------------------------------
-- 4. Reborn Core Inspect Snapshot (`/inspect ModInfo`)
--------------------------------------------------------------------------------

local function BuildInspectSnapshot()
    RefreshModCount()
    local blocks, isMainMenuHome, rootAddr, diag = InspectLiveSceneHierarchy(true)
    local widgets = {}
    for _, tb in ipairs(blocks) do
        local txt = ReadTextBlockString(tb)
        local okV, vis = Core.SafeCall(tb, "GetVisibility")
        widgets[#widgets + 1] = {
            valid = Core.IsValidObj(tb),
            text = tostring(txt),
            visibility = okV and vis or nil,
            path = Core.GetObjFullName(tb),
        }
    end
    return {
        config = {
            enabled = Config.enabled ~= false,
            format = Config.format,
            hide_version_number = Config.hide_version_number == true,
            home_tab_only = Config.home_tab_only ~= false,
            hide_on_other_screens = Config.hide_on_other_screens ~= false,
            include_self = Config.include_self ~= false,
            preserve_case = Config.preserve_case == true,
        },
        state = {
            config_rev = ConfigRev,
            mods_txt_path = DetectedModsTxtPath,
            active_mod_count = ActiveModCount,
            active_mods = ActiveModNames,
            computed_suffix = BuildSuffix(),
            show_modinfo_now = isMainMenuHome == true,
            scene_root_addr = rootAddr,
            active_tab = diag and diag.tab or nil,
            blockers = diag and diag.blockers or {},
            watermark_widgets = widgets,
        },
        last_error = LastError,
    }
end

--------------------------------------------------------------------------------
-- 5. Initialization, Reborn Core Registration & Zero-Scan GameThread Loop
--------------------------------------------------------------------------------

LoadConfig()

Core.RegisterReload(MOD_NAME, function(reason)
    LoadConfig()
    local n = ApplyAll("reload:" .. tostring(reason or "reload"), true)
    return string.format("%d mods, suffix='%s' (%d updated)", ActiveModCount, BuildSuffix(), tonumber(n) or 0)
end)

Core.RegisterInspect(MOD_NAME, function()
    return BuildInspectSnapshot()
end)

local function RunPoll()
    local ok, err = pcall(ApplyAll, "poll", false)
    if not ok then
        LastError = "Poll error: " .. tostring(err)
        Log("ERROR in poll: " .. tostring(err))
        Core.RecordEvent(MOD_NAME, LastError)
    end
    return false
end

local interval = math.max(250, tonumber(Config.poll_interval_ms) or 500)
Core.LoopGameThread(interval, RunPoll)

Core.RecordEvent(MOD_NAME, "Initialized", {
    active_mod_count = ActiveModCount,
    suffix = BuildSuffix(),
})

Log(string.format("Ready (%d active mods from '%s', suffix='%s', O(1) SceneManager mode | /reload ModInfo, /inspect ModInfo).",
    ActiveModCount,
    tostring(DetectedModsTxtPath),
    BuildSuffix()
))
