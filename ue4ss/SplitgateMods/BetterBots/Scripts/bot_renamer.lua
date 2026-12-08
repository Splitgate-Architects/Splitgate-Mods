-- ============================================================================
-- BetterBots Module: bot_renamer.lua (v2.0 — Merged from BotChatter)
-- 100% Host-Only Replication-Safe Bot Renamer via AGameModeBase::ChangeName
--
-- Performance & Safety Guarantees:
--   - Zero duplicate PlayerArray / FindAllOf scans: operates directly on
--     BetterBots' already-cached O(1) PlayerState & AIController references.
--   - Automatically avoids colliding with any human player's display name.
--   - Updates BetterBots' cached `info.name` & `rec.name` immediately so
--     telemetry, events, and chatter always show the renamed bot name.
-- ============================================================================

local BotRenamer = {}

local Core = nil
local EngineCtx = nil
local LogFn = function() end
local NamesData = { fixed_names = {}, random_names = {} }

local State = {
    renamed_bots = {},      -- psAddr -> newName
    used_bot_names = {},    -- lowerName -> true
    known_bot_names_low = {}, -- lowerName -> true (used by chatter to ignore bot messages)
    rename_attempts = {},   -- psAddr -> attempt count
    given_up_bots = {},     -- psAddr -> true (cap retries at 3 or pool exhaustion)
    fixed_queue = {},       -- array of guaranteed fixed names (when fixed_names is a JSON array)
    fixed_queue_idx = 0,
    name_pool = {},
    name_pool_idx = 0,
    renamed_count = 0,
}

local function ShuffleCopy(list)
    local out = {}
    for i = 1, #list do out[i] = list[i] end
    for i = #out, 2, -1 do
        local j = math.random(1, i)
        out[i], out[j] = out[j], out[i]
    end
    return out
end

function BotRenamer.Init(opts)
    Core = opts.Core
    EngineCtx = opts.EngineCtx
    LogFn = opts.Log or function() end
end

function BotRenamer.SetNamesData(data)
    if type(data) == "table" then
        NamesData = data
    end
end

function BotRenamer.ResetMatchState()
    State.renamed_bots = {}
    State.used_bot_names = {}
    State.known_bot_names_low = {}
    State.rename_attempts = {}
    State.given_up_bots = {}
    State.fixed_queue = {}
    State.fixed_queue_idx = 0
    State.name_pool = {}
    State.name_pool_idx = 0
    State.renamed_count = 0
end

function BotRenamer.NeedsRename(psAddr)
    if not psAddr then return false end
    return State.renamed_bots[psAddr] == nil and State.given_up_bots[psAddr] ~= true
end

local function BuildNamePool(cfg)
    local raw = (type(NamesData) == "table" and type(NamesData.random_names) == "table") and NamesData.random_names or {}
    local clean = {}
    for i = 1, #raw do
        local n = raw[i]
        if type(n) == "string" then
            local t = Core.Trim(n)
            if #t > 0 then clean[#clean + 1] = t end
        end
    end
    if type(cfg) ~= "table" or cfg.random_order ~= false then
        State.name_pool = ShuffleCopy(clean)
    else
        State.name_pool = clean
    end
    State.name_pool_idx = 0

    -- Also support `fixed_names` as a JSON array (guaranteed names picked FIRST every match!)
    State.fixed_queue = {}
    State.fixed_queue_idx = 0
    local fixed = (type(NamesData) == "table" and type(NamesData.fixed_names) == "table") and NamesData.fixed_names or {}
    for i = 1, #fixed do
        if type(fixed[i]) == "string" then
            local t = Core.Trim(fixed[i])
            if #t > 0 then State.fixed_queue[#State.fixed_queue + 1] = t end
        end
    end
end

local function PickNextName(originalName, blockedLower, cfg)
    local fixed = (type(NamesData) == "table" and type(NamesData.fixed_names) == "table") and NamesData.fixed_names or {}

    -- 1) Explicit dictionary mapping (e.g. "Ace 0": "AlphaBot")
    local chosen = fixed[originalName]
    if type(chosen) == "string" then
        local c = Core.Trim(chosen)
        if #c > 0 and not blockedLower[c:lower()] and not State.used_bot_names[c:lower()] then
            State.used_bot_names[c:lower()] = true
            return c
        end
    end

    if #State.name_pool == 0 and #State.fixed_queue == 0 then
        BuildNamePool(cfg)
    end

    -- 2) Guaranteed fixed_names array entries (e.g. ["GroovyGrandma", "Rod", "Blaze"]) picked FIRST!
    while State.fixed_queue_idx < #State.fixed_queue do
        State.fixed_queue_idx = State.fixed_queue_idx + 1
        local cand = State.fixed_queue[State.fixed_queue_idx]
        local low = cand:lower()
        if not State.used_bot_names[low] and not blockedLower[low] then
            State.used_bot_names[low] = true
            return cand
        end
    end

    if #State.name_pool == 0 then
        return nil
    end

    local poolLen = #State.name_pool
    for _ = 1, poolLen do
        State.name_pool_idx = (State.name_pool_idx % poolLen) + 1
        local cand = State.name_pool[State.name_pool_idx]
        local low = cand:lower()
        if not State.used_bot_names[low] and not blockedLower[low] then
            State.used_bot_names[low] = true
            return cand
        end
    end

    -- Overflow (20+ bots with fewer names): append " 2", " 3", ...
    for suffix = 2, 16 do
        for _ = 1, poolLen do
            State.name_pool_idx = (State.name_pool_idx % poolLen) + 1
            local base = State.name_pool[State.name_pool_idx]
            if not blockedLower[base:lower()] then
                local cand = base .. " " .. tostring(suffix)
                local low = cand:lower()
                if not State.used_bot_names[low] and not blockedLower[low] then
                    State.used_bot_names[low] = true
                    return cand
                end
            end
        end
    end

    return nil
end

--- Renames un-renamed bots in `entries`: array of `{ ps, ps_addr, ctrl, is_bot, info, rec }`.
--- Returns count of newly renamed bots.
function BotRenamer.ApplyToEntries(entries, cfg, forceAll)
    if type(cfg) == "table" and cfg.enabled == false then return 0 end
    if not Core or not EngineCtx then return 0 end
    local gm = EngineCtx:GetGameMode()
    if not Core.IsValidObj(gm) then return 0 end

    if forceAll then
        BotRenamer.ResetMatchState()
    end

    -- Collect human names to avoid collisions
    local blockedLower = {}
    if type(cfg) ~= "table" or cfg.avoid_human_names ~= false then
        for i = 1, #entries do
            local e = entries[i]
            if e and not e.is_bot and Core.IsValidObj(e.ps) then
                local hName = (e.info and e.info.name) or Core.GetPlayerNameSafe(e.ps)
                if hName and hName ~= "<Unknown>" and #hName > 0 then
                    blockedLower[hName:lower()] = true
                end
            end
        end
    end

    local prefix = tostring((cfg and cfg.prefix) or "")
    local suffix = tostring((cfg and cfg.suffix) or "")
    local renamedNow = 0

    for i = 1, #entries do
        local e = entries[i]
        if e and e.is_bot and Core.IsValidObj(e.ps) and e.ps_addr then
            local already = State.renamed_bots[e.ps_addr]
            if already then
                State.known_bot_names_low[already:lower()] = true
            elseif not State.given_up_bots[e.ps_addr] and Core.IsValidObj(e.ctrl) then
                local oldName = Core.GetPlayerNameSafe(e.ps)
                local newBase = PickNextName(oldName, blockedLower, cfg)
                if newBase then
                    local fullNew = prefix .. newBase .. suffix
                    local ok = Core.SafeCall(gm, "ChangeName", e.ctrl, fullNew, true)
                    if ok then
                        State.renamed_bots[e.ps_addr] = fullNew
                        State.known_bot_names_low[fullNew:lower()] = true
                        State.renamed_count = State.renamed_count + 1
                        if e.info then e.info.name = fullNew end
                        if e.rec then e.rec.name = fullNew end
                        renamedNow = renamedNow + 1
                        LogFn(string.format("[Renamer] '%s' -> '%s'", oldName, fullNew))
                    else
                        State.used_bot_names[newBase:lower()] = nil
                        local att = (State.rename_attempts[e.ps_addr] or 0) + 1
                        State.rename_attempts[e.ps_addr] = att
                        if att >= 3 then
                            State.given_up_bots[e.ps_addr] = true
                        end
                    end
                else
                    State.given_up_bots[e.ps_addr] = true
                    if oldName and #oldName > 0 then
                        State.known_bot_names_low[oldName:lower()] = true
                    end
                end
            end
        end
    end

    return renamedNow
end

function BotRenamer.IsKnownBotName(name)
    if type(name) ~= "string" or #name == 0 then return false end
    return State.known_bot_names_low[name:lower()] == true
end

function BotRenamer.GetRenamedMap()
    return State.renamed_bots
end

function BotRenamer.GetSummary()
    return {
        renamed_count = State.renamed_count,
        random_pool_size = (type(NamesData.random_names) == "table") and #NamesData.random_names or 0,
        fixed_pool_size = (type(NamesData.fixed_names) == "table") and #NamesData.fixed_names or 0,
    }
end

return BotRenamer
