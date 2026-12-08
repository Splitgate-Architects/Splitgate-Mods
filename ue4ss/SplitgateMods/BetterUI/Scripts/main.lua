-- ============================================================================
-- BetterUI (SplitgateMods) — Successor to CleanUI
-- Ultra-lightweight O(1) FrontEnd UI upgrade for Splitgate 2 / Arena Reloaded:
--   1) HomeScreen declutter (Newsfeed + dead ActiveXpBonuses banner)
--   2) One-shot surgical Party XP-Boost removal (keeps "INVITE FRIENDS +" working)
--   3) QuickAccessBar cleanup (hides dead currencies & progression; keeps avatar gear off)
--   4) Top Navigation Bar upgrades:
--        - Working SETTINGS button in top bar (white inactive text matching Weapons/Locker,
--          opens native SBP_Settings cleanly via TriggerOnClicked)
--        - Working CAREER tab (shows WBP_S_CareerContainer_C / WBP_S_CareerHub_C with
--          MyStats & Leaderboard tiles visible and dead P2P tiles hidden)
--   5) ZERO FindAllOf & cached O(1) SceneRoot pointers (~0.005ms/poll, 0% micro-stutter!)
--   6) Reborn Core Slash Commands: `/ui [settings|career|stats <live|reset>]`
--      (alias `/betterui`), `/reload BetterUI` (`F9`), `/inspect BetterUI [tree|stats]`
--      (UI Themes & The Lab Dark Mode moved to standalone `CustomThemes` mod)
-- ============================================================================

local MOD_NAME = "BetterUI"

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
local StatsTracker = require("stats_tracker")
local CareerStats = require("career_stats")

local function Log(msg)
    print("[" .. MOD_NAME .. "] " .. tostring(msg) .. "\n")
end

local DEFAULT_CONFIG = {
    enabled = true,
    hide_newsfeed = true,
    hide_xp_bonuses = true,
    hide_party_xp_boost = true,
    hide_party_lobby = false,
    hide_quickaccess_currencies = true,
    hide_quickaccess_progression = true,
    show_settings_tab = true,
    settings_tab_label = "SETTINGS",
    settings_recycle_tab_id = "Battlepass",
    promote_quickaccess_settings_button = false,
    show_career_tab = true,
    career_tab_label = "CAREER",
    career_hide_unused_tiles = true,
    career_keep_stats_tile = true,
    career_keep_leaderboard_tile = true,
    career_stats_third_tab = "takedown",
    poll_interval_ms = 250,
    debug_logging = false,
}

-- ESlateVisibility enum values (UMG)
local VIS_VISIBLE           = 0
local VIS_COLLAPSED         = 1
local VIS_HIDDEN            = 2
local VIS_HIT_TEST_INV      = 3
local VIS_SELF_HIT_TEST_INV = 4

local MAINMENU_CDO_PATH = "/Game/UI/MainMenu/WBP_S_MainMenu.Default__WBP_S_MainMenu_C"

local HOME_TARGETS = {
    {
        id = "newsfeed",
        config_key = "hide_newsfeed",
        label = "NewsfeedWidget (Join our Discord / Newsfeed)",
        home_prop = "NewsfeedWidget",
        template_path = "/Game/UI/MainMenu/Play/SBP_HomeScreen.SBP_HomeScreen_C:WidgetTree.NewsfeedWidget",
        default_vis = VIS_SELF_HIT_TEST_INV,
    },
    {
        id = "xp_bonuses",
        config_key = "hide_xp_bonuses",
        label = "ActiveXpBonusesWidget (Active XP Bonuses)",
        home_prop = "ActiveXpBonusesWidget",
        template_path = "/Game/UI/MainMenu/Play/SBP_HomeScreen.SBP_HomeScreen_C:WidgetTree.ActiveXpBonusesWidget",
        default_vis = VIS_SELF_HIT_TEST_INV,
    },
    {
        id = "party_lobby",
        config_key = "hide_party_lobby",
        label = "PartyLobbyWidget (Full Party Panel)",
        home_prop = "PartyLobbyWidget",
        template_path = "/Game/UI/MainMenu/Play/SBP_HomeScreen.SBP_HomeScreen_C:WidgetTree.PartyLobbyWidget",
        default_vis = VIS_SELF_HIT_TEST_INV,
    },
}

local PARTY_CTA_PROTECTED = {
    btn_opensocialbutton = true,
    invitebutton = true,
    opensocialprompt = true,
    switcher_input = true,
    wbp_button_icon = true,
}

local Config = {}
local ConfigRev = 0
local LastError = nil
local OriginalVisByKey = {}
local LoggedActionByKey = {}
local PatchedTemplateRev = {}
local PatchedMainMenuRev = {}
local CleanedPartyCtaRev = {}
local StyledCareerHubRev = {}
local ReconstructedNavRev = {}

-- Cached O(1) FrontEnd pointers per SceneRoot (eliminates 28-scene traversal on idle polls!)
local CachedFE = {
    rootAddr = "",
    root = nil,
    sceneManager = nil,
    mainMenu = nil,
    home = nil,
    playTab = nil,
    weaponsContainer = nil,
    lockerContainer = nil,
    lockerHome = nil,
    careerContainer = nil,
    careerInnerStack = nil,
    careerHub = nil,
    careerStats = nil,
    pauseStacks = {},
    dialogStacks = {},
    navItemsCached = nil,
    textChatVM = nil,
}

-- Navigation & Career tab state
local ResolvedSettingsTabName = nil
local ResolvedCareerTabName = nil
local CareerSceneActive = false
local CareerSubSceneActive = nil
local CareerLockerStageApplied = false
local PrevNonCareerNavKey = "play"
local AutoLockerStageHopState = "idle"
local StatsPopupDismissUntil = 0.0
local SavedTabSceneVis = {}
local LastActiveRealNavKey = "play"
local SettingsUnderlyingNavKey = "play"
local WasSettingsOpen = false
local LastSettingsOverlayAddr = ""
local LastSettingsTriggerAt = -10.0
local LastStyledTabState = {}
local NavItemKeyCache = {}
local InApplyAll = false
local HookWakeScheduled = false
local HooksRegistered = false

-- Local chat command state (100% O(1) via WBP_TextChat.DataContext / cached PlayerDataSubsystem — ZERO FindAllOf!)
local CachedPlayerDataSub = nil
local ChatVmAddr = ""
local LastChatCount = 0
local SeenChatEntries = {}

-- Phase 2: Decoupled Local Career Stats tracker & UI populator (initialized below once UI helpers are declared)
local CareerStatsUI = nil
local CachedStatsData = nil
local CachedStatsRev = -1
local StatsMockActive = false
local CachedTemplates = {}
local CachedMainMenuCdo = nil
local CachedCareerStatsCdo = nil
local CachedNeutralPopupCdo = nil
local LastNonFeHud = nil
local LastNonFeHudAddr = 0
local PendingFeStatsFlush = false
local WarningDialogCdo = nil
local OriginalWarningAudio = nil
local WarningAudioMuted = false
local SearchedWarningCdoFallback = false
local CachedDialogLibComp = nil
local OriginalErrorDialogClass = nil
local LoggedDialogMuteOnce = false
local Tracker = StatsTracker.New({
    Core = Core,
    Log = function(m) Log("[StatsTracker] " .. tostring(m)) end,
    statsPath = MOD_DIR .. "local_stats.json",
    onSaved = function(newData)
        CachedStatsData = newData
        if CareerStatsUI then CareerStatsUI:Invalidate() end
    end,
})

local function DebugLog(msg)
    if Config.debug_logging then
        Log("[DEBUG] " .. tostring(msg))
    end
end

local function ShouldHideConfig(configKey)
    if not Config.enabled then return false end
    return Config[configKey] == true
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

local function GetWidgetEnabled(w)
    if not Core.IsValidObj(w) then return nil end
    local ok, en = Core.SafeCall(w, "GetIsEnabled")
    if ok and type(en) == "boolean" then return en end
    local prop = Core.SafeGet(w, "bIsEnabled")
    if type(prop) == "boolean" then return prop end
    return nil
end

local function SetWidgetHidden(widget, key, label, hide, defaultVis, force)
    if not Core.IsValidObj(widget) then return false end

    local curVis = GetWidgetVisibility(widget)
    local curOp = GetWidgetOpacity(widget)

    if OriginalVisByKey[key] == nil and type(curVis) == "number" and curVis ~= VIS_COLLAPSED and curVis ~= VIS_HIDDEN then
        OriginalVisByKey[key] = curVis
    end

    if hide then
        local alreadyHidden = (curVis == VIS_COLLAPSED) and (curOp == nil or curOp <= 0.001)
        if not force and alreadyHidden then
            return false
        end
        Core.SafeCall(widget, "SetVisibility", VIS_COLLAPSED)
        Core.SafeSet(widget, "Visibility", VIS_COLLAPSED)
        Core.SafeCall(widget, "SetRenderOpacity", 0.0)
        Core.SafeSet(widget, "RenderOpacity", 0.0)

        local logTag = tostring(ConfigRev) .. ":hide"
        if LoggedActionByKey[key] ~= logTag or force then
            LoggedActionByKey[key] = logTag
            Log("Hidden: " .. tostring(label))
        end
        return true
    else
        local wasHiddenByUs = (LoggedActionByKey[key] ~= nil and LoggedActionByKey[key]:sub(-5) == ":hide")
        if not force and not wasHiddenByUs then
            return false
        end
        local restoreVis = OriginalVisByKey[key] or defaultVis or VIS_SELF_HIT_TEST_INV
        Core.SafeCall(widget, "SetVisibility", restoreVis)
        Core.SafeSet(widget, "Visibility", restoreVis)
        Core.SafeCall(widget, "SetRenderOpacity", 1.0)
        Core.SafeSet(widget, "RenderOpacity", 1.0)

        local logTag = tostring(ConfigRev) .. ":show"
        if LoggedActionByKey[key] ~= logTag or force then
            LoggedActionByKey[key] = logTag
            Log("Restored: " .. tostring(label))
        end
        return true
    end
end

local function SetWidgetVisible(widget, key, label, targetVis, force)
    if not Core.IsValidObj(widget) then return false end
    local curVis = GetWidgetVisibility(widget)
    local curOp = GetWidgetOpacity(widget)
    local desired = (targetVis ~= nil) and targetVis or VIS_VISIBLE
    if not force and curVis == desired and (curOp == nil or curOp >= 0.99) then
        return false
    end
    Core.SafeCall(widget, "SetVisibility", desired)
    Core.SafeSet(widget, "Visibility", desired)
    Core.SafeCall(widget, "SetRenderOpacity", 1.0)
    Core.SafeSet(widget, "RenderOpacity", 1.0)
    local logTag = tostring(ConfigRev) .. ":vis:" .. tostring(desired)
    if LoggedActionByKey[key] ~= logTag or force then
        LoggedActionByKey[key] = logTag
        Log("Shown: " .. tostring(label) .. " (vis=" .. tostring(desired) .. ")")
    end
    return true
end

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

--- Recursively walks a UUserWidget's UWidgetTree starting at WidgetTree.RootWidget
--- (ONLY called once per widget instance or during `!inspect ui`, NEVER in idle loops!).
local function CollectSubWidgets(rootObj, maxDepth)
    local out = {}
    local seen = {}
    local limitDepth = maxDepth or 10

    local function Visit(w, depth)
        if depth > limitDepth or not Core.IsValidObj(w) then return end
        local k = Core.GetAddressKey(w)
        if seen[k] then return end
        seen[k] = true
        out[#out + 1] = w

        local wt = Core.SafeGet(w, "WidgetTree")
        if Core.IsValidObj(wt) then
            local rw = Core.SafeGet(wt, "RootWidget")
            if Core.IsValidObj(rw) then
                Visit(rw, depth + 1)
            end
        end

        local visitedChild = false
        local okPanel, isPanel = pcall(function() return w:IsA("/Script/UMG.PanelWidget") end)
        if okPanel and isPanel == true then
            local slotsArr = Core.SafeGet(w, "Slots")
            if slotsArr ~= nil then
                for _, slot in ipairs(Core.SnapshotTArray(slotsArr)) do
                    if Core.IsValidObj(slot) then
                        local content = Core.SafeGet(slot, "Content")
                        if Core.IsValidObj(content) then
                            visitedChild = true
                            Visit(content, depth + 1)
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
                            Visit(child, depth + 1)
                        end
                    end
                end
            end
        end

        if not visitedChild then
            local okC, content = Core.SafeCall(w, "GetContent")
            if okC and Core.IsValidObj(content) then
                Visit(content, depth + 1)
            end
        end
    end

    Visit(rootObj, 0)
    return out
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

local FuncSigCache = {}

local function GetFunctionSignature(obj, targetFnName)
    if not Core.IsValidObj(obj) or type(targetFnName) ~= "string" then
        return false, -1, ""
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
                                -- Filter out Blueprint local Ubergraph variables (CallFunc_*, K2Node_*, Temp_*)
                                -- and check CPF_Parm (0x80) when GetPropertyFlags is exposed.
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
                                        paramList[#paramList + 1] = pType .. " " .. pName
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

local function SafeCallZeroOrBool(obj, fnName, boolVal)
    local found, count, firstType = GetFunctionSignature(obj, fnName)
    if not found then return false, "not_found" end
    if count == 0 then
        local ok = Core.SafeCall(obj, fnName)
        return ok, "0-arg"
    elseif count == 1 and firstType:lower():find("bool", 1, true) ~= nil then
        local ok = Core.SafeCall(obj, fnName, boolVal == true)
        return ok, "1-bool"
    end
    return false, string.format("skipped(%d:%s)", count, tostring(firstType))
end

--------------------------------------------------------------------------------
-- 1. Layer 1: Static Templates & MainMenu CDO Patching (runs once per config rev!)
--------------------------------------------------------------------------------

local LastTemplatesAppliedRev = -1

local function ApplyHomeTemplate(target, force)
    local hide = ShouldHideConfig(target.config_key)
    local revKey = tostring(ConfigRev) .. ":" .. tostring(hide)
    if not force and PatchedTemplateRev[target.id] == revKey then
        return false
    end

    local tmpl = CachedTemplates[target.template_path]
    if not Core.IsValidObj(tmpl) then
        local okFind, found = pcall(StaticFindObject, target.template_path)
        if not okFind or not Core.IsValidObj(found) then
            return false
        end
        tmpl = found
        CachedTemplates[target.template_path] = tmpl
    end

    local origKey = "tmpl:" .. target.id
    if OriginalVisByKey[origKey] == nil then
        local curVis = Core.SafeGet(tmpl, "Visibility")
        OriginalVisByKey[origKey] = (type(curVis) == "number" and curVis ~= VIS_COLLAPSED) and curVis or target.default_vis
    end

    if hide then
        Core.SafeSet(tmpl, "Visibility", VIS_COLLAPSED)
        Core.SafeSet(tmpl, "RenderOpacity", 0.0)
        PatchedTemplateRev[target.id] = revKey
        return true
    elseif force or PatchedTemplateRev[target.id] ~= nil then
        Core.SafeSet(tmpl, "Visibility", OriginalVisByKey[origKey] or target.default_vis)
        Core.SafeSet(tmpl, "RenderOpacity", 1.0)
        PatchedTemplateRev[target.id] = revKey
        return true
    end

    PatchedTemplateRev[target.id] = revKey
    return false
end

local function MatchTabId(tabIdStr, expectedIdStr, fallbackSubstr)
    local a = Core.Trim(tabIdStr):lower()
    if #a == 0 or a == "none" then return false end
    local b = Core.Trim(expectedIdStr):lower()
    if #b > 0 and b ~= "none" and a == b then return true end
    if fallbackSubstr and #fallbackSubstr > 0 and a:find(fallbackSubstr:lower(), 1, true) then
        return true
    end
    return false
end

local function PatchMainMenuTabsOn(mainMenuObj, label, force)
    if not Core.IsValidObj(mainMenuObj) then return false end
    local key = Core.GetAddressKey(mainMenuObj)
    local revTag = tostring(ConfigRev)
        .. ":" .. tostring(Config.enabled)
        .. ":" .. tostring(Config.show_career_tab)
        .. ":" .. tostring(Config.show_settings_tab)
        .. ":" .. tostring(Config.settings_recycle_tab_id)
        .. ":" .. tostring(Config.settings_tab_label)
        .. ":" .. tostring(Config.career_tab_label)

    if not force and PatchedMainMenuRev[key] == revTag then
        return false
    end

    local tabsArr = Core.SafeGet(mainMenuObj, "MainMenuTabs")
    if tabsArr == nil then return false end

    local careerIdFName   = Core.ToLuaString(Core.SafeGet(mainMenuObj, "CareerTabId"))
    local battlepassFName = Core.ToLuaString(Core.SafeGet(mainMenuObj, "BattlepassTabId"))
    local eventFName      = Core.ToLuaString(Core.SafeGet(mainMenuObj, "EventTabId"))
    local storeFName      = Core.ToLuaString(Core.SafeGet(mainMenuObj, "StoreTabId"))

    local recyclePref = Core.Trim(tostring(Config.settings_recycle_tab_id or "Battlepass"))
    local recycleTargetId = recyclePref
    if recyclePref:lower() == "battlepass" and #battlepassFName > 0 and battlepassFName ~= "None" then
        recycleTargetId = battlepassFName
    elseif recyclePref:lower() == "event" and #eventFName > 0 and eventFName ~= "None" then
        recycleTargetId = eventFName
    elseif recyclePref:lower() == "store" and #storeFName > 0 and storeFName ~= "None" then
        recycleTargetId = storeFName
    end

    local changedAny = false
    for _, tab in ipairs(Core.SnapshotTArray(tabsArr)) do
        if tab ~= nil then
            local okRead, tabIdStr = pcall(function() return Core.ToLuaString(tab.TabId) end)
            if okRead and #tabIdStr > 0 then
                if MatchTabId(tabIdStr, careerIdFName, "career") then
                    ResolvedCareerTabName = tabIdStr
                    if Config.enabled and Config.show_career_tab then
                        pcall(function()
                            if tab.bHideFromNavigation ~= false then tab.bHideFromNavigation = false; changedAny = true end
                            if tab.bAllowSelection ~= true then tab.bAllowSelection = true; changedAny = true end
                            local lbl = Core.Trim(tostring(Config.career_tab_label or ""))
                            if #lbl > 0 and Core.ToLuaString(tab.DisplayName):lower() ~= lbl:lower() then
                                tab.DisplayName = Core.MakeFText(lbl)
                                changedAny = true
                            end
                        end)
                    end
                elseif MatchTabId(tabIdStr, recycleTargetId, recyclePref) then
                    ResolvedSettingsTabName = tabIdStr
                    if Config.enabled and Config.show_settings_tab then
                        pcall(function()
                            if tab.bHideFromNavigation ~= false then tab.bHideFromNavigation = false; changedAny = true end
                            if tab.bAllowSelection ~= true then tab.bAllowSelection = true; changedAny = true end
                            local lbl = Core.Trim(tostring(Config.settings_tab_label or "SETTINGS"))
                            if #lbl > 0 and Core.ToLuaString(tab.DisplayName) ~= lbl then
                                tab.DisplayName = Core.MakeFText(lbl)
                                changedAny = true
                            end
                        end)
                    end
                end
            end
        end
    end

    PatchedMainMenuRev[key] = revTag
    if changedAny then
        Log(string.format("Patched MainMenuTabs on [%s] (career=%s, settings=%s -> '%s')",
            tostring(label),
            tostring(ResolvedCareerTabName or "n/a"),
            tostring(ResolvedSettingsTabName or "n/a"),
            tostring(Config.settings_tab_label or "SETTINGS")))
    end
    return changedAny
end

local function ApplyAllTemplates(force)
    if not force and LastTemplatesAppliedRev == ConfigRev then
        return 0
    end
    local count = 0
    local allFound = true
    for _, target in ipairs(HOME_TARGETS) do
        local tmpl = CachedTemplates[target.template_path]
        if not Core.IsValidObj(tmpl) then
            local okFind, found = pcall(StaticFindObject, target.template_path)
            if okFind and Core.IsValidObj(found) then
                tmpl = found
                CachedTemplates[target.template_path] = tmpl
            else
                tmpl = nil
            end
        end
        if Core.IsValidObj(tmpl) then
            if ApplyHomeTemplate(target, force) then count = count + 1 end
        else
            allFound = false
        end
    end

    local mmCdo = CachedMainMenuCdo
    if not Core.IsValidObj(mmCdo) then
        local okCdo, foundCdo = pcall(StaticFindObject, MAINMENU_CDO_PATH)
        if okCdo and Core.IsValidObj(foundCdo) then
            mmCdo = foundCdo
            CachedMainMenuCdo = mmCdo
        else
            mmCdo = nil
        end
    end
    if Core.IsValidObj(mmCdo) then
        if PatchMainMenuTabsOn(mmCdo, "CDO", force) then count = count + 1 end
    else
        allFound = false
    end

    -- Pre-patch CareerStats CDO to reduce backend recent-match requests
    local csCdo = CachedCareerStatsCdo
    if not Core.IsValidObj(csCdo) then
        local okCsCdo, foundCsCdo = pcall(StaticFindObject, "/Game/UI/MainMenu/Career/WBP_S_Career_Stats.Default__WBP_S_Career_Stats_C")
        if okCsCdo and Core.IsValidObj(foundCsCdo) then
            csCdo = foundCsCdo
            CachedCareerStatsCdo = csCdo
        else
            csCdo = nil
        end
    end
    if Core.IsValidObj(csCdo) then
        Core.SafeSet(csCdo, "NumRecentMatches", 0)
    end

    if allFound then
        LastTemplatesAppliedRev = ConfigRev
    end
    return count
end

--------------------------------------------------------------------------------
-- 2. Cached O(1) FrontEnd Pointer Resolution (ZERO idle allocations / scans!)
--------------------------------------------------------------------------------

local function ResetFrontEndCache()
    CachedFE = {
        rootAddr = "",
        root = nil,
        sceneManager = nil,
        mainMenu = nil,
        home = nil,
        playTab = nil,
        weaponsContainer = nil,
        lockerContainer = nil,
        lockerHome = nil,
        careerContainer = nil,
        careerInnerStack = nil,
        careerHub = nil,
        careerStats = nil,
        mainLayer = nil,
        overlayLayer = nil,
        pauseLayer = nil,
        popupLayer = nil,
        pauseStacks = {},
        dialogStacks = {},
        navItemsCached = nil,
        textChatVM = nil,
    }
    LoggedActionByKey = {}
    PatchedMainMenuRev = {}
    CleanedPartyCtaRev = {}
    StyledCareerHubRev = {}
    ReconstructedNavRev = {}
    LastStyledTabState = {}
    CareerSceneActive = false
    CareerSubSceneActive = nil
    CareerLockerStageApplied = false
    PrevNonCareerNavKey = "play"
    AutoLockerStageHopState = "idle"
    StatsMockActive = false
    if CareerStatsUI then CareerStatsUI:Invalidate() end
    SavedTabSceneVis = {}
    LastActiveRealNavKey = "play"
    SettingsUnderlyingNavKey = "play"
    WasSettingsOpen = false
    LastSettingsOverlayAddr = ""
    NavItemKeyCache = {}
    LastNonFeHud = nil
    LastNonFeHudAddr = 0
    CachedDialogLibComp = nil
    OriginalErrorDialogClass = nil
    WarningAudioMuted = false
    for k in pairs(OriginalVisByKey) do
        if k:sub(1, 5) ~= "tmpl:" then
            OriginalVisByKey[k] = nil
        end
    end
end

--- Fast O(1) check: reuses cached MainMenu/Home/Career pointers as long as SceneRoot is unchanged!
--- Only walks SceneRoot layers ONCE when entering MainMenu (or on explicit `force` / `!inspect ui`).
local function GetFrontEndContext(forceRebuild, collectDiag)
    -- Ultra-fast O(1) idle hit: skip PC/HUD/GetFullName/SceneManager lookups when cached scene root & MainMenu are alive!
    if not forceRebuild and not collectDiag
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

    -- Fast O(1) Non-FrontEnd HUD cache: skips GetObjFullName string matching in active matches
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

    -- Fast O(1) hit: zero TArray snapshots when SceneRoot & MainMenu are already cached!
    if not forceRebuild and not collectDiag
        and rootAddr == CachedFE.rootAddr
        and Core.IsValidObj(CachedFE.mainMenu)
    then
        return CachedFE
    end

    if rootAddr ~= CachedFE.rootAddr then
        ResetFrontEndCache()
        CachedFE.rootAddr = rootAddr
        Core.RunLuaGC(false)
    end

    CachedFE.root = root
    CachedFE.sceneManager = sm
    CachedFE.pauseStacks = {}

    local diag = collectDiag and {
        hud = hudFull,
        root = Core.GetObjFullName(root),
        isFrontEnd = true,
        allScenes = {},
        statsScenes = {},
        weaponsContainer = nil,
        mainLayerBlur = nil,
    } or nil

    local seen = {}
    local function InspectSceneObj(scene, depth)
        if depth > 4 or not Core.IsValidObj(scene) or Core.IsCDO(scene) then return end
        local k = Core.GetAddressKey(scene)
        if seen[k] then return end
        seen[k] = true

        local sFull = Core.GetObjFullName(scene)
        local sClass = sFull:match("^([^%s]+)") or ""
        if diag then
            diag.allScenes[#diag.allScenes + 1] = string.format("%s (vis=%s, op=%s)",
                sFull, tostring(GetWidgetVisibility(scene)), tostring(GetWidgetOpacity(scene)))
        end

        if sClass == "WBP_S_MainMenu_C" then
            CachedFE.mainMenu = scene
            local chatW = Core.SafeGet(scene, "WBP_TextChat")
            if Core.IsValidObj(chatW) then
                local cvm = Core.SafeGet(chatW, "DataContext")
                if Core.IsValidObj(cvm) then
                    CachedFE.textChatVM = cvm
                end
            end
        elseif sClass == "SBP_HomeScreen_C" then
            CachedFE.home = scene
        elseif sClass == "SBP_PlayTab_C" then
            CachedFE.playTab = scene
            local home = Core.SafeGet(scene, "SBP_HomeScreen")
            if Core.IsValidObj(home) then CachedFE.home = home end
        elseif sClass == "WBP_S_WeaponsContainer_C" then
            CachedFE.weaponsContainer = scene
            if diag then diag.weaponsContainer = scene end
        elseif sClass == "WBP_S_LockerContainer_C" then
            CachedFE.lockerContainer = scene
        elseif sClass:find("Locker", 1, true) ~= nil then
            if not Core.IsValidObj(CachedFE.lockerHome) then
                CachedFE.lockerHome = scene
            end
        elseif sClass == "WBP_S_CareerContainer_C" then
            CachedFE.careerContainer = scene
            local cStack = Core.SafeGet(scene, "SceneStackWidget")
            if Core.IsValidObj(cStack) then
                CachedFE.careerInnerStack = cStack
            end
        elseif sClass == "WBP_S_CareerHub_C" then
            CachedFE.careerHub = scene
        elseif sClass == "WBP_S_Career_Stats_C" then
            CachedFE.careerStats = scene
            if diag then diag.statsScenes[#diag.statsScenes + 1] = scene end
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
                local isOverlayLayer = lFull:find("Layer.Overlay", 1, true) ~= nil
                local isMainLayer = lFull:find("Layer.Main", 1, true) ~= nil
                local isPopupLayer = lFull:find("Layer.Popup", 1, true) ~= nil
                local isGlobalInfoLayer = lFull:find("GlobalInformation", 1, true) ~= nil
                if isMainLayer then
                    CachedFE.mainLayer = layer
                elseif isOverlayLayer then
                    CachedFE.overlayLayer = layer
                elseif isPauseLayer then
                    CachedFE.pauseLayer = layer
                elseif isPopupLayer then
                    CachedFE.popupLayer = layer
                end
                if diag and isMainLayer then
                    diag.mainLayerBlur = Core.SafeGet(layer, "SceneLayerBlur")
                end
                local stacksArr = Core.SafeGet(layer, "SortedSceneStacks")
                if stacksArr then
                    for _, stack in ipairs(Core.SnapshotTArray(stacksArr)) do
                        if Core.IsValidObj(stack) then
                            if isPauseLayer then
                                CachedFE.pauseStacks[#CachedFE.pauseStacks + 1] = stack
                            end
                            if not isMainLayer and not isGlobalInfoLayer then
                                CachedFE.dialogStacks[#CachedFE.dialogStacks + 1] = stack
                            end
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

    return CachedFE, diag
end

local function IsSettingsCurrentlyOpen(fe)
    if not fe or type(fe.pauseStacks) ~= "table" then return false, nil, nil end
    for _, stack in ipairs(fe.pauseStacks) do
        if Core.IsValidObj(stack) then
            local arr = Core.SafeGet(stack, "SortedScenes")
            local n = Core.GetTArrayCount(arr)
            if n ~= 0 then
                for _, sc in ipairs(Core.SnapshotTArray(arr)) do
                    if Core.IsValidObj(sc) and GetClassNameSafe(sc) == "SBP_Settings_C" then
                        local vis = GetWidgetVisibility(sc)
                        if vis ~= VIS_COLLAPSED and vis ~= VIS_HIDDEN then
                            return true, sc, stack
                        end
                    end
                end
            end
        end
    end
    return false, nil, nil
end

local SETTINGS_HIDDEN_MAINMENU_PROPS = { "SceneStackWidget", "Vignette", "WBP_SideDetails", "WBP_ActionKeySetPromptBar" }

local function SetLayerSlotZOrder(layerObj, z)
    if not Core.IsValidObj(layerObj) then return end
    local slot = Core.SafeGet(layerObj, "Slot")
    if Core.IsValidObj(slot) then
        Core.SafeCall(slot, "SetZOrder", z)
        Core.SafeSet(slot, "ZOrder", z)
        Core.SafeCall(slot, "SynchronizeProperties")
    end
end

local function SetMainMenuLayerBehindSettings(fe, onTop)
    if not fe then return end
    local mm = fe.mainMenu
    SetLayerSlotZOrder(fe.mainLayer, onTop and 5 or 0)
    SetLayerSlotZOrder(fe.overlayLayer, 1)
    SetLayerSlotZOrder(fe.pauseLayer, 2)
    SetLayerSlotZOrder(fe.popupLayer, 20)
    if Core.IsValidObj(mm) then
        for _, prop in ipairs(SETTINGS_HIDDEN_MAINMENU_PROPS) do
            local w = Core.SafeGet(mm, prop)
            if Core.IsValidObj(w) then
                if onTop then
                    Core.SafeCall(w, "SetVisibility", VIS_COLLAPSED)
                    Core.SafeSet(w, "Visibility", VIS_COLLAPSED)
                    Core.SafeCall(w, "SetRenderOpacity", 0.0)
                    Core.SafeSet(w, "RenderOpacity", 0.0)
                else
                    Core.SafeCall(w, "SetVisibility", VIS_SELF_HIT_TEST_INV)
                    Core.SafeSet(w, "Visibility", VIS_SELF_HIT_TEST_INV)
                    Core.SafeCall(w, "SetRenderOpacity", 1.0)
                    Core.SafeSet(w, "RenderOpacity", 1.0)
                end
            end
        end
    end
    if Core.IsValidObj(fe.root) then
        Core.SafeCall(fe.root, "ForceLayoutPrepass")
    end
end

local function SyncMainMenuSettingsOverlay(fe, isOpen, sc)
    local inMainMenu = fe and Core.IsValidObj(fe.mainMenu)
    if not isOpen or not Core.IsValidObj(sc) then
        if LastSettingsOverlayAddr ~= "" then
            if inMainMenu then
                SetMainMenuLayerBehindSettings(fe, false)
            end
            LastSettingsOverlayAddr = ""
        end
        return
    end
    local scAddr = Core.GetAddressKey(sc)
    local targetStateKey = scAddr .. ":" .. (inMainMenu and "mm" or "ig")
    if LastSettingsOverlayAddr == targetStateKey then
        return
    end

    local fullMargin = { Left = 0.0, Top = 0.0, Right = 0.0, Bottom = 0.0 }
    Core.SafeSet(sc, "NumPostBufferBlurLayers", inMainMenu and 0 or 2)
    for _, childProp in ipairs({ "HitTestBlocker", "WBP_Settings_MainBackground" }) do
        local child = Core.SafeGet(sc, childProp)
        local slot = Core.IsValidObj(child) and Core.SafeGet(child, "Slot") or nil
        if Core.IsValidObj(slot) then
            Core.SafeCall(slot, "SetPadding", fullMargin)
            Core.SafeSet(slot, "Padding", fullMargin)
            Core.SafeCall(child, "SynchronizeProperties")
        end
        if Core.IsValidObj(child) and childProp == "WBP_Settings_MainBackground" then
            Core.SafeCall(child, "SetVisibility", inMainMenu and VIS_SELF_HIT_TEST_INV or VIS_VISIBLE)
        end
    end
    if inMainMenu then
        SetMainMenuLayerBehindSettings(fe, true)
    end
    Core.SafeCall(sc, "ForceLayoutPrepass")
    LastSettingsOverlayAddr = targetStateKey
end

local function CloseSettingsScene(fe, sc, stack)
    if fe and Core.IsValidObj(fe.mainMenu) then
        SetMainMenuLayerBehindSettings(fe, false)
    end
    if not Core.IsValidObj(sc) then
        LastSettingsOverlayAddr = ""
        return
    end
    Core.SafeCall(sc, "SetShouldAllowSceneToBeClosed", true)
    Core.SafeCall(sc, "OnBreadcrumbBackButton")
    Core.SafeCall(sc, "CloseScene")
    Core.SafeCall(sc, "SkipTweens")
    Core.SafeCall(sc, "HideScene")
    if Core.IsValidObj(stack) then
        local vis = GetWidgetVisibility(sc)
        if vis ~= VIS_COLLAPSED and vis ~= VIS_HIDDEN then
            Core.SafeCall(stack, "CloseTopScene")
        end
    end
    Core.SafeCall(sc, "SetVisibility", VIS_COLLAPSED)
    Core.SafeSet(sc, "Visibility", VIS_COLLAPSED)
    LastSettingsOverlayAddr = ""
end

--------------------------------------------------------------------------------
-- 3. One-Shot Surgical Party XP-Boost Hiding (0.000ms after first pass!)
--------------------------------------------------------------------------------

local function HideXpBoostOnPartyCta(ctaWidget, slotTag, force)
    if not Core.IsValidObj(ctaWidget) then return 0 end
    local ctaAddr = Core.GetAddressKey(ctaWidget)
    local hide = ShouldHideConfig("hide_party_xp_boost")
    local revKey = tostring(ConfigRev) .. ":" .. tostring(hide)

    if not force and CleanedPartyCtaRev[ctaAddr] == revKey then
        return 0
    end

    local updated = 0
    local bonusTxt = Core.SafeGet(ctaWidget, "TXT_BonusAmount")
    if Core.IsValidObj(bonusTxt) then
        if SetWidgetHidden(bonusTxt, ctaAddr .. ":TXT_BonusAmount", "Party CTA XP Bonus (" .. slotTag .. ":TXT_BonusAmount)", hide, VIS_SELF_HIT_TEST_INV, force) then
            updated = updated + 1
        end
    end

    -- Known named widgets discovered from `!inspect ui`: TXT_XP and TXT_BonusType inside HorizontalBox_0
    for _, w in ipairs(CollectSubWidgets(ctaWidget, 8)) do
        if Core.IsValidObj(w) and Core.GetAddressKey(w) ~= ctaAddr then
            local wName = GetShortWidgetName(w)
            local wLow = wName:lower()
            if not PARTY_CTA_PROTECTED[wLow] and wName ~= "TXT_BonusAmount" and IsTextWidget(w) then
                local plainLow = StripRichTextTags(ReadWidgetText(w)):lower()
                local isInviteText = plainLow:find("invite", 1, true) ~= nil or plainLow:find("friend", 1, true) ~= nil
                if not isInviteText and (
                    plainLow == "xp"
                    or plainLow == "bonus"
                    or plainLow:find("xp", 1, true) ~= nil
                    or plainLow:find("bonus", 1, true) ~= nil
                    or plainLow:find("boost", 1, true) ~= nil
                    or wLow == "txt_xp"
                    or wLow == "txt_bonustype"
                ) then
                    if SetWidgetHidden(w, ctaAddr .. ":" .. wName, "Party CTA XP Text (" .. slotTag .. ":" .. wName .. ")", hide, VIS_SELF_HIT_TEST_INV, force) then
                        updated = updated + 1
                    end
                end
            end
        end
    end

    CleanedPartyCtaRev[ctaAddr] = revKey
    return updated
end

local function ApplyPartyXpCleanup(home, force)
    if not Core.IsValidObj(home) then return 0 end
    local partyW = Core.SafeGet(home, "PartyLobbyWidget")
    if not Core.IsValidObj(partyW) then return 0 end
    local updated = 0
    for _, ctaProp in ipairs({ "InviteFriendsCTA", "InviteFriendsCTA_Bottom" }) do
        local cta = Core.SafeGet(partyW, ctaProp)
        if Core.IsValidObj(cta) then
            updated = updated + HideXpBoostOnPartyCta(cta, ctaProp, force)
        end
    end
    return updated
end

--------------------------------------------------------------------------------
-- 4. QuickAccessBar & Native Settings Triggering
--------------------------------------------------------------------------------

local function ApplyQuickAccessBar(mainMenu, force)
    local qab = Core.SafeGet(mainMenu, "WBP_Menu_QuickAccessBar")
    if not Core.IsValidObj(qab) then return 0 end
    local updated = 0
    local qAddr = Core.GetAddressKey(qab)

    local currencies = Core.SafeGet(qab, "WBP_AllCurrencies")
    if Core.IsValidObj(currencies) then
        if SetWidgetHidden(currencies, qAddr .. ":Currencies", "QuickAccessBar WBP_AllCurrencies", ShouldHideConfig("hide_quickaccess_currencies"), VIS_SELF_HIT_TEST_INV, force) then
            updated = updated + 1
        end
    end

    local prog = Core.SafeGet(qab, "WBP_Progression_QuickAccess")
    if Core.IsValidObj(prog) then
        if SetWidgetHidden(prog, qAddr .. ":Progression", "QuickAccessBar WBP_Progression_QuickAccess", ShouldHideConfig("hide_quickaccess_progression"), VIS_SELF_HIT_TEST_INV, force) then
            updated = updated + 1
        end
    end

    local btnSettings = Core.SafeGet(qab, "BTN_Settings")
    if Core.IsValidObj(btnSettings) then
        if Config.enabled and Config.promote_quickaccess_settings_button == true then
            if SetWidgetVisible(btnSettings, qAddr .. ":BTN_Settings", "QuickAccessBar BTN_Settings", VIS_VISIBLE, force) then
                updated = updated + 1
            end
            Core.SafeCall(btnSettings, "SetIsEnabled", true)
        elseif force then
            SetWidgetHidden(btnSettings, qAddr .. ":BTN_Settings_Hide", "QuickAccessBar BTN_Settings", true, VIS_COLLAPSED, false)
        end
    end

    return updated
end

local BUTTON_SOUND_PROPS = { "ClickedSound", "SecondaryClickedSound", "TertiaryClickedSound", "HoverSound", "UnhoverSound" }

local function TriggerClickSilent(btn)
    if not Core.IsValidObj(btn) then return false end
    local saved = {}
    for _, prop in ipairs(BUTTON_SOUND_PROPS) do
        local cur = Core.SafeGet(btn, prop)
        if Core.IsValidObj(cur) then
            saved[prop] = cur
            Core.SafeSet(btn, prop, nil)
        end
    end
    local ok = Core.SafeCall(btn, "TriggerOnClicked")
    for prop, val in pairs(saved) do
        Core.SafeSet(btn, prop, val)
    end
    return ok == true
end

local function TryOpenSettingsMenu(mainMenu)
    local qab = Core.IsValidObj(mainMenu) and Core.SafeGet(mainMenu, "WBP_Menu_QuickAccessBar") or nil
    local btnSettings = Core.IsValidObj(qab) and Core.SafeGet(qab, "BTN_Settings") or nil
    if Core.IsValidObj(btnSettings) and TriggerClickSilent(btnSettings) then
        Log("Opened Settings via BTN_Settings (silent)")
        return true
    end
    Log("WARNING: BTN_Settings:TriggerOnClicked() failed")
    return false
end

local function TrySwitchMainMenuTab(mainMenu, targetTabName)
    if not Core.IsValidObj(mainMenu) or type(targetTabName) ~= "string" or #targetTabName == 0 then
        return false
    end
    local low = targetTabName:lower()
    if low == "play" and Core.SafeCall(mainMenu, "GoToPlayTab") then
        return true
    elseif low == "career" and Core.SafeCall(mainMenu, "GoToCareerTab") then
        return true
    elseif low == "event" and Core.SafeCall(mainMenu, "GoToEventTab") then
        return true
    elseif low == "weapons" then
        local tid = Core.SafeGet(mainMenu, "WeaponsTabId") or "Weapons"
        return Core.SafeCall(mainMenu, "GoToTab", tid) == true
    elseif low == "locker" then
        local tid = Core.SafeGet(mainMenu, "LockerTabId") or "Locker"
        return Core.SafeCall(mainMenu, "GoToTab", tid) == true
    end
    return false
end

--------------------------------------------------------------------------------
-- 5. Top-Bar Tab Styling & Career Scene Switching
-- Verified against WBP_NavigationItem_Tab.json:
--   - Construct() [0 args]: reads DataContext.bAllowSelection -> sets "Label Default Color"
--     natively to UI.Color.Menu.OffWhite (when true) & initializes DefaultBG_DynaMat!
--   - SetSelectableVisuals(bool IsSelectable) [1 bool]
--   - SetActiveVisuals(bool IsActive) [1 bool]:
--       false -> Switcher_BG = IMG_DefaultBG (slot 1) + TXT_TabName = OffWhite (white!)
--       true  -> Switcher_BG = IMG_SelectedBG (slot 0, cyan) + TXT_TabName = Black (dark navy!)
--   - OnUnHover() [0 args, capital H!]
--   - ZERO StructProperty table marshaling & ZERO non-existent DefaultColorAndOpacity reads!
--------------------------------------------------------------------------------

local function ApplyNavTabOpacity(item, isAct, refInactiveItem, refActiveItem)
    local refItem = isAct and refActiveItem or refInactiveItem
    local dstTxt = Core.SafeGet(item, "TXT_TabName")
    if Core.IsValidObj(dstTxt) then
        local srcTxt = Core.IsValidObj(refItem) and Core.SafeGet(refItem, "TXT_TabName") or nil
        local srcOp = Core.IsValidObj(srcTxt) and GetWidgetOpacity(srcTxt) or 1.0
        if type(srcOp) ~= "number" or srcOp < 0.9 then srcOp = 1.0 end
        Core.SafeCall(dstTxt, "SetRenderOpacity", srcOp)
        Core.SafeSet(dstTxt, "RenderOpacity", srcOp)
    end

    local dstBG = Core.SafeGet(item, "IMG_DefaultBG")
    if Core.IsValidObj(dstBG) then
        local srcBG = Core.IsValidObj(refInactiveItem) and Core.SafeGet(refInactiveItem, "IMG_DefaultBG") or nil
        local srcBgOp = Core.IsValidObj(srcBG) and GetWidgetOpacity(srcBG) or 0.35
        if type(srcBgOp) == "number" then
            Core.SafeCall(dstBG, "SetRenderOpacity", srcBgOp)
            Core.SafeSet(dstBG, "RenderOpacity", srcBgOp)
        end
    end
end

local function SyncNavTabVisualStyle(item, refInactiveItem, refActiveItem, alwaysInactive, force)
    if not Core.IsValidObj(item) then return false end
    local isAct = (not alwaysInactive) and ((Core.SafeGet(item, "bIsActive") == true) or (Core.SafeGet(item, "Is Active") == true))
    local okHov, isHov = Core.SafeCall(item, "IsHovered")
    local hovered = (okHov and isHov == true)

    -- Don't fight hover highlight while user is actively hovering the tab!
    if hovered and not force then return false end

    local iAddr = Core.GetAddressKey(item)
    local stateKey = tostring(ConfigRev) .. ":" .. (isAct and "active" or "inactive")
    if not force and LastStyledTabState[iAddr] == stateKey then
        return false
    end

    -- Apply verified native Blueprint visual functions (only bool / 0-arg calls, 100% crash-safe!)
    Core.SafeCall(item, "SetSelectableVisuals", true)
    Core.SafeCall(item, "SetActiveVisuals", isAct == true)
    if not hovered then
        Core.SafeCall(item, "OnUnHover")
    end

    -- For alwaysInactive tabs (SETTINGS while closed), explicitly ensure Switcher_BG is on Slot 1 (IMG_DefaultBG)
    if alwaysInactive then
        local sw = Core.SafeGet(item, "Switcher_BG")
        if Core.IsValidObj(sw) then
            Core.SafeCall(sw, "SetActiveWidgetIndex", 1)
        end
    end

    ApplyNavTabOpacity(item, isAct, refInactiveItem, refActiveItem)

    LastStyledTabState[iAddr] = stateKey
    return true
end

local function PinNavTabVisual(item, makeActive, refInactiveItem, refActiveItem)
    if not Core.IsValidObj(item) then return end
    local active = (makeActive == true)
    Core.SafeCall(item, "SetActiveVisuals", active)
    if not active then
        Core.SafeCall(item, "OnUnHover")
    end
    local sw = Core.SafeGet(item, "Switcher_BG")
    if Core.IsValidObj(sw) then
        Core.SafeCall(sw, "SetActiveWidgetIndex", active and 0 or 1)
    end
    ApplyNavTabOpacity(item, active, refInactiveItem, refActiveItem)
    Core.SafeCall(item, "SkipTweens")
    LastStyledTabState[Core.GetAddressKey(item)] = nil
end

local function UnlockNavigationItem(item, desiredLabel, keyTag, refInactiveItem, refActiveItem, alwaysInactive, force)
    if not Core.IsValidObj(item) then return false end
    local changed = false
    local iAddr = Core.GetAddressKey(item)

    local vm = Core.SafeGet(item, "DataContext")
    if Core.IsValidObj(vm) then
        if Core.SafeGet(vm, "bAllowSelection") ~= true then
            if Core.SafeSet(vm, "bAllowSelection", true) then changed = true end
        end
        if desiredLabel and #desiredLabel > 0 then
            if Core.ToLuaString(Core.SafeGet(vm, "DisplayName")) ~= desiredLabel then
                if Core.SafeSet(vm, "DisplayName", Core.MakeFText(desiredLabel)) then changed = true end
            end
        end
    end

    -- Re-run WBP_NavigationItem_Tab_C:Construct() ONCE now that DataContext.bAllowSelection == true!
    -- This sets `Label Default Color` natively in Blueprint to `UI.Color.Menu.OffWhite` (white)!
    local reconTag = tostring(ConfigRev) .. ":" .. keyTag
    if ReconstructedNavRev[iAddr] ~= reconTag then
        ReconstructedNavRev[iAddr] = reconTag
        if alwaysInactive then
            Core.SafeSet(item, "bIsActive", false)
            Core.SafeSet(item, "Is Active", false)
        end
        Core.SafeCall(item, "Construct")
        changed = true
    end

    if GetWidgetEnabled(item) ~= true then
        Core.SafeCall(item, "SetIsEnabled", true)
        Core.SafeSet(item, "bIsEnabled", true)
        changed = true
    end

    if SetWidgetVisible(item, iAddr .. ":" .. keyTag, "TopBar Tab '" .. tostring(desiredLabel) .. "'", VIS_VISIBLE, force) then
        changed = true
    end

    if SyncNavTabVisualStyle(item, refInactiveItem, refActiveItem, alwaysInactive, changed or force) then
        changed = true
    end

    if (changed or force) and desiredLabel and #desiredLabel > 0 then
        local txtBlock = Core.SafeGet(item, "TXT_TabName")
        if Core.IsValidObj(txtBlock) and StripRichTextTags(ReadWidgetText(txtBlock)) ~= desiredLabel then
            Core.SafeCall(txtBlock, "SetText", Core.MakeFText(desiredLabel))
            changed = true
        end
    end

    return changed
end

--------------------------------------------------------------------------------
-- 6. CareerHub Tile Setup & Full Ancestor Visibility Unblocking
--------------------------------------------------------------------------------

local CAREER_TILE_RULES = {
    { prop = "CareerLevel",   keep_key = nil,                            label = "CareerHub:CareerLevel" },
    { prop = "WeaponMastery", keep_key = nil,                            label = "CareerHub:WeaponMastery" },
    { prop = "Challenges",    keep_key = nil,                            label = "CareerHub:Challenges" },
    { prop = "MyStats",       keep_key = "career_keep_stats_tile",       label = "CareerHub:MyStats" },
    { prop = "Leaderboard",   keep_key = "career_keep_leaderboard_tile", label = "CareerHub:Leaderboard" },
}

--- Ensures a widget and every UWidget parent up to `stopAtWidget` is uncollapsed & at opacity 1.0!
local function EnsureWidgetChainVisible(w, leafVis, stopAtWidget)
    local cur = w
    local stopAddr = Core.IsValidObj(stopAtWidget) and Core.GetAddressKey(stopAtWidget) or ""
    local step = 0
    while Core.IsValidObj(cur) and step < 12 do
        local targetVis = (step == 0) and (leafVis or VIS_VISIBLE) or VIS_SELF_HIT_TEST_INV
        local v = GetWidgetVisibility(cur)
        if v == VIS_COLLAPSED or v == VIS_HIDDEN or (step == 0 and v ~= targetVis) then
            Core.SafeCall(cur, "SetVisibility", targetVis)
            Core.SafeSet(cur, "Visibility", targetVis)
        end
        local op = GetWidgetOpacity(cur)
        if type(op) == "number" and op < 0.99 then
            Core.SafeCall(cur, "SetRenderOpacity", 1.0)
            Core.SafeSet(cur, "RenderOpacity", 1.0)
        end
        if Core.GetAddressKey(cur) == stopAddr then break end
        local okP, parent = Core.SafeCall(cur, "GetParent")
        if okP and Core.IsValidObj(parent) then
            cur = parent
        else
            break
        end
        step = step + 1
    end
end

local function ApplyCareerHubTiles(careerHub, force)
    if not Core.IsValidObj(careerHub) or CareerSubSceneActive == true then return 0 end
    local hAddr = Core.GetAddressKey(careerHub)
    local revKey = tostring(ConfigRev)
        .. ":" .. tostring(Config.career_hide_unused_tiles)
        .. ":" .. tostring(Config.career_keep_stats_tile)
        .. ":" .. tostring(Config.career_keep_leaderboard_tile)

    if not force and StyledCareerHubRev[hAddr] == revKey then
        return 0
    end

    local updated = 0
    local hideUnused = Config.enabled and (Config.career_hide_unused_tiles == true)

    for _, rule in ipairs(CAREER_TILE_RULES) do
        local tile = Core.SafeGet(careerHub, rule.prop)
        if Core.IsValidObj(tile) then
            local shouldKeep = true
            if hideUnused then
                shouldKeep = (rule.keep_key ~= nil) and (Config[rule.keep_key] == true)
            end
            if shouldKeep then
                -- Explicitly force kept tiles (MyStats & Leaderboard) VISIBLE + full opacity cleanly
                EnsureWidgetChainVisible(tile, VIS_VISIBLE, careerHub)
                Core.SafeCall(tile, "SetRenderOpacity", 1.0)
                Core.SafeSet(tile, "RenderOpacity", 1.0)
                Core.SafeCall(tile, "SkipTweens")
                Core.SafeCall(tile, "SetIsEnabled", true)
                Core.SafeSet(tile, "bIsEnabled", true)
                local innerBtn = Core.SafeGet(tile, "WBP_Button_Regular_Nameslot")
                if Core.IsValidObj(innerBtn) then
                    Core.SafeCall(innerBtn, "SetIsEnabled", true)
                    Core.SafeSet(innerBtn, "bIsEnabled", true)
                    EnsureWidgetChainVisible(innerBtn, VIS_VISIBLE, tile)
                end
                updated = updated + 1
            else
                if SetWidgetHidden(tile, hAddr .. ":" .. rule.prop, rule.label, true, VIS_VISIBLE, force) then
                    updated = updated + 1
                end
            end
        end
    end

    StyledCareerHubRev[hAddr] = revKey
    return updated
end

local function ForceSceneHierarchyVisible(sceneObj)
    if not Core.IsValidObj(sceneObj) then return end
    Core.SafeSet(sceneObj, "bIsHiddenBySelf", false)
    Core.SafeSet(sceneObj, "bDidStartInitiallyHidden", false)
    Core.SafeCall(sceneObj, "ShowScene")
    Core.SafeCall(sceneObj, "SkipTweens")
    Core.SafeCall(sceneObj, "SetVisibility", VIS_SELF_HIT_TEST_INV)
    Core.SafeSet(sceneObj, "Visibility", VIS_SELF_HIT_TEST_INV)
    Core.SafeCall(sceneObj, "SetRenderOpacity", 1.0)
    Core.SafeSet(sceneObj, "RenderOpacity", 1.0)

    local wt = Core.SafeGet(sceneObj, "WidgetTree")
    local rw = Core.IsValidObj(wt) and Core.SafeGet(wt, "RootWidget") or nil
    if Core.IsValidObj(rw) then
        EnsureWidgetChainVisible(rw, VIS_SELF_HIT_TEST_INV, sceneObj)
    end

    local sc = Core.SafeGet(sceneObj, "WBP_SceneConstraint")
    if Core.IsValidObj(sc) then
        EnsureWidgetChainVisible(sc, VIS_SELF_HIT_TEST_INV, sceneObj)
    end
end

local function CollapseCareerHub(careerHub)
    if not Core.IsValidObj(careerHub) then return end
    Core.SafeCall(careerHub, "HideScene")
    Core.SafeCall(careerHub, "SetVisibility", VIS_COLLAPSED)
    Core.SafeSet(careerHub, "Visibility", VIS_COLLAPSED)
    Core.SafeCall(careerHub, "SetRenderOpacity", 0.0)
    Core.SafeSet(careerHub, "RenderOpacity", 0.0)
end

local function CollapseLockerVisuals(fe)
    if not fe then return end
    for _, w in ipairs({ fe.lockerContainer, fe.lockerHome }) do
        if Core.IsValidObj(w) then
            Core.SafeCall(w, "HideScene")
            Core.SafeCall(w, "SkipTweens")
            Core.SafeCall(w, "SetRenderOpacity", 0.0)
            Core.SafeSet(w, "RenderOpacity", 0.0)
            Core.SafeCall(w, "SetVisibility", VIS_COLLAPSED)
            Core.SafeSet(w, "Visibility", VIS_COLLAPSED)
        end
    end
end

local function RestoreLockerVisuals(fe)
    if not fe then return end
    for _, w in ipairs({ fe.lockerContainer, fe.lockerHome }) do
        if Core.IsValidObj(w) then
            Core.SafeCall(w, "SetRenderOpacity", 1.0)
            Core.SafeSet(w, "RenderOpacity", 1.0)
        end
    end
end

local function RestoreCareerHub(careerContainer, careerHub)
    if not Core.IsValidObj(careerHub) then return end
    local introAnim = Core.SafeGet(careerHub, "IntroAnim")
    if Core.IsValidObj(introAnim) then
        Core.SafeCall(careerHub, "StopAnimation", introAnim)
    end
    Core.SafeCall(careerHub, "StopAllAnimations")
    EnsureWidgetChainVisible(careerHub, VIS_SELF_HIT_TEST_INV, careerContainer)
    ForceSceneHierarchyVisible(careerHub)
    local vbox = Core.SafeGet(careerHub, "VerticalBox_0")
    if Core.IsValidObj(vbox) then
        -- IntroAnim Track_2 animates VerticalBox_0 Opacity (0->1) & Translation.X (-100->0); force exact final pose!
        EnsureWidgetChainVisible(vbox, VIS_SELF_HIT_TEST_INV, careerHub)
        Core.SafeCall(vbox, "SetRenderOpacity", 1.0)
        Core.SafeSet(vbox, "RenderOpacity", 1.0)
        Core.SafeCall(vbox, "SetRenderTranslation", { X = 0.0, Y = 0.0 })
        Core.SafeCall(vbox, "SkipTweens")
    end
    ApplyCareerHubTiles(careerHub, true)
end

CareerStatsUI = CareerStats.New({
    Core = Core,
    Log = function(m) Log("[CareerStats] " .. tostring(m)) end,
    StripRichTextTags = StripRichTextTags,
    ReadWidgetText = ReadWidgetText,
    GetDynamicEntryBoxWidgets = GetDynamicEntryBoxWidgets,
    thirdCategory = Config.career_stats_third_tab or "takedown",
})

local function EnsureStatsDataLoaded(forceReload)
    if forceReload or CachedStatsData == nil or CachedStatsRev ~= Tracker.lastSavedRevision then
        local pc = Core.GetLocalPlayerController(false, Log)
        local ps = Core.IsValidObj(pc) and Core.SafeGet(pc, "PlayerState") or nil
        local pk = Core.IsValidObj(ps) and Core.GetStablePlayerKey(ps) or ""
        CachedStatsData = Tracker:LoadStats(pk)
        CachedStatsRev = Tracker.lastSavedRevision
    end
    return CachedStatsData
end

local function ReadStageTagName(sceneObj, useCachedInit)
    if not Core.IsValidObj(sceneObj) then return "" end
    local tag = nil
    if useCachedInit then
        local initData = Core.SafeGet(sceneObj, "CachedInitData")
        if initData ~= nil then
            tag = Core.SafeGet(initData, "StageDirectoryToRequestOnConstruct")
        end
    else
        tag = Core.SafeGet(sceneObj, "DefaultStageDirectoryToRequestOnConstruct")
    end
    if tag == nil then return "" end
    local s = Core.ToLuaString(Core.SafeGet(tag, "TagName"))
    if s == "None" then return "" end
    return s
end

local function GetCdoFromClass(uClass)
    if not Core.IsValidObj(uClass) then return nil end
    local okDef, cdo = Core.SafeCall(uClass, "GetDefaultObject")
    if okDef and Core.IsValidObj(cdo) then return cdo end
    local okL, gsLib = pcall(StaticFindObject, "/Script/Engine.Default__GameplayStatics")
    if okL and Core.IsValidObj(gsLib) then
        local okD, dObj = Core.SafeCall(gsLib, "GetClassDefaultObject", uClass)
        if okD and Core.IsValidObj(dObj) then return dObj end
    end
    local cFull = Core.GetObjFullName(uClass)
    local pkg, clsShort = cFull:match("^[^%s]+%s+([^%.]+)%.([^%.]+)$")
    if pkg and clsShort then
        local okF, sCdo = pcall(StaticFindObject, pkg .. ".Default__" .. clsShort)
        if okF and Core.IsValidObj(sCdo) then return sCdo end
    end
    return nil
end

local function ResolveWarningDialogCdo()
    if Core.IsValidObj(WarningDialogCdo) then return WarningDialogCdo end
    local pc = Core.GetLocalPlayerController(false, Log)
    local okDlgCls, dlgLibCls = pcall(StaticFindObject, "/Script/UI1047.UI1047DialogLibraryComponent")
    if okDlgCls and Core.IsValidObj(dlgLibCls) then
        if Core.IsValidObj(pc) then
            local hud = Core.SafeGet(pc, "MyHUD")
            for _, actor in ipairs({ pc, hud }) do
                if Core.IsValidObj(actor) then
                    local okComp, comp = Core.SafeCall(actor, "GetComponentByClass", dlgLibCls)
                    if okComp and Core.IsValidObj(comp) then
                        local cdo = GetCdoFromClass(Core.SafeGet(comp, "ErrorDialogClass"))
                        if Core.IsValidObj(cdo) then
                            WarningDialogCdo = cdo
                            Log("Resolved WarningDialogCDO: " .. Core.GetObjFullName(cdo))
                            return cdo
                        end
                    end
                end
            end
        end
    end
    if not SearchedWarningCdoFallback then
        SearchedWarningCdoFallback = true
        local okLC, libComp = pcall(Core.FindFirstNonDefaultOf, "UI1047DialogLibraryComponent")
        if okLC and Core.IsValidObj(libComp) then
            local cdo = GetCdoFromClass(Core.SafeGet(libComp, "ErrorDialogClass"))
            if Core.IsValidObj(cdo) then
                WarningDialogCdo = cdo
                Log("Resolved WarningDialogCDO (DialogLib): " .. Core.GetObjFullName(cdo))
                return cdo
            end
        end
        local okF, inst = pcall(Core.FindFirstNonDefaultOf, "SBP_GenericPopup_Warning_C")
        if okF and Core.IsValidObj(inst) then
            local okCls, dCls = pcall(function() return inst:GetClass() end)
            local cdo = okCls and GetCdoFromClass(dCls) or nil
            if Core.IsValidObj(cdo) then
                WarningDialogCdo = cdo
                Log("Resolved WarningDialogCDO (inst): " .. Core.GetObjFullName(cdo))
                return cdo
            end
        end
        Log("WarningDialogCDO not yet loaded (will capture via NotifyOnNewObject).")
    end
    return nil
end

local function ClearSceneAudioFields(sc)
    if not Core.IsValidObj(sc) then return end
    Core.SafeSet(sc, "ShowSceneAudioEvent", nil)
    Core.SafeSet(sc, "HideSceneAudioEvent", nil)
    Core.SafeSet(sc, "CloseSceneAudioEvent", nil)
    Core.SafeSet(sc, "bUseDefaultCloseSceneAudio", false)
end

local function FindLiveDialogLibComp()
    if Core.IsValidObj(CachedDialogLibComp) then return CachedDialogLibComp end
    local pc = Core.GetLocalPlayerController(false, Log)
    local okDlgCls, dlgLibCls = pcall(StaticFindObject, "/Script/UI1047.UI1047DialogLibraryComponent")
    if okDlgCls and Core.IsValidObj(dlgLibCls) and Core.IsValidObj(pc) then
        local hud = Core.SafeGet(pc, "MyHUD")
        for _, actor in ipairs({ pc, hud }) do
            if Core.IsValidObj(actor) then
                local okComp, comp = Core.SafeCall(actor, "GetComponentByClass", dlgLibCls)
                if okComp and Core.IsValidObj(comp) then
                    CachedDialogLibComp = comp
                    return comp
                end
            end
        end
    end
    return nil
end

local function SetWarningDialogAudioMuted(muted)
    if (muted == true) == (WarningAudioMuted == true) then return end
    local cdo = ResolveWarningDialogCdo()
    local comp = FindLiveDialogLibComp()
    local neutralCdo = CachedNeutralPopupCdo
    if not Core.IsValidObj(neutralCdo) then
        local okNeu, foundNeu = pcall(StaticFindObject, "/Game/UI/Dialogs/SBP_GenericPopup_Neutral.Default__SBP_GenericPopup_Neutral_C")
        if okNeu and Core.IsValidObj(foundNeu) then
            neutralCdo = foundNeu
            CachedNeutralPopupCdo = neutralCdo
        else
            neutralCdo = nil
        end
    end
    if muted and not WarningAudioMuted then
        if Core.IsValidObj(cdo) then
            if OriginalWarningAudio == nil then
                OriginalWarningAudio = {
                    show = Core.SafeGet(cdo, "ShowSceneAudioEvent"),
                    hide = Core.SafeGet(cdo, "HideSceneAudioEvent"),
                    close = Core.SafeGet(cdo, "CloseSceneAudioEvent"),
                    useDef = Core.SafeGet(cdo, "bUseDefaultCloseSceneAudio"),
                }
            end
            ClearSceneAudioFields(cdo)
        end
        if okNeu and Core.IsValidObj(neutralCdo) then
            ClearSceneAudioFields(neutralCdo)
        end
        local swappedErr = false
        if Core.IsValidObj(comp) then
            local errCls = Core.SafeGet(comp, "ErrorDialogClass")
            local genCls = Core.SafeGet(comp, "GenericDialogClass")
            if Core.IsValidObj(errCls) and Core.IsValidObj(genCls) and Core.GetAddressKey(errCls) ~= Core.GetAddressKey(genCls) then
                OriginalErrorDialogClass = errCls
                Core.SafeSet(comp, "ErrorDialogClass", genCls)
                swappedErr = true
            end
        end
        WarningAudioMuted = true
        if not LoggedDialogMuteOnce then
            LoggedDialogMuteOnce = true
            Log("Muted Career backend error dialog audio" .. (swappedErr and " (ErrorDialogClass -> GenericDialogClass)." or "."))
        end
    elseif (not muted) and WarningAudioMuted then
        if Core.IsValidObj(cdo) and OriginalWarningAudio then
            Core.SafeSet(cdo, "ShowSceneAudioEvent", OriginalWarningAudio.show)
            Core.SafeSet(cdo, "HideSceneAudioEvent", OriginalWarningAudio.hide)
            Core.SafeSet(cdo, "CloseSceneAudioEvent", OriginalWarningAudio.close)
            if OriginalWarningAudio.useDef ~= nil then
                Core.SafeSet(cdo, "bUseDefaultCloseSceneAudio", OriginalWarningAudio.useDef)
            end
        end
        if Core.IsValidObj(comp) and Core.IsValidObj(OriginalErrorDialogClass) then
            Core.SafeSet(comp, "ErrorDialogClass", OriginalErrorDialogClass)
        end
        WarningAudioMuted = false
    end
end

local function ApplyCareerLockerStage(fe, force)
    -- Intentionally keep CareerContainer/CareerHub bRemoveStageDirectoryRequestOnOutroStarted = false
    -- so leaving Career -> Locker never tears down UI.Showcase.Locker!
    CareerLockerStageApplied = true
    return true
end

local function DismissStatsErrorPopup(fe)
    if not fe or type(fe.dialogStacks) ~= "table" then return false end
    local dismissed = false
    for _, stack in ipairs(fe.dialogStacks) do
        if Core.IsValidObj(stack) then
            local arr = Core.SafeGet(stack, "SortedScenes")
            if arr then
                for _, sc in ipairs(Core.SnapshotTArray(arr)) do
                    if Core.IsValidObj(sc) then
                        local cls = GetClassNameSafe(sc)
                        if cls == "SBP_GenericPopup_Warning_C" or cls == "SBP_GenericPopup_Neutral_C" then
                            local vis = GetWidgetVisibility(sc)
                            local hiddenBySelf = (Core.SafeGet(sc, "bIsHiddenBySelf") == true)
                            if vis ~= VIS_COLLAPSED and vis ~= VIS_HIDDEN and not hiddenBySelf then
                                local titleW = Core.SafeGet(sc, "TitleText")
                                local descW = Core.SafeGet(sc, "DescriptionText")
                                local errW = Core.SafeGet(sc, "ErrorText")
                                local title = Core.IsValidObj(titleW) and StripRichTextTags(ReadWidgetText(titleW)):lower() or ""
                                local desc = Core.IsValidObj(descW) and StripRichTextTags(ReadWidgetText(descW)):lower() or ""
                                local errTxt = Core.IsValidObj(errW) and StripRichTextTags(ReadWidgetText(errW)):lower() or ""
                                local isStatsLoginErr = title:find("recent match", 1, true) ~= nil
                                    or desc:find("not logged in", 1, true) ~= nil
                                    or errTxt:find("not logged in", 1, true) ~= nil
                                if isStatsLoginErr then
                                    ClearSceneAudioFields(sc)
                                    local clickedBtn = false
                                    for _, listProp in ipairs({ "ButtonList_Horizontal", "ButtonList_Vertical" }) do
                                        local lv = Core.SafeGet(sc, listProp)
                                        if Core.IsValidObj(lv) then
                                            local okW, entries = Core.SafeCall(lv, "GetDisplayedEntryWidgets")
                                            if okW and entries ~= nil then
                                                for _, entryW in ipairs(Core.SnapshotTArray(entries)) do
                                                    if Core.IsValidObj(entryW) then
                                                        Core.SafeSet(entryW, "ClickedSound", nil)
                                                        Core.SafeSet(entryW, "HoverSound", nil)
                                                        local regBtn = Core.SafeGet(entryW, "WBP_Button_Regular")
                                                        if Core.IsValidObj(regBtn) then
                                                            Core.SafeSet(regBtn, "ClickedSound", nil)
                                                            Core.SafeSet(regBtn, "HoverSound", nil)
                                                        end
                                                        local baseBtn = Core.IsValidObj(regBtn) and Core.SafeGet(regBtn, "WBP_Common_ButtonBase") or nil
                                                        if Core.IsValidObj(baseBtn) then
                                                            Core.SafeSet(baseBtn, "ClickedSound", nil)
                                                            Core.SafeSet(baseBtn, "HoverSound", nil)
                                                        end
                                                        if Core.IsValidObj(baseBtn) and Core.SafeCall(baseBtn, "TriggerOnClicked") then
                                                            clickedBtn = true
                                                            break
                                                        elseif Core.IsValidObj(regBtn) and Core.SafeCall(regBtn, "TriggerOnClicked") then
                                                            clickedBtn = true
                                                            break
                                                        elseif Core.SafeCall(entryW, "TriggerOnClicked") then
                                                            clickedBtn = true
                                                            break
                                                        end
                                                    end
                                                end
                                            end
                                        end
                                        if clickedBtn then break end
                                    end
                                    if not clickedBtn then
                                        local dvm = Core.SafeGet(sc, "DataContext")
                                        local bms = Core.IsValidObj(dvm) and Core.SafeGet(dvm, "ButtonViewModels") or nil
                                        if bms ~= nil then
                                            for _, bvm in ipairs(Core.SnapshotTArray(bms)) do
                                                if Core.IsValidObj(bvm) then
                                                    if Core.SafeCall(bvm, "TriggerOnClicked")
                                                        or Core.SafeCall(bvm, "Execute")
                                                        or Core.SafeCall(bvm, "OnClicked")
                                                    then
                                                        clickedBtn = true
                                                        break
                                                    end
                                                end
                                            end
                                        end
                                    end
                                    ClearSceneAudioFields(sc)
                                    Core.SafeSet(sc, "NumPostBufferBlurLayers", 0)
                                    Core.SafeSet(sc, "bRemoveAfterTransitionOut", true)
                                    Core.SafeCall(sc, "SetShouldAllowSceneToBeClosed", true)
                                    Core.SafeCall(sc, "OnCloseAction")
                                    Core.SafeCall(sc, "CloseScene")
                                    Core.SafeCall(sc, "SkipTweens")
                                    Core.SafeCall(sc, "HideScene")
                                    Core.SafeCall(stack, "PopScene")
                                    Core.SafeCall(stack, "CloseTopScene")
                                    Core.SafeCall(sc, "SetRenderOpacity", 0.0)
                                    Core.SafeCall(sc, "SetVisibility", VIS_COLLAPSED)
                                    Core.SafeSet(sc, "Visibility", VIS_COLLAPSED)
                                    for _, bgProp in ipairs({ "BlackTint", "FULLBLUR", "CommonBG" }) do
                                        local bgW = Core.SafeGet(sc, bgProp)
                                        if Core.IsValidObj(bgW) then
                                            Core.SafeCall(bgW, "SetVisibility", VIS_COLLAPSED)
                                            Core.SafeCall(bgW, "SetRenderOpacity", 0.0)
                                        end
                                    end
                                    if not clickedBtn and not LoggedActionByKey["popup_diag:" .. cls] then
                                        LoggedActionByKey["popup_diag:" .. cls] = true
                                        Log("    Popup funcs (" .. cls .. "): " .. table.concat(ListClassFunctions(sc, 25), ", "))
                                        Log("    Stack funcs (" .. GetClassNameSafe(stack) .. "): " .. table.concat(ListClassFunctions(stack, 20), ", "))
                                    end
                                    if CareerStatsUI then CareerStatsUI:Invalidate() end
                                    dismissed = true
                                    Log(string.format("Auto-dismissed backend error popup (%s: '%s' | btnClick=%s)",
                                        cls, title, tostring(clickedBtn)))
                                end
                            end
                        end
                    end
                end
            end
        end
    end
    return dismissed
end

local function HasVisibleCareerSubScene(fe, innerStack, careerHub)
    if not Core.IsValidObj(innerStack) then return false, nil end
    local subArr = Core.SafeGet(innerStack, "SortedScenes")
    if not subArr then return false, nil end
    local hubAddr = Core.IsValidObj(careerHub) and Core.GetAddressKey(careerHub) or ""
    local visSub = nil
    for _, sc in ipairs(Core.SnapshotTArray(subArr)) do
        if Core.IsValidObj(sc) then
            local cls = GetClassNameSafe(sc)
            local isHub = (hubAddr ~= "" and Core.GetAddressKey(sc) == hubAddr)
                or (cls == "WBP_S_CareerHub_C")
            if isHub then
                if fe and not Core.IsValidObj(fe.careerHub) then
                    fe.careerHub = sc
                end
            else
                if cls == "WBP_S_Career_Stats_C" and fe then
                    fe.careerStats = sc
                end
                local vis = GetWidgetVisibility(sc)
                local hiddenBySelf = (Core.SafeGet(sc, "bIsHiddenBySelf") == true)
                if vis ~= VIS_COLLAPSED and vis ~= VIS_HIDDEN and not hiddenBySelf then
                    visSub = visSub or sc
                end
            end
        end
    end
    return (visSub ~= nil), visSub
end

local function SyncCareerSceneStack(fe, wantCareerOpen, activeNormalKey)
    local mainMenu = fe.mainMenu
    local careerContainer = fe.careerContainer
    if not Core.IsValidObj(mainMenu) or not Core.IsValidObj(careerContainer) then return end

    local stack = Core.SafeGet(mainMenu, "SceneStackWidget")
    if not Core.IsValidObj(stack) then return end

    local innerStack = Core.IsValidObj(fe.careerInnerStack) and fe.careerInnerStack
        or Core.SafeGet(careerContainer, "SceneStackWidget")
    if Core.IsValidObj(innerStack) then
        fe.careerInnerStack = innerStack
    end

    if wantCareerOpen then
        local justActivated = false
        if not CareerSceneActive then
            CareerSceneActive = true
            CareerSubSceneActive = nil
            justActivated = true

            local scenesArr = Core.SafeGet(stack, "SortedScenes")
            if scenesArr then
                for _, sc in ipairs(Core.SnapshotTArray(scenesArr)) do
                    if Core.IsValidObj(sc) and Core.GetAddressKey(sc) ~= Core.GetAddressKey(careerContainer) then
                        local cls = GetClassNameSafe(sc)
                        local vis = GetWidgetVisibility(sc)
                        if vis ~= VIS_COLLAPSED and vis ~= VIS_HIDDEN then
                            SavedTabSceneVis[cls] = vis or VIS_SELF_HIT_TEST_INV
                            Core.SafeCall(sc, "HideScene")
                            Core.SafeCall(sc, "SetVisibility", VIS_COLLAPSED)
                            Core.SafeSet(sc, "Visibility", VIS_COLLAPSED)
                        end
                    end
                end
            end

            -- Copy Locker room 3D stage directory to CareerContainer & CareerHub before ShowScene()
            if not CareerLockerStageApplied then
                fe = GetFrontEndContext(true, false) or fe
                careerContainer = fe.careerContainer or careerContainer
            end
            ApplyCareerLockerStage(fe, not CareerLockerStageApplied)

            Core.SafeCall(careerContainer, "HideScene")
            EnsureWidgetChainVisible(careerContainer, VIS_SELF_HIT_TEST_INV, stack)
            ForceSceneHierarchyVisible(careerContainer)
            if Core.IsValidObj(fe.careerHub) then
                ForceSceneHierarchyVisible(fe.careerHub)
            end

            if Core.IsValidObj(innerStack) then
                EnsureWidgetChainVisible(innerStack, VIS_SELF_HIT_TEST_INV, careerContainer)
                local scenePanel = Core.SafeGet(innerStack, "ScenePanel")
                if Core.IsValidObj(scenePanel) then
                    EnsureWidgetChainVisible(scenePanel, VIS_SELF_HIT_TEST_INV, innerStack)
                end
            end
        end

        -- Mute error dialog ShowSceneAudioEvent while inside Career
        SetWarningDialogAudioMuted(true)

        -- O(1) sub-scene overlap guard & live local_stats.json UI population
        local careerHub = fe.careerHub
        local hasSubScene, visSub = HasVisibleCareerSubScene(fe, innerStack, careerHub)
        careerHub = fe.careerHub

        if hasSubScene then
            StatsPopupDismissUntil = os.clock() + 3.0
            DismissStatsErrorPopup(fe)
            if CareerSubSceneActive ~= true then
                CareerSubSceneActive = true
                CollapseCareerHub(careerHub)
                Log("Career sub-scene active -> collapsed CareerHub")
            elseif Core.IsValidObj(careerHub) and GetWidgetVisibility(careerHub) ~= VIS_COLLAPSED then
                CollapseCareerHub(careerHub)
            end

            if Core.IsValidObj(visSub) and GetClassNameSafe(visSub) == "WBP_S_Career_Stats_C" and not StatsMockActive then
                local statsData = EnsureStatsDataLoaded(false)
                if statsData ~= nil then
                    CareerStatsUI:ApplyToScene(visSub, statsData, Tracker.lastSavedRevision, false)
                end
            end
        else
            if os.clock() <= StatsPopupDismissUntil then
                DismissStatsErrorPopup(fe)
            end
            if CareerSubSceneActive ~= false then
                local wasSubScene = (CareerSubSceneActive == true)
                CareerSubSceneActive = false
                StatsMockActive = false
                CareerStatsUI:Invalidate()
                RestoreCareerHub(careerContainer, careerHub)
                if wasSubScene then
                    Log("Returned to CareerHub -> restored CareerHub visibility")
                elseif justActivated then
                    Log("Activated Career tab -> forced full visibility on CareerContainer & CareerHub")
                end
            elseif Core.IsValidObj(careerHub) then
                local vbox = Core.SafeGet(careerHub, "VerticalBox_0")
                local hubHidden = GetWidgetVisibility(careerHub) == VIS_COLLAPSED
                local boxHidden = Core.IsValidObj(vbox) and (GetWidgetOpacity(vbox) < 0.99 or GetWidgetVisibility(vbox) == VIS_COLLAPSED)
                if hubHidden or boxHidden then
                    RestoreCareerHub(careerContainer, careerHub)
                end
            end
        end
    elseif CareerSceneActive then
        local wasSubOpen = (CareerSubSceneActive == true)
        CareerSceneActive = false
        CareerSubSceneActive = nil
        StatsMockActive = false
        SetWarningDialogAudioMuted(false)
        CareerStatsUI:Invalidate()
        -- Pop/close any open sub-scenes (WBP_S_Career_Stats_C / WBP_S_Leaderboards_C) cleanly FIRST!
        if Core.IsValidObj(innerStack) then
            local subArr = Core.SafeGet(innerStack, "SortedScenes")
            if subArr then
                local hubAddr = Core.IsValidObj(fe.careerHub) and Core.GetAddressKey(fe.careerHub) or ""
                for _, sub in ipairs(Core.SnapshotTArray(subArr)) do
                    if Core.IsValidObj(sub) then
                        local isHub = (hubAddr ~= "" and Core.GetAddressKey(sub) == hubAddr)
                            or (GetClassNameSafe(sub) == "WBP_S_CareerHub_C")
                        if not isHub then
                            Core.SafeSet(sub, "NumPostBufferBlurLayers", 0)
                            Core.SafeSet(sub, "bRemoveStageDirectoryRequestOnOutroStarted", true)
                            Core.SafeCall(sub, "SetShouldAllowSceneToBeClosed", true)
                            Core.SafeCall(sub, "OnBreadcrumbBackButton")
                            Core.SafeCall(sub, "CloseScene")
                            Core.SafeCall(sub, "SkipTweens")
                            Core.SafeCall(sub, "HideScene")
                            Core.SafeCall(sub, "SetVisibility", VIS_COLLAPSED)
                            Core.SafeSet(sub, "Visibility", VIS_COLLAPSED)
                        end
                    end
                end
            end
        end
        Core.SafeSet(careerContainer, "NumPostBufferBlurLayers", 0)
        Core.SafeSet(careerContainer, "bRemoveStageDirectoryRequestOnOutroStarted", false)
        Core.SafeCall(careerContainer, "HideScene")
        Core.SafeCall(careerContainer, "SetVisibility", VIS_COLLAPSED)
        Core.SafeSet(careerContainer, "Visibility", VIS_COLLAPSED)

        local targetCls = "SBP_PlayTab_C"
        local nextNonCareerKey = "play"
        if activeNormalKey == "weapons" then
            targetCls = "WBP_S_WeaponsContainer_C"
            nextNonCareerKey = "weapons"
            TrySwitchMainMenuTab(mainMenu, "Weapons")
        elseif activeNormalKey == "locker" then
            targetCls = "WBP_S_LockerContainer_C"
            nextNonCareerKey = "locker"
            TrySwitchMainMenuTab(mainMenu, "Locker")
        else
            TrySwitchMainMenuTab(mainMenu, "Play")
        end
        if AutoLockerStageHopState == "idle" then
            PrevNonCareerNavKey = nextNonCareerKey
        end

        local targetSc = nil
        local scenesArr = Core.SafeGet(stack, "SortedScenes")
        if scenesArr then
            for _, sc in ipairs(Core.SnapshotTArray(scenesArr)) do
                if Core.IsValidObj(sc) and GetClassNameSafe(sc) == targetCls then
                    targetSc = sc
                    local restoreVis = SavedTabSceneVis[targetCls] or VIS_SELF_HIT_TEST_INV
                    Core.SafeCall(sc, "ShowScene")
                    Core.SafeCall(sc, "SetVisibility", restoreVis)
                    Core.SafeSet(sc, "Visibility", restoreVis)
                    Core.SafeCall(sc, "SetRenderOpacity", 1.0)
                end
            end
        end
        if activeNormalKey == "locker" and Core.IsValidObj(fe.lockerHome) then
            ForceSceneHierarchyVisible(fe.lockerHome)
        end
        if wasSubOpen and Core.IsValidObj(fe.playNavItem) and Core.IsValidObj(fe.lockerNavItem) then
            local hopMidNav, hopMidName, hopEndNav, hopEndName = nil, nil, nil, nil
            local hideDuringHop = { fe.lockerContainer, fe.lockerHome }
            local restoreVisibleAfter = {}
            if activeNormalKey == "locker" then
                hopMidNav, hopMidName = fe.playNavItem, "Play"
                hopEndNav, hopEndName = fe.lockerNavItem, "Locker"
                restoreVisibleAfter = { fe.lockerContainer, fe.lockerHome }
            elseif activeNormalKey == "play" or activeNormalKey == "" or activeNormalKey == nil then
                hopMidNav, hopMidName = fe.lockerNavItem, "Locker"
                hopEndNav, hopEndName = fe.playNavItem, "Play"
                hideDuringHop[#hideDuringHop + 1] = targetSc
                restoreVisibleAfter = { targetSc }
            elseif activeNormalKey == "weapons" and Core.IsValidObj(fe.weaponsNavItem) then
                hopMidNav, hopMidName = fe.playNavItem, "Play"
                hopEndNav, hopEndName = fe.weaponsNavItem, "Weapons"
                hideDuringHop[#hideDuringHop + 1] = targetSc
                restoreVisibleAfter = { targetSc }
            end
            if Core.IsValidObj(hopMidNav) and Core.IsValidObj(hopEndNav) then
                local mmRef = mainMenu
                CollapseLockerVisuals(fe)
                for _, w in ipairs(hideDuringHop) do
                    if Core.IsValidObj(w) then
                        Core.SafeCall(w, "SetRenderOpacity", 0.0)
                    end
                end
                TriggerClickSilent(hopMidNav)
                CollapseLockerVisuals(fe)
                PinNavTabVisual(hopMidNav, false)
                PinNavTabVisual(hopEndNav, true)
                TrySwitchMainMenuTab(mmRef, hopMidName)
                Core.DelayGameThread(20, function()
                    if not CareerSceneActive and Core.IsValidObj(hopEndNav) then
                        TriggerClickSilent(hopEndNav)
                        TrySwitchMainMenuTab(mmRef, hopEndName)
                        if hopEndName == "Locker" then
                            RestoreLockerVisuals(fe)
                        else
                            CollapseLockerVisuals(fe)
                        end
                        for _, w in ipairs(hideDuringHop) do
                            if Core.IsValidObj(w) then
                                local isTarget = Core.IsValidObj(targetSc) and Core.GetAddressKey(w) == Core.GetAddressKey(targetSc)
                                if not isTarget and hopEndName ~= "Locker" then
                                    Core.SafeCall(w, "HideScene")
                                    Core.SafeCall(w, "SetVisibility", VIS_COLLAPSED)
                                end
                                Core.SafeCall(w, "SetRenderOpacity", 1.0)
                            end
                        end
                        for _, w in ipairs(restoreVisibleAfter) do
                            if Core.IsValidObj(w) then
                                Core.SafeCall(w, "ShowScene")
                                ForceSceneHierarchyVisible(w)
                                Core.SafeCall(w, "SetRenderOpacity", 1.0)
                            end
                        end
                    end
                end)
            end
        end
        if activeNormalKey == "locker" then
            RestoreLockerVisuals(fe)
        end
        Log("Left Career tab -> restored '" .. tostring(targetCls) .. "' (wasSubOpen=" .. tostring(wasSubOpen) .. ")")
    end
end

local TAB_KEY_TO_SCENE_CLASS = {
    play = "SBP_PlayTab_C",
    weapons = "WBP_S_WeaponsContainer_C",
    locker = "WBP_S_LockerContainer_C",
}

local function IsTabContainerVisible(fe, key)
    if not fe then return false end
    local sc = nil
    if key == "play" then
        sc = fe.playTab
    elseif key == "weapons" then
        sc = fe.weaponsContainer
    elseif key == "locker" then
        sc = fe.lockerContainer
    end
    local wantCls = TAB_KEY_TO_SCENE_CLASS[key]
    if not Core.IsValidObj(sc) and wantCls and Core.IsValidObj(fe.mainMenu) then
        local stack = Core.SafeGet(fe.mainMenu, "SceneStackWidget")
        local arr = Core.IsValidObj(stack) and Core.SafeGet(stack, "SortedScenes") or nil
        if arr then
            for _, item in ipairs(Core.SnapshotTArray(arr)) do
                if Core.IsValidObj(item) and GetClassNameSafe(item) == wantCls then
                    sc = item
                    if key == "play" then fe.playTab = item
                    elseif key == "weapons" then fe.weaponsContainer = item
                    elseif key == "locker" then fe.lockerContainer = item end
                    break
                end
            end
        end
    end
    if not Core.IsValidObj(sc) then return false end
    local vis = GetWidgetVisibility(sc)
    return vis ~= VIS_COLLAPSED and vis ~= VIS_HIDDEN
end

local function GetCachedNavItems(mainMenu, force)
    if not force and type(CachedFE.navItemsCached) == "table" and #CachedFE.navItemsCached > 0 then
        local allValid = true
        for _, item in ipairs(CachedFE.navItemsCached) do
            if not Core.IsValidObj(item) then allValid = false; break end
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

local function GetNavItemRole(item, settingsLow, recycleSub, careerLow)
    local iAddr = Core.GetAddressKey(item)
    local cached = NavItemKeyCache[iAddr]
    if cached ~= nil then
        return cached
    end
    local txtBlock = Core.SafeGet(item, "TXT_TabName")
    local txt = Core.IsValidObj(txtBlock) and StripRichTextTags(ReadWidgetText(txtBlock)) or ""
    if #txt == 0 then
        local vm = Core.SafeGet(item, "DataContext")
        if Core.IsValidObj(vm) then
            txt = StripRichTextTags(Core.ToLuaString(Core.SafeGet(vm, "DisplayName")))
        end
    end
    local low = txt:lower()
    local role = ""
    if low == "play" or low == "weapons" or low == "locker" then
        role = low
    elseif #low > 0 and (low == settingsLow or low == recycleSub or low:find("battle pass", 1, true) or low:find("battlepass", 1, true)) then
        role = "settings"
    elseif #low > 0 and (low == "career" or low == careerLow) then
        role = "career"
    end
    if role ~= "" then
        NavItemKeyCache[iAddr] = role
    end
    return role
end

local function SyncMainMenuNavigation(fe, force)
    local mainMenu = fe.mainMenu
    if not Core.IsValidObj(mainMenu) then return 0 end
    local updated = 0

    if PatchMainMenuTabsOn(mainMenu, "LiveMainMenu", force) then
        updated = updated + 1
    end

    local settingsOpen, settingsSc, settingsStack = IsSettingsCurrentlyOpen(fe)
    SyncMainMenuSettingsOverlay(fe, settingsOpen, settingsSc)

    local items = GetCachedNavItems(mainMenu, force)
    local settingsNavItem = nil
    local careerNavItem = nil
    local navByKey = {}
    local refInactiveItem = nil
    local refActiveItem = nil
    local activeRealKey = nil

    local settingsLabel = Core.Trim(tostring(Config.settings_tab_label or "SETTINGS"))
    local settingsLow   = settingsLabel:lower()
    local careerLabel   = Core.Trim(tostring(Config.career_tab_label or "CAREER"))
    local careerLow     = careerLabel:lower()
    local recycleSub    = Core.Trim(tostring(Config.settings_recycle_tab_id or "Battlepass")):lower()

    if force then
        NavItemKeyCache = {}
    end

    -- Single cached lookup pass over nav items (zero FText/regex churn on idle ticks!)
    local isSettingsAct = false
    for _, item in ipairs(items) do
        local role = GetNavItemRole(item, settingsLow, recycleSub, careerLow)
        local isAct = (Core.SafeGet(item, "bIsActive") == true) or (Core.SafeGet(item, "Is Active") == true)

        if role == "play" or role == "weapons" or role == "locker" then
            navByKey[role] = item
            if role == "play" then fe.playNavItem = item end
            if role == "weapons" then fe.weaponsNavItem = item end
            if role == "locker" then fe.lockerNavItem = item end
            if isAct then
                refActiveItem = refActiveItem or item
                activeRealKey = role
                if not settingsOpen and not WasSettingsOpen then
                    LastActiveRealNavKey = role
                    if AutoLockerStageHopState == "idle" then
                        PrevNonCareerNavKey = role
                    end
                end
            else
                if not refInactiveItem or role == "weapons" then
                    refInactiveItem = item
                end
            end
        elseif role == "settings" and Config.enabled and Config.show_settings_tab then
            settingsNavItem = item
            isSettingsAct = isAct
        elseif role == "career" and Config.enabled and Config.show_career_tab then
            careerNavItem = item
            navByKey["career"] = item
            if isAct then
                activeRealKey = "career"
                if not settingsOpen and not WasSettingsOpen then
                    LastActiveRealNavKey = "career"
                end
            end
        end
    end

    if Core.IsValidObj(careerNavItem) then
        if UnlockNavigationItem(careerNavItem, careerLabel, "CareerTab", refInactiveItem, refActiveItem, false, force) then
            updated = updated + 1
        end
    end

    -- Handle Settings TopBar highlight & interactive switching (TopBar remains visible & clickable in MainMenu Settings!)
    local now = os.clock()
    local keepSettingsActive = Config.enabled and Config.show_settings_tab and Core.IsValidObj(settingsNavItem)
        and (settingsOpen or (isSettingsAct and (now - LastSettingsTriggerAt) < 0.75))

    if Core.IsValidObj(settingsNavItem) then
        if UnlockNavigationItem(settingsNavItem, settingsLabel, "SettingsTab", refInactiveItem, refActiveItem, not keepSettingsActive, force) then
            updated = updated + 1
        end
    end

    if Config.enabled and Config.show_settings_tab and Core.IsValidObj(settingsNavItem) then
        if settingsOpen then
            if not WasSettingsOpen then
                WasSettingsOpen = true
                if activeRealKey ~= nil then
                    SettingsUnderlyingNavKey = activeRealKey
                    TriggerClickSilent(settingsNavItem)
                    PinNavTabVisual(settingsNavItem, true, refInactiveItem, refActiveItem)
                    return updated
                end
                PinNavTabVisual(settingsNavItem, true, refInactiveItem, refActiveItem)
            elseif activeRealKey ~= nil then
                Log("TopBar '" .. tostring(activeRealKey) .. "' clicked while Settings open -> closing Settings")
                CloseSettingsScene(fe, settingsSc, settingsStack)
                settingsOpen = false
                WasSettingsOpen = false
                LastActiveRealNavKey = activeRealKey
                if AutoLockerStageHopState == "idle" and activeRealKey ~= "career" then
                    PrevNonCareerNavKey = activeRealKey
                end
                Core.SafeSet(settingsNavItem, "bIsActive", false)
                Core.SafeSet(settingsNavItem, "Is Active", false)
                PinNavTabVisual(settingsNavItem, false, refInactiveItem, refActiveItem)
                PinNavTabVisual(navByKey[activeRealKey], true, refInactiveItem, refActiveItem)

                if activeRealKey ~= "career" then
                    local mmRef = mainMenu
                    local targetKey = activeRealKey
                    local targetNav = navByKey[targetKey]
                    TrySwitchMainMenuTab(mmRef, targetKey)
                    Core.DelayGameThread(20, function()
                        if IsSettingsCurrentlyOpen(fe) or CareerSceneActive then return end
                        if not Core.IsValidObj(mmRef) then return end
                        TrySwitchMainMenuTab(mmRef, targetKey)
                        if not IsTabContainerVisible(fe, targetKey) and Core.IsValidObj(targetNav) then
                            local fallbackKey = (targetKey == "play") and "weapons" or "play"
                            local bounceKey = (SettingsUnderlyingNavKey ~= targetKey and SettingsUnderlyingNavKey) or fallbackKey
                            local bounceNav = navByKey[bounceKey] or navByKey[fallbackKey]
                            if Core.IsValidObj(bounceNav) and Core.GetAddressKey(bounceNav) ~= Core.GetAddressKey(targetNav) then
                                TriggerClickSilent(bounceNav)
                                PinNavTabVisual(bounceNav, false, refInactiveItem, refActiveItem)
                            end
                            TriggerClickSilent(targetNav)
                            TrySwitchMainMenuTab(mmRef, targetKey)
                        end
                        PinNavTabVisual(targetNav, true, refInactiveItem, refActiveItem)
                        if targetKey == "locker" then
                            RestoreLockerVisuals(fe)
                            if Core.IsValidObj(fe.lockerHome) then
                                ForceSceneHierarchyVisible(fe.lockerHome)
                            end
                        end
                    end)
                end
            elseif not isSettingsAct then
                PinNavTabVisual(settingsNavItem, true, refInactiveItem, refActiveItem)
            end
        elseif WasSettingsOpen then
            WasSettingsOpen = false
            Core.SafeSet(settingsNavItem, "bIsActive", false)
            Core.SafeSet(settingsNavItem, "Is Active", false)
            PinNavTabVisual(settingsNavItem, false, refInactiveItem, refActiveItem)
            if activeRealKey == nil then
                local restoreKey = SettingsUnderlyingNavKey or "play"
                local restoreNav = navByKey[restoreKey] or navByKey["play"]
                if Core.IsValidObj(restoreNav) and Core.GetAddressKey(restoreNav) ~= Core.GetAddressKey(settingsNavItem) then
                    TriggerClickSilent(restoreNav)
                    TrySwitchMainMenuTab(mainMenu, restoreKey)
                    PinNavTabVisual(restoreNav, true, refInactiveItem, refActiveItem)
                    if restoreKey == "career" then
                        activeRealKey = "career"
                    end
                end
            end
        elseif isSettingsAct then
            if (now - LastSettingsTriggerAt) >= 0.60 then
                SettingsUnderlyingNavKey = activeRealKey or LastActiveRealNavKey or "play"
                LastSettingsTriggerAt = now
                PinNavTabVisual(settingsNavItem, true, refInactiveItem, refActiveItem)
                Log("TopBar SETTINGS tab clicked -> opening Settings...")
                if not TryOpenSettingsMenu(mainMenu) then
                    local restoreNav = navByKey[SettingsUnderlyingNavKey or LastActiveRealNavKey] or navByKey["play"]
                    if Core.IsValidObj(restoreNav) and Core.GetAddressKey(restoreNav) ~= Core.GetAddressKey(settingsNavItem) then
                        TriggerClickSilent(restoreNav)
                    end
                    Core.SafeSet(settingsNavItem, "bIsActive", false)
                    Core.SafeSet(settingsNavItem, "Is Active", false)
                    PinNavTabVisual(settingsNavItem, false, refInactiveItem, refActiveItem)
                end
            end
        end
    end

    -- Handle Career tab scene visibility & seamless Locker stage hop when arriving from Play/Weapons
    if Config.enabled and Config.show_career_tab and Core.IsValidObj(careerNavItem) then
        if AutoLockerStageHopState == "hopping_to_locker" then
            CollapseLockerVisuals(fe)
            PinNavTabVisual(navByKey["locker"], false, refInactiveItem, refActiveItem)
            PinNavTabVisual(careerNavItem, true, refInactiveItem, refActiveItem)
            SyncCareerSceneStack(fe, true, LastActiveRealNavKey)
            return updated
        end

        local wantCareer = (not settingsOpen) and (
            (Core.SafeGet(careerNavItem, "bIsActive") == true)
            or (Core.SafeGet(careerNavItem, "Is Active") == true)
            or (activeRealKey == "career")
        )

        if wantCareer and not CareerSceneActive and AutoLockerStageHopState == "idle"
            and PrevNonCareerNavKey ~= "locker" and Core.IsValidObj(navByKey["locker"])
        then
            AutoLockerStageHopState = "hopping_to_locker"
            Log("Entering Career from '" .. tostring(PrevNonCareerNavKey) .. "' -> activating Locker stage quietly (no flash)...")
            TriggerClickSilent(navByKey["locker"])
            CollapseLockerVisuals(fe)
            PinNavTabVisual(navByKey["locker"], false, refInactiveItem, refActiveItem)
            PinNavTabVisual(careerNavItem, true, refInactiveItem, refActiveItem)
            SyncCareerSceneStack(fe, true, LastActiveRealNavKey)
            Core.DelayGameThread(1, function()
                if AutoLockerStageHopState ~= "hopping_to_locker" then return end
                CollapseLockerVisuals(fe)
                PinNavTabVisual(navByKey["locker"], false, refInactiveItem, refActiveItem)
                PinNavTabVisual(careerNavItem, true, refInactiveItem, refActiveItem)
            end)
            Core.DelayGameThread(20, function()
                if AutoLockerStageHopState ~= "hopping_to_locker" then return end
                AutoLockerStageHopState = "returning_to_career"
                PrevNonCareerNavKey = "locker"
                if Core.IsValidObj(careerNavItem) then
                    TriggerClickSilent(careerNavItem)
                end
                CollapseLockerVisuals(fe)
                PinNavTabVisual(navByKey["locker"], false, refInactiveItem, refActiveItem)
                PinNavTabVisual(careerNavItem, true, refInactiveItem, refActiveItem)
                StyledCareerHubRev = {}
                CareerSubSceneActive = nil
                pcall(ApplyAll, "locker_hop_return", false)
                Core.DelayGameThread(1, function()
                    if CareerSceneActive and CareerSubSceneActive ~= true and Core.IsValidObj(fe.careerHub) then
                        RestoreCareerHub(fe.careerContainer, fe.careerHub)
                    end
                end)
            end)
            return updated
        end

        if wantCareer and AutoLockerStageHopState == "returning_to_career" then
            AutoLockerStageHopState = "idle"
        end
        SyncCareerSceneStack(fe, wantCareer, LastActiveRealNavKey)
    end

    return updated
end

--------------------------------------------------------------------------------
-- 7. Master Poll (Ultra-light O(1) ~0.005ms!)
--------------------------------------------------------------------------------

local EnsureMainMenuEventHooks = nil

local function ApplyAllBody(reason, force, preResolvedFe)
    if not Config.enabled and not force then
        return 0
    end
    ApplyAllTemplates(force)

    local fe = (not force and preResolvedFe ~= nil) and preResolvedFe or GetFrontEndContext(force == true, false)
    if not fe then
        return 0
    end

    local updated = 0

    if Core.IsValidObj(fe.home) then
        for _, target in ipairs(HOME_TARGETS) do
            local child = Core.SafeGet(fe.home, target.home_prop)
            if Core.IsValidObj(child) then
                local k = Core.GetAddressKey(child) .. ":" .. target.id
                if SetWidgetHidden(child, k, target.label, ShouldHideConfig(target.config_key), target.default_vis, force) then
                    updated = updated + 1
                end
            end
        end
        updated = updated + ApplyPartyXpCleanup(fe.home, force)
    end

    if Core.IsValidObj(fe.mainMenu) then
        if EnsureMainMenuEventHooks then EnsureMainMenuEventHooks() end
        ApplyCareerLockerStage(fe, false)
        if CareerSceneActive or os.clock() <= StatsPopupDismissUntil then
            DismissStatsErrorPopup(fe)
        end
        updated = updated + ApplyQuickAccessBar(fe.mainMenu, force)
        updated = updated + SyncMainMenuNavigation(fe, force)
    end

    if Core.IsValidObj(fe.careerHub) and CareerSubSceneActive ~= true then
        updated = updated + ApplyCareerHubTiles(fe.careerHub, force)
    end

    return updated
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
    if CachedFE.rootAddr == "" or InApplyAll or HookWakeScheduled then return end
    HookWakeScheduled = true
    Core.DelayGameThread(1, function()
        HookWakeScheduled = false
        if CachedFE.rootAddr ~= "" then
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

--------------------------------------------------------------------------------
-- 8. Diagnostics (`!inspect ui` / `betterui_inspect`)
--------------------------------------------------------------------------------

local function LoadConfig()
    Config = Core.LoadJsonConfig(MOD_DIR .. "config.json", DEFAULT_CONFIG, Log)
    local migrated = false
    for _, legacyKey in ipairs({
        "reload_hotkey", "inspect_colors_hotkey", "chat_command_prefix",
        "theme_enabled", "active_theme", "lab_dark_mode",
    }) do
        if Config[legacyKey] ~= nil then
            Config[legacyKey] = nil
            migrated = true
        end
    end
    if migrated then
        Core.WriteJsonFile(MOD_DIR .. "config.json", Config)
        Log("Removed legacy hotkey/prefix/theme keys from BetterUI/config.json (themes moved to CustomThemes).")
    end
    ConfigRev = ConfigRev + 1
    LastTemplatesAppliedRev = -1
    if CareerStatsUI then
        CareerStatsUI.thirdCategory = (Config.career_stats_third_tab == "royale") and "royale" or "takedown"
        CareerStatsUI:Invalidate()
    end
end

local function SaveConfig()
    local ok, err = Core.WriteJsonFile(MOD_DIR .. "config.json", Config)
    if not ok then
        Log("WARNING: Could not save config.json: " .. tostring(err))
    end
    return ok
end

local function FindLiveCareerStatsScene(fe)
    if not fe then fe = GetFrontEndContext(false, false) end
    if not fe or not Core.IsValidObj(fe.careerContainer) then return nil end
    local innerStack = Core.IsValidObj(fe.careerInnerStack) and fe.careerInnerStack
        or Core.SafeGet(fe.careerContainer, "SceneStackWidget")
    if not Core.IsValidObj(innerStack) then return nil end
    local subArr = Core.SafeGet(innerStack, "SortedScenes")
    if not subArr then return nil end
    for _, sc in ipairs(Core.SnapshotTArray(subArr)) do
        if Core.IsValidObj(sc) and GetClassNameSafe(sc) == "WBP_S_Career_Stats_C" then
            return sc
        end
    end
    return nil
end

local function InspectStatsScene(statsW)
    if not Core.IsValidObj(statsW) then
        Log("  [StatsInspect] No WBP_S_Career_Stats_C instance found (open Career -> MyStats first!).")
        return
    end
    Log("  --- CareerStats Deep Inspect: " .. Core.GetObjFullName(statsW) .. " ---")
    Log(string.format("    vis=%s | op=%s | Overlay_Populated vis=%s | Overlay_WaitingForScores vis=%s",
        tostring(GetWidgetVisibility(statsW)),
        tostring(GetWidgetOpacity(statsW)),
        tostring(GetWidgetVisibility(Core.SafeGet(statsW, "Overlay_Populated"))),
        tostring(GetWidgetVisibility(Core.SafeGet(statsW, "Overlay_WaitingForScores")))))

    local fnNames = {
        "Populate Test Data", "Update Stat Rows", "Update Radials",
        "Update Average Scores", "Update Time Played", "Update All Filters",
        "Update Game Filters", "Update Filter Dropdown Options", "Init Filter Dropdowns",
        "Update Season Featured Stats", "Update Season Peak Rank", "Resize DEB Bar Graphs",
        "BP_RefreshWidget", "OnFiltersUpdated", "OnRecentMatchSPMUpdated",
    }
    for _, fn in ipairs(fnNames) do
        local found, cnt, firstT, plist = GetFunctionSignature(statsW, fn)
        Log(string.format("    Sig %-32s: found=%s params=%d first=%s (%s)",
            fn, tostring(found), cnt, tostring(firstT), table.concat(plist or {}, ", ")))
    end

    for _, debName in ipairs({ "DEB_CareerCategories", "DEB_GameFilters", "DEB_StatRows", "DEB_BarGraphs" }) do
        local deb = Core.SafeGet(statsW, debName)
        local entries = GetDynamicEntryBoxWidgets(deb)
        Log(string.format("    %-22s: valid=%s activeEntries=%d", debName, tostring(Core.IsValidObj(deb)), #entries))
    end

    for _, radName in ipairs({ "RadialStat1", "RadialStat2" }) do
        local rad = Core.SafeGet(statsW, radName)
        if Core.IsValidObj(rad) then
            local pTxt = Core.SafeGet(rad, "TXT_PrimaryValue")
            local sTxt = Core.SafeGet(rad, "TXT_SecondaryValue")
            local stTxt = Core.SafeGet(rad, "TXT_SubTopValue")
            local sbTxt = Core.SafeGet(rad, "TXT_SubBotValue")
            Log(string.format("    %-12s: Top='%s' (%.3f) | Bot='%s' (%.3f) | hasSub=%s | TXT=(%s / %s / %s / %s)",
                radName,
                Core.ToLuaString(Core.SafeGet(rad, "TopValueName")),
                tonumber(Core.SafeGet(rad, "TopValue")) or -1,
                Core.ToLuaString(Core.SafeGet(rad, "BotValueName")),
                tonumber(Core.SafeGet(rad, "BotValue")) or -1,
                tostring(Core.SafeGet(rad, "hasSubRadial")),
                ReadWidgetText(pTxt), ReadWidgetText(sTxt), ReadWidgetText(stTxt), ReadWidgetText(sbTxt)))
            if radName == "RadialStat1" then
                Log("      Radial funcs: " .. table.concat(ListClassFunctions(rad, 15), ", "))
            end
        end
    end

    local swAvg = Core.SafeGet(statsW, "Switcher_AverageScores")
    local okSwIdx, swAvgIdx = Core.SafeCall(swAvg, "GetActiveWidgetIndex")
    local okSwCnt, swAvgCnt = Core.SafeCall(swAvg, "GetChildrenCount")
    Log(string.format("    Switcher_AverageScores: valid=%s idx=%s children=%s | TXT_AvgScore='%s'",
        tostring(Core.IsValidObj(swAvg)),
        okSwIdx and tostring(swAvgIdx) or "?",
        okSwCnt and tostring(swAvgCnt) or "?",
        ReadWidgetText(Core.SafeGet(statsW, "TXT_AvgScore"))))

    local vm = Core.SafeGet(statsW, "DataContext")
    Log("    DataContext (StatisticsPageVM): " .. Core.GetObjFullName(vm))
    if Core.IsValidObj(vm) then
        local catTag = Core.SafeGet(vm, "SelectedLayoutCategoryTag")
        Log(string.format("      SelectedCat=%s | bRecentSPMReady=%s | SelSeason=%s SelMode=%s SelRanked=%s",
            tostring(catTag and Core.ToLuaString(Core.SafeGet(catTag, "TagName")) or "?"),
            tostring(Core.SafeGet(vm, "bRecentMatchScoresReady")),
            tostring(Core.SafeGet(vm, "SelectedSeasonIndex")),
            tostring(Core.SafeGet(vm, "SelectedModeIndex")),
            tostring(Core.SafeGet(vm, "SelectedRankedIndex"))))

        local rowVMs = Core.SafeGet(vm, "RowVMs")
        local rows = rowVMs and Core.SnapshotTArray(rowVMs) or {}
        Log("      RowVMs count = " .. tostring(#rows))
        for rIdx, rowVM in ipairs(rows) do
            local grpArr = Core.IsValidObj(rowVM) and Core.SafeGet(rowVM, "GroupVMs") or nil
            local groups = grpArr and Core.SnapshotTArray(grpArr) or {}
            for gIdx, grpVM in ipairs(groups) do
                if Core.IsValidObj(grpVM) then
                    local gName = Core.ToLuaString(Core.SafeGet(grpVM, "GroupName"))
                    local entArr = Core.SafeGet(grpVM, "EntryVMs")
                    local ents = entArr and Core.SnapshotTArray(entArr) or {}
                    local pairsStr = {}
                    for _, entVM in ipairs(ents) do
                        local st = Core.IsValidObj(entVM) and Core.SafeGet(entVM, "StatEntry") or nil
                        if st ~= nil then
                            pairsStr[#pairsStr + 1] = string.format("%s=%s%s",
                                Core.ToLuaString(Core.SafeGet(st, "StatName")),
                                tostring(Core.SafeGet(st, "StatValue")),
                                (Core.SafeGet(st, "bIsPercent") == true or Core.SafeGet(st, "bIsPercent") == 1) and "%" or "")
                        end
                    end
                    Log(string.format("        Row[%d].Group[%d] '%s' (%d): %s",
                        rIdx, gIdx, gName, #ents, table.concat(pairsStr, ", ")))
                end
            end
        end

        local spmArr = Core.SafeGet(vm, "RecentMatchScoresPerMinute")
        local spm = spmArr and Core.SnapshotTArray(spmArr) or {}
        local spmStrs = {}
        for _, v in ipairs(spm) do spmStrs[#spmStrs + 1] = tostring(v) end
        Log("      RecentMatchScoresPerMinute (" .. tostring(#spm) .. "): " .. table.concat(spmStrs, ", "))

        local featArr = Core.SafeGet(vm, "SeasonFeaturedStatVMs")
        local feats = featArr and Core.SnapshotTArray(featArr) or {}
        Log("      SeasonFeaturedStatVMs count = " .. tostring(#feats))
        for fIdx, fVM in ipairs(feats) do
            if Core.IsValidObj(fVM) then
                local pe = Core.SafeGet(fVM, "PrimaryStatEntry")
                local pStr = pe and string.format("%s=%s", Core.ToLuaString(Core.SafeGet(pe, "StatName")), tostring(Core.SafeGet(pe, "StatValue"))) or "?"
                local secArr = Core.SafeGet(fVM, "SecondaryStatEntries")
                local secs = secArr and Core.SnapshotTArray(secArr) or {}
                local secStrs = {}
                for _, se in ipairs(secs) do
                    secStrs[#secStrs + 1] = string.format("%s=%s", Core.ToLuaString(Core.SafeGet(se, "StatName")), tostring(Core.SafeGet(se, "StatValue")))
                end
                Log(string.format("        Featured[%d]: Primary=(%s) | Secondary=[%s]", fIdx, pStr, table.concat(secStrs, ", ")))
            end
        end
    end
end

local function InspectMatchPlayerStats()
    Log("================ BetterUI Match/PlayerState Stats Inspect ================")
    local pc = Core.GetLocalPlayerController(false, Log)
    if not Core.IsValidObj(pc) then
        Log("  LocalPlayerController: <invalid>")
        return
    end
    local ps = Core.SafeGet(pc, "PlayerState")
    Log("  LocalPC: " .. Core.GetObjFullName(pc))
    Log("  LocalPS: " .. Core.GetObjFullName(ps))
    if Core.IsValidObj(ps) then
        Log(string.format("  PlayerName='%s' | Score=%s | bIsABot=%s",
            Core.GetPlayerNameSafe(ps),
            tostring(Core.SafeGet(ps, "Score")),
            tostring(Core.SafeGet(ps, "bIsABot"))))
        local teamId = Core.SafeGet(ps, "TeamID")
        if teamId ~= nil then
            Log("  TeamID = " .. tostring(Core.SafeGet(teamId, "TeamID")))
        end
        local rsc = Core.SafeGet(ps, "ReplicatedStatsContainer")
        local itemsArr = rsc and Core.SafeGet(rsc, "Items") or nil
        local items = itemsArr and Core.SnapshotTArray(itemsArr) or {}
        Log("  ReplicatedStatsContainer.Items count = " .. tostring(#items))
        for i, entry in ipairs(items) do
            local tag = Core.SafeGet(entry, "ID")
            local tagName = tag and Core.ToLuaString(Core.SafeGet(tag, "TagName")) or "?"
            local val = Core.SafeGet(entry, "Value")
            Log(string.format("    Stat[%02d] %-45s = %s", i, tostring(tagName), tostring(val)))
        end

        local okComps, comps = Core.SafeCall(ps, "K2_GetComponentsByClass", StaticFindObject("/Script/Engine.ActorComponent"))
        if okComps and comps ~= nil then
            local compList = Core.SnapshotTArray(comps)
            local cNames = {}
            for _, c in ipairs(compList) do
                if Core.IsValidObj(c) then
                    cNames[#cNames + 1] = GetClassNameSafe(c)
                end
            end
            Log("  LocalPS Components (" .. tostring(#cNames) .. "): " .. table.concat(cNames, ", "))
        end
    end

    local gs = nil
    local okLib, gsLib = pcall(StaticFindObject, "/Script/Engine.Default__GameplayStatics")
    if okLib and Core.IsValidObj(gsLib) then
        local okG, fg = Core.SafeCall(gsLib, "GetGameState", pc)
        if okG and Core.IsValidObj(fg) then gs = fg end
    end
    if not Core.IsValidObj(gs) then
        local okW, world = Core.SafeCall(pc, "GetWorld")
        gs = (okW and Core.IsValidObj(world)) and Core.SafeGet(world, "GameState") or nil
    end
    Log("  GameState: " .. Core.GetObjFullName(gs))
    if Core.IsValidObj(gs) then
        local gv = Core.SafeGet(gs, "GameVariant")
        local md = Core.SafeGet(gs, "MapData")
        Log(string.format("  GameVariant=%s | MapData=%s | RoundStartTime=%s",
            Core.GetObjFullName(gv), Core.GetObjFullName(md), tostring(Core.SafeGet(gs, "RoundStartTime"))))
        local oc = Core.SafeGet(gs, "RoundOutcomes")
        local outcomes = oc and Core.SafeGet(oc, "Outcomes") or nil
        local outSnap = outcomes and Core.SnapshotTArray(outcomes) or {}
        Log("  RoundOutcomes.Outcomes count = " .. tostring(#outSnap))
        local pa = Core.SafeGet(gs, "PlayerArray")
        local pSnap = pa and Core.SnapshotTArray(pa) or {}
        Log("  PlayerArray count = " .. tostring(#pSnap))
    end

    -- Inspect in-match HUD & ViewModels (one-shot user command!)
    local hud = Core.SafeGet(pc, "MyHUD")
    local sm = Core.IsValidObj(hud) and Core.SafeGet(hud, "SceneManager") or nil
    local root = Core.IsValidObj(sm) and Core.SafeGet(sm, "SceneRoot") or nil
    Log("  InMatch HUD=" .. GetClassNameSafe(hud) .. " | SceneRoot=" .. GetClassNameSafe(root))
    if Core.IsValidObj(root) then
        local sceneNames = {}
        local layersArr = Core.SafeGet(root, "SortedSceneLayers")
        if layersArr then
            for _, layer in ipairs(Core.SnapshotTArray(layersArr)) do
                local stacksArr = Core.IsValidObj(layer) and Core.SafeGet(layer, "SortedSceneStacks") or nil
                if stacksArr then
                    for _, st in ipairs(Core.SnapshotTArray(stacksArr)) do
                        local scArr = Core.IsValidObj(st) and Core.SafeGet(st, "SortedScenes") or nil
                        if scArr then
                            for _, sc in ipairs(Core.SnapshotTArray(scArr)) do
                                if Core.IsValidObj(sc) then
                                    sceneNames[#sceneNames + 1] = GetClassNameSafe(sc)
                                end
                            end
                        end
                    end
                end
            end
        end
        Log("  InMatch Root Scenes (" .. tostring(#sceneNames) .. "): " .. table.concat(sceneNames, ", "))
    end

    for _, vmCls in ipairs({
        "PortalWarsUIMatchStatusViewModel",
        "PortalWarsUIScoresViewModel",
        "PortalWarsUIGameKillFeedViewModel",
        "PortalWarsUIPlayerKillFeedViewModel",
        "PortalWarsUIMedalsWidget",
        "PortalWarsUIGameKillFeedHUDWidget",
        "PortalWarsUIPlayerKillFeedHUDWidget",
    }) do
        local obj = Core.FindFirstNonDefaultOf(vmCls)
        if Core.IsValidObj(obj) then
            local extra = ""
            if vmCls == "PortalWarsUIMatchStatusViewModel" then
                local lt = Core.SafeGet(obj, "LocalPlayerTeamVM")
                local lp = Core.IsValidObj(lt) and Core.SafeGet(lt, "LocalPlayerVM") or nil
                local ig = Core.IsValidObj(lp) and Core.SafeGet(lp, "InGameStatsVM") or nil
                local sbArr = Core.IsValidObj(ig) and Core.SafeGet(ig, "ScoreboardStats") or nil
                local sb = sbArr and Core.SnapshotTArray(sbArr) or {}
                local sbStr = {}
                for _, t in ipairs(sb) do sbStr[#sbStr + 1] = Core.ToLuaString(t) end
                extra = string.format(" | Score=%s KA=%s Stats=[%s]",
                    tostring(Core.SafeGet(ig, "Score")),
                    tostring(Core.SafeGet(ig, "KillPlusAssistCount")),
                    table.concat(sbStr, ", "))
            elseif vmCls == "PortalWarsUIGameKillFeedHUDWidget" or vmCls == "PortalWarsUIPlayerKillFeedHUDWidget" then
                local lv = Core.SafeGet(obj, "GameKillFeedEntries") or Core.SafeGet(obj, "PlayerKillFeedEntries")
                local okItems, listItems = Core.SafeCall(lv, "GetListItems")
                local snap = (okItems and listItems) and Core.SnapshotTArray(listItems) or {}
                extra = " | listItems=" .. tostring(#snap)
            end
            Log("  Found " .. vmCls .. ": " .. Core.GetObjFullName(obj) .. extra)
        else
            Log("  Found " .. vmCls .. ": <none>")
        end
    end

    local live = Tracker:GetLiveMatchSummary()
    if live then
        Log(string.format("  [LiveTracker] mode=%s map=%s cat=%s excl=%s flushed=%s dur=%ds",
            tostring(live.mode), tostring(live.map), tostring(live.category),
            tostring(live.is_excluded), tostring(live.flushed), live.duration_sec))
        Log(string.format("    K/D/A=%d/%d/%d (KA=%d) DMG=%d Score=%d HS=%d Streaks=%d Kickoffs=%d",
            live.kills, live.deaths, live.assists, live.kills_and_assists,
            live.damage, live.score, live.headshot_kills, live.killstreaks, live.kickoffs))
        Log(string.format("    Payback=%d Shutdown=%d Multi=[2x:%d 3x:%d 4x:%d] Flank=%d Portal=%d",
            live.paybacks, live.shutdowns, live.multikill_double, live.multikill_triple,
            live.multikill_four_gone, live.flank_kills, live.portal_kills))
    else
        Log("  [LiveTracker] No active match currently tracked (FrontEnd / not yet spawned).")
    end

    local saved = EnsureStatsDataLoaded(true)
    if saved and saved.totals and saved.totals.overall then
        local o = saved.totals.overall
        local ar = (saved.totals.by_category and saved.totals.by_category.arena) or {}
        local br = (saved.totals.by_category and saved.totals.by_category.royale) or {}
        Log(string.format("  [local_stats.json] Overall: matches=%d W=%d L=%d K/D/A=%d/%d/%d DMG=%d Time=%ds | Arena=%d Royale=%d Recent=%d",
            o.matches_played or 0, o.wins or 0, o.losses or 0,
            o.kills or 0, o.deaths or 0, o.assists or 0,
            o.damage or 0, o.time_played_seconds or 0,
            ar.matches_played or 0, br.matches_played or 0,
            #(saved.recent_matches or {})))
    end
    Log("================ End Match/PlayerState Stats Inspect ================")
end

local function RunStatsMockPoC()
    Log("================ BetterUI Stats Mock PoC ================")
    local fe = GetFrontEndContext(false, false)
    local statsW = FindLiveCareerStatsScene(fe)
    if not Core.IsValidObj(statsW) then
        Log("  ERROR: WBP_S_Career_Stats_C not found. Open CAREER -> MY STATS first!")
        return
    end

    local vm = Core.SafeGet(statsW, "DataContext")
    if Core.IsValidObj(vm) then
        local sampleByStatName = {
            ["Kills"] = 142,
            ["Assists"] = 48,
            ["Deaths"] = 95,
            ["Wins"] = 12,
            ["Killstreaks"] = 7,
            ["Kickoffs"] = 9,
            ["Headshot Kills"] = 34,
            ["Paybacks"] = 11,
            ["Shutdowns"] = 5,
            ["Damage (AVG)"] = 1840,
            ["Double"] = 18,
            ["Triple"] = 4,
            ["Four-Gone!"] = 1,
            ["Flank Kills"] = 22,
            ["Kills Through"] = 15,
            ["Portal Kills"] = 6,
        }

        local rowVMs = Core.SafeGet(vm, "RowVMs")
        local rows = rowVMs and Core.SnapshotTArray(rowVMs) or {}
        for _, rowVM in ipairs(rows) do
            local grpArr = Core.IsValidObj(rowVM) and Core.SafeGet(rowVM, "GroupVMs") or nil
            local groups = grpArr and Core.SnapshotTArray(grpArr) or {}
            for _, grpVM in ipairs(groups) do
                local entArr = Core.IsValidObj(grpVM) and Core.SafeGet(grpVM, "EntryVMs") or nil
                local ents = entArr and Core.SnapshotTArray(entArr) or {}
                for _, entVM in ipairs(ents) do
                    local st = Core.IsValidObj(entVM) and Core.SafeGet(entVM, "StatEntry") or nil
                    if st ~= nil then
                        local sName = Core.ToLuaString(Core.SafeGet(st, "StatName"))
                        local mockVal = sampleByStatName[sName]
                        if mockVal ~= nil then
                            Core.SafeSet(st, "StatValue", mockVal)
                        end
                    end
                end
            end
        end

        -- Try refreshing DEB_StatRows widgets directly too
        local debRows = Core.SafeGet(statsW, "DEB_StatRows")
        for _, rowW in ipairs(GetDynamicEntryBoxWidgets(debRows)) do
            local debGroups = Core.SafeGet(rowW, "DEB_StatEntryGroups")
            for _, grpW in ipairs(GetDynamicEntryBoxWidgets(debGroups)) do
                local debEntries = Core.SafeGet(grpW, "DEB_StatEntries")
                for _, entW in ipairs(GetDynamicEntryBoxWidgets(debEntries)) do
                    local txtName = Core.SafeGet(entW, "TXT_StatName")
                    local txtVal = Core.SafeGet(entW, "TXT_StatValue")
                    local sName = Core.IsValidObj(txtName) and StripRichTextTags(ReadWidgetText(txtName)) or ""
                    local mockVal = sampleByStatName[sName]
                    if mockVal ~= nil then
                        Core.SafeSet(entW, "StatValue", mockVal)
                        if Core.IsValidObj(txtVal) then
                            Core.SafeCall(txtVal, "SetText", Core.MakeFText(tostring(mockVal)))
                        end
                    end
                end
            end
        end

        -- Update SeasonFeaturedStatVMs + Radials (KD / KDA + Matches / Win Rate)
        local featArr = Core.SafeGet(vm, "SeasonFeaturedStatVMs")
        local feats = featArr and Core.SnapshotTArray(featArr) or {}
        if Core.IsValidObj(feats[1]) then
            pcall(function()
                feats[1].PrimaryStatEntry.StatValue = 2.00
                local secs = Core.SnapshotTArray(feats[1].SecondaryStatEntries)
                if secs[1] then secs[1].StatValue = 1.49 end
            end)
        end
        if Core.IsValidObj(feats[2]) then
            pcall(function()
                feats[2].PrimaryStatEntry.StatValue = 20
                local secs = Core.SnapshotTArray(feats[2].SecondaryStatEntries)
                if secs[1] then secs[1].StatValue = 60 end
                if secs[2] then secs[2].StatValue = 40 end
            end)
        end
        local rad1 = Core.SafeGet(statsW, "RadialStat1")
        if Core.IsValidObj(rad1) then
            Core.SafeSet(rad1, "TopValue", 2.0)
            Core.SafeSet(rad1, "BotValue", 1.49)
            Core.SafeCall(Core.SafeGet(rad1, "TXT_PrimaryValue"), "SetText", Core.MakeFText("2.00"))
            Core.SafeCall(Core.SafeGet(rad1, "TXT_SecondaryValue"), "SetText", Core.MakeFText("1.49"))
        end
        local rad2 = Core.SafeGet(statsW, "RadialStat2")
        if Core.IsValidObj(rad2) then
            Core.SafeSet(rad2, "TopValue", 20.0)
            Core.SafeSet(rad2, "BotValue", 0.60)
            Core.SafeCall(Core.SafeGet(rad2, "TXT_PrimaryValue"), "SetText", Core.MakeFText("20"))
            Core.SafeCall(Core.SafeGet(rad2, "TXT_SubTopValue"), "SetText", Core.MakeFText("60%"))
            Core.SafeCall(Core.SafeGet(rad2, "TXT_SubBotValue"), "SetText", Core.MakeFText("40%"))
        end
        -- Update Radial visual rings too via WBP_RadialProgress_Stats_C functions
        if Core.IsValidObj(rad1) then
            Core.SafeCall(rad1, "Update Radial Values")
            Core.SafeCall(rad1, "Update Radial Design")
        end
        if Core.IsValidObj(rad2) then
            Core.SafeCall(rad2, "Update Radial Values")
            Core.SafeCall(rad2, "Update Radial Design")
        end
        Core.SafeCall(statsW, "Update Radials")

        -- Update Time Played
        local tpTimer = Core.SafeGet(statsW, "TimePlayedTimer")
        local tpTxt = Core.IsValidObj(tpTimer) and Core.SafeGet(tpTimer, "TXT_Time") or nil
        if Core.IsValidObj(tpTxt) then
            Core.SafeCall(tpTxt, "SetText", Core.MakeFText("02:15:40"))
        end

        -- Update Recent Match SPM Bar Graph (Blueprint UFunction takes 2 params: StatsPageVM, AvgSPMOverride)
        local spmSample = { 310.0, 420.0, 285.0, 510.0, 390.0, 465.0, 340.0, 550.0 }
        local okSetSpm, errSetSpm = Core.SafeSet(vm, "RecentMatchScoresPerMinute", spmSample)
        Core.SafeSet(vm, "bRecentMatchScoresReady", true)
        Log("  RecentMatchScoresPerMinute SafeSet ok=" .. tostring(okSetSpm) .. (errSetSpm and (" err=" .. tostring(errSetSpm)) or ""))
        local okAvg, errAvg = Core.SafeCall(statsW, "Update Average Scores", vm, spmSample)
        Log("  Update Average Scores(2-arg) ok=" .. tostring(okAvg) .. (errAvg and (" err=" .. tostring(errAvg)) or ""))
        local swAvg = Core.SafeGet(statsW, "Switcher_AverageScores")
        if Core.IsValidObj(swAvg) then
            Core.SafeCall(swAvg, "SetActiveWidgetIndex", 1)
        end
    end

    local ovWait = Core.SafeGet(statsW, "Overlay_WaitingForScores")
    local ovPop  = Core.SafeGet(statsW, "Overlay_Populated")
    if Core.IsValidObj(ovWait) then Core.SafeCall(ovWait, "SetVisibility", VIS_COLLAPSED) end
    if Core.IsValidObj(ovPop) then Core.SafeCall(ovPop, "SetVisibility", VIS_SELF_HIT_TEST_INV) end

    InspectStatsScene(statsW)
    Log("================ End Stats Mock PoC ================")
end

local function RunStatsTestPoC()
    Log("================ BetterUI Stats Populate Test Data PoC ================")
    local fe = GetFrontEndContext(false, false)
    local statsW = FindLiveCareerStatsScene(fe)
    if not Core.IsValidObj(statsW) then
        Log("  ERROR: WBP_S_Career_Stats_C not found. Open CAREER -> MY STATS first!")
        return
    end
    Log("  Calling Populate Test Data() on " .. Core.GetObjFullName(statsW) .. "...")
    local okCall, info = SafeCallZeroOrBool(statsW, "Populate Test Data", true)
    Log(string.format("  Populate Test Data result: ok=%s (%s)", tostring(okCall), tostring(info)))
    local ovWait = Core.SafeGet(statsW, "Overlay_WaitingForScores")
    local ovPop  = Core.SafeGet(statsW, "Overlay_Populated")
    if Core.IsValidObj(ovWait) then
        Core.SafeCall(ovWait, "SetVisibility", VIS_COLLAPSED)
    end
    if Core.IsValidObj(ovPop) then
        Core.SafeCall(ovPop, "SetVisibility", VIS_SELF_HIT_TEST_INV)
    end
    InspectStatsScene(statsW)
    Log("================ End Stats Populate Test Data PoC ================")
end

local function InspectBetterUI()
    local fe, diag = GetFrontEndContext(true, true)
    Log("================ BetterUI Inspect ================")
    Log(string.format("  Enabled=%s | SettingsTab=%s | CareerTab=%s | CareerActive=%s | CareerSubScene=%s",
        tostring(Config.enabled), tostring(Config.show_settings_tab), tostring(Config.show_career_tab), tostring(CareerSceneActive), tostring(CareerSubSceneActive)))

    if not fe then
        Log("  Not currently in FrontEnd HUD.")
        Log("================ End BetterUI Inspect ================")
        return
    end

    if diag then
        Log("  SceneRoot  : " .. tostring(diag.root))
        Log("  Scenes     : " .. tostring(#diag.allScenes))
        for i, sName in ipairs(diag.allScenes) do
            Log(string.format("    scene[%d]: %s", i, sName))
        end
    end

    if Core.IsValidObj(fe.mainMenu) then
        Log("  --- NavItem Visual Details ---")
        local fSV, cSV, tSV = GetFunctionSignature(GetCachedNavItems(fe.mainMenu, true)[1], "SetSelectableVisuals")
        local fAV, cAV, tAV = GetFunctionSignature(GetCachedNavItems(fe.mainMenu, false)[1], "SetActiveVisuals")
        Log(string.format("    Sig SetSelectableVisuals: found=%s count=%d first=%s | SetActiveVisuals: found=%s count=%d first=%s",
            tostring(fSV), cSV, tostring(tSV), tostring(fAV), cAV, tostring(tAV)))

        for i, item in ipairs(GetCachedNavItems(fe.mainMenu, false)) do
            local txtB = Core.SafeGet(item, "TXT_TabName")
            local tagStr = "?"
            local rgbaStr = "?"
            pcall(function() tagStr = Core.ToLuaString(txtB.ColorOverrideTag.TagName) end)
            pcall(function()
                local c = txtB.DefaultColorAndOpacity.SpecifiedColor
                rgbaStr = string.format("(%.2f,%.2f,%.2f,%.2f)", c.R, c.G, c.B, c.A)
            end)
            local sw = Core.SafeGet(item, "Switcher_BG")
            local okSw, swIdx = Core.SafeCall(sw, "GetActiveWidgetIndex")
            Log(string.format("    Nav[%d] '%s' | vis=%s | active=%s | txtOp=%s | tag=%s | rgba=%s | swBG=%s",
                i,
                Core.IsValidObj(txtB) and StripRichTextTags(ReadWidgetText(txtB)) or "?",
                tostring(GetWidgetVisibility(item)),
                tostring(Core.SafeGet(item, "bIsActive")),
                tostring(GetWidgetOpacity(txtB)),
                tostring(tagStr),
                tostring(rgbaStr),
                okSw and tostring(swIdx) or "?"))
        end
    end

    if Core.IsValidObj(fe.careerContainer) then
        Log("  --- CareerContainer & CareerHub Details ---")
        local blurLayers = Core.SafeGet(fe.careerContainer, "NumPostBufferBlurLayers")
        local stageTag = Core.SafeGet(fe.careerContainer, "DefaultStageDirectoryToRequestOnConstruct")
        local stageName = stageTag and Core.ToLuaString(Core.SafeGet(stageTag, "TagName")) or "?"
        local ccCls = pcall(function() return fe.careerContainer:GetClass() end) and Core.GetObjFullName(fe.careerContainer:GetClass()) or "?"
        Log("    CareerContainer Class: " .. tostring(ccCls))
        Log(string.format("    CareerContainer: vis=%s | op=%s | bHiddenBySelf=%s | NumBlur=%s | Stage=%s",
            tostring(GetWidgetVisibility(fe.careerContainer)),
            tostring(GetWidgetOpacity(fe.careerContainer)),
            tostring(Core.SafeGet(fe.careerContainer, "bIsHiddenBySelf")),
            tostring(blurLayers),
            tostring(stageName)))
        if diag and Core.IsValidObj(diag.mainLayerBlur) then
            local blurCont = Core.SafeGet(diag.mainLayerBlur, "BlurContainer")
            local pbus = Core.SafeGet(diag.mainLayerBlur, "PostBufferUpdates")
            local pbuSnap = pbus and Core.SnapshotTArray(pbus) or {}
            local pbuVis = {}
            for _, pbu in ipairs(pbuSnap) do
                pbuVis[#pbuVis + 1] = tostring(GetWidgetVisibility(pbu))
            end
            local strengths = Core.SafeGet(diag.mainLayerBlur, "BlurLayerStrengths")
            local stSnap = strengths and Core.SnapshotTArray(strengths) or {}
            local stStrs = {}
            for _, s in ipairs(stSnap) do stStrs[#stStrs + 1] = tostring(s) end
            Log(string.format("    MainLayerBlur: valid=true | NumPasses=%s | BlurContainer vis=%s | PBUs=[%s] | Strengths=[%s]",
                tostring(Core.SafeGet(diag.mainLayerBlur, "NumBlurPasses")),
                tostring(GetWidgetVisibility(blurCont)),
                table.concat(pbuVis, ","),
                table.concat(stStrs, ",")))
        end
        if diag and Core.IsValidObj(diag.weaponsContainer) then
            local wBlur = Core.SafeGet(diag.weaponsContainer, "BLUR")
            local wStageTag = Core.SafeGet(diag.weaponsContainer, "DefaultStageDirectoryToRequestOnConstruct")
            Log(string.format("    WeaponsContainer ref: NumBlur=%s | Stage=%s | BLUR vis=%s",
                tostring(Core.SafeGet(diag.weaponsContainer, "NumPostBufferBlurLayers")),
                tostring(wStageTag and Core.ToLuaString(Core.SafeGet(wStageTag, "TagName")) or "?"),
                tostring(GetWidgetVisibility(wBlur))))
        end
        for _, pair in ipairs({
            { "PlayTab", fe.playTab },
            { "WeaponsContainer", fe.weaponsContainer },
            { "LockerContainer", fe.lockerContainer },
            { "LockerHome", fe.lockerHome },
            { "CareerContainer", fe.careerContainer },
            { "CareerHub", fe.careerHub },
        }) do
            if Core.IsValidObj(pair[2]) then
                Log(string.format("    StageTag %-18s: Default='%s' | Init='%s' | RemoveOnOutro=%s",
                    pair[1],
                    ReadStageTagName(pair[2], false),
                    ReadStageTagName(pair[2], true),
                    tostring(Core.SafeGet(pair[2], "bRemoveStageDirectoryRequestOnOutroStarted"))))
            end
        end
        local stageSub = Core.FindFirstNonDefaultOf("SN1047StageSubsystem")
        if Core.IsValidObj(stageSub) then
            Log("    StageSubsystem: " .. Core.GetObjFullName(stageSub) .. " | funcs=" .. table.concat(ListClassFunctions(stageSub, 20), ", "))
        end
        Log("    MainMenu funcs: " .. table.concat(ListClassFunctions(fe.mainMenu, 25), ", "))
        for _, w in ipairs(CollectSubWidgets(fe.careerContainer, 5)) do
            Log(string.format("      ccSub: %-28s (%s) vis=%s op=%s",
                GetShortWidgetName(w), GetClassNameSafe(w), tostring(GetWidgetVisibility(w)), tostring(GetWidgetOpacity(w))))
        end
    end

    if Core.IsValidObj(fe.careerHub) then
        Log(string.format("    CareerHub: vis=%s | op=%s | funcs: %s",
            tostring(GetWidgetVisibility(fe.careerHub)),
            tostring(GetWidgetOpacity(fe.careerHub)),
            table.concat(ListClassFunctions(fe.careerHub, 25), ", ")))
        for _, rule in ipairs(CAREER_TILE_RULES) do
            local tile = Core.SafeGet(fe.careerHub, rule.prop)
            Log(string.format("      Tile %-14s: valid=%s | vis=%s | op=%s | en=%s",
                rule.prop,
                tostring(Core.IsValidObj(tile)),
                tostring(GetWidgetVisibility(tile)),
                tostring(GetWidgetOpacity(tile)),
                tostring(GetWidgetEnabled(tile))))
        end
        for _, w in ipairs(CollectSubWidgets(fe.careerHub, 4)) do
            Log(string.format("      hubSub: %-28s (%s) vis=%s op=%s text='%s'",
                GetShortWidgetName(w), GetClassNameSafe(w), tostring(GetWidgetVisibility(w)), tostring(GetWidgetOpacity(w)), StripRichTextTags(ReadWidgetText(w))))
        end
    end

    if diag and #diag.statsScenes > 0 then
        for _, statsW in ipairs(diag.statsScenes) do
            InspectStatsScene(statsW)
        end
    end

    Log("================ End BetterUI Inspect ================")
end

--------------------------------------------------------------------------------
-- 9. Reborn Core Slash Commands (`/ui`), Reload, Inspect & Startup
--------------------------------------------------------------------------------

local function SendBetterUIChatFeedback(text)
    local msg = tostring(text or "")
    if #msg == 0 then return end
    Log(msg)
    Core.ChatLocal(MOD_NAME, msg, { always_show = true })
end

local function BuildBetterUIInspectSnapshot(modeArg)
    local mode = Core.Trim(tostring(modeArg or "")):lower()

    if mode == "colors" or mode == "color" then
        return {
            moved = true,
            note = "Color inspection moved to CustomThemes. Run /inspect CustomThemes colors.",
        }
    end

    local deepTree = (mode == "tree" or mode == "deep" or mode == "full")
    local fe, diag = GetFrontEndContext(true, deepTree)

    local navItems = {}
    if fe and Core.IsValidObj(fe.mainMenu) then
        for i, item in ipairs(GetCachedNavItems(fe.mainMenu, false)) do
            local txtB = Core.SafeGet(item, "TXT_TabName")
            local entry = {
                index = i,
                label = Core.IsValidObj(txtB) and StripRichTextTags(ReadWidgetText(txtB)) or "?",
                visibility = GetWidgetVisibility(item),
                active = Core.SafeGet(item, "bIsActive") == true,
            }
            if deepTree then
                local tagStr, rgbaStr = nil, nil
                pcall(function() tagStr = Core.ToLuaString(txtB.ColorOverrideTag.TagName) end)
                pcall(function()
                    local c = txtB.DefaultColorAndOpacity.SpecifiedColor
                    rgbaStr = string.format("(%.2f,%.2f,%.2f,%.2f)", c.R, c.G, c.B, c.A)
                end)
                local sw = Core.SafeGet(item, "Switcher_BG")
                local okSw, swIdx = Core.SafeCall(sw, "GetActiveWidgetIndex")
                entry.text_opacity = GetWidgetOpacity(txtB)
                entry.color_tag = tagStr
                entry.rgba = rgbaStr
                entry.switcher_bg_index = okSw and swIdx or nil
            end
            navItems[#navItems + 1] = entry
        end
    end

    local hiddenCounts = 0
    for _ in pairs(OriginalVisByKey) do hiddenCounts = hiddenCounts + 1 end

    local snap = {
        mode = (#mode > 0) and mode or "default",
        config = {
            enabled = Config.enabled ~= false,
            show_settings_tab = Config.show_settings_tab ~= false,
            show_career_tab = Config.show_career_tab ~= false,
            hide_newsfeed = Config.hide_newsfeed ~= false,
            hide_xp_bonuses = Config.hide_xp_bonuses ~= false,
            hide_party_xp_boost = Config.hide_party_xp_boost ~= false,
            hide_party_lobby = Config.hide_party_lobby == true,
            hide_quickaccess_currencies = Config.hide_quickaccess_currencies ~= false,
            hide_quickaccess_progression = Config.hide_quickaccess_progression ~= false,
            career_stats_third_tab = Config.career_stats_third_tab,
        },
        front_end = {
            in_frontend = (fe ~= nil),
            config_rev = ConfigRev,
            scene_root_valid = fe and Core.IsValidObj(fe.root) or false,
            scene_root_addr = fe and fe.rootAddr or "",
            main_menu_valid = fe and Core.IsValidObj(fe.mainMenu) or false,
            home_valid = fe and Core.IsValidObj(fe.home) or false,
            play_tab_valid = fe and Core.IsValidObj(fe.playTab) or false,
            career_container_valid = fe and Core.IsValidObj(fe.careerContainer) or false,
            career_hub_valid = fe and Core.IsValidObj(fe.careerHub) or false,
            career_stats_valid = fe and Core.IsValidObj(fe.careerStats) or false,
            career_active = CareerSceneActive == true,
            career_sub_scene_active = CareerSubSceneActive,
            resolved_settings_tab = ResolvedSettingsTabName,
            resolved_career_tab = ResolvedCareerTabName,
            tracked_visibility_targets = hiddenCounts,
            nav_items = navItems,
        },
        stats = {
            mock_active = StatsMockActive == true,
            saved_revision = Tracker and Tracker.lastSavedRevision or 0,
            tracker_in_match = (Tracker and Tracker.match ~= nil) or false,
            total_matches = (CachedStatsData and CachedStatsData.overall and CachedStatsData.overall.matches) or nil,
        },
        last_error = LastError,
    }

    if deepTree and diag then
        snap.tree = {
            scene_root = diag.root,
            scene_count = #(diag.allScenes or {}),
            all_scenes = diag.allScenes or {},
        }
        if fe and Core.IsValidObj(fe.careerContainer) then
            local stageTag = Core.SafeGet(fe.careerContainer, "DefaultStageDirectoryToRequestOnConstruct")
            snap.tree.career_container = {
                visibility = GetWidgetVisibility(fe.careerContainer),
                opacity = GetWidgetOpacity(fe.careerContainer),
                hidden_by_self = Core.SafeGet(fe.careerContainer, "bIsHiddenBySelf"),
                num_blur_layers = Core.SafeGet(fe.careerContainer, "NumPostBufferBlurLayers"),
                stage = stageTag and Core.ToLuaString(Core.SafeGet(stageTag, "TagName")) or nil,
            }
        end
    end

    if mode == "stats" then
        snap.stats_detail = {
            local_stats = CachedStatsData,
            career_stats_scene_valid = Core.IsValidObj(FindLiveCareerStatsScene(fe)),
        }
    end

    return snap
end

local function HandleUICommand(args, cmdCtx)
    local sub = (args and args[1] and tostring(args[1]):lower()) or ""
    local rest = ""
    if cmdCtx and type(cmdCtx.raw_args) == "string" and #sub > 0 then
        local _, after = cmdCtx.raw_args:match("^(%S+)%s*(.*)$")
        rest = Core.Trim(after or "")
    elseif args and #args > 1 then
        rest = Core.Trim(table.concat(args, " ", 2))
    end

    if sub == "" or sub == "status" then
        SendBetterUIChatFeedback(string.format("enabled=%s | settings_tab=%s | career_tab=%s | Usage: /ui [settings|career|stats <live|reset>]",
            tostring(Config.enabled ~= false), tostring(Config.show_settings_tab ~= false), tostring(Config.show_career_tab ~= false)))
    elseif sub == "settings" then
        local fe = GetFrontEndContext(false, false)
        if fe and Core.IsValidObj(fe.mainMenu) then
            TryOpenSettingsMenu(fe.mainMenu)
            Core.RecordEvent(MOD_NAME, "Opened Settings via /ui settings")
            SendBetterUIChatFeedback("Opening Settings...")
        else
            SendBetterUIChatFeedback("Settings can only be opened from the Main Menu.")
        end
    elseif sub == "career" then
        local fe = GetFrontEndContext(false, false)
        if fe and Core.IsValidObj(fe.mainMenu) then
            local triggered = false
            for _, item in ipairs(GetCachedNavItems(fe.mainMenu, false)) do
                local txtBlock = Core.SafeGet(item, "TXT_TabName")
                local txt = Core.IsValidObj(txtBlock) and StripRichTextTags(ReadWidgetText(txtBlock)):lower() or ""
                if txt == "career" or txt == Core.Trim(tostring(Config.career_tab_label or "career")):lower() then
                    Core.SafeCall(item, "TriggerOnClicked")
                    triggered = true
                    break
                end
            end
            Core.RecordEvent(MOD_NAME, "Switched to Career tab via /ui career")
            SendBetterUIChatFeedback(triggered and "Switched to Career tab." or "Career tab not found in TopBar.")
        else
            SendBetterUIChatFeedback("Career tab is only available in the Main Menu.")
        end
    elseif sub == "themes" or sub == "theme" or sub == "lab" then
        SendBetterUIChatFeedback("UI Themes & Lab Dark Mode moved to CustomThemes mod. Use /theme [on|off|vanilla|<name>|list|lab <on|off>].")
    elseif sub == "stats" then
        local action = rest:lower()
        if action == "live" then
            StatsMockActive = false
            CareerStatsUI:Invalidate()
            local fe = GetFrontEndContext(false, false)
            local statsW = FindLiveCareerStatsScene(fe)
            local statsData = EnsureStatsDataLoaded(true)
            if Core.IsValidObj(statsW) and statsData ~= nil then
                CareerStatsUI:ApplyToScene(statsW, statsData, Tracker.lastSavedRevision, true)
            end
            SendBetterUIChatFeedback("Applied live local_stats.json to Career Stats.")
        elseif action == "reset" then
            local pc = Core.GetLocalPlayerController(false, Log)
            local ps = Core.IsValidObj(pc) and Core.SafeGet(pc, "PlayerState") or nil
            local pk = Core.IsValidObj(ps) and Core.GetStablePlayerKey(ps) or ""
            local _, fresh = Tracker:ResetStats(pk)
            StatsMockActive = false
            CachedStatsData = fresh
            CachedStatsRev = Tracker.lastSavedRevision
            CareerStatsUI:Invalidate()
            local fe = GetFrontEndContext(false, false)
            local statsW = FindLiveCareerStatsScene(fe)
            if Core.IsValidObj(statsW) then
                CareerStatsUI:ApplyToScene(statsW, CachedStatsData, Tracker.lastSavedRevision, true)
            end
            Core.RecordEvent(MOD_NAME, "Reset local_stats.json")
            SendBetterUIChatFeedback("Reset local Career stats.")
        elseif action == "test" then
            FuncSigCache = {}
            StatsMockActive = true
            RunStatsTestPoC()
            SendBetterUIChatFeedback("Populated Career Stats test data.")
        elseif action == "mock" then
            StatsMockActive = true
            RunStatsMockPoC()
            SendBetterUIChatFeedback("Populated Career Stats mock data.")
        else
            SendBetterUIChatFeedback("Usage: /ui stats <live|reset|test|mock>")
        end
    else
        SendBetterUIChatFeedback("Usage: /ui [settings|career|stats <live|reset>]")
    end
end

LoadConfig()

-- Register with Reborn Core (Central Slash Commands, Universal Reload F9, /inspect Blackbox)
Core.RegisterCommand(MOD_NAME, "ui", HandleUICommand, {
    aliases = { "betterui" },
    usage = "/ui [settings|career|stats <live|reset>]",
    description = "Open Settings/Career or manage local Career Stats",
})

Core.RegisterReload(MOD_NAME, function(reason)
    LoadConfig()
    local n = ApplyAll("reload:" .. tostring(reason or "reload"), true)
    return string.format("reloaded (%d updated)", tonumber(n) or 0)
end)

Core.RegisterInspect(MOD_NAME, function(modeArg)
    return BuildBetterUIInspectSnapshot(modeArg)
end)

local PollCounter = 0
local function RunPoll()
    if not Config.enabled then
        return false
    end
    PollCounter = PollCounter + 1

    -- Resolve FrontEnd context ONCE per poll (avoids duplicate PC/HUD/GetFullName in-match!)
    local fe = GetFrontEndContext(false, false)
    if fe then
        local ok, err = pcall(ApplyAll, "poll", false, fe)
        if not ok then
            LastError = "Poll error: " .. tostring(err)
            Log("ERROR in poll: " .. tostring(err))
            Core.RecordEvent(MOD_NAME, LastError)
        end
        if Tracker.match ~= nil and not PendingFeStatsFlush then
            PendingFeStatsFlush = true
            Core.DelayGameThread(150, function()
                PendingFeStatsFlush = false
                if Tracker.match ~= nil then
                    local okT, errT = pcall(Tracker.Tick, Tracker, true)
                    if not okT then
                        LastError = "StatsTracker error: " .. tostring(errT)
                        Log("ERROR in StatsTracker tick: " .. tostring(errT))
                        Core.RecordEvent(MOD_NAME, LastError)
                    end
                end
            end)
        end
    else
        -- In-Match: throttle StatsTracker check to ~500ms
        if (PollCounter % 2) == 0 then
            local okT, errT = pcall(Tracker.Tick, Tracker, false)
            if not okT then
                LastError = "StatsTracker error: " .. tostring(errT)
                Log("ERROR in StatsTracker tick: " .. tostring(errT))
                Core.RecordEvent(MOD_NAME, LastError)
            end
        end
    end
    return false
end

Core.DelayGameThread(500, function()
    if not Config.enabled then return end
    local pc = Core.GetLocalPlayerController(false, Log)
    local ps = Core.IsValidObj(pc) and Core.SafeGet(pc, "PlayerState") or nil
    local pk = Core.IsValidObj(ps) and Core.GetStablePlayerKey(ps) or ""
    pcall(Tracker.EnsureInitialized, Tracker, pk)
    local ok, err = pcall(ApplyAll, "startup", false)
    if not ok then
        LastError = "Startup error: " .. tostring(err)
        Log("ERROR in startup: " .. tostring(err))
        Core.RecordEvent(MOD_NAME, LastError)
    end
end)

-- Event-driven zero-frame suppression for backend "recent match / not logged in" error dialog while Career Stats is open
pcall(function()
    NotifyOnNewObject("/Script/UI1047.UI1047DialogScene", function(sc)
        if not Config.enabled then return end
        if not CareerSceneActive and os.clock() > StatsPopupDismissUntil then return end
        if not Core.IsValidObj(sc) then return end
        -- Cache warning CDO & silence ShowSceneAudioEvent immediately on creation frame!
        if not Core.IsValidObj(WarningDialogCdo) then
            local okCls, dCls = pcall(function() return sc:GetClass() end)
            if okCls and Core.IsValidObj(dCls) then
                local clsFull = Core.GetObjFullName(dCls)
                if clsFull:find("SBP_GenericPopup_Warning", 1, true) then
                    local cdo = GetCdoFromClass(dCls)
                    if Core.IsValidObj(cdo) then
                        WarningDialogCdo = cdo
                        Log("Captured WarningDialogCDO (NewObject): " .. Core.GetObjFullName(cdo))
                        SetWarningDialogAudioMuted(true)
                    end
                end
            end
        end
        ClearSceneAudioFields(sc)
        Core.SafeSet(sc, "NumPostBufferBlurLayers", 0)
        Core.SafeCall(sc, "SetRenderOpacity", 0.0)
        for _, bgProp in ipairs({ "BlackTint", "FULLBLUR", "CommonBG" }) do
            local bgW = Core.SafeGet(sc, bgProp)
            if Core.IsValidObj(bgW) then
                Core.SafeCall(bgW, "SetVisibility", VIS_COLLAPSED)
                Core.SafeCall(bgW, "SetRenderOpacity", 0.0)
            end
        end
        Core.DelayGameThread(1, function()
            if not Core.IsValidObj(sc) then return end
            local titleW = Core.SafeGet(sc, "TitleText")
            local descW = Core.SafeGet(sc, "DescriptionText")
            local errW = Core.SafeGet(sc, "ErrorText")
            local title = Core.IsValidObj(titleW) and StripRichTextTags(ReadWidgetText(titleW)):lower() or ""
            local desc = Core.IsValidObj(descW) and StripRichTextTags(ReadWidgetText(descW)):lower() or ""
            local errTxt = Core.IsValidObj(errW) and StripRichTextTags(ReadWidgetText(errW)):lower() or ""
            local isStatsLoginErr = title:find("recent match", 1, true) ~= nil
                or title:find("fetching", 1, true) ~= nil
                or desc:find("not logged in", 1, true) ~= nil
                or errTxt:find("not logged in", 1, true) ~= nil
                or (title == "" and CareerSubSceneActive == true)
            if isStatsLoginErr then
                ClearSceneAudioFields(sc)
                Core.SafeSet(sc, "bRemoveAfterTransitionOut", true)
                Core.SafeCall(sc, "SetShouldAllowSceneToBeClosed", true)
                Core.SafeCall(sc, "OnCloseAction")
                Core.SafeCall(sc, "CloseScene")
                Core.SafeCall(sc, "SkipTweens")
                Core.SafeCall(sc, "HideScene")
                Core.SafeCall(sc, "SetVisibility", VIS_COLLAPSED)
                Core.SafeSet(sc, "Visibility", VIS_COLLAPSED)
                if CareerStatsUI then CareerStatsUI:Invalidate() end
            else
                Core.SafeCall(sc, "SetRenderOpacity", 1.0)
                for _, bgProp in ipairs({ "BlackTint", "FULLBLUR", "CommonBG" }) do
                    local bgW = Core.SafeGet(sc, bgProp)
                    if Core.IsValidObj(bgW) then
                        Core.SafeCall(bgW, "SetVisibility", VIS_SELF_HIT_TEST_INV)
                        Core.SafeCall(bgW, "SetRenderOpacity", 1.0)
                    end
                end
            end
        end)
    end)

    -- Event-driven zero-frame MainMenu tab patching: ensures MainMenuTabs on reloaded CDO/instances
    -- are unhidden BEFORE WBP_S_MainMenu_C:Construct() builds MenuNavigation->NavItemBox (e.g. after returning from a match/training).
    NotifyOnNewObject("/Script/PortalWarsUI.PortalWarsMainMenuScene", function(mmObj)
        if not Config.enabled then return end
        if not Core.IsValidObj(mmObj) then return end
        local isCdo = Core.IsCDO(mmObj)
        PatchMainMenuTabsOn(mmObj, isCdo and "CDO(NewObject)" or "NewMainMenu", true)
        if not isCdo then
            if not Core.IsValidObj(CachedMainMenuCdo) then
                LastTemplatesAppliedRev = -1
            end
            CachedFE.navItemsCached = nil
            Core.DelayGameThread(1, function()
                if Config.enabled then
                    pcall(ApplyAll, "new_main_menu", false)
                end
            end)
        end
    end)
end)

Core.OnWorldTransition(MOD_NAME, function()
    ResetFrontEndCache()
    CachedStatsData = nil
    CachedStatsRev = -1
    CachedPlayerDataSub = nil
    StatsPopupDismissUntil = 0.0
    if Tracker then
        Tracker.non_match_gs_addr = 0
    end
end)

local interval = math.max(150, tonumber(Config.poll_interval_ms) or 250)
Core.LoopGameThread(interval, RunPoll)

Core.RecordEvent(MOD_NAME, "Initialized", {
    settings_tab = Config.show_settings_tab ~= false,
    career_tab = Config.show_career_tab ~= false,
})

Log(string.format("Ready (settings_tab=%s, career_tab=%s, avatar_gear=%s, party_xp_boost_hidden=%s | Cached O(1) mode | /ui, /reload BetterUI, /inspect BetterUI [tree|stats]).",
    tostring(Config.show_settings_tab),
    tostring(Config.show_career_tab),
    tostring(Config.promote_quickaccess_settings_button),
    tostring(Config.hide_party_xp_boost)))
