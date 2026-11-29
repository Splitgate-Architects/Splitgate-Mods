-- ============================================================================
-- BotChatter Module: renamer.lua
-- Renames AI bots cleanly via replication-safe AGameModeBase::ChangeName
-- and automatically avoids colliding with any human player's display name.
-- ============================================================================

local Renamer = {}

local function ShuffleCopy(list)
    local out = {}
    for i = 1, #list do out[i] = list[i] end
    for i = #out, 2, -1 do
        local j = math.random(1, i)
        out[i], out[j] = out[j], out[i]
    end
    return out
end

function Renamer.ResetMatchState(ctx)
    ctx.state.renamed_bots = {}
    ctx.state.used_bot_names = {}
    ctx.state.name_pool = {}
    ctx.state.name_pool_idx = 0
end

local function BuildNamePool(ctx)
    local raw = (type(ctx.bot_names) == "table" and type(ctx.bot_names.random_names) == "table") and ctx.bot_names.random_names or {}
    local clean = {}
    for _, n in ipairs(raw) do
        if type(n) == "string" then
            local t = ctx.Core.Trim(n)
            if #t > 0 then clean[#clean + 1] = t end
        end
    end
    local cfg = ctx.config.renamer or {}
    if cfg.random_order ~= false then
        ctx.state.name_pool = ShuffleCopy(clean)
    else
        ctx.state.name_pool = clean
    end
    ctx.state.name_pool_idx = 0
end

local function PickNextName(ctx, originalName, blockedLower)
    local cfg = ctx.config.renamer or {}
    local fixed = (type(ctx.bot_names) == "table" and type(ctx.bot_names.fixed_names) == "table") and ctx.bot_names.fixed_names or {}

    -- 1) Explicit fixed mapping (e.g. "Ace 0": "AlphaBot")
    local chosen = fixed[originalName]
    if type(chosen) == "string" and #ctx.Core.Trim(chosen) > 0 then
        local c = ctx.Core.Trim(chosen)
        if not blockedLower[c:lower()] then
            return c
        end
    end

    -- 2) Pool pick avoiding used & human names
    if #ctx.state.name_pool == 0 then
        BuildNamePool(ctx)
    end
    if #ctx.state.name_pool == 0 then
        return nil
    end

    local poolLen = #ctx.state.name_pool
    -- First pass: unused base name not colliding with any human
    for _ = 1, poolLen do
        ctx.state.name_pool_idx = (ctx.state.name_pool_idx % poolLen) + 1
        local cand = ctx.state.name_pool[ctx.state.name_pool_idx]
        local low = cand:lower()
        if not ctx.state.used_bot_names[low] and not blockedLower[low] then
            ctx.state.used_bot_names[low] = true
            return cand
        end
    end

    -- Second pass (e.g. 20+ bots with fewer names in list): append " 2", " 3", ...
    for suffix = 2, 16 do
        for _ = 1, poolLen do
            ctx.state.name_pool_idx = (ctx.state.name_pool_idx % poolLen) + 1
            local base = ctx.state.name_pool[ctx.state.name_pool_idx]
            if not blockedLower[base:lower()] then
                local cand = base .. " " .. tostring(suffix)
                local low = cand:lower()
                if not ctx.state.used_bot_names[low] and not blockedLower[low] then
                    ctx.state.used_bot_names[low] = true
                    return cand
                end
            end
        end
    end

    return nil
end

function Renamer.ApplyToBots(ctx, allPlayerStates, forceAll)
    local Core = ctx.Core
    local gm = ctx.Engine:GetGameMode()
    if not Core.IsValidObj(gm) then return 0 end

    local cfg = ctx.config.renamer or {}
    local blockedLower = {}

    if cfg.avoid_human_names ~= false then
        for _, ps in ipairs(allPlayerStates) do
            if Core.IsValidObj(ps) and not Core.IsBotPlayerState(ps) then
                local hName = Core.GetPlayerNameSafe(ps)
                if hName ~= "<Unknown>" then
                    blockedLower[hName:lower()] = true
                end
            end
        end
    end

    if forceAll then
        Renamer.ResetMatchState(ctx)
    end

    local prefix = tostring(cfg.prefix or "")
    local suffix = tostring(cfg.suffix or "")
    local renamedCount = 0

    for _, ps in ipairs(allPlayerStates) do
        if Core.IsValidObj(ps) and Core.IsBotPlayerState(ps) then
            local addr = Core.GetAddressKey(ps)
            if not ctx.state.renamed_bots[addr] then
                local okO, ctrl = Core.SafeCall(ps, "GetOwner")
                if not (okO and Core.IsValidObj(ctrl)) then ctrl = nil end
                if not Core.IsValidObj(ctrl) then
                    local pawn = Core.SafeGet(ps, "PawnPrivate")
                    if Core.IsValidObj(pawn) then ctrl = Core.SafeGet(pawn, "Controller") end
                end
                if Core.IsValidObj(ctrl) then
                    local oldName = Core.GetPlayerNameSafe(ps)
                    local newBase = PickNextName(ctx, oldName, blockedLower)
                    if newBase then
                        local fullNew = prefix .. newBase .. suffix
                        local ok = Core.SafeCall(gm, "ChangeName", ctrl, fullNew, true)
                        if ok then
                            ctx.state.renamed_bots[addr] = fullNew
                            renamedCount = renamedCount + 1
                            ctx.Log(string.format("[RENAME] '%s' -> '%s'", oldName, fullNew))
                        end
                    end
                end
            end
        end
    end

    return renamedCount
end

return Renamer
