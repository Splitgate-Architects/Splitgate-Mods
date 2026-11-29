-- ============================================================================
-- BotChatter Module: chatter.lua (v2.0)
-- Reactive, low-spam lobby bot chatter:
--   - Lively Pre-Match & Match-End bursts
--   - Quiet, focused in-combat reactions (prioritizes human players, revenge,
--     killstreaks & shutdowns; enforces global + per-bot cooldowns)
--   - Reactive player-chat replies (greetings, gg, compliments, direct bot mentions)
--   - Natural message-length typing delays
-- ============================================================================

local Chatter = {}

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

function Chatter.ResetMatchState(ctx)
    ctx.state.pre_match_sent = false
    ctx.state.match_end_sent = false
    ctx.state.match_saw_active = false
    ctx.state.tracked_dead_state = {}
    ctx.state.streaks = {}
    ctx.state.kills_on = {}
    ctx.state.bot_last_chat_time = {}
    ctx.state.last_chat_time = 0
    ctx.state.last_reply_time = 0
    ctx.state.recent_phrases = {}
end

local function GetAbilitySystemLib(ctx)
    if ctx.Core.IsValidObj(ctx.state.asc_lib) then return ctx.state.asc_lib end
    local ok, lib = pcall(StaticFindObject, "/Script/GameplayAbilities.Default__AbilitySystemBlueprintLibrary")
    if ok and ctx.Core.IsValidObj(lib) then
        ctx.state.asc_lib = lib
        return lib
    end
    return nil
end

local function ExtractPlayerStateFromActor(Core, actor, depth)
    if not Core.IsValidObj(actor) or (depth or 0) > 4 then return nil end
    local okPS, isPS = pcall(function() return actor:IsA("/Script/Engine.PlayerState") end)
    if okPS and isPS then return actor end

    local ps = Core.SafeGet(actor, "PlayerState")
    if Core.IsValidObj(ps) then return ps end

    local inst = Core.SafeGet(actor, "Instigator")
    if Core.IsValidObj(inst) and inst ~= actor then
        local r = ExtractPlayerStateFromActor(Core, inst, (depth or 0) + 1)
        if Core.IsValidObj(r) then return r end
    end

    local okO, owner = Core.SafeCall(actor, "GetOwner")
    if okO and Core.IsValidObj(owner) and owner ~= actor then
        local r = ExtractPlayerStateFromActor(Core, owner, (depth or 0) + 1)
        if Core.IsValidObj(r) then return r end
    end
    return nil
end

local function ResolveKillerPlayerState(ctx, pawn, victimPS)
    local Core = ctx.Core
    if not Core.IsValidObj(pawn) then return nil end

    -- 1) Primary: GAS DeathInfo.ContextHandle via UAbilitySystemBlueprintLibrary
    local ascLib = GetAbilitySystemLib(ctx)
    local hc = Core.SafeGet(pawn, "HealthComponent")
    if Core.IsValidObj(hc) then
        local di = Core.SafeGet(hc, "DeathInfo")
        if di ~= nil and Core.IsValidObj(ascLib) then
            local ch = nil
            pcall(function() ch = di.ContextHandle end)
            if ch ~= nil then
                for _, fn in ipairs({ "EffectContextGetOriginalInstigatorActor", "EffectContextGetInstigatorActor", "EffectContextGetEffectCauser" }) do
                    local okA, act = Core.SafeCall(ascLib, fn, ch)
                    if okA and Core.IsValidObj(act) then
                        local kps = ExtractPlayerStateFromActor(Core, act, 0)
                        if Core.IsValidObj(kps) and Core.GetAddressKey(kps) ~= Core.GetAddressKey(victimPS) then
                            return kps
                        end
                    end
                end
            end
        end
    end

    -- 2) Fallback: pawn.GetLastDamagedBy
    local okL, dmg = Core.SafeCall(pawn, "GetLastDamagedBy")
    if okL and Core.IsValidObj(dmg) then
        local kps = ExtractPlayerStateFromActor(Core, dmg, 0)
        if Core.IsValidObj(kps) and Core.GetAddressKey(kps) ~= Core.GetAddressKey(victimPS) then
            return kps
        end
    end

    return nil
end

local function PickPhrase(ctx, category, vars)
    local list = (type(ctx.phrases) == "table" and type(ctx.phrases[category]) == "table") and ctx.phrases[category] or {}
    if #list == 0 then return nil end

    local hasKiller = vars and type(vars.killer) == "string" and #vars.killer > 0
    local hasVictim = vars and type(vars.victim) == "string" and #vars.victim > 0
    local hasPlayer = vars and type(vars.player) == "string" and #vars.player > 0

    local eligible = {}
    for _, raw in ipairs(list) do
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

    -- Anti-repeat filter
    local recent = ctx.state.recent_phrases or {}
    local fresh = {}
    for _, p in ipairs(eligible) do
        local used = false
        for _, r in ipairs(recent) do
            if r == p then used = true; break end
        end
        if not used then fresh[#fresh + 1] = p end
    end
    local pool = (#fresh > 0) and fresh or eligible
    local chosen = pool[math.random(1, #pool)]

    local maxHist = tonumber((ctx.config.chatter or {}).recent_phrase_history_size) or 12
    recent[#recent + 1] = chosen
    while #recent > maxHist do table.remove(recent, 1) end
    ctx.state.recent_phrases = recent

    local out = chosen
    out = out:gsub("{killer}", hasKiller and vars.killer or "")
    out = out:gsub("{victim}", hasVictim and vars.victim or "")
    out = out:gsub("{player}", hasPlayer and vars.player or "")
    out = out:gsub("{map}", (vars and vars.map) or ctx.state.cached_map_name or "this map")
    return out
end

function Chatter.ScheduleBotMessage(ctx, botPS, category, vars, delayMs, opts)
    local Core = ctx.Core
    if not ctx.config.enabled or not Core.IsValidObj(botPS) then return false end

    -- Backwards-compatible boolean or options table
    local bypassGlobal = (opts == true) or (type(opts) == "table" and opts.bypassGlobal == true)
    local bypassBot    = (opts == true) or (type(opts) == "table" and opts.bypassBot == true)
    local isReply      = (type(opts) == "table" and opts.isReply == true)

    local cfg = ctx.config.chatter or {}
    local now = os.clock()
    local botAddr = Core.GetAddressKey(botPS)

    if isReply then
        local replyCD = tonumber(cfg.reply_cooldown_seconds) or 12
        if not bypassGlobal and (now - (ctx.state.last_reply_time or 0)) < replyCD then
            return false
        end
    else
        local globalCD = tonumber(cfg.global_cooldown_seconds) or 22
        if not bypassGlobal and (now - (ctx.state.last_chat_time or 0)) < globalCD then
            return false
        end
    end

    local perBotCD = tonumber(cfg.per_bot_cooldown_seconds) or 45
    local botLast = (ctx.state.bot_last_chat_time or {})[botAddr] or 0
    if not bypassBot and (now - botLast) < perBotCD then
        return false
    end

    local text = PickPhrase(ctx, category, vars)
    if not text or #text == 0 then return false end

    -- Reserve cooldown immediately so concurrent events don't double-fire
    if isReply then
        ctx.state.last_reply_time = now
    elseif not bypassGlobal then
        ctx.state.last_chat_time = now
    end
    ctx.state.bot_last_chat_time = ctx.state.bot_last_chat_time or {}
    ctx.state.bot_last_chat_time[botAddr] = now

    -- Natural typing delay scaled by message length
    local msPerChar = tonumber(cfg.typing_ms_per_char) or 35
    local typingExtra = math.min(1800, #text * msPerChar)
    local finalDelay = math.max(150, math.floor((delayMs or 800) + typingExtra))

    Core.DelayGameThread(finalDelay, function()
        if not ctx.config.enabled then return end
        if not Core.IsValidObj(botPS) or Core.GetAddressKey(botPS) ~= botAddr then return end
        if ctx.Engine:BroadcastLobbyChat(botPS, text) then
            local sentAt = os.clock()
            if isReply then
                ctx.state.last_reply_time = sentAt
            else
                ctx.state.last_chat_time = sentAt
            end
            ctx.state.bot_last_chat_time[botAddr] = sentAt
            ctx.Log(string.format("[CHAT:%s] %s: %s", tostring(category), Core.GetPlayerNameSafe(botPS), text))
        end
    end)
    return true
end

function Chatter.TriggerGroupBurst(ctx, bots, category, minCount, maxCount, minDelay, maxDelay)
    if #bots == 0 then return end
    local shuffled = ShuffleList(bots)
    local count = math.min(#shuffled, RandomInt(minCount, maxCount))
    local mapName = ctx.state.cached_map_name or ctx.Engine:GetCurrentMapDisplayName()
    local stagger = 0
    for i = 1, count do
        local delay = RandomInt(minDelay, maxDelay) + stagger
        stagger = stagger + RandomInt(1100, 2200)
        Chatter.ScheduleBotMessage(ctx, shuffled[i], category, { map = mapName }, delay, { bypassGlobal = true, bypassBot = true })
    end
end

local function MatchesAnyWord(lowMsg, words)
    local padded = " " .. lowMsg:gsub("[%p]", " ") .. " "
    for _, w in ipairs(words) do
        if padded:find(" " .. w .. " ", 1, true) then
            return true
        end
    end
    return false
end

--- Reactive replies to human player chat messages (zero extra scans!).
function Chatter.OnPlayerChat(ctx, senderName, rawText)
    local Core = ctx.Core
    local cfg = ctx.config.chatter or {}
    if cfg.reply_to_player_enabled == false then return end

    local bots = ctx.state.last_bots or {}
    if #bots == 0 then return end

    -- Filter only currently valid bots
    local aliveBots = {}
    for _, b in ipairs(bots) do
        if Core.IsValidObj(b) then aliveBots[#aliveBots + 1] = b end
    end
    if #aliveBots == 0 then return end

    local low = Core.Trim(rawText or ""):lower()
    if #low == 0 then return end

    local baseChance = tonumber(cfg.reply_to_player_chance) or 0.65
    local mapName = ctx.state.cached_map_name or "this map"

    -- 1) Direct mention of a specific bot's name -> that bot responds!
    for _, b in ipairs(aliveBots) do
        local bName = Core.GetPlayerNameSafe(b)
        if #bName >= 3 and low:find(bName:lower(), 1, true) then
            if math.random() <= math.max(0.75, baseChance) then
                Chatter.ScheduleBotMessage(ctx, b, "reply_mention",
                    { player = senderName, map = mapName },
                    RandomInt(1200, 2600),
                    { isReply = true })
            end
            return
        end
    end

    -- 2) GG / Post-match / Sportsmanship
    if MatchesAnyWord(low, { "gg", "ggs", "ggwp", "good game", "well played" }) then
        if math.random() <= math.max(0.70, baseChance) then
            local pick = aliveBots[math.random(1, #aliveBots)]
            Chatter.ScheduleBotMessage(ctx, pick, "reply_gg",
                { player = senderName, map = mapName },
                RandomInt(1000, 2500),
                { isReply = true })
        end
        return
    end

    -- 3) Greetings / GLHF
    if MatchesAnyWord(low, { "hi", "hey", "hello", "yo", "sup", "hallo", "moin", "glhf", "gl hf", "gl", "hf", "good luck" }) then
        if math.random() <= baseChance then
            local pick = aliveBots[math.random(1, #aliveBots)]
            Chatter.ScheduleBotMessage(ctx, pick, "reply_greeting",
                { player = senderName, map = mapName },
                RandomInt(1200, 2800),
                { isReply = true })
        end
        return
    end

    -- 4) Compliments / Reactions (lower probability so bots stay subtle)
    if MatchesAnyWord(low, { "nice", "ns", "clean", "crazy", "sick", "wp", "lol", "haha", "wtf", "bro" }) then
        if math.random() <= (baseChance * 0.45) then
            local pick = aliveBots[math.random(1, #aliveBots)]
            Chatter.ScheduleBotMessage(ctx, pick, "reply_compliment",
                { player = senderName, map = mapName },
                RandomInt(1400, 3000),
                { isReply = true })
        end
        return
    end
end

local function _readDeathState(di)
    return di.DeathState
end

local function _readTagName(tag)
    return tag.TagName
end

function Chatter.Tick(ctx, gs, allPlayerStates, bots)
    local Core = ctx.Core
    local cfg = ctx.config.chatter or {}
    local mapName = ctx.state.cached_map_name or "this map"

    -- 1) Pre-Match burst once bots are present
    if cfg.pre_match_enabled and not ctx.state.pre_match_sent and #bots > 0 then
        ctx.state.pre_match_sent = true
        Chatter.TriggerGroupBurst(
            ctx, bots, "pre_match",
            cfg.pre_match_min_bots or 1, cfg.pre_match_max_bots or 3,
            cfg.pre_match_delay_min_ms or 1500, cfg.pre_match_delay_max_ms or 5500
        )
    end

    -- 2) Death / Kill / Revenge / Streak polling via PawnPrivate.HealthComponent.DeathInfo.DeathState
    local watchCombat = cfg.death_chat_enabled or cfg.kill_chat_enabled
        or cfg.revenge_chat_enabled or cfg.streak_chat_enabled

    if watchCombat then
        local streaks = ctx.state.streaks
        local killsOn = ctx.state.kills_on
        local streakThreshold = math.max(2, tonumber(cfg.streak_threshold) or 3)

        for _, ps in ipairs(allPlayerStates) do
            if Core.IsValidObj(ps) then
                local psKey = Core.GetAddressKey(ps)
                local pawn = Core.SafeGet(ps, "PawnPrivate")
                local isDeadNow = false
                if Core.IsValidObj(pawn) then
                    local hc = Core.SafeGet(pawn, "HealthComponent")
                    if Core.IsValidObj(hc) then
                        local di = Core.SafeGet(hc, "DeathInfo")
                        if di ~= nil then
                            local okDs, ds = pcall(_readDeathState, di)
                            if okDs and type(ds) == "number" and ds ~= 0 then
                                isDeadNow = true
                            end
                        end
                    end
                end

                local wasDead = ctx.state.tracked_dead_state[psKey] == true
                ctx.state.tracked_dead_state[psKey] = isDeadNow

                if isDeadNow and not wasDead then
                    ctx.state.match_saw_active = true
                    local victimIsBot = Core.IsBotPlayerState(ps)
                    local victimName = Core.GetPlayerNameSafe(ps)
                    local victimPrevStreak = streaks[psKey] or 0
                    streaks[psKey] = 0

                    local killerPS = ResolveKillerPlayerState(ctx, pawn, ps)
                    local killerKey = Core.IsValidObj(killerPS) and Core.GetAddressKey(killerPS) or nil
                    local killerName = Core.IsValidObj(killerPS) and Core.GetPlayerNameSafe(killerPS) or nil
                    local killerIsBot = Core.IsValidObj(killerPS) and Core.IsBotPlayerState(killerPS) or false
                    local killerIsHuman = Core.IsValidObj(killerPS) and (not killerIsBot)
                    local victimIsHuman = not victimIsBot

                    local killerStreak = 0
                    local revengeCount = 0
                    if killerKey then
                        killerStreak = (streaks[killerKey] or 0) + 1
                        streaks[killerKey] = killerStreak

                        -- Track kills_on[killer][victim] and check if victim previously dominated killer
                        killsOn[killerKey] = killsOn[killerKey] or {}
                        killsOn[killerKey][psKey] = (killsOn[killerKey][psKey] or 0) + 1
                        if killsOn[psKey] and (killsOn[psKey][killerKey] or 0) >= 2 then
                            revengeCount = killsOn[psKey][killerKey]
                            killsOn[psKey][killerKey] = 0
                        end
                    end

                    -- Priority reactive selection (at most 1 message per kill event; respects global + per-bot cooldowns!)
                    local handled = false

                    -- A) Bot shuts down a player's killstreak (3+ kills)
                    if not handled and killerIsBot and cfg.streak_chat_enabled
                        and victimPrevStreak >= streakThreshold
                        and math.random() <= (tonumber(cfg.streak_chat_chance) or 0.35)
                    then
                        local delay = RandomInt(cfg.kill_delay_min_ms or 1600, cfg.kill_delay_max_ms or 3400)
                        handled = Chatter.ScheduleBotMessage(ctx, killerPS, "on_shutdown",
                            { victim = victimName, map = mapName }, delay)
                    end

                    -- B) Bot gets revenge on someone who killed them 2+ times
                    if not handled and killerIsBot and cfg.revenge_chat_enabled
                        and revengeCount >= 2
                        and math.random() <= (tonumber(cfg.revenge_chat_chance) or 0.40)
                    then
                        local delay = RandomInt(cfg.kill_delay_min_ms or 1600, cfg.kill_delay_max_ms or 3400)
                        handled = Chatter.ScheduleBotMessage(ctx, killerPS, "on_revenge",
                            { victim = victimName, map = mapName }, delay)
                    end

                    -- C) Bot reacts to a killer hitting a 3+ killstreak (prioritizes human streaks)
                    if not handled and victimIsBot and cfg.streak_chat_enabled
                        and killerName and killerStreak >= streakThreshold
                        and (killerIsHuman or math.random() <= 0.35)
                        and math.random() <= (tonumber(cfg.streak_chat_chance) or 0.35)
                    then
                        local delay = RandomInt(cfg.death_delay_min_ms or 1400, cfg.death_delay_max_ms or 3200)
                        handled = Chatter.ScheduleBotMessage(ctx, ps, "on_streak",
                            { killer = killerName, map = mapName }, delay)
                    end

                    -- D) Normal death reaction (much higher chance when killed by a human player than by a bot)
                    if not handled and victimIsBot and cfg.death_chat_enabled then
                        local chance = killerIsHuman
                            and (tonumber(cfg.death_chat_chance_human) or tonumber(cfg.death_chat_chance) or 0.16)
                            or (tonumber(cfg.death_chat_chance_bot) or 0.04)
                        if math.random() <= chance then
                            local delay = RandomInt(cfg.death_delay_min_ms or 1400, cfg.death_delay_max_ms or 3200)
                            handled = Chatter.ScheduleBotMessage(ctx, ps, "on_death",
                                { killer = killerName, map = mapName }, delay)
                        end
                    end

                    -- E) Normal kill reaction (prioritizes kills against human players)
                    if not handled and killerIsBot and cfg.kill_chat_enabled then
                        local chance = victimIsHuman
                            and (tonumber(cfg.kill_chat_chance_human) or tonumber(cfg.kill_chat_chance) or 0.10)
                            or (tonumber(cfg.kill_chat_chance_bot) or 0.02)
                        if math.random() <= chance then
                            local delay = RandomInt(cfg.kill_delay_min_ms or 1600, cfg.kill_delay_max_ms or 3400)
                            Chatter.ScheduleBotMessage(ctx, killerPS, "on_kill",
                                { victim = victimName, map = mapName }, delay)
                        end
                    end
                end
            end
        end
    end

    -- 3) Match-End detection (CurrentExperienceBlock.TagName or MatchState)
    if cfg.match_end_enabled and not ctx.state.match_end_sent and ctx.state.match_saw_active and #bots > 0 then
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
            ctx.state.match_end_sent = true
            Chatter.TriggerGroupBurst(
                ctx, bots, "match_end",
                cfg.match_end_min_bots or 1, cfg.match_end_max_bots or 3,
                cfg.match_end_delay_min_ms or 1200, cfg.match_end_delay_max_ms or 4500
            )
        end
    end
end

return Chatter
