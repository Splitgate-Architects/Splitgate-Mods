-- ============================================================================
-- HostMutators Module: mutators.lua
-- Commands: !grav, !speed, !jump, !jetpack, !damage, !hp, !wallrun, !walljump,
--           !resetmods, !mode, !time, !bots, !limit
--
-- Uses Splitgate 2's replicated GAS AttributeSets on every AGF1047PlayerState
-- (`MovementAttributeSet`, `CombatAttributeSet`, `HealthAttributeSet`) plus
-- `GF1047GameOptions_MovementCustomModifiers` and `ForceNetUpdate()` so
-- modifiers replicate reliably to BOTH the host and all remote clients!
-- ============================================================================

local Mutators = {}

local function SetTeamOptionFloat(Core, optObj, propName, value)
    local val = Core.SafeGet(optObj, propName)
    if val ~= nil then
        if type(val) == "number" then
            return Core.SafeSet(optObj, propName, value)
        end
        local ok = pcall(function() val.DefaultValue = value end)
        if ok then return true end
    end
    return Core.SafeSet(optObj, propName, value)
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

local WallRunNativeCache = {}
local function TryCallWallRunNative(ctx, exportName)
    local fn = WallRunNativeCache[exportName]
    if fn == false then return false end
    if type(fn) == "function" then
        return pcall(fn)
    end
    local modDir = tostring(ctx.mod_dir or "SplitgateMods/HostMutators/"):gsub("\\", "/")
    local rootDir = modDir:match("^(.-)/[^/]+/?$") or "SplitgateMods"
    local dllPath = rootDir .. "/WallRun/wallrun_native.dll"
    if not ctx.Core.FileExists(dllPath) then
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

local function SetAttrData(Core, attrSet, fieldName, value, onRepFuncName)
    if not Core.IsValidObj(attrSet) then return false, false end
    local d = Core.SafeGet(attrSet, fieldName)
    if d == nil then return false, false end
    local curB = Core.SafeGet(d, "BaseValue")
    local curC = Core.SafeGet(d, "CurrentValue")
    if type(curB) == "number" and type(curC) == "number"
        and math.abs(curB - value) < 0.001 and math.abs(curC - value) < 0.001
    then
        return false, true -- unchanged, already at target
    end
    local oldBase = (type(curB) == "number") and curB or 1.0
    local oldCur  = (type(curC) == "number") and curC or oldBase
    local ok = pcall(function()
        d.BaseValue = value
        d.CurrentValue = value
    end)
    if ok and onRepFuncName then
        -- Invoke GAS GAMEPLAYATTRIBUTE_REPNOTIFY on the Listen-Server host so
        -- ASC attribute-change delegates (e.g. MaxSpeedModifier, ThrusterRecharge) fire immediately!
        Core.SafeCall(attrSet, onRepFuncName, { BaseValue = oldBase, CurrentValue = oldCur })
    end
    return ok, false
end

local function GetAllPlayerStates(ctx, forceScan)
    local Core = ctx.Core
    local out = {}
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

local ATTR_ONREP_MAP = {
    GravityMultiplier               = "OnRep_GravityMultiplier",
    MaxSpeedModifier                = "OnRep_MaxSpeedModifier",
    MaxAccelerationModifier         = "OnRep_MaxAccelerationModifier",
    BonusSprintSpeedModifier        = "OnRep_BonusSprintSpeedModifier",
    JumpZVelocityMultiplier         = "OnRep_JumpZVelocityMultiplier",
    ThrusterRechargeRateMultiplier  = "OnRep_ThrusterRechargeRateMultiplier",
}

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

function Mutators.ApplyGravity(ctx, mult)
    local gzBefore = ReadHostCMCSnapshot(ctx)
    local nGAS = ApplyMovementAttrToAll(ctx, "GravityMultiplier", mult, true)

    -- Reset WorldSettings global gravity back to vanilla base if it was touched earlier (avoid double-multiplying!)
    local ws = ctx.Engine:GetWorldSettings()
    if ctx.Core.IsValidObj(ws) and nGAS > 0 then
        local baseG = tonumber((ctx.mutators_cfg or {}).base_gravity_z) or -980.0
        if ctx.Core.SafeGet(ws, "bGlobalGravitySet") == true then
            ctx.Core.SafeSet(ws, "GlobalGravityZ", baseG)
            ctx.Core.SafeSet(ws, "bGlobalGravitySet", false)
        end
    end

    ctx.state.gravity_multiplier = mult
    local gzAfter = ReadHostCMCSnapshot(ctx)
    ctx.Log(string.format("[GAS] Gravity=%.2fx -> GAS=%d | HostCMC.GetGravityZ: %s -> %s",
        mult, nGAS, tostring(gzBefore), tostring(gzAfter)))
    return nGAS, gzAfter
end

function Mutators.ApplySpeed(ctx, mult)
    local _, msBefore, mwsBefore = ReadHostCMCSnapshot(ctx)
    local nGAS = ApplyMovementAttrToAll(ctx, "MaxSpeedModifier", mult, true)
    -- Scale acceleration along with speed so movement stays snappy at high multipliers
    ApplyMovementAttrToAll(ctx, "MaxAccelerationModifier", math.max(1.0, mult), false)
    ctx.state.speed_multiplier = mult

    local _, msAfter, mwsAfter = ReadHostCMCSnapshot(ctx)
    ctx.Log(string.format("[GAS] Speed=%.2fx -> GAS=%d | GetMaxSpeed: %s -> %s | MaxWalkSpeed: %s -> %s",
        mult, nGAS, tostring(msBefore), tostring(msAfter), tostring(mwsBefore), tostring(mwsAfter)))
    return nGAS, msAfter
end

function Mutators.ApplyJump(ctx, mult)
    local nGAS = ApplyMovementAttrToAll(ctx, "JumpZVelocityMultiplier", mult, true)
    ctx.state.jump_multiplier = mult
    ctx.Log(string.format("[GAS] Jump=%.2fx -> GAS=%d", mult, nGAS))
    return nGAS
end

function Mutators.ApplyJetpack(ctx, mult)
    local Core = ctx.Core
    local _, _, _, trrBefore = ReadHostCMCSnapshot(ctx)
    local nGAS = ApplyMovementAttrToAll(ctx, "ThrusterRechargeRateMultiplier", mult, true)
    -- Also update ThrusterInfo on active CMCs (recharge rate & recharge delay) so jetpack boost is immediately felt!
    local nCMC = 0
    ctx.state.base_thruster = ctx.state.base_thruster or {}
    for _, ps in ipairs(GetAllPlayerStates(ctx, false)) do
        local pawn = Core.SafeGet(ps, "PawnPrivate")
        local cmc = Core.IsValidObj(pawn) and Core.SafeGet(pawn, "CharacterMovement") or nil
        if Core.IsValidObj(cmc) and not Core.IsCDO(cmc) then
            local ti = Core.SafeGet(cmc, "ThrusterInfo")
            if ti ~= nil then
                local k = Core.GetAddressKey(cmc)
                if not ctx.state.base_thruster[k] then
                    ctx.state.base_thruster[k] = {
                        rate = tonumber(Core.SafeGet(ti, "ThrusterRechargeRate")) or 1.5,
                        delay = tonumber(Core.SafeGet(ti, "ThrusterRechargeDelay")) or 0.5,
                        maxUse = tonumber(Core.SafeGet(ti, "MaxThrusterUsage")) or 1.0,
                    }
                end
                local base = ctx.state.base_thruster[k]
                local okT = pcall(function()
                    ti.ThrusterRechargeRate = base.rate * mult
                    ti.ThrusterRechargeDelay = (mult > 1.0) and (base.delay / mult) or base.delay
                    ti.MaxThrusterUsage = base.maxUse * math.max(1.0, mult)
                    ti.bAllowBeginningRechargeInAir = (mult >= 2.0) and 1 or 0
                end)
                if okT then nCMC = nCMC + 1 end
            end
        end
    end
    ctx.state.jetpack_multiplier = mult
    local _, _, _, trrAfter = ReadHostCMCSnapshot(ctx)
    ctx.Log(string.format("[GAS] Jetpack=%.2fx -> GAS=%d, CMC=%d | ThrusterRechargeRate: %s -> %s",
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
    ctx.state.damage_multiplier = mult
    ctx.Log(string.format("[GAS] Damage=%.2fx -> GAS=%d", mult, nGAS))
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
    ctx.state.max_health = hpValue
    ctx.Log(string.format("[GAS] MaxHealth=%.0f -> GAS=%d", hpValue, nGAS))
    return nGAS
end

function Mutators.ApplyWallRun(ctx, enabled)
    local Core = ctx.Core
    local bv = (enabled == true)
    local nOpt = 0
    local okOpts, opts = pcall(FindAllOf, "GF1047GameOptions_MovementCustomModifiers")
    if okOpts and opts then
        for _, o in ipairs(opts) do
            if Core.IsValidObj(o) and SetTeamOptionBool(Core, o, "EnableWallRun", bv) then
                nOpt = nOpt + 1
            end
        end
    end
    local nativeOk = TryCallWallRunNative(ctx, bv and "wr_enable_wallrun" or "wr_disable_wallrun")
    ctx.state.wallrun_enabled = bv
    ctx.Log(string.format("[Movement] WallRun=%s -> GameOptions=%d, NativeCVar=%s",
        tostring(bv), nOpt, tostring(nativeOk)))
    return nOpt, nativeOk
end

function Mutators.ApplyWallJump(ctx, enabled)
    local Core = ctx.Core
    local bv = (enabled == true)
    local nOpt, nCMC = 0, 0
    local okOpts, opts = pcall(FindAllOf, "GF1047GameOptions_MovementCustomModifiers")
    if okOpts and opts then
        for _, o in ipairs(opts) do
            if Core.IsValidObj(o) and SetTeamOptionBool(Core, o, "EnableWallJump", bv) then
                nOpt = nOpt + 1
            end
        end
    end
    for _, ps in ipairs(GetAllPlayerStates(ctx, true)) do
        local pawn = Core.SafeGet(ps, "PawnPrivate")
        local cmc = Core.IsValidObj(pawn) and Core.SafeGet(pawn, "CharacterMovement") or nil
        if Core.IsValidObj(cmc) and not Core.IsCDO(cmc) then
            local jmp = Core.SafeGet(cmc, "JumpInfo")
            if jmp ~= nil then
                local okSet = pcall(function() jmp.bWallJumpEnabled = bv and 1 or 0 end)
                if okSet then
                    nCMC = nCMC + 1
                    Core.SafeCall(ps, "ForceNetUpdate")
                end
            end
        end
    end
    local nativeOk = TryCallWallRunNative(ctx, bv and "wr_enable_walljump" or "wr_disable_walljump")
    ctx.state.walljump_enabled = bv
    ctx.Log(string.format("[Movement] WallJump=%s -> GameOptions=%d, CMC=%d, NativeCVar=%s",
        tostring(bv), nOpt, nCMC, tostring(nativeOk)))
    return nOpt, nCMC, nativeOk
end

function Mutators.ResetAll(ctx)
    Mutators.ApplyGravity(ctx, 1.0)
    Mutators.ApplySpeed(ctx, 1.0)
    Mutators.ApplyJump(ctx, 1.0)
    Mutators.ApplyJetpack(ctx, 1.0)
    Mutators.ApplyDamage(ctx, 1.0)
    if ctx.state.max_health ~= nil then
        Mutators.ApplyMaxHealth(ctx, 100.0)
        ctx.state.max_health = nil
    end
end

--- Lightweight O(1) periodic enforcement for respawns & newly joined players (ZERO FindAllOf!).
function Mutators.MaintainTick(ctx)
    local s = ctx.state
    local hasActive = (s.gravity_multiplier ~= 1.0)
        or (s.speed_multiplier ~= 1.0)
        or (s.jump_multiplier ~= 1.0)
        or (s.jetpack_multiplier ~= 1.0)
        or (s.damage_multiplier ~= 1.0)
        or (s.max_health ~= nil)
    if not hasActive then return end
    if not ctx.Engine:IsListenServerHost(false) then return end

    local Core = ctx.Core
    local players = GetAllPlayerStates(ctx, false)
    for _, ps in ipairs(players) do
        local dirty = false
        local movAttr = Core.SafeGet(ps, "MovementAttributeSet")
        if Core.IsValidObj(movAttr) then
            if s.gravity_multiplier ~= 1.0 and SetAttrData(Core, movAttr, "GravityMultiplier", s.gravity_multiplier, "OnRep_GravityMultiplier") then
                dirty = true
            end
            if s.speed_multiplier ~= 1.0 and SetAttrData(Core, movAttr, "MaxSpeedModifier", s.speed_multiplier, "OnRep_MaxSpeedModifier") then
                SetAttrData(Core, movAttr, "MaxAccelerationModifier", math.max(1.0, s.speed_multiplier), "OnRep_MaxAccelerationModifier")
                dirty = true
            end
            if s.jump_multiplier ~= 1.0 and SetAttrData(Core, movAttr, "JumpZVelocityMultiplier", s.jump_multiplier, "OnRep_JumpZVelocityMultiplier") then
                dirty = true
            end
            if s.jetpack_multiplier ~= 1.0 and SetAttrData(Core, movAttr, "ThrusterRechargeRateMultiplier", s.jetpack_multiplier, "OnRep_ThrusterRechargeRateMultiplier") then
                dirty = true
            end
        end
        if s.damage_multiplier ~= 1.0 then
            local comAttr = Core.SafeGet(ps, "CombatAttributeSet")
            if Core.IsValidObj(comAttr) and SetAttrData(Core, comAttr, "OutgoingDamageMultiplier", s.damage_multiplier) then
                dirty = true
            end
        end
        if s.max_health ~= nil then
            local hpAttr = Core.SafeGet(ps, "HealthAttributeSet")
            if Core.IsValidObj(hpAttr) and SetAttrData(Core, hpAttr, "MaxHealth", s.max_health) then
                SetAttrData(Core, hpAttr, "Health", s.max_health)
                dirty = true
            end
        end
        if dirty then
            Core.SafeCall(ps, "ForceNetUpdate")
        end
    end
end

function Mutators.SetMatchTime(ctx, seconds)
    return ctx.Core.SetMatchTimerSeconds(ctx.Engine, seconds)
end

local function SetBotCount(ctx, targetCount)
    local Core = ctx.Core
    local count = math.floor(tonumber(targetCount) or -1)
    if count < 0 or count > 64 then return false, "Usage: !bots <0-64>" end

    local actions = {}
    local okOpts, opts = pcall(FindAllOf, "AIF1047GameOptions_BotSpawning")
    if okOpts and opts then
        local n = 0
        for _, o in ipairs(opts) do
            if Core.IsValidObj(o) then
                Core.SafeSet(o, "bEnabled", count > 0)
                Core.SafeSet(o, "bSpawnCustomAmountOfBots", true)
                if Core.SafeSet(o, "MaxBots", count) then n = n + 1 end
            end
        end
        if n > 0 then actions[#actions + 1] = "MaxBots=" .. count end
    end

    local activeSpawner = nil
    local gs = ctx.Engine:GetGameState(true)
    if Core.IsValidObj(gs) then
        if not Core.IsValidObj(ctx.Engine.cache.bot_spawner_cdo) then
            local okDef, defSp = pcall(StaticFindObject, "/Script/AIFramework1047.Default__AIF1047BotSpawningComponent")
            if okDef and Core.IsValidObj(defSp) then ctx.Engine.cache.bot_spawner_cdo = defSp end
        end
        if Core.IsValidObj(ctx.Engine.cache.bot_spawner_cdo) then
            local okF, found = Core.SafeCall(ctx.Engine.cache.bot_spawner_cdo, "FindBotSpawningComponent", gs, false)
            if okF and Core.IsValidObj(found) then activeSpawner = found end
        end
    end

    local currentBots = {}
    if Core.IsValidObj(activeSpawner) then
        Core.SafeSet(activeSpawner, "bEnableAI", count > 0)
        local bl = Core.SafeGet(activeSpawner, "SpawnedBotList")
        if bl then
            for _, bc in ipairs(Core.SnapshotTArray(bl)) do
                if Core.IsValidObj(bc) then currentBots[#currentBots + 1] = bc end
            end
        end
    end

    local existing = #currentBots
    local delta = count - existing
    if Core.IsValidObj(activeSpawner) then
        if count == 0 and existing > 0 then
            if Core.SafeCall(activeSpawner, "RemoveAllBots", true) then
                actions[#actions + 1] = "RemoveAllBots(true)"
            end
        elseif delta > 0 then
            local spawned = 0
            for _ = 1, delta do
                if Core.SafeCall(activeSpawner, "SpawnOneBot") then spawned = spawned + 1 else break end
            end
            if spawned > 0 then actions[#actions + 1] = "SpawnOneBot x" .. spawned end
        elseif delta < 0 then
            local removed = 0
            for _ = 1, (-delta) do
                if Core.SafeCall(activeSpawner, "RemoveOneBot") then removed = removed + 1 else break end
            end
            if removed > 0 then actions[#actions + 1] = "RemoveOneBot x" .. removed end
        end
    end

    return true, string.format("Bots target set to %d (was %d): %s", count, existing, table.concat(actions, "; "))
end

local function ApplyHostLimits(ctx)
    local Core = ctx.Core
    local cfg = ctx.mutators_cfg or {}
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

function Mutators.Register(ctx)
    ctx.RegisterCommand("grav", function(args)
        if #args < 1 then
            ctx.Notify(string.format("Current gravity: %.2fx (Usage: !grav <0.05-10.0>)", ctx.state.gravity_multiplier))
            return
        end
        local m = tonumber(args[1])
        if not m or m < 0.05 or m > 10.0 then
            ctx.Notify("Invalid gravity (expected 0.05 - 10.0). Usage: !grav <multiplier>")
            return
        end
        local nGAS = Mutators.ApplyGravity(ctx, m)
        ctx.Notify(string.format("Gravity set to %.2fx for all players (GAS=%d).", m, nGAS))
    end, { perm = "whitelist", context = "match", desc = "Set gravity multiplier (replicated GAS)" })

    ctx.RegisterCommand("speed", function(args)
        if #args < 1 then
            ctx.Notify(string.format("Current speed: %.2fx (Usage: !speed <0.1-10.0>)", ctx.state.speed_multiplier))
            return
        end
        local m = tonumber(args[1])
        if not m or m < 0.1 or m > 10.0 then
            ctx.Notify("Invalid speed (expected 0.1 - 10.0). Usage: !speed <multiplier>")
            return
        end
        local nGAS = Mutators.ApplySpeed(ctx, m)
        ctx.Notify(string.format("Speed set to %.2fx for all players (GAS=%d).", m, nGAS))
    end, { perm = "whitelist", context = "match", desc = "Set movement speed multiplier (replicated GAS)" })

    ctx.RegisterCommand("jump", function(args)
        if #args < 1 then
            ctx.Notify(string.format("Current jump height: %.2fx (Usage: !jump <0.1-10.0>)", ctx.state.jump_multiplier))
            return
        end
        local m = tonumber(args[1])
        if not m or m < 0.1 or m > 10.0 then
            ctx.Notify("Invalid jump multiplier (expected 0.1 - 10.0). Usage: !jump <multiplier>")
            return
        end
        local nGAS = Mutators.ApplyJump(ctx, m)
        ctx.Notify(string.format("Jump height set to %.2fx for all players (GAS=%d).", m, nGAS))
    end, { perm = "whitelist", context = "match", desc = "Set jump height multiplier (replicated GAS)" })

    ctx.RegisterCommand("jetpack", function(args)
        if #args < 1 then
            ctx.Notify(string.format("Current jetpack recharge: %.2fx (Usage: !jetpack <0.1-20.0>)", ctx.state.jetpack_multiplier))
            return
        end
        local m = tonumber(args[1])
        if not m or m < 0.1 or m > 20.0 then
            ctx.Notify("Invalid jetpack multiplier (expected 0.1 - 20.0). Usage: !jetpack <multiplier>")
            return
        end
        local nGAS = Mutators.ApplyJetpack(ctx, m)
        ctx.Notify(string.format("Jetpack recharge set to %.2fx for all players (GAS=%d).", m, nGAS))
    end, { perm = "whitelist", context = "match", desc = "Set jetpack recharge multiplier (replicated GAS)" })

    ctx.RegisterCommand("damage", function(args)
        if #args < 1 then
            ctx.Notify(string.format("Current damage: %.2fx (Usage: !damage <0.1-20.0>)", ctx.state.damage_multiplier))
            return
        end
        local m = tonumber(args[1])
        if not m or m < 0.1 or m > 20.0 then
            ctx.Notify("Invalid damage multiplier (expected 0.1 - 20.0). Usage: !damage <multiplier>")
            return
        end
        local nGAS = Mutators.ApplyDamage(ctx, m)
        ctx.Notify(string.format("Damage set to %.2fx for all players (GAS=%d).", m, nGAS))
    end, { perm = "whitelist", context = "match", desc = "Set outgoing damage multiplier (replicated GAS)" })

    ctx.RegisterCommand("hp", function(args)
        if #args < 1 then
            ctx.Notify(string.format("Current max HP: %s (Usage: !hp <1-1000>)", tostring(ctx.state.max_health or 100)))
            return
        end
        local v = tonumber(args[1])
        if not v or v < 1 or v > 1000 then
            ctx.Notify("Invalid HP (expected 1 - 1000). Usage: !hp <amount>")
            return
        end
        local nGAS = Mutators.ApplyMaxHealth(ctx, v)
        ctx.Notify(string.format("Max HP set to %.0f for all players (GAS=%d).", v, nGAS))
    end, { perm = "whitelist", context = "match", desc = "Set max health (replicated GAS)" })

    ctx.RegisterCommand("wallrun", function(args)
        local cur = ctx.state.wallrun_enabled
        if #args < 1 then
            ctx.Notify("WallRun state: " .. (cur == nil and "default (WallRun mod)" or (cur and "ON" or "OFF")) .. " (Usage: !wallrun on|off)")
            return
        end
        local v = args[1]:lower()
        local enable = (v == "on" or v == "1" or v == "true" or v == "enable")
        local disable = (v == "off" or v == "0" or v == "false" or v == "disable")
        if not enable and not disable then
            ctx.Notify("Usage: !wallrun on|off")
            return
        end
        local nOpt, nativeOk = Mutators.ApplyWallRun(ctx, enable)
        ctx.Notify(string.format("WallRun set to %s (GameOptions=%d, HostCVar=%s). Note: Clients also need the WallRun mod active.",
            enable and "ON" or "OFF", nOpt, nativeOk and "OK" or "N/A"))
    end, { perm = "whitelist", context = "both", desc = "Toggle WallRunning (on/off)" })

    ctx.RegisterCommand("walljump", function(args)
        local cur = ctx.state.walljump_enabled
        if #args < 1 then
            ctx.Notify("WallJump state: " .. (cur == nil and "default (WallRun mod)" or (cur and "ON" or "OFF")) .. " (Usage: !walljump on|off)")
            return
        end
        local v = args[1]:lower()
        local enable = (v == "on" or v == "1" or v == "true" or v == "enable")
        local disable = (v == "off" or v == "0" or v == "false" or v == "disable")
        if not enable and not disable then
            ctx.Notify("Usage: !walljump on|off")
            return
        end
        local nOpt, nCMC, nativeOk = Mutators.ApplyWallJump(ctx, enable)
        ctx.Notify(string.format("WallJump set to %s (GameOptions=%d, CMC=%d, HostCVar=%s).",
            enable and "ON" or "OFF", nOpt, nCMC, nativeOk and "OK" or "N/A"))
    end, { perm = "whitelist", context = "both", desc = "Toggle WallJumping (on/off)" })

    ctx.RegisterCommand("resetmods", function()
        Mutators.ResetAll(ctx)
        ctx.Notify("All mutators reset to vanilla defaults (1.0x, 100 HP).")
    end, { perm = "whitelist", context = "match", desc = "Reset all mutators to default" })

    ctx.RegisterCommand("mode", function(args)
        local presets = (ctx.mutators_cfg and ctx.mutators_cfg.presets) or {}
        if #args < 1 then
            local names = {}
            for k, _ in pairs(presets) do names[#names + 1] = k end
            table.sort(names)
            ctx.Notify("Available modes: " .. table.concat(names, ", ") .. " (Usage: !mode <name>)")
            return
        end
        local key = args[1]:lower()
        local p = presets[key]
        if type(p) ~= "table" then
            ctx.Notify("Unknown mode '" .. key .. "'. Type !mode to list presets.")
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
        if type(p.bots) == "number" then
            SetBotCount(ctx, p.bots)
            parts[#parts + 1] = "bots=" .. tostring(p.bots)
        end
        if type(p.time) == "number" then
            Mutators.SetMatchTime(ctx, p.time)
            parts[#parts + 1] = "time=" .. tostring(p.time) .. "s"
        end
        ctx.Notify("Preset '" .. key .. "' applied (" .. table.concat(parts, ", ") .. ").")
    end, { perm = "whitelist", context = "match", public_no_args = true, desc = "List or apply mutator preset" })

    ctx.RegisterCommand("time", function(args)
        if #args < 1 then ctx.Notify("Usage: !time <seconds>"); return end
        local ok, msg = Mutators.SetMatchTime(ctx, args[1])
        if ok then ctx.Notify(msg) else ctx.Notify("Time command failed: " .. tostring(msg)) end
    end, { perm = "whitelist", context = "match", desc = "Set remaining match time" })

    ctx.RegisterCommand("bots", function(args)
        if #args < 1 then ctx.Notify("Usage: !bots <0-64>"); return end
        local ok, msg = SetBotCount(ctx, args[1])
        if ok then ctx.Notify(msg) else ctx.Notify("Bots command failed: " .. tostring(msg)) end
    end, { perm = "whitelist", context = "match", desc = "Set bot count (0-64)" })

    ctx.RegisterCommand("limit", function()
        local changes = ApplyHostLimits(ctx)
        ctx.Notify("Host limits applied: " .. (#changes > 0 and table.concat(changes, ", ") or "none loaded yet"))
    end, { perm = "host_only", context = "both", desc = "Apply host limits" })
end

return Mutators
