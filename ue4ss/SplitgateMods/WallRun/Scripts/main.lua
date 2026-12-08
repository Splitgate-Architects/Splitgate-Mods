-- ============================================================================
-- WallRun (SplitgateMods) — Native Wallrunning & Walljumping Enabler + Feel
-- Target: Splitgate 2 / Splitgate: Arena Reloaded (PortalWars2, UE 5.5.4)
--
-- Features:
--   1) Native In-Process CVar Controller (`wallrun_native.dll` via
--      `package.loadlib`, zero UE4SS ABI coupling, ~29 ms one-shot PE scan):
--        * 1047.char.EnableWallRun   (bool)
--        * 1047.char.EnableWallJump  (bool)
--        * 1047.char.WallTestTime    (float, optional)
--   2) Procedural WallRun Feel & Animation Tricks (strictly O(1), 0 FindAllOf):
--        * Smooth 1P Camera Roll (tilts away from wall, widens ViewRollMin/Max)
--        * Smooth Speed FOV Kick via UGF1047CameraMode.FieldOfViewMultiplier
--          (ADS/Zoom-safe & compatible with BetterFOV / any user FOV)
--        * 1P Weapon/Arms extra Roll + rhythmic step-bob on FirstPersonRoot
--        * 3P Character Mesh body lean away from the wall
--        * Rhythmic Wwise 1P wall footsteps + WallJump1PSound via AkComponent
--   3) Optional O(1) `WallRunInfo` / `JumpInfo` physics multipliers.
--   4) Reborn Core: `/wallrun [on|off|toggle|status|fx|jetpack]`,
--      `/walljump [on|off|toggle]`, `/reload WallRun` (`F10`), `/inspect WallRun`.
-- ============================================================================

local MOD_NAME = "WallRun"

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
local MOD_DIR_WIN = MOD_DIR:gsub("/", "\\"):gsub("\\+$", "")
local RUNTIME_DIR = MOD_DIR .. "_runtime/"
local CMD_PATH = RUNTIME_DIR .. "cmd.txt"
local STATUS_PATH = RUNTIME_DIR .. "status.json"

local Core = require("sg2_core")
local EngineCtx = Core.CreateEngineContext(function(msg)
    print("[" .. MOD_NAME .. "] " .. tostring(msg) .. "\n")
end)

local function Log(msg)
    print("[" .. MOD_NAME .. "] " .. tostring(msg) .. "\n")
end

local function Clamp(v, lo, hi)
    if v < lo then return lo end
    if v > hi then return hi end
    return v
end

local function IsTruthyFlag(v)
    return v == true or (type(v) == "number" and v ~= 0)
end

--------------------------------------------------------------------------------
-- 1. Configuration
--------------------------------------------------------------------------------

local FALLBACK_CONFIG = {
    enabled = true,
    enable_wall_run = true,
    enable_wall_jump = true,
    -- Prevents touching/running on a wall from refilling the jetpack (balance fix)
    block_jetpack_recharge_on_wall = true,
    -- Optional override for `1047.char.WallTestTime` (seconds; 0 = keep vanilla 0.10)
    wall_test_time = 0,
    -- Optional toggle hotkey (reload handled by universal F10 / /reload WallRun)
    enable_toggle_hotkey = false,
    toggle_hotkey = "",
    -- Procedural 1P/3P WallRun visuals & audio tricks (strictly O(1), 0 FindAllOf)
    visuals_and_audio = {
        enabled = true,
        tick_ms = 1,
        camera_roll_deg = 10.0,
        invert_roll = false,
        roll_interp_in = 12.0,
        roll_interp_out = 10.0,
        fov_boost_percent = 0.04,
        fov_interp_speed = 9.0,
        -- Disabled by default so Splitgate 2's native 1P weapon sway/lag stays 100% smooth
        weapon_roll_deg = 0.0,
        weapon_bob_enabled = false,
        weapon_bob_freq = 12.0,
        weapon_bob_z_amp = 0.0,
        weapon_bob_roll_amp = 0.0,
        tp_mesh_lean_deg = 22.0,
        wall_footsteps_enabled = true,
        wall_footstep_interval = 0.24,
        wall_jump_sound_enabled = true,
    },
    -- Optional WallRunInfo / JumpInfo physics tuning (disabled by default for 100% vanilla/MP parity)
    custom_physics = {
        enabled = false,
        poll_interval_ms = 1000,
        wall_run_max_speed_mult = 1.0,
        wall_run_gravity_mult = 1.0,
        wall_run_max_distance_mult = 1.0,
        wall_run_cooldown_mult = 1.0,
        wall_jump_horizontal_mult = 1.0,
        wall_jump_vertical_mult = 1.0,
        wall_jump_forward_mult = 1.0,
    },
    debug_logging = false,
}

local Config = {}
local RuntimeState = {
    wall_run = true,
    wall_jump = true,
    block_wall_jetpack = true,
    fx_enabled = true,
    physics_loop_active = false,
    fx_loop_active = false,
    patched_cmcs = {}, -- cmcAddr -> { rev = N, base = { ... } }
    physics_rev = 0,
    last_hotkey_clock = {},
}

local Native = {
    loaded = false,
    dll_path = MOD_DIR_WIN .. "\\wallrun_native.dll",
    fn_init = nil,
    fn_enable_wr = nil,
    fn_disable_wr = nil,
    fn_enable_wj = nil,
    fn_disable_wj = nil,
    fn_block_jp = nil,
    fn_allow_jp = nil,
    fn_apply_cmd = nil,
    fn_status = nil,
}

-- O(1) cached references & smoothing state for procedural WallRun visuals/audio
local Fx = {
    pawn_addr = 0,
    fpp_root = nil,
    fpp_root_base_rot = nil,
    fpp_root_base_loc = nil,
    fpp_root_dirty = false,
    tp_mesh = nil,
    tp_mesh_base_rot = nil,
    tp_mesh_dirty = false,
    fpp_anim = nil,
    tpp_anim = nil,
    ak_comp = nil,
    audio_comp = nil,
    audio_comp_searched = false,
    audio_class = nil,
    ev_footstep_1p = nil,
    ev_walljump_1p = nil,
    ev_jump_1p = nil,
    cam_modes_base = {}, -- addr -> { mode, rollMin, rollMax, fovMult }
    last_tick_clock = 0.0,
    wall_side = 1.0,     -- +1 = wall on left (roll right), -1 = wall on right (roll left)
    cur_roll = 0.0,
    cur_fov_boost = 0.0,
    cur_fx_alpha = 0.0,
    was_wall_running = false,
    was_wall_jumped = false,
    was_applying_roll = false,
    wall_run_elapsed = 0.0,
    next_footstep_at = 0.0,
}

local function LoadConfig()
    Config = Core.LoadJsonConfig(MOD_DIR .. "config.json", FALLBACK_CONFIG, Log)
    local migrated = false
    if Config.enable_reload_hotkey ~= nil then
        Config.enable_reload_hotkey = nil
        migrated = true
    end
    if Config.reload_hotkey ~= nil then
        Config.reload_hotkey = nil
        migrated = true
    end
    if migrated then
        Core.WriteJsonFile(MOD_DIR .. "config.json", Config)
        Log("Removed legacy reload_hotkey from WallRun/config.json (handled by F10 / /reload).")
    end
    RuntimeState.wall_run = (Config.enabled ~= false) and (Config.enable_wall_run ~= false)
    RuntimeState.wall_jump = (Config.enabled ~= false) and (Config.enable_wall_jump ~= false)
    RuntimeState.block_wall_jetpack = (Config.enabled ~= false) and (Config.block_jetpack_recharge_on_wall ~= false)
    RuntimeState.fx_enabled = (Config.enabled ~= false)
        and (type(Config.visuals_and_audio) == "table" and Config.visuals_and_audio.enabled ~= false)
    RuntimeState.physics_rev = RuntimeState.physics_rev + 1
end

--------------------------------------------------------------------------------
-- 2. Native DLL Bridge (Zero UE4SS ABI Coupling)
--------------------------------------------------------------------------------

local function LoadNativeDll()
    if Native.loaded then return true end
    if not Core.FileExists(MOD_DIR .. "wallrun_native.dll") then
        Log("ERROR: Missing wallrun_native.dll in " .. MOD_DIR)
        return false
    end

    local function bindExport(name)
        local ok, fn, err = pcall(package.loadlib, Native.dll_path, name)
        if ok and type(fn) == "function" then
            return fn
        end
        Log("WARNING: Failed binding " .. name .. " (" .. tostring(err or fn) .. ")")
        return nil
    end

    Native.fn_init       = bindExport("wr_init")
    Native.fn_enable_wr  = bindExport("wr_enable_wallrun")
    Native.fn_disable_wr = bindExport("wr_disable_wallrun")
    Native.fn_enable_wj  = bindExport("wr_enable_walljump")
    Native.fn_disable_wj = bindExport("wr_disable_walljump")
    Native.fn_block_jp   = bindExport("wr_block_wall_jetpack_recharge")
    Native.fn_allow_jp   = bindExport("wr_allow_wall_jetpack_recharge")
    Native.fn_apply_cmd  = bindExport("wr_apply_cmd")
    Native.fn_status     = bindExport("wr_status")

    if not (Native.fn_init and Native.fn_enable_wr and Native.fn_disable_wr and Native.fn_enable_wj and Native.fn_disable_wj) then
        Log("ERROR: wallrun_native.dll failed to bind required exports.")
        return false
    end

    Native.loaded = true
    return true
end

local function ReadNativeStatus()
    if Native.loaded and Native.fn_status then
        pcall(Native.fn_status)
    end
    local data = Core.ReadJsonFile(STATUS_PATH)
    if type(data) == "table" then return data end
    return nil
end

local function ApplyNativeCVars(reason)
    if not LoadNativeDll() then return false end

    local wt = tonumber(Config.wall_test_time) or 0
    local useCmdFile = (Native.fn_apply_cmd ~= nil) and (Config.enabled ~= false) and (wt >= 0.01 and wt <= 2.0)

    if useCmdFile then
        pcall(Native.fn_init)
        local cmdLines = {
            "wallrun=" .. (RuntimeState.wall_run and "1" or "0"),
            "walljump=" .. (RuntimeState.wall_jump and "1" or "0"),
            "block_jetpack_recharge_on_wall=" .. (RuntimeState.block_wall_jetpack and "1" or "0"),
            string.format("wall_test_time=%.4f", wt),
        }
        Core.WriteFile(CMD_PATH, table.concat(cmdLines, "\n") .. "\n")
        pcall(Native.fn_apply_cmd)
    else
        pcall(Native.fn_init)
        if RuntimeState.wall_run then
            pcall(Native.fn_enable_wr)
        else
            pcall(Native.fn_disable_wr)
        end
        if RuntimeState.wall_jump then
            pcall(Native.fn_enable_wj)
        else
            pcall(Native.fn_disable_wj)
        end
        if RuntimeState.block_wall_jetpack then
            if Native.fn_block_jp then pcall(Native.fn_block_jp) end
        else
            if Native.fn_allow_jp then pcall(Native.fn_allow_jp) end
        end
        if Native.fn_apply_cmd then
            Core.WriteFile(CMD_PATH, "wall_test_time=default\n")
            pcall(Native.fn_apply_cmd)
        end
    end

    local st = ReadNativeStatus()
    if st then
        if st.ok then
            Log(string.format(
                "Applied (%s): WallRun=%s (%s), WallJump=%s (%s), JetpackWallRechargeBlocked=%s (%s), WallTestTime=%.3fs [scan=%.1fms]",
                tostring(reason),
                tostring(st.wallrun_enabled), tostring(st.wallrun_rva),
                tostring(st.walljump_enabled), tostring(st.walljump_rva),
                tostring(st.jetpack_wall_recharge_blocked), tostring(st.jetpack_patch_rva),
                tonumber(st.wall_test_time) or 0.0,
                tonumber(st.scan_ms) or 0.0
            ))
            return true
        else
            Log(string.format(
                "WARNING (%s): Native CVar scan incomplete (WR=%s, WJ=%s, err=%s)",
                tostring(reason),
                tostring(st.wallrun_found), tostring(st.walljump_found),
                tostring(st.error or "unknown")
            ))
            return false
        end
    end

    Log("Applied (" .. tostring(reason) .. "): WallRun=" .. tostring(RuntimeState.wall_run) .. ", WallJump=" .. tostring(RuntimeState.wall_jump))
    return true
end

--------------------------------------------------------------------------------
-- 3. Procedural WallRun Animation, Camera Tilt, FOV Kick & Audio (Strict O(1))
--------------------------------------------------------------------------------

local function ReadRotatorTable(obj, propName)
    local r = Core.SafeGet(obj, propName)
    if r == nil then return nil end
    local p = Core.SafeGet(r, "Pitch")
    local y = Core.SafeGet(r, "Yaw")
    local rl = Core.SafeGet(r, "Roll")
    if type(p) == "number" and type(y) == "number" and type(rl) == "number" then
        return { Pitch = p, Yaw = y, Roll = rl }
    end
    return nil
end

local function ReadVectorTable(obj, propName)
    local v = Core.SafeGet(obj, propName)
    if v == nil then return nil end
    local x = Core.SafeGet(v, "X")
    local y = Core.SafeGet(v, "Y")
    local z = Core.SafeGet(v, "Z")
    if type(x) == "number" and type(y) == "number" and type(z) == "number" then
        return { X = x, Y = y, Z = z }
    end
    return nil
end

local _EMPTY_HIT = {}
local _SCRATCH_ROT = { Pitch = 0.0, Yaw = 0.0, Roll = 0.0 }
local _SCRATCH_LOC = { X = 0.0, Y = 0.0, Z = 0.0 }

local function _writeRelRot(comp, rot)
    local r = comp.RelativeRotation
    r.Pitch = rot.Pitch
    r.Yaw = rot.Yaw
    r.Roll = rot.Roll
end

local function _writeRelLoc(comp, loc)
    local l = comp.RelativeLocation
    l.X = loc.X
    l.Y = loc.Y
    l.Z = loc.Z
end

local function _readTArrayAt(arr, idx)
    return arr[idx]
end

local function _readWallRunIdleState(pc)
    local pawn = pc.AcknowledgedPawn
    if not (pawn and pawn:IsValid()) then
        pawn = pc.Pawn
    end
    if not (pawn and pawn:IsValid()) then
        return nil, false, false
    end
    local wr = pawn.bIsWallRunning
    local wj = pawn.bWallJumped
    return pawn, (wr == true or (type(wr) == "number" and wr ~= 0)), (wj == true or (type(wj) == "number" and wj ~= 0))
end

local function SetSceneCompRelRot(comp, rot)
    if not Core.IsValidObj(comp) or type(rot) ~= "table" then return false end
    local ok = Core.SafeCall(comp, "K2_SetRelativeRotation", rot, false, _EMPTY_HIT, false)
    if not ok then
        ok = pcall(_writeRelRot, comp, rot)
    end
    return ok == true
end

local function SetSceneCompRelLoc(comp, loc)
    if not Core.IsValidObj(comp) or type(loc) ~= "table" then return false end
    local ok = Core.SafeCall(comp, "K2_SetRelativeLocation", loc, false, _EMPTY_HIT, false)
    if not ok then
        ok = pcall(_writeRelLoc, comp, loc)
    end
    return ok == true
end

local function RestoreFxBaselines(pc)
    -- 1) Restore ControlRotation Roll cleanly to 0
    if Fx.was_applying_roll and Core.IsValidObj(pc) then
        local okR, rot = Core.SafeCall(pc, "GetControlRotation")
        if okR and rot ~= nil then
            local p = Core.SafeGet(rot, "Pitch")
            local y = Core.SafeGet(rot, "Yaw")
            if type(p) == "number" and type(y) == "number" then
                _SCRATCH_ROT.Pitch = p
                _SCRATCH_ROT.Yaw = y
                _SCRATCH_ROT.Roll = 0.0
                Core.SafeCall(pc, "SetControlRotation", _SCRATCH_ROT)
            end
        end
        Fx.was_applying_roll = false
    end

    -- 2) Restore FirstPersonRootSceneComponent rotation & location
    if Fx.fpp_root_dirty and Core.IsValidObj(Fx.fpp_root) then
        if Fx.fpp_root_base_rot then SetSceneCompRelRot(Fx.fpp_root, Fx.fpp_root_base_rot) end
        if Fx.fpp_root_base_loc then SetSceneCompRelLoc(Fx.fpp_root, Fx.fpp_root_base_loc) end
        Fx.fpp_root_dirty = false
    end

    -- 3) Restore 3P Mesh lean
    if Fx.tp_mesh_dirty and Core.IsValidObj(Fx.tp_mesh) and Fx.tp_mesh_base_rot then
        SetSceneCompRelRot(Fx.tp_mesh, Fx.tp_mesh_base_rot)
        Fx.tp_mesh_dirty = false
    end

    -- 4) Restore CameraMode FOV multipliers
    for addr, rec in pairs(Fx.cam_modes_base) do
        if Core.IsValidObj(rec.mode) then
            if type(rec.fovMult) == "number" then
                Core.SafeSet(rec.mode, "FieldOfViewMultiplier", rec.fovMult)
            end
        else
            Fx.cam_modes_base[addr] = nil
        end
    end

    Fx.cur_roll = 0.0
    Fx.cur_fov_boost = 0.0
    Fx.cur_fx_alpha = 0.0
    Fx.was_wall_running = false
    Fx.wall_run_elapsed = 0.0
end

local function ResetFxPawnCache(pc)
    RestoreFxBaselines(pc)
    Fx.pawn_addr = 0
    Fx.fpp_root = nil
    Fx.fpp_root_base_rot = nil
    Fx.fpp_root_base_loc = nil
    Fx.fpp_root_dirty = false
    Fx.tp_mesh = nil
    Fx.tp_mesh_base_rot = nil
    Fx.tp_mesh_dirty = false
    Fx.fpp_anim = nil
    Fx.tpp_anim = nil
    Fx.ak_comp = nil
    Fx.audio_comp = nil
    Fx.audio_comp_searched = false
    Fx.ev_footstep_1p = nil
    Fx.ev_walljump_1p = nil
    Fx.ev_jump_1p = nil
    Fx.was_wall_jumped = false
end

local function BindFxPawnO1(pawn, pc)
    local addr = Core.GetAddress(pawn)
    if addr == Fx.pawn_addr then return end

    ResetFxPawnCache(pc)
    Fx.pawn_addr = addr

    -- 1P Root & AnimInstance
    local fppRoot = Core.SafeGet(pawn, "FirstPersonRootSceneComponent")
    local fppMesh = Core.SafeGet(pawn, "FirstPersonMesh")
    Fx.fpp_root = Core.IsValidObj(fppRoot) and fppRoot or (Core.IsValidObj(fppMesh) and fppMesh or nil)
    if Core.IsValidObj(Fx.fpp_root) then
        Fx.fpp_root_base_rot = ReadRotatorTable(Fx.fpp_root, "RelativeRotation")
        Fx.fpp_root_base_loc = ReadVectorTable(Fx.fpp_root, "RelativeLocation")
    end
    if Core.IsValidObj(fppMesh) then
        local okA, ai = Core.SafeCall(fppMesh, "GetAnimInstance")
        if okA and Core.IsValidObj(ai) then Fx.fpp_anim = ai end
    end

    -- 3P Mesh & AnimInstance
    local tpMesh = Core.SafeGet(pawn, "Mesh")
    if Core.IsValidObj(tpMesh) then
        Fx.tp_mesh = tpMesh
        Fx.tp_mesh_base_rot = ReadRotatorTable(tpMesh, "RelativeRotation")
        local okA, ai = Core.SafeCall(tpMesh, "GetAnimInstance")
        if okA and Core.IsValidObj(ai) then Fx.tpp_anim = ai end
    end

    -- Character Wwise AkComponent
    local ak = Core.SafeGet(pawn, "CharacterAkComponent")
    if Core.IsValidObj(ak) then
        Fx.ak_comp = ak
    end
end

local function EnsureAudioEventsO1(pawn)
    if Fx.audio_comp_searched then return end
    Fx.audio_comp_searched = true

    if not Core.IsValidObj(Fx.audio_class) then
        local okC, cls = pcall(StaticFindObject, "/Script/GameFramework1047.GF1047CharacterAudioComponent")
        if okC and Core.IsValidObj(cls) then Fx.audio_class = cls end
    end
    if not Core.IsValidObj(Fx.audio_class) then return end

    local okComp, comp = Core.SafeCall(pawn, "GetComponentByClass", Fx.audio_class)
    if okComp and Core.IsValidObj(comp) then
        Fx.audio_comp = comp
        local fs1p = Core.SafeGet(comp, "Footsteps1PSound")
        local wj1p = Core.SafeGet(comp, "WallJump1PSound")
        local jp1p = Core.SafeGet(comp, "Jump1PSound")
        if Core.IsValidObj(fs1p) then Fx.ev_footstep_1p = fs1p end
        if Core.IsValidObj(wj1p) then Fx.ev_walljump_1p = wj1p end
        if Core.IsValidObj(jp1p) then Fx.ev_jump_1p = jp1p end
    end
end

local function PostCharacterAkEventO1(ev)
    if not Core.IsValidObj(ev) or not Core.IsValidObj(Fx.ak_comp) then return false end
    local ok = Core.SafeCall(Fx.ak_comp, "PostAkEvent", ev, 0, nil, "")
    if not ok then
        ok = Core.SafeCall(Fx.ak_comp, "PostAkEvent", ev)
    end
    return ok == true
end

local function GetActiveCameraModeO1(pawn)
    local camComp = Core.SafeGet(pawn, "CameraComponent")
    if not Core.IsValidObj(camComp) then return nil end
    local stackStruct = Core.SafeGet(camComp, "CameraModeStack")
    if stackStruct == nil then return nil end
    local arr = Core.SafeGet(stackStruct, "CameraModeStack")
    if arr == nil then return nil end
    local n = Core.GetArrayNum(arr)
    for i = n, 1, -1 do
        local okM, m = pcall(_readTArrayAt, arr, i)
        if okM and Core.IsValidObj(m) then
            return m
        end
    end
    return nil
end

local function EnsureCameraModeTracked(mode)
    if not Core.IsValidObj(mode) then return nil end
    local addr = Core.GetAddress(mode)
    local rec = Fx.cam_modes_base[addr]
    if rec and Core.IsValidObj(rec.mode) then return rec end

    local rMin = Core.SafeGet(mode, "ViewRollMin")
    local rMax = Core.SafeGet(mode, "ViewRollMax")
    local fovM = Core.SafeGet(mode, "FieldOfViewMultiplier")
    rec = {
        mode = mode,
        rollMin = type(rMin) == "number" and rMin or 0.0,
        rollMax = type(rMax) == "number" and rMax or 0.0,
        fovMult = type(fovM) == "number" and fovM or 1.0,
        isZoom = Core.GetObjFullName(mode):lower():find("zoom", 1, true) ~= nil,
    }
    Fx.cam_modes_base[addr] = rec

    -- Allow camera roll up to +/-45 degrees so ControlRotation.Roll is not clamped
    if rec.rollMin > -45.0 then Core.SafeSet(mode, "ViewRollMin", -45.0) end
    if rec.rollMax < 45.0 then Core.SafeSet(mode, "ViewRollMax", 45.0) end
    return rec
end

local function ReadProxyWallInfo(animInst)
    if not Core.IsValidObj(animInst) then return nil, nil, nil, false end
    local proxy = Core.SafeGet(animInst, "Proxy")
    if proxy == nil then return nil, nil, nil, false end
    local isZooming = IsTruthyFlag(Core.SafeGet(proxy, "bIsZooming")) or IsTruthyFlag(Core.SafeGet(proxy, "bIsScoping"))
    local wallAngle = Core.SafeGet(proxy, "WallAngle")
    local hit = Core.SafeGet(proxy, "WallHit")
    local outNx, outNy = nil, nil
    if hit ~= nil then
        local n = Core.SafeGet(hit, "ImpactNormal") or Core.SafeGet(hit, "Normal")
        if n ~= nil then
            local nx = Core.SafeGet(n, "X")
            local ny = Core.SafeGet(n, "Y")
            if type(nx) == "number" and type(ny) == "number" and (nx * nx + ny * ny) > 0.01 then
                outNx, outNy = nx, ny
            end
        end
    end
    return outNx, outNy, wallAngle, isZooming
end

local function DetectWallSideO1(pawn, yawDeg)
    local nx, ny, wallAngle, isZooming = ReadProxyWallInfo(Fx.fpp_anim)
    if not nx then
        local nx2, ny2, a2, z2 = ReadProxyWallInfo(Fx.tpp_anim)
        if nx2 then
            nx, ny = nx2, ny2
        end
        if not wallAngle and a2 then wallAngle = a2 end
        isZooming = isZooming or z2
    end

    if nx and ny and type(yawDeg) == "number" then
        local rad = math.rad(yawDeg)
        -- UE left-handed Z-up: Forward=(cos, sin, 0), Right=(-sin, cos, 0)
        local rx = -math.sin(rad)
        local ry = math.cos(rad)
        local dot = nx * rx + ny * ry
        -- Wall on LEFT -> outward normal points RIGHT (+Right) -> dot > 0 -> roll + (away from left wall)
        -- Wall on RIGHT -> outward normal points LEFT (-Right) -> dot < 0 -> roll - (away from right wall)
        if dot > 0.05 then
            Fx.wall_side = 1.0
        elseif dot < -0.05 then
            Fx.wall_side = -1.0
        end
    elseif type(wallAngle) == "number" and math.abs(wallAngle) > 1.0 then
        Fx.wall_side = (wallAngle > 0) and 1.0 or -1.0
    end

    return Fx.wall_side, isZooming == true
end

local function TickWallRunFeelO1()
    local fxCfg = type(Config.visuals_and_audio) == "table" and Config.visuals_and_audio or nil
    if not (RuntimeState.fx_enabled and fxCfg and fxCfg.enabled ~= false) then
        local pc = Core.GetLocalPlayerController()
        if Fx.was_applying_roll or Fx.fpp_root_dirty or Fx.tp_mesh_dirty or math.abs(Fx.cur_fov_boost) > 0.0005 then
            RestoreFxBaselines(pc)
        end
        RuntimeState.fx_loop_active = false
        return true -- stop loop completely (0% CPU)
    end

    local now = os.clock()
    -- In Main Menu / without an active pawn, throttle idle checks to 200ms instead of running every 1ms frame!
    if Fx.no_pawn_until and now < Fx.no_pawn_until then
        return false
    end

    local dt = (Fx.last_tick_clock > 0) and (now - Fx.last_tick_clock) or 0.016
    Fx.last_tick_clock = now
    if dt <= 0 or dt > 0.1 then dt = 0.016 end

    local pc = Core.GetLocalPlayerController()
    if not Core.IsValidObj(pc) then
        if Fx.pawn_addr ~= 0 then ResetFxPawnCache(nil) end
        Fx.no_pawn_until = now + 0.20
        return false
    end

    local okIdle, pawn, isWallRunning, isWallJumped = pcall(_readWallRunIdleState, pc)
    if not okIdle or not pawn then
        if Fx.pawn_addr ~= 0 then ResetFxPawnCache(pc) end
        Fx.no_pawn_until = now + 0.20
        return false
    end
    Fx.no_pawn_until = nil

    -- Ultra-fast idle early-out (~0.004 ms/tick when running normally on ground/air)
    local hasActiveEffect = isWallRunning
        or Fx.was_wall_running
        or Fx.was_applying_roll
        or Fx.fpp_root_dirty
        or Fx.tp_mesh_dirty
        or math.abs(Fx.cur_roll) > 0.02
        or math.abs(Fx.cur_fov_boost) > 0.0005
        or math.abs(Fx.cur_fx_alpha) > 0.005

    if not hasActiveEffect then
        -- Still detect one-shot WallJump audio edge even if not currently wallrunning
        if isWallJumped and not Fx.was_wall_jumped and fxCfg.wall_jump_sound_enabled ~= false then
            BindFxPawnO1(pawn, pc)
            EnsureAudioEventsO1(pawn)
            PostCharacterAkEventO1(Fx.ev_walljump_1p or Fx.ev_jump_1p)
        end
        Fx.was_wall_jumped = isWallJumped
        return false
    end

    BindFxPawnO1(pawn, pc)
    EnsureAudioEventsO1(pawn)

    -- Refresh AnimInstance lazily if pawn spawned before mesh initialized
    if not Core.IsValidObj(Fx.fpp_anim) then
        local fppMesh = Core.SafeGet(pawn, "FirstPersonMesh")
        if Core.IsValidObj(fppMesh) then
            local okA, ai = Core.SafeCall(fppMesh, "GetAnimInstance")
            if okA and Core.IsValidObj(ai) then Fx.fpp_anim = ai end
        end
    end

    -- Read current ControlRotation once
    local okRot, ctrlRot = Core.SafeCall(pc, "GetControlRotation")
    local pitch = (okRot and ctrlRot) and Core.SafeGet(ctrlRot, "Pitch") or nil
    local yaw   = (okRot and ctrlRot) and Core.SafeGet(ctrlRot, "Yaw") or nil

    local side, isZooming = DetectWallSideO1(pawn, yaw)
    if fxCfg.invert_roll == true then side = -side end

    -- WallJump sound edge trigger
    if isWallJumped and not Fx.was_wall_jumped and fxCfg.wall_jump_sound_enabled ~= false then
        PostCharacterAkEventO1(Fx.ev_walljump_1p or Fx.ev_jump_1p)
    end
    Fx.was_wall_jumped = isWallJumped

    -- WallRun start / sustained footsteps
    if isWallRunning then
        if not Fx.was_wall_running then
            Fx.wall_run_elapsed = 0.0
            Fx.next_footstep_at = now + 0.06
        else
            Fx.wall_run_elapsed = Fx.wall_run_elapsed + dt
        end

        if fxCfg.wall_footsteps_enabled ~= false and now >= Fx.next_footstep_at then
            local stepInterval = Clamp(tonumber(fxCfg.wall_footstep_interval) or 0.24, 0.12, 0.80)
            Fx.next_footstep_at = now + stepInterval
            PostCharacterAkEventO1(Fx.ev_footstep_1p)
        end
    end
    Fx.was_wall_running = isWallRunning

    -- Exponential smooth interpolation
    local targetRollDeg = isWallRunning and (side * Clamp(tonumber(fxCfg.camera_roll_deg) or 12.0, 0.0, 35.0)) or 0.0
    local rollSpeed = isWallRunning
        and Clamp(tonumber(fxCfg.roll_interp_in) or 11.0, 1.0, 40.0)
        or  Clamp(tonumber(fxCfg.roll_interp_out) or 9.0, 1.0, 40.0)
    local rollAlpha = 1.0 - math.exp(-rollSpeed * dt)
    Fx.cur_roll = Fx.cur_roll + (targetRollDeg - Fx.cur_roll) * rollAlpha

    local targetFxAlpha = isWallRunning and 1.0 or 0.0
    Fx.cur_fx_alpha = Fx.cur_fx_alpha + (targetFxAlpha - Fx.cur_fx_alpha) * rollAlpha

    local fovBoostMax = Clamp(tonumber(fxCfg.fov_boost_percent) or 0.05, 0.0, 0.25)
    local targetFov = (isWallRunning and not isZooming) and fovBoostMax or 0.0
    local fovSpeed = Clamp(tonumber(fxCfg.fov_interp_speed) or 8.0, 1.0, 30.0)
    local fovAlpha = 1.0 - math.exp(-fovSpeed * dt)
    Fx.cur_fov_boost = Fx.cur_fov_boost + (targetFov - Fx.cur_fov_boost) * fovAlpha

    -- Snap cleanly to zero when nearly finished returning to neutral
    local finishedReturn = (not isWallRunning)
        and math.abs(Fx.cur_roll) < 0.04
        and math.abs(Fx.cur_fov_boost) < 0.0008
        and math.abs(Fx.cur_fx_alpha) < 0.008

    if finishedReturn then
        RestoreFxBaselines(pc)
        return false
    end

    -- A) Active CameraMode: unlock roll clamp & apply smooth FOV boost
    local activeCamMode = GetActiveCameraModeO1(pawn)
    if Core.IsValidObj(activeCamMode) then
        local rec = EnsureCameraModeTracked(activeCamMode)
        if rec then
            local appliedBoost = rec.isZoom and 0.0 or Fx.cur_fov_boost
            Core.SafeSet(activeCamMode, "FieldOfViewMultiplier", rec.fovMult * (1.0 + appliedBoost))
        end
    end

    -- B) 1P Camera Roll via ControlRotation
    local maxRollCfg = tonumber(fxCfg.camera_roll_deg) or 12.0
    if maxRollCfg > 0.01 and type(pitch) == "number" and type(yaw) == "number" then
        _SCRATCH_ROT.Pitch = pitch
        _SCRATCH_ROT.Yaw = yaw
        _SCRATCH_ROT.Roll = Fx.cur_roll
        Core.SafeCall(pc, "SetControlRotation", _SCRATCH_ROT)
        Fx.was_applying_roll = true
    end

    -- C) 1P Weapon/Arms extra tilt + rhythmic step-bob (opt-in only; disabled by default to preserve native 1P weapon sway)
    local wpnRollDeg = Clamp(tonumber(fxCfg.weapon_roll_deg) or 0.0, 0.0, 25.0)
    local doWpnBob = (fxCfg.weapon_bob_enabled == true)
    if (wpnRollDeg > 0.01 or doWpnBob) and Core.IsValidObj(Fx.fpp_root) and Fx.fpp_root_base_rot then
        local bobZ, bobRoll = 0.0, 0.0
        if doWpnBob and Fx.cur_fx_alpha > 0.01 then
            local freq = Clamp(tonumber(fxCfg.weapon_bob_freq) or 12.0, 2.0, 30.0)
            local zAmp = Clamp(tonumber(fxCfg.weapon_bob_z_amp) or 0.0, 0.0, 6.0)
            local rAmp = Clamp(tonumber(fxCfg.weapon_bob_roll_amp) or 0.0, 0.0, 8.0)
            local phase = Fx.wall_run_elapsed * freq
            bobZ = math.sin(phase) * zAmp * Fx.cur_fx_alpha
            bobRoll = math.cos(phase * 0.5) * rAmp * Fx.cur_fx_alpha
        end

        if wpnRollDeg > 0.01 or math.abs(bobRoll) > 0.01 then
            local extraRoll = (side * wpnRollDeg * Fx.cur_fx_alpha) + bobRoll
            _SCRATCH_ROT.Pitch = Fx.fpp_root_base_rot.Pitch
            _SCRATCH_ROT.Yaw   = Fx.fpp_root_base_rot.Yaw
            _SCRATCH_ROT.Roll  = Fx.fpp_root_base_rot.Roll + extraRoll
            SetSceneCompRelRot(Fx.fpp_root, _SCRATCH_ROT)
            Fx.fpp_root_dirty = true
        end

        if Fx.fpp_root_base_loc and math.abs(bobZ) > 0.01 then
            _SCRATCH_LOC.X = Fx.fpp_root_base_loc.X
            _SCRATCH_LOC.Y = Fx.fpp_root_base_loc.Y
            _SCRATCH_LOC.Z = Fx.fpp_root_base_loc.Z + bobZ
            SetSceneCompRelLoc(Fx.fpp_root, _SCRATCH_LOC)
            Fx.fpp_root_dirty = true
        end
    elseif Fx.fpp_root_dirty and Core.IsValidObj(Fx.fpp_root) then
        if Fx.fpp_root_base_rot then SetSceneCompRelRot(Fx.fpp_root, Fx.fpp_root_base_rot) end
        if Fx.fpp_root_base_loc then SetSceneCompRelLoc(Fx.fpp_root, Fx.fpp_root_base_loc) end
        Fx.fpp_root_dirty = false
    end

    -- D) 3P Character Mesh lean away from wall
    local tpLeanMax = Clamp(tonumber(fxCfg.tp_mesh_lean_deg) or 22.0, 0.0, 45.0)
    if tpLeanMax > 0.1 and Core.IsValidObj(Fx.tp_mesh) and Fx.tp_mesh_base_rot then
        local lean = side * tpLeanMax * Fx.cur_fx_alpha
        -- Note: standard UE Character Mesh has Yaw = -90°, so tilting sideways around character forward axis is Pitch!
        -- When Yaw ≈ -90°: local X points right, local Y points forward -> Pitch tilts sideways around local Y!
        local yawAbs = math.abs(Fx.tp_mesh_base_rot.Yaw)
        if yawAbs > 45.0 and yawAbs < 135.0 then
            local signFix = (Fx.tp_mesh_base_rot.Yaw < 0) and 1.0 or -1.0
            _SCRATCH_ROT.Pitch = Fx.tp_mesh_base_rot.Pitch + (lean * signFix)
            _SCRATCH_ROT.Yaw   = Fx.tp_mesh_base_rot.Yaw
            _SCRATCH_ROT.Roll  = Fx.tp_mesh_base_rot.Roll
            SetSceneCompRelRot(Fx.tp_mesh, _SCRATCH_ROT)
        else
            _SCRATCH_ROT.Pitch = Fx.tp_mesh_base_rot.Pitch
            _SCRATCH_ROT.Yaw   = Fx.tp_mesh_base_rot.Yaw
            _SCRATCH_ROT.Roll  = Fx.tp_mesh_base_rot.Roll + lean
            SetSceneCompRelRot(Fx.tp_mesh, _SCRATCH_ROT)
        end
        Fx.tp_mesh_dirty = true
    end

    return false
end

local function EnsureFxLoop()
    local fxCfg = type(Config.visuals_and_audio) == "table" and Config.visuals_and_audio or nil
    if not (RuntimeState.fx_enabled and fxCfg and fxCfg.enabled ~= false) then
        local pc = Core.GetLocalPlayerController()
        RestoreFxBaselines(pc)
        return
    end
    if RuntimeState.fx_loop_active then return end
    RuntimeState.fx_loop_active = true

    local tickMs = Clamp(math.floor(tonumber(fxCfg.tick_ms) or 1), 1, 50)
    -- Use LoopInGameThreadWithDelay directly (without sg2_core's 50ms floor) so
    -- camera roll & FOV interpolate smoothly at full native GameThread FPS!
    if type(LoopInGameThreadWithDelay) == "function" then
        local handle = nil
        handle = LoopInGameThreadWithDelay(tickMs, function()
            local ok, stop = pcall(TickWallRunFeelO1)
            if not ok then
                if Config.debug_logging then Log("FX tick error: " .. tostring(stop)) end
                return false
            end
            if stop == true then
                if handle ~= nil and type(CancelDelayedAction) == "function" then
                    pcall(CancelDelayedAction, handle)
                end
                return true
            end
            return false
        end)
    else
        Core.LoopGameThread(tickMs, function()
            local ok, stop = pcall(TickWallRunFeelO1)
            if not ok then
                if Config.debug_logging then Log("FX tick error: " .. tostring(stop)) end
                return false
            end
            return stop == true
        end)
    end
end

--------------------------------------------------------------------------------
-- 4. Optional O(1) Custom WallRun/WallJump Physics Tuning (Zero FindAllOf!)
--------------------------------------------------------------------------------

local function ReadScalableFloat(parent, fieldName)
    local sf = Core.SafeGet(parent, fieldName)
    if sf == nil then return nil end
    local v = Core.SafeGet(sf, "Value")
    if type(v) == "number" then return v end
    return nil
end

local function WriteScalableFloat(parent, fieldName, value)
    local sf = Core.SafeGet(parent, fieldName)
    if sf == nil then return false end
    local ok = pcall(function() sf.Value = value end)
    return ok
end

local function CollectTargetCMCsO1()
    local cmcs = {}
    local seen = {}

    local function addPawn(pawn)
        if not Core.IsValidObj(pawn) or Core.IsCDO(pawn) then return end
        local cmc = Core.SafeGet(pawn, "CharacterMovement")
        if not Core.IsValidObj(cmc) or Core.IsCDO(cmc) then return end
        local key = Core.GetAddress(cmc)
        if key ~= 0 and not seen[key] then
            seen[key] = true
            cmcs[#cmcs + 1] = { cmc = cmc, key = key }
        end
    end

    local pc = Core.GetLocalPlayerController()
    if Core.IsValidObj(pc) then
        addPawn(Core.SafeGet(pc, "AcknowledgedPawn") or Core.SafeGet(pc, "Pawn"))
    end

    if EngineCtx:IsListenServerHost(false) then
        local gs = EngineCtx:GetGameState(false)
        if Core.IsValidObj(gs) then
            local arr = Core.SafeGet(gs, "PlayerArray")
            if arr then
                for _, ps in ipairs(Core.SnapshotTArray(arr)) do
                    if Core.IsValidObj(ps) and not Core.IsCDO(ps) then
                        addPawn(Core.SafeGet(ps, "PawnPrivate"))
                    end
                end
            end
        end
    end

    return cmcs
end

local function ApplyPhysicsToCMC(cmc, key, physCfg)
    local rec = RuntimeState.patched_cmcs[key]
    if rec and rec.rev == RuntimeState.physics_rev then
        return false
    end

    local wrInfo = Core.SafeGet(cmc, "WallRunInfo")
    local jmpInfo = Core.SafeGet(cmc, "JumpInfo")
    if wrInfo == nil and jmpInfo == nil then return false end

    if not rec then
        rec = {
            rev = -1,
            base = {
                wr_max_speed    = wrInfo and Core.SafeGet(wrInfo, "MaxSpeed") or nil,
                wr_term_speed   = wrInfo and Core.SafeGet(wrInfo, "TerminalSpeed") or nil,
                wr_gravity      = wrInfo and Core.SafeGet(wrInfo, "WallRunGravityScaling") or nil,
                wr_max_dist     = wrInfo and Core.SafeGet(wrInfo, "MaxWallDistance") or nil,
                wr_cooldown     = wrInfo and Core.SafeGet(wrInfo, "Cooldown") or nil,
                wj_horiz        = jmpInfo and ReadScalableFloat(jmpInfo, "WallJumpHorizontalSpeed") or nil,
                wj_vert         = jmpInfo and ReadScalableFloat(jmpInfo, "WallJumpVerticalSpeed") or nil,
                wj_fwd          = jmpInfo and ReadScalableFloat(jmpInfo, "WallJumpForwardVelocity") or nil,
            },
        }
        RuntimeState.patched_cmcs[key] = rec
    end

    local active = (Config.enabled ~= false) and (physCfg and physCfg.enabled == true)
    local mSpeed  = active and (tonumber(physCfg.wall_run_max_speed_mult) or 1.0) or 1.0
    local mGrav   = active and (tonumber(physCfg.wall_run_gravity_mult) or 1.0) or 1.0
    local mDist   = active and (tonumber(physCfg.wall_run_max_distance_mult) or 1.0) or 1.0
    local mCd     = active and (tonumber(physCfg.wall_run_cooldown_mult) or 1.0) or 1.0
    local mWjH    = active and (tonumber(physCfg.wall_jump_horizontal_mult) or 1.0) or 1.0
    local mWjV    = active and (tonumber(physCfg.wall_jump_vertical_mult) or 1.0) or 1.0
    local mWjF    = active and (tonumber(physCfg.wall_jump_forward_mult) or 1.0) or 1.0

    local b = rec.base
    if wrInfo ~= nil then
        pcall(function()
            if type(b.wr_max_speed) == "number"  then wrInfo.MaxSpeed = b.wr_max_speed * mSpeed end
            if type(b.wr_term_speed) == "number" then wrInfo.TerminalSpeed = b.wr_term_speed * mSpeed end
            if type(b.wr_gravity) == "number"    then wrInfo.WallRunGravityScaling = b.wr_gravity * mGrav end
            if type(b.wr_max_dist) == "number"   then wrInfo.MaxWallDistance = b.wr_max_dist * mDist end
            if type(b.wr_cooldown) == "number"   then wrInfo.Cooldown = b.wr_cooldown * mCd end
        end)
    end
    if jmpInfo ~= nil then
        if type(b.wj_horiz) == "number" then WriteScalableFloat(jmpInfo, "WallJumpHorizontalSpeed", b.wj_horiz * mWjH) end
        if type(b.wj_vert) == "number"  then WriteScalableFloat(jmpInfo, "WallJumpVerticalSpeed", b.wj_vert * mWjV) end
        if type(b.wj_fwd) == "number"   then WriteScalableFloat(jmpInfo, "WallJumpForwardVelocity", b.wj_fwd * mWjF) end
    end

    rec.rev = RuntimeState.physics_rev
    return true
end

local function ApplyPhysicsPass(reason)
    local physCfg = type(Config.custom_physics) == "table" and Config.custom_physics or nil
    local targets = CollectTargetCMCsO1()
    local patched = 0
    for _, item in ipairs(targets) do
        if ApplyPhysicsToCMC(item.cmc, item.key, physCfg) then
            patched = patched + 1
        end
    end
    if patched > 0 and Config.debug_logging then
        Log(string.format("Custom physics pass (%s): updated %d CMC(s).", tostring(reason), patched))
    end
    return patched
end

local function EnsurePhysicsLoop()
    local physCfg = type(Config.custom_physics) == "table" and Config.custom_physics or nil
    if not (Config.enabled ~= false and physCfg and physCfg.enabled == true) then
        if next(RuntimeState.patched_cmcs) ~= nil then
            ApplyPhysicsPass("restore-defaults")
            RuntimeState.patched_cmcs = {}
        end
        return
    end
    if RuntimeState.physics_loop_active then return end
    RuntimeState.physics_loop_active = true

    local interval = Clamp(math.floor(tonumber(physCfg.poll_interval_ms) or 1000), 250, 5000)
    Core.LoopGameThread(interval, function()
        local cfgNow = type(Config.custom_physics) == "table" and Config.custom_physics or nil
        if not (Config.enabled ~= false and cfgNow and cfgNow.enabled == true) then
            RuntimeState.physics_loop_active = false
            return true
        end
        pcall(ApplyPhysicsPass, "poll")
        return false
    end)
end

--------------------------------------------------------------------------------
-- 5. Reborn Core Inspect Snapshot & Slash Commands (`/wallrun`, `/walljump`)
--------------------------------------------------------------------------------

local LastError = nil

local function BuildInspectSnapshot()
    local st = ReadNativeStatus()
    local pc = Core.GetLocalPlayerController()
    local pawn = Core.IsValidObj(pc) and (Core.SafeGet(pc, "AcknowledgedPawn") or Core.SafeGet(pc, "Pawn")) or nil
    local pawnInfo = { valid = false }

    if Core.IsValidObj(pawn) and not Core.IsCDO(pawn) then
        BindFxPawnO1(pawn, pc)
        EnsureAudioEventsO1(pawn)
        local camMode = GetActiveCameraModeO1(pawn)
        local nx, ny, ang, zoom = ReadProxyWallInfo(Fx.fpp_anim)
        local cmc = Core.SafeGet(pawn, "CharacterMovement")
        local wrInfoTbl, jmpInfoTbl = nil, nil
        if Core.IsValidObj(cmc) then
            local wrInfo = Core.SafeGet(cmc, "WallRunInfo")
            local jmpInfo = Core.SafeGet(cmc, "JumpInfo")
            if wrInfo ~= nil then
                wrInfoTbl = {
                    max_speed = Core.SafeGet(wrInfo, "MaxSpeed"),
                    terminal_speed = Core.SafeGet(wrInfo, "TerminalSpeed"),
                    gravity_scaling = Core.SafeGet(wrInfo, "WallRunGravityScaling"),
                    max_wall_distance = Core.SafeGet(wrInfo, "MaxWallDistance"),
                    min_speed = Core.SafeGet(wrInfo, "MinWallRunSpeed"),
                    cooldown = Core.SafeGet(wrInfo, "Cooldown"),
                }
            end
            if jmpInfo ~= nil then
                jmpInfoTbl = {
                    wall_jump_enabled = Core.SafeGet(jmpInfo, "bWallJumpEnabled"),
                    horizontal = ReadScalableFloat(jmpInfo, "WallJumpHorizontalSpeed"),
                    vertical = ReadScalableFloat(jmpInfo, "WallJumpVerticalSpeed"),
                    forward = ReadScalableFloat(jmpInfo, "WallJumpForwardVelocity"),
                }
            end
        end

        pawnInfo = {
            valid = true,
            is_wall_running = Core.SafeGet(pawn, "bIsWallRunning"),
            wall_jumped = Core.SafeGet(pawn, "bWallJumped"),
            cam_mode = Core.IsValidObj(camMode) and Core.GetObjFullName(camMode) or nil,
            cam_roll_min = Core.IsValidObj(camMode) and Core.SafeGet(camMode, "ViewRollMin") or nil,
            cam_roll_max = Core.IsValidObj(camMode) and Core.SafeGet(camMode, "ViewRollMax") or nil,
            cam_fov_mult = Core.IsValidObj(camMode) and Core.SafeGet(camMode, "FieldOfViewMultiplier") or nil,
            fpp_anim_valid = Core.IsValidObj(Fx.fpp_anim),
            wall_normal = (nx and ny) and { x = nx, y = ny } or nil,
            wall_angle = ang,
            zooming = zoom,
            ak_comp_valid = Core.IsValidObj(Fx.ak_comp),
            audio_comp_valid = Core.IsValidObj(Fx.audio_comp),
            cmc_valid = Core.IsValidObj(cmc),
            wall_run_info = wrInfoTbl,
            jump_info = jmpInfoTbl,
        }
    end

    return {
        config = {
            enabled = Config.enabled ~= false,
            enable_wall_run = Config.enable_wall_run ~= false,
            enable_wall_jump = Config.enable_wall_jump ~= false,
            block_jetpack_recharge_on_wall = Config.block_jetpack_recharge_on_wall ~= false,
            wall_test_time = Config.wall_test_time,
            visuals_enabled = type(Config.visuals_and_audio) == "table" and Config.visuals_and_audio.enabled ~= false,
            custom_physics_enabled = type(Config.custom_physics) == "table" and Config.custom_physics.enabled == true,
        },
        flags = {
            wall_run = RuntimeState.wall_run == true,
            wall_jump = RuntimeState.wall_jump == true,
            block_wall_jetpack = RuntimeState.block_wall_jetpack == true,
            fx_enabled = RuntimeState.fx_enabled == true,
            fx_loop_active = RuntimeState.fx_loop_active == true,
            physics_loop_active = RuntimeState.physics_loop_active == true,
            cur_roll = Fx.cur_roll,
            cur_fov_boost = Fx.cur_fov_boost,
            wall_side = Fx.wall_side,
        },
        native = st and {
            loaded = Native.loaded == true,
            ok = st.ok == true,
            scan_ms = st.scan_ms,
            wallrun_enabled = st.wallrun_enabled,
            walljump_enabled = st.walljump_enabled,
            jetpack_wall_recharge_blocked = st.jetpack_wall_recharge_blocked,
            wall_test_time = st.wall_test_time,
            error = st.error,
        } or { loaded = Native.loaded == true, ok = false },
        pawn = pawnInfo,
        last_error = LastError,
    }
end

local function SetWallRun(enabled, reason)
    RuntimeState.wall_run = (enabled == true)
    ApplyNativeCVars(reason or "set_wallrun")
    Core.RecordEvent(MOD_NAME, "WallRun -> " .. (RuntimeState.wall_run and "ON" or "OFF"))
end

local function SetWallJump(enabled, reason)
    RuntimeState.wall_jump = (enabled == true)
    ApplyNativeCVars(reason or "set_walljump")
    Core.RecordEvent(MOD_NAME, "WallJump -> " .. (RuntimeState.wall_jump and "ON" or "OFF"))
end

local function ToggleFx(reason)
    RuntimeState.fx_enabled = not RuntimeState.fx_enabled
    EnsureFxLoop()
    local msg = string.format("Visuals/Audio FX -> %s", RuntimeState.fx_enabled and "ON" or "OFF")
    Log(msg .. " (" .. tostring(reason) .. ").")
    Core.RecordEvent(MOD_NAME, msg)
    return msg
end

local function ReloadAll(reason)
    LoadConfig()
    ApplyNativeCVars(reason or "reload")
    EnsureFxLoop()
    EnsurePhysicsLoop()
    if Config.custom_physics and Config.custom_physics.enabled then
        ApplyPhysicsPass(reason or "reload")
    end
    return string.format("wr=%s, wj=%s, fx=%s",
        RuntimeState.wall_run and "on" or "off",
        RuntimeState.wall_jump and "on" or "off",
        RuntimeState.fx_enabled and "on" or "off")
end

local function FormatWallRunStatus()
    return string.format("WallRun=%s | WallJump=%s | FX=%s | BlockWallJetpack=%s",
        RuntimeState.wall_run and "ON" or "OFF",
        RuntimeState.wall_jump and "ON" or "OFF",
        RuntimeState.fx_enabled and "ON" or "OFF",
        RuntimeState.block_wall_jetpack and "ON" or "OFF")
end

local function HandleWallRunCommand(args)
    local sub = (args and args[1] and tostring(args[1]):lower()) or "status"
    if sub == "on" then
        SetWallRun(true, "command /wallrun on")
        Core.ChatLocal(MOD_NAME, "WallRun -> ON", { always_show = true })
    elseif sub == "off" then
        SetWallRun(false, "command /wallrun off")
        Core.ChatLocal(MOD_NAME, "WallRun -> OFF", { always_show = true })
    elseif sub == "toggle" then
        SetWallRun(not RuntimeState.wall_run, "command /wallrun toggle")
        Core.ChatLocal(MOD_NAME, "WallRun -> " .. (RuntimeState.wall_run and "ON" or "OFF"), { always_show = true })
    elseif sub == "fx" then
        local msg = ToggleFx("command /wallrun fx")
        Core.ChatLocal(MOD_NAME, msg, { always_show = true })
    elseif sub == "jetpack" or sub == "jp" then
        RuntimeState.block_wall_jetpack = not RuntimeState.block_wall_jetpack
        ApplyNativeCVars("command /wallrun jetpack")
        local msg = "Block Jetpack Wall Recharge -> " .. (RuntimeState.block_wall_jetpack and "ON" or "OFF")
        Core.RecordEvent(MOD_NAME, msg)
        Core.ChatLocal(MOD_NAME, msg, { always_show = true })
    elseif sub == "status" or sub == "" then
        Core.ChatLocal(MOD_NAME, FormatWallRunStatus(), { always_show = true })
    else
        Core.ChatLocal(MOD_NAME, "Usage: /wallrun [on|off|toggle|status|fx|jetpack]", { always_show = true })
    end
end

local function HandleWallJumpCommand(args)
    local sub = (args and args[1] and tostring(args[1]):lower()) or "toggle"
    if sub == "on" then
        SetWallJump(true, "command /walljump on")
        Core.ChatLocal(MOD_NAME, "WallJump -> ON", { always_show = true })
    elseif sub == "off" then
        SetWallJump(false, "command /walljump off")
        Core.ChatLocal(MOD_NAME, "WallJump -> OFF", { always_show = true })
    elseif sub == "toggle" or sub == "" then
        SetWallJump(not RuntimeState.wall_jump, "command /walljump toggle")
        Core.ChatLocal(MOD_NAME, "WallJump -> " .. (RuntimeState.wall_jump and "ON" or "OFF"), { always_show = true })
    else
        Core.ChatLocal(MOD_NAME, "Usage: /walljump [on|off|toggle]", { always_show = true })
    end
end

--------------------------------------------------------------------------------
-- 6. Reborn Core Registration, Optional Toggle Hotkey & Startup
--------------------------------------------------------------------------------

LoadConfig()

Core.RegisterCommand(MOD_NAME, "wallrun", HandleWallRunCommand, {
    usage = "/wallrun [on|off|toggle|status|fx|jetpack]",
    description = "Toggle or inspect WallRun, FX, and wall jetpack recharge block",
})

Core.RegisterCommand(MOD_NAME, "walljump", HandleWallJumpCommand, {
    usage = "/walljump [on|off|toggle]",
    description = "Toggle WallJump on or off",
})

Core.RegisterReload(MOD_NAME, function(reason)
    return ReloadAll(reason or "reload")
end)

Core.RegisterInspect(MOD_NAME, function()
    return BuildInspectSnapshot()
end)

local function RegisterDebouncedKey(keyName, tag, fn)
    if type(keyName) ~= "string" or #Core.Trim(keyName) == 0 then return end
    local kc = Core.ResolveKeyEnum(keyName)
    if not kc then return end
    pcall(function()
        RegisterKeyBind(kc, function()
            ExecuteInGameThread(function()
                if Core.IsChatInputFocused() then return end
                local now = os.clock()
                if (now - (RuntimeState.last_hotkey_clock[tag] or -10)) < 0.30 then return end
                RuntimeState.last_hotkey_clock[tag] = now
                pcall(fn)
            end)
        end)
    end)
end

if Config.enable_toggle_hotkey then
    RegisterDebouncedKey(Config.toggle_hotkey, "toggle", function()
        local nextState = not (RuntimeState.wall_run and RuntimeState.wall_jump)
        RuntimeState.wall_run = nextState
        RuntimeState.wall_jump = nextState
        ApplyNativeCVars("hotkey toggle")
        Core.RecordEvent(MOD_NAME, "Hotkey toggled WallRun & WallJump -> " .. (nextState and "ON" or "OFF"))
        Core.ChatLocal(MOD_NAME, "WallRun & WallJump -> " .. (nextState and "ON" or "OFF"))
    end)
end

Core.OnWorldTransition(MOD_NAME, function()
    ResetFxPawnCache(nil)
    Fx.cam_modes_base = {}
    RuntimeState.patched_cmcs = {}
end)

Core.DelayGameThread(500, function()
    local ok, err = pcall(function()
        ApplyNativeCVars("startup")
        EnsureFxLoop()
        EnsurePhysicsLoop()
    end)
    if not ok then
        LastError = "Startup error: " .. tostring(err)
        Log("ERROR in startup: " .. tostring(err))
        Core.RecordEvent(MOD_NAME, LastError)
    end
end)

Core.RecordEvent(MOD_NAME, "Initialized", {
    wall_run = RuntimeState.wall_run,
    wall_jump = RuntimeState.wall_jump,
    fx = RuntimeState.fx_enabled,
})

Log(string.format(
    "Ready (enabled=%s, wall_run=%s, wall_jump=%s, fx=%s, custom_physics=%s | /wallrun, /walljump, /reload WallRun, /inspect WallRun).",
    tostring(Config.enabled ~= false),
    tostring(RuntimeState.wall_run),
    tostring(RuntimeState.wall_jump),
    tostring(RuntimeState.fx_enabled),
    tostring(Config.custom_physics and Config.custom_physics.enabled == true)
))
