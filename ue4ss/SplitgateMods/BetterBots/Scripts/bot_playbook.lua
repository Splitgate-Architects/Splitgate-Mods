-- ============================================================================
-- BetterBots Module: bot_playbook.lua (v2.0)
-- Featherweight Host-Only Human Playbook Imitation Observer
--
-- Performance & Safety Guarantees:
--   - Tracks HUMAN players ONLY (strictly skips bots)
--   - Piggybacks on main.lua's existing O(1) PlayerArray & AttachedPortals pass
--     (ZERO FindAllOf, ZERO extra UE5 reflection calls)
--   - ZERO disk I/O during live combat: all observations stay in RAM and flush
--     to `BetterBots/maps/<MapName>_playbook.json` ONLY on match end or
--     explicit `/bots playbook save`
--   - Works identically on official Arena maps AND custom Lab maps
-- ============================================================================

local Playbook = {}

local Core = nil
local LogFn = function() end
local MapsDir = ""

local State = {
    map_key = "",
    loaded = false,
    dirty = false,
    pairs = {},          -- "entryId:exitId" -> { entry, exit, uses, traversals, kills, score, last_seen }
    hotspots = {},       -- "gx:gy:gz" -> { x, y, z, kills, aim_x, aim_y, score }
    human_track = {},    -- psKey -> { x, y, z, alive, active_left_wall, active_right_wall, last_pair_key, last_entry, last_exit, last_portal_time, seen_pairs }
    session_traversals = 0,
    session_portal_kills = 0,
    session_hotspots_updated = 0,
    last_flush_reason = "none",
}

local function DistSq3(ax, ay, az, bx, by, bz)
    local dx, dy, dz = ax - bx, ay - by, az - bz
    return dx * dx + dy * dy + dz * dz
end

local function QuantizeCell(x, y, z)
    local cell = 250.0
    local gx = math.floor((x + cell * 0.5) / cell)
    local gy = math.floor((y + cell * 0.5) / cell)
    local gz = math.floor((z + cell * 0.5) / cell)
    return string.format("%d:%d:%d", gx, gy, gz), gx * cell, gy * cell, gz * cell
end

local function MakePairKey(entryId, exitId)
    return tostring(entryId) .. ":" .. tostring(exitId)
end

local function GetPlaybookPath(mapKey)
    if type(mapKey) ~= "string" or #mapKey == 0 then return nil end
    return MapsDir .. mapKey .. "_playbook.json"
end

function Playbook.Init(opts)
    Core = opts.Core
    LogFn = opts.Log or function() end
    MapsDir = opts.MapsDir or ""
end

local function CountMapEntries(tbl)
    local n = 0
    for _ in pairs(tbl) do n = n + 1 end
    return n
end

function Playbook.ResetMatch(mapKey, pbCfg)
    State.map_key = tostring(mapKey or "")
    State.loaded = false
    State.dirty = false
    State.pairs = {}
    State.hotspots = {}
    State.human_track = {}
    State.session_traversals = 0
    State.session_portal_kills = 0
    State.session_hotspots_updated = 0

    if #State.map_key == 0 or not Core then return end
    local path = GetPlaybookPath(State.map_key)
    if not path or not Core.FileExists(path) then return end

    local data = Core.ReadJsonFile(path)
    if type(data) ~= "table" then return end

    local decay = tonumber(pbCfg and pbCfg.decay_factor) or 0.94
    if decay < 0.5 or decay > 1.0 then decay = 0.94 end

    if type(data.portal_pairs) == "table" then
        for i = 1, #data.portal_pairs do
            local row = data.portal_pairs[i]
            if type(row) == "table" and type(row.entry) == "number" and type(row.exit) == "number" then
                local eId = math.floor(row.entry)
                local xId = math.floor(row.exit)
                if eId >= 0 and xId >= 0 and eId ~= xId then
                    local k = MakePairKey(eId, xId)
                    local sc = (tonumber(row.score) or 0.5) * decay
                    if sc >= 0.15 then
                        State.pairs[k] = {
                            entry = eId,
                            exit = xId,
                            uses = math.floor(tonumber(row.uses) or 1),
                            traversals = math.floor(tonumber(row.traversals) or 0),
                            kills = math.floor(tonumber(row.kills) or 0),
                            score = sc,
                        }
                    end
                end
            end
        end
    end

    if type(data.hotspots) == "table" then
        for i = 1, #data.hotspots do
            local row = data.hotspots[i]
            if type(row) == "table" and type(row.x) == "number" and type(row.y) == "number" and type(row.z) == "number" then
                local ck, qx, qy, qz = QuantizeCell(row.x, row.y, row.z)
                local sc = (tonumber(row.score) or 1.0) * decay
                if sc >= 0.25 then
                    State.hotspots[ck] = {
                        x = qx,
                        y = qy,
                        z = qz,
                        kills = math.floor(tonumber(row.kills) or 1),
                        aim_x = tonumber(row.aim_x) or 0.0,
                        aim_y = tonumber(row.aim_y) or 0.0,
                        score = sc,
                    }
                end
            end
        end
    end

    State.loaded = true
    LogFn(string.format("[Playbook] Loaded '%s' playbook (%d portal pairs, %d kill hotspots).",
        State.map_key, CountMapEntries(State.pairs), CountMapEntries(State.hotspots)))
end

local function ReinforcePair(entryId, exitId, deltaScore, addUse, addTraversal, addKill)
    if entryId == nil or exitId == nil or entryId < 0 or exitId < 0 or entryId == exitId then return end
    local k = MakePairKey(entryId, exitId)
    local rec = State.pairs[k]
    if not rec then
        rec = {
            entry = entryId,
            exit = exitId,
            uses = 0,
            traversals = 0,
            kills = 0,
            score = 0.0,
        }
        State.pairs[k] = rec
    end
    rec.uses = rec.uses + (addUse or 0)
    rec.traversals = rec.traversals + (addTraversal or 0)
    rec.kills = rec.kills + (addKill or 0)
    rec.score = math.min(50.0, rec.score + (deltaScore or 0.0))
    State.dirty = true
end

--- Called from main.lua's 125ms tick using already-collected O(1) actors & live portals.
--- `humanActors`: array of `{ key, x, y, z, alive }` (strictly human players!)
--- `livePortals`: array of `{ wall_id, owner_key, is_left, is_linked, linked_wall_id, x, y, z }`
function Playbook.ObserveTick(nowClock, humanActors, livePortals, pbCfg)
    if type(pbCfg) == "table" and (pbCfg.enabled == false or pbCfg.learn_from_humans == false) then
        return
    end
    if #State.map_key == 0 or not humanActors or #humanActors == 0 then return end

    -- 1) Map each human's currently active linked portal pair (O(P), typically 0..8 portals)
    local humanPortals = nil
    if livePortals and #livePortals > 0 then
        for i = 1, #livePortals do
            local p = livePortals[i]
            if p and p.owner_is_bot == false and p.owner_key and p.wall_id >= 0 then
                humanPortals = humanPortals or {}
                local hp = humanPortals[p.owner_key]
                if not hp then
                    hp = { left_wall = -1, right_wall = -1, left_x = 0, left_y = 0, left_z = 0, right_x = 0, right_y = 0, right_z = 0 }
                    humanPortals[p.owner_key] = hp
                end
                if p.is_left then
                    hp.left_wall = p.wall_id
                    hp.left_x, hp.left_y, hp.left_z = p.x, p.y, p.z
                    if p.is_linked and p.linked_wall_id >= 0 and hp.right_wall < 0 then
                        hp.right_wall = p.linked_wall_id
                    end
                else
                    hp.right_wall = p.wall_id
                    hp.right_x, hp.right_y, hp.right_z = p.x, p.y, p.z
                    if p.is_linked and p.linked_wall_id >= 0 and hp.left_wall < 0 then
                        hp.left_wall = p.linked_wall_id
                    end
                end
            end
        end
    end

    -- 2) Update each human's movement & detect portal placements + traversals
    for i = 1, #humanActors do
        local h = humanActors[i]
        if h and h.key then
            local tr = State.human_track[h.key]
            if not tr then
                tr = {
                    x = h.x, y = h.y, z = h.z, alive = h.alive,
                    last_pair_sig = "",
                    last_entry = -1, last_exit = -1,
                    last_portal_time = -100.0,
                    last_trav_time = -100.0,
                }
                State.human_track[h.key] = tr
            end

            local hp = humanPortals and humanPortals[h.key] or nil
            if h.alive and tr.alive and hp and hp.left_wall >= 0 and hp.right_wall >= 0 and hp.left_wall ~= hp.right_wall then
                -- A) Record newly linked human portal pair (mild reinforcement for peeks/setups)
                local sig = tostring(hp.left_wall) .. ":" .. tostring(hp.right_wall)
                if sig ~= tr.last_pair_sig then
                    tr.last_pair_sig = sig
                    -- Determine closer wall as entry, farther wall as exit
                    local dLeftSq = DistSq3(h.x, h.y, h.z, hp.left_x, hp.left_y, hp.left_z)
                    local dRightSq = DistSq3(h.x, h.y, h.z, hp.right_x, hp.right_y, hp.right_z)
                    local entryW = (dLeftSq <= dRightSq) and hp.left_wall or hp.right_wall
                    local exitW = (entryW == hp.left_wall) and hp.right_wall or hp.left_wall
                    tr.last_entry = entryW
                    tr.last_exit = exitW
                    tr.last_portal_time = nowClock
                    ReinforcePair(entryW, exitW, 0.40, 1, 0, 0)
                end

                -- B) Detect actual portal traversal: instant >420 UU jump between previous pos near one portal and new pos near linked portal
                local moveSq = DistSq3(tr.x, tr.y, tr.z, h.x, h.y, h.z)
                if moveSq >= (420.0 * 420.0) and (nowClock - tr.last_trav_time) >= 0.75 then
                    local prevNearL = DistSq3(tr.x, tr.y, tr.z, hp.left_x, hp.left_y, hp.left_z) <= (520.0 * 520.0)
                    local nowNearR  = DistSq3(h.x, h.y, h.z, hp.right_x, hp.right_y, hp.right_z) <= (540.0 * 540.0)
                    local prevNearR = DistSq3(tr.x, tr.y, tr.z, hp.right_x, hp.right_y, hp.right_z) <= (520.0 * 520.0)
                    local nowNearL  = DistSq3(h.x, h.y, h.z, hp.left_x, hp.left_y, hp.left_z) <= (540.0 * 540.0)

                    if prevNearL and nowNearR then
                        tr.last_entry = hp.left_wall
                        tr.last_exit = hp.right_wall
                        tr.last_portal_time = nowClock
                        tr.last_trav_time = nowClock
                        State.session_traversals = State.session_traversals + 1
                        ReinforcePair(hp.left_wall, hp.right_wall, 1.50, 1, 1, 0)
                    elseif prevNearR and nowNearL then
                        tr.last_entry = hp.right_wall
                        tr.last_exit = hp.left_wall
                        tr.last_portal_time = nowClock
                        tr.last_trav_time = nowClock
                        State.session_traversals = State.session_traversals + 1
                        ReinforcePair(hp.right_wall, hp.left_wall, 1.50, 1, 1, 0)
                    end
                end
            end

            tr.x, tr.y, tr.z = h.x, h.y, h.z
            tr.alive = h.alive
        end
    end
end

--- Called from main.lua's O(1) death detector when a HUMAN scores a kill.
function Playbook.OnHumanKill(nowClock, killerKey, kx, ky, kz, vx, vy, vz, pbCfg)
    if type(pbCfg) == "table" and (pbCfg.enabled == false or pbCfg.learn_from_humans == false) then
        return false
    end
    if #State.map_key == 0 or not killerKey then return false end

    local killWin = tonumber(pbCfg and pbCfg.kill_window_s) or 8.0
    local wasPortalKill = false

    -- 1) Reinforce recently used human portal pair if kill happened shortly after portal setup/traversal
    local tr = State.human_track[killerKey]
    if tr and tr.last_entry >= 0 and tr.last_exit >= 0 and (nowClock - tr.last_portal_time) <= killWin then
        ReinforcePair(tr.last_entry, tr.last_exit, 3.25, 0, 0, 1)
        State.session_portal_kills = State.session_portal_kills + 1
        wasPortalKill = true
    end

    -- 2) Record high-value human kill / peek position hotspot (250 UU grid cell)
    if type(kx) == "number" and type(ky) == "number" and type(kz) == "number" then
        local ck, qx, qy, qz = QuantizeCell(kx, ky, kz)
        local aimX, aimY = 0.0, 0.0
        if type(vx) == "number" and type(vy) == "number" then
            local dx, dy = vx - kx, vy - ky
            local len = math.sqrt(dx * dx + dy * dy)
            if len > 1.0 then
                aimX, aimY = dx / len, dy / len
            end
        end
        local hs = State.hotspots[ck]
        if not hs then
            hs = { x = qx, y = qy, z = qz, kills = 0, aim_x = aimX, aim_y = aimY, score = 0.0 }
            State.hotspots[ck] = hs
        else
            hs.aim_x = hs.aim_x * 0.7 + aimX * 0.3
            hs.aim_y = hs.aim_y * 0.7 + aimY * 0.3
        end
        hs.kills = hs.kills + 1
        hs.score = math.min(40.0, hs.score + (wasPortalKill and 2.2 or 1.25))
        State.session_hotspots_updated = State.session_hotspots_updated + 1
        State.dirty = true
    end

    return wasPortalKill
end

--- Flushes RAM playbook to `BetterBots/maps/<MapName>_playbook.json`.
--- STRICTLY call ONLY on match end or explicit `/bots playbook save` (ZERO combat disk I/O!).
function Playbook.FlushToDisk(reason, pbCfg, force)
    if not Core or #State.map_key == 0 then return false, nil, 0, 0 end
    if not force and not State.dirty then
        return false, GetPlaybookPath(State.map_key), CountMapEntries(State.pairs), CountMapEntries(State.hotspots)
    end

    local maxPairs = math.max(8, math.floor(tonumber(pbCfg and pbCfg.max_pairs_per_map) or 48))
    local maxHotspots = math.max(8, math.floor(tonumber(pbCfg and pbCfg.max_hotspots_per_map) or 32))

    local pairList = {}
    for _, rec in pairs(State.pairs) do
        if rec and rec.score > 0.1 then
            pairList[#pairList + 1] = {
                entry = rec.entry,
                exit = rec.exit,
                uses = rec.uses,
                traversals = rec.traversals,
                kills = rec.kills,
                score = tonumber(string.format("%.2f", rec.score)) or rec.score,
            }
        end
    end
    table.sort(pairList, function(a, b) return a.score > b.score end)
    while #pairList > maxPairs do pairList[#pairList] = nil end

    local hsList = {}
    for _, hs in pairs(State.hotspots) do
        if hs and hs.score > 0.1 then
            hsList[#hsList + 1] = {
                x = tonumber(string.format("%.1f", hs.x)) or hs.x,
                y = tonumber(string.format("%.1f", hs.y)) or hs.y,
                z = tonumber(string.format("%.1f", hs.z)) or hs.z,
                kills = hs.kills,
                aim_x = tonumber(string.format("%.3f", hs.aim_x)) or 0.0,
                aim_y = tonumber(string.format("%.3f", hs.aim_y)) or 0.0,
                score = tonumber(string.format("%.2f", hs.score)) or hs.score,
            }
        end
    end
    table.sort(hsList, function(a, b) return a.score > b.score end)
    while #hsList > maxHotspots do hsList[#hsList] = nil end

    local path = GetPlaybookPath(State.map_key)
    Core.EnsureDir(MapsDir)
    local payload = {
        version = 1,
        map_name = State.map_key,
        portal_pairs = pairList,
        hotspots = hsList,
    }
    local ok, err = Core.WriteJsonFile(path, payload)
    if ok then
        State.dirty = false
        State.last_flush_reason = tostring(reason or "flush")
        LogFn(string.format("[Playbook] Saved '%s' (%d pairs, %d hotspots | reason=%s).",
            State.map_key, #pairList, #hsList, State.last_flush_reason))
        return true, path, #pairList, #hsList
    else
        LogFn("[Playbook] WARNING: Failed saving playbook: " .. tostring(err))
        return false, path, #pairList, #hsList
    end
end

function Playbook.ClearCurrentMap()
    State.pairs = {}
    State.hotspots = {}
    State.dirty = false
    State.session_traversals = 0
    State.session_portal_kills = 0
    State.session_hotspots_updated = 0
    local path = GetPlaybookPath(State.map_key)
    if path and Core and Core.FileExists(path) then
        pcall(os.remove, path)
    end
    LogFn("[Playbook] Cleared playbook data for '" .. tostring(State.map_key) .. "'.")
    return true
end

function Playbook.GetSummary()
    return {
        map_key = State.map_key,
        loaded = State.loaded,
        dirty = State.dirty,
        pair_count = CountMapEntries(State.pairs),
        hotspot_count = CountMapEntries(State.hotspots),
        session_traversals = State.session_traversals,
        session_portal_kills = State.session_portal_kills,
        session_hotspots_updated = State.session_hotspots_updated,
        last_flush_reason = State.last_flush_reason,
    }
end

return Playbook
