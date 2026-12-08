-- ============================================================================
-- BetterChat (SplitgateMods)
-- Context-aware TextChat size, positioning, input history & chat log (Client-Side):
--   - Automatically adapts chat width, height, and screen position per screen:
--       * main_menu : right / center (configured width x height)
--       * lobby     : top-left corner (configured width x height, offset 36,24)
--       * loadout   : right / center (pre-game & pause loadout selection)
--       * ingame    : left / center  (live gameplay, persists across !nextmap!)
--       * settings  : right / center (configured width x height in Settings menu)
--   - Terminal-style Up/Down arrow history for sent messages & commands (persistent).
--   - Persistent chat history log (JSON + readable chat_log.txt) covering player chat
--     and local mod replies, with automatic restore into empty chat boxes & `/history`.
--   - 100% O(1) SceneManager pointer walk (ZERO FindAllOf calls, 0% stutter!):
--       LocalPlayer -> PC -> MyHUD -> SceneManager -> SceneRoot -> Layers/Stacks/Scenes
--   - Live reload via `/reload BetterChat` or universal reload key; inspect via `/inspect BetterChat`.
-- ============================================================================

local MOD_NAME = "BetterChat"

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
local Core = require("sg2_core")

local function Log(msg)
    print("[" .. MOD_NAME .. "] " .. tostring(msg) .. "\n")
end

local DEFAULT_CONTEXTS = {
    main_menu = { align_x = "right", align_y = "center", offset_x = 0.0,  offset_y = 0.0 },
    lobby     = { align_x = "left",  align_y = "top",    offset_x = 36.0, offset_y = 24.0 },
    loadout   = { align_x = "right", align_y = "center", offset_x = 0.0,  offset_y = 0.0 },
    ingame    = { align_x = "left",  align_y = "center", offset_x = 0.0,  offset_y = 0.0 },
    settings  = { align_x = "right", align_y = "center", offset_x = 0.0,  offset_y = 0.0 },
}

local DEFAULT_CONFIG = {
    enabled = true,
    width = 620.0,
    height = 320.0,
    scale = 1.0,
    offset_x = 0.0,
    offset_y = 0.0,
    entry_preview_time = 7.0,
    delay_for_entry_outro = 10.0,
    contexts = DEFAULT_CONTEXTS,
    input_history = {
        enabled = true,
        max_entries = 100,
        persist = true,
        deduplicate = true,
        file = "sent_history.json",
    },
    chat_log = {
        enabled = true,
        max_entries = 500,
        auto_restore = true,
        restore_count = 15,
        restore_notify = false,
        show_timestamps = true,
        record_local_mod_replies = true,
        write_text_log = true,
        json_file = "chat_history.json",
        text_file = "chat_log.txt",
    },
    poll_interval_ms = 250,
    debug_logging = false,
}

-- ESlateVisibility enum values (UMG)
local VIS_COLLAPSED = 1
local VIS_HIDDEN    = 2

local HALIGN_MAP = {
    fill   = 0, -- HAlign_Fill
    left   = 1, -- HAlign_Left
    center = 2, -- HAlign_Center
    right  = 3, -- HAlign_Right
}

local VALIGN_MAP = {
    fill   = 0, -- VAlign_Fill
    top    = 1, -- VAlign_Top
    center = 2, -- VAlign_Center
    bottom = 3, -- VAlign_Bottom
}

local ANCHOR_X_MAP = {
    left   = 0.0,
    center = 0.5,
    right  = 1.0,
}

local ANCHOR_Y_MAP = {
    top    = 0.0,
    center = 0.5,
    bottom = 1.0,
}

local Config = {}
local ConfigRev = 0
local LastError = nil
local PatchedMasterTemplateRev = -1
local PatchedInGameSlotRev = -1
local PatchedMenuSlotRev = -1
local LastTemplateTryRootAddr = ""
local LastSceneRootAddr = ""
local LastActiveContext = ""
local LastAppliedWidgetKey = {}
local LastAppliedSlotKey = {}
local MasterSizeByChatAddr = {}

-- Input History (Up/Down arrow terminal cycling) state
local SentHistory = {}
local SentHistoryDirty = false
local HistoryCursor = nil
local HistoryDraft = ""
local LastAppliedHistoryText = nil
local LastArrowClock = -10.0
local KeyBindsRegistered = false
local NavLockStateByChatAddr = {}
local NavLockedWidgetCount = 0

-- EUINavigation / EUINavigationRule enum values (SlateCore)
local NAV_UP          = 2
local NAV_DOWN        = 3
local NAV_RULE_ESCAPE = 0
local NAV_RULE_STOP   = 3

-- Persistent Chat Log & Auto-Restore state
local ChatHistory = {}
local ChatHistoryDirty = false
local PendingTextLogLines = {}
local LastHistoryDirtyAt = 0.0
local LastHistoryFlushAt = 0.0
local InMatchCached = false
local WasInMatch = false
local MatchSkipToggle = false
local LayoutSettled = false
local AutoRestoreSettled = false
local CachedProfiles = {}
local CachedInputHistoryCfg = nil
local CachedChatLogCfg = nil
local SeenChatBusAddrs = {}
local SeenChatBusCount = 0
local RestoredListViewAddrs = {}
local RestoredViewCount = 0
local ChatBusSub = nil
local LocalChatSub = nil
local EngineCtx = Core.CreateEngineContext(Log)

-- Cached O(1) SceneRoot references (rebuilt ONLY on SceneRoot change or explicit inspect/reload!)
local CachedScene = {
    rootAddr = "",
    root = nil,
    inGameScenes = {},
    mainMenuScenes = {},
    playTab = nil,
    playTabSwitcher = nil,
    lobbyW = nil,
    homeW = nil,
    pauseStacks = {},
    mainStacks = {},
    sceneTagByAddr = {}, -- addr -> { isSettings, isLoadout, isLobby }
}

local function DebugLog(msg)
    if Config.debug_logging then
        Log("[DEBUG] " .. tostring(msg))
    end
end

local function Near(a, b, eps)
    return type(a) == "number" and type(b) == "number" and math.abs(a - b) < (eps or 0.5)
end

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

local function ResolveModFilePath(relOrAbs, fallbackName)
    local p = Core.Trim(tostring(relOrAbs or ""))
    if #p == 0 then p = fallbackName end
    if p:match("^[A-Za-z]:[/\\]") or p:sub(1, 1) == "/" then
        return p
    end
    return MOD_DIR .. p
end

local function BuildProfileRecord(contextName)
    local ctxMap = (type(Config.contexts) == "table") and Config.contexts or DEFAULT_CONTEXTS
    local raw = (type(ctxMap[contextName]) == "table") and ctxMap[contextName] or {}
    local def = DEFAULT_CONTEXTS[contextName] or DEFAULT_CONTEXTS.main_menu

    local alignX = Core.Trim(tostring(raw.align_x or def.align_x or "right")):lower()
    local alignY = Core.Trim(tostring(raw.align_y or def.align_y or "center")):lower()
    if HALIGN_MAP[alignX] == nil then alignX = "right" end
    if VALIGN_MAP[alignY] == nil then alignY = "center" end

    local width  = math.max(200.0, tonumber(raw.width)  or tonumber(def.width)  or tonumber(Config.width)  or 620.0)
    local height = math.max(100.0, tonumber(raw.height) or tonumber(def.height) or tonumber(Config.height) or 320.0)
    local scale  = math.max(0.5, math.min(2.5, tonumber(raw.scale) or tonumber(Config.scale) or 1.0))

    local baseOffX = tonumber(Config.offset_x) or 0.0
    local baseOffY = tonumber(Config.offset_y) or 0.0
    local ctxOffX  = tonumber(raw.offset_x)
    if ctxOffX == nil then ctxOffX = tonumber(def.offset_x) or 0.0 end
    local ctxOffY  = tonumber(raw.offset_y)
    if ctxOffY == nil then ctxOffY = tonumber(def.offset_y) or 0.0 end

    local hVal = HALIGN_MAP[alignX] or 3
    local vVal = VALIGN_MAP[alignY] or 2
    local ax = ANCHOR_X_MAP[alignX] or 1.0
    local ay = ANCHOR_Y_MAP[alignY] or 0.5

    return {
        name       = contextName,
        align_x    = alignX,
        align_y    = alignY,
        h_val      = hVal,
        v_val      = vVal,
        ax         = ax,
        ay         = ay,
        width      = width,
        height     = height,
        scale      = scale,
        slot_x     = ctxOffX,
        slot_y     = ctxOffY,
        trans_x    = baseOffX,
        trans_y    = baseOffY,
        widget_key = string.format("%d:%s:%.0fx%.0f:%.2f:%.0f,%.0f", ConfigRev, contextName, width, height, scale, baseOffX, baseOffY),
        ig_slot_key = string.format("%d:%s:%d,%d:%.0f,%.0f", ConfigRev, contextName, hVal, vVal, ctxOffX, ctxOffY),
        mm_slot_key = string.format("%d:%s:%.2f,%.2f:%.0f,%.0f", ConfigRev, contextName, ax, ay, ctxOffX, ctxOffY),
    }
end

local function ResolveProfile(contextName)
    local p = CachedProfiles[contextName]
    if p then return p end
    p = BuildProfileRecord(contextName)
    CachedProfiles[contextName] = p
    return p
end

local function BuildInputHistoryCfg()
    local c = (type(Config.input_history) == "table") and Config.input_history or DEFAULT_CONFIG.input_history
    local fileStr = Core.Trim(tostring(c.file or "sent_history.json"))
    return {
        enabled = (c.enabled ~= false),
        max_entries = math.max(5, math.min(1000, math.floor(tonumber(c.max_entries) or 100))),
        persist = (c.persist ~= false),
        deduplicate = (c.deduplicate ~= false),
        file = fileStr,
        resolved_file = ResolveModFilePath(fileStr, "sent_history.json"),
    }
end

local function BuildChatLogCfg()
    local c = (type(Config.chat_log) == "table") and Config.chat_log or DEFAULT_CONFIG.chat_log
    local jsonFile = Core.Trim(tostring(c.json_file or "chat_history.json"))
    local textFile = Core.Trim(tostring(c.text_file or "chat_log.txt"))
    return {
        enabled = (c.enabled ~= false),
        max_entries = math.max(20, math.min(5000, math.floor(tonumber(c.max_entries) or 500))),
        auto_restore = (c.auto_restore ~= false),
        restore_count = math.max(0, math.min(100, math.floor(tonumber(c.restore_count) or 15))),
        restore_notify = (c.restore_notify == true),
        show_timestamps = (c.show_timestamps ~= false),
        record_local_mod_replies = (c.record_local_mod_replies ~= false),
        write_text_log = (c.write_text_log ~= false),
        json_file = jsonFile,
        text_file = textFile,
        resolved_json_file = ResolveModFilePath(jsonFile, "chat_history.json"),
        resolved_text_file = ResolveModFilePath(textFile, "chat_log.txt"),
    }
end

local function LoadConfig()
    Config = Core.LoadJsonConfig(MOD_DIR .. "config.json", DEFAULT_CONFIG, Log)
    local migrated = false
    if Config.enable_reload_hotkey ~= nil then
        Config.enable_reload_hotkey = nil
        migrated = true
    end
    if Config.reload_hotkey ~= nil then
        Config.reload_hotkey = nil
        migrated = true
    end
    -- Merge any missing context entries from DEFAULT_CONTEXTS cleanly
    if type(Config.contexts) ~= "table" then
        Config.contexts = {}
    end
    for k, def in pairs(DEFAULT_CONTEXTS) do
        if type(Config.contexts[k]) ~= "table" then
            Config.contexts[k] = def
        end
    end
    if migrated then
        Core.WriteJsonFile(MOD_DIR .. "config.json", Config)
        Log("Removed legacy reload_hotkey from BetterChat/config.json (handled by F10 / /reload).")
    end
    ConfigRev = ConfigRev + 1
    LastAppliedWidgetKey = {}
    LastAppliedSlotKey = {}
    LayoutSettled = false
    CachedProfiles = {}
    for k, _ in pairs(DEFAULT_CONTEXTS) do
        CachedProfiles[k] = BuildProfileRecord(k)
    end
    for k, _ in pairs(Config.contexts) do
        if not CachedProfiles[k] then
            CachedProfiles[k] = BuildProfileRecord(k)
        end
    end
    CachedInputHistoryCfg = BuildInputHistoryCfg()
    CachedChatLogCfg = BuildChatLogCfg()
end

--------------------------------------------------------------------------------
-- 1. Widget & Slot Application Helpers
--------------------------------------------------------------------------------

local function ApplyToSizeBox(sb, width, height, force, allowTemplate)
    if not Core.IsValidObj(sb) then return false end
    if not allowTemplate and force and Core.IsCDO(sb) then return false end

    local curW = Core.SafeGet(sb, "WidthOverride")
    local curH = Core.SafeGet(sb, "HeightOverride")
    if not force and Near(curW, width) and Near(curH, height) then
        return false
    end

    local okW = Core.SafeCall(sb, "SetWidthOverride", width)
    local okH = Core.SafeCall(sb, "SetHeightOverride", height)
    if not okW then Core.SafeSet(sb, "WidthOverride", width) end
    if not okH then Core.SafeSet(sb, "HeightOverride", height) end
    Core.SafeSet(sb, "bOverride_WidthOverride", true)
    Core.SafeSet(sb, "bOverride_HeightOverride", true)
    return true
end

local function FindMasterSizeBox(chatWidget)
    if not Core.IsValidObj(chatWidget) then return nil end

    local addr = Core.GetAddressKey(chatWidget)
    local cached = MasterSizeByChatAddr[addr]
    if Core.IsValidObj(cached) then return cached end

    local outer = Core.SafeGet(chatWidget, "OuterOverlay")
    if Core.IsValidObj(outer) then
        local okC, child = Core.SafeCall(outer, "GetChildAt", 0)
        if okC and Core.IsValidObj(child) and Core.IsA(child, "/Script/UMG.SizeBox") then
            MasterSizeByChatAddr[addr] = child
            return child
        end
    end

    local wt = Core.SafeGet(chatWidget, "WidgetTree")
    if Core.IsValidObj(wt) then
        local root = Core.SafeGet(wt, "RootWidget")
        if Core.IsValidObj(root) then
            local okC, child = Core.SafeCall(root, "GetChildAt", 0)
            if okC and Core.IsValidObj(child) and Core.IsA(child, "/Script/UMG.SizeBox") then
                MasterSizeByChatAddr[addr] = child
                return child
            end
        end
    end

    return nil
end

local function ApplyToChatWidget(widget, profile, force)
    if not Core.IsValidObj(widget) then return false end
    local addr = Core.GetAddressKey(widget)

    local masterSize = FindMasterSizeBox(widget)
    local boxChanged = false
    if Core.IsValidObj(masterSize) then
        boxChanged = ApplyToSizeBox(masterSize, profile.width, profile.height, force, false)
    end

    local stateKey = profile.widget_key
    if not force and not boxChanged and LastAppliedWidgetKey[addr] == stateKey then
        return false
    end

    local target = Core.SafeGet(widget, "OuterOverlay")
    if not Core.IsValidObj(target) then target = widget end
    if profile.scale ~= 1.0 or force or LastAppliedWidgetKey[addr] ~= nil then
        Core.SafeCall(target, "SetRenderScale", { X = profile.scale, Y = profile.scale })
    end
    if profile.trans_x ~= 0.0 or profile.trans_y ~= 0.0 or force or LastAppliedWidgetKey[addr] ~= nil then
        Core.SafeCall(target, "SetRenderTranslation", { X = profile.trans_x, Y = profile.trans_y })
    end

    local prevTime = tonumber(Config.entry_preview_time)
    if prevTime and prevTime > 0 then
        Core.SafeSet(widget, "Entry Preview Time", prevTime)
    end
    local outroDelay = tonumber(Config.delay_for_entry_outro)
    if outroDelay and outroDelay > 0 then
        Core.SafeSet(widget, "Delay For Entry Outro", outroDelay)
    end

    Core.SafeCall(widget, "InvalidateLayoutAndVolatility")
    if Core.IsValidObj(masterSize) then
        Core.SafeCall(masterSize, "InvalidateLayoutAndVolatility")
    end

    LastAppliedWidgetKey[addr] = stateKey
    return true
end

local function ApplyToInGameOverlaySlot(slot, textChatWidget, profile, force, isTemplate)
    if not Core.IsValidObj(slot) then return false end

    local curH = tonumber(Core.SafeGet(slot, "HorizontalAlignment"))
    local curV = tonumber(Core.SafeGet(slot, "VerticalAlignment"))
    local addr = Core.GetAddressKey(slot)
    local stateKey = profile.ig_slot_key

    if not force and LastAppliedSlotKey[addr] == stateKey and curH == profile.h_val and curV == profile.v_val then
        return false
    end

    if isTemplate then
        Core.SafeSet(slot, "HorizontalAlignment", profile.h_val)
        Core.SafeSet(slot, "VerticalAlignment", profile.v_val)
    else
        local okH = Core.SafeCall(slot, "SetHorizontalAlignment", profile.h_val)
        local okV = Core.SafeCall(slot, "SetVerticalAlignment", profile.v_val)
        if not okH then Core.SafeSet(slot, "HorizontalAlignment", profile.h_val) end
        if not okV then Core.SafeSet(slot, "VerticalAlignment", profile.v_val) end

        -- Apply optional per-context padding on OverlaySlot (e.g. if user sets offset_x/offset_y on ingame/loadout)
        if profile.slot_x ~= 0.0 or profile.slot_y ~= 0.0 or LastAppliedSlotKey[addr] ~= nil then
            local padL = (profile.align_x == "left")   and math.max(0.0, profile.slot_x) or 0.0
            local padR = (profile.align_x == "right")  and math.max(0.0, -profile.slot_x) or 0.0
            local padT = (profile.align_y == "top")    and math.max(0.0, profile.slot_y) or 0.0
            local padB = (profile.align_y == "bottom") and math.max(0.0, -profile.slot_y) or 0.0
            Core.SafeCall(slot, "SetPadding", { Left = padL, Top = padT, Right = padR, Bottom = padB })
        end

        if Core.IsValidObj(textChatWidget) then
            Core.SafeCall(textChatWidget, "InvalidateLayoutAndVolatility")
            local parent = Core.SafeGet(slot, "Parent")
            if Core.IsValidObj(parent) then
                Core.SafeCall(parent, "InvalidateLayoutAndVolatility")
            end
        end
    end

    LastAppliedSlotKey[addr] = stateKey
    return true, curH, curV
end

local function ReadCanvasSlotState(slot)
    if not Core.IsValidObj(slot) then return nil, nil, nil, nil, nil, nil end
    local ld = Core.SafeGet(slot, "LayoutData")
    if not ld then return nil, nil, nil, nil, nil, nil end
    local anchors = Core.SafeGet(ld, "Anchors")
    local minV = anchors and Core.SafeGet(anchors, "Minimum") or nil
    local align = Core.SafeGet(ld, "Alignment")
    local offs = Core.SafeGet(ld, "Offsets")
    return minV and tonumber(Core.SafeGet(minV, "X")) or nil,
           minV and tonumber(Core.SafeGet(minV, "Y")) or nil,
           align and tonumber(Core.SafeGet(align, "X")) or nil,
           align and tonumber(Core.SafeGet(align, "Y")) or nil,
           offs and tonumber(Core.SafeGet(offs, "Left")) or nil,
           offs and tonumber(Core.SafeGet(offs, "Top")) or nil
end

local function WriteCanvasSlotLayoutDirect(slot, ax, ay, posX, posY)
    return pcall(function()
        local ld = slot.LayoutData
        ld.Anchors.Minimum.X = ax
        ld.Anchors.Minimum.Y = ay
        ld.Anchors.Maximum.X = ax
        ld.Anchors.Maximum.Y = ay
        ld.Alignment.X = ax
        ld.Alignment.Y = ay
        ld.Offsets.Left = posX
        ld.Offsets.Top = posY
    end)
end

local function ApplyToMenuCanvasSlot(slot, hboxWidget, profile, force, isTemplate)
    if not Core.IsValidObj(slot) then return false end

    local ax, ay = profile.ax, profile.ay
    local posX, posY = profile.slot_x, profile.slot_y
    local curAX, curAY, curAlX, curAlY, curPX, curPY = ReadCanvasSlotState(slot)
    local addr = Core.GetAddressKey(slot)
    local stateKey = profile.mm_slot_key

    local matches = Near(curAX, ax, 0.01) and Near(curAY, ay, 0.01)
        and Near(curAlX, ax, 0.01) and Near(curAlY, ay, 0.01)
        and Near(curPX, posX, 0.5) and Near(curPY, posY, 0.5)

    if not force and LastAppliedSlotKey[addr] == stateKey and matches then
        return false
    end

    if isTemplate then
        WriteCanvasSlotLayoutDirect(slot, ax, ay, posX, posY)
    else
        Core.SafeCall(slot, "SetAnchors", { Minimum = { X = ax, Y = ay }, Maximum = { X = ax, Y = ay } })
        Core.SafeCall(slot, "SetAlignment", { X = ax, Y = ay })
        Core.SafeCall(slot, "SetPosition", { X = posX, Y = posY })

        -- Verify the Slate/UMG slot actually accepted the struct arguments; if not, mutate LayoutData + SetLayout
        local vAX, vAY, vAlX, vAlY, vPX, vPY = ReadCanvasSlotState(slot)
        local okApplied = Near(vAX, ax, 0.01) and Near(vAY, ay, 0.01)
            and Near(vAlX, ax, 0.01) and Near(vAlY, ay, 0.01)
            and Near(vPX, posX, 0.5) and Near(vPY, posY, 0.5)
        if not okApplied then
            WriteCanvasSlotLayoutDirect(slot, ax, ay, posX, posY)
            local ld = Core.SafeGet(slot, "LayoutData")
            if ld then
                Core.SafeCall(slot, "SetLayout", ld)
            end
            Core.SafeCall(slot, "SynchronizeProperties")
        end

        if Core.IsValidObj(hboxWidget) then
            Core.SafeCall(hboxWidget, "InvalidateLayoutAndVolatility")
            local parent = Core.SafeGet(slot, "Parent")
            if Core.IsValidObj(parent) then
                Core.SafeCall(parent, "InvalidateLayoutAndVolatility")
            end
        end
    end

    LastAppliedSlotKey[addr] = stateKey
    return true, curAX, curAY
end

--------------------------------------------------------------------------------
-- 2. Layer 1: Static Blueprint Templates (StaticFindObject, ZERO FindAllOf!)
--------------------------------------------------------------------------------

local function PatchChatTemplates(force)
    local changed = false
    local baseW = math.max(200.0, tonumber(Config.width) or 620.0)
    local baseH = math.max(100.0, tonumber(Config.height) or 320.0)

    if force or PatchedMasterTemplateRev ~= ConfigRev then
        local okTpl, tplBox = pcall(StaticFindObject, "/Game/UI/Chat/WBP_TextChat.WBP_TextChat_C:WidgetTree.MasterSize")
        if okTpl and Core.IsValidObj(tplBox) then
            if ApplyToSizeBox(tplBox, baseW, baseH, force, true) then
                changed = true
                Log(string.format("Patched [Template] MasterSize -> %.0fx%.0f", baseW, baseH))
            end
            PatchedMasterTemplateRev = ConfigRev
        end

        local okCDO, cdo = pcall(StaticFindObject, "/Game/UI/Chat/WBP_TextChat.Default__WBP_TextChat_C")
        if okCDO and Core.IsValidObj(cdo) then
            local prevTime = tonumber(Config.entry_preview_time)
            if prevTime and prevTime > 0 then
                Core.SafeSet(cdo, "Entry Preview Time", prevTime)
            end
            local outroDelay = tonumber(Config.delay_for_entry_outro)
            if outroDelay and outroDelay > 0 then
                Core.SafeSet(cdo, "Delay For Entry Outro", outroDelay)
            end
        end
    end

    if force or PatchedInGameSlotRev ~= ConfigRev then
        local okSlot, tplSlot = pcall(StaticFindObject,
            "/Game/UI/Chat/WBP_S_InGameTextChat.WBP_S_InGameTextChat_C:WidgetTree.Overlay_2.OverlaySlot_2")
        if okSlot and Core.IsValidObj(tplSlot) then
            local igProf = ResolveProfile("ingame")
            if ApplyToInGameOverlaySlot(tplSlot, nil, igProf, force, true) then
                changed = true
                Log(string.format("Patched [Template] InGame OverlaySlot -> align=(%s, %s)", igProf.align_x, igProf.align_y))
            end
            PatchedInGameSlotRev = ConfigRev
        end
    end

    if force or PatchedMenuSlotRev ~= ConfigRev then
        local okMSlot, tplMSlot = pcall(StaticFindObject,
            "/Game/UI/MainMenu/WBP_S_MainMenu.WBP_S_MainMenu_C:WidgetTree.CanvasPanel_62.CanvasPanelSlot_7")
        if okMSlot and Core.IsValidObj(tplMSlot) then
            local mmProf = ResolveProfile("main_menu")
            if ApplyToMenuCanvasSlot(tplMSlot, nil, mmProf, force, true) then
                changed = true
                Log(string.format("Patched [Template] MainMenu CanvasSlot -> align=(%s, %s)", mmProf.align_x, mmProf.align_y))
            end
            PatchedMenuSlotRev = ConfigRev
        end
    end

    return changed
end

--------------------------------------------------------------------------------
-- 3. Layer 2: Cached O(1) Live SceneManager Inspection & Context Detection
--------------------------------------------------------------------------------

local function ResetSceneCache()
    CachedScene.rootAddr = ""
    CachedScene.root = nil
    CachedScene.inGameScenes = {}
    CachedScene.mainMenuScenes = {}
    CachedScene.playTab = nil
    CachedScene.playTabSwitcher = nil
    CachedScene.lobbyW = nil
    CachedScene.homeW = nil
    CachedScene.pauseStacks = {}
    CachedScene.mainStacks = {}
    CachedScene.sceneTagByAddr = {}
    MasterSizeByChatAddr = {}
end

local function ClassifySceneCached(scene)
    local k = Core.GetAddressKey(scene)
    local tag = CachedScene.sceneTagByAddr[k]
    if tag ~= nil then return tag end
    local sFull = Core.GetObjFullName(scene)
    local isCdo = sFull:find("Default__", 1, true) ~= nil
    tag = {
        isCdo = isCdo,
        isSettings = (not isCdo) and (sFull:find("SBP_Settings", 1, true) ~= nil),
        isLoadout = (not isCdo) and (sFull:find("Loadout", 1, true) ~= nil) and (sFull:find("WBP_S_Weapons_", 1, true) == nil),
        isLobby = (not isCdo) and (sFull:find("SBP_Lobby", 1, true) ~= nil or sFull:find("CustomLobby", 1, true) ~= nil),
        isInGameChat = (not isCdo) and (sFull:find("WBP_S_InGameTextChat_C", 1, true) ~= nil),
        isMainMenu = (not isCdo) and (sFull:find("WBP_S_MainMenu_C", 1, true) ~= nil),
        isPlayTab = (not isCdo) and (sFull:find("SBP_PlayTab_C", 1, true) ~= nil),
    }
    CachedScene.sceneTagByAddr[k] = tag
    return tag
end

local function RebuildSceneCache(root, rootAddr, collectDiag, state)
    ResetSceneCache()
    CachedScene.rootAddr = rootAddr
    CachedScene.root = root

    local seen = {}
    local function VisitScene(scene, depth)
        if depth > 4 or not Core.IsValidObj(scene) then return end
        local k = Core.GetAddressKey(scene)
        if seen[k] then return end
        seen[k] = true

        local tag = ClassifySceneCached(scene)
        if tag.isCdo then return end

        if state and state.diag then
            local sFull = Core.GetObjFullName(scene)
            local visible = IsWidgetVisible(scene)
            state.diag.scenes[#state.diag.scenes + 1] = string.format("%s(vis=%s)", sFull:match("[^%.]+$") or sFull, tostring(visible))
        end

        if tag.isInGameChat then
            CachedScene.inGameScenes[#CachedScene.inGameScenes + 1] = scene
        elseif tag.isMainMenu then
            CachedScene.mainMenuScenes[#CachedScene.mainMenuScenes + 1] = scene
        end

        if tag.isPlayTab then
            CachedScene.playTab = scene
            local sw = Core.SafeGet(scene, "PlayTabSwitcher")
            if Core.IsValidObj(sw) then CachedScene.playTabSwitcher = sw end
            local lw = Core.SafeGet(scene, "SBP_Lobby")
            if Core.IsValidObj(lw) then CachedScene.lobbyW = lw end
            local hw = Core.SafeGet(scene, "SBP_HomeScreen")
            if Core.IsValidObj(hw) then CachedScene.homeW = hw end
        end

        local subStack = Core.SafeGet(scene, "SceneStackWidget")
        if Core.IsValidObj(subStack) then
            local subArr = Core.SafeGet(subStack, "SortedScenes")
            if subArr then
                for _, sub in ipairs(Core.SnapshotTArray(subArr)) do
                    VisitScene(sub, depth + 1)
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
                local stacksArr = Core.SafeGet(layer, "SortedSceneStacks")
                if stacksArr then
                    for _, stack in ipairs(Core.SnapshotTArray(stacksArr)) do
                        if Core.IsValidObj(stack) then
                            if isPauseLayer then
                                CachedScene.pauseStacks[#CachedScene.pauseStacks + 1] = stack
                            elseif isMainLayer then
                                CachedScene.mainStacks[#CachedScene.mainStacks + 1] = stack
                            end
                            local scenesArr = Core.SafeGet(stack, "SortedScenes")
                            if scenesArr then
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
end

local function ScanDynamicStacksFast(stacks, state, checkLoadout)
    for _, stack in ipairs(stacks) do
        if Core.IsValidObj(stack) then
            local arr = Core.SafeGet(stack, "SortedScenes")
            if arr ~= nil and Core.GetTArrayCount(arr) ~= 0 then
                for _, sc in ipairs(Core.SnapshotTArray(arr)) do
                    if Core.IsValidObj(sc) then
                        local tag = ClassifySceneCached(sc)
                        if not tag.isCdo and (tag.isSettings or (checkLoadout and tag.isLoadout) or tag.isLobby) then
                            if IsWidgetVisible(sc) then
                                if tag.isSettings then state.hasSettings = true end
                                if checkLoadout and tag.isLoadout then state.hasLoadout = true end
                                if tag.isLobby then state.isLobby = true end
                            end
                        end
                    end
                end
            end
        end
    end
end

local _reusableState = {
    inGameScenes   = {},
    mainMenuScenes = {},
    rootAddr       = "",
    hasSettings    = false,
    hasLoadout     = false,
    isLobby        = false,
    playTabIdx     = -1,
    diag           = nil,
}

local function InspectSceneContext(collectDiag)
    local state
    if collectDiag then
        state = {
            inGameScenes   = {},
            mainMenuScenes = {},
            rootAddr       = "",
            hasSettings    = false,
            hasLoadout     = false,
            isLobby        = false,
            playTabIdx     = -1,
            diag           = { hud = "nil", root = "nil", scenes = {} },
        }
    else
        state = _reusableState
        for i = #state.inGameScenes, 1, -1 do state.inGameScenes[i] = nil end
        for i = #state.mainMenuScenes, 1, -1 do state.mainMenuScenes[i] = nil end
        state.rootAddr    = ""
        state.hasSettings = false
        state.hasLoadout  = false
        state.isLobby     = false
        state.playTabIdx  = -1
        state.diag        = nil
    end

    -- Ultra-fast O(1) steady-state check: reuse cached SceneRoot & stacks when still alive!
    local root = CachedScene.root
    local rootAddr = CachedScene.rootAddr
    local needRebuild = collectDiag or (rootAddr == "") or not Core.IsValidObj(root)
        or (#CachedScene.inGameScenes == 0 and #CachedScene.mainMenuScenes == 0)

    if needRebuild then
        local pc = Core.GetLocalPlayerController(false, Log)
        if not Core.IsValidObj(pc) then return state end
        local hud = Core.SafeGet(pc, "MyHUD")
        if not Core.IsValidObj(hud) then return state end
        if state.diag then state.diag.hud = Core.GetObjFullName(hud) end
        local sm = Core.SafeGet(hud, "SceneManager")
        if not Core.IsValidObj(sm) then return state end
        root = Core.SafeGet(sm, "SceneRoot")
        if not Core.IsValidObj(root) then return state end
        rootAddr = Core.GetAddressKey(root)
        if state.diag then state.diag.root = Core.GetObjFullName(root) end
        RebuildSceneCache(root, rootAddr, collectDiag, state)
    end

    state.rootAddr = rootAddr

    -- Filter only valid cached chat host scenes
    for _, sc in ipairs(CachedScene.inGameScenes) do
        if Core.IsValidObj(sc) then
            state.inGameScenes[#state.inGameScenes + 1] = sc
        end
    end
    for _, sc in ipairs(CachedScene.mainMenuScenes) do
        if Core.IsValidObj(sc) then
            state.mainMenuScenes[#state.mainMenuScenes + 1] = sc
        end
    end

    local isInGame = (#state.inGameScenes > 0)

    -- 1) Check PauseMenu layer stacks (0-alloc early-out when empty!) for Settings / in-game Loadout
    ScanDynamicStacksFast(CachedScene.pauseStacks, state, isInGame)

    -- 2) Check Main layer stacks ONLY in-game for Pre-Game Loadout screen
    if isInGame then
        ScanDynamicStacksFast(CachedScene.mainStacks, state, true)
    end

    -- 3) In Main Menu: O(1) PlayTabSwitcher check for Lobby vs HomeScreen
    if not isInGame and not Core.IsValidObj(CachedScene.playTab) and #state.mainMenuScenes > 0 then
        -- Lazily bind SBP_PlayTab_C if MainMenu's SceneStackWidget populated after the initial SceneRoot cache
        local mmStack = Core.SafeGet(state.mainMenuScenes[1], "SceneStackWidget")
        local mmArr = Core.IsValidObj(mmStack) and Core.SafeGet(mmStack, "SortedScenes") or nil
        if mmArr and Core.GetTArrayCount(mmArr) ~= 0 then
            for _, sub in ipairs(Core.SnapshotTArray(mmArr)) do
                if Core.IsValidObj(sub) and ClassifySceneCached(sub).isPlayTab then
                    CachedScene.playTab = sub
                    CachedScene.playTabSwitcher = Core.SafeGet(sub, "PlayTabSwitcher")
                    CachedScene.lobbyW = Core.SafeGet(sub, "SBP_Lobby")
                    CachedScene.homeW = Core.SafeGet(sub, "SBP_HomeScreen")
                    break
                end
            end
        end
    end
    if not isInGame and Core.IsValidObj(CachedScene.playTab) and IsWidgetVisible(CachedScene.playTab) then
        local sw = CachedScene.playTabSwitcher
        if not Core.IsValidObj(sw) then
            sw = Core.SafeGet(CachedScene.playTab, "PlayTabSwitcher")
            if Core.IsValidObj(sw) then CachedScene.playTabSwitcher = sw end
        end
        if Core.IsValidObj(sw) then
            local okIdx, idx = Core.SafeCall(sw, "GetActiveWidgetIndex")
            if okIdx and type(idx) == "number" then
                state.playTabIdx = idx
                if idx == 1 then
                    state.isLobby = true
                end
            end
        end
        if state.playTabIdx < 0 then
            local lw = CachedScene.lobbyW
            local hw = CachedScene.homeW
            if Core.IsValidObj(lw) and IsWidgetVisible(lw) and not (Core.IsValidObj(hw) and IsWidgetVisible(hw)) then
                state.isLobby = true
            end
        end
    end

    return state
end

local function DetermineContextName(state, isInGameHost)
    if state.hasSettings then
        return "settings"
    end
    if isInGameHost then
        if state.hasLoadout then
            return "loadout"
        end
        return "ingame"
    else
        if state.isLobby then
            return "lobby"
        end
        return "main_menu"
    end
end

--------------------------------------------------------------------------------
-- 3B. Terminal-Style Sent Input History (Up / Down Arrows, Persistent)
--------------------------------------------------------------------------------

local function GetInputHistoryCfg()
    if not CachedInputHistoryCfg then
        CachedInputHistoryCfg = BuildInputHistoryCfg()
    end
    return CachedInputHistoryCfg
end

local function GetChatLogCfg()
    if not CachedChatLogCfg then
        CachedChatLogCfg = BuildChatLogCfg()
    end
    return CachedChatLogCfg
end

local function ResetInputHistoryCursor()
    HistoryCursor = nil
    HistoryDraft = ""
    LastAppliedHistoryText = nil
end

local function LoadSentHistoryFromDisk()
    local ih = GetInputHistoryCfg()
    if not ih.persist then return end
    local path = ResolveModFilePath(ih.file, "sent_history.json")
    if not Core.FileExists(path) then return end
    local data, err = Core.ReadJsonFile(path)
    if type(data) ~= "table" then
        DebugLog("Could not load sent_history.json: " .. tostring(err))
        return
    end
    local loaded = {}
    for _, v in ipairs(data) do
        if type(v) == "string" then
            local s = Core.Trim(v)
            if #s > 0 then
                loaded[#loaded + 1] = s
            end
        end
    end
    while #loaded > ih.max_entries do
        table.remove(loaded, 1)
    end
    SentHistory = loaded
    SentHistoryDirty = false
end

local function FlushSentHistoryToDisk()
    if not SentHistoryDirty then return end
    SentHistoryDirty = false
    local ih = GetInputHistoryCfg()
    if not ih.persist then return end
    local path = ResolveModFilePath(ih.file, "sent_history.json")
    local ok, err = Core.WriteJsonFile(path, SentHistory)
    if not ok then
        DebugLog("Failed writing sent history: " .. tostring(err))
    end
end

local function RecordSentMessage(rawMsg)
    local ih = GetInputHistoryCfg()
    if not ih.enabled then return false end
    local msg = Core.Trim(tostring(rawMsg or ""))
    if #msg == 0 then return false end

    -- Avoid duplicate consecutive writes (e.g. Return capture + ChatBus confirmation)
    if SentHistory[#SentHistory] == msg then
        return false
    end

    if ih.deduplicate then
        for i = #SentHistory, 1, -1 do
            if SentHistory[i] == msg then
                table.remove(SentHistory, i)
                break
            end
        end
    end

    SentHistory[#SentHistory + 1] = msg
    while #SentHistory > ih.max_entries do
        table.remove(SentHistory, 1)
    end
    SentHistoryDirty = true
    LastHistoryDirtyAt = os.clock()
    return true
end

local function ApplyUpDownNavRule(widget, rule, fallbackExplicitTarget)
    if not Core.IsValidObj(widget) then return false end
    local okU = Core.SafeCall(widget, "SetNavigationRuleBase", NAV_UP, rule)
    local okD = Core.SafeCall(widget, "SetNavigationRuleBase", NAV_DOWN, rule)
    if (not okU or not okD) and rule == NAV_RULE_STOP and Core.IsValidObj(fallbackExplicitTarget) then
        if not okU then okU = Core.SafeCall(widget, "SetNavigationRuleExplicit", NAV_UP, fallbackExplicitTarget) end
        if not okD then okD = Core.SafeCall(widget, "SetNavigationRuleExplicit", NAV_DOWN, fallbackExplicitTarget) end
    end
    return okU or okD
end

--- Prevents UE5 Slate directional navigation from stealing keyboard focus out of the chat TextBox
--- when pressing Up/Down arrows (UEditableTextBox leaves Up/Down unhandled by default).
local function SyncChatInputNavigationLock(textChatWidget, force)
    if not Core.IsValidObj(textChatWidget) then return false end
    local ih = GetInputHistoryCfg()
    local wantLock = (Config.enabled ~= false) and ih.enabled
    local addr = Core.GetAddressKey(textChatWidget)

    if not force and NavLockStateByChatAddr[addr] == wantLock then
        return false
    end

    local inputW = Core.SafeGet(textChatWidget, "WBP_TextChatInput")
    if not Core.IsValidObj(inputW) then return false end
    local textInput = Core.SafeGet(inputW, "TextInput")
    local tb = Core.IsValidObj(textInput) and Core.SafeGet(textInput, "TextBox") or nil
    local mtb = Core.IsValidObj(textInput) and Core.SafeGet(textInput, "MultilineTextBox") or nil

    local rule = wantLock and NAV_RULE_STOP or NAV_RULE_ESCAPE
    local primaryTarget = Core.IsValidObj(tb) and tb or mtb
    local appliedAny = false
    if ApplyUpDownNavRule(tb, rule, primaryTarget) then appliedAny = true end
    if ApplyUpDownNavRule(mtb, rule, primaryTarget) then appliedAny = true end
    if ApplyUpDownNavRule(textInput, rule, primaryTarget) then appliedAny = true end
    if ApplyUpDownNavRule(inputW, rule, primaryTarget) then appliedAny = true end

    if appliedAny then
        NavLockStateByChatAddr[addr] = wantLock
        if wantLock then
            NavLockedWidgetCount = NavLockedWidgetCount + 1
            DebugLog("Locked Up/Down Slate navigation on chat input -> " .. Core.GetObjFullName(textChatWidget))
        else
            DebugLog("Restored Up/Down Slate navigation on chat input -> " .. Core.GetObjFullName(textChatWidget))
        end
    end
    return appliedAny
end

local function ApplyTextToChatInputBox(tb, textStr)
    if not Core.IsValidObj(tb) then return false end
    local okSet = Core.SafeCall(tb, "SetText", Core.MakeFText(textStr or ""))
    Core.SafeCall(tb, "SetKeyboardFocus")
    return okSet
end

local function StepInputHistory(delta)
    if not Config.enabled then return end
    local ih = GetInputHistoryCfg()
    if not ih.enabled then return end

    local now = os.clock()
    if (now - LastArrowClock) < 0.06 then return end
    if not Core.IsChatInputFocused() then return end

    local tb = Core.GetLiveChatInputBox(false)
    if not Core.IsValidObj(tb) then return end

    local okGet, rawT = Core.SafeCall(tb, "GetText")
    local curText = okGet and Core.ToLuaString(rawT) or ""

    if delta < 0 then
        -- UP: cycle backwards (older sent messages)
        if #SentHistory == 0 then return end
        if HistoryCursor == nil or (LastAppliedHistoryText ~= nil and curText ~= LastAppliedHistoryText) then
            HistoryDraft = curText
            HistoryCursor = #SentHistory
        else
            if HistoryCursor > 1 then
                HistoryCursor = HistoryCursor - 1
            end
        end
        local target = SentHistory[HistoryCursor] or ""
        LastArrowClock = now
        if ApplyTextToChatInputBox(tb, target) then
            LastAppliedHistoryText = target
        end
    elseif delta > 0 then
        -- DOWN: cycle forwards (newer sent messages -> restore live draft)
        if HistoryCursor == nil then return end
        if LastAppliedHistoryText ~= nil and curText ~= LastAppliedHistoryText then
            -- User manually edited the recalled line; exit history mode without discarding their edit
            ResetInputHistoryCursor()
            return
        end
        LastArrowClock = now
        if HistoryCursor < #SentHistory then
            HistoryCursor = HistoryCursor + 1
            local target = SentHistory[HistoryCursor] or ""
            if ApplyTextToChatInputBox(tb, target) then
                LastAppliedHistoryText = target
            end
        else
            local draft = HistoryDraft or ""
            ApplyTextToChatInputBox(tb, draft)
            ResetInputHistoryCursor()
        end
    end
end

local function HandleReturnKeyPressed()
    if not Config.enabled then return end
    if not Core.IsChatInputFocused() then return end
    local ih = GetInputHistoryCfg()
    if ih.enabled then
        local tb = Core.GetLiveChatInputBox(false)
        if Core.IsValidObj(tb) then
            local okGet, rawT = Core.SafeCall(tb, "GetText")
            if okGet then
                local curText = Core.Trim(Core.ToLuaString(rawT))
                if #curText > 0 then
                    RecordSentMessage(curText)
                end
            end
        end
    end
    ResetInputHistoryCursor()
end

local function HandleEscapeKeyPressed()
    if HistoryCursor ~= nil then
        ResetInputHistoryCursor()
    end
end

local function RegisterInputHistoryKeyBinds()
    if KeyBindsRegistered then return end
    if type(RegisterKeyBind) ~= "function" or type(Key) ~= "table" then return end
    KeyBindsRegistered = true

    local function BindSafe(keyEnum, name, fn)
        if keyEnum == nil then
            Log("WARNING: Key." .. name .. " unavailable in UE4SS.")
            return
        end
        local ok, err = pcall(function()
            RegisterKeyBind(keyEnum, function()
                ExecuteInGameThread(function()
                    local okRun, runErr = pcall(fn)
                    if not okRun then
                        LastError = "KeyBind(" .. name .. ") error: " .. tostring(runErr)
                        DebugLog(LastError)
                    end
                end)
            end)
        end)
        if not ok then
            Log("WARNING: RegisterKeyBind failed for " .. name .. ": " .. tostring(err))
        end
    end

    BindSafe(Key.UP_ARROW, "UP_ARROW", function() StepInputHistory(-1) end)
    BindSafe(Key.DOWN_ARROW, "DOWN_ARROW", function() StepInputHistory(1) end)
    BindSafe(Key.RETURN, "RETURN", HandleReturnKeyPressed)
    BindSafe(Key.ESCAPE, "ESCAPE", HandleEscapeKeyPressed)
end

--------------------------------------------------------------------------------
-- 3C. Persistent Chat Log, Auto-Restore & `/history` Slash Command
--------------------------------------------------------------------------------

local function FormatChatLogTextLine(entry)
    local ts = tostring(entry.ts or "")
    local ch = Core.Trim(tostring(entry.channel or ""))
    if #ch == 0 then ch = (entry.kind == "local") and "Local" or "Chat" end
    local sender = Core.Trim(tostring(entry.sender or ""))
    local msg = tostring(entry.msg or "")
    if entry.kind == "local" or #sender == 0 then
        return string.format("[%s] [%s] %s", ts, ch, msg)
    end
    return string.format("[%s] [%s] %s: %s", ts, ch, sender, msg)
end

local function LoadChatHistoryFromDisk()
    local cl = GetChatLogCfg()
    local path = ResolveModFilePath(cl.json_file, "chat_history.json")
    if not Core.FileExists(path) then return end
    local data, err = Core.ReadJsonFile(path)
    if type(data) ~= "table" then
        DebugLog("Could not load chat_history.json: " .. tostring(err))
        return
    end
    local loaded = {}
    for _, item in ipairs(data) do
        if type(item) == "table" and type(item.msg) == "string" and #Core.Trim(item.msg) > 0 then
            loaded[#loaded + 1] = {
                ts = tostring(item.ts or ""),
                time = tostring(item.time or ""),
                kind = tostring(item.kind or "chat"),
                channel = tostring(item.channel or ""),
                sender = tostring(item.sender or ""),
                is_local = (item.is_local == true),
                msg = tostring(item.msg),
            }
        end
    end
    while #loaded > cl.max_entries do
        table.remove(loaded, 1)
    end
    ChatHistory = loaded
    ChatHistoryDirty = false
end

local function AppendChatHistoryEntry(kind, channel, sender, isLocal, msgText, tsOverride)
    local cl = GetChatLogCfg()
    if not cl.enabled then return false end
    local msg = Core.Trim(tostring(msgText or ""))
    if #msg == 0 then return false end

    local ts = (type(tsOverride) == "string" and #tsOverride > 0) and tsOverride or os.date("%Y-%m-%d %H:%M:%S")
    local shortTime = ts:match("(%d%d:%d%d):%d%d") or os.date("%H:%M")

    local rec = {
        ts = ts,
        time = shortTime,
        kind = tostring(kind or "chat"),
        channel = Core.Trim(tostring(channel or "")),
        sender = Core.Trim(tostring(sender or "")),
        is_local = (isLocal == true),
        msg = msg,
    }

    ChatHistory[#ChatHistory + 1] = rec
    while #ChatHistory > cl.max_entries do
        table.remove(ChatHistory, 1)
    end
    ChatHistoryDirty = true
    LastHistoryDirtyAt = os.clock()

    if cl.write_text_log then
        PendingTextLogLines[#PendingTextLogLines + 1] = FormatChatLogTextLine(rec)
    end
    return true
end

local function FlushChatHistoryToDisk()
    local cl = GetChatLogCfg()
    if ChatHistoryDirty then
        ChatHistoryDirty = false
        local jsonPath = cl.resolved_json_file or ResolveModFilePath(cl.json_file, "chat_history.json")
        local ok, err = Core.WriteJsonFile(jsonPath, ChatHistory)
        if not ok then
            DebugLog("Failed writing chat_history.json: " .. tostring(err))
        end
    end
    if #PendingTextLogLines > 0 then
        local lines = PendingTextLogLines
        PendingTextLogLines = {}
        if cl.write_text_log then
            local txtPath = cl.resolved_text_file or ResolveModFilePath(cl.text_file, "chat_log.txt")
            local f, err = io.open(txtPath, "ab")
            if f then
                f:write(table.concat(lines, "\n") .. "\n")
                f:close()
            else
                DebugLog("Failed appending chat_log.txt: " .. tostring(err))
            end
        end
    end
end

local function FlushAllHistoryIfDirty(reason)
    local anyDirty = SentHistoryDirty or ChatHistoryDirty or (#PendingTextLogLines > 0)
    if not anyDirty then return false end
    FlushSentHistoryToDisk()
    FlushChatHistoryToDisk()
    LastHistoryFlushAt = os.clock()
    DebugLog("Deferred history flush (" .. tostring(reason) .. ")")
    return true
end

local function GetListViewItemCount(listView)
    if not Core.IsValidObj(listView) then return nil end
    local okN, n = Core.SafeCall(listView, "GetNumItems")
    if okN and type(n) == "number" then return n end
    local arr = Core.SafeGet(listView, "ListItems")
    if arr ~= nil then
        local cnt = Core.GetArrayNum(arr)
        if type(cnt) == "number" then return cnt end
    end
    return nil
end

local function BuildInjectEntryFromHistory(rec, showTimestamps)
    local msg = tostring(rec.msg or "")
    if showTimestamps and type(rec.time) == "string" and #rec.time > 0 then
        msg = "[" .. rec.time .. "] " .. msg
    end
    local isLocalMod = (rec.kind == "local")
    local chLabel = "History"
    if not isLocalMod and type(rec.channel) == "string" and #rec.channel > 0 then
        chLabel = rec.channel
    end
    return {
        msg = msg,
        sender = isLocalMod and "" or tostring(rec.sender or ""),
        is_local = (not isLocalMod) and (rec.is_local == true) or false,
        channel = chLabel,
        channel_tag = "UI.Chat.Text.Channel.Local",
        color_tag = isLocalMod and "UI.Color.Menu.PingGreen" or "UI.Color.Menu.White",
    }
end

local function TryAutoRestoreChatHistory(textChatWidget)
    local cl = GetChatLogCfg()
    if not cl.enabled or not cl.auto_restore or cl.restore_count <= 0 then return false, true end
    if #ChatHistory == 0 then return false, true end
    if not Core.IsValidObj(textChatWidget) then return false, false end

    -- Wait until WBP_TextChat finishes its own Construct/VM initialization
    if Core.SafeGet(textChatWidget, "InitializingChatEntries") == true then
        return false, false
    end

    local listView = Core.SafeGet(textChatWidget, "ChatEntriesList")
    if not Core.IsValidObj(listView) then return false, false end

    local listAddr = Core.GetAddressKey(listView)
    if RestoredListViewAddrs[listAddr] then return false, true end

    local existingCount = GetListViewItemCount(listView)
    if existingCount == nil then return false, false end
    if existingCount > 0 then
        -- Chat widget already has live session entries populated by Splitgate 2; never duplicate!
        RestoredListViewAddrs[listAddr] = true
        return false, true
    end

    -- Also double-check TextChatVM.ChatEntries in case the game is about to populate it
    local chatVM = Core.SafeGet(textChatWidget, "DataContext")
    if Core.IsValidObj(chatVM) then
        local vmEntries = Core.SafeGet(chatVM, "ChatEntries")
        local vmCnt = Core.GetArrayNum(vmEntries)
        if type(vmCnt) == "number" and vmCnt > 0 then
            RestoredListViewAddrs[listAddr] = true
            return false, true
        end
    end

    local total = #ChatHistory
    local startIdx = math.max(1, total - cl.restore_count + 1)
    local batch = {}
    for i = startIdx, total do
        batch[#batch + 1] = BuildInjectEntryFromHistory(ChatHistory[i], cl.show_timestamps)
    end

    local okInj, added = Core.InjectChatEntries(batch, {
        chat_widget = textChatWidget,
        list_view = listView,
        chat_vm = chatVM,
        notify = cl.restore_notify,
        scroll_to_bottom = true,
    })

    if okInj and added > 0 then
        RestoredListViewAddrs[listAddr] = true
        RestoredViewCount = RestoredViewCount + 1
        DebugLog(string.format("Restored %d chat history entry(ies) into %s", added, Core.GetObjFullName(textChatWidget)))
        Core.RecordEvent(MOD_NAME, string.format("Restored %d chat history entries", added))
        return true, true
    end
    return false, false
end

local function OnChatBusEntry(entry)
    if type(entry) ~= "table" then return end
    local msg = Core.Trim(tostring(entry.msg or ""))
    if #msg == 0 then return end

    local addr = tostring(entry.addr or "")
    if #addr > 0 then
        if SeenChatBusAddrs[addr] then return end
        SeenChatBusAddrs[addr] = true
        SeenChatBusCount = SeenChatBusCount + 1
        if SeenChatBusCount > 400 then
            SeenChatBusAddrs = { [addr] = true }
            SeenChatBusCount = 1
        end
    end

    if entry.is_local == true then
        RecordSentMessage(msg)
    end

    local ch = Core.Trim(tostring(entry.channel or ""))
    if #ch == 0 then ch = "Chat" end
    AppendChatHistoryEntry("chat", ch, entry.sender or "", entry.is_local == true, msg, nil)
end

local function OnLocalChatEntry(entry)
    if type(entry) ~= "table" then return end
    local cl = GetChatLogCfg()
    if not cl.enabled or not cl.record_local_mod_replies then return end
    local msg = Core.Trim(tostring(entry.msg or ""))
    if #msg == 0 then return end
    AppendChatHistoryEntry("local", "Local", entry.mod or "", false, msg, entry.ts)
end

local function PollHistoryBusesAndFlush()
    if not Config.enabled then return end

    -- Reset input history browsing cursor if chat input lost focus
    if HistoryCursor ~= nil and not Core.IsChatInputFocused() then
        ResetInputHistoryCursor()
    end

    if ChatBusSub then
        pcall(ChatBusSub.Poll, OnChatBusEntry)
    end
    if LocalChatSub then
        pcall(LocalChatSub.Poll, OnLocalChatEntry)
    end

    -- Zero mid-combat disk I/O! Flush ONLY outside matches after 60s idle (or on transition/menu-return/reload)
    if not InMatchCached and (SentHistoryDirty or ChatHistoryDirty or #PendingTextLogLines > 0) then
        local now = os.clock()
        if (now - LastHistoryDirtyAt) >= 60.0 and (now - LastHistoryFlushAt) >= 60.0 then
            FlushAllHistoryIfDirty("idle_60s")
        end
    end
end

local function ChatLocalNoHistory(msg)
    Core.ChatLocal(MOD_NAME, msg, { always_show = true, no_history = true })
end

local function HandleHistoryCommand(args)
    local cl = GetChatLogCfg()
    local ih = GetInputHistoryCfg()
    local sub = Core.Trim(tostring((args and args[1]) or ""))
    local subLow = sub:lower()

    if subLow == "help" or subLow == "?" then
        ChatLocalNoHistory("Usage: /history [N] | /history search <text> | /history sent [N] | /history clear [sent] | /history info")
        return
    end

    if subLow == "info" or subLow == "status" then
        ChatLocalNoHistory(string.format(
            "Chat log: %d/%d entries (%s, %s) | Sent arrow history: %d/%d (%s) | Auto-restore: %s (%d)",
            #ChatHistory, cl.max_entries, cl.json_file, cl.write_text_log and cl.text_file or "txt off",
            #SentHistory, ih.max_entries, ih.persist and ih.file or "memory only",
            cl.auto_restore and "ON" or "OFF", cl.restore_count))
        return
    end

    if subLow == "clear" then
        local target = Core.Trim(tostring((args and args[2]) or "")):lower()
        if target == "sent" or target == "input" then
            SentHistory = {}
            ResetInputHistoryCursor()
            SentHistoryDirty = true
            FlushSentHistoryToDisk()
            ChatLocalNoHistory("Cleared sent arrow-key history.")
            return
        end
        ChatHistory = {}
        PendingTextLogLines = {}
        ChatHistoryDirty = true
        FlushChatHistoryToDisk()
        if cl.write_text_log then
            Core.WriteFile(ResolveModFilePath(cl.text_file, "chat_log.txt"), "")
        end
        if target == "all" then
            SentHistory = {}
            ResetInputHistoryCursor()
            SentHistoryDirty = true
            FlushSentHistoryToDisk()
            ChatLocalNoHistory("Cleared chat log AND sent arrow-key history.")
        else
            ChatLocalNoHistory("Cleared chat history log (use '/history clear sent' or '/history clear all' for arrow history).")
        end
        return
    end

    if subLow == "sent" or subLow == "input" or subLow == "cmds" then
        if #SentHistory == 0 then
            ChatLocalNoHistory("Sent arrow history is empty.")
            return
        end
        local count = math.max(1, math.min(40, math.floor(tonumber(args[2]) or 15)))
        local total = #SentHistory
        local startIdx = math.max(1, total - count + 1)
        local lines = { string.format("--- Last %d sent message(s) (%d total) ---", total - startIdx + 1, total) }
        for i = startIdx, total do
            lines[#lines + 1] = string.format("%d) %s", i, SentHistory[i])
        end
        ChatLocalNoHistory(table.concat(lines, "\n"))
        return
    end

    if #ChatHistory == 0 then
        ChatLocalNoHistory("Chat history is empty.")
        return
    end

    -- Search mode: `/history search <query>` OR `/history <non-numeric query>`
    local query = nil
    if subLow == "search" or subLow == "find" then
        local parts = {}
        for i = 2, #(args or {}) do parts[#parts + 1] = tostring(args[i]) end
        query = Core.Trim(table.concat(parts, " "))
        if #query == 0 then
            ChatLocalNoHistory("Usage: /history search <text>")
            return
        end
    elseif #sub > 0 and tonumber(sub) == nil then
        local parts = {}
        for i = 1, #(args or {}) do parts[#parts + 1] = tostring(args[i]) end
        query = Core.Trim(table.concat(parts, " "))
    end

    if query ~= nil then
        local qLow = query:lower()
        local matches = {}
        for _, rec in ipairs(ChatHistory) do
            local hay = (tostring(rec.sender or "") .. " " .. tostring(rec.msg or "") .. " " .. tostring(rec.channel or "")):lower()
            if hay:find(qLow, 1, true) then
                matches[#matches + 1] = rec
            end
        end
        if #matches == 0 then
            ChatLocalNoHistory("No chat history entries matching '" .. query .. "'.")
            return
        end
        local maxShow = 25
        local startIdx = math.max(1, #matches - maxShow + 1)
        local batch = {
            {
                msg = string.format("--- History matches for '%s' (%d/%d) ---", query, #matches - startIdx + 1, #matches),
                sender = "",
                is_local = false,
                channel = "History",
                color_tag = "UI.Color.Menu.PingGreen",
            },
        }
        for i = startIdx, #matches do
            batch[#batch + 1] = BuildInjectEntryFromHistory(matches[i], cl.show_timestamps)
        end
        local okInj = Core.InjectChatEntries(batch, { notify = true, scroll_to_bottom = true })
        if not okInj then
            ChatLocalNoHistory(string.format("Found %d match(es) for '%s' (chat widget unavailable).", #matches, query))
        end
        return
    end

    -- Default: display last N saved chat entries directly into the chat box
    local count = math.max(1, math.min(50, math.floor(tonumber(sub) or cl.restore_count or 15)))
    local total = #ChatHistory
    local startIdx = math.max(1, total - count + 1)
    local batch = {
        {
            msg = string.format("--- Chat History (last %d of %d) ---", total - startIdx + 1, total),
            sender = "",
            is_local = false,
            channel = "History",
            color_tag = "UI.Color.Menu.PingGreen",
        },
    }
    for i = startIdx, total do
        batch[#batch + 1] = BuildInjectEntryFromHistory(ChatHistory[i], cl.show_timestamps)
    end
    local okInj = Core.InjectChatEntries(batch, { notify = true, scroll_to_bottom = true })
    if not okInj then
        ChatLocalNoHistory("Could not inject chat history into active chat widget.")
    end
end

local function ApplyAll(reason, force)
    if not Config.enabled then return 0 end

    local count = 0
    local state = InspectSceneContext(false)

    -- Clean per-instance caches whenever HUD SceneRoot changes (map switch / !nextmap / lobby return)
    local rootChanged = (state.rootAddr ~= "" and state.rootAddr ~= LastSceneRootAddr)
    if rootChanged then
        LastSceneRootAddr = state.rootAddr
        LastAppliedWidgetKey = {}
        LastAppliedSlotKey = {}
        MasterSizeByChatAddr = {}
        RestoredListViewAddrs = {}
        NavLockStateByChatAddr = {}
        LastActiveContext = ""
        LayoutSettled = false
        AutoRestoreSettled = false
        FlushAllHistoryIfDirty("root_changed")
        Core.RunLuaGC(false)
        DebugLog("New SceneRoot detected -> cleared chat instance caches (" .. state.rootAddr .. ")")
    end

    local inMatchNow = (#state.inGameScenes > 0)
    InMatchCached = inMatchNow
    if WasInMatch and not inMatchNow then
        FlushAllHistoryIfDirty("menu_return")
    end
    WasInMatch = inMatchNow

    -- Only retry StaticFindObject for templates on force or SceneRoot transitions (never every 250ms!)
    if force or rootChanged or LastTemplateTryRootAddr ~= state.rootAddr then
        LastTemplateTryRootAddr = state.rootAddr
        if PatchChatTemplates(force) then
            count = count + 1
        end
    end

    -- 1) Live In-Game Chat (Gameplay / Pre-Game Loadout / In-Game Settings / after !nextmap)
    if inMatchNow then
        local ctxName = DetermineContextName(state, true)
        local profile = ResolveProfile(ctxName)
        local ctxChanged = (LastActiveContext ~= ("ig:" .. ctxName))
        if ctxChanged then
            LastActiveContext = "ig:" .. ctxName
            LayoutSettled = false
        end

        local needLayout = force or rootChanged or ctxChanged or not LayoutSettled
        local needRestore = force or rootChanged or not AutoRestoreSettled
        if needLayout or needRestore then
            local allHadWidget = true
            local allRestored = true
            for _, igScene in ipairs(state.inGameScenes) do
                local textChat = Core.SafeGet(igScene, "TextChatWidget")
                if Core.IsValidObj(textChat) then
                    if needLayout then
                        local wChanged = ApplyToChatWidget(textChat, profile, force)
                        local slot = Core.SafeGet(textChat, "Slot")
                        local sChanged = false
                        if Core.IsValidObj(slot) then
                            sChanged = ApplyToInGameOverlaySlot(slot, textChat, profile, force, false)
                        end
                        SyncChatInputNavigationLock(textChat, force)
                        if wChanged or sChanged then
                            count = count + 1
                            local desc = string.format("[InGame:%s] %.0fx%.0f align=(%s,%s)",
                                ctxName, profile.width, profile.height, profile.align_x, profile.align_y)
                            Log("Applied " .. desc .. " -> " .. Core.GetObjFullName(igScene))
                            Core.RecordEvent(MOD_NAME, "Applied " .. desc)
                        end
                    end
                    if needRestore then
                        local _, rSettled = TryAutoRestoreChatHistory(textChat)
                        if not rSettled then allRestored = false end
                    end
                else
                    allHadWidget = false
                    allRestored = false
                end
            end
            if needLayout and allHadWidget then LayoutSettled = true end
            if needRestore and allRestored then AutoRestoreSettled = true end
        end
    end

    -- 2) Live Main Menu / Custom Lobby / Main Menu Settings Chat
    if #state.mainMenuScenes > 0 then
        local ctxName = DetermineContextName(state, false)
        local profile = ResolveProfile(ctxName)
        local ctxChanged = (LastActiveContext ~= ("mm:" .. ctxName))
        if ctxChanged then
            LastActiveContext = "mm:" .. ctxName
            LayoutSettled = false
        end

        local needLayout = force or rootChanged or ctxChanged or not LayoutSettled
        local needRestore = force or rootChanged or not AutoRestoreSettled
        if needLayout or needRestore then
            local allHadWidget = true
            local allRestored = true
            for _, mmScene in ipairs(state.mainMenuScenes) do
                local textChat = Core.SafeGet(mmScene, "WBP_TextChat")
                if Core.IsValidObj(textChat) then
                    if needLayout then
                        local wChanged = ApplyToChatWidget(textChat, profile, force)
                        local hbSlot = Core.SafeGet(textChat, "Slot")
                        local hbox = Core.IsValidObj(hbSlot) and Core.SafeGet(hbSlot, "Parent") or nil
                        local canvasSlot = Core.IsValidObj(hbox) and Core.SafeGet(hbox, "Slot") or nil
                        local sChanged = false
                        if Core.IsValidObj(canvasSlot) then
                            sChanged = ApplyToMenuCanvasSlot(canvasSlot, hbox, profile, force, false)
                        end
                        SyncChatInputNavigationLock(textChat, force)
                        if wChanged or sChanged then
                            count = count + 1
                            local desc = string.format("[Menu:%s] %.0fx%.0f align=(%s,%s) pos=(%.0f,%.0f)",
                                ctxName, profile.width, profile.height, profile.align_x, profile.align_y,
                                profile.slot_x, profile.slot_y)
                            Log("Applied " .. desc .. " -> " .. Core.GetObjFullName(mmScene))
                            Core.RecordEvent(MOD_NAME, "Applied " .. desc)
                        end
                    end
                    if needRestore then
                        local _, rSettled = TryAutoRestoreChatHistory(textChat)
                        if not rSettled then allRestored = false end
                    end
                else
                    allHadWidget = false
                    allRestored = false
                end
            end
            if needLayout and allHadWidget then LayoutSettled = true end
            if needRestore and allRestored then AutoRestoreSettled = true end
        end
    end

    if force and count == 0 then
        Log("(" .. tostring(reason) .. ") No live TextChat changes needed or no chat scene active yet.")
    end
    return count
end

--------------------------------------------------------------------------------
-- 4. Reborn Core Inspect Snapshot (`/inspect BetterChat`)
--------------------------------------------------------------------------------

local function BuildInspectSnapshot()
    local state = InspectSceneContext(true)
    local igCtx = DetermineContextName(state, true)
    local mmCtx = DetermineContextName(state, false)
    local chatUI = Core.GetLiveChatUI(false)

    local inGameWidgets = {}
    for _, ig in ipairs(state.inGameScenes) do
        local tc = Core.SafeGet(ig, "TextChatWidget")
        local sb = FindMasterSizeBox(tc)
        local slot = Core.IsValidObj(tc) and Core.SafeGet(tc, "Slot") or nil
        inGameWidgets[#inGameWidgets + 1] = {
            scene = Core.GetObjFullName(ig),
            widget_valid = Core.IsValidObj(tc),
            width_override = Core.IsValidObj(sb) and Core.SafeGet(sb, "WidthOverride") or nil,
            height_override = Core.IsValidObj(sb) and Core.SafeGet(sb, "HeightOverride") or nil,
            slot_h = Core.IsValidObj(slot) and Core.SafeGet(slot, "HorizontalAlignment") or nil,
            slot_v = Core.IsValidObj(slot) and Core.SafeGet(slot, "VerticalAlignment") or nil,
        }
    end

    local mainMenuWidgets = {}
    for _, mm in ipairs(state.mainMenuScenes) do
        local tc = Core.SafeGet(mm, "WBP_TextChat")
        local sb = FindMasterSizeBox(tc)
        local hbSlot = Core.IsValidObj(tc) and Core.SafeGet(tc, "Slot") or nil
        local hbox = Core.IsValidObj(hbSlot) and Core.SafeGet(hbSlot, "Parent") or nil
        local cSlot = Core.IsValidObj(hbox) and Core.SafeGet(hbox, "Slot") or nil
        local ax, ay, alx, aly, px, py = ReadCanvasSlotState(cSlot)
        mainMenuWidgets[#mainMenuWidgets + 1] = {
            scene = Core.GetObjFullName(mm),
            widget_valid = Core.IsValidObj(tc),
            width_override = Core.IsValidObj(sb) and Core.SafeGet(sb, "WidthOverride") or nil,
            height_override = Core.IsValidObj(sb) and Core.SafeGet(sb, "HeightOverride") or nil,
            anchor = { x = ax, y = ay },
            alignment = { x = alx, y = aly },
            position = { x = px, y = py },
        }
    end

    return {
        config = {
            enabled = Config.enabled ~= false,
            width = Config.width,
            height = Config.height,
            scale = Config.scale,
            offset_x = Config.offset_x,
            offset_y = Config.offset_y,
            entry_preview_time = Config.entry_preview_time,
            delay_for_entry_outro = Config.delay_for_entry_outro,
            contexts = Config.contexts,
            input_history = GetInputHistoryCfg(),
            chat_log = GetChatLogCfg(),
        },
        state = {
            config_rev = ConfigRev,
            last_active_context = LastActiveContext,
            detected_ingame_context = igCtx,
            detected_mainmenu_context = mmCtx,
            has_settings = state.hasSettings == true,
            has_loadout = state.hasLoadout == true,
            is_lobby = state.isLobby == true,
            play_tab_idx = state.playTabIdx,
            scene_root_addr = state.rootAddr,
            hud = state.diag and state.diag.hud or nil,
            scene_root = state.diag and state.diag.root or nil,
            all_scenes = state.diag and state.diag.scenes or {},
            text_chat_vm_valid = Core.IsValidObj(chatUI.chatVM),
            text_chat_widget_valid = Core.IsValidObj(chatUI.chatWidget),
            sent_history_count = #SentHistory,
            input_history_cursor = HistoryCursor,
            chat_log_count = #ChatHistory,
            restored_views_count = RestoredViewCount,
            nav_locked_widgets_count = NavLockedWidgetCount,
            keybinds_registered = KeyBindsRegistered,
        },
        widgets = {
            in_game = inGameWidgets,
            main_menu = mainMenuWidgets,
        },
        last_error = LastError,
    }
end

--------------------------------------------------------------------------------
-- 5. Initialization, Reborn Core Registration & Zero-Scan GameThread Loop
--------------------------------------------------------------------------------

LoadConfig()
LoadSentHistoryFromDisk()
LoadChatHistoryFromDisk()
RegisterInputHistoryKeyBinds()

ChatBusSub = Core.CreateChatBusSubscriber({
    mod_name = MOD_NAME,
    engine = EngineCtx,
    can_takeover_stale = true,
    resolve_vm = function()
        local ui = Core.GetLiveChatUI(false)
        if Core.IsValidObj(ui.chatVM) then return ui.chatVM end
        return EngineCtx:GetTextChatVM(false)
    end,
})

LocalChatSub = Core.CreateLocalChatSubscriber({
    include_existing = true,
})

Core.RegisterCommand(MOD_NAME, "history", function(args)
    HandleHistoryCommand(args)
end, {
    aliases = { "chatlog", "chathistory" },
    usage = "/history [N | search <text> | sent [N] | clear [sent|all] | info]",
    description = "Display, search, or clear BetterChat saved chat & sent history",
})

Core.RegisterReload(MOD_NAME, function(reason)
    FlushSentHistoryToDisk()
    FlushChatHistoryToDisk()
    LoadConfig()
    LoadSentHistoryFromDisk()
    LoadChatHistoryFromDisk()
    local n = ApplyAll("reload:" .. tostring(reason or "reload"), true)
    return string.format("%.0fx%.0f (%d target(s), %d chat / %d sent history)",
        tonumber(Config.width) or 620,
        tonumber(Config.height) or 320,
        tonumber(n) or 0,
        #ChatHistory,
        #SentHistory)
end)

Core.RegisterInspect(MOD_NAME, function()
    return BuildInspectSnapshot()
end)

Core.OnWorldTransition(MOD_NAME, function(info)
    FlushAllHistoryIfDirty("world_transition")
    InMatchCached = (info and info.in_match == true) or false
    LayoutSettled = false
    AutoRestoreSettled = false
    MatchSkipToggle = false
    LastActiveContext = ""
end)

Core.DelayGameThread(800, function()
    local ok, err = pcall(ApplyAll, "startup", false)
    if not ok then
        LastError = "Startup error: " .. tostring(err)
        Log("ERROR in startup: " .. tostring(err))
        Core.RecordEvent(MOD_NAME, LastError)
    end
end)

local function RunPoll()
    if InMatchCached then
        MatchSkipToggle = not MatchSkipToggle
        if MatchSkipToggle then
            return false -- 500ms effective cadence during active matches
        end
    else
        MatchSkipToggle = false
    end

    local ok, err = pcall(ApplyAll, "poll", false)
    if not ok then
        LastError = "Poll error: " .. tostring(err)
        Log("ERROR in poll: " .. tostring(err))
        Core.RecordEvent(MOD_NAME, LastError)
    end
    local okH, errH = pcall(PollHistoryBusesAndFlush)
    if not okH then
        LastError = "History poll error: " .. tostring(errH)
        DebugLog(LastError)
    end
    return false
end

local interval = math.max(150, tonumber(Config.poll_interval_ms) or 250)
Core.LoopGameThread(interval, RunPoll)

Core.RecordEvent(MOD_NAME, "Initialized", {
    width = tonumber(Config.width) or 620,
    height = tonumber(Config.height) or 320,
    sent_history_loaded = #SentHistory,
    chat_log_loaded = #ChatHistory,
})

Log(string.format("Ready (%.0fx%.0f | contexts: main_menu=%s, lobby=%s/%s, loadout=%s, ingame=%s, settings=%s %.0fx%.0f | Up/Down history: %d loaded | Chat log: %d loaded | /history, /reload BetterChat, /inspect BetterChat).",
    tonumber(Config.width) or 620,
    tonumber(Config.height) or 320,
    ResolveProfile("main_menu").align_x,
    ResolveProfile("lobby").align_x, ResolveProfile("lobby").align_y,
    ResolveProfile("loadout").align_x,
    ResolveProfile("ingame").align_x,
    ResolveProfile("settings").align_x,
    ResolveProfile("settings").width, ResolveProfile("settings").height,
    #SentHistory,
    #ChatHistory
))
