-- ============================================================================
-- BetterSpectator v2 (SplitgateMods - Esports & Caster Observer Suite)
-- Target: Splitgate: Arena Reloaded / Splitgate 2 (PortalWars2, UE 5.5.4)
--
-- Features:
--   1) Strict Authoritative Spectator State Machine + Guaranteed X-Ray Cleanup
--      (`XRay.ForceRestoreAll` + bounded 5s `xrayDirty` post-exit failsafe)
--   2) Dynamic Unlimited Player Slots (>8 players, zero mental math):
--        * Slots  1-8 : [1]-[8]   (Keys 1-8)
--        * Slots  9-16: [C1]-[C8] (Keys Ctrl + 1-8)
--        * Slots 17-24: [A1]-[A8] (Keys Alt + 1-8)
--        * Slots 25+  : [25]-[N]  (/spec <N|name> or native LMB/RMB)
--   3) Esports / Caster Tools (zero conflict with native SGAR spectator keys:
--      LMB/RMB, WASD, Q/E, F, H, Tab, Shift/Ctrl move speed, F1-F8):
--        * X-Ray Team Outlines (X)
--        * Camera Cycle 1P -> 3P Orbit -> 3P Follow -> 1P (V)
--        * Auto-Director 2.0 (G): Damage, Proximity, Killstreak, Objectives
--        * Killer-Cam (K) & Objective-Cam (O) & Team Roster (L)
--        * Per-Map Camera Bookmarks (Official & Custom Maps!):
--            ^ -> 1-9 / Numpad 1-9 (Recall)
--            ^ -> Shift+1-9 / Shift+Numpad 1-9 (Save)
--            /spec cam save|del|list|<name>
--        * Free-Cam base fly speed (+ / - in Free-Cam, /spec speed)
--        * Optional Spectator-Only FOV (`spectator_fov`, default 0 = vanilla)
--        * Optional OBS Telemetry JSON (`obs_export.enabled`, default false)
--
-- Architecture Guardrails:
--   - 100% Standalone (depends ONLY on shared/sg2_core.lua & shared/json.lua)
--   - Single-threaded GameThread timers ONLY (`Core.LoopGameThread`/`DelayGameThread`)
--   - ZERO native C++ RegisterHook, ZERO FindAllOf in loops, ZERO FUniqueNetIdRepl
--   - ~0.01 ms O(1) idle overhead during normal gameplay when clean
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
local Director = require("director")
local Telemetry = require("telemetry")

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
    xray_range = 1000000.0,
    xray_bounds_scale = 15.0,
    xray_exit_cleanup_seconds = 5.0,
    team1_stencil_value = 0,
    team2_stencil_value = 0,

    thirdperson_toggle_key = "V",
    thirdperson_cycle_modes = true,
    thirdperson_mode = "orbit",
    thirdperson_distance = 240.0,
    thirdperson_shoulder_offset = 45.0,
    thirdperson_height_offset = 75.0,
    freecam_speed_default = 1.0,
    freecam_speed_step = 0.25,
    freecam_speed_min = 0.25,
    freecam_speed_max = 4.0,
    freecam_speed_up_key = "OEM_PLUS",
    freecam_speed_down_key = "OEM_MINUS",
    switch_blend_time = 0.0,
    camera_bookmark_blend_seconds = 0.35,
    bookmark_chord_key = "OEM_FIVE",
    bookmark_chord_alt_key = "OEM_THREE",
    bookmark_chord_timeout_seconds = 1.5,
    enable_bookmark_numpad_hotkeys = true,

    roster_key = "L",
    killer_cam_key = "K",
    objective_cam_key = "O",
    spectator_fov = 0.0,

    autodirector_toggle_key = "G",
    autodirector_default_on = false,
    autodirector_min_hold_seconds = 4.5,
    autodirector_death_linger_seconds = 1.5,
    autodirector_manual_pause_seconds = 6.0,
    autodirector_idle_seconds = 4.0,
    autodirector_switch_cooldown_seconds = 2.5,
    autodirector_proximity_range = 1800.0,

    show_slot_prefixes = true,
    prefix_player_state = true,
    prefix_scoreboard_widgets = true,
    player_name_scale = 1.35,
    unlock_bot_spectating = true,

    obs_export = {
        enabled = false,
        interval_ms = 500,
        only_on_change = true,
    },

    show_feedback_in_chat = true,
    chat_channel = "UI.Chat.Text.Channel.Lobby",
    refresh_interval_ms = 1000,
    fast_tick_ms = 200,
    debug_log = false,
}

local Ctx = {
    Core = Core,
    Engine = Core.CreateEngineContext(Log),
    Slots = Slots,
    XRay = XRay,
    Camera = Camera,
    Director = Director,
    Telemetry = Telemetry,
    Log = Log,
    mod_dir = MOD_DIR,
    config = {},
    state = {
        cached_pc = nil,
        cached_gs_addr = "",
        non_match_gs_addr = 0,
        cached_spec_team_id = nil,
        is_spectating = false,
        last_spec_reason = "init",
        xray_enabled = true,
        xray_dirty = false,
        xray_cleanup_until = 0.0,
        xray_last_cleanup_sweep = 0.0,
        xray_last_stats = { players = 0, meshes = 0, cosmetics = 0 },
        xray_pawn_cache = {},
        thirdperson_active = false,
        tp_loop_active = false,
        bookmark_blend_active = false,
        bookmark_chord_until = 0.0,
        autodirector_enabled = false,
        orig_auto_manage_camera = nil,
        freecam_speed_mult = 1.0,
        freecam_speed_base = nil,
        spectator_fov_active = false,
        spectator_fov_applied = 0.0,
        fov_backup = nil,
        locked_ps_addr = "",
        locked_pawn_addr = "",
        locked_slot = nil,
        dead_target_since = nil,
        last_manual_input_clock = 0.0,
        last_auto_switch_clock = 0.0,
        last_hotkey_clock = {},
        last_mod_digit_clock = {},
        last_mod_numpad_clock = {},
        slots = {},
        slot_order = {},
        max_slot = 0,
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
        bookmarks = nil,
        director = nil,
        telemetry = nil,
        ui_cache = {
            root_addr = "",
            last_scan = 0,
            name_widgets = {},
            text_widgets = {},
            player_vms = {},
            match_player_vms_by_ps = {},
            match_status_vm = nil,
            spectator_vm = nil,
            killfeed_list = nil,
            world_indicators = {},
            objective_indicator_vms = {},
            pause_stacks = {},
            popup_stacks = {},
            chat_widget = nil,
        },
        last_slow_refresh = 0.0,
        last_non_spec_pawn_addr = 0,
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
    Core.ChatLocal(MOD_NAME, msg)
end

--------------------------------------------------------------------------------
-- 2. Strict Authoritative Spectator State Machine & Input Guards
--------------------------------------------------------------------------------

local function IsTruthyFlag(v)
    return v == true or (type(v) == "number" and v ~= 0)
end

local function IsMainMenuOrPostMatch(gs, pc)
    local gsAddr = Core.GetAddress(gs)
    if gsAddr ~= 0 and gsAddr == Ctx.state.non_match_gs_addr then
        return true, "main_menu_cached"
    end

    local gsFull = Core.GetObjFullName(gs)
    if gsFull:find("MainMenuGameState", 1, true)
        or gsFull:find("FrontEnd", 1, true)
        or gsFull:find("LobbyGameState", 1, true)
    then
        Ctx.state.non_match_gs_addr = gsAddr
        return true, "main_menu"
    end

    local expTagObj = Core.SafeGet(gs, "CurrentExperienceBlock")
    local expTag = expTagObj and Core.ToLuaString(Core.SafeGet(expTagObj, "TagName")):lower() or ""
    if expTag:find("postgame", 1, true)
        or expTag:find("endofmatch", 1, true)
        or expTag:find("gameover", 1, true)
        or expTag:find("matchover", 1, true)
    then
        return true, "postgame_phase"
    end

    -- Explicitly reject end-of-match WinningCircle camera
    if Core.IsValidObj(pc) then
        local okVT, vt = Core.SafeCall(pc, "GetViewTarget")
        if okVT and Core.IsValidObj(vt) then
            local vtFull = Core.GetObjFullName(vt)
            if vtFull:find("WinningCircle", 1, true) then
                return true, "winning_circle"
            end
        end
    end

    return false, ""
end

--- Single authoritative spectator detector.
--- Returns `(isActivelySpectating: boolean, reason: string)`.
--- Hard guarantees:
---   * NEVER returns true in Main Menu / Lobby / PostGame / WinningCircle.
---   * NEVER returns true while the local player possesses a character pawn.
---   * NEVER false-triggers on dead/respawning Team 1/2 active players (`StateName=="Spectating"` alone is NOT enough).
local function CheckIsActivelySpectating(preResolvedGS)
    if Ctx.config.enabled == false then return false, "disabled" end

    local gs = (preResolvedGS ~= nil) and preResolvedGS or Ctx.Engine:GetGameState(false)
    if not Core.IsValidObj(gs) then return false, "no_gamestate" end

    local pc = Ctx.GetLocalPC()
    if not Core.IsValidObj(pc) then
        Ctx.state.last_non_spec_pawn_addr = 0
        return false, "no_pc"
    end

    -- Ultra-fast O(1) idle exit for normal players possessing their living pawn (~0.005 ms)
    local ps = Core.SafeGet(pc, "PlayerState")
    local fastPawn = Core.SafeGet(pc, "AcknowledgedPawn")
    if Ctx.state.last_non_spec_pawn_addr ~= 0
        and Core.IsValidObj(fastPawn)
        and Core.GetAddress(fastPawn) == Ctx.state.last_non_spec_pawn_addr
        and (not Core.IsValidObj(ps) or (
            not IsTruthyFlag(Core.SafeGet(ps, "bIsSpectator"))
            and not IsTruthyFlag(Core.SafeGet(ps, "bOnlySpectator"))
        ))
    then
        return false, "playing_cached_pawn"
    end

    local blockedPhase, blockReason = IsMainMenuOrPostMatch(gs, pc)
    if blockedPhase then
        Ctx.state.last_non_spec_pawn_addr = 0
        return false, blockReason
    end

    -- Resolve local possessed pawn first; possessing ANY character pawn immediately disqualifies!
    local pawn = fastPawn
    if not Core.IsValidObj(pawn) then pawn = Core.SafeGet(pc, "Pawn") end
    if not Core.IsValidObj(pawn) and Core.IsValidObj(ps) then
        pawn = Core.SafeGet(ps, "PawnPrivate")
    end

    if Core.IsValidObj(pawn) and Slots.IsCharacterPawn(Core, pawn) then
        Ctx.state.last_non_spec_pawn_addr = Core.GetAddress(pawn)
        return false, "possessing_character"
    end

    -- Explicit authoritative spectator indicators on PlayerState
    if Core.IsValidObj(ps) then
        if IsTruthyFlag(Core.SafeGet(ps, "bIsSpectator")) then
            Ctx.state.last_non_spec_pawn_addr = 0
            return true, "ps_bIsSpectator"
        end
        if IsTruthyFlag(Core.SafeGet(ps, "bOnlySpectator")) then
            Ctx.state.last_non_spec_pawn_addr = 0
            return true, "ps_bOnlySpectator"
        end
        local specTeamId = Slots.ResolveSpectatorTeamId(Ctx)
        local myTeam = Slots.GetPlayerTeamId(Core, ps)
        if myTeam >= 0 and myTeam == specTeamId then
            Ctx.state.last_non_spec_pawn_addr = 0
            return true, "ps_spec_team"
        end
        -- Active team member (Team 1/2/etc.) temporarily dead/respawning with a transient SpectatorPawn:
        -- NEVER activate BetterSpectator / X-Ray during normal gameplay respawns!
        if myTeam >= 0 and myTeam ~= specTeamId then
            Ctx.state.last_non_spec_pawn_addr = 0
            return false, "active_team_respawning"
        end
    end

    -- Explicit SpectatorPawn / GF1047FlyingPawn possession when no active gameplay team is assigned
    if Core.IsValidObj(pawn) and Slots.IsSpectatorPawn(Core, pawn) then
        Ctx.state.last_non_spec_pawn_addr = 0
        return true, "possessing_spectator_pawn"
    end

    if Core.IsValidObj(pawn) then
        Ctx.state.last_non_spec_pawn_addr = Core.GetAddress(pawn)
    else
        Ctx.state.last_non_spec_pawn_addr = 0
    end
    return false, "not_spectator"
end

function Ctx.IsActivelySpectating(preResolvedGS)
    local isSpec, reason = CheckIsActivelySpectating(preResolvedGS)
    Ctx.state.last_spec_reason = reason
    return isSpec
end

local function HasTextInputFocus()
    return Core.IsChatInputFocused()
end

local function IsModifierKeyDown(pc, modType)
    if not Core.IsValidObj(pc) then return false end
    local names
    if modType == "ctrl" then
        names = { "LeftControl", "RightControl" }
    elseif modType == "alt" then
        names = { "LeftAlt", "RightAlt" }
    elseif modType == "shift" then
        names = { "LeftShift", "RightShift" }
    else
        names = { "LeftControl", "RightControl", "LeftAlt", "RightAlt", "LeftShift", "RightShift" }
    end
    for _, kn in ipairs(names) do
        local ok, down = Core.SafeCall(pc, "IsInputKeyDown", { KeyName = FName(kn) })
        if ok and down == true then
            return true
        end
    end
    return false
end

local function CanProcessHotkey(keyTag, debounceSec)
    if Ctx.config.enabled == false then return false end
    local now = os.clock()
    local last = Ctx.state.last_hotkey_clock[keyTag] or 0.0
    if (now - last) < (debounceSec or 0.12) then return false end

    if not Ctx.IsActivelySpectating() then return false end
    if HasTextInputFocus() then return false end
    if Slots.IsPauseOrPopupOpen(Ctx) then return false end

    Ctx.state.last_hotkey_clock[keyTag] = now
    return true
end

--------------------------------------------------------------------------------
-- 3. Config Loading, Spectator Enter / Exit Lifecycle & Post-Exit Failsafe
--------------------------------------------------------------------------------

local function LoadConfig(isReload)
    local cfgPath = MOD_DIR .. "config.json"
    local raw = Core.ReadJsonFile(cfgPath)
    if type(raw) == "table" and (raw.enable_reload_hotkey ~= nil or raw.reload_hotkey ~= nil or raw.freecam_toggle_key ~= nil) then
        raw.enable_reload_hotkey = nil
        raw.reload_hotkey = nil
        if raw.freecam_toggle_key == "" then raw.freecam_toggle_key = nil end
        Core.WriteJsonFile(cfgPath, raw)
        Log("Migrated legacy config.json fields cleanly.")
    end

    Ctx.config = Core.LoadJsonConfig(cfgPath, DEFAULT_CONFIG, Log)
    XRay.ResetCache()

    if not isReload then
        Ctx.state.xray_enabled = (Ctx.config.xray_default_on ~= false)
        Ctx.state.autodirector_enabled = (Ctx.config.autodirector_default_on == true)
        Ctx.state.freecam_speed_mult = tonumber(Ctx.config.freecam_speed_default) or 1.0
    else
        if Ctx.config.enabled == false then
            Ctx.state.is_spectating = false
            XRay.ForceRestoreAll(Ctx, "reload_disabled")
            Slots.RestoreAllPrefixes(Ctx)
            Slots.ApplySpectatorGameOptions(Ctx, false)
            Camera.CleanupOnSpectatorExit(Ctx)
            Telemetry.Reset(Ctx)
        elseif Ctx.state.is_spectating then
            -- Always run clean restore before re-applying on reload
            XRay.ForceRestoreAll(Ctx, "reload_refresh")
            if Ctx.config.show_slot_prefixes == false then
                Slots.RestoreAllPrefixes(Ctx)
            else
                Slots.ApplyPrefixes(Ctx, true)
            end
            if Ctx.state.xray_enabled then
                XRay.ApplyAll(Ctx)
            end
            Camera.ApplySpectatorFOV(Ctx, Ctx.config.spectator_fov, false)
            Camera.EnsureBookmarksLoaded(Ctx, true)
        else
            XRay.ForceRestoreAll(Ctx, "reload_idle")
        end
    end
end

local function OnEnterSpectator(reason)
    Ctx.state.is_spectating = true
    Ctx.state.last_spec_reason = tostring(reason or "spectating")
    Ctx.state.last_non_spec_pawn_addr = 0
    Ctx.state.xray_cleanup_until = 0.0
    Ctx.state.xray_enabled = (Ctx.config.xray_default_on ~= false)
    Ctx.state.autodirector_enabled = (Ctx.config.autodirector_default_on == true)
    Ctx.state.thirdperson_active = false
    Ctx.state.tp_loop_active = false
    Ctx.state.bookmark_chord_until = 0.0
    Ctx.state.freecam_speed_mult = tonumber(Ctx.config.freecam_speed_default) or 1.0
    Ctx.state.last_manual_input_clock = os.clock()

    Core.RecordEvent(MOD_NAME, "enter_spectator", {
        reason = Ctx.state.last_spec_reason,
        xray = Ctx.state.xray_enabled,
        autodirector = Ctx.state.autodirector_enabled,
    })
    Log("Entered Spectator Mode (" .. Ctx.state.last_spec_reason .. ") — activating BetterSpectator v2.")

    Slots.ApplySpectatorGameOptions(Ctx, true)
    Slots.Refresh(Ctx)
    Camera.EnsureBookmarksLoaded(Ctx, false)
    if (tonumber(Ctx.config.spectator_fov) or 0) > 0 then
        Camera.ApplySpectatorFOV(Ctx, Ctx.config.spectator_fov, false)
    end
    if Ctx.state.xray_enabled then
        XRay.ApplyAll(Ctx)
    end
end

local function OnExitSpectator(reason, armPostExitFailsafe)
    local wasSpectating = Ctx.state.is_spectating
    Ctx.state.is_spectating = false
    Ctx.state.bookmark_chord_until = 0.0

    if wasSpectating then
        Core.RecordEvent(MOD_NAME, "exit_spectator", { reason = tostring(reason or "state change") })
        Log("Exited Spectator Mode (" .. tostring(reason or "state change") .. ") — restoring vanilla gameplay state.")
    end

    XRay.ForceRestoreAll(Ctx, tostring(reason or "exit_spectator"))
    Slots.RestoreAllPrefixes(Ctx)
    Slots.ApplySpectatorGameOptions(Ctx, false)
    Camera.CleanupOnSpectatorExit(Ctx)
    Telemetry.Reset(Ctx)

    -- Arm bounded post-exit failsafe if we modified X-Ray and remain in an active match
    if armPostExitFailsafe and Ctx.state.xray_dirty then
        local dur = math.max(1.0, math.min(15.0, tonumber(Ctx.config.xray_exit_cleanup_seconds) or 5.0))
        Ctx.state.xray_cleanup_until = os.clock() + dur
        Ctx.state.xray_last_cleanup_sweep = os.clock()
        Ctx.DebugLog(string.format("Armed %.1fs post-exit X-Ray dirty-state cleanup guard.", dur))
    else
        Ctx.state.xray_dirty = false
        Ctx.state.xray_cleanup_until = 0.0
    end

    Ctx.state.slots = {}
    Ctx.state.slot_order = {}
    Ctx.state.max_slot = 0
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
        Ctx.state.non_match_gs_addr = 0
        Ctx.state.cached_pc = nil
        Ctx.state.cached_spec_team_id = nil
        Ctx.state.last_non_spec_pawn_addr = 0
        Ctx.state.bookmarks = nil
        Director.ResetMatchState(Ctx)

        if Ctx.state.is_spectating then
            OnExitSpectator("match change", false)
        elseif hadMatch or Ctx.state.xray_dirty then
            XRay.ForceRestoreAll(Ctx, "match_transition")
            Ctx.state.xray_dirty = false
            Ctx.state.xray_cleanup_until = 0.0
            Slots.RestoreAllPrefixes(Ctx)
            Slots.ApplySpectatorGameOptions(Ctx, false)
            Camera.CleanupOnSpectatorExit(Ctx)
            Telemetry.Reset(Ctx)
            Core.RunLuaGC(false)
        end
    end
    return gs
end

--------------------------------------------------------------------------------
-- 4. Central Slash Commands (/spec, alias /spectate), Reload & Inspect
--------------------------------------------------------------------------------

local function HandleCamSubcommand(args)
    local action = args[2] and Core.Trim(args[2]):lower() or ""
    if #action == 0 or action == "list" then
        Camera.ListBookmarks(Ctx)
        return
    elseif action == "save" or action == "set" then
        local name = args[3] and Core.Trim(table.concat(args, "_", 3)) or ""
        Camera.SaveBookmark(Ctx, name)
        return
    elseif action == "del" or action == "delete" or action == "rm" or action == "remove" then
        local name = args[3] and Core.Trim(table.concat(args, "_", 3)) or ""
        Camera.DeleteBookmark(Ctx, name)
        return
    end
    -- Direct recall: /spec cam <1-9|name>
    local name = Core.Trim(table.concat(args, "_", 2))
    Camera.RecallBookmark(Ctx, name)
end

local function HandleSpecCommandArgs(args)
    if #args == 0 then
        Slots.PrintRoster(Ctx, nil)
        return
    end

    local sub = Core.Trim(args[1]):lower()
    if sub == "list" or sub == "slots" or sub == "roster" then
        Slots.PrintRoster(Ctx, args[2])
        return
    elseif sub == "next" then
        Camera.SwitchNextPrev(Ctx, 1)
        return
    elseif sub == "prev" or sub == "previous" then
        Camera.SwitchNextPrev(Ctx, -1)
        return
    elseif sub == "team" and args[2] then
        Camera.SwitchToTeam(Ctx, args[2])
        return
    elseif sub == "xray" then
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
    elseif sub == "freecam" or sub == "fc" then
        Camera.EnterFreeCam(Ctx)
        return
    elseif sub == "speed" then
        if args[2] then
            local v = tonumber(args[2])
            if v then
                Camera.ApplyFreeCamSpeed(Ctx, v, true)
            else
                Ctx.Feedback("Usage: /spec speed <0.25-4.0>")
            end
        else
            Ctx.Feedback(string.format("Free-Cam Fly Speed: %.2fx (Usage: /spec speed <0.25-4.0>)",
                tonumber(Ctx.state.freecam_speed_mult) or 1.0))
        end
        return
    elseif sub == "auto" or sub == "director" then
        Director.Toggle(Ctx)
        return
    elseif sub == "killer" or sub == "k" then
        Director.JumpToKiller(Ctx)
        return
    elseif sub == "obj" or sub == "objective" or sub == "o" then
        Director.JumpToObjective(Ctx)
        return
    elseif sub == "cam" or sub == "camera" or sub == "bm" then
        HandleCamSubcommand(args)
        return
    elseif sub == "fov" then
        if args[2] then
            local v = tonumber(args[2])
            if v and (v == 0 or (v >= 60 and v <= 130)) then
                Ctx.config.spectator_fov = v
                Camera.ApplySpectatorFOV(Ctx, v, true)
            else
                Ctx.Feedback("Usage: /spec fov <0 (vanilla) | 60-130>")
            end
        else
            Ctx.Feedback(string.format("Spectator FOV: %s (Usage: /spec fov <0|60-130>)",
                Ctx.state.spectator_fov_active and tostring(math.floor(Ctx.state.spectator_fov_applied + 0.5)) or "vanilla"))
        end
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

local function BuildInspectSnapshot()
    local pc = Ctx.GetLocalPC()
    local ps = Core.IsValidObj(pc) and Core.SafeGet(pc, "PlayerState") or nil
    local pawn = Core.IsValidObj(pc) and (Core.SafeGet(pc, "AcknowledgedPawn") or Core.SafeGet(pc, "Pawn")) or nil
    local sp = Core.IsValidObj(pc) and Core.SafeGet(pc, "SpectatorPawn") or nil
    local okVT, vt = false, nil
    if Core.IsValidObj(pc) then okVT, vt = Core.SafeCall(pc, "GetViewTarget") end

    local isSpecNow, specReason = CheckIsActivelySpectating()
    local stencils = XRay.ResolveStencilValues(Ctx, false)
    local xs = Ctx.state.xray_last_stats or {}
    local trackedCounts = XRay.GetTrackedCounts(Ctx)
    local indVmCount = 0
    for _ in pairs(Ctx.state.scaled_indicator_vms or {}) do indVmCount = indVmCount + 1 end

    local now = os.clock()
    local cleanupRem = (Ctx.state.xray_dirty and Ctx.state.xray_cleanup_until > now)
        and (math.floor((Ctx.state.xray_cleanup_until - now) * 10 + 0.5) / 10) or 0.0

    local slotsOut = {}
    local bankCounts = { base = 0, ctrl = 0, alt = 0, overflow = 0 }
    local carriers = (Ctx.state.director and Ctx.state.director.objective_carriers) or {}

    for _, e in ipairs(Slots.GetOrderedSlots(Ctx)) do
        local s = e.slot or 0
        if s >= 1 and s <= 8 then bankCounts.base = bankCounts.base + 1
        elseif s <= 16 then bankCounts.ctrl = bankCounts.ctrl + 1
        elseif s <= 24 then bankCounts.alt = bankCounts.alt + 1
        else bankCounts.overflow = bankCounts.overflow + 1 end

        local st = Director.GetPlayerStats(Ctx, e.ps_addr)
        slotsOut[#slotsOut + 1] = {
            slot = s,
            label = e.slot_label,
            name = e.base_name,
            team_label = e.team_label,
            team_raw = e.team_raw,
            team_bucket = e.team_bucket,
            alive = e.is_alive == true,
            bot = e.is_bot == true,
            kills = st.kills or 0,
            deaths = st.deaths or 0,
            assists = st.assists or 0,
            killstreak = st.streak or 0,
            has_objective = (carriers[e.ps_addr] ~= nil),
        }
    end

    return {
        version = "2.0.0",
        config = Ctx.config,
        state = {
            is_spectating = Ctx.state.is_spectating == true,
            check_actively_spectating = isSpecNow == true,
            spec_reason = specReason,
            camera_mode = Camera.GetCameraModeName(Ctx),
            native_freecam = Camera.IsInNativeFreeCam(Ctx) == true,
            freecam_speed_mult = Ctx.state.freecam_speed_mult or 1.0,
            thirdperson_active = Ctx.state.thirdperson_active == true,
            thirdperson_mode = tostring(Ctx.config.thirdperson_mode or "orbit"),
            spectator_fov_active = Ctx.state.spectator_fov_active == true,
            spectator_fov_applied = Ctx.state.spectator_fov_applied or 0.0,
            text_input_focused = HasTextInputFocus() == true,
            pause_overlay_open = Slots.IsPauseOrPopupOpen(Ctx) == true,
            locked_slot = Ctx.state.locked_slot,
            locked_slot_label = Ctx.state.locked_slot and Slots.FormatSlotLabel(Ctx.state.locked_slot) or nil,
            pc = Core.GetObjFullName(pc),
            ps = Core.GetObjFullName(ps),
            bIsSpectator = Core.IsValidObj(ps) and Core.SafeGet(ps, "bIsSpectator") or nil,
            bOnlySpectator = Core.IsValidObj(ps) and Core.SafeGet(ps, "bOnlySpectator") or nil,
            team_id = Core.IsValidObj(ps) and Slots.GetPlayerTeamId(Core, ps) or nil,
            spec_team_id = Slots.ResolveSpectatorTeamId(Ctx),
            state_name = Core.IsValidObj(pc) and Core.ToLuaString(Core.SafeGet(pc, "StateName")) or "",
            pawn = Core.GetObjFullName(pawn),
            spectator_pawn = Core.GetObjFullName(sp),
            view_target = okVT and Core.GetObjFullName(vt) or "<nil>",
        },
        xray = {
            enabled = Ctx.state.xray_enabled == true,
            xray_dirty = Ctx.state.xray_dirty == true,
            post_exit_cleanup_remaining_sec = cleanupRem,
            tracked_meshes = trackedCounts.meshes,
            tracked_cosmetics = trackedCounts.cosmetics,
            tracked_pawn_cache = trackedCounts.pawn_cache,
            tracked_indicator_vms = indVmCount,
            applied = {
                players = xs.players or 0,
                meshes = xs.meshes or 0,
                cosmetics = xs.cosmetics or 0,
            },
            stencils = stencils,
        },
        slots = {
            total_active = #slotsOut,
            max_slot = Ctx.state.max_slot or 0,
            bank_counts = bankCounts,
            roster = slotsOut,
        },
        director = Director.BuildInspectSummary(Ctx),
        bookmarks = Camera.BuildBookmarkInspectSummary(Ctx),
        telemetry = Telemetry.BuildInspectSummary(Ctx),
    }
end

--------------------------------------------------------------------------------
-- 5. Spectator-Only Modifier-Safe Keybinds & Bookmark Chords
--    ZERO conflict with native SGAR Spectator controls (LMB/RMB, WASD, Q/E,
--    F, H, Tab, Shift/Ctrl move speed, F1-F8) or UE4SS Keybinds (Ctrl+H, F9-F12)
--------------------------------------------------------------------------------

local DIGIT_KEY_NAMES = {
    [1] = "ONE",
    [2] = "TWO",
    [3] = "THREE",
    [4] = "FOUR",
    [5] = "FIVE",
    [6] = "SIX",
    [7] = "SEVEN",
    [8] = "EIGHT",
    [9] = "NINE",
}

local NUMPAD_KEY_NAMES = {
    [1] = "NUM_ONE",
    [2] = "NUM_TWO",
    [3] = "NUM_THREE",
    [4] = "NUM_FOUR",
    [5] = "NUM_FIVE",
    [6] = "NUM_SIX",
    [7] = "NUM_SEVEN",
    [8] = "NUM_EIGHT",
    [9] = "NUM_NINE",
}

local KEY_ALIAS_MAP = {
    ["1"] = "ONE", ["2"] = "TWO", ["3"] = "THREE", ["4"] = "FOUR",
    ["5"] = "FIVE", ["6"] = "SIX", ["7"] = "SEVEN", ["8"] = "EIGHT", ["9"] = "NINE",
    ["+"] = "OEM_PLUS", ["="] = "OEM_PLUS", ["-"] = "OEM_MINUS",
    ["^"] = "OEM_FIVE", ["`"] = "OEM_THREE", ["~"] = "OEM_THREE",
}

local function ResolveKeyCode(keyName)
    if type(keyName) ~= "string" or #keyName == 0 then return nil end
    local trimmed = Core.Trim(keyName)
    local mapped = KEY_ALIAS_MAP[trimmed] or trimmed
    return Core.ResolveKeyEnum(mapped)
end

local function RunGuardedAction(tag, actionFn)
    local okRun, errRun = pcall(actionFn)
    if not okRun then
        Core.RecordEvent(MOD_NAME, "hotkey_error", { tag = tostring(tag), err = tostring(errRun) })
        Log("ERROR in hotkey " .. tostring(tag) .. ": " .. tostring(errRun))
    end
end

--- Binds a bare single-key spectator hotkey (rejects if Ctrl/Alt/Shift is held to avoid
--- colliding with UE4SS combos like Ctrl+H or native modifier combos!).
local function BindBareSpectatorKey(keyName, tag, actionFn, allowWithMods)
    if type(keyName) ~= "string" or #Core.Trim(keyName) == 0 then return false end
    local kc = ResolveKeyCode(keyName)
    if not kc then
        Log("WARNING: Could not resolve key '" .. tostring(keyName) .. "' for " .. tostring(tag))
        return false
    end
    local ok, err = pcall(function()
        RegisterKeyBind(kc, function()
            if Ctx.config.enabled == false or not Ctx.state.is_spectating then return end
            ExecuteInGameThread(function()
                if not CanProcessHotkey(tag) then return end
                if not allowWithMods then
                    local pc = Ctx.GetLocalPC()
                    if IsModifierKeyDown(pc, "any") then return end
                end
                RunGuardedAction(tag, actionFn)
            end)
        end)
    end)
    if not ok then
        Log("WARNING: RegisterKeyBind failed for " .. tostring(tag) .. ": " .. tostring(err))
    end
    return ok
end

local function ArmBookmarkChord()
    local timeout = math.max(0.5, math.min(5.0, tonumber(Ctx.config.bookmark_chord_timeout_seconds) or 1.5))
    Ctx.state.bookmark_chord_until = os.clock() + timeout
    if Ctx.config.show_feedback_in_chat ~= false then
        Core.ChatLocal(MOD_NAME, "Bookmark Chord: press [1-9] to jump or [Shift+1-9] to save...")
    end
end

local function IsBookmarkChordArmed(now)
    return (Ctx.state.bookmark_chord_until or 0.0) >= (now or os.clock())
end

local function RegisterKeyBinds()
    -- 1) REGISTER MODIFIER COMBOS FIRST (Priority over bare 1-9 in UE4SS InputHandler!)
    --    Alt + 1..8 -> Slots 17..24 ([A1]-[A8])
    if type(ModifierKey) == "table" and ModifierKey.ALT then
        for d = 1, 8 do
            local digit = d
            local slotIdx = 16 + d
            local kc = Core.ResolveKeyEnum(DIGIT_KEY_NAMES[d])
            if kc then
                pcall(function()
                    RegisterKeyBind(kc, { ModifierKey.ALT }, function()
                        if Ctx.config.enabled == false or not Ctx.state.is_spectating then return end
                        ExecuteInGameThread(function()
                            Ctx.state.last_mod_digit_clock[digit] = os.clock()
                            Ctx.state.bookmark_chord_until = 0.0
                            if not CanProcessHotkey("slot_a" .. digit) then return end
                            RunGuardedAction("slot_a" .. digit, function()
                                Camera.SwitchToSlot(Ctx, slotIdx, true)
                            end)
                        end)
                    end)
                end)
            end
        end
    end

    --    Ctrl + 1..8 -> Slots 9..16 ([C1]-[C8])
    if type(ModifierKey) == "table" and ModifierKey.CONTROL then
        for d = 1, 8 do
            local digit = d
            local slotIdx = 8 + d
            local kc = Core.ResolveKeyEnum(DIGIT_KEY_NAMES[d])
            if kc then
                pcall(function()
                    RegisterKeyBind(kc, { ModifierKey.CONTROL }, function()
                        if Ctx.config.enabled == false or not Ctx.state.is_spectating then return end
                        ExecuteInGameThread(function()
                            Ctx.state.last_mod_digit_clock[digit] = os.clock()
                            Ctx.state.bookmark_chord_until = 0.0
                            if not CanProcessHotkey("slot_c" .. digit) then return end
                            RunGuardedAction("slot_c" .. digit, function()
                                Camera.SwitchToSlot(Ctx, slotIdx, true)
                            end)
                        end)
                    end)
                end)
            end
        end
    end

    --    Shift + 1..9 -> ONLY saves Bookmark 1..9 while `^` Bookmark Chord is armed!
    --    Zero conflict with player switching or Free-Cam Shift speed!
    if type(ModifierKey) == "table" and ModifierKey.SHIFT then
        for d = 1, 9 do
            local digit = d
            local kc = Core.ResolveKeyEnum(DIGIT_KEY_NAMES[d])
            if kc then
                pcall(function()
                    RegisterKeyBind(kc, { ModifierKey.SHIFT }, function()
                        if Ctx.config.enabled == false or not Ctx.state.is_spectating then return end
                        ExecuteInGameThread(function()
                            local now = os.clock()
                            if not IsBookmarkChordArmed(now) then return end
                            Ctx.state.last_mod_digit_clock[digit] = now
                            Ctx.state.bookmark_chord_until = 0.0
                            if not CanProcessHotkey("bm_save_" .. digit) then return end
                            RunGuardedAction("bm_save_" .. digit, function()
                                Camera.SaveBookmark(Ctx, tostring(digit))
                            end)
                        end)
                    end)
                end)
            end
        end
    end

    -- 2) Bookmark Chord Prefix Key (`^` = OEM_FIVE on DE-QWERTZ, `` ` `` = OEM_THREE on US-QWERTY)
    local chordMain = Core.Trim(tostring(Ctx.config.bookmark_chord_key or "OEM_FIVE"))
    local chordAlt = Core.Trim(tostring(Ctx.config.bookmark_chord_alt_key or "OEM_THREE"))
    if #chordMain > 0 then
        BindBareSpectatorKey(chordMain, "bm_chord_main", ArmBookmarkChord, false)
    end
    if #chordAlt > 0 and chordAlt:upper() ~= chordMain:upper() then
        BindBareSpectatorKey(chordAlt, "bm_chord_alt", ArmBookmarkChord, false)
    end

    -- 3) Bare 1..8 -> Recall Bookmark 1..8 if `^` chord armed, ELSE Player Slot 1..8!
    --    3-layer modifier guard guarantees Ctrl+1 / Alt+1 / Shift+1 NEVER double-trigger bare 1!
    for d = 1, 8 do
        local digit = d
        local kc = Core.ResolveKeyEnum(DIGIT_KEY_NAMES[d])
        if kc then
            pcall(function()
                RegisterKeyBind(kc, function()
                    if Ctx.config.enabled == false or not Ctx.state.is_spectating then return end
                    ExecuteInGameThread(function()
                        local now = os.clock()
                        if (now - (Ctx.state.last_mod_digit_clock[digit] or 0.0)) < 0.12 then
                            return
                        end
                        local pc = Ctx.GetLocalPC()
                        if IsModifierKeyDown(pc, "any") then
                            return
                        end

                        local chordWasArmed = IsBookmarkChordArmed(now)
                        local pressedAt = now

                        -- 30ms coalescer fallback so a modifier callback arriving slightly later always wins
                        Core.DelayGameThread(30, function()
                            if Ctx.config.enabled == false or not Ctx.state.is_spectating then return end
                            if (Ctx.state.last_mod_digit_clock[digit] or 0.0) >= (pressedAt - 0.02) then
                                return
                            end
                            local curPC = Ctx.GetLocalPC()
                            if IsModifierKeyDown(curPC, "any") then return end

                            if chordWasArmed then
                                Ctx.state.bookmark_chord_until = 0.0
                                if not CanProcessHotkey("bm_recall_" .. digit) then return end
                                RunGuardedAction("bm_recall_" .. digit, function()
                                    Camera.RecallBookmark(Ctx, tostring(digit))
                                end)
                            else
                                if not CanProcessHotkey("slot_" .. digit) then return end
                                RunGuardedAction("slot_" .. digit, function()
                                    Camera.SwitchToSlot(Ctx, digit, true)
                                end)
                            end
                        end)
                    end)
                end)
            end)
        end
    end

    --    Bare 9 -> ONLY recalls Bookmark 9 while `^` chord is armed!
    local kc9 = Core.ResolveKeyEnum("NINE")
    if kc9 then
        pcall(function()
            RegisterKeyBind(kc9, function()
                if Ctx.config.enabled == false or not Ctx.state.is_spectating then return end
                ExecuteInGameThread(function()
                    local now = os.clock()
                    if not IsBookmarkChordArmed(now) then return end
                    if (now - (Ctx.state.last_mod_digit_clock[9] or 0.0)) < 0.12 then return end
                    local pc = Ctx.GetLocalPC()
                    if IsModifierKeyDown(pc, "any") then return end
                    local pressedAt = now
                    Core.DelayGameThread(30, function()
                        if Ctx.config.enabled == false or not Ctx.state.is_spectating then return end
                        if (Ctx.state.last_mod_digit_clock[9] or 0.0) >= (pressedAt - 0.02) then return end
                        Ctx.state.bookmark_chord_until = 0.0
                        if not CanProcessHotkey("bm_recall_9") then return end
                        RunGuardedAction("bm_recall_9", function()
                            Camera.RecallBookmark(Ctx, "9")
                        end)
                    end)
                end)
            end)
        end)
    end

    -- 4) Optional Numpad 1..9 (Direct 1-key Bookmark Recall) & Shift+Numpad 1..9 (Save Bookmark)
    --    Note: NEVER binds Ctrl+Numpad (reserved by UE4SS Keybinds dumpers).
    if Ctx.config.enable_bookmark_numpad_hotkeys ~= false then
        if type(ModifierKey) == "table" and ModifierKey.SHIFT then
            for d = 1, 9 do
                local digit = d
                local kc = Core.ResolveKeyEnum(NUMPAD_KEY_NAMES[d])
                if kc then
                    pcall(function()
                        RegisterKeyBind(kc, { ModifierKey.SHIFT }, function()
                            if Ctx.config.enabled == false or not Ctx.state.is_spectating then return end
                            ExecuteInGameThread(function()
                                Ctx.state.last_mod_numpad_clock[digit] = os.clock()
                                if not CanProcessHotkey("num_save_" .. digit) then return end
                                RunGuardedAction("num_save_" .. digit, function()
                                    Camera.SaveBookmark(Ctx, tostring(digit))
                                end)
                            end)
                        end)
                    end)
                end
            end
        end

        for d = 1, 9 do
            local digit = d
            local kc = Core.ResolveKeyEnum(NUMPAD_KEY_NAMES[d])
            if kc then
                pcall(function()
                    RegisterKeyBind(kc, function()
                        if Ctx.config.enabled == false or not Ctx.state.is_spectating then return end
                        ExecuteInGameThread(function()
                            local now = os.clock()
                            if (now - (Ctx.state.last_mod_numpad_clock[digit] or 0.0)) < 0.12 then return end
                            local pc = Ctx.GetLocalPC()
                            if IsModifierKeyDown(pc, "any") then return end
                            local pressedAt = now
                            Core.DelayGameThread(30, function()
                                if Ctx.config.enabled == false or not Ctx.state.is_spectating then return end
                                if (Ctx.state.last_mod_numpad_clock[digit] or 0.0) >= (pressedAt - 0.02) then return end
                                if not CanProcessHotkey("num_recall_" .. digit) then return end
                                RunGuardedAction("num_recall_" .. digit, function()
                                    Camera.RecallBookmark(Ctx, tostring(digit))
                                end)
                            end)
                        end)
                    end)
                end)
            end
        end
    end

    -- 5) Caster / Observer Feature Hotkeys (zero overlap with native SGAR Spectator buttons!)
    BindBareSpectatorKey(Ctx.config.xray_toggle_key or "X", "xray", function()
        XRay.Toggle(Ctx)
    end, false)

    BindBareSpectatorKey(Ctx.config.thirdperson_toggle_key or "V", "thirdperson", function()
        Camera.ToggleThirdPerson(Ctx)
    end, false)

    BindBareSpectatorKey(Ctx.config.autodirector_toggle_key or "G", "autodirector", function()
        Director.Toggle(Ctx)
    end, false)

    BindBareSpectatorKey(Ctx.config.killer_cam_key or "K", "killer_cam", function()
        Director.JumpToKiller(Ctx)
    end, false)

    BindBareSpectatorKey(Ctx.config.objective_cam_key or "O", "objective_cam", function()
        Director.JumpToObjective(Ctx)
    end, false)

    BindBareSpectatorKey(Ctx.config.roster_key or "L", "roster", function()
        Slots.PrintRoster(Ctx, nil)
    end, false)

    -- Free-Cam base speed adjustment (+ / - only active while in Free-Cam; Shift/Ctrl remain 100% native!)
    BindBareSpectatorKey(Ctx.config.freecam_speed_up_key or "OEM_PLUS", "fc_speed_up", function()
        Camera.AdjustFreeCamSpeed(Ctx, 1)
    end, false)

    BindBareSpectatorKey(Ctx.config.freecam_speed_down_key or "OEM_MINUS", "fc_speed_down", function()
        Camera.AdjustFreeCamSpeed(Ctx, -1)
    end, false)

    -- Passive native `F` cooperation: ONLY releases our custom 3P lock if active, never fights native Free-Cam!
    local kcF = Core.ResolveKeyEnum("F")
    if kcF then
        pcall(function()
            RegisterKeyBind(kcF, function()
                if Ctx.config.enabled == false or not Ctx.state.is_spectating or not Ctx.state.thirdperson_active then
                    return
                end
                ExecuteInGameThread(function()
                    if not CanProcessHotkey("release_3p_for_f") then return end
                    local pc = Ctx.GetLocalPC()
                    if IsModifierKeyDown(pc, "any") then return end
                    RunGuardedAction("release_3p_for_f", function()
                        Camera.ReleaseForNativeFreeCam(Ctx)
                    end)
                end)
            end)
        end)
    end
end

--------------------------------------------------------------------------------
-- 6. Startup & Single-Threaded GameThread Main Loop
--------------------------------------------------------------------------------

Log("Initializing BetterSpectator v2 (Esports / Caster Edition)...")
LoadConfig(false)
RegisterKeyBinds()

Core.RegisterCommand(MOD_NAME, "spec", function(args)
    if not Ctx.IsActivelySpectating() then
        Core.ChatLocal(MOD_NAME, "Spectator commands require active Spectator Mode.")
        return
    end
    HandleSpecCommandArgs(args)
end, {
    aliases = { "spectate" },
    usage = "/spec <1-N|c1-c8|a1-a8|name|next|prev|team|list|xray|3p|tpmode|freecam|speed|auto|killer|obj|cam|fov|namescale>",
    description = "Caster & observer controls while actively spectating.",
})

Core.RegisterReload(MOD_NAME, function()
    LoadConfig(true)
    local summary = string.format("enabled=%s, xray_default=%s, prefixes=%s, fov=%s, obs=%s",
        tostring(Ctx.config.enabled ~= false),
        tostring(Ctx.config.xray_default_on ~= false),
        tostring(Ctx.config.show_slot_prefixes ~= false),
        tostring(Ctx.config.spectator_fov or 0),
        tostring(type(Ctx.config.obs_export) == "table" and Ctx.config.obs_export.enabled == true))
    Core.RecordEvent(MOD_NAME, "reload", { summary = summary })
    Log("Reloaded config.json (" .. summary .. ").")
    return summary
end)

Core.RegisterInspect(MOD_NAME, function()
    return BuildInspectSnapshot()
end)

Core.OnWorldTransition(MOD_NAME, function()
    if Ctx.state.is_spectating then
        OnExitSpectator("world_transition", false)
    elseif Ctx.state.xray_dirty then
        XRay.ForceRestoreAll(Ctx, "world_transition")
        Ctx.state.xray_dirty = false
        Ctx.state.xray_cleanup_until = 0.0
    end
    Ctx.state.cached_pc = nil
    Ctx.state.cached_spec_team_id = nil
    Ctx.state.non_match_gs_addr = 0
    Ctx.state.last_non_spec_pawn_addr = 0
    Ctx.state.bookmarks = nil
    Ctx.state.ui_cache.root_addr = ""
    Director.ResetMatchState(Ctx)
end)

local fastMs = math.max(100, tonumber(Ctx.config.fast_tick_ms) or 200)
local idleStep = math.max(1, math.floor(1000 / fastMs + 0.5))
local idlePollCounter = 0

Core.LoopGameThread(fastMs, function()
    if Ctx.config.enabled == false then
        if Ctx.state.is_spectating then
            OnExitSpectator("disabled in config", false)
        elseif Ctx.state.xray_dirty then
            XRay.ForceRestoreAll(Ctx, "disabled_cleanup")
            Ctx.state.xray_dirty = false
        end
        return false
    end

    -- Post-exit bounded X-Ray dirty-state failsafe (sweeps every 500ms for ~5s after leaving Spectator Mode)
    if not Ctx.state.is_spectating and Ctx.state.xray_dirty then
        local gs = HandleMatchTransition()
        local now = os.clock()
        if not Core.IsValidObj(gs) or (Ctx.state.non_match_gs_addr ~= 0 and Core.GetAddress(gs) == Ctx.state.non_match_gs_addr) then
            Ctx.state.xray_dirty = false
            Ctx.state.xray_cleanup_until = 0.0
        elseif now >= (Ctx.state.xray_cleanup_until or 0.0) then
            pcall(XRay.RunPostExitCleanupPass, Ctx)
            Ctx.state.xray_dirty = false
            Ctx.state.xray_cleanup_until = 0.0
            Core.RecordEvent(MOD_NAME, "xray_cleanup_done", { result = "clean" })
            Ctx.DebugLog("Post-exit X-Ray dirty-state guard finished cleanly -> returning to O(1) idle.")
        elseif (now - (Ctx.state.xray_last_cleanup_sweep or 0.0)) >= 0.5 then
            Ctx.state.xray_last_cleanup_sweep = now
            pcall(XRay.RunPostExitCleanupPass, Ctx)
        end
    end

    -- Minimal O(1) sleep guard (~0.01ms @ 1Hz) when playing normally and clean!
    if not Ctx.state.is_spectating then
        idlePollCounter = idlePollCounter + 1
        if (idlePollCounter % idleStep) ~= 0 then
            return false
        end
    end

    local gs = HandleMatchTransition()
    local nowSpec, specReason = CheckIsActivelySpectating(gs)
    Ctx.state.last_spec_reason = specReason

    if nowSpec and not Ctx.state.is_spectating then
        OnEnterSpectator(specReason)
    elseif not nowSpec and Ctx.state.is_spectating then
        local inActiveMatch = (specReason == "possessing_character" or specReason == "not_spectator" or specReason == "playing_cached_pawn")
        OnExitSpectator("left spectator mode (" .. tostring(specReason) .. ")", inActiveMatch)
        return false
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

        if Ctx.state.xray_enabled then
            pcall(XRay.EnforceFast, Ctx)
        end
        if Ctx.config.show_slot_prefixes ~= false then
            pcall(Slots.ApplyWidgetPrefixesFast, Ctx)
        end
        pcall(Slots.ApplyPlayerNameVisuals, Ctx)

        pcall(Camera.FastTick, Ctx)
        pcall(Director.FastTick, Ctx)
        pcall(Telemetry.Tick, Ctx)
    end

    return false
end)

Log("BetterSpectator v2 ready! Slots: [1-8] / [Ctrl+1-8]=C1-C8 / [Alt+1-8]=A1-A8 | [X] X-Ray, [V] 1P/3P, [G] Director 2.0, [K] Killer, [O] Objective, [L] Roster | Bookmarks: [^->1-9 / Num1-9] Jump, [^->Shift+1-9 / Shift+Num1-9] Save | Native LMB/RMB/F/H untouched | Chat: /spec")
