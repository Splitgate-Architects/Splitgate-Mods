-- ============================================================================
-- BetterBots 2.0 (SplitgateMods) — Smarter Imitation AI, Active Portal
-- Awareness, Host-Only Bot Skins & Zero-FPS-Drop Hardening
-- Target: Splitgate 2 / Splitgate: Arena Reloaded (PortalWars2, UE 5.5.4)
--
-- Architecture:
--   - 100% Host-Only: Unmodded P2P clients need zero mods; non-hosts run with
--     guaranteed 0.0 ms overhead (DLL & AI never start on NM_Client).
--   - Switchable Brain Modes (`ai.brain_mode` or `/bots mode ...`):
--       1. "hybrid" (recommended): Stock HTN combat/NavMesh + C++ Director
--          Map-Portal-Graph & Human Playbook portal plays (latched cleanly).
--       2. "custom_cpp": Full multithreaded C++ Utility-AI / FSM + AI-LOD
--          with multi-spec GAS ability actuation & active portal counterplay.
--       3. "vanilla_unlocked": Stock unlocker baseline for A/B testing.
--   - Host-Only Bot Skins (`bot_skins.lua`): Match-persistent official outfits
--     (character + weapon + portal skins) for bots only; never touches humans.
--   - Human Playbook Imitation (`bot_playbook.lua`): Learns human portal pairs
--     & hotspots in RAM (zero combat disk I/O; flushes on match end / save).
--   - Internal Tactical & Weapon Events (`BetterBotsEvents` + `/inspect`).
--
-- Controls (Reborn Core v2.0.0):
--   Slash Commands: /bots [mode|skill|skins|playbook|bench|stats|scan|apply|on|off]
--                   (alias: /bb ...)
--   Reload / Inspect: /reload BetterBots (or global F9) | /inspect BetterBots
-- ============================================================================

local MOD_NAME = "BetterBots"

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
local MOD_DIR_WIN = MOD_DIR:gsub("/", "\\"):gsub("\\+$", "")
local MAPS_DIR = MOD_DIR .. "maps/"
local RUNTIME_DIR = MOD_DIR .. "_runtime/"
local MAP_REQ_PATH = RUNTIME_DIR .. "map_req.txt"
local MAP_RAW_PATH = RUNTIME_DIR .. "map_raw.txt"
local MAP_READY_PATH = RUNTIME_DIR .. "map_ready.txt"
local SNAP_PATH = RUNTIME_DIR .. "snapshot.txt"
local ORDERS_PATH_0 = RUNTIME_DIR .. "orders_0.txt"
local ORDERS_PATH_1 = RUNTIME_DIR .. "orders_1.txt"
local DIRECTOR_CFG_PATH = RUNTIME_DIR .. "director_cfg.txt"
local STATS_PATH = RUNTIME_DIR .. "stats.json"

local Core = require("sg2_core")
local BotSkins = require("bot_skins")
local BotPlaybook = require("bot_playbook")
local BotRenamer = require("bot_renamer")
local BotChatter = require("bot_chatter")

math.randomseed(os.time())

local function Log(msg)
    print("[" .. MOD_NAME .. "] " .. tostring(msg) .. "\n")
end

local EngineCtx = Core.CreateEngineContext(Log)
BotSkins.Init({ Log = Log, Core = Core })
BotPlaybook.Init({ Core = Core, Log = Log, MapsDir = MAPS_DIR })
BotRenamer.Init({ Core = Core, EngineCtx = EngineCtx, Log = Log })
BotChatter.Init({ Core = Core, EngineCtx = EngineCtx, Renamer = BotRenamer, Log = Log })

--------------------------------------------------------------------------------
-- 1. Zero-Closure Reflection, Enum & TMap Helpers
--------------------------------------------------------------------------------

local ADAPTIVE_STRATEGY_NAMES = {
    [0] = "None",
    [1] = "KillDeathRatioSingleHumanPlayer",
    [2] = "Skill",
}

local COMBAT_MOVEMENT_STRATEGY_NAMES = {
    [0] = "Strafe",
    [1] = "ShootAndScoot",
    [2] = "ShootStationary",
}

local COMBAT_MOVEMENT_STRATEGY_BY_NAME = {
    strafe = 0,
    shootandscoot = 1,
    shoot_and_scoot = 1,
    shootstationary = 2,
    shoot_stationary = 2,
}

local COMBAT_ROLE_NAMES = {
    [0] = "SearchAndDestroy",
    [1] = "Capture",
    [2] = "Defend",
    [3] = "Evade",
}

local LOD_TIER_NAMES = {
    [0] = "Hot",
    [1] = "Warm",
    [2] = "Cold",
}

local function _getField(s, k) return s[k] end
local function _setField(s, k, v) s[k] = v end
local function _unwrapElem(e)
    if e and e.get then return e:get() end
    return e
end
local function _makeFName(str) return FName(str) end
local function _getClass(obj) return obj:GetClass() end
local function _getClassName(obj)
    local cls = obj:GetClass()
    if Core.IsValidObj(cls) then return cls:GetFName():ToString() end
    return ""
end

local function SafeGetField(s, k)
    if s == nil then return nil end
    local ok, val = pcall(_getField, s, k)
    if ok then return val end
    return nil
end

local function SafeSetField(s, k, v)
    if s == nil then return false end
    local ok = pcall(_setField, s, k, v)
    return ok == true
end

local function SafeSetStructBoolOrBit(s, fieldName, boolVal)
    if s == nil then return false end
    local cur = SafeGetField(s, fieldName)
    if type(cur) == "number" then
        return SafeSetField(s, fieldName, boolVal and 1 or 0)
    end
    if SafeSetField(s, fieldName, boolVal == true) then return true end
    return SafeSetField(s, fieldName, boolVal and 1 or 0)
end

local function IsTruthyFlag(v)
    return v == true or (type(v) == "number" and v ~= 0)
end

local function StaticFindSafe(path)
    local ok, obj = pcall(StaticFindObject, path)
    if ok and Core.IsValidObj(obj) then return obj end
    return nil
end

local function GetShortClassName(obj)
    if not Core.IsValidObj(obj) then return "<invalid>" end
    local ok, name = pcall(_getClassName, obj)
    if ok and type(name) == "string" and #name > 0 then return name end
    return Core.GetObjFullName(obj)
end

local function GetClassObjSafe(obj)
    if not Core.IsValidObj(obj) then return nil end
    local ok, cls = pcall(_getClass, obj)
    if ok and Core.IsValidObj(cls) then return cls end
    return nil
end

local FNameCache = {}
local function CachedFName(str)
    local cached = FNameCache[str]
    if cached ~= nil then return cached end
    local ok, fn = pcall(_makeFName, str)
    if ok and fn ~= nil then
        FNameCache[str] = fn
        return fn
    end
    return str
end

local _tmapSnapOut = nil
local function _tmapForEachCb(k, v)
    local okK, uk = pcall(_unwrapElem, k)
    local okV, uv = pcall(_unwrapElem, v)
    _tmapSnapOut[#_tmapSnapOut + 1] = { key = okK and uk or k, val = okV and uv or v }
end
local function _tmapRunForEach(m)
    if m.ForEach == nil then error("no ForEach") end
    m:ForEach(_tmapForEachCb)
end

local function SnapshotTMap(tmap)
    local out = {}
    if tmap == nil then return out end
    local prev = _tmapSnapOut
    _tmapSnapOut = out
    pcall(_tmapRunForEach, tmap)
    _tmapSnapOut = prev
    return out
end

local function FormatGameplayTag(tagStruct)
    if tagStruct == nil then return "<nil>" end
    local tn = SafeGetField(tagStruct, "TagName")
    if tn ~= nil then return Core.ToLuaString(tn) end
    return Core.ToLuaString(tagStruct)
end

local function FormatVec2(v)
    if v == nil then return "<nil>" end
    local x = SafeGetField(v, "X")
    local y = SafeGetField(v, "Y")
    if type(x) == "number" and type(y) == "number" then
        return string.format("(%.3f, %.3f)", x, y)
    end
    return tostring(v)
end

local function FormatVec3(v)
    if v == nil then return "<nil>" end
    local x = SafeGetField(v, "X")
    local y = SafeGetField(v, "Y")
    local z = SafeGetField(v, "Z")
    if type(x) == "number" and type(y) == "number" and type(z) == "number" then
        return string.format("(%.0f, %.0f, %.0f)", x, y, z)
    end
    return tostring(v)
end

local function _readVec3(v)
    return v.X, v.Y, v.Z
end

local function _readVitalsFast(hSet, readArmor, readBonus)
    local h = hSet.Health
    local cur = h and h.CurrentValue or nil
    if type(cur) ~= "number" then return nil, 0.0, 0.0 end
    local armor = 0.0
    if readArmor then
        local ap = hSet.Armor
        local a = ap and ap.CurrentValue or nil
        if type(a) == "number" and a > 0 then armor = a end
    end
    local bonusHp = 0.0
    if readBonus then
        local bp = hSet.BonusHealth
        local b = bp and bp.CurrentValue or nil
        if type(b) == "number" and b > 0 then bonusHp = b end
    end
    return cur, armor, bonusHp
end

local function _readPawnKinematics(pawn, readVel, readFwd)
    local px, py, pz = 0.0, 0.0, 0.0
    local vx, vy, vz = 0.0, 0.0, 0.0
    local lx, ly, lz = 1.0, 0.0, 0.0
    local loc = pawn:K2_GetActorLocation()
    if loc ~= nil and type(loc.X) == "number" then
        px, py, pz = loc.X, loc.Y, loc.Z
    end
    if readVel then
        local vel = pawn:GetVelocity()
        if vel ~= nil and type(vel.X) == "number" then
            vx, vy, vz = vel.X, vel.Y, vel.Z
        end
    end
    if readFwd then
        local fwd = pawn:GetActorForwardVector()
        if fwd ~= nil and type(fwd.X) == "number" then
            lx, ly, lz = fwd.X, fwd.Y, fwd.Z
        end
    end
    return px, py, pz, vx, vy, vz, lx, ly, lz
end

local function ReadVec3XYZ(v, dx, dy, dz)
    if v == nil then return dx or 0.0, dy or 0.0, dz or 0.0 end
    local ok, x, y, z = pcall(_readVec3, v)
    if ok and type(x) == "number" and type(y) == "number" and type(z) == "number" then
        return x, y, z
    end
    return dx or 0.0, dy or 0.0, dz or 0.0
end

local function Clamp(v, lo, hi)
    if v < lo then return lo end
    if v > hi then return hi end
    return v
end

local function ExtractObjectPathFromFullName(fullName)
    if type(fullName) ~= "string" then return "" end
    local sp = fullName:find(" ", 1, true)
    if sp then return fullName:sub(sp + 1) end
    return fullName
end

local function SanitizeMapKey(rawPath, displayFallback)
    local key = ""
    if type(rawPath) == "string" and #rawPath > 0 then
        local lastSeg = rawPath:match("/([^/]+)$") or rawPath
        key = lastSeg:gsub("[^A-Za-z0-9_%-]", "_")
    end
    if #key == 0 and type(displayFallback) == "string" and #displayFallback > 0 then
        key = displayFallback:gsub("[^A-Za-z0-9_%-]", "_")
    end
    if #key == 0 then key = "UnknownMap" end
    return key
end

-- Reusable module-level scratch tables (zero hot-path allocations)
local _ZERO_VEC = { X = 0.0, Y = 0.0, Z = 0.0 }
local _reuseVecA = { X = 0.0, Y = 0.0, Z = 0.0 }
local _reuseVecB = { X = 0.0, Y = 0.0, Z = 0.0 }
local _reuseRot = { Pitch = 0.0, Yaw = 0.0, Roll = 0.0 }
local _reuseActorEntries = {}
local _reuseSplit = {}
local _reuseHit = {}
local _reuseOutLines = {}
local _reuseTeamSet = {}
local _reuseHumanActors = {}
local _reuseTickPlayers = {}

local function SplitPipeFast(line, outTbl)
    local out = outTbl or {}
    local n = 0
    local start = 1
    local len = #line
    while true do
        local pos = line:find("|", start, true)
        if not pos then
            n = n + 1
            out[n] = line:sub(start, len)
            break
        end
        n = n + 1
        out[n] = line:sub(start, pos - 1)
        start = pos + 1
    end
    for i = n + 1, #out do
        out[i] = nil
    end
    return out
end

local function NormalizeBrainMode(raw)
    local s = tostring(raw or ""):lower()
    if s == "custom_cpp" or s == "custom" or s == "cpp" then return "custom_cpp" end
    if s == "hybrid" then return "hybrid" end
    if s == "vanilla_unlocked" or s == "vanilla" then return "vanilla_unlocked" end
    return nil
end

local SKILL_PRESETS = {
    -- Fun-First Presets: preserve smart portal awareness, spacing & team tactics across ALL presets;
    -- scale challenge via human-like reaction time, aim inertia & burst control (never aimbot snapping).
    casual = {
        min_diff = 0.60, max_diff = 0.74, rot_rate = 520.0, flat_boost = 0.0,
        human_focus = 0.45, portal_cd = 5.2, escape_hp = 0.34, portal_aggr = 0.58, focus_hunt = true,
        aim_reaction_ms = 260.0, aim_smoothing = 0.82, burst_control = 0.55, strafe_intensity = 0.65,
        preferred_diff_tier = "medium",
    },
    competitive = {
        min_diff = 0.88, max_diff = 0.96, rot_rate = 700.0, flat_boost = 0.5,
        human_focus = 0.85, portal_cd = 3.8, escape_hp = 0.38, portal_aggr = 0.75, focus_hunt = true,
        aim_reaction_ms = 185.0, aim_smoothing = 0.72, burst_control = 0.72, strafe_intensity = 0.78,
        preferred_diff_tier = "hard",
    },
    sweaty = {
        min_diff = 0.96, max_diff = 1.00, rot_rate = 860.0, flat_boost = 1.0,
        human_focus = 1.25, portal_cd = 3.0, escape_hp = 0.42, portal_aggr = 0.88, focus_hunt = true,
        aim_reaction_ms = 140.0, aim_smoothing = 0.65, burst_control = 0.80, strafe_intensity = 0.88,
        preferred_diff_tier = "top",
    },
    pro = {
        min_diff = 1.00, max_diff = 1.00, rot_rate = 1100.0, flat_boost = 1.0,
        human_focus = 1.75, portal_cd = 2.2, escape_hp = 0.45, portal_aggr = 0.96, focus_hunt = true,
        aim_reaction_ms = 105.0, aim_smoothing = 0.56, burst_control = 0.88, strafe_intensity = 0.95,
        preferred_diff_tier = "top",
    },
}

local function NormalizeSkillPreset(raw)
    local s = tostring(raw or ""):lower()
    if SKILL_PRESETS[s] then return s end
    if s == "hard" or s == "sweat" then return "sweaty" end
    if s == "god" or s == "max" or s == "insane" then return "pro" end
    if s == "comp" or s == "medium" then return "competitive" end
    if s == "easy" then return "casual" end
    return nil
end

--------------------------------------------------------------------------------
-- 2. Default Configuration (v2.0 Schema: ai, playbook, skins, telemetry)
--------------------------------------------------------------------------------

local DEFAULT_CONFIG = {
    enabled = true,
    host_only = true,
    ai = {
        brain_mode = "hybrid",
        skill_preset = "sweaty",
        poll_interval_ms = 125,
        hybrid_tick_ms = 200,
        blackboard_enforce_interval_ms = 1000,
        portal_graph_enabled = true,
        portal_peek_enabled = true,
        portal_escape_enabled = true,
        portal_shortcut_enabled = true,
        portal_counterplay_enabled = true,
        ai_lod_enabled = true,
        portal_flank_cooldown_s = 3.0,
        wall_team_cooldown_s = 2.5,
        escape_hp_fraction = 0.42,
        human_focus_weight = 1.25,
        hot_radius = 3200.0,
        warm_radius = 6000.0,
        max_hot_bots = 8,
        snapshot_interval_ms = 125,
        apply_to_blackboard = true,
        hybrid_focus_hunt = true,
        hybrid_evade_retreat = true,
        portal_latch_lock_s = 2.5,
        custom_cpp = {
            suppress_stock_perception = true,
            auto_fallback_to_hybrid = true,
            aim_reaction_ms = 140.0,
            aim_smoothing = 0.65,
            burst_control = 0.75,
            portal_aggression = 0.85,
            strafe_intensity = 0.85,
            los_budget_per_tick = 6,
            unstuck_timeout_s = 1.5,
            hot_move_cadence_ms = 200,
            warm_move_cadence_ms = 400,
            cold_move_cadence_ms = 750,
            warm_aim_cadence_ms = 250,
            cold_aim_cadence_ms = 500,
        },
        controller_tuning = {
            enabled = true,
            rotation_rate_multiplier = 2.5,
            min_regular_rotation_rate = 840.0,
            max_regular_rotation_rate = 1350.0,
            override_smooth_control_rotation = false,
            smooth_control_rotation = true,
            preserve_stock_target_margin = true,
            min_target_margin = 12.0,
            memory_remember_lost_actors_s = 12.0,
        },
        portal_options = {
            enabled = true,
            unlock_cdo_default = true,
            allow_portal_actions = true,
            allow_combat_portal_actions = true,
            min_round_duration = 0.0,
            min_pawn_lifetime = 0.0,
            skip_map_min_round_duration_timeout = true,
        },
        adaptive_difficulty = {
            enabled = true,
            mode = "push_to_max",
            disable_strategy = false,
            min_difficulty = 0.96,
            max_difficulty = 1.0,
            disable_match_score_throttling = true,
            disable_flat_throttling = false,
            downward_kd_step_multiplier = 0.0,
        },
        bot_coaching_ftue = {
            enabled = true,
            disable_ftue = true,
            allow_power_weapons = true,
            disable_hill_evasion_invalidation = true,
        },
        blackboard_unlock = {
            enabled = true,
            allow_portal_actions = true,
            allow_combat_portal_actions = true,
            allow_tactical_decisions = true,
            combat_movement_strategy = "Strafe",
            only_replace_stationary = true,
        },
        htn_performance_options = {
            enabled = true,
            min_max_during_period = 24,
            period_duration_multiplier = 0.25,
        },
    },
    playbook = {
        enabled = true,
        learn_from_humans = true,
        blend_weight = 0.45,
        kill_window_s = 8.0,
        decay_factor = 0.94,
        max_pairs_per_map = 48,
        max_hotspots_per_map = 32,
    },
    skins = {
        enabled = true,
        character_skins = true,
        weapon_skins = true,
        portal_skins = true,
        persist_per_match = true,
    },
    renamer = {
        enabled = true,
        random_order = true,
        avoid_human_names = true,
        prefix = "",
        suffix = "",
    },
    chatter = {
        enabled = true,
        global_cooldown_seconds = 22,
        per_bot_cooldown_seconds = 45,
        recent_phrase_history_size = 12,
        typing_ms_per_char = 35,
        pre_match_enabled = true,
        pre_match_min_bots = 1,
        pre_match_max_bots = 3,
        pre_match_delay_min_ms = 1500,
        pre_match_delay_max_ms = 5500,
        death_chat_enabled = true,
        death_chat_chance_human = 0.16,
        death_chat_chance_bot = 0.04,
        death_delay_min_ms = 1400,
        death_delay_max_ms = 3200,
        kill_chat_enabled = true,
        kill_chat_chance_human = 0.10,
        kill_chat_chance_bot = 0.02,
        kill_delay_min_ms = 1600,
        kill_delay_max_ms = 3400,
        tactical_chat_enabled = true,
        weapon_chat_chance = 0.24,
        tactical_chat_chance = 0.08,
        revenge_chat_enabled = true,
        revenge_chat_chance = 0.40,
        streak_chat_enabled = true,
        streak_threshold = 3,
        streak_chat_chance = 0.35,
        reply_to_player_enabled = true,
        reply_to_player_chance = 0.65,
        reply_cooldown_seconds = 12,
        match_end_enabled = true,
        match_end_min_bots = 1,
        match_end_max_bots = 3,
        match_end_delay_min_ms = 1200,
        match_end_delay_max_ms = 4500,
    },
    telemetry = {
        debug_logging = false,
        debug_tactics_log = false,
        chat_feedback = true,
        inspect_sample_count = 5,
        event_ring_size = 32,
        track_events = true,
    },
}

-- Projects v2.0 nested schema (`ai.*`, `telemetry.*`) onto legacy flat aliases
-- so every internal subsystem reads clean values with zero duplicate lookups.
local function HydrateConfigAliases(cfg)
    local ai = cfg.ai or DEFAULT_CONFIG.ai
    local tel = cfg.telemetry or DEFAULT_CONFIG.telemetry
    cfg.ai = ai
    cfg.telemetry = tel
    cfg.playbook = cfg.playbook or DEFAULT_CONFIG.playbook
    cfg.skins = cfg.skins or DEFAULT_CONFIG.skins
    cfg.renamer = cfg.renamer or DEFAULT_CONFIG.renamer
    cfg.chatter = cfg.chatter or DEFAULT_CONFIG.chatter

    -- Map nested v2.0 fields -> canonical runtime keys (respecting legacy overrides if present)
    cfg.brain_mode = ai.brain_mode or cfg.brain_mode or "hybrid"
    cfg.skill_preset = ai.skill_preset or cfg.skill_preset or "sweaty"
    cfg.poll_interval_ms = ai.poll_interval_ms or cfg.poll_interval_ms or 125
    cfg.hybrid_tick_ms = ai.hybrid_tick_ms or cfg.hybrid_tick_ms or 200
    cfg.blackboard_enforce_interval_ms = ai.blackboard_enforce_interval_ms or cfg.blackboard_enforce_interval_ms or 1000
    cfg.portal_graph_enabled = (ai.portal_graph_enabled ~= false)
    cfg.portal_peek_enabled = (ai.portal_peek_enabled ~= false)
    cfg.portal_flank_cooldown_s = ai.portal_flank_cooldown_s or 3.0
    cfg.ai_lod_enabled = (ai.ai_lod_enabled ~= false)

    cfg.custom_cpp = ai.custom_cpp or cfg.custom_cpp or DEFAULT_CONFIG.ai.custom_cpp
    cfg.controller_tuning = ai.controller_tuning or cfg.controller_tuning or DEFAULT_CONFIG.ai.controller_tuning
    cfg.portal_options = ai.portal_options or cfg.portal_options or DEFAULT_CONFIG.ai.portal_options
    cfg.adaptive_difficulty = ai.adaptive_difficulty or cfg.adaptive_difficulty or DEFAULT_CONFIG.ai.adaptive_difficulty
    cfg.bot_coaching_ftue = ai.bot_coaching_ftue or cfg.bot_coaching_ftue or DEFAULT_CONFIG.ai.bot_coaching_ftue
    cfg.blackboard_unlock = ai.blackboard_unlock or cfg.blackboard_unlock or DEFAULT_CONFIG.ai.blackboard_unlock
    cfg.htn_performance_options = ai.htn_performance_options or cfg.htn_performance_options or DEFAULT_CONFIG.ai.htn_performance_options

    cfg.director = {
        enabled = true,
        snapshot_interval_ms = ai.snapshot_interval_ms or 125,
        portal_escape_enabled = (ai.portal_escape_enabled ~= false),
        portal_shortcut_enabled = (ai.portal_shortcut_enabled ~= false),
        portal_counterplay_enabled = (ai.portal_counterplay_enabled ~= false),
        wall_team_cooldown_s = ai.wall_team_cooldown_s or 2.5,
        escape_hp_fraction = ai.escape_hp_fraction or 0.42,
        human_focus_weight = ai.human_focus_weight or 1.25,
        hot_radius = ai.hot_radius or 3200.0,
        warm_radius = ai.warm_radius or 6000.0,
        max_hot_bots = ai.max_hot_bots or 8,
        apply_to_blackboard = (ai.apply_to_blackboard ~= false),
        hybrid_focus_hunt = (ai.hybrid_focus_hunt ~= false),
        hybrid_evade_retreat = (ai.hybrid_evade_retreat ~= false),
        portal_latch_lock_s = ai.portal_latch_lock_s or 2.5,
    }

    cfg.debug_logging = (tel.debug_logging == true)
    cfg.debug_tactics_log = (tel.debug_tactics_log == true)
    cfg.inspect_sample_count = tel.inspect_sample_count or 5
    cfg.chat_commands = {
        enabled = true,
        chat_feedback = (tel.chat_feedback ~= false),
    }
    return cfg
end

--------------------------------------------------------------------------------
-- 3. Runtime State & Telemetry
--------------------------------------------------------------------------------

local Config = {}

local State = {
    active_gs_addr = "",
    active_map_key = "",
    active_map_raw_path = "",
    active_mode_name = "",
    match_start_clock = 0.0,
    match_options_applied = false,
    match_reverify_stage = 0,
    last_bb_enforce_clock = 0.0,

    -- Active brain mode ("hybrid" | "custom_cpp" | "vanilla_unlocked") & Skill Preset
    effective_brain_mode = "hybrid",
    mode_override = nil, -- runtime override via !bb mode / betterbots_mode
    active_skill_preset = "sweaty",
    skill_override = nil,
    fallback_reason = "",
    ability_hook_verified = false,
    ability_check_started_at = 0.0,
    first_live_bot_pawn_at = 0.0,
    objectives_scanned_for_gs = "",
    item_pads_scanned_for_gs = "",
    is_slayer_mode = false,
    logged_bot_ctrl_cls = false,
    logged_fire_diag = false,
    wall_resolve_retry_done = false,

    -- Static caches (O(1) StaticFindSafe — ZERO combat FindAllOf)
    sub_lib = nil,
    ai_sub_class = nil,
    htn_budget_sub_class = nil,
    portal_opts_cdo = nil,
    ai_subsystem = nil,
    ai_sub_scanned_for_gs = "",
    cls_quickbar = nil,
    tried_cls_quickbar = false,
    asc_bp_lib = nil,
    active_loop_handle = nil,
    active_loop_ms = 0,
    active_loop_gen = 0,
    skins_warmup_started = false,

    -- Saved baselines for clean restore
    orig_portal_opts = {},
    orig_map_settings = {},
    orig_ftue_opts = {},
    orig_adaptive_opts = {},
    orig_diff_scaling = {},
    orig_bot_spawning = {},
    orig_htn_perf = {},
    orig_controllers = {},

    bb_schemas = {},

    -- O(1) tracked bots & actors in current match (zero IsA/FindAllOf in hot paths)
    ps_cache = {},            -- psAddr -> { is_bot, ctrl, ctrl_addr, name, quickbar, health_set, ... }
    patched_controllers = {}, -- ctrlAddr -> bot record
    patched_controller_count = 0,
    actors_by_key = {},       -- actorKey -> { pawn, ctrl, ps, is_bot, x, y, z, info }
    ps_by_pawn_addr = {},     -- pawnAddr -> psInfo (O(1) killer attribution)
    bb_writes_count = 0,

    chat_bus = nil,
    chat_bus_cb = nil,
}

local EnsureTickLoop = nil

-- Internal Tactical & Weapon Event Bus (Prep for Part 2 BotChatter Merge)
local EventBus = {
    ring = {},
    counts = {},
    subscribers = {},
    total = 0,
}

local function EmitTacticalEvent(eventType, data)
    local tel = Config.telemetry
    if type(tel) == "table" and tel.track_events == false then return end
    local maxRing = math.max(8, math.floor(tonumber(tel and tel.event_ring_size) or 32))
    EventBus.total = EventBus.total + 1
    EventBus.counts[eventType] = (EventBus.counts[eventType] or 0) + 1
    local ev = {
        id = EventBus.total,
        type = eventType,
        t = tonumber(string.format("%.2f", os.clock() - (State.match_start_clock or 0.0))) or 0.0,
        actor = data and data.actor or "",
        actor_is_bot = data and data.actor_is_bot == true or false,
        victim = data and data.victim or nil,
        weapon = data and data.weapon or nil,
        extra = data and data.extra or nil,
    }
    EventBus.ring[#EventBus.ring + 1] = ev
    if #EventBus.ring > maxRing then
        table.remove(EventBus.ring, 1)
    end
    Core.RecordEvent(MOD_NAME, eventType, ev)
    for i = 1, #EventBus.subscribers do
        local cb = EventBus.subscribers[i]
        if type(cb) == "function" then
            pcall(cb, ev)
        end
    end
end

-- Public internal hook for future Part 2 BotChatter integration
BetterBotsEvents = {
    Subscribe = function(fn)
        if type(fn) ~= "function" then return false end
        EventBus.subscribers[#EventBus.subscribers + 1] = fn
        return true
    end,
    Unsubscribe = function(fn)
        for i = #EventBus.subscribers, 1, -1 do
            if EventBus.subscribers[i] == fn then
                table.remove(EventBus.subscribers, i)
                return true
            end
        end
        return false
    end,
    GetRecent = function() return EventBus.ring end,
    GetCounts = function() return EventBus.counts end,
}

local Director = {
    started = false,
    ram_ipc = false,
    dll_path = MOD_DIR_WIN .. "\\betterbots_director.dll",
    fn_start = nil,
    fn_stop = nil,
    fn_notify_snapshot = nil,
    fn_notify_map = nil,
    fn_notify_config = nil,
    fn_notify_playbook = nil,
    fn_request_stats = nil,
    fn_has_orders = nil,
    fn_get_orders_slot = nil,
    fn_has_stats = nil,
    fn_has_map_ready = nil,

    map_loaded = false,
    map_source = "NONE",
    map_load_ms = 0.0,
    map_wall_count = 0,
    map_resolved_walls = 0,
    map_peek_count = 0,
    map_obj_count = 0,
    map_escape_count = 0,
    walls_by_id = {},
    wall_id_by_addr = {},
    live_objectives = {},
    live_item_pads = {},
    live_item_pads_next_poll = 0.0,
    live_portal_count = 0,

    snap_seq = 0,
    last_snap_clock = 0.0,
    last_orders_seq = 0,
    hot_bots = 0,
    warm_bots = 0,
    cold_bots = 0,
    last_compute_us = 0.0,
    applied_plays = 0,
    applied_flanks = 0,
    applied_peeks = 0,
    applied_escapes = 0,
    applied_shortcuts = 0,
    applied_portal_closes = 0,

    -- Budgeted LOS feedback & recent death queues fed into next snapshot
    pending_los = {},
    pending_deaths = {},
}

local Bench = {
    started_at = 0.0,
    tick_samples = 0,
    gt_avg_ms = 0.0,
    gt_max_ms = 0.0,
    gt_last_ms = 0.0,
    los_traces = 0,
    los_backend = "none",
    move_calls = 0,
    aim_calls = 0,
    ab_fire = 0,
    ab_reload = 0,
    ab_portal = 0,
    ab_melee = 0,
    ab_jump = 0,
    ab_backend = "none",
    hybrid_hunts = 0,
    hybrid_duels = 0,
    hybrid_evades = 0,
    paused_htn_count = 0,
}

local function ResetBenchCounters()
    Bench.started_at = os.clock()
    Bench.tick_samples = 0
    Bench.gt_avg_ms = 0.0
    Bench.gt_max_ms = 0.0
    Bench.gt_last_ms = 0.0
    Bench.los_traces = 0
    Bench.move_calls = 0
    Bench.aim_calls = 0
    Bench.ab_fire = 0
    Bench.ab_reload = 0
    Bench.ab_portal = 0
    Bench.ab_melee = 0
    Bench.ab_jump = 0
    Bench.ab_backend = "none"
    Bench.hybrid_hunts = 0
    Bench.hybrid_duels = 0
    Bench.hybrid_evades = 0
end

local function GetActiveSkillPreset()
    local name = State.skill_override or NormalizeSkillPreset(Config.skill_preset) or "sweaty"
    State.active_skill_preset = name
    return SKILL_PRESETS[name] or SKILL_PRESETS.sweaty, name
end

local function DebugLog(msg)
    if Config.debug_logging == true then
        Log("[Debug] " .. tostring(msg))
    end
end

local function NotifyChat(msg)
    Log(msg)
    local cc = Config.chat_commands
    if type(cc) == "table" and cc.chat_feedback == false then return end
    Core.ChatLocal(MOD_NAME, tostring(msg), { always_show = true })
end

local function GetDesiredBrainMode()
    if State.mode_override then return State.mode_override end
    return NormalizeBrainMode(Config.brain_mode) or "hybrid"
end

local function IsDirectorEnabled()
    if Config.enabled == false then return false end
    if type(Config.director) == "table" and Config.director.enabled == false then return false end
    if State.effective_brain_mode == "vanilla_unlocked" then return false end
    return Director.started == true
end

--------------------------------------------------------------------------------
-- 4. Zero-Lua-ABI Native C++ Director DLL Bridge
--------------------------------------------------------------------------------

local function SyncDirectorConfigToCpp()
    if not Director.started then return false end
    local d = Config.director or {}
    local cc = Config.custom_cpp or {}
    local pb = Config.playbook or {}
    local preset = GetActiveSkillPreset()
    local lines = {
        "brain_mode=" .. tostring(State.effective_brain_mode or "hybrid"),
        "portal_graph_enabled=" .. ((Config.portal_graph_enabled ~= false) and "1" or "0"),
        "portal_peek_enabled=" .. ((Config.portal_peek_enabled ~= false) and "1" or "0"),
        "portal_escape_enabled=" .. ((d.portal_escape_enabled ~= false) and "1" or "0"),
        "portal_shortcut_enabled=" .. ((d.portal_shortcut_enabled ~= false) and "1" or "0"),
        "portal_counterplay_enabled=" .. ((d.portal_counterplay_enabled ~= false) and "1" or "0"),
        "ai_lod_enabled=" .. ((Config.ai_lod_enabled ~= false) and "1" or "0"),
        "playbook_enabled=" .. ((pb.enabled ~= false) and "1" or "0"),
        string.format("playbook_blend_weight=%.3f", tonumber(pb.blend_weight) or 0.45),
        string.format("portal_flank_cooldown_s=%.2f", preset.portal_cd or tonumber(Config.portal_flank_cooldown_s) or 3.0),
        string.format("wall_team_cooldown_s=%.2f", tonumber(d.wall_team_cooldown_s) or 2.5),
        string.format("escape_hp_fraction=%.3f", preset.escape_hp or tonumber(d.escape_hp_fraction) or 0.42),
        string.format("human_focus_weight=%.3f", preset.human_focus or tonumber(d.human_focus_weight) or 1.25),
        string.format("hot_radius=%.1f", tonumber(d.hot_radius) or 3200.0),
        string.format("warm_radius=%.1f", tonumber(d.warm_radius) or 6000.0),
        string.format("max_hot_bots=%d", math.floor(tonumber(d.max_hot_bots) or 8)),
        string.format("aim_reaction_ms=%.1f", preset.aim_reaction_ms or tonumber(cc.aim_reaction_ms) or 140.0),
        string.format("aim_smoothing=%.3f", preset.aim_smoothing or tonumber(cc.aim_smoothing) or 0.65),
        string.format("burst_control=%.3f", preset.burst_control or tonumber(cc.burst_control) or 0.75),
        string.format("portal_aggression=%.3f", preset.portal_aggr or tonumber(cc.portal_aggression) or 0.85),
        string.format("strafe_intensity=%.3f", preset.strafe_intensity or tonumber(cc.strafe_intensity) or 0.85),
        string.format("los_budget_per_tick=%d", math.floor(tonumber(cc.los_budget_per_tick) or 6)),
        string.format("unstuck_timeout_s=%.2f", tonumber(cc.unstuck_timeout_s) or 1.5),
        string.format("hot_move_cadence_ms=%d", math.floor(tonumber(cc.hot_move_cadence_ms) or 200)),
        string.format("warm_move_cadence_ms=%d", math.floor(tonumber(cc.warm_move_cadence_ms) or 400)),
        string.format("cold_move_cadence_ms=%d", math.floor(tonumber(cc.cold_move_cadence_ms) or 750)),
    }
    Core.WriteFile(DIRECTOR_CFG_PATH, table.concat(lines, "\n") .. "\n")
    if Director.fn_notify_config then
        pcall(Director.fn_notify_config)
    end
    return true
end

local function StartNativeDirector()
    if Director.started then return true end
    if not Core.FileExists(MOD_DIR .. "betterbots_director.dll") then
        Log("WARNING: betterbots_director.dll not found in " .. MOD_DIR .. " (falling back to vanilla_unlocked).")
        return false
    end

    pcall(os.remove, MAP_READY_PATH)
    pcall(os.remove, ORDERS_PATH_0)
    pcall(os.remove, ORDERS_PATH_1)

    local function bindExport(name)
        local ok, fn, err = pcall(package.loadlib, Director.dll_path, name)
        if ok and type(fn) == "function" then return fn end
        Log("WARNING: Failed binding " .. name .. " (" .. tostring(err or fn) .. ")")
        return nil
    end

    Director.fn_start           = bindExport("bb_start")
    Director.fn_stop            = bindExport("bb_stop")
    Director.fn_notify_snapshot = bindExport("bb_notify_snapshot")
    Director.fn_notify_map      = bindExport("bb_notify_map")
    Director.fn_notify_config   = bindExport("bb_notify_config")
    Director.fn_notify_playbook = bindExport("bb_notify_playbook")
    Director.fn_request_stats   = bindExport("bb_request_stats")
    Director.fn_has_orders      = bindExport("bb_has_orders")
    Director.fn_get_orders_slot = bindExport("bb_get_orders_slot")
    Director.fn_has_stats       = bindExport("bb_has_stats")
    Director.fn_has_map_ready   = bindExport("bb_has_map_ready")
    local fnT                   = bindExport("bb_ram_test_true")
    local fnF                   = bindExport("bb_ram_test_false")

    if not (Director.fn_start and Director.fn_notify_snapshot and Director.fn_notify_map) then
        Log("ERROR: betterbots_director.dll missing required exports.")
        return false
    end

    if fnT and fnF and Director.fn_has_orders and Director.fn_has_map_ready then
        local ok1, r1 = pcall(fnT, true)
        local ok2, r2 = pcall(fnF, true)
        if ok1 and r1 == true and ok2 and r2 == nil then
            Director.ram_ipc = true
        end
    end

    local okStart, errStart = pcall(Director.fn_start)
    if not okStart then
        Log("ERROR: bb_start() failed: " .. tostring(errStart))
        return false
    end

    Director.started = true
    Log("Started native multithreaded C++ AI Director v2.0 (betterbots_director.dll, ramIPC="
        .. tostring(Director.ram_ipc) .. ", mode=" .. tostring(State.effective_brain_mode) .. ").")
    Core.DelayGameThread(150, SyncDirectorConfigToCpp)
    return true
end

--------------------------------------------------------------------------------
-- 5. Safe HTN / Perception Pause & Live Rollback + GAS Ability Discovery
--------------------------------------------------------------------------------

local function PauseBotStockBrain(rec)
    if not rec or rec.stock_brain_paused then return false end
    local ctrl = rec.ctrl
    if not Core.IsValidObj(ctrl) then return false end

    local brain = Core.SafeGet(ctrl, "BrainComponent")
    if Core.IsValidObj(brain) then
        local curHtn = Core.SafeGet(brain, "CurrentHTNAsset")
        if Core.IsValidObj(curHtn) then
            rec.saved_htn = curHtn
        end
        Core.SafeCall(brain, "StopLogic", "BetterBots_CustomCpp")
        Core.SafeCall(brain, "Deactivate")
        Core.SafeCall(brain, "SetComponentTickEnabled", false)
    end

    local cc = Config.custom_cpp or {}
    if cc.suppress_stock_perception ~= false then
        local perc = Core.SafeGet(ctrl, "PerceptionComponent")
        if Core.IsValidObj(perc) then
            Core.SafeCall(perc, "Deactivate")
            Core.SafeCall(perc, "SetComponentTickEnabled", false)
        end
    end

    Core.SafeSet(ctrl, "bAllowStrafe", true)
    Core.SafeCall(ctrl, "K2_ClearFocus")

    rec.stock_brain_paused = true
    Bench.paused_htn_count = Bench.paused_htn_count + 1
    return true
end

local function ResumeBotStockBrain(rec)
    if not rec or not rec.stock_brain_paused then return false end
    local ctrl = rec.ctrl
    if Core.IsValidObj(ctrl) then
        local perc = Core.SafeGet(ctrl, "PerceptionComponent")
        if Core.IsValidObj(perc) then
            Core.SafeCall(perc, "Activate", false)
            Core.SafeCall(perc, "SetComponentTickEnabled", true)
        end
        local brain = Core.SafeGet(ctrl, "BrainComponent")
        if Core.IsValidObj(brain) then
            Core.SafeCall(brain, "Activate", false)
            Core.SafeCall(brain, "SetComponentTickEnabled", true)
            Core.SafeCall(brain, "RestartLogic")
            if Core.IsValidObj(rec.saved_htn) then
                Core.SafeCall(brain, "StartHTN", rec.saved_htn)
            end
        end
        local pawn = Core.IsValidObj(rec.ps) and Core.SafeGet(rec.ps, "PawnPrivate") or nil
        if Core.IsValidObj(pawn) and rec.is_crouched_by_us then
            Core.SafeCall(pawn, "UnCrouch", false)
            rec.is_crouched_by_us = false
        end
    end
    rec.stock_brain_paused = false
    Bench.paused_htn_count = math.max(0, Bench.paused_htn_count - 1)
    return true
end

local function ResumeAllStockBrains()
    for _, rec in pairs(State.patched_controllers) do
        if rec and rec.stock_brain_paused then
            ResumeBotStockBrain(rec)
        end
    end
    Bench.paused_htn_count = 0
end

local function ExtractFirstTagName(tagContainer)
    if tagContainer == nil then return nil end
    local arr = SafeGetField(tagContainer, "GameplayTags")
    if arr == nil then return nil end
    local snap = Core.SnapshotTArray(arr)
    for i = 1, #snap do
        local tn = SafeGetField(snap[i], "TagName")
        if tn ~= nil then
            local s = Core.ToLuaString(tn)
            if #s > 0 then return s end
        end
    end
    return nil
end

local function EnsureBotAbilityCache(rec, pawnAddr)
    if not rec or not Core.IsValidObj(rec.ps) then return nil end
    local asc = Core.SafeGet(rec.ps, "AbilitySystemComponent")
    if not Core.IsValidObj(asc) then return nil end

    local ascAddr = Core.GetAddressKey(asc)
    if rec.ab_cache and rec.ab_cache.asc_addr == ascAddr and rec.ab_cache.pawn_addr == pawnAddr then
        return rec.ab_cache
    end

    local cache = {
        asc = asc,
        asc_addr = ascAddr,
        pawn_addr = pawnAddr,
        fire = nil,
        fire_specs = {},
        reload = nil,
        reload_specs = {},
        left_portal = nil,
        right_portal = nil,
        close_portal = nil,
        melee = nil,
        jump = nil,
        slide = nil,
        interact = nil,
        total_specs = 0,
    }

    local actContainer = Core.SafeGet(asc, "ActivatableAbilities")
    local items = actContainer and SafeGetField(actContainer, "Items") or nil
    if items ~= nil then
        local snap = Core.SnapshotTArray(items)
        cache.total_specs = #snap
        for i = 1, #snap do
            local spec = snap[i]
            if spec ~= nil then
                local ab = SafeGetField(spec, "Ability")
                if Core.IsValidObj(ab) then
                    local abCls = GetClassObjSafe(ab)
                    local abClsLow = GetShortClassName(ab):lower()
                    local abFull = Core.GetObjFullName(ab):lower()
                    local handle = SafeGetField(spec, "Handle")
                    local inputId = SafeGetField(spec, "InputID")
                    local srcObj = SafeGetField(spec, "SourceObject")
                    local srcAddr = Core.IsValidObj(srcObj) and Core.GetAddressKey(srcObj) or ""
                    local tagName = ExtractFirstTagName(SafeGetField(spec, "DynamicAbilityTags"))
                        or ExtractFirstTagName(Core.SafeGet(ab, "AbilityTags"))
                    local tagLow = tostring(tagName or ""):lower()

                    local entry = {
                        handle = handle,
                        ability_class = abCls,
                        tag_name = tagName,
                        input_id = type(inputId) == "number" and inputId or -1,
                        source_addr = srcAddr,
                        spec = spec,
                    }

                    -- Zero Core.IsA(string) scans: O(1) class FName + FullName + GameplayTag matching
                    -- Store ALL weapon fire & reload specs (primary + secondary each grant their own spec!)
                    if abClsLow:find("weaponfire", 1, true)
                        or abFull:find("weaponfire", 1, true)
                        or tagLow:find("weaponfire", 1, true)
                        or tagLow:find("weapon.fire", 1, true)
                    then
                        cache.fire_specs[#cache.fire_specs + 1] = entry
                        if not cache.fire then cache.fire = entry end
                    elseif abClsLow:find("reload", 1, true)
                        or abFull:find("reload", 1, true)
                        or tagLow:find("reload", 1, true)
                    then
                        cache.reload_specs[#cache.reload_specs + 1] = entry
                        if not cache.reload then cache.reload = entry end
                    elseif abClsLow:find("closeportal", 1, true) or abFull:find("closeportal", 1, true) then
                        if not cache.close_portal then cache.close_portal = entry end
                    elseif abClsLow:find("fireportal", 1, true) or abFull:find("fireportal", 1, true) then
                        if abFull:find("left", 1, true) or tagLow:find("left", 1, true) then
                            cache.left_portal = entry
                        elseif abFull:find("right", 1, true) or tagLow:find("right", 1, true) then
                            cache.right_portal = entry
                        elseif not cache.left_portal then
                            cache.left_portal = entry
                        elseif not cache.right_portal then
                            cache.right_portal = entry
                        end
                    elseif not cache.melee and (abClsLow:find("melee", 1, true)
                        or abFull:find("melee", 1, true))
                    then
                        cache.melee = entry
                    elseif not cache.jump and (abClsLow:find("jump", 1, true)
                        or abFull:find("jump", 1, true) or tagLow:find("jump", 1, true))
                    then
                        cache.jump = entry
                    elseif not cache.slide and (abClsLow:find("slide", 1, true)
                        or abFull:find("slide", 1, true) or tagLow:find("slide", 1, true))
                    then
                        cache.slide = entry
                    elseif not cache.interact and not abClsLow:find("interacted", 1, true)
                        and (abClsLow:find("interact", 1, true)
                        or abFull:find("ga_interact", 1, true) or tagLow:find("interact", 1, true))
                    then
                        cache.interact = entry
                    end
                end
            end
        end
    end

    if cache.fire ~= nil then
        State.ability_hook_verified = true
    end
    rec.ab_cache = cache
    return cache
end

local function ActivateBotAbility(asc, abEntry, diagLabel)
    if not Core.IsValidObj(asc) or not abEntry then return false end
    -- 1) Primary: TryActivateAbility(Handle) — targets the EXACT spec (fixes primary vs secondary weapon collision!)
    if abEntry.handle ~= nil then
        local ok, activated = Core.SafeCall(asc, "TryActivateAbility", abEntry.handle, true)
        if ok and activated == true then
            if Bench.ab_backend == "none" then Bench.ab_backend = "ByHandle" end
            return true
        end
    end
    -- 2) Secondary: TryActivateAbilityByClass
    if Core.IsValidObj(abEntry.ability_class) then
        local ok, activated = Core.SafeCall(asc, "TryActivateAbilityByClass", abEntry.ability_class, true)
        if ok and activated == true then
            if Bench.ab_backend == "none" then Bench.ab_backend = "ByClass" end
            return true
        end
    end
    -- 3) Tertiary: TryActivateAbilitiesByTag using exact discovered FGameplayTag
    if type(abEntry.tag_name) == "string" and #abEntry.tag_name > 0 then
        local tc = { GameplayTags = { { TagName = CachedFName(abEntry.tag_name) } } }
        local ok, activated = Core.SafeCall(asc, "TryActivateAbilitiesByTag", tc, true)
        if ok and activated == true then
            if Bench.ab_backend == "none" then Bench.ab_backend = "ByTag" end
            return true
        end
    end
    -- 4) Quaternary: PressInputID / AbilityLocalInputPressed if bound InputID >= 0
    if type(abEntry.input_id) == "number" and abEntry.input_id >= 0 then
        local ok = Core.SafeCall(asc, "PressInputID", abEntry.input_id)
        if ok then
            if Bench.ab_backend == "none" then Bench.ab_backend = "PressInputID" end
            return true
        end
        local ok2 = Core.SafeCall(asc, "AbilityLocalInputPressed", abEntry.input_id)
        if ok2 then
            if Bench.ab_backend == "none" then Bench.ab_backend = "LocalInputPressed" end
            return true
        end
    end
    if diagLabel == "Fire" and not State.logged_fire_diag then
        State.logged_fire_diag = true
        Log(string.format("DIAG: First WeaponFire activation returned false (cls=%s, tag=%s, inputId=%s).",
            Core.IsValidObj(abEntry.ability_class) and GetShortClassName(abEntry.ability_class) or "nil",
            tostring(abEntry.tag_name), tostring(abEntry.input_id)))
    end
    return false
end

local function ActivateMultiSpecAbility(asc, specList, activeWeaponAddr, diagLabel)
    if not Core.IsValidObj(asc) or not specList or #specList == 0 then return false, nil end
    -- Prefer spec whose SourceObject matches the currently equipped QuickBar weapon
    if activeWeaponAddr and #activeWeaponAddr > 0 then
        for i = 1, #specList do
            local e = specList[i]
            if e and e.source_addr == activeWeaponAddr then
                if ActivateBotAbility(asc, e, diagLabel) then return true, e end
            end
        end
    end
    -- Otherwise try each spec in order (equipped weapon succeeds while holstered returns false)
    for i = 1, #specList do
        local e = specList[i]
        if e and (not activeWeaponAddr or e.source_addr ~= activeWeaponAddr) then
            if ActivateBotAbility(asc, e, (i == #specList) and diagLabel or nil) then
                return true, e
            end
        end
    end
    return false, nil
end

local function CancelActiveBotFire(botRec, asc)
    if not botRec or not botRec.active_fire_spec then return end
    local spec = botRec.active_fire_spec
    botRec.active_fire_spec = nil
    if not Core.IsValidObj(asc) then return end
    if spec.handle ~= nil then
        Core.SafeCall(asc, "CancelAbilityHandle", spec.handle)
    end
    if type(spec.input_id) == "number" and spec.input_id >= 0 then
        Core.SafeCall(asc, "AbilityLocalInputReleased", spec.input_id)
    end
end

local function IsSlayerOrDeathmatchMode(modeName)
    local low = tostring(modeName or ""):lower()
    if low:find("deathmatch", 1, true) or low:find("ffa", 1, true) or low:find("tdm", 1, true)
        or low:find("slayer", 1, true) or low:find("instagib", 1, true) or low:find("swat", 1, true)
        or low:find("sniper", 1, true) or low:find("fiesta", 1, true) or low:find("takedown", 1, true)
        or low:find("gungame", 1, true) or low:find("gun_game", 1, true) or low:find("brawl", 1, true)
    then
        return true
    end
    return false
end

local function DetectCurrentModeName(gs)
    if not Core.IsValidObj(gs) then return "Unknown" end
    local gv = Core.SafeGet(gs, "GameVariant")
    if Core.IsValidObj(gv) then
        local full = Core.GetObjFullName(gv)
        local tail = full:match("%.([^%.]+)$") or full
        if #tail > 0 then return tail end
    end
    local fullGs = Core.GetObjFullName(gs)
    return fullGs:match("%.([^%.]+)$") or "Arena"
end

local function IsUnsupportedModeForCustomCpp(modeName)
    local low = tostring(modeName or ""):lower()
    if low:find("race", 1, true) then return true, "Race mode is unsupported in custom_cpp" end
    if low:find("tutorial", 1, true) or low:find("ftue", 1, true) then return true, "Tutorial/FTUE mode is unsupported in custom_cpp" end
    if low:find("mapeditor", 1, true) or low:find("lab_edit", 1, true) then return true, "Map Editor mode is unsupported in custom_cpp" end
    return false, ""
end

local function FallbackToHybrid(reason)
    if State.effective_brain_mode ~= "custom_cpp" then return end
    State.effective_brain_mode = "hybrid"
    State.fallback_reason = tostring(reason or "unknown")
    ResumeAllStockBrains()
    SyncDirectorConfigToCpp()
    Log("AUTO-FALLBACK to 'hybrid' for this match: " .. State.fallback_reason)
end

local function ApplyBrainModeTransition(newMode, reason, replyInChat)
    local norm = NormalizeBrainMode(newMode)
    if not norm then
        if replyInChat then NotifyChat("Invalid brain mode. Use: !bots mode custom|hybrid|vanilla") end
        return false
    end

    if norm == "custom_cpp" and not Director.started then
        StartNativeDirector()
        if not Director.started then
            norm = "hybrid"
            State.fallback_reason = "betterbots_director.dll unavailable"
        end
    end

    if norm == "custom_cpp" then
        local unsupported, why = IsUnsupportedModeForCustomCpp(State.active_mode_name)
        if unsupported and (Config.custom_cpp == nil or Config.custom_cpp.auto_fallback_to_hybrid ~= false) then
            norm = "hybrid"
            State.fallback_reason = why
            Log("Mode check blocked custom_cpp -> falling back to hybrid (" .. why .. ").")
        else
            State.fallback_reason = ""
        end
    else
        State.fallback_reason = ""
    end

    local prev = State.effective_brain_mode
    State.effective_brain_mode = norm
    State.ability_check_started_at = os.clock()
    State.first_live_bot_pawn_at = 0.0

    if prev == "custom_cpp" and norm ~= "custom_cpp" then
        ResumeAllStockBrains()
    elseif norm == "custom_cpp" then
        for _, rec in pairs(State.patched_controllers) do
            if rec and Core.IsValidObj(rec.ctrl) then
                PauseBotStockBrain(rec)
            end
        end
    end

    ResetBenchCounters()
    SyncDirectorConfigToCpp()
    if EnsureTickLoop then EnsureTickLoop() end

    local msg = string.format("Brain mode switched: %s -> %s (%s)%s",
        tostring(prev), tostring(norm), tostring(reason),
        #State.fallback_reason > 0 and (" [fallback: " .. State.fallback_reason .. "]") or "")
    if replyInChat then NotifyChat(msg) else Log(msg) end
    return true
end

--------------------------------------------------------------------------------
-- 6. Precomputed Map-Portal-Graph & Live Objectives Discovery
--------------------------------------------------------------------------------

local function ResetDirectorMatchState()
    Director.map_loaded = false
    Director.map_source = "NONE"
    Director.map_load_ms = 0.0
    Director.map_wall_count = 0
    Director.map_resolved_walls = 0
    Director.map_peek_count = 0
    Director.map_obj_count = 0
    Director.map_escape_count = 0
    Director.walls_by_id = {}
    Director.wall_id_by_addr = {}
    Director.live_objectives = {}
    Director.live_item_pads = {}
    Director.live_item_pads_next_poll = 0.0
    Director.live_portal_count = 0
    Director.last_live_portals = nil
    Director.pending_los = {}
    Director.pending_deaths = {}
    Director.last_orders_seq = 0
    Director.hot_bots = 0
    Director.warm_bots = 0
    Director.cold_bots = 0
    Director.last_compute_us = 0.0
end

local function ScanLiveObjectivesOnce(gsAddr)
    if State.objectives_scanned_for_gs == gsAddr then return end
    State.objectives_scanned_for_gs = gsAddr
    Director.live_objectives = {}

    local seen = {}
    local okAll, objs = pcall(FindAllOf, "GF1047ObjectiveBase")
    if okAll and type(objs) == "table" then
        for i = 1, #objs do
            local ob = objs[i]
            if Core.IsValidObj(ob) and not Core.IsCDO(ob) then
                local clsName = GetShortClassName(ob):lower()
                -- Filter out Race checkpoints in Arena modes so bots only play active combat objectives
                if not clsName:find("race", 1, true) then
                    local addr = Core.GetAddressKey(ob)
                    if not seen[addr] then
                        seen[addr] = true
                        Director.live_objectives[#Director.live_objectives + 1] = {
                            obj = ob,
                            label = GetShortClassName(ob),
                        }
                    end
                end
            end
        end
    end
    DebugLog(string.format("Cached %d live combat objective actor(s) for match.", #Director.live_objectives))
end

local function ScanLiveItemPadsOnce(gsAddr)
    if State.item_pads_scanned_for_gs == gsAddr then return end
    State.item_pads_scanned_for_gs = gsAddr
    Director.live_item_pads = {}

    local seen = {}
    local okAll, pads = pcall(FindAllOf, "GF1047ItemPad")
    if okAll and type(pads) == "table" then
        for i = 1, #pads do
            local pad = pads[i]
            if Core.IsValidObj(pad) and not Core.IsCDO(pad) then
                local addr = Core.GetAddressKey(pad)
                if not seen[addr] then
                    seen[addr] = true
                    local okLoc, loc = Core.SafeCall(pad, "K2_GetActorLocation")
                    if okLoc and loc ~= nil then
                        local px, py, pz = ReadVec3XYZ(loc, 0.0, 0.0, 0.0)
                        local isPower = (Core.SafeGet(pad, "bUsePowerWeaponIndicator") == true)
                        Director.live_item_pads[#Director.live_item_pads + 1] = {
                            obj = pad,
                            x = px, y = py, z = pz,
                            is_power = isPower,
                        }
                    end
                end
            end
        end
    end
    DebugLog(string.format("Cached %d live ItemPad(s) for match (weapon pickups).", #Director.live_item_pads))
end

local function ScanCurrentMapPortalGraph(mapKey, rawMapPath)
    local t0 = os.clock()
    local lines = { "MAP|" .. tostring(mapKey) .. "|" .. tostring(rawMapPath or "") }

    local seenWalls = {}
    local wallCount = 0
    Director.walls_by_id = {}

    local wallClasses = { "GF1047PortalWall", "GF1047PortalWall_Circular", "GF1047PortalWall_Cube" }
    for cIdx = 1, #wallClasses do
        local okAll, objs = pcall(FindAllOf, wallClasses[cIdx])
        if okAll and type(objs) == "table" then
            for i = 1, #objs do
                local w = objs[i]
                if Core.IsValidObj(w) and not Core.IsCDO(w) then
                    local addr = Core.GetAddressKey(w)
                    if not seenWalls[addr] then
                        seenWalls[addr] = true
                        local okLoc, loc = Core.SafeCall(w, "K2_GetActorLocation")
                        if okLoc and loc ~= nil then
                            local px, py, pz = ReadVec3XYZ(loc, 0.0, 0.0, 0.0)
                            local okFwd, fwd = Core.SafeCall(w, "GetActorForwardVector")
                            local nx, ny, nz = ReadVec3XYZ(okFwd and fwd or nil, 1.0, 0.0, 0.0)
                            local ex, ey, ez = 100.0, 100.0, 120.0
                            local ds = IsTruthyFlag(Core.SafeGet(w, "bIsDoubleSided")) and 1 or 0
                            local ln = IsTruthyFlag(Core.SafeGet(w, "bLaunchPortalWall")) and 1 or 0
                            local rawValidAI = Core.SafeGet(w, "bValidForAI")
                            local validAI = (rawValidAI == false or rawValidAI == 0) and 0 or 1
                            local objPath = ExtractObjectPathFromFullName(Core.GetObjFullName(w)):gsub("|", "_")

                            local wid = wallCount
                            wallCount = wallCount + 1
                            Director.walls_by_id[wid] = {
                                obj = w, path = objPath,
                                x = px, y = py, z = pz, nx = nx, ny = ny, nz = nz,
                            }
                            Director.wall_id_by_addr[addr] = wid
                            lines[#lines + 1] = string.format(
                                "W|%d|%s|%.1f|%.1f|%.1f|%.4f|%.4f|%.4f|%.1f|%.1f|%.1f|%d|%d|%d",
                                wid, objPath, px, py, pz, nx, ny, nz, ex, ey, ez, ds, ln, validAI
                            )
                        end
                    end
                end
            end
        end
    end

    local seenSpawns = {}
    local spawnCount = 0
    local spawnClasses = { "GF1047PlayerStart", "PlayerStart" }
    for cIdx = 1, #spawnClasses do
        local okAll, objs = pcall(FindAllOf, spawnClasses[cIdx])
        if okAll and type(objs) == "table" then
            for i = 1, #objs do
                local sp = objs[i]
                if Core.IsValidObj(sp) and not Core.IsCDO(sp) then
                    local addr = Core.GetAddressKey(sp)
                    if not seenSpawns[addr] then
                        seenSpawns[addr] = true
                        local okLoc, loc = Core.SafeCall(sp, "K2_GetActorLocation")
                        if okLoc and loc ~= nil then
                            local px, py, pz = ReadVec3XYZ(loc, 0.0, 0.0, 0.0)
                            local teamVal = Core.SafeGet(sp, "SpawnTeam")
                            if type(teamVal) ~= "number" then
                                teamVal = tonumber(SafeGetField(Core.SafeGet(sp, "Team"), "TeamID")) or -1
                            end
                            spawnCount = spawnCount + 1
                            lines[#lines + 1] = string.format("S|%.1f|%.1f|%.1f|%d", px, py, pz, math.floor(teamVal))
                        end
                    end
                end
            end
        end
    end

    local seenObjs = {}
    local objCount = 0
    Director.live_objectives = {}
    State.objectives_scanned_for_gs = State.active_gs_addr
    local objClasses = { "GF1047ObjectiveBase", "AIF1047BotPointOfInterest" }
    for cIdx = 1, #objClasses do
        local okAll, objs = pcall(FindAllOf, objClasses[cIdx])
        if okAll and type(objs) == "table" then
            for i = 1, #objs do
                local ob = objs[i]
                if Core.IsValidObj(ob) and not Core.IsCDO(ob) then
                    local lbl = GetShortClassName(ob):gsub("|", "_")
                    if not lbl:lower():find("race", 1, true) then
                        local addr = Core.GetAddressKey(ob)
                        if not seenObjs[addr] then
                            seenObjs[addr] = true
                            local okLoc, loc = Core.SafeCall(ob, "K2_GetActorLocation")
                            if okLoc and loc ~= nil then
                                local px, py, pz = ReadVec3XYZ(loc, 0.0, 0.0, 0.0)
                                objCount = objCount + 1
                                Director.live_objectives[#Director.live_objectives + 1] = { obj = ob, label = lbl }
                                lines[#lines + 1] = string.format("O|%.1f|%.1f|%.1f|%s", px, py, pz, lbl)
                            end
                        end
                    end
                end
            end
        end
    end

    local scanMs = (os.clock() - t0) * 1000.0
    if State.active_gs_addr ~= "" then
        ScanLiveItemPadsOnce(State.active_gs_addr)
    end
    Core.WriteFile(MAP_RAW_PATH, table.concat(lines, "\n") .. "\n")
    Core.WriteFile(MAP_REQ_PATH, "BUILD|" .. tostring(mapKey) .. "\n")
    if Director.fn_notify_map then pcall(Director.fn_notify_map) end

    Log(string.format("One-time map scan '%s' finished in %.1fms (walls=%d, spawns=%d, objectives=%d).",
        tostring(mapKey), scanMs, wallCount, spawnCount, objCount))
    return wallCount, spawnCount, objCount
end

local function RequestLoadMapGraph(mapKey)
    if not Director.started or Config.portal_graph_enabled == false then return end
    Core.WriteFile(MAP_REQ_PATH, "LOAD|" .. tostring(mapKey) .. "\n")
    if Director.fn_notify_map then pcall(Director.fn_notify_map) end
end

local function ResolveCachedWallObjectsOnce(tag)
    local t0 = os.clock()
    local liveWallsByPath = {}
    local liveWallsList = {}
    local seenAddr = {}
    local wallClasses = { "GF1047PortalWall", "GF1047PortalWall_Circular", "GF1047PortalWall_Cube" }
    for cIdx = 1, #wallClasses do
        local okAll, objs = pcall(FindAllOf, wallClasses[cIdx])
        if okAll and type(objs) == "table" then
            for i = 1, #objs do
                local w = objs[i]
                if Core.IsValidObj(w) and not Core.IsCDO(w) then
                    local addr = Core.GetAddressKey(w)
                    if not seenAddr[addr] then
                        seenAddr[addr] = true
                        local pStr = ExtractObjectPathFromFullName(Core.GetObjFullName(w)):gsub("|", "_")
                        liveWallsByPath[pStr] = w
                        local okL, loc = Core.SafeCall(w, "K2_GetActorLocation")
                        if okL and loc ~= nil then
                            local wx, wy, wz = ReadVec3XYZ(loc, 0.0, 0.0, 0.0)
                            liveWallsList[#liveWallsList + 1] = { obj = w, x = wx, y = wy, z = wz }
                        end
                    end
                end
            end
        end
    end

    local resolved = 0
    Director.wall_id_by_addr = {}
    for wid, rec in pairs(Director.walls_by_id) do
        if rec then
            local wallObj = Core.IsValidObj(rec.obj) and rec.obj or nil
            if not wallObj and type(rec.path) == "string" and #rec.path > 0 then
                wallObj = liveWallsByPath[rec.path]
            end
            -- Spatial fallback (< 75 UU) in case UE5 streamed sublevel renamed actor suffix!
            if not wallObj and #liveWallsList > 0 then
                local bestObj, bestD2 = nil, 5625.0
                for i = 1, #liveWallsList do
                    local lw = liveWallsList[i]
                    local dx, dy, dz = lw.x - rec.x, lw.y - rec.y, lw.z - rec.z
                    local d2 = dx * dx + dy * dy + dz * dz
                    if d2 < bestD2 then bestD2 = d2; bestObj = lw.obj end
                end
                wallObj = bestObj
            end
            if Core.IsValidObj(wallObj) then
                rec.obj = wallObj
                Director.wall_id_by_addr[Core.GetAddressKey(wallObj)] = wid
                resolved = resolved + 1
            end
        end
    end
    Director.map_resolved_walls = resolved
    local ms = (os.clock() - t0) * 1000.0
    if tag then
        Log(string.format("Resolved %d/%d cached PortalWall UObjects (%s, liveWalls=%d, %.1fms).",
            resolved, Director.map_wall_count, tostring(tag), #liveWallsList, ms))
    end
    return resolved, ms, #liveWallsList
end

local function HandleMapReadyFromCpp()
    local text = Core.ReadFile(MAP_READY_PATH)
    if type(text) ~= "string" or #text == 0 then return end

    local firstLine = text:match("^([^\r\n]+)") or ""
    local head = SplitPipeFast(Core.Trim(firstLine), _reuseSplit)
    if head[1] == "MISS" then
        local missMap = head[2] or State.active_map_key
        if missMap == State.active_map_key and #missMap > 0 then
            ScanCurrentMapPortalGraph(State.active_map_key, State.active_map_raw_path)
        end
        return
    end
    if head[1] ~= "META" then return end

    local mapName = head[2] or State.active_map_key
    local source = head[3] or "CACHE"
    local wallCnt = tonumber(head[4]) or 0
    local peekCnt = tonumber(head[5]) or 0
    local objCnt = tonumber(head[6]) or 0
    local escCnt = tonumber(head[7]) or 0
    local loadMs = tonumber(head[8]) or 0.0

    for line in text:gmatch("[^\r\n]+") do
        if line:sub(1, 2) == "W|" then
            local p = SplitPipeFast(line, _reuseSplit)
            if #p >= 9 then
                local wid = tonumber(p[2])
                local objPath = p[3]
                local wx, wy, wz = tonumber(p[4]) or 0.0, tonumber(p[5]) or 0.0, tonumber(p[6]) or 0.0
                local nx, ny, nz = tonumber(p[7]) or 1.0, tonumber(p[8]) or 0.0, tonumber(p[9]) or 0.0
                if wid ~= nil then
                    local existing = Director.walls_by_id[wid]
                    local wallObj = (existing and Core.IsValidObj(existing.obj)) and existing.obj or nil
                    Director.walls_by_id[wid] = {
                        obj = wallObj, path = objPath,
                        x = wx, y = wy, z = wz, nx = nx, ny = ny, nz = nz,
                    }
                end
            end
        end
    end

    Director.map_loaded = (wallCnt > 0)
    Director.map_source = source
    Director.map_load_ms = loadMs
    Director.map_wall_count = wallCnt
    Director.map_peek_count = peekCnt
    Director.map_obj_count = objCnt
    Director.map_escape_count = escCnt

    local resolved, resolveMs = 0, 0.0
    if source == "CACHE" then
        resolved, resolveMs = ResolveCachedWallObjectsOnce(nil)
    else
        for _, rec in pairs(Director.walls_by_id) do
            if rec and Core.IsValidObj(rec.obj) then resolved = resolved + 1 end
        end
        Director.map_resolved_walls = resolved
    end

    -- Ensure live objectives & item pads are cached once on cache-hit matches
    if source == "CACHE" and State.active_gs_addr ~= "" then
        if not State.is_slayer_mode then
            ScanLiveObjectivesOnce(State.active_gs_addr)
        end
        ScanLiveItemPadsOnce(State.active_gs_addr)
    end

    Log(string.format("Map-Portal-Graph '%s' READY [%s]: %d walls (%d resolved in %.2fms | C++ %.2fms | %d live objs | slayer=%s).",
        mapName, source, wallCnt, resolved, resolveMs, loadMs, #Director.live_objectives, tostring(State.is_slayer_mode)))
end

--------------------------------------------------------------------------------
-- 7. Stage 1 Subsystem, GameOptions & Blackboard Unlockers
--------------------------------------------------------------------------------

local function GetWorldSubsystemO1(world, classPath, cacheKey)
    if not Core.IsValidObj(world) then return nil end
    if not Core.IsValidObj(State.sub_lib) then
        State.sub_lib = StaticFindSafe("/Script/Engine.Default__SubsystemBlueprintLibrary")
    end
    if not Core.IsValidObj(State[cacheKey]) then
        State[cacheKey] = StaticFindSafe(classPath)
    end
    if Core.IsValidObj(State.sub_lib) and Core.IsValidObj(State[cacheKey]) then
        local ok, sub = Core.SafeCall(State.sub_lib, "GetWorldSubsystem", world, State[cacheKey])
        if ok and Core.IsValidObj(sub) and not Core.IsCDO(sub) then return sub end
    end
    return nil
end

local function ResolveAISubsystem(world, allowOneShotScan)
    if Core.IsValidObj(State.ai_subsystem) then return State.ai_subsystem end
    local sub = GetWorldSubsystemO1(world, "/Script/AIFramework1047.AIF1047AISubsystem", "ai_sub_class")
    if Core.IsValidObj(sub) then State.ai_subsystem = sub; return sub end
    if not allowOneShotScan then return nil end
    if State.active_gs_addr ~= "" and State.ai_sub_scanned_for_gs == State.active_gs_addr then return nil end
    State.ai_sub_scanned_for_gs = State.active_gs_addr
    local found = Core.FindFirstNonDefaultOf("AIF1047AISubsystem")
    if Core.IsValidObj(found) then State.ai_subsystem = found; return found end
    return nil
end

local function GetPortalOptionsCDO()
    if Core.IsValidObj(State.portal_opts_cdo) then return State.portal_opts_cdo end
    local cdo = StaticFindSafe("/Script/AIFramework1047.Default__AIF1047GameOptions_PortalOptions")
    if Core.IsValidObj(cdo) then State.portal_opts_cdo = cdo; return cdo end
    return nil
end

local function AddUniqueObj(list, seen, obj, allowCdo)
    if not Core.IsValidObj(obj) then return end
    if not allowCdo and Core.IsCDO(obj) then return end
    local addr = Core.GetAddressKey(obj)
    if not seen[addr] then seen[addr] = true; list[#list + 1] = obj end
end

local function CollectMatchAIGameOptions(gs, allowOneShotScan)
    local res = { portal = {}, htn_perf = {}, ftue = {}, bot_spawning = {}, adaptive = {}, map_settings = {} }
    local seenP, seenH, seenF, seenS, seenA, seenM = {}, {}, {}, {}, {}, {}

    if Core.IsValidObj(gs) then
        local container = Core.SafeGet(gs, "OptionContainer")
        if Core.IsValidObj(container) then
            local optsArr = Core.SafeGet(container, "Options")
            if optsArr then
                local snap = Core.SnapshotTArray(optsArr)
                for i = 1, #snap do
                    local opt = snap[i]
                    if Core.IsValidObj(opt) and not Core.IsCDO(opt) then
                        local clsLow = GetShortClassName(opt):lower()
                        if clsLow:find("portaloptions", 1, true) then
                            AddUniqueObj(res.portal, seenP, opt, false)
                        elseif clsLow:find("htnperformanceoptions", 1, true) then
                            AddUniqueObj(res.htn_perf, seenH, opt, false)
                        elseif clsLow:find("botcoachingftue", 1, true) then
                            AddUniqueObj(res.ftue, seenF, opt, false)
                        elseif clsLow:find("botspawning", 1, true) then
                            AddUniqueObj(res.bot_spawning, seenS, opt, false)
                            local ad = Core.SafeGet(opt, "AdaptiveDifficulty")
                            if Core.IsValidObj(ad) then AddUniqueObj(res.adaptive, seenA, ad, false) end
                        end
                    end
                end
            end
        end
    end

    if allowOneShotScan then
        local scanSpecs = {
            { cls = "AIF1047GameOptions_PortalOptions",         dst = res.portal,       seen = seenP },
            { cls = "AIF1047GameOptions_HTNPerformanceOptions", dst = res.htn_perf,     seen = seenH },
            { cls = "AIF1047GameOptions_BotCoachingFTUE",       dst = res.ftue,         seen = seenF },
            { cls = "AIF1047GameOptions_BotSpawning",           dst = res.bot_spawning, seen = seenS },
            { cls = "AIF1047BotAdaptiveDifficultyOptions",      dst = res.adaptive,     seen = seenA },
            { cls = "AIF1047MapSettings",                       dst = res.map_settings, seen = seenM },
        }
        for i = 1, #scanSpecs do
            local spec = scanSpecs[i]
            local okAll, objs = pcall(FindAllOf, spec.cls)
            if okAll and type(objs) == "table" then
                for j = 1, #objs do
                    local obj = objs[j]
                    if Core.IsValidObj(obj) and not Core.IsCDO(obj) then
                        AddUniqueObj(spec.dst, spec.seen, obj, false)
                        if spec.cls == "AIF1047GameOptions_BotSpawning" then
                            local ad = Core.SafeGet(obj, "AdaptiveDifficulty")
                            if Core.IsValidObj(ad) then AddUniqueObj(res.adaptive, seenA, ad, false) end
                        end
                    end
                end
            end
        end
    end

    if Config.portal_options and Config.portal_options.unlock_cdo_default ~= false then
        local pCdo = GetPortalOptionsCDO()
        if Core.IsValidObj(pCdo) then AddUniqueObj(res.portal, seenP, pCdo, true) end
    end
    return res
end

-- Pure O(1) AIController check (ZERO GUObjectArray scan unlike UObject:IsA(string)!)
-- Works for native AAIF1047AIController AND any Blueprint subclass (e.g. BP_BotController_C).
local function IsAIControllerFast(obj, isBotHint)
    if not Core.IsValidObj(obj) or Core.IsCDO(obj) then return false end
    local cls = GetShortClassName(obj)
    local clsLow = cls:lower()
    -- Never treat a human PlayerController as an AIController
    if clsLow:find("playercontroller", 1, true) then return false end
    if cls == "AIF1047AIController" or cls == "AIController"
        or clsLow:find("aicontroller", 1, true)
        or clsLow:find("botcontroller", 1, true)
        or clsLow:find("aif1047", 1, true)
        or clsLow:find("bot", 1, true)
    then
        return true
    end
    -- Guaranteed UE5 O(1) property check: all AAIController subclasses have BrainComponent / Blackboard / PathFollowingComponent
    if Core.IsValidObj(Core.SafeGet(obj, "BrainComponent"))
        or Core.IsValidObj(Core.SafeGet(obj, "Blackboard"))
        or Core.IsValidObj(Core.SafeGet(obj, "PathFollowingComponent"))
    then
        return true
    end
    if isBotHint and clsLow:find("controller", 1, true) then
        return true
    end
    return false
end

local function GetBotControllerFromPSFast(ps, isBotHint)
    if not Core.IsValidObj(ps) then return nil end
    local okO, owner = Core.SafeCall(ps, "GetOwner")
    if okO and IsAIControllerFast(owner, isBotHint) then
        return owner
    end
    local pawn = Core.SafeGet(ps, "PawnPrivate")
    if Core.IsValidObj(pawn) then
        local ctrl = Core.SafeGet(pawn, "Controller")
        if IsAIControllerFast(ctrl, isBotHint) then
            return ctrl
        end
    end
    return nil
end

-- Per-match O(1) PlayerState cache: resolves CDO, bot status, AIController, HealthAttributeSet & TeamID ONCE per PS
local function ResolvePlayerStateInfoO1(ps, nowClock)
    local psAddr = Core.GetAddressKey(ps)
    local info = State.ps_cache[psAddr]
    if info then
        if info.is_cdo then return nil end
        if info.is_bot and not Core.IsValidObj(info.ctrl) then
            if (nowClock or 0.0) >= (info.next_ctrl_retry or 0.0) then
                info.next_ctrl_retry = (nowClock or 0.0) + 0.5
                local ctrl = GetBotControllerFromPSFast(ps, true)
                if Core.IsValidObj(ctrl) then
                    info.ctrl = ctrl
                    info.ctrl_addr = Core.GetAddressKey(ctrl)
                    if not State.logged_bot_ctrl_cls then
                        State.logged_bot_ctrl_cls = true
                        Log("Discovered bot AIController class: " .. GetShortClassName(ctrl))
                    end
                end
            end
        end
        -- Lazily refresh default placeholder bot names once BotChatter renames them
        if info.is_bot and (nowClock or 0.0) >= (info.next_name_refresh or 0.0) then
            local curN = info.name or ""
            if #curN == 0 or curN == "Player 0" or curN:sub(1, 4) == "Ace " then
                info.next_name_refresh = (nowClock or 0.0) + 3.0
                local fresh = Core.GetPlayerNameSafe(ps)
                if fresh and #fresh > 0 and fresh ~= curN then
                    info.name = fresh
                    local rec = info.ctrl_addr and State.patched_controllers[info.ctrl_addr] or nil
                    if rec then rec.name = fresh end
                end
            else
                info.next_name_refresh = (nowClock or 0.0) + 60.0
            end
        end
        return info
    end

    -- Check Core.IsCDO ONLY once on ps_cache miss (avoids ~384 GetFullName calls/s!)
    if Core.IsCDO(ps) then
        State.ps_cache[psAddr] = { is_cdo = true }
        return nil
    end

    local isBotFlag = IsTruthyFlag(Core.SafeGet(ps, "bIsABot"))
    local ctrl = GetBotControllerFromPSFast(ps, isBotFlag)
    local isBot = isBotFlag or Core.IsValidObj(ctrl)
    local name = Core.GetPlayerNameSafe(ps)
    if Core.IsValidObj(ctrl) and not State.logged_bot_ctrl_cls then
        State.logged_bot_ctrl_cls = true
        Log("Discovered bot AIController class: " .. GetShortClassName(ctrl))
    end
    info = {
        ps = ps,
        ps_addr = psAddr,
        is_cdo = false,
        is_bot = isBot,
        ctrl = ctrl,
        ctrl_addr = Core.IsValidObj(ctrl) and Core.GetAddressKey(ctrl) or nil,
        name = name,
        next_ctrl_retry = (nowClock or 0.0) + 0.5,
        health_set = nil,
        team_id = nil,
        team_refresh_at = 0.0,
    }
    State.ps_cache[psAddr] = info
    return info
end

local function GetOrBuildBlackboardSchema(bbComp)
    if not Core.IsValidObj(bbComp) then return nil end
    local asset = Core.SafeGet(bbComp, "BlackboardAsset")
    if not Core.IsValidObj(asset) then asset = Core.SafeGet(bbComp, "DefaultBlackboardAsset") end
    if not Core.IsValidObj(asset) then return nil end

    local assetAddr = Core.GetAddressKey(asset)
    local cached = State.bb_schemas[assetAddr]
    if cached then return cached end

    local schema = { asset_name = Core.GetObjFullName(asset), keys = {}, ordered = {}, combat_move_key = nil, interact_fnames = {} }
    local cur, depth, visited = asset, 0, {}
    while Core.IsValidObj(cur) and depth < 8 do
        depth = depth + 1
        local cAddr = Core.GetAddressKey(cur)
        if visited[cAddr] then break end
        visited[cAddr] = true
        local keysArr = Core.SafeGet(cur, "Keys")
        if keysArr then
            local snap = Core.SnapshotTArray(keysArr)
            for i = 1, #snap do
                local entry = snap[i]
                if entry ~= nil then
                    local keyName = Core.ToLuaString(SafeGetField(entry, "EntryName"))
                    if #keyName > 0 and not schema.keys[keyName] then
                        local ktObj = SafeGetField(entry, "KeyType")
                        local shortType = (Core.IsValidObj(ktObj) and GetShortClassName(ktObj) or "Unknown"):gsub("^BlackboardKeyType_", "")
                        schema.keys[keyName] = shortType
                        schema.ordered[#schema.ordered + 1] = { name = keyName, type = shortType }
                        if not schema.combat_move_key and shortType == "Enum" and keyName:lower():find("combatmovementstrategy", 1, true) then
                            schema.combat_move_key = keyName
                        end
                    end
                end
            end
        end
        local parent = Core.SafeGet(cur, "Parent")
        if Core.IsValidObj(parent) then cur = parent else break end
    end
    for _, ik in ipairs({ "InteractionActor", "InteractionObject", "CurrentInteractionActor" }) do
        if schema.keys[ik] == "Object" then
            schema.interact_fnames[#schema.interact_fnames + 1] = CachedFName(ik)
        end
    end
    State.bb_schemas[assetAddr] = schema
    return schema
end

local function GetBotBlackboardAndSchema(botRec, ctrl)
    if botRec and Core.IsValidObj(botRec.bb) and botRec.bb_schema ~= nil then
        return botRec.bb, botRec.bb_schema
    end
    if not Core.IsValidObj(ctrl) then return nil, nil end
    local bb = Core.SafeGet(ctrl, "Blackboard")
    if not Core.IsValidObj(bb) then return nil, nil end
    local schema = GetOrBuildBlackboardSchema(bb)
    if not schema then return nil, nil end
    if botRec then
        botRec.bb = bb
        botRec.bb_schema = schema
    end
    return bb, schema
end

local function ReadBlackboardKeyFormatted(bbComp, keyName, keyType)
    local fn = CachedFName(keyName)
    if keyType == "Bool" then
        local ok, v = Core.SafeCall(bbComp, "GetValueAsBool", fn); return ok and tostring(v) or "<err>"
    elseif keyType == "Enum" then
        local ok, v = Core.SafeCall(bbComp, "GetValueAsEnum", fn)
        if not ok then return "<err>" end
        local low = keyName:lower()
        if low:find("combatmovementstrategy", 1, true) then return string.format("%s (%s)", tostring(v), COMBAT_MOVEMENT_STRATEGY_NAMES[v] or "?") end
        if low == "role" or low == "combatrole" then return string.format("%s (%s)", tostring(v), COMBAT_ROLE_NAMES[v] or "?") end
        return tostring(v)
    elseif keyType == "Float" then
        local ok, v = Core.SafeCall(bbComp, "GetValueAsFloat", fn)
        return (ok and type(v) == "number") and string.format("%.2f", v) or tostring(v)
    elseif keyType == "Int" then
        local ok, v = Core.SafeCall(bbComp, "GetValueAsInt", fn); return ok and tostring(v) or "<err>"
    elseif keyType == "Object" then
        local ok, v = Core.SafeCall(bbComp, "GetValueAsObject", fn)
        return ok and (Core.IsValidObj(v) and GetShortClassName(v) or "nil") or "<err>"
    elseif keyType == "Vector" then
        local ok, v = Core.SafeCall(bbComp, "GetValueAsVector", fn); return ok and FormatVec3(v) or "<err>"
    end
    return "<type:" .. tostring(keyType) .. ">"
end

local function UnlockPortalOptions(portalList, mapSettingsList)
    local cfg = Config.portal_options
    if type(cfg) ~= "table" or cfg.enabled == false then return 0 end
    local count = 0
    for i = 1, #portalList do
        local opt = portalList[i]
        if Core.IsValidObj(opt) then
            local addr = Core.GetAddressKey(opt)
            if not State.orig_portal_opts[addr] then
                State.orig_portal_opts[addr] = {
                    obj = opt,
                    bAllowPortalActions = Core.SafeGet(opt, "bAllowPortalActions"),
                    bAllowCombatPortalActions = Core.SafeGet(opt, "bAllowCombatPortalActions"),
                    MinRoundDuration = Core.SafeGet(opt, "MinRoundDuration"),
                    MinPawnLifetime = Core.SafeGet(opt, "MinPawnLifetime"),
                }
            end
            if cfg.allow_portal_actions ~= nil then Core.SafeSet(opt, "bAllowPortalActions", cfg.allow_portal_actions == true) end
            if cfg.allow_combat_portal_actions ~= nil then Core.SafeSet(opt, "bAllowCombatPortalActions", cfg.allow_combat_portal_actions == true) end
            if type(cfg.min_round_duration) == "number" then Core.SafeSet(opt, "MinRoundDuration", cfg.min_round_duration) end
            if type(cfg.min_pawn_lifetime) == "number" then Core.SafeSet(opt, "MinPawnLifetime", cfg.min_pawn_lifetime) end
            count = count + 1
        end
    end
    if cfg.skip_map_min_round_duration_timeout ~= false then
        for i = 1, #mapSettingsList do
            local ms = mapSettingsList[i]
            if Core.IsValidObj(ms) then
                local settings = Core.SafeGet(ms, "Settings")
                if settings ~= nil then
                    local addr = Core.GetAddressKey(ms)
                    if not State.orig_map_settings[addr] then
                        State.orig_map_settings[addr] = { obj = ms, bSkip = SafeGetField(settings, "bSkipMinRoundDurationPortalAllowanceTimeout") }
                    end
                    SafeSetField(settings, "bSkipMinRoundDurationPortalAllowanceTimeout", true)
                end
            end
        end
    end
    return count
end

local function UnlockBotCoachingFTUE(ftueList)
    local cfg = Config.bot_coaching_ftue
    if type(cfg) ~= "table" or cfg.enabled == false then return 0 end
    local count = 0
    for i = 1, #ftueList do
        local opt = ftueList[i]
        if Core.IsValidObj(opt) then
            local addr = Core.GetAddressKey(opt)
            if not State.orig_ftue_opts[addr] then
                State.orig_ftue_opts[addr] = {
                    obj = opt,
                    bEnabled = Core.SafeGet(opt, "bEnabled"),
                    bAllowPowerWeapons = Core.SafeGet(opt, "bAllowPowerWeapons"),
                    bInvalidateHills = Core.SafeGet(opt, "bInvalidateGoalLocationsOnHillsDuringHillEvasion"),
                }
            end
            if cfg.disable_ftue == true then Core.SafeSet(opt, "bEnabled", false) end
            if cfg.allow_power_weapons == true then Core.SafeSet(opt, "bAllowPowerWeapons", true) end
            if cfg.disable_hill_evasion_invalidation == true then Core.SafeSet(opt, "bInvalidateGoalLocationsOnHillsDuringHillEvasion", false) end
            count = count + 1
        end
    end
    return count
end

local function UnlockAdaptiveDifficulty(adaptiveList)
    local cfg = Config.adaptive_difficulty
    if type(cfg) ~= "table" or cfg.enabled == false then return 0 end
    if tostring(cfg.mode or "push_to_max"):lower() == "vanilla" then return 0 end
    local preset = GetActiveSkillPreset()
    local minD = preset.min_diff or tonumber(cfg.min_difficulty) or 0.96
    local maxD = math.max(minD, preset.max_diff or tonumber(cfg.max_difficulty) or 1.0)
    local flatBoost = preset.flat_boost or 1.0
    local count = 0
    for i = 1, #adaptiveList do
        local ad = adaptiveList[i]
        if Core.IsValidObj(ad) then
            local addr = Core.GetAddressKey(ad)
            local diffRange = Core.SafeGet(ad, "DifficultyRange")
            local matchScore = Core.SafeGet(ad, "MatchScore")
            local flatAdj = Core.SafeGet(ad, "FlatAdjustment")
            local msHuman = SafeGetField(matchScore, "HumanTeamBots")
            local msNonHuman = SafeGetField(matchScore, "NonHumanTeamBots")
            local faHuman = SafeGetField(flatAdj, "HumanTeamBots")
            local faNonHuman = SafeGetField(flatAdj, "NonHumanTeamBots")
            if not State.orig_adaptive_opts[addr] then
                State.orig_adaptive_opts[addr] = {
                    obj = ad, Strategy = Core.SafeGet(ad, "Strategy"),
                    InitByEnemySkill = Core.SafeGet(ad, "bInitialiseDifficultyByEnemySkill"),
                    UpdateInterval = Core.SafeGet(ad, "UpdateInterval"),
                    TimeBeforeStart = Core.SafeGet(ad, "TimeBeforeStartingAdaptiveDifficulty"),
                    OnlyTickOnKD = Core.SafeGet(ad, "bOnlyTickOnKillDeathSpreadChange"),
                    UpwardMult = Core.SafeGet(ad, "KillDeathRatioUpwardStepMultiplier"),
                    DownwardMult = Core.SafeGet(ad, "KillDeathRatioDownwardStepMultiplier"),
                    DiffX = SafeGetField(diffRange, "X"), DiffY = SafeGetField(diffRange, "Y"),
                    MatchAdjust = SafeGetField(matchScore, "bAdjustDifficultyByMatchScore"),
                    HumanAllow = SafeGetField(msHuman, "bAllowAdjustment"),
                    NonHumanAllow = SafeGetField(msNonHuman, "bAllowAdjustment"),
                    FlatApply = SafeGetField(flatAdj, "bApplyFlatDifficultyAdjustment"),
                }
            end
            -- CRITICAL: Keep Strategy ACTIVE (1 = K/D) so UE5's AdaptiveDifficulty ticks immediately and
            -- clamps/pushes EVERY live bot's CurrentDifficulty straight up into [minD, maxD] (0.96-1.00),
            -- while DownwardStepMultiplier=0 prevents bots from EVER getting nerfed!
            local origStrat = State.orig_adaptive_opts[addr].Strategy
            if cfg.disable_strategy == true then
                Core.SafeSet(ad, "Strategy", 0)
            else
                Core.SafeSet(ad, "Strategy", (type(origStrat) == "number" and origStrat > 0) and origStrat or 1)
            end
            Core.SafeSet(ad, "bInitialiseDifficultyByEnemySkill", false)
            Core.SafeSet(ad, "UpdateInterval", 0.25)
            Core.SafeSet(ad, "TimeBeforeStartingAdaptiveDifficulty", 0)
            Core.SafeSet(ad, "bOnlyTickOnKillDeathSpreadChange", false)
            Core.SafeSet(ad, "KillDeathRatioUpwardStepMultiplier", 10.0)
            Core.SafeSet(ad, "KillDeathRatioDownwardStepMultiplier", tonumber(cfg.downward_kd_step_multiplier) or 0.0)
            if diffRange ~= nil then
                SafeSetField(diffRange, "X", minD)
                SafeSetField(diffRange, "Y", maxD)
            end
            if cfg.disable_match_score_throttling ~= false and matchScore ~= nil then
                SafeSetStructBoolOrBit(matchScore, "bAdjustDifficultyByMatchScore", false)
                if msHuman ~= nil then SafeSetStructBoolOrBit(msHuman, "bAllowAdjustment", false) end
                if msNonHuman ~= nil then SafeSetStructBoolOrBit(msNonHuman, "bAllowAdjustment", false) end
            end
            if flatAdj ~= nil then
                if flatBoost > 0.0 and cfg.disable_flat_throttling ~= true then
                    SafeSetStructBoolOrBit(flatAdj, "bApplyFlatDifficultyAdjustment", true)
                    if faHuman ~= nil then
                        SafeSetStructBoolOrBit(faHuman, "bAllowAdjustment", true)
                        SafeSetField(faHuman, "Magnitude", flatBoost)
                    end
                    if faNonHuman ~= nil then
                        SafeSetStructBoolOrBit(faNonHuman, "bAllowAdjustment", true)
                        SafeSetField(faNonHuman, "Magnitude", flatBoost)
                    end
                else
                    SafeSetStructBoolOrBit(flatAdj, "bApplyFlatDifficultyAdjustment", false)
                end
            end
            count = count + 1
        end
    end
    return count
end

-- One-time discovery of registered AI.Difficulty.Level.* GameplayTags from UGameplayTagsManager
local function DiscoverDifficultyLevelTagsOnce()
    if State.diff_level_tags_discovered then
        return State.diff_level_tags or {}, State.top_diff_level_tag
    end
    State.diff_level_tags_discovered = true
    local found = {}
    local seen = {}

    local mgr = Core.FindFirstNonDefaultOf("GameplayTagsManager")
    if Core.IsValidObj(mgr) then
        local sources = Core.SafeGet(mgr, "TagSources")
        if sources ~= nil then
            local entries = SnapshotTMap(sources)
            for i = 1, #entries do
                local srcVal = entries[i] and entries[i].val or nil
                local tagListObj = srcVal and SafeGetField(srcVal, "SourceTagList") or nil
                if Core.IsValidObj(tagListObj) then
                    local rows = Core.SafeGet(tagListObj, "GameplayTagList")
                    if rows ~= nil then
                        local snap = Core.SnapshotTArray(rows)
                        for j = 1, #snap do
                            local row = snap[j]
                            local tStr = row and Core.ToLuaString(SafeGetField(row, "Tag")) or ""
                            if #tStr > 0 and tStr:lower():find("ai.difficulty.level.", 1, true) and not seen[tStr] then
                                seen[tStr] = true
                                found[#found + 1] = tStr
                            end
                        end
                    end
                end
            end
        end
    end

    table.sort(found)
    -- Pick highest difficulty tag by rank
    local rankWords = {
        { w = "god", r = 100 }, { w = "insane", r = 95 }, { w = "extreme", r = 90 },
        { w = "expert", r = 85 }, { w = "pro", r = 82 }, { w = "master", r = 80 },
        { w = "veryhard", r = 75 }, { w = "very_hard", r = 75 }, { w = "max", r = 72 },
        { w = "hard", r = 60 }, { w = "medium", r = 40 }, { w = "normal", r = 35 }, { w = "easy", r = 10 },
    }
    local bestTag, bestRank = nil, -1
    for i = 1, #found do
        local low = found[i]:lower()
        local r = 50
        for k = 1, #rankWords do
            if low:find(rankWords[k].w, 1, true) then
                r = rankWords[k].r
                break
            end
        end
        if r > bestRank then bestRank = r; bestTag = found[i] end
    end

    State.diff_level_tags = found
    State.top_diff_level_tag = bestTag or "AI.Difficulty.Level.Hard"
    Log(string.format("Discovered %d AI.Difficulty.Level tags: [%s] -> top='%s'",
        #found, table.concat(found, ", "), tostring(State.top_diff_level_tag)))
    return found, State.top_diff_level_tag
end

-- Unlocks 1047's ActiveDifficultyScaling (zeroes RandomisationRange; NEVER writes unverified Difficulty tags
-- that could fall back to 0.0 scalar in ActiveDifficultyScaling.Scalars!)
local function UnlockDifficultyScaling(world, botSpawningList, allowOneShotScan)
    local aiSub = ResolveAISubsystem(world, allowOneShotScan == true)
    local patched = 0

    if Core.IsValidObj(aiSub) then
        local diffCfg = Core.SafeGet(aiSub, "ActiveDifficultyScaling")
        if Core.IsValidObj(diffCfg) then
            local addr = Core.GetAddressKey(diffCfg)
            local randRange = Core.SafeGet(diffCfg, "RandomisationRange")
            if not State.orig_diff_scaling[addr] then
                State.orig_diff_scaling[addr] = {
                    obj = diffCfg,
                    RandX = SafeGetField(randRange, "X"),
                    RandY = SafeGetField(randRange, "Y"),
                }
            end
            if randRange ~= nil then
                SafeSetField(randRange, "X", 0.0)
                SafeSetField(randRange, "Y", 0.0)
                patched = patched + 1
            end
            -- Unlock PowerWeapon.Allow in ActiveDifficultyScaling.Parameters (DA_BotDifficulty_Arena sets it false even on Hard!)
            if Config.bot_coaching_ftue and Config.bot_coaching_ftue.allow_power_weapons ~= false then
                local paramsMap = Core.SafeGet(diffCfg, "Parameters")
                if paramsMap ~= nil then
                    local entries = SnapshotTMap(paramsMap)
                    for i = 1, #entries do
                        local e = entries[i]
                        local tagStr = e and FormatGameplayTag(e.key) or ""
                        if tagStr:find("PowerWeapon.Allow", 1, true) and e.val ~= nil then
                            local defVal = SafeGetField(e.val, "DefaultValue")
                            if type(defVal) == "number" and defVal < 0.5 then
                                SafeSetField(e.val, "DefaultValue", 1.0)
                                patched = patched + 1
                            elseif defVal == false then
                                SafeSetField(e.val, "DefaultValue", true)
                                patched = patched + 1
                            end
                        end
                    end
                end
            end
        end
    end

    -- Only touch BotSpawning.Difficulty if we actually discovered a verified higher tag from UGameplayTagsManager
    local foundTags, topTagName = DiscoverDifficultyLevelTagsOnce()
    local preset = GetActiveSkillPreset()
    if #foundTags > 0 and topTagName and #topTagName > 0 and preset.preferred_diff_tier ~= "medium" then
        for i = 1, #botSpawningList do
            local bs = botSpawningList[i]
            if Core.IsValidObj(bs) then
                local addr = Core.GetAddressKey(bs)
                local dTag = Core.SafeGet(bs, "Difficulty")
                if dTag ~= nil then
                    if not State.orig_bot_spawning[addr] then
                        State.orig_bot_spawning[addr] = { obj = bs, TagName = SafeGetField(dTag, "TagName") }
                    end
                    SafeSetField(dTag, "TagName", CachedFName(topTagName))
                    patched = patched + 1
                end
            end
        end
    else
        topTagName = "stock(verified_only)"
    end
    return patched, topTagName, 1.0
end

-- Unlocks 1047's HTNPerformanceOptions BudgetedPlans so bots aren't rate-limited on portal/tactical plans!
local function UnlockHTNPerformanceOptions(htnPerfList)
    local cfg = Config.htn_performance_options
    if type(cfg) ~= "table" or cfg.enabled == false then return 0 end
    local minMax = math.max(4, math.floor(tonumber(cfg.min_max_during_period) or 24))
    local durMult = Clamp(tonumber(cfg.period_duration_multiplier) or 0.25, 0.1, 1.0)
    local count = 0
    for i = 1, #htnPerfList do
        local opt = htnPerfList[i]
        if Core.IsValidObj(opt) then
            local plans = Core.SafeGet(opt, "BudgetedPlans")
            if plans ~= nil then
                local entries = SnapshotTMap(plans)
                for j = 1, #entries do
                    local val = entries[j] and entries[j].val or nil
                    if val ~= nil then
                        local curMax = SafeGetField(val, "MaxDuringPeriod")
                        local curDur = SafeGetField(val, "PeriodDuration")
                        if type(curMax) == "number" and curMax < minMax then
                            SafeSetField(val, "MaxDuringPeriod", minMax)
                        end
                        if type(curDur) == "number" and curDur > 0.25 then
                            SafeSetField(val, "PeriodDuration", math.max(0.20, curDur * durMult))
                        end
                        count = count + 1
                    end
                end
            end
        end
    end
    return count
end

local function ApplyMatchLevelUnlockers(gs, allowOneShotScan, tag)
    local world = EngineCtx:GetWorld(false)
    local opts = CollectMatchAIGameOptions(gs, allowOneShotScan)
    local nP = UnlockPortalOptions(opts.portal, opts.map_settings)
    local nF = UnlockBotCoachingFTUE(opts.ftue)
    local nA = UnlockAdaptiveDifficulty(opts.adaptive)
    local nD, topTag = UnlockDifficultyScaling(world, opts.bot_spawning, allowOneShotScan)
    local nH = UnlockHTNPerformanceOptions(opts.htn_perf)
    if nP > 0 or nF > 0 or nA > 0 or nD > 0 or nH > 0 then
        State.match_options_applied = true
        Log(string.format("Applied match unlockers (%s | skill=%s): PortalOpts=%d, FTUE=%d, AdaptiveDiff=%d, DiffScale=%d(top=%s), HTNPlans=%d",
            tostring(tag), tostring(State.active_skill_preset), nP, nF, nA, nD, tostring(topTag or "n/a"), nH))
    end
    return nP + nF + nA + nD + nH
end

local function TuneController(ctrl)
    local cfg = Config.controller_tuning
    if type(cfg) ~= "table" or cfg.enabled == false or not Core.IsValidObj(ctrl) then return false end
    local preset = GetActiveSkillPreset()
    local addr = Core.GetAddressKey(ctrl)
    local orig = State.orig_controllers[addr]
    if not orig then
        orig = {
            ctrl = ctrl,
            RegularRotationRate = Core.SafeGet(ctrl, "RegularRotationRate"),
            bShouldSmoothControlRotation = Core.SafeGet(ctrl, "bShouldSmoothControlRotation"),
            ControlRotationTargetMargin = Core.SafeGet(ctrl, "ControlRotationTargetMargin"),
            bControlRotationMatchesFocalPoint = Core.SafeGet(ctrl, "bControlRotationMatchesFocalPoint"),
            bAllowControlRotationPitchWithoutFocus = Core.SafeGet(ctrl, "bAllowControlRotationPitchWithoutFocus"),
        }
        State.orig_controllers[addr] = orig
        if not State.logged_ctrl_baseline then
            State.logged_ctrl_baseline = true
            Log(string.format("Stock AIC_Bot_C baseline: RotRate=%s | Smooth=%s | TargetMargin=%s | MatchFocal=%s",
                tostring(orig.RegularRotationRate), tostring(orig.bShouldSmoothControlRotation),
                tostring(orig.ControlRotationTargetMargin), tostring(orig.bControlRotationMatchesFocalPoint)))
        end
    end
    -- Fast human-like turn speed; ALWAYS preserve stock ControlRotationTargetMargin (1.0deg)!
    -- (Shrinking it breaks tracking; enlarging it to 12-16deg makes bots stop turning 16deg off-target!)
    local targetRate = preset.rot_rate or tonumber(cfg.min_regular_rotation_rate) or 860.0
    local maxR = tonumber(cfg.max_regular_rotation_rate) or 1350.0
    Core.SafeSet(ctrl, "RegularRotationRate", Clamp(targetRate, 120.0, maxR))
    if orig.bShouldSmoothControlRotation ~= nil and cfg.override_smooth_control_rotation ~= true then
        Core.SafeSet(ctrl, "bShouldSmoothControlRotation", orig.bShouldSmoothControlRotation)
    end
    if orig.ControlRotationTargetMargin ~= nil then
        Core.SafeSet(ctrl, "ControlRotationTargetMargin", orig.ControlRotationTargetMargin)
    end
    -- Increase PerceptionHistory.TimeToRememberLostActors so bots relentlessly hunt/chase players around corners!
    local memSec = tonumber(cfg.memory_remember_lost_actors_s) or 12.0
    local perc = Core.SafeGet(ctrl, "PerceptionComponent")
    if Core.IsValidObj(perc) then
        local ph = Core.SafeGet(perc, "PerceptionHistory")
        if ph ~= nil then
            SafeSetField(ph, "TimeToRememberLostActors", memSec)
        end
    end
    return true
end

local function EnforceBotBlackboard(ctrl, botRec)
    local cfg = Config.blackboard_unlock
    if type(cfg) ~= "table" or cfg.enabled == false or not Core.IsValidObj(ctrl) then return 0 end
    local bb, schema = GetBotBlackboardAndSchema(botRec, ctrl)
    if not bb or not schema then return 0 end

    local writes = 0
    if cfg.allow_portal_actions == true and schema.keys["AllowPortalActions"] == "Bool" then
        local fn = CachedFName("AllowPortalActions")
        local okG, cur = Core.SafeCall(bb, "GetValueAsBool", fn)
        if okG and cur ~= true and Core.SafeCall(bb, "SetValueAsBool", fn, true) then writes = writes + 1 end
    end
    if cfg.allow_combat_portal_actions == true and schema.keys["AllowCombatPortalActions"] == "Bool" then
        local fn = CachedFName("AllowCombatPortalActions")
        local okG, cur = Core.SafeCall(bb, "GetValueAsBool", fn)
        if okG and cur ~= true and Core.SafeCall(bb, "SetValueAsBool", fn, true) then writes = writes + 1 end
    end
    if cfg.allow_tactical_decisions == true and schema.keys["AllowTacticalDecisions"] == "Bool" then
        local fn = CachedFName("AllowTacticalDecisions")
        local okG, cur = Core.SafeCall(bb, "GetValueAsBool", fn)
        if okG and cur ~= true and Core.SafeCall(bb, "SetValueAsBool", fn, true) then writes = writes + 1 end
    end
    local stratKey = schema.combat_move_key
    local targetEnum = COMBAT_MOVEMENT_STRATEGY_BY_NAME[tostring(cfg.combat_movement_strategy or "Strafe"):lower()]
    if stratKey and targetEnum ~= nil then
        local fn = CachedFName(stratKey)
        local okG, cur = Core.SafeCall(bb, "GetValueAsEnum", fn)
        if okG and type(cur) == "number" then
            local shouldWrite = (cfg.only_replace_stationary ~= false) and (cur == 2) or (cur ~= targetEnum)
            if shouldWrite and Core.SafeCall(bb, "SetValueAsEnum", fn, targetEnum) then writes = writes + 1 end
        end
    end
    if writes > 0 then State.bb_writes_count = State.bb_writes_count + writes end
    return writes
end

--------------------------------------------------------------------------------
-- 8. Stage 3 Ultra-Thin O(1) Snapshot Emitter, Budgeted LOS & Actuator
--------------------------------------------------------------------------------

local function ReadPlayerTeamId(ps)
    local tStruct = Core.SafeGet(ps, "TeamID")
    if tStruct ~= nil then
        local id = SafeGetField(tStruct, "TeamID")
        if type(id) == "number" then return math.floor(id) end
        if type(tStruct) == "number" then return math.floor(tStruct) end
    end
    return 0
end

local function ReadPlayerHealth(ps)
    local hSet = Core.SafeGet(ps, "HealthAttributeSet")
    if Core.IsValidObj(hSet) then
        local cur = SafeGetField(Core.SafeGet(hSet, "Health"), "CurrentValue")
        local maxH = SafeGetField(Core.SafeGet(hSet, "MaxHealth"), "CurrentValue")
        if type(cur) == "number" then
            return cur, (type(maxH) == "number" and maxH > 0) and maxH or 100.0
        end
    end
    return 100.0, 100.0
end

local function ReadPlayerTeamIdCached(ps, info, nowClock)
    if info and info.team_id ~= nil and nowClock < (info.team_refresh_at or 0.0) then
        return info.team_id
    end
    local tid = ReadPlayerTeamId(ps)
    if info then
        info.team_id = tid
        info.team_refresh_at = nowClock + 2.0
    end
    return tid
end

local function ReadPlayerVitalsCached(ps, info, nowClock)
    local hSet = info and info.health_set or nil
    if not Core.IsValidObj(hSet) then
        hSet = Core.SafeGet(ps, "HealthAttributeSet")
        if info and Core.IsValidObj(hSet) then
            info.health_set = hSet
            info.vitals_meta_at = 0.0
        end
    end
    if Core.IsValidObj(hSet) then
        -- Cache MaxHealth / MaxArmor once every 5.0s (saves ~100 reflection calls/tick at 24 players!)
        if info and (nowClock or 0.0) >= (info.vitals_meta_at or 0.0) then
            info.vitals_meta_at = (nowClock or 0.0) + 5.0
            local maxH = SafeGetField(Core.SafeGet(hSet, "MaxHealth"), "CurrentValue")
            local maxA = SafeGetField(Core.SafeGet(hSet, "MaxArmor"), "CurrentValue")
            info.max_hp = (type(maxH) == "number" and maxH > 0) and maxH or 100.0
            info.max_armor = (type(maxA) == "number" and maxA > 0) and maxA or 0.0
        end
        local maxHp = (info and info.max_hp) or 100.0
        local maxArmor = (info and info.max_armor) or 0.0
        local readBonus = ((Director.snap_seq % 4) == 0)
        local okV, cur, armor, bonusHp = pcall(_readVitalsFast, hSet, maxArmor > 0.0, readBonus)
        if okV and type(cur) == "number" then
            return cur, maxHp, armor, maxArmor, bonusHp
        end
    end
    return 100.0, 100.0, 0.0, 0.0, 0.0
end

local function ClassifyWeaponName(nameStr)
    local low = tostring(nameStr or ""):lower()
    if #low == 0 then return 0, nil end
    -- Weapon-specific event tag classification (Part 2 BotChatter prep)
    local evType = nil
    if low:find("bfb", 1, true) or low:find("baseballbat", 1, true) or low:find("gravbat", 1, true) then
        evType = "bfb_kill"
    elseif low:find("rocket", 1, true) or low:find("launcher", 1, true) or low:find("phobos", 1, true) then
        evType = "rocket_kill"
    elseif low:find("railgun", 1, true) or low:find("rail_", 1, true) then
        evType = "railgun_kill"
    elseif low:find("sniper", 1, true) or low:find("borealis", 1, true) then
        evType = "sniper_kill"
    elseif low:find("shotgun", 1, true) or low:find("plow", 1, true) or low:find("plough", 1, true) or low:find("charger", 1, true) then
        evType = "shotgun_kill"
    end
    -- Weapon tactical class: 0=MID, 1=CQC, 2=PRECISION, 3=POWER_SPLASH
    if evType == "rocket_kill" or low:find("plasma", 1, true) or low:find("grenade", 1, true) or low:find("gravitas", 1, true) then
        return 3, evType
    elseif evType == "bfb_kill" or evType == "shotgun_kill" or low:find("smg", 1, true)
        or low:find("submachine", 1, true) or low:find("blitz", 1, true) or low:find("cadence", 1, true)
    then
        return 1, evType
    elseif evType == "sniper_kill" or evType == "railgun_kill" or low:find("carbine", 1, true)
        or low:find("battlerifle", 1, true) or low:find("_br", 1, true) or low:find("dmr", 1, true)
        or low:find("marksman", 1, true) or low:find("warden", 1, true) or low:find("rattler", 1, true)
    then
        return 2, evType
    end
    return 0, evType
end

-- Pure O(1) equipped weapon + live ammo reader via cached UGF1047QuickBarComponent
local function ReadPlayerWeaponO1(ps, pawn, info, nowClock)
    if not info then return 0, nil, nil, "" end
    if info.weapon_refresh_at and nowClock < info.weapon_refresh_at and info.weapon_class ~= nil then
        return info.weapon_class, info.live_ammo, info.active_weapon_addr, info.weapon_name or ""
    end
    local isCustom = (State.effective_brain_mode == "custom_cpp")
    info.weapon_refresh_at = nowClock + (isCustom and 0.60 or 1.80)

    if not Core.IsValidObj(State.cls_quickbar) and not State.tried_cls_quickbar then
        State.tried_cls_quickbar = true
        State.cls_quickbar = StaticFindSafe("/Script/GameFramework1047.GF1047QuickBarComponent")
    end

    local qb = info.quickbar_comp
    if not Core.IsValidObj(qb) and Core.IsValidObj(State.cls_quickbar) then
        if nowClock < (info.qb_retry_after or 0.0) then
            info.weapon_class = info.weapon_class or 0
            return info.weapon_class, info.live_ammo, info.active_weapon_addr, info.weapon_name or ""
        end
        if Core.IsValidObj(ps) then
            local ok, c = Core.SafeCall(ps, "GetComponentByClass", State.cls_quickbar)
            if ok and Core.IsValidObj(c) then qb = c end
        end
        if not Core.IsValidObj(qb) and Core.IsValidObj(pawn) then
            local ok, c = Core.SafeCall(pawn, "GetComponentByClass", State.cls_quickbar)
            if ok and Core.IsValidObj(c) then qb = c end
        end
        if Core.IsValidObj(qb) then
            info.quickbar_comp = qb
        else
            info.qb_retry_after = nowClock + 6.0
        end
    end

    if Core.IsValidObj(qb) then
        local slots = Core.SafeGet(qb, "ReplicatedSlotSelections")
        local items = slots and SafeGetField(slots, "Items") or nil
        if items ~= nil then
            local arr = Core.SnapshotTArray(items)
            for i = 1, #arr do
                local it = arr[i]
                if it ~= nil then
                    local barTag = FormatGameplayTag(SafeGetField(it, "BarId"))
                    if barTag:find("Weapons", 1, true) or #arr == 1 then
                        local inst = SafeGetField(it, "ItemInstance")
                        if Core.IsValidObj(inst) then
                            info.active_weapon_addr = Core.GetAddressKey(inst)
                            local repAmmo = Core.SafeGet(inst, "ReplicatedAmmo")
                            local amt = repAmmo and SafeGetField(repAmmo, "Amount") or nil
                            if type(amt) == "number" then info.live_ammo = math.floor(amt) end
                            local def = Core.SafeGet(inst, "ItemDefinition")
                            local wName = Core.IsValidObj(def) and Core.GetObjFullName(def) or Core.GetObjFullName(inst)
                            info.weapon_name = wName
                            local wCls, evTag = ClassifyWeaponName(wName)
                            info.weapon_class = wCls
                            info.weapon_event_tag = evTag
                            return info.weapon_class, info.live_ammo, info.active_weapon_addr, info.weapon_name
                        end
                    end
                end
            end
        end
    end

    info.weapon_class = info.weapon_class or 0
    return info.weapon_class, info.live_ammo, info.active_weapon_addr, info.weapon_name or ""
end

local function ReadBotAmmoAndReload(ctrl)
    local bb = Core.IsValidObj(ctrl) and Core.SafeGet(ctrl, "Blackboard") or nil
    if not Core.IsValidObj(bb) then return 24, 0 end
    local okA, ammo = Core.SafeCall(bb, "GetValueAsInt", CachedFName("EquippedAmmoCount"))
    local okR, rel = Core.SafeCall(bb, "GetValueAsBool", CachedFName("IsReloading"))
    local ammoVal = (okA and type(ammo) == "number" and ammo >= 0) and math.floor(ammo) or 24
    local relVal = (okR and rel == true) and 1 or 0
    return ammoVal, relVal
end

-- Pure O(1) Live Active Portal Discovery from already-cached PortalWall UObjects (ZERO FindAllOf!)
local function CollectLivePortalsO1(nowClock)
    local portals = {}
    local seenPortal = {}
    for wid, wRec in pairs(Director.walls_by_id) do
        local wallObj = wRec and wRec.obj or nil
        if Core.IsValidObj(wallObj) then
            local attached = Core.SafeGet(wallObj, "AttachedPortals")
            if attached ~= nil then
                local nAtt = Core.GetArrayNum(attached)
                if nAtt == nil or nAtt > 0 then
                    local arr = Core.SnapshotTArray(attached)
                    for i = 1, #arr do
                        local pObj = arr[i]
                        if Core.IsValidObj(pObj) then
                            local pAddr = Core.GetAddressKey(pObj)
                            if not seenPortal[pAddr] then
                                seenPortal[pAddr] = true
                                local repState = Core.SafeGet(pObj, "ReplicatedDesiredState")
                                local bActive = repState and SafeGetField(repState, "bIsActive")
                                if bActive == nil or IsTruthyFlag(bActive) then
                                    local ownerPs = Core.SafeGet(pObj, "OwnerPlayerState")
                                    local ownerInfo = Core.IsValidObj(ownerPs) and ResolvePlayerStateInfoO1(ownerPs, nowClock) or nil
                                    local ownerTeam = (ownerInfo and Core.IsValidObj(ownerPs)) and ReadPlayerTeamIdCached(ownerPs, ownerInfo, nowClock) or -1
                                    local ownerIsBot = (ownerInfo and ownerInfo.is_bot == true) or false
                                    local ownerKey = ownerInfo and (ownerIsBot and ownerInfo.ctrl_addr or ownerInfo.ps_addr) or nil
                                    local linkedPortal = Core.SafeGet(pObj, "LinkedPortal")
                                    local isLinked = Core.IsValidObj(linkedPortal)
                                    local linkedWall = Core.SafeGet(pObj, "LinkedPortalWall")
                                    local linkedWallId = -1
                                    if Core.IsValidObj(linkedWall) then
                                        linkedWallId = Director.wall_id_by_addr[Core.GetAddressKey(linkedWall)] or -1
                                    end
                                    local isLeft = IsTruthyFlag(Core.SafeGet(pObj, "bIsLeftPortal"))
                                    local px, py, pz = wRec.x, wRec.y, wRec.z
                                    if repState then
                                        local rLoc = SafeGetField(repState, "Location")
                                        if rLoc then
                                            local rx, ry, rz = ReadVec3XYZ(rLoc, px, py, pz)
                                            if rx ~= 0.0 or ry ~= 0.0 or rz ~= 0.0 then px, py, pz = rx, ry, rz end
                                        end
                                    end
                                    if ownerInfo then
                                        ownerInfo.last_portal_active_at = nowClock
                                    end
                                    portals[#portals + 1] = {
                                        wall_id = wid,
                                        team = ownerTeam,
                                        is_linked = isLinked,
                                        linked_wall_id = linkedWallId,
                                        owner_is_bot = ownerIsBot,
                                        owner_key = ownerKey,
                                        is_left = isLeft,
                                        x = px, y = py, z = pz,
                                    }
                                end
                            end
                        end
                    end
                end
            end
        end
    end
    Director.live_portal_count = #portals
    return portals
end

-- O(1) Death & Tactical/Weapon Kill Attribution (ZERO extra scans; only inspects DeathInfo on hp<=0.5!)
local function ResolveKillerInfoFromActor(actor, depth)
    if not Core.IsValidObj(actor) or (depth or 0) > 3 then return nil end
    local addr = Core.GetAddressKey(actor)
    local hit = State.ps_cache[addr] or State.ps_by_pawn_addr[addr]
    if hit then return hit end
    local aPs = Core.SafeGet(actor, "PlayerState")
    if Core.IsValidObj(aPs) then
        local psHit = State.ps_cache[Core.GetAddressKey(aPs)]
        if psHit then return psHit end
    end
    local inst = Core.SafeGet(actor, "Instigator")
    if Core.IsValidObj(inst) and inst ~= actor then
        local r = ResolveKillerInfoFromActor(inst, (depth or 0) + 1)
        if r then return r end
    end
    local okO, own = Core.SafeCall(actor, "GetOwner")
    if okO and Core.IsValidObj(own) and own ~= actor then
        local r = ResolveKillerInfoFromActor(own, (depth or 0) + 1)
        if r then return r end
    end
    return nil
end

local function PollPlayerDeathEventO1(ps, pawn, info, key, team, vx, vy, vz, isAlive, nowClock)
    if not Core.IsValidObj(pawn) or not info then return end
    local pawnAddr = Core.GetAddressKey(pawn)
    if info.death_pawn_addr ~= pawnAddr then
        info.death_pawn_addr = pawnAddr
        info.health_comp = Core.SafeGet(pawn, "HealthComponent")
        info.prev_death_state = 0
    end
    -- Fast-path: alive healthy players are NOT dead — skip DeathInfo struct reflection completely!
    if isAlive and (info.prev_death_state or 0) == 0 then return end

    local hc = info.health_comp
    if not Core.IsValidObj(hc) then return end

    local dInfo = Core.SafeGet(hc, "DeathInfo")
    local dState = dInfo and SafeGetField(dInfo, "DeathState") or 0
    if type(dState) ~= "number" then dState = 0 end

    if (dState > 0 or not isAlive) and (info.prev_death_state or 0) == 0 then
        info.prev_death_state = (dState > 0) and dState or 1
        local victimPrevStreak = info.kill_streak or 0
        info.kill_streak = 0

        -- 1) Primary: DeathInfo.ContextHandle via UAbilitySystemBlueprintLibrary (verified!)
        local killerInfo = nil
        local killerKey = ""
        local causerName = ""
        if not Core.IsValidObj(State.asc_bp_lib) then
            State.asc_bp_lib = StaticFindSafe("/Script/GameplayAbilities.Default__AbilitySystemBlueprintLibrary")
        end
        local ctx = dInfo and SafeGetField(dInfo, "ContextHandle") or nil
        if ctx and Core.IsValidObj(State.asc_bp_lib) then
            local okI, instig = Core.SafeCall(State.asc_bp_lib, "EffectContextGetOriginalInstigatorActor", ctx)
            if okI and Core.IsValidObj(instig) then killerInfo = ResolveKillerInfoFromActor(instig, 0) end
            if not killerInfo then
                local okI2, instig2 = Core.SafeCall(State.asc_bp_lib, "EffectContextGetInstigatorActor", ctx)
                if okI2 and Core.IsValidObj(instig2) then killerInfo = ResolveKillerInfoFromActor(instig2, 0) end
            end
            local okC, causer = Core.SafeCall(State.asc_bp_lib, "EffectContextGetEffectCauser", ctx)
            if okC and Core.IsValidObj(causer) then
                causerName = Core.GetObjFullName(causer)
                if not killerInfo then killerInfo = ResolveKillerInfoFromActor(causer, 0) end
            end
            if #causerName == 0 then
                local okS, srcObj = Core.SafeCall(State.asc_bp_lib, "EffectContextGetSourceObject", ctx)
                if okS and Core.IsValidObj(srcObj) then
                    causerName = Core.GetObjFullName(srcObj)
                end
            end
        end
        -- 2) Fallback: pawn:GetLastDamagedBy()
        if not killerInfo then
            local okL, lastDmg = Core.SafeCall(pawn, "GetLastDamagedBy")
            if okL and Core.IsValidObj(lastDmg) then
                killerInfo = ResolveKillerInfoFromActor(lastDmg, 0)
            end
        end

        local killerPS = nil
        local weaponEvTag = nil
        local wasPortalKill = false
        local killerStreak = 0

        if killerInfo and killerInfo ~= info then
            killerKey = (killerInfo.is_bot and killerInfo.ctrl_addr or killerInfo.ps_addr) or ""
            killerPS = killerInfo.ps
            killerInfo.kill_streak = (killerInfo.kill_streak or 0) + 1
            killerStreak = killerInfo.kill_streak

            -- Feed human kills directly into Human Playbook observer (zero disk I/O!)
            if not killerInfo.is_bot then
                local kActor = State.actors_by_key[killerKey]
                local kx = kActor and kActor.x or vx
                local ky = kActor and kActor.y or vy
                local kz = kActor and kActor.z or vz
                BotPlaybook.OnHumanKill(nowClock, killerKey, kx, ky, kz, vx, vy, vz, Config.playbook)
            end

            -- Attribute weapon-specific & tactical kill events
            local _, evTag = ClassifyWeaponName(causerName)
            if not evTag then evTag = killerInfo.weapon_event_tag end
            weaponEvTag = evTag
            if evTag then
                EmitTacticalEvent(evTag, {
                    actor = killerInfo.name,
                    actor_is_bot = killerInfo.is_bot,
                    victim = info.name,
                    weapon = (#causerName > 0) and causerName or (killerInfo.weapon_name or ""),
                })
            end
            if killerInfo.last_portal_active_at and (nowClock - killerInfo.last_portal_active_at) <= 6.0 then
                wasPortalKill = true
                EmitTacticalEvent("portal_kill", {
                    actor = killerInfo.name,
                    actor_is_bot = killerInfo.is_bot,
                    victim = info.name,
                })
            end
            if victimPrevStreak >= 3 then
                EmitTacticalEvent("streak_shutdown", {
                    actor = killerInfo.name,
                    actor_is_bot = killerInfo.is_bot,
                    victim = info.name,
                    extra = { ended_streak = victimPrevStreak },
                })
            end
        end

        -- Trigger merged context-aware BotChatter directly from this single O(1) death event!
        BotChatter.OnKillEvent({
            victim_ps = ps,
            killer_ps = killerPS,
            victim_key = info.ps_addr,
            killer_key = killerInfo and killerInfo.ps_addr or nil,
            victim_name = info.name,
            killer_name = killerInfo and killerInfo.name or "",
            victim_is_bot = info.is_bot == true,
            killer_is_bot = (killerInfo and killerInfo.is_bot == true) or false,
            victim_prev_streak = victimPrevStreak,
            killer_streak = killerStreak,
            weapon_event_tag = weaponEvTag,
            is_portal_kill = wasPortalKill,
        }, Config.chatter)

        -- Queue recent death for C++ Director 4.5s Trade-Fragging
        Director.pending_deaths[#Director.pending_deaths + 1] = {
            team = team, x = vx, y = vy, z = vz, killer_key = killerKey,
        }
    elseif isAlive and dState == 0 then
        info.prev_death_state = 0
    end
end

local function EmitMatchSnapshotO1(tickPlayers, validCount, nowClock)
    if not IsDirectorEnabled() or not Director.map_loaded then return end

    Director.snap_seq = Director.snap_seq + 1
    State.actors_by_key = {}
    State.ps_by_pawn_addr = {}

    for k in pairs(_reuseTeamSet) do
        _reuseTeamSet[k] = nil
    end
    local humanCount = 0
    local distinctTeams = 0
    local actorCount = 0
    local lineCount = 1 -- slot 1 reserved for header "H|..."

    for i = 1, validCount do
        if actorCount >= 24 then break end
        local entry = tickPlayers[i]
        local ps = entry.ps
        local info = entry.info
        local isBot = info.is_bot
        local ctrl = info.ctrl
        local key = isBot and info.ctrl_addr or info.ps_addr

        if key then
            local team = ReadPlayerTeamIdCached(ps, info, nowClock)
            if team ~= 254 then
                if not _reuseTeamSet[team] then
                    _reuseTeamSet[team] = true
                    distinctTeams = distinctTeams + 1
                end
                local pawn = entry.pawn
                local hasPawn = entry.has_pawn
                local hp, maxHp, armor, maxArmor, bonusHp = ReadPlayerVitalsCached(ps, info, nowClock)
                local alive = hasPawn and hp > 0.5
                local px, py, pz = 0.0, 0.0, 0.0
                local vx, vy, vz = 0.0, 0.0, 0.0
                local lx, ly, lz = 1.0, 0.0, 0.0
                local ammo, isRel = 24, 0
                local weaponClass = info.weapon_class or 0
                local botRec = isBot and State.patched_controllers[key] or nil
                local isColdBot = (botRec ~= nil and botRec.lod == 2)

                if hasPawn then
                    if entry.pawn_addr ~= "" then
                        State.ps_by_pawn_addr[entry.pawn_addr] = info
                    end
                    local readKinematics = alive and (not isColdBot or ((Director.snap_seq % 2) == 0))
                    local readFwd = alive and (not isColdBot or isCustomMode)
                    local okK, kpx, kpy, kpz, kvx, kvy, kvz, klx, kly, klz = pcall(_readPawnKinematics, pawn, readKinematics, readFwd)
                    if okK then
                        px, py, pz = kpx, kpy, kpz
                        if alive then
                            vx, vy, vz = kvx, kvy, kvz
                            lx, ly, lz = klx, kly, klz
                        end
                    end
                    if alive and readKinematics then
                        local wCls, liveAmmo = ReadPlayerWeaponO1(ps, pawn, info, nowClock)
                        weaponClass = wCls or 0
                        if type(liveAmmo) == "number" then ammo = liveAmmo end
                    end
                end

                actorCount = actorCount + 1
                local aRec = _reuseActorEntries[actorCount]
                if not aRec then
                    aRec = {}
                    _reuseActorEntries[actorCount] = aRec
                end
                aRec.pawn = pawn
                aRec.ctrl = ctrl
                aRec.ps = ps
                aRec.is_bot = isBot
                aRec.alive = alive
                aRec.x = px
                aRec.y = py
                aRec.z = pz
                aRec.info = info
                aRec.team = team
                aRec.key = key
                State.actors_by_key[key] = aRec

                if not isBot then
                    humanCount = humanCount + 1
                    local hRec = _reuseHumanActors[humanCount]
                    if hRec then
                        hRec.key = key
                        hRec.x = px
                        hRec.y = py
                        hRec.z = pz
                        hRec.alive = alive
                    else
                        _reuseHumanActors[humanCount] = {
                            key = key, x = px, y = py, z = pz, alive = alive,
                        }
                    end
                end

                lineCount = lineCount + 1
                _reuseOutLines[lineCount] = string.format(
                    "A|%s|%d|%d|%d|%.1f|%.1f|%.1f|%.1f|%.1f|%.1f|%.1f|%.1f|%.3f|%.3f|%.3f|%d|%d|%.1f|%.1f|%.1f|%d",
                    key, isBot and 1 or 0, alive and 1 or 0, team, hp, maxHp,
                    px, py, pz, vx, vy, vz, lx, ly, lz, ammo, isRel,
                    armor, maxArmor, bonusHp, weaponClass
                )
            end
        end
    end

    if actorCount == 0 then return end

    for i = humanCount + 1, #_reuseHumanActors do
        _reuseHumanActors[i] = nil
    end

    -- Pass 2 (O(N), N<=24): Poll deaths AFTER all ps_by_pawn_addr & actor positions are populated
    -- Fast-path skips DeathInfo reflection on alive healthy actors (~1-2 reads/tick instead of 48!)
    for _, act in pairs(State.actors_by_key) do
        PollPlayerDeathEventO1(act.ps, act.pawn, act.info, act.key, act.team, act.x, act.y, act.z, act.alive, nowClock)
    end

    -- Collect O(1) active portals every 2nd snapshot (~250ms, 50% less wall reflection; zero perceived lag!)
    local livePortals = Director.last_live_portals
    if (not livePortals) or ((Director.snap_seq % 2) == 1) then
        livePortals = CollectLivePortalsO1(nowClock)
        Director.last_live_portals = livePortals
    end
    if humanCount > 0 then
        BotPlaybook.ObserveTick(nowClock, _reuseHumanActors, livePortals, Config.playbook)
    end

    local isFFA = (actorCount > 2) and (distinctTeams <= 1 or distinctTeams >= (actorCount - 1))
    _reuseOutLines[1] = string.format("H|%d|%.3f|%d", Director.snap_seq, nowClock - State.match_start_clock, isFFA and 1 or 0)

    -- Stream O(1) active portals to C++ Director
    for i = 1, #livePortals do
        local lp = livePortals[i]
        lineCount = lineCount + 1
        _reuseOutLines[lineCount] = string.format(
            "P|%d|%d|%d|%d|%d|%.1f|%.1f|%.1f",
            lp.wall_id, lp.team, lp.is_linked and 1 or 0, lp.linked_wall_id,
            lp.owner_is_bot and 1 or 0, lp.x, lp.y, lp.z
        )
    end

    -- Stream recent deaths for 4.5s Trade-Fragging
    local nDeaths = #Director.pending_deaths
    for i = 1, nDeaths do
        local de = Director.pending_deaths[i]
        lineCount = lineCount + 1
        _reuseOutLines[lineCount] = string.format(
            "D|%d|%.1f|%.1f|%.1f|%s",
            de.team, de.x, de.y, de.z, tostring(de.killer_key or "")
        )
        Director.pending_deaths[i] = nil
    end

    -- Live objectives (strictly skip in Slayer/Deathmatch & skip inactive bIsActive==false actors!)
    if not State.is_slayer_mode then
        for i = 1, #Director.live_objectives do
            local rec = Director.live_objectives[i]
            if rec and Core.IsValidObj(rec.obj) then
                local activeFlag = Core.SafeGet(rec.obj, "bIsActive")
                if activeFlag == nil or IsTruthyFlag(activeFlag) then
                    local okL, loc = Core.SafeCall(rec.obj, "K2_GetActorLocation")
                    if okL and loc ~= nil then
                        local ox, oy, oz = ReadVec3XYZ(loc, 0.0, 0.0, 0.0)
                        local repTeam = SafeGetField(Core.SafeGet(rec.obj, "RepTeam"), "TeamID")
                        if type(repTeam) ~= "number" then
                            repTeam = SafeGetField(Core.SafeGet(rec.obj, "ObjectiveTeam"), "TeamID")
                        end
                        local teamId = (type(repTeam) == "number") and math.floor(repTeam) or -1
                        lineCount = lineCount + 1
                        _reuseOutLines[lineCount] = string.format("O|%.1f|%.1f|%.1f|%d", ox, oy, oz, teamId)
                    end
                end
            end
        end
    end

    -- Feed back budgeted LOS bits collected on the previous tick
    local nLos = #Director.pending_los
    for i = 1, nLos do
        local lf = Director.pending_los[i]
        lineCount = lineCount + 1
        _reuseOutLines[lineCount] = string.format("LOS|%s|%s|%d", lf.bot_key, lf.enemy_key, lf.visible and 1 or 0)
        Director.pending_los[i] = nil
    end

    Core.WriteFile(SNAP_PATH, table.concat(_reuseOutLines, "\n", 1, lineCount) .. "\n")
    if Director.fn_notify_snapshot then pcall(Director.fn_notify_snapshot) end
end

local function ExecuteBudgetedLosTrace(world, botKey, enemyKey, bx, by, bz, ex, ey, ez)
    local botActor = State.actors_by_key[botKey]
    local enemyActor = State.actors_by_key[enemyKey]
    if not botActor or not enemyActor then return end
    local ctrl = botActor.ctrl
    local enemyPawn = enemyActor.pawn
    if not Core.IsValidObj(ctrl) or not Core.IsValidObj(enemyPawn) then return end

    -- Primary: ultra-fast native AController::LineOfSightTo (zero FHitResult allocation!)
    local okLos, vis = Core.SafeCall(ctrl, "LineOfSightTo", enemyPawn, _ZERO_VEC, false)
    if okLos and type(vis) == "boolean" then
        Bench.los_traces = Bench.los_traces + 1
        Bench.los_backend = "LineOfSightTo"
        Director.pending_los[#Director.pending_los + 1] = {
            bot_key = botKey, enemy_key = enemyKey, visible = vis,
        }
        return
    end

    -- Fallback: UKismetSystemLibrary::LineTraceSingle (Visibility channel = 0)
    local ksl = EngineCtx:GetKismetSystemLibrary()
    if Core.IsValidObj(ksl) and Core.IsValidObj(world) then
        local botPawn = botActor.pawn
        local ignore = Core.IsValidObj(botPawn) and { botPawn, enemyPawn } or { enemyPawn }
        _reuseVecA.X, _reuseVecA.Y, _reuseVecA.Z = bx, by, bz
        _reuseVecB.X, _reuseVecB.Y, _reuseVecB.Z = ex, ey, ez
        local okT, hit = Core.SafeCall(
            ksl, "LineTraceSingle", world,
            _reuseVecA, _reuseVecB,
            0, false, ignore, 0, _reuseHit, true
        )
        if okT and type(hit) == "boolean" then
            Bench.los_traces = Bench.los_traces + 1
            Bench.los_backend = "LineTraceSingle"
            Director.pending_los[#Director.pending_los + 1] = {
                bot_key = botKey, enemy_key = enemyKey, visible = (hit == false),
            }
        end
    end
end

local INTERACT_BB_KEYS = { "InteractionActor", "InteractionObject", "CurrentInteractionActor" }

local function ReadWeakActorSafe(val)
    if val == nil then return nil end
    if Core.IsValidObj(val) then return val end
    if type(val) == "userdata" or type(val) == "table" then
        local fn = val.Get
        if type(fn) == "function" then
            local ok, res = pcall(fn, val)
            if ok and Core.IsValidObj(res) then return res end
        end
    end
    return nil
end

local function UpdateLiveItemPadsO1(nowClock)
    local pads = Director.live_item_pads
    if #pads == 0 or nowClock < (Director.live_item_pads_next_poll or 0.0) then return end
    Director.live_item_pads_next_poll = nowClock + 0.60
    for i = 1, #pads do
        local pad = pads[i]
        if pad and Core.IsValidObj(pad.obj) then
            pad.active_pickup = ReadWeakActorSafe(Core.SafeGet(pad.obj, "SpawnedPickup"))
        elseif pad then
            pad.active_pickup = nil
        end
    end
end

local function ApplyHybridOrderToBotO1(botRec, nowClock, p)
    local dCfg = Config.director or {}
    if dCfg.apply_to_blackboard == false then return false end

    local ctrl = botRec.ctrl
    if not Core.IsValidObj(ctrl) then return false end
    local bb, schema = GetBotBlackboardAndSchema(botRec, ctrl)
    if not bb or not schema then return false end

    local lod = tonumber(p[3]) or 2
    local playType = p[4] or "NONE"
    local entryId = tonumber(p[5]) or -1
    local exitId = tonumber(p[6]) or -1
    local gx, gy, gz = tonumber(p[7]) or 0.0, tonumber(p[8]) or 0.0, tonumber(p[9]) or 0.0
    local hasFocus = (p[10] == "1")
    local fx, fy, fz = tonumber(p[11]) or 0.0, tonumber(p[12]) or 0.0, tonumber(p[13]) or 0.0
    local hasMove = (p[14] == "1")
    local mx, my, mz = tonumber(p[15]) or 0.0, tonumber(p[16]) or 0.0, tonumber(p[17]) or 0.0
    local targetKey = p[30] or ""
    local desiredRole = tonumber(p[31]) or 0
    local engageAction = tonumber(p[32]) or 0
    local shieldEscapeFlag = (p[33] == "1")

    botRec.lod = lod
    local preset = GetActiveSkillPreset()
    local wroteAny = false

    local isIdleRoam = (engageAction == 0 and playType == "NONE" and not shieldEscapeFlag and botRec.last_hybrid_role ~= 3)
    if isIdleRoam and (#Director.live_item_pads == 0 or (nowClock - (botRec.last_pickup_try or 0.0)) < 4.0) then
        botRec.fsm_state = "HYB_ROAM"
        return false
    end

    if shieldEscapeFlag then
        EmitTacticalEvent("shield_escape", {
            actor = botRec.name, actor_is_bot = true,
            extra = { entry_wall = entryId, exit_wall = exitId, mode = "hybrid" },
        })
        BotChatter.OnTacticalPlay(botRec.ps, "shield_escape", Config.chatter)
    end

    -- 0) Classic / Pickup Yield & O(1) ItemPad Weapon Seeking:
    --    a) If the bot's native HTN is already interacting with a weapon pickup, NEVER pull it away!
    local htInteracting = false
    local interactFNs = schema.interact_fnames
    if interactFNs then
        for ki = 1, #interactFNs do
            local okI, iObj = Core.SafeCall(bb, "GetValueAsObject", interactFNs[ki])
            if okI and Core.IsValidObj(iObj) then
                htInteracting = true
                break
            end
        end
    end
    if htInteracting then
        botRec.fsm_state = "HYB_PICKUP"
        return false
    end

    --    b) O(1) cached ItemPad check (refreshed once per 0.25s for the whole map, zero per-bot polling!)
    if engageAction ~= 2 and engageAction ~= 4 and not shieldEscapeFlag
        and #Director.live_item_pads > 0
        and (nowClock - (botRec.last_pickup_try or 0.0)) >= 4.0
    then
        UpdateLiveItemPadsO1(nowClock)
        local selfActor = State.actors_by_key[p[2] or ""]
        if selfActor and selfActor.x then
            local bestPad, bestPickup, bestDistSq = nil, nil, 1e18
            local sx, sy, sz = selfActor.x, selfActor.y, selfActor.z
            for pi = 1, #Director.live_item_pads do
                local pad = Director.live_item_pads[pi]
                local pickup = pad and pad.active_pickup or nil
                if pickup and Core.IsValidObj(pickup) then
                    local dx, dy, dz = pad.x - sx, pad.y - sy, pad.z - sz
                    local dSq = dx * dx + dy * dy + dz * dz
                    local maxR = pad.is_power and 2400.0 or 1600.0
                    if dSq <= (maxR * maxR) and dSq < bestDistSq then
                        bestDistSq = dSq
                        bestPad = pad
                        bestPickup = pickup
                    end
                end
            end
            if bestPad and bestPickup then
                if bestDistSq <= (240.0 * 240.0) then
                    botRec.last_pickup_try = nowClock
                    if schema.keys["InteractionActor"] == "Object" then
                        Core.SafeCall(bb, "SetValueAsObject", CachedFName("InteractionActor"), bestPickup)
                    end
                    if schema.keys["InteractionObject"] == "Object" then
                        Core.SafeCall(bb, "SetValueAsObject", CachedFName("InteractionObject"), bestPickup)
                    end
                    local pawnAddr = Core.IsValidObj(selfActor.pawn) and Core.GetAddressKey(selfActor.pawn) or ""
                    local abCache = (pawnAddr ~= "") and EnsureBotAbilityCache(botRec, pawnAddr) or botRec.ab_cache
                    if abCache and abCache.interact then
                        ActivateBotAbility(abCache.asc, abCache.interact, "interact")
                    end
                    botRec.fsm_state = "HYB_PICKUP"
                    return true
                elseif schema.keys["MovementTargetLocation"] == "Vector"
                    and (nowClock - (botRec.last_move_time or 0.0)) >= 1.25
                then
                    botRec.last_move_time = nowClock
                    _reuseVecA.X, _reuseVecA.Y, _reuseVecA.Z = bestPad.x, bestPad.y, bestPad.z
                    Core.SafeCall(bb, "SetValueAsVector", CachedFName("MovementTargetLocation"), _reuseVecA)
                    botRec.fsm_state = "HYB_SEEK_WEAPON"
                    return true
                end
            end
        end
    end

    -- 1) Non-Disruptive Tactical Role, Hunt & Low-HP Evade Steering
    --    CRITICAL: NEVER overwrite CurrentEnemy/CustomFocusLocation/K2_SetFocus every 125ms during active
    --    gunfights, as mutating observed Blackboard keys aborts UE5's native UAIF1047HTNTask_FireWeapon!
    local targetActor = (#targetKey > 0) and State.actors_by_key[targetKey] or nil
    local targetPawn = (targetActor and Core.IsValidObj(targetActor.pawn)) and targetActor.pawn or nil

    if engageAction == 4 and playType == "CLOSE_PORTAL" then
        -- Active Enemy Portal Counterplay: point TargetPortalWall at enemy portal wall (latched!)
        botRec.fsm_state = "HYB_CLOSE_PORTAL"
        local latchLock = tonumber(dCfg.portal_latch_lock_s) or 2.5
        local portalBusy = (nowClock < (botRec.portal_lock_until or 0.0))
        if not portalBusy and schema.keys["PortalActionStarted"] == "Bool" then
            local okP, started = Core.SafeCall(bb, "GetValueAsBool", CachedFName("PortalActionStarted"))
            if okP and started == true then portalBusy = true end
        end
        local enemyWallRec = Director.walls_by_id[entryId]
        local enemyWall = (enemyWallRec and Core.IsValidObj(enemyWallRec.obj)) and enemyWallRec.obj or nil
        if not portalBusy and enemyWall and schema.keys["TargetPortalWall"] == "Object" then
            if Core.SafeCall(bb, "SetValueAsObject", CachedFName("TargetPortalWall"), enemyWall) then
                botRec.portal_lock_until = nowClock + latchLock
                Director.applied_portal_closes = Director.applied_portal_closes + 1
                Director.applied_plays = Director.applied_plays + 1
                EmitTacticalEvent("portal_closed", {
                    actor = botRec.name, actor_is_bot = true,
                    extra = { wall_id = entryId, mode = "hybrid" },
                })
                BotChatter.OnTacticalPlay(botRec.ps, "portal_closed", Config.chatter)
                wroteAny = true
            end
        end
        return wroteAny
    elseif engageAction == 3 and dCfg.hybrid_evade_retreat ~= false then
        -- LOW-HP / SHIELD-BREAK SURVIVAL: Switch Role -> Evade (3) ONCE on entry + ShootAndScoot (1) + Portal Escape!
        botRec.fsm_state = (playType == "ESCAPE") and "HYB_PORTAL_ESC" or "HYB_EVADE"
        if botRec.last_hybrid_role ~= 3 then
            botRec.last_hybrid_role = 3
            Bench.hybrid_evades = Bench.hybrid_evades + 1
            if schema.keys["Role"] == "Enum" then Core.SafeCall(bb, "SetValueAsEnum", CachedFName("Role"), 3) end
            if schema.keys["CombatRole"] == "Enum" then Core.SafeCall(bb, "SetValueAsEnum", CachedFName("CombatRole"), 3) end
            if schema.combat_move_key then Core.SafeCall(bb, "SetValueAsEnum", CachedFName(schema.combat_move_key), 1) end
            if hasMove and schema.keys["MovementTargetLocation"] == "Vector" then
                _reuseVecA.X, _reuseVecA.Y, _reuseVecA.Z = mx, my, mz
                Core.SafeCall(bb, "SetValueAsVector", CachedFName("MovementTargetLocation"), _reuseVecA)
            end
            wroteAny = true
        end
    elseif (engageAction == 1 or engageAction == 2) and dCfg.hybrid_focus_hunt ~= false and preset.focus_hunt ~= false then
        botRec.fsm_state = (engageAction == 2) and "HYB_DUEL" or "HYB_HUNT"
        if botRec.last_hybrid_role == 3 then
            botRec.last_hybrid_role = 0
            if schema.keys["Role"] == "Enum" then Core.SafeCall(bb, "SetValueAsEnum", CachedFName("Role"), 0) end
            if schema.keys["CombatRole"] == "Enum" then Core.SafeCall(bb, "SetValueAsEnum", CachedFName("CombatRole"), 0) end
            if schema.combat_move_key then Core.SafeCall(bb, "SetValueAsEnum", CachedFName(schema.combat_move_key), 0) end
        end

        if targetPawn then
            local pollEnemy = (botRec.last_target_key ~= targetKey) or ((nowClock - (botRec.last_enemy_poll_at or 0.0)) >= 0.40)
            if pollEnemy then
                botRec.last_target_key = targetKey
                botRec.last_enemy_poll_at = nowClock
                local targetPawnAddr = Core.GetAddressKey(targetPawn)
                local targetIsHuman = (targetActor and targetActor.is_bot == false)
                local curEnemy = nil
                local curEnemyAddr = ""
                if schema.keys["CurrentEnemy"] == "Object" then
                    local okE, ce = Core.SafeCall(bb, "GetValueAsObject", CachedFName("CurrentEnemy"))
                    if okE and Core.IsValidObj(ce) then
                        curEnemy = ce
                        curEnemyAddr = Core.GetAddressKey(ce)
                    end
                end

                local wantHumanSnap = targetIsHuman and (engageAction == 2)
                    and (curEnemyAddr ~= targetPawnAddr)
                    and ((nowClock - (botRec.last_enemy_switch_time or 0.0)) >= 2.5)

                if (not curEnemy) or wantHumanSnap then
                    botRec.last_enemy_switch_time = nowClock
                    if schema.keys["CurrentEnemy"] == "Object" then
                        Core.SafeCall(bb, "SetValueAsObject", CachedFName("CurrentEnemy"), targetPawn)
                        wroteAny = true
                    end
                    if engageAction == 2 then
                        Bench.hybrid_duels = Bench.hybrid_duels + 1
                    elseif not curEnemy and hasMove and schema.keys["MovementTargetLocation"] == "Vector"
                        and (nowClock - (botRec.last_move_time or 0.0)) >= 1.5
                    then
                        botRec.last_move_time = nowClock
                        _reuseVecA.X, _reuseVecA.Y, _reuseVecA.Z = mx, my, mz
                        Core.SafeCall(bb, "SetValueAsVector", CachedFName("MovementTargetLocation"), _reuseVecA)
                        Bench.hybrid_hunts = Bench.hybrid_hunts + 1
                        wroteAny = true
                    end
                end
            end
        end
    else
        botRec.fsm_state = (playType ~= "NONE") and ("HYB_" .. playType) or "HYB_ROAM"
        if botRec.last_hybrid_role == 3 then
            botRec.last_hybrid_role = 0
            if schema.keys["Role"] == "Enum" then Core.SafeCall(bb, "SetValueAsEnum", CachedFName("Role"), 0) end
            if schema.keys["CombatRole"] == "Enum" then Core.SafeCall(bb, "SetValueAsEnum", CachedFName("CombatRole"), 0) end
        end
    end

    -- 2) LATCHED Precomputed Map-Portal-Graph + Human Playbook Injection (verified BB_Bot_Main_V2 keys ONLY!)
    --    FIX (BetterBots 2.0): NEVER rewrite PreselectedEntrancePortalWall / PreselectedExitPortalWall every 125ms
    --    while HTN_TraverseNewPortalRoute is executing (check PortalActionStarted + 2.5s latch lock!).
    if playType ~= "NONE" and engageAction ~= 2 then
        local latchLock = tonumber(dCfg.portal_latch_lock_s) or 2.5
        local portalBusy = (nowClock < (botRec.portal_lock_until or 0.0)) and (playType ~= "ESCAPE")
        if not portalBusy and schema.keys["PortalActionStarted"] == "Bool" then
            local okP, started = Core.SafeCall(bb, "GetValueAsBool", CachedFName("PortalActionStarted"))
            if okP and started == true then portalBusy = true end
        end

        if not portalBusy then
            local entryRec = Director.walls_by_id[entryId]
            local exitRec = Director.walls_by_id[exitId]
            local entryWall = (entryRec and Core.IsValidObj(entryRec.obj)) and entryRec.obj or nil
            local exitWall = (exitRec and Core.IsValidObj(exitRec.obj)) and exitRec.obj or nil
            if entryWall and exitWall then
                if schema.keys["AllowPortalActions"] == "Bool" then
                    Core.SafeCall(bb, "SetValueAsBool", CachedFName("AllowPortalActions"), true)
                end
                if schema.keys["AllowCombatPortalActions"] == "Bool" then
                    Core.SafeCall(bb, "SetValueAsBool", CachedFName("AllowCombatPortalActions"), true)
                end

                local wrotePortal = false
                if schema.keys["PreselectedEntrancePortalWall"] == "Object"
                    and Core.SafeCall(bb, "SetValueAsObject", CachedFName("PreselectedEntrancePortalWall"), entryWall)
                then
                    wrotePortal = true
                end
                if schema.keys["PreselectedExitPortalWall"] == "Object"
                    and Core.SafeCall(bb, "SetValueAsObject", CachedFName("PreselectedExitPortalWall"), exitWall)
                then
                    wrotePortal = true
                end
                if schema.keys["TargetPortalWall"] == "Object" then
                    Core.SafeCall(bb, "SetValueAsObject", CachedFName("TargetPortalWall"), entryWall)
                end

                if wrotePortal then
                    botRec.portal_lock_until = nowClock + latchLock
                    wroteAny = true
                    Director.applied_plays = Director.applied_plays + 1
                    State.bb_writes_count = State.bb_writes_count + 1
                    if playType == "FLANK" then Director.applied_flanks = Director.applied_flanks + 1
                    elseif playType == "PEEK" then Director.applied_peeks = Director.applied_peeks + 1
                    elseif playType == "ESCAPE" then Director.applied_escapes = Director.applied_escapes + 1
                    elseif playType == "SHORTCUT" then Director.applied_shortcuts = Director.applied_shortcuts + 1
                    end
                    if Config.debug_tactics_log == true then
                        Log(string.format("[Hybrid] %s [%s] -> %s (entry=#%d, exit=#%d, latched %.1fs)",
                            tostring(botRec.name or botRec.ps_addr), LOD_TIER_NAMES[botRec.lod] or "?",
                            tostring(playType), entryId, exitId, latchLock))
                    end
                end
            end
        end
    end

    return wroteAny
end

local function ApplyCustomCppOrderToBotO1(botRec, nowClock, p)
    local ctrl = botRec.ctrl
    if not Core.IsValidObj(ctrl) or not Core.IsValidObj(botRec.ps) then return end
    local pawn = Core.SafeGet(botRec.ps, "PawnPrivate")
    if not Core.IsValidObj(pawn) then return end

    if not botRec.stock_brain_paused then
        PauseBotStockBrain(botRec)
    end

    local lod = tonumber(p[3]) or 2
    local fsmName = p[4] or "NONE"
    botRec.lod = lod
    botRec.fsm_state = fsmName

    local hasMove = (p[14] == "1")
    local mx, my, mz = tonumber(p[15]) or 0.0, tonumber(p[16]) or 0.0, tonumber(p[17]) or 0.0
    local hasAim = (p[18] == "1")
    local aimYaw, aimPitch = tonumber(p[19]) or 0.0, tonumber(p[20]) or 0.0
    local wantFire = (p[21] == "1")
    local wantReload = (p[22] == "1")
    local portalCmd = tonumber(p[23]) or 0
    local wantMelee = (p[24] == "1")
    local wantJump = (p[25] == "1")
    local wantCrouch = (p[26] == "1")
    local strafeX = tonumber(p[27]) or 0.0
    local strafeY = tonumber(p[28]) or 0.0
    local moveCadenceSec = math.max(0.15, (tonumber(p[29]) or 400) / 1000.0)

    -- 1) Smooth Aiming (tier-paced: Hot=every tick, Warm=250ms, Cold=500ms)
    local cc = Config.custom_cpp or {}
    local aimCadenceSec = (lod == 0) and 0.0
        or ((lod == 1) and ((tonumber(cc.warm_aim_cadence_ms) or 250) / 1000.0)
            or ((tonumber(cc.cold_aim_cadence_ms) or 500) / 1000.0))

    if hasAim and (nowClock - (botRec.last_aim_time or 0.0)) >= aimCadenceSec then
        botRec.last_aim_time = nowClock
        _reuseRot.Pitch, _reuseRot.Yaw, _reuseRot.Roll = aimPitch, aimYaw, 0.0
        if Core.SafeCall(ctrl, "SetControlRotation", _reuseRot) then
            Bench.aim_calls = Bench.aim_calls + 1
        end
    end

    -- 2) Budgeted NavMesh Navigation via AIController:MoveToLocation (never every frame!)
    if hasMove then
        local dx = mx - (botRec.last_move_x or -99999.0)
        local dy = my - (botRec.last_move_y or -99999.0)
        local dz = mz - (botRec.last_move_z or -99999.0)
        local goalMovedSq = dx * dx + dy * dy + dz * dz
        local elapsed = nowClock - (botRec.last_move_time or 0.0)
        if goalMovedSq > 14400.0 or elapsed >= moveCadenceSec then
            botRec.last_move_time = nowClock
            botRec.last_move_x, botRec.last_move_y, botRec.last_move_z = mx, my, mz
            _reuseVecA.X, _reuseVecA.Y, _reuseVecA.Z = mx, my, mz
            -- UE5 AAIController::MoveToLocation(Dest, AcceptanceRadius, bStopOnOverlap, bUsePathfinding, bProjectDestinationToNavigation, bCanStrafe, FilterClass, bAllowPartialPath)
            if Core.SafeCall(ctrl, "MoveToLocation", _reuseVecA, 65.0, true, true, true, true, nil, true) then
                Bench.move_calls = Bench.move_calls + 1
            end
        end
    end

    -- 3) Local strafe / evasive movement impulse during Hot/Warm duels & unstuck
    if (math.abs(strafeX) > 0.1 or math.abs(strafeY) > 0.1) and lod <= 1 then
        local yawRad = aimYaw * (math.pi / 180.0)
        local fwdX, fwdY = math.cos(yawRad), math.sin(yawRad)
        local rightX, rightY = -fwdY, fwdX
        local inX = rightX * strafeX + fwdX * strafeY
        local inY = rightY * strafeX + fwdY * strafeY
        _reuseVecA.X, _reuseVecA.Y, _reuseVecA.Z = inX, inY, 0.0
        Core.SafeCall(pawn, "AddMovementInput", _reuseVecA, 1.0, false)
    end

    -- 4) Auto-Discovered Multi-Spec GAS Ability Actuation (Fire, Reload, Portals, ClosePortal, Melee, Jump, Crouch)
    local pawnAddr = Core.GetAddressKey(pawn)
    local ab = EnsureBotAbilityCache(botRec, pawnAddr)
    local asc = ab and ab.asc or nil
    local psInfo = botRec.ps_addr and State.ps_cache[botRec.ps_addr] or nil
    local activeWeapAddr = psInfo and psInfo.active_weapon_addr or nil

    if p[33] == "1" then
        EmitTacticalEvent("shield_escape", {
            actor = botRec.name, actor_is_bot = true,
            extra = { entry_wall = tonumber(p[5]) or -1, exit_wall = tonumber(p[6]) or -1, mode = "custom_cpp" },
        })
        BotChatter.OnTacticalPlay(botRec.ps, "shield_escape", Config.chatter)
    end

    if wantJump then
        local okJ = (ab and ab.jump and ActivateBotAbility(asc, ab.jump)) or Core.SafeCall(pawn, "Jump")
        if okJ then Bench.ab_jump = Bench.ab_jump + 1 end
    end

    if wantCrouch and not botRec.is_crouched_by_us then
        if Core.SafeCall(pawn, "Crouch", false) then botRec.is_crouched_by_us = true end
    elseif not wantCrouch and botRec.is_crouched_by_us then
        Core.SafeCall(pawn, "UnCrouch", false)
        botRec.is_crouched_by_us = false
    end

    if ab and Core.IsValidObj(asc) then
        -- Cleanly release/cancel held GA_WeaponFire before portal casts, reload, melee, or burst pauses!
        if not wantFire or portalCmd ~= 0 or wantReload or wantMelee then
            CancelActiveBotFire(botRec, asc)
        end

        if portalCmd == 1 and ab.left_portal then
            if ActivateBotAbility(asc, ab.left_portal) then
                Bench.ab_portal = Bench.ab_portal + 1
                Director.applied_plays = Director.applied_plays + 1
            end
        elseif portalCmd == 2 and ab.right_portal then
            if ActivateBotAbility(asc, ab.right_portal) then
                Bench.ab_portal = Bench.ab_portal + 1
                Director.applied_plays = Director.applied_plays + 1
            end
        elseif portalCmd == 3 then
            -- Active Enemy Portal Counterplay: ClosePortal ability OR FirePortal replacement (native <=350 UU)
            local closeEntry = ab.close_portal or ab.left_portal or ab.right_portal
            if closeEntry and ActivateBotAbility(asc, closeEntry) then
                Bench.ab_portal = Bench.ab_portal + 1
                Director.applied_portal_closes = Director.applied_portal_closes + 1
                Director.applied_plays = Director.applied_plays + 1
                EmitTacticalEvent("portal_closed", {
                    actor = botRec.name, actor_is_bot = true,
                    extra = { wall_id = tonumber(p[5]) or -1, mode = "custom_cpp" },
                })
                BotChatter.OnTacticalPlay(botRec.ps, "portal_closed", Config.chatter)
            end
        elseif wantReload and ab.reload_specs and #ab.reload_specs > 0 then
            if ActivateMultiSpecAbility(asc, ab.reload_specs, activeWeapAddr, "Reload") then
                Bench.ab_reload = Bench.ab_reload + 1
            end
        elseif wantMelee and ab.melee then
            if ActivateBotAbility(asc, ab.melee) then
                Bench.ab_melee = Bench.ab_melee + 1
            end
        elseif wantFire and ab.fire_specs and #ab.fire_specs > 0 then
            local okF, firedSpec = ActivateMultiSpecAbility(asc, ab.fire_specs, activeWeapAddr, "Fire")
            if okF then
                botRec.active_fire_spec = firedSpec
                Bench.ab_fire = Bench.ab_fire + 1
            end
        end
    end

    if Config.debug_tactics_log == true and portalCmd ~= 0 then
        Log(string.format("[CustomCpp] %s [%s | %s] PortalCmd=%d (entry=#%s exit=#%s)",
            tostring(botRec.name), LOD_TIER_NAMES[lod] or "?", fsmName, portalCmd, tostring(p[5]), tostring(p[6])))
    end
end

local function GetActiveOrdersPath()
    if Director.fn_get_orders_slot then
        local ok, isSlot1 = pcall(Director.fn_get_orders_slot, true)
        if ok and isSlot1 == true then
            return ORDERS_PATH_1
        end
    end
    return ORDERS_PATH_0
end

local function ConsumeOrdersFromCpp(world, nowClock)
    local text = Core.ReadFile(GetActiveOrdersPath())
    if type(text) ~= "string" or #text == 0 then return end

    local cc = Config.custom_cpp or {}
    local isCustom = (State.effective_brain_mode == "custom_cpp")
    local losBudget = math.max(1, math.floor(tonumber(cc.los_budget_per_tick) or 5))
    -- Auto-scale LOS trace budget in large lobbies (14-24 bots) to protect 4-core CPU frame-times
    if not isCustom then
        losBudget = math.min(losBudget, (State.patched_controller_count >= 12) and 2 or 3)
    elseif State.patched_controller_count >= 18 then
        losBudget = math.min(losBudget, 2)
    elseif State.patched_controller_count >= 12 then
        losBudget = math.min(losBudget, 3)
    end
    local losExecuted = 0

    for line in text:gmatch("[^\r\n]+") do
        local tag = line:sub(1, 2)
        if tag == "H|" then
            local p = SplitPipeFast(line, _reuseSplit)
            if #p >= 7 then
                local seq = tonumber(p[2]) or 0
                if seq <= Director.last_orders_seq then return end
                Director.last_orders_seq = seq
                Director.hot_bots = tonumber(p[4]) or 0
                Director.warm_bots = tonumber(p[5]) or 0
                Director.cold_bots = tonumber(p[6]) or 0
                Director.last_compute_us = tonumber(p[7]) or 0.0
            end
        elseif tag == "O|" then
            local p = SplitPipeFast(line, _reuseSplit)
            if #p >= 13 then
                local botRec = State.patched_controllers[p[2]]
                if botRec then
                    if isCustom and #p >= 29 then
                        ApplyCustomCppOrderToBotO1(botRec, nowClock, p)
                    else
                        ApplyHybridOrderToBotO1(botRec, nowClock, p)
                    end
                end
            end
        elseif tag == "L|" and (isCustom or State.effective_brain_mode == "hybrid") and losExecuted < losBudget then
            local p = SplitPipeFast(line, _reuseSplit)
            if #p >= 9 then
                losExecuted = losExecuted + 1
                ExecuteBudgetedLosTrace(
                    world, p[2], p[3],
                    tonumber(p[4]) or 0.0, tonumber(p[5]) or 0.0, tonumber(p[6]) or 0.0,
                    tonumber(p[7]) or 0.0, tonumber(p[8]) or 0.0, tonumber(p[9]) or 0.0
                )
            end
        end
    end
end

local function PollCppDirectorResponsesO1(world, nowClock)
    if not Director.started then return end
    if Director.ram_ipc then
        if Director.fn_has_map_ready and Director.fn_has_map_ready(true) == true then
            HandleMapReadyFromCpp()
        end
        if Director.fn_has_orders and Director.fn_has_orders(true) == true then
            ConsumeOrdersFromCpp(world, nowClock)
        end
    else
        if not Director.map_loaded and Core.FileExists(MAP_READY_PATH) then HandleMapReadyFromCpp() end
        local oPath = GetActiveOrdersPath()
        if Core.FileExists(oPath) then ConsumeOrdersFromCpp(world, nowClock) end
    end
end

--------------------------------------------------------------------------------
-- 9. Clean Restore & Match Reset
--------------------------------------------------------------------------------

local function RestoreAllUnlockedState(reason)
    ResumeAllStockBrains()
    BotSkins.Restore()

    for addr, orig in pairs(State.orig_portal_opts) do
        if Core.IsValidObj(orig.obj) then
            if orig.bAllowPortalActions ~= nil then Core.SafeSet(orig.obj, "bAllowPortalActions", orig.bAllowPortalActions) end
            if orig.bAllowCombatPortalActions ~= nil then Core.SafeSet(orig.obj, "bAllowCombatPortalActions", orig.bAllowCombatPortalActions) end
            if orig.MinRoundDuration ~= nil then Core.SafeSet(orig.obj, "MinRoundDuration", orig.MinRoundDuration) end
            if orig.MinPawnLifetime ~= nil then Core.SafeSet(orig.obj, "MinPawnLifetime", orig.MinPawnLifetime) end
        end
        State.orig_portal_opts[addr] = nil
    end
    for addr, orig in pairs(State.orig_map_settings) do
        if Core.IsValidObj(orig.obj) and orig.bSkip ~= nil then
            local s = Core.SafeGet(orig.obj, "Settings")
            if s ~= nil then SafeSetField(s, "bSkipMinRoundDurationPortalAllowanceTimeout", orig.bSkip) end
        end
        State.orig_map_settings[addr] = nil
    end
    for addr, orig in pairs(State.orig_ftue_opts) do
        if Core.IsValidObj(orig.obj) then
            if orig.bEnabled ~= nil then Core.SafeSet(orig.obj, "bEnabled", orig.bEnabled) end
            if orig.bAllowPowerWeapons ~= nil then Core.SafeSet(orig.obj, "bAllowPowerWeapons", orig.bAllowPowerWeapons) end
            if orig.bInvalidateHills ~= nil then Core.SafeSet(orig.obj, "bInvalidateGoalLocationsOnHillsDuringHillEvasion", orig.bInvalidateHills) end
        end
        State.orig_ftue_opts[addr] = nil
    end
    for addr, orig in pairs(State.orig_adaptive_opts) do
        if Core.IsValidObj(orig.obj) then
            if orig.Strategy ~= nil then Core.SafeSet(orig.obj, "Strategy", orig.Strategy) end
            local dr = Core.SafeGet(orig.obj, "DifficultyRange")
            if dr ~= nil then
                if orig.DiffX ~= nil then SafeSetField(dr, "X", orig.DiffX) end
                if orig.DiffY ~= nil then SafeSetField(dr, "Y", orig.DiffY) end
            end
            local ms = Core.SafeGet(orig.obj, "MatchScore")
            if ms ~= nil then
                if orig.MatchAdjust ~= nil then SafeSetField(ms, "bAdjustDifficultyByMatchScore", orig.MatchAdjust) end
                local h, nh = SafeGetField(ms, "HumanTeamBots"), SafeGetField(ms, "NonHumanTeamBots")
                if h ~= nil and orig.HumanAllow ~= nil then SafeSetField(h, "bAllowAdjustment", orig.HumanAllow) end
                if nh ~= nil and orig.NonHumanAllow ~= nil then SafeSetField(nh, "bAllowAdjustment", orig.NonHumanAllow) end
            end
            local fa = Core.SafeGet(orig.obj, "FlatAdjustment")
            if fa ~= nil and orig.FlatApply ~= nil then SafeSetField(fa, "bApplyFlatDifficultyAdjustment", orig.FlatApply) end
            if orig.InitByEnemySkill ~= nil then Core.SafeSet(orig.obj, "bInitialiseDifficultyByEnemySkill", orig.InitByEnemySkill) end
            if orig.UpdateInterval ~= nil then Core.SafeSet(orig.obj, "UpdateInterval", orig.UpdateInterval) end
            if orig.TimeBeforeStart ~= nil then Core.SafeSet(orig.obj, "TimeBeforeStartingAdaptiveDifficulty", orig.TimeBeforeStart) end
            if orig.OnlyTickOnKD ~= nil then Core.SafeSet(orig.obj, "bOnlyTickOnKillDeathSpreadChange", orig.OnlyTickOnKD) end
            if orig.UpwardMult ~= nil then Core.SafeSet(orig.obj, "KillDeathRatioUpwardStepMultiplier", orig.UpwardMult) end
            if orig.DownwardMult ~= nil then Core.SafeSet(orig.obj, "KillDeathRatioDownwardStepMultiplier", orig.DownwardMult) end
        end
        State.orig_adaptive_opts[addr] = nil
    end
    for addr, orig in pairs(State.orig_diff_scaling) do
        if Core.IsValidObj(orig.obj) then
            local rr = Core.SafeGet(orig.obj, "RandomisationRange")
            if rr ~= nil then
                if orig.RandX ~= nil then SafeSetField(rr, "X", orig.RandX) end
                if orig.RandY ~= nil then SafeSetField(rr, "Y", orig.RandY) end
            end
        end
        State.orig_diff_scaling[addr] = nil
    end
    for addr, orig in pairs(State.orig_bot_spawning) do
        if Core.IsValidObj(orig.obj) and orig.TagName ~= nil then
            local dt = Core.SafeGet(orig.obj, "Difficulty")
            if dt ~= nil then SafeSetField(dt, "TagName", orig.TagName) end
        end
        State.orig_bot_spawning[addr] = nil
    end
    for addr, orig in pairs(State.orig_controllers) do
        if Core.IsValidObj(orig.ctrl) then
            if orig.RegularRotationRate ~= nil then Core.SafeSet(orig.ctrl, "RegularRotationRate", orig.RegularRotationRate) end
            if orig.bShouldSmoothControlRotation ~= nil then Core.SafeSet(orig.ctrl, "bShouldSmoothControlRotation", orig.bShouldSmoothControlRotation) end
            if orig.ControlRotationTargetMargin ~= nil then Core.SafeSet(orig.ctrl, "ControlRotationTargetMargin", orig.ControlRotationTargetMargin) end
            if orig.bControlRotationMatchesFocalPoint ~= nil then Core.SafeSet(orig.ctrl, "bControlRotationMatchesFocalPoint", orig.bControlRotationMatchesFocalPoint) end
            if orig.bAllowControlRotationPitchWithoutFocus ~= nil then Core.SafeSet(orig.ctrl, "bAllowControlRotationPitchWithoutFocus", orig.bAllowControlRotationPitchWithoutFocus) end
        end
        State.orig_controllers[addr] = nil
    end

    State.patched_controllers = {}
    State.patched_controller_count = 0
    State.match_options_applied = false
    if reason then Log("Restored stock bot settings (" .. tostring(reason) .. ").") end
end

local function ClearMatchTransientState(flushReason)
    -- Flush Human Playbook ONLY on match end / map transition (ZERO combat disk I/O!)
    if State.active_map_key and #State.active_map_key > 0 then
        local saved = BotPlaybook.FlushToDisk(flushReason or "match_end", Config.playbook, false)
        if saved and Director.started and Director.fn_notify_playbook then
            pcall(Director.fn_notify_playbook)
        end
    end
    State.ai_subsystem = nil
    State.ai_sub_scanned_for_gs = ""
    State.match_options_applied = false
    State.match_reverify_stage = 0
    State.ability_hook_verified = false
    State.ability_check_started_at = 0.0
    State.first_live_bot_pawn_at = 0.0
    State.fallback_reason = ""
    State.objectives_scanned_for_gs = ""
    State.item_pads_scanned_for_gs = ""
    State.is_slayer_mode = false
    State.logged_bot_ctrl_cls = false
    State.logged_fire_diag = false
    State.wall_resolve_retry_done = false
    State.orig_portal_opts = {}
    State.orig_map_settings = {}
    State.orig_ftue_opts = {}
    State.orig_adaptive_opts = {}
    State.orig_diff_scaling = {}
    State.orig_bot_spawning = {}
    State.orig_htn_perf = {}
    State.orig_controllers = {}
    State.bb_schemas = {}
    State.ps_cache = {}
    State.ps_by_pawn_addr = {}
    State.patched_controllers = {}
    State.patched_controller_count = 0
    State.actors_by_key = {}
    _reuseActorEntries = {}
    State.bb_writes_count = 0
    Bench.paused_htn_count = 0
    BotRenamer.ResetMatchState()
    BotChatter.ResetMatchState()
    ResetDirectorMatchState()
    ResetBenchCounters()
end

--------------------------------------------------------------------------------
-- 10. Telemetry & Benchmarks (`betterbots_bench`, `betterbots_director_stats`, `betterbots_inspect`)
--------------------------------------------------------------------------------

local function RequestFreshDirectorStats()
    if Director.started and Director.fn_request_stats then
        pcall(Director.fn_request_stats)
    end
end

local function RunBenchmarkReport(replyInChat)
    RequestFreshDirectorStats()
    local st = Core.ReadJsonFile(STATS_PATH)
    local elapsed = math.max(1.0, os.clock() - (Bench.started_at > 0 and Bench.started_at or os.clock()))
    local losPerSec = Bench.los_traces / elapsed
    local avgUs = (st and tonumber(st.avg_compute_us)) or Director.last_compute_us
    local maxUs = (st and tonumber(st.max_compute_us)) or Director.last_compute_us
    local hot = (st and tonumber(st.hot_bots)) or Director.hot_bots
    local warm = (st and tonumber(st.warm_bots)) or Director.warm_bots
    local cold = (st and tonumber(st.cold_bots)) or Director.cold_bots
    local pPerMin = (st and tonumber(st.portal_maneuvers_per_min)) or ((Director.applied_plays / elapsed) * 60.0)
    local pTotal = (st and tonumber(st.plays_total)) or Director.applied_plays
    local unstucks = (st and tonumber(st.unstuck_recoveries)) or 0
    local clumps = (st and tonumber(st.clump_blocks)) or 0
    local pbSum = BotPlaybook.GetSummary()
    local skSum = BotSkins.GetSummary()

    Log("================================================================")
    Log("=== BetterBots 2.0 BENCHMARK & TELEMETRY ===")
    Log("================================================================")
    Log(string.format("  Active brain_mode: %s | SkillPreset=%s (config=%s | mode='%s' | fallback='%s')",
        tostring(State.effective_brain_mode), tostring(State.active_skill_preset), tostring(Config.brain_mode),
        tostring(State.active_mode_name), #State.fallback_reason > 0 and State.fallback_reason or "none"))
    Log(string.format("  AI-LOD Bots: Hot=%d | Warm=%d | Cold=%d | StockHTNPaused=%d | Tracked=%d | LivePortals=%d",
        hot, warm, cold, Bench.paused_htn_count, State.patched_controller_count, Director.live_portal_count))
    Log(string.format("  Lua GameThread Actuation: avg=%.3f ms | last=%.3f ms | peak=%.3f ms (%d samples)",
        Bench.gt_avg_ms, Bench.gt_last_ms, Bench.gt_max_ms, Bench.tick_samples))
    Log(string.format("  C++ Worker Compute:       avg=%.1f us | last=%.1f us | peak=%.1f us (BELOW_NORMAL)",
        avgUs, Director.last_compute_us, maxUs))
    Log(string.format("  Budgeted LOS Traces:      %.1f traces/sec (total=%d, backend=%s)",
        losPerSec, Bench.los_traces, tostring(Bench.los_backend)))
    Log(string.format("  Hybrid Tactical Steering: Hunts=%d | DuelLocks=%d | LowHPEvades=%d | PortalCloses=%d | AppliedPortals=%d",
        Bench.hybrid_hunts, Bench.hybrid_duels, Bench.hybrid_evades, Director.applied_portal_closes, Director.applied_plays))
    Log(string.format("  Portal Maneuvers:         %.1f / min (total=%d | AntiClump=%d | Map='%s' [%s, %d/%d walls])",
        pPerMin, pTotal, clumps, tostring(State.active_map_key), tostring(Director.map_source),
        Director.map_resolved_walls, Director.map_wall_count))
    Log(string.format("  Human Playbook & Skins:   Pairs=%d Hotspots=%d (Trav=%d PKills=%d) | SkinsAssigned=%d Pools=%d",
        pbSum.pair_count, pbSum.hotspot_count, pbSum.session_traversals, pbSum.session_portal_kills,
        skSum.assigned_bots, skSum.loadout_assets_patched))
    Log(string.format("  Unstuck Recoveries:       %d | MoveTo=%d | Aim=%d | Events=%d",
        unstucks, Bench.move_calls, Bench.aim_calls, EventBus.total))
    Log(string.format("  GAS Ability Triggers:     Fire=%d | Reload=%d | Portal=%d | Melee=%d | Jump=%d (hookVerified=%s, backend=%s)",
        Bench.ab_fire, Bench.ab_reload, Bench.ab_portal, Bench.ab_melee, Bench.ab_jump,
        tostring(State.ability_hook_verified), tostring(Bench.ab_backend)))
    Log("================================================================")

    if replyInChat then
        NotifyChat(string.format(
            "Bench [%s/%s]: LOD=%dH/%dW/%dC | LuaGT=%.2fms | C++=%.0fus | Portals=%d (Live=%d) | PB=%dp/%dh | Skins=%d | Ev=%d",
            tostring(State.effective_brain_mode), tostring(State.active_skill_preset), hot, warm, cold,
            Bench.gt_avg_ms, avgUs, Director.applied_plays, Director.live_portal_count,
            pbSum.pair_count, pbSum.hotspot_count, skSum.assigned_bots, EventBus.total
        ))
    end
end

local function RunDirectorStats(replyInChat)
    RequestFreshDirectorStats()
    local st = Core.ReadJsonFile(STATS_PATH)
    local mapName = (st and st.map_name) or State.active_map_key or "<none>"
    local walls = (st and tonumber(st.wall_count)) or Director.map_wall_count
    local fromCache = (st and st.loaded_from_cache == true) or (Director.map_source == "CACHE")
    local loadMs = (st and tonumber(st.graph_load_ms)) or Director.map_load_ms
    local avgUs = (st and tonumber(st.avg_compute_us)) or Director.last_compute_us
    local hot = (st and tonumber(st.hot_bots)) or Director.hot_bots
    local warm = (st and tonumber(st.warm_bots)) or Director.warm_bots
    local cold = (st and tonumber(st.cold_bots)) or Director.cold_bots
    local pFlank = (st and tonumber(st.plays_flank)) or Director.applied_flanks
    local pPeek = (st and tonumber(st.plays_peek)) or Director.applied_peeks
    local pEsc = (st and tonumber(st.plays_escape)) or Director.applied_escapes
    local pShort = (st and tonumber(st.plays_shortcut)) or Director.applied_shortcuts
    local pClose = (st and tonumber(st.plays_portal_close)) or Director.applied_portal_closes
    local pTotal = (st and tonumber(st.plays_total)) or Director.applied_plays
    local pbSum = BotPlaybook.GetSummary()
    local skSum = BotSkins.GetSummary()

    Log("================================================================")
    Log("=== BetterBots 2.0 C++ AI DIRECTOR STATS ===")
    Log("================================================================")
    Log(string.format("  Mode=%s | DLL=%s (ramIPC=%s) | Map='%s' [%s %.2fms] | Walls=%d (%d resolved) | LivePortals=%d",
        tostring(State.effective_brain_mode), Director.started and "ACTIVE" or "OFFLINE", tostring(Director.ram_ipc),
        tostring(mapName), fromCache and "CACHE" or Director.map_source, loadMs,
        walls, Director.map_resolved_walls, Director.live_portal_count))
    Log(string.format("  C++=%.1f us avg | LuaGT=%.3f ms avg | LOD=%dH/%dW/%dC | Plays=%d (F=%d P=%d E=%d S=%d Close=%d)",
        avgUs, Bench.gt_avg_ms, hot, warm, cold, pTotal, pFlank, pPeek, pEsc, pShort, pClose))
    Log(string.format("  Playbook: pairs=%d hotspots=%d | Skins: bots=%d assets=%d | Events=%d",
        pbSum.pair_count, pbSum.hotspot_count, skSum.assigned_bots, skSum.loadout_assets_patched, EventBus.total))
    Log("================================================================")

    if replyInChat then
        NotifyChat(string.format(
            "Stats [%s]: Map=%s (%d walls) | C++=%.0fus | Lua=%.2fms | LOD=%dH/%dW/%dC | Plays=%d (F=%d P=%d E=%d C=%d) | PB=%dp | Skins=%d",
            tostring(State.effective_brain_mode), tostring(mapName), walls,
            avgUs, Bench.gt_avg_ms, hot, warm, cold, pTotal, pFlank, pPeek, pEsc, pClose, pbSum.pair_count, skSum.assigned_bots
        ))
    end
end

local INSPECT_BB_KEYS = {
    "AllowCombat", "AllowPortalActions", "AllowCombatPortalActions", "AllowTacticalDecisions",
    "CombatMovementStrategy", "Role", "CurrentEnemy", "HasEquippedWeapon", "EquippedAmmoCount",
    "IsReloading", "CustomFocusLocation", "PortalActionStarted",
    "PreselectedEntrancePortalWall", "PreselectedExitPortalWall", "TargetPortalWall",
    "SelfHealth", "IsMovementStuck",
}

local function RunInspect(replyInChat)
    local gs = EngineCtx:GetGameState(true)
    local world = EngineCtx:GetWorld(true)
    local opts = CollectMatchAIGameOptions(gs, true)

    Log("================================================================")
    Log("=== BetterBots (Stage 3) LIVE AI INSPECT ===")
    Log("================================================================")
    Log(string.format("  Mode=%s | GameVariant='%s' | Fallback='%s' | TrackedBots=%d | PausedHTN=%d | HookOK=%s",
        tostring(State.effective_brain_mode), tostring(State.active_mode_name),
        #State.fallback_reason > 0 and State.fallback_reason or "none",
        State.patched_controller_count, Bench.paused_htn_count, tostring(State.ability_hook_verified)))

    local aiSub = ResolveAISubsystem(world, true)
    Log("  AISubsystem: " .. (Core.IsValidObj(aiSub) and Core.GetObjFullName(aiSub) or "<not found>"))
    Log(string.format("  SkillPreset=%s | PortalOptions (%d) | AdaptiveDiff (%d) | FTUE (%d) | BotSpawning (%d) | HTNPerf (%d)",
        tostring(State.active_skill_preset), #opts.portal, #opts.adaptive, #opts.ftue, #opts.bot_spawning, #opts.htn_perf))

    -- Live 1047 Difficulty Diagnostics (ActiveDifficultyScaling + BotSpawning + DifficultyDebugState)
    if Core.IsValidObj(aiSub) then
        local dc = Core.SafeGet(aiSub, "ActiveDifficultyScaling")
        if Core.IsValidObj(dc) then
            local rr = Core.SafeGet(dc, "RandomisationRange")
            local paramNames = {}
            local paramsMap = Core.SafeGet(dc, "Parameters")
            if paramsMap ~= nil then
                local pEntries = SnapshotTMap(paramsMap)
                for i = 1, #pEntries do
                    local kTag = pEntries[i] and pEntries[i].key or nil
                    if kTag ~= nil then
                        paramNames[#paramNames + 1] = FormatGameplayTag(kTag)
                    end
                end
            end
            Log(string.format("  ActiveDifficultyScaling: Rand=%s | Params(%d)=[%s]",
                FormatVec2(rr), #paramNames, table.concat(paramNames, ", ")))
        end
        local dbgComp = Core.SafeGet(aiSub, "GameStateDebugComponent")
        if Core.IsValidObj(dbgComp) then
            local ds = Core.SafeGet(dbgComp, "DifficultyDebugState")
            if ds ~= nil then
                Log(string.format("  LiveDifficultyDebug: BaseScalar=%.2f | CurKDDiff=%.2f | AvgKDDiff=%.2f | Strategy=%s",
                    tonumber(SafeGetField(ds, "ActiveBaseDifficultyScalar")) or -1,
                    tonumber(SafeGetField(ds, "CurrentKillDeathDifficulty")) or -1,
                    tonumber(SafeGetField(ds, "AverageKillDeathDifficulty")) or -1,
                    tostring(SafeGetField(ds, "ActiveAdaptiveDifficultyStrategy"))))
            end
        end
    end
    for i = 1, #opts.bot_spawning do
        local bs = opts.bot_spawning[i]
        if Core.IsValidObj(bs) then
            Log(string.format("  BotSpawning[%d]: Difficulty=%s | MaxBots=%s",
                i, FormatGameplayTag(Core.SafeGet(bs, "Difficulty")), tostring(Core.SafeGet(bs, "MaxBots"))))
        end
    end

    local shown = 0
    local sampleMax = math.max(1, math.floor(tonumber(Config.inspect_sample_count) or 5))
    for _, rec in pairs(State.patched_controllers) do
        if shown >= sampleMax then break end
        if rec and Core.IsValidObj(rec.ctrl) then
            shown = shown + 1
            local ab = rec.ab_cache
            Log(string.format("  [Bot %d: %s | LOD=%s | FSM=%s | HTNPaused=%s] Abilities: Fire=%s Reload=%s LP=%s RP=%s Melee=%s (specs=%d)",
                shown, tostring(rec.name), LOD_TIER_NAMES[rec.lod] or "?", tostring(rec.fsm_state or "HTN"),
                tostring(rec.stock_brain_paused == true),
                tostring(ab and ab.fire ~= nil), tostring(ab and ab.reload ~= nil),
                tostring(ab and ab.left_portal ~= nil), tostring(ab and ab.right_portal ~= nil),
                tostring(ab and ab.melee ~= nil), ab and ab.total_specs or 0))
            local bb = Core.SafeGet(rec.ctrl, "Blackboard")
            if Core.IsValidObj(bb) then
                local schema = GetOrBuildBlackboardSchema(bb)
                if schema then
                    local vals = {}
                    for kIdx = 1, #INSPECT_BB_KEYS do
                        local kName = INSPECT_BB_KEYS[kIdx]
                        if schema.keys[kName] then
                            vals[#vals + 1] = kName .. "=" .. ReadBlackboardKeyFormatted(bb, kName, schema.keys[kName])
                        end
                    end
                    Log("      [BB]: " .. table.concat(vals, " | "))
                end
            end
        end
    end
    Log("================================================================")
    if replyInChat then
        NotifyChat(string.format("Inspect [%s]: Bots=%d | HTNoff=%d | FireHook=%s | Walls=%d (full dump in UE4SS.log)",
            tostring(State.effective_brain_mode), State.patched_controller_count,
            Bench.paused_htn_count, tostring(State.ability_hook_verified), Director.map_wall_count))
    end
end

--------------------------------------------------------------------------------
-- 11. Config Loading, Console & ChatBus Commands
--------------------------------------------------------------------------------

local function ReloadConfig(reason)
    Config = HydrateConfigAliases(Core.LoadJsonConfig(MOD_DIR .. "config.json", DEFAULT_CONFIG, Log))
    local phrasesData = Core.LoadJsonConfig(MOD_DIR .. "phrases.json", {}, Log)
    local namesData = Core.LoadJsonConfig(MOD_DIR .. "bot_names.json", { fixed_names = {}, random_names = {} }, Log)
    BotChatter.SetPhrases(phrasesData)
    BotRenamer.SetNamesData(namesData)

    local targetMode = GetDesiredBrainMode()
    if reason == "startup" then
        State.effective_brain_mode = targetMode
    end
    Log(string.format("(%s) Config loaded (enabled=%s, brain_mode=%s, skill=%s, playbook=%s, skins=%s, chatter=%s, names=%d, losK=%d).",
        tostring(reason), tostring(Config.enabled ~= false), tostring(targetMode), tostring(Config.skill_preset),
        tostring(Config.playbook and Config.playbook.enabled ~= false),
        tostring(Config.skins and Config.skins.enabled ~= false),
        tostring(Config.chatter and Config.chatter.enabled ~= false),
        #(namesData.random_names or {}),
        math.floor(tonumber(Config.custom_cpp and Config.custom_cpp.los_budget_per_tick) or 5)))

    if reason ~= "startup" then
        RestoreAllUnlockedState("config reload (" .. tostring(reason) .. ")")
        if Config.enabled ~= false then
            ApplyBrainModeTransition(targetMode, "reload", false)
            local gs = EngineCtx:GetGameState(false)
            if Core.IsValidObj(gs) and (Config.host_only == false or EngineCtx:IsListenServerHost(false)) then
                ApplyMatchLevelUnlockers(gs, false, "reload")
                if Config.skins and Config.skins.enabled ~= false then
                    BotSkins.OnMatchStart(Config.skins)
                end
            end
        end
    else
        SyncDirectorConfigToCpp()
    end
end

local function TriggerManualMapScan(replyInChat)
    local gs = EngineCtx:GetGameState(true)
    if not Core.IsValidObj(gs) then
        if replyInChat then NotifyChat("No active match — enter a match before scanning map.")
        else Log("scan_map: No active match GameState.") end
        return
    end
    if not Director.started then StartNativeDirector() end
    local rawPath = EngineCtx:GetCurrentMapPath() or ""
    local mapKey = SanitizeMapKey(rawPath, EngineCtx:GetCurrentMapDisplayName())
    State.active_map_key = mapKey
    State.active_map_raw_path = rawPath
    local wc, sc, oc = ScanCurrentMapPortalGraph(mapKey, rawPath)
    Core.RecordEvent(MOD_NAME, "map_scan", { map = mapKey, walls = wc, spawns = sc, objectives = oc })
    if replyInChat then
        NotifyChat(string.format("Scanned map '%s': %d walls, %d spawns, %d objectives -> maps/%s.json.", mapKey, wc, sc, oc, mapKey))
    end
end

local function ApplySkillPresetLive(presetName, reason, replyInChat)
    local norm = NormalizeSkillPreset(presetName)
    if not norm then
        if replyInChat then NotifyChat("Unknown skill preset. Use: /bb skill casual|competitive|sweaty|pro") end
        return false
    end
    State.skill_override = norm
    State.active_skill_preset = norm
    SyncDirectorConfigToCpp()
    local gs = EngineCtx:GetGameState(false)
    if Core.IsValidObj(gs) then
        ApplyMatchLevelUnlockers(gs, true, "skill_" .. norm)
    end
    for _, rec in pairs(State.patched_controllers) do
        if rec and Core.IsValidObj(rec.ctrl) then
            TuneController(rec.ctrl)
        end
    end
    local p = SKILL_PRESETS[norm]
    local msg = string.format("Bot skill set to '%s' (Diff=%.2f-%.2f, FlatBoost=+%.1f, Rot=%.0fdeg/s, HumanFocus=%.2f, PortalCD=%.1fs, EvadeHP=%.0f%%).",
        norm, p.min_diff, p.max_diff, p.flat_boost or 0.0, p.rot_rate, p.human_focus, p.portal_cd, p.escape_hp * 100.0)
    Core.RecordEvent(MOD_NAME, "skill_preset", { preset = norm, reason = tostring(reason) })
    if replyInChat then NotifyChat(msg) else Log(msg) end
    return true
end

local function BuildInspectSnapshot()
    RequestFreshDirectorStats()
    local botsSample = {}
    local shown = 0
    local sampleMax = math.max(1, math.floor(tonumber(Config.inspect_sample_count) or 5))
    for _, rec in pairs(State.patched_controllers) do
        if shown >= sampleMax then break end
        if rec and Core.IsValidObj(rec.ctrl) then
            shown = shown + 1
            local ab = rec.ab_cache
            local info = rec.ps_addr and State.ps_cache[rec.ps_addr] or nil
            botsSample[#botsSample + 1] = {
                name = tostring(rec.name),
                lod = LOD_TIER_NAMES[rec.lod] or "?",
                fsm_state = tostring(rec.fsm_state or "HTN"),
                htn_paused = rec.stock_brain_paused == true,
                weapon_class = info and info.weapon_class or 0,
                abilities = {
                    fire_specs = (ab and ab.fire_specs) and #ab.fire_specs or 0,
                    reload_specs = (ab and ab.reload_specs) and #ab.reload_specs or 0,
                    left_portal = (ab and ab.left_portal ~= nil) == true,
                    right_portal = (ab and ab.right_portal ~= nil) == true,
                    close_portal = (ab and ab.close_portal ~= nil) == true,
                    melee = (ab and ab.melee ~= nil) == true,
                    total_specs = ab and ab.total_specs or 0,
                },
            }
        end
    end

    return {
        version = "2.0.0",
        config = {
            enabled = Config.enabled ~= false,
            host_only = Config.host_only ~= false,
            brain_mode = tostring(Config.brain_mode or "hybrid"),
            skill_preset = tostring(State.active_skill_preset),
            portal_graph_enabled = Config.portal_graph_enabled ~= false,
            ai_lod_enabled = Config.ai_lod_enabled ~= false,
            poll_interval_ms = tonumber(Config.poll_interval_ms) or 125,
            playbook_enabled = Config.playbook and Config.playbook.enabled ~= false or false,
            skins_enabled = Config.skins and Config.skins.enabled ~= false or false,
        },
        state = {
            effective_brain_mode = tostring(State.effective_brain_mode),
            active_mode_name = tostring(State.active_mode_name),
            active_map_key = tostring(State.active_map_key),
            fallback_reason = tostring(State.fallback_reason or ""),
            tracked_bots = State.patched_controller_count,
            paused_htn = Bench.paused_htn_count,
            ability_hook_verified = State.ability_hook_verified == true,
            director_started = Director.started == true,
            map_loaded = Director.map_loaded == true,
            map_wall_count = Director.map_wall_count,
            map_resolved_walls = Director.map_resolved_walls,
            map_source = tostring(Director.map_source or ""),
            live_portals = Director.live_portal_count,
            portal_closes = Director.applied_portal_closes,
        },
        bench = {
            tick_samples = Bench.tick_samples,
            gt_last_ms = tonumber(string.format("%.3f", Bench.gt_last_ms or 0)),
            gt_avg_ms = tonumber(string.format("%.3f", Bench.gt_avg_ms or 0)),
            gt_max_ms = tonumber(string.format("%.3f", Bench.gt_max_ms or 0)),
            cpp_last_us = tonumber(string.format("%.1f", Director.last_compute_us or 0)),
        },
        playbook = BotPlaybook.GetSummary(),
        skins = BotSkins.GetSummary(),
        renamer = BotRenamer.GetSummary(),
        chatter = BotChatter.GetSummary(),
        events = {
            total = EventBus.total,
            counts = EventBus.counts,
            recent = EventBus.ring,
        },
        sample_bots = botsSample,
    }
end

local function BuildCurrentRenamerEntries(gs)
    local entries = {}
    local pa = Core.IsValidObj(gs) and Core.SafeGet(gs, "PlayerArray") or nil
    if not pa then return entries end
    local snap = Core.SnapshotTArray(pa)
    local now = os.clock()
    for i = 1, #snap do
        local ps = snap[i]
        if Core.IsValidObj(ps) and not Core.IsCDO(ps) then
            local info = ResolvePlayerStateInfoO1(ps, now)
            local rec = (info.is_bot and info.ctrl_addr) and State.patched_controllers[info.ctrl_addr] or nil
            entries[#entries + 1] = {
                ps = ps, ps_addr = info.ps_addr, ctrl = info.ctrl,
                is_bot = info.is_bot, info = info, rec = rec,
            }
        end
    end
    return entries
end

local function CollectLiveBotPSList()
    local out = {}
    for _, rec in pairs(State.patched_controllers) do
        if rec and Core.IsValidObj(rec.ps) then
            out[#out + 1] = rec.ps
        end
    end
    return out
end

local function HandleChatSubcommand(act)
    Config.chatter = Config.chatter or {}
    if act == "on" then
        Config.chatter.enabled = true
        Core.RecordEvent(MOD_NAME, "chatter_toggle", { enabled = true })
        NotifyChat("Bot chatter ENABLED.")
    elseif act == "off" then
        Config.chatter.enabled = false
        Core.RecordEvent(MOD_NAME, "chatter_toggle", { enabled = false })
        NotifyChat("Bot chatter DISABLED.")
    elseif act == "test" then
        local bots = CollectLiveBotPSList()
        if #bots == 0 then
            NotifyChat("No live bots in match for test chat line.")
            return
        end
        local ok, bName = BotChatter.TriggerTestLine(bots, Config.chatter)
        if ok then
            NotifyChat("Triggered test chat line for bot '" .. tostring(bName) .. "'.")
        else
            NotifyChat("Could not schedule test message (check phrases.json / chatter.enabled).")
        end
    else
        local cs = BotChatter.GetSummary()
        local rs = BotRenamer.GetSummary()
        NotifyChat(string.format("Bot chat: enabled=%s | sent=%d | renamed=%d | usage: /bots chat [on|off|test]",
            tostring(Config.chatter.enabled ~= false), cs.total_sent, rs.renamed_count))
    end
end

local function HandleNamesSubcommand()
    local gs = EngineCtx:GetGameState(true)
    if not Core.IsValidObj(gs) then
        NotifyChat("No active match GameState.")
        return
    end
    local entries = BuildCurrentRenamerEntries(gs)
    local n = BotRenamer.ApplyToEntries(entries, Config.renamer, true)
    Core.RecordEvent(MOD_NAME, "force_rename", { count = tonumber(n) or 0 })
    NotifyChat(string.format("Renamed %d bot(s).", n))
end

local function HandleBotsSlashCommand(args)
    local sub = (args and args[1] and tostring(args[1]):lower()) or "status"
    if sub == "" then sub = "status" end

    if sub == "mode" then
        local target = args[2]
        if not target then
            NotifyChat(string.format("Current brain_mode='%s' | skill='%s' (usage: /bb mode hybrid|custom|vanilla)",
                tostring(State.effective_brain_mode), tostring(State.active_skill_preset)))
            return
        end
        local norm = NormalizeBrainMode(target)
        if not norm then
            NotifyChat("Unknown mode '" .. tostring(target) .. "'. Use: hybrid | custom | vanilla")
            return
        end
        State.mode_override = norm
        Core.RecordEvent(MOD_NAME, "mode_change", { mode = norm })
        ApplyBrainModeTransition(norm, "command", true)
    elseif sub == "skill" then
        local target = args[2]
        if not target then
            NotifyChat(string.format("Current skill='%s' (usage: /bb skill casual|competitive|sweaty|pro)", tostring(State.active_skill_preset)))
            return
        end
        ApplySkillPresetLive(target, "command", true)
    elseif sub == "skins" then
        local act = (args[2] and tostring(args[2]):lower()) or "status"
        Config.skins = Config.skins or {}
        if act == "on" then
            Config.skins.enabled = true
            local n = BotSkins.OnMatchStart(Config.skins)
            NotifyChat(string.format("Bot skins ENABLED (pools=%d; new outfits apply on spawn).", n))
        elseif act == "off" then
            Config.skins.enabled = false
            BotSkins.Restore()
            NotifyChat("Bot skins DISABLED & stock bot pools restored.")
        elseif act == "reroll" then
            Config.skins.enabled = true
            local bots = {}
            for _, rec in pairs(State.patched_controllers) do
                if rec and Core.IsValidObj(rec.ps) and rec.ps_addr then
                    bots[#bots + 1] = { ps = rec.ps, key = rec.ps_addr, state = rec }
                end
            end
            local nb, na = BotSkins.RerollAll(bots, Config.skins)
            NotifyChat(string.format("Bot skins REROLLED (bots=%d, pools=%d; visible on next spawn).", nb, na))
        else
            local s = BotSkins.GetSummary()
            NotifyChat(string.format("Bot skins: enabled=%s | assigned=%d | pools=%d | chars=%d portals=%d weapons=%d",
                tostring(Config.skins.enabled ~= false), s.assigned_bots, s.loadout_assets_patched,
                s.char_pool_size, s.portal_pool_size, s.weapon_pools_count))
        end
    elseif sub == "playbook" or sub == "pb" then
        local act = (args[2] and tostring(args[2]):lower()) or "status"
        Config.playbook = Config.playbook or {}
        if act == "on" then
            Config.playbook.enabled = true
            SyncDirectorConfigToCpp()
            NotifyChat("Human Playbook ENABLED (blend=" .. tostring(Config.playbook.blend_weight or 0.45) .. ").")
        elseif act == "off" then
            Config.playbook.enabled = false
            SyncDirectorConfigToCpp()
            NotifyChat("Human Playbook DISABLED.")
        elseif act == "save" then
            local ok, _, np, nh = BotPlaybook.FlushToDisk("cmd_save", Config.playbook, true)
            if ok and Director.started and Director.fn_notify_playbook then
                pcall(Director.fn_notify_playbook)
            end
            NotifyChat(string.format("Human Playbook %s for '%s' (%d pairs, %d hotspots).",
                ok and "SAVED" or "empty/skipped", tostring(State.active_map_key), np or 0, nh or 0))
        elseif act == "clear" then
            BotPlaybook.ClearCurrentMap()
            if Director.started and Director.fn_notify_playbook then
                pcall(Director.fn_notify_playbook)
            end
            NotifyChat("Human Playbook CLEARED for '" .. tostring(State.active_map_key) .. "'.")
        else
            local s = BotPlaybook.GetSummary()
            NotifyChat(string.format("Playbook [%s]: enabled=%s | pairs=%d hotspots=%d | sessionTrav=%d PKills=%d | dirty=%s",
                tostring(s.map_key), tostring(Config.playbook.enabled ~= false),
                s.pair_count, s.hotspot_count, s.session_traversals, s.session_portal_kills, tostring(s.dirty)))
        end
    elseif sub == "chat" or sub == "chatter" then
        local act = (args[2] and tostring(args[2]):lower()) or "status"
        HandleChatSubcommand(act)
    elseif sub == "names" or sub == "rename" then
        HandleNamesSubcommand()
    elseif sub == "bench" then
        RunBenchmarkReport(true)
    elseif sub == "stats" or sub == "status" then
        RunDirectorStats(true)
    elseif sub == "scan" then
        TriggerManualMapScan(true)
    elseif sub == "apply" then
        local gs = EngineCtx:GetGameState(true)
        if Core.IsValidObj(gs) then
            local n = ApplyMatchLevelUnlockers(gs, false, "cmd_apply")
            NotifyChat(string.format("Re-applied unlockers (options=%d, tracked=%d).", n, State.patched_controller_count))
        else
            NotifyChat("No active match GameState.")
        end
    elseif sub == "on" then
        Config.enabled = true
        ReloadConfig("cmd_on")
        Core.RecordEvent(MOD_NAME, "toggle", { enabled = true })
        NotifyChat("BetterBots ENABLED (mode=" .. tostring(State.effective_brain_mode) .. ").")
    elseif sub == "off" then
        Config.enabled = false
        RestoreAllUnlockedState("cmd_off")
        Core.RecordEvent(MOD_NAME, "toggle", { enabled = false })
        NotifyChat("BetterBots DISABLED & stock bots restored.")
    else
        NotifyChat("Usage: /bots [mode|skill|skins|playbook|chat|names|bench|stats|scan|apply|on|off]")
    end
end

Core.RegisterCommand(MOD_NAME, "bots", HandleBotsSlashCommand, {
    aliases = { "bb" },
    usage = "/bots [mode|skill|skins|playbook|chat|names|bench|stats|scan|apply|on|off]",
    description = "Control BetterBots 2.0 AI mode, skill, skins, human playbook, bot chat/names, portal scan & stats.",
})

-- Backwards-compatible `/botchat` command (merged from standalone BotChatter)
Core.RegisterCommand(MOD_NAME, "botchat", function(args)
    local sub = (args and args[1] and tostring(args[1]):lower()) or "status"
    if sub == "names" or sub == "rename" then
        HandleNamesSubcommand()
    else
        HandleChatSubcommand(sub)
    end
end, {
    usage = "/botchat [on|off|test|names]",
    description = "Shortcut for BetterBots merged bot chatter & bot name re-rolling.",
})

Core.RegisterReload(MOD_NAME, function(reason)
    State.mode_override = nil
    ReloadConfig(reason or "reload")
    local summary = string.format("enabled=%s, mode=%s, skill=%s",
        tostring(Config.enabled ~= false),
        tostring(State.effective_brain_mode),
        tostring(State.active_skill_preset))
    Core.RecordEvent(MOD_NAME, "reload", { summary = summary })
    return summary
end)

Core.RegisterInspect(MOD_NAME, function()
    return BuildInspectSnapshot()
end)

--------------------------------------------------------------------------------
-- 12. Main O(1) GameThread Loop (Timed, Zero Closures, Zero Gameplay FindAllOf)
--------------------------------------------------------------------------------

local function RunTickBody()
    local tTickStart = os.clock()

    if Config.enabled == false then return end

    local gs = EngineCtx:GetGameState(false)
    if not Core.IsValidObj(gs) then
        if State.active_gs_addr ~= "" then
            ClearMatchTransientState("match_end")
            State.active_gs_addr = ""
            State.active_map_key = ""
            State.active_map_raw_path = ""
            State.active_mode_name = ""
            Core.RunLuaGC(false)
        end
        -- Trigger staggered host/lobby-only skin warmup ONLY for lobby leaders (never pure clients)
        if not State.skins_warmup_started and Config.skins and Config.skins.enabled ~= false then
            if EngineCtx:IsCustomLobbyLeader() then
                State.skins_warmup_started = true
                BotSkins.StartStaggeredWarmup(Config.skins)
            end
        end
        return
    end

    -- GUARANTEED 0.0 ms NON-HOST OVERHEAD: P2P clients (`NM_Client`) return immediately
    -- with zero AI work, zero skin/playbook work, zero snapshot writes, and zero C++ threads!
    if Config.host_only ~= false and not EngineCtx:IsListenServerHost(false) then
        return
    end
    State.skins_warmup_started = true

    -- Lazy-start C++ Director ONLY on listen-server/standalone host
    if not Director.started and GetDesiredBrainMode() ~= "vanilla_unlocked" then
        StartNativeDirector()
    end

    local world = EngineCtx:GetWorld(false)
    PollCppDirectorResponsesO1(world, tTickStart)

    local gsAddr = Core.GetAddressKey(gs)
    if gsAddr ~= State.active_gs_addr then
        ClearMatchTransientState("map_change")
        State.active_gs_addr = gsAddr
        State.match_start_clock = tTickStart
        Core.RunLuaGC(false)

        local rawPath = EngineCtx:GetCurrentMapPath() or ""
        local mapKey = SanitizeMapKey(rawPath, EngineCtx:GetCurrentMapDisplayName())
        State.active_map_key = mapKey
        State.active_map_raw_path = rawPath
        State.active_mode_name = DetectCurrentModeName(gs)
        State.is_slayer_mode = IsSlayerOrDeathmatchMode(State.active_mode_name)

        -- Determine effective brain mode & validate mode compatibility
        local desired = GetDesiredBrainMode()
        State.effective_brain_mode = desired
        State.ability_check_started_at = tTickStart
        State.first_live_bot_pawn_at = 0.0
        if desired == "custom_cpp" then
            local unsupported, why = IsUnsupportedModeForCustomCpp(State.active_mode_name)
            if unsupported and (Config.custom_cpp == nil or Config.custom_cpp.auto_fallback_to_hybrid ~= false) then
                State.effective_brain_mode = "hybrid"
                State.fallback_reason = why
                Log("AUTO-FALLBACK to 'hybrid' on match start: " .. why)
            end
        end
        SyncDirectorConfigToCpp()

        -- One-time match-start initialization (ZERO gameplay FindAllOf after match start!)
        BotSkins.OnMatchStart(Config.skins)
        BotPlaybook.ResetMatch(mapKey, Config.playbook)
        BotRenamer.ResetMatchState()
        BotChatter.ResetMatchState(EngineCtx:GetCurrentMapDisplayName())
        State.last_chatter_tick_clock = 0.0
        ApplyMatchLevelUnlockers(gs, true, "match_start")
        -- Delay initial Map-Portal-Graph resolve until t=1.5s so streamed PortalWall sublevels are loaded!
        State.map_load_requested = false
    else
        local elapsed = tTickStart - State.match_start_clock
        if State.match_reverify_stage == 0 and elapsed >= 1.5 then
            State.match_reverify_stage = 1
            ApplyMatchLevelUnlockers(gs, false, "match_reverify_1.5s")
            BotSkins.EnsurePoolsPatched(Config.skins)
            if not State.map_load_requested and Config.portal_graph_enabled ~= false and IsDirectorEnabled() then
                State.map_load_requested = true
                RequestLoadMapGraph(State.active_map_key)
            end
        elseif State.match_reverify_stage == 1 and elapsed >= 4.0 then
            State.match_reverify_stage = 2
            -- Pure O(1) OptionContainer reverify (ZERO FindAllOf hitches!)
            ApplyMatchLevelUnlockers(gs, false, "match_reverify_4.0s")
            if Director.map_loaded and not State.wall_resolve_retry_done and Director.map_resolved_walls < Director.map_wall_count then
                State.wall_resolve_retry_done = true
                local res, _, liveCnt = ResolveCachedWallObjectsOnce("sublevel_ready_4s")
                if liveCnt > res and res < math.floor(Director.map_wall_count * 0.5) and Director.map_source == "CACHE" then
                    Log(string.format("Only %d/%d cached walls matched (live=%d) — rebuilding Map-Portal-Graph once.",
                        res, Director.map_wall_count, liveCnt))
                    ScanCurrentMapPortalGraph(State.active_map_key, State.active_map_raw_path)
                end
            end
        elseif State.match_reverify_stage == 2 and elapsed >= 12.0 then
            -- Pure O(1) reverify after pre-match loadout ends (ZERO FindAllOf hitches!)
            State.match_reverify_stage = 3
            ApplyMatchLevelUnlockers(gs, false, "match_reverify_12s")
        end
    end

    -- Automatic Safety Fallback check: only start 6.0s countdown AFTER at least one bot has a live spawned pawn
    -- (prevents premature fallback during Pre-Match/Loadout when PawnPrivate == nil & specs == 0!)
    if State.effective_brain_mode == "custom_cpp"
        and not State.ability_hook_verified
        and State.first_live_bot_pawn_at > 0.0
        and State.patched_controller_count > 0
        and (Config.custom_cpp == nil or Config.custom_cpp.auto_fallback_to_hybrid ~= false)
        and (tTickStart - State.first_live_bot_pawn_at) >= 6.0
    then
        FallbackToHybrid("No WeaponFire GAS ability hook found on live spawned bot AbilitySystemComponents")
    end

    local pa = Core.SafeGet(gs, "PlayerArray")
    if pa == nil then return end

    local doPeriodicBBEnforce = (tTickStart - State.last_bb_enforce_clock) >= 2.0
    if doPeriodicBBEnforce then
        State.last_bb_enforce_clock = tTickStart
        -- Prune destroyed/stale bot AIControllers so Tracked always equals exact live bot count
        local liveCount = 0
        for cAddr, rec in pairs(State.patched_controllers) do
            if rec and Core.IsValidObj(rec.ctrl) then
                liveCount = liveCount + 1
            else
                State.patched_controllers[cAddr] = nil
            end
        end
        State.patched_controller_count = liveCount
        -- Prune destroyed/stale PlayerState cache entries mid-match
        for psKey, pInfo in pairs(State.ps_cache) do
            if pInfo and not pInfo.is_cdo and not Core.IsValidObj(pInfo.ps) then
                State.ps_cache[psKey] = nil
            end
        end
    end

    local isCustomMode = (State.effective_brain_mode == "custom_cpp")
    local snap = Core.SnapshotTArray(pa)
    local needsRename = false
    local doChatterTick = ((tTickStart - (State.last_chatter_tick_clock or 0.0)) >= 0.50)
    local botPSList = doChatterTick and {} or nil
    local validCount = 0

    for i = 1, #snap do
        local ps = snap[i]
        if Core.IsValidObj(ps) then
            local info = ResolvePlayerStateInfoO1(ps, tTickStart)
            if info then
                local pawn = Core.SafeGet(ps, "PawnPrivate")
                local hasPawn = Core.IsValidObj(pawn)
                local pawnAddr = hasPawn and Core.GetAddressKey(pawn) or ""

                validCount = validCount + 1
                local tickEntry = _reuseTickPlayers[validCount]
                if not tickEntry then
                    tickEntry = {}
                    _reuseTickPlayers[validCount] = tickEntry
                end
                tickEntry.ps = ps
                tickEntry.info = info
                tickEntry.pawn = pawn
                tickEntry.has_pawn = hasPawn
                tickEntry.pawn_addr = pawnAddr

                local ctrl = info.is_bot and info.ctrl or nil
                if Core.IsValidObj(ctrl) then
                    if botPSList then botPSList[#botPSList + 1] = ps end
                    if BotRenamer.NeedsRename(info.ps_addr) then needsRename = true end
                    local cAddr = info.ctrl_addr or Core.GetAddressKey(ctrl)
                    local rec = State.patched_controllers[cAddr]

                    if pawnAddr ~= "" and State.first_live_bot_pawn_at == 0.0 then
                        State.first_live_bot_pawn_at = tTickStart
                    end

                    if not rec then
                        TuneController(ctrl)
                        rec = {
                            ctrl = ctrl, ps = ps, ps_addr = info.ps_addr,
                            name = info.name,
                            last_pawn_addr = pawnAddr, lod = 1,
                            stock_brain_paused = false, saved_htn = nil,
                            ab_cache = nil, fsm_state = "INIT",
                            last_move_time = 0.0, last_aim_time = 0.0,
                            portal_lock_until = 0.0,
                            active_fire_spec = nil,
                            is_crouched_by_us = false,
                            next_bb_enforce_at = tTickStart + 1.5 + ((State.patched_controller_count % 10) * 0.2),
                        }
                        if not isCustomMode then EnforceBotBlackboard(ctrl, rec) end
                        State.patched_controllers[cAddr] = rec
                        State.patched_controller_count = State.patched_controller_count + 1
                        -- Host-Only Bot Skin Variation (strictly bots only, match-persistent, zero combat scans!)
                        BotSkins.AssignBot(ps, info.ps_addr, true, rec, Config.skins, false)
                        if isCustomMode then
                            PauseBotStockBrain(rec)
                            if pawnAddr ~= "" then EnsureBotAbilityCache(rec, pawnAddr) end
                        end
                    else
                        rec.ps = ps
                        -- Retry up to 3x on spawn if loadout component wasn't populated at initial join
                        BotSkins.AssignBot(ps, info.ps_addr, true, rec, Config.skins, false)
                        if isCustomMode then
                            if not rec.stock_brain_paused then PauseBotStockBrain(rec) end
                            if pawnAddr ~= "" and pawnAddr ~= rec.last_pawn_addr then
                                rec.last_pawn_addr = pawnAddr
                                EnsureBotAbilityCache(rec, pawnAddr)
                                -- Re-pause in case respawn re-triggered bStartAILogicOnPossess
                                rec.stock_brain_paused = false
                                Bench.paused_htn_count = math.max(0, Bench.paused_htn_count - 1)
                                PauseBotStockBrain(rec)
                            elseif pawnAddr ~= "" and (not rec.ab_cache or rec.ab_cache.fire == nil) then
                                -- Retry ability cache once pawn ASC finishes granting loadout abilities
                                EnsureBotAbilityCache(rec, pawnAddr)
                            end
                        else
                            if rec.stock_brain_paused then ResumeBotStockBrain(rec) end
                            if pawnAddr ~= "" and pawnAddr ~= rec.last_pawn_addr then
                                rec.last_pawn_addr = pawnAddr
                                EnforceBotBlackboard(ctrl, rec)
                            elseif tTickStart >= (rec.next_bb_enforce_at or 0.0) then
                                rec.next_bb_enforce_at = tTickStart + ((State.patched_controller_count >= 14) and 3.0 or 2.0)
                                EnforceBotBlackboard(ctrl, rec)
                            end
                        end
                    end
                end
            end
        end
    end
    for i = validCount + 1, #_reuseTickPlayers do
        _reuseTickPlayers[i] = nil
    end

    -- Merged BotRenamer: runs ONLY when an un-renamed bot is present (0 ms steady-state!)
    if needsRename and Config.renamer and Config.renamer.enabled ~= false then
        local entries = {}
        for i = 1, validCount do
            local te = _reuseTickPlayers[i]
            local info = te.info
            local rec = (info.is_bot and info.ctrl_addr) and State.patched_controllers[info.ctrl_addr] or nil
            entries[#entries + 1] = {
                ps = te.ps, ps_addr = info.ps_addr, ctrl = info.ctrl,
                is_bot = info.is_bot, info = info, rec = rec,
            }
        end
        BotRenamer.ApplyToEntries(entries, Config.renamer, false)
    end

    -- Merged BotChatter: pre-match/match-end bursts + human ChatBus replies every 500ms
    -- (Combat kill/tactical chatter is event-driven directly from PollPlayerDeathEventO1 & orders!)
    if doChatterTick then
        State.last_chatter_tick_clock = tTickStart
        BotChatter.Tick(gs, botPSList, Config.chatter)
    end

    -- Stream compact match snapshot to multithreaded C++ Director (auto-scales cadence in large lobbies!)
    if IsDirectorEnabled() and Director.map_loaded then
        local dCfg = Config.director or {}
        local snapMs = isCustomMode and (tonumber(dCfg.snapshot_interval_ms) or 125)
            or (tonumber(Config.hybrid_tick_ms) or tonumber(dCfg.snapshot_interval_ms) or 200)
        local baseSnapSec = Clamp(snapMs / 1000.0, 0.08, 0.50)
        local snapIntervalSec = baseSnapSec
        if State.patched_controller_count >= 18 then
            snapIntervalSec = math.max(baseSnapSec, 0.25)
        elseif State.patched_controller_count >= 12 then
            snapIntervalSec = math.max(baseSnapSec, 0.18)
        end
        if (tTickStart - Director.last_snap_clock) >= snapIntervalSec then
            Director.last_snap_clock = tTickStart
            EmitMatchSnapshotO1(_reuseTickPlayers, validCount, tTickStart)
        end
    end

    -- Update Lua GameThread actuation timing telemetry
    local dtMs = (os.clock() - tTickStart) * 1000.0
    Bench.tick_samples = Bench.tick_samples + 1
    Bench.gt_last_ms = dtMs
    if Bench.tick_samples == 1 then
        Bench.gt_avg_ms = dtMs
    else
        Bench.gt_avg_ms = Bench.gt_avg_ms * 0.92 + dtMs * 0.08
    end
    if dtMs > Bench.gt_max_ms then Bench.gt_max_ms = dtMs end
end

local function RunTick()
    local ok, err = pcall(RunTickBody)
    if not ok then
        Log("ERROR in tick: " .. tostring(err))
    end
end

local function ComputeTargetPollMs()
    if State.effective_brain_mode == "custom_cpp" then
        return Clamp(math.floor(tonumber(Config.poll_interval_ms) or 125), 80, 500)
    end
    return Clamp(math.floor(tonumber(Config.hybrid_tick_ms) or 200), 80, 500)
end

EnsureTickLoop = function()
    local targetMs = ComputeTargetPollMs()
    if State.active_loop_handle ~= nil and State.active_loop_ms == targetMs then
        return targetMs
    end
    if State.active_loop_handle ~= nil then
        if type(State.active_loop_handle) == "table" and type(State.active_loop_handle.cancel) == "function" then
            State.active_loop_handle:cancel()
        elseif type(CancelDelayedAction) == "function" then
            pcall(CancelDelayedAction, State.active_loop_handle)
        end
        State.active_loop_handle = nil
    end
    State.active_loop_gen = (State.active_loop_gen or 0) + 1
    local myGen = State.active_loop_gen
    State.active_loop_ms = targetMs
    State.active_loop_handle = Core.LoopGameThread(targetMs, function()
        if myGen ~= State.active_loop_gen then return true end
        RunTick()
        return false
    end)
    return targetMs
end

--------------------------------------------------------------------------------
-- 13. Startup (Lazy Host-Only DLL Start -> 0.0 ms Overhead on Non-Hosts!)
--------------------------------------------------------------------------------

Log("Initializing BetterBots 2.0 (100% Host-Only Smarter Imitation AI, Active Portals & Bot Skins)...")
ReloadConfig("startup")

local pollMs = EnsureTickLoop()
Core.OnWorldTransition(MOD_NAME, function(info)
    if info and not info.in_match and State.active_gs_addr ~= "" then
        ClearMatchTransientState("world_transition")
        State.active_gs_addr = ""
        State.active_map_key = ""
        State.active_map_raw_path = ""
        State.active_mode_name = ""
    end
end)

Log(string.format("BetterBots 2.0 ready (brain_mode=%s, skill=%s, poll=%dms, skins=%s, playbook=%s | /bots, /reload BetterBots, /inspect BetterBots).",
    tostring(State.effective_brain_mode), tostring(State.active_skill_preset), pollMs,
    tostring(Config.skins and Config.skins.enabled ~= false),
    tostring(Config.playbook and Config.playbook.enabled ~= false)))
