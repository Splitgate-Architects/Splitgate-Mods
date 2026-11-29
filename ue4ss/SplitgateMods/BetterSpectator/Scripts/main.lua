-- ============================================================================
-- BetterSpectator (SplitgateMods - Client-Side Caster & Spectator Suite)
-- Target: Splitgate: Arena Reloaded / Splitgate 2 (PortalWars2, UE 5.5.4)
--
-- Features:
--   1) Strict Spectator-Only Activation + Chat/Text-Input Focus Guard
--   2) Deterministic Slot Assignment ([1]-[4] Team 1, [5]-[8] Team 2) &
--      non-duplicating [1]-[8] Player/Scoreboard Prefixes + Bot Spectating unlock
--   3) Instant Player Switching via Hotkeys 1-8 & Chat Commands (/spec, !spec)
--      without fighting native SGAR controls (F Free-Cam, LMB/RMB, F1-F8, WASD)
--   4) Wallhack / X-Ray Team Outlines (Toggle: X) via native CustomDepth Stencil
--      + UGF1047PlayerTeamCosmeticComponent across Character & Skin actors
--   5) Caster QoL:
--        * Player-Locked Third-Person Camera (Toggle: V) — mouse-orbitable or
--          follow-shoulder behind the locked player, zero weapon-hiding bugs!
--        * Auto-Director (Toggle: G) — no conflict with WASD movement!
--
-- Architecture:
--   - ZERO native C++ function hooks (encrypted UFunction::Func pointers)
--   - ZERO full-object scans in polling loops (100% O(1) cached pointers)
--   - Single-threaded GameThread timers via Core.LoopGameThread
-- ============================================================================

local MOD_NAME = "BetterSpectator"

local function BootstrapShared()
    local base = nil
    for entry in (package.path or ""):gmatch("[^;]+") do
        local norm = entry:gsub("\\", "/")
        local root = norm:match("^(.-/SplitgateMods)/" .. MOD_NAME .. "/[Ss]cripts/")
            or norm:match("^(.-/Mods)/" .. MOD_NAME .. "/[Ss]cripts/")
        if root and #root > 0 then base = root; break end
    end
    base = base or "SplitgateMods"
    package.path = base .. "/shared/?.lua;"
        .. base .. "/" .. MOD_NAME .. "/Scripts/?.lua;"
        .. (package.path or "")
    return base .. "/" .. MOD_NAME .. "/"
end

local MOD_DIR = BootstrapShared()
local Core = require("sg2_core")
local Slots = require("slots")
local XRay = require("xray")
local Camera = require("camera")

local function Log(msg)
    print("[" .. MOD_NAME .. "] " .. tostring(msg) .. "\n")
end

--------------------------------------------------------------------------------
-- 1. Default Configuration & Shared Context
--------------------------------------------------------------------------------

local DEFAULT_CONFIG = {
    enabled = true,
    xray_default_on = true,
    xray_toggle_key = "X",
    freecam_toggle_key = "",
    thirdperson_toggle_key = "V",
    thirdperson_mode = "orbit",
    thirdperson_distance = 240.0,
    thirdperson_shoulder_offset = 45.0,
    thirdperson_height_offset = 75.0,
    autodirector_toggle_key = "G",
    autodirector_default_on = false,
    autodirector_idle_seconds = 4.0,
    autodirector_switch_cooldown_seconds = 2.5,
    autodirector_death_linger_seconds = 1.2,
    show_slot_prefixes = true,
    player_name_scale = 1.35,
    xray_range = 1000000.0,
    xray_bounds_scale = 15.0,
    unlock_bot_spectating = true,
    debug_log = false,
    show_feedback_in_chat = true,
    chat_channel = "UI.Chat.Text.Channel.Lobby",
    switch_blend_time = 0.0,
    team1_stencil_value = 0,
    team2_stencil_value = 0,
    prefix_player_state = true,
    prefix_scoreboard_widgets = true,
    refresh_interval_ms = 1000,
    fast_tick_ms = 200,
    enable_reload_hotkey = false,
    reload_hotkey = "F6",
}

local FEEDBACK_TAG = "[Spec] "

local Ctx = {
    Core = Core,
    Engine = Core.CreateEngineContext(Log),
    Slots = Slots,
    XRay = XRay,
    Camera = Camera,
    Log = Log,
    mod_dir = MOD_DIR,
    config = {},
    state = {
        cached_pc = nil,
        cached_gs_addr = "",
        cached_spec_team_id = nil,
        is_spectating = false,
        spec_candidate_since = nil,
        xray_enabled = true,
        xray_last_stats = { players = 0, meshes = 0, cosmetics = 0 },
        thirdperson_active = false,
        tp_loop_active = false,
        autodirector_enabled = false,
        orig_auto_manage_camera = nil,
        locked_ps_addr = "",
        locked_pawn_addr = "",
        locked_slot = nil,
        dead_target_since = nil,
        last_manual_input_clock = 0.0,
        last_auto_switch_clock = 0.0,
        last_hotkey_clock = {},
        slots = {},
        players_by_addr = {},
        players_by_pawn_addr = {},
        active_players = {},
        team1_raw_id = nil,
        team2_raw_id = nil,
        original_ps_names = {},
        prefixed_ps = {},
        prefixed_vms = {},
        prefixed_texts = {},
        patched_spec_opts = {},
        xray_meshes = {},
        xray_cosmetics = {},
        combat_samples = {},
        ui_cache = {
            root_addr = "",
            last_scan = 0,
            name_widgets = {},
            text_widgets = {},
            player_vms = {},
            chat_widget = nil,
        },
        seen_chat_entries = {},
        chat_vm_addr = "",
        last_chat_cnt = 0,
        processing_chat = false,
        last_slow_refresh = 0.0,
    },
}

function Ctx.DebugLog(msg)
    if Ctx.config.debug_log then
        Log("[DEBUG] " .. tostring(msg))
    end
end

function Ctx.GetLocalPC()
    if Core.IsValidObj(Ctx.state.cached_pc) then
        return Ctx.state.cached_pc
    end
    local pc = Core.GetLocalPlayerController(false, Log)
    if Core.IsValidObj(pc) and not Core.IsCDO(pc) then
        Ctx.state.cached_pc = pc
        return pc
    end
    return nil
end

function Ctx.Feedback(message)
    local msg = tostring(message or "")
    Log(msg)

    if Ctx.config.show_feedback_in_chat == false then return end

    local pc = Ctx.GetLocalPC()
    if not Core.IsValidObj(pc) then return end

    local fullLine = FEEDBACK_TAG .. msg
    local channelName = (type(Ctx.config.chat_channel) == "string" and #Ctx.config.chat_channel > 0)
        and Ctx.config.chat_channel or "UI.Chat.Text.Channel.Lobby"
    local tag = { TagName = FName(channelName) }
    local senderPS = Core.SafeGet(pc, "PlayerState")

    local okChat = Core.SafeCall(pc, "ClientSendChatMessage", tag, senderPS, Core.MakeFText(fullLine))
    if not okChat then
        Core.SafeCall(pc, "ClientMessage", fullLine, FName("Event"), 3.0)
    end
end

local function LoadConfig(isReload)
    Ctx.config = Core.LoadJsonConfig(MOD_DIR .. "config.json", DEFAULT_CONFIG, Log)
    XRay.ResetCache()

    if not isReload then
        Ctx.state.xray_enabled = (Ctx.config.xray_default_on ~= false)
        Ctx.state.autodirector_enabled = (Ctx.config.autodirector_default_on == true)
    else
        if Ctx.config.enabled == false then
            XRay.RestoreAll(Ctx)
            Slots.RestoreAllPrefixes(Ctx)
            Slots.ApplySpectatorGameOptions(Ctx, false)
            Camera.CleanupOnSpectatorExit(Ctx)
        elseif Ctx.state.is_spectating then
            if Ctx.config.show_slot_prefixes == false then
                Slots.RestoreAllPrefixes(Ctx)
            else
                Slots.ApplyPrefixes(Ctx, true)
            end
            if Ctx.state.xray_enabled then
                XRay.ApplyAll(Ctx)
            end
        end
    end
end

--------------------------------------------------------------------------------
-- 2. Strict Spectator-Only Detection & Text-Input Focus Guard
--------------------------------------------------------------------------------

local function IsTruthyFlag(v)
    return v == true or (type(v) == "number" and v ~= 0)
end

local function IsWidgetVisible(w)
    if not Core.IsValidObj(w) then return false end
    local okV, vis = Core.SafeCall(w, "GetVisibility")
    if okV and type(vis) == "number" then
        return vis ~= 1 and vis ~= 2
    end
    local prop = Core.SafeGet(w, "Visibility")
    if type(prop) == "number" then
        return prop ~= 1 and prop ~= 2
    end
    return true
end

local function CheckIsActivelySpectating(preResolvedGS)
    if Ctx.config.enabled == false then return false, false end

    local gs = (preResolvedGS ~= nil) and preResolvedGS or Ctx.Engine:GetGameState(false)
    if not Core.IsValidObj(gs) then return false, false end

    local pc = Ctx.GetLocalPC()
    if not Core.IsValidObj(pc) then return false, false end

    local ps = Core.SafeGet(pc, "PlayerState")
    local hasSpecIndicator = false
    local isExplicitSpec = false

    if Core.IsValidObj(ps) then
        if IsTruthyFlag(Core.SafeGet(ps, "bIsSpectator"))
            or IsTruthyFlag(Core.SafeGet(ps, "bOnlySpectator"))
        then
            hasSpecIndicator = true
            isExplicitSpec = true
        else
            local specTeamId = Slots.ResolveSpectatorTeamId(Ctx)
            local myTeam = Slots.GetPlayerTeamId(Core, ps)
            if myTeam >= 0 and myTeam == specTeamId then
                hasSpecIndicator = true
                isExplicitSpec = true
            end
        end
    end

    local pawn = nil
    if not hasSpecIndicator then
        if Core.IsValidObj(Core.SafeGet(pc, "SpectatorPawn")) then
            hasSpecIndicator = true
        else
            pawn = Core.SafeGet(pc, "AcknowledgedPawn")
            if not Core.IsValidObj(pawn) then pawn = Core.SafeGet(pc, "Pawn") end
            if not Core.IsValidObj(pawn) and Core.IsValidObj(ps) then
                pawn = Core.SafeGet(ps, "PawnPrivate")
            end
            if Core.IsValidObj(pawn) and Slots.IsSpectatorPawn(Core, pawn) then
                hasSpecIndicator = true
            else
                local stName = Core.ToLuaString(Core.SafeGet(pc, "StateName"))
                if stName == "Spectating" then
                    hasSpecIndicator = true
                end
            end
        end
    end

    -- Fast path for normal players: skip CharacterPawn + GAS health reflection completely!
    if not hasSpecIndicator then return false, false end

    -- Hard block: if local player is controlling a living character, NEVER activate!
    if pawn == nil then
        pawn = Core.SafeGet(pc, "AcknowledgedPawn")
        if not Core.IsValidObj(pawn) then pawn = Core.SafeGet(pc, "Pawn") end
        if not Core.IsValidObj(pawn) and Core.IsValidObj(ps) then
            pawn = Core.SafeGet(ps, "PawnPrivate")
        end
    end
    if Core.IsValidObj(pawn) and Slots.IsCharacterPawn(Core, pawn) then
        if Slots.IsPawnAlive(Core, ps, pawn) then
            return false, false
        end
    end

    return true, isExplicitSpec
end

local function HasTextInputFocus()
    local chatVM = Ctx.Engine:GetTextChatVM()
    if Core.IsValidObj(chatVM) then
        if IsTruthyFlag(Core.SafeGet(chatVM, "bDisplayFullChatWindow")) then
            return true
        end
    end

    local chatWidget = Slots.GetLiveTextChatWidget(Ctx)
    if Core.IsValidObj(chatWidget) then
        if IsTruthyFlag(Core.SafeGet(chatWidget, "bIsAlreadyOpen")) then
            return true
        end
        local inputW = Core.SafeGet(chatWidget, "WBP_TextChatInput")
        if Core.IsValidObj(inputW) then
            local okF, hasDesc = Core.SafeCall(inputW, "HasFocusedDescendants")
            if okF and hasDesc == true then return true end
            local okK, hasKbd = Core.SafeCall(inputW, "HasKeyboardFocus")
            if okK and hasKbd == true then return true end

            local textInput = Core.SafeGet(inputW, "TextInput")
            if Core.IsValidObj(textInput) then
                local okTF, tf = Core.SafeCall(textInput, "HasFocusedDescendants")
                if okTF and tf == true then return true end
                local okTK, tk = Core.SafeCall(textInput, "HasAnyUserFocus")
                if okTK and tk == true then return true end
            end
        end
        local inputOverlay = Core.SafeGet(chatWidget, "InputOverlay")
        if Core.IsValidObj(inputOverlay) and IsWidgetVisible(inputOverlay) then
            local okOF, of = Core.SafeCall(inputOverlay, "HasFocusedDescendants")
            if okOF and of == true then return true end
        end
    end

    return false
end

local function CanProcessHotkey(keyTag)
    if Ctx.config.enabled == false then return false end
    local now = os.clock()
    local last = Ctx.state.last_hotkey_clock[keyTag] or 0.0
    if (now - last) < 0.12 then return false end

    if not CheckIsActivelySpectating() then return false end
    if HasTextInputFocus() then return false end

    Ctx.state.last_hotkey_clock[keyTag] = now
    return true
end

--------------------------------------------------------------------------------
-- 3. Spectator Enter / Exit Lifecycle & Match Transitions
--------------------------------------------------------------------------------

local function OnEnterSpectator()
    Ctx.state.is_spectating = true
    Ctx.state.xray_enabled = (Ctx.config.xray_default_on ~= false)
    Ctx.state.autodirector_enabled = (Ctx.config.autodirector_default_on == true)
    Ctx.state.thirdperson_active = false
    Ctx.state.tp_loop_active = false
    Ctx.state.last_manual_input_clock = os.clock()

    Log("Entered Spectator Mode — activating BetterSpectator.")
    Slots.ApplySpectatorGameOptions(Ctx, true)
    Slots.Refresh(Ctx)
    if Ctx.state.xray_enabled then
        XRay.ApplyAll(Ctx)
    end
end

local function OnExitSpectator(reason)
    if not Ctx.state.is_spectating then return end
    Log("Exited Spectator Mode (" .. tostring(reason or "state change") .. ") — restoring vanilla state.")
    Ctx.state.is_spectating = false

    XRay.RestoreAll(Ctx)
    Slots.RestoreAllPrefixes(Ctx)
    Slots.ApplySpectatorGameOptions(Ctx, false)
    Camera.CleanupOnSpectatorExit(Ctx)

    Ctx.state.slots = {}
    Ctx.state.players_by_addr = {}
    Ctx.state.players_by_pawn_addr = {}
    Ctx.state.active_players = {}
    Ctx.state.original_ps_names = {}
    Ctx.state.ui_cache.root_addr = ""

    Core.RunLuaGC(false)
end

local function HandleMatchTransition()
    local gs = Ctx.Engine:GetGameState(false)
    local gsAddr = Core.IsValidObj(gs) and Core.GetAddressKey(gs) or ""
    if gsAddr ~= Ctx.state.cached_gs_addr then
        local hadMatch = (#Ctx.state.cached_gs_addr > 0)
        Ctx.state.cached_gs_addr = gsAddr
        Ctx.state.cached_pc = nil
        Ctx.state.cached_spec_team_id = nil
        Ctx.state.spec_candidate_since = nil
        if Ctx.state.is_spectating then
            OnExitSpectator("match change")
        elseif hadMatch then
            XRay.RestoreAll(Ctx)
            Slots.RestoreAllPrefixes(Ctx)
            Slots.ApplySpectatorGameOptions(Ctx, false)
            Camera.CleanupOnSpectatorExit(Ctx)
            Core.RunLuaGC(false)
        end
    end
    return gs
end

--------------------------------------------------------------------------------
-- 4. Local Spectator Chat Commands (/spec, !spec)
--------------------------------------------------------------------------------

local function HandleSpecCommandArgs(args)
    if #args == 0 then
        Slots.Refresh(Ctx)
        local parts = {}
        for s = 1, 8 do
            local e = Slots.GetSlot(Ctx, s)
            if e then
                parts[#parts + 1] = string.format("[%d]%s(%s)", s, e.base_name, e.team_bucket == 2 and "T2" or "T1")
            end
        end
        if #parts == 0 then
            Ctx.Feedback("No active players in slots 1-8.")
        else
            Ctx.Feedback("Slots: " .. table.concat(parts, " | "))
        end
        return
    end

    local sub = Core.Trim(args[1]):lower()
    if sub == "xray" then
        XRay.Toggle(Ctx)
        return
    elseif sub == "tp" or sub == "3p" or sub == "thirdperson" then
        Camera.ToggleThirdPerson(Ctx)
        return
    elseif sub == "tpmode" then
        local cur = tostring(Ctx.config.thirdperson_mode or "orbit"):lower()
        Ctx.config.thirdperson_mode = (cur == "orbit") and "follow" or "orbit"
        Ctx.Feedback("Third-Person Mode: " .. Ctx.config.thirdperson_mode)
        return
    elseif sub == "auto" or sub == "director" then
        Camera.ToggleAutoDirector(Ctx)
        return
    elseif sub == "namescale" and args[2] then
        local v = tonumber(args[2])
        if v and v >= 0.75 and v <= 2.5 then
            Ctx.config.player_name_scale = v
            Slots.ApplyPlayerNameVisuals(Ctx)
            Ctx.Feedback(string.format("Player Name Scale: %.2fx", v))
        else
            Ctx.Feedback("Usage: /spec namescale <0.75-2.5>")
        end
        return
    elseif sub == "list" or sub == "slots" then
        HandleSpecCommandArgs({})
        return
    end

    local query = Core.Trim(table.concat(args, " "))
    Slots.Refresh(Ctx)
    local entry, err = Slots.FindByQuery(Ctx, query)
    if not entry then
        Ctx.Feedback(tostring(err))
        return
    end
    Camera.SwitchToEntry(Ctx, entry, true, nil)
end

local function ProcessChatBusEntry(entry)
    if type(entry) ~= "table" then return end
    local msg = Core.Trim(tostring(entry.msg or ""))
    if #msg == 0 then return end

    if msg:sub(1, #FEEDBACK_TAG) == FEEDBACK_TAG then return end
    if not entry.is_local then return end

    local prefix = msg:sub(1, 1)
    if prefix ~= "/" and prefix ~= "!" then return end

    local tokens = Core.SplitArgs(msg:sub(2))
    if #tokens == 0 then return end

    local cmd = tokens[1]:lower()
    if cmd ~= "spec" and cmd ~= "spectate" then return end

    if not CheckIsActivelySpectating() then return end

    -- Leave bare `!spec` alone so HostAdmin can handle `!spec` cleanly
    if prefix == "!" and #tokens < 2 then return end

    local args = {}
    for i = 2, #tokens do args[#args + 1] = tokens[i] end
    HandleSpecCommandArgs(args)
end

local function PollTextChatCommands()
    if Ctx.state.processing_chat then return end
    if not Ctx.state.chat_bus then
        Ctx.state.chat_bus = Core.CreateChatBusSubscriber({
            mod_name = MOD_NAME,
            engine = Ctx.Engine,
        })
    end
    Ctx.state.processing_chat = true
    pcall(Ctx.state.chat_bus.Poll, ProcessChatBusEntry)
    Ctx.state.processing_chat = false
end

--------------------------------------------------------------------------------
-- 5. Keybinds (1-8, X, V, G) & Console Commands
--------------------------------------------------------------------------------

local DIGIT_KEY_MAP = {
    ["1"] = "ONE",
    ["2"] = "TWO",
    ["3"] = "THREE",
    ["4"] = "FOUR",
    ["5"] = "FIVE",
    ["6"] = "SIX",
    ["7"] = "SEVEN",
    ["8"] = "EIGHT",
    ["+"] = "OEM_PLUS",
    ["-"] = "OEM_MINUS",
    ["="] = "OEM_PLUS",
}

local function ResolveKeyCode(keyName)
    if type(keyName) ~= "string" or #keyName == 0 then return nil end
    local mapped = DIGIT_KEY_MAP[Core.Trim(keyName)] or Core.Trim(keyName)
    return Core.ResolveKeyEnum(mapped)
end

local function BindSpectatorKey(keyName, tag, actionFn)
    if type(keyName) ~= "string" or #Core.Trim(keyName) == 0 then return false end
    local kc = ResolveKeyCode(keyName)
    if not kc then
        Log("WARNING: Could not resolve key '" .. tostring(keyName) .. "' for " .. tostring(tag))
        return false
    end
    local ok, err = pcall(function()
        RegisterKeyBind(kc, function()
            ExecuteInGameThread(function()
                if not CanProcessHotkey(tag) then return end
                local okRun, errRun = pcall(actionFn)
                if not okRun then
                    Log("ERROR in hotkey " .. tostring(tag) .. ": " .. tostring(errRun))
                end
            end)
        end)
    end)
    if not ok then
        Log("WARNING: RegisterKeyBind failed for " .. tostring(tag) .. ": " .. tostring(err))
    end
    return ok
end

local function RegisterKeyBinds()
    -- Slots 1 through 8 (works for humans AND bots!)
    for slotNum = 1, 8 do
        local s = slotNum
        BindSpectatorKey(tostring(s), "slot_" .. tostring(s), function()
            Camera.SwitchToSlot(Ctx, s, true)
        end)
    end

    -- X-Ray Team Outlines Toggle (default X)
    BindSpectatorKey(Ctx.config.xray_toggle_key or "X", "xray", function()
        XRay.Toggle(Ctx)
    end)

    -- Player-Locked Third-Person Toggle (default V)
    BindSpectatorKey(Ctx.config.thirdperson_toggle_key or "V", "thirdperson", function()
        Camera.ToggleThirdPerson(Ctx)
    end)

    -- Auto-Director Toggle (default G — avoids WASD conflict!)
    BindSpectatorKey(Ctx.config.autodirector_toggle_key or "G", "autodirector", function()
        Camera.ToggleAutoDirector(Ctx)
    end)

    -- Optional config reload hotkey
    if Ctx.config.enable_reload_hotkey == true and type(Ctx.config.reload_hotkey) == "string" and #Ctx.config.reload_hotkey > 0 then
        local rkc = ResolveKeyCode(Ctx.config.reload_hotkey)
        if rkc then
            pcall(function()
                RegisterKeyBind(rkc, function()
                    ExecuteInGameThread(function()
                        LoadConfig(true)
                        Log("Reloaded config.json via hotkey.")
                    end)
                end)
            end)
        end
    end
end

local function RegisterConsoleCommands()
    local function Reg(name, fn)
        pcall(function()
            RegisterConsoleCommandHandler(name, function(_, Parameters)
                ExecuteInGameThread(function()
                    local args = {}
                    if type(Parameters) == "table" then
                        for i = 1, #Parameters do args[i] = Parameters[i] end
                    end
                    local ok, err = pcall(fn, args)
                    if not ok then Log("ERROR in " .. name .. ": " .. tostring(err)) end
                end)
                return true
            end)
        end)
    end

    Reg("bs_reload", function()
        LoadConfig(true)
        Log("Reloaded config.json.")
    end)

    Reg("bs_status", function()
        local st = Ctx.state
        local xs = st.xray_last_stats or {}
        Log(string.format("Spectating=%s | XRay=%s (p=%d,m=%d,c=%d) | 3P=%s (%s) | AutoDir=%s | LockedSlot=%s",
            tostring(st.is_spectating), tostring(st.xray_enabled),
            xs.players or 0, xs.meshes or 0, xs.cosmetics or 0,
            tostring(st.thirdperson_active), tostring(Ctx.config.thirdperson_mode or "orbit"),
            tostring(st.autodirector_enabled), tostring(st.locked_slot or "none")))
        for s = 1, 8 do
            local e = Slots.GetSlot(Ctx, s)
            if e then
                Log(string.format("  [%d] %s | %s (raw=%d) | alive=%s | bot=%s",
                    s, e.base_name, e.team_label, e.team_raw, tostring(e.is_alive), tostring(e.is_bot)))
            end
        end
    end)

    Reg("bs_inspect", function()
        local pc = Ctx.GetLocalPC()
        local ps = Core.IsValidObj(pc) and Core.SafeGet(pc, "PlayerState") or nil
        local pawn = Core.IsValidObj(pc) and (Core.SafeGet(pc, "AcknowledgedPawn") or Core.SafeGet(pc, "Pawn")) or nil
        local sp = Core.IsValidObj(pc) and Core.SafeGet(pc, "SpectatorPawn") or nil
        local okVT, vt = false, nil
        if Core.IsValidObj(pc) then okVT, vt = Core.SafeCall(pc, "GetViewTarget") end
        local stencils = XRay.ResolveStencilValues(Ctx, true)
        local xs = Ctx.state.xray_last_stats or {}

        Log("=== BetterSpectator Diagnostics ===")
        Log("  PC            : " .. Core.GetObjFullName(pc))
        Log("  PS            : " .. Core.GetObjFullName(ps))
        Log("  bIsSpectator  : " .. tostring(Core.SafeGet(ps, "bIsSpectator")) .. " | bOnlySpectator=" .. tostring(Core.SafeGet(ps, "bOnlySpectator")))
        Log("  TeamID        : " .. tostring(Slots.GetPlayerTeamId(Core, ps)) .. " (SpecTeamId=" .. tostring(Slots.ResolveSpectatorTeamId(Ctx)) .. ")")
        Log("  StateName     : " .. Core.ToLuaString(Core.SafeGet(pc, "StateName")))
        Log("  Pawn          : " .. Core.GetObjFullName(pawn))
        Log("  SpectatorPawn : " .. Core.GetObjFullName(sp))
        Log("  ViewTarget    : " .. (okVT and Core.GetObjFullName(vt) or "<nil>"))
        Log("  IsSpectating  : " .. tostring(CheckIsActivelySpectating()) .. " | NativeFreeCam=" .. tostring(Camera.IsInNativeFreeCam(Ctx)) .. " | TextFocus=" .. tostring(HasTextInputFocus()))
        Log(string.format("  XRay Stencils : Team1=%d, Team2=%d (%s) [%s]",
            stencils.team1, stencils.team2, tostring(stencils.source), table.concat(stencils.raw_dump or {}, ", ")))
        Log(string.format("  XRay Applied  : players=%d, meshes=%d, cosmetics=%d",
            xs.players or 0, xs.meshes or 0, xs.cosmetics or 0))
    end)

    Reg("bs_spec", function(args)
        if not CheckIsActivelySpectating() then Log("bs_spec requires active Spectator Mode."); return end
        HandleSpecCommandArgs(args)
    end)

    Reg("bs_xray", function()
        if not CheckIsActivelySpectating() then Log("Not spectating."); return end
        XRay.Toggle(Ctx)
    end)

    Reg("bs_tp", function()
        if not CheckIsActivelySpectating() then Log("Not spectating."); return end
        Camera.ToggleThirdPerson(Ctx)
    end)

    Reg("bs_auto", function()
        if not CheckIsActivelySpectating() then Log("Not spectating."); return end
        Camera.ToggleAutoDirector(Ctx)
    end)

    Reg("bs_namescale", function(args)
        local v = tonumber(args[1])
        if not v or v < 0.75 or v > 2.5 then
            Log("Usage: bs_namescale <0.75-2.5>")
            return
        end
        Ctx.config.player_name_scale = v
        Slots.ApplyPlayerNameVisuals(Ctx)
        Log(string.format("Player Name Scale set to %.2fx.", v))
    end)
end

--------------------------------------------------------------------------------
-- 6. Startup & Single-Threaded GameThread Main Loop
--------------------------------------------------------------------------------

Log("Initializing BetterSpectator (Client-Side)...")
LoadConfig(false)
RegisterKeyBinds()
RegisterConsoleCommands()

local fastMs = math.max(100, tonumber(Ctx.config.fast_tick_ms) or 200)
local idlePollCounter = 0

Core.LoopGameThread(fastMs, function()
    if Ctx.config.enabled == false then
        if Ctx.state.is_spectating then
            OnExitSpectator("disabled in config")
        end
        return false
    end

    -- When NOT spectating, check at half rate (~400ms) to minimize idle GameThread work during normal gameplay!
    if not Ctx.state.is_spectating then
        idlePollCounter = idlePollCounter + 1
        if (idlePollCounter % 2) ~= 0 then
            return false
        end
    end

    local gs = HandleMatchTransition()

    local nowSpec, isExplicitSpec = CheckIsActivelySpectating(gs)
    if nowSpec and not Ctx.state.is_spectating then
        if isExplicitSpec then
            Ctx.state.spec_candidate_since = nil
            OnEnterSpectator()
        else
            -- Debounce inferred spectator states (e.g. ~350ms pre-spawn Spectating state at match load!)
            local nowClk = os.clock()
            if not Ctx.state.spec_candidate_since then
                Ctx.state.spec_candidate_since = nowClk
            elseif (nowClk - Ctx.state.spec_candidate_since) >= 1.2 then
                Ctx.state.spec_candidate_since = nil
                OnEnterSpectator()
            end
        end
    elseif not nowSpec then
        Ctx.state.spec_candidate_since = nil
        if Ctx.state.is_spectating then
            OnExitSpectator("left spectator mode")
            return false
        end
    end

    if Ctx.state.is_spectating then
        local now = os.clock()
        local slowSec = math.max(0.5, (tonumber(Ctx.config.refresh_interval_ms) or 1000) / 1000.0)
        if (now - Ctx.state.last_slow_refresh) >= slowSec then
            Ctx.state.last_slow_refresh = now
            pcall(Slots.Refresh, Ctx)
            if Ctx.state.xray_enabled then
                pcall(XRay.ApplyAll, Ctx)
            end
        end

        -- Fast O(1) enforcement on tracked X-Ray meshes & cached scoreboard text widgets
        if Ctx.state.xray_enabled then
            pcall(XRay.EnforceFast, Ctx)
        end
        if Ctx.config.show_slot_prefixes ~= false then
            pcall(Slots.ApplyWidgetPrefixesFast, Ctx)
        end
        pcall(Slots.ApplyPlayerNameVisuals, Ctx)

        pcall(Camera.FastTick, Ctx)
        pcall(PollTextChatCommands)
    end

    return false
end)

Log(string.format("BetterSpectator ready! Keys: [1-8] Switch (incl. Bots), [%s] X-Ray, [%s] Locked 3P, [%s] Auto-Director | Native F Free-Cam untouched | Chat: /spec or !spec",
    tostring(Ctx.config.xray_toggle_key or "X"),
    tostring(Ctx.config.thirdperson_toggle_key or "V"),
    tostring(Ctx.config.autodirector_toggle_key or "G")))
