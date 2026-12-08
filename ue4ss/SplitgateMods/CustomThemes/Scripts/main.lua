-- ============================================================================
-- CustomThemes (SplitgateMods) — Standalone Modular UI Theme Engine
-- Ultra-lightweight O(1) FrontEnd & The Lab UI Theme System for Splitgate 2:
--   - Loads standalone JSON themes from `SplitgateMods/CustomThemes/themes/<name>.json`
--   - Supports FrontEnd screens (Navigation, Home, Lobby, Weapons, Locker, Career,
--     Settings, Social) and optional The Lab (Creative Mode) Dark Mode
--   - Lossless vanilla color caching: disabling (`enabled: false`, `/theme off`,
--     `/theme vanilla`, or `/theme lab off`) restores original stock colors cleanly
--   - ZERO FindAllOf in polls & cached O(1) SceneRoot pointers (~0.005ms/poll)
--   - Reborn Core Slash Commands:
--       `/theme [on|off|vanilla|<name>|list|lab <on|off>|status]`
--       (aliases: `/themes`, `/customthemes`), `/reload CustomThemes` (`F9`),
--       `/inspect CustomThemes [colors]`
-- ============================================================================

local MOD_NAME = "CustomThemes"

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
    return modsRoot .. "/" .. MOD_NAME .. "/", modsRoot
end

local MOD_DIR = BootstrapPaths()
local Core = require("sg2_core")
local ThemeEngine = require("theme_engine")

local function Log(msg)
    print("[" .. MOD_NAME .. "] " .. tostring(msg) .. "\n")
end

local DEFAULT_CONFIG = {
    enabled = true,
    active_theme = "reborn",
    lab_dark_mode = true,
    poll_interval_ms = 250,
    debug_logging = false,
}

-- ESlateVisibility enum values (UMG)
local VIS_COLLAPSED = 1
local VIS_HIDDEN    = 2

local Config = {}
local ConfigRev = 0
local LastError = nil
local InApplyAll = false
local HookWakeScheduled = false
local HooksRegistered = false
local Themes = nil

-- Cached O(1) FrontEnd pointers per SceneRoot (eliminates scene traversal on idle polls!)
local CachedFE = {
    rootAddr = "",
    root = nil,
    sceneManager = nil,
    mainMenu = nil,
    home = nil,
    playTab = nil,
    mainLayer = nil,
    pauseLayer = nil,
    navItemsCached = nil,
}

-- Cached O(1) Creative / The Lab pointer (checked once per SceneRoot, 0 overhead in normal matches!)
local CachedLab = {
    rootAddr = "",
    root = nil,
    isCreative = false,
    scene = nil,
}

local LastNonFeHud = nil
local LastNonFeHudAddr = 0

local function DebugLog(msg)
    if Config.debug_logging then
        Log("[DEBUG] " .. tostring(msg))
    end
end

--------------------------------------------------------------------------------
-- 1. Widget & Reflection Helpers
--------------------------------------------------------------------------------

local function GetShortWidgetName(obj)
    local full = Core.GetObjFullName(obj)
    return full:match("%.([^%.]+)$") or full
end

local function GetClassNameSafe(obj)
    if not Core.IsValidObj(obj) then return "" end
    local ok, cls = pcall(function() return obj:GetClass() end)
    if ok and Core.IsValidObj(cls) then
        return GetShortWidgetName(cls)
    end
    return ""
end

local function GetWidgetVisibility(w)
    if not Core.IsValidObj(w) then return nil end
    local ok, vis = Core.SafeCall(w, "GetVisibility")
    if ok and type(vis) == "number" then return vis end
    local prop = Core.SafeGet(w, "Visibility")
    if type(prop) == "number" then return prop end
    return nil
end

local function GetWidgetOpacity(w)
    if not Core.IsValidObj(w) then return nil end
    local ok, op = Core.SafeCall(w, "GetRenderOpacity")
    if ok and type(op) == "number" then return op end
    local prop = Core.SafeGet(w, "RenderOpacity")
    if type(prop) == "number" then return prop end
    return nil
end

local function StripRichTextTags(str)
    if type(str) ~= "string" then return "" end
    local plain = str:gsub("<[^>]*>", " ")
    return Core.Trim((plain:gsub("%s+", " ")))
end

local function IsTextWidget(w)
    if not Core.IsValidObj(w) then return false end
    local okA, isT = pcall(function()
        return w:IsA("/Script/UMG.TextBlock") or w:IsA("/Script/UMG.RichTextBlock")
    end)
    if okA and isT == true then return true end
    local cls = GetClassNameSafe(w):lower()
    return cls:find("textblock", 1, true) ~= nil
end

local function ReadWidgetText(w)
    if not IsTextWidget(w) then return "" end
    local ok, txt = Core.SafeCall(w, "GetText")
    if ok and txt ~= nil then
        local s = Core.Trim(Core.ToLuaString(txt))
        if #s > 0 and not s:find("TrivialObject:", 1, true) and not s:find("PropertyNotFound", 1, true) then
            return s
        end
    end
    local prop = Core.SafeGet(w, "Text")
    if prop ~= nil then
        local s = Core.Trim(Core.ToLuaString(prop))
        if #s > 0 and not s:find("TrivialObject:", 1, true) and not s:find("PropertyNotFound", 1, true) then
            return s
        end
    end
    return ""
end

local function GetDynamicEntryBoxWidgets(entryBox)
    if not Core.IsValidObj(entryBox) then return {} end

    local function FilterValid(list)
        local valid = {}
        for _, item in ipairs(list) do
            if Core.IsValidObj(item) then
                valid[#valid + 1] = item
            end
        end
        return valid
    end

    local pool = Core.SafeGet(entryBox, "EntryWidgetPool")
    if pool ~= nil then
        local okA, activeArr = pcall(function() return pool.ActiveWidgets end)
        if okA and activeArr ~= nil then
            local valid = FilterValid(Core.SnapshotTArray(activeArr))
            if #valid > 0 then return valid end
        end
    end

    local okE, entries = Core.SafeCall(entryBox, "GetAllEntries")
    if okE and entries ~= nil then
        local valid = FilterValid(Core.SnapshotTArray(entries))
        if #valid > 0 then return valid end
    end

    return {}
end

local function GetCachedNavItems(mainMenu, forceRefresh)
    if not Core.IsValidObj(mainMenu) then return {} end
    if not forceRefresh and CachedFE.navItemsCached ~= nil and #CachedFE.navItemsCached > 0 then
        local allValid = true
        for _, it in ipairs(CachedFE.navItemsCached) do
            if not Core.IsValidObj(it) then allValid = false; break end
        end
        if allValid then return CachedFE.navItemsCached end
    end
    local navW = Core.SafeGet(mainMenu, "MenuNavigation")
    local navBox = Core.IsValidObj(navW) and Core.SafeGet(navW, "NavItemBox") or nil
    if not Core.IsValidObj(navBox) then return {} end
    local items = GetDynamicEntryBoxWidgets(navBox)
    if #items > 0 then
        CachedFE.navItemsCached = items
    end
    return items
end

--------------------------------------------------------------------------------
-- 2. O(1) FrontEnd & Creative/Lab Scene Context Caching
--------------------------------------------------------------------------------

local function ResetFrontEndCache()
    CachedFE = {
        rootAddr = "",
        root = nil,
        sceneManager = nil,
        mainMenu = nil,
        home = nil,
        playTab = nil,
        mainLayer = nil,
        pauseLayer = nil,
        navItemsCached = nil,
    }
    LastNonFeHud = nil
    LastNonFeHudAddr = 0
    if Themes then Themes:ResetCache() end
end

local function GetFrontEndContext(forceRebuild)
    if not forceRebuild
        and CachedFE.rootAddr ~= ""
        and Core.IsValidObj(CachedFE.root)
        and Core.IsValidObj(CachedFE.mainMenu)
    then
        return CachedFE
    end

    local pc = Core.GetLocalPlayerController(false, Log)
    if not Core.IsValidObj(pc) then return nil end

    local hud = Core.SafeGet(pc, "MyHUD")
    if not Core.IsValidObj(hud) then return nil end

    local hudAddr = Core.GetAddress(hud)
    if not forceRebuild and hudAddr ~= 0 and hudAddr == LastNonFeHudAddr and Core.IsValidObj(LastNonFeHud) then
        return nil
    end

    local hudFull = Core.GetObjFullName(hud)
    local isFrontEnd = hudFull:find("HUD_FrontEnd", 1, true) ~= nil
        or hudFull:find("FrontEndHUD", 1, true) ~= nil
    if not isFrontEnd then
        LastNonFeHud = hud
        LastNonFeHudAddr = hudAddr
        if CachedFE.rootAddr ~= "" then
            ResetFrontEndCache()
        end
        return nil
    end
    LastNonFeHud = nil
    LastNonFeHudAddr = 0

    local sm = Core.SafeGet(hud, "SceneManager")
    if not Core.IsValidObj(sm) then return nil end
    local root = Core.SafeGet(sm, "SceneRoot")
    if not Core.IsValidObj(root) then return nil end

    local rootAddr = Core.GetAddressKey(root)

    if not forceRebuild
        and rootAddr == CachedFE.rootAddr
        and Core.IsValidObj(CachedFE.mainMenu)
    then
        return CachedFE
    end

    if rootAddr ~= CachedFE.rootAddr then
        ResetFrontEndCache()
        CachedFE.rootAddr = rootAddr
    end

    CachedFE.root = root
    CachedFE.sceneManager = sm

    local seen = {}
    local function InspectSceneObj(scene, depth)
        if depth > 4 or not Core.IsValidObj(scene) or Core.IsCDO(scene) then return end
        local k = Core.GetAddressKey(scene)
        if seen[k] then return end
        seen[k] = true

        local sFull = Core.GetObjFullName(scene)
        local sClass = sFull:match("^([^%s]+)") or ""

        if sClass == "WBP_S_MainMenu_C" then
            CachedFE.mainMenu = scene
        elseif sClass == "SBP_HomeScreen_C" then
            CachedFE.home = scene
        elseif sClass == "SBP_PlayTab_C" then
            CachedFE.playTab = scene
            local home = Core.SafeGet(scene, "SBP_HomeScreen")
            if Core.IsValidObj(home) then CachedFE.home = home end
        end

        local subStack = Core.SafeGet(scene, "SceneStackWidget")
        if Core.IsValidObj(subStack) then
            local subArr = Core.SafeGet(subStack, "SortedScenes")
            if subArr then
                for _, sub in ipairs(Core.SnapshotTArray(subArr)) do
                    InspectSceneObj(sub, depth + 1)
                end
            end
        end
    end

    local layersArr = Core.SafeGet(root, "SortedSceneLayers")
    if layersArr then
        for _, layer in ipairs(Core.SnapshotTArray(layersArr)) do
            if Core.IsValidObj(layer) then
                local lFull = Core.GetObjFullName(layer)
                local isPauseLayer = lFull:find("PauseMenu", 1, true) ~= nil
                local isMainLayer = lFull:find("Layer.Main", 1, true) ~= nil
                if isMainLayer then
                    CachedFE.mainLayer = layer
                elseif isPauseLayer then
                    CachedFE.pauseLayer = layer
                end
                if isMainLayer or isPauseLayer then
                    local stacksArr = Core.SafeGet(layer, "SortedSceneStacks")
                    if stacksArr then
                        for _, stack in ipairs(Core.SnapshotTArray(stacksArr)) do
                            if Core.IsValidObj(stack) then
                                local scenesArr = Core.SafeGet(stack, "SortedScenes")
                                if scenesArr then
                                    for _, scene in ipairs(Core.SnapshotTArray(scenesArr)) do
                                        InspectSceneObj(scene, 0)
                                    end
                                end
                            end
                        end
                    end
                end
            end
        end
    end

    return CachedFE
end

local function GetCreativeContext(forceRebuild)
    if not forceRebuild and CachedLab.rootAddr ~= "" and Core.IsValidObj(CachedLab.root) then
        if not CachedLab.isCreative then return nil, "" end
        if Core.IsValidObj(CachedLab.scene) then
            return CachedLab.scene, CachedLab.rootAddr
        end
    end

    local pc = Core.GetLocalPlayerController(false, Log)
    if not Core.IsValidObj(pc) then return nil, "" end
    local hud = Core.SafeGet(pc, "MyHUD")
    if not Core.IsValidObj(hud) then return nil, "" end
    local sm = Core.SafeGet(hud, "SceneManager")
    if not Core.IsValidObj(sm) then return nil, "" end
    local root = Core.SafeGet(sm, "SceneRoot")
    if not Core.IsValidObj(root) then return nil, "" end

    local rootAddr = Core.GetAddressKey(root)
    if not forceRebuild and rootAddr == CachedLab.rootAddr and not CachedLab.isCreative then
        return nil, ""
    end

    CachedLab.rootAddr = rootAddr
    CachedLab.root = root
    CachedLab.isCreative = false
    CachedLab.scene = nil

    local layersArr = Core.SafeGet(root, "SortedSceneLayers")
    if layersArr then
        for _, layer in ipairs(Core.SnapshotTArray(layersArr)) do
            if Core.IsValidObj(layer) and Core.GetObjFullName(layer):find("Layer.Main", 1, true) then
                local stacksArr = Core.SafeGet(layer, "SortedSceneStacks")
                if stacksArr then
                    for _, stack in ipairs(Core.SnapshotTArray(stacksArr)) do
                        if Core.IsValidObj(stack) then
                            local scenesArr = Core.SafeGet(stack, "SortedScenes")
                            if scenesArr then
                                for _, sc in ipairs(Core.SnapshotTArray(scenesArr)) do
                                    if Core.IsValidObj(sc) and GetClassNameSafe(sc) == "WBP_S_CreativeUI_C" then
                                        CachedLab.isCreative = true
                                        CachedLab.scene = sc
                                        return sc, rootAddr
                                    end
                                end
                            end
                        end
                    end
                end
            end
        end
    end
    return nil, ""
end

--------------------------------------------------------------------------------
-- 3. Theme Engine & Master Apply Pipeline
--------------------------------------------------------------------------------

Themes = ThemeEngine.New({
    Core = Core,
    Log = function(m) Log(tostring(m)) end,
    DebugLog = DebugLog,
    modDir = MOD_DIR,
    getNavItemsFn = GetCachedNavItems,
})

local EnsureMainMenuEventHooks = nil

local function IsLabThemeActive()
    return (Config.enabled ~= false)
        and (Themes ~= nil and Themes.enabled == true)
        and (Config.lab_dark_mode ~= false)
end

local function ApplyAllBody(reason, force, preResolvedFe)
    if not Config.enabled and not force then
        return 0
    end

    local fe = (not force and preResolvedFe ~= nil) and preResolvedFe or GetFrontEndContext(force == true)
    if not fe then
        if Themes then
            local labEnabled = IsLabThemeActive()
            if labEnabled or force or #Themes.labOrder > 0 then
                local labScene, labRootAddr = GetCreativeContext(force == true)
                if Core.IsValidObj(labScene) then
                    return Themes:ApplyToCreativeUI(labScene, labRootAddr, labEnabled, force == true)
                end
            end
        end
        return 0
    end

    if Core.IsValidObj(fe.mainMenu) and EnsureMainMenuEventHooks then
        EnsureMainMenuEventHooks()
    end

    if Themes then
        return Themes:ApplyToFrontEnd(fe, force == true)
    end
    return 0
end

local function ApplyAll(reason, force, preResolvedFe)
    InApplyAll = true
    local okRun, res = pcall(ApplyAllBody, reason, force, preResolvedFe)
    InApplyAll = false
    if not okRun then
        error(res)
    end
    return res
end

local function ScheduleHookWake()
    if not Config.enabled or CachedFE.rootAddr == "" or InApplyAll or HookWakeScheduled then return end
    HookWakeScheduled = true
    Core.DelayGameThread(1, function()
        HookWakeScheduled = false
        if Config.enabled and CachedFE.rootAddr ~= "" then
            pcall(ApplyAll, "hook_wake", false)
        end
    end)
end

EnsureMainMenuEventHooks = function()
    if HooksRegistered or not Config.enabled then return end
    HooksRegistered = true
    local hookPaths = {
        "/Game/UI/MainMenu/WBP_S_MainMenu.WBP_S_MainMenu_C:OnActiveTabChanged",
    }
    local hookedCount = 0
    for _, path in ipairs(hookPaths) do
        local ok = pcall(RegisterHook, path, ScheduleHookWake)
        if ok then hookedCount = hookedCount + 1 end
    end
    pcall(NotifyOnNewObject, "/Game/UI/Settings/SBP_Settings.SBP_Settings_C", ScheduleHookWake)
    pcall(NotifyOnNewObject, "/Game/UI/MainMenu/Career/WBP_S_Career_Stats.WBP_S_Career_Stats_C", ScheduleHookWake)
    pcall(NotifyOnNewObject, "/Game/UI/MainMenu/Play/Playlists/SBP_Playlists.SBP_Playlists_C", ScheduleHookWake)
    if Config.debug_logging then
        Log("Registered MainMenu event hooks: " .. tostring(hookedCount) .. "/" .. tostring(#hookPaths))
    end
end

local function LoadConfig()
    Config = Core.LoadJsonConfig(MOD_DIR .. "config.json", DEFAULT_CONFIG, Log)
    ConfigRev = ConfigRev + 1
    if Themes then
        Themes:LoadTheme(Config.active_theme, Config.enabled ~= false)
    end
end

local function SaveConfig()
    local ok, err = Core.WriteJsonFile(MOD_DIR .. "config.json", Config)
    if not ok then
        Log("WARNING: Could not save config.json: " .. tostring(err))
    end
    return ok
end

--------------------------------------------------------------------------------
-- 4. One-Shot UI Color & Material Inspector (`/inspect CustomThemes colors`)
-- Triggered ONLY on manual user input (never called in any polling loop).
--------------------------------------------------------------------------------

local MATERIAL_KNOWN_VEC_PARAMS = {
    M_UI_Backgrounds = { "Color 1", "Color 2", "Gradient Color 1", "Gradient Color 2", "Diagonal Linear Gradient Color" },
    M_UI_ButtonBackground = { "Primary Color", "Secondary Color", "Primary Outline Color", "Secondary Outline Color", "Obliques Color" },
    M_UI_SimpleBox = { "Single Color", "Gradient Color 1", "Gradient Color 2", "OutlineColor", "Cut_OutlineColor", "Cut_Color", "Below Color" },
    M_UI_RoundedBox = { "Color", "Swipe Color", "Brand Color 1", "Brand Color 2", "OutlineColor", "PatternColor" },
    M_UI_Trapezoid = { "Color", "Brand Color 1", "Brand Color 2", "Brand Color 3", "OutlineColor", "AnimatedWaveColor" },
    M_UI_PlayButtonV3 = { "BrandColor1", "BrandColor2", "BrandColor3", "BgColor1", "BgColor2", "BgColor3", "LineColor", "OutlineColor" },
    M_UI_ModulableRounded_Matchmaking = { "BrandColor1", "BrandColor2", "BrandColor3", "BgColor1", "BgColor2", "BgColor3", "LineColor", "SoftCircleColor" },
    M_UI_HighlightPattern = { "Color 1", "Color 2", "Gradient Color 1", "Gradient Color 2" },
    M_UI_3SliceUVs = { "Main Color", "Secondary Color", "Pattern Color" },
    M_UI_ModulableRounded_Gradiented = { "MainColor", "Second Color" },
    M_UI_Slider = { "Fill Color", "Background Color" },
    M_UI_Vignette_Fullscreen = { "Exterior Color", "Interior Color" },
}

local FuncSigCache = {}

local function ListClassFunctions(obj, maxCount)
    local out = {}
    if not Core.IsValidObj(obj) then return out end
    local okCls, cls = pcall(function() return obj:GetClass() end)
    if not (okCls and Core.IsValidObj(cls)) then return out end
    local seen = {}
    local limit = maxCount or 60
    pcall(function()
        local cur = cls
        local depth = 0
        while Core.IsValidObj(cur) and depth < 6 and #out < limit do
            local clsName = GetShortWidgetName(cur)
            if clsName == "Object" or clsName == "Widget" or clsName == "Visual" then break end
            if cur.ForEachFunction then
                cur:ForEachFunction(function(fn)
                    if #out >= limit then return true end
                    local fnName = GetShortWidgetName(fn)
                    if not seen[fnName] and not fnName:find("ExecuteUbergraph", 1, true) then
                        seen[fnName] = true
                        out[#out + 1] = clsName .. "::" .. fnName
                    end
                end)
            end
            local okSup, sup = pcall(function() return cur:GetSuperStruct() end)
            if okSup and Core.IsValidObj(sup) then
                cur = sup
            else
                break
            end
            depth = depth + 1
        end
    end)
    return out
end

local function GetFunctionSignature(obj, targetFnName)
    if not Core.IsValidObj(obj) or type(targetFnName) ~= "string" then
        return false, -1, "", {}
    end
    local clsName = GetClassNameSafe(obj)
    local cacheKey = clsName .. "::" .. targetFnName
    if FuncSigCache[cacheKey] ~= nil then
        local c = FuncSigCache[cacheKey]
        return c.found, c.count, c.firstType, c.params or {}
    end

    local found = false
    local paramCount = 0
    local firstType = ""
    local paramList = {}

    pcall(function()
        local cur = obj:GetClass()
        local depth = 0
        while Core.IsValidObj(cur) and depth < 8 and not found do
            if cur.ForEachFunction then
                cur:ForEachFunction(function(fn)
                    local fnShort = GetShortWidgetName(fn)
                    local fnClean = fnShort:match(":([^:]+)$") or fnShort
                    if fnClean == targetFnName or fnShort == targetFnName then
                        found = true
                        if fn.ForEachProperty then
                            fn:ForEachProperty(function(prop)
                                local pName = ""
                                local pType = ""
                                local isParm = true
                                pcall(function() pName = prop:GetFName():ToString() end)
                                pcall(function() pType = prop:GetClass():GetFName():ToString() end)
                                local okFlags, flags = pcall(function() return prop:GetPropertyFlags() end)
                                if okFlags and type(flags) == "number" then
                                    isParm = ((math.floor(flags / 128) % 2) == 1)
                                elseif pName:find("CallFunc_", 1, true)
                                    or pName:find("K2Node_", 1, true)
                                    or pName:find("Temp_", 1, true)
                                then
                                    isParm = false
                                end
                                if isParm then
                                    paramCount = paramCount + 1
                                    if paramCount == 1 then firstType = pType end
                                    if #paramList < 6 then
                                        paramList[#paramList + 1] = pName .. ":" .. pType
                                    end
                                end
                            end)
                        end
                        return true
                    end
                end)
            end
            local okSup, sup = pcall(function() return cur:GetSuperStruct() end)
            if okSup and Core.IsValidObj(sup) then
                cur = sup
            else
                break
            end
            depth = depth + 1
        end
    end)

    FuncSigCache[cacheKey] = { found = found, count = paramCount, firstType = firstType, params = paramList }
    return found, paramCount, firstType, paramList
end

local function SafeFiniteNum(v, fallback)
    if type(v) ~= "number" or v ~= v or v <= -math.huge or v >= math.huge then
        return fallback or 0.0
    end
    return v
end

local function RoundFloat(v, decimals)
    local n = SafeFiniteNum(v, 0.0)
    local mult = 10 ^ (decimals or 4)
    return math.floor(n * mult + 0.5) / mult
end

local function LinearChannelToSRGBByte(c)
    local cl = math.max(0.0, math.min(1.0, SafeFiniteNum(c, 0.0)))
    local srgb
    if cl <= 0.0031308 then
        srgb = cl * 12.92
    else
        srgb = 1.055 * (cl ^ (1.0 / 2.4)) - 0.055
    end
    return math.max(0, math.min(255, math.floor(srgb * 255.0 + 0.5)))
end

local function LinearRGBAToHex(r, g, b, a)
    local rb = LinearChannelToSRGBByte(r)
    local gb = LinearChannelToSRGBByte(g)
    local bb = LinearChannelToSRGBByte(b)
    local af = math.max(0.0, math.min(1.0, SafeFiniteNum(a, 1.0)))
    if af < 0.995 then
        local ab = math.max(0, math.min(255, math.floor(af * 255.0 + 0.5)))
        return string.format("#%02X%02X%02X%02X", rb, gb, bb, ab)
    end
    return string.format("#%02X%02X%02X", rb, gb, bb)
end

local function LinearColorToTable(c)
    if c == nil then return nil end
    local ok, r, g, b, a = pcall(function() return c.R, c.G, c.B, c.A end)
    if ok and type(r) == "number" and type(g) == "number" and type(b) == "number" and type(a) == "number" then
        local rr = RoundFloat(r, 4)
        local gg = RoundFloat(g, 4)
        local bb = RoundFloat(b, 4)
        local aa = RoundFloat(a, 4)
        return {
            r = rr,
            g = gg,
            b = bb,
            a = aa,
            hex = LinearRGBAToHex(rr, gg, bb, aa),
        }
    end
    return nil
end

local function SlateColorToTable(sc)
    if sc == nil then return nil end
    local okSpec, spec = pcall(function() return sc.SpecifiedColor end)
    local tbl = okSpec and LinearColorToTable(spec) or nil
    if not tbl then return nil end
    local okRule, rule = pcall(function() return sc.ColorUseRule end)
    if okRule and type(rule) == "number" and rule ~= 0 then
        tbl.use_rule = rule
    end
    return tbl
end

local function ReadColorTagSafe(w)
    local tag = Core.SafeGet(w, "ColorOverrideTag")
    if tag == nil then return "" end
    local okN, tagName = pcall(function() return Core.ToLuaString(tag.TagName) end)
    if okN and type(tagName) == "string" and #tagName > 0 and tagName ~= "None"
        and not tagName:find("TrivialObject:", 1, true)
        and not tagName:find("PropertyNotFound", 1, true)
    then
        return tagName
    end
    return ""
end

local function IsWidgetVisuallyActive(w)
    if not Core.IsValidObj(w) then return false end
    local vis = GetWidgetVisibility(w)
    if vis == VIS_COLLAPSED or vis == VIS_HIDDEN then return false end
    local op = GetWidgetOpacity(w)
    if type(op) == "number" and op <= 0.001 then return false end
    return true
end

local function CollectMaterialInfo(mat)
    if not Core.IsValidObj(mat) then return nil, nil, false, false end
    local isMI = Core.IsA(mat, "/Script/Engine.MaterialInstance")
    local isMID = Core.IsA(mat, "/Script/Engine.MaterialInstanceDynamic")
    local isMIC = Core.IsA(mat, "/Script/Engine.MaterialInstanceConstant")
    if not isMI and not isMID then
        if Core.IsA(mat, "/Script/Engine.MaterialInterface") then
            local shortName = GetShortWidgetName(mat)
            return {
                class = GetClassNameSafe(mat),
                name = shortName,
                full_name = Core.GetObjFullName(mat),
                is_mid = false,
                is_mic = false,
            }, shortName, false, false
        end
        return nil, nil, false, false
    end

    local cls = GetClassNameSafe(mat)
    local shortName = GetShortWidgetName(mat)
    local parent = Core.SafeGet(mat, "Parent")
    local parentName = Core.IsValidObj(parent) and GetShortWidgetName(parent) or nil
    local parentFull = Core.IsValidObj(parent) and Core.GetObjFullName(parent) or nil

    local info = {
        class = cls,
        name = shortName,
        full_name = Core.GetObjFullName(mat),
        parent = parentName,
        parent_full_name = parentFull,
        is_mid = isMID,
        is_mic = isMIC,
    }

    local vecParams = {}
    local vecCount = 0

    local function ReadVectorArray(matObj, sourceTag)
        local vpv = Core.SafeGet(matObj, "VectorParameterValues")
        if vpv == nil then return end
        for _, entry in ipairs(Core.SnapshotTArray(vpv)) do
            if entry ~= nil then
                local okP, pName, pVal = pcall(function()
                    return Core.ToLuaString(entry.ParameterInfo.Name), entry.ParameterValue
                end)
                if okP and type(pName) == "string" and #pName > 0 and vecParams[pName] == nil then
                    local cTbl = LinearColorToTable(pVal)
                    if cTbl then
                        cTbl.source = sourceTag
                        vecParams[pName] = cTbl
                        vecCount = vecCount + 1
                    end
                end
            end
        end
    end

    ReadVectorArray(mat, "own")
    local curParent = parent
    local masterMatName = parentName
    local pDepth = 0
    while Core.IsValidObj(curParent) and pDepth < 4 do
        masterMatName = GetShortWidgetName(curParent)
        if Core.IsA(curParent, "/Script/Engine.MaterialInstance") then
            pDepth = pDepth + 1
            ReadVectorArray(curParent, pDepth == 1 and "parent" or ("parent_" .. tostring(pDepth)))
            curParent = Core.SafeGet(curParent, "Parent")
        else
            break
        end
    end
    if masterMatName and masterMatName ~= parentName then
        info.master_material = masterMatName
    end

    if isMID and masterMatName and MATERIAL_KNOWN_VEC_PARAMS[masterMatName] then
        local hasK2Get, k2Count = GetFunctionSignature(mat, "K2_GetVectorParameterValue")
        if hasK2Get and k2Count >= 1 then
            for _, probeName in ipairs(MATERIAL_KNOWN_VEC_PARAMS[masterMatName]) do
                if vecParams[probeName] == nil then
                    local okFn, fnParam = pcall(FName, probeName)
                    local okGet, val = Core.SafeCall(mat, "K2_GetVectorParameterValue", okFn and fnParam or probeName)
                    if okGet and val ~= nil then
                        local cTbl = LinearColorToTable(val)
                        if cTbl and ((math.abs(cTbl.r) + math.abs(cTbl.g) + math.abs(cTbl.b)) > 0.0001) then
                            cTbl.source = "probe"
                            vecParams[probeName] = cTbl
                            vecCount = vecCount + 1
                        end
                    end
                end
            end
        end
    end

    if vecCount > 0 then
        info.vector_params = vecParams
    end

    return info, parentName or shortName, isMID, isMIC
end

local function InspectCentralColorSources()
    local sources = {
        dt_common_uicolorconfig = { found = false },
        dr_uicolors = { found = false },
        data_registry_subsystem = { found = false },
        ui1047_color_config = { found = false },
        ui1047_helpers = { found = false },
        mpc_ui = { found = false },
    }

    local okDt, dt = pcall(StaticFindObject, "/Game/UI/DataTables/DT_Common_UIColorConfig.DT_Common_UIColorConfig")
    if okDt and Core.IsValidObj(dt) then
        local rowStruct = Core.SafeGet(dt, "RowStruct")
        sources.dt_common_uicolorconfig = {
            found = true,
            full_name = Core.GetObjFullName(dt),
            class = GetClassNameSafe(dt),
            row_struct = Core.IsValidObj(rowStruct) and GetShortWidgetName(rowStruct) or nil,
            ue4ss_datatable_api_safe = false,
            note = "Skipped UE4SS ForEachRow/FindRow (UObjectBase=0x30 shifts RowMap to 0x38 without MemberVariableLayout override).",
        }
    end

    local okDtLib, dtLib = pcall(StaticFindObject, "/Script/Engine.Default__DataTableFunctionLibrary")
    if okDtLib and Core.IsValidObj(dtLib) then
        sources.datatable_function_library = {
            found = true,
            functions = ListClassFunctions(dtLib, 30),
        }
    end

    local okDr, dr = pcall(StaticFindObject, "/Game/DataRegistry/DR_UIColors.DR_UIColors")
    if okDr and Core.IsValidObj(dr) then
        local dsSnap = Core.SnapshotTArray(Core.SafeGet(dr, "DataSources"))
        local rsSnap = Core.SnapshotTArray(Core.SafeGet(dr, "RuntimeSources"))
        local rtList = {}
        for i, src in ipairs(rsSnap) do
            if Core.IsValidObj(src) then
                local ct = Core.SafeGet(src, "CachedTable")
                rtList[#rtList + 1] = {
                    index = i,
                    class = GetClassNameSafe(src),
                    cached_table = Core.IsValidObj(ct) and Core.GetObjFullName(ct) or nil,
                }
            end
        end
        sources.dr_uicolors = {
            found = true,
            full_name = Core.GetObjFullName(dr),
            registry_type = Core.ToLuaString(Core.SafeGet(dr, "RegistryType")),
            data_sources_count = #dsSnap,
            runtime_sources_count = #rsSnap,
            runtime_sources = rtList,
        }
    end

    local drSub = Core.FindFirstNonDefaultOf("DataRegistrySubsystem")
    if Core.IsValidObj(drSub) then
        sources.data_registry_subsystem = {
            found = true,
            full_name = Core.GetObjFullName(drSub),
            functions = ListClassFunctions(drSub, 40),
        }
    end

    local okCfg, colorCfg = pcall(StaticFindObject, "/Script/UI1047.Default__UI1047ColorConfig")
    if okCfg and Core.IsValidObj(colorCfg) then
        local regType = Core.SafeGet(colorCfg, "ColorConfigDataRegistryType")
        sources.ui1047_color_config = {
            found = true,
            registry_type = regType and Core.ToLuaString(Core.SafeGet(regType, "Name")) or nil,
        }
    end

    local okHelp, uiHelpers = pcall(StaticFindObject, "/Script/UI1047.Default__UI1047Helpers")
    if okHelp and Core.IsValidObj(uiHelpers) then
        local colorFns = {}
        for _, fn in ipairs(ListClassFunctions(uiHelpers, 100)) do
            if fn:lower():find("color", 1, true) ~= nil then
                local clean = fn:match("::([^:]+)$") or fn
                local _, _, _, params = GetFunctionSignature(uiHelpers, clean)
                colorFns[#colorFns + 1] = {
                    name = fn,
                    params = params or {},
                }
            end
        end
        sources.ui1047_helpers = {
            found = true,
            color_functions = colorFns,
        }
    end

    local okMpc, mpc = pcall(StaticFindObject, "/Game/UI/Common/Materials/MPC_UI.MPC_UI")
    if okMpc and Core.IsValidObj(mpc) then
        local sArr = Core.SnapshotTArray(Core.SafeGet(mpc, "ScalarParameters"))
        local vArr = Core.SnapshotTArray(Core.SafeGet(mpc, "VectorParameters"))
        local sNames, vNames = {}, {}
        for _, p in ipairs(sArr) do
            local okN, nm = pcall(function() return Core.ToLuaString(p.ParameterName) end)
            if okN and #nm > 0 then sNames[#sNames + 1] = nm end
        end
        for _, p in ipairs(vArr) do
            local okN, nm = pcall(function() return Core.ToLuaString(p.ParameterName) end)
            if okN and #nm > 0 then vNames[#vNames + 1] = nm end
        end
        sources.mpc_ui = {
            found = true,
            scalar_count = #sArr,
            vector_count = #vArr,
            scalar_params = sNames,
            vector_params = vNames,
        }
    end

    return sources
end

local function InspectCustomThemeColors(triggerLabel, returnOnly)
    local t0 = os.clock()
    local trigger = tostring(triggerLabel or "manual")
    local outPath = MOD_DIR .. "color_inspect.json"

    Log("Color Inspector (" .. trigger .. "): [1/3] probing central sources...")
    local dump = {
        meta = {
            mod = MOD_NAME,
            trigger = trigger,
            timestamp = os.date("%Y-%m-%d %H:%M:%S"),
            hud_class = nil,
            scene_root = nil,
        },
        central_sources = InspectCentralColorSources(),
        summary = {},
        scenes = {},
    }

    Log("Color Inspector (" .. trigger .. "): [2/3] walking active SceneRoot layers...")
    local pc = Core.GetLocalPlayerController(false, Log)
    if not Core.IsValidObj(pc) then
        dump.meta.error = "LocalPlayerController is invalid."
        if returnOnly then return dump end
        Core.WriteJsonFile(outPath, dump)
        return dump
    end
    local hud = Core.SafeGet(pc, "MyHUD")
    local sm = Core.IsValidObj(hud) and Core.SafeGet(hud, "SceneManager") or nil
    local root = Core.IsValidObj(sm) and Core.SafeGet(sm, "SceneRoot") or nil
    dump.meta.hud_class = GetClassNameSafe(hud)
    dump.meta.scene_root = Core.GetObjFullName(root)
    if not Core.IsValidObj(root) then
        dump.meta.error = "SceneRoot is invalid."
        if returnOnly then return dump end
        Core.WriteJsonFile(outPath, dump)
        return dump
    end

    local stats = {
        scenesScanned = 0,
        Border = 0,
        Image = 0,
        Button = 0,
        TextBlock = 0,
        RichTextBlock = 0,
        withColorTag = 0,
        withMID = 0,
        withMIC = 0,
        withMatOther = 0,
        totalCaptured = 0,
        tagCounts = {},
        matCounts = {},
        colorCounts = {},
    }
    local MAX_TOTAL_WIDGETS = 2000
    local MAX_PER_SCENE = 400

    local function RecordDistinctColor(cTbl, sampleLabel)
        if type(cTbl) ~= "table" or type(cTbl.hex) ~= "string" then return end
        if (cTbl.a or 1.0) <= 0.001 then return end
        if cTbl.hex == "#FFFFFF" then return end
        local entry = stats.colorCounts[cTbl.hex]
        if not entry then
            entry = { hex = cTbl.hex, r = cTbl.r, g = cTbl.g, b = cTbl.b, a = cTbl.a, count = 0, samples = {} }
            stats.colorCounts[cTbl.hex] = entry
        end
        entry.count = entry.count + 1
        if #entry.samples < 5 then
            local dup = false
            for _, s in ipairs(entry.samples) do
                if s == sampleLabel then dup = true; break end
            end
            if not dup then
                entry.samples[#entry.samples + 1] = sampleLabel
            end
        end
    end

    local function InspectSceneWidgetTree(sceneObj, layerTag, scenePath)
        stats.scenesScanned = stats.scenesScanned + 1
        local sceneWidgets = {}
        local seenW = {}
        local embeddedScenes = {}
        local truncated = false

        local function VisitWidget(w, ownerLabel, depth)
            if depth > 14 then return end
            if #sceneWidgets >= MAX_PER_SCENE or stats.totalCaptured >= MAX_TOTAL_WIDGETS then
                truncated = true
                return
            end
            if not Core.IsValidObj(w) or Core.IsTemplateWidget(w) then return end
            local addr = Core.GetAddressKey(w)
            if seenW[addr] then return end
            seenW[addr] = true

            if depth > 0 and not IsWidgetVisuallyActive(w) then
                return
            end
            if depth > 0 and Core.IsA(w, "/Script/UI1047.UI1047Scene") then
                embeddedScenes[#embeddedScenes + 1] = w
                return
            end

            local clsName = GetClassNameSafe(w)
            local shortName = GetShortWidgetName(w)
            local isBorder = Core.IsA(w, "/Script/UMG.Border")
            local isImage = Core.IsA(w, "/Script/UMG.Image")
            local isButton = Core.IsA(w, "/Script/UMG.Button")
            local isText = Core.IsA(w, "/Script/UMG.TextBlock")
            local isRichText = Core.IsA(w, "/Script/UMG.RichTextBlock")

            if isBorder or isImage or isButton or isText or isRichText then
                local kind = isBorder and "Border"
                    or (isImage and "Image")
                    or (isButton and "Button")
                    or (isText and "TextBlock")
                    or "RichTextBlock"
                stats[kind] = (stats[kind] or 0) + 1

                local sampleTag = ownerLabel .. "." .. shortName
                local wEntry = {
                    kind = kind,
                    owner = ownerLabel,
                    name = shortName,
                    class = clsName,
                    visibility = GetWidgetVisibility(w),
                    opacity = RoundFloat(GetWidgetOpacity(w) or 1.0, 3),
                }

                local colorTag = ReadColorTagSafe(w)
                if #colorTag > 0 then
                    wEntry.color_override_tag = colorTag
                    stats.withColorTag = stats.withColorTag + 1
                    stats.tagCounts[colorTag] = (stats.tagCounts[colorTag] or 0) + 1
                end

                local colors = {}
                local hasColors = false
                local matObj = nil

                local function PutColor(fieldName, cTbl)
                    if cTbl then
                        colors[fieldName] = cTbl
                        hasColors = true
                        RecordDistinctColor(cTbl, sampleTag .. ":" .. fieldName)
                    end
                end

                if isBorder then
                    PutColor("brush_color", LinearColorToTable(Core.SafeGet(w, "BrushColor")))
                    PutColor("content_color", LinearColorToTable(Core.SafeGet(w, "ContentColorAndOpacity")))
                    local bg = Core.SafeGet(w, "Background")
                    if bg ~= nil then
                        local okT, tint = pcall(function() return bg.TintColor end)
                        if okT then PutColor("bg_tint", SlateColorToTable(tint)) end
                        local okR, res = pcall(function() return bg.ResourceObject end)
                        if okR and Core.IsValidObj(res) then matObj = res end
                    end
                elseif isImage then
                    PutColor("color_and_opacity", LinearColorToTable(Core.SafeGet(w, "ColorAndOpacity")))
                    local br = Core.SafeGet(w, "Brush")
                    if br ~= nil then
                        local okT, tint = pcall(function() return br.TintColor end)
                        if okT then PutColor("tint_color", SlateColorToTable(tint)) end
                        local okR, res = pcall(function() return br.ResourceObject end)
                        if okR and Core.IsValidObj(res) then matObj = res end
                    end
                    local cachedMid = Core.SafeGet(w, "CachedDynamicMaterial")
                    if Core.IsValidObj(cachedMid) then
                        matObj = cachedMid
                    end
                elseif isButton then
                    PutColor("color_and_opacity", LinearColorToTable(Core.SafeGet(w, "ColorAndOpacity")))
                    PutColor("background_color", LinearColorToTable(Core.SafeGet(w, "BackgroundColor")))
                    local ws = Core.SafeGet(w, "WidgetStyle")
                    if ws ~= nil then
                        local okNT, nTint = pcall(function() return ws.Normal.TintColor end)
                        if okNT then PutColor("normal_tint", SlateColorToTable(nTint)) end
                        local okHT, hTint = pcall(function() return ws.Hovered.TintColor end)
                        if okHT then PutColor("hovered_tint", SlateColorToTable(hTint)) end
                        local okPT, pTint = pcall(function() return ws.Pressed.TintColor end)
                        if okPT then PutColor("pressed_tint", SlateColorToTable(pTint)) end
                        local okNR, nRes = pcall(function() return ws.Normal.ResourceObject end)
                        if okNR and Core.IsValidObj(nRes) then matObj = nRes end
                    end
                elseif isText then
                    PutColor("color_and_opacity", SlateColorToTable(Core.SafeGet(w, "ColorAndOpacity")))
                    local txt = StripRichTextTags(ReadWidgetText(w))
                    if #txt > 0 then
                        wEntry.text = (#txt > 40) and (txt:sub(1, 37) .. "...") or txt
                    end
                elseif isRichText then
                    local dts = Core.SafeGet(w, "DefaultTextStyle")
                    if dts ~= nil then
                        local okC, c = pcall(function() return dts.ColorAndOpacity end)
                        if okC then PutColor("color_and_opacity", SlateColorToTable(c)) end
                    end
                    local txt = StripRichTextTags(ReadWidgetText(w))
                    if #txt > 0 then
                        wEntry.text = (#txt > 40) and (txt:sub(1, 37) .. "...") or txt
                    end
                end

                if hasColors then
                    wEntry.colors = colors
                end

                if Core.IsValidObj(matObj) then
                    local matInfo, matKey, isMID, isMIC = CollectMaterialInfo(matObj)
                    if matInfo then
                        wEntry.material = matInfo
                        if isMID then
                            stats.withMID = stats.withMID + 1
                        elseif isMIC then
                            stats.withMIC = stats.withMIC + 1
                        else
                            stats.withMatOther = stats.withMatOther + 1
                        end
                        if matKey then
                            stats.matCounts[matKey] = (stats.matCounts[matKey] or 0) + 1
                        end
                        if type(matInfo.vector_params) == "table" then
                            for pName, pTbl in pairs(matInfo.vector_params) do
                                RecordDistinctColor(pTbl, (matKey or matInfo.name) .. "." .. pName)
                            end
                        end
                    end
                end

                sceneWidgets[#sceneWidgets + 1] = wEntry
                stats.totalCaptured = stats.totalCaptured + 1
            end

            local nextOwner = ownerLabel
            local wt = Core.SafeGet(w, "WidgetTree")
            if Core.IsValidObj(wt) then
                nextOwner = shortName
                local rw = Core.SafeGet(wt, "RootWidget")
                if Core.IsValidObj(rw) then
                    VisitWidget(rw, nextOwner, depth + 1)
                end
            end

            local visitedChild = false
            if Core.IsA(w, "/Script/UMG.PanelWidget") then
                local slotsArr = Core.SafeGet(w, "Slots")
                if slotsArr ~= nil then
                    for _, slot in ipairs(Core.SnapshotTArray(slotsArr)) do
                        if Core.IsValidObj(slot) then
                            local content = Core.SafeGet(slot, "Content")
                            if Core.IsValidObj(content) then
                                visitedChild = true
                                VisitWidget(content, nextOwner, depth + 1)
                            end
                        end
                    end
                end
                if not visitedChild then
                    local okCnt, cnt = Core.SafeCall(w, "GetChildrenCount")
                    if okCnt and type(cnt) == "number" and cnt > 0 then
                        for i = 0, cnt - 1 do
                            local okAt, child = Core.SafeCall(w, "GetChildAt", i)
                            if okAt and Core.IsValidObj(child) then
                                visitedChild = true
                                VisitWidget(child, nextOwner, depth + 1)
                            end
                        end
                    end
                end
            end

            local pool = Core.SafeGet(w, "EntryWidgetPool")
            if pool ~= nil then
                for _, entryW in ipairs(GetDynamicEntryBoxWidgets(w)) do
                    visitedChild = true
                    VisitWidget(entryW, nextOwner, depth + 1)
                end
            end

            if Core.IsA(w, "/Script/UMG.ListViewBase") then
                local okDisp, dispArr = Core.SafeCall(w, "GetDisplayedEntryWidgets")
                if okDisp and dispArr ~= nil then
                    for _, entryW in ipairs(Core.SnapshotTArray(dispArr)) do
                        visitedChild = true
                        VisitWidget(entryW, nextOwner, depth + 1)
                    end
                end
            end

            if not visitedChild then
                local okC, content = Core.SafeCall(w, "GetContent")
                if okC and Core.IsValidObj(content) then
                    VisitWidget(content, nextOwner, depth + 1)
                end
            end
        end

        VisitWidget(sceneObj, GetShortWidgetName(sceneObj), 0)
        dump.scenes[#dump.scenes + 1] = {
            layer = layerTag,
            path = scenePath,
            class = GetClassNameSafe(sceneObj),
            visibility = GetWidgetVisibility(sceneObj),
            opacity = RoundFloat(GetWidgetOpacity(sceneObj) or 1.0, 3),
            widget_count = #sceneWidgets,
            truncated = truncated,
            widgets = sceneWidgets,
        }
        return embeddedScenes
    end

    local seenScenes = {}
    local function WalkSceneRecursive(scene, layerTag, parentPath, depth)
        if depth > 5 or not Core.IsValidObj(scene) or Core.IsCDO(scene) then return end
        local k = Core.GetAddressKey(scene)
        if seenScenes[k] then return end
        seenScenes[k] = true

        local sName = GetShortWidgetName(scene)
        local path = (#parentPath > 0) and (parentPath .. " -> " .. sName) or sName
        local hiddenBySelf = (Core.SafeGet(scene, "bIsHiddenBySelf") == true)
        if IsWidgetVisuallyActive(scene) and not hiddenBySelf then
            local embeddedScenes = InspectSceneWidgetTree(scene, layerTag, path)

            local subStack = Core.SafeGet(scene, "SceneStackWidget")
            if Core.IsValidObj(subStack) then
                local subArr = Core.SafeGet(subStack, "SortedScenes")
                if subArr then
                    for _, sub in ipairs(Core.SnapshotTArray(subArr)) do
                        WalkSceneRecursive(sub, layerTag, path, depth + 1)
                    end
                end
            end

            if type(embeddedScenes) == "table" then
                for _, sub in ipairs(embeddedScenes) do
                    WalkSceneRecursive(sub, layerTag, path, depth + 1)
                end
            end
        end
    end

    local layersArr = Core.SafeGet(root, "SortedSceneLayers")
    if layersArr then
        for _, layer in ipairs(Core.SnapshotTArray(layersArr)) do
            if Core.IsValidObj(layer) then
                local lFull = Core.GetObjFullName(layer)
                local layerTag = lFull:find("Layer.Main", 1, true) and "Main"
                    or (lFull:find("PauseMenu", 1, true) and "PauseMenu")
                    or (lFull:find("Layer.Overlay", 1, true) and "Overlay")
                    or (lFull:find("Layer.Popup", 1, true) and "Popup")
                    or (lFull:find("GlobalInformation", 1, true) and "GlobalInformation")
                    or GetShortWidgetName(layer)

                local stacksArr = Core.SafeGet(layer, "SortedSceneStacks")
                if stacksArr then
                    for _, stack in ipairs(Core.SnapshotTArray(stacksArr)) do
                        if Core.IsValidObj(stack) then
                            local scenesArr = Core.SafeGet(stack, "SortedScenes")
                            if scenesArr then
                                for _, scene in ipairs(Core.SnapshotTArray(scenesArr)) do
                                    WalkSceneRecursive(scene, layerTag, "", 0)
                                end
                            end
                        end
                    end
                end
            end
        end
    end

    local tagList = {}
    for k, cnt in pairs(stats.tagCounts) do
        tagList[#tagList + 1] = { tag = k, count = cnt }
    end
    table.sort(tagList, function(a, b) return a.count > b.count end)

    local matList = {}
    for k, cnt in pairs(stats.matCounts) do
        matList[#matList + 1] = { material = k, count = cnt }
    end
    table.sort(matList, function(a, b) return a.count > b.count end)

    local colorList = {}
    for _, entry in pairs(stats.colorCounts) do
        colorList[#colorList + 1] = entry
    end
    table.sort(colorList, function(a, b) return a.count > b.count end)
    local topColors = {}
    for i = 1, math.min(#colorList, 40) do
        topColors[i] = colorList[i]
    end

    local elapsedMs = RoundFloat((os.clock() - t0) * 1000.0, 2)
    dump.meta.elapsed_ms = elapsedMs
    dump.summary = {
        scenes_scanned = stats.scenesScanned,
        widgets_captured = stats.totalCaptured,
        counts_by_kind = {
            Border = stats.Border,
            Image = stats.Image,
            Button = stats.Button,
            TextBlock = stats.TextBlock,
            RichTextBlock = stats.RichTextBlock,
        },
        with_color_tag = stats.withColorTag,
        with_mid = stats.withMID,
        with_mic = stats.withMIC,
        with_mat_other = stats.withMatOther,
        distinct_color_tags = tagList,
        top_materials = matList,
        distinct_colors = topColors,
    }

    local screenKey = dump.meta.hud_class or "Unknown"
    for i = #dump.scenes, 1, -1 do
        local sc = dump.scenes[i]
        local c = tostring(sc.class or "")
        if c:find("CreativeUI", 1, true) then
            screenKey = "Lab_" .. c
            break
        elseif c:find("Playlist", 1, true) then
            screenKey = "Playlists_" .. c
            break
        elseif c:find("Settings", 1, true) then
            screenKey = "Settings_" .. c
            break
        elseif c:find("Career", 1, true) then
            screenKey = "Career_" .. c
            break
        elseif c:find("Weapons", 1, true) or c:find("Locker", 1, true) then
            screenKey = "Loadout_" .. c
            break
        elseif c:find("InGameOptions", 1, true) or c:find("Social", 1, true) then
            screenKey = "PauseMenu_" .. c
            break
        elseif c:find("HomeScreen", 1, true) or c:find("MainMenu", 1, true) then
            screenKey = "MainMenu"
        end
    end

    if returnOnly then
        dump.meta.screen = screenKey
        dump.meta.elapsed_ms = elapsedMs
        return dump
    end

    local combined = Core.ReadJsonFile(outPath)
    if type(combined) ~= "table" or type(combined.captures) ~= "table" then
        combined = {
            central_sources = dump.central_sources,
            captures = {},
        }
    else
        combined.central_sources = dump.central_sources
    end
    combined.last_capture = screenKey
    combined.captures[screenKey] = {
        meta = dump.meta,
        summary = dump.summary,
        scenes = dump.scenes,
    }
    Core.WriteJsonFile(outPath, combined)
    return dump
end

--------------------------------------------------------------------------------
-- 5. Reborn Core Slash Commands (`/theme`), Reload, Inspect & Startup
--------------------------------------------------------------------------------

local function SendChatFeedback(text)
    local msg = tostring(text or "")
    if #msg == 0 then return end
    Log(msg)
    Core.ChatLocal(MOD_NAME, msg, { always_show = true })
end

local function HandleThemeList()
    if not Themes then return end
    local list = Themes:ListAvailableThemes(true)
    local active = (Themes.enabled and Themes.activeThemeId or "vanilla")
    local allStr = (#list > 0) and (table.concat(list, ", ") .. ", vanilla") or "vanilla"
    SendChatFeedback(string.format("Themes (%d): %s | Active: %s | Lab Dark Mode: %s",
        #list, allStr, active, (IsLabThemeActive() and "ON" or "OFF")))
end

local function HandleThemeSwitch(argRaw, sourceTag)
    if not Themes then return end
    local arg = Core.Trim(tostring(argRaw or ""))
    local low = arg:lower()

    if low == "off" or low == "disable" or low == "disabled" then
        Config.enabled = false
        SaveConfig()
        Themes:LoadTheme(Config.active_theme, false)
        ApplyAll(sourceTag .. " off", true)
        Core.RecordEvent(MOD_NAME, "Themes disabled (restored vanilla)")
        SendChatFeedback("CustomThemes disabled (restored vanilla UI & Lab colors).")
        return
    end

    if low == "vanilla" or low == "stock" then
        Config.enabled = false
        Config.active_theme = "vanilla"
        SaveConfig()
        Themes:LoadTheme("vanilla", false)
        ApplyAll(sourceTag .. " vanilla", true)
        Core.RecordEvent(MOD_NAME, "Theme -> vanilla")
        SendChatFeedback("Theme set to 'vanilla' (restored stock UI & Lab colors).")
        return
    end

    if low == "on" or low == "enable" or low == "enabled" then
        local targetName = Core.Trim(tostring(Config.active_theme or ""))
        local tLow = targetName:lower()
        if #targetName == 0 or tLow == "vanilla" or tLow == "off" then
            targetName = "reborn"
        end
        arg = targetName
        low = targetName:lower()
    end

    -- Case-insensitive match against discovered theme files so `/theme Reborn` works
    local resolvedName = arg
    for _, tName in ipairs(Themes:ListAvailableThemes(true)) do
        if tName:lower() == low then
            resolvedName = tName
            break
        end
    end

    local okLoad, info = Themes:LoadTheme(resolvedName, true)
    if okLoad then
        Config.enabled = true
        Config.active_theme = Themes.activeThemeId
        SaveConfig()
        local n = ApplyAll(sourceTag .. " " .. Themes.activeThemeId, true)
        Core.RecordEvent(MOD_NAME, "Theme -> " .. tostring(Themes.activeThemeId), { updated = tonumber(n) or 0 })
        SendChatFeedback(string.format("Applied theme '%s' (%s) -> updated %d target(s).",
            Themes.activeThemeId, tostring(info), tonumber(n) or 0))
    else
        ApplyAll(sourceTag .. " fallback", true)
        local list = Themes:ListAvailableThemes(false)
        SendChatFeedback(string.format("%s Available: %s",
            tostring(info), (#list > 0 and (table.concat(list, ", ") .. ", vanilla") or "vanilla")))
    end
end

local function HandleThemeCommand(args, cmdCtx)
    local sub = (args and args[1] and tostring(args[1]):lower()) or ""
    local rest = ""
    if cmdCtx and type(cmdCtx.raw_args) == "string" and #sub > 0 then
        local _, after = cmdCtx.raw_args:match("^(%S+)%s*(.*)$")
        rest = Core.Trim(after or "")
    elseif args and #args > 1 then
        rest = Core.Trim(table.concat(args, " ", 2))
    end

    if sub == "" or sub == "status" then
        local list = Themes and Themes:ListAvailableThemes(false) or {}
        local activeName = (Themes and Themes.enabled and Themes.activeThemeId) or "vanilla"
        SendChatFeedback(string.format("enabled=%s | theme=%s | lab_dark=%s (active=%s) | Available: %s | Usage: /theme [on|off|vanilla|<name>|list|lab <on|off>]",
            tostring(Config.enabled ~= false),
            activeName,
            tostring(Config.lab_dark_mode ~= false),
            tostring(IsLabThemeActive()),
            (#list > 0 and (table.concat(list, ", ") .. ", vanilla") or "vanilla")))
    elseif sub == "list" or sub == "themes" then
        HandleThemeList()
    elseif sub == "lab" then
        local arg = rest:lower()
        if arg == "on" or arg == "off" then
            local enableLab = (arg == "on")
            Config.lab_dark_mode = enableLab
            SaveConfig()
            ApplyAll("command lab", true)
            Core.RecordEvent(MOD_NAME, "Lab Dark Mode -> " .. (enableLab and "ON" or "OFF"))
            if enableLab and not IsLabThemeActive() then
                SendChatFeedback("The Lab Dark Mode config set to ON, but CustomThemes is currently OFF/vanilla (use /theme lab_dark or /theme on to activate).")
            else
                SendChatFeedback("The Lab Dark Mode: " .. (enableLab and "ON" or "OFF"))
            end
        else
            SendChatFeedback(string.format("Usage: /theme lab <on|off> (config=%s, active=%s)",
                (Config.lab_dark_mode ~= false and "ON" or "OFF"),
                (IsLabThemeActive() and "ON" or "OFF")))
        end
    else
        local fullArg = (cmdCtx and type(cmdCtx.raw_args) == "string" and Core.Trim(cmdCtx.raw_args)) or sub
        HandleThemeSwitch(fullArg, "command")
    end
end

local function BuildInspectSnapshot(modeArg)
    local mode = Core.Trim(tostring(modeArg or "")):lower()
    if mode == "colors" or mode == "color" then
        Core.RecordEvent(MOD_NAME, "Inspect (colors) triggered")
        return InspectCustomThemeColors("inspect:colors", true)
    end

    local fe = GetFrontEndContext(false)
    local labScene = (not fe) and GetCreativeContext(false) or nil
    local availThemes = Themes and Themes:ListAvailableThemes(false) or {}

    return {
        mode = (#mode > 0) and mode or "default",
        config = {
            enabled = Config.enabled ~= false,
            active_theme = Config.active_theme,
            lab_dark_mode = Config.lab_dark_mode ~= false,
            poll_interval_ms = Config.poll_interval_ms,
        },
        theme = {
            enabled = Themes and Themes.enabled == true or false,
            active_theme_id = (Themes and Themes.enabled and Themes.activeThemeId) or "vanilla",
            lab_active = IsLabThemeActive(),
            available_themes = availThemes,
            tracked_frontend_targets = Themes and #Themes.trackedOrder or 0,
            tracked_lab_targets = Themes and #Themes.labOrder or 0,
        },
        context = {
            in_frontend = (fe ~= nil),
            in_lab = Core.IsValidObj(labScene),
            config_rev = ConfigRev,
        },
        last_error = LastError,
    }
end

LoadConfig()
local StartupThemes = Themes and Themes:ListAvailableThemes(true, false) or {}

Core.RegisterCommand(MOD_NAME, "theme", HandleThemeCommand, {
    aliases = { "themes", "customthemes" },
    usage = "/theme [on|off|vanilla|<name>|list|lab <on|off>|status]",
    description = "Switch UI color themes or toggle The Lab dark mode",
})

Core.RegisterReload(MOD_NAME, function(reason)
    LoadConfig()
    local n = ApplyAll("reload:" .. tostring(reason or "reload"), true)
    local activeName = (Themes and Themes.enabled and Themes.activeThemeId) or "vanilla"
    return string.format("theme='%s' (lab=%s, %d updated)",
        activeName, IsLabThemeActive() and "ON" or "OFF", tonumber(n) or 0)
end)

Core.RegisterInspect(MOD_NAME, function(modeArg)
    return BuildInspectSnapshot(modeArg)
end)

local PollCounter = 0
local function RunPoll()
    if not Config.enabled then
        return false
    end
    PollCounter = PollCounter + 1

    local fe = nil
    if not (CachedLab.rootAddr ~= "" and Core.IsValidObj(CachedLab.root) and not CachedLab.isCreative) then
        fe = GetFrontEndContext(false)
    end
    if fe then
        local ok, err = pcall(ApplyAll, "poll", false, fe)
        if not ok then
            LastError = "Poll error: " .. tostring(err)
            Log("ERROR in poll: " .. tostring(err))
            Core.RecordEvent(MOD_NAME, LastError)
        end
    elseif not (CachedLab.rootAddr ~= "" and Core.IsValidObj(CachedLab.root) and not CachedLab.isCreative) then
        -- In-Match / Lab: throttle O(1) Creative Lab check to ~500ms, ONLY if Lab theming is active or needs restore
        if (PollCounter % 2) == 0 and Themes then
            local labEnabled = IsLabThemeActive()
            if labEnabled or #Themes.labOrder > 0 then
                local labScene, labRootAddr = GetCreativeContext(false)
                if Core.IsValidObj(labScene) then
                    local okL, errL = pcall(Themes.ApplyToCreativeUI, Themes, labScene, labRootAddr, labEnabled, false)
                    if not okL then
                        LastError = "Lab poll error: " .. tostring(errL)
                        Log("ERROR in Lab poll: " .. tostring(errL))
                        Core.RecordEvent(MOD_NAME, LastError)
                    end
                end
            end
        end
    end
    return false
end

Core.OnWorldTransition(MOD_NAME, function()
    ResetFrontEndCache()
    CachedLab = {
        rootAddr = "",
        root = nil,
        isCreative = false,
        scene = nil,
    }
end)

Core.DelayGameThread(500, function()
    if not Config.enabled then return end
    local ok, err = pcall(ApplyAll, "startup", false)
    if not ok then
        LastError = "Startup error: " .. tostring(err)
        Log("ERROR in startup: " .. tostring(err))
        Core.RecordEvent(MOD_NAME, LastError)
    end
end)

pcall(function()
    NotifyOnNewObject("/Script/PortalWarsUI.PortalWarsMainMenuScene", function(mmObj)
        if not Config.enabled or not Core.IsValidObj(mmObj) or Core.IsCDO(mmObj) then return end
        CachedFE.navItemsCached = nil
        Core.DelayGameThread(1, function()
            if Config.enabled then
                pcall(ApplyAll, "new_main_menu", false)
            end
        end)
    end)
end)

local interval = math.max(150, tonumber(Config.poll_interval_ms) or 250)
Core.LoopGameThread(interval, RunPoll)

Core.RecordEvent(MOD_NAME, "Initialized", {
    enabled = Config.enabled ~= false,
    theme = (Themes and Themes.enabled and Themes.activeThemeId) or "vanilla",
    lab_dark_mode = Config.lab_dark_mode ~= false,
    available_themes = #StartupThemes,
})

Log(string.format("Ready (enabled=%s, theme='%s' [%d available], lab_dark=%s | Cached O(1) mode | /theme, /reload CustomThemes, /inspect CustomThemes [colors]).",
    tostring(Config.enabled ~= false),
    (Themes and Themes.enabled and Themes.activeThemeId) or "vanilla",
    #StartupThemes,
    tostring(Config.lab_dark_mode ~= false)))
