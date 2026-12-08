-- ============================================================================
-- QuickMatch (SplitgateMods) — Step 1 + Step 2 + Step 3 (Full Standalone Mod)
-- Target: Splitgate 2 / Splitgate: Arena Reloaded (PortalWars2, UE 5.5.4)
--
-- Architecture Guardrails:
--   - 100% Standalone (depends ONLY on shared/sg2_core.lua & shared/json.lua)
--   - 100% GameThread timers ONLY (Core.LoopGameThread / Core.DelayGameThread)
--   - Strict O(1) FrontEnd UI pointer caching per SceneRoot (0 FindAllOf in polls)
--   - Zero work during active matches (inMatch and not pc.bShowMouseCursor)
--   - ZERO RegisterHook calls (ProcessInternal=0x0 in PortalWars2)
--   - Instant zero-hook click detection via Key.LEFT_MOUSE_BUTTON + IsHovered()
--   - Central slash commands (/quickmatch [test|region], /qm), universal reload (F10), /inspect QuickMatch [browser]
--
-- Feature Summary:
--   - Bottom Big Button ("PLAY" / "Select mode"): 100% vanilla & untouched!
--   - Top Card (MatchmakingInfo on PlayButtonWidget):
--       * Header: "» QUICK MATCH REGION" / "EU -> US-EAST -> US-WEST"
--                 (updates live to "SEARCHING..." / "JOINING..." on click)
--       * Button: "QUICK MATCH" (PlaylistSelectionButton; clears
--                 PlayButtonWidget.PlaylistSelectionWidgetClass so it keeps its
--                 native Wwise click sound & animation without opening Mode Select)
--   - Keeps ActiveXpBonusesWidget ("+12% XP QUICKPLAY BOOST") Collapsed.
--   - Step 3 Engine:
--       * Opens SBP_CustomLobbyBrowser_V2 silently (hidden, 0 blur, 0 flash),
--         refreshes P2P custom lobbies, applies hard filters ONLY (Public +
--         free slot, NO gamemode filter), ranks by Region Priority chain and
--         score = CurrentPlayerCount + (inProgress and in_progress_bonus or 0),
--         and auto-joins via OnCustomLobbyDescriptionSelected().
--       * No eligible lobbies -> native UI1047DialogLibrary popup (default) or
--         unhides Server Browser ("fallback_mode": "open_browser").
-- ============================================================================

local MOD_NAME = "QuickMatch"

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

local function Log(msg)
    print("[" .. MOD_NAME .. "] " .. tostring(msg) .. "\n")
end

local DEFAULT_CONFIG = {
    enabled = true,
    region_priority = "auto",
    in_progress_bonus = 2,
    fallback_mode = "popup",
    search_timeout_sec = 8,
    debug = false,
}

-- ESlateVisibility enum values (UMG)
local VIS_VISIBLE           = 0
local VIS_COLLAPSED         = 1
local VIS_HIDDEN            = 2
local VIS_HIT_TEST_INV      = 3
local VIS_SELF_HIT_TEST_INV = 4

-- EOnline1047LobbyJoinPolicy enum values (CoreOnline1047)
local JOIN_POLICY_UNKNOWN     = 0
local JOIN_POLICY_PUBLIC      = 1
local JOIN_POLICY_INVITE_ONLY = 2
local JOIN_POLICY_CLOSED      = 3

local JOIN_POLICY_NAMES = {
    [0] = "Public/P2P",
    [1] = "Public",
    [2] = "InviteOnly",
    [3] = "Closed",
}

-- Labels
local LABEL_QM_BTN_IDLE      = "QUICK MATCH"
local LABEL_QM_BTN_SEARCHING = "SEARCHING..."
local LABEL_QM_BTN_JOINING   = "JOINING..."
local LABEL_UPPER_VANILLA    = "Change Playlist"
local LABEL_HEADER_IDLE_CTX  = "» QUICK MATCH REGION"
local LABEL_HEADER_ACTIVE    = "» QUICK MATCH"

local BROWSER_SCENE_CLASS_PATH = "/Game/UI/Lobbies/CustomLobbyBrowser/V2/SBP_CustomLobbyBrowser_V2.SBP_CustomLobbyBrowser_V2_C"

local Config = {}
local ConfigRev = 0
local EngineCtx = Core.CreateEngineContext(Log)
local LastNonFeHud = nil
local LastNonFeHudAddr = 0
local CachedRegionDisplay = nil
local HoverLoopActive = false
local IsInFrontEnd = false
local LastUiVerifyClock = 0.0
local LastUiStateKey = ""

local CachedFE = {
    rootAddr = "",
    root = nil,
    hud = nil,
    sceneManager = nil,
    mainMenu = nil,
    playTab = nil,
    home = nil,
    activeXpBonuses = nil,
    playButtonWidget = nil,
    matchmakingInfo = nil,
    headerBox = nil,
    textContext = nil,
    playlistName = nil,
    buttonSizeBox = nil,
    playlistSwitcher = nil,
    playlistSelBtn = nil,
    playlistSelLabel = nil,
    practiceRangeBtn = nil,
    matchmakingBtn = nil,
    textChatVM = nil,
}

-- Saved original SBP_Playlists_C class from PlayButtonWidget so disable/reload restores cleanly
local SavedPbwPlaylistsClass = nil
local CachedBrowserSceneClass = nil

local LayoutAppliedKey = ""
local LoggedApplyForAddr = ""
local LastClickClock = -10.0
local WasLmbDownOnBtn = false
local ClickActionModeByBtn = {} -- [btnAddr] = "enabled" | "disabled"
local LastSearchResult = nil

local QMState = {
    mode = "idle",      -- "idle" | "searching" | "joining"
    header_ctx = LABEL_HEADER_IDLE_CTX,
    header_val = "",
    btn_label = LABEL_QM_BTN_IDLE,
    click_count = 0,
}

local SearchJob = {
    active = false,
    seq = 0,
    mode = "join",      -- "join" | "test"
    browserScene = nil,
    openedByUs = false,
    origBlurLayers = 1,
}

local function DebugLog(msg)
    if Config.debug then
        Log("[DEBUG] " .. tostring(msg))
    end
end

--------------------------------------------------------------------------------
-- 1. Region Priority, Aliases & Safe Reflection Helpers
--------------------------------------------------------------------------------

local REGION_ALIASES = {
    ["eu"]            = { "eu", "europe", "eu-central", "eu-west", "eu-north", "frankfurt", "london", "paris", "amsterdam", "dublin", "stockholm", "warsaw", "emea" },
    ["europe"]        = { "eu", "europe", "eu-central", "eu-west", "eu-north", "frankfurt", "london", "paris", "amsterdam", "dublin", "stockholm", "warsaw", "emea" },
    ["us-east"]       = { "us-east", "useast", "na-east", "naeast", "east", "virginia", "ashburn", "new york", "ny", "chicago", "dallas", "us-central", "na-central" },
    ["na-east"]       = { "us-east", "useast", "na-east", "naeast", "east", "virginia", "ashburn", "new york", "ny", "chicago", "dallas", "us-central", "na-central" },
    ["us-west"]       = { "us-west", "uswest", "na-west", "nawest", "west", "oregon", "california", "seattle", "san jose", "los angeles" },
    ["na-west"]       = { "us-west", "uswest", "na-west", "nawest", "west", "oregon", "california", "seattle", "san jose", "los angeles" },
    ["us-central"]    = { "us-central", "uscentral", "na-central", "central", "dallas", "chicago", "iowa" },
    ["asia"]          = { "asia", "ap", "tokyo", "singapore", "seoul", "hong kong", "mumbai", "east-asia", "southeast-asia", "jp", "sg", "kr" },
    ["oceania"]       = { "oce", "oceania", "sydney", "australia", "au", "nz" },
    ["oce"]           = { "oce", "oceania", "sydney", "australia", "au", "nz" },
    ["sa"]            = { "sa", "south america", "south-america", "brazil", "sao paulo", "latam", "br" },
    ["south-america"] = { "sa", "south america", "south-america", "brazil", "sao paulo", "latam", "br" },
}

local function GetLocalUtcOffsetHours()
    local ok, hours = pcall(function()
        local now = os.time()
        local localT = os.date("*t", now)
        local utcT = os.date("!*t", now)
        utcT.isdst = localT.isdst
        return os.difftime(now, os.time(utcT)) / 3600.0
    end)
    if ok and type(hours) == "number" then
        return hours
    end
    return 0.0
end

local function IsExplicitRegionConfig()
    local rp = Config.region_priority
    if type(rp) == "table" and #rp > 0 then
        return true
    end
    if type(rp) == "string" then
        local s = Core.Trim(rp)
        if #s > 0 and s:lower() ~= "auto" then
            return true
        end
    end
    return false
end

local function GetRegionPriorityList()
    local rp = Config.region_priority
    if type(rp) == "table" and #rp > 0 then
        local out = {}
        for _, r in ipairs(rp) do
            local s = Core.Trim(tostring(r or ""))
            if #s > 0 then out[#out + 1] = s end
        end
        if #out > 0 then return out end
    elseif type(rp) == "string" then
        local s = Core.Trim(rp)
        if #s > 0 and s:lower() ~= "auto" then
            return { s }
        end
    end

    local utc = GetLocalUtcOffsetHours()
    if utc >= -1.5 and utc <= 4.5 then
        return { "EU", "US-East", "US-West" }
    elseif utc >= -6.5 and utc < -1.5 then
        return { "US-East", "US-West", "EU" }
    elseif utc < -6.5 then
        return { "US-West", "US-East", "EU" }
    else
        return { "Asia", "Oceania", "US-West", "EU" }
    end
end

local function ComputeRegionDisplayString()
    local list = GetRegionPriorityList()
    local upper = {}
    for i = 1, math.min(#list, 3) do
        upper[#upper + 1] = list[i]:upper()
    end
    return table.concat(upper, " -> ")
end

local function GetRegionDisplayString()
    if CachedRegionDisplay ~= nil then
        return CachedRegionDisplay
    end
    CachedRegionDisplay = ComputeRegionDisplayString()
    return CachedRegionDisplay
end

local function NormalizeRegionToken(str)
    local s = Core.Trim(tostring(str or "")):lower()
    s = s:gsub("_", "-")
    s = s:gsub("%s+", " ")
    return s
end

local function DoesRegionMatchTarget(haystackNorm, targetNorm)
    if #haystackNorm == 0 or #targetNorm == 0 then return false end
    if haystackNorm == targetNorm then return true end
    if haystackNorm:find(targetNorm, 1, true) then return true end

    local aliases = REGION_ALIASES[targetNorm]
    if aliases then
        for _, alias in ipairs(aliases) do
            if haystackNorm == alias then return true end
            -- Avoid tiny 2-letter aliases matching inside unrelated words (e.g. "eu" inside "queue")
            if #alias <= 2 then
                if haystackNorm:match("^" .. alias .. "[^a-z]")
                    or haystackNorm:match("[^a-z]" .. alias .. "$")
                    or haystackNorm:match("[^a-z]" .. alias .. "[^a-z]")
                then
                    return true
                end
            else
                if haystackNorm:find(alias, 1, true) then
                    return true
                end
            end
        end
    end
    return false
end

--- Returns `(priorityIndex, matchedLabel)` or `(nil, nil)` if no configured region matched.
local function MatchRegionPriority(regionId, regionText, priorityList)
    local rIdNorm = NormalizeRegionToken(regionId)
    local rTxtNorm = NormalizeRegionToken(regionText)
    if #rIdNorm == 0 and #rTxtNorm == 0 then
        return nil, nil
    end
    for idx, target in ipairs(priorityList) do
        local tNorm = NormalizeRegionToken(target)
        if DoesRegionMatchTarget(rIdNorm, tNorm) or DoesRegionMatchTarget(rTxtNorm, tNorm) then
            return idx, target
        end
    end
    return nil, nil
end

local function GetShortName(obj)
    local full = Core.GetObjFullName(obj)
    return full:match("%.([^%.]+)$") or full
end

local function GetClassNameSafe(obj)
    if not Core.IsValidObj(obj) then return "" end
    local ok, cls = pcall(function() return obj:GetClass() end)
    if ok and Core.IsValidObj(cls) then
        return GetShortName(cls)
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

local function GetWidgetEnabled(w)
    if not Core.IsValidObj(w) then return nil end
    local ok, en = Core.SafeCall(w, "GetIsEnabled")
    if ok and type(en) == "boolean" then return en end
    local prop = Core.SafeGet(w, "bIsEnabled")
    if type(prop) == "boolean" then return prop end
    return nil
end

local function IsWidgetVisiblyShown(w)
    if not Core.IsValidObj(w) then return false end
    local vis = GetWidgetVisibility(w)
    if vis == VIS_COLLAPSED or vis == VIS_HIDDEN then return false end
    local op = GetWidgetOpacity(w)
    if type(op) == "number" and op <= 0.01 then return false end
    return true
end

local function SetWidgetVisibilitySafe(w, vis, opacity)
    if not Core.IsValidObj(w) then return false end
    local curVis = GetWidgetVisibility(w)
    local curOp = GetWidgetOpacity(w)
    local needVis = (curVis ~= vis)
    local needOp = (opacity ~= nil) and (curOp == nil or math.abs(curOp - opacity) > 0.01)
    if not needVis and not needOp then
        return false
    end
    if needVis then
        Core.SafeCall(w, "SetVisibility", vis)
        Core.SafeSet(w, "Visibility", vis)
    end
    if needOp then
        Core.SafeCall(w, "SetRenderOpacity", opacity)
        Core.SafeSet(w, "RenderOpacity", opacity)
    end
    return true
end

local function ReadTextSafe(w)
    if not Core.IsValidObj(w) then return nil end
    local okA, isT = pcall(function()
        return w:IsA("/Script/UMG.TextBlock") or w:IsA("/Script/UMG.RichTextBlock")
    end)
    if not (okA and isT == true) then
        local cls = GetClassNameSafe(w):lower()
        if not cls:find("textblock", 1, true) then
            return nil
        end
    end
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

local function StripRichTextTags(str)
    if type(str) ~= "string" then return "" end
    local plain = str:gsub("<[^>]*>", " ")
    return Core.Trim((plain:gsub("%s+", " ")))
end

local function SetRichTextIfChanged(w, targetStr)
    if not Core.IsValidObj(w) then return false end
    local want = tostring(targetStr or "")
    local cur = ReadTextSafe(w)
    if cur == want or StripRichTextTags(cur) == want then return false end
    Core.SafeCall(w, "SetText", Core.MakeFText(want))
    return true
end

local function CleanLuaStr(val)
    if val == nil then return "" end
    local s = Core.Trim(Core.ToLuaString(val))
    if s:find("TrivialObject:", 1, true) or s:find("PropertyNotFound", 1, true) or s == "<invalid>" or s == "nil" then
        return ""
    end
    return s
end

--------------------------------------------------------------------------------
-- 2. O(1) FrontEnd SceneRoot & PlayButtonWidget Resolution (ZERO FindAllOf!)
--------------------------------------------------------------------------------

local CancelActiveSearch -- forward declaration

local function ResetFrontEndCache()
    local hadFE = (CachedFE.rootAddr ~= "")
    if SearchJob.active then
        CancelActiveSearch("left_frontend")
    end
    CachedFE = {
        rootAddr = "",
        root = nil,
        hud = nil,
        sceneManager = nil,
        mainMenu = nil,
        playTab = nil,
        home = nil,
        activeXpBonuses = nil,
        playButtonWidget = nil,
        matchmakingInfo = nil,
        headerBox = nil,
        textContext = nil,
        playlistName = nil,
        buttonSizeBox = nil,
        playlistSwitcher = nil,
        playlistSelBtn = nil,
        playlistSelLabel = nil,
        practiceRangeBtn = nil,
        matchmakingBtn = nil,
        textChatVM = nil,
    }
    LayoutAppliedKey = ""
    LoggedApplyForAddr = ""
    WasLmbDownOnBtn = false
    ClickActionModeByBtn = {}
    SavedPbwPlaylistsClass = nil
    CachedBrowserSceneClass = nil
    LastNonFeHud = nil
    LastNonFeHudAddr = 0
    IsInFrontEnd = false
    LastUiVerifyClock = 0.0
    LastUiStateKey = ""
end

local function PopulatePlayButtonPointers(fe)
    local home = fe.home
    if not Core.IsValidObj(home) then return end

    fe.activeXpBonuses = Core.SafeGet(home, "ActiveXpBonusesWidget")
    local pbw = Core.SafeGet(home, "PlayButtonWidget")
    if not Core.IsValidObj(pbw) then return end

    fe.playButtonWidget = pbw
    fe.matchmakingInfo  = Core.SafeGet(pbw, "MatchmakingInfo")
    fe.textContext      = Core.SafeGet(pbw, "Text_Context")
    fe.playlistName     = Core.SafeGet(pbw, "PlaylistName")
    fe.playlistSwitcher = Core.SafeGet(pbw, "PlaylistSwitcher")
    fe.playlistSelBtn   = Core.SafeGet(pbw, "PlaylistSelectionButton")
    fe.practiceRangeBtn = Core.SafeGet(pbw, "PracticeRangeButton")
    fe.matchmakingBtn   = Core.SafeGet(pbw, "WBP_MatchmakingButton_V3")

    local origCls = Core.SafeGet(pbw, "PlaylistSelectionWidgetClass")
    if Core.IsValidObj(origCls) and not Core.IsValidObj(SavedPbwPlaylistsClass) then
        SavedPbwPlaylistsClass = origCls
    end

    if Core.IsValidObj(fe.textContext) then
        local okP, parent = Core.SafeCall(fe.textContext, "GetParent")
        if okP and Core.IsValidObj(parent) then
            fe.headerBox = parent
        end
    elseif Core.IsValidObj(fe.playlistName) then
        local okP, parent = Core.SafeCall(fe.playlistName, "GetParent")
        if okP and Core.IsValidObj(parent) then
            fe.headerBox = parent
        end
    end

    if Core.IsValidObj(fe.playlistSwitcher) then
        local okP, parent = Core.SafeCall(fe.playlistSwitcher, "GetParent")
        if okP and Core.IsValidObj(parent) then
            fe.buttonSizeBox = parent
        end
        if not Core.IsValidObj(fe.playlistSelBtn) then
            local okC, c0 = Core.SafeCall(fe.playlistSwitcher, "GetChildAt", 0)
            if okC and Core.IsValidObj(c0) then
                fe.playlistSelBtn = c0
            end
        end
        if not Core.IsValidObj(fe.practiceRangeBtn) then
            local okC, c1 = Core.SafeCall(fe.playlistSwitcher, "GetChildAt", 1)
            if okC and Core.IsValidObj(c1) then
                fe.practiceRangeBtn = c1
            end
        end
    end

    if Core.IsValidObj(fe.playlistSelBtn) then
        fe.playlistSelLabel = Core.SafeGet(fe.playlistSelBtn, "Label")
    end
end

--- Fast O(1) FrontEnd context lookup. Returns `(fe, isFrontEnd, pc)`.
local function GetFrontEndContext(forceRebuild)
    local pc = Core.GetLocalPlayerController(false, Log)
    if not Core.IsValidObj(pc) then
        if CachedFE.rootAddr ~= "" then ResetFrontEndCache() end
        return nil, false, nil
    end

    -- Ultra-fast O(1) cached FrontEnd hit (HUD_FrontEnd actor invalidates immediately on match travel!)
    if not forceRebuild
        and CachedFE.rootAddr ~= ""
        and Core.IsValidObj(CachedFE.hud)
        and Core.IsValidObj(CachedFE.root)
        and Core.IsValidObj(CachedFE.home)
        and Core.IsValidObj(CachedFE.playButtonWidget)
    then
        IsInFrontEnd = true
        return CachedFE, true, pc
    end

    local hud = Core.SafeGet(pc, "MyHUD")
    if not Core.IsValidObj(hud) then
        if CachedFE.rootAddr ~= "" then ResetFrontEndCache() end
        IsInFrontEnd = false
        return nil, false, pc
    end

    local hudAddr = Core.GetAddress(hud)
    if not forceRebuild and hudAddr ~= 0 and hudAddr == LastNonFeHudAddr and Core.IsValidObj(LastNonFeHud) then
        IsInFrontEnd = false
        return nil, false, pc
    end

    local hudFull = Core.GetObjFullName(hud)
    local isFrontEnd = (hudFull:find("HUD_FrontEnd", 1, true) ~= nil)
        or (hudFull:find("FrontEndHUD", 1, true) ~= nil)
    if not isFrontEnd then
        LastNonFeHud = hud
        LastNonFeHudAddr = hudAddr
        IsInFrontEnd = false
        if CachedFE.rootAddr ~= "" then ResetFrontEndCache() end
        return nil, false, pc
    end
    LastNonFeHud = nil
    LastNonFeHudAddr = 0
    IsInFrontEnd = true

    local sm = Core.SafeGet(hud, "SceneManager")
    if not Core.IsValidObj(sm) then return nil, true, pc end
    local root = Core.SafeGet(sm, "SceneRoot")
    if not Core.IsValidObj(root) then return nil, true, pc end

    local rootAddr = Core.GetAddressKey(root)
    if not forceRebuild and rootAddr == CachedFE.rootAddr and Core.IsValidObj(CachedFE.home) then
        if not Core.IsValidObj(CachedFE.playButtonWidget) then
            PopulatePlayButtonPointers(CachedFE)
        end
        return CachedFE, true, pc
    end

    if rootAddr ~= CachedFE.rootAddr then
        ResetFrontEndCache()
        IsInFrontEnd = true
    end

    CachedFE.rootAddr = rootAddr
    CachedFE.root = root
    CachedFE.hud = hud
    CachedFE.sceneManager = sm

    -- Walk SceneRoot layers ONCE per SceneRoot lifetime (O(1) thereafter!)
    local seen = {}
    local function VisitScene(scene, depth)
        if depth > 4 or not Core.IsValidObj(scene) or Core.IsTemplateWidget(scene) then return end
        local k = Core.GetAddressKey(scene)
        if seen[k] then return end
        seen[k] = true

        local sFull = Core.GetObjFullName(scene)
        local sClass = sFull:match("^([^%s]+)") or ""
        if sClass == "WBP_S_MainMenu_C" then
            CachedFE.mainMenu = scene
        elseif sClass == "SBP_PlayTab_C" then
            CachedFE.playTab = scene
            local hs = Core.SafeGet(scene, "SBP_HomeScreen")
            if Core.IsValidObj(hs) and not Core.IsTemplateWidget(hs) then
                CachedFE.home = hs
            end
        elseif sClass == "SBP_HomeScreen_C" then
            CachedFE.home = scene
        end

        local subStack = Core.SafeGet(scene, "SceneStackWidget")
        if Core.IsValidObj(subStack) then
            local subArr = Core.SafeGet(subStack, "SortedScenes")
            if subArr ~= nil then
                for _, sub in ipairs(Core.SnapshotTArray(subArr)) do
                    VisitScene(sub, depth + 1)
                end
            end
        end
    end

    local layersArr = Core.SafeGet(root, "SortedSceneLayers")
    if layersArr ~= nil then
        for _, layer in ipairs(Core.SnapshotTArray(layersArr)) do
            if Core.IsValidObj(layer) then
                local stacksArr = Core.SafeGet(layer, "SortedSceneStacks")
                if stacksArr ~= nil then
                    for _, stack in ipairs(Core.SnapshotTArray(stacksArr)) do
                        if Core.IsValidObj(stack) then
                            local scenesArr = Core.SafeGet(stack, "SortedScenes")
                            if scenesArr ~= nil then
                                for _, scene in ipairs(Core.SnapshotTArray(scenesArr)) do
                                    VisitScene(scene, 0)
                                end
                            end
                        end
                    end
                end
            end
        end
    end

    if Core.IsValidObj(CachedFE.home) then
        PopulatePlayButtonPointers(CachedFE)
    end

    return CachedFE, true, pc
end

local function ResolveFrontEndTextChatVM(fe)
    if fe and Core.IsValidObj(fe.textChatVM) then
        return fe.textChatVM
    end
    if fe and Core.IsValidObj(fe.mainMenu) then
        local tc = Core.SafeGet(fe.mainMenu, "WBP_TextChat")
        if Core.IsValidObj(tc) then
            local dc = Core.SafeGet(tc, "DataContext")
            if Core.IsValidObj(dc) then
                fe.textChatVM = dc
                return dc
            end
        end
    end
    return EngineCtx:GetTextChatVM(false)
end

--------------------------------------------------------------------------------
-- 3. Step 1 + Step 2: Upper QuickMatch Card & Native Audio Click Handling
--------------------------------------------------------------------------------

local ApplyQuickMatchUI -- forward declaration
local StartQuickMatchSearch -- forward declaration

local function SetStatusDisplay(mode, ctxText, valText, btnText)
    QMState.mode = mode or "idle"
    QMState.header_ctx = ctxText or LABEL_HEADER_IDLE_CTX
    QMState.header_val = valText or GetRegionDisplayString()
    QMState.btn_label = btnText or LABEL_QM_BTN_IDLE
    if CachedFE.rootAddr ~= "" and Core.IsValidObj(CachedFE.home) then
        ApplyQuickMatchUI(CachedFE, true)
    end
end

local function ResetStatusToIdle()
    SetStatusDisplay("idle", LABEL_HEADER_IDLE_CTX, GetRegionDisplayString(), LABEL_QM_BTN_IDLE)
end

local function SetUpperButtonNativeClickEnabled(btn, enabled)
    if not Core.IsValidObj(btn) then return false end
    local clickTag = { TagName = FName("UI.Button.Action.Click") }
    local ok1 = Core.SafeCall(btn, "SetInputActionEnabled", clickTag, enabled == true)
    local ok2 = Core.SafeCall(btn, "SetCursorInputActionEnabled", clickTag, enabled == true)
    local ok3 = Core.SafeCall(btn, "SetGlobalInputActionEnabled", clickTag, enabled == true)
    return ok1 or ok2 or ok3
end

local function TryClearObjectProp(obj, propName)
    if not Core.IsValidObj(obj) then return false end
    if type(CreateInvalidObject) == "function" then
        local okInv, invObj = pcall(CreateInvalidObject)
        if okInv and invObj ~= nil then
            Core.SafeSet(obj, propName, invObj)
            if not Core.IsValidObj(Core.SafeGet(obj, propName)) then
                return true
            end
        end
    end
    Core.SafeSet(obj, propName, nil)
    return not Core.IsValidObj(Core.SafeGet(obj, propName))
end

local function UpdateUpperButtonLabel(fe, desiredLabel)
    if not Core.IsValidObj(fe.playlistSelBtn) then return false end
    local want = tostring(desiredLabel or "")
    local curLbl = Core.IsValidObj(fe.playlistSelLabel) and ReadTextSafe(fe.playlistSelLabel) or nil
    if curLbl ~= nil and StripRichTextTags(curLbl):upper() == want:upper() then
        return false
    end
    local ft = Core.MakeFText(want)
    Core.SafeSet(fe.playlistSelBtn, "LabelName", ft)
    Core.SafeCall(fe.playlistSelBtn, "Update Label", ft)
    if Core.IsValidObj(fe.playlistSelLabel) then
        Core.SafeCall(fe.playlistSelLabel, "SetText", ft)
    end
    return true
end

local function IsQuickMatchButtonInteractable(fe)
    if not fe or fe.rootAddr == "" then return false end
    if not Core.IsValidObj(fe.hud) or not Core.IsValidObj(fe.home) then return false end
    if not Core.IsValidObj(fe.playlistSelBtn) then return false end
    if not IsWidgetVisiblyShown(fe.home) then return false end
    if Core.IsValidObj(fe.playTab) and not IsWidgetVisiblyShown(fe.playTab) then return false end
    if not IsWidgetVisiblyShown(fe.matchmakingInfo) then return false end
    if not IsWidgetVisiblyShown(fe.playlistSelBtn) then return false end
    return true
end

ApplyQuickMatchUI = function(fe, force)
    if not fe or not Core.IsValidObj(fe.home) then return 0 end
    if not Core.IsValidObj(fe.playButtonWidget) then
        PopulatePlayButtonPointers(fe)
        if not Core.IsValidObj(fe.playButtonWidget) then return 0 end
    end

    local pbwAddr = Core.GetAddressKey(fe.playButtonWidget)
    local updated = 0

    if not Config.enabled then
        local offKey = pbwAddr .. ":" .. tostring(ConfigRev) .. ":off"
        if not force and LayoutAppliedKey == offKey then
            return 0
        end
        if Core.IsValidObj(SavedPbwPlaylistsClass) then
            Core.SafeSet(fe.playButtonWidget, "PlaylistSelectionWidgetClass", SavedPbwPlaylistsClass)
            updated = updated + 1
        end
        if Core.IsValidObj(fe.playlistSelBtn) then
            SetUpperButtonNativeClickEnabled(fe.playlistSelBtn, true)
            ClickActionModeByBtn[Core.GetAddressKey(fe.playlistSelBtn)] = "enabled"
        end
        if UpdateUpperButtonLabel(fe, LABEL_UPPER_VANILLA) then updated = updated + 1 end
        if Core.IsValidObj(fe.matchmakingInfo) then
            if SetWidgetVisibilitySafe(fe.matchmakingInfo, VIS_COLLAPSED, 1.0) then updated = updated + 1 end
        end
        if Core.IsValidObj(fe.headerBox) then
            if SetWidgetVisibilitySafe(fe.headerBox, VIS_COLLAPSED, 1.0) then updated = updated + 1 end
        end
        if Core.IsValidObj(fe.buttonSizeBox) then
            if SetWidgetVisibilitySafe(fe.buttonSizeBox, VIS_COLLAPSED, 1.0) then updated = updated + 1 end
        end
        LayoutAppliedKey = offKey
        LastUiStateKey = ""
        LastUiVerifyClock = 0.0
        if updated > 0 then
            Log("Disabled -> restored vanilla PlayButtonWidget & re-collapsed upper card.")
        end
        return updated
    end

    local hdrVal = (QMState.mode == "idle") and GetRegionDisplayString() or QMState.header_val
    local stateKey = pbwAddr .. ":" .. tostring(ConfigRev) .. ":" .. tostring(QMState.mode) .. ":" .. tostring(QMState.btn_label) .. ":" .. tostring(hdrVal)
    local nowClock = os.clock()
    if not force and LastUiStateKey == stateKey and (nowClock - LastUiVerifyClock) < 1.0 then
        return 0
    end

    -- 1) Keep "+12% XP QUICKPLAY BOOST" collapsed (standalone safety even if BetterUI : 0)
    if Core.IsValidObj(fe.activeXpBonuses) then
        if SetWidgetVisibilitySafe(fe.activeXpBonuses, VIS_COLLAPSED, 0.0) then
            updated = updated + 1
        end
    end

    -- 2) Keep Pre-P2P MatchmakingInfo card + region header + upper button visible
    if Core.IsValidObj(fe.matchmakingInfo) then
        if SetWidgetVisibilitySafe(fe.matchmakingInfo, VIS_SELF_HIT_TEST_INV, 1.0) then updated = updated + 1 end
    end
    if Core.IsValidObj(fe.headerBox) then
        if SetWidgetVisibilitySafe(fe.headerBox, VIS_SELF_HIT_TEST_INV, 1.0) then updated = updated + 1 end
    end
    if Core.IsValidObj(fe.textContext) then
        if SetWidgetVisibilitySafe(fe.textContext, VIS_SELF_HIT_TEST_INV, 1.0) then updated = updated + 1 end
    end
    if Core.IsValidObj(fe.playlistName) then
        if SetWidgetVisibilitySafe(fe.playlistName, VIS_SELF_HIT_TEST_INV, 1.0) then updated = updated + 1 end
    end
    if Core.IsValidObj(fe.buttonSizeBox) then
        if SetWidgetVisibilitySafe(fe.buttonSizeBox, VIS_SELF_HIT_TEST_INV, 1.0) then updated = updated + 1 end
    end
    if Core.IsValidObj(fe.playlistSwitcher) then
        if SetWidgetVisibilitySafe(fe.playlistSwitcher, VIS_SELF_HIT_TEST_INV, 1.0) then updated = updated + 1 end
        local okIdx, curIdx = Core.SafeCall(fe.playlistSwitcher, "GetActiveWidgetIndex")
        if not okIdx or curIdx ~= 0 then
            Core.SafeCall(fe.playlistSwitcher, "SetActiveWidgetIndex", 0)
            updated = updated + 1
        end
    end
    if Core.IsValidObj(fe.playlistSelBtn) then
        if SetWidgetVisibilitySafe(fe.playlistSelBtn, VIS_VISIBLE, 1.0) then updated = updated + 1 end
        if GetWidgetEnabled(fe.playlistSelBtn) ~= true then
            Core.SafeCall(fe.playlistSelBtn, "SetIsEnabled", true)
            Core.SafeSet(fe.playlistSelBtn, "bIsEnabled", true)
            updated = updated + 1
        end
    end

    -- 3) Rewire ONLY PlayButtonWidget's upper button (bottom PLAY button stays 100% vanilla!)
    --    Clearing PlayButtonWidget.PlaylistSelectionWidgetClass prevents SBP_Playlists_C from
    --    opening while letting PlaylistSelectionButton keep its 100% native Wwise click sound
    --    (play_sx_ui_nav_normal_select) & press animation! Only disable native click as fallback
    --    if clearing PlaylistSelectionWidgetClass ever failed.
    local curPbwCls = Core.SafeGet(fe.playButtonWidget, "PlaylistSelectionWidgetClass")
    local pbwClsCleared = not Core.IsValidObj(curPbwCls)
    if Core.IsValidObj(curPbwCls) then
        if not Core.IsValidObj(SavedPbwPlaylistsClass) then
            SavedPbwPlaylistsClass = curPbwCls
        end
        pbwClsCleared = TryClearObjectProp(fe.playButtonWidget, "PlaylistSelectionWidgetClass")
        if pbwClsCleared then updated = updated + 1 end
    end

    local desiredClickMode = pbwClsCleared and "enabled" or "disabled"
    if Core.IsValidObj(fe.playlistSelBtn) then
        local btnAddr = Core.GetAddressKey(fe.playlistSelBtn)
        if ClickActionModeByBtn[btnAddr] ~= desiredClickMode or force then
            SetUpperButtonNativeClickEnabled(fe.playlistSelBtn, desiredClickMode == "enabled")
            ClickActionModeByBtn[btnAddr] = desiredClickMode
            updated = updated + 1
        end
    end

    -- 4) Apply cohesive QuickMatch card labels (Header + Upper Button)
    if SetRichTextIfChanged(fe.textContext, QMState.header_ctx) then updated = updated + 1 end
    if SetRichTextIfChanged(fe.playlistName, hdrVal) then updated = updated + 1 end
    if UpdateUpperButtonLabel(fe, QMState.btn_label) then updated = updated + 1 end
    LastUiStateKey = stateKey
    LastUiVerifyClock = nowClock

    local onKey = pbwAddr .. ":" .. tostring(ConfigRev) .. ":on"
    if LoggedApplyForAddr ~= onKey then
        LoggedApplyForAddr = onKey
        LayoutAppliedKey = onKey
        Log(string.format(
            "UI active -> Top Card: '%s' ('%s', pbwClsCleared=%s, nativeClickAudio=%s) | Bottom Button: vanilla PLAY.",
            QMState.btn_label,
            hdrVal,
            tostring(pbwClsCleared),
            tostring(desiredClickMode == "enabled")
        ))
    elseif updated > 0 then
        DebugLog("Re-enforced QuickMatch UI (" .. tostring(updated) .. " updates).")
    end

    return updated
end

--------------------------------------------------------------------------------
-- 4. Step 3: Core QuickMatch Engine (P2P Server Browser Search, Score & Join)
--------------------------------------------------------------------------------

local function FindLiveCustomLobbyBrowserScene(fe)
    if not fe or not Core.IsValidObj(fe.root) then return nil end
    local found = nil
    local seen = {}

    local function Visit(scene, depth)
        if found or depth > 5 or not Core.IsValidObj(scene) or Core.IsTemplateWidget(scene) then return end
        local k = Core.GetAddressKey(scene)
        if seen[k] then return end
        seen[k] = true

        local full = Core.GetObjFullName(scene)
        local cls = full:match("^([^%s]+)") or ""
        if cls:find("CustomLobbyBrowser", 1, true) then
            found = scene
            return
        end

        local subStack = Core.SafeGet(scene, "SceneStackWidget")
        if Core.IsValidObj(subStack) then
            local subArr = Core.SafeGet(subStack, "SortedScenes")
            if subArr ~= nil then
                for _, sub in ipairs(Core.SnapshotTArray(subArr)) do
                    Visit(sub, depth + 1)
                end
            end
        end
    end

    local layersArr = Core.SafeGet(fe.root, "SortedSceneLayers")
    if layersArr ~= nil then
        for _, layer in ipairs(Core.SnapshotTArray(layersArr)) do
            if Core.IsValidObj(layer) then
                local stacksArr = Core.SafeGet(layer, "SortedSceneStacks")
                if stacksArr ~= nil then
                    for _, stack in ipairs(Core.SnapshotTArray(stacksArr)) do
                        if Core.IsValidObj(stack) then
                            local scenesArr = Core.SafeGet(stack, "SortedScenes")
                            if scenesArr ~= nil then
                                for _, scene in ipairs(Core.SnapshotTArray(scenesArr)) do
                                    Visit(scene, 0)
                                end
                            end
                        end
                    end
                end
            end
        end
    end
    return found
end

local function FindPopupDialogScene(fe)
    if not fe or not Core.IsValidObj(fe.root) then return nil end
    local found = nil
    local layersArr = Core.SafeGet(fe.root, "SortedSceneLayers")
    if layersArr == nil then return nil end

    for _, layer in ipairs(Core.SnapshotTArray(layersArr)) do
        if Core.IsValidObj(layer) then
            local layerFull = Core.GetObjFullName(layer)
            if layerFull:find("Popup", 1, true) then
                local stacksArr = Core.SafeGet(layer, "SortedSceneStacks")
                if stacksArr ~= nil then
                    for _, stack in ipairs(Core.SnapshotTArray(stacksArr)) do
                        if Core.IsValidObj(stack) then
                            local scenesArr = Core.SafeGet(stack, "SortedScenes")
                            if scenesArr ~= nil then
                                for _, scene in ipairs(Core.SnapshotTArray(scenesArr)) do
                                    if Core.IsValidObj(scene) and not Core.IsTemplateWidget(scene) and IsWidgetVisiblyShown(scene) then
                                        found = scene
                                    end
                                end
                            end
                        end
                    end
                end
            end
        end
    end
    return found
end

local function GetWorldSubsystemSafe(pc, classPath)
    if not Core.IsValidObj(pc) then return nil end
    local okLib, subLib = pcall(StaticFindObject, "/Script/Engine.Default__SubsystemBlueprintLibrary")
    local okCls, cls = pcall(StaticFindObject, classPath)
    if okLib and Core.IsValidObj(subLib) and okCls and Core.IsValidObj(cls) then
        local okSub, sub = Core.SafeCall(subLib, "GetWorldSubsystem", pc, cls)
        if okSub and Core.IsValidObj(sub) then return sub end
    end
    return nil
end

local function GetGameInstanceSubsystemSafe(pc, classPath)
    if not Core.IsValidObj(pc) then return nil end
    local okLib, subLib = pcall(StaticFindObject, "/Script/Engine.Default__SubsystemBlueprintLibrary")
    local okCls, cls = pcall(StaticFindObject, classPath)
    if okLib and Core.IsValidObj(subLib) and okCls and Core.IsValidObj(cls) then
        local okSub, sub = Core.SafeCall(subLib, "GetGameInstanceSubsystem", pc, cls)
        if okSub and Core.IsValidObj(sub) then return sub end
    end
    return nil
end

local function DumpClassUFunctionsSafe(clsOrObj, maxCount)
    local out = {}
    if not Core.IsValidObj(clsOrObj) then return out end
    local targetCls = clsOrObj
    local okIsCls, isCls = pcall(function() return clsOrObj:IsA("/Script/CoreUObject.Class") end)
    if not (okIsCls and isCls == true) then
        local okGet, c = pcall(function() return clsOrObj:GetClass() end)
        if okGet and Core.IsValidObj(c) then targetCls = c else return out end
    end
    local count = 0
    local limit = maxCount or 80
    pcall(function()
        targetCls:ForEachFunction(function(fn)
            if count >= limit then return true end
            if Core.IsValidObj(fn) then
                local fname = GetShortName(fn)
                local params = {}
                pcall(function()
                    fn:ForEachProperty(function(prop)
                        if Core.IsValidObj(prop) then
                            local pCls = GetClassNameSafe(prop)
                            local pName = GetShortName(prop)
                            params[#params + 1] = pCls .. " " .. pName
                        end
                    end)
                end)
                out[#out + 1] = fname .. "(" .. table.concat(params, ", ") .. ")"
                count = count + 1
            end
        end)
    end)
    table.sort(out)
    return out
end

local function ResolveBrowserSceneClass(pc)
    if Core.IsValidObj(CachedBrowserSceneClass) then
        return CachedBrowserSceneClass
    end

    -- 1) Read-only: already loaded in RAM
    local ok1, cls1 = pcall(StaticFindObject, BROWSER_SCENE_CLASS_PATH)
    if ok1 and Core.IsValidObj(cls1) then
        CachedBrowserSceneClass = cls1
        return cls1
    end

    -- 2) Read-only: read from PortalWarsUIFrontEndDataSubsystem.CustomLobbyBrowserSceneClass
    local feData = GetWorldSubsystemSafe(pc, "/Script/PortalWarsUI.PortalWarsUIFrontEndDataSubsystem")
    if Core.IsValidObj(feData) then
        local cls2 = Core.SafeGet(feData, "CustomLobbyBrowserSceneClass")
        if Core.IsValidObj(cls2) then
            CachedBrowserSceneClass = cls2
            return cls2
        end
    end

    return nil
end

local function QueryGameRegionsMap(worldCtx)
    local out = {}
    local okF, cfgCdo = pcall(StaticFindObject, "/Script/PortalWarsOnline.Default__PortalWarsRegionConfig")
    if not (okF and Core.IsValidObj(cfgCdo)) then return out, "cdo_not_found" end
    local okCall, rMap = Core.SafeCall(cfgCdo, "GetRegionsMap", worldCtx)
    if not okCall or rMap == nil then
        return out, "call_failed:" .. tostring(rMap)
    end
    local okFE = pcall(function()
        if rMap.ForEach then
            rMap:ForEach(function(k, v)
                local ks = CleanLuaStr((k and k.get) and k:get() or k)
                local vs = CleanLuaStr((v and v.get) and v:get() or v)
                if #ks > 0 then out[ks] = vs end
            end)
        elseif type(rMap) == "table" then
            for k, v in pairs(rMap) do
                local ks = CleanLuaStr(k)
                if #ks > 0 then out[ks] = CleanLuaStr(v) end
            end
        end
    end)
    return out, okFE and "ok" or "iterate_failed"
end

local function InspectLobbyDescriptionVM(entryVM)
    if not Core.IsValidObj(entryVM) then return nil end
    local cfg = Core.SafeGet(entryVM, "CustomGameLobbyConfig")
    local regionVM = Core.IsValidObj(cfg) and Core.SafeGet(cfg, "RegionVM") or nil
    local curPlayers = Core.SafeGet(entryVM, "CurrentPlayerCount")
    local info = {
        vm = entryVM,
        class = GetClassNameSafe(entryVM),
        addr = Core.GetAddressKey(entryVM),
        lobby_state = CleanLuaStr(Core.SafeGet(entryVM, "LobbyState")),
        current_players = (type(curPlayers) == "number") and curPlayers or 0,
        leader = CleanLuaStr(Core.SafeGet(entryVM, "LobbyLeaderDisplayName")),
        lobby_name = "",
        lobby_code = "",
        join_policy = JOIN_POLICY_UNKNOWN,
        max_players = 0,
        region_id = "",
        region_text = "",
    }
    if Core.IsValidObj(cfg) then
        info.lobby_name = CleanLuaStr(Core.SafeGet(cfg, "LobbyName"))
        info.lobby_code = CleanLuaStr(Core.SafeGet(cfg, "LobbyCode"))
        local jp = Core.SafeGet(cfg, "JoinPolicy")
        info.join_policy = (type(jp) == "number") and jp or JOIN_POLICY_UNKNOWN
        local mp = Core.SafeGet(cfg, "MaxPlayerCount")
        info.max_players = (type(mp) == "number") and mp or 0
    end
    if Core.IsValidObj(regionVM) then
        info.region_id = CleanLuaStr(Core.SafeGet(regionVM, "RegionId"))
        info.region_text = CleanLuaStr(Core.SafeGet(regionVM, "Text"))
    end
    return info
end

local function IsLobbyInProgress(lobbyStateStr)
    local s = NormalizeRegionToken(lobbyStateStr)
    if #s == 0 then return false end
    if s:find("lobby", 1, true) or s:find("wait", 1, true) or s:find("staging", 1, true) or s:find("pre", 1, true) then
        return false
    end
    if s:find("in game", 1, true)
        or s:find("in-game", 1, true)
        or s:find("in progress", 1, true)
        or s:find("playing", 1, true)
        or s:find("active", 1, true)
        or s:find("match", 1, true)
    then
        return true
    end
    return false
end

--- Evaluates a list of LobbyDescriptionVMs using strict Hard Filters + Region Priority + Scoring.
--- Returns `(winnerInfoOrNil, evaluatedRecords)`.
local function EvaluateLobbies(lobbyVMs, priorityList, forcedRegionLabel)
    local explicitRegions = IsExplicitRegionConfig()
    local inProgressBonus = tonumber(Config.in_progress_bonus) or 2
    local records = {}
    local anyHasRegion = false

    for i, entryVM in ipairs(lobbyVMs) do
        local info = InspectLobbyDescriptionVM(entryVM)
        if info then
            info.index = i
            if #info.region_id > 0 or #info.region_text > 0 then
                anyHasRegion = true
            end
            records[#records + 1] = info
        end
    end

    local best = nil
    for _, rec in ipairs(records) do
        rec.join_policy_name = JOIN_POLICY_NAMES[rec.join_policy] or tostring(rec.join_policy)
        rec.in_progress = IsLobbyInProgress(rec.lobby_state)

        -- Hard Filter 1: Public only (reject InviteOnly=2 and Closed=3; Steam P2P open lobbies report 0=Unknown while HidePrivate is active)
        if rec.join_policy == JOIN_POLICY_INVITE_ONLY or rec.join_policy == JOIN_POLICY_CLOSED then
            rec.eligible = false
            rec.reject_reason = "not_public(" .. rec.join_policy_name .. ")"
            rec.score = -1
        -- Hard Filter 2: At least 1 free player slot
        elseif rec.max_players <= 0 or rec.current_players >= rec.max_players then
            rec.eligible = false
            rec.reject_reason = string.format("full_or_invalid(%d/%d)", rec.current_players, rec.max_players)
            rec.score = -1
        else
            -- Region priority assignment
            local bucket = nil
            local matchedRegion = nil
            if forcedRegionLabel then
                for idx, target in ipairs(priorityList) do
                    if NormalizeRegionToken(target) == NormalizeRegionToken(forcedRegionLabel) then
                        bucket = idx
                        matchedRegion = target
                        break
                    end
                end
                bucket = bucket or 1
                matchedRegion = matchedRegion or forcedRegionLabel
            elseif not anyHasRegion then
                -- P2P lobbies carry no RegionVM tag at all -> treat all as primary bucket
                bucket = 1
                matchedRegion = "P2P/Global"
            else
                bucket, matchedRegion = MatchRegionPriority(rec.region_id, rec.region_text, priorityList)
                if not bucket then
                    if not explicitRegions then
                        -- Auto mode: keep untagged/other regions as lowest-priority fallback
                        bucket = #priorityList + 1
                        matchedRegion = (#rec.region_text > 0 and rec.region_text)
                            or (#rec.region_id > 0 and rec.region_id)
                            or "Other"
                    elseif #rec.region_id == 0 and #rec.region_text == 0 then
                        -- Explicit region list, but this single P2P lobby has blank region -> lowest fallback
                        bucket = #priorityList + 1
                        matchedRegion = "Untagged"
                    end
                end
            end

            if not bucket then
                rec.eligible = false
                rec.reject_reason = "region_excluded(" .. ((#rec.region_id > 0 and rec.region_id) or rec.region_text) .. ")"
                rec.score = -1
            else
                rec.eligible = true
                rec.reject_reason = ""
                rec.region_bucket = bucket
                rec.matched_region = matchedRegion
                rec.score = rec.current_players + (rec.in_progress and inProgressBonus or 0)

                local isBetter = false
                if best == nil then
                    isBetter = true
                elseif rec.region_bucket < best.region_bucket then
                    isBetter = true
                elseif rec.region_bucket == best.region_bucket then
                    if rec.score > best.score then
                        isBetter = true
                    elseif rec.score == best.score and rec.current_players > best.current_players then
                        isBetter = true
                    end
                end
                if isBetter then
                    best = rec
                end
            end
        end
    end

    return best, records
end

local function CloseHiddenBrowserIfOwned()
    local scene = SearchJob.browserScene
    local owned = SearchJob.openedByUs
    SearchJob.browserScene = nil
    SearchJob.openedByUs = false
    if owned and Core.IsValidObj(scene) then
        Core.SafeCall(scene, "CloseScene", true)
    end
end

local function RevealBrowserAsFallback(fe, pc)
    local scene = SearchJob.browserScene
    if Core.IsValidObj(scene) then
        if not IsWidgetVisiblyShown(scene) then
            Core.SafeSet(scene, "NumPostBufferBlurLayers", SearchJob.origBlurLayers or 1)
            SetWidgetVisibilitySafe(scene, VIS_VISIBLE, 1.0)
            Core.SafeCall(scene, "ShowScene", false)
        end
        -- Hand ownership to the player so they can browse & close it normally
        SearchJob.browserScene = nil
        SearchJob.openedByUs = false
        Log("Fallback (open_browser): Custom Lobby Browser is open for manual browsing.")
        return true
    end
    Log("WARNING: Fallback (open_browser) — no live CustomLobbyBrowser scene available.")
    return false
end

local function ShowNoGamesPopup(pc)
    if not Core.IsValidObj(pc) then return false end
    local okLib, dlgLib = pcall(StaticFindObject, "/Script/UI1047.Default__UI1047DialogLibrary")
    if not (okLib and Core.IsValidObj(dlgLib)) then
        Log("WARNING: Default__UI1047DialogLibrary not found for native popup.")
        return false
    end

    local titleFT = Core.MakeFText("QUICK MATCH")
    local msgFT   = Core.MakeFText("No active public matches found right now.")

    -- Prefer OpenErrorDialog (takes ONLY PC + FText + FText — zero UStruct marshalling!)
    local okErr, errScene = Core.SafeCall(dlgLib, "OpenErrorDialog", pc, titleFT, msgFT)
    if okErr and Core.IsValidObj(errScene) then
        Log("Showed native popup via UI1047DialogLibrary:OpenErrorDialog.")
        return true
    end

    Log("WARNING: UI1047DialogLibrary:OpenErrorDialog failed (" .. tostring(errScene) .. ").")
    return false
end

local CUSTOM_GAMES_PLAYLIST_TAG = { TagName = FName("UI.MainMenu.Playlists.CustomGames") }

--- Opens (via native PortalWarsUIFrontEndDataSubsystem) or reuses SBP_CustomLobbyBrowser_V2.
--- Returns `(browserSceneOrNil, openedByUs, statusStr)` — scene may appear 1 frame later after broadcast!
local function RequestBrowserSceneNative(fe, pc)
    if not fe or not Core.IsValidObj(fe.sceneManager) then
        return nil, false, "no_scene_manager"
    end

    -- 1) Reuse already-live CustomLobbyBrowser if present
    local existing = FindLiveCustomLobbyBrowserScene(fe)
    if Core.IsValidObj(existing) then
        return existing, false, "reused_live"
    end

    local browserCls = ResolveBrowserSceneClass(pc)
    if Core.IsValidObj(browserCls) then
        local okFind, foundViaSM = Core.SafeCall(fe.sceneManager, "FindSceneOfClass", browserCls)
        if okFind and Core.IsValidObj(foundViaSM) then
            return foundViaSM, false, "reused_sm"
        end
    end

    -- 2) Trigger the exact native C++ Custom Games open path on PortalWarsUIFrontEndDataSubsystem!
    local feDataSub = GetWorldSubsystemSafe(pc, "/Script/PortalWarsUI.PortalWarsUIFrontEndDataSubsystem")
    if not Core.IsValidObj(feDataSub) then
        return nil, false, "no_frontend_data_sub"
    end

    Log("[Step 3] Calling FrontEndDataSubsystem:BroadcastCustomPlaylistSelected('UI.MainMenu.Playlists.CustomGames')...")
    local okCast, castErr = Core.SafeCall(feDataSub, "BroadcastCustomPlaylistSelected", CUSTOM_GAMES_PLAYLIST_TAG)
    if not okCast then
        return nil, false, "broadcast_failed:" .. tostring(castErr)
    end

    -- Check if SBP_CustomLobbyBrowser_V2_C was constructed synchronously on this frame
    local immediate = FindLiveCustomLobbyBrowserScene(fe)
    if not Core.IsValidObj(immediate) and Core.IsValidObj(browserCls) then
        local okF2, f2 = Core.SafeCall(fe.sceneManager, "FindSceneOfClass", browserCls)
        if okF2 and Core.IsValidObj(f2) then immediate = f2 end
    end

    if Core.IsValidObj(immediate) then
        -- Hide silently ONLY if MainMenu is still visible behind it (avoid blank background!)
        if Core.IsValidObj(fe.mainMenu) and IsWidgetVisiblyShown(fe.mainMenu) then
            local origBlur = Core.SafeGet(immediate, "NumPostBufferBlurLayers")
            SearchJob.origBlurLayers = (type(origBlur) == "number") and origBlur or 1
            Core.SafeSet(immediate, "NumPostBufferBlurLayers", 0)
            SetWidgetVisibilitySafe(immediate, VIS_COLLAPSED, 0.0)
        end
        return immediate, true, "opened_native_sync"
    end

    return nil, true, "opened_native_async"
end

--- Watches UI.Scene.Layer.Popup briefly after OnCustomLobbyDescriptionSelected() in case
--- the game opens a native "ARE YOU SURE YOU WANT TO JOIN THIS LOBBY?" confirmation popup.
local function WatchForJoinConfirmationPopup(mySeq)
    local startedAt = os.clock()
    Core.LoopGameThread(150, function()
        if SearchJob.seq ~= mySeq then return true end
        local fe, isFE = GetFrontEndContext(false)
        if not isFE or not fe then
            return true -- Traveled into lobby/match!
        end
        if (os.clock() - startedAt) > 2.2 then
            return true
        end

        local dlg = FindPopupDialogScene(fe)
        if not Core.IsValidObj(dlg) then
            return false
        end

        local dVM = Core.SafeGet(dlg, "DataContext")
        if not Core.IsValidObj(dVM) then
            return false
        end

        local title = CleanLuaStr(Core.SafeGet(dVM, "Title")):upper()
        if not title:find("JOIN", 1, true) then
            return false
        end

        -- Found native Join Confirmation dialog! Inspect ButtonViewModels and auto-confirm.
        local btnVMs = Core.SafeGet(dVM, "ButtonViewModels")
        if btnVMs ~= nil then
            local snap = Core.SnapshotTArray(btnVMs)
            for idx, bVM in ipairs(snap) do
                if Core.IsValidObj(bVM) then
                    local bLbl = CleanLuaStr(Core.SafeGet(bVM, "ButtonLabel")):upper()
                    DebugLog(string.format("JoinConfirmDialog button[%d]: '%s'", idx, bLbl))
                    if bLbl == "JOIN" or bLbl == "YES" or bLbl == "CONFIRM" or bLbl == "ACCEPT" or bLbl == "OK" then
                        local okClick = Core.SafeCall(bVM, "OnClicked")
                            or Core.SafeCall(bVM, "TriggerOnClicked")
                            or Core.SafeCall(bVM, "Invoke")
                            or Core.SafeCall(bVM, "Execute")
                        if okClick then
                            Log("Auto-confirmed native Join Lobby popup ('" .. bLbl .. "').")
                            return true
                        end
                    end
                end
            end
        end

        -- Fallback: check rendered button widgets in ButtonList_Horizontal / ButtonList_Vertical
        for _, listProp in ipairs({ "ButtonList_Horizontal", "ButtonList_Vertical" }) do
            local listW = Core.SafeGet(dlg, listProp)
            if Core.IsValidObj(listW) then
                local okEntries, entries = Core.SafeCall(listW, "GetDisplayedEntryWidgets")
                if okEntries and entries ~= nil then
                    for _, w in ipairs(Core.SnapshotTArray(entries)) do
                        if Core.IsValidObj(w) then
                            local wBtn = Core.SafeGet(w, "Button") or w
                            local lblW = Core.SafeGet(wBtn, "Label") or Core.SafeGet(w, "Label")
                            local lbl = StripRichTextTags(ReadTextSafe(lblW) or ""):upper()
                            if lbl == "JOIN" or lbl == "YES" or lbl == "CONFIRM" or lbl == "ACCEPT" then
                                local okTrig = Core.SafeCall(wBtn, "TriggerOnClicked")
                                    or Core.SafeCall(wBtn, "OnClicked")
                                    or Core.SafeCall(w, "TriggerOnClicked")
                                if okTrig then
                                    Log("Auto-confirmed native Join Lobby popup widget ('" .. lbl .. "').")
                                    return true
                                end
                            end
                        end
                    end
                end
            end
        end

        Log("Native Join Lobby confirmation popup detected ('" .. title .. "'); awaiting user confirmation.")
        return true
    end)
end

CancelActiveSearch = function(reason)
    SearchJob.active = false
    SearchJob.seq = SearchJob.seq + 1
    CloseHiddenBrowserIfOwned()
    if reason ~= "left_frontend" then
        ResetStatusToIdle()
    end
    DebugLog("Cancelled active QuickMatch search (" .. tostring(reason) .. ").")
end

local function RecordSearchResult(mode, priorityList, records, winner, metaExtra)
    local serializable = {}
    for _, r in ipairs(records) do
        serializable[#serializable + 1] = {
            index = r.index,
            lobby_name = r.lobby_name,
            lobby_code = r.lobby_code,
            leader = r.leader,
            region_id = r.region_id,
            region_text = r.region_text,
            matched_region = r.matched_region or "",
            region_bucket = r.region_bucket or 0,
            current_players = r.current_players,
            max_players = r.max_players,
            join_policy = r.join_policy,
            join_policy_name = r.join_policy_name,
            lobby_state = r.lobby_state,
            in_progress = r.in_progress,
            eligible = r.eligible,
            reject_reason = r.reject_reason,
            score = r.score,
        }
    end
    LastSearchResult = {
        mode = mode,
        clock = tonumber(string.format("%.2f", os.clock())),
        region_priority = priorityList,
        in_progress_bonus = tonumber(Config.in_progress_bonus) or 2,
        total_lobbies = #serializable,
        winner = winner and {
            lobby_name = winner.lobby_name,
            region_id = winner.region_id,
            region_text = winner.region_text,
            matched_region = winner.matched_region,
            current_players = winner.current_players,
            max_players = winner.max_players,
            lobby_state = winner.lobby_state,
            score = winner.score,
        } or nil,
        lobbies = serializable,
        meta = metaExtra or {},
    }
end

local function LogEvaluatedLobbies(records, winner, headerTag)
    Log(string.format("=== QuickMatch %s: %d lobbies discovered ===", tostring(headerTag), #records))
    for _, r in ipairs(records) do
        local regStr = (#r.region_text > 0 and r.region_text) or (#r.region_id > 0 and r.region_id) or "(none)"
        local statusStr = r.eligible
            and string.format("ELIGIBLE [bucket=%d:%s, score=%d]", r.region_bucket, tostring(r.matched_region), r.score)
            or ("REJECTED [" .. tostring(r.reject_reason) .. "]")
        Log(string.format("  #%d '%s' | Region=%s | %d/%d | %s | State='%s' | %s",
            r.index,
            (#r.lobby_name > 0 and r.lobby_name or "(unnamed)"),
            regStr,
            r.current_players,
            r.max_players,
            r.join_policy_name,
            (#r.lobby_state > 0 and r.lobby_state or "?"),
            statusStr))
    end
    if winner then
        Log(string.format("  >>> WINNER: '%s' (%d/%d, State='%s', Bucket=%d:%s, Score=%d)",
            (#winner.lobby_name > 0 and winner.lobby_name or "(unnamed)"),
            winner.current_players,
            winner.max_players,
            winner.lobby_state,
            winner.region_bucket,
            tostring(winner.matched_region),
            winner.score))
    else
        Log("  >>> WINNER: NONE (no eligible public matches found)")
    end
end

--- Builds an optional sequential per-region fallback queue ONLY when GetRegionsMap returns real keys.
local function BuildPerRegionFallbackQueue(regionsMap, priorityList)
    local mapKeys = {}
    for k, v in pairs(regionsMap or {}) do
        mapKeys[#mapKeys + 1] = { id = k, label = v }
    end
    if #mapKeys == 0 then return {} end

    local queue = {}
    local used = {}
    for _, target in ipairs(priorityList) do
        local tNorm = NormalizeRegionToken(target)
        for _, entry in ipairs(mapKeys) do
            if not used[entry.id] then
                if DoesRegionMatchTarget(NormalizeRegionToken(entry.id), tNorm)
                    or DoesRegionMatchTarget(NormalizeRegionToken(entry.label), tNorm)
                then
                    used[entry.id] = true
                    queue[#queue + 1] = { region_id = entry.id, display = target:upper(), priority_label = target }
                end
            end
        end
    end
    return queue
end

StartQuickMatchSearch = function(mode, sourceTag)
    if not Config.enabled then return end
    if SearchJob.active then
        Log("QuickMatch search already in progress — ignoring duplicate request (" .. tostring(sourceTag) .. ").")
        return
    end

    local fe, isFE, pc = GetFrontEndContext(false)
    if not isFE or not fe or not Core.IsValidObj(pc) then
        Log("QuickMatch can only run from the Main Menu / FrontEnd.")
        if mode == "test" then
            Core.ChatLocal(MOD_NAME, "QuickMatch test can only run from the Main Menu / FrontEnd.")
        end
        return
    end

    SearchJob.active = true
    SearchJob.seq = SearchJob.seq + 1
    SearchJob.mode = mode or "join"
    local mySeq = SearchJob.seq

    local priorityList = GetRegionPriorityList()
    local firstRegion = (priorityList[1] or "EU"):upper()
    local timeoutSec = tonumber(Config.search_timeout_sec) or 8
    if timeoutSec < 2 then timeoutSec = 2 end

    Core.RecordEvent(MOD_NAME, "search_start", {
        mode = SearchJob.mode,
        source = tostring(sourceTag),
        region_priority = GetRegionDisplayString(),
    })

    Log(string.format("Starting QuickMatch (%s, via %s) | Priority: %s | Timeout: %.1fs",
        SearchJob.mode,
        tostring(sourceTag),
        GetRegionDisplayString(),
        timeoutSec))

    SetStatusDisplay("searching", LABEL_HEADER_ACTIVE, "SEARCHING " .. firstRegion .. "...", LABEL_QM_BTN_SEARCHING)

    local browserScene, openedByUs, acqStatus = RequestBrowserSceneNative(fe, pc)
    if acqStatus ~= "reused_live"
        and acqStatus ~= "reused_sm"
        and acqStatus ~= "opened_native_sync"
        and acqStatus ~= "opened_native_async"
    then
        Log("ERROR: Could not open Custom Lobby Browser (" .. tostring(acqStatus) .. ").")
        Core.RecordEvent(MOD_NAME, "search_error", { reason = tostring(acqStatus), mode = SearchJob.mode })
        SearchJob.active = false
        ResetStatusToIdle()
        if SearchJob.mode == "join" then
            ShowNoGamesPopup(pc)
        else
            Core.ChatLocal(MOD_NAME, "Dry-run failed: could not open Custom Lobby Browser (" .. tostring(acqStatus) .. ").")
        end
        return
    end

    SearchJob.browserScene = browserScene
    SearchJob.openedByUs = openedByUs
    local hidBrowserSilently = false
    if Core.IsValidObj(browserScene) and openedByUs and Core.IsValidObj(fe.mainMenu) and IsWidgetVisiblyShown(fe.mainMenu) then
        hidBrowserSilently = true
    end
    Log("[Step 3] Browser acquire status: " .. tostring(acqStatus) .. " (silent=" .. tostring(hidBrowserSilently) .. ")")

    local regionsMap = QueryGameRegionsMap(pc)
    local perRegionQueue = BuildPerRegionFallbackQueue(regionsMap, priorityList)

    -- Runs one browser refresh pass with a given regionFilterStr ("" = All Regions / default).
    local function RunRefreshPass(regionFilterStr, displayLabel, forcedPriorityLabel, nextQueueIdx, needManualRefresh)
        if SearchJob.seq ~= mySeq then return end
        local curFe, curIsFE = GetFrontEndContext(false)
        if not curIsFE or not curFe or not Core.IsValidObj(browserScene) then
            CancelActiveSearch("scene_or_frontend_lost")
            return
        end

        if hidBrowserSilently then
            SetWidgetVisibilitySafe(browserScene, VIS_COLLAPSED, 0.0)
        end

        if displayLabel and #displayLabel > 0 then
            SetStatusDisplay("searching", LABEL_HEADER_ACTIVE, "SEARCHING " .. displayLabel .. "...", LABEL_QM_BTN_SEARCHING)
        end

        if needManualRefresh then
            if regionFilterStr and #regionFilterStr > 0 then
                Core.SafeCall(browserScene, "SetFilterRegion", tostring(regionFilterStr))
            end
            local okRefresh = Core.SafeCall(browserScene, "RefreshCustomLobbyListAsync")
            Log(string.format("[Step 3] Triggered RefreshCustomLobbyListAsync(region='%s', ok=%s)",
                tostring(regionFilterStr or ""), tostring(okRefresh)))
        end

        local passStart = os.clock()
        local sawRefreshing = false
        local triggeredFallbackRefresh = false

        Core.LoopGameThread(150, function()
            if SearchJob.seq ~= mySeq then return true end
            local pollFe, pollIsFE, pollPc = GetFrontEndContext(false)
            if not pollIsFE or not pollFe or not Core.IsValidObj(browserScene) then
                CancelActiveSearch("lost_during_poll")
                return true
            end

            if hidBrowserSilently then
                SetWidgetVisibilitySafe(browserScene, VIS_COLLAPSED, 0.0)
            end

            local bVM = Core.SafeGet(browserScene, "DataContext")
            local isRefreshing = Core.IsValidObj(bVM) and (Core.SafeGet(bVM, "bIsListRefreshing") == true) or false
            if isRefreshing then
                sawRefreshing = true
            end

            local elapsed = os.clock() - passStart

            -- If BroadcastCustomPlaylistSelected opened the browser without auto-starting a refresh, kick it once at 0.45s
            if not needManualRefresh and not sawRefreshing and not triggeredFallbackRefresh and elapsed >= 0.45 and Core.IsValidObj(bVM) then
                local arr0 = Core.SafeGet(bVM, "CustomLobbyVMs")
                local snap0 = (arr0 ~= nil) and Core.SnapshotTArray(arr0) or {}
                if #snap0 == 0 then
                    triggeredFallbackRefresh = true
                    local okR = Core.SafeCall(browserScene, "RefreshCustomLobbyListAsync")
                    Log("[Step 3] Triggered follow-up RefreshCustomLobbyListAsync() -> ok=" .. tostring(okR))
                    return false
                end
            end

            local timedOut = (elapsed >= timeoutSec)
            local minWait = triggeredFallbackRefresh and 1.6 or 1.25
            local finished = (sawRefreshing and not isRefreshing)
                or (not sawRefreshing and elapsed >= minWait and not isRefreshing)

            if not finished and not timedOut then
                return false -- keep polling every 150ms
            end

            -- Snapshot results safely on GameThread
            local lobbyVMs = {}
            if Core.IsValidObj(bVM) then
                local arr = Core.SafeGet(bVM, "CustomLobbyVMs")
                if arr ~= nil then
                    lobbyVMs = Core.SnapshotTArray(arr)
                end
            end

            Log(string.format("[Step 3] Refresh pass done (region='%s', elapsed=%.2fs, timedOut=%s, sawRefreshing=%s, rawLobbies=%d)",
                tostring(regionFilterStr or ""), elapsed, tostring(timedOut), tostring(sawRefreshing), #lobbyVMs))

            local winner, records = EvaluateLobbies(lobbyVMs, priorityList, forcedPriorityLabel)

            -- If unfiltered pass returned 0 lobbies AND we have explicit game region keys, try per-region fallback
            if not winner and nextQueueIdx <= #perRegionQueue then
                local nextItem = perRegionQueue[nextQueueIdx]
                Log(string.format("No eligible lobby in pass (region='%s'); falling back to %s (%s)...",
                    tostring(regionFilterStr or "ALL"), nextItem.display, nextItem.region_id))
                RunRefreshPass(nextItem.region_id, nextItem.display, nextItem.priority_label, nextQueueIdx + 1, true)
                return true
            end

            -- Finalize!
            LogEvaluatedLobbies(records, winner, SearchJob.mode == "test" and "DRY-RUN TEST" or "SEARCH")
            RecordSearchResult(SearchJob.mode, priorityList, records, winner, {
                elapsed_sec = tonumber(string.format("%.2f", elapsed)),
                timed_out = timedOut,
                saw_refreshing = sawRefreshing,
                region_filter = tostring(regionFilterStr or ""),
                acquire_status = acqStatus,
            })

            Core.RecordEvent(MOD_NAME, "search_result", {
                mode = SearchJob.mode,
                lobbies = #records,
                winner = winner and (winner.lobby_name or "(unnamed)") or "none",
                score = winner and winner.score or 0,
                elapsed_sec = tonumber(string.format("%.2f", elapsed)),
                timed_out = timedOut,
            })

            if SearchJob.mode == "test" then
                SearchJob.active = false
                CloseHiddenBrowserIfOwned()
                ResetStatusToIdle()
                if winner then
                    Core.ChatLocal(MOD_NAME, string.format(
                        "Dry-run: %d lobbies -> Winner '%s' (%d/%d, %s, score=%d). Run /inspect QuickMatch browser for full dump.",
                        #records,
                        (#winner.lobby_name > 0 and winner.lobby_name or "(unnamed)"),
                        winner.current_players, winner.max_players,
                        tostring(winner.matched_region or winner.region_text or "?"),
                        winner.score))
                else
                    Core.ChatLocal(MOD_NAME, string.format(
                        "Dry-run: %d lobbies -> No eligible public lobby found. Run /inspect QuickMatch browser for details.",
                        #records))
                end
                Log("Dry-run test complete (no join triggered). Run /inspect QuickMatch browser to save JSON.")
                return true
            end

            -- Mode == "join"
            if winner and Core.IsValidObj(winner.vm) then
                local shortName = (#winner.lobby_name > 0) and winner.lobby_name or "MATCH"
                if #shortName > 22 then shortName = shortName:sub(1, 22) .. "..." end
                SetStatusDisplay("joining", LABEL_HEADER_ACTIVE, "JOINING " .. shortName:upper(), LABEL_QM_BTN_JOINING)

                Log(string.format("Joining winning lobby '%s' (%d/%d, %s, score=%d) via OnCustomLobbyDescriptionSelected()...",
                    shortName, winner.current_players, winner.max_players, winner.lobby_state, winner.score))

                local okJoin, joinErr = Core.SafeCall(winner.vm, "OnCustomLobbyDescriptionSelected")
                if not okJoin then
                    Log("ERROR: OnCustomLobbyDescriptionSelected() failed: " .. tostring(joinErr))
                    SearchJob.active = false
                    CloseHiddenBrowserIfOwned()
                    ResetStatusToIdle()
                    Core.DelayGameThread(150, function()
                        local _, isStillFE, endPc = GetFrontEndContext(false)
                        if isStillFE and Core.IsValidObj(endPc) then ShowNoGamesPopup(endPc) end
                    end)
                    return true
                end

                -- Watch for optional native Join Confirmation popup (auto-confirm if shown)
                WatchForJoinConfirmationPopup(mySeq)

                -- Keep browser alive briefly while the async join request settles, then clean up if still in FrontEnd
                Core.DelayGameThread(4500, function()
                    if SearchJob.seq ~= mySeq then return end
                    SearchJob.active = false
                    local endFe, endIsFE = GetFrontEndContext(false)
                    if endIsFE and endFe then
                        CloseHiddenBrowserIfOwned()
                        ResetStatusToIdle()
                    end
                end)
                return true
            end

            -- No eligible public lobbies found anywhere!
            SearchJob.active = false
            ResetStatusToIdle()
            local fbMode = tostring(Config.fallback_mode or "popup"):lower()
            if fbMode == "open_browser" then
                RevealBrowserAsFallback(pollFe, pollPc)
            else
                CloseHiddenBrowserIfOwned()
                Core.DelayGameThread(180, function()
                    local _, isStillFE, endPc = GetFrontEndContext(false)
                    if isStillFE and Core.IsValidObj(endPc) then
                        ShowNoGamesPopup(endPc)
                    end
                end)
            end
            return true
        end)
    end

    -- Wait for browserScene (if async) and its DataContext, then kick off evaluation!
    if Core.IsValidObj(browserScene) and Core.IsValidObj(Core.SafeGet(browserScene, "DataContext")) then
        RunRefreshPass("", firstRegion, nil, 1, not openedByUs)
    else
        local waitStart = os.clock()
        local browserCls = ResolveBrowserSceneClass(pc)
        Core.LoopGameThread(100, function()
            if SearchJob.seq ~= mySeq then return true end
            local wFe, wIsFE, wPc = GetFrontEndContext(false)
            if not wIsFE or not wFe then
                CancelActiveSearch("left_frontend_waiting_browser")
                return true
            end

            if not Core.IsValidObj(browserScene) then
                browserScene = FindLiveCustomLobbyBrowserScene(wFe)
                if not Core.IsValidObj(browserScene) and Core.IsValidObj(browserCls) and Core.IsValidObj(wFe.sceneManager) then
                    local okF, fScene = Core.SafeCall(wFe.sceneManager, "FindSceneOfClass", browserCls)
                    if okF and Core.IsValidObj(fScene) then browserScene = fScene end
                end
                if Core.IsValidObj(browserScene) then
                    SearchJob.browserScene = browserScene
                    if openedByUs and Core.IsValidObj(wFe.mainMenu) and IsWidgetVisiblyShown(wFe.mainMenu) then
                        hidBrowserSilently = true
                        local origBlur = Core.SafeGet(browserScene, "NumPostBufferBlurLayers")
                        SearchJob.origBlurLayers = (type(origBlur) == "number") and origBlur or 1
                        Core.SafeSet(browserScene, "NumPostBufferBlurLayers", 0)
                        SetWidgetVisibilitySafe(browserScene, VIS_COLLAPSED, 0.0)
                    end
                    Log("[Step 3] Async CustomLobbyBrowser located: " .. Core.GetObjFullName(browserScene))
                end
            end

            if Core.IsValidObj(browserScene) and Core.IsValidObj(Core.SafeGet(browserScene, "DataContext")) then
                RunRefreshPass("", firstRegion, nil, 1, not openedByUs)
                return true
            end

            if (os.clock() - waitStart) >= 3.0 then
                Log("WARNING: Timed out waiting for SBP_CustomLobbyBrowser_V2 / DataContext after BroadcastCustomPlaylistSelected.")
                SearchJob.active = false
                CloseHiddenBrowserIfOwned()
                ResetStatusToIdle()
                if SearchJob.mode == "join" and Core.IsValidObj(wPc) then
                    ShowNoGamesPopup(wPc)
                end
                return true
            end
            return false
        end)
    end
end

local function OnQuickMatchButtonClicked(sourceTag)
    if not Config.enabled then return end
    local now = os.clock()
    if (now - LastClickClock) < 0.50 then
        return
    end
    LastClickClock = now

    QMState.click_count = QMState.click_count + 1

    -- If triggered via keyboard/chat or fallback suppressed-click mode, play the click sound manually
    local btnAddr = Core.IsValidObj(CachedFE.playlistSelBtn) and Core.GetAddressKey(CachedFE.playlistSelBtn) or ""
    if sourceTag ~= "LMB:IsHovered" and sourceTag ~= "PollHover:LMB"
        or ClickActionModeByBtn[btnAddr] == "disabled"
    then
        if Core.IsValidObj(CachedFE.playlistSelBtn) then
            local snd = Core.SafeGet(CachedFE.playlistSelBtn, "ClickedSound")
            if Core.IsValidObj(snd) then
                Core.SafeCall(CachedFE.playlistSelBtn, "PlayUIAudio", snd)
            end
        end
    end

    StartQuickMatchSearch("join", sourceTag)
end

--------------------------------------------------------------------------------
-- 5. Centralized Inspector (`/inspect QuickMatch [browser]`)
--------------------------------------------------------------------------------

local function BuildInspectSnapshot(modeArg)
    local mode = Core.Trim(tostring(modeArg or "default")):lower()
    if mode == "" then mode = "default" end
    local includeBrowserDetails = (mode == "browser" or mode == "full" or mode == "all")

    local fe, isFE, pc = GetFrontEndContext(true)

    local lastSummary = nil
    if LastSearchResult then
        lastSummary = {
            mode = LastSearchResult.mode,
            clock = LastSearchResult.clock,
            total_lobbies = LastSearchResult.total_lobbies,
            winner = LastSearchResult.winner,
            meta = LastSearchResult.meta,
        }
        if includeBrowserDetails then
            lastSummary.lobbies = LastSearchResult.lobbies
        end
    end

    local snap = {
        mode = mode,
        phase = "Step 3 (Full QuickMatch Engine)",
        config = {
            enabled = Config.enabled == true,
            region_priority = Config.region_priority,
            in_progress_bonus = tonumber(Config.in_progress_bonus) or 2,
            fallback_mode = tostring(Config.fallback_mode),
            search_timeout_sec = tonumber(Config.search_timeout_sec) or 8,
            debug = Config.debug == true,
        },
        state = {
            is_frontend = isFE,
            utc_offset_hours = GetLocalUtcOffsetHours(),
            region_priority_resolved = GetRegionPriorityList(),
            region_display = GetRegionDisplayString(),
            qm_mode = QMState.mode,
            qm_click_count = QMState.click_count,
            search_active = SearchJob.active,
            pc = Core.IsValidObj(pc) and Core.GetObjFullName(pc) or "nil",
            hud = (fe and Core.IsValidObj(fe.hud)) and Core.GetObjFullName(fe.hud) or "nil",
            home_screen = (fe and Core.IsValidObj(fe.home)) and Core.GetObjFullName(fe.home) or "nil",
        },
        play_button_state = {},
        last_search_result = lastSummary,
        server_browser_live = {},
    }

    if fe and Core.IsValidObj(fe.playButtonWidget) then
        local pbw = fe.playButtonWidget
        local btnAddr = Core.IsValidObj(fe.playlistSelBtn) and Core.GetAddressKey(fe.playlistSelBtn) or ""
        snap.play_button_state = {
            active_xp_bonuses_vis = Core.IsValidObj(fe.activeXpBonuses) and GetWidgetVisibility(fe.activeXpBonuses) or "nil",
            matchmaking_info_vis = Core.IsValidObj(fe.matchmakingInfo) and GetWidgetVisibility(fe.matchmakingInfo) or "nil",
            text_context = ReadTextSafe(fe.textContext) or "",
            playlist_name = ReadTextSafe(fe.playlistName) or "",
            upper_btn_label = Core.IsValidObj(fe.playlistSelLabel) and (ReadTextSafe(fe.playlistSelLabel) or "") or "",
            upper_btn_enabled = Core.IsValidObj(fe.playlistSelBtn) and GetWidgetEnabled(fe.playlistSelBtn) or "nil",
            upper_btn_click_mode = ClickActionModeByBtn[btnAddr] or "unknown",
            pbw_playlist_class = Core.GetObjFullName(Core.SafeGet(pbw, "PlaylistSelectionWidgetClass")),
            mmbtn_playlist_class = Core.IsValidObj(fe.matchmakingBtn)
                and Core.GetObjFullName(Core.SafeGet(fe.matchmakingBtn, "PlaylistSelectionWidgetClass")) or "nil",
            saved_pbw_playlist_class = Core.IsValidObj(SavedPbwPlaylistsClass)
                and Core.GetObjFullName(SavedPbwPlaylistsClass) or "nil",
        }
    end

    local browserScene = FindLiveCustomLobbyBrowserScene(fe)
    if Core.IsValidObj(browserScene) then
        local bVM = Core.SafeGet(browserScene, "DataContext")
        local lobbiesOut = {}
        local rawCount = 0
        if Core.IsValidObj(bVM) then
            local arr = Core.SafeGet(bVM, "CustomLobbyVMs")
            if arr ~= nil then
                local arrSnap = Core.SnapshotTArray(arr)
                rawCount = #arrSnap
                if includeBrowserDetails then
                    for i = 1, math.min(#arrSnap, 25) do
                        local info = InspectLobbyDescriptionVM(arrSnap[i])
                        if info then
                            info.vm = nil
                            lobbiesOut[#lobbiesOut + 1] = info
                        end
                    end
                end
            end
        end
        snap.server_browser_live = {
            open = true,
            scene = Core.GetObjFullName(browserScene),
            data_context = Core.IsValidObj(bVM) and Core.GetObjFullName(bVM) or "nil",
            is_refreshing = Core.IsValidObj(bVM) and Core.SafeGet(bVM, "bIsListRefreshing") or nil,
            lobby_count = rawCount,
            sample_lobbies = includeBrowserDetails and lobbiesOut or nil,
        }
    else
        snap.server_browser_live = { open = false }
    end

    if includeBrowserDetails and Core.IsValidObj(pc) then
        local subs = {}
        local rMap, rStatus = QueryGameRegionsMap(pc)
        subs.regions_map_status = rStatus
        subs.regions_map = rMap
        local bCls = ResolveBrowserSceneClass(pc)
        subs.browser_scene_class = Core.IsValidObj(bCls) and Core.GetObjFullName(bCls) or "not_found"

        local feDataSub = GetWorldSubsystemSafe(pc, "/Script/PortalWarsUI.PortalWarsUIFrontEndDataSubsystem")
        local lobbiesSub = GetGameInstanceSubsystemSafe(pc, "/Script/PortalWarsOnline.PortalWarsLobbiesSubsystem")
            or GetGameInstanceSubsystemSafe(pc, "/Script/OnlineFramework1047.OF1047LobbiesSubsystem")
        local okVmCls, browserVmCls = pcall(StaticFindObject, "/Script/PortalWarsUI.PortalWarsUICustomGameLobbyBrowserViewModel")
        local okScCls, browserSceneBaseCls = pcall(StaticFindObject, "/Script/PortalWarsUI.PortalWarsUICustomLobbyBrowserScene")

        subs.frontend_data_sub = Core.IsValidObj(feDataSub) and Core.GetObjFullName(feDataSub) or "nil"
        subs.frontend_data_funcs = DumpClassUFunctionsSafe(feDataSub, 80)
        subs.lobbies_sub = Core.IsValidObj(lobbiesSub) and Core.GetObjFullName(lobbiesSub) or "nil"
        subs.lobbies_funcs = DumpClassUFunctionsSafe(lobbiesSub, 80)
        subs.browser_vm_funcs = (okVmCls and Core.IsValidObj(browserVmCls)) and DumpClassUFunctionsSafe(browserVmCls, 60) or {}
        subs.browser_scene_funcs = (okScCls and Core.IsValidObj(browserSceneBaseCls)) and DumpClassUFunctionsSafe(browserSceneBaseCls, 60) or {}
        subs.scene_manager_funcs = (fe and Core.IsValidObj(fe.sceneManager)) and DumpClassUFunctionsSafe(fe.sceneManager, 60) or {}
        snap.subsystems_live = subs
    end

    return snap
end

--------------------------------------------------------------------------------
-- 6. Config, Central Slash Commands, Reload & Inspect Registration
--------------------------------------------------------------------------------

local function LoadConfig()
    local cfgPath = MOD_DIR .. "config.json"
    local raw = Core.ReadJsonFile(cfgPath)
    if type(raw) == "table" and raw.inspect_hotkey ~= nil then
        raw.inspect_hotkey = nil
        Core.WriteJsonFile(cfgPath, raw)
        Log("Migrated legacy config.json: removed obsolete inspect_hotkey (use /inspect QuickMatch).")
    end

    Config = Core.LoadJsonConfig(cfgPath, DEFAULT_CONFIG, Log)
    ConfigRev = ConfigRev + 1
    LayoutAppliedKey = ""
    LoggedApplyForAddr = ""
    LastUiVerifyClock = 0.0
    LastUiStateKey = ""
    CachedRegionDisplay = ComputeRegionDisplayString()
    QMState.header_val = CachedRegionDisplay
end

--------------------------------------------------------------------------------
-- 7. Zero-Hook Click Keybinds & GameThread Loop
--------------------------------------------------------------------------------

LoadConfig()

Core.RegisterCommand(MOD_NAME, "quickmatch", function(args)
    local sub = (args[1] or ""):lower()
    if sub == "test" then
        if not Config.enabled then
            Core.ChatLocal(MOD_NAME, "QuickMatch is currently disabled in config.json.")
            return
        end
        Core.ChatLocal(MOD_NAME, "Starting dry-run search (" .. GetRegionDisplayString() .. ")...")
        StartQuickMatchSearch("test", "cmd:/quickmatch test")
    elseif sub == "region" or sub == "regions" then
        local utc = GetLocalUtcOffsetHours()
        local rawPri = (type(Config.region_priority) == "table")
            and table.concat(Config.region_priority, " -> ")
            or tostring(Config.region_priority or "auto")
        Core.ChatLocal(MOD_NAME, string.format(
            "Region priority: %s (config=%s, UTC%+.1fh)",
            GetRegionDisplayString(), rawPri, utc))
    else
        Core.ChatLocal(MOD_NAME, string.format(
            "Status: enabled=%s | region=%s | state=%s | clicks=%d | Usage: /quickmatch [test|region]",
            tostring(Config.enabled), GetRegionDisplayString(), tostring(QMState.mode), QMState.click_count))
    end
end, {
    aliases = { "qm" },
    usage = "/quickmatch [test|region]",
    description = "Run a QuickMatch dry-run search or show region priority.",
})

Core.RegisterReload(MOD_NAME, function()
    LoadConfig()
    local fe = GetFrontEndContext(true)
    if fe then ApplyQuickMatchUI(fe, true) end
    local summary = string.format("enabled=%s, region=%s, bonus=+%s, fallback=%s, timeout=%ss",
        tostring(Config.enabled),
        GetRegionDisplayString(),
        tostring(Config.in_progress_bonus),
        tostring(Config.fallback_mode),
        tostring(Config.search_timeout_sec))
    Core.RecordEvent(MOD_NAME, "reload", { summary = summary })
    Log("Reloaded config.json (" .. summary .. ").")
    return summary
end)

Core.RegisterInspect(MOD_NAME, function(modeArg)
    return BuildInspectSnapshot(modeArg)
end)

local ClickBindOk = false
if type(Key) == "table" and Key.LEFT_MOUSE_BUTTON ~= nil then
    ClickBindOk = pcall(function()
        RegisterKeyBind(Key.LEFT_MOUSE_BUTTON, function()
            if not Config.enabled or not IsInFrontEnd or CachedFE.rootAddr == "" then return end
            ExecuteInGameThread(function()
                if not Config.enabled or not IsInFrontEnd or not IsQuickMatchButtonInteractable(CachedFE) then return end
                local okHov, isHov = Core.SafeCall(CachedFE.playlistSelBtn, "IsHovered")
                if okHov and isHov == true then
                    OnQuickMatchButtonClicked("LMB:IsHovered")
                end
            end)
        end)
    end)
end

-- Keyboard confirm (Enter / Space) when the QuickMatch button has UI focus
if type(Key) == "table" then
    for _, keyName in ipairs({ "RETURN", "SPACE_BAR" }) do
        local kc = Key[keyName]
        if kc ~= nil then
            pcall(function()
                RegisterKeyBind(kc, function()
                    if not Config.enabled or not IsInFrontEnd or CachedFE.rootAddr == "" then return end
                    ExecuteInGameThread(function()
                        if not Config.enabled or not IsInFrontEnd or not IsQuickMatchButtonInteractable(CachedFE) then return end
                        local okF, hasFocus = Core.SafeCall(CachedFE.playlistSelBtn, "HasAnyUserFocus")
                        if okF and hasFocus == true then
                            OnQuickMatchButtonClicked("Key:" .. keyName)
                        end
                    end)
                end)
            end)
        end
    end
end

local LMB_FKEY = { KeyName = FName("LeftMouseButton") }

--- Lightweight O(1) FrontEnd-only hover-click edge fallback (0.000ms & auto-unregistered in active matches!).
local function PollHoverClickEdge()
    if not IsInFrontEnd or not Config.enabled or CachedFE.rootAddr == "" then
        WasLmbDownOnBtn = false
        HoverLoopActive = false
        return true
    end
    if not IsQuickMatchButtonInteractable(CachedFE) then
        WasLmbDownOnBtn = false
        return false
    end
    local okHov, isHov = Core.SafeCall(CachedFE.playlistSelBtn, "IsHovered")
    if not (okHov and isHov == true) then
        WasLmbDownOnBtn = false
        return false
    end
    local pc = Core.GetLocalPlayerController(false, Log)
    if not Core.IsValidObj(pc) then
        WasLmbDownOnBtn = false
        return false
    end
    local okDown, isDown = Core.SafeCall(pc, "IsInputKeyDown", LMB_FKEY)
    local down = (okDown and isDown == true)
    if down and not WasLmbDownOnBtn then
        WasLmbDownOnBtn = true
        OnQuickMatchButtonClicked("PollHover:LMB")
    elseif not down then
        WasLmbDownOnBtn = false
    end
    return false
end

local function EnsureHoverLoop()
    if HoverLoopActive or not IsInFrontEnd or not Config.enabled then return end
    HoverLoopActive = true
    Core.LoopGameThread(50, PollHoverClickEdge)
end

local function RunPoll()
    local fe, isFrontEnd = GetFrontEndContext(false)

    -- Strict zero-overhead guard during loading & active gameplay!
    if not isFrontEnd then
        return false
    end

    if fe and CachedFE.rootAddr ~= "" then
        EnsureHoverLoop()
        if Core.IsValidObj(fe.home) then
            ApplyQuickMatchUI(fe, false)
        end
    end

    return false
end

Core.OnWorldTransition(MOD_NAME, function()
    ResetFrontEndCache()
end)

Core.DelayGameThread(500, function()
    local fe, isFrontEnd = GetFrontEndContext(false)
    if isFrontEnd and fe and Core.IsValidObj(fe.home) then
        EnsureHoverLoop()
        pcall(ApplyQuickMatchUI, fe, false)
    end
end)

Core.LoopGameThread(250, RunPoll)

Log(string.format("Step 3 Ready (enabled=%s, click_bind=%s, region='%s', bonus=+%s, fallback='%s', timeout=%ss | Zero-Hook O(1) GameThread).",
    tostring(Config.enabled),
    tostring(ClickBindOk),
    GetRegionDisplayString(),
    tostring(Config.in_progress_bonus),
    tostring(Config.fallback_mode),
    tostring(Config.search_timeout_sec)))
