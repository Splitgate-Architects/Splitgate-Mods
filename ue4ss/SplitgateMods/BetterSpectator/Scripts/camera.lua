-- ============================================================================
-- BetterSpectator Module: camera.lua
-- Handles:
--   1) Instant player switching (`1`-`8`, `/spec`, `!spec`) via SetViewTargetWithBlend
--      without fighting native SGAR Free-Cam (`F`), LMB/RMB, or F1-F8!
--   2) Player-Locked Third-Person Camera (`V`) using SpectatorPawn chase/orbit
--      positioning per render frame (ZERO weapon-hiding bugs, ZERO WASD needed!)
--   3) Auto-Director (`G`) monitoring real-time health/armor/damage/score deltas
--      to cut to players actively taking or dealing damage after idle timeout
-- ============================================================================

local Camera = {}

local DEG2RAD = math.pi / 180.0

--------------------------------------------------------------------------------
-- 1. SpectatorPawn & ViewTarget Helpers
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
            local okS, isS = pcall(function() return p:IsA("/Script/Engine.SpectatorPawn") end)
            local okF, isF = pcall(function() return p:IsA("/Script/GameFramework1047.GF1047FlyingPawn") end)
            if (okS and isS) or (okF and isF) then sp = p end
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

local function SetViewTargetSafe(ctx, pc, targetActor, blendTime, lockAutoManage)
    local Core = ctx.Core
    if not Core.IsValidObj(pc) or not Core.IsValidObj(targetActor) then return false end

    if lockAutoManage then
        if ctx.state.orig_auto_manage_camera == nil then
            ctx.state.orig_auto_manage_camera = Core.SafeGet(pc, "bAutoManageActiveCameraTarget")
        end
        Core.SafeSet(pc, "bAutoManageActiveCameraTarget", false)
    elseif ctx.state.orig_auto_manage_camera ~= nil then
        -- Restore native auto-manage so SGAR's native F / LMB / RMB / F1-F8 never rubber-band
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

--------------------------------------------------------------------------------
-- 2. Player-Locked Third-Person Chase / Orbit Camera (`V`)
--    Uses SpectatorPawn smoothly positioned behind the locked player every
--    render frame (zero weapon hiding, zero broken 1P restoration, zero WASD!).
--------------------------------------------------------------------------------

local function _readVec3Fields(v) return v.X, v.Y, v.Z end
local function _readRot3Fields(r) return r.Pitch, r.Yaw, r.Roll end
local function _readCurrentVal(d) return d.CurrentValue end
local function _readBaseVal(d) return d.BaseValue end

-- Reusable scratch tables for the per-frame 3P camera loop (0 table allocations per frame!)
local _tpLoc = { X = 0.0, Y = 0.0, Z = 0.0 }
local _tpRot = { Pitch = 0.0, Yaw = 0.0, Roll = 0.0 }
local _tpEmptyHit = {}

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

--- Computes UE5 Forward and Right unit vectors from (Pitch, Yaw) in degrees.
local function RotationToForwardRight(pitchDeg, yawDeg)
    local sp = math.sin(pitchDeg * DEG2RAD)
    local cp = math.cos(pitchDeg * DEG2RAD)
    local sy = math.sin(yawDeg * DEG2RAD)
    local cy = math.cos(yawDeg * DEG2RAD)

    local fx = cp * cy
    local fy = cp * sy
    local fz = sp

    -- UE5 Right = Cross(Up(0,0,1), Forward) = (-sy, cy, 0)
    local rx = -sy
    local ry = cy
    local rz = 0.0
    return fx, fy, fz, rx, ry, rz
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

    -- Fallback: currently viewed character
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

    -- Fallback: first alive slot
    for s = 1, 8 do
        local cand = ctx.Slots.GetSlot(ctx, s)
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
        return true -- stop 1ms loop immediately (0% CPU when not in 3P)
    end

    local pc = ctx.GetLocalPC()
    if not Core.IsValidObj(pc) then return false end

    -- Reuse cached locked SpectatorPawn/Movement when valid (avoids per-frame reflection!)
    local sp = ctx.state.tp_locked_sp
    local move = ctx.state.tp_locked_move
    if not Core.IsValidObj(sp) then
        sp, move = GetSpectatorPawnAndMovement(Core, pc)
        if not Core.IsValidObj(sp) then return false end
    end

    local entry = ResolveLockedEntry(ctx)
    if not entry or not Core.IsValidObj(entry.pawn) then return false end
    local targetPawn = entry.pawn

    -- Keep ViewTarget on SpectatorPawn while 3P lock is active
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
            -- Clamp pitch slightly so floor/ceiling doesn't flip the chase camera
            pitch = math.max(-65.0, math.min(65.0, ap))
            yaw = ay
            _tpRot.Pitch, _tpRot.Yaw, _tpRot.Roll = pitch, yaw, 0.0
            Core.SafeCall(pc, "SetControlRotation", _tpRot)
        end
    else
        -- Default "orbit" mode: caster aims/orbits freely around the locked player with the mouse!
        local okCR, ctrlRot = Core.SafeCall(pc, "GetControlRotation")
        local cp, cy = ReadRot3(okCR and ctrlRot or nil)
        if cp and cy then
            -- Normalize UE5 [0, 360) pitch to [-180, 180]
            if cp > 180.0 then cp = cp - 360.0 end
            pitch = math.max(-75.0, math.min(75.0, cp))
            yaw = cy
        end
    end

    if not pitch or not yaw then return false end

    local dist = math.max(80.0, math.min(800.0, tonumber(ctx.config.thirdperson_distance) or 240.0))
    local shoulder = tonumber(ctx.config.thirdperson_shoulder_offset) or 45.0
    local height = tonumber(ctx.config.thirdperson_height_offset) or 75.0

    local fx, fy, fz, rx, ry, rz = RotationToForwardRight(pitch, yaw)
    _tpLoc.X = tx - (fx * dist) + (rx * shoulder)
    _tpLoc.Y = ty - (fy * dist) + (ry * shoulder)
    _tpLoc.Z = (tz + height) - (fz * dist) + (rz * shoulder)
    _tpRot.Pitch, _tpRot.Yaw, _tpRot.Roll = pitch, yaw, 0.0

    -- Keep movement component quiet while locked (tick is already paused on enter)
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

    -- Use LoopInGameThreadWithDelay(1, ...) directly (bypassing sg2_core's 50ms floor!)
    -- so the 3P camera updates on EVERY native GameThread frame with zero 20Hz rubber-banding.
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
        end)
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

    if ctx.state.xray_enabled then
        ctx.XRay.ApplyAll(ctx)
    end
end

function Camera.ToggleThirdPerson(ctx)
    local Core = ctx.Core
    local pc = ctx.GetLocalPC()
    if not Core.IsValidObj(pc) then return false end

    ctx.state.last_manual_input_clock = os.clock()

    if ctx.state.thirdperson_active then
        Camera.ExitThirdPerson(ctx, true)
        local entry = ResolveLockedEntry(ctx)
        local who = entry and string.format(" -> [%s] %s", tostring(entry.slot or "?"), entry.base_name) or ""
        ctx.Feedback("Camera View: First-Person" .. who)
        return true
    end

    -- Enter Player-Locked Third-Person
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

    -- Align initial orbit rotation behind the target player's facing direction
    local okAR, aimRot = Core.SafeCall(entry.pawn, "GetBaseAimRotation")
    local ap, ay = ReadRot3(okAR and aimRot or nil)
    if not ap then
        local okR, actRot = Core.SafeCall(entry.pawn, "K2_GetActorRotation")
        ap, ay = ReadRot3(okR and actRot or nil)
    end
    if ap and ay then
        Core.SafeCall(pc, "SetControlRotation", { Pitch = math.max(-35.0, math.min(20.0, ap)), Yaw = ay, Roll = 0.0 })
    end

    ctx.state.locked_ps_addr = entry.ps_addr
    ctx.state.locked_slot = entry.slot
    ctx.state.locked_pawn_addr = Core.GetAddressKey(entry.pawn)
    ctx.state.thirdperson_active = true

    SetThirdPersonPawnLockState(ctx, pc, sp, move, true)
    SetViewTargetSafe(ctx, pc, sp, 0.0, true)
    UpdateThirdPersonFrame(ctx)
    EnsureThirdPersonLoop(ctx)

    if ctx.state.xray_enabled then
        ctx.XRay.ApplyAll(ctx)
    end

    local modeLabel = (tostring(ctx.config.thirdperson_mode or "orbit"):lower() == "follow") and "Follow" or "Orbit"
    ctx.Feedback(string.format("Camera View: Third-Person (%s) -> [%s] %s",
        modeLabel, tostring(entry.slot or "?"), entry.base_name))
    return true
end

--------------------------------------------------------------------------------
-- 3. View Target Switching (Slots 1-8 & Chat Commands)
--------------------------------------------------------------------------------

function Camera.SwitchToEntry(ctx, entry, isManual, customPrefix)
    local Core = ctx.Core
    if not entry or not Core.IsValidObj(entry.ps) then
        ctx.Feedback("Target player is no longer valid.")
        return false
    end

    local pc = ctx.GetLocalPC()
    if not Core.IsValidObj(pc) then return false end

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
            tostring(entry.slot or "?"), entry.base_name, entry.team_label))
        return false
    end

    ctx.state.locked_ps_addr = entry.ps_addr
    ctx.state.locked_slot = entry.slot
    ctx.state.locked_pawn_addr = Core.GetAddressKey(pawn)
    ctx.state.dead_target_since = nil

    if isManual then
        ctx.state.last_manual_input_clock = os.clock()
    else
        ctx.state.last_auto_switch_clock = os.clock()
    end

    if ctx.state.thirdperson_active then
        -- Stay in Player-Locked Third-Person, seamlessly snapping behind the newly selected player!
        local okAR, aimRot = Core.SafeCall(pawn, "GetBaseAimRotation")
        local ap, ay = ReadRot3(okAR and aimRot or nil)
        if ap and ay then
            Core.SafeCall(pc, "SetControlRotation", { Pitch = math.max(-35.0, math.min(20.0, ap)), Yaw = ay, Roll = 0.0 })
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

    if ctx.state.xray_enabled then
        ctx.XRay.ApplyAll(ctx)
    end

    local tag = customPrefix and (customPrefix .. " ") or ""
    local viewSuffix = ctx.state.thirdperson_active and " [3P]" or ""
    ctx.Feedback(string.format("%s[%s] %s (%s)%s",
        tag, tostring(entry.slot or "?"), entry.base_name, entry.team_label, viewSuffix))
    return true
end

function Camera.SwitchToSlot(ctx, slotNum, isManual)
    local entry = ctx.Slots.GetSlot(ctx, slotNum)
    if not entry then
        ctx.Slots.Refresh(ctx)
        entry = ctx.Slots.GetSlot(ctx, slotNum)
    end
    if not entry then
        ctx.Feedback(string.format("Slot [%d] is empty.", tonumber(slotNum) or 0))
        return false
    end
    return Camera.SwitchToEntry(ctx, entry, isManual, nil)
end

--------------------------------------------------------------------------------
-- 4. Native ViewTarget Sync, Respawn Re-Lock & Auto-Director (`G`)
--------------------------------------------------------------------------------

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

local function ReadHealth(Core, ps, pawn)
    local attr = Core.IsValidObj(ps) and Core.SafeGet(ps, "HealthAttributeSet") or nil
    if not Core.IsValidObj(attr) and Core.IsValidObj(pawn) then
        local hc = Core.SafeGet(pawn, "HealthComponent")
        if Core.IsValidObj(hc) then attr = Core.SafeGet(hc, "HealthAttributeSet") end
    end
    if not Core.IsValidObj(attr) then return nil, nil, 0.0 end

    return ReadAttrField(Core, attr, "Health"),
           ReadAttrField(Core, attr, "MaxHealth"),
           (ReadAttrField(Core, attr, "Armor") or 0.0) + (ReadAttrField(Core, attr, "BonusHealth") or 0.0)
end

local function ReadCombatMetrics(Core, entry)
    local ps = entry.ps
    local pawn = entry.pawn
    local hp, maxHp, shield = ReadHealth(Core, ps, pawn)
    local totalHP = (type(hp) == "number" and hp or 0.0) + (type(shield) == "number" and shield or 0.0)

    local outgoingDmg = 0.0
    local combatAttr = Core.IsValidObj(ps) and Core.SafeGet(ps, "CombatAttributeSet") or nil
    if Core.IsValidObj(combatAttr) then
        local od = Core.SafeGet(combatAttr, "OutgoingDamage")
        if od ~= nil then
            local okV, v = pcall(function() return od.CurrentValue end)
            if okV and type(v) == "number" then outgoingDmg = v end
        end
    end

    local score = Core.IsValidObj(ps) and Core.SafeGet(ps, "Score") or 0.0
    if type(score) ~= "number" then score = 0.0 end

    return {
        hp = hp,
        max_hp = maxHp,
        total_hp = totalHP,
        outgoing = outgoingDmg,
        score = score,
        alive = (type(hp) == "number" and hp > 0.01) or (hp == nil and Core.IsValidObj(pawn)),
    }
end

function Camera.ToggleAutoDirector(ctx)
    ctx.state.autodirector_enabled = not ctx.state.autodirector_enabled
    if ctx.state.autodirector_enabled then
        ctx.state.combat_samples = {}
        ctx.Feedback("Auto-Director: ON")
    else
        ctx.Feedback("Auto-Director: OFF")
    end
end

function Camera.FastTick(ctx)
    local Core = ctx.Core
    if not ctx.state.is_spectating then return end

    local pc = ctx.GetLocalPC()
    if not Core.IsValidObj(pc) then return end

    -- 1) Respect SGAR's native controls (F Free-Cam, LMB/RMB, F1-F8) with ZERO rubber-banding!
    if not ctx.state.thirdperson_active then
        local curVT = GetCurrentViewTarget(Core, pc)
        if Core.IsValidObj(curVT) then
            if ctx.Slots.IsSpectatorPawn(Core, curVT) then
                -- User is in native Free-Cam (F): never yank them back to a player!
                if #ctx.state.locked_ps_addr > 0 then
                    ctx.state.locked_ps_addr = ""
                    ctx.state.locked_pawn_addr = ""
                    ctx.state.locked_slot = nil
                end
            elseif ctx.Slots.IsCharacterPawn(Core, curVT) then
                local vtAddr = Core.GetAddressKey(curVT)
                if vtAddr ~= ctx.state.locked_pawn_addr then
                    -- Sync to whichever player was selected via native LMB/RMB/F1-F8
                    local synced = ctx.Slots.FindEntryByPawn(ctx, curVT)
                    if synced then
                        ctx.state.locked_ps_addr = synced.ps_addr
                        ctx.state.locked_slot = synced.slot
                        ctx.state.locked_pawn_addr = vtAddr
                        ctx.state.last_manual_input_clock = os.clock()
                    end
                end
            end
        elseif #ctx.state.locked_ps_addr > 0 then
            -- Locked player's previous pawn was destroyed (died/respawned): re-lock when new pawn spawns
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

    -- 2) Auto-Director combat scoring & switching (paused while in native Free-Cam!)
    if not ctx.state.autodirector_enabled or Camera.IsInNativeFreeCam(ctx) then return end

    local now = os.clock()
    local samples = ctx.state.combat_samples
    local bestEntry = nil
    local bestScore = 0.0
    local currentEntryAlive = false
    local currentEntryScore = 0.0

    for _, entry in ipairs(ctx.state.active_players or {}) do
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

            local m = ReadCombatMetrics(Core, entry)
            local prev = samples[entry.ps_addr]
            local heat = (prev and prev.heat or 0.0) * 0.72

            if prev then
                local dmgTaken = prev.total_hp - m.total_hp
                if dmgTaken > 1.0 and m.alive then
                    heat = heat + dmgTaken * 2.5
                end
                local dmgDealt = m.outgoing - prev.outgoing
                if dmgDealt > 0.5 then
                    heat = heat + dmgDealt * 3.0
                end
                local scoreDelta = m.score - prev.score
                if scoreDelta > 0.0 then
                    heat = heat + 80.0
                end
            end

            if m.alive and Core.IsValidObj(pawn) then
                if Core.SafeGet(pawn, "bIsSliding") == true or Core.SafeGet(pawn, "bIsSliding") == 1 then
                    heat = heat + 4.0
                end
            else
                heat = 0.0
            end

            samples[entry.ps_addr] = {
                total_hp = m.total_hp,
                outgoing = m.outgoing,
                score = m.score,
                heat = heat,
            }

            local isCurrent = (entry.ps_addr == ctx.state.locked_ps_addr)
            if isCurrent then
                currentEntryAlive = m.alive and Core.IsValidObj(pawn)
                currentEntryScore = heat
            end

            if m.alive and Core.IsValidObj(pawn) and heat > bestScore then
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

    local idleSec = tonumber(ctx.config.autodirector_idle_seconds) or 4.0
    local cooldownSec = tonumber(ctx.config.autodirector_switch_cooldown_seconds) or 2.5
    local deathLinger = tonumber(ctx.config.autodirector_death_linger_seconds) or 1.2

    if (now - (ctx.state.last_manual_input_clock or 0)) < idleSec then return end
    if (now - (ctx.state.last_auto_switch_clock or 0)) < cooldownSec then return end

    if not currentEntryAlive and ctx.state.dead_target_since and (now - ctx.state.dead_target_since) >= deathLinger then
        local fallback = bestEntry
        if not fallback then
            for s = 1, 8 do
                local cand = ctx.Slots.GetSlot(ctx, s)
                if cand and Core.IsValidObj(cand.pawn) and ctx.Slots.IsPawnAlive(Core, cand.ps, cand.pawn) then
                    fallback = cand
                    break
                end
            end
        end
        if fallback and fallback.ps_addr ~= ctx.state.locked_ps_addr then
            Camera.SwitchToEntry(ctx, fallback, false, "[Auto]")
        end
        return
    end

    if bestEntry
        and bestEntry.ps_addr ~= ctx.state.locked_ps_addr
        and bestScore >= 18.0
        and bestScore > (currentEntryScore * 1.45 + 12.0)
    then
        Camera.SwitchToEntry(ctx, bestEntry, false, "[Auto]")
    end
end

function Camera.CleanupOnSpectatorExit(ctx)
    local Core = ctx.Core
    Camera.ExitThirdPerson(ctx, false)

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
    ctx.state.combat_samples = {}
end

return Camera
