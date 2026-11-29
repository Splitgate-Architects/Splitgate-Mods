-- ============================================================================
-- BotChatter (SplitgateMods - Modular Entry Point)
-- Modules: renamer, chatter, commands (toggleable in config.json)
-- ============================================================================

local MOD_NAME = "BotChatter"

local function BootstrapShared()
    local base = nil
    for entry in (package.path or ""):gmatch("[^;]+") do
        local norm = entry:gsub("\\", "/")
        local root = norm:match("^(.-/SplitgateMods)/" .. MOD_NAME .. "/[Ss]cripts/")
            or norm:match("^(.-/Mods)/" .. MOD_NAME .. "/[Ss]cripts/")
        if root and #root > 0 then base = root; break end
    end
    base = base or "SplitgateMods"
    package.path = base .. "/shared/?.lua;"
        .. base .. "/" .. MOD_NAME .. "/Scripts/?.lua;"
        .. (package.path or "")
    return base .. "/" .. MOD_NAME .. "/"
end

local MOD_DIR = BootstrapShared()
local Core = require("sg2_core")

math.randomseed(os.time())

local function Log(msg)
    print("[" .. MOD_NAME .. "] " .. tostring(msg) .. "\n")
end

local Ctx = {
    Core = Core,
    Engine = Core.CreateEngineContext(Log),
    Log = Log,
    mod_dir = MOD_DIR,
    config = {},
    phrases = {},
    bot_names = {},
    Modules = {},
    state = {
        active_gs_addr = "",
        cached_map_name = "this map",
        chat_vm_addr = "",
        last_chat_cnt = 0,
        renamed_bots = {},
        used_bot_names = {},
        known_bot_names_lower = {},
        bot_flag_by_addr = {},
        bot_nonbot_since = {},
        bot_name_by_addr = {},
        last_bots = {},
        name_pool = {},
        name_pool_idx = 0,
        tracked_dead_state = {},
        streaks = {},
        kills_on = {},
        bot_last_chat_time = {},
        recent_phrases = {},
        last_chat_time = 0,
        last_reply_time = 0,
        pre_match_sent = false,
        match_end_sent = false,
        match_saw_active = false,
    },
}

function Ctx.GetAllPlayerStates(gs)
    if not Core.IsValidObj(gs) then return {} end
    local arr = Core.SafeGet(gs, "PlayerArray")
    if not arr then return {} end
    local snap = Core.SnapshotTArray(arr)
    local out = {}
    for _, ps in ipairs(snap) do
        if Core.IsValidObj(ps) and not Core.IsCDO(ps) then
            out[#out + 1] = ps
        end
    end
    return out
end

function Ctx.GetBots(gs)
    local all = Ctx.GetAllPlayerStates(gs)
    local bots = {}
    for _, ps in ipairs(all) do
        if Core.IsBotPlayerState(ps) then
            bots[#bots + 1] = ps
        end
    end
    return bots
end

local DEFAULT_CONFIG = {
    enabled = true,
    host_only = true,
    debug_logging = false,
    poll_interval_ms = 500,
    modules = { renamer = true, chatter = true, commands = true },
    renamer = { random_order = true, avoid_human_names = true, prefix = "", suffix = "" },
    chatter = {
        global_cooldown_seconds = 22,
        per_bot_cooldown_seconds = 45,
        recent_phrase_history_size = 12,
        typing_ms_per_char = 35,
        pre_match_enabled = true,
        pre_match_min_bots = 1,
        pre_match_max_bots = 3,
        pre_match_delay_min_ms = 1500,
        pre_match_delay_max_ms = 5500,
        death_chat_enabled = true,
        death_chat_chance_human = 0.16,
        death_chat_chance_bot = 0.04,
        death_delay_min_ms = 1400,
        death_delay_max_ms = 3200,
        kill_chat_enabled = true,
        kill_chat_chance_human = 0.10,
        kill_chat_chance_bot = 0.02,
        kill_delay_min_ms = 1600,
        kill_delay_max_ms = 3400,
        revenge_chat_enabled = true,
        revenge_chat_chance = 0.40,
        streak_chat_enabled = true,
        streak_threshold = 3,
        streak_chat_chance = 0.35,
        reply_to_player_enabled = true,
        reply_to_player_chance = 0.65,
        reply_cooldown_seconds = 12,
        match_end_enabled = true,
        match_end_min_bots = 1,
        match_end_max_bots = 3,
        match_end_delay_min_ms = 1200,
        match_end_delay_max_ms = 4500,
    },
}

local DEFAULT_PHRASES = {
    pre_match = {},
    on_death = {},
    on_kill = {},
    on_revenge = {},
    on_streak = {},
    on_shutdown = {},
    match_end = {},
    reply_greeting = {},
    reply_gg = {},
    reply_compliment = {},
    reply_mention = {},
}

function Ctx.ReloadConfigs(reason)
    Ctx.config = Core.LoadJsonConfig(MOD_DIR .. "config.json", DEFAULT_CONFIG, Log)
    Ctx.phrases = Core.LoadJsonConfig(MOD_DIR .. "phrases.json", DEFAULT_PHRASES, Log)
    Ctx.bot_names = Core.LoadJsonConfig(
        MOD_DIR .. "bot_names.json",
        { fixed_names = {}, random_names = {} },
        Log
    )
    Log(string.format("(%s) Configs loaded (pre=%d, death=%d, kill=%d, revenge=%d, streak=%d, end=%d, names=%d)",
        tostring(reason),
        #(Ctx.phrases.pre_match or {}),
        #(Ctx.phrases.on_death or {}),
        #(Ctx.phrases.on_kill or {}),
        #(Ctx.phrases.on_revenge or {}),
        #(Ctx.phrases.on_streak or {}),
        #(Ctx.phrases.match_end or {}),
        #(Ctx.bot_names.random_names or {})
    ))
end

local function LoadModuleSafe(name)
    local modFlags = Ctx.config.modules or {}
    if modFlags[name] == false then
        Log("Module '" .. name .. "' disabled in config.json.")
        return nil
    end
    local ok, mod = pcall(require, name)
    if ok and type(mod) == "table" then
        return mod
    end
    Log("ERROR loading module '" .. name .. "': " .. tostring(mod))
    return nil
end

Ctx.ReloadConfigs("startup")
Ctx.Modules.renamer  = LoadModuleSafe("renamer")
Ctx.Modules.chatter  = LoadModuleSafe("chatter")
Ctx.Modules.commands = LoadModuleSafe("commands")

if Ctx.Modules.commands then
    pcall(Ctx.Modules.commands.Register, Ctx)
end

local function RunTickBody()
    if not Ctx.config.enabled then
        if Ctx.Modules.commands then pcall(Ctx.Modules.commands.PollChat, Ctx) end
        return
    end

    local gs = Ctx.Engine:GetGameState(false)
    if not Core.IsValidObj(gs) then
        Ctx.state.last_bots = {}
        if Ctx.Modules.commands then pcall(Ctx.Modules.commands.PollChat, Ctx) end
        return
    end
    if Ctx.config.host_only ~= false and not Ctx.Engine:IsListenServerHost(false) then
        return
    end

    local gsAddr = Core.GetAddressKey(gs)
    if gsAddr ~= Ctx.state.active_gs_addr then
        Ctx.state.active_gs_addr = gsAddr
        Ctx.state.cached_map_name = Ctx.Engine:GetCurrentMapDisplayName()
        Ctx.state.known_bot_names_lower = {}
        Ctx.state.bot_flag_by_addr = {}
        Ctx.state.bot_nonbot_since = {}
        Ctx.state.bot_name_by_addr = {}
        Ctx.state.last_bots = {}
        if Ctx.Modules.renamer then pcall(Ctx.Modules.renamer.ResetMatchState, Ctx) end
        if Ctx.Modules.chatter then pcall(Ctx.Modules.chatter.ResetMatchState, Ctx) end
    end

    local allPS = Ctx.GetAllPlayerStates(gs)
    if #allPS == 0 then return end

    -- Single cached classification pass per tick:
    -- Permanently cache true (bots stay bots); only lock false after 4.0s with a valid pawn
    -- so late-initializing bots (before AIController/bIsABot replicates) are never missed!
    local now = os.clock()
    local bots = {}
    local botFlags = Ctx.state.bot_flag_by_addr
    local nonBotSince = Ctx.state.bot_nonbot_since
    local botNamesCache = Ctx.state.bot_name_by_addr
    local renamedMap = Ctx.state.renamed_bots
    local needsRename = false

    for _, ps in ipairs(allPS) do
        local addr = Core.GetAddressKey(ps)
        local isBot = botFlags[addr]
        if isBot == nil then
            isBot = Core.IsBotPlayerState(ps)
            if isBot then
                botFlags[addr] = true
                nonBotSince[addr] = nil
            else
                if Core.IsValidObj(Core.SafeGet(ps, "PawnPrivate")) then
                    local firstSeen = nonBotSince[addr]
                    if not firstSeen then
                        nonBotSince[addr] = now
                    elseif (now - firstSeen) >= 4.0 then
                        botFlags[addr] = false
                    end
                end
            end
        end
        if isBot then
            bots[#bots + 1] = ps
            if not renamedMap[addr] then
                needsRename = true
            end
        end
    end

    if needsRename and Ctx.Modules.renamer then
        local okRen, renCnt = pcall(Ctx.Modules.renamer.ApplyToBots, Ctx, allPS, false)
        if okRen and type(renCnt) == "number" and renCnt > 0 then
            -- Refresh cached bot display names after renames
            for addr, newName in pairs(Ctx.state.renamed_bots) do
                botNamesCache[addr] = newName:lower()
            end
        end
    end

    local botNamesLower = {}
    for _, ps in ipairs(bots) do
        local addr = Core.GetAddressKey(ps)
        local cachedLow = botNamesCache[addr]
        if not cachedLow then
            local bName = Core.GetPlayerNameSafe(ps)
            if bName ~= "<Unknown>" then
                cachedLow = bName:lower()
                botNamesCache[addr] = cachedLow
            end
        end
        if cachedLow then
            botNamesLower[cachedLow] = true
        end
    end
    Ctx.state.last_bots = bots
    Ctx.state.known_bot_names_lower = botNamesLower

    if Ctx.Modules.commands then
        pcall(Ctx.Modules.commands.PollChat, Ctx)
    end

    if Ctx.Modules.chatter then
        pcall(Ctx.Modules.chatter.Tick, Ctx, gs, allPS, bots)
    end
end

local function RunTick()
    pcall(RunTickBody)
end

local interval = math.max(300, tonumber(Ctx.config.poll_interval_ms) or 500)
Core.LoopGameThread(interval, function()
    RunTick()
    return false
end)

Log(string.format("Started modular monitor loop (%dms).", interval))
