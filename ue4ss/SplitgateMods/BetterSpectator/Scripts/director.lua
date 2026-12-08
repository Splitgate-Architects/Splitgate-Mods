-- ============================================================================
-- BetterSpectator v2 Module: director.lua
-- Esports Action Director & Instant Broadcast Shortcuts:
--   1) Smart Auto-Director 2.0 (`G`):
--        * Weighted action scoring: recent damage dealt/taken, close enemy
--          proximity, active Objective/Splitball/Power-Weapon carrier, and
--          live killstreak + high-mobility engagement bonuses.
--        * Minimum hold duration (default 4.5s) to prevent camera whipping.
--        * Post-kill death-hold (default 1.5s) before cutting away.
--        * Automatic temporary pause whenever the observer manually switches
--          targets, jumps to a bookmark, or moves Free-Cam.
--   2) Killer-Cam (`K` / `/spec killer`):
--        * Jumps directly to whoever killed the currently watched player (or
--          the most recent killer in the match).
--   3) Objective-Cam (`O` / `/spec obj`):
--        * Jumps directly to the active Splitball / Objective / Power-Weapon
--          carrier (cycles cleanly if multiple carriers are active).
--   4) Live per-player K/D/A, killstreak, and objective-carrier telemetry cache
--      (strictly O(1), ZERO FindAllOf!).
-- ============================================================================

local Director = {}

local CachedAscLib = nil
local CachedSplitballActClass = nil
local CachedCaptureActClass = nil
local EnsureDirectorState

local function GetAscLib(Core)
    if Core.IsValidObj(CachedAscLib) then return CachedAscLib end
    local ok, lib = pcall(StaticFindObject, "/Script/GameplayAbilities.Default__AbilitySystemBlueprintLibrary")
    if ok and Core.IsValidObj(lib) then
        CachedAscLib = lib
        return lib
    end
    return nil
end

local function GetSplitballActClass(Core)
    if CachedSplitballActClass ~= nil then
        return Core.IsValidObj(CachedSplitballActClass) and CachedSplitballActClass or nil
    end
    local ok, cls = pcall(StaticFindObject, "/Script/PortalWarsSplitball.PortalWarsSplitballObjectiveActivationComponent")
    if ok and Core.IsValidObj(cls) then
        CachedSplitballActClass = cls
        return cls
    end
    CachedSplitballActClass = false
    return nil
end

local function GetCaptureActClass(Core)
    if CachedCaptureActClass ~= nil then
        return Core.IsValidObj(CachedCaptureActClass) and CachedCaptureActClass or nil
    end
    local ok, cls = pcall(StaticFindObject, "/Script/PortalWarsCapturePoints.PortalWarsCapturePointObjectiveActivationComponent")
    if ok and Core.IsValidObj(cls) then
        CachedCaptureActClass = cls
        return cls
    end
    CachedCaptureActClass = false
    return nil
end

local function _readCurrentVal(d) return d.CurrentValue end
local function _readBaseVal(d) return d.BaseValue end
local function _readVec3Fields(v) return v.X, v.Y, v.Z end
local function _readDeathState(di) return di.DeathState end
local function _readContextHandle(di) return di.ContextHandle end

local function ReadVec3(v)
    if v == nil then return nil end
    local ok, x, y, z = pcall(_readVec3Fields, v)
    if ok and type(x) == "number" and type(y) == "number" and type(z) == "number" then
        return x, y, z
    end
    return nil
end

local function ReadAttrField(Core, attr, field)
    local d = Core.SafeGet(attr, field)
    if d == nil then return nil end
    if type(d) == "number" then return d end
    local okC, cv = pcall(_readCurrentVal, d)
    if okC and type(cv) == "number" then return cv end
    local okB, bv = pcall(_readBaseVal, d)
    if okB and type(bv) == "number" then return bv end
    return nil
end

local function ExtractPlayerStateFromActor(Core, actor, depth)
    if not Core.IsValidObj(actor) or (depth or 0) > 4 then return nil end
    if Core.IsA(actor, "/Script/Engine.PlayerState") then return actor end
    local ps = Core.SafeGet(actor, "PlayerState")
    if Core.IsValidObj(ps) then return ps end
    local inst = Core.SafeGet(actor, "Instigator")
    if Core.IsValidObj(inst) and inst ~= actor then
        local r = ExtractPlayerStateFromActor(Core, inst, (depth or 0) + 1)
        if Core.IsValidObj(r) then return r end
    end
    local okO, owner = Core.SafeCall(actor, "GetOwner")
    if okO and Core.IsValidObj(owner) and owner ~= actor then
        local r = ExtractPlayerStateFromActor(Core, owner, (depth or 0) + 1)
        if Core.IsValidObj(r) then return r end
    end
    return nil
end

--- O(1) killer resolver from `HealthComponent.DeathInfo` + `GetLastDamagedBy()` fallback.
local function ResolveKillerForDeadPawn(Core, pawn, victimPS)
    if not Core.IsValidObj(pawn) then return nil end
    local victimAddr = Core.IsValidObj(victimPS) and Core.GetAddress(victimPS) or 0
    local ascLib = GetAscLib(Core)
    local hc = Core.SafeGet(pawn, "HealthComponent")

    if Core.IsValidObj(hc) and Core.IsValidObj(ascLib) then
        local di = Core.SafeGet(hc, "DeathInfo")
        if di ~= nil then
            local okCH, ch = pcall(_readContextHandle, di)
            if okCH and ch ~= nil then
                for _, fn in ipairs({
                    "EffectContextGetOriginalInstigatorActor",
                    "EffectContextGetInstigatorActor",
                    "EffectContextGetEffectCauser",
                }) do
                    local okA, act = Core.SafeCall(ascLib, fn, ch)
                    if okA and Core.IsValidObj(act) then
                        local kps = ExtractPlayerStateFromActor(Core, act, 0)
                        if Core.IsValidObj(kps) and Core.GetAddress(kps) ~= victimAddr then
                            return kps
                        end
                    end
                end
            end
        end
    end

    local okL, dmg = Core.SafeCall(pawn, "GetLastDamagedBy")
    if okL and Core.IsValidObj(dmg) then
        local kps = ExtractPlayerStateFromActor(Core, dmg, 0)
        if Core.IsValidObj(kps) and Core.GetAddress(kps) ~= victimAddr then
            return kps
        end
    end

    return nil
end

local function IsPawnDeadByDeathInfo(Core, pawn)
    if not Core.IsValidObj(pawn) then return false end
    local hc = Core.SafeGet(pawn, "HealthComponent")
    if not Core.IsValidObj(hc) then return false end
    local di = Core.SafeGet(hc, "DeathInfo")
    if di == nil then return false end
    local okDS, ds = pcall(_readDeathState, di)
    return okDS and type(ds) == "number" and ds ~= 0
end

local function ReadReplicatedPlayerStats(Core, ps)
    local score, damage, ka = nil, nil, nil
    if not Core.IsValidObj(ps) then return score, damage, ka end
    local rsc = Core.SafeGet(ps, "ReplicatedStatsContainer")
    local itemsArr = rsc and Core.SafeGet(rsc, "Items") or nil
    if itemsArr ~= nil and (Core.GetArrayNum(itemsArr) or 0) > 0 then
        for _, it in ipairs(Core.SnapshotTArray(itemsArr)) do
            local tag = Core.SafeGet(it, "ID")
            local tagName = tag and Core.ToLuaString(Core.SafeGet(tag, "TagName")) or ""
            local val = tonumber(Core.SafeGet(it, "Value"))
            if val then
                if tagName == "GameStats.Player.Score" then
                    score = val
                elseif tagName == "GameStats.Player.Damage" then
                    damage = val
                elseif tagName == "GameStats.Player.KillsAndAssists" then
                    ka = val
                end
            end
        end
    end
    return score, damage, ka
end

--------------------------------------------------------------------------------
-- 1. Objective / Splitball / Bomb / Capture-Point / Power-Weapon Detection
--    Combines direct GameState components + Character.Children + O(1) UI VMs
--    so Objective-Cam (`O`) works in EVERY mode (even with HUD hidden!).
--------------------------------------------------------------------------------

local OBJECTIVE_ACTOR_PATTERNS = {
    { pat = "splitball",    label = "Splitball",       prio = 4 },
    { pat = "bomb",         label = "Bomb",            prio = 4 },
    { pat = "firecracker",  label = "Bomb",            prio = 4 },
    { pat = "oddball",      label = "Oddball",         prio = 4 },
    { pat = "flag",         label = "Flag",            prio = 4 },
}

local POWER_WEAPON_PATTERNS = {
    { pat = "bfb",            label = "BFB" },
    { pat = "railgun",        label = "Railgun" },
    { pat = "rocketlauncher", label = "Rocket Launcher" },
    { pat = "rocket",         label = "Rocket Launcher" },
    { pat = "boltsniper",     label = "Bolt Sniper" },
    { pat = "sniper",         label = "Sniper" },
    { pat = "gravhammer",     label = "Power Weapon" },
    { pat = "powerweapon",    label = "Power Weapon" },
    { pat = "power_",         label = "Power Weapon" },
}

local function MatchPowerWeapon(str)
    if type(str) ~= "string" or #str == 0 then return nil end
    local low = str:lower()
    for _, item in ipairs(POWER_WEAPON_PATTERNS) do
        if low:find(item.pat, 1, true) then
            return item.label
        end
    end
    return nil
end

local function MatchObjectiveActor(str)
    if type(str) ~= "string" or #str == 0 then return nil, nil end
    local low = str:lower()
    for _, item in ipairs(OBJECTIVE_ACTOR_PATTERNS) do
        if low:find(item.pat, 1, true) then
            return item.label, item.prio
        end
    end
    return nil, nil
end

local function SetCarrierIfHigher(carriers, psAddr, prio, label)
    if type(psAddr) ~= "string" or #psAddr == 0 then return end
    local cur = carriers[psAddr]
    if not cur or prio > cur.priority then
        carriers[psAddr] = { priority = prio, label = label }
    end
end

local function AddCarrierFromActor(Core, carriers, actorOrPs, prio, label)
    if not Core.IsValidObj(actorOrPs) then return end
    local ps = ExtractPlayerStateFromActor(Core, actorOrPs, 0)
    if Core.IsValidObj(ps) then
        SetCarrierIfHigher(carriers, Core.GetAddressKey(ps), prio, label)
    end
end

local function GetPawnLocation(Core, pawn)
    if not Core.IsValidObj(pawn) then return nil end
    local okL, locObj = Core.SafeCall(pawn, "K2_GetActorLocation")
    local x, y, z = ReadVec3(okL and locObj or nil)
    if x then return x, y, z end
    return nil
end

--- Scans GameState objective components, active Capture Points, Character.Children
--- (held objectives & power weapons), AND cached O(1) WorldIndicators/ViewModels.
--- Returns `{ [psAddr] = { priority = 1..4, label = "..." } }`.
function Director.CollectObjectiveCarriers(ctx)
    local Core = ctx.Core
    local carriers = {}       -- psAddr -> { priority = 1..4, label = "..." }
    local objectiveSpots = {} -- { { x, y, z, label, contested, radiusSq } }
    local seenSpotActors = {}

    local function RecordObjectiveSpot(actor, label, contested, radius)
        if not Core.IsValidObj(actor) then return end
        local aAddr = Core.GetAddressKey(actor)
        if seenSpotActors[aAddr] then return end
        seenSpotActors[aAddr] = true
        local x, y, z = GetPawnLocation(Core, actor)
        if x then
            local r = radius or 800.0
            objectiveSpots[#objectiveSpots + 1] = {
                x = x, y = y, z = z,
                label = label or "Objective",
                contested = (contested == true),
                radiusSq = r * r,
            }
        end
    end

    local gs = ctx.Engine:GetGameState(false)
    if Core.IsValidObj(gs) then
        -- 1) Direct GameState Splitball Objective Component (100% HUD-independent!)
        local sbCls = GetSplitballActClass(Core)
        if Core.IsValidObj(sbCls) then
            local okSB, sbComp = Core.SafeCall(gs, "GetComponentByClass", sbCls)
            if okSB and Core.IsValidObj(sbComp) then
                local spawnersArr = Core.SafeGet(sbComp, "Spawners")
                if spawnersArr then
                    for _, spawner in ipairs(Core.SnapshotTArray(spawnersArr)) do
                        if Core.IsValidObj(spawner) then
                            local compsArr = Core.SafeGet(spawner, "SpawnerComponents")
                            if compsArr then
                                for _, sc in ipairs(Core.SnapshotTArray(compsArr)) do
                                    if Core.IsValidObj(sc) then
                                        local curInv = Core.SafeGet(sc, "CurrentInventory")
                                        if Core.IsValidObj(curInv) then
                                            local okO, owner = Core.SafeCall(curInv, "GetOwner")
                                            if okO and Core.IsValidObj(owner) then
                                                AddCarrierFromActor(Core, carriers, owner, 4, "Splitball")
                                            end
                                        else
                                            local pickup = Core.SafeGet(sc, "CurrentPickup")
                                            if Core.IsValidObj(pickup) then
                                                RecordObjectiveSpot(pickup, "Splitball", false, 600.0)
                                            end
                                        end
                                    end
                                end
                            end
                        end
                    end
                end
            end
        end

        -- 2) Direct GameState CapturePoint / Hotzone / Domination / KOTH Component
        local cpCls = GetCaptureActClass(Core)
        if Core.IsValidObj(cpCls) then
            local okCP, cpComp = Core.SafeCall(gs, "GetComponentByClass", cpCls)
            if okCP and Core.IsValidObj(cpComp) then
                local groupsArr = Core.SafeGet(cpComp, "AllCapturePointGroups")
                if groupsArr then
                    for _, grp in ipairs(Core.SnapshotTArray(groupsArr)) do
                        local infosArr = grp and Core.SafeGet(grp, "CapturePointInfos") or nil
                        if infosArr then
                            for _, info in ipairs(Core.SnapshotTArray(infosArr)) do
                                local cpObj = info and Core.SafeGet(info, "CapturePoint") or nil
                                if Core.IsValidObj(cpObj) then
                                    local hidden = Core.SafeGet(cpObj, "bHidden")
                                    if hidden ~= true and hidden ~= 1 then
                                        local contested = (Core.SafeGet(cpObj, "bCapturePointContested") == true)
                                        local solo = Core.SafeGet(cpObj, "SoloParticipantOnPoint")
                                        if solo ~= nil then
                                            local soloPS = Core.SafeGet(solo, "Player")
                                            if Core.IsValidObj(soloPS) then
                                                AddCarrierFromActor(Core, carriers, soloPS, 3, contested and "Contested Zone" or "Capturing Zone")
                                            end
                                        end
                                        RecordObjectiveSpot(cpObj, contested and "Contested Zone" or "Zone", contested, 850.0)
                                    end
                                end
                            end
                        end
                    end
                end
            end
        end
    end

    -- 3) O(1) SceneManager UI ViewModels (Splitball, Bomb, PlantZone, CapturePoints, InventoryVM)
    local uiCache = ctx.Slots.CollectSceneWidgetsO1(ctx, false)
    if uiCache then
        -- Splitball / Bomb / PlantZone / ObjectivePickup Indicator VMs
        for _, indVM in pairs(uiCache.objective_indicator_vms or {}) do
            if Core.IsValidObj(indVM) then
                local sbHolder = Core.SafeGet(indVM, "CachedPlayerStateHoldingSplitball")
                if Core.IsValidObj(sbHolder) then
                    AddCarrierFromActor(Core, carriers, sbHolder, 4, "Splitball")
                end
                local bombHolder = Core.SafeGet(indVM, "CachedPlayerStateHoldingBomb")
                if Core.IsValidObj(bombHolder) then
                    AddCarrierFromActor(Core, carriers, bombHolder, 4, "Bomb")
                end
                local planter = Core.SafeGet(indVM, "CachedPlantingPlayerState")
                if Core.IsValidObj(planter) then
                    AddCarrierFromActor(Core, carriers, planter, 4, "Planting Bomb")
                end
                local defuser = Core.SafeGet(indVM, "CachedDefusingPlayerState")
                if Core.IsValidObj(defuser) then
                    AddCarrierFromActor(Core, carriers, defuser, 4, "Defusing Bomb")
                end
                if Core.SafeGet(indVM, "bBombIsPlantedHere") == true then
                    local pz = Core.SafeGet(indVM, "InternalPlantZone")
                    if Core.IsValidObj(pz) then
                        RecordObjectiveSpot(pz, "Planted Bomb", true, 900.0)
                    end
                end
            end
        end

        -- Active CapturePoint VMs (Hotzone / Domination / KOTH / Tug of War)
        local function InspectCapturePointVM(cpvm)
            if not Core.IsValidObj(cpvm) then return end
            if Core.SafeGet(cpvm, "bIsActive") ~= true then return end
            local contested = (Core.SafeGet(cpvm, "bIsContested") == true)
            local cpName = Core.Trim(Core.ToLuaString(Core.SafeGet(cpvm, "Name")))
            local label = (#cpName > 0) and (contested and ("Contested " .. cpName) or ("Zone " .. cpName))
                or (contested and "Contested Zone" or "Zone")

            local solo = Core.SafeGet(cpvm, "SoloParticipantOnPoint")
            if solo ~= nil then
                local soloPS = Core.SafeGet(solo, "Player")
                if Core.IsValidObj(soloPS) then
                    AddCarrierFromActor(Core, carriers, soloPS, 3, label)
                end
            end
            local cpActor = Core.SafeGet(cpvm, "InternalCapturePoint")
            if Core.IsValidObj(cpActor) then
                RecordObjectiveSpot(cpActor, label, contested, 850.0)
            end
        end

        if Core.IsValidObj(uiCache.capture_point_container_vm) then
            local actArr = Core.SafeGet(uiCache.capture_point_container_vm, "ActiveCapturePointVMs")
            if actArr then
                for _, cpvm in ipairs(Core.SnapshotTArray(actArr)) do
                    InspectCapturePointVM(cpvm)
                end
            end
        end
        for _, cpIndVM in pairs(uiCache.capture_point_vms or {}) do
            if Core.IsValidObj(cpIndVM) then
                local cpvm = Core.SafeGet(cpIndVM, "CapturePointVM")
                if Core.IsValidObj(cpvm) then
                    InspectCapturePointVM(cpvm)
                else
                    local cpActor = Core.SafeGet(cpIndVM, "CachedCapturePoint")
                    if Core.IsValidObj(cpActor) then
                        local contested = (Core.SafeGet(cpActor, "bCapturePointContested") == true)
                        RecordObjectiveSpot(cpActor, contested and "Contested Zone" or "Zone", contested, 850.0)
                    end
                end
            end
        end

        -- MatchStatusPlayerVM -> InventoryVM (HeldObjectiveInfo + Equipped Power Weapon)
        for psAddr, mpvm in pairs(uiCache.match_player_vms_by_ps or {}) do
            if Core.IsValidObj(mpvm) then
                local invVM = Core.SafeGet(mpvm, "InventoryVM")
                if Core.IsValidObj(invVM) then
                    local objInfo = Core.SafeGet(invVM, "HeldObjectiveInfo")
                    if Core.IsValidObj(objInfo) then
                        local itemName = Core.Trim(Core.ToLuaString(Core.SafeGet(objInfo, "ItemName")))
                        local itemDef = Core.SafeGet(objInfo, "ItemDefinition")
                        if #itemName > 0 or Core.IsValidObj(itemDef) then
                            SetCarrierIfHigher(carriers, psAddr, 4, (#itemName > 0) and itemName or "Objective")
                        end
                    end

                    local wsVM = Core.SafeGet(invVM, "WeaponSwitcherVM")
                    if Core.IsValidObj(wsVM) then
                        for _, prop in ipairs({ "EquippedWeaponVM", "ActiveWeaponVM", "CurrentWeaponVM", "PrimaryWeaponVM" }) do
                            local wvm = Core.SafeGet(wsVM, prop)
                            if Core.IsValidObj(wvm) then
                                local rarityTag = Core.SafeGet(wvm, "WeaponRarity")
                                local rarityName = rarityTag and Core.ToLuaString(Core.SafeGet(rarityTag, "TagName")):lower() or ""
                                local infoVM = Core.SafeGet(wvm, "ItemInfoVM")
                                local wName = Core.IsValidObj(infoVM) and Core.Trim(Core.ToLuaString(Core.SafeGet(infoVM, "ItemName"))) or ""
                                local pwLabel = MatchPowerWeapon(wName)
                                if pwLabel or rarityName:find("power", 1, true) or rarityName:find("mythic", 1, true) or rarityName:find("legendary", 1, true) then
                                    SetCarrierIfHigher(carriers, psAddr, 2, (#wName > 0) and wName or (pwLabel or "Power Weapon"))
                                    break
                                end
                            end
                        end
                    end
                end
            end
        end
    end

    -- 4) Direct O(1) Character.Children inspection across ALL living players
    --    (detects held Splitball/Bomb AND equipped Power Weapons even with HUD hidden!)
    local livingLocations = {}
    for _, entry in ipairs(ctx.state.active_players or {}) do
        local pawn = entry.pawn
        if not Core.IsValidObj(pawn) and Core.IsValidObj(entry.ps) then
            pawn = ctx.Slots.ResolvePawnForPS(Core, entry.ps)
            if ctx.Slots.IsCharacterPawn(Core, pawn) then
                entry.pawn = pawn
                entry.pawn_addr = Core.GetAddressKey(pawn)
            else
                pawn = nil
            end
        end

        if Core.IsValidObj(pawn) and ctx.Slots.IsPawnAlive(Core, entry.ps, pawn) then
            local children = Core.SafeGet(pawn, "Children")
            if children then
                for _, child in ipairs(Core.SnapshotTArray(children)) do
                    if Core.IsValidObj(child) then
                        local hidden = Core.SafeGet(child, "bHidden")
                        if hidden ~= true and hidden ~= 1 then
                            local fullName = Core.GetObjFullName(child)
                            local objLabel, objPrio = MatchObjectiveActor(fullName)
                            if objLabel then
                                SetCarrierIfHigher(carriers, entry.ps_addr, objPrio, objLabel)
                            else
                                local pwLabel = MatchPowerWeapon(fullName)
                                if pwLabel then
                                    SetCarrierIfHigher(carriers, entry.ps_addr, 2, pwLabel)
                                end
                            end
                        end
                    end
                end
            end

            if #objectiveSpots > 0 then
                local px, py, pz = GetPawnLocation(Core, pawn)
                if px then
                    livingLocations[#livingLocations + 1] = {
                        ps_addr = entry.ps_addr,
                        x = px, y = py, z = pz,
                    }
                end
            end
        end
    end

    -- 5) Match living players inside (or closest to) active Capture Points / Loose Splitball / Planted Bomb
    for _, spot in ipairs(objectiveSpots) do
        local bestAddr = nil
        local bestDistSq = math.huge
        for _, lp in ipairs(livingLocations) do
            local dx = lp.x - spot.x
            local dy = lp.y - spot.y
            local dz = lp.z - spot.z
            local dSq = dx * dx + dy * dy + dz * dz
            if dSq <= spot.radiusSq then
                SetCarrierIfHigher(carriers, lp.ps_addr, spot.contested and 3 or 3, spot.label)
            end
            if dSq < bestDistSq then
                bestDistSq = dSq
                bestAddr = lp.ps_addr
            end
        end
        if bestAddr then
            SetCarrierIfHigher(carriers, bestAddr, 1, "Near " .. spot.label)
        end
    end

    local d = EnsureDirectorState(ctx)
    d.objective_carriers = carriers
    d.objective_spots_count = #objectiveSpots
    return carriers
end

--------------------------------------------------------------------------------
-- 2. Combat Telemetry, Kill/Streak Tracking & Auto-Director 2.0 Tick
--------------------------------------------------------------------------------

EnsureDirectorState = function(ctx)
    if not ctx.state.director then
        ctx.state.director = {
            stats_by_ps = {},           -- psAddr -> { kills, deaths, assists, score, damage, ka, streak, was_dead, last_killer_ps }
            last_killer_by_victim = {}, -- victimPsAddr -> killerPsAddr
            most_recent_killer_ps = "",
            most_recent_killer_name = "",
            objective_carriers = {},
            last_obj_cycle_idx = 0,
            last_freecam_loc = nil,
            last_freecam_rot = nil,
            last_stats_sync_clock = 0.0,
            current_hold_since = 0.0,
        }
    end
    return ctx.state.director
end

function Director.ResetMatchState(ctx)
    ctx.state.director = {
        stats_by_ps = {},
        last_killer_by_victim = {},
        most_recent_killer_ps = "",
        most_recent_killer_name = "",
        objective_carriers = {},
        last_obj_cycle_idx = 0,
        last_freecam_loc = nil,
        last_freecam_rot = nil,
        last_stats_sync_clock = 0.0,
        current_hold_since = os.clock(),
    }
    ctx.state.combat_samples = {}
end

function Director.GetPlayerStats(ctx, psAddr)
    local d = EnsureDirectorState(ctx)
    return d.stats_by_ps[psAddr] or {
        kills = 0,
        deaths = 0,
        assists = 0,
        score = 0,
        damage = 0,
        streak = 0,
    }
end

function Director.NotifyManualAction(ctx)
    local now = os.clock()
    ctx.state.last_manual_input_clock = now
    local d = EnsureDirectorState(ctx)
    d.current_hold_since = now
end

function Director.Toggle(ctx)
    ctx.state.autodirector_enabled = not ctx.state.autodirector_enabled
    local d = EnsureDirectorState(ctx)
    if ctx.state.autodirector_enabled then
        ctx.state.combat_samples = {}
        d.current_hold_since = os.clock()
        ctx.Feedback("Auto-Director 2.0: ON")
    else
        ctx.Feedback("Auto-Director 2.0: OFF")
    end
    return ctx.state.autodirector_enabled
end

--- Detects manual Free-Cam movement so Auto-Director automatically yields to the observer.
local function CheckFreeCamMovementPause(ctx, pc)
    local Core = ctx.Core
    local d = EnsureDirectorState(ctx)
    if not ctx.Camera.IsInNativeFreeCam(ctx) then
        d.last_freecam_loc = nil
        d.last_freecam_rot = nil
        return false
    end

    local sp = Core.SafeGet(pc, "SpectatorPawn")
    if not Core.IsValidObj(sp) then return false end
    local okL, locObj = Core.SafeCall(sp, "K2_GetActorLocation")
    local x, y, z = ReadVec3(okL and locObj or nil)
    if not x then return false end

    local moved = false
    if d.last_freecam_loc then
        local dx = x - d.last_freecam_loc.x
        local dy = y - d.last_freecam_loc.y
        local dz = z - d.last_freecam_loc.z
        if (dx * dx + dy * dy + dz * dz) > 25.0 then
            moved = true
        end
    end
    d.last_freecam_loc = { x = x, y = y, z = z }

    if moved then
        ctx.state.last_manual_input_clock = os.clock()
    end
    return moved
end

--- Runs every `fast_tick_ms` (200ms) while actively spectating:
---   1) Updates K/D/A, killstreaks, and killer tracking (used by Killer-Cam & Telemetry)
---   2) Updates Objective/Power-Weapon carrier map (used by Objective-Cam & Auto-Director)
---   3) Runs Auto-Director 2.0 weighted scoring + switching when enabled & not paused
function Director.FastTick(ctx)
    local Core = ctx.Core
    if not ctx.state.is_spectating then return end

    local pc = ctx.GetLocalPC()
    if not Core.IsValidObj(pc) then return end

    local d = EnsureDirectorState(ctx)
    local now = os.clock()
    local active = ctx.state.active_players or {}

    -- 1) Update Kill/Death/Streak tracking & ReplicatedStats (periodic every 1.0s)
    local doStatsSync = ((now - (d.last_stats_sync_clock or 0)) >= 1.0)
    if doStatsSync then
        d.last_stats_sync_clock = now
        Director.CollectObjectiveCarriers(ctx)
    end

    local pawnPositions = {} -- psAddr -> { x, y, z, team_raw, entry }

    for _, entry in ipairs(active) do
        if Core.IsValidObj(entry.ps) then
            local pawn = entry.pawn
            if not Core.IsValidObj(pawn) then
                pawn = ctx.Slots.ResolvePawnForPS(Core, entry.ps)
                if ctx.Slots.IsCharacterPawn(Core, pawn) then
                    entry.pawn = pawn
                    entry.pawn_addr = Core.GetAddressKey(pawn)
                else
                    pawn = nil
                end
            end

            local st = d.stats_by_ps[entry.ps_addr]
            if not st then
                st = { kills = 0, deaths = 0, assists = 0, score = 0, damage = 0, ka = 0, streak = 0, was_dead = false }
                d.stats_by_ps[entry.ps_addr] = st
            end

            local hp, maxHp, shield = ctx.Slots.ReadHealthNumbers(Core, entry.ps, pawn)
            local isDeadNow = (not Core.IsValidObj(pawn))
                or IsPawnDeadByDeathInfo(Core, pawn)
                or (type(hp) == "number" and hp <= 0.01)

            if isDeadNow and not st.was_dead then
                st.deaths = st.deaths + 1
                st.streak = 0
                local killerPS = ResolveKillerForDeadPawn(Core, pawn, entry.ps)
                if Core.IsValidObj(killerPS) then
                    local kAddr = Core.GetAddressKey(killerPS)
                    d.last_killer_by_victim[entry.ps_addr] = kAddr
                    d.most_recent_killer_ps = kAddr
                    local kEntry = (ctx.state.players_by_addr or {})[kAddr]
                    d.most_recent_killer_name = kEntry and kEntry.base_name or Core.GetPlayerNameSafe(killerPS)

                    local kSt = d.stats_by_ps[kAddr]
                    if not kSt then
                        kSt = { kills = 0, deaths = 0, assists = 0, score = 0, damage = 0, ka = 0, streak = 0, was_dead = false }
                        d.stats_by_ps[kAddr] = kSt
                    end
                    kSt.kills = kSt.kills + 1
                    kSt.streak = kSt.streak + 1
                end
            end
            st.was_dead = isDeadNow
            entry.is_alive = not isDeadNow
            entry.hp = hp
            entry.max_hp = maxHp
            entry.shield = shield

            if doStatsSync then
                local sc, dmg, ka = ReadReplicatedPlayerStats(Core, entry.ps)
                if sc then st.score = math.max(st.score, sc) end
                if dmg then st.damage = math.max(st.damage, dmg) end
                if ka then
                    st.ka = math.max(st.ka, ka)
                    st.assists = math.max(0, math.floor(st.ka - st.kills))
                end
            end

            if not isDeadNow and Core.IsValidObj(pawn) then
                local okL, locObj = Core.SafeCall(pawn, "K2_GetActorLocation")
                local x, y, z = ReadVec3(okL and locObj or nil)
                if x then
                    pawnPositions[entry.ps_addr] = { x = x, y = y, z = z, team_raw = entry.team_raw }
                end
            end
        end
    end

    -- 2) Pause Auto-Director when observer is in Free-Cam (or moved Free-Cam)
    CheckFreeCamMovementPause(ctx, pc)
    if not ctx.state.autodirector_enabled or ctx.Camera.IsInNativeFreeCam(ctx) then
        return
    end

    -- 3) Weighted Action Scoring (Damage dealt/taken + Enemy proximity + Objective/Power-Weapon + Killstreak)
    local proxRange = math.max(400.0, tonumber(ctx.config.autodirector_proximity_range) or 1800.0)
    local proxRangeSq = proxRange * proxRange
    local carriers = d.objective_carriers or {}
    local samples = ctx.state.combat_samples

    local bestEntry = nil
    local bestScore = 0.0
    local currentEntryAlive = false
    local currentEntryScore = 0.0

    for _, entry in ipairs(active) do
        if Core.IsValidObj(entry.ps) then
            local pawn = entry.pawn
            local hp = entry.hp
            local shield = entry.shield or 0.0
            local totalHP = (type(hp) == "number" and hp or 0.0) + (type(shield) == "number" and shield or 0.0)
            local alive = (entry.is_alive == true) and Core.IsValidObj(pawn)

            local outgoingDmg = 0.0
            local combatAttr = Core.SafeGet(entry.ps, "CombatAttributeSet")
            if Core.IsValidObj(combatAttr) then
                local od = ReadAttrField(Core, combatAttr, "OutgoingDamage")
                if type(od) == "number" then outgoingDmg = od end
            end

            local st = d.stats_by_ps[entry.ps_addr]
            local scoreVal = (st and st.score) or (tonumber(Core.SafeGet(entry.ps, "Score")) or 0.0)
            local streak = st and st.streak or 0

            local prev = samples[entry.ps_addr]
            local heat = (prev and prev.heat or 0.0) * 0.78

            if prev and alive then
                local dmgTaken = prev.total_hp - totalHP
                if dmgTaken > 1.0 then
                    heat = heat + dmgTaken * 2.4
                end
                local dmgDealt = outgoingDmg - prev.outgoing
                if dmgDealt > 0.5 then
                    heat = heat + dmgDealt * 3.2
                end
                local scoreDelta = scoreVal - prev.score
                if scoreDelta > 0.0 then
                    heat = heat + 85.0
                end
            end

            if alive then
                -- Killstreak bonus
                if streak >= 2 then
                    heat = heat + math.min(streak, 5) * 12.0
                end

                -- Objective / Splitball / Bomb / Zone / Power-Weapon carrier bonus
                local cInfo = carriers[entry.ps_addr]
                if cInfo then
                    if cInfo.priority >= 4 then
                        heat = heat + 42.0
                    elseif cInfo.priority == 3 then
                        heat = heat + 32.0
                    elseif cInfo.priority == 2 then
                        heat = heat + 20.0
                    else
                        heat = heat + 10.0
                    end
                end

                -- Close enemy proximity bonus (O(N^2) on <=24 players = trivial <0.02ms)
                local myPos = pawnPositions[entry.ps_addr]
                if myPos then
                    local minDistSq = proxRangeSq
                    for otherAddr, otherPos in pairs(pawnPositions) do
                        if otherAddr ~= entry.ps_addr
                            and (myPos.team_raw < 0 or otherPos.team_raw ~= myPos.team_raw)
                        then
                            local dx = myPos.x - otherPos.x
                            local dy = myPos.y - otherPos.y
                            local dz = myPos.z - otherPos.z
                            local dSq = dx * dx + dy * dy + dz * dz
                            if dSq < minDistSq then
                                minDistSq = dSq
                            end
                        end
                    end
                    if minDistSq < proxRangeSq then
                        local closeness = 1.0 - (math.sqrt(minDistSq) / proxRange)
                        heat = heat + closeness * 28.0
                    end
                end

                -- High-mobility bonus (sliding / dashing / wallrunning)
                if Core.SafeGet(pawn, "bIsSliding") == true or Core.SafeGet(pawn, "bIsSliding") == 1
                    or Core.SafeGet(pawn, "bIsWallRunning") == true or Core.SafeGet(pawn, "bIsWallRunning") == 1
                    or Core.SafeGet(pawn, "bIsDashing") == true or Core.SafeGet(pawn, "bIsDashing") == 1
                then
                    heat = heat + 5.0
                end
            else
                heat = 0.0
            end

            samples[entry.ps_addr] = {
                total_hp = totalHP,
                outgoing = outgoingDmg,
                score = scoreVal,
                heat = heat,
            }

            local isCurrent = (entry.ps_addr == ctx.state.locked_ps_addr)
            if isCurrent then
                currentEntryAlive = alive
                currentEntryScore = heat
            end

            if alive and heat > bestScore then
                bestScore = heat
                bestEntry = entry
            end
        end
    end

    if not currentEntryAlive then
        if not ctx.state.dead_target_since then ctx.state.dead_target_since = now end
    else
        ctx.state.dead_target_since = nil
    end

    local manualPauseSec = tonumber(ctx.config.autodirector_manual_pause_seconds)
        or tonumber(ctx.config.autodirector_idle_seconds) or 6.0
    local minHoldSec = tonumber(ctx.config.autodirector_min_hold_seconds)
        or tonumber(ctx.config.autodirector_switch_cooldown_seconds) or 4.5
    local deathLingerSec = tonumber(ctx.config.autodirector_death_linger_seconds) or 1.5

    if (now - (ctx.state.last_manual_input_clock or 0)) < manualPauseSec then return end

    -- Post-kill death-hold: wait `deathLingerSec` (1.5s) before cutting away from a dead player
    if not currentEntryAlive and ctx.state.dead_target_since and (now - ctx.state.dead_target_since) >= deathLingerSec then
        local fallback = bestEntry
        if not fallback then
            for _, cand in ipairs(ctx.Slots.GetOrderedSlots(ctx)) do
                if cand and Core.IsValidObj(cand.pawn) and cand.is_alive then
                    fallback = cand
                    break
                end
            end
        end
        if fallback and fallback.ps_addr ~= ctx.state.locked_ps_addr then
            d.current_hold_since = now
            ctx.Camera.SwitchToEntry(ctx, fallback, false, "[Auto]")
        end
        return
    end

    -- Enforce minimum hold duration (default 4.5s) while current player is alive
    local holdAnchor = math.max(ctx.state.last_auto_switch_clock or 0, d.current_hold_since or 0)
    if (now - holdAnchor) < minHoldSec then return end

    if bestEntry
        and bestEntry.ps_addr ~= ctx.state.locked_ps_addr
        and bestScore >= 24.0
        and bestScore > (currentEntryScore * 1.45 + 14.0)
    then
        d.current_hold_since = now
        ctx.Camera.SwitchToEntry(ctx, bestEntry, false, "[Auto]")
    end
end

--------------------------------------------------------------------------------
-- 3. Killer-Cam (`K`) & Objective-Cam (`O`)
--------------------------------------------------------------------------------

--- Resolves the killer of the currently watched player (or most recent killer in the match)
--- using 3 O(1) sources: DeathInfo tracker -> SpectatorVM.KillerPlayerVM -> KillFeed list.
function Director.JumpToKiller(ctx)
    local Core = ctx.Core
    local d = EnsureDirectorState(ctx)
    ctx.Slots.Refresh(ctx)

    local targetAddr = nil
    local watchedAddr = ctx.state.locked_ps_addr or ""

    -- 1) Direct killer of currently watched player
    if #watchedAddr > 0 and d.last_killer_by_victim[watchedAddr] then
        targetAddr = d.last_killer_by_victim[watchedAddr]
    end

    -- 2) Native UPortalWarsUISpectatorViewModel.KillerPlayerVM
    if not targetAddr then
        local uiCache = ctx.Slots.CollectSceneWidgetsO1(ctx, false)
        if uiCache and Core.IsValidObj(uiCache.spectator_vm) then
            local killerVM = Core.SafeGet(uiCache.spectator_vm, "KillerPlayerVM")
            if Core.IsValidObj(killerVM) then
                local kps = Core.SafeGet(killerVM, "InternalPlayerState")
                if Core.IsValidObj(kps) then
                    targetAddr = Core.GetAddressKey(kps)
                end
            end
        end
    end

    -- 3) Most recent killer tracked in match
    if not targetAddr and type(d.most_recent_killer_ps) == "string" and #d.most_recent_killer_ps > 0 then
        targetAddr = d.most_recent_killer_ps
    end

    -- 4) Fallback: latest entry in GameKillFeedEntries UListView
    if not targetAddr then
        local uiCache = ctx.Slots.CollectSceneWidgetsO1(ctx, false)
        if uiCache and Core.IsValidObj(uiCache.killfeed_list) then
            local okItems, listItems = Core.SafeCall(uiCache.killfeed_list, "GetListItems")
            if okItems and listItems then
                local snap = Core.SnapshotTArray(listItems)
                for i = #snap, 1, -1 do
                    local item = snap[i]
                    if Core.IsValidObj(item) then
                        local kps = Core.SafeGet(item, "CachedKillerPS")
                        if not Core.IsValidObj(kps) then
                            local kvm = Core.SafeGet(item, "KillerVM")
                            if Core.IsValidObj(kvm) then kps = Core.SafeGet(kvm, "InternalPlayerState") end
                        end
                        if Core.IsValidObj(kps) then
                            targetAddr = Core.GetAddressKey(kps)
                            break
                        end
                    end
                end
            end
        end
    end

    if not targetAddr then
        ctx.Feedback("Killer-Cam: no recent killer recorded yet.")
        return false
    end

    local entry = (ctx.state.players_by_addr or {})[targetAddr]
    if not entry then
        ctx.Feedback("Killer-Cam: killer is no longer an active player.")
        return false
    end

    return ctx.Camera.SwitchToEntry(ctx, entry, true, "[Killer]")
end

--- Jumps to an active Objective / Splitball / Bomb / Zone / Power-Weapon carrier (cycles if multiple).
function Director.JumpToObjective(ctx)
    EnsureDirectorState(ctx)
    ctx.Slots.Refresh(ctx)

    -- Force one fresh O(1) SceneManager refresh on press if no objective/capture VMs were cached yet
    local uiCache = ctx.state.ui_cache
    local hasObjVMs = uiCache and (
        next(uiCache.objective_indicator_vms or {}) ~= nil
        or next(uiCache.capture_point_vms or {}) ~= nil
        or ctx.Core.IsValidObj(uiCache.capture_point_container_vm)
    )
    if not hasObjVMs then
        ctx.Slots.CollectSceneWidgetsO1(ctx, true)
    end

    local carriers = Director.CollectObjectiveCarriers(ctx)

    local list = {}
    for psAddr, info in pairs(carriers) do
        local entry = (ctx.state.players_by_addr or {})[psAddr]
        if entry and entry.is_alive then
            list[#list + 1] = { entry = entry, priority = info.priority or 1, label = info.label or "Objective" }
        end
    end

    if #list == 0 then
        ctx.Feedback("Objective-Cam: no active objective, zone fighter, or power-weapon carrier right now.")
        return false
    end

    table.sort(list, function(a, b)
        if a.priority ~= b.priority then return a.priority > b.priority end
        return (a.entry.slot or 999) < (b.entry.slot or 999)
    end)

    -- Only cycle among the highest priority tier (e.g. if Splitball carriers exist, cycle between them first!)
    local topPrio = list[1].priority
    local topList = {}
    for _, item in ipairs(list) do
        if item.priority == topPrio then
            topList[#topList + 1] = item
        end
    end

    local pickIdx = 1
    for i, item in ipairs(topList) do
        if item.entry.ps_addr == ctx.state.locked_ps_addr then
            pickIdx = (i % #topList) + 1
            break
        end
    end

    local chosen = topList[pickIdx]
    return ctx.Camera.SwitchToEntry(ctx, chosen.entry, true, "[" .. chosen.label .. "]")
end

function Director.BuildInspectSummary(ctx)
    local d = EnsureDirectorState(ctx)
    local now = os.clock()
    local manualPauseSec = tonumber(ctx.config.autodirector_manual_pause_seconds)
        or tonumber(ctx.config.autodirector_idle_seconds) or 6.0
    local minHoldSec = tonumber(ctx.config.autodirector_min_hold_seconds)
        or tonumber(ctx.config.autodirector_switch_cooldown_seconds) or 4.5
    local pausedFor = math.max(0.0, manualPauseSec - (now - (ctx.state.last_manual_input_clock or 0)))
    local holdAnchor = math.max(ctx.state.last_auto_switch_clock or 0, d.current_hold_since or 0)
    local holdRem = math.max(0.0, minHoldSec - (now - holdAnchor))

    local activeCarriers = {}
    for psAddr, info in pairs(d.objective_carriers or {}) do
        local e = (ctx.state.players_by_addr or {})[psAddr]
        if e then
            activeCarriers[#activeCarriers + 1] = string.format("[%s] %s (%s)", e.slot_label, e.base_name, info.label)
        end
    end

    return {
        enabled = ctx.state.autodirector_enabled == true,
        paused_remaining_sec = math.floor(pausedFor * 10 + 0.5) / 10,
        hold_remaining_sec = math.floor(holdRem * 10 + 0.5) / 10,
        last_killer_name = d.most_recent_killer_name or "",
        objective_spots_count = d.objective_spots_count or 0,
        active_objective_carriers = activeCarriers,
    }
end

return Director
