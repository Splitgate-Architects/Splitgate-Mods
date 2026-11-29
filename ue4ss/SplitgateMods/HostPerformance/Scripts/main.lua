-- ============================================================================
-- HostPerformance (SplitgateMods) — 100% Host-Only Listen-Server Optimizer
-- Target: Splitgate 2 / Splitgate: Arena Reloaded (PortalWars2, UE 5.5.4)
--
-- Design Principles:
--   1. 100% Host-Only: Zero client mods required. Only activates when hosting.
--   2. ZERO Bot Nerfs: Never increases AI tick intervals, never disables bot
--      portals, and never reduces `1047.ai.HTNTimeBudget`.
--   3. Strict O(1) GameThread Execution: Zero FindAllOf in gameplay loops,
--      zero per-tick closure allocations in hot paths, defensive pcall +
--      Core.IsValidObj guards everywhere.
--   4. Dynamic Large-Match Auto-Scaling: Activates host-side client offload
--      automatically when match population > threshold (default 8) and cleanly
--      restores defaults in <= threshold matches or when returning to menus.
--
-- Controls:
--   Console: hostperf_inspect, hostperf_reload, hostperf_restore,
--            hostperf_force_large
--   Chat (via Core.CreateChatBusSubscriber, Host only):
--            !perf [inspect|reload|on|off|large|auto]
-- ============================================================================

local MOD_NAME = "HostPerformance"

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

local function Log(msg)
    print("[" .. MOD_NAME .. "] " .. tostring(msg) .. "\n")
end

local EngineCtx = Core.CreateEngineContext(Log)

--------------------------------------------------------------------------------
-- 1. Zero-Closure Low-Level Reflection Helpers
--------------------------------------------------------------------------------

local function _setStructField(s, k, v)
    s[k] = v
end

local function _getStructField(s, k)
    return s[k]
end

local function SafeGetField(structOrObj, key)
    if structOrObj == nil then return nil end
    local ok, val = pcall(_getStructField, structOrObj, key)
    if ok then return val end
    return nil
end

local function SafeSetField(structOrObj, key, val)
    if structOrObj == nil then return false end
    local ok = pcall(_setStructField, structOrObj, key, val)
    return ok == true
end

local function SafeSetBoolOrBit(obj, propName, boolVal)
    if not Core.IsValidObj(obj) then return false end
    local cur = Core.SafeGet(obj, propName)
    if type(cur) == "number" then
        return Core.SafeSet(obj, propName, boolVal and 1 or 0)
    end
    local ok = Core.SafeSet(obj, propName, boolVal == true)
    if ok then return true end
    return Core.SafeSet(obj, propName, boolVal and 1 or 0)
end

local function IsTruthyFlag(v)
    return v == true or (type(v) == "number" and v ~= 0)
end

local function StaticFindSafe(path)
    local ok, obj = pcall(StaticFindObject, path)
    if ok and Core.IsValidObj(obj) then return obj end
    return nil
end

--------------------------------------------------------------------------------
-- 2. Default Configuration
--------------------------------------------------------------------------------

local DEFAULT_CONFIG = {
    enabled = true,
    host_only = true,
    debug_logging = false,
    poll_interval_ms = 1000,
    large_match_threshold = 8,
    force_large_profile = false,
    chat_commands = {
        enabled = true,
        chat_feedback = true,
        chat_channel = "UI.Chat.Text.Channel.Lobby",
    },
    net_driver = {
        enabled = true,
        clamp_listen_server_tick_rate = true,
        standard_net_server_max_tick_rate = 60,
        standard_max_net_tick_rate = 60,
        large_net_server_max_tick_rate = 60,
        large_max_net_tick_rate = 60,
        max_client_rate = 100000,
        max_internet_client_rate = 100000,
    },
    network_manager = {
        enabled = true,
        scale_in_large_match_only = true,
        total_net_bandwidth_base = 2400000,
        bandwidth_per_player = 100000,
        min_dynamic_bandwidth = 25000,
        max_dynamic_bandwidth = 100000,
    },
    anim_budgeter = {
        enabled = true,
        enable_allocator = true,
        budget_in_ms = 0.35,
        min_quality = 0.25,
        max_tick_rate = 3,
        max_interpolated_components = 16,
        max_ticked_offscreen_components = 2,
        auto_significance_max_distance = 3500.0,
    },
    skeletal_mesh_uro = {
        enabled = true,
        apply_to_remote_and_bots_only = true,
        enable_update_rate_optimizations = true,
    },
    cvars = {
        enabled = true,
        parallel_anim = {
            enabled = true,
            apply_in_standard_match = true,
            a_parallel_anim_evaluation = 1,
            a_parallel_anim_update = 1,
        },
        large_match_offload = {
            anim_budget = {
                enabled = true,
                a_budget_enabled = 1,
                a_budget_ms = 0.35,
                restore_a_budget_ms = 0.5,
            },
            character_significance = {
                enabled = true,
                value = "1,5,10,44",
                restore_value = "5,10,10,35",
            },
            cosmetics_3p = {
                enabled = true,
                shadows_mode = 0,
                restore_shadows_mode = 1,
                disable_weapon_animations = 1,
                restore_disable_weapon_animations = 0,
                disable_fire_animation = 1,
                restore_disable_fire_animation = 0,
                attachment_drop_max_distance = 0,
                restore_attachment_drop_max_distance = 1000,
            },
            portal_features = {
                enabled = true,
                dynamic_shadows = 0,
                restore_dynamic_shadows = 1,
                ao = 0,
                restore_ao = 1,
                ssr = 0,
                restore_ssr = 1,
            },
            fx_budget = {
                enabled = true,
                fx_budget_enabled = 1,
                game_thread = 0.5,
                restore_game_thread = 1.0,
                render_thread = 0.6,
                restore_render_thread = 1.0,
                game_thread_concurrent = 1.5,
                restore_game_thread_concurrent = 3.0,
            },
            portal_replication_view_distance = {
                enabled = false,
                value = 7500,
                restore_value = 10000,
            },
            host_fps_cap = {
                enabled = false,
                max_fps = 120,
                restore_max_fps = 0,
            },
        },
    },
}

-- Safety guard: never allow any CVar write that would nerf bot AI
local FORBIDDEN_BOT_NERF_CVARS = {
    ["1047.ai.htntimebudget"] = true,
}

--------------------------------------------------------------------------------
-- 3. Runtime State (Strictly O(1) Cached References & Baselines)
--------------------------------------------------------------------------------

local Config = {}

local State = {
    active_gs_addr = "",
    active_profile = "menu", -- "menu" | "standard" | "large"
    total_players = 0,
    human_count = 0,
    bot_count = 0,
    last_player_count = -1,
    last_bandwidth_players = -1,
    force_large_override = nil, -- nil = use config, true/false = runtime override

    -- Cached per-match objects (zero FindAllOf in steady state)
    net_driver = nil,
    net_driver_addr = "",
    net_driver_scanned_for_gs = "",
    net_driver_orig = {}, -- addr -> { bClampListenServerTickRate, NetServerMaxTickRate, ... }

    net_manager = nil,
    net_manager_addr = "",
    net_manager_scanned_for_gs = "",
    net_manager_orig = {}, -- addr -> { TotalNetBandwidth, MinDynamicBandwidth, MaxDynamicBandwidth }

    -- UGF1047AnimBudgeterConfig CDO + saved baseline
    anim_budgeter_cdo = nil,
    anim_budgeter_orig = nil,
    anim_budgeter_modified = false,

    -- Patched remote/bot 3P skeletal meshes (match-scoped)
    patched_meshes = {}, -- meshAddr -> { mesh = obj, orig_uro = val }
    patched_mesh_count = 0,
    ps_bot_cache = {},   -- psAddr -> bool (eliminates repeated IsA string scans per tick)

    -- CVar tracking & verification
    applied_cvars = {}, -- cvarName -> { applied = val, restore = val, kind = "int"|"float"|"string", verified = str, readback = val }

    -- ChatBus subscriber (singleton shared across mods)
    chat_bus = nil,
    chat_bus_cb = nil,
}

local function DebugLog(msg)
    if Config.debug_logging == true then
        Log("[Debug] " .. tostring(msg))
    end
end

local function IsLargeOverrideActive()
    if State.force_large_override ~= nil then
        return State.force_large_override == true
    end
    return Config.force_large_profile == true
end

--------------------------------------------------------------------------------
-- 4. Safe CVar Helper (ExecuteConsoleCommand + Readback Verification)
--------------------------------------------------------------------------------

local function ReadCVarValue(ksl, name, kind)
    if not Core.IsValidObj(ksl) then return false, nil end
    if kind == "float" then
        local ok, val = Core.SafeCall(ksl, "GetConsoleVariableFloatValue", name)
        if ok and type(val) == "number" then return true, val end
    elseif kind == "bool" then
        local ok, val = Core.SafeCall(ksl, "GetConsoleVariableBoolValue", name)
        if ok and val ~= nil then return true, val end
    elseif kind == "int" then
        local ok, val = Core.SafeCall(ksl, "GetConsoleVariableIntValue", name)
        if ok and type(val) == "number" then return true, val end
    else
        -- String CVars (like significance.budget.Character) have no KSL string getter in standard UE5;
        -- try int/float probe only when requested.
        return false, nil
    end
    return false, nil
end

local function FormatCVarNumber(v)
    if type(v) ~= "number" then return tostring(v) end
    if math.floor(v) == v then
        return tostring(math.floor(v))
    end
    return string.format("%.3f", v):gsub("0+$", ""):gsub("%.$", "")
end

local function ValuesMatch(expected, actual, kind)
    if actual == nil then return false end
    if kind == "float" then
        local e = tonumber(expected)
        local a = tonumber(actual)
        if e and a then return math.abs(e - a) <= 0.015 end
    elseif kind == "int" then
        local e = tonumber(expected)
        local a = tonumber(actual)
        if e and a then return math.floor(e + 0.5) == math.floor(a + 0.5) end
    elseif kind == "bool" then
        return IsTruthyFlag(expected) == IsTruthyFlag(actual)
    end
    return tostring(expected) == tostring(actual)
end

local function ExecConsoleCommandSafe(cmdStr)
    local ksl = EngineCtx:GetKismetSystemLibrary()
    local world = EngineCtx:GetWorld(false)
    local pc = EngineCtx:GetHostPlayerController(false)
    if not Core.IsValidObj(pc) then
        pc = Core.GetLocalPlayerController(false, Log)
    end
    local worldCtx = Core.IsValidObj(world) and world or pc

    if Core.IsValidObj(ksl) and Core.IsValidObj(worldCtx) then
        local ok = Core.SafeCall(ksl, "ExecuteConsoleCommand", worldCtx, cmdStr, pc)
        if ok then return true, "KSL" end
        local ok2 = Core.SafeCall(ksl, "ExecuteConsoleCommand", worldCtx, cmdStr, nil)
        if ok2 then return true, "KSL(nilPC)" end
    end

    if Core.IsValidObj(pc) then
        local okPC = Core.SafeCall(pc, "ConsoleCommand", cmdStr, false)
        if okPC then return true, "PC.ConsoleCommand" end
    end
    return false, "unavailable"
end

local function SetCVarSafe(name, value, restoreFallback, kind)
    local low = tostring(name or ""):lower()
    if FORBIDDEN_BOT_NERF_CVARS[low] then
        Log("BLOCKED forbidden bot-nerf CVar write: " .. tostring(name))
        return false
    end

    local ksl = EngineCtx:GetKismetSystemLibrary()
    local rec = State.applied_cvars[name]
    if not rec then
        local restoreVal = restoreFallback
        local okBefore, beforeVal = ReadCVarValue(ksl, name, kind)
        if okBefore and beforeVal ~= nil and kind ~= "string" then
            restoreVal = beforeVal
        end
        rec = {
            name = name,
            kind = kind or "int",
            restore = restoreVal,
            applied = nil,
            verified = "PENDING",
            readback = nil,
            exec_via = "",
        }
        State.applied_cvars[name] = rec
    end

    local valStr = (kind == "string") and tostring(value) or FormatCVarNumber(value)
    if rec.applied == valStr and rec.verified == "OK" then
        return true
    end

    local okExec, via = ExecConsoleCommandSafe(name .. " " .. valStr)
    rec.applied = valStr
    rec.exec_via = via

    if not okExec then
        rec.verified = "EXEC_FAILED"
        DebugLog("CVar exec failed: " .. name .. " " .. valStr)
        return false
    end

    if kind == "string" then
        rec.verified = "SENT(str)"
        rec.readback = valStr
    else
        local okAfter, afterVal = ReadCVarValue(ksl, name, kind)
        rec.readback = afterVal
        if okAfter and afterVal ~= nil then
            if ValuesMatch(value, afterVal, kind) then
                rec.verified = "OK"
            else
                rec.verified = "MISMATCH(got=" .. FormatCVarNumber(afterVal) .. ")"
            end
        else
            rec.verified = "UNVERIFIED"
        end
    end

    DebugLog(string.format("CVar %s = %s [%s via %s]", name, valStr, rec.verified, via))
    return true
end

local function RestoreSingleCVar(name)
    local rec = State.applied_cvars[name]
    if not rec then return false end
    if rec.restore == nil then
        State.applied_cvars[name] = nil
        return false
    end
    local valStr = (rec.kind == "string") and tostring(rec.restore) or FormatCVarNumber(rec.restore)
    ExecConsoleCommandSafe(name .. " " .. valStr)
    State.applied_cvars[name] = nil
    DebugLog(string.format("Restored CVar %s = %s", name, valStr))
    return true
end

local function RestoreAllCVars(keepParallelAnim)
    local names = {}
    for name, _ in pairs(State.applied_cvars) do
        if not (keepParallelAnim and (name == "a.ParallelAnimEvaluation" or name == "a.ParallelAnimUpdate")) then
            names[#names + 1] = name
        end
    end
    for i = 1, #names do
        RestoreSingleCVar(names[i])
    end
end

--------------------------------------------------------------------------------
-- 5. Host UNetDriver & AGameNetworkManager Discovery (O(1) Primary, 1x Match)
--------------------------------------------------------------------------------

local function ResolveNetDriver(world, allowOneShotScan)
    if Core.IsValidObj(State.net_driver) then
        return State.net_driver
    end

    -- 1) Primary O(1): UWorld.NetDriver
    if Core.IsValidObj(world) then
        local nd = Core.SafeGet(world, "NetDriver")
        if Core.IsValidObj(nd) and not Core.IsCDO(nd) then
            State.net_driver = nd
            State.net_driver_addr = Core.GetAddressKey(nd)
            return nd
        end
    end

    -- 2) Secondary O(1): UEngine.WorldContexts / ActiveNetDrivers? Skip heavy scan unless one-shot allowed.
    if not allowOneShotScan then return nil end

    local gsAddr = State.active_gs_addr
    if gsAddr ~= "" and State.net_driver_scanned_for_gs == gsAddr then
        return nil
    end
    State.net_driver_scanned_for_gs = gsAddr

    local okAll, drivers = pcall(FindAllOf, "NetDriver")
    if okAll and type(drivers) == "table" then
        local worldAddr = Core.IsValidObj(world) and Core.GetAddressKey(world) or ""
        local fallback = nil
        for i = 1, #drivers do
            local d = drivers[i]
            if Core.IsValidObj(d) and not Core.IsCDO(d) then
                local dWorld = Core.SafeGet(d, "World")
                local dName = Core.ToLuaString(Core.SafeGet(d, "NetDriverName"))
                if worldAddr ~= "" and Core.IsValidObj(dWorld) and Core.GetAddressKey(dWorld) == worldAddr then
                    State.net_driver = d
                    State.net_driver_addr = Core.GetAddressKey(d)
                    return d
                end
                if dName == "GameNetDriver" or not fallback then
                    fallback = d
                end
            end
        end
        if Core.IsValidObj(fallback) then
            State.net_driver = fallback
            State.net_driver_addr = Core.GetAddressKey(fallback)
            return fallback
        end
    end
    return nil
end

local function ResolveNetworkManager(world, allowOneShotScan)
    if Core.IsValidObj(State.net_manager) then
        return State.net_manager
    end

    -- 1) Primary O(1): UWorld.NetworkManager
    if Core.IsValidObj(world) then
        local nm = Core.SafeGet(world, "NetworkManager")
        if Core.IsValidObj(nm) and not Core.IsCDO(nm) then
            State.net_manager = nm
            State.net_manager_addr = Core.GetAddressKey(nm)
            return nm
        end
    end

    -- 2) One-shot fallback once per match or during inspect
    if not allowOneShotScan then return nil end

    local gsAddr = State.active_gs_addr
    if gsAddr ~= "" and State.net_manager_scanned_for_gs == gsAddr then
        return nil
    end
    State.net_manager_scanned_for_gs = gsAddr

    local nm = Core.FindFirstNonDefaultOf("GameNetworkManager")
    if Core.IsValidObj(nm) then
        State.net_manager = nm
        State.net_manager_addr = Core.GetAddressKey(nm)
        return nm
    end
    return nil
end

local function SaveNetDriverBaseline(nd)
    local addr = Core.GetAddressKey(nd)
    if State.net_driver_orig[addr] then return State.net_driver_orig[addr] end
    local orig = {
        obj = nd,
        bClampListenServerTickRate = Core.SafeGet(nd, "bClampListenServerTickRate"),
        NetServerMaxTickRate = Core.SafeGet(nd, "NetServerMaxTickRate"),
        MaxNetTickRate = Core.SafeGet(nd, "MaxNetTickRate"),
        MaxClientRate = Core.SafeGet(nd, "MaxClientRate"),
        MaxInternetClientRate = Core.SafeGet(nd, "MaxInternetClientRate"),
    }
    State.net_driver_orig[addr] = orig
    return orig
end

local function ApplyNetDriverTuning(world, isLarge, allowOneShotScan)
    local cfg = Config.net_driver
    if type(cfg) ~= "table" or cfg.enabled == false then return false end

    local nd = ResolveNetDriver(world, allowOneShotScan)
    if not Core.IsValidObj(nd) then return false end

    SaveNetDriverBaseline(nd)

    local clamp = (cfg.clamp_listen_server_tick_rate ~= false)
    local srvMax = math.max(20, math.floor(tonumber(isLarge and cfg.large_net_server_max_tick_rate or cfg.standard_net_server_max_tick_rate) or 60))
    local netMax = math.max(20, math.floor(tonumber(isLarge and cfg.large_max_net_tick_rate or cfg.standard_max_net_tick_rate) or 60))
    local clientRate = math.max(10000, math.floor(tonumber(cfg.max_client_rate) or 100000))
    local inetRate = math.max(10000, math.floor(tonumber(cfg.max_internet_client_rate) or 100000))

    SafeSetBoolOrBit(nd, "bClampListenServerTickRate", clamp)
    Core.SafeSet(nd, "NetServerMaxTickRate", srvMax)
    Core.SafeSet(nd, "MaxNetTickRate", netMax)
    Core.SafeSet(nd, "MaxClientRate", clientRate)
    Core.SafeSet(nd, "MaxInternetClientRate", inetRate)

    DebugLog(string.format("UNetDriver tuned (%s): Clamp=%s ServerMax=%d MaxNet=%d ClientRate=%d InetRate=%d",
        isLarge and "large" or "standard", tostring(clamp), srvMax, netMax, clientRate, inetRate))
    return true
end

local function RestoreNetDriverTuning()
    for addr, orig in pairs(State.net_driver_orig) do
        local nd = orig.obj
        if Core.IsValidObj(nd) then
            if orig.bClampListenServerTickRate ~= nil then
                Core.SafeSet(nd, "bClampListenServerTickRate", orig.bClampListenServerTickRate)
            end
            if orig.NetServerMaxTickRate ~= nil then
                Core.SafeSet(nd, "NetServerMaxTickRate", orig.NetServerMaxTickRate)
            end
            if orig.MaxNetTickRate ~= nil then
                Core.SafeSet(nd, "MaxNetTickRate", orig.MaxNetTickRate)
            end
            if orig.MaxClientRate ~= nil then
                Core.SafeSet(nd, "MaxClientRate", orig.MaxClientRate)
            end
            if orig.MaxInternetClientRate ~= nil then
                Core.SafeSet(nd, "MaxInternetClientRate", orig.MaxInternetClientRate)
            end
        end
        State.net_driver_orig[addr] = nil
    end
end

local function SaveNetworkManagerBaseline(nm)
    local addr = Core.GetAddressKey(nm)
    if State.net_manager_orig[addr] then return State.net_manager_orig[addr] end
    local orig = {
        obj = nm,
        TotalNetBandwidth = Core.SafeGet(nm, "TotalNetBandwidth"),
        MinDynamicBandwidth = Core.SafeGet(nm, "MinDynamicBandwidth"),
        MaxDynamicBandwidth = Core.SafeGet(nm, "MaxDynamicBandwidth"),
    }
    State.net_manager_orig[addr] = orig
    return orig
end

local function RestoreNetworkManagerTuning()
    for addr, orig in pairs(State.net_manager_orig) do
        local nm = orig.obj
        if Core.IsValidObj(nm) then
            if orig.TotalNetBandwidth ~= nil then
                Core.SafeSet(nm, "TotalNetBandwidth", orig.TotalNetBandwidth)
            end
            if orig.MinDynamicBandwidth ~= nil then
                Core.SafeSet(nm, "MinDynamicBandwidth", orig.MinDynamicBandwidth)
            end
            if orig.MaxDynamicBandwidth ~= nil then
                Core.SafeSet(nm, "MaxDynamicBandwidth", orig.MaxDynamicBandwidth)
            end
        end
        State.net_manager_orig[addr] = nil
    end
    State.last_bandwidth_players = -1
end

local function ApplyNetworkManagerTuning(world, playerCount, isLarge, allowOneShotScan)
    local cfg = Config.network_manager
    if type(cfg) ~= "table" or cfg.enabled == false then return false end

    if cfg.scale_in_large_match_only ~= false and not isLarge then
        RestoreNetworkManagerTuning()
        return false
    end

    local nm = ResolveNetworkManager(world, allowOneShotScan)
    if not Core.IsValidObj(nm) then return false end

    local orig = SaveNetworkManagerBaseline(nm)

    local effPlayers = math.max(playerCount or 0, 8)
    local baseTotal = math.floor(tonumber(cfg.total_net_bandwidth_base) or 2400000)
    local perPlayer = math.floor(tonumber(cfg.bandwidth_per_player) or 100000)
    local targetTotal = math.max(baseTotal, effPlayers * perPlayer, tonumber(orig.TotalNetBandwidth) or 0)
    local targetMin = math.max(10000, math.floor(tonumber(cfg.min_dynamic_bandwidth) or 25000))
    local targetMax = math.max(targetMin, math.floor(tonumber(cfg.max_dynamic_bandwidth) or 100000))

    Core.SafeSet(nm, "TotalNetBandwidth", targetTotal)
    Core.SafeSet(nm, "MinDynamicBandwidth", targetMin)
    Core.SafeSet(nm, "MaxDynamicBandwidth", targetMax)
    State.last_bandwidth_players = playerCount

    DebugLog(string.format("AGameNetworkManager tuned (players=%d): Total=%d Min=%d Max=%d",
        playerCount, targetTotal, targetMin, targetMax))
    return true
end

--------------------------------------------------------------------------------
-- 6. UGF1047AnimBudgeterConfig & 3P SkeletalMesh URO (Host-Only Offload)
--------------------------------------------------------------------------------

local function GetAnimBudgeterCDO()
    if Core.IsValidObj(State.anim_budgeter_cdo) then
        return State.anim_budgeter_cdo
    end
    local cdo = StaticFindSafe("/Script/GameFramework1047.Default__GF1047AnimBudgeterConfig")
    if Core.IsValidObj(cdo) then
        State.anim_budgeter_cdo = cdo
        return cdo
    end
    return nil
end

local function ApplyAnimBudgeterLarge()
    local cfg = Config.anim_budgeter
    if type(cfg) ~= "table" or cfg.enabled == false then return false end

    local cdo = GetAnimBudgeterCDO()
    if not Core.IsValidObj(cdo) then return false end

    local params = Core.SafeGet(cdo, "DefaultParameters")
    if not State.anim_budgeter_orig then
        State.anim_budgeter_orig = {
            bEnableAnimationBudgetAllocator = Core.SafeGet(cdo, "bEnableAnimationBudgetAllocator"),
            BudgetInMs = SafeGetField(params, "BudgetInMs"),
            MinQuality = SafeGetField(params, "MinQuality"),
            MaxTickRate = SafeGetField(params, "MaxTickRate"),
            MaxInterpolatedComponents = SafeGetField(params, "MaxInterpolatedComponents"),
            MaxTickedOffsreenComponents = SafeGetField(params, "MaxTickedOffsreenComponents"),
            AutoCalculatedSignificanceMaxDistance = SafeGetField(params, "AutoCalculatedSignificanceMaxDistance"),
        }
    end

    if cfg.enable_allocator ~= nil then
        Core.SafeSet(cdo, "bEnableAnimationBudgetAllocator", cfg.enable_allocator == true)
    end
    if params ~= nil then
        if type(cfg.budget_in_ms) == "number" then
            SafeSetField(params, "BudgetInMs", cfg.budget_in_ms)
        end
        if type(cfg.min_quality) == "number" then
            SafeSetField(params, "MinQuality", cfg.min_quality)
        end
        if type(cfg.max_tick_rate) == "number" then
            SafeSetField(params, "MaxTickRate", math.max(1, math.floor(cfg.max_tick_rate)))
        end
        if type(cfg.max_interpolated_components) == "number" then
            SafeSetField(params, "MaxInterpolatedComponents", math.max(1, math.floor(cfg.max_interpolated_components)))
        end
        if type(cfg.max_ticked_offscreen_components) == "number" then
            -- Exact UE5 struct field spelling from AnimationBudgetAllocator.hpp
            SafeSetField(params, "MaxTickedOffsreenComponents", math.max(0, math.floor(cfg.max_ticked_offscreen_components)))
        end
        if type(cfg.auto_significance_max_distance) == "number" then
            SafeSetField(params, "AutoCalculatedSignificanceMaxDistance", cfg.auto_significance_max_distance)
        end
    end

    State.anim_budgeter_modified = true
    return true
end

local function RestoreAnimBudgeter()
    if not State.anim_budgeter_modified or not State.anim_budgeter_orig then return false end
    local cdo = GetAnimBudgeterCDO()
    if Core.IsValidObj(cdo) then
        local orig = State.anim_budgeter_orig
        if orig.bEnableAnimationBudgetAllocator ~= nil then
            Core.SafeSet(cdo, "bEnableAnimationBudgetAllocator", orig.bEnableAnimationBudgetAllocator)
        end
        local params = Core.SafeGet(cdo, "DefaultParameters")
        if params ~= nil then
            if orig.BudgetInMs ~= nil then SafeSetField(params, "BudgetInMs", orig.BudgetInMs) end
            if orig.MinQuality ~= nil then SafeSetField(params, "MinQuality", orig.MinQuality) end
            if orig.MaxTickRate ~= nil then SafeSetField(params, "MaxTickRate", orig.MaxTickRate) end
            if orig.MaxInterpolatedComponents ~= nil then SafeSetField(params, "MaxInterpolatedComponents", orig.MaxInterpolatedComponents) end
            if orig.MaxTickedOffsreenComponents ~= nil then SafeSetField(params, "MaxTickedOffsreenComponents", orig.MaxTickedOffsreenComponents) end
            if orig.AutoCalculatedSignificanceMaxDistance ~= nil then SafeSetField(params, "AutoCalculatedSignificanceMaxDistance", orig.AutoCalculatedSignificanceMaxDistance) end
        end
    end
    State.anim_budgeter_modified = false
    return true
end

local function ApplyRemoteMeshURO(playerStates, hostPsAddr)
    local cfg = Config.skeletal_mesh_uro
    if type(cfg) ~= "table" or cfg.enabled == false or cfg.enable_update_rate_optimizations == false then
        return 0
    end

    local skipHost = (cfg.apply_to_remote_and_bots_only ~= false)
    local newlyPatched = 0

    for i = 1, #playerStates do
        local ps = playerStates[i]
        if Core.IsValidObj(ps) and not Core.IsCDO(ps) then
            local psAddr = Core.GetAddressKey(ps)
            if not (skipHost and psAddr == hostPsAddr) then
                local pawn = Core.SafeGet(ps, "PawnPrivate")
                if Core.IsValidObj(pawn) then
                    local tpMesh = Core.SafeGet(pawn, "Mesh")
                    if Core.IsValidObj(tpMesh) then
                        local mAddr = Core.GetAddressKey(tpMesh)
                        if not State.patched_meshes[mAddr] then
                            local origUro = Core.SafeGet(tpMesh, "bEnableUpdateRateOptimizations")
                            local okSet = SafeSetBoolOrBit(tpMesh, "bEnableUpdateRateOptimizations", true)
                            if okSet then
                                State.patched_meshes[mAddr] = {
                                    mesh = tpMesh,
                                    orig_uro = origUro,
                                }
                                State.patched_mesh_count = State.patched_mesh_count + 1
                                newlyPatched = newlyPatched + 1
                            end
                        end
                    end
                end
            end
        end
    end
    return newlyPatched
end

local function RestoreAllMeshURO()
    for addr, rec in pairs(State.patched_meshes) do
        if rec and Core.IsValidObj(rec.mesh) and rec.orig_uro ~= nil then
            Core.SafeSet(rec.mesh, "bEnableUpdateRateOptimizations", rec.orig_uro)
        end
        State.patched_meshes[addr] = nil
    end
    State.patched_mesh_count = 0
end

--------------------------------------------------------------------------------
-- 7. Profile Application & Clean Restore (menu / standard / large)
--------------------------------------------------------------------------------

local function ApplyParallelAnimCVars(isLarge)
    local cvarCfg = Config.cvars
    if type(cvarCfg) ~= "table" or cvarCfg.enabled == false then return end
    local pa = cvarCfg.parallel_anim
    if type(pa) ~= "table" or pa.enabled == false then return end
    if not isLarge and pa.apply_in_standard_match == false then return end

    SetCVarSafe("a.ParallelAnimEvaluation", tonumber(pa.a_parallel_anim_evaluation) or 1, 1, "int")
    SetCVarSafe("a.ParallelAnimUpdate", tonumber(pa.a_parallel_anim_update) or 1, 1, "int")
end

local function ApplyLargeMatchCVars()
    local cvarCfg = Config.cvars
    if type(cvarCfg) ~= "table" or cvarCfg.enabled == false then return end
    local lg = cvarCfg.large_match_offload
    if type(lg) ~= "table" then return end

    if type(lg.anim_budget) == "table" and lg.anim_budget.enabled ~= false then
        SetCVarSafe("a.Budget.Enabled", tonumber(lg.anim_budget.a_budget_enabled) or 1, 1, "int")
        SetCVarSafe("a.Budget.BudgetMs", tonumber(lg.anim_budget.a_budget_ms) or 0.35, tonumber(lg.anim_budget.restore_a_budget_ms) or 0.5, "float")
    end

    if type(lg.character_significance) == "table" and lg.character_significance.enabled ~= false then
        SetCVarSafe("significance.budget.Character", tostring(lg.character_significance.value or "1,5,10,44"), tostring(lg.character_significance.restore_value or "5,10,10,35"), "string")
    end

    if type(lg.cosmetics_3p) == "table" and lg.cosmetics_3p.enabled ~= false then
        local c = lg.cosmetics_3p
        SetCVarSafe("1047.cosmetics.3p.ShadowsMode", tonumber(c.shadows_mode) or 0, tonumber(c.restore_shadows_mode) or 1, "int")
        SetCVarSafe("1047.cosmetics.DisableThirdPersonWeaponAnimations", tonumber(c.disable_weapon_animations) or 1, tonumber(c.restore_disable_weapon_animations) or 0, "int")
        SetCVarSafe("1047.cosmetics.DisableThirdPersonFireAnimation", tonumber(c.disable_fire_animation) or 1, tonumber(c.restore_disable_fire_animation) or 0, "int")
        SetCVarSafe("1047.cosmetics.AttachmentDropThirdPersonMaxDistance", tonumber(c.attachment_drop_max_distance) or 0, tonumber(c.restore_attachment_drop_max_distance) or 1000, "int")
    end

    if type(lg.portal_features) == "table" and lg.portal_features.enabled ~= false then
        local p = lg.portal_features
        SetCVarSafe("portal.features.DynamicShadows", tonumber(p.dynamic_shadows) or 0, tonumber(p.restore_dynamic_shadows) or 1, "int")
        SetCVarSafe("portal.features.AO", tonumber(p.ao) or 0, tonumber(p.restore_ao) or 1, "int")
        SetCVarSafe("portal.features.SSR", tonumber(p.ssr) or 0, tonumber(p.restore_ssr) or 1, "int")
    end

    if type(lg.fx_budget) == "table" and lg.fx_budget.enabled ~= false then
        local f = lg.fx_budget
        SetCVarSafe("fx.Budget.Enabled", tonumber(f.fx_budget_enabled) or 1, 1, "int")
        SetCVarSafe("fx.Budget.GameThread", tonumber(f.game_thread) or 0.5, tonumber(f.restore_game_thread) or 1.0, "float")
        SetCVarSafe("fx.Budget.RenderThread", tonumber(f.render_thread) or 0.6, tonumber(f.restore_render_thread) or 1.0, "float")
        SetCVarSafe("fx.Budget.GameThreadConcurrent", tonumber(f.game_thread_concurrent) or 1.5, tonumber(f.restore_game_thread_concurrent) or 3.0, "float")
    end

    if type(lg.portal_replication_view_distance) == "table" and lg.portal_replication_view_distance.enabled == true then
        local pr = lg.portal_replication_view_distance
        SetCVarSafe("1047.net.PortalReplicationViewDistance", tonumber(pr.value) or 7500, tonumber(pr.restore_value) or 10000, "int")
    end

    if type(lg.host_fps_cap) == "table" and lg.host_fps_cap.enabled == true then
        local fc = lg.host_fps_cap
        local cap = math.max(0, math.floor(tonumber(fc.max_fps) or 0))
        if cap > 0 then
            SetCVarSafe("t.MaxFPS", cap, tonumber(fc.restore_max_fps) or 0, "int")
        end
    end
end

local function RestoreEverything(reason)
    RestoreAllCVars(false)
    RestoreAnimBudgeter()
    RestoreAllMeshURO()
    RestoreNetDriverTuning()
    RestoreNetworkManagerTuning()
    State.active_profile = "menu"
    State.last_player_count = -1
    State.last_bandwidth_players = -1
    if reason then
        Log("Restored baseline settings (" .. tostring(reason) .. ").")
    end
end

local function _getClassName(obj)
    local cls = obj:GetClass()
    if Core.IsValidObj(cls) then return cls:GetFName():ToString() end
    return ""
end

local function IsBotPlayerStateO1(ps)
    local addr = Core.GetAddressKey(ps)
    local cached = State.ps_bot_cache[addr]
    if cached ~= nil then return cached end

    local isBot = IsTruthyFlag(Core.SafeGet(ps, "bIsABot"))
    if not isBot then
        local okO, owner = Core.SafeCall(ps, "GetOwner")
        if okO and Core.IsValidObj(owner) and not Core.IsCDO(owner) then
            local okC, clsName = pcall(_getClassName, owner)
            local clsLow = (okC and type(clsName) == "string") and clsName:lower() or ""
            if not clsLow:find("playercontroller", 1, true) then
                if clsLow:find("aicontroller", 1, true) or clsLow:find("botcontroller", 1, true)
                    or clsLow:find("aif1047", 1, true) or clsLow:find("bot", 1, true)
                    or Core.IsValidObj(Core.SafeGet(owner, "BrainComponent"))
                    or Core.IsValidObj(Core.SafeGet(owner, "Blackboard"))
                then
                    isBot = true
                end
            end
        end
    end
    State.ps_bot_cache[addr] = isBot
    return isBot
end

local function ClearMatchTransientCaches()
    State.net_driver = nil
    State.net_driver_addr = ""
    State.net_driver_scanned_for_gs = ""
    State.net_manager = nil
    State.net_manager_addr = ""
    State.net_manager_scanned_for_gs = ""
    State.patched_meshes = {}
    State.patched_mesh_count = 0
    State.ps_bot_cache = {}
    State.last_player_count = -1
    State.last_bandwidth_players = -1
end

local function NotifyChat(msg)
    Log(msg)
    local cc = Config.chat_commands
    if type(cc) == "table" and cc.chat_feedback ~= false then
        EngineCtx:BroadcastLobbyChat(nil, "[HostPerf] " .. tostring(msg), cc.chat_channel or "UI.Chat.Text.Channel.Lobby")
    end
end

--------------------------------------------------------------------------------
-- 8. Live Diagnostics (`hostperf_inspect` / `!perf`)
--------------------------------------------------------------------------------

local function RunInspect(replyInChat)
    local gs = EngineCtx:GetGameState(true)
    local world = EngineCtx:GetWorld(true)
    local gm = EngineCtx:GetGameMode(false)
    local isHost = EngineCtx:IsListenServerHost(false)
    local ksl = EngineCtx:GetKismetSystemLibrary()

    -- Refresh live player counts in O(1) from PlayerArray
    local total, humans, bots = 0, 0, 0
    if Core.IsValidObj(gs) then
        local pa = Core.SafeGet(gs, "PlayerArray")
        if pa then
            local snap = Core.SnapshotTArray(pa)
            for i = 1, #snap do
                local ps = snap[i]
                if Core.IsValidObj(ps) and not Core.IsCDO(ps) then
                    total = total + 1
                    if Core.IsBotPlayerState(ps) then
                        bots = bots + 1
                    else
                        humans = humans + 1
                    end
                end
            end
        end
    end

    local nd = ResolveNetDriver(world, true)
    local nm = ResolveNetworkManager(world, true)
    local abCdo = GetAnimBudgeterCDO()

    Log("================================================================")
    Log("=== HostPerformance LIVE INSPECT ===")
    Log("================================================================")
    Log(string.format("  Enabled=%s | HostOnly=%s | IsListenServerHost=%s",
        tostring(Config.enabled ~= false), tostring(Config.host_only ~= false), tostring(isHost)))
    Log(string.format("  ActiveProfile=%s | Threshold=>%d | ForceLarge=%s | Players=%d (Humans=%d, Bots=%d)",
        tostring(State.active_profile),
        math.floor(tonumber(Config.large_match_threshold) or 8),
        tostring(IsLargeOverrideActive()),
        total, humans, bots))
    Log("  World: " .. (Core.IsValidObj(world) and Core.GetObjFullName(world) or "<none>"))
    Log("  GameState: " .. (Core.IsValidObj(gs) and Core.GetObjFullName(gs) or "<none>"))

    -- UNetDriver
    Log("-- [1] UNetDriver --")
    if Core.IsValidObj(nd) then
        local orig = State.net_driver_orig[Core.GetAddressKey(nd)]
        local clientConns = Core.SafeGet(nd, "ClientConnections")
        local connCount = clientConns and (Core.GetArrayNum(clientConns) or 0) or 0
        Log("  Object: " .. Core.GetObjFullName(nd) .. " (Name=" .. Core.ToLuaString(Core.SafeGet(nd, "NetDriverName")) .. ", ClientConns=" .. tostring(connCount) .. ")")
        Log(string.format("  bClampListenServerTickRate = %s (orig=%s)",
            tostring(Core.SafeGet(nd, "bClampListenServerTickRate")), tostring(orig and orig.bClampListenServerTickRate)))
        Log(string.format("  NetServerMaxTickRate       = %s (orig=%s)",
            tostring(Core.SafeGet(nd, "NetServerMaxTickRate")), tostring(orig and orig.NetServerMaxTickRate)))
        Log(string.format("  MaxNetTickRate             = %s (orig=%s)",
            tostring(Core.SafeGet(nd, "MaxNetTickRate")), tostring(orig and orig.MaxNetTickRate)))
        Log(string.format("  MaxClientRate              = %s (orig=%s)",
            tostring(Core.SafeGet(nd, "MaxClientRate")), tostring(orig and orig.MaxClientRate)))
        Log(string.format("  MaxInternetClientRate      = %s (orig=%s)",
            tostring(Core.SafeGet(nd, "MaxInternetClientRate")), tostring(orig and orig.MaxInternetClientRate)))
        Log(string.format("  SpawnPrioritySeconds=%s | RelevantTimeout=%s",
            tostring(Core.SafeGet(nd, "SpawnPrioritySeconds")), tostring(Core.SafeGet(nd, "RelevantTimeout"))))
    else
        Log("  <not found — start or host a match first>")
    end

    -- UGF1047ServerTickRateManager (diagnostic read-only)
    if Core.IsValidObj(gm) then
        local trm = Core.SafeGet(gm, "TickRateManager")
        if Core.IsValidObj(trm) then
            local opts = Core.SafeGet(trm, "Options")
            local trArr = Core.IsValidObj(opts) and Core.SafeGet(opts, "TickRates") or nil
            local trCnt = trArr and (Core.GetArrayNum(trArr) or 0) or 0
            Log(string.format("  GameMode.TickRateManager: %s (TickRates=%d, PlayerLoad=%s)",
                Core.GetObjFullName(trm), trCnt, tostring(Core.IsValidObj(opts) and Core.SafeGet(opts, "PlayerLoad") or "nil")))
        end
    end

    -- AGameNetworkManager
    Log("-- [2] AGameNetworkManager --")
    if Core.IsValidObj(nm) then
        local orig = State.net_manager_orig[Core.GetAddressKey(nm)]
        Log("  Object: " .. Core.GetObjFullName(nm))
        Log(string.format("  TotalNetBandwidth          = %s (orig=%s)",
            tostring(Core.SafeGet(nm, "TotalNetBandwidth")), tostring(orig and orig.TotalNetBandwidth)))
        Log(string.format("  MinDynamicBandwidth        = %s (orig=%s)",
            tostring(Core.SafeGet(nm, "MinDynamicBandwidth")), tostring(orig and orig.MinDynamicBandwidth)))
        Log(string.format("  MaxDynamicBandwidth        = %s (orig=%s)",
            tostring(Core.SafeGet(nm, "MaxDynamicBandwidth")), tostring(orig and orig.MaxDynamicBandwidth)))
        Log(string.format("  AdjustedNetSpeed=%s | bUseDistanceBasedRelevancy=%s",
            tostring(Core.SafeGet(nm, "AdjustedNetSpeed")), tostring(Core.SafeGet(nm, "bUseDistanceBasedRelevancy"))))
    else
        Log("  <not found>")
    end

    -- UGF1047AnimBudgeterConfig & 3P Mesh URO
    Log("-- [3] AnimBudgeter & 3P SkeletalMesh URO --")
    if Core.IsValidObj(abCdo) then
        local p = Core.SafeGet(abCdo, "DefaultParameters")
        Log(string.format("  bEnableAnimationBudgetAllocator=%s (modified=%s)",
            tostring(Core.SafeGet(abCdo, "bEnableAnimationBudgetAllocator")), tostring(State.anim_budgeter_modified)))
        if p ~= nil then
            Log(string.format("  BudgetInMs=%s | MinQuality=%s | MaxTickRate=%s | MaxInterp=%s | MaxOffscreen=%s | MaxDist=%s",
                tostring(SafeGetField(p, "BudgetInMs")),
                tostring(SafeGetField(p, "MinQuality")),
                tostring(SafeGetField(p, "MaxTickRate")),
                tostring(SafeGetField(p, "MaxInterpolatedComponents")),
                tostring(SafeGetField(p, "MaxTickedOffsreenComponents")),
                tostring(SafeGetField(p, "AutoCalculatedSignificanceMaxDistance"))))
        end
    else
        Log("  UGF1047AnimBudgeterConfig CDO: <not found>")
    end
    Log(string.format("  Remote/Bot 3P SkeletalMeshes with URO enabled: %d", State.patched_mesh_count))

    -- CVar Write Verification + Zero-Bot-Nerf Proof
    Log("-- [4] CVar Write Verification --")
    local okHtn, htnVal = ReadCVarValue(ksl, "1047.ai.HTNTimeBudget", "float")
    Log(string.format("  [GUARD] 1047.ai.HTNTimeBudget = %s (untouched — ZERO bot nerfs!)",
        okHtn and FormatCVarNumber(htnVal) or "<unreadable>"))

    local appliedKeys = {}
    for k, _ in pairs(State.applied_cvars) do
        appliedKeys[#appliedKeys + 1] = k
    end
    table.sort(appliedKeys)
    if #appliedKeys == 0 then
        Log("  No HostPerformance CVars currently active (profile=" .. tostring(State.active_profile) .. ").")
    else
        for i = 1, #appliedKeys do
            local k = appliedKeys[i]
            local rec = State.applied_cvars[k]
            local liveStr = "n/a"
            if rec.kind ~= "string" then
                local okLive, liveVal = ReadCVarValue(ksl, k, rec.kind)
                if okLive and liveVal ~= nil then
                    liveStr = FormatCVarNumber(liveVal)
                end
            end
            Log(string.format("  %-52s = %-12s | live=%-10s | restore=%-10s | status=%s (%s)",
                k, tostring(rec.applied), liveStr, tostring(rec.restore), tostring(rec.verified), tostring(rec.exec_via)))
        end
    end
    Log("================================================================")

    if replyInChat then
        local ndTick = Core.IsValidObj(nd) and tostring(Core.SafeGet(nd, "NetServerMaxTickRate")) or "n/a"
        local nmBw = Core.IsValidObj(nm) and tostring(Core.SafeGet(nm, "TotalNetBandwidth")) or "n/a"
        NotifyChat(string.format("Profile=%s | Players=%d (%dH/%dB) | NetTick=%s | TotalBW=%s | 3P-URO=%d | CVars=%d (full dump in UE4SS.log)",
            tostring(State.active_profile), total, humans, bots, ndTick, nmBw, State.patched_mesh_count, #appliedKeys))
    end
end

--------------------------------------------------------------------------------
-- 9. Config Loading, Commands & ChatBus Integration
--------------------------------------------------------------------------------

local function ReloadConfig(reason)
    Config = Core.LoadJsonConfig(MOD_DIR .. "config.json", DEFAULT_CONFIG, Log)
    Log(string.format("(%s) Config loaded (enabled=%s, threshold=>%d, force_large=%s).",
        tostring(reason),
        tostring(Config.enabled ~= false),
        math.floor(tonumber(Config.large_match_threshold) or 8),
        tostring(Config.force_large_profile == true)))

    if reason ~= "startup" then
        RestoreEverything("config reload (" .. tostring(reason) .. ")")
    end
    if Config.enabled == false then
        return
    end

    -- Force re-evaluation on next tick
    State.active_profile = "reload_pending"
    State.last_player_count = -1
    State.last_bandwidth_players = -1
end

local function HandleChatCommand(rawText)
    local text = Core.Trim(rawText or "")
    local tokens = Core.SplitArgs(text)
    if #tokens == 0 then return end
    if tokens[1]:lower() ~= "!perf" then return end

    local sub = (tokens[2] or "inspect"):lower()
    if sub == "inspect" or sub == "status" then
        RunInspect(true)
    elseif sub == "reload" then
        ReloadConfig("chat")
        NotifyChat("Reloaded HostPerformance config.json.")
    elseif sub == "on" or sub == "enable" then
        Config.enabled = true
        State.active_profile = "reload_pending"
        NotifyChat("HostPerformance ENABLED.")
    elseif sub == "off" or sub == "disable" then
        Config.enabled = false
        RestoreEverything("chat !perf off")
        NotifyChat("HostPerformance DISABLED & defaults restored.")
    elseif sub == "large" then
        State.force_large_override = true
        State.active_profile = "reload_pending"
        NotifyChat("Forced LARGE-match offload profile ON (use !perf auto to return to threshold scaling).")
    elseif sub == "auto" then
        State.force_large_override = nil
        State.active_profile = "reload_pending"
        NotifyChat(string.format("Returned to AUTO profile scaling (threshold > %d players/bots).",
            math.floor(tonumber(Config.large_match_threshold) or 8)))
    else
        NotifyChat("Usage: !perf [inspect|reload|on|off|large|auto]")
    end
end

local function OnChatBusEntry(entry)
    if type(entry) ~= "table" then return end
    if type(Config.chat_commands) == "table" and Config.chat_commands.enabled == false then return end
    -- Strictly Host-only local player chat commands
    if entry.is_local ~= true then return end
    local msg = Core.Trim(tostring(entry.msg or ""))
    if #msg < 5 then return end
    if msg:sub(1, 5):lower() == "!perf" then
        local nextChar = msg:sub(6, 6)
        if nextChar == "" or nextChar:match("%s") then
            pcall(HandleChatCommand, msg)
        end
    end
end

local function PollChatBus()
    if not State.chat_bus then
        State.chat_bus = Core.CreateChatBusSubscriber({
            mod_name = MOD_NAME,
            engine = EngineCtx,
        })
        State.chat_bus_cb = OnChatBusEntry
    end
    State.chat_bus.Poll(State.chat_bus_cb)
end

local function RegisterConsoleCmds()
    local cmds = {
        hostperf_inspect = function() RunInspect(false) end,
        hostperf_reload = function() ReloadConfig("console") end,
        hostperf_restore = function() RestoreEverything("console hostperf_restore") end,
        hostperf_force_large = function()
            if State.force_large_override == true then
                State.force_large_override = nil
                Log("Force-large override cleared (back to AUTO threshold scaling).")
            else
                State.force_large_override = true
                Log("Force-large override ENABLED (large profile will activate in current/next match).")
            end
            State.active_profile = "reload_pending"
        end,
    }
    for name, fn in pairs(cmds) do
        pcall(function()
            RegisterConsoleCommandHandler(name, function()
                ExecuteInGameThread(function() pcall(fn) end)
                return true
            end)
        end)
    end
    Log("Registered console commands: hostperf_inspect, hostperf_reload, hostperf_restore, hostperf_force_large")
end

--------------------------------------------------------------------------------
-- 10. Main O(1) GameThread Monitor Loop (Zero Closures, Zero FindAllOf)
--------------------------------------------------------------------------------

local function RunTickBody()
    PollChatBus()

    if Config.enabled == false then
        if State.active_profile ~= "menu" then
            RestoreEverything("disabled")
        end
        return
    end

    local gs = EngineCtx:GetGameState(false)
    if not Core.IsValidObj(gs) then
        if State.active_profile ~= "menu" or State.active_gs_addr ~= "" then
            RestoreEverything("returned to menu")
            ClearMatchTransientCaches()
            State.active_gs_addr = ""
            Core.RunLuaGC(false)
        end
        return
    end

    -- 100% Host-Only Authority Guard
    if Config.host_only ~= false and not EngineCtx:IsListenServerHost(false) then
        if State.active_profile ~= "menu" then
            RestoreEverything("non-host client")
        end
        return
    end

    local gsAddr = Core.GetAddressKey(gs)
    local isNewMatch = (gsAddr ~= State.active_gs_addr)
    if isNewMatch then
        State.active_gs_addr = gsAddr
        ClearMatchTransientCaches()
        State.active_profile = "match_init"
        Core.RunLuaGC(false)
        DebugLog("Detected new hosted match GameState: " .. Core.GetObjFullName(gs))
    end

    -- O(1) population check from GameState.PlayerArray
    local pa = Core.SafeGet(gs, "PlayerArray")
    if pa == nil then return end

    local snap = Core.SnapshotTArray(pa)
    local total, humans, bots = 0, 0, 0
    for i = 1, #snap do
        local ps = snap[i]
        if Core.IsValidObj(ps) and not Core.IsCDO(ps) then
            total = total + 1
            if IsBotPlayerStateO1(ps) then
                bots = bots + 1
            else
                humans = humans + 1
            end
        end
    end

    State.total_players = total
    State.human_count = humans
    State.bot_count = bots

    local threshold = math.max(1, math.floor(tonumber(Config.large_match_threshold) or 8))
    local wantLarge = IsLargeOverrideActive() or (total > threshold)
    local targetProfile = wantLarge and "large" or "standard"
    local profileChanged = (targetProfile ~= State.active_profile)

    local world = EngineCtx:GetWorld(false)

    if profileChanged then
        local prevProfile = State.active_profile
        State.active_profile = targetProfile

        -- One-shot fallback scan allowed strictly on first match init if UWorld.NetDriver/NetworkManager were nil
        ApplyNetDriverTuning(world, wantLarge, isNewMatch)
        ApplyNetworkManagerTuning(world, total, wantLarge, isNewMatch)
        ApplyParallelAnimCVars(wantLarge)

        if wantLarge then
            ApplyAnimBudgeterLarge()
            ApplyLargeMatchCVars()
            Log(string.format("Activated LARGE-MATCH host offload profile (%s -> large | %d players: %dH/%dB | threshold >%d).",
                tostring(prevProfile), total, humans, bots, threshold))
        else
            RestoreAllCVars(true)
            RestoreAnimBudgeter()
            RestoreAllMeshURO()
            Log(string.format("Activated STANDARD host profile (%s -> standard | %d players: %dH/%dB | threshold >%d).",
                tostring(prevProfile), total, humans, bots, threshold))
        end
    else
        -- Steady-state O(1) maintenance:
        -- 1) If NetDriver wasn't ready on the very first frame of the match, grab it in O(1) via world.NetDriver
        if not Core.IsValidObj(State.net_driver) and Core.IsValidObj(world) then
            ApplyNetDriverTuning(world, wantLarge, false)
        end
        -- 2) If player count grew in a large match, scale AGameNetworkManager bandwidth proportionally (O(1))
        if wantLarge and total ~= State.last_bandwidth_players then
            ApplyNetworkManagerTuning(world, total, true, false)
        end
    end

    -- 3) Apply 3P SkeletalMesh URO to any newly spawned remote/bot pawns in O(1) during large matches
    if wantLarge and total > 0 then
        local hostPC = EngineCtx:GetHostPlayerController(false)
        local hostPS = Core.IsValidObj(hostPC) and Core.SafeGet(hostPC, "PlayerState") or nil
        local hostPsAddr = Core.IsValidObj(hostPS) and Core.GetAddressKey(hostPS) or ""
        local newly = ApplyRemoteMeshURO(snap, hostPsAddr)
        if newly > 0 then
            DebugLog(string.format("Enabled 3P SkeletalMesh URO on %d new remote/bot pawn(s) (total=%d).",
                newly, State.patched_mesh_count))
        end
    end

    State.last_player_count = total
end

local function RunTick()
    local ok, err = pcall(RunTickBody)
    if not ok then
        Log("ERROR in tick: " .. tostring(err))
    end
end

--------------------------------------------------------------------------------
-- 11. Startup
--------------------------------------------------------------------------------

Log("Initializing HostPerformance (100% Host-Only, Zero Bot Nerfs)...")
ReloadConfig("startup")
RegisterConsoleCmds()

local pollMs = math.max(250, math.floor(tonumber(Config.poll_interval_ms) or 1000))
Core.LoopGameThread(pollMs, function()
    RunTick()
    return false
end)

Log(string.format("HostPerformance ready (poll=%dms, large_match_threshold=>%d).",
    pollMs, math.floor(tonumber(Config.large_match_threshold) or 8)))
