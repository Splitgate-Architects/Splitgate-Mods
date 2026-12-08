-- ============================================================================
-- LobbyHost Module 5: performance.lua (v2.0) — 100% Host-Only Listen-Server Optimizer
-- Target: Splitgate 2 / Splitgate: Arena Reloaded (PortalWars2, UE 5.5.4)
--
-- v2 Enhancements:
--   1. Zero-Freeze CVar-Diffing: KSL readback before every ExecuteConsoleCommand.
--   2. Native Telemetry: GF1047PerformanceStatSubsystem (GT/RT/RHI/GPU ms),
--      ServerPerformanceStatComponent (FPS/NetRate/PktLoss) & KSL:GetFrameCount()
--      rolling Avg / 1% Low FPS + real-time Bottleneck classification.
--   3. Human-Only Bandwidth Scaling: scales TotalNetBandwidth strictly by live
--      human players / ClientConnections (never wasted on bots).
--   4. Hitbox-Safe AnimBudgeter: never pushes MaxTickedOffsreenComponents below
--      live total player count.
--   5. ZERO Bot Nerfs: never touches `1047.ai.HTNTimeBudget`.
-- ============================================================================

local Perf = {
    _v2 = true,
}

local MOD_NAME = "LobbyHost"
local Core = nil
local EngineCtx = nil
local MOD_DIR = "SplitgateMods/LobbyHost/"

local function Log(msg)
    print("[LobbyHost:Perf] " .. tostring(msg) .. "\n")
end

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
    telemetry = {
        enabled = true,
        sample_window = 30,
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
        human_only_scaling = true,
        min_humans_for_scaling = 2,
        total_net_bandwidth_base = 2400000,
        bandwidth_per_player = 100000,
        min_dynamic_bandwidth = 25000,
        max_dynamic_bandwidth = 100000,
    },
    anim_budgeter = {
        enabled = true,
        enable_allocator = true,
        hitbox_safe_offscreen = true,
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
        diff_before_write = true,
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

local FORBIDDEN_BOT_NERF_CVARS = {
    ["1047.ai.htntimebudget"] = true,
}

-- 4 overlap groups owned by BetterPerf when SG2_BETTERPERF_ACTIVE is set
local BETTERPERF_OVERLAP_CVARS = {
    ["portal.features.DynamicShadows"] = true,
    ["portal.features.AO"] = true,
    ["portal.features.SSR"] = true,
    ["1047.cosmetics.3p.ShadowsMode"] = true,
    ["1047.cosmetics.DisableThirdPersonWeaponAnimations"] = true,
    ["1047.cosmetics.DisableThirdPersonFireAnimation"] = true,
    ["1047.cosmetics.AttachmentDropThirdPersonMaxDistance"] = true,
    ["fx.Budget.Enabled"] = true,
    ["fx.Budget.GameThread"] = true,
    ["fx.Budget.RenderThread"] = true,
    ["fx.Budget.GameThreadConcurrent"] = true,
    ["t.MaxFPS"] = true,
}

local function IsBetterPerfActive()
    if rawget(_G, "SG2_BETTERPERF_ACTIVE") == true then return true end
    if Core and type(Core.GetSharedVar) == "function" then
        local v = Core.GetSharedVar("SG2_BETTERPERF_ACTIVE")
        if v == true or v == 1 or v == "1" or v == "true" then return true end
    end
    return false
end

local TelemetrySortScratch = {}

--------------------------------------------------------------------------------
-- 3. Runtime State (Strictly O(1) Cached References & Baselines)
--------------------------------------------------------------------------------

local Config = {}

local function NewTelemetryState()
    return {
        last_frame_count = nil,
        last_clock = nil,
        fps_samples = {},
        fps_head = 0,
        fps_count = 0,
        avg_fps = nil,
        low_fps = nil,
        client_fps = nil,
        server_fps = nil,
        frame_ms = nil,
        gt_ms = nil,
        rt_ms = nil,
        rhi_ms = nil,
        gpu_ms = nil,
        bottleneck = "N/A",
        net_in = nil,
        net_out = nil,
        pkt_loss_in = nil,
        pkt_loss_out = nil,
        stat_sub = nil,
        stat_sub_scanned = false,
        sub_lib = nil,
        stat_sub_class = nil,
        stat_fn_name = nil,
    }
end

local State = {
    active_gs_addr = "",
    active_profile = "menu", -- "menu" | "standard" | "large"
    total_players = 0,
    human_count = 0,
    bot_count = 0,
    last_player_count = -1,
    last_bandwidth_humans = -1,
    last_client_conns = -1,
    force_large_override = nil,

    net_driver = nil,
    net_driver_addr = "",
    net_driver_scanned_for_gs = "",
    net_driver_orig = {},

    net_manager = nil,
    net_manager_addr = "",
    net_manager_scanned_for_gs = "",
    net_manager_orig = {},

    anim_budgeter_cdo = nil,
    anim_budgeter_orig = nil,
    anim_budgeter_modified = false,
    anim_offscreen_applied = 0,

    patched_meshes = {},
    patched_mesh_count = 0,
    ps_bot_cache = {},

    applied_cvars = {},
    cvar_writes = 0,
    cvar_diff_skips = 0,

    telemetry = NewTelemetryState(),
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
-- 4. Zero-Freeze CVar Helper (KSL Readback Diff + ExecuteConsoleCommand)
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

local function IsDiffBeforeWriteEnabled()
    return type(Config.cvars) ~= "table" or Config.cvars.diff_before_write ~= false
end

local function SetCVarSafe(name, value, restoreFallback, kind)
    local low = tostring(name or ""):lower()
    if FORBIDDEN_BOT_NERF_CVARS[low] then
        Log("BLOCKED forbidden bot-nerf CVar write: " .. tostring(name))
        return false
    end
    if BETTERPERF_OVERLAP_CVARS[name] and IsBetterPerfActive() then
        return false
    end

    local ksl = EngineCtx:GetKismetSystemLibrary()
    local rec = State.applied_cvars[name]
    local okCur, curVal = ReadCVarValue(ksl, name, kind)

    if not rec then
        local restoreVal = restoreFallback
        if okCur and curVal ~= nil and kind ~= "string" then
            restoreVal = curVal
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
    if rec.applied == valStr and (rec.verified == "OK" or rec.verified == "OK(diff-skip)") then
        return true
    end

    -- Zero-Freeze CVar Diff: skip ExecuteConsoleCommand completely when already at target
    if IsDiffBeforeWriteEnabled() and kind ~= "string" and okCur and curVal ~= nil and ValuesMatch(value, curVal, kind) then
        rec.applied = valStr
        rec.readback = curVal
        rec.verified = "OK(diff-skip)"
        rec.exec_via = "DIFF_SKIP"
        State.cvar_diff_skips = State.cvar_diff_skips + 1
        DebugLog(string.format("CVar %s = %s [OK(diff-skip)]", name, valStr))
        return true
    end

    State.cvar_writes = State.cvar_writes + 1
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
    if BETTERPERF_OVERLAP_CVARS[name] and IsBetterPerfActive() then
        State.applied_cvars[name] = nil
        return false
    end
    if rec.restore == nil then
        State.applied_cvars[name] = nil
        return false
    end

    local valStr = (rec.kind == "string") and tostring(rec.restore) or FormatCVarNumber(rec.restore)
    if IsDiffBeforeWriteEnabled() and rec.kind ~= "string" then
        local ksl = EngineCtx:GetKismetSystemLibrary()
        local okCur, curVal = ReadCVarValue(ksl, name, rec.kind)
        if okCur and curVal ~= nil and ValuesMatch(rec.restore, curVal, rec.kind) then
            State.cvar_diff_skips = State.cvar_diff_skips + 1
            State.applied_cvars[name] = nil
            DebugLog(string.format("Restore CVar %s skipped (already %s)", name, valStr))
            return true
        end
    end

    State.cvar_writes = State.cvar_writes + 1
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
-- 5. Host UNetDriver & Human-Only AGameNetworkManager Scaling
--------------------------------------------------------------------------------

local function ResolveNetDriver(world, allowOneShotScan)
    if Core.IsValidObj(State.net_driver) then
        return State.net_driver
    end

    if Core.IsValidObj(world) then
        local nd = Core.SafeGet(world, "NetDriver")
        if Core.IsValidObj(nd) and not Core.IsCDO(nd) then
            State.net_driver = nd
            State.net_driver_addr = Core.GetAddressKey(nd)
            return nd
        end
    end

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

    if Core.IsValidObj(world) then
        local nm = Core.SafeGet(world, "NetworkManager")
        if Core.IsValidObj(nm) and not Core.IsCDO(nm) then
            State.net_manager = nm
            State.net_manager_addr = Core.GetAddressKey(nm)
            return nm
        end
    end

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

local function GetHumanNetCount(world, humans)
    local nd = ResolveNetDriver(world, false)
    local remoteConns = 0
    if Core.IsValidObj(nd) then
        local cc = Core.SafeGet(nd, "ClientConnections")
        if cc then
            remoteConns = math.max(0, tonumber(Core.GetArrayNum(cc)) or 0)
        end
    end
    local effectiveHumans = math.max(humans or 0, remoteConns + 1)
    return effectiveHumans, remoteConns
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
    State.last_bandwidth_humans = -1
    State.last_client_conns = -1
end

local function ApplyNetworkManagerTuning(world, totalPlayers, humanCount, isLarge, allowOneShotScan)
    local cfg = Config.network_manager
    if type(cfg) ~= "table" or cfg.enabled == false then return false end

    if cfg.scale_in_large_match_only ~= false and not isLarge then
        RestoreNetworkManagerTuning()
        return false
    end

    local humanOnly = (cfg.human_only_scaling ~= false)
    local effectiveHumans, remoteConns = GetHumanNetCount(world, humanCount)
    if humanOnly then
        local minHumans = math.max(1, math.floor(tonumber(cfg.min_humans_for_scaling) or 2))
        if effectiveHumans < minHumans and remoteConns == 0 then
            RestoreNetworkManagerTuning()
            State.last_bandwidth_humans = effectiveHumans
            State.last_client_conns = remoteConns
            DebugLog("Solo host + bots only: skipping TotalNetBandwidth bloat.")
            return false
        end
    end

    local nm = ResolveNetworkManager(world, allowOneShotScan)
    if not Core.IsValidObj(nm) then return false end

    local orig = SaveNetworkManagerBaseline(nm)
    local scaleCount = humanOnly and effectiveHumans or math.max(totalPlayers or 0, 8)
    local baseTotal = math.floor(tonumber(cfg.total_net_bandwidth_base) or 2400000)
    local perPlayer = math.floor(tonumber(cfg.bandwidth_per_player) or 100000)
    local targetTotal = math.max(baseTotal, scaleCount * perPlayer, tonumber(orig.TotalNetBandwidth) or 0)
    local targetMin = math.max(10000, math.floor(tonumber(cfg.min_dynamic_bandwidth) or 25000))
    local targetMax = math.max(targetMin, math.floor(tonumber(cfg.max_dynamic_bandwidth) or 100000))

    Core.SafeSet(nm, "TotalNetBandwidth", targetTotal)
    Core.SafeSet(nm, "MinDynamicBandwidth", targetMin)
    Core.SafeSet(nm, "MaxDynamicBandwidth", targetMax)
    State.last_bandwidth_humans = effectiveHumans
    State.last_client_conns = remoteConns

    DebugLog(string.format("AGameNetworkManager tuned (humans=%d, conns=%d, scaleCount=%d): Total=%d Min=%d Max=%d",
        effectiveHumans, remoteConns, scaleCount, targetTotal, targetMin, targetMax))
    return true
end

--------------------------------------------------------------------------------
-- 6. Hitbox-Safe UGF1047AnimBudgeterConfig & 3P SkeletalMesh URO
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

local function ApplyAnimBudgeterLarge(totalPlayers)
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

    local safeOffscreen = 0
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

        local cfgOffscreen = math.max(0, math.floor(tonumber(cfg.max_ticked_offscreen_components) or 2))
        if cfg.hitbox_safe_offscreen ~= false then
            safeOffscreen = math.max(cfgOffscreen, math.max(0, math.floor(tonumber(totalPlayers) or 0)))
        else
            safeOffscreen = cfgOffscreen
        end
        -- Exact UE5 struct field spelling from AnimationBudgetAllocator.hpp
        SafeSetField(params, "MaxTickedOffsreenComponents", safeOffscreen)

        if type(cfg.auto_significance_max_distance) == "number" then
            SafeSetField(params, "AutoCalculatedSignificanceMaxDistance", cfg.auto_significance_max_distance)
        end
    end

    State.anim_offscreen_applied = safeOffscreen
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
    State.anim_offscreen_applied = 0
    return true
end

local function ApplyRemoteMeshURO(tickPlayers, hostPsAddr)
    local cfg = Config.skeletal_mesh_uro
    if type(cfg) ~= "table" or cfg.enabled == false or cfg.enable_update_rate_optimizations == false then
        return 0
    end

    local skipHost = (cfg.apply_to_remote_and_bots_only ~= false)
    local newlyPatched = 0

    for i = 1, #tickPlayers do
        local entry = tickPlayers[i]
        local ps = entry.ps or entry
        local psAddr = entry.addr or (Core.IsValidObj(ps) and Core.GetAddressKey(ps) or "")
        if psAddr ~= "" and not (skipHost and psAddr == hostPsAddr) then
            local pawn = entry.pawn ~= nil and entry.pawn or (Core.IsValidObj(ps) and Core.SafeGet(ps, "PawnPrivate") or nil)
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
-- 7. Native Telemetry (PerformanceStatSubsystem + ServerPerfStat + GetFrameCount)
--------------------------------------------------------------------------------

local function ResolvePerfStatSubsystem()
    local tel = State.telemetry
    if Core.IsValidObj(tel.stat_sub) then
        return tel.stat_sub
    end
    if tel.stat_sub_scanned then
        return nil
    end

    -- O(1) GameInstanceSubsystem path first (ZERO GUObjectArray scan!)
    local pc = Core.GetLocalPlayerController(false)
    local gs = EngineCtx:GetGameState(false)
    local world = EngineCtx:GetWorld(false)
    local lp = Core.GetLocalPlayer(false)
    local ctxObj = Core.IsValidObj(pc) and pc
        or (Core.IsValidObj(gs) and gs
        or (Core.IsValidObj(world) and world or lp))
    if Core.IsValidObj(ctxObj) then
        if not Core.IsValidObj(tel.sub_lib) then
            local okL, lib = pcall(StaticFindObject, "/Script/Engine.Default__SubsystemBlueprintLibrary")
            if okL and Core.IsValidObj(lib) then tel.sub_lib = lib end
        end
        if not Core.IsValidObj(tel.stat_sub_class) then
            local okC, cls = pcall(StaticFindObject, "/Script/GameFramework1047.GF1047PerformanceStatSubsystem")
            if okC and Core.IsValidObj(cls) then tel.stat_sub_class = cls end
        end
        if Core.IsValidObj(tel.sub_lib) and Core.IsValidObj(tel.stat_sub_class) then
            local okS, sub = Core.SafeCall(tel.sub_lib, "GetGameInstanceSubsystem", ctxObj, tel.stat_sub_class)
            if okS and Core.IsValidObj(sub) then
                tel.stat_sub = sub
                tel.stat_sub_scanned = true
                return sub
            end
        end
    end

    tel.stat_sub_scanned = true
    local sub = Core.FindFirstNonDefaultOf("GF1047PerformanceStatSubsystem")
    if Core.IsValidObj(sub) then
        tel.stat_sub = sub
        return sub
    end
    return nil
end

local function ReadPerfStatMs(sub, enumId)
    if not Core.IsValidObj(sub) then return nil end
    local tel = State.telemetry
    if tel.stat_fn_name == false then return nil end

    local fnName = tel.stat_fn_name
    local val = nil
    if fnName then
        local ok, res = Core.SafeCall(sub, fnName, enumId)
        if ok and type(res) == "number" then
            val = res
        end
    else
        for _, candidate in ipairs({ "GetStat", "GetCachedStat" }) do
            local ok, res = Core.SafeCall(sub, candidate, enumId)
            if ok and type(res) == "number" then
                tel.stat_fn_name = candidate
                val = res
                break
            end
        end
        if not tel.stat_fn_name then
            tel.stat_fn_name = false
            return nil
        end
    end

    if type(val) ~= "number" then return nil end
    -- Frame/thread times (enums 3..7) in seconds -> convert to ms when < 0.5
    if enumId >= 3 and enumId <= 7 and val > 0 and val < 0.5 then
        val = val * 1000.0
    end
    return val
end

local function ClassifyBottleneck(gtMs, rtMs, gpuMs)
    local topVal, secondVal = 0.0, 0.0
    local topName = nil

    if type(gtMs) == "number" and gtMs > 0 then
        topVal, topName = gtMs, "GameThread"
    end
    if type(rtMs) == "number" and rtMs > 0 then
        if rtMs > topVal then
            secondVal = topVal
            topVal, topName = rtMs, "RenderThread"
        elseif rtMs > secondVal then
            secondVal = rtMs
        end
    end
    if type(gpuMs) == "number" and gpuMs > 0 then
        if gpuMs > topVal then
            secondVal = topVal
            topVal, topName = gpuMs, "GPU"
        elseif gpuMs > secondVal then
            secondVal = gpuMs
        end
    end

    if not topName then return "N/A" end
    if secondVal > 0 and topVal > 0 and ((topVal - secondVal) / topVal) <= 0.10 then
        return "Balanced"
    end
    return topName
end

local function ResetTelemetrySamples()
    local tel = State.telemetry
    tel.last_frame_count = nil
    tel.last_clock = nil
    tel.fps_samples = {}
    tel.fps_head = 0
    tel.fps_count = 0
    tel.avg_fps = nil
    tel.low_fps = nil
    tel.client_fps = nil
    tel.server_fps = nil
    tel.frame_ms = nil
    tel.gt_ms = nil
    tel.rt_ms = nil
    tel.rhi_ms = nil
    tel.gpu_ms = nil
    tel.bottleneck = "N/A"
    tel.net_in = nil
    tel.net_out = nil
    tel.pkt_loss_in = nil
    tel.pkt_loss_out = nil
end

local function SampleTelemetry(gs)
    if type(Config.telemetry) == "table" and Config.telemetry.enabled == false then
        return
    end
    local tel = State.telemetry
    local ksl = EngineCtx:GetKismetSystemLibrary()

    -- 1) KSL:GetFrameCount() rolling Avg / 1% Low FPS (zero-alloc ring buffer + scratch sort)
    if Core.IsValidObj(ksl) then
        local okFC, fc = Core.SafeCall(ksl, "GetFrameCount")
        local nowClk = os.clock()
        if okFC and type(fc) == "number" then
            if type(tel.last_frame_count) == "number" and type(tel.last_clock) == "number" then
                local dt = nowClk - tel.last_clock
                local df = fc - tel.last_frame_count
                if dt >= 0.25 and df > 0 then
                    local fps = math.max(1.0, math.min(1000.0, df / dt))
                    local maxWin = math.max(5, math.floor(tonumber((Config.telemetry or {}).sample_window) or 30))
                    local samples = tel.fps_samples
                    local head = (tel.fps_head % maxWin) + 1
                    tel.fps_head = head
                    samples[head] = fps
                    local cnt = math.min(maxWin, (tel.fps_count or 0) + 1)
                    tel.fps_count = cnt

                    local sum = 0.0
                    for i = 1, cnt do
                        local v = samples[i]
                        sum = sum + v
                        TelemetrySortScratch[i] = v
                    end
                    for i = cnt + 1, #TelemetrySortScratch do
                        TelemetrySortScratch[i] = nil
                    end
                    table.sort(TelemetrySortScratch)
                    local lowCount = math.max(1, math.ceil(cnt * 0.05))
                    local lowSum = 0.0
                    for i = 1, lowCount do
                        lowSum = lowSum + TelemetrySortScratch[i]
                    end
                    tel.avg_fps = sum / cnt
                    tel.low_fps = lowSum / lowCount
                end
            end
            tel.last_frame_count = fc
            tel.last_clock = nowClk
        end
    end

    -- 2) UGF1047PerformanceStatSubsystem (EGF1047PerformanceStat enums)
    local sub = ResolvePerfStatSubsystem()
    if Core.IsValidObj(sub) then
        tel.client_fps = ReadPerfStatMs(sub, 0)
        tel.server_fps = ReadPerfStatMs(sub, 1)
        tel.frame_ms = ReadPerfStatMs(sub, 3)
        tel.gt_ms = ReadPerfStatMs(sub, 4)
        tel.rt_ms = ReadPerfStatMs(sub, 5)
        tel.rhi_ms = ReadPerfStatMs(sub, 6)
        tel.gpu_ms = ReadPerfStatMs(sub, 7)
    end

    -- 3) AGF1047GameState.ServerPerformanceStatComponent
    if Core.IsValidObj(gs) then
        local spsc = Core.SafeGet(gs, "ServerPerformanceStatComponent")
        if Core.IsValidObj(spsc) then
            local sFPS = Core.SafeGet(spsc, "FPS")
            if tel.server_fps == nil and type(sFPS) == "number" and sFPS > 0 then
                tel.server_fps = sFPS
            end
            tel.net_in = Core.SafeGet(spsc, "NetRateIncoming")
            tel.net_out = Core.SafeGet(spsc, "NetRateOutgoing")
            tel.pkt_loss_in = Core.SafeGet(spsc, "PacketLossIncoming")
            tel.pkt_loss_out = Core.SafeGet(spsc, "PacketLossOutgoing")
        end
    end

    tel.bottleneck = ClassifyBottleneck(tel.gt_ms, tel.rt_ms, tel.gpu_ms)
end

local function FmtNum(v, decimals)
    if type(v) ~= "number" then return "n/a" end
    if decimals == 0 then
        return string.format("%.0f", v)
    end
    return string.format("%." .. tostring(decimals or 1) .. "f", v)
end

--------------------------------------------------------------------------------
-- 8. Profile Application & Clean Restore (menu / standard / large)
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

    local betterPerfActive = IsBetterPerfActive()

    if not betterPerfActive and type(lg.cosmetics_3p) == "table" and lg.cosmetics_3p.enabled ~= false then
        local c = lg.cosmetics_3p
        SetCVarSafe("1047.cosmetics.3p.ShadowsMode", tonumber(c.shadows_mode) or 0, tonumber(c.restore_shadows_mode) or 1, "int")
        SetCVarSafe("1047.cosmetics.DisableThirdPersonWeaponAnimations", tonumber(c.disable_weapon_animations) or 1, tonumber(c.restore_disable_weapon_animations) or 0, "int")
        SetCVarSafe("1047.cosmetics.DisableThirdPersonFireAnimation", tonumber(c.disable_fire_animation) or 1, tonumber(c.restore_disable_fire_animation) or 0, "int")
        SetCVarSafe("1047.cosmetics.AttachmentDropThirdPersonMaxDistance", tonumber(c.attachment_drop_max_distance) or 0, tonumber(c.restore_attachment_drop_max_distance) or 1000, "int")
    end

    if not betterPerfActive and type(lg.portal_features) == "table" and lg.portal_features.enabled ~= false then
        local p = lg.portal_features
        SetCVarSafe("portal.features.DynamicShadows", tonumber(p.dynamic_shadows) or 0, tonumber(p.restore_dynamic_shadows) or 1, "int")
        SetCVarSafe("portal.features.AO", tonumber(p.ao) or 0, tonumber(p.restore_ao) or 1, "int")
        SetCVarSafe("portal.features.SSR", tonumber(p.ssr) or 0, tonumber(p.restore_ssr) or 1, "int")
    end

    if not betterPerfActive and type(lg.fx_budget) == "table" and lg.fx_budget.enabled ~= false then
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

    if not betterPerfActive and type(lg.host_fps_cap) == "table" and lg.host_fps_cap.enabled == true then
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
    State.last_bandwidth_humans = -1
    State.last_client_conns = -1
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
    State.net_driver_orig = {}
    State.net_manager = nil
    State.net_manager_addr = ""
    State.net_manager_scanned_for_gs = ""
    State.net_manager_orig = {}
    State.patched_meshes = {}
    State.patched_mesh_count = 0
    State.ps_bot_cache = {}
    State.last_player_count = -1
    State.last_bandwidth_humans = -1
    State.last_client_conns = -1
    State.anim_offscreen_applied = 0
end

local function NotifyChat(msg)
    Log(msg)
    Core.ChatLocal(MOD_NAME, "[Perf] " .. tostring(msg), { always_show = true })
end

--------------------------------------------------------------------------------
-- 9. Live Diagnostics (`/perf inspect`)
--------------------------------------------------------------------------------

local function RunInspect(replyInChat)
    local gs = EngineCtx:GetGameState(true)
    local world = EngineCtx:GetWorld(true)
    local isHost = EngineCtx:IsListenServerHost(false)
    local ksl = EngineCtx:GetKismetSystemLibrary()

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
    SampleTelemetry(gs)
    local tel = State.telemetry

    Log("================================================================")
    Log("=== LobbyHost Performance v2.0 LIVE INSPECT ===")
    Log("================================================================")
    Log(string.format("  Enabled=%s | HostOnly=%s | IsListenServerHost=%s",
        tostring(Config.enabled ~= false), tostring(Config.host_only ~= false), tostring(isHost)))
    Log(string.format("  ActiveProfile=%s | Threshold=>%d | ForceLarge=%s | Players=%d (%dH/%dB)",
        tostring(State.active_profile),
        math.floor(tonumber(Config.large_match_threshold) or 8),
        tostring(IsLargeOverrideActive()),
        total, humans, bots))
    Log(string.format("  Telemetry: AvgFPS=%s | 1%%Low=%s | ClientFPS=%s | ServerFPS=%s | Frame=%sms GT=%sms RT=%sms RHI=%sms GPU=%sms | Bottleneck=%s",
        FmtNum(tel.avg_fps, 0), FmtNum(tel.low_fps, 0), FmtNum(tel.client_fps, 0), FmtNum(tel.server_fps, 0),
        FmtNum(tel.frame_ms, 2), FmtNum(tel.gt_ms, 2), FmtNum(tel.rt_ms, 2), FmtNum(tel.rhi_ms, 2), FmtNum(tel.gpu_ms, 2),
        tostring(tel.bottleneck)))

    Log("-- [1] UNetDriver & AGameNetworkManager (Human-Only BW) --")
    if Core.IsValidObj(nd) then
        local cc = Core.SafeGet(nd, "ClientConnections")
        local connCount = cc and (Core.GetArrayNum(cc) or 0) or 0
        Log(string.format("  UNetDriver: ServerMaxTick=%s MaxNetTick=%s Clamp=%s ClientConns=%d",
            tostring(Core.SafeGet(nd, "NetServerMaxTickRate")),
            tostring(Core.SafeGet(nd, "MaxNetTickRate")),
            tostring(Core.SafeGet(nd, "bClampListenServerTickRate")),
            connCount))
    else
        Log("  UNetDriver: <not found>")
    end
    if Core.IsValidObj(nm) then
        Log(string.format("  AGameNetworkManager: TotalBW=%s Min=%s Max=%s (lastHumans=%d)",
            tostring(Core.SafeGet(nm, "TotalNetBandwidth")),
            tostring(Core.SafeGet(nm, "MinDynamicBandwidth")),
            tostring(Core.SafeGet(nm, "MaxDynamicBandwidth")),
            State.last_bandwidth_humans))
    else
        Log("  AGameNetworkManager: <not found>")
    end

    Log("-- [2] Hitbox-Safe AnimBudgeter & 3P Mesh URO --")
    if Core.IsValidObj(abCdo) then
        local p = Core.SafeGet(abCdo, "DefaultParameters")
        Log(string.format("  bEnableAnimationBudgetAllocator=%s (modified=%s, offscreenFloor=%d)",
            tostring(Core.SafeGet(abCdo, "bEnableAnimationBudgetAllocator")),
            tostring(State.anim_budgeter_modified),
            State.anim_offscreen_applied))
        if p ~= nil then
            Log(string.format("  BudgetInMs=%s | MinQuality=%s | MaxTickRate=%s | MaxInterp=%s | MaxOffscreen=%s",
                tostring(SafeGetField(p, "BudgetInMs")),
                tostring(SafeGetField(p, "MinQuality")),
                tostring(SafeGetField(p, "MaxTickRate")),
                tostring(SafeGetField(p, "MaxInterpolatedComponents")),
                tostring(SafeGetField(p, "MaxTickedOffsreenComponents"))))
        end
    end
    Log(string.format("  Remote/Bot 3P SkeletalMeshes with URO enabled: %d", State.patched_mesh_count))

    Log("-- [3] CVar Diff & Write Verification + Zero-Bot-Nerf Proof --")
    local okHtn, htnVal = ReadCVarValue(ksl, "1047.ai.HTNTimeBudget", "float")
    Log(string.format("  [GUARD] 1047.ai.HTNTimeBudget = %s (untouched — ZERO bot nerfs!)",
        okHtn and FormatCVarNumber(htnVal) or "<unreadable>"))
    Log(string.format("  CVar Writes=%d | Zero-Freeze Diff-Skips=%d", State.cvar_writes, State.cvar_diff_skips))

    local appliedKeys = {}
    for k, _ in pairs(State.applied_cvars) do
        appliedKeys[#appliedKeys + 1] = k
    end
    table.sort(appliedKeys)
    for i = 1, #appliedKeys do
        local k = appliedKeys[i]
        local rec = State.applied_cvars[k]
        Log(string.format("  %-52s = %-12s | restore=%-10s | status=%s (%s)",
            k, tostring(rec.applied), tostring(rec.restore), tostring(rec.verified), tostring(rec.exec_via)))
    end
    Log("================================================================")

    if replyInChat then
        local ndTick = Core.IsValidObj(nd) and tostring(Core.SafeGet(nd, "NetServerMaxTickRate")) or "n/a"
        local nmBw = Core.IsValidObj(nm) and tostring(Core.SafeGet(nm, "TotalNetBandwidth")) or "n/a"
        NotifyChat(string.format("Profile=%s | %dP (%dH/%dB) | FPS Avg=%s Low=%s | GT=%s RT=%s GPU=%sms [%s] | NetTick=%s BW=%s | DiffSkips=%d",
            tostring(State.active_profile), total, humans, bots,
            FmtNum(tel.avg_fps, 0), FmtNum(tel.low_fps, 0),
            FmtNum(tel.gt_ms, 1), FmtNum(tel.rt_ms, 1), FmtNum(tel.gpu_ms, 1), tostring(tel.bottleneck),
            ndTick, nmBw, State.cvar_diff_skips))
    end
end

--------------------------------------------------------------------------------
-- 10. Module Lifecycle: Reload, OnTransition, Register, Inspect, Tick
--------------------------------------------------------------------------------

function Perf.Reload(ctxOrReason, maybeReason)
    local reason = (type(ctxOrReason) == "string") and ctxOrReason or maybeReason or "reload"
    Config = Core.LoadJsonConfig(MOD_DIR .. "perf_config.json", DEFAULT_CONFIG, Log)
    Log(string.format("(%s) Config loaded (enabled=%s, threshold=>%d, force_large=%s).",
        tostring(reason),
        tostring(Config.enabled ~= false),
        math.floor(tonumber(Config.large_match_threshold) or 8),
        tostring(Config.force_large_profile == true)))

    if reason ~= "startup" then
        RestoreEverything("config reload (" .. tostring(reason) .. ")")
    end
    if Config.enabled == false then
        return "disabled"
    end

    State.active_profile = "reload_pending"
    State.last_player_count = -1
    State.last_bandwidth_humans = -1
    State.last_client_conns = -1
    return string.format("enabled=%s, threshold=>%d, diff=%s",
        tostring(Config.enabled ~= false),
        math.floor(tonumber(Config.large_match_threshold) or 8),
        tostring(IsDiffBeforeWriteEnabled()))
end

function Perf.OnTransition(ctx, prevCtx, newCtx, prevKey, newKey)
    if newCtx ~= "match" then
        if State.active_profile ~= "menu" or State.active_gs_addr ~= "" then
            RestoreEverything("transition " .. tostring(prevCtx) .. " -> " .. tostring(newCtx))
            ClearMatchTransientCaches()
            State.active_gs_addr = ""
            ResetTelemetrySamples()
        end
    end
    if newCtx == "none" then
        State.telemetry.stat_sub = nil
        State.telemetry.stat_sub_scanned = false
    end
end

function Perf.GetInspectData(ctx, mode)
    local appliedKeys = {}
    for k, _ in pairs(State.applied_cvars or {}) do
        appliedKeys[#appliedKeys + 1] = k
    end
    table.sort(appliedKeys)
    local tel = State.telemetry
    return {
        version = "2.0",
        enabled = Config.enabled ~= false,
        active_profile = tostring(State.active_profile),
        force_large_override = State.force_large_override == true,
        total_players = State.total_players or 0,
        humans = State.human_count or 0,
        bots = State.bot_count or 0,
        threshold = math.floor(tonumber(Config.large_match_threshold) or 8),
        patched_3p_meshes = State.patched_mesh_count or 0,
        anim_budgeter_modified = State.anim_budgeter_modified == true,
        hitbox_safe_offscreen_floor = State.anim_offscreen_applied or 0,
        bandwidth_humans = State.last_bandwidth_humans,
        client_connections = State.last_client_conns,
        active_cvar_count = #appliedKeys,
        cvar_writes = State.cvar_writes,
        cvar_diff_skips = State.cvar_diff_skips,
        betterperf_coexistence = IsBetterPerfActive(),
        telemetry = {
            avg_fps = tel.avg_fps and tonumber(string.format("%.1f", tel.avg_fps)) or nil,
            low_fps = tel.low_fps and tonumber(string.format("%.1f", tel.low_fps)) or nil,
            client_fps = tel.client_fps,
            server_fps = tel.server_fps,
            frame_ms = tel.frame_ms,
            gt_ms = tel.gt_ms,
            rt_ms = tel.rt_ms,
            rhi_ms = tel.rhi_ms,
            gpu_ms = tel.gpu_ms,
            bottleneck = tel.bottleneck,
            net_in = tel.net_in,
            net_out = tel.net_out,
            pkt_loss_in = tel.pkt_loss_in,
            pkt_loss_out = tel.pkt_loss_out,
        },
    }
end

function Perf.Register(ctx)
    Core = ctx.Core
    EngineCtx = ctx.Engine
    MOD_DIR = ctx.mod_dir
    Perf.Reload(ctx, "startup")

    ctx.RegisterCommand("perf", function(args)
        local sub = (args and args[1] and tostring(args[1]):lower()) or "status"
        if sub == "status" then
            local nd = Core.IsValidObj(State.net_driver) and State.net_driver or nil
            local nm = Core.IsValidObj(State.net_manager) and State.net_manager or nil
            local ndTick = nd and tostring(Core.SafeGet(nd, "NetServerMaxTickRate")) or "n/a"
            local nmBw = nm and tostring(Core.SafeGet(nm, "TotalNetBandwidth")) or "n/a"
            local tel = State.telemetry
            local dispHumans = (State.last_bandwidth_humans >= 0) and State.last_bandwidth_humans or (State.human_count or 0)
            NotifyChat(string.format(
                "Profile=%s | %dP (%dH/%dB) | NetTick=%s | BW=%s (Humans=%d) | FPS=%s/%s | GT=%s RT=%s GPU=%sms [%s] | CVars(diff-skips=%d)",
                tostring(State.active_profile), State.total_players or 0, State.human_count or 0, State.bot_count or 0,
                ndTick, nmBw, dispHumans,
                FmtNum(tel.avg_fps, 0), FmtNum(tel.low_fps, 0),
                FmtNum(tel.gt_ms, 1), FmtNum(tel.rt_ms, 1), FmtNum(tel.gpu_ms, 1), tostring(tel.bottleneck),
                State.cvar_diff_skips))
        elseif sub == "telemetry" or sub == "stats" then
            local gs = EngineCtx:GetGameState(false)
            SampleTelemetry(gs)
            local tel = State.telemetry
            NotifyChat(string.format(
                "Telemetry: FPS Avg=%s 1%%Low=%s Server=%s | Frame=%sms GT=%sms RT=%sms RHI=%sms GPU=%sms | Bottleneck=%s",
                FmtNum(tel.avg_fps, 1), FmtNum(tel.low_fps, 1), FmtNum(tel.server_fps, 0),
                FmtNum(tel.frame_ms, 2), FmtNum(tel.gt_ms, 2), FmtNum(tel.rt_ms, 2), FmtNum(tel.rhi_ms, 2), FmtNum(tel.gpu_ms, 2),
                tostring(tel.bottleneck)))
            NotifyChat(string.format(
                "Net/Engine: NetIn=%s NetOut=%s LossIn=%s LossOut=%s | ClientConns=%d | HitboxOffscreen=%d | CVarWrites=%d DiffSkips=%d",
                FmtNum(tel.net_in, 0), FmtNum(tel.net_out, 0), FmtNum(tel.pkt_loss_in, 0), FmtNum(tel.pkt_loss_out, 0),
                math.max(0, State.last_client_conns), State.anim_offscreen_applied, State.cvar_writes, State.cvar_diff_skips))
        elseif sub == "inspect" then
            RunInspect(true)
        elseif sub == "on" or sub == "enable" then
            Config.enabled = true
            State.active_profile = "reload_pending"
            Core.RecordEvent(MOD_NAME, "perf_toggle", { enabled = true })
            NotifyChat("HostPerformance ENABLED.")
        elseif sub == "off" or sub == "disable" then
            Config.enabled = false
            RestoreEverything("/perf off")
            Core.RecordEvent(MOD_NAME, "perf_toggle", { enabled = false })
            NotifyChat("HostPerformance DISABLED & defaults restored.")
        elseif sub == "large" then
            State.force_large_override = true
            State.active_profile = "reload_pending"
            Core.RecordEvent(MOD_NAME, "perf_profile", { mode = "large" })
            NotifyChat("Forced LARGE-match offload profile ON (use /perf auto to return to threshold scaling).")
        elseif sub == "auto" then
            State.force_large_override = nil
            State.active_profile = "reload_pending"
            Core.RecordEvent(MOD_NAME, "perf_profile", { mode = "auto" })
            NotifyChat(string.format("Returned to AUTO profile scaling (threshold > %d players/bots).",
                math.floor(tonumber(Config.large_match_threshold) or 8)))
        else
            NotifyChat("Usage: /perf [status|telemetry|inspect|on|off|large|auto]")
        end
    end, {
        perm = "host",
        local_only = true,
        module = "performance",
        usage = "/perf [status|telemetry|inspect|on|off|large|auto]",
        desc = "Inspect host telemetry, CVar diff stats, or switch performance profile",
    })
end

--------------------------------------------------------------------------------
-- 11. O(1) GameThread Tick (Called every 1000 ms from LobbyHost/Scripts/main.lua)
--------------------------------------------------------------------------------

function Perf.Tick(ctx, tickCount, hostCtx)
    if Config.enabled == false then
        if State.active_profile ~= "menu" then
            RestoreEverything("disabled")
        end
        return
    end

    local effectiveCtx = hostCtx or EngineCtx:GetHostContext(false)
    if effectiveCtx ~= "match" then
        if State.active_profile ~= "menu" or State.active_gs_addr ~= "" then
            RestoreEverything("not in match")
            ClearMatchTransientCaches()
            State.active_gs_addr = ""
            ResetTelemetrySamples()
        end
        return
    end

    local gs = EngineCtx:GetGameState(false)
    if not Core.IsValidObj(gs) then
        return
    end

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
        ResetTelemetrySamples()
        State.active_profile = "match_init"
        Core.RunLuaGC(false)
        DebugLog("Detected new hosted match GameState: " .. Core.GetObjFullName(gs))
    end

    local tickPlayers = (ctx and type(ctx.GetTickPlayers) == "function") and ctx.GetTickPlayers(tickCount) or nil
    local total, humans, bots = 0, 0, 0
    if tickPlayers then
        total = #tickPlayers
        for i = 1, total do
            if tickPlayers[i].is_bot then
                bots = bots + 1
            else
                humans = humans + 1
            end
        end
    else
        local pa = Core.SafeGet(gs, "PlayerArray")
        if pa == nil then return end
        local snap = Core.SnapshotTArray(pa)
        tickPlayers = {}
        for i = 1, #snap do
            local ps = snap[i]
            if Core.IsValidObj(ps) and not Core.IsCDO(ps) then
                total = total + 1
                local isBot = IsBotPlayerStateO1(ps)
                if isBot then bots = bots + 1 else humans = humans + 1 end
                tickPlayers[#tickPlayers + 1] = { ps = ps, addr = Core.GetAddressKey(ps), is_bot = isBot }
            end
        end
    end

    State.total_players = total
    State.human_count = humans
    State.bot_count = bots

    SampleTelemetry(gs)

    local threshold = math.max(1, math.floor(tonumber(Config.large_match_threshold) or 8))
    local wantLarge = IsLargeOverrideActive() or (total > threshold)
    local targetProfile = wantLarge and "large" or "standard"
    local profileChanged = (targetProfile ~= State.active_profile)

    local world = EngineCtx:GetWorld(false)

    if profileChanged then
        local prevProfile = State.active_profile
        State.active_profile = targetProfile

        ApplyNetDriverTuning(world, wantLarge, isNewMatch)
        ApplyNetworkManagerTuning(world, total, humans, wantLarge, isNewMatch)
        ApplyParallelAnimCVars(wantLarge)

        if wantLarge then
            ApplyAnimBudgeterLarge(total)
            ApplyLargeMatchCVars()
            Core.RecordEvent(MOD_NAME, "perf_large_active", { total = total, humans = humans, bots = bots })
            Log(string.format("Activated LARGE-MATCH host offload profile (%s -> large | %dP: %dH/%dB | offscreenFloor=%d).",
                tostring(prevProfile), total, humans, bots, State.anim_offscreen_applied))
        else
            RestoreAllCVars(true)
            RestoreAnimBudgeter()
            RestoreAllMeshURO()
            Core.RecordEvent(MOD_NAME, "perf_standard_active", { total = total, humans = humans, bots = bots })
            Log(string.format("Activated STANDARD host profile (%s -> standard | %dP: %dH/%dB).",
                tostring(prevProfile), total, humans, bots))
        end
    else
        if not Core.IsValidObj(State.net_driver) and Core.IsValidObj(world) then
            ApplyNetDriverTuning(world, wantLarge, false)
        end
        if wantLarge then
            local nmCfg = Config.network_manager or {}
            local humanOnly = (nmCfg.human_only_scaling ~= false)
            local effHumans, remoteConns = GetHumanNetCount(world, humans)
            if humanOnly then
                if effHumans ~= State.last_bandwidth_humans or remoteConns ~= State.last_client_conns then
                    ApplyNetworkManagerTuning(world, total, humans, true, false)
                end
            elseif total ~= State.last_player_count then
                ApplyNetworkManagerTuning(world, total, humans, true, false)
            end

            if total > (State.anim_offscreen_applied or 0) then
                ApplyAnimBudgeterLarge(total)
            end
        end
    end

    if wantLarge and total > 0 then
        local hostPC = EngineCtx:GetHostPlayerController(false)
        local hostPS = Core.IsValidObj(hostPC) and Core.SafeGet(hostPC, "PlayerState") or nil
        local hostPsAddr = Core.IsValidObj(hostPS) and Core.GetAddressKey(hostPS) or ""
        local newly = ApplyRemoteMeshURO(tickPlayers, hostPsAddr)
        if newly > 0 then
            DebugLog(string.format("Enabled 3P SkeletalMesh URO on %d new remote/bot pawn(s) (total=%d).",
                newly, State.patched_mesh_count))
        end
    end

    State.last_player_count = total
end

return Perf
