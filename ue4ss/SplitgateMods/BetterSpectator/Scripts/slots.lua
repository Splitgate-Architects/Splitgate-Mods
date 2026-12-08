-- ============================================================================
-- BetterSpectator v2 Module: slots.lua
-- Dynamic unlimited player slots with self-labeling combo prefixes:
--   * Slots  1-8 : [1]-[8]   (Keys 1-8)
--   * Slots  9-16: [C1]-[C8] (Keys Ctrl + 1-8)
--   * Slots 17-24: [A1]-[A8] (Keys Alt + 1-8)
--   * Slots 25+  : [25]-[N]  (Reachable via /spec <N|name> or LMB/RMB)
--
-- Also provides:
--   - Classic 4v4 preservation ([1]-[4] Team 1, [5]-[8] Team 2 when <=8 total across 2 teams)
--   - Sequential team fill across 8-slot banks for >8 players (e.g. 8v8 -> [1]-[8] & [C1]-[C8])
--   - Native bot-spectating unlock (`UGF1047GameOptions_Spectator`)
--   - Idempotent prefixing & guaranteed full restoration on spectator exit
--   - O(1) SceneManager cache (Pause/Popup overlay guard, MatchStatusVM, SpectatorVM,
--     KillFeed list, WorldIndicators for overhead nameplates & Splitball/Objective tracking)
--   - Strict `bIsRevealed` restoration on `UPortalWarsUIPlayerIndicatorViewModel`
--
-- Performance: Strictly O(1) pointer walks (ZERO FindAllOf calls!).
-- ============================================================================

local Slots = {}

local function IsTruthyFlag(v)
    return v == true or (type(v) == "number" and v ~= 0)
end

local function SafeSetBool(Core, obj, prop, val)
    local b = (val == true)
    if Core.SafeSet(obj, prop, b) then return true end
    return Core.SafeSet(obj, prop, b and 1 or 0)
end

--------------------------------------------------------------------------------
-- 1. Self-Labeling Slot Formatting, Query Parsing & Prefix Stripping
--------------------------------------------------------------------------------

--- Maps any numeric slot index >= 1 to its self-labeling display token:
---   1..8 -> "1".."8", 9..16 -> "C1".."C8", 17..24 -> "A1".."A8", 25+ -> "25".."N".
function Slots.FormatSlotLabel(slotNum)
    local n = tonumber(slotNum)
    if not n or n < 1 then return "?" end
    n = math.floor(n)
    if n <= 8 then
        return tostring(n)
    elseif n <= 16 then
        return "C" .. tostring(n - 8)
    elseif n <= 24 then
        return "A" .. tostring(n - 16)
    end
    return tostring(n)
end

--- Parses a slot query string into a numeric slot index:
---   "1".."99", "#3", "[3]" -> N
---   "c1".."c8", "[c1]"     -> 9..16
---   "a1".."a8", "[a1]"     -> 17..24
function Slots.ParseSlotQuery(query)
    if type(query) ~= "string" then return nil end
    local q = query:gsub("^%s+", ""):gsub("%s+$", "")
    if #q == 0 then return nil end
    -- Strip optional surrounding brackets or leading #
    q = q:gsub("^%[", ""):gsub("%]$", ""):gsub("^#", "")

    local mod, dig = q:match("^([CcAa])([1-8])$")
    if mod and dig then
        local d = tonumber(dig)
        if mod:upper() == "C" then return 8 + d end
        if mod:upper() == "A" then return 16 + d end
    end

    local numStr = q:match("^(%d+)$")
    if numStr then
        local n = tonumber(numStr)
        if n and n >= 1 then return math.floor(n) end
    end
    return nil
end

--- Strips any leading `[1]`, `[C1]`, `[A1]`, `[25]` prefixes to recover clean base name.
function Slots.StripSlotPrefix(name)
    if type(name) ~= "string" then return "" end
    local s = name
    while true do
        local stripped, count = s:gsub("^%[[CcAa]?%d+%]%s*", "", 1)
        if count == 0 then break end
        s = stripped
    end
    return s
end

function Slots.FormatSlotName(slotNum, baseName)
    return string.format("[%s] %s", Slots.FormatSlotLabel(slotNum), tostring(baseName or ""))
end

--------------------------------------------------------------------------------
-- 2. Team, Pawn, Health & Spectator GameOptions Helpers
--------------------------------------------------------------------------------

local function _readTeamIdField(t) return t.TeamID end
local function _readCurrentVal(d) return d.CurrentValue end
local function _readBaseVal(d) return d.BaseValue end

function Slots.GetPlayerTeamId(Core, ps)
    if not Core.IsValidObj(ps) then return -1 end
    local t = Core.SafeGet(ps, "TeamID")
    if type(t) == "number" then return t end
    if t ~= nil then
        local ok, inner = pcall(_readTeamIdField, t)
        if ok and type(inner) == "number" then return inner end
    end
    return -1
end

function Slots.ResolveSpectatorTeamId(ctx)
    local Core = ctx.Core
    if type(ctx.state.cached_spec_team_id) == "number" then
        return ctx.state.cached_spec_team_id
    end

    local okLib, lib = pcall(StaticFindObject, "/Script/GameFramework1047.Default__GF1047TeamIdFunctionLibrary")
    if okLib and Core.IsValidObj(lib) then
        for _, fn in ipairs({ "GetSpectatorTeamId", "GetSpectatorTeam", "SpectatorTeamId" }) do
            local okR, res = Core.SafeCall(lib, fn)
            if okR and res ~= nil then
                if type(res) == "number" then
                    ctx.state.cached_spec_team_id = res
                    return res
                end
                local okI, inner = pcall(_readTeamIdField, res)
                if okI and type(inner) == "number" then
                    ctx.state.cached_spec_team_id = inner
                    return inner
                end
            end
        end
    end

    local lvm = ctx.Engine:GetGameLobbyVM(false)
    if Core.IsValidObj(lvm) then
        local specVM = Core.SafeGet(lvm, "Spectators")
        if Core.IsValidObj(specVM) then
            local tid = Slots.GetPlayerTeamId(Core, specVM)
            if tid >= 0 then
                ctx.state.cached_spec_team_id = tid
                return tid
            end
        end
    end

    ctx.state.cached_spec_team_id = 254
    return 254
end

function Slots.IsCharacterPawn(Core, pawn)
    if not Core.IsValidObj(pawn) then return false end
    return Core.IsA(pawn, "/Script/PortalWarsCore.PortalWarsCharacterV2")
        or Core.IsA(pawn, "/Script/GameFramework1047.GF1047Character")
end

function Slots.IsSpectatorPawn(Core, pawn)
    if not Core.IsValidObj(pawn) then return false end
    return Core.IsA(pawn, "/Script/Engine.SpectatorPawn")
        or Core.IsA(pawn, "/Script/GameFramework1047.GF1047FlyingPawn")
end

local function ReadAttrVal(Core, a, fieldName)
    local data = Core.SafeGet(a, fieldName)
    if data == nil then return nil end
    if type(data) == "number" then return data end
    local okC, cv = pcall(_readCurrentVal, data)
    if okC and type(cv) == "number" then return cv end
    local okB, bv = pcall(_readBaseVal, data)
    if okB and type(bv) == "number" then return bv end
    return nil
end

function Slots.ReadHealthNumbers(Core, ps, pawn)
    local attr = Core.IsValidObj(ps) and Core.SafeGet(ps, "HealthAttributeSet") or nil
    if not Core.IsValidObj(attr) and Core.IsValidObj(pawn) then
        local hc = Core.SafeGet(pawn, "HealthComponent")
        if Core.IsValidObj(hc) then
            attr = Core.SafeGet(hc, "HealthAttributeSet")
        end
    end
    if not Core.IsValidObj(attr) then return nil, nil, nil end

    local hp = ReadAttrVal(Core, attr, "Health")
    local maxHp = ReadAttrVal(Core, attr, "MaxHealth")
    local armor = ReadAttrVal(Core, attr, "Armor") or 0.0
    local bonus = ReadAttrVal(Core, attr, "BonusHealth") or 0.0
    return hp, maxHp, armor + bonus
end

function Slots.IsPawnAlive(Core, ps, pawn)
    if not Core.IsValidObj(pawn) then return false end
    if not Slots.IsCharacterPawn(Core, pawn) then return false end
    local hp = Slots.ReadHealthNumbers(Core, ps, pawn)
    if type(hp) == "number" then
        return hp > 0.01
    end
    local hidden = Core.SafeGet(pawn, "bHidden")
    if IsTruthyFlag(hidden) then return false end
    return true
end

function Slots.ResolvePawnForPS(Core, ps)
    if not Core.IsValidObj(ps) then return nil end
    local pawn = Core.SafeGet(ps, "PawnPrivate")
    if Core.IsValidObj(pawn) then return pawn end
    local okG, gp = Core.SafeCall(ps, "GetPawn")
    if okG and Core.IsValidObj(gp) then return gp end
    return nil
end

function Slots.ResolveControllerForPS(Core, ps)
    if not Core.IsValidObj(ps) then return nil end
    local okO, owner = Core.SafeCall(ps, "GetOwner")
    if okO and Core.IsValidObj(owner) and not Core.IsCDO(owner) then
        return owner
    end
    local pawn = Slots.ResolvePawnForPS(Core, ps)
    if Core.IsValidObj(pawn) then
        local ctrl = Core.SafeGet(pawn, "Controller")
        if Core.IsValidObj(ctrl) and not Core.IsCDO(ctrl) then
            return ctrl
        end
    end
    return nil
end

--- Enables `bCanSpectateBots` / `bCanSpectateEnemies` / `bFreeCamEnabled` on the
--- match's `UGF1047GameOptions_Spectator` so native LMB/RMB/F1-F8 can spectate bots too!
function Slots.ApplySpectatorGameOptions(ctx, enable)
    local Core = ctx.Core
    if enable and ctx.config.unlock_bot_spectating == false then return end

    local gs = ctx.Engine:GetGameState(false)
    if not Core.IsValidObj(gs) then return end

    local optCont = Core.SafeGet(gs, "OptionContainer")
    if not Core.IsValidObj(optCont) then return end

    local optArr = Core.SafeGet(optCont, "Options")
    if not optArr then return end

    for _, opt in ipairs(Core.SnapshotTArray(optArr)) do
        if Core.IsValidObj(opt) then
            local okIs, isSpecOpt = pcall(function() return opt:IsA("/Script/GameFramework1047.GF1047GameOptions_Spectator") end)
            if okIs and isSpecOpt then
                local addr = Core.GetAddressKey(opt)
                if enable then
                    if not ctx.state.patched_spec_opts[addr] then
                        ctx.state.patched_spec_opts[addr] = {
                            obj = opt,
                            bCanSpectateBots = IsTruthyFlag(Core.SafeGet(opt, "bCanSpectateBots")),
                            bCanSpectateEnemies = IsTruthyFlag(Core.SafeGet(opt, "bCanSpectateEnemies")),
                            bFreeCamEnabled = IsTruthyFlag(Core.SafeGet(opt, "bFreeCamEnabled")),
                        }
                        ctx.DebugLog("Unlocked UGF1047GameOptions_Spectator (bCanSpectateBots=true, bCanSpectateEnemies=true)")
                    end
                    SafeSetBool(Core, opt, "bCanSpectateBots", true)
                    SafeSetBool(Core, opt, "bCanSpectateEnemies", true)
                    SafeSetBool(Core, opt, "bFreeCamEnabled", true)
                else
                    local rec = ctx.state.patched_spec_opts[addr]
                    if rec then
                        SafeSetBool(Core, opt, "bCanSpectateBots", rec.bCanSpectateBots)
                        SafeSetBool(Core, opt, "bCanSpectateEnemies", rec.bCanSpectateEnemies)
                        SafeSetBool(Core, opt, "bFreeCamEnabled", rec.bFreeCamEnabled)
                        ctx.state.patched_spec_opts[addr] = nil
                    end
                end
            end
        end
    end
end

--------------------------------------------------------------------------------
-- 3. Unlimited Dynamic Slot Assignment
--    * <=8 total players & <=4 per team across 2 teams: classic [1]-[4] T1, [5]-[8] T2
--    * >8 players (or >4 on one team): sequential by team across 8-slot banks
--      (so 8v8 puts Team 1 on [1]-[8] and Team 2 on [C1]-[C8]; 12v12 fills through [A8]; 25+ -> [25]..)
--------------------------------------------------------------------------------

local function ComparePlayerEntries(a, b)
    if a.is_bot ~= b.is_bot then
        return not a.is_bot
    end
    if a.base_name_lower ~= b.base_name_lower then
        return a.base_name_lower < b.base_name_lower
    end
    return (a.player_id or 0) < (b.player_id or 0)
end

function Slots.Refresh(ctx)
    local Core = ctx.Core
    local gs = ctx.Engine:GetGameState(false)
    if not Core.IsValidObj(gs) then
        ctx.state.slots = {}
        ctx.state.slot_order = {}
        ctx.state.max_slot = 0
        ctx.state.players_by_addr = {}
        ctx.state.players_by_pawn_addr = {}
        ctx.state.active_players = {}
        return false
    end

    if ctx.state.is_spectating then
        Slots.ApplySpectatorGameOptions(ctx, true)
    end

    local pa = Core.SafeGet(gs, "PlayerArray")
    if not pa then
        ctx.state.slots = {}
        ctx.state.slot_order = {}
        ctx.state.max_slot = 0
        ctx.state.players_by_addr = {}
        ctx.state.players_by_pawn_addr = {}
        ctx.state.active_players = {}
        return false
    end

    local specTeamId = Slots.ResolveSpectatorTeamId(ctx)
    local localPC = ctx.GetLocalPC()
    local localPS = Core.IsValidObj(localPC) and Core.SafeGet(localPC, "PlayerState") or nil
    local localPSAddr = Core.IsValidObj(localPS) and Core.GetAddressKey(localPS) or ""

    local snap = Core.SnapshotTArray(pa)
    local active = {}
    local distinctTeamsMap = {}
    local distinctTeams = {}

    for _, ps in ipairs(snap) do
        if Core.IsValidObj(ps) and not Core.IsCDO(ps) then
            local isInactive = IsTruthyFlag(Core.SafeGet(ps, "bIsInactive"))
            local isSpecFlag = IsTruthyFlag(Core.SafeGet(ps, "bIsSpectator"))
                or IsTruthyFlag(Core.SafeGet(ps, "bOnlySpectator"))
            local teamRaw = Slots.GetPlayerTeamId(Core, ps)
            local isSpecTeam = (teamRaw == specTeamId)
            local psAddr = Core.GetAddressKey(ps)
            local isLocalSelf = (#localPSAddr > 0 and psAddr == localPSAddr)

            if not isInactive and not isSpecFlag and not isSpecTeam then
                local pawn = Slots.ResolvePawnForPS(Core, ps)
                local isSpecPawn = Slots.IsSpectatorPawn(Core, pawn)
                if not isSpecPawn and not (isLocalSelf and ctx.state.is_spectating) then
                    local rawName = Core.GetPlayerNameSafe(ps)
                    local stripped = Core.Trim(Slots.StripSlotPrefix(rawName))
                    local baseName = ctx.state.original_ps_names[psAddr]
                    if not baseName or #baseName == 0 then
                        baseName = (#stripped > 0) and stripped or rawName
                        if baseName ~= "<Unknown>" then
                            ctx.state.original_ps_names[psAddr] = baseName
                        end
                    elseif #stripped > 0 and stripped ~= "<Unknown>" and stripped ~= baseName then
                        baseName = stripped
                        ctx.state.original_ps_names[psAddr] = baseName
                    end

                    local pid = Core.SafeGet(ps, "PlayerId")
                    local isBot = Core.IsBotPlayerState(ps)
                    local isChar = Slots.IsCharacterPawn(Core, pawn)
                    local alive = isChar and Slots.IsPawnAlive(Core, ps, pawn) or false

                    local entry = {
                        slot = nil,
                        slot_label = "?",
                        ps = ps,
                        ps_addr = psAddr,
                        pawn = isChar and pawn or nil,
                        pawn_addr = (isChar and Core.IsValidObj(pawn)) and Core.GetAddressKey(pawn) or "",
                        raw_name = rawName,
                        base_name = baseName,
                        base_name_lower = baseName:lower(),
                        player_id = type(pid) == "number" and pid or 0,
                        team_raw = teamRaw,
                        team_bucket = 1,
                        team_label = "Team 1",
                        is_bot = isBot,
                        is_alive = alive,
                    }
                    active[#active + 1] = entry

                    if teamRaw >= 0 and not distinctTeamsMap[teamRaw] then
                        distinctTeamsMap[teamRaw] = true
                        distinctTeams[#distinctTeams + 1] = teamRaw
                    end
                end
            end
        end
    end

    table.sort(distinctTeams)

    local team1Raw = nil
    local team2Raw = nil
    if distinctTeamsMap[0] then
        team1Raw = 0
        if distinctTeamsMap[1] then
            team2Raw = 1
        elseif #distinctTeams >= 2 then
            team2Raw = distinctTeams[2]
        end
    elseif #distinctTeams >= 2 then
        team1Raw = distinctTeams[1]
        team2Raw = distinctTeams[2]
    elseif #distinctTeams == 1 then
        team1Raw = distinctTeams[1]
    end

    ctx.state.team1_raw_id = team1Raw
    ctx.state.team2_raw_id = team2Raw

    local slotMap = {}
    local slotOrder = {}
    local maxSlot = 0
    local isMultiTeamOrFFA = (#distinctTeams > 2)

    local function AssignSlot(entry, slotIndex)
        entry.slot = slotIndex
        entry.slot_label = Slots.FormatSlotLabel(slotIndex)
        slotMap[slotIndex] = entry
        slotOrder[#slotOrder + 1] = entry
        if slotIndex > maxSlot then maxSlot = slotIndex end
    end

    if isMultiTeamOrFFA then
        local bucketByRaw = {}
        for i, rawId in ipairs(distinctTeams) do
            bucketByRaw[rawId] = i
        end
        table.sort(active, function(a, b)
            if a.team_raw ~= b.team_raw then return a.team_raw < b.team_raw end
            return ComparePlayerEntries(a, b)
        end)
        local isPureFFA = (#distinctTeams == #active and #active >= 3)
        for idx, entry in ipairs(active) do
            local bIdx = bucketByRaw[entry.team_raw] or 1
            entry.team_bucket = bIdx
            if isPureFFA or entry.team_raw < 0 then
                entry.team_label = "FFA"
            else
                entry.team_label = "Team " .. tostring(bIdx)
            end
            AssignSlot(entry, idx)
        end
    else
        local team1List = {}
        local team2List = {}
        local otherList = {}

        for _, entry in ipairs(active) do
            if team2Raw ~= nil and entry.team_raw == team2Raw then
                entry.team_bucket = 2
                entry.team_label = "Team 2"
                team2List[#team2List + 1] = entry
            elseif team1Raw ~= nil and entry.team_raw == team1Raw then
                entry.team_bucket = 1
                entry.team_label = "Team 1"
                team1List[#team1List + 1] = entry
            else
                entry.team_bucket = 1
                entry.team_label = "Team 1"
                otherList[#otherList + 1] = entry
            end
        end

        table.sort(team1List, ComparePlayerEntries)
        table.sort(team2List, ComparePlayerEntries)
        table.sort(otherList, ComparePlayerEntries)

        local useClassic4v4 = (#active <= 8) and (#team1List <= 4) and (#team2List <= 4) and (#otherList == 0)
        if useClassic4v4 then
            for i, entry in ipairs(team1List) do
                AssignSlot(entry, i)
            end
            for i, entry in ipairs(team2List) do
                AssignSlot(entry, 4 + i)
            end
        else
            -- Sequential team fill across 8-slot banks (no cap! 8v8 -> T1 [1]-[8], T2 [C1]-[C8])
            local nextSlot = 1
            for _, entry in ipairs(team1List) do
                AssignSlot(entry, nextSlot)
                nextSlot = nextSlot + 1
            end
            for _, entry in ipairs(team2List) do
                AssignSlot(entry, nextSlot)
                nextSlot = nextSlot + 1
            end
            for _, entry in ipairs(otherList) do
                AssignSlot(entry, nextSlot)
                nextSlot = nextSlot + 1
            end
        end
    end

    local byAddr = {}
    local byPawnAddr = {}
    for _, entry in ipairs(active) do
        byAddr[entry.ps_addr] = entry
        if #entry.pawn_addr > 0 then
            byPawnAddr[entry.pawn_addr] = entry
        end
    end

    ctx.state.slots = slotMap
    ctx.state.slot_order = slotOrder
    ctx.state.max_slot = maxSlot
    ctx.state.players_by_addr = byAddr
    ctx.state.players_by_pawn_addr = byPawnAddr
    ctx.state.active_players = active

    if ctx.state.is_spectating and ctx.config.show_slot_prefixes ~= false then
        Slots.ApplyPrefixes(ctx, false)
    end

    return true
end

function Slots.GetSlot(ctx, slotNum)
    local n = tonumber(slotNum)
    if not n then return nil end
    return (ctx.state.slots or {})[math.floor(n)]
end

function Slots.GetOrderedSlots(ctx)
    return ctx.state.slot_order or {}
end

function Slots.FindEntryByPawn(ctx, pawn)
    local Core = ctx.Core
    if not Core.IsValidObj(pawn) then return nil end
    local addr = Core.GetAddressKey(pawn)
    local cached = (ctx.state.players_by_pawn_addr or {})[addr]
    if cached then return cached end
    local ps = Core.SafeGet(pawn, "PlayerState")
    if Core.IsValidObj(ps) then
        return (ctx.state.players_by_addr or {})[Core.GetAddressKey(ps)]
    end
    return nil
end

function Slots.FindEntryByPS(ctx, ps)
    local Core = ctx.Core
    if not Core.IsValidObj(ps) then return nil end
    return (ctx.state.players_by_addr or {})[Core.GetAddressKey(ps)]
end

function Slots.FindByQuery(ctx, query)
    local Core = ctx.Core
    local q = Core.Trim(tostring(query or ""))
    if #q == 0 then return nil, "Empty target." end

    local parsedSlot = Slots.ParseSlotQuery(q)
    if parsedSlot then
        local entry = Slots.GetSlot(ctx, parsedSlot)
        if entry then return entry, nil end
        return nil, string.format("No player assigned to slot [%s] (#%d).",
            Slots.FormatSlotLabel(parsedSlot), parsedSlot)
    end

    local qLow = q:lower()
    local ordered = ctx.state.slot_order or ctx.state.active_players or {}
    for _, entry in ipairs(ordered) do
        if entry.base_name_lower == qLow then return entry, nil end
    end
    for _, entry in ipairs(ordered) do
        if entry.base_name_lower:sub(1, #qLow) == qLow then return entry, nil end
    end
    for _, entry in ipairs(ordered) do
        if entry.base_name_lower:find(qLow, 1, true) ~= nil then return entry, nil end
    end

    return nil, string.format("No active player matching '%s'.", q)
end

--- Prints the team-grouped roster with exact `[1]`, `[C1]`, `[A1]`, `[25]` prefixes via Core.ChatLocal.
function Slots.PrintRoster(ctx, teamFilter)
    local Core = ctx.Core
    Slots.Refresh(ctx)
    local ordered = Slots.GetOrderedSlots(ctx)
    if #ordered == 0 then
        ctx.Feedback("No active players in match.")
        return
    end

    local filterNum = tonumber(teamFilter)
    local groups = {}
    local groupOrder = {}
    for _, entry in ipairs(ordered) do
        local include = true
        if filterNum then
            include = (entry.team_bucket == filterNum)
        end
        if include then
            local key = entry.team_label or ("Team " .. tostring(entry.team_bucket or 1))
            if not groups[key] then
                groups[key] = {}
                groupOrder[#groupOrder + 1] = key
            end
            local deadTag = entry.is_alive and "" or "*"
            groups[key][#groups[key] + 1] = string.format("[%s] %s%s", entry.slot_label, entry.base_name, deadTag)
        end
    end

    if #groupOrder == 0 then
        ctx.Feedback("No players found for Team " .. tostring(teamFilter) .. ".")
        return
    end

    -- Emit concise lines per team (chunking every 8 players so 12v12 stays clean in chat)
    for _, gName in ipairs(groupOrder) do
        local items = groups[gName]
        local idx = 1
        while idx <= #items do
            local chunk = {}
            local endIdx = math.min(#items, idx + 7)
            for j = idx, endIdx do
                chunk[#chunk + 1] = items[j]
            end
            local header = (idx == 1) and (gName .. ": ") or (gName .. " (cont.): ")
            Core.ChatLocal("BetterSpectator", header .. table.concat(chunk, " | "))
            idx = endIdx + 1
        end
    end
end

--------------------------------------------------------------------------------
-- 4. O(1) SceneManager UI Discovery (Prefixes, Overlays, KillFeed, Objectives)
--------------------------------------------------------------------------------

local function IsWidgetVisible(Core, w)
    if not Core.IsValidObj(w) then return false end
    local okV, vis = Core.SafeCall(w, "GetVisibility")
    if okV and type(vis) == "number" then
        -- 1 = Collapsed, 2 = Hidden
        return vis ~= 1 and vis ~= 2
    end
    local prop = Core.SafeGet(w, "Visibility")
    if type(prop) == "number" then
        return prop ~= 1 and prop ~= 2
    end
    return true
end

function Slots.CollectSceneWidgetsO1(ctx, forceRescan)
    local Core = ctx.Core
    local pc = ctx.GetLocalPC()
    if not Core.IsValidObj(pc) then return nil end
    local hud = Core.SafeGet(pc, "MyHUD")
    if not Core.IsValidObj(hud) then return nil end
    local sm = Core.SafeGet(hud, "SceneManager")
    if not Core.IsValidObj(sm) then return nil end
    local root = Core.SafeGet(sm, "SceneRoot")
    if not Core.IsValidObj(root) then return nil end

    local rootAddr = Core.GetAddressKey(root)
    local now = os.clock()
    local cache = ctx.state.ui_cache

    if not forceRescan and cache.root_addr == rootAddr and (now - (cache.last_scan or 0)) < 8.0 then
        return cache
    end

    cache.root_addr = rootAddr
    cache.last_scan = now
    cache.name_widgets = {}
    cache.text_widgets = {}
    cache.player_vms = {}
    cache.match_player_vms_by_ps = {}
    cache.match_status_vm = nil
    cache.spectator_vm = nil
    cache.killfeed_list = nil
    cache.world_indicators = {}
    cache.objective_indicator_vms = {}
    cache.capture_point_vms = {}
    cache.capture_point_container_vm = nil
    cache.pause_stacks = {}
    cache.popup_stacks = {}
    cache.chat_widget = nil

    local seenScenes = {}
    local seenWidgets = {}
    local visitedCount = 0
    local MAX_WIDGETS = 1400

    local function IsTemplateFullName(full)
        if full:find("Default__", 1, true) ~= nil
            or full:find("WidgetBlueprintGeneratedClass ", 1, true) ~= nil
            or full:find("BlueprintGeneratedClass ", 1, true) ~= nil
        then
            return true
        end
        return full:find(":WidgetTree.", 1, true) ~= nil and full:find("/Engine/Transient.", 1, true) == nil
    end

    local function IsRelevantNameTextBlock(full)
        if full:find("WBP_TextChat", 1, true)
            or full:find("Timer", 1, true)
            or full:find("Ammo", 1, true)
            or full:find("Health", 1, true)
            or full:find("Weapon", 1, true)
            or full:find("Crosshair", 1, true)
            or full:find("Prompt", 1, true)
            or full:find("Keybind", 1, true)
            or full:find("Version", 1, true)
        then
            return false
        end
        return true
    end

    local function ScanWidgetTree(widget, depth)
        if depth > 6 or visitedCount >= MAX_WIDGETS then return end
        if not Core.IsValidObj(widget) then return end
        local wAddr = Core.GetAddressKey(widget)
        if seenWidgets[wAddr] then return end
        seenWidgets[wAddr] = true
        visitedCount = visitedCount + 1

        local full = Core.GetObjFullName(widget)
        if IsTemplateFullName(full) then return end
        if full:find("WBP_TextChatEntry", 1, true) then return end

        -- Live TextChat widget
        if not Core.IsValidObj(cache.chat_widget)
            and full:find("WBP_TextChat", 1, true)
            and not full:find("WBP_TextChatInput", 1, true)
        then
            cache.chat_widget = widget
            return
        end
        local tcw = Core.SafeGet(widget, "TextChatWidget")
        if Core.IsValidObj(tcw) and not Core.IsValidObj(cache.chat_widget) then
            cache.chat_widget = tcw
        end

        -- KillFeed list widget (UPortalWarsUIGameKillFeedHUDWidget -> GameKillFeedEntries)
        if not Core.IsValidObj(cache.killfeed_list) then
            local kfList = Core.SafeGet(widget, "GameKillFeedEntries")
            if Core.IsValidObj(kfList) then
                cache.killfeed_list = kfList
            end
        end

        -- SpectatorVM (UPortalWarsUISpectatorViewModel -> KillerPlayerVM, SpectatedPlayerVM)
        if not Core.IsValidObj(cache.spectator_vm) then
            local svm = Core.SafeGet(widget, "SpectatorVM") or Core.SafeGet(widget, "CachedSpectatorVM")
            if Core.IsValidObj(svm) then
                cache.spectator_vm = svm
            end
        end

        -- CapturePointContainerVM (Hotzone / Domination / KOTH / Tug of War active hills!)
        if not Core.IsValidObj(cache.capture_point_container_vm) then
            local cpc = Core.SafeGet(widget, "CachedCapturePointContainer")
                or Core.SafeGet(widget, "CapturePointContainerVM")
            if Core.IsValidObj(cpc) then
                cache.capture_point_container_vm = cpc
            end
        end

        -- World Indicators (Player overhead nameplates + Splitball / Bomb / CapturePoint / Objective VMs)
        local allInds = Core.SafeGet(widget, "AllWorldIndicators")
        if allInds then
            for _, entry in ipairs(Core.SnapshotTArray(allInds)) do
                if entry ~= nil then
                    local indW = Core.SafeGet(entry, "Widget")
                    local indVM = Core.SafeGet(entry, "ViewModel")
                    if Core.IsValidObj(indW) and not Core.IsTemplateWidget(indW) then
                        local isPlayerInd = Core.IsA(indW, "/Script/PortalWarsUI.PortalWarsUIPlayerWorldIndicatorWidget")
                        if not isPlayerInd and Core.IsValidObj(indVM) then
                            isPlayerInd = Core.IsA(indVM, "/Script/PortalWarsUI.PortalWarsUIPlayerIndicatorViewModel")
                        end
                        if isPlayerInd then
                            cache.world_indicators[Core.GetAddressKey(indW)] = {
                                widget = indW,
                                vm = Core.IsValidObj(indVM) and indVM or nil,
                            }
                        elseif Core.IsValidObj(indVM) then
                            local vmAddr = Core.GetAddressKey(indVM)
                            if Core.IsA(indVM, "/Script/PortalWarsSplitball.PortalWarsUISplitballIndicatorViewModel")
                                or Core.IsA(indVM, "/Script/PortalWarsFirecracker.PortalWarsUIBombIndicatorViewModel")
                                or Core.IsA(indVM, "/Script/PortalWarsFirecracker.PortalWarsUIBombPlantZoneIndicatorViewModel")
                                or Core.IsA(indVM, "/Script/PortalWarsUI.PortalWarsUIObjectivePickupIndicatorViewModel")
                            then
                                cache.objective_indicator_vms[vmAddr] = indVM
                            elseif Core.IsA(indVM, "/Script/PortalWarsCapturePoints.PortalWarsUICapturePointIndicatorViewModel") then
                                cache.capture_point_vms[vmAddr] = indVM
                            end
                        end
                    end
                end
            end
        end

        if Core.IsA(widget, "/Script/PortalWarsUI.PortalWarsUIPlayerWorldIndicatorWidget") then
            cache.world_indicators[wAddr] = cache.world_indicators[wAddr] or { widget = widget, vm = nil }
        end

        -- MatchStatusVM (Scoreboard, Team Scores, InventoryVM & InGameStatsVM per player!)
        local msVM = Core.SafeGet(widget, "MatchStatusVM")
        if Core.IsValidObj(msVM) then
            cache.match_status_vm = msVM
            local tArr = Core.SafeGet(msVM, "TeamVMs")
            if tArr then
                for _, tvm in ipairs(Core.SnapshotTArray(tArr)) do
                    if Core.IsValidObj(tvm) then
                        local pArr = Core.SafeGet(tvm, "TeamPlayerVMs")
                        if pArr then
                            for _, mpvm in ipairs(Core.SnapshotTArray(pArr)) do
                                if Core.IsValidObj(mpvm) then
                                    local pvm = Core.SafeGet(mpvm, "PlayerVM")
                                    local ips = Core.SafeGet(mpvm, "InternalPlayerState")
                                    if Core.IsValidObj(ips) then
                                        cache.match_player_vms_by_ps[Core.GetAddressKey(ips)] = mpvm
                                        if Core.IsValidObj(pvm) then
                                            cache.player_vms[Core.GetAddressKey(pvm)] = { pvm = pvm, ps = ips }
                                        end
                                    end
                                end
                            end
                        end
                    end
                end
            end
        end

        -- WBP_PlayerNameAndClan & WBP_InWorldPlayerHeader
        local txtName = Core.SafeGet(widget, "TXT_Name")
        if Core.IsValidObj(txtName) then
            local txtOutline = Core.SafeGet(widget, "TXT_Name_Outline")
            cache.name_widgets[#cache.name_widgets + 1] = {
                txt = txtName,
                outline = Core.IsValidObj(txtOutline) and txtOutline or nil,
            }
        end

        local pNameTxt = Core.SafeGet(widget, "PlayerNameText")
        if Core.IsValidObj(pNameTxt) then
            cache.name_widgets[#cache.name_widgets + 1] = {
                txt = pNameTxt,
                outline = nil,
            }
        end

        if full:find("TextBlock", 1, true) then
            if IsRelevantNameTextBlock(full) then
                cache.text_widgets[#cache.text_widgets + 1] = widget
            end
            return
        end

        local wt = Core.SafeGet(widget, "WidgetTree")
        if Core.IsValidObj(wt) then
            local allW = Core.SafeGet(wt, "AllWidgets")
            if allW then
                for _, child in ipairs(Core.SnapshotTArray(allW)) do
                    if visitedCount >= MAX_WIDGETS then break end
                    if Core.IsValidObj(child) then
                        local cFull = Core.GetObjFullName(child)
                        if not IsTemplateFullName(cFull) then
                            if cFull:find("TextBlock", 1, true) then
                                local cAddr = Core.GetAddressKey(child)
                                if not seenWidgets[cAddr] then
                                    seenWidgets[cAddr] = true
                                    visitedCount = visitedCount + 1
                                    if IsRelevantNameTextBlock(cFull) then
                                        cache.text_widgets[#cache.text_widgets + 1] = child
                                    end
                                end
                            elseif Core.SafeGet(child, "WidgetTree") ~= nil
                                or Core.SafeGet(child, "TXT_Name") ~= nil
                                or Core.SafeGet(child, "PlayerNameText") ~= nil
                                or Core.SafeGet(child, "MatchStatusVM") ~= nil
                                or Core.SafeGet(child, "AllWorldIndicators") ~= nil
                                or cFull:find("WBP_", 1, true)
                                or cFull:find("SBP_", 1, true)
                            then
                                ScanWidgetTree(child, depth + 1)
                            end
                        end
                    end
                end
            end
        end
    end

    local function VisitScene(scene, depth)
        if depth > 4 or not Core.IsValidObj(scene) or Core.IsTemplateWidget(scene) then return end
        local k = Core.GetAddressKey(scene)
        if seenScenes[k] then return end
        seenScenes[k] = true

        ScanWidgetTree(scene, 0)

        local subStack = Core.SafeGet(scene, "SceneStackWidget")
        if Core.IsValidObj(subStack) then
            local subArr = Core.SafeGet(subStack, "SortedScenes")
            if subArr then
                for _, sub in ipairs(Core.SnapshotTArray(subArr)) do
                    VisitScene(sub, depth + 1)
                end
            end
        end
    end

    local layersArr = Core.SafeGet(root, "SortedSceneLayers")
    if layersArr then
        for _, layer in ipairs(Core.SnapshotTArray(layersArr)) do
            if Core.IsValidObj(layer) then
                local lFull = Core.GetObjFullName(layer)
                local isPauseLayer = lFull:find("PauseMenu", 1, true) ~= nil
                local isPopupLayer = lFull:find("Layer.Popup", 1, true) ~= nil
                local stacksArr = Core.SafeGet(layer, "SortedSceneStacks")
                if stacksArr then
                    for _, stack in ipairs(Core.SnapshotTArray(stacksArr)) do
                        if Core.IsValidObj(stack) then
                            if isPauseLayer then
                                cache.pause_stacks[#cache.pause_stacks + 1] = stack
                            elseif isPopupLayer then
                                cache.popup_stacks[#cache.popup_stacks + 1] = stack
                            end
                            local scenesArr = Core.SafeGet(stack, "SortedScenes")
                            if scenesArr then
                                for _, scene in ipairs(Core.SnapshotTArray(scenesArr)) do
                                    VisitScene(scene, 0)
                                end
                            end
                        end
                    end
                end
            end
        end
    end

    return cache
end

function Slots.GetLiveTextChatWidget(ctx)
    local cache = Slots.CollectSceneWidgetsO1(ctx, false)
    if cache and ctx.Core.IsValidObj(cache.chat_widget) then
        return cache.chat_widget
    end
    return nil
end

--- O(1) check whether a Pause Menu, Settings Screen, or Modal Popup overlay is currently open.
function Slots.IsPauseOrPopupOpen(ctx)
    local Core = ctx.Core
    local cache = Slots.CollectSceneWidgetsO1(ctx, false)
    if not cache then return false end

    local function HasVisibleScene(stacks)
        for _, stack in ipairs(stacks or {}) do
            if Core.IsValidObj(stack) then
                local arr = Core.SafeGet(stack, "SortedScenes")
                if arr and Core.GetTArrayCount(arr) ~= 0 then
                    for _, sc in ipairs(Core.SnapshotTArray(arr)) do
                        if Core.IsValidObj(sc) and not Core.IsTemplateWidget(sc) and IsWidgetVisible(Core, sc) then
                            return true
                        end
                    end
                end
            end
        end
        return false
    end

    if HasVisibleScene(cache.pause_stacks) then return true end
    if HasVisibleScene(cache.popup_stacks) then return true end
    return false
end

--------------------------------------------------------------------------------
-- 5. Non-Duplicating Unlimited Slot Prefixes & Overhead Nameplate Visuals
--------------------------------------------------------------------------------

local function ApplyPlayerStateName(ctx, ps, newName)
    local Core = ctx.Core
    if not Core.IsValidObj(ps) or type(newName) ~= "string" or #newName == 0 then return false end
    local cur = Core.GetPlayerNameSafe(ps)
    if cur == newName then return true end

    local gm = ctx.Engine:GetGameMode(false)
    if Core.IsValidObj(gm) then
        local ctrl = Slots.ResolveControllerForPS(Core, ps)
        if Core.IsValidObj(ctrl) then
            if Core.SafeCall(gm, "ChangeName", ctrl, newName, true) then
                return true
            end
        end
    end

    if Core.SafeCall(ps, "SetPlayerName", newName) then
        Core.SafeCall(ps, "OnRep_PlayerName")
        return true
    end

    if Core.SafeSet(ps, "PlayerNamePrivate", newName) then
        Core.SafeCall(ps, "OnRep_PlayerName")
        return true
    end

    return false
end

local function ApplyTextBlockPrefix(Core, tb, nameToSlot, touchedMap)
    if not Core.IsValidObj(tb) then return end
    local okT, rawFText = Core.SafeCall(tb, "GetText")
    if not okT or rawFText == nil then return end
    local curStr = Core.Trim(Core.ToLuaString(rawFText))
    if #curStr == 0 then return end

    local cleanStr = Core.Trim(Slots.StripSlotPrefix(curStr))
    local slotNum = nameToSlot[cleanStr:lower()]
    if not slotNum then return end

    local targetStr = Slots.FormatSlotName(slotNum, cleanStr)
    if curStr == targetStr then return end

    local addr = Core.GetAddressKey(tb)
    if not touchedMap[addr] then
        touchedMap[addr] = { obj = tb, orig = cleanStr }
    end
    Core.SafeCall(tb, "SetText", Core.MakeFText(targetStr))
end

--- Fast O(1) pass over already-cached scoreboard/HUD text widgets for ALL dynamic slots.
function Slots.ApplyWidgetPrefixesFast(ctx)
    local Core = ctx.Core
    if not ctx.state.is_spectating then return end
    if ctx.config.show_slot_prefixes == false or ctx.config.prefix_scoreboard_widgets == false then
        return
    end

    local nameToSlot = {}
    for _, entry in ipairs(ctx.state.slot_order or {}) do
        if entry.slot and #entry.base_name > 0 and entry.base_name ~= "<Unknown>" then
            nameToSlot[entry.base_name_lower] = entry.slot
        end
    end

    local uiCache = Slots.CollectSceneWidgetsO1(ctx, false)
    if not uiCache then return end

    for pvmAddr, rec in pairs(uiCache.player_vms or {}) do
        if Core.IsValidObj(rec.pvm) and Core.IsValidObj(rec.ps) then
            local entry = ctx.state.players_by_addr[Core.GetAddressKey(rec.ps)]
            if entry and entry.slot then
                local desired = Slots.FormatSlotName(entry.slot, entry.base_name)
                local curVM = Core.Trim(Core.ToLuaString(Core.SafeGet(rec.pvm, "UserName")))
                if curVM ~= desired then
                    if not ctx.state.prefixed_vms[pvmAddr] then
                        ctx.state.prefixed_vms[pvmAddr] = { pvm = rec.pvm, orig = entry.base_name }
                    end
                    Core.SafeSet(rec.pvm, "UserName", Core.MakeFText(desired))
                end
            end
        end
    end

    for _, nw in ipairs(uiCache.name_widgets or {}) do
        ApplyTextBlockPrefix(Core, nw.txt, nameToSlot, ctx.state.prefixed_texts)
        if Core.IsValidObj(nw.outline) then
            ApplyTextBlockPrefix(Core, nw.outline, nameToSlot, ctx.state.prefixed_texts)
        end
    end

    for _, tb in ipairs(uiCache.text_widgets or {}) do
        ApplyTextBlockPrefix(Core, tb, nameToSlot, ctx.state.prefixed_texts)
    end
end

function Slots.ApplyPrefixes(ctx, forceUiRescan)
    local Core = ctx.Core
    if not ctx.state.is_spectating then return end

    for _, entry in ipairs(ctx.state.slot_order or {}) do
        if entry.slot and Core.IsValidObj(entry.ps) and #entry.base_name > 0 and entry.base_name ~= "<Unknown>" then
            local desired = Slots.FormatSlotName(entry.slot, entry.base_name)
            if ctx.config.prefix_player_state ~= false then
                local curName = Core.GetPlayerNameSafe(entry.ps)
                if curName ~= desired then
                    if ApplyPlayerStateName(ctx, entry.ps, desired) then
                        ctx.state.prefixed_ps[entry.ps_addr] = {
                            ps = entry.ps,
                            orig = entry.base_name,
                        }
                    end
                end
            end
        end
    end

    if ctx.config.prefix_scoreboard_widgets ~= false then
        if forceUiRescan then
            Slots.CollectSceneWidgetsO1(ctx, true)
        end
        Slots.ApplyWidgetPrefixesFast(ctx)
    end
end

--- Enlarges overhead player nameplates & extends visibility ONLY while actively spectating.
--- Strictly records & restores `bIsRevealed` so enemy indicators never stay leaked in gameplay!
function Slots.ApplyPlayerNameVisuals(ctx)
    local Core = ctx.Core
    if not ctx.state.is_spectating then return end
    if ctx.IsActivelySpectating and not ctx.IsActivelySpectating() then return end

    local scale = math.max(0.75, math.min(2.5, tonumber(ctx.config.player_name_scale) or 1.35))
    local xrayOn = (ctx.state.xray_enabled == true)
    local xrayRange = math.max(50000.0, tonumber(ctx.config.xray_range) or 1000000.0)

    local uiCache = Slots.CollectSceneWidgetsO1(ctx, false)
    if not uiCache then return end

    ctx.state.scaled_indicators = ctx.state.scaled_indicators or {}
    ctx.state.scaled_indicator_vms = ctx.state.scaled_indicator_vms or {}
    ctx.state.scaled_name_widgets = ctx.state.scaled_name_widgets or {}

    local indCount = 0
    for addr, rec in pairs(uiCache.world_indicators or {}) do
        local indW = rec.widget
        local indVM = rec.vm
        if Core.IsValidObj(indW) then
            indCount = indCount + 1
            local saved = ctx.state.scaled_indicators[addr]
            if not saved then
                local origScaleMod = Core.SafeGet(indW, "ScaleModifier")
                local origFade = IsTruthyFlag(Core.SafeGet(indW, "bShouldActuallyFadeWidgets"))
                local origLOS = IsTruthyFlag(Core.SafeGet(indW, "bNeedsLineOfSightNotify"))
                local fd = Core.SafeGet(indW, "FadeDistances")
                local origFarFade = fd and IsTruthyFlag(Core.SafeGet(fd, "bFadeOutFarFromCamera")) or false
                local origOutStart = fd and Core.SafeGet(fd, "FadeOutStartDist") or nil
                local origOutEnd = fd and Core.SafeGet(fd, "FadeOutEndDist") or nil
                saved = {
                    widget = indW,
                    orig_scale_mod = type(origScaleMod) == "number" and origScaleMod or 1.0,
                    orig_fade = origFade,
                    orig_los = origLOS,
                    orig_far_fade = origFarFade,
                    orig_out_start = (type(origOutStart) == "number" and origOutStart < 40000.0) and origOutStart or nil,
                    orig_out_end = (type(origOutEnd) == "number" and origOutEnd < 40000.0) and origOutEnd or nil,
                }
                ctx.state.scaled_indicators[addr] = saved
            end

            if saved.applied_scale ~= scale or saved.applied_xray ~= xrayOn then
                saved.applied_scale = scale
                saved.applied_xray = xrayOn

                Core.SafeSet(indW, "ScaleModifier", saved.orig_scale_mod * scale)
                Core.SafeCall(indW, "SetRenderScale", { X = scale, Y = scale })

                if xrayOn then
                    SafeSetBool(Core, indW, "bShouldActuallyFadeWidgets", false)
                    SafeSetBool(Core, indW, "bNeedsLineOfSightNotify", false)
                    local fd = Core.SafeGet(indW, "FadeDistances")
                    if fd ~= nil then
                        pcall(function()
                            fd.bFadeOutFarFromCamera = false
                            fd.FadeOutStartDist = xrayRange
                            fd.FadeOutEndDist = xrayRange
                        end)
                    end
                else
                    SafeSetBool(Core, indW, "bShouldActuallyFadeWidgets", saved.orig_fade)
                    SafeSetBool(Core, indW, "bNeedsLineOfSightNotify", saved.orig_los)
                    local fd = Core.SafeGet(indW, "FadeDistances")
                    if fd ~= nil then
                        pcall(function()
                            fd.bFadeOutFarFromCamera = saved.orig_far_fade
                            if saved.orig_out_start then fd.FadeOutStartDist = saved.orig_out_start end
                            if saved.orig_out_end then fd.FadeOutEndDist = saved.orig_out_end end
                        end)
                    end
                end
            end
        end

        if Core.IsValidObj(indVM) then
            local vmAddr = Core.GetAddressKey(indVM)
            local savedVM = ctx.state.scaled_indicator_vms[vmAddr]
            if not savedVM then
                local origMaxDist = Core.SafeGet(indVM, "MaxVisibleDistanceForEnemy")
                local origAimDist = Core.SafeGet(indVM, "EnemyAimedAtVisibilityDistance")
                local origRevealed = IsTruthyFlag(Core.SafeGet(indVM, "bIsRevealed"))
                savedVM = {
                    vm = indVM,
                    orig_max_dist = (type(origMaxDist) == "number" and origMaxDist < 40000.0) and origMaxDist or 3500.0,
                    orig_aim_dist = (type(origAimDist) == "number" and origAimDist < 40000.0) and origAimDist or 6000.0,
                    orig_revealed = origRevealed,
                }
                ctx.state.scaled_indicator_vms[vmAddr] = savedVM
            end

            if savedVM.applied_xray ~= xrayOn then
                savedVM.applied_xray = xrayOn
                if xrayOn then
                    ctx.state.xray_dirty = true
                    Core.SafeSet(indVM, "MaxVisibleDistanceForEnemy", xrayRange)
                    Core.SafeSet(indVM, "EnemyAimedAtVisibilityDistance", xrayRange)
                    SafeSetBool(Core, indVM, "bIsRevealed", true)
                else
                    Core.SafeSet(indVM, "MaxVisibleDistanceForEnemy", savedVM.orig_max_dist)
                    Core.SafeSet(indVM, "EnemyAimedAtVisibilityDistance", savedVM.orig_aim_dist)
                    SafeSetBool(Core, indVM, "bIsRevealed", false)
                end
            end
        end
    end

    for _, nw in ipairs(uiCache.name_widgets or {}) do
        if Core.IsValidObj(nw.txt) then
            local nAddr = Core.GetAddressKey(nw.txt)
            local rec = ctx.state.scaled_name_widgets[nAddr]
            if rec == nil then
                local full = Core.GetObjFullName(nw.txt)
                local isScoreboard = full:find("Scoreboard", 1, true) ~= nil
                local isOverheadOrSpec = full:find("Indicator", 1, true) ~= nil
                    or full:find("InWorld", 1, true) ~= nil
                    or full:find("Spectat", 1, true) ~= nil
                rec = { obj = nw.txt, eligible = (isOverheadOrSpec and not isScoreboard), applied_scale = nil }
                ctx.state.scaled_name_widgets[nAddr] = rec
            end
            if rec.eligible and rec.applied_scale ~= scale then
                rec.applied_scale = scale
                Core.SafeCall(nw.txt, "SetRenderScale", { X = scale, Y = scale })
                if Core.IsValidObj(nw.outline) then
                    local oAddr = Core.GetAddressKey(nw.outline)
                    ctx.state.scaled_name_widgets[oAddr] = { obj = nw.outline, eligible = true, applied_scale = scale }
                    Core.SafeCall(nw.outline, "SetRenderScale", { X = scale, Y = scale })
                end
            end
        end
    end

    ctx.state.last_indicator_count = indCount
end

function Slots.RestorePlayerNameVisuals(ctx)
    local Core = ctx.Core

    for addr, saved in pairs(ctx.state.scaled_indicators or {}) do
        if Core.IsValidObj(saved.widget) then
            Core.SafeSet(saved.widget, "ScaleModifier", saved.orig_scale_mod or 1.0)
            Core.SafeCall(saved.widget, "SetRenderScale", { X = 1.0, Y = 1.0 })
            SafeSetBool(Core, saved.widget, "bShouldActuallyFadeWidgets", saved.orig_fade)
            SafeSetBool(Core, saved.widget, "bNeedsLineOfSightNotify", saved.orig_los)
            local fd = Core.SafeGet(saved.widget, "FadeDistances")
            if fd ~= nil then
                pcall(function()
                    fd.bFadeOutFarFromCamera = saved.orig_far_fade
                    if saved.orig_out_start then fd.FadeOutStartDist = saved.orig_out_start end
                    if saved.orig_out_end then fd.FadeOutEndDist = saved.orig_out_end end
                end)
            end
        end
        ctx.state.scaled_indicators[addr] = nil
    end

    for addr, savedVM in pairs(ctx.state.scaled_indicator_vms or {}) do
        if Core.IsValidObj(savedVM.vm) then
            Core.SafeSet(savedVM.vm, "MaxVisibleDistanceForEnemy", savedVM.orig_max_dist or 3500.0)
            Core.SafeSet(savedVM.vm, "EnemyAimedAtVisibilityDistance", savedVM.orig_aim_dist or 6000.0)
            -- Always clear our forced spectator reveal flag on exit!
            SafeSetBool(Core, savedVM.vm, "bIsRevealed", false)
        end
        ctx.state.scaled_indicator_vms[addr] = nil
    end

    for addr, rec in pairs(ctx.state.scaled_name_widgets or {}) do
        if rec.eligible and Core.IsValidObj(rec.obj) then
            Core.SafeCall(rec.obj, "SetRenderScale", { X = 1.0, Y = 1.0 })
        end
        ctx.state.scaled_name_widgets[addr] = nil
    end
end

function Slots.RestoreAllPrefixes(ctx)
    local Core = ctx.Core
    Slots.RestorePlayerNameVisuals(ctx)

    for addr, rec in pairs(ctx.state.prefixed_ps or {}) do
        if Core.IsValidObj(rec.ps) and type(rec.orig) == "string" and #rec.orig > 0 then
            ApplyPlayerStateName(ctx, rec.ps, rec.orig)
        end
        ctx.state.prefixed_ps[addr] = nil
    end

    for addr, rec in pairs(ctx.state.prefixed_vms or {}) do
        if Core.IsValidObj(rec.pvm) and type(rec.orig) == "string" and #rec.orig > 0 then
            Core.SafeSet(rec.pvm, "UserName", Core.MakeFText(rec.orig))
        end
        ctx.state.prefixed_vms[addr] = nil
    end

    for addr, rec in pairs(ctx.state.prefixed_texts or {}) do
        if Core.IsValidObj(rec.obj) and type(rec.orig) == "string" and #rec.orig > 0 then
            Core.SafeCall(rec.obj, "SetText", Core.MakeFText(rec.orig))
        end
        ctx.state.prefixed_texts[addr] = nil
    end
end

return Slots
