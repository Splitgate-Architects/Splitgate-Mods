-- ============================================================================
-- LobbyHost Module 4: mutators.lua — Integrated Replicated GAS Mutators
-- Commands: /grav, /speed, /jump, /jetpack, /damage, /hp,
--           /hwallrun, /hwalljump, /mode, /resetmods, /limit
--
-- Features:
--   - 100% Host-Only via replicated GAS AttributeSets (MovementAttributeSet,
--     CombatAttributeSet, HealthAttributeSet) + OnRep_* + ForceNetUpdate().
--   - Zero-overhead Vanilla Early-Out (0.000 ms in Tick when all vanilla).
--   - Collision-free: /hwallrun & /hwalljump never clash with client WallRun;
--     /time & /spawnbots stay exclusively in match_control.lua.
-- ============================================================================

local Mutators = {}

local DEFAULT_MUTATORS_CFG = {
    base_gravity_z = -980.0,
    default_max_walk_speed = 600.0,
    map_creator_budget_limit = 10000,
    lobby_name_max_length = 256,
    custom_gamemode_string_limit = 4096,
    presets = {
        normal = { gravity = 1.0, speed = 1.0, jump = 1.0, jetpack = 1.0, damage = 1.0, hp = 100 },
        lowgrav = { gravity = 0.35, speed = 1.15 },
        turbo = { gravity = 1.0, speed = 1.75 },
        moon = { gravity = 0.2, speed = 1.3 },
        heavy = { gravity = 2.5, speed = 0.9 },
    },
}

local State = {
    cfg = {},
    gravity_multiplier = 1.0,
    speed_multiplier = 1.0,
    jump_multiplier = 1.0,
    jetpack_multiplier = 1.0,
    damage_multiplier = 1.0,
    max_health = nil,
    wallrun_enabled = nil,
    walljump_enabled = nil,
    active_preset = nil,
    base_thruster = {},
    patched_walljump_cmcs = {},
}

local ATTR_ONREP_MAP = {
    GravityMultiplier              = "OnRep_GravityMultiplier",
    MaxSpeedModifier               = "OnRep_MaxSpeedModifier",
    MaxAccelerationModifier        = "OnRep_MaxAccelerationModifier",
    BonusSprintSpeedModifier       = "OnRep_BonusSprintSpeedModifier",
    JumpZVelocityMultiplier        = "OnRep_JumpZVelocityMultiplier",
    ThrusterRechargeRateMultiplier = "OnRep_ThrusterRechargeRateMultiplier",
}

local WallRunNativeCache = {}

local function TryCallWallRunNative(ctx, exportName)
    local fn = WallRunNativeCache[exportName]
    if fn == false then return false end
    if type(fn) == "function" then
        return pcall(fn)
    end
    local Core = ctx.Core
    local modsRoot = tostring(ctx.mods_root or "SplitgateMods"):gsub("\\", "/"):gsub("/$", "")
    local dllPath = modsRoot .. "/WallRun/wallrun_native.dll"
    if not Core.FileExists(dllPath) then
        WallRunNativeCache[exportName] = false
        return false
    end
    local dllWin = dllPath:gsub("/", "\\")
    local okLoad, loaded = pcall(package.loadlib, dllWin, exportName)
    if okLoad and type(loaded) == "function" then
        WallRunNativeCache[exportName] = loaded
        return pcall(loaded)
    end
    WallRunNativeCache[exportName] = false
    return false
end

local function SetTeamOptionBool(Core, optObj, propName, value)
    local bv = (value == true)
    local val = Core.SafeGet(optObj, propName)
    if val ~= nil then
        if type(val) == "boolean" then
            return Core.SafeSet(optObj, propName, bv)
        end
        local ok = pcall(function() val.DefaultValue = bv end)
        if ok then return true end
    end
    return Core.SafeSet(optObj, propName, bv)
end

local function SetAttrData(Core, attrSet, fieldName, value, onRepFuncName)
    if not Core.IsValidObj(attrSet) then return false, false end
    local d = Core.SafeGet(attrSet, fieldName)
    if d == nil then return false, false end
    local curB = Core.SafeGet(d, "BaseValue")
    local curC = Core.SafeGet(d, "CurrentValue")
    if type(curB) == "number" and type(curC) == "number"
        and math.abs(curB - value) < 0.001 and math.abs(curC - value) < 0.001
    then
        return false, true
    end
    local oldBase = (type(curB) == "number") and curB or 1.0
    local oldCur  = (type(curC) == "number") and curC or oldBase
    local ok = pcall(function()
        d.BaseValue = value
        d.CurrentValue = value
    end)
    if ok and onRepFuncName then
        Core.SafeCall(attrSet, onRepFuncName, { BaseValue = oldBase, CurrentValue = oldCur })
    end
    return ok == true, false
end

local function GetAllPlayerStates(ctx, forceScan, tickCount)
    local Core = ctx.Core
    local out = {}
    if not forceScan and type(ctx.GetTickPlayers) == "function" then
        local tickPlayers = ctx.GetTickPlayers(tickCount)
        for i = 1, #tickPlayers do
            out[i] = tickPlayers[i].ps
        end
        return out
    end
    local gs = ctx.Engine:GetGameState(forceScan == true)
    if not Core.IsValidObj(gs) then return out end
    local arr = Core.SafeGet(gs, "PlayerArray")
    if not arr then return out end
    for _, ps in ipairs(Core.SnapshotTArray(arr)) do
        if Core.IsValidObj(ps) and not Core.IsCDO(ps) then
            out[#out + 1] = ps
        end
    end
    return out
end

local function ReadHostCMCSnapshot(ctx)
    local Core = ctx.Core
    local pc = ctx.Engine:GetHostPlayerController(false)
    local ps = Core.IsValidObj(pc) and Core.SafeGet(pc, "PlayerState") or nil
    local pawn = Core.IsValidObj(ps) and Core.SafeGet(ps, "PawnPrivate") or nil
    local cmc = Core.IsValidObj(pawn) and Core.SafeGet(pawn, "CharacterMovement") or nil
    if not Core.IsValidObj(cmc) then return nil, nil, nil, nil end
    local okG, gz = Core.SafeCall(cmc, "GetGravityZ")
    local okS, ms = Core.SafeCall(cmc, "GetMaxSpeed")
    local mws = Core.SafeGet(cmc, "MaxWalkSpeed")
    local ti = Core.SafeGet(cmc, "ThrusterInfo")
    local trr = ti and Core.SafeGet(ti, "ThrusterRechargeRate") or nil
    return okG and gz or nil, okS and ms or nil, mws, trr
end

local function ApplyMovementAttrToAll(ctx, attrName, mult, forceScan)
    local Core = ctx.Core
    local players = GetAllPlayerStates(ctx, forceScan)
    local nGAS = 0
    local onRepFn = ATTR_ONREP_MAP[attrName]

    for _, ps in ipairs(players) do
        local movAttr = Core.SafeGet(ps, "MovementAttributeSet")
        if Core.IsValidObj(movAttr) then
            local changed, already = SetAttrData(Core, movAttr, attrName, mult, onRepFn)
            if changed or already then
                nGAS = nGAS + 1
                if changed then
                    Core.SafeCall(ps, "ForceNetUpdate")
                end
            end
        end
    end

    return nGAS
end

local function ApplyThrusterToCMC(Core, cmc, mult)
    if not Core.IsValidObj(cmc) or Core.IsCDO(cmc) then return false end
    local ti = Core.SafeGet(cmc, "ThrusterInfo")
    if ti == nil then return false end
    local k = Core.GetAddressKey(cmc)
    if not State.base_thruster[k] then
        State.base_thruster[k] = {
            rate = tonumber(Core.SafeGet(ti, "ThrusterRechargeRate")) or 1.5,
            delay = tonumber(Core.SafeGet(ti, "ThrusterRechargeDelay")) or 0.5,
            maxUse = tonumber(Core.SafeGet(ti, "MaxThrusterUsage")) or 1.0,
        }
    end
    local base = State.base_thruster[k]
    local okT = pcall(function()
        ti.ThrusterRechargeRate = base.rate * mult
        ti.ThrusterRechargeDelay = (mult > 1.0) and (base.delay / mult) or base.delay
        ti.MaxThrusterUsage = base.maxUse * math.max(1.0, mult)
        ti.bAllowBeginningRechargeInAir = (mult >= 2.0) and 1 or 0
    end)
    return okT == true
end

local function CollectMovementCustomModifierOptions(ctx)
    local Core = ctx.Core
    local found = {}
    local seen = {}

    local function TryAdd(o)
        if not Core.IsValidObj(o) or Core.IsCDO(o) then return end
        local k = Core.GetAddressKey(o)
        if seen[k] then return end
        seen[k] = true
        found[#found + 1] = o
    end

    local gs = ctx.Engine:GetGameState(true)
    if Core.IsValidObj(gs) then
        local oc = Core.SafeGet(gs, "OptionContainer")
        local arr = Core.IsValidObj(oc) and Core.SafeGet(oc, "Options") or nil
        if arr then
            for _, opt in ipairs(Core.SnapshotTArray(arr)) do
                if Core.IsValidObj(opt) then
                    local full = Core.GetObjFullName(opt)
                    if full:find("MovementCustomModifiers", 1, true) then
                        TryAdd(opt)
                    end
                end
            end
        end
    end

    if #found == 0 then
        local okOpts, opts = pcall(FindAllOf, "GF1047GameOptions_MovementCustomModifiers")
        if okOpts and type(opts) == "table" then
            for _, o in ipairs(opts) do
                TryAdd(o)
            end
        end
    end

    return found
end

local function HasActiveMutators()
    return (State.gravity_multiplier ~= 1.0)
        or (State.speed_multiplier ~= 1.0)
        or (State.jump_multiplier ~= 1.0)
        or (State.jetpack_multiplier ~= 1.0)
        or (State.damage_multiplier ~= 1.0)
        or (State.max_health ~= nil)
        or (State.wallrun_enabled ~= nil)
        or (State.walljump_enabled ~= nil)
end

local function CountPresets(tbl)
    local n = 0
    for _ in pairs(tbl or {}) do n = n + 1 end
    return n
end

local function ResetStateToVanilla()
    State.gravity_multiplier = 1.0
    State.speed_multiplier = 1.0
    State.jump_multiplier = 1.0
    State.jetpack_multiplier = 1.0
    State.damage_multiplier = 1.0
    State.max_health = nil
    State.wallrun_enabled = nil
    State.walljump_enabled = nil
    State.active_preset = nil
    State.base_thruster = {}
    State.patched_walljump_cmcs = {}
end

--------------------------------------------------------------------------------
-- Public Mutator Application Helpers
--------------------------------------------------------------------------------

function Mutators.ApplyGravity(ctx, mult)
    local gzBefore = ReadHostCMCSnapshot(ctx)
    local nGAS = ApplyMovementAttrToAll(ctx, "GravityMultiplier", mult, true)

    local ws = ctx.Engine:GetWorldSettings()
    if ctx.Core.IsValidObj(ws) and nGAS > 0 then
        local baseG = tonumber((State.cfg or {}).base_gravity_z) or -980.0
        if ctx.Core.SafeGet(ws, "bGlobalGravitySet") == true then
            ctx.Core.SafeSet(ws, "GlobalGravityZ", baseG)
            ctx.Core.SafeSet(ws, "bGlobalGravitySet", false)
        end
    end

    State.gravity_multiplier = mult
    local gzAfter = ReadHostCMCSnapshot(ctx)
    ctx.Log(string.format("[Mutators] Gravity=%.2fx -> GAS=%d | GetGravityZ: %s -> %s",
        mult, nGAS, tostring(gzBefore), tostring(gzAfter)))
    return nGAS, gzAfter
end

function Mutators.ApplySpeed(ctx, mult)
    local _, msBefore, mwsBefore = ReadHostCMCSnapshot(ctx)
    local nGAS = ApplyMovementAttrToAll(ctx, "MaxSpeedModifier", mult, true)
    ApplyMovementAttrToAll(ctx, "MaxAccelerationModifier", math.max(1.0, mult), false)
    State.speed_multiplier = mult

    local _, msAfter, mwsAfter = ReadHostCMCSnapshot(ctx)
    ctx.Log(string.format("[Mutators] Speed=%.2fx -> GAS=%d | GetMaxSpeed: %s -> %s | MaxWalkSpeed: %s -> %s",
        mult, nGAS, tostring(msBefore), tostring(msAfter), tostring(mwsBefore), tostring(mwsAfter)))
    return nGAS, msAfter
end

function Mutators.ApplyJump(ctx, mult)
    local nGAS = ApplyMovementAttrToAll(ctx, "JumpZVelocityMultiplier", mult, true)
    State.jump_multiplier = mult
    ctx.Log(string.format("[Mutators] Jump=%.2fx -> GAS=%d", mult, nGAS))
    return nGAS
end

function Mutators.ApplyJetpack(ctx, mult)
    local Core = ctx.Core
    local _, _, _, trrBefore = ReadHostCMCSnapshot(ctx)
    local nGAS = ApplyMovementAttrToAll(ctx, "ThrusterRechargeRateMultiplier", mult, true)
    local nCMC = 0
    for _, ps in ipairs(GetAllPlayerStates(ctx, false)) do
        local pawn = Core.SafeGet(ps, "PawnPrivate")
        local cmc = Core.IsValidObj(pawn) and Core.SafeGet(pawn, "CharacterMovement") or nil
        if ApplyThrusterToCMC(Core, cmc, mult) then
            nCMC = nCMC + 1
        end
    end
    State.jetpack_multiplier = mult
    local _, _, _, trrAfter = ReadHostCMCSnapshot(ctx)
    ctx.Log(string.format("[Mutators] Jetpack=%.2fx -> GAS=%d, CMC=%d | ThrusterRate: %s -> %s",
        mult, nGAS, nCMC, tostring(trrBefore), tostring(trrAfter)))
    return nGAS
end

function Mutators.ApplyDamage(ctx, mult)
    local Core = ctx.Core
    local players = GetAllPlayerStates(ctx, true)
    local nGAS = 0
    for _, ps in ipairs(players) do
        local comAttr = Core.SafeGet(ps, "CombatAttributeSet")
        if Core.IsValidObj(comAttr) then
            local changed, already = SetAttrData(Core, comAttr, "OutgoingDamageMultiplier", mult)
            if changed or already then
                nGAS = nGAS + 1
                if changed then Core.SafeCall(ps, "ForceNetUpdate") end
            end
        end
    end
    State.damage_multiplier = mult
    ctx.Log(string.format("[Mutators] Damage=%.2fx -> GAS=%d", mult, nGAS))
    return nGAS
end

function Mutators.ApplyMaxHealth(ctx, hpValue)
    local Core = ctx.Core
    local players = GetAllPlayerStates(ctx, true)
    local nGAS = 0
    for _, ps in ipairs(players) do
        local hpAttr = Core.SafeGet(ps, "HealthAttributeSet")
        if Core.IsValidObj(hpAttr) then
            local chMax, alMax = SetAttrData(Core, hpAttr, "MaxHealth", hpValue)
            local curH = Core.SafeGet(Core.SafeGet(hpAttr, "Health"), "CurrentValue")
            local chCur = false
            if type(curH) ~= "number" or curH > hpValue or chMax then
                chCur = SetAttrData(Core, hpAttr, "Health", hpValue)
            end
            if chMax or alMax or chCur then
                nGAS = nGAS + 1
                if chMax or chCur then Core.SafeCall(ps, "ForceNetUpdate") end
            end
        end
    end
    State.max_health = hpValue
    ctx.Log(string.format("[Mutators] MaxHealth=%.0f -> GAS=%d", hpValue, nGAS))
    return nGAS
end

function Mutators.ApplyWallRun(ctx, enabled)
    local Core = ctx.Core
    local bv = (enabled == true)
    local nOpt = 0
    for _, o in ipairs(CollectMovementCustomModifierOptions(ctx)) do
        if SetTeamOptionBool(Core, o, "EnableWallRun", bv) then
            nOpt = nOpt + 1
        end
    end
    local nativeOk = TryCallWallRunNative(ctx, bv and "wr_enable_wallrun" or "wr_disable_wallrun")
    State.wallrun_enabled = bv
    ctx.Log(string.format("[Mutators] WallRun=%s -> GameOptions=%d, NativeCVar=%s",
        tostring(bv), nOpt, tostring(nativeOk)))
    return nOpt, nativeOk
end

function Mutators.ApplyWallJump(ctx, enabled)
    local Core = ctx.Core
    local bv = (enabled == true)
    local nOpt, nCMC = 0, 0
    for _, o in ipairs(CollectMovementCustomModifierOptions(ctx)) do
        if SetTeamOptionBool(Core, o, "EnableWallJump", bv) then
            nOpt = nOpt + 1
        end
    end
    State.patched_walljump_cmcs = {}
    for _, ps in ipairs(GetAllPlayerStates(ctx, true)) do
        local pawn = Core.SafeGet(ps, "PawnPrivate")
        local cmc = Core.IsValidObj(pawn) and Core.SafeGet(pawn, "CharacterMovement") or nil
        if Core.IsValidObj(cmc) and not Core.IsCDO(cmc) then
            local jmp = Core.SafeGet(cmc, "JumpInfo")
            if jmp ~= nil then
                local okSet = pcall(function() jmp.bWallJumpEnabled = bv and 1 or 0 end)
                if okSet then
                    nCMC = nCMC + 1
                    State.patched_walljump_cmcs[Core.GetAddressKey(cmc)] = bv
                    Core.SafeCall(ps, "ForceNetUpdate")
                end
            end
        end
    end
    local nativeOk = TryCallWallRunNative(ctx, bv and "wr_enable_walljump" or "wr_disable_walljump")
    State.walljump_enabled = bv
    ctx.Log(string.format("[Mutators] WallJump=%s -> GameOptions=%d, CMC=%d, NativeCVar=%s",
        tostring(bv), nOpt, nCMC, tostring(nativeOk)))
    return nOpt, nCMC, nativeOk
end

function Mutators.ResetAll(ctx)
    Mutators.ApplyGravity(ctx, 1.0)
    Mutators.ApplySpeed(ctx, 1.0)
    Mutators.ApplyJump(ctx, 1.0)
    Mutators.ApplyJetpack(ctx, 1.0)
    Mutators.ApplyDamage(ctx, 1.0)
    if State.max_health ~= nil then
        Mutators.ApplyMaxHealth(ctx, 100.0)
        State.max_health = nil
    end
    if State.wallrun_enabled ~= nil then
        Mutators.ApplyWallRun(ctx, false)
        State.wallrun_enabled = nil
    end
    if State.walljump_enabled ~= nil then
        Mutators.ApplyWallJump(ctx, false)
        State.walljump_enabled = nil
    end
    State.patched_walljump_cmcs = {}
    State.active_preset = nil
end

local function ApplyHostLimits(ctx)
    local Core = ctx.Core
    local cfg = State.cfg or {}
    local budget = math.floor(tonumber(cfg.map_creator_budget_limit) or 10000)
    local lobbyLen = math.floor(tonumber(cfg.lobby_name_max_length) or 256)
    local changes = {}

    local okCC, ccCfg = pcall(StaticFindObject, "/Script/CreativeCore1047.Default__CC1047Config")
    if okCC and Core.IsValidObj(ccCfg) and Core.SafeSet(ccCfg, "BudgetLimit", budget) then
        changes[#changes + 1] = "BudgetLimit=" .. budget
    end

    local okLoc, locCfg = pcall(StaticFindObject, "/Script/PortalWarsUI.Default__PortalWarsUILocalizationConfig")
    if okLoc and Core.IsValidObj(locCfg) and Core.SafeSet(locCfg, "LoadoutNameMaxCharacters", lobbyLen) then
        changes[#changes + 1] = "LoadoutNameMax=" .. lobbyLen
    end

    return changes
end

--------------------------------------------------------------------------------
-- Module Lifecycle: Reload, OnTransition, Tick (0.000 ms Vanilla Early-Out), Inspect
--------------------------------------------------------------------------------

function Mutators.Reload(ctx, reason)
    State.cfg = ctx.Core.LoadJsonConfig(ctx.mod_dir .. "mutators.json", DEFAULT_MUTATORS_CFG, ctx.Log)
    local n = CountPresets(State.cfg and State.cfg.presets)
    if reason == "startup" or reason == "reload" then
        ctx.Log(string.format("Loaded mutators.json (%d presets).", n))
    end
    return string.format("presets=%d", n)
end

function Mutators.OnTransition(ctx, prevCtx, newCtx, prevKey, newKey)
    State.base_thruster = {}
    State.patched_walljump_cmcs = {}
    if newCtx == "none" then
        ResetStateToVanilla()
    end
end

function Mutators.Tick(ctx, tickCount, hostCtx)
    if hostCtx ~= "match" then return end

    -- Strict 0.000 ms Vanilla Early-Out: zero UObject reads when nothing is modified
    local hasActive = (State.gravity_multiplier ~= 1.0)
        or (State.speed_multiplier ~= 1.0)
        or (State.jump_multiplier ~= 1.0)
        or (State.jetpack_multiplier ~= 1.0)
        or (State.damage_multiplier ~= 1.0)
        or (State.max_health ~= nil)
        or (State.walljump_enabled ~= nil)
    if not hasActive then return end

    if not ctx.Engine:IsListenServerHost(false) then return end

    local Core = ctx.Core
    local players = GetAllPlayerStates(ctx, false, tickCount)
    for _, ps in ipairs(players) do
        local dirty = false
        local movAttr = Core.SafeGet(ps, "MovementAttributeSet")
        if Core.IsValidObj(movAttr) then
            if State.gravity_multiplier ~= 1.0 and SetAttrData(Core, movAttr, "GravityMultiplier", State.gravity_multiplier, "OnRep_GravityMultiplier") then
                dirty = true
            end
            if State.speed_multiplier ~= 1.0 and SetAttrData(Core, movAttr, "MaxSpeedModifier", State.speed_multiplier, "OnRep_MaxSpeedModifier") then
                SetAttrData(Core, movAttr, "MaxAccelerationModifier", math.max(1.0, State.speed_multiplier), "OnRep_MaxAccelerationModifier")
                dirty = true
            end
            if State.jump_multiplier ~= 1.0 and SetAttrData(Core, movAttr, "JumpZVelocityMultiplier", State.jump_multiplier, "OnRep_JumpZVelocityMultiplier") then
                dirty = true
            end
            if State.jetpack_multiplier ~= 1.0 and SetAttrData(Core, movAttr, "ThrusterRechargeRateMultiplier", State.jetpack_multiplier, "OnRep_ThrusterRechargeRateMultiplier") then
                dirty = true
            end
        end
        if State.damage_multiplier ~= 1.0 then
            local comAttr = Core.SafeGet(ps, "CombatAttributeSet")
            if Core.IsValidObj(comAttr) and SetAttrData(Core, comAttr, "OutgoingDamageMultiplier", State.damage_multiplier) then
                dirty = true
            end
        end
        if State.max_health ~= nil then
            local hpAttr = Core.SafeGet(ps, "HealthAttributeSet")
            if Core.IsValidObj(hpAttr) and SetAttrData(Core, hpAttr, "MaxHealth", State.max_health) then
                SetAttrData(Core, hpAttr, "Health", State.max_health)
                dirty = true
            end
        end
        if State.jetpack_multiplier ~= 1.0 or State.walljump_enabled ~= nil then
            local pawn = Core.SafeGet(ps, "PawnPrivate")
            local cmc = Core.IsValidObj(pawn) and Core.SafeGet(pawn, "CharacterMovement") or nil
            if Core.IsValidObj(cmc) and not Core.IsCDO(cmc) then
                local cmcAddr = Core.GetAddressKey(cmc)
                if State.jetpack_multiplier ~= 1.0 and not State.base_thruster[cmcAddr] then
                    ApplyThrusterToCMC(Core, cmc, State.jetpack_multiplier)
                end
                if State.walljump_enabled ~= nil and State.patched_walljump_cmcs[cmcAddr] ~= State.walljump_enabled then
                    local jmp = Core.SafeGet(cmc, "JumpInfo")
                    if jmp ~= nil then
                        local bv = (State.walljump_enabled == true)
                        local okSet = pcall(function() jmp.bWallJumpEnabled = bv and 1 or 0 end)
                        if okSet then
                            State.patched_walljump_cmcs[cmcAddr] = bv
                            dirty = true
                        end
                    end
                end
            end
        end
        if dirty then
            Core.SafeCall(ps, "ForceNetUpdate")
        end
    end
end

function Mutators.GetInspectData(ctx, mode)
    return {
        status = "active",
        presets_count = CountPresets(State.cfg and State.cfg.presets),
        active_preset = State.active_preset,
        vanilla_fast_path = not HasActiveMutators(),
        gravity_multiplier = State.gravity_multiplier,
        speed_multiplier = State.speed_multiplier,
        jump_multiplier = State.jump_multiplier,
        jetpack_multiplier = State.jetpack_multiplier,
        damage_multiplier = State.damage_multiplier,
        max_health = State.max_health,
        wallrun_enabled = State.wallrun_enabled,
        walljump_enabled = State.walljump_enabled,
    }
end

--------------------------------------------------------------------------------
-- Command Registration (11 Blueprint Module 4 Commands — Zero Collisions)
--------------------------------------------------------------------------------

local function RequireMatch(ctx, senderCtx, cmd)
    if ctx.Engine:GetHostContext(false) ~= "match" then
        ctx.Whisper(senderCtx, "/" .. cmd .. " can only be applied during a running match.")
        return false
    end
    return true
end

function Mutators.Register(ctx)
    Mutators.Reload(ctx, "startup")

    ctx.RegisterCommand("grav", function(args, senderCtx)
        if #args < 1 then
            ctx.Whisper(senderCtx, string.format("Current gravity: %.2fx (Usage: /grav <0.05-10.0>)", State.gravity_multiplier))
            return
        end
        if not RequireMatch(ctx, senderCtx, "grav") then return end
        local m = tonumber(args[1])
        if not m or m < 0.05 or m > 10.0 then
            ctx.Whisper(senderCtx, "Invalid gravity (expected 0.05 - 10.0). Usage: /grav <0.05-10.0>")
            return
        end
        State.active_preset = nil
        local nGAS = Mutators.ApplyGravity(ctx, m)
        ctx.Broadcast(string.format("Gravity set to %.2fx for all players (GAS=%d).", m, nGAS))
    end, {
        perm = "admin",
        module = "mutators",
        usage = "/grav [0.05-10.0]",
        desc = "Set gravity multiplier (replicated GAS)",
    })

    ctx.RegisterCommand("speed", function(args, senderCtx)
        if #args < 1 then
            ctx.Whisper(senderCtx, string.format("Current speed: %.2fx (Usage: /speed <0.1-10.0>)", State.speed_multiplier))
            return
        end
        if not RequireMatch(ctx, senderCtx, "speed") then return end
        local m = tonumber(args[1])
        if not m or m < 0.1 or m > 10.0 then
            ctx.Whisper(senderCtx, "Invalid speed (expected 0.1 - 10.0). Usage: /speed <0.1-10.0>")
            return
        end
        State.active_preset = nil
        local nGAS = Mutators.ApplySpeed(ctx, m)
        ctx.Broadcast(string.format("Speed set to %.2fx for all players (GAS=%d).", m, nGAS))
    end, {
        perm = "admin",
        module = "mutators",
        usage = "/speed [0.1-10.0]",
        desc = "Set movement speed multiplier (replicated GAS)",
    })

    ctx.RegisterCommand("jump", function(args, senderCtx)
        if #args < 1 then
            ctx.Whisper(senderCtx, string.format("Current jump height: %.2fx (Usage: /jump <0.1-10.0>)", State.jump_multiplier))
            return
        end
        if not RequireMatch(ctx, senderCtx, "jump") then return end
        local m = tonumber(args[1])
        if not m or m < 0.1 or m > 10.0 then
            ctx.Whisper(senderCtx, "Invalid jump multiplier (expected 0.1 - 10.0). Usage: /jump <0.1-10.0>")
            return
        end
        State.active_preset = nil
        local nGAS = Mutators.ApplyJump(ctx, m)
        ctx.Broadcast(string.format("Jump height set to %.2fx for all players (GAS=%d).", m, nGAS))
    end, {
        perm = "admin",
        module = "mutators",
        usage = "/jump [0.1-10.0]",
        desc = "Set jump height multiplier (replicated GAS)",
    })

    ctx.RegisterCommand("jetpack", function(args, senderCtx)
        if #args < 1 then
            ctx.Whisper(senderCtx, string.format("Current jetpack recharge: %.2fx (Usage: /jetpack <0.1-20.0>)", State.jetpack_multiplier))
            return
        end
        if not RequireMatch(ctx, senderCtx, "jetpack") then return end
        local m = tonumber(args[1])
        if not m or m < 0.1 or m > 20.0 then
            ctx.Whisper(senderCtx, "Invalid jetpack multiplier (expected 0.1 - 20.0). Usage: /jetpack <0.1-20.0>")
            return
        end
        State.active_preset = nil
        local nGAS = Mutators.ApplyJetpack(ctx, m)
        ctx.Broadcast(string.format("Jetpack recharge set to %.2fx for all players (GAS=%d).", m, nGAS))
    end, {
        perm = "admin",
        module = "mutators",
        usage = "/jetpack [0.1-20.0]",
        desc = "Set jetpack recharge multiplier (replicated GAS)",
    })

    ctx.RegisterCommand("damage", function(args, senderCtx)
        if #args < 1 then
            ctx.Whisper(senderCtx, string.format("Current damage: %.2fx (Usage: /damage <0.1-20.0>)", State.damage_multiplier))
            return
        end
        if not RequireMatch(ctx, senderCtx, "damage") then return end
        local m = tonumber(args[1])
        if not m or m < 0.1 or m > 20.0 then
            ctx.Whisper(senderCtx, "Invalid damage multiplier (expected 0.1 - 20.0). Usage: /damage <0.1-20.0>")
            return
        end
        State.active_preset = nil
        local nGAS = Mutators.ApplyDamage(ctx, m)
        ctx.Broadcast(string.format("Damage set to %.2fx for all players (GAS=%d).", m, nGAS))
    end, {
        perm = "admin",
        module = "mutators",
        usage = "/damage [0.1-20.0]",
        desc = "Set outgoing damage multiplier (replicated GAS)",
    })

    ctx.RegisterCommand("hp", function(args, senderCtx)
        if #args < 1 then
            ctx.Whisper(senderCtx, string.format("Current max HP: %s (Usage: /hp <1-1000>)", tostring(State.max_health or 100)))
            return
        end
        if not RequireMatch(ctx, senderCtx, "hp") then return end
        local v = tonumber(args[1])
        if not v or v < 1 or v > 1000 then
            ctx.Whisper(senderCtx, "Invalid HP (expected 1 - 1000). Usage: /hp <1-1000>")
            return
        end
        State.active_preset = nil
        local nGAS = Mutators.ApplyMaxHealth(ctx, v)
        ctx.Broadcast(string.format("Max HP set to %.0f for all players (GAS=%d).", v, nGAS))
    end, {
        perm = "admin",
        module = "mutators",
        usage = "/hp [1-1000]",
        desc = "Set max health (replicated GAS)",
    })

    ctx.RegisterCommand("hwallrun", function(args, senderCtx)
        local cur = State.wallrun_enabled
        if #args < 1 then
            ctx.Whisper(senderCtx, "Host WallRun state: " .. (cur == nil and "default (Vanilla/WallRun mod)" or (cur and "ON" or "OFF")) .. " (Usage: /hwallrun on|off)")
            return
        end
        if not RequireMatch(ctx, senderCtx, "hwallrun") then return end
        local v = tostring(args[1]):lower()
        local enable = (v == "on" or v == "1" or v == "true" or v == "enable")
        local disable = (v == "off" or v == "0" or v == "false" or v == "disable")
        if not enable and not disable then
            ctx.Whisper(senderCtx, "Usage: /hwallrun on|off")
            return
        end
        State.active_preset = nil
        local nOpt, nativeOk = Mutators.ApplyWallRun(ctx, enable)
        ctx.Broadcast(string.format("WallRun set to %s (GameOptions=%d, HostCVar=%s).",
            enable and "ON" or "OFF", nOpt, nativeOk and "OK" or "N/A"))
    end, {
        perm = "admin",
        module = "mutators",
        usage = "/hwallrun [on|off]",
        desc = "Toggle host-side WallRunning (on/off)",
    })

    ctx.RegisterCommand("hwalljump", function(args, senderCtx)
        local cur = State.walljump_enabled
        if #args < 1 then
            ctx.Whisper(senderCtx, "Host WallJump state: " .. (cur == nil and "default (Vanilla/WallRun mod)" or (cur and "ON" or "OFF")) .. " (Usage: /hwalljump on|off)")
            return
        end
        if not RequireMatch(ctx, senderCtx, "hwalljump") then return end
        local v = tostring(args[1]):lower()
        local enable = (v == "on" or v == "1" or v == "true" or v == "enable")
        local disable = (v == "off" or v == "0" or v == "false" or v == "disable")
        if not enable and not disable then
            ctx.Whisper(senderCtx, "Usage: /hwalljump on|off")
            return
        end
        State.active_preset = nil
        local nOpt, nCMC, nativeOk = Mutators.ApplyWallJump(ctx, enable)
        ctx.Broadcast(string.format("WallJump set to %s (GameOptions=%d, CMC=%d, HostCVar=%s).",
            enable and "ON" or "OFF", nOpt, nCMC, nativeOk and "OK" or "N/A"))
    end, {
        perm = "admin",
        module = "mutators",
        usage = "/hwalljump [on|off]",
        desc = "Toggle host-side WallJumping (on/off)",
    })

    ctx.RegisterCommand("mode", function(args, senderCtx)
        local presets = (State.cfg and State.cfg.presets) or {}
        if #args < 1 then
            local names = {}
            for k, _ in pairs(presets) do names[#names + 1] = k end
            table.sort(names)
            local activeStr = State.active_preset and (" | Active: " .. State.active_preset) or ""
            ctx.Whisper(senderCtx, "Available modes: " .. table.concat(names, ", ") .. activeStr .. " (Usage: /mode <preset>)")
            return
        end
        if not ctx.HasTierPermission(senderCtx, "admin") then
            ctx.Whisper(senderCtx, "Permission denied for /mode <preset> (requires admin).")
            return
        end
        if not RequireMatch(ctx, senderCtx, "mode") then return end
        local key = tostring(args[1]):lower()
        if key == "normal" then
            Mutators.ResetAll(ctx)
            State.active_preset = "normal"
            ctx.Broadcast("Preset 'normal' applied (all mutators reset to vanilla).")
            return
        end
        local p = presets[key]
        if type(p) ~= "table" then
            ctx.Whisper(senderCtx, "Unknown mode '" .. key .. "'. Type /mode to list presets.")
            return
        end
        local parts = {}
        if type(p.gravity) == "number" then
            Mutators.ApplyGravity(ctx, p.gravity)
            parts[#parts + 1] = string.format("grav=%.2fx", p.gravity)
        end
        if type(p.speed) == "number" then
            Mutators.ApplySpeed(ctx, p.speed)
            parts[#parts + 1] = string.format("speed=%.2fx", p.speed)
        end
        if type(p.jump) == "number" then
            Mutators.ApplyJump(ctx, p.jump)
            parts[#parts + 1] = string.format("jump=%.2fx", p.jump)
        end
        if type(p.jetpack) == "number" then
            Mutators.ApplyJetpack(ctx, p.jetpack)
            parts[#parts + 1] = string.format("jetpack=%.2fx", p.jetpack)
        end
        if type(p.damage) == "number" then
            Mutators.ApplyDamage(ctx, p.damage)
            parts[#parts + 1] = string.format("dmg=%.2fx", p.damage)
        end
        if type(p.hp) == "number" then
            Mutators.ApplyMaxHealth(ctx, p.hp)
            parts[#parts + 1] = string.format("hp=%.0f", p.hp)
        end
        if type(p.wallrun) == "boolean" then
            Mutators.ApplyWallRun(ctx, p.wallrun)
            parts[#parts + 1] = "wallrun=" .. (p.wallrun and "on" or "off")
        end
        if type(p.walljump) == "boolean" then
            Mutators.ApplyWallJump(ctx, p.walljump)
            parts[#parts + 1] = "walljump=" .. (p.walljump and "on" or "off")
        end
        State.active_preset = key
        ctx.Broadcast("Preset '" .. key .. "' applied (" .. (#parts > 0 and table.concat(parts, ", ") or "no overrides") .. ").")
    end, {
        perm = "public",
        module = "mutators",
        usage = "/mode [preset]",
        desc = "List or apply mutator preset",
    })

    ctx.RegisterCommand("resetmods", function(args, senderCtx)
        if not RequireMatch(ctx, senderCtx, "resetmods") then return end
        Mutators.ResetAll(ctx)
        ctx.Broadcast("All mutators reset to vanilla defaults (1.0x, 100 HP).")
    end, {
        perm = "admin",
        module = "mutators",
        usage = "/resetmods",
        desc = "Reset all mutators to vanilla defaults",
    })

    ctx.RegisterCommand("limit", function()
        local changes = ApplyHostLimits(ctx)
        ctx.ChatLocal("Host limits applied: " .. (#changes > 0 and table.concat(changes, ", ") or "none loaded yet"))
    end, {
        perm = "host",
        local_only = true,
        module = "mutators",
        usage = "/limit",
        desc = "Apply host Lab budget & localization limits",
    })
end

return Mutators
