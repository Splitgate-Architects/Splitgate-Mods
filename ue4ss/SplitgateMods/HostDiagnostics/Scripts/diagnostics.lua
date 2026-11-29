-- ============================================================================
-- HostDiagnostics Module: diagnostics.lua
-- Chat commands:    !inspect [deep|lobby]
-- Console extras:   ha_inspect_deep, ha_inspect_lobby, ha_test_servertravel
-- ============================================================================

local Diagnostics = {}

--- Safe UFunction enumeration on a UObject's class (walks UClass + SuperStruct chain).
--- When `includeParams` is true, also logs parameter types & names via `ForEachProperty`.
local function FormatFunctionWithParams(Core, fn, fname)
    local params = {}
    pcall(function()
        if fn.ForEachProperty then
            fn:ForEachProperty(function(prop)
                if Core.IsValidObj(prop) then
                    local pn, pt = "?", "?"
                    pcall(function() pn = prop:GetFName():ToString() end)
                    pcall(function() pt = prop:GetClass():GetFName():ToString() end)
                    params[#params + 1] = pt .. " " .. pn
                end
            end)
        end
    end)
    return fname .. "(" .. table.concat(params, ", ") .. ")"
end

local function DumpMatchingFunctions(ctx, label, obj, patterns, includeParams)
    local Core = ctx.Core
    if not Core.IsValidObj(obj) then
        ctx.Log("  [UFn] " .. label .. ": <not found>")
        return
    end
    local okCls, cls = pcall(function() return obj:GetClass() end)
    if not (okCls and Core.IsValidObj(cls)) then
        ctx.Log("  [UFn] " .. label .. ": <no class>")
        return
    end

    local matched = {}
    local seen = {}
    local cur = cls
    local depth = 0
    while Core.IsValidObj(cur) and depth < 8 do
        depth = depth + 1
        pcall(function()
            if cur.ForEachFunction then
                cur:ForEachFunction(function(fn)
                    if Core.IsValidObj(fn) then
                        local fname = ""
                        pcall(function() fname = fn:GetFName():ToString() end)
                        if #fname > 0 and not seen[fname] then
                            seen[fname] = true
                            local low = fname:lower()
                            local hit = (#patterns == 0)
                            if not hit then
                                for _, pat in ipairs(patterns) do
                                    if low:find(pat, 1, true) then hit = true; break end
                                end
                            end
                            if hit then
                                matched[#matched + 1] = includeParams and FormatFunctionWithParams(Core, fn, fname) or fname
                            end
                        end
                    end
                end)
            end
        end)
        local okSup, sup = pcall(function() return cur:GetSuperStruct() end)
        if okSup and Core.IsValidObj(sup) and sup ~= cur then
            cur = sup
        else
            break
        end
    end

    table.sort(matched)
    ctx.Log(string.format("  [UFn] %s (%s) -> %d match(es): %s",
        label, Core.GetObjFullName(obj), #matched,
        #matched > 0 and table.concat(matched, ", ") or "<none>"))
end

local function ReadAttrPair(Core, attrSet, fieldName)
    if not Core.IsValidObj(attrSet) then return "<nil>" end
    local d = Core.SafeGet(attrSet, fieldName)
    if d == nil then return "<missing>" end
    local bv = Core.SafeGet(d, "BaseValue")
    local cv = Core.SafeGet(d, "CurrentValue")
    return string.format("Base=%s Cur=%s", tostring(bv), tostring(cv))
end

local function RunDeepInspect(ctx)
    local Core = ctx.Core
    local gs = ctx.Engine:GetGameState(true)
    local w = ctx.Engine:GetWorld(true)
    local gm = ctx.Engine:GetGameMode(true)
    local pc = ctx.Engine:GetHostPlayerController(true)
    local ps = Core.IsValidObj(pc) and Core.SafeGet(pc, "PlayerState") or nil
    local pawn = Core.IsValidObj(ps) and Core.SafeGet(ps, "PawnPrivate") or nil
    local cmc = Core.IsValidObj(pawn) and Core.SafeGet(pawn, "CharacterMovement") or nil

    ctx.Log("================================================================")
    ctx.Log("=== HostDiagnostics DEEP INSPECT (GAS + Travel + Chat) ===")
    ctx.Log("================================================================")

    -- 1) GAS Movement / Combat / Health Attributes on Host PlayerState
    ctx.Log("-- [1] GAS Attributes & Custom Modifiers --")
    if Core.IsValidObj(ps) then
        local asc = Core.SafeGet(ps, "AbilitySystemComponent")
        local movAttr = Core.SafeGet(ps, "MovementAttributeSet")
        local comAttr = Core.SafeGet(ps, "CombatAttributeSet")
        local hpAttr  = Core.SafeGet(ps, "HealthAttributeSet")
        ctx.Log("  HostPS:      " .. Core.GetObjFullName(ps))
        ctx.Log("  HostASC:     " .. Core.GetObjFullName(asc))
        ctx.Log("  MovAttrSet:  " .. Core.GetObjFullName(movAttr))
        if Core.IsValidObj(movAttr) then
            ctx.Log("    MaxSpeedModifier          : " .. ReadAttrPair(Core, movAttr, "MaxSpeedModifier"))
            ctx.Log("    GravityMultiplier         : " .. ReadAttrPair(Core, movAttr, "GravityMultiplier"))
            ctx.Log("    JumpZVelocityMultiplier   : " .. ReadAttrPair(Core, movAttr, "JumpZVelocityMultiplier"))
            ctx.Log("    MaxAccelerationModifier   : " .. ReadAttrPair(Core, movAttr, "MaxAccelerationModifier"))
            ctx.Log("    BonusSprintSpeedModifier  : " .. ReadAttrPair(Core, movAttr, "BonusSprintSpeedModifier"))
            ctx.Log("    ThrusterRechargeRateMult  : " .. ReadAttrPair(Core, movAttr, "ThrusterRechargeRateMultiplier"))
        end
        if Core.IsValidObj(comAttr) then
            ctx.Log("    OutgoingDamageMultiplier  : " .. ReadAttrPair(Core, comAttr, "OutgoingDamageMultiplier"))
            ctx.Log("    IncomingDamageMultiplier  : " .. ReadAttrPair(Core, comAttr, "IncomingDamageMultiplier"))
        end
        if Core.IsValidObj(hpAttr) then
            ctx.Log("    Health / MaxHealth        : " .. ReadAttrPair(Core, hpAttr, "Health") .. " | " .. ReadAttrPair(Core, hpAttr, "MaxHealth"))
        end
        DumpMatchingFunctions(ctx, "HostASC", asc, { "attr", "effect", "modif", "apply", "set", "grav", "speed", "base", "num", "rep" })
        DumpMatchingFunctions(ctx, "MovementAttributeSet", movAttr, {})
    else
        ctx.Log("  HostPS: <not in match>")
    end

    local movModComp = Core.FindFirstNonDefaultOf("GF1047CustomModifiersComponent_Movement")
    local dmgModComp = Core.FindFirstNonDefaultOf("GF1047CustomModifiersComponent_Damage")
    local globalASC  = Core.FindFirstNonDefaultOf("GF1047GlobalAbilitySystem")
    local movOpts    = Core.FindFirstNonDefaultOf("GF1047GameOptions_MovementCustomModifiers")
    DumpMatchingFunctions(ctx, "CustomModifiersComponent_Movement", movModComp, {})
    DumpMatchingFunctions(ctx, "CustomModifiersComponent_Damage", dmgModComp, {})
    DumpMatchingFunctions(ctx, "GF1047GlobalAbilitySystem", globalASC, {})
    DumpMatchingFunctions(ctx, "GF1047GameOptions_MovementCustomModifiers", movOpts, {})
    DumpMatchingFunctions(ctx, "HostCMC", cmc, { "speed", "grav", "jump", "modif", "attr", "set", "net", "rep" })

    -- 2) Map Travel & Lobby / Playlist Subsystems
    ctx.Log("-- [2] Map Travel, P2P Server & Custom Lobby ViewModels --")
    if Core.IsValidObj(gm) then
        ctx.Log("  GameMode.bUseSeamlessTravel = " .. tostring(Core.SafeGet(gm, "bUseSeamlessTravel")))
    end
    DumpMatchingFunctions(ctx, "HostPC_Spectate", pc, { "spectat", "state", "team", "play", "spawn", "travel", "lobby" }, true)
    local okTFL, tfl = pcall(StaticFindObject, "/Script/GameFramework1047.Default__GF1047TeamIdFunctionLibrary")
    if okTFL and Core.IsValidObj(tfl) then
        DumpMatchingFunctions(ctx, "GF1047TeamIdFunctionLibrary", tfl, {}, true)
    end
    local travelPats = { "travel", "map", "level", "match", "start", "restart", "end", "lobby", "session", "playlist", "config", "select", "set", "launch", "ready" }
    DumpMatchingFunctions(ctx, "GameMode", gm, travelPats)
    if Core.IsValidObj(gm) then
        DumpMatchingFunctions(ctx, "GameFlowComponent", Core.SafeGet(gm, "GameFlowComponent"), {}, true)
        DumpMatchingFunctions(ctx, "ExperienceStateMachine", Core.SafeGet(gm, "ExperienceStateMachine"), {}, true)
    end
    DumpMatchingFunctions(ctx, "GameState", gs, { "travel", "map", "match", "chat", "round", "end", "score", "team" })

    for _, clsName in ipairs({
        "OF1047P2PServerSubsystem",
        "GF1047ServerSubsystem",
        "OF1047LobbiesSubsystem",
        "PortalWarsSessionSubsystem",
        "PortalWarsUICustomGameLobbyConfigViewModel",
        "PortalWarsUICustomGameLobbySetupViewModel",
        "PortalWarsUIGameLobbyViewModel",
        "PortalWarsUICustomGameLobbyHelpers",
        "PortalWarsUILobbyHelpers",
    }) do
        local obj = Core.FindFirstNonDefaultOf(clsName)
        if not Core.IsValidObj(obj) then
            local okD, cdo = pcall(StaticFindObject, "/Script/OnlineFramework1047.Default__" .. clsName)
            if okD and Core.IsValidObj(cdo) then obj = cdo end
        end
        if not Core.IsValidObj(obj) then
            local okD2, cdo2 = pcall(StaticFindObject, "/Script/PortalWarsUI.Default__" .. clsName)
            if okD2 and Core.IsValidObj(cdo2) then obj = cdo2 end
        end
        DumpMatchingFunctions(ctx, clsName, obj, travelPats)
    end

    -- 3) Chat Channels
    ctx.Log("-- [3] TextChat Channels --")
    local vm = ctx.Engine:GetTextChatVM()
    if Core.IsValidObj(vm) then
        local outCh = Core.SafeGet(vm, "OutgoingChannelVM")
        if Core.IsValidObj(outCh) then
            local tag = Core.SafeGet(outCh, "ChannelTag")
            local tn = tag and Core.SafeGet(tag, "TagName") or nil
            ctx.Log("  OutgoingChannel: Tag=" .. Core.ToLuaString(tn) .. " | Name=" .. Core.ToLuaString(Core.SafeGet(outCh, "ChannelName")))
        end
        local entries = Core.SafeGet(vm, "ChatEntries")
        if entries then
            local snap = Core.SnapshotTArray(entries)
            local startIdx = math.max(1, #snap - 4)
            for i = startIdx, #snap do
                local e = snap[i]
                if Core.IsValidObj(e) then
                    local ch = Core.SafeGet(e, "ChannelVM")
                    local tag = Core.IsValidObj(ch) and Core.SafeGet(ch, "ChannelTag") or nil
                    local tn = tag and Core.SafeGet(tag, "TagName") or nil
                    ctx.Log(string.format("  Entry[%d] Tag=%s Local=%s Sender='%s' Msg='%s'",
                        i, Core.ToLuaString(tn), tostring(Core.SafeGet(e, "bSenderIsLocalPlayer")),
                        Core.ToLuaString(Core.SafeGet(e, "SenderPlayerName")),
                        Core.ToLuaString(Core.SafeGet(e, "Message"))))
                end
            end
        end
    end

    ctx.Log("================================================================")
end

local function RunLobbyInspect(ctx)
    local Core = ctx.Core
    ctx.Log("================================================================")
    ctx.Log("=== HostDiagnostics CUSTOM LOBBY INSPECT ===")
    ctx.Log("================================================================")

    local targets = {
        "PortalWarsUIGameLobbyViewModel",
        "PortalWarsUICustomGameLobbyConfigViewModel",
        "PortalWarsUIGameLobbyConfigViewModel",
        "PortalWarsUIGameConfigViewModel",
        "PortalWarsUIGameMapInfoViewModel",
        "PortalWarsUICustomGameLobbySetupViewModel",
        "PortalWarsUILobbyPlayButtonWidget",
        "PortalWarsUILobbyPlayerViewModel",
        "PortalWarsUILobbyManagementWidget",
        "PortalWarsUILobbyPlayerManagementWidget",
        "PortalWarsUILobbyManagementPlayerWidget",
        "PortalWarsUIMapBrowserViewModel",
        "PortalWarsUIMapBrowserScene",
    }
    for _, clsName in ipairs(targets) do
        local obj = Core.FindFirstNonDefaultOf(clsName)
        if not Core.IsValidObj(obj) then
            local okD, cdo = pcall(StaticFindObject, "/Script/PortalWarsUI.Default__" .. clsName)
            if okD and Core.IsValidObj(cdo) then obj = cdo end
        end
        DumpMatchingFunctions(ctx, clsName, obj, {})
    end

    local sub = ctx.Engine:GetPlayerDataSubsystem()
    local mapPats = { "map", "lobby", "config", "start", "game", "mode", "select", "set", "update", "apply", "save", "launch", "custom", "kick", "team", "match", "play" }
    DumpMatchingFunctions(ctx, "PlayerDataSubsystem", sub, mapPats)
    for _, clsName in ipairs({
        "PortalWarsUICustomGameLobbySetupScene",
        "PortalWarsUILobbyScene",
        "PortalWarsUICustomLobbyGeneralSetupWidget",
        "PortalWarsUIGameMapInfoViewModelController",
        "PortalWarsUIMapBrowserScene",
    }) do
        local obj = Core.FindFirstNonDefaultOf(clsName)
        if not Core.IsValidObj(obj) then
            local okD, cdo = pcall(StaticFindObject, "/Script/PortalWarsUI.Default__" .. clsName)
            if okD and Core.IsValidObj(cdo) then obj = cdo end
        end
        DumpMatchingFunctions(ctx, clsName, obj, mapPats)
    end

    local lobbyVM = ctx.Engine:GetGameLobbyVM()
    DumpMatchingFunctions(ctx, "GameLobbyVM_Sigs", lobbyVM, { "team", "kick", "promote", "leader", "player" }, true)
    local textChatVM = ctx.Engine:GetTextChatVM()
    DumpMatchingFunctions(ctx, "TextChatVM_Sigs", textChatVM, {}, true)
    local textChatWidget = Core.FindFirstNonDefaultOf("PortalWarsUITextChatWidget")
    DumpMatchingFunctions(ctx, "TextChatWidget_Sigs", textChatWidget, { "send", "chat", "msg", "message", "text", "submit", "commit", "channel", "lobby" }, true)
    local okCH, chatHelpers = pcall(StaticFindObject, "/Script/PortalWarsUI.Default__PortalWarsUIChatHelpers")
    DumpMatchingFunctions(ctx, "ChatHelpers_Sigs", (okCH and chatHelpers) or nil, {}, true)
    local chatSub = Core.FindFirstNonDefaultOf("OF1047ChatSubsystem")
    if not Core.IsValidObj(chatSub) and Core.IsValidObj(lobbyVM) then
        chatSub = Core.SafeGet(lobbyVM, "CachedChatSubsystem")
    end
    DumpMatchingFunctions(ctx, "OF1047ChatSubsystem_Sigs", chatSub, {}, true)
    local feSub = Core.FindFirstNonDefaultOf("PortalWarsUIFrontEndDataSubsystem")
    local liveSetup = Core.IsValidObj(feSub) and Core.SafeGet(feSub, "CustomGameLobbySetupScene") or nil
    ctx.Log("  FrontEndDataSubsystem: " .. Core.GetObjFullName(feSub) .. " | SetupScene=" .. Core.GetObjFullName(liveSetup))
    local setupObj = Core.IsValidObj(liveSetup) and liveSetup or Core.FindFirstNonDefaultOfAny({ "PortalWarsUICustomGameLobbySetupScene", "WBP_S_CustomLobbySetup_C" })
    if not Core.IsValidObj(setupObj) then
        local okS, cdoS = pcall(StaticFindObject, "/Script/PortalWarsUI.Default__PortalWarsUICustomGameLobbySetupScene")
        if okS and Core.IsValidObj(cdoS) then setupObj = cdoS end
    end
    DumpMatchingFunctions(ctx, "SetupScene_Sigs", setupObj, { "apply", "map", "mode", "lobby", "config", "init" }, true)

    local lw = Core.FindLiveLobbyWidgets(ctx.Log)
    local livePlayBtn = (lw and lw.play_button) or Core.FindLiveWidgetOfAny({ "PortalWarsUILobbyPlayButtonWidget", "WBP_LobbyPlayButton_C" })
    ctx.Log("  SceneMgr MainMenu:   " .. Core.GetObjFullName(lw and lw.main_menu))
    ctx.Log("  SceneMgr LobbyScene: " .. Core.GetObjFullName(lw and lw.lobby_scene))
    ctx.Log("  SceneMgr SetupScene: " .. Core.GetObjFullName(lw and lw.setup_scene))
    ctx.Log("  Live PlayButton:     " .. Core.GetObjFullName(livePlayBtn)
        .. " | bIsLeader=" .. tostring(Core.IsValidObj(livePlayBtn) and Core.SafeGet(livePlayBtn, "bIsLeader") or "<nil>")
        .. " bIsModeConfigured=" .. tostring(Core.IsValidObj(livePlayBtn) and Core.SafeGet(livePlayBtn, "bIsModeConfigured") or "<nil>"))
    if lw and Core.IsValidObj(lw.lobby_scene) and not Core.IsValidObj(livePlayBtn) then
        local wt = Core.SafeGet(lw.lobby_scene, "WidgetTree")
        local allW = Core.IsValidObj(wt) and Core.SafeGet(wt, "AllWidgets") or nil
        if allW then
            local names = {}
            for _, w in ipairs(Core.SnapshotTArray(allW)) do
                if Core.IsValidObj(w) then
                    local full = Core.GetObjFullName(w)
                    names[#names + 1] = full:match("[^%.]+$") or full
                end
            end
            ctx.Log("  SBP_Lobby WidgetTree (" .. tostring(#names) .. "): " .. table.concat(names, ", "))
        end
    end

    if Core.IsValidObj(lobbyVM) then
        local cfg = Core.SafeGet(lobbyVM, "LobbyConfig")
        if not Core.IsValidObj(cfg) and Core.IsValidObj(sub) then
            cfg = Core.SafeGet(sub, "GameLobbyConfigVM")
        end
        local gCfg = Core.IsValidObj(cfg) and Core.SafeGet(cfg, "GameConfig") or nil
        local mapInfo = Core.IsValidObj(gCfg) and Core.SafeGet(gCfg, "GameMapInfo") or nil
        local specVM = Core.SafeGet(lobbyVM, "Spectators")
        local specTid = Core.IsValidObj(specVM) and Core.SafeGet(specVM, "TeamID") or nil
        ctx.Log("  Live LobbyVM:   " .. Core.GetObjFullName(lobbyVM) .. " | IsLeader=" .. tostring(ctx.Engine:IsCustomLobbyLeader()))
        ctx.Log("  Live LobbyCfg:  " .. Core.GetObjFullName(cfg))
        ctx.Log("  Live GameCfg:   " .. Core.GetObjFullName(gCfg))
        ctx.Log("  Live MapInfo:   " .. Core.GetObjFullName(mapInfo))
        ctx.Log("  Live SpecVM:    " .. Core.GetObjFullName(specVM) .. " | TeamID=" .. tostring(specTid and Core.SafeGet(specTid, "TeamID") or "<nil>"))
        if Core.IsValidObj(mapInfo) then
            local aid = Core.SafeGet(mapInfo, "MapAssetId")
            local pType = aid and Core.SafeGet(aid, "PrimaryAssetType") or nil
            ctx.Log("    MapInfo.MapAssetId = Type=" .. Core.ToLuaString(pType and Core.SafeGet(pType, "Name") or nil)
                .. " Name=" .. Core.ToLuaString(aid and Core.SafeGet(aid, "PrimaryAssetName") or nil))
            ctx.Log("    MapInfo.UgcId      = " .. Core.ToLuaString(Core.SafeGet(mapInfo, "UgcId")))
        end
    end

    local playBtn = Core.FindFirstNonDefaultOf("PortalWarsUILobbyPlayButtonWidget")
    if Core.IsValidObj(playBtn) then
        local act = Core.SafeGet(playBtn, "ActionButton")
        ctx.Log("  PlayButton:     " .. Core.GetObjFullName(playBtn) .. " | bIsLeader=" .. tostring(Core.SafeGet(playBtn, "bIsLeader")) .. " bIsModeConfigured=" .. tostring(Core.SafeGet(playBtn, "bIsModeConfigured")))
        ctx.Log("  ActionButton:   " .. Core.GetObjFullName(act))
        DumpMatchingFunctions(ctx, "ActionButton", act, { "click", "press", "activ", "exec", "trigger", "start", "submit" })
    end

    local gSub = Core.FindFirstNonDefaultOf("PortalWarsUIGlobalDataSubsystem")
    if Core.IsValidObj(gSub) then
        local gmVMs = Core.SafeGet(gSub, "GameMapViewModels")
        local snap = gmVMs and Core.SnapshotTArray(gmVMs) or {}
        local ids = {}
        for _, vm in ipairs(snap) do
            if Core.IsValidObj(vm) then
                local aid = Core.SafeGet(vm, "MapAssetId")
                local an = aid and Core.ToLuaString(Core.SafeGet(aid, "PrimaryAssetName")) or "?"
                ids[#ids + 1] = an
            end
        end
        ctx.Log("  GlobalDataSubsystem.GameMapViewModels (" .. tostring(#ids) .. "): " .. table.concat(ids, ", "))
    else
        ctx.Log("  GlobalDataSubsystem: <not found>")
    end

    ctx.Log("================================================================")
end

local function RunTestServerTravel(ctx, params)
    local Core = ctx.Core
    local url = (type(params) == "table" and #params > 0) and Core.Trim(table.concat(params, " ")) or ""
    local w = ctx.Engine:GetWorld(true)
    local gs = ctx.Engine:GetGameState(true)
    local gm = ctx.Engine:GetGameMode(true)
    ctx.Log("=== ha_test_servertravel ===")
    ctx.Log("  World:      " .. Core.GetObjFullName(w))
    ctx.Log("  GameState:  " .. Core.GetObjFullName(gs))
    ctx.Log("  GameMode:   " .. Core.GetObjFullName(gm))
    ctx.Log("  IsHost:     " .. tostring(ctx.Engine:IsListenServerHost(false)))
    if Core.IsValidObj(gm) then
        ctx.Log("  bUseSeamlessTravel = " .. tostring(Core.SafeGet(gm, "bUseSeamlessTravel")))
    end
    if #url == 0 then
        ctx.Log("  Usage: ha_test_servertravel </MAP_Path/Map_Main>[?options]")
        return
    end
    if not ctx.Engine:IsListenServerHost(false) then
        ctx.Log("  Aborted: Not listen-server host.")
        return
    end
    local travelCtx = Core.IsValidObj(gs) and gs or (Core.IsValidObj(gm) and gm or w)
    local gsLib = ctx.Engine:GetGameplayStatics()
    if not (Core.IsValidObj(travelCtx) and Core.IsValidObj(gsLib)) then
        ctx.Log("  Aborted: Missing WorldContext or GameplayStatics.")
        return
    end
    local mapPart, optPart = url:match("^([^%?]+)%?(.*)$")
    mapPart = mapPart or url
    optPart = optPart or "listen"
    local okOpen, errOpen = Core.SafeCall(gsLib, "OpenLevel", travelCtx, FName(mapPart), true, optPart)
    ctx.Log(string.format("  OpenLevel('%s', opts='%s') -> ok=%s (%s)", mapPart, optPart, tostring(okOpen), tostring(errOpen or "ok")))
    if okOpen then
        ctx.Engine:ClearMatchCaches()
    end
end

function Diagnostics.Register(ctx)
    local Core = ctx.Core

    ctx.RegisterCommand("inspect", function(args)
        local sub = args[1] and args[1]:lower() or ""
        if sub == "deep" then
            RunDeepInspect(ctx)
            ctx.Notify("Deep inspect dumped to UE4SS.log.")
            return
        elseif sub == "lobby" then
            RunLobbyInspect(ctx)
            ctx.Notify("Lobby inspect dumped to UE4SS.log.")
            return
        end
        local gs = ctx.Engine:GetGameState(true)
        local w = ctx.Engine:GetWorld(true)
        local gm = ctx.Engine:GetGameMode(true)
        local pc = ctx.Engine:GetHostPlayerController(true)
        local vm = ctx.Engine:GetTextChatVM()
        ctx.Log("=== HostDiagnostics Live Diagnostic ===")
        ctx.Log("  Context:    " .. tostring(ctx.Engine:GetHostContext(false)))
        ctx.Log("  World:      " .. Core.GetObjFullName(w))
        ctx.Log("  GameState:  " .. Core.GetObjFullName(gs))
        ctx.Log("  GameMode:   " .. Core.GetObjFullName(gm))
        ctx.Log("  HostPC:     " .. Core.GetObjFullName(pc))
        ctx.Log("  TextChatVM: " .. Core.GetObjFullName(vm))
        ctx.Log("  Map:        " .. tostring(ctx.Engine:GetCurrentMapDisplayName()) .. " (" .. tostring(ctx.Engine:GetCurrentMapPath()) .. ")")
        ctx.Log("  IsHost:     " .. tostring(ctx.Engine:IsListenServerHost(false)) .. " | IsLobbyLeader=" .. tostring(ctx.Engine:IsCustomLobbyLeader()))
        ctx.Log("=======================================")
        ctx.Notify(string.format("Ctx=%s | Map=%s | Host=%s (details in UE4SS.log)",
            tostring(ctx.Engine:GetHostContext(false)),
            tostring(ctx.Engine:GetCurrentMapDisplayName()),
            tostring(ctx.Engine:IsListenServerHost(false))))
    end, { perm = "host_only", context = "both", desc = "Dump diagnostics to UE4SS.log" })

    -- Extra developer console commands
    pcall(function()
        RegisterConsoleCommandHandler("ha_inspect_deep", function()
            ExecuteInGameThread(function()
                local ok, err = pcall(RunDeepInspect, ctx)
                if not ok then ctx.Log("ERROR in ha_inspect_deep: " .. tostring(err)) end
            end)
            return true
        end)
        RegisterConsoleCommandHandler("ha_inspect_lobby", function()
            ExecuteInGameThread(function()
                local ok, err = pcall(RunLobbyInspect, ctx)
                if not ok then ctx.Log("ERROR in ha_inspect_lobby: " .. tostring(err)) end
            end)
            return true
        end)
        RegisterConsoleCommandHandler("ha_test_servertravel", function(_, Parameters)
            ExecuteInGameThread(function()
                local args = {}
                if type(Parameters) == "table" then
                    for i = 1, #Parameters do args[i] = Parameters[i] end
                end
                local ok, err = pcall(RunTestServerTravel, ctx, args)
                if not ok then ctx.Log("ERROR in ha_test_servertravel: " .. tostring(err)) end
            end)
            return true
        end)
    end)
end

return Diagnostics
