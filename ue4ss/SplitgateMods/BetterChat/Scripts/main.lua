-- ============================================================================
-- BetterChat (SplitgateMods)
-- Context-aware TextChat size & positioning for Splitgate 2 (Client-Side):
--   - Automatically adapts chat width, height, and screen position per screen:
--       * main_menu : right / center (configured width x height)
--       * lobby     : top-left corner (configured width x height, offset 36,24)
--       * loadout   : right / center (pre-game & pause loadout selection)
--       * ingame    : left / center  (live gameplay, persists across !nextmap!)
--       * settings  : right / center (configured width x height in Settings menu)
--   - 100% O(1) SceneManager pointer walk (ZERO FindAllOf calls, 0% stutter!):
--       LocalPlayer -> PC -> MyHUD -> SceneManager -> SceneRoot -> Layers/Stacks/Scenes
--   - Live reload via hotkey (default F9) or console `betterchat_reload` / `betterchat_inspect`.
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
    enable_reload_hotkey = true,
    reload_hotkey = "F9",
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
local PatchedMasterTemplateRev = -1
local PatchedInGameSlotRev = -1
local PatchedMenuSlotRev = -1
local LastTemplateTryRootAddr = ""
local LastSceneRootAddr = ""
local LastActiveContext = ""
local LastAppliedWidgetKey = {}
local LastAppliedSlotKey = {}
local MasterSizeByChatAddr = {}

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

local function ResolveProfile(contextName)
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

    return {
        name    = contextName,
        align_x = alignX,
        align_y = alignY,
        h_val   = HALIGN_MAP[alignX] or 3,
        v_val   = VALIGN_MAP[alignY] or 2,
        ax      = ANCHOR_X_MAP[alignX] or 1.0,
        ay      = ANCHOR_Y_MAP[alignY] or 0.5,
        width   = width,
        height  = height,
        scale   = scale,
        slot_x  = ctxOffX,
        slot_y  = ctxOffY,
        trans_x = baseOffX,
        trans_y = baseOffY,
    }
end

local function LoadConfig()
    Config = Core.LoadJsonConfig(MOD_DIR .. "config.json", DEFAULT_CONFIG, Log)
    -- Merge any missing context entries from DEFAULT_CONTEXTS cleanly
    if type(Config.contexts) ~= "table" then
        Config.contexts = {}
    end
    for k, def in pairs(DEFAULT_CONTEXTS) do
        if type(Config.contexts[k]) ~= "table" then
            Config.contexts[k] = def
        end
    end
    ConfigRev = ConfigRev + 1
    LastAppliedWidgetKey = {}
    LastAppliedSlotKey = {}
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

    local stateKey = string.format("%d:%s:%.0fx%.0f:%.2f:%.0f,%.0f",
        ConfigRev, profile.name, profile.width, profile.height, profile.scale, profile.trans_x, profile.trans_y)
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
    local stateKey = string.format("%d:%s:%d,%d:%.0f,%.0f",
        ConfigRev, profile.name, profile.h_val, profile.v_val, profile.slot_x, profile.slot_y)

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
    local stateKey = string.format("%d:%s:%.2f,%.2f:%.0f,%.0f", ConfigRev, profile.name, ax, ay, posX, posY)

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

local function InspectSceneContext(collectDiag)
    local state = {
        inGameScenes   = {},
        mainMenuScenes = {},
        rootAddr       = "",
        hasSettings    = false,
        hasLoadout     = false,
        isLobby        = false,
        playTabIdx     = -1,
        diag           = collectDiag and { hud = "nil", root = "nil", scenes = {} } or nil,
    }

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
        LastActiveContext = ""
        Core.RunLuaGC(false)
        DebugLog("New SceneRoot detected -> cleared chat instance caches (" .. state.rootAddr .. ")")
    end

    -- Only retry StaticFindObject for templates on force or SceneRoot transitions (never every 250ms!)
    if force or rootChanged or LastTemplateTryRootAddr ~= state.rootAddr then
        LastTemplateTryRootAddr = state.rootAddr
        if PatchChatTemplates(force) then
            count = count + 1
        end
    end

    -- 1) Live In-Game Chat (Gameplay / Pre-Game Loadout / In-Game Settings / after !nextmap)
    if #state.inGameScenes > 0 then
        local ctxName = DetermineContextName(state, true)
        local profile = ResolveProfile(ctxName)
        local ctxChanged = (LastActiveContext ~= ("ig:" .. ctxName))
        if ctxChanged then
            LastActiveContext = "ig:" .. ctxName
        end

        for _, igScene in ipairs(state.inGameScenes) do
            local textChat = Core.SafeGet(igScene, "TextChatWidget")
            if Core.IsValidObj(textChat) then
                local wChanged = ApplyToChatWidget(textChat, profile, force)
                local slot = Core.SafeGet(textChat, "Slot")
                local sChanged = false
                if Core.IsValidObj(slot) then
                    sChanged = ApplyToInGameOverlaySlot(slot, textChat, profile, force, false)
                end
                if wChanged or sChanged then
                    count = count + 1
                    Log(string.format("Applied [InGame:%s] %.0fx%.0f align=(%s,%s) -> %s",
                        ctxName, profile.width, profile.height, profile.align_x, profile.align_y,
                        Core.GetObjFullName(igScene)))
                end
            end
        end
    end

    -- 2) Live Main Menu / Custom Lobby / Main Menu Settings Chat
    if #state.mainMenuScenes > 0 then
        local ctxName = DetermineContextName(state, false)
        local profile = ResolveProfile(ctxName)
        local ctxChanged = (LastActiveContext ~= ("mm:" .. ctxName))
        if ctxChanged then
            LastActiveContext = "mm:" .. ctxName
        end

        for _, mmScene in ipairs(state.mainMenuScenes) do
            local textChat = Core.SafeGet(mmScene, "WBP_TextChat")
            if Core.IsValidObj(textChat) then
                local wChanged = ApplyToChatWidget(textChat, profile, force)
                local hbSlot = Core.SafeGet(textChat, "Slot")
                local hbox = Core.IsValidObj(hbSlot) and Core.SafeGet(hbSlot, "Parent") or nil
                local canvasSlot = Core.IsValidObj(hbox) and Core.SafeGet(hbox, "Slot") or nil
                local sChanged = false
                if Core.IsValidObj(canvasSlot) then
                    sChanged = ApplyToMenuCanvasSlot(canvasSlot, hbox, profile, force, false)
                end
                if wChanged or sChanged then
                    count = count + 1
                    Log(string.format("Applied [Menu:%s] %.0fx%.0f align=(%s,%s) pos=(%.0f,%.0f) -> %s",
                        ctxName, profile.width, profile.height, profile.align_x, profile.align_y,
                        profile.slot_x, profile.slot_y, Core.GetObjFullName(mmScene)))
                end
            end
        end
    end

    if force and count == 0 then
        Log("(" .. tostring(reason) .. ") No live TextChat changes needed or no chat scene active yet.")
    end
    return count
end

--------------------------------------------------------------------------------
-- 4. Diagnostics & Console Commands
--------------------------------------------------------------------------------

local function InspectChatWidgets()
    local state = InspectSceneContext(true)
    local igCtx = DetermineContextName(state, true)
    local mmCtx = DetermineContextName(state, false)
    Log("--- BetterChat Inspect ---")
    Log(string.format("  Detected flags : settings=%s | loadout=%s | lobby=%s (playTabIdx=%d)",
        tostring(state.hasSettings), tostring(state.hasLoadout), tostring(state.isLobby), state.playTabIdx))
    Log(string.format("  Active context : InGame='%s' | MainMenu='%s'", igCtx, mmCtx))
    if state.diag then
        Log("  HUD            : " .. tostring(state.diag.hud))
        Log("  SceneRoot      : " .. tostring(state.diag.root))
        Log("  All Scenes     : " .. (#state.diag.scenes > 0 and table.concat(state.diag.scenes, ", ") or "<none>"))
    end
    for i, ig in ipairs(state.inGameScenes) do
        local tc = Core.SafeGet(ig, "TextChatWidget")
        local sb = FindMasterSizeBox(tc)
        local slot = Core.IsValidObj(tc) and Core.SafeGet(tc, "Slot") or nil
        Log(string.format("  [InGame %d] Size=%sx%s | H=%s V=%s | %s",
            i,
            Core.IsValidObj(sb) and tostring(Core.SafeGet(sb, "WidthOverride")) or "?",
            Core.IsValidObj(sb) and tostring(Core.SafeGet(sb, "HeightOverride")) or "?",
            Core.IsValidObj(slot) and tostring(Core.SafeGet(slot, "HorizontalAlignment")) or "nil",
            Core.IsValidObj(slot) and tostring(Core.SafeGet(slot, "VerticalAlignment")) or "nil",
            Core.GetObjFullName(ig)))
    end
    for i, mm in ipairs(state.mainMenuScenes) do
        local tc = Core.SafeGet(mm, "WBP_TextChat")
        local sb = FindMasterSizeBox(tc)
        local hbSlot = Core.IsValidObj(tc) and Core.SafeGet(tc, "Slot") or nil
        local hbox = Core.IsValidObj(hbSlot) and Core.SafeGet(hbSlot, "Parent") or nil
        local cSlot = Core.IsValidObj(hbox) and Core.SafeGet(hbox, "Slot") or nil
        local ax, ay, alx, aly, px, py = ReadCanvasSlotState(cSlot)
        Log(string.format("  [MainMenu %d] Size=%sx%s | Anchor=(%s,%s) Align=(%s,%s) Pos=(%s,%s) | %s",
            i,
            Core.IsValidObj(sb) and tostring(Core.SafeGet(sb, "WidthOverride")) or "?",
            Core.IsValidObj(sb) and tostring(Core.SafeGet(sb, "HeightOverride")) or "?",
            tostring(ax), tostring(ay), tostring(alx), tostring(aly), tostring(px), tostring(py),
            Core.GetObjFullName(mm)))
    end
    Log("--- End Inspect ---")
end

--------------------------------------------------------------------------------
-- 5. Initialization & Zero-Scan GameThread Loop
--------------------------------------------------------------------------------

LoadConfig()

pcall(function()
    RegisterConsoleCommandHandler("betterchat_reload", function()
        ExecuteInGameThread(function()
            local ok, err = pcall(function()
                LoadConfig()
                ApplyAll("console reload", true)
            end)
            if not ok then Log("ERROR in betterchat_reload: " .. tostring(err)) end
        end)
        return true
    end)
    RegisterConsoleCommandHandler("betterchat_inspect", function()
        ExecuteInGameThread(function()
            local ok, err = pcall(InspectChatWidgets)
            if not ok then Log("ERROR in betterchat_inspect: " .. tostring(err)) end
        end)
        return true
    end)
end)

if Config.enable_reload_hotkey then
    local kc = Core.ResolveKeyEnum(Config.reload_hotkey or "F9")
    if kc then
        pcall(function()
            RegisterKeyBind(kc, function()
                ExecuteInGameThread(function()
                    local ok, err = pcall(function()
                        LoadConfig()
                        ApplyAll("hotkey " .. tostring(Config.reload_hotkey or "F9"), true)
                    end)
                    if not ok then Log("ERROR in hotkey reload: " .. tostring(err)) end
                end)
            end)
        end)
    end
end

Core.DelayGameThread(800, function()
    local ok, err = pcall(ApplyAll, "startup", false)
    if not ok then Log("ERROR in startup: " .. tostring(err)) end
end)

local function RunPoll()
    local ok, err = pcall(ApplyAll, "poll", false)
    if not ok then Log("ERROR in poll: " .. tostring(err)) end
    return false
end

local interval = math.max(150, tonumber(Config.poll_interval_ms) or 250)
Core.LoopGameThread(interval, RunPoll)

Log(string.format("Ready (%.0fx%.0f | contexts: main_menu=%s, lobby=%s/%s, loadout=%s, ingame=%s, settings=%s %.0fx%.0f | O(1) SceneManager mode, hotkey='%s').",
    tonumber(Config.width) or 620,
    tonumber(Config.height) or 320,
    ResolveProfile("main_menu").align_x,
    ResolveProfile("lobby").align_x, ResolveProfile("lobby").align_y,
    ResolveProfile("loadout").align_x,
    ResolveProfile("ingame").align_x,
    ResolveProfile("settings").align_x,
    ResolveProfile("settings").width, ResolveProfile("settings").height,
    tostring(Config.reload_hotkey or "F9")
))
