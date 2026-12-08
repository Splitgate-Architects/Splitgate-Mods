-- ============================================================================
-- LobbyHost Module 6: spawner.lua — Runtime Prop & Physics Spawner
-- Commands: /spawn, /spawnlist (/spawns), /undospawn (/undo),
--           /clearspawns (/clearprops)
--
-- Features:
--   - 100% Host-Only & Standalone (uses only ctx.Core / sg2_core.lua + json.lua).
--   - Zero Tick Polling (0.000 ms tick overhead — purely command-driven).
--   - O(1) Asset & Class Loading via StaticFindObject + LoadAsset with
--     session caching cleared on Reload and OnTransition.
--   - UE 5.5.4 Deferred Spawn + Iris/Push-Model UFunction setup via
--     Core.SafeCall (SetReplicates, SetReplicateMovement, comp:SetIsReplicated,
--     SetMobility(2), SetStaticMesh, Chaos physics & Kickable impulses).
--   - Strict OnTransition cleanup (K2_DestroyActor + cache/table wipe + GC).
-- ============================================================================

local Spawner = {}

local DEFAULT_SPAWNER_CFG = {
    enabled = true,
    max_spawned_objects = 30,
    allow_raw_mesh_paths = false,
    default_forward_offset = 220.0,
    default_height_offset = 65.0,
    min_scale = 0.25,
    max_scale = 5.0,
    spawn_cooldown_sec = 0.5,
    auto_clear_on_transition = true,
    public_announce_spawns = false,
    default_physics_actor_class = "movable_sma",
    default_static_actor_class = "movable_sma",
}

local DEFAULT_ACTOR_CLASSES = {
    kickable = "/Game/Blueprints/BP_KickableStaticMesh.BP_KickableStaticMesh_C",
    movable_sma = "/Game/Creative/Asset_Library/Building/MER_Props/Misc/Blueprints/BP_SMMERBasketballMeridian01.BP_SMMERBasketballMeridian01_C",
    static_mesh_actor = "/Script/Engine.StaticMeshActor",
}

local DEFAULT_PRESETS_DATA = {
    version = 1,
    actor_classes = DEFAULT_ACTOR_CLASSES,
    presets = {
        beachball = {
            label = "Oasis Beachball",
            mesh = "/MAP_Oasis/Environments/OASIS/Meshes/Blockout/PROPS_BLK/SM_beach_ball.SM_beach_ball",
            actor_class = "movable_sma",
            scale = 1.2,
            simulate_physics = true,
            collision_profile = "PhysicsActor",
            mass_kg = 7.5,
            linear_damping = 0.01,
            angular_damping = 0.01,
            max_angular_velocity = 500.0,
            overlap_impulse = 350.0,
            weapon_impulse = 800.0,
            forward_offset = 220.0,
            height_offset = 75.0,
        },
        basketball = {
            label = "Meridian Basketball",
            mesh = "/Game/Creative/Asset_Library/Building/MER_Props/Misc/SM_MER_Basketball_Meridian_01.SM_MER_Basketball_Meridian_01",
            actor_class = "movable_sma",
            scale = 1.5,
            simulate_physics = true,
            collision_profile = "PhysicsActor",
            mass_kg = 3.0,
            linear_damping = 0.05,
            angular_damping = 0.05,
            max_angular_velocity = 650.0,
            overlap_impulse = 300.0,
            weapon_impulse = 700.0,
            forward_offset = 200.0,
            height_offset = 65.0,
        },
        basketball_ssl = {
            label = "SSL Basketball",
            mesh = "/Game/Creative/Asset_Library/Building/MER_Props/Misc/SM_MER_Basketball_SSL_01.SM_MER_Basketball_SSL_01",
            actor_class = "movable_sma",
            scale = 1.5,
            simulate_physics = true,
            collision_profile = "PhysicsActor",
            mass_kg = 3.0,
            linear_damping = 0.05,
            angular_damping = 0.05,
            max_angular_velocity = 650.0,
            overlap_impulse = 300.0,
            weapon_impulse = 700.0,
            forward_offset = 200.0,
            height_offset = 65.0,
        },
        splitball = {
            label = "Splitball Prop",
            mesh = "/Game/Factions/Aeros/Props/SM_AER_Prop_Splitball_01/SM_AER_Prop_Splitball_01.SM_AER_Prop_Splitball_01",
            actor_class = "movable_sma",
            scale = 1.25,
            simulate_physics = true,
            collision_profile = "PhysicsActor",
            mass_kg = 5.0,
            linear_damping = 0.02,
            angular_damping = 0.02,
            max_angular_velocity = 600.0,
            overlap_impulse = 320.0,
            weapon_impulse = 750.0,
            forward_offset = 200.0,
            height_offset = 65.0,
        },
        barrel = {
            label = "Wooden Barrel",
            mesh = "/Game/Creative/Asset_Library/Building/Misc_Props/Wild_West/SM_SBK_CBWY_Prop_Barrel_01.SM_SBK_CBWY_Prop_Barrel_01",
            actor_class = "movable_sma",
            scale = 1.0,
            simulate_physics = true,
            collision_profile = "PhysicsActor",
            mass_kg = 35.0,
            linear_damping = 0.15,
            angular_damping = 0.2,
            max_angular_velocity = 360.0,
            overlap_impulse = 180.0,
            weapon_impulse = 450.0,
            forward_offset = 240.0,
            height_offset = 65.0,
        },
        canister = {
            label = "Sci-Fi Canister",
            mesh = "/Game/Creative/Asset_Library/Building/SBK_Props/Misc/SM_SBK_Prop_ExplosiveCanister_01.SM_SBK_Prop_ExplosiveCanister_01",
            actor_class = "movable_sma",
            scale = 1.0,
            simulate_physics = true,
            collision_profile = "PhysicsActor",
            mass_kg = 25.0,
            linear_damping = 0.15,
            angular_damping = 0.2,
            max_angular_velocity = 400.0,
            overlap_impulse = 200.0,
            weapon_impulse = 500.0,
            forward_offset = 230.0,
            height_offset = 70.0,
        },
        crate = {
            label = "Wooden Crate",
            mesh = "/Game/Creative/Asset_Library/Building/Misc_Props/Wild_West/SM_SBK_CBWY_Prop_WoodenCrate_02.SM_SBK_CBWY_Prop_WoodenCrate_02",
            actor_class = "movable_sma",
            scale = 1.0,
            simulate_physics = true,
            collision_profile = "PhysicsActor",
            mass_kg = 20.0,
            linear_damping = 0.2,
            angular_damping = 0.25,
            max_angular_velocity = 300.0,
            overlap_impulse = 180.0,
            weapon_impulse = 400.0,
            forward_offset = 230.0,
            height_offset = 60.0,
        },
        supplycrate = {
            label = "Supply Crate",
            mesh = "/Game/Creative/Asset_Library/Building/SBK_Props/Misc/SM_SBK_Prop_Supply_Crate_01.SM_SBK_Prop_Supply_Crate_01",
            actor_class = "movable_sma",
            scale = 1.0,
            simulate_physics = true,
            collision_profile = "PhysicsActor",
            mass_kg = 25.0,
            linear_damping = 0.2,
            angular_damping = 0.25,
            max_angular_velocity = 300.0,
            overlap_impulse = 160.0,
            weapon_impulse = 380.0,
            forward_offset = 230.0,
            height_offset = 60.0,
        },
        target = {
            label = "Target Dummy",
            mesh = "/Game/Creative/Asset_Library/Building/AER_Props/Misc/SM_AER_Prop_TargetDummy_01.SM_AER_Prop_TargetDummy_01",
            actor_class = "movable_sma",
            scale = 1.0,
            simulate_physics = true,
            collision_profile = "PhysicsActor",
            mass_kg = 18.0,
            linear_damping = 0.2,
            angular_damping = 0.3,
            max_angular_velocity = 360.0,
            overlap_impulse = 200.0,
            weapon_impulse = 550.0,
            forward_offset = 250.0,
            height_offset = 95.0,
        },
        cone = {
            label = "Safety Cone",
            mesh = "/Game/SSL/Props/SM_Cones/SM_SSL_Safety_Cone_01.SM_SSL_Safety_Cone_01",
            actor_class = "movable_sma",
            scale = 1.5,
            simulate_physics = true,
            collision_profile = "PhysicsActor",
            mass_kg = 2.5,
            linear_damping = 0.1,
            angular_damping = 0.15,
            max_angular_velocity = 600.0,
            overlap_impulse = 280.0,
            weapon_impulse = 600.0,
            forward_offset = 190.0,
            height_offset = 55.0,
        },
        tire = {
            label = "Rubber Tire",
            mesh = "/Game/Factions/Sabrask/Props/SM_SBK_Prop_Tires_01/SM_SBK_Prop_Tires_01.SM_SBK_Prop_Tires_01",
            actor_class = "movable_sma",
            scale = 1.0,
            simulate_physics = true,
            collision_profile = "PhysicsActor",
            mass_kg = 15.0,
            linear_damping = 0.05,
            angular_damping = 0.05,
            max_angular_velocity = 500.0,
            overlap_impulse = 250.0,
            weapon_impulse = 550.0,
            forward_offset = 230.0,
            height_offset = 70.0,
        },
        ramp = {
            label = "Arena Ramp 2x1 (Static)",
            mesh = "/Game/Creative/Asset_Library/SSL/Ramps/SM_SSL_Creative_Ramp_2x1_A.SM_SSL_Creative_Ramp_2x1_A",
            actor_class = "movable_sma",
            scale = 1.0,
            simulate_physics = false,
            collision_profile = "BlockAll",
            forward_offset = 340.0,
            height_offset = 10.0,
        },
        bigcrate = {
            label = "Large Cover Crate (Static)",
            mesh = "/Game/Creative/Asset_Library/Building/AER_Props/Misc/SM_AER_Prop_Crates_01.SM_AER_Prop_Crates_01",
            actor_class = "movable_sma",
            scale = 1.0,
            simulate_physics = false,
            collision_profile = "BlockAll",
            forward_offset = 300.0,
            height_offset = 105.0,
        },
    },
}

local State = {
    cfg = {},
    presets_data = {},
    spawned = {},
    asset_cache = {},
    class_cache = {},
    fname_cache = {},
    cooldowns = {},
    next_id = 0,
}

local MOBILITY_NAMES = {
    [0] = "Static",
    [1] = "Stationary",
    [2] = "Movable",
}

--------------------------------------------------------------------------------
-- 1. Low-Level Safe Helpers & Config Normalization
--------------------------------------------------------------------------------

local function _readStructField(obj, field)
    return obj[field]
end

local function SafeReadStructField(obj, field)
    if obj == nil then return nil end
    local ok, val = pcall(_readStructField, obj, field)
    if ok then return val end
    return nil
end

local function MakeFName(str)
    local key = tostring(str or "")
    local cached = State.fname_cache[key]
    if cached ~= nil then return cached end
    local ok, fn = pcall(FName, key)
    if ok and fn ~= nil then
        State.fname_cache[key] = fn
        return fn
    end
    return key
end

local function CountKeys(tbl)
    local n = 0
    for _ in pairs(tbl or {}) do
        n = n + 1
    end
    return n
end

local function ClampNumber(val, minVal, maxVal, fallback)
    local num = tonumber(val)
    if num == nil or num ~= num or num == math.huge or num == -math.huge then
        return fallback
    end
    if num < minVal then return minVal end
    if num > maxVal then return maxVal end
    return num
end

local function GetEffectiveConfig(ctx)
    local Core = ctx.Core
    local raw = (ctx.config and ctx.config.modules and ctx.config.modules.spawner)
    local cfg = Core.DeepCopy(DEFAULT_SPAWNER_CFG)
    if type(raw) == "table" then
        for k, v in pairs(raw) do
            cfg[k] = v
        end
    elseif type(raw) == "boolean" then
        cfg.enabled = raw
    end

    cfg.enabled = (cfg.enabled ~= false)
    cfg.max_spawned_objects = math.floor(ClampNumber(cfg.max_spawned_objects, 1, 100, DEFAULT_SPAWNER_CFG.max_spawned_objects))
    cfg.allow_raw_mesh_paths = (cfg.allow_raw_mesh_paths == true)
    cfg.default_forward_offset = ClampNumber(cfg.default_forward_offset, 50.0, 1000.0, DEFAULT_SPAWNER_CFG.default_forward_offset)
    cfg.default_height_offset = ClampNumber(cfg.default_height_offset, -200.0, 500.0, DEFAULT_SPAWNER_CFG.default_height_offset)
    cfg.min_scale = ClampNumber(cfg.min_scale, 0.05, 10.0, DEFAULT_SPAWNER_CFG.min_scale)
    cfg.max_scale = ClampNumber(cfg.max_scale, cfg.min_scale, 20.0, math.max(cfg.min_scale, DEFAULT_SPAWNER_CFG.max_scale))
    cfg.spawn_cooldown_sec = math.max(0.0, tonumber(cfg.spawn_cooldown_sec) or DEFAULT_SPAWNER_CFG.spawn_cooldown_sec)
    cfg.auto_clear_on_transition = (cfg.auto_clear_on_transition ~= false)
    cfg.public_announce_spawns = (cfg.public_announce_spawns == true)
    if type(cfg.default_physics_actor_class) ~= "string" or #cfg.default_physics_actor_class == 0 then
        cfg.default_physics_actor_class = DEFAULT_SPAWNER_CFG.default_physics_actor_class
    end
    if type(cfg.default_static_actor_class) ~= "string" or #cfg.default_static_actor_class == 0 then
        cfg.default_static_actor_class = DEFAULT_SPAWNER_CFG.default_static_actor_class
    end
    return cfg
end

local function PruneInvalidSpawns(Core)
    local writeIdx = 0
    for i = 1, #State.spawned do
        local entry = State.spawned[i]
        if entry and Core.IsValidObj(entry.actor) then
            writeIdx = writeIdx + 1
            State.spawned[writeIdx] = entry
        elseif entry then
            entry.actor = nil
            entry.comp = nil
        end
    end
    for i = writeIdx + 1, #State.spawned do
        State.spawned[i] = nil
    end
    return writeIdx
end

local function ClearAssetCaches()
    State.asset_cache = {}
    State.class_cache = {}
    State.fname_cache = {}
end

local function ReplySpawnFeedback(ctx, senderCtx, msg, allowPublic)
    if allowPublic and State.cfg.public_announce_spawns == true then
        return ctx.Broadcast(msg)
    end
    return ctx.Whisper(senderCtx, msg)
end

--------------------------------------------------------------------------------
-- 2. O(1) Asset & Class Loader (StaticFindObject + LoadAsset)
--------------------------------------------------------------------------------

local function LoadUObjectAsset(Core, assetPath)
    if type(assetPath) ~= "string" or #assetPath == 0 then return nil end
    local cached = State.asset_cache[assetPath]
    if Core.IsValidObj(cached) then
        return cached
    end

    local okF, found = pcall(StaticFindObject, assetPath)
    if okF and Core.IsValidObj(found) then
        State.asset_cache[assetPath] = found
        return found
    end

    if type(LoadAsset) == "function" then
        local okL, loaded = pcall(LoadAsset, assetPath)
        if okL and Core.IsValidObj(loaded) then
            State.asset_cache[assetPath] = loaded
            return loaded
        end
        local okF2, found2 = pcall(StaticFindObject, assetPath)
        if okF2 and Core.IsValidObj(found2) then
            State.asset_cache[assetPath] = found2
            return found2
        end
    end

    return nil
end

local function LoadClassAsset(Core, classPath)
    if type(classPath) ~= "string" or #classPath == 0 then return nil end
    local cached = State.class_cache[classPath]
    if Core.IsValidObj(cached) then
        return cached
    end

    local okF, found = pcall(StaticFindObject, classPath)
    if okF and Core.IsValidObj(found) then
        State.class_cache[classPath] = found
        return found
    end

    if type(LoadAsset) == "function" then
        local okL, loaded = pcall(LoadAsset, classPath)
        if okL and Core.IsValidObj(loaded) then
            State.class_cache[classPath] = loaded
            return loaded
        end
        local okF2, found2 = pcall(StaticFindObject, classPath)
        if okF2 and Core.IsValidObj(found2) then
            State.class_cache[classPath] = found2
            return found2
        end

        -- Blueprint _C classes sometimes require loading the UBlueprint asset path first
        if classPath:sub(-2) == "_C" then
            local bpPath = classPath:gsub("_C$", "")
            pcall(LoadAsset, bpPath)
            local okF3, found3 = pcall(StaticFindObject, classPath)
            if okF3 and Core.IsValidObj(found3) then
                State.class_cache[classPath] = found3
                return found3
            end
        end
    end

    return nil
end

local function LoadMeshAsset(Core, meshPath)
    local obj = LoadUObjectAsset(Core, meshPath)
    if not Core.IsValidObj(obj) then
        return nil, "Failed to load mesh asset: " .. tostring(meshPath)
    end
    local isMesh = Core.IsA(obj, "/Script/Engine.StaticMesh")
        or (Core.GetObjFullName(obj):find("StaticMesh ", 1, true) ~= nil)
    if not isMesh then
        State.asset_cache[meshPath] = nil
        return nil, "Asset is not a UStaticMesh: " .. tostring(meshPath)
    end
    return obj, nil
end

--------------------------------------------------------------------------------
-- 3. Raw Path Validation & Mode Parsing
--------------------------------------------------------------------------------

local function ValidateRawMeshPath(rawPath)
    local path = tostring(rawPath or "")
    if #path == 0 then
        return nil, "Empty mesh path."
    end
    if path:find("%s") or path:find("..", 1, true) then
        return nil, "Invalid mesh path (whitespace and '..' are not allowed)."
    end
    if path:lower():find("/script/", 1, true) then
        return nil, "Invalid mesh path ('/Script/' paths are blocked)."
    end
    local allowedPrefix = (path:sub(1, 6) == "/Game/")
        or (path:sub(1, 5) == "/MAP_")
        or (path:sub(1, 20) == "/Engine/BasicShapes/")
    if not allowedPrefix then
        return nil, "Mesh path must start with /Game/, /MAP_, or /Engine/BasicShapes/."
    end

    local lastSlash = path:match("^.*()/")
    local tail = lastSlash and path:sub(lastSlash + 1) or path
    if #tail == 0 then
        return nil, "Mesh path must end with an asset name."
    end
    if not tail:find(".", 1, true) then
        path = path .. "." .. tail
    end
    return path, nil
end

local function NormalizeModeToken(token)
    local m = tostring(token or ""):lower()
    if m == "kickable" then
        return { actor_class = "kickable" }
    elseif m == "movable_sma" or m == "sma" then
        return { actor_class = "movable_sma" }
    elseif m == "static_mesh_actor" then
        return { actor_class = "static_mesh_actor" }
    elseif m == "static" then
        return {
            actor_class = State.cfg.default_static_actor_class or "movable_sma",
            simulate_physics = false,
            collision_profile = "BlockAll",
        }
    elseif m == "physics" or m == "phys" then
        return {
            actor_class = State.cfg.default_physics_actor_class or "kickable",
            simulate_physics = true,
            collision_profile = "PhysicsActor",
        }
    end
    return nil
end

--------------------------------------------------------------------------------
-- 4. Target Pawn & Spawn Transform Resolution
--------------------------------------------------------------------------------

local function ResolveSenderControllerAndPawn(ctx, senderCtx)
    local Core = ctx.Core
    local isHost = ctx.IsHostSender(senderCtx)
    local pc = (type(senderCtx) == "table" and Core.IsValidObj(senderCtx.pc)) and senderCtx.pc or nil
    local ps = (type(senderCtx) == "table" and Core.IsValidObj(senderCtx.ps)) and senderCtx.ps or nil

    if isHost and not Core.IsValidObj(pc) then
        pc = ctx.Engine:GetHostPlayerController(false)
    end
    if not Core.IsValidObj(pc) and Core.IsValidObj(ps) then
        local okPC, ownerPC = Core.SafeCall(ps, "GetPlayerController")
        if okPC and Core.IsValidObj(ownerPC) then
            pc = ownerPC
        else
            local okOwn, ownerObj = Core.SafeCall(ps, "GetOwner")
            if okOwn and Core.IsValidObj(ownerObj) and Core.IsA(ownerObj, "/Script/Engine.PlayerController") then
                pc = ownerObj
            end
        end
    end
    if Core.IsValidObj(pc) and not Core.IsValidObj(ps) then
        ps = Core.SafeGet(pc, "PlayerState")
    end

    local pawn = nil
    if Core.IsValidObj(pc) then
        local p = Core.SafeGet(pc, "Pawn")
        if Core.IsValidObj(p) then
            pawn = p
        else
            local okKP, kp = Core.SafeCall(pc, "K2_GetPawn")
            if okKP and Core.IsValidObj(kp) then
                pawn = kp
            end
        end
    end
    if not Core.IsValidObj(pawn) and Core.IsValidObj(ps) then
        local pp = Core.SafeGet(ps, "PawnPrivate")
        if Core.IsValidObj(pp) then
            pawn = pp
        end
    end

    return pc, pawn
end

local function ResolveSpawnTransform(ctx, senderCtx, scale, forwardOffset, heightOffset)
    local Core = ctx.Core
    local pc, pawn = ResolveSenderControllerAndPawn(ctx, senderCtx)
    if not Core.IsValidObj(pawn) then
        return nil, nil, "Cannot spawn: target player has no active pawn (wait until spawned)."
    end

    local okLoc, loc = Core.SafeCall(pawn, "K2_GetActorLocation")
    if not okLoc or loc == nil then
        return nil, nil, "Cannot read pawn location."
    end
    local locX = tonumber(SafeReadStructField(loc, "X"))
    local locY = tonumber(SafeReadStructField(loc, "Y"))
    local locZ = tonumber(SafeReadStructField(loc, "Z"))
    if not locX or not locY or not locZ then
        return nil, nil, "Invalid pawn location vector."
    end

    local rot = nil
    if Core.IsValidObj(pc) then
        local okRot, ctrlRot = Core.SafeCall(pc, "GetControlRotation")
        if okRot and ctrlRot ~= nil then
            rot = ctrlRot
        end
    end
    if rot == nil then
        local okARot, actorRot = Core.SafeCall(pawn, "K2_GetActorRotation")
        if okARot and actorRot ~= nil then
            rot = actorRot
        end
    end

    local yawDeg = tonumber(SafeReadStructField(rot, "Yaw")) or 0.0
    local yawRad = math.rad(yawDeg)
    local fwdX = math.cos(yawRad)
    local fwdY = math.sin(yawRad)

    local extraRadius = math.max(0.0, (scale - 1.0) * 60.0)
    local extraHeight = math.max(0.0, (scale - 1.0) * 40.0)

    local spawnX = locX + fwdX * (forwardOffset + extraRadius)
    local spawnY = locY + fwdY * (forwardOffset + extraRadius)
    local spawnZ = locZ + heightOffset + extraHeight

    local halfYaw = yawRad * 0.5
    local transform = {
        Rotation = {
            X = 0.0,
            Y = 0.0,
            Z = math.sin(halfYaw),
            W = math.cos(halfYaw),
        },
        Translation = {
            X = spawnX,
            Y = spawnY,
            Z = spawnZ,
        },
        Scale3D = {
            X = scale,
            Y = scale,
            Z = scale,
        },
    }
    return transform, { x = spawnX, y = spawnY, z = spawnZ }, nil
end

--------------------------------------------------------------------------------
-- 5. UE 5.5.4 Deferred-Spawn & Iris/Push-Model Pipeline
--------------------------------------------------------------------------------

local function ResolveActorClassPath(actorClassKey)
    local classes = (State.presets_data and State.presets_data.actor_classes) or DEFAULT_ACTOR_CLASSES
    return classes[actorClassKey] or DEFAULT_ACTOR_CLASSES[actorClassKey] or DEFAULT_ACTOR_CLASSES.movable_sma
end

local function SpawnProp(ctx, senderCtx, spec)
    local Core = ctx.Core
    local worldCtx = ctx.Engine:GetGameState(false)
    if not Core.IsValidObj(worldCtx) then
        worldCtx = ctx.Engine:GetWorld(false)
    end
    if not Core.IsValidObj(worldCtx) then
        return nil, "No active GameState/World found."
    end

    local gps = ctx.Engine:GetGameplayStatics()
    if not Core.IsValidObj(gps) then
        return nil, "GameplayStatics unavailable."
    end

    local actorClassKey = spec.actor_class
    local actorClassPath = ResolveActorClassPath(actorClassKey)
    local actorClass = LoadClassAsset(Core, actorClassPath)
    if not Core.IsValidObj(actorClass) and actorClassKey == "kickable" then
        ctx.Log("[Spawner] WARNING: Failed to load kickable class '" .. tostring(actorClassPath) .. "', falling back to movable_sma.")
        actorClassKey = "movable_sma"
        actorClassPath = ResolveActorClassPath(actorClassKey)
        actorClass = LoadClassAsset(Core, actorClassPath)
    end
    if not Core.IsValidObj(actorClass) then
        return nil, "Failed to load actor class: " .. tostring(actorClassPath)
    end

    local meshObj, meshErr = LoadMeshAsset(Core, spec.mesh)
    if not Core.IsValidObj(meshObj) then
        return nil, meshErr or ("Failed to load mesh: " .. tostring(spec.mesh))
    end

    local spawnTransform, posVec, posErr = ResolveSpawnTransform(
        ctx, senderCtx, spec.scale, spec.forward_offset, spec.height_offset
    )
    if not spawnTransform then
        return nil, posErr
    end

    -- 1) Deferred Spawn (UE 5.5.4 6-parameter signature; 5-arg fallback only on call error)
    local okBegin, actor = Core.SafeCall(
        gps, "BeginDeferredActorSpawnFromClass",
        worldCtx, actorClass, spawnTransform, 2, nil, 0
    )
    if not okBegin or not Core.IsValidObj(actor) then
        okBegin, actor = Core.SafeCall(
            gps, "BeginDeferredActorSpawnFromClass",
            worldCtx, actorClass, spawnTransform, 2, nil
        )
    end
    if not okBegin or not Core.IsValidObj(actor) then
        return nil, "BeginDeferredActorSpawnFromClass failed for " .. tostring(actorClassKey)
    end

    -- 2) Pre-Finish Configuration (BEFORE FinishSpawningActor for Iris & Push Model)
    local comp = Core.SafeGet(actor, "StaticMeshComponent")
    if not Core.IsValidObj(comp) then
        comp = Core.SafeGet(actor, "RootComponent")
    end

    local simPhysics = (spec.simulate_physics == true)
    if not Core.SafeSet(actor, "bReplicates", true) then
        Core.SafeCall(actor, "SetReplicates", true)
    end
    if not Core.SafeSet(actor, "bReplicateMovement", simPhysics) then
        Core.SafeCall(actor, "SetReplicateMovement", simPhysics)
    end
    Core.SafeSet(actor, "bStaticMeshReplicateMovement", simPhysics)
    if simPhysics then
        local okPrm = Core.SafeCall(actor, "SetPhysicsReplicationMode", 1)
        if not okPrm then
            Core.SafeSet(actor, "StaticMeshPhysicsReplicationMode", 0)
        end
    end
    if not Core.SafeSet(actor, "bCanBeDamaged", true) then
        Core.SafeSet(actor, "bCanBeDamaged", 1)
    end
    Core.SafeSet(actor, "NetUpdateFrequency", simPhysics and 60.0 or 10.0)
    Core.SafeSet(actor, "MinNetUpdateFrequency", simPhysics and 10.0 or 2.0)

    if Core.IsValidObj(comp) then
        Core.SafeCall(comp, "SetIsReplicated", true)
        Core.SafeCall(comp, "SetMobility", 2) -- EComponentMobility::Movable
        Core.SafeCall(comp, "SetStaticMesh", meshObj)
        Core.SafeCall(comp, "SetCollisionEnabled", 3) -- ECollisionEnabled::QueryAndPhysics

        local profileName = MakeFName(spec.collision_profile or (simPhysics and "PhysicsActor" or "BlockAll"))
        local okProf = Core.SafeCall(comp, "SetCollisionProfileName", profileName, true)
        if not okProf then
            Core.SafeCall(comp, "SetCollisionProfileName", profileName)
        end

        if simPhysics then
            Core.SafeCall(comp, "SetSimulatePhysics", true)
            Core.SafeCall(comp, "SetMassOverrideInKg", MakeFName("None"), spec.mass_kg or 7.5, true)
            Core.SafeCall(comp, "SetLinearDamping", spec.linear_damping or 0.01)
            Core.SafeCall(comp, "SetAngularDamping", spec.angular_damping or 0.01)
            Core.SafeCall(comp, "SetPhysicsMaxAngularVelocityInDegrees", spec.max_angular_velocity or 500.0, false, MakeFName("None"))

            if Core.IsA(actor, "/Script/GameFramework1047.GF1047KickableActor") then
                Core.SafeSet(actor, "DefaultOverlapImpulseStrength", spec.overlap_impulse or 250.0)
                Core.SafeSet(actor, "DefaultWeaponImpulseStrength", spec.weapon_impulse or 600.0)
                Core.SafeSet(actor, "ImpulseMaxLinearSpeed", spec.max_linear_speed or 2500.0)
            end
        else
            Core.SafeCall(comp, "SetSimulatePhysics", false)
        end
    end

    -- 3) Finish Spawning & Force Replication
    local okFin = Core.SafeCall(gps, "FinishSpawningActor", actor, spawnTransform, 0)
    if not okFin then
        Core.SafeCall(gps, "FinishSpawningActor", actor, spawnTransform)
    end

    Core.SafeCall(actor, "SetActorScale3D", { X = spec.scale, Y = spec.scale, Z = spec.scale })
    if simPhysics and Core.IsValidObj(comp) then
        Core.SafeCall(comp, "WakeRigidBody", MakeFName("None"))
    end
    Core.SafeCall(actor, "FlushNetDormancy")
    Core.SafeCall(actor, "ForceNetUpdate")

    State.next_id = State.next_id + 1
    local entry = {
        id = State.next_id,
        preset = spec.name,
        label = spec.label,
        actor_class = actorClassKey,
        actor_class_path = actorClassPath,
        mesh = spec.mesh,
        scale = spec.scale,
        simulate_physics = simPhysics,
        position = posVec,
        spawned_by = tostring((type(senderCtx) == "table" and senderCtx.name) or "Host"),
        actor = actor,
        comp = comp,
    }
    State.spawned[#State.spawned + 1] = entry

    Core.RecordEvent(ctx.mod_name, "spawner_spawn", {
        id = entry.id,
        preset = entry.preset,
        actor_class = entry.actor_class,
        scale = entry.scale,
        physics = entry.simulate_physics,
        by = entry.spawned_by,
        active = #State.spawned,
    })

    return entry, nil
end

--------------------------------------------------------------------------------
-- 6. Lifecycle Hooks (Reload, OnTransition, GetInspectData)
--------------------------------------------------------------------------------

function Spawner.Reload(ctx, reason)
    local Core = ctx.Core
    State.cfg = GetEffectiveConfig(ctx)
    State.presets_data = Core.LoadJsonConfig(ctx.mod_dir .. "spawn_presets.json", DEFAULT_PRESETS_DATA, ctx.Log)
    ClearAssetCaches()
    State.cooldowns = {}
    local active = PruneInvalidSpawns(Core)
    local presetCount = CountKeys(State.presets_data and State.presets_data.presets)
    if reason == "startup" then
        ctx.Log(string.format("[Spawner] Ready (presets=%d, max=%d).", presetCount, State.cfg.max_spawned_objects))
    end
    return string.format("presets=%d, active=%d/%d", presetCount, active, State.cfg.max_spawned_objects)
end

function Spawner.OnTransition(ctx, prevCtx, hostCtx, prevKey, worldKey)
    if prevCtx ~= "match" and (prevKey == worldKey or prevKey == "none") then
        return
    end

    local Core = ctx.Core
    local destroyedCount = 0
    if State.cfg.auto_clear_on_transition ~= false then
        for i = 1, #State.spawned do
            local entry = State.spawned[i]
            if entry and Core.IsValidObj(entry.actor) then
                if Core.SafeCall(entry.actor, "K2_DestroyActor") then
                    destroyedCount = destroyedCount + 1
                end
            end
            if entry then
                entry.actor = nil
                entry.comp = nil
            end
        end
    end

    local clearedCount = #State.spawned
    State.spawned = {}
    State.cooldowns = {}
    ClearAssetCaches()

    if clearedCount > 0 or destroyedCount > 0 then
        Core.RecordEvent(ctx.mod_name, "spawner_transition_cleanup", {
            prev_ctx = prevCtx,
            new_ctx = hostCtx,
            cleared = clearedCount,
            destroyed = destroyedCount,
        })
    end
    Core.RunLuaGC(false)
end

local function ProbeActorClassCDO(Core, classKey, classPath)
    local probe = {
        class_key = classKey,
        class_path = classPath,
        class_loaded = false,
        cdo_found = false,
        cdo_replicates = nil,
        cdo_replicate_movement = nil,
        cdo_comp_replicates = nil,
        cdo_mobility = nil,
        cdo_mobility_name = nil,
        cdo_sim_physics = nil,
        cdo_collision_profile = nil,
    }

    local cls = LoadClassAsset(Core, classPath)
    if not Core.IsValidObj(cls) then
        return probe
    end
    probe.class_loaded = true

    local cdoPath = classPath:gsub("%.([^%.]+)$", ".Default__%1")
    local okCdo, cdo = pcall(StaticFindObject, cdoPath)
    if not okCdo or not Core.IsValidObj(cdo) then
        local okDef, defObj = Core.SafeCall(cls, "GetDefaultObject")
        if okDef and Core.IsValidObj(defObj) then
            cdo = defObj
        else
            cdo = nil
        end
    end
    if not Core.IsValidObj(cdo) then
        return probe
    end
    probe.cdo_found = true

    probe.cdo_replicates = Core.SafeGet(cdo, "bReplicates")
    probe.cdo_replicate_movement = Core.SafeGet(cdo, "bReplicateMovement")

    local comp = Core.SafeGet(cdo, "StaticMeshComponent")
    if not Core.IsValidObj(comp) then
        comp = Core.SafeGet(cdo, "RootComponent")
    end
    if Core.IsValidObj(comp) then
        probe.cdo_comp_replicates = Core.SafeGet(comp, "bReplicates")
        local mob = Core.SafeGet(comp, "Mobility")
        probe.cdo_mobility = mob
        probe.cdo_mobility_name = MOBILITY_NAMES[mob] or tostring(mob)

        local body = Core.SafeGet(comp, "BodyInstance")
        local simPhys = SafeReadStructField(body, "bSimulatePhysics")
        if simPhys == nil then
            local okSim, isSim = Core.SafeCall(comp, "IsSimulatingPhysics")
            if okSim then simPhys = isSim end
        end
        probe.cdo_sim_physics = simPhys

        local prof = SafeReadStructField(body, "CollisionProfileName")
        if prof ~= nil then
            probe.cdo_collision_profile = Core.ToLuaString(prof)
        end
    end

    if Core.IsA(cdo, "/Script/GameFramework1047.GF1047KickableActor") then
        probe.default_overlap_impulse = Core.SafeGet(cdo, "DefaultOverlapImpulseStrength")
        probe.default_weapon_impulse = Core.SafeGet(cdo, "DefaultWeaponImpulseStrength")
        probe.impulse_max_linear_speed = Core.SafeGet(cdo, "ImpulseMaxLinearSpeed")
    end

    return probe
end

function Spawner.GetInspectData(ctx, mode)
    local Core = ctx.Core
    local activeCount = PruneInvalidSpawns(Core)
    local cfg = State.cfg or GetEffectiveConfig(ctx)
    local classes = (State.presets_data and State.presets_data.actor_classes) or DEFAULT_ACTOR_CLASSES

    local spawnedList = {}
    for i = 1, #State.spawned do
        local e = State.spawned[i]
        spawnedList[#spawnedList + 1] = {
            id = e.id,
            preset = e.preset,
            actor_class = e.actor_class,
            mesh = e.mesh,
            scale = e.scale,
            simulate_physics = e.simulate_physics,
            position = e.position,
            spawned_by = e.spawned_by,
            is_valid = Core.IsValidObj(e.actor),
        }
    end

    local cdoProbe = {
        kickable = ProbeActorClassCDO(Core, "kickable", classes.kickable or DEFAULT_ACTOR_CLASSES.kickable),
        movable_sma = ProbeActorClassCDO(Core, "movable_sma", classes.movable_sma or DEFAULT_ACTOR_CLASSES.movable_sma),
        static_mesh_actor = ProbeActorClassCDO(Core, "static_mesh_actor", classes.static_mesh_actor or DEFAULT_ACTOR_CLASSES.static_mesh_actor),
    }

    return {
        status = cfg.enabled and "active" or "disabled",
        config = cfg,
        presets_count = CountKeys(State.presets_data and State.presets_data.presets),
        active_count = activeCount,
        max_spawned_objects = cfg.max_spawned_objects,
        cached_assets_count = CountKeys(State.asset_cache),
        cached_classes_count = CountKeys(State.class_cache),
        spawned = spawnedList,
        cdo_probe = cdoProbe,
    }
end

--------------------------------------------------------------------------------
-- 7. Command Registration (4 Hybrid Commands via ctx.RegisterCommand)
--------------------------------------------------------------------------------

local function RequireSpawnerMatch(ctx, senderCtx, cmd)
    if not State.cfg.enabled then
        ctx.Whisper(senderCtx, "Spawner module is disabled in LobbyHost/config.json.")
        return false
    end
    if ctx.Engine:GetHostContext(false) ~= "match" then
        ctx.Whisper(senderCtx, "/" .. cmd .. " can only be used inside a running match.")
        return false
    end
    return true
end

function Spawner.Register(ctx)
    Spawner.Reload(ctx, "startup")

    ctx.RegisterCommand("spawn", function(args, senderCtx)
        if not RequireSpawnerMatch(ctx, senderCtx, "spawn") then return end
        if #args < 1 then
            ctx.Whisper(senderCtx, "Usage: /spawn <preset|mesh_path> [scale] [mode] (see /spawnlist)")
            return
        end

        local cfg = State.cfg
        local senderKey = tostring(
            (type(senderCtx) == "table" and (
                (senderCtx.eos_id and #senderCtx.eos_id > 0 and senderCtx.eos_id)
                or (senderCtx.unique_id and #senderCtx.unique_id > 0 and senderCtx.unique_id)
                or senderCtx.name
            )) or "host"
        ):lower()
        local now = os.clock()
        local lastAt = State.cooldowns[senderKey]
        if cfg.spawn_cooldown_sec > 0 and lastAt and (now - lastAt) < cfg.spawn_cooldown_sec then
            local rem = cfg.spawn_cooldown_sec - (now - lastAt)
            ctx.Whisper(senderCtx, string.format("Spawn cooldown active (wait %.1fs).", math.max(0.1, rem)))
            return
        end

        local Core = ctx.Core
        local activeCount = PruneInvalidSpawns(Core)
        if activeCount >= cfg.max_spawned_objects then
            ctx.Whisper(senderCtx, string.format("Spawn limit reached (%d/%d). Use /undospawn or /clearspawns first.", activeCount, cfg.max_spawned_objects))
            return
        end

        local rawTarget = Core.Trim(args[1])
        local targetLow = rawTarget:lower()
        local presets = (State.presets_data and State.presets_data.presets) or DEFAULT_PRESETS_DATA.presets

        local spec = nil
        if rawTarget:sub(1, 1) == "/" then
            if not ctx.IsHostSender(senderCtx) and not cfg.allow_raw_mesh_paths then
                ctx.Whisper(senderCtx, "Raw mesh paths are disabled for admins (allow_raw_mesh_paths=false). Use /spawnlist presets.")
                return
            end
            local validPath, pathErr = ValidateRawMeshPath(rawTarget)
            if not validPath then
                ctx.Whisper(senderCtx, pathErr)
                return
            end
            local assetShort = validPath:match("/([^/%.]+)") or "CustomProp"
            spec = {
                name = assetShort,
                label = assetShort,
                mesh = validPath,
                actor_class = cfg.default_physics_actor_class,
                scale = 1.0,
                simulate_physics = true,
                collision_profile = "PhysicsActor",
                mass_kg = 10.0,
                linear_damping = 0.05,
                angular_damping = 0.05,
                max_angular_velocity = 500.0,
                overlap_impulse = 250.0,
                weapon_impulse = 600.0,
                forward_offset = cfg.default_forward_offset,
                height_offset = cfg.default_height_offset,
            }
        else
            local p = presets[targetLow]
            if type(p) ~= "table" then
                ctx.Whisper(senderCtx, "Unknown preset '" .. rawTarget .. "'. Type /spawnlist for available presets.")
                return
            end
            local simPhys = (p.simulate_physics ~= false)
            local defaultClass = simPhys and cfg.default_physics_actor_class or cfg.default_static_actor_class
            spec = {
                name = targetLow,
                label = tostring(p.label or targetLow),
                mesh = tostring(p.mesh or ""),
                actor_class = tostring(p.actor_class or defaultClass),
                scale = tonumber(p.scale) or 1.0,
                simulate_physics = simPhys,
                collision_profile = tostring(p.collision_profile or (simPhys and "PhysicsActor" or "BlockAll")),
                mass_kg = tonumber(p.mass_kg) or 7.5,
                linear_damping = tonumber(p.linear_damping) or 0.01,
                angular_damping = tonumber(p.angular_damping) or 0.01,
                max_angular_velocity = tonumber(p.max_angular_velocity) or 500.0,
                overlap_impulse = tonumber(p.overlap_impulse) or 250.0,
                weapon_impulse = tonumber(p.weapon_impulse) or 600.0,
                max_linear_speed = tonumber(p.max_linear_speed) or 2500.0,
                forward_offset = tonumber(p.forward_offset) or cfg.default_forward_offset,
                height_offset = tonumber(p.height_offset) or cfg.default_height_offset,
            }
        end

        -- Optional [scale] [mode] or [mode]
        local modeArg = nil
        if args[2] ~= nil then
            local sVal = tonumber(args[2])
            if sVal ~= nil then
                spec.scale = ClampNumber(sVal, cfg.min_scale, cfg.max_scale, spec.scale)
                modeArg = args[3]
            else
                local parsedMode = NormalizeModeToken(args[2])
                if parsedMode then
                    modeArg = args[2]
                else
                    ctx.Whisper(senderCtx, "Invalid scale/mode '" .. tostring(args[2]) .. "'. Usage: /spawn <preset|mesh_path> [scale] [kickable|movable_sma|static|physics]")
                    return
                end
            end
        end
        spec.scale = ClampNumber(spec.scale, cfg.min_scale, cfg.max_scale, 1.0)

        if modeArg ~= nil then
            local modeOverrides = NormalizeModeToken(modeArg)
            if not modeOverrides then
                ctx.Whisper(senderCtx, "Invalid mode '" .. tostring(modeArg) .. "'. Valid modes: kickable, movable_sma, static, physics, static_mesh_actor.")
                return
            end
            if modeOverrides.actor_class then
                spec.actor_class = modeOverrides.actor_class
            end
            if modeOverrides.simulate_physics ~= nil then
                spec.simulate_physics = modeOverrides.simulate_physics
            end
            if modeOverrides.collision_profile then
                spec.collision_profile = modeOverrides.collision_profile
            end
        end

        local entry, spawnErr = SpawnProp(ctx, senderCtx, spec)
        if not entry then
            Core.RecordEvent(ctx.mod_name, "spawner_error", { preset = spec.name, error = spawnErr })
            ctx.Whisper(senderCtx, "Spawn failed: " .. tostring(spawnErr))
            return
        end

        State.cooldowns[senderKey] = now
        local physTag = entry.simulate_physics and "phys" or "static"
        ReplySpawnFeedback(
            ctx, senderCtx,
            string.format("Spawned %s [%s, %s, x%.2f] (%d/%d).",
                entry.label, entry.actor_class, physTag, entry.scale, #State.spawned, cfg.max_spawned_objects),
            true
        )
    end, {
        perm = "admin",
        module = "spawner",
        usage = "/spawn <preset|mesh_path> [scale] [mode]",
        desc = "Spawn a replicated physics/static prop in front of you",
    })

    ctx.RegisterCommand("spawnlist", function(args, senderCtx)
        if not State.cfg.enabled then
            ctx.Whisper(senderCtx, "Spawner module is disabled in LobbyHost/config.json.")
            return
        end
        local presets = (State.presets_data and State.presets_data.presets) or DEFAULT_PRESETS_DATA.presets
        local items = {}
        for key, p in pairs(presets) do
            local tag = (type(p) == "table" and p.simulate_physics == false) and "static" or "phys"
            items[#items + 1] = string.format("%s[%s]", key, tag)
        end
        table.sort(items)

        local activeCount = PruneInvalidSpawns(ctx.Core)
        local maxObjs = State.cfg.max_spawned_objects

        if #items == 0 then
            ctx.Whisper(senderCtx, string.format("No spawn presets configured (%d/%d active).", activeCount, maxObjs))
            return
        end

        local cur = string.format("Presets (%d/%d active): ", activeCount, maxObjs)
        local chunks = {}
        for idx, item in ipairs(items) do
            local sep = (idx == 1 or cur:sub(-2) == ": ") and "" or ", "
            if #cur + #sep + #item > 130 then
                chunks[#chunks + 1] = cur
                cur = item
            else
                cur = cur .. sep .. item
            end
        end
        if #cur > 0 then
            chunks[#chunks + 1] = cur
        end
        for _, chunk in ipairs(chunks) do
            ctx.Whisper(senderCtx, chunk)
        end
        ctx.Whisper(senderCtx, "Use /spawn <preset> [scale] | /undospawn | /clearspawns")
    end, {
        perm = "admin",
        aliases = { "spawns" },
        module = "spawner",
        usage = "/spawnlist",
        desc = "List available prop presets and active spawn count",
    })

    ctx.RegisterCommand("undospawn", function(args, senderCtx)
        if not RequireSpawnerMatch(ctx, senderCtx, "undospawn") then return end
        local Core = ctx.Core
        PruneInvalidSpawns(Core)
        local count = #State.spawned
        if count == 0 then
            ctx.Whisper(senderCtx, "No active spawned props to undo.")
            return
        end

        local entry = State.spawned[count]
        State.spawned[count] = nil
        local destroyed = false
        if entry and Core.IsValidObj(entry.actor) then
            destroyed = Core.SafeCall(entry.actor, "K2_DestroyActor") == true
        end
        local label = entry and entry.label or "prop"
        if entry then
            entry.actor = nil
            entry.comp = nil
        end

        Core.RecordEvent(ctx.mod_name, "spawner_undo", {
            preset = entry and entry.preset or "unknown",
            destroyed = destroyed,
            remaining = #State.spawned,
        })
        ctx.Whisper(senderCtx, string.format("Removed %s (%d/%d remaining).", label, #State.spawned, State.cfg.max_spawned_objects))
    end, {
        perm = "admin",
        aliases = { "undo" },
        module = "spawner",
        usage = "/undospawn",
        desc = "Remove the most recently spawned prop",
    })

    ctx.RegisterCommand("clearspawns", function(args, senderCtx)
        if not RequireSpawnerMatch(ctx, senderCtx, "clearspawns") then return end
        local Core = ctx.Core
        local total = #State.spawned
        local destroyed = 0
        for i = total, 1, -1 do
            local entry = State.spawned[i]
            State.spawned[i] = nil
            if entry and Core.IsValidObj(entry.actor) then
                if Core.SafeCall(entry.actor, "K2_DestroyActor") then
                    destroyed = destroyed + 1
                end
            end
            if entry then
                entry.actor = nil
                entry.comp = nil
            end
        end
        Core.RunLuaGC(false)
        Core.RecordEvent(ctx.mod_name, "spawner_clear", {
            cleared = total,
            destroyed = destroyed,
        })
        ReplySpawnFeedback(
            ctx, senderCtx,
            string.format("Cleared %d spawned prop(s) (0/%d active).", destroyed, State.cfg.max_spawned_objects),
            true
        )
    end, {
        perm = "admin",
        aliases = { "clearprops" },
        module = "spawner",
        usage = "/clearspawns",
        desc = "Remove all spawned props in the current match",
    })
end

return Spawner
