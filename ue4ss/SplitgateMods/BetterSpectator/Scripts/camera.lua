-- ============================================================================
-- BetterSpectator v2 Module: camera.lua
-- Handles:
--   1) Instant unlimited-slot switching (`1`-`8`, `Ctrl+1`-`8`, `Alt+1`-`8`, `/spec`)
--      without fighting native SGAR controls (F Free-Cam, LMB/RMB, WASD, Q/E, Shift/Ctrl, F1-F8, H)
--   2) Player-Locked Third-Person Camera (`V`: cycles 1P -> 3P Orbit -> 3P Follow -> 1P)
--      and seamless 3P lock release if native `F` Free-Cam is pressed
--   3) Saved Per-Map Camera Bookmarks (`cameras/<MapKey>.json`, works for BOTH
--      Official Maps AND Custom / Lab / MapLoader maps via MapContentDefinition!)
--      with smooth view interpolation and zero gameplay disk I/O
--   4) Optional Free-Cam base speed multiplier (`+`/`-` or `/spec speed`)
--   5) Optional Spectator-Only FOV (`spectator_fov`) strictly restored on exit
-- ============================================================================

local Camera = {}

local DEG2RAD = math.pi / 180.0

local function Clamp(v, lo, hi)
    if v < lo then return lo end
    if v > hi then return hi end
    return v
end

local function _readVec3Fields(v) return v.X, v.Y, v.Z end
local function _readRot3Fields(r) return r.Pitch, r.Yaw, r.Roll end

local function ReadVec3(v)
    if v == nil then return nil end
    local ok, x, y, z = pcall(_readVec3Fields, v)
    if ok and type(x) == "number" and type(y) == "number" and type(z) == "number" then
        return x, y, z
    end
    return nil
end

local function ReadRot3(r)
    if r == nil then return nil end
    local ok, p, y, ro = pcall(_readRot3Fields, r)
    if ok and type(p) == "number" and type(y) == "number" and type(ro) == "number" then
        return p, y, ro
    end
    return nil
end

local function NormalizeAngle180(deg)
    local a = deg % 360.0
    if a > 180.0 then a = a - 360.0 end
    return a
end

local function LerpAngle(a, b, alpha)
    local diff = NormalizeAngle180(b - a)
    return a + diff * alpha
end

--------------------------------------------------------------------------------
-- 1. SpectatorPawn, ViewTarget & Mode Inspection Helpers
--------------------------------------------------------------------------------

local function GetSpectatorPawnAndMovement(Core, pc)
    if not Core.IsValidObj(pc) then return nil, nil end
    local sp = Core.SafeGet(pc, "SpectatorPawn")
    if not Core.IsValidObj(sp) then
        local okS, res = Core.SafeCall(pc, "GetSpectatorPawn")
        if okS and Core.IsValidObj(res) then sp = res end
    end
    if not Core.IsValidObj(sp) then
        local p = Core.SafeGet(pc, "AcknowledgedPawn") or Core.SafeGet(pc, "Pawn")
        if Core.IsValidObj(p) then
            if Core.IsA(p, "/Script/Engine.SpectatorPawn") or Core.IsA(p, "/Script/GameFramework1047.GF1047FlyingPawn") then
                sp = p
            end
        end
    end
    if not Core.IsValidObj(sp) then return nil, nil end

    local move = Core.SafeGet(sp, "MovementComponent")
        or Core.SafeGet(sp, "SpectatorPawnMovementComponent")
    if not Core.IsValidObj(move) then
        local okM, mc = Core.SafeCall(sp, "GetMovementComponent")
        if okM and Core.IsValidObj(mc) then move = mc end
    end
    return sp, Core.IsValidObj(move) and move or nil
end

local function GetCurrentViewTarget(Core, pc)
    if not Core.IsValidObj(pc) then return nil end
    local okVT, vt = Core.SafeCall(pc, "GetViewTarget")
    if okVT and Core.IsValidObj(vt) then return vt end
    return nil
end

function Camera.IsInNativeFreeCam(ctx)
    local Core = ctx.Core
    if ctx.state.thirdperson_active then return false end
    local pc = ctx.GetLocalPC()
    local vt = GetCurrentViewTarget(Core, pc)
    if not Core.IsValidObj(vt) then return false end
    return ctx.Slots.IsSpectatorPawn(Core, vt)
end

function Camera.GetCameraModeName(ctx)
    if not ctx.state.is_spectating then return "inactive" end
    if ctx.state.thirdperson_active then
        local m = tostring(ctx.config.thirdperson_mode or "orbit"):lower()
        return (m == "follow") and "3p_follow" or "3p_orbit"
    end
    if ctx.state.bookmark_blend_active then return "bookmark" end
    if Camera.IsInNativeFreeCam(ctx) then return "freecam" end
    return "1p"
end

local function SetViewTargetSafe(ctx, pc, targetActor, blendTime, lockAutoManage)
    local Core = ctx.Core
    if not Core.IsValidObj(pc) or not Core.IsValidObj(targetActor) then return false end

    if lockAutoManage then
        if ctx.state.orig_auto_manage_camera == nil then
            ctx.state.orig_auto_manage_camera = Core.SafeGet(pc, "bAutoManageActiveCameraTarget")
        end
        Core.SafeSet(pc, "bAutoManageActiveCameraTarget", false)
    elseif ctx.state.orig_auto_manage_camera ~= nil then
        Core.SafeSet(pc, "bAutoManageActiveCameraTarget", ctx.state.orig_auto_manage_camera)
        ctx.state.orig_auto_manage_camera = nil
    end

    local bt = math.max(0.0, tonumber(blendTime) or 0.0)
    local ok = Core.SafeCall(pc, "SetViewTargetWithBlend", targetActor, bt, 0, 0.0, false)
    if not ok then
        ok = Core.SafeCall(pc, "SetViewTargetWithBlend", targetActor, bt)
    end
    if not ok then
        ok = Core.SafeCall(pc, "SetViewTarget", targetActor)
    end
    return ok == true
end

local function StopBookmarkBlend(ctx)
    ctx.state.bookmark_blend_active = false
    if ctx.state.bookmark_blend_handle ~= nil and type(CancelDelayedAction) == "function" then
        pcall(CancelDelayedAction, ctx.state.bookmark_blend_handle)
    end
    ctx.state.bookmark_blend_handle = nil
end

--------------------------------------------------------------------------------
-- 2. Player-Locked Third-Person Chase / Orbit Camera (`V`)
--------------------------------------------------------------------------------

-- Reusable scratch tables for the per-frame 3P / bookmark loop (0 allocations per frame!)
local _tpLoc = { X = 0.0, Y = 0.0, Z = 0.0 }
local _tpRot = { Pitch = 0.0, Yaw = 0.0, Roll = 0.0 }
local _tpEmptyHit = {}

local function RotationToForwardRight(pitchDeg, yawDeg)
    local sp = math.sin(pitchDeg * DEG2RAD)
    local cp = math.cos(pitchDeg * DEG2RAD)
    local sy = math.sin(yawDeg * DEG2RAD)
    local cy = math.cos(yawDeg * DEG2RAD)
    return cp * cy, cp * sy, sp, -sy, cy, 0.0
end

local function ResolveLockedEntry(ctx)
    local Core = ctx.Core
    if ctx.state.locked_ps_addr and #ctx.state.locked_ps_addr > 0 then
        local e = (ctx.state.players_by_addr or {})[ctx.state.locked_ps_addr]
        if e and Core.IsValidObj(e.ps) then
            if not Core.IsValidObj(e.pawn) then
                local p = ctx.Slots.ResolvePawnForPS(Core, e.ps)
                if ctx.Slots.IsCharacterPawn(Core, p) then
                    e.pawn = p
                    e.pawn_addr = Core.GetAddressKey(p)
                end
            end
            return e
        end
    end

    local pc = ctx.GetLocalPC()
    local vt = GetCurrentViewTarget(Core, pc)
    if Core.IsValidObj(vt) and ctx.Slots.IsCharacterPawn(Core, vt) then
        local e = ctx.Slots.FindEntryByPawn(ctx, vt)
        if e then
            ctx.state.locked_ps_addr = e.ps_addr
            ctx.state.locked_slot = e.slot
            ctx.state.locked_pawn_addr = Core.GetAddressKey(vt)
            return e
        end
    end

    for _, cand in ipairs(ctx.Slots.GetOrderedSlots(ctx)) do
        if cand and Core.IsValidObj(cand.pawn) then
            ctx.state.locked_ps_addr = cand.ps_addr
            ctx.state.locked_slot = cand.slot
            ctx.state.locked_pawn_addr = Core.GetAddressKey(cand.pawn)
            return cand
        end
    end
    return nil
end

local function UpdateThirdPersonFrame(ctx)
    local Core = ctx.Core
    if not ctx.state.is_spectating or not ctx.state.thirdperson_active then
        ctx.state.tp_loop_active = false
        return true
    end

    local pc = ctx.GetLocalPC()
    if not Core.IsValidObj(pc) then return false end

    local sp = ctx.state.tp_locked_sp
    local move = ctx.state.tp_locked_move
    if not Core.IsValidObj(sp) then
        sp, move = GetSpectatorPawnAndMovement(Core, pc)
        if not Core.IsValidObj(sp) then return false end
    end

    local entry = ResolveLockedEntry(ctx)
    if not entry or not Core.IsValidObj(entry.pawn) then return false end
    local targetPawn = entry.pawn

    local vt = GetCurrentViewTarget(Core, pc)
    if not Core.IsValidObj(vt) or Core.GetAddressKey(vt) ~= Core.GetAddressKey(sp) then
        SetViewTargetSafe(ctx, pc, sp, 0.0, true)
    end

    local okL, locObj = Core.SafeCall(targetPawn, "K2_GetActorLocation")
    local tx, ty, tz = ReadVec3(okL and locObj or nil)
    if not tx then return false end

    local mode = tostring(ctx.config.thirdperson_mode or "orbit"):lower()
    local pitch, yaw = nil, nil

    if mode == "follow" then
        local okAR, aimRot = Core.SafeCall(targetPawn, "GetBaseAimRotation")
        local ap, ay = ReadRot3(okAR and aimRot or nil)
        if not ap then
            local okR, actRot = Core.SafeCall(targetPawn, "K2_GetActorRotation")
            ap, ay = ReadRot3(okR and actRot or nil)
        end
        if ap and ay then
            pitch = Clamp(NormalizeAngle180(ap), -65.0, 65.0)
            yaw = ay
            _tpRot.Pitch, _tpRot.Yaw, _tpRot.Roll = pitch, yaw, 0.0
            Core.SafeCall(pc, "SetControlRotation", _tpRot)
        end
    else
        local okCR, ctrlRot = Core.SafeCall(pc, "GetControlRotation")
        local cp, cy = ReadRot3(okCR and ctrlRot or nil)
        if cp and cy then
            pitch = Clamp(NormalizeAngle180(cp), -75.0, 75.0)
            yaw = cy
        end
    end

    if not pitch or not yaw then return false end

    local dist = Clamp(tonumber(ctx.config.thirdperson_distance) or 240.0, 80.0, 800.0)
    local shoulder = tonumber(ctx.config.thirdperson_shoulder_offset) or 45.0
    local height = tonumber(ctx.config.thirdperson_height_offset) or 75.0

    local fx, fy, fz, rx, ry, rz = RotationToForwardRight(pitch, yaw)
    _tpLoc.X = tx - (fx * dist) + (rx * shoulder)
    _tpLoc.Y = ty - (fy * dist) + (ry * shoulder)
    _tpLoc.Z = (tz + height) - (fz * dist) + (rz * shoulder)
    _tpRot.Pitch, _tpRot.Yaw, _tpRot.Roll = pitch, yaw, 0.0

    if Core.IsValidObj(move) then
        Core.SafeCall(move, "StopMovementImmediately")
    end

    Core.SafeCall(sp, "K2_SetActorLocation", _tpLoc, false, _tpEmptyHit, true)
    Core.SafeCall(sp, "K2_SetActorRotation", _tpRot, true)
    return false
end

local function SetThirdPersonPawnLockState(ctx, pc, sp, move, locked)
    local Core = ctx.Core
    if locked then
        if Core.IsValidObj(move) and ctx.state.tp_locked_move == nil then
            ctx.state.tp_locked_move = move
            Core.SafeCall(move, "StopMovementImmediately")
            Core.SafeCall(move, "SetComponentTickEnabled", false)
        end
        if Core.IsValidObj(sp) and ctx.state.tp_locked_sp == nil then
            ctx.state.tp_locked_sp = sp
            local origCol = Core.SafeGet(sp, "bActorEnableCollision")
            local origRep = Core.SafeGet(sp, "bReplicateMovement")
            ctx.state.tp_orig_sp_col = (origCol == true or origCol == 1)
            ctx.state.tp_orig_sp_rep = (origRep == true or origRep == 1)
            Core.SafeCall(sp, "SetActorEnableCollision", false)
            Core.SafeSet(sp, "bReplicateMovement", false)
        end
        if Core.IsValidObj(pc) and not ctx.state.tp_ignored_move_input then
            ctx.state.tp_ignored_move_input = true
            Core.SafeCall(pc, "SetIgnoreMoveInput", true)
        end
    else
        if Core.IsValidObj(ctx.state.tp_locked_move) then
            Core.SafeCall(ctx.state.tp_locked_move, "SetComponentTickEnabled", true)
        elseif Core.IsValidObj(move) then
            Core.SafeCall(move, "SetComponentTickEnabled", true)
        end
        ctx.state.tp_locked_move = nil

        local restoreSp = Core.IsValidObj(ctx.state.tp_locked_sp) and ctx.state.tp_locked_sp or sp
        if Core.IsValidObj(restoreSp) then
            if ctx.state.tp_orig_sp_col ~= nil then
                Core.SafeCall(restoreSp, "SetActorEnableCollision", ctx.state.tp_orig_sp_col)
            end
            if ctx.state.tp_orig_sp_rep ~= nil then
                Core.SafeSet(restoreSp, "bReplicateMovement", ctx.state.tp_orig_sp_rep)
            end
        end
        ctx.state.tp_locked_sp = nil
        ctx.state.tp_orig_sp_col = nil
        ctx.state.tp_orig_sp_rep = nil

        if ctx.state.tp_ignored_move_input and Core.IsValidObj(pc) then
            Core.SafeCall(pc, "SetIgnoreMoveInput", false)
        end
        ctx.state.tp_ignored_move_input = false
    end
end

local function EnsureThirdPersonLoop(ctx)
    if ctx.state.tp_loop_active then return end
    ctx.state.tp_loop_active = true

    if type(LoopInGameThreadWithDelay) == "function" then
        local handle = nil
        handle = LoopInGameThreadWithDelay(1, function()
            local ok, shouldStop = pcall(UpdateThirdPersonFrame, ctx)
            if not ok or shouldStop == true then
                ctx.state.tp_loop_active = false
                if handle ~= nil and type(CancelDelayedAction) == "function" then
                    pcall(CancelDelayedAction, handle)
                end
                return true
            end
            return false
        end)
        ctx.state.tp_loop_handle = handle
    else
        ctx.Core.LoopGameThread(1, function()
            return UpdateThirdPersonFrame(ctx)
        end, { no_stagger = true })
    end
end

function Camera.ExitThirdPerson(ctx, returnToPlayer)
    local Core = ctx.Core
    if not ctx.state.thirdperson_active then return end
    ctx.state.thirdperson_active = false
    ctx.state.tp_loop_active = false
    if ctx.state.tp_loop_handle ~= nil and type(CancelDelayedAction) == "function" then
        pcall(CancelDelayedAction, ctx.state.tp_loop_handle)
    end
    ctx.state.tp_loop_handle = nil

    local pc = ctx.GetLocalPC()
    local sp, move = GetSpectatorPawnAndMovement(Core, pc)
    SetThirdPersonPawnLockState(ctx, pc, sp, move, false)

    if returnToPlayer and Core.IsValidObj(pc) then
        local entry = ResolveLockedEntry(ctx)
        if entry and Core.IsValidObj(entry.pawn) then
            SetViewTargetSafe(ctx, pc, entry.pawn, 0.0, false)
        elseif ctx.state.orig_auto_manage_camera ~= nil then
            Core.SafeSet(pc, "bAutoManageActiveCameraTarget", ctx.state.orig_auto_manage_camera)
            ctx.state.orig_auto_manage_camera = nil
        end
    elseif Core.IsValidObj(pc) and ctx.state.orig_auto_manage_camera ~= nil then
        Core.SafeSet(pc, "bAutoManageActiveCameraTarget", ctx.state.orig_auto_manage_camera)
        ctx.state.orig_auto_manage_camera = nil
    end

    if ctx.state.xray_enabled and ctx.state.is_spectating then
        ctx.XRay.ApplyAll(ctx)
    end
end

--- Called when native `F` is pressed while our custom 3P lock is active so
--- we release the SpectatorPawn cleanly and let native SGAR Free-Cam take over.
function Camera.ReleaseForNativeFreeCam(ctx)
    StopBookmarkBlend(ctx)
    if ctx.state.thirdperson_active then
        Camera.ExitThirdPerson(ctx, false)
        ctx.state.locked_ps_addr = ""
        ctx.state.locked_pawn_addr = ""
        ctx.state.locked_slot = nil
        if ctx.Director then ctx.Director.NotifyManualAction(ctx) end
        ctx.Feedback("Camera View: Free-Cam (released 3P lock)")
        return true
    end
    return false
end

local function EnterThirdPersonWithMode(ctx, modeName)
    local Core = ctx.Core
    local pc = ctx.GetLocalPC()
    if not Core.IsValidObj(pc) then return false end

    StopBookmarkBlend(ctx)
    local entry = ResolveLockedEntry(ctx)
    if not entry or not Core.IsValidObj(entry.pawn) then
        ctx.Feedback("Third-Person unavailable: no living player selected.")
        return false
    end

    local sp, move = GetSpectatorPawnAndMovement(Core, pc)
    if not Core.IsValidObj(sp) then
        ctx.Feedback("Third-Person unavailable: no SpectatorPawn active.")
        return false
    end

    ctx.config.thirdperson_mode = modeName

    local okAR, aimRot = Core.SafeCall(entry.pawn, "GetBaseAimRotation")
    local ap, ay = ReadRot3(okAR and aimRot or nil)
    if not ap then
        local okR, actRot = Core.SafeCall(entry.pawn, "K2_GetActorRotation")
        ap, ay = ReadRot3(okR and actRot or nil)
    end
    if ap and ay then
        Core.SafeCall(pc, "SetControlRotation", { Pitch = Clamp(NormalizeAngle180(ap), -35.0, 20.0), Yaw = ay, Roll = 0.0 })
    end

    ctx.state.locked_ps_addr = entry.ps_addr
    ctx.state.locked_slot = entry.slot
    ctx.state.locked_pawn_addr = Core.GetAddressKey(entry.pawn)
    ctx.state.thirdperson_active = true

    SetThirdPersonPawnLockState(ctx, pc, sp, move, true)
    SetViewTargetSafe(ctx, pc, sp, 0.0, true)
    UpdateThirdPersonFrame(ctx)
    EnsureThirdPersonLoop(ctx)

    if ctx.state.xray_enabled and ctx.state.is_spectating then
        ctx.XRay.ApplyAll(ctx)
    end

    local modeLabel = (modeName == "follow") and "Follow" or "Orbit"
    ctx.Feedback(string.format("Camera View: Third-Person (%s) -> [%s] %s",
        modeLabel, entry.slot_label or "?", entry.base_name))
    return true
end

--- Cycles 1P -> 3P Orbit -> 3P Follow -> 1P (when `thirdperson_cycle_modes` is true)
--- or toggles 1P <-> configured 3P mode (when false).
function Camera.ToggleThirdPerson(ctx)
    if ctx.Director then ctx.Director.NotifyManualAction(ctx) end

    local cycle = (ctx.config.thirdperson_cycle_modes ~= false)
    if not ctx.state.thirdperson_active then
        local startMode = cycle and "orbit" or tostring(ctx.config.thirdperson_mode or "orbit"):lower()
        return EnterThirdPersonWithMode(ctx, startMode)
    end

    if cycle and tostring(ctx.config.thirdperson_mode or "orbit"):lower() == "orbit" then
        ctx.config.thirdperson_mode = "follow"
        local entry = ResolveLockedEntry(ctx)
        local who = entry and string.format(" -> [%s] %s", entry.slot_label or "?", entry.base_name) or ""
        ctx.Feedback("Camera View: Third-Person (Follow)" .. who)
        return true
    end

    Camera.ExitThirdPerson(ctx, true)
    local entry = ResolveLockedEntry(ctx)
    local who = entry and string.format(" -> [%s] %s", entry.slot_label or "?", entry.base_name) or ""
    ctx.Feedback("Camera View: First-Person" .. who)
    return true
end

function Camera.EnterFreeCam(ctx)
    local Core = ctx.Core
    local pc = ctx.GetLocalPC()
    if not Core.IsValidObj(pc) then return false end

    StopBookmarkBlend(ctx)
    if ctx.state.thirdperson_active then
        Camera.ExitThirdPerson(ctx, false)
    end
    local sp = GetSpectatorPawnAndMovement(Core, pc)
    if not Core.IsValidObj(sp) then
        ctx.Feedback("Free-Cam unavailable: no SpectatorPawn active.")
        return false
    end

    ctx.state.locked_ps_addr = ""
    ctx.state.locked_pawn_addr = ""
    ctx.state.locked_slot = nil
    if ctx.Director then ctx.Director.NotifyManualAction(ctx) end

    SetViewTargetSafe(ctx, pc, sp, 0.0, false)
    if ctx.state.xray_enabled and ctx.state.is_spectating then
        ctx.XRay.ApplyAll(ctx)
    end
    ctx.Feedback("Camera View: Free-Cam")
    return true
end

--------------------------------------------------------------------------------
-- 3. Unlimited View Target Switching, Cycling & Team Jump
--------------------------------------------------------------------------------

function Camera.SwitchToEntry(ctx, entry, isManual, customPrefix)
    local Core = ctx.Core
    if not entry or not Core.IsValidObj(entry.ps) then
        ctx.Feedback("Target player is no longer valid.")
        return false
    end

    local pc = ctx.GetLocalPC()
    if not Core.IsValidObj(pc) then return false end

    StopBookmarkBlend(ctx)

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

    if not Core.IsValidObj(pawn) then
        ctx.Feedback(string.format("[%s] %s (%s) is currently dead/respawning.",
            entry.slot_label or "?", entry.base_name, entry.team_label))
        return false
    end

    ctx.state.locked_ps_addr = entry.ps_addr
    ctx.state.locked_slot = entry.slot
    ctx.state.locked_pawn_addr = Core.GetAddressKey(pawn)
    ctx.state.dead_target_since = nil

    if isManual then
        if ctx.Director then ctx.Director.NotifyManualAction(ctx) end
    else
        ctx.state.last_auto_switch_clock = os.clock()
    end

    if ctx.state.thirdperson_active then
        local okAR, aimRot = Core.SafeCall(pawn, "GetBaseAimRotation")
        local ap, ay = ReadRot3(okAR and aimRot or nil)
        if ap and ay then
            Core.SafeCall(pc, "SetControlRotation", { Pitch = Clamp(NormalizeAngle180(ap), -35.0, 20.0), Yaw = ay, Roll = 0.0 })
        end
        UpdateThirdPersonFrame(ctx)
        EnsureThirdPersonLoop(ctx)
    else
        local blendTime = tonumber(ctx.config.switch_blend_time) or 0.0
        local ok = SetViewTargetSafe(ctx, pc, pawn, blendTime, false)
        if not ok then
            ctx.Log("WARNING: SetViewTargetWithBlend failed for " .. tostring(entry.base_name))
            return false
        end
    end

    if ctx.state.xray_enabled and ctx.state.is_spectating then
        ctx.XRay.ApplyAll(ctx)
    end

    local tag = customPrefix and (customPrefix .. " ") or ""
    local viewSuffix = ""
    if ctx.state.thirdperson_active then
        viewSuffix = (tostring(ctx.config.thirdperson_mode or "orbit"):lower() == "follow") and " [3P-Follow]" or " [3P-Orbit]"
    end
    ctx.Feedback(string.format("%s[%s] %s (%s)%s",
        tag, entry.slot_label or "?", entry.base_name, entry.team_label, viewSuffix))
    return true
end

function Camera.SwitchToSlot(ctx, slotNum, isManual)
    local entry = ctx.Slots.GetSlot(ctx, slotNum)
    if not entry then
        ctx.Slots.Refresh(ctx)
        entry = ctx.Slots.GetSlot(ctx, slotNum)
    end
    if not entry then
        ctx.Feedback(string.format("Slot [%s] (#%d) is empty.",
            ctx.Slots.FormatSlotLabel(slotNum), tonumber(slotNum) or 0))
        return false
    end
    return Camera.SwitchToEntry(ctx, entry, isManual, nil)
end

function Camera.SwitchNextPrev(ctx, delta)
    ctx.Slots.Refresh(ctx)
    local ordered = ctx.Slots.GetOrderedSlots(ctx)
    if #ordered == 0 then
        ctx.Feedback("No active players to switch to.")
        return false
    end

    local curIdx = 0
    for i, e in ipairs(ordered) do
        if e.ps_addr == ctx.state.locked_ps_addr then
            curIdx = i
            break
        end
    end

    local step = (delta >= 0) and 1 or -1
    -- Prefer living players first, wrap around cleanly
    for attempt = 1, #ordered do
        local idx = ((curIdx - 1 + (attempt * step)) % #ordered) + 1
        local cand = ordered[idx]
        if cand and cand.is_alive and ctx.Core.IsValidObj(cand.pawn) then
            return Camera.SwitchToEntry(ctx, cand, true, nil)
        end
    end

    ctx.Feedback("No living player available.")
    return false
end

function Camera.SwitchToTeam(ctx, teamBucket)
    local tb = tonumber(teamBucket)
    if not tb then
        ctx.Feedback("Usage: /spec team <1|2>")
        return false
    end
    ctx.Slots.Refresh(ctx)
    local ordered = ctx.Slots.GetOrderedSlots(ctx)
    local teamEntries = {}
    for _, e in ipairs(ordered) do
        if e.team_bucket == tb and e.is_alive and ctx.Core.IsValidObj(e.pawn) then
            teamEntries[#teamEntries + 1] = e
        end
    end
    if #teamEntries == 0 then
        ctx.Feedback(string.format("No living player on Team %d.", tb))
        return false
    end

    local pickIdx = 1
    for i, e in ipairs(teamEntries) do
        if e.ps_addr == ctx.state.locked_ps_addr then
            pickIdx = (i % #teamEntries) + 1
            break
        end
    end
    return Camera.SwitchToEntry(ctx, teamEntries[pickIdx], true, nil)
end

--------------------------------------------------------------------------------
-- 4. Free-Cam Base Speed Multiplier (`+`/`-`, `/spec speed`)
--    Only applies in Free-Cam; strictly restores baseline on spectator exit!
--------------------------------------------------------------------------------

function Camera.ApplyFreeCamSpeed(ctx, mult, showFeedback)
    local Core = ctx.Core
    local pc = ctx.GetLocalPC()
    local _, move = GetSpectatorPawnAndMovement(Core, pc)
    if not Core.IsValidObj(move) then return false end

    local minS = tonumber(ctx.config.freecam_speed_min) or 0.25
    local maxS = tonumber(ctx.config.freecam_speed_max) or 4.0
    local clamped = Clamp(tonumber(mult) or 1.0, minS, maxS)
    clamped = math.floor(clamped * 100.0 + 0.5) / 100.0

    local addr = Core.GetAddressKey(move)
    local base = ctx.state.freecam_speed_base
    if not base or base.addr ~= addr then
        local origMax = Core.SafeGet(move, "MaxSpeed")
        local origAcc = Core.SafeGet(move, "Acceleration")
        local origDec = Core.SafeGet(move, "Deceleration")
        base = {
            addr = addr,
            move = move,
            max_speed = (type(origMax) == "number" and origMax > 0) and origMax or 1200.0,
            accel = (type(origAcc) == "number" and origAcc > 0) and origAcc or 4000.0,
            decel = (type(origDec) == "number" and origDec > 0) and origDec or 8000.0,
        }
        ctx.state.freecam_speed_base = base
    end

    ctx.state.freecam_speed_mult = clamped
    Core.SafeSet(move, "MaxSpeed", base.max_speed * clamped)
    Core.SafeSet(move, "Acceleration", base.accel * math.max(0.5, clamped))
    Core.SafeSet(move, "Deceleration", base.decel * math.max(0.5, clamped))

    if showFeedback then
        ctx.Feedback(string.format("Free-Cam Fly Speed: %.2fx", clamped))
    end
    return true
end

function Camera.AdjustFreeCamSpeed(ctx, direction)
    if not Camera.IsInNativeFreeCam(ctx) then return false end
    local step = tonumber(ctx.config.freecam_speed_step) or 0.25
    local cur = tonumber(ctx.state.freecam_speed_mult) or tonumber(ctx.config.freecam_speed_default) or 1.0
    local nextVal = cur + ((direction >= 0) and step or -step)
    return Camera.ApplyFreeCamSpeed(ctx, nextVal, true)
end

function Camera.RestoreFreeCamSpeed(ctx)
    local Core = ctx.Core
    local base = ctx.state.freecam_speed_base
    if base and Core.IsValidObj(base.move) then
        Core.SafeSet(base.move, "MaxSpeed", base.max_speed)
        Core.SafeSet(base.move, "Acceleration", base.accel)
        Core.SafeSet(base.move, "Deceleration", base.decel)
    end
    ctx.state.freecam_speed_base = nil
    ctx.state.freecam_speed_mult = tonumber(ctx.config.freecam_speed_default) or 1.0
end

--------------------------------------------------------------------------------
-- 5. Optional Spectator-Only FOV (`spectator_fov`, 0 = disabled/vanilla)
--------------------------------------------------------------------------------

function Camera.ApplySpectatorFOV(ctx, fovValue, showFeedback)
    local Core = ctx.Core
    local fov = tonumber(fovValue)
    if fov == nil then fov = tonumber(ctx.config.spectator_fov) or 0.0 end

    if fov <= 0.0 or not ctx.state.is_spectating then
        Camera.RestoreSpectatorFOV(ctx)
        if showFeedback then
            ctx.Feedback("Spectator FOV: Vanilla (disabled)")
        end
        return true
    end

    fov = Clamp(fov, 60.0, 130.0)
    local pc = ctx.GetLocalPC()
    if not Core.IsValidObj(pc) then return false end
    local camMgr = Core.SafeGet(pc, "PlayerCameraManager")
    if not Core.IsValidObj(camMgr) then return false end

    if not ctx.state.fov_backup then
        local origDefault = Core.SafeGet(camMgr, "DefaultFOV")
        ctx.state.fov_backup = {
            cam_mgr = camMgr,
            orig_default_fov = (type(origDefault) == "number" and origDefault > 10.0) and origDefault or 90.0,
        }
    end

    if not Core.SafeCall(camMgr, "SetFOV", fov) then
        Core.SafeSet(camMgr, "DefaultFOV", fov)
    end
    ctx.state.spectator_fov_active = true
    ctx.state.spectator_fov_applied = fov

    if showFeedback then
        ctx.Feedback(string.format("Spectator FOV: %.0f", fov))
    end
    return true
end

function Camera.RestoreSpectatorFOV(ctx)
    local Core = ctx.Core
    local b = ctx.state.fov_backup
    local pc = ctx.GetLocalPC()
    local camMgr = (b and Core.IsValidObj(b.cam_mgr)) and b.cam_mgr
        or (Core.IsValidObj(pc) and Core.SafeGet(pc, "PlayerCameraManager") or nil)

    if Core.IsValidObj(camMgr) and (b ~= nil or ctx.state.spectator_fov_active) then
        Core.SafeCall(camMgr, "UnlockFOV")
        if b and type(b.orig_default_fov) == "number" then
            Core.SafeSet(camMgr, "DefaultFOV", b.orig_default_fov)
        end
    end
    ctx.state.fov_backup = nil
    ctx.state.spectator_fov_active = false
    ctx.state.spectator_fov_applied = 0.0
end

--------------------------------------------------------------------------------
-- 6. Per-Map Camera Bookmarks (Official + Custom/Lab/MapLoader Maps!)
--    Stored at: SplitgateMods/BetterSpectator/cameras/<MapKey>.json
--    ZERO gameplay disk I/O (lazy-loaded once per map, written ONLY on save/del)
--------------------------------------------------------------------------------

local function SanitizeFileToken(str)
    local s = tostring(str or ""):gsub("[^%w%-%_]", "_"):gsub("_+", "_"):gsub("^_+", ""):gsub("_+$", "")
    if #s > 64 then s = s:sub(1, 64) end
    return s
end

--- Resolves a unique, filesystem-safe map key for BOTH Official maps AND Custom/Lab/MapLoader maps.
--- Returns `mapKey, displayName`.
function Camera.ResolveMapKey(ctx)
    local Core = ctx.Core
    local gs = ctx.Engine:GetGameState(false)

    -- 1) Check MapContentDefinition (distinguishes UGC/Custom/Lab maps sharing the same base canvas!)
    if Core.IsValidObj(gs) then
        local mcd = Core.SafeGet(gs, "MapContentDefinition")
        if mcd ~= nil then
            local ugcId = Core.Trim(Core.ToLuaString(Core.SafeGet(mcd, "UgcId")))
            local saveId = Core.Trim(Core.ToLuaString(Core.SafeGet(mcd, "SaveId")))
            local fileId = Core.Trim(Core.ToLuaString(Core.SafeGet(mcd, "FileId")))
            local ugcType = Core.Trim(Core.ToLuaString(Core.SafeGet(mcd, "UgcContentType")))

            local customToken = (#ugcId > 0 and ugcId)
                or (#saveId > 0 and saveId)
                or (#fileId > 0 and fileId)
                or nil
            if customToken and #customToken > 0 then
                local clean = SanitizeFileToken(customToken)
                if #clean > 0 then
                    return "UGC_" .. clean, "Custom (" .. customToken .. ")"
                end
            end

            local assetId = Core.Trim(Core.ToLuaString(Core.SafeGet(mcd, "AssetId")))
            if #assetId > 0 and #ugcType == 0 then
                local cleanAsset = SanitizeFileToken(assetId)
                if #cleanAsset > 0 then
                    return cleanAsset, assetId
                end
            end
        end

        -- 2) Official MapData asset name
        local md = Core.SafeGet(gs, "MapData")
        if Core.IsValidObj(md) then
            local mdFull = Core.GetObjFullName(md)
            local mapToken = mdFull:match("/MAP_([A-Za-z0-9_]+)/")
                or mdFull:match("MapData_([A-Za-z0-9_]+)")
                or mdFull:match("%.([A-Za-z0-9_]+)$")
            if mapToken and #mapToken > 0 then
                local display = Core.Trim(Core.ToLuaString(Core.SafeGet(md, "MapName")))
                return SanitizeFileToken(mapToken), (#display > 0 and display or mapToken:gsub("_", " "))
            end
        end
    end

    -- 3) World path fallback
    local world = ctx.Engine:GetWorld(false)
    if Core.IsValidObj(world) then
        local full = Core.GetObjFullName(world)
        local mapToken = full:match("/MAP_([A-Za-z0-9_]+)/")
            or full:match("/([A-Za-z0-9_]+)_Main")
            or full:match("/([A-Za-z0-9_]+)%.")
        if mapToken and #mapToken > 0 then
            return SanitizeFileToken(mapToken), Core.FormatMapNameFromPath(full)
        end
    end

    return "Unknown_Map", "Unknown Map"
end

local function NormalizeBookmarkName(name)
    local s = tostring(name or ""):gsub("^%s+", ""):gsub("%s+$", "")
    s = s:gsub("[^%w%-%_]", "_")
    return s:lower()
end

function Camera.EnsureBookmarksLoaded(ctx, forceReload)
    local Core = ctx.Core
    local mapKey, mapDisplay = Camera.ResolveMapKey(ctx)
    local bm = ctx.state.bookmarks
    if not forceReload and bm and bm.map_key == mapKey and bm.loaded then
        return bm
    end

    local dir = ctx.mod_dir .. "cameras/"
    local path = dir .. mapKey .. ".json"
    local items = {}

    if Core.FileExists(path) then
        local data = Core.ReadJsonFile(path)
        if type(data) == "table" and type(data.bookmarks) == "table" then
            items = data.bookmarks
        elseif type(data) == "table" then
            -- Fallback if user hand-edited flat map
            for k, v in pairs(data) do
                if type(v) == "table" and type(v.x) == "number" then
                    items[tostring(k):lower()] = v
                end
            end
        end
    end

    ctx.state.bookmarks = {
        map_key = mapKey,
        map_display = mapDisplay,
        path = path,
        loaded = true,
        items = items,
    }
    return ctx.state.bookmarks
end

local function PersistBookmarks(ctx)
    local Core = ctx.Core
    local bm = Camera.EnsureBookmarksLoaded(ctx, false)
    local dir = ctx.mod_dir .. "cameras/"
    Core.EnsureDir(dir)
    local payload = {
        version = 1,
        map_key = bm.map_key,
        map_display = bm.map_display,
        updated_at = os.time(),
        bookmarks = bm.items or {},
    }
    return Core.WriteJsonFile(bm.path, payload)
end

local function CaptureCurrentCameraPose(ctx)
    local Core = ctx.Core
    local pc = ctx.GetLocalPC()
    if not Core.IsValidObj(pc) then return nil end

    local camMgr = Core.SafeGet(pc, "PlayerCameraManager")
    if Core.IsValidObj(camMgr) then
        local okL, loc = Core.SafeCall(camMgr, "GetCameraLocation")
        local okR, rot = Core.SafeCall(camMgr, "GetCameraRotation")
        local x, y, z = ReadVec3(okL and loc or nil)
        local p, yw, r = ReadRot3(okR and rot or nil)
        if x and p then
            return { x = x, y = y, z = z, pitch = NormalizeAngle180(p), yaw = NormalizeAngle180(yw), roll = 0.0 }
        end
    end

    local sp = GetSpectatorPawnAndMovement(Core, pc)
    if Core.IsValidObj(sp) then
        local okL, loc = Core.SafeCall(sp, "K2_GetActorLocation")
        local okR, rot = Core.SafeCall(pc, "GetControlRotation")
        local x, y, z = ReadVec3(okL and loc or nil)
        local p, yw = ReadRot3(okR and rot or nil)
        if x and p then
            return { x = x, y = y, z = z, pitch = NormalizeAngle180(p), yaw = NormalizeAngle180(yw), roll = 0.0 }
        end
    end
    return nil
end

function Camera.SaveBookmark(ctx, rawName)
    local key = NormalizeBookmarkName(rawName)
    if #key == 0 then
        ctx.Feedback("Usage: /spec cam save <1-9|name>")
        return false
    end

    local pose = CaptureCurrentCameraPose(ctx)
    if not pose then
        ctx.Feedback("Could not read current camera position.")
        return false
    end

    local bm = Camera.EnsureBookmarksLoaded(ctx, false)
    bm.items[key] = {
        name = key,
        x = math.floor(pose.x * 10 + 0.5) / 10,
        y = math.floor(pose.y * 10 + 0.5) / 10,
        z = math.floor(pose.z * 10 + 0.5) / 10,
        pitch = math.floor(pose.pitch * 100 + 0.5) / 100,
        yaw = math.floor(pose.yaw * 100 + 0.5) / 100,
    }

    local okW, errW = PersistBookmarks(ctx)
    if not okW then
        ctx.Feedback("Failed to save camera bookmark: " .. tostring(errW))
        return false
    end

    ctx.Core.RecordEvent("BetterSpectator", "bookmark_save", {
        map = bm.map_key,
        name = key,
    })
    ctx.Feedback(string.format("Saved Camera [%s] on %s (%.0f, %.0f, %.0f).",
        key, bm.map_display, pose.x, pose.y, pose.z))
    return true
end

function Camera.DeleteBookmark(ctx, rawName)
    local key = NormalizeBookmarkName(rawName)
    if #key == 0 then
        ctx.Feedback("Usage: /spec cam del <1-9|name>")
        return false
    end

    local bm = Camera.EnsureBookmarksLoaded(ctx, false)
    if not bm.items[key] then
        ctx.Feedback(string.format("Camera bookmark '%s' not found on %s.", key, bm.map_display))
        return false
    end

    bm.items[key] = nil
    PersistBookmarks(ctx)
    ctx.Feedback(string.format("Deleted Camera [%s] on %s.", key, bm.map_display))
    return true
end

function Camera.ListBookmarks(ctx)
    local bm = Camera.EnsureBookmarksLoaded(ctx, false)
    local names = {}
    for k, _ in pairs(bm.items or {}) do
        names[#names + 1] = k
    end
    table.sort(names)
    if #names == 0 then
        ctx.Feedback(string.format("No camera bookmarks saved for %s. Use /spec cam save <1-9|name> or ^ + Shift+1..9.", bm.map_display))
        return
    end
    ctx.Feedback(string.format("Cameras on %s: %s", bm.map_display, table.concat(names, ", ")))
end

function Camera.RecallBookmark(ctx, rawName)
    local Core = ctx.Core
    local key = NormalizeBookmarkName(rawName)
    if #key == 0 then
        ctx.Feedback("Usage: /spec cam <1-9|name>")
        return false
    end

    local bm = Camera.EnsureBookmarksLoaded(ctx, false)
    local target = bm.items[key]
    if not target then
        ctx.Feedback(string.format("No camera bookmark [%s] on %s.", key, bm.map_display))
        return false
    end

    local pc = ctx.GetLocalPC()
    if not Core.IsValidObj(pc) then return false end

    StopBookmarkBlend(ctx)
    if ctx.state.thirdperson_active then
        Camera.ExitThirdPerson(ctx, false)
    end

    local sp, move = GetSpectatorPawnAndMovement(Core, pc)
    if not Core.IsValidObj(sp) then
        ctx.Feedback("Camera bookmark requires an active SpectatorPawn.")
        return false
    end

    ctx.state.locked_ps_addr = ""
    ctx.state.locked_pawn_addr = ""
    ctx.state.locked_slot = nil
    if ctx.Director then ctx.Director.NotifyManualAction(ctx) end

    local startPose = CaptureCurrentCameraPose(ctx)
    local blendSec = Clamp(tonumber(ctx.config.camera_bookmark_blend_seconds) or 0.35, 0.0, 2.0)

    if Core.IsValidObj(move) then
        Core.SafeCall(move, "StopMovementImmediately")
    end

    -- Snap ViewTarget to SpectatorPawn first so movement/interpolation is visible immediately
    SetViewTargetSafe(ctx, pc, sp, 0.0, false)

    if blendSec <= 0.02 or not startPose or type(LoopInGameThreadWithDelay) ~= "function" then
        _tpLoc.X, _tpLoc.Y, _tpLoc.Z = target.x, target.y, target.z
        _tpRot.Pitch, _tpRot.Yaw, _tpRot.Roll = target.pitch, target.yaw, 0.0
        Core.SafeCall(sp, "K2_SetActorLocation", _tpLoc, false, _tpEmptyHit, true)
        Core.SafeCall(sp, "K2_SetActorRotation", _tpRot, true)
        Core.SafeCall(pc, "SetControlRotation", _tpRot)
    else
        local startClk = os.clock()
        ctx.state.bookmark_blend_active = true
        local handle = nil
        handle = LoopInGameThreadWithDelay(1, function()
            if not ctx.state.is_spectating or not ctx.state.bookmark_blend_active or not Core.IsValidObj(sp) or not Core.IsValidObj(pc) then
                ctx.state.bookmark_blend_active = false
                if handle ~= nil and type(CancelDelayedAction) == "function" then
                    pcall(CancelDelayedAction, handle)
                end
                return true
            end
            local t = Clamp((os.clock() - startClk) / blendSec, 0.0, 1.0)
            -- Smoothstep easing for cinematic broadcast feel
            local a = t * t * (3.0 - 2.0 * t)
            _tpLoc.X = startPose.x + (target.x - startPose.x) * a
            _tpLoc.Y = startPose.y + (target.y - startPose.y) * a
            _tpLoc.Z = startPose.z + (target.z - startPose.z) * a
            _tpRot.Pitch = LerpAngle(startPose.pitch, target.pitch, a)
            _tpRot.Yaw = LerpAngle(startPose.yaw, target.yaw, a)
            _tpRot.Roll = 0.0

            if Core.IsValidObj(move) then Core.SafeCall(move, "StopMovementImmediately") end
            Core.SafeCall(sp, "K2_SetActorLocation", _tpLoc, false, _tpEmptyHit, true)
            Core.SafeCall(sp, "K2_SetActorRotation", _tpRot, true)
            Core.SafeCall(pc, "SetControlRotation", _tpRot)

            if t >= 1.0 then
                ctx.state.bookmark_blend_active = false
                if handle ~= nil and type(CancelDelayedAction) == "function" then
                    pcall(CancelDelayedAction, handle)
                end
                return true
            end
            return false
        end)
        ctx.state.bookmark_blend_handle = handle
    end

    if ctx.state.xray_enabled and ctx.state.is_spectating then
        ctx.XRay.ApplyAll(ctx)
    end
    ctx.Feedback(string.format("Camera -> [%s] (%s)", key, bm.map_display))
    return true
end

function Camera.BuildBookmarkInspectSummary(ctx)
    local bm = ctx.state.bookmarks
    if not bm or not bm.loaded then
        return { map_key = "", count = 0, names = {} }
    end
    local names = {}
    for k, _ in pairs(bm.items or {}) do names[#names + 1] = k end
    table.sort(names)
    return {
        map_key = bm.map_key or "",
        map_display = bm.map_display or "",
        count = #names,
        names = names,
    }
end

--------------------------------------------------------------------------------
-- 7. Native ViewTarget Sync & Respawn Re-Lock (Zero Rubber-Banding!)
--------------------------------------------------------------------------------

function Camera.FastTick(ctx)
    local Core = ctx.Core
    if not ctx.state.is_spectating then return end

    local pc = ctx.GetLocalPC()
    if not Core.IsValidObj(pc) then return end

    if not ctx.state.thirdperson_active then
        local curVT = GetCurrentViewTarget(Core, pc)
        if Core.IsValidObj(curVT) then
            if ctx.Slots.IsSpectatorPawn(Core, curVT) then
                if #ctx.state.locked_ps_addr > 0 then
                    ctx.state.locked_ps_addr = ""
                    ctx.state.locked_pawn_addr = ""
                    ctx.state.locked_slot = nil
                end
            elseif ctx.Slots.IsCharacterPawn(Core, curVT) then
                local vtAddr = Core.GetAddressKey(curVT)
                if vtAddr ~= ctx.state.locked_pawn_addr then
                    local synced = ctx.Slots.FindEntryByPawn(ctx, curVT)
                    if synced then
                        ctx.state.locked_ps_addr = synced.ps_addr
                        ctx.state.locked_slot = synced.slot
                        ctx.state.locked_pawn_addr = vtAddr
                        if ctx.Director then ctx.Director.NotifyManualAction(ctx) end
                    end
                end
            end
        elseif #ctx.state.locked_ps_addr > 0 then
            local lockedEntry = (ctx.state.players_by_addr or {})[ctx.state.locked_ps_addr]
            if lockedEntry and Core.IsValidObj(lockedEntry.ps) then
                local newPawn = ctx.Slots.ResolvePawnForPS(Core, lockedEntry.ps)
                if ctx.Slots.IsCharacterPawn(Core, newPawn) then
                    lockedEntry.pawn = newPawn
                    lockedEntry.pawn_addr = Core.GetAddressKey(newPawn)
                    ctx.state.locked_pawn_addr = lockedEntry.pawn_addr
                    SetViewTargetSafe(ctx, pc, newPawn, tonumber(ctx.config.switch_blend_time) or 0.0, false)
                end
            end
        end
    end
end

function Camera.CleanupOnSpectatorExit(ctx)
    local Core = ctx.Core
    StopBookmarkBlend(ctx)
    Camera.ExitThirdPerson(ctx, false)
    Camera.RestoreFreeCamSpeed(ctx)
    Camera.RestoreSpectatorFOV(ctx)

    local pc = ctx.GetLocalPC()
    if Core.IsValidObj(pc) and ctx.state.orig_auto_manage_camera ~= nil then
        Core.SafeSet(pc, "bAutoManageActiveCameraTarget", ctx.state.orig_auto_manage_camera)
    end

    ctx.state.orig_auto_manage_camera = nil
    ctx.state.thirdperson_active = false
    ctx.state.tp_loop_active = false
    ctx.state.locked_ps_addr = ""
    ctx.state.locked_pawn_addr = ""
    ctx.state.locked_slot = nil
    ctx.state.dead_target_since = nil
end

return Camera
