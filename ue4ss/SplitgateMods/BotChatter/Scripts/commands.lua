-- ============================================================================
-- BotChatter Module: commands.lua
-- Console commands (bc_reload, bc_test, bc_rename), host chat commands
-- (!botchat on/off, !botreload, !bottest, !botnames), and zero-overhead
-- player chat listener for reactive bot replies.
-- ============================================================================

local Commands = {}

function Commands.Register(ctx)
    local Core = ctx.Core

    local function DoTest()
        local gs = ctx.Engine:GetGameState(true)
        if not Core.IsValidObj(gs) then
            ctx.Log("bc_test: No active match GameState.")
            return
        end
        local bots = ctx.GetBots(gs)
        if #bots == 0 then
            ctx.Log("bc_test: No bots in match.")
            return
        end
        if ctx.Modules.chatter then
            ctx.Modules.chatter.ScheduleBotMessage(ctx, bots[math.random(1, #bots)], "pre_match", {
                map = ctx.state.cached_map_name or ctx.Engine:GetCurrentMapDisplayName(),
            }, 150, { bypassGlobal = true, bypassBot = true })
        end
    end

    local function DoRename()
        local gs = ctx.Engine:GetGameState(true)
        if not Core.IsValidObj(gs) then
            ctx.Log("bc_rename: No active match GameState.")
            return
        end
        if ctx.Modules.renamer then
            local all = ctx.GetAllPlayerStates(gs)
            local n = ctx.Modules.renamer.ApplyToBots(ctx, all, true)
            ctx.Log("Renamed " .. tostring(n) .. " bot(s).")
        end
    end

    local consoleHandlers = {
        bc_reload = function() ctx.ReloadConfigs("console") end,
        bc_test   = DoTest,
        bc_rename = DoRename,
    }
    for name, fn in pairs(consoleHandlers) do
        pcall(function()
            RegisterConsoleCommandHandler(name, function()
                ExecuteInGameThread(function() pcall(fn) end)
                return true
            end)
        end)
    end
    ctx.Log("Registered console commands: bc_reload, bc_test, bc_rename")

    ctx.HandleChatCommand = function(rawText)
        local msg = Core.Trim(rawText or ""):lower()
        if msg == "!botchat on" then
            ctx.config.enabled = true
            ctx.Log("BotChatter ENABLED via chat.")
        elseif msg == "!botchat off" then
            ctx.config.enabled = false
            ctx.Log("BotChatter DISABLED via chat.")
        elseif msg == "!botreload" then
            ctx.ReloadConfigs("chat")
        elseif msg == "!bottest" then
            DoTest()
        elseif msg == "!botnames" then
            DoRename()
        end
    end
end

local function HandleChatBusEntry(ctx, entry)
    if type(entry) ~= "table" then return end
    local text = ctx.Core.Trim(tostring(entry.msg or ""))
    if #text == 0 then return end

    local isLocal = (entry.is_local == true)
    local senderName = ctx.Core.Trim(tostring(entry.sender or ""))
    local botNamesLower = ctx.state.known_bot_names_lower or {}

    if isLocal and text:sub(1, 4):lower() == "!bot" and ctx.HandleChatCommand then
        pcall(ctx.HandleChatCommand, text)
    elseif ctx.config.enabled
        and ctx.Modules.chatter
        and ctx.Modules.chatter.OnPlayerChat
        and text:sub(1, 1) ~= "!"
        and not text:find("[HostAdmin]", 1, true)
        and #senderName > 0
        and not botNamesLower[senderName:lower()]
    then
        pcall(ctx.Modules.chatter.OnPlayerChat, ctx, senderName, text)
    end
end

function Commands.PollChat(ctx)
    if not ctx.state.chat_bus then
        ctx.state.chat_bus = ctx.Core.CreateChatBusSubscriber({
            mod_name = "BotChatter",
            engine = ctx.Engine,
        })
        ctx.state.chat_bus_cb = function(entry)
            HandleChatBusEntry(ctx, entry)
        end
    end
    ctx.state.chat_bus.Poll(ctx.state.chat_bus_cb)
end

return Commands
