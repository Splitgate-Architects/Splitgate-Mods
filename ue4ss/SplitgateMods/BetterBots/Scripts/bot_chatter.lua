-- ============================================================================
-- BetterBots Module: bot_chatter.lua (v2.0 — Merged from BotChatter + Event Hooks)
-- 100% Host-Only Reactive, Low-Spam Arena Bot Chatter
--
-- Architecture & Zero-Duplicate-Overhead Guarantees:
--   - Piggybacks directly on BetterBots' single O(1) kill & tactical event pass
--     (ZERO second DeathInfo polling loop, ZERO extra UE5 reflection scans!).
--   - Supports all classic BotChatter categories (pre_match, match_end, on_death,
--     on_kill, on_revenge, on_streak, on_shutdown, reply_greeting/gg/compliment/mention)
--     PLUS BetterBots 2.0 weapon & tactical callouts:
--       on_bfb_kill, on_rocket_kill, on_sniper_kill, on_railgun_kill,
--       on_shotgun_kill, on_portal_kill, on_portal_closed, on_shield_escape.
--   - Natural typing delays, anti-repeat phrase history, global + per-bot + reply
--     cooldowns so bots feel human and lively without ever spamming chat.
-- ============================================================================

local BotChatter = {}

local MOD_NAME = "BetterBots"
local Core = nil
local EngineCtx = nil
local Renamer = nil
local LogFn = function() end
local Phrases = {}

local State = {
    cached_map_name = "this map",
    pre_match_sent = false,
    match_end_sent = false,
    match_saw_active = false,
    kills_on = {},           -- killerKey -> { [victimKey] = count }
    bot_last_chat_time = {}, -- psAddr -> clock
    recent_phrases = {},
    last_chat_time = 0.0,
    last_reply_time = 0.0,
    last_chat_trigger = nil,
    total_sent = 0,
    chat_bus = nil,
    chat_bus_cb = nil,
    active_bots = {},        -- refreshed from main.lua's existing O(1) pass
    active_cfg = {},
    match_gen = 0,
    last_match_end_check_at = 0.0,
}

local WEAPON_EVENT_TO_PHRASE = {
    bfb_kill     = "on_bfb_kill",
    rocket_kill  = "on_rocket_kill",
    sniper_kill  = "on_sniper_kill",
    railgun_kill = "on_railgun_kill",
    shotgun_kill = "on_shotgun_kill",
}

local function RandomInt(lo, hi)
    lo = math.floor(tonumber(lo) or 0)
    hi = math.floor(tonumber(hi) or lo)
    if hi < lo then hi = lo end
    if lo == hi then return lo end
    return math.random(lo, hi)
end

local function ShuffleList(list)
    local out = {}
    for i = 1, #list do out[i] = list[i] end
    for i = #out, 2, -1 do
        local j = math.random(1, i)
        out[i], out[j] = out[j], out[i]
    end
    return out
end

function BotChatter.Init(opts)
    Core = opts.Core
    EngineCtx = opts.EngineCtx
    Renamer = opts.Renamer
    LogFn = opts.Log or function() end
end

function BotChatter.SetPhrases(phrasesTbl)
    if type(phrasesTbl) == "table" then
        Phrases = phrasesTbl
    end
end

function BotChatter.ResetMatchState(mapDisplayName)
    State.match_gen = (State.match_gen or 0) + 1
    State.cached_map_name = (type(mapDisplayName) == "string" and #mapDisplayName > 0) and mapDisplayName or "this map"
    State.pre_match_sent = false
    State.match_end_sent = false
    State.match_saw_active = false
    State.kills_on = {}
    State.bot_last_chat_time = {}
    State.recent_phrases = {}
    State.last_chat_time = 0.0
    State.last_reply_time = 0.0
    State.active_bots = {}
    State.last_match_end_check_at = 0.0
end

local function PickPhrase(category, vars, cfg)
    local list = (type(Phrases) == "table" and type(Phrases[category]) == "table") and Phrases[category] or {}
    if #list == 0 then return nil end

    local hasKiller = vars and type(vars.killer) == "string" and #vars.killer > 0
    local hasVictim = vars and type(vars.victim) == "string" and #vars.victim > 0
    local hasPlayer = vars and type(vars.player) == "string" and #vars.player > 0

    local eligible = {}
    for i = 1, #list do
        local raw = list[i]
        if type(raw) == "string" and #raw > 0 then
            local needsKiller = raw:find("{killer}", 1, true) ~= nil
            local needsVictim = raw:find("{victim}", 1, true) ~= nil
            local needsPlayer = raw:find("{player}", 1, true) ~= nil
            if (not needsKiller or hasKiller)
                and (not needsVictim or hasVictim)
                and (not needsPlayer or hasPlayer)
            then
                eligible[#eligible + 1] = raw
            end
        end
    end
    if #eligible == 0 then return nil end

    local recent = State.recent_phrases
    local fresh = {}
    for i = 1, #eligible do
        local p = eligible[i]
        local used = false
        for j = 1, #recent do
            if recent[j] == p then used = true; break end
        end
        if not used then fresh[#fresh + 1] = p end
    end
    local pool = (#fresh > 0) and fresh or eligible
    local chosen = pool[math.random(1, #pool)]

    local maxHist = tonumber(cfg and cfg.recent_phrase_history_size) or 12
    recent[#recent + 1] = chosen
    while #recent > maxHist do table.remove(recent, 1) end

    local out = chosen
    out = out:gsub("{killer}", hasKiller and vars.killer or "")
    out = out:gsub("{victim}", hasVictim and vars.victim or "")
    out = out:gsub("{player}", hasPlayer and vars.player or "")
    out = out:gsub("{map}", (vars and vars.map) or State.cached_map_name or "this map")
    return out
end

function BotChatter.ScheduleBotMessage(botPS, category, vars, delayMs, cfg, opts)
    if not Core or not EngineCtx then return false end
    if type(cfg) == "table" and cfg.enabled == false then return false end
    if not Core.IsValidObj(botPS) then return false end

    local bypassGlobal = (opts == true) or (type(opts) == "table" and opts.bypassGlobal == true)
    local bypassBot    = (opts == true) or (type(opts) == "table" and opts.bypassBot == true)
    local isReply      = (type(opts) == "table" and opts.isReply == true)

    local now = os.clock()
    local botAddr = Core.GetAddressKey(botPS)

    if isReply then
        local replyCD = tonumber(cfg and cfg.reply_cooldown_seconds) or 12
        if not bypassGlobal and (now - State.last_reply_time) < replyCD then
            return false
        end
    else
        local globalCD = tonumber(cfg and cfg.global_cooldown_seconds) or 22
        if not bypassGlobal and (now - State.last_chat_time) < globalCD then
            return false
        end
    end

    local perBotCD = tonumber(cfg and cfg.per_bot_cooldown_seconds) or 45
    local botLast = State.bot_last_chat_time[botAddr] or 0.0
    if not bypassBot and (now - botLast) < perBotCD then
        return false
    end

    local text = PickPhrase(category, vars, cfg)
    if not text or #text == 0 then return false end

    -- Reserve cooldown immediately so concurrent kills/events never double-fire
    if isReply then
        State.last_reply_time = now
    elseif not bypassGlobal then
        State.last_chat_time = now
    end
    State.bot_last_chat_time[botAddr] = now

    local msPerChar = tonumber(cfg and cfg.typing_ms_per_char) or 35
    local typingExtra = math.min(1800, #text * msPerChar)
    local finalDelay = math.max(150, math.floor((delayMs or 800) + typingExtra))

    local gen = State.match_gen
    Core.DelayGameThread(finalDelay, function()
        if gen ~= State.match_gen then return end
        if type(State.active_cfg) == "table" and State.active_cfg.enabled == false then return end
        if not Core.IsValidObj(botPS) or Core.GetAddressKey(botPS) ~= botAddr then return end
        if EngineCtx:BroadcastLobbyChat(botPS, text) then
            local sentAt = os.clock()
            local botName = Core.GetPlayerNameSafe(botPS)
            if isReply then
                State.last_reply_time = sentAt
            else
                State.last_chat_time = sentAt
            end
            State.bot_last_chat_time[botAddr] = sentAt
            State.total_sent = State.total_sent + 1
            State.last_chat_trigger = {
                category = tostring(category),
                bot = botName,
                text = text,
                clock = tonumber(string.format("%.2f", sentAt)),
            }
            Core.RecordEvent(MOD_NAME, "bot_chat", {
                category = tostring(category),
                bot = botName,
                text = text,
            })
            LogFn(string.format("[CHAT:%s] %s: %s", tostring(category), botName, text))
        end
    end)
    return true
end

function BotChatter.TriggerGroupBurst(bots, category, minCount, maxCount, minDelay, maxDelay, cfg)
    if not bots or #bots == 0 then return end
    local shuffled = ShuffleList(bots)
    local count = math.min(#shuffled, RandomInt(minCount, maxCount))
    local mapName = State.cached_map_name or "this map"
    local stagger = 0
    for i = 1, count do
        local delay = RandomInt(minDelay, maxDelay) + stagger
        stagger = stagger + RandomInt(1100, 2200)
        BotChatter.ScheduleBotMessage(shuffled[i], category, { map = mapName }, delay, cfg, {
            bypassGlobal = true,
            bypassBot = true,
        })
    end
end

--- Triggered directly by BetterBots' single O(1) PollPlayerDeathEventO1 pass (ZERO duplicate polling!)
function BotChatter.OnKillEvent(ev, cfg)
    if type(cfg) == "table" and cfg.enabled == false then return false end
    if not ev then return false end
    State.match_saw_active = true

    local victimPS = ev.victim_ps
    local killerPS = ev.killer_ps
    local victimKey = ev.victim_key
    local killerKey = ev.killer_key
    local victimName = ev.victim_name or ""
    local killerName = ev.killer_name or ""
    local victimIsBot = (ev.victim_is_bot == true)
    local killerIsBot = (ev.killer_is_bot == true)
    local victimIsHuman = not victimIsBot
    local killerIsHuman = (killerPS ~= nil) and (not killerIsBot)
    local victimPrevStreak = ev.victim_prev_streak or 0
    local killerStreak = ev.killer_streak or 0
    local weaponEvTag = ev.weapon_event_tag -- e.g. "bfb_kill", "sniper_kill", ...
    local isPortalKill = (ev.is_portal_kill == true)
    local mapName = State.cached_map_name or "this map"

    -- Track per-pair revenge counts
    local revengeCount = 0
    if killerKey and victimKey then
        local killsOn = State.kills_on
        killsOn[killerKey] = killsOn[killerKey] or {}
        killsOn[killerKey][victimKey] = (killsOn[killerKey][victimKey] or 0) + 1
        if killsOn[victimKey] and (killsOn[victimKey][killerKey] or 0) >= 2 then
            revengeCount = killsOn[victimKey][killerKey]
            killsOn[victimKey][killerKey] = 0
        end
    end

    local streakThreshold = math.max(2, tonumber(cfg and cfg.streak_threshold) or 3)
    local handled = false

    -- 1) Bot shuts down a 3+ killstreak
    if not handled and killerIsBot and cfg.streak_chat_enabled ~= false
        and victimPrevStreak >= streakThreshold
        and math.random() <= (tonumber(cfg.streak_chat_chance) or 0.35)
    then
        local delay = RandomInt(cfg.kill_delay_min_ms or 1600, cfg.kill_delay_max_ms or 3400)
        handled = BotChatter.ScheduleBotMessage(killerPS, "on_shutdown",
            { victim = victimName, map = mapName }, delay, cfg)
    end

    -- 2) Bot gets revenge after 2+ deaths to same opponent
    if not handled and killerIsBot and cfg.revenge_chat_enabled ~= false
        and revengeCount >= 2
        and math.random() <= (tonumber(cfg.revenge_chat_chance) or 0.40)
    then
        local delay = RandomInt(cfg.kill_delay_min_ms or 1600, cfg.kill_delay_max_ms or 3400)
        handled = BotChatter.ScheduleBotMessage(killerPS, "on_revenge",
            { victim = victimName, map = mapName }, delay, cfg)
    end

    -- 3) BetterBots 2.0 Weapon-Specific or Portal Kill callouts!
    if not handled and killerIsBot and cfg.tactical_chat_enabled ~= false then
        local phraseCat = (weaponEvTag and WEAPON_EVENT_TO_PHRASE[weaponEvTag]) or (isPortalKill and "on_portal_kill" or nil)
        if phraseCat then
            local baseWChance = tonumber(cfg.weapon_chat_chance) or 0.24
            local chance = victimIsHuman and baseWChance or (baseWChance * 0.25)
            if math.random() <= chance then
                local delay = RandomInt(cfg.kill_delay_min_ms or 1600, cfg.kill_delay_max_ms or 3400)
                handled = BotChatter.ScheduleBotMessage(killerPS, phraseCat,
                    { victim = victimName, map = mapName }, delay, cfg)
            end
        end
    end

    -- 4) Victim bot reacts to killer hitting a 3+ killstreak (prioritizes humans)
    if not handled and victimIsBot and cfg.streak_chat_enabled ~= false
        and #killerName > 0 and killerStreak >= streakThreshold
        and (killerIsHuman or math.random() <= 0.35)
        and math.random() <= (tonumber(cfg.streak_chat_chance) or 0.35)
    then
        local delay = RandomInt(cfg.death_delay_min_ms or 1400, cfg.death_delay_max_ms or 3200)
        handled = BotChatter.ScheduleBotMessage(victimPS, "on_streak",
            { killer = killerName, map = mapName }, delay, cfg)
    end

    -- 5) Normal bot death reaction (higher chance when killed by human)
    if not handled and victimIsBot and cfg.death_chat_enabled ~= false then
        local chance = killerIsHuman
            and (tonumber(cfg.death_chat_chance_human) or 0.16)
            or (tonumber(cfg.death_chat_chance_bot) or 0.04)
        if math.random() <= chance then
            local delay = RandomInt(cfg.death_delay_min_ms or 1400, cfg.death_delay_max_ms or 3200)
            handled = BotChatter.ScheduleBotMessage(victimPS, "on_death",
                { killer = killerName, map = mapName }, delay, cfg)
        end
    end

    -- 6) Normal bot kill reaction (higher chance against human)
    if not handled and killerIsBot and cfg.kill_chat_enabled ~= false then
        local chance = victimIsHuman
            and (tonumber(cfg.kill_chat_chance_human) or 0.10)
            or (tonumber(cfg.kill_chat_chance_bot) or 0.02)
        if math.random() <= chance then
            local delay = RandomInt(cfg.kill_delay_min_ms or 1600, cfg.kill_delay_max_ms or 3400)
            handled = BotChatter.ScheduleBotMessage(killerPS, "on_kill",
                { victim = victimName, map = mapName }, delay, cfg)
        end
    end

    return handled
end

--- Triggered by BetterBots 2.0 tactical plays (`portal_closed`, `shield_escape`)
function BotChatter.OnTacticalPlay(botPS, playType, cfg)
    if type(cfg) == "table" and (cfg.enabled == false or cfg.tactical_chat_enabled == false) then
        return false
    end
    local phraseCat = nil
    if playType == "portal_closed" then phraseCat = "on_portal_closed"
    elseif playType == "shield_escape" then phraseCat = "on_shield_escape"
    else return false end

    local chance = tonumber(cfg and cfg.tactical_chat_chance) or 0.08
    if math.random() > chance then return false end

    local delay = RandomInt(1100, 2400)
    return BotChatter.ScheduleBotMessage(botPS, phraseCat, { map = State.cached_map_name }, delay, cfg)
end

local function MatchesAnyWord(lowMsg, words)
    local padded = " " .. lowMsg:gsub("[%p]", " ") .. " "
    for i = 1, #words do
        if padded:find(" " .. words[i] .. " ", 1, true) then
            return true
        end
    end
    return false
end

local function HandlePlayerChatMessage(senderName, rawText)
    local cfg = State.active_cfg or {}
    if cfg.enabled == false or cfg.reply_to_player_enabled == false then return end

    local bots = State.active_bots
    if not bots or #bots == 0 then return end

    local aliveBots = {}
    for i = 1, #bots do
        if Core.IsValidObj(bots[i]) then aliveBots[#aliveBots + 1] = bots[i] end
    end
    if #aliveBots == 0 then return end

    local low = Core.Trim(rawText or ""):lower()
    if #low == 0 then return end

    local baseChance = tonumber(cfg.reply_to_player_chance) or 0.65
    local mapName = State.cached_map_name or "this map"

    -- 1) Direct mention of a specific bot's name -> that bot responds!
    for i = 1, #aliveBots do
        local b = aliveBots[i]
        local bName = Core.GetPlayerNameSafe(b)
        if #bName >= 3 and low:find(bName:lower(), 1, true) then
            if math.random() <= math.max(0.75, baseChance) then
                BotChatter.ScheduleBotMessage(b, "reply_mention",
                    { player = senderName, map = mapName },
                    RandomInt(1200, 2600), cfg, { isReply = true })
            end
            return
        end
    end

    -- 2) GG / Post-match sportsmanship
    if MatchesAnyWord(low, { "gg", "ggs", "ggwp", "good game", "well played" }) then
        if math.random() <= math.max(0.70, baseChance) then
            local pick = aliveBots[math.random(1, #aliveBots)]
            BotChatter.ScheduleBotMessage(pick, "reply_gg",
                { player = senderName, map = mapName },
                RandomInt(1000, 2500), cfg, { isReply = true })
        end
        return
    end

    -- 3) Greetings / GLHF
    if MatchesAnyWord(low, { "hi", "hey", "hello", "yo", "sup", "hallo", "moin", "glhf", "gl hf", "gl", "hf", "good luck" }) then
        if math.random() <= baseChance then
            local pick = aliveBots[math.random(1, #aliveBots)]
            BotChatter.ScheduleBotMessage(pick, "reply_greeting",
                { player = senderName, map = mapName },
                RandomInt(1200, 2800), cfg, { isReply = true })
        end
        return
    end

    -- 4) Compliments / Reactions
    if MatchesAnyWord(low, { "nice", "ns", "clean", "crazy", "sick", "wp", "lol", "haha", "wtf", "bro" }) then
        if math.random() <= (baseChance * 0.45) then
            local pick = aliveBots[math.random(1, #aliveBots)]
            BotChatter.ScheduleBotMessage(pick, "reply_compliment",
                { player = senderName, map = mapName },
                RandomInt(1400, 3000), cfg, { isReply = true })
        end
        return
    end
end

local function OnChatBusEntry(entry)
    if type(entry) ~= "table" then return end
    local text = Core.Trim(tostring(entry.msg or ""))
    if #text == 0 then return end
    local firstChar = text:sub(1, 1)
    if firstChar == "!" or firstChar == "/" then return end

    local senderName = Core.Trim(tostring(entry.sender or ""))
    if #senderName == 0 or text:find("[HostAdmin]", 1, true) then return end
    if Renamer and Renamer.IsKnownBotName(senderName) then return end

    pcall(HandlePlayerChatMessage, senderName, text)
end

local function _readTagName(tag) return tag.TagName end

--- Lightweight periodic tick (~500ms from main.lua): Pre-match burst, Match-end burst & Human ChatBus poll.
function BotChatter.Tick(gs, botPSList, cfg)
    State.active_cfg = cfg or {}
    State.active_bots = botPSList or {}
    if type(cfg) == "table" and cfg.enabled == false then return end

    -- 1) Pre-Match burst once bots are present
    if cfg.pre_match_enabled ~= false and not State.pre_match_sent and #State.active_bots > 0 then
        State.pre_match_sent = true
        BotChatter.TriggerGroupBurst(
            State.active_bots, "pre_match",
            cfg.pre_match_min_bots or 1, cfg.pre_match_max_bots or 3,
            cfg.pre_match_delay_min_ms or 1500, cfg.pre_match_delay_max_ms or 5500,
            cfg
        )
    end

    -- 2) Match-End detection (CurrentExperienceBlock.TagName or MatchState, throttled to 1.5s)
    if cfg.match_end_enabled ~= false and not State.match_end_sent and State.match_saw_active
        and #State.active_bots > 0 and Core.IsValidObj(gs)
    then
        local nowChk = os.clock()
        if (nowChk - (State.last_match_end_check_at or 0.0)) >= 1.5 then
            State.last_match_end_check_at = nowChk
            local ended = false
            local expTag = Core.SafeGet(gs, "CurrentExperienceBlock")
            if expTag ~= nil then
                local okTn, tagName = pcall(_readTagName, expTag)
                local s = Core.ToLuaString((okTn and tagName) or expTag):lower()
                if s:find("postmatch", 1, true) or s:find("postgame", 1, true) or s:find("matchend", 1, true) or s:find("outro", 1, true) then
                    ended = true
                end
            end
            if not ended then
                local ms = Core.ToLuaString(Core.SafeGet(gs, "MatchState")):lower()
                if ms == "waitingpostmatch" or ms == "leavingmap" then
                    ended = true
                end
            end
            if ended then
                State.match_end_sent = true
                BotChatter.TriggerGroupBurst(
                    State.active_bots, "match_end",
                    cfg.match_end_min_bots or 1, cfg.match_end_max_bots or 3,
                    cfg.match_end_delay_min_ms or 1200, cfg.match_end_delay_max_ms or 4500,
                    cfg
                )
            end
        end
    end

    -- 3) Poll non-command human chat via Reborn Core ChatBus subscriber (zero extra scans)
    if cfg.reply_to_player_enabled ~= false then
        if not State.chat_bus then
            State.chat_bus = Core.CreateChatBusSubscriber({
                mod_name = MOD_NAME,
                engine = EngineCtx,
            })
            State.chat_bus_cb = OnChatBusEntry
        end
        State.chat_bus.Poll(State.chat_bus_cb)
    end
end

function BotChatter.TriggerTestLine(botPSList, cfg)
    if not botPSList or #botPSList == 0 then return false, nil end
    local pick = botPSList[math.random(1, #botPSList)]
    if not Core.IsValidObj(pick) then return false, nil end
    local ok = BotChatter.ScheduleBotMessage(pick, "pre_match", {
        map = State.cached_map_name or "this map",
    }, 150, cfg or State.active_cfg, { bypassGlobal = true, bypassBot = true })
    return ok, Core.GetPlayerNameSafe(pick)
end

function BotChatter.GetSummary()
    local counts = {}
    for k, v in pairs(Phrases or {}) do
        if type(v) == "table" then counts[k] = #v end
    end
    return {
        pre_match_sent = State.pre_match_sent,
        match_end_sent = State.match_end_sent,
        total_sent = State.total_sent,
        last_chat_trigger = State.last_chat_trigger,
        phrase_pools = counts,
    }
end

return BotChatter
