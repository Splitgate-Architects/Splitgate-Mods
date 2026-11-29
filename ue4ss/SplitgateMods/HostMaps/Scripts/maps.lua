-- ============================================================================
-- HostMaps Module: maps.lua
-- Commands: !map, !mapdirect, !mapsolo, !autoplaylist, !nextmap, !start,
--           !restart, !endmatch, !vote, !1, !2, !3
-- Supports:
--   - Category-aware rotation (`arena`, `simulation`, `onslaught`)
--   - Custom Lobby map updates + `!start` (`RequestStartGame`)
--   - Auto-Lobby-Playlist multiplayer map rotation (ends match cleanly so all
--     P2P players return to the Custom Lobby together, updates the lobby map,
--     and auto-launches the next map with the right top-left HUD name!)
--   - Optional `!mapsolo` instant OpenLevel fallback for solo testing
-- ============================================================================

local Maps = {}

local CATEGORY_ALIASES = {
    arena = "arena",
    a = "arena",
    simulation = "simulation",
    sim = "simulation",
    takedown = "simulation",
    onslaught = "onslaught",
    multiteam = "onslaught",
    ["multi-team"] = "onslaught",
    mt = "onslaught",
    big = "onslaught",
}

local function NormalizeCategory(raw)
    if type(raw) ~= "string" then return nil end
    return CATEGORY_ALIASES[raw:lower():match("^%s*(.-)%s*$")]
end

local function InferCategoryFromPath(path)
    local low = tostring(path or ""):lower()
    if low:find("/map_simulation/", 1, true) or low:find("simulation", 1, true) then
        return "simulation"
    end
    if low:find("multiteam_", 1, true) or low:find("onslaught", 1, true) then
        return "onslaught"
    end
    return "arena"
end

local function GetEntryCategory(entry)
    if type(entry) == "table" then
        local c = NormalizeCategory(entry.category)
        if c then return c end
        return InferCategoryFromPath(entry.path)
    end
    return InferCategoryFromPath(entry)
end

local function PathsMatch(a, b)
    if type(a) ~= "string" or type(b) ~= "string" then return false end
    local na = a:lower():gsub("%..*$", ""):gsub("/+$", "")
    local nb = b:lower():gsub("%..*$", ""):gsub("/+$", "")
    if #na == 0 or #nb == 0 then return false end
    return na == nb or na:find(nb, 1, true) ~= nil or nb:find(na, 1, true) ~= nil
end

local function DeriveMapDataName(Core, entry)
    if type(entry) == "table" and type(entry.map_data) == "string" and #Core.Trim(entry.map_data) > 0 then
        return Core.Trim(entry.map_data)
    end
    local path = (type(entry) == "table") and tostring(entry.path or "") or tostring(entry or "")
    local suffix = path:match("^/MAP_([^/]+)")
    if suffix and #suffix > 0 then return "MapData_" .. suffix end
    return ""
end

local function DetectCurrentCategory(ctx)
    local curPath = ctx.Engine:GetCurrentMapPath()
    local list = (ctx.maps_cfg and ctx.maps_cfg.maps) or {}

    if curPath and #curPath > 0 then
        for i, m in ipairs(list) do
            if type(m) == "table" and PathsMatch(curPath, m.path) then
                return GetEntryCategory(m), i
            end
        end
        return InferCategoryFromPath(curPath), nil
    end

    local curIdx = tonumber(ctx.maps_cfg and ctx.maps_cfg.current_index)
    if curIdx and list[curIdx] then
        return GetEntryCategory(list[curIdx]), curIdx
    end
    return "arena", nil
end

local function GetMapsInCategory(ctx, category)
    local list = (ctx.maps_cfg and ctx.maps_cfg.maps) or {}
    local out = {}
    for i, m in ipairs(list) do
        if type(m) == "table" then
            if not category or GetEntryCategory(m) == category then
                out[#out + 1] = { index = i, map = m }
            end
        end
    end
    return out
end

local function AppendOpt(opts, key, val)
    if opts:lower():find(key:lower() .. "=", 1, true) then return opts end
    if #opts > 0 then return opts .. "?" .. key .. "=" .. tostring(val) end
    return key .. "=" .. tostring(val)
end

local function BuildTravelParams(Core, entry)
    local mapPart, optPart, mapDataName
    if type(entry) == "string" then
        local raw = Core.Trim(entry)
        mapPart, optPart = raw:match("^([^%?]+)%?(.*)$")
        mapPart = mapPart or raw
        optPart = optPart or ""
    else
        mapPart = Core.Trim(entry.path or "")
        optPart = Core.Trim(entry.options or "")
        optPart = optPart:gsub("^%?", "")
        if optPart:lower() == "listen" then optPart = "" end
        mapDataName = (type(entry.map_data) == "string") and Core.Trim(entry.map_data) or ""
    end

    if not mapDataName or #mapDataName == 0 then
        mapDataName = DeriveMapDataName(Core, entry)
    end

    local defaultMax = (GetEntryCategory(entry) == "onslaught") and 24 or 8
    optPart = AppendOpt(optPart, "MaxPlayers", (type(entry) == "table" and entry.max_players) or defaultMax)
    optPart = AppendOpt(optPart, "ExpectedPlayers", 1)
    if mapDataName and #mapDataName > 0 then
        optPart = AppendOpt(optPart, "MapContentDef", "Asset|GF1047MapData:" .. mapDataName)
    end
    if not optPart:lower():find("listen", 1, true) then
        optPart = (#optPart > 0) and (optPart .. "?listen") or "listen"
    end
    return mapPart, optPart
end

local function SavePlaylistCursor(ctx, playlistIdx, catPos)
    if not (playlistIdx and ctx.maps_cfg.maps and ctx.maps_cfg.maps[playlistIdx]) then return end
    ctx.maps_cfg.current_index = playlistIdx
    local cat = GetEntryCategory(ctx.maps_cfg.maps[playlistIdx])
    ctx.maps_cfg.category_indices = ctx.maps_cfg.category_indices or {}
    if catPos then
        ctx.maps_cfg.category_indices[cat] = catPos
    else
        local pool = GetMapsInCategory(ctx, cat)
        for pos, item in ipairs(pool) do
            if item.index == playlistIdx then
                ctx.maps_cfg.category_indices[cat] = pos
                break
            end
        end
    end
    ctx.SaveMapsConfig()
end

local function FindLiveLobbyPlayButton(Core, logFn)
    -- 1) Primary: O(1) SceneManager -> WBP_S_MainMenu_C -> SBP_PlayTab_C -> SBP_Lobby -> WBP_LobbyPlayButton
    local lw = Core.FindLiveLobbyWidgets(logFn)
    if lw and Core.IsValidObj(lw.play_button) then
        return lw.play_button
    end
    -- 2) Fallback: FindAllOf skipping static /Game/UI/...:WidgetTree templates
    local okAll, objs = pcall(FindAllOf, "PortalWarsUILobbyPlayButtonWidget")
    if okAll and type(objs) == "table" then
        local best = nil
        for _, btn in ipairs(objs) do
            if Core.IsValidObj(btn) and not Core.IsTemplateWidget(btn) then
                if Core.SafeGet(btn, "bIsLeader") == true then return btn end
                if not best then best = btn end
            end
        end
        if Core.IsValidObj(best) then return best end
    end
    return Core.FindLiveWidgetOfAny({ "WBP_LobbyPlayButton_C", "WBP_CustomLobbyPlayButton_C" })
end

local function FindLiveSetupScene(Core, logFn)
    -- 1) Primary: O(1) SceneManager live scene stack
    local lw = Core.FindLiveLobbyWidgets(logFn)
    if lw and Core.IsValidObj(lw.setup_scene) then
        return lw.setup_scene
    end
    -- 2) FrontEndDataSubsystem
    local feSub = Core.FindFirstNonDefaultOf("PortalWarsUIFrontEndDataSubsystem")
    if Core.IsValidObj(feSub) then
        local sc = Core.SafeGet(feSub, "CustomGameLobbySetupScene")
        if Core.IsValidObj(sc) and not Core.IsTemplateWidget(sc) then return sc end
    end
    return Core.FindLiveWidgetOfAny({ "PortalWarsUICustomGameLobbySetupScene", "WBP_S_CustomLobbySetup_C" })
end

local function FindLiveSetupVM(Core)
    local okAll, vms = pcall(FindAllOf, "PortalWarsUICustomGameLobbySetupViewModel")
    if okAll and type(vms) == "table" then
        local best = nil
        for _, vm in ipairs(vms) do
            if Core.IsValidObj(vm) and not Core.IsCDO(vm) then
                local cfg = Core.SafeGet(vm, "GameLobbyConfig")
                if Core.IsValidObj(cfg) then
                    best = vm
                end
            end
        end
        if Core.IsValidObj(best) then return best end
    end
    return nil
end

local function WriteMapAssetId(Core, mapInfo, mapDataName)
    if not Core.IsValidObj(mapInfo) then return false end
    local updated = false
    local aid = Core.SafeGet(mapInfo, "MapAssetId")
    if aid ~= nil then
        local okW = pcall(function()
            local pt = aid.PrimaryAssetType
            if pt ~= nil then pcall(function() pt.Name = FName("GF1047MapData") end) end
            aid.PrimaryAssetName = FName(mapDataName)
        end)
        if okW then
            updated = true
            Core.SafeSet(mapInfo, "MapAssetId", aid)
        end
    end
    if not updated then
        updated = Core.SafeSet(mapInfo, "MapAssetId", {
            PrimaryAssetType = { Name = FName("GF1047MapData") },
            PrimaryAssetName = FName(mapDataName),
        })
    end
    Core.SafeSet(mapInfo, "UgcId", "")
    return updated
end

local function FindMatchingMapInfoVM(Core, entryOrMapData, excludeAddr)
    local mapDataName = ""
    local mapPath = ""
    local mapName = ""
    if type(entryOrMapData) == "table" then
        mapDataName = DeriveMapDataName(Core, entryOrMapData):lower()
        mapPath = tostring(entryOrMapData.path or ""):lower()
        mapName = tostring(entryOrMapData.name or ""):lower()
    else
        mapDataName = tostring(entryOrMapData or ""):lower()
    end
    if #mapDataName == 0 and #mapPath == 0 and #mapName == 0 then return nil end

    -- Extract short package token e.g. "/MAP_Frontier/Frontier_Main" -> "frontier"
    local mapFolderToken = mapPath:match("^/map_([^/]+)") or ""
    local shortDataToken = mapDataName:gsub("^mapdata_", ""):gsub("^multiteam_", "")

    local function ScoreVM(vm)
        if not Core.IsValidObj(vm) or Core.IsCDO(vm) then return 0 end
        if excludeAddr and Core.GetAddressKey(vm) == excludeAddr then return 0 end
        local aid = Core.SafeGet(vm, "MapAssetId")
        local an = aid and Core.ToLuaString(Core.SafeGet(aid, "PrimaryAssetName")):lower() or ""
        if #mapDataName > 0 and an == mapDataName then return 100 end
        if #shortDataToken > 0 and #an > 0 then
            local anShort = an:gsub("^mapdata_", ""):gsub("^multiteam_", "")
            if anShort == shortDataToken then return 90 end
        end
        local gmSoft = Core.ToLuaString(Core.SafeGet(vm, "GameMap")):lower()
        if #mapFolderToken > 0 and #gmSoft > 0 and gmSoft:find("map_" .. mapFolderToken, 1, true) then
            return 85
        end
        if #mapName > 0 and #an > 0 then
            local cleanName = mapName:gsub("[^%w]", "")
            local cleanAn = an:gsub("^mapdata_", ""):gsub("[^%w]", "")
            if #cleanName >= 3 and cleanAn == cleanName then return 80 end
        end
        if #shortDataToken >= 4 and #an > 0 and an:find(shortDataToken, 1, true) then
            return 60
        end
        return 0
    end

    local bestVM, bestScore = nil, 0
    local function ConsiderList(items)
        if not items then return end
        for _, vm in ipairs(items) do
            local sc = ScoreVM(vm)
            if sc > bestScore then
                bestScore = sc
                bestVM = vm
                if bestScore >= 100 then return end
            end
        end
    end

    -- 1) Primary: PortalWarsUIGlobalDataSubsystem.GameMapViewModels (always holds ALL official maps!)
    local gSub = Core.FindFirstNonDefaultOf("PortalWarsUIGlobalDataSubsystem")
    if Core.IsValidObj(gSub) then
        local gmVMs = Core.SafeGet(gSub, "GameMapViewModels")
        if gmVMs then
            ConsiderList(Core.SnapshotTArray(gmVMs))
            if bestScore >= 90 then return bestVM end
        end
    end

    -- 2) Secondary: MapBrowserViewModel -> BuiltinProvider
    local okMB, mbs = pcall(FindAllOf, "PortalWarsUIMapBrowserViewModel")
    if okMB and type(mbs) == "table" then
        for _, mb in ipairs(mbs) do
            if Core.IsValidObj(mb) and not Core.IsCDO(mb) then
                local prov = Core.SafeGet(mb, "BuiltinProvider") or Core.SafeGet(mb, "SelectedProvider")
                if Core.IsValidObj(prov) then
                    local curEntries = Core.SafeGet(prov, "CurrentPageEntries")
                    if curEntries then ConsiderList(Core.SnapshotTArray(curEntries)) end
                    if bestScore >= 90 then return bestVM end
                    local allPages = Core.SafeGet(prov, "AllPageEntries")
                    if allPages then
                        for _, page in ipairs(Core.SnapshotTArray(allPages)) do
                            local entries = page and (Core.SafeGet(page, "Entries") or Core.SafeGet(page, "PageEntries") or page.Entries)
                            if entries then ConsiderList(Core.SnapshotTArray(entries)) end
                            if bestScore >= 90 then return bestVM end
                        end
                    end
                end
            end
        end
    end

    -- 3) Global fallback across all loaded PortalWarsUIGameMapInfoViewModel instances
    local okAll, allInfos = pcall(FindAllOf, "PortalWarsUIGameMapInfoViewModel")
    if okAll and type(allInfos) == "table" then
        ConsiderList(allInfos)
    end
    return bestVM
end

local function CloseAnyOpenMapBrowser(Core)
    local mbScene = Core.FindLiveWidgetOfAny({ "PortalWarsUIMapBrowserScene", "WBP_S_MapBrowser_C" })
    if Core.IsValidObj(mbScene) then
        Core.SafeCall(mbScene, "CloseScene")
    end
end

local function ApplyMatchedMapToSetupScene(ctx, setupScene, mapDataName, matchedVM, onDone)
    local Core = ctx.Core
    if not Core.IsValidObj(setupScene) then
        if onDone then onDone(false) end
        return false
    end

    -- Get the SetupScene's exact DataContext (PortalWarsUICustomGameLobbySetupViewModel)
    local setupVM = nil
    local okDC, dc = Core.SafeCall(setupScene, "GetDataContext")
    if okDC and Core.IsValidObj(dc) then setupVM = dc end
    if not Core.IsValidObj(setupVM) then setupVM = FindLiveSetupVM(Core) end
    if not Core.IsValidObj(setupVM) then
        ctx.Log("[LobbyMap] No live SetupViewModel found on SetupScene.")
        if onDone then onDone(false) end
        return false
    end

    local cfg = Core.SafeGet(setupVM, "GameLobbyConfig")
    local gCfg = Core.IsValidObj(cfg) and Core.SafeGet(cfg, "GameConfig") or nil
    if not Core.IsValidObj(gCfg) then
        ctx.Log("[LobbyMap] SetupVM.GameLobbyConfig.GameConfig is invalid.")
        if onDone then onDone(false) end
        return false
    end

    local oldMapInfo = Core.SafeGet(gCfg, "GameMapInfo")
    local oldAddr = Core.IsValidObj(oldMapInfo) and Core.GetAddressKey(oldMapInfo) or nil
    local replaced = false

    -- CRITICAL: Assign the REAL engine-built PortalWarsUIGameMapInfoViewModel object
    -- (so all private C++ fields like FOnline1047GameContentDefinition match the new map,
    -- AND SetupVM.InitialGameLobbyConfig still holds the old map so ApplyLobbyConfig diffs cleanly!).
    if Core.IsValidObj(matchedVM) then
        replaced = Core.SafeSet(gCfg, "GameMapInfo", matchedVM)
        ctx.Log(string.format("[LobbyMap] Replaced SetupVM.GameConfig.GameMapInfo -> %s (ok=%s, old=%s)",
            Core.GetObjFullName(matchedVM), tostring(replaced), tostring(oldAddr)))
    else
        ctx.Log("[LobbyMap] WARNING: No pre-built GameMapInfo VM found for " .. tostring(mapDataName) .. "; falling back to in-place MapAssetId write.")
        if Core.IsValidObj(oldMapInfo) then
            replaced = WriteMapAssetId(Core, oldMapInfo, mapDataName)
        end
    end

    -- Notify MVVM listeners & commit to EOS Custom Lobby backend!
    Core.SafeCall(gCfg, "K2_BroadcastFieldValueChanged", FName("GameMapInfo"))
    local okApply = Core.SafeCall(setupScene, "ApplyLobbyConfig")
    ctx.Log("[LobbyMap] setupScene:ApplyLobbyConfig() -> " .. tostring(okApply) .. " (" .. Core.GetObjFullName(setupScene) .. ")")

    CloseAnyOpenMapBrowser(Core)
    Core.DelayGameThread(220, function()
        if Core.IsValidObj(setupScene) then Core.SafeCall(setupScene, "CloseScene") end
        if onDone then onDone(okApply and replaced) end
    end)
    return okApply and replaced
end

local function CommitSetupSceneMap(ctx, entry, mapDataName, onDone)
    local Core = ctx.Core

    local function ProcessLiveSetupScene(sc)
        if not Core.IsValidObj(sc) then
            ctx.Log("[LobbyMap] Live SetupScene not available.")
            if onDone then onDone(false) end
            return
        end

        -- Check GlobalDataSubsystem.GameMapViewModels & loaded VMs first (instant, zero flicker!)
        local matched = FindMatchingMapInfoVM(Core, entry or mapDataName, nil)
        if Core.IsValidObj(matched) then
            ApplyMatchedMapToSetupScene(ctx, sc, mapDataName, matched, onDone)
            return
        end

        -- Otherwise ask SetupScene to populate the built-in Map Browser provider
        local okInit = Core.SafeCall(sc, "InitGameMapSelection")
        local okHandle = false
        if not okInit then
            okHandle = Core.SafeCall(sc, "HandleCustomGameMapSelectionBehavior")
        end
        ctx.Log(string.format("[LobbyMap] Populating builtin MapInfo VMs (InitGameMapSelection=%s, HandleMapSel=%s)...",
            tostring(okInit), tostring(okHandle)))

        Core.DelayGameThread(350, function()
            local mbVM = Core.FindFirstNonDefaultOf("PortalWarsUIMapBrowserViewModel")
            if Core.IsValidObj(mbVM) then
                Core.SafeCall(mbVM, "SwitchToBuiltinProvider")
                if type(entry) == "table" and entry.name then
                    Core.SafeCall(mbVM, "SetFilterString", tostring(entry.name))
                end
            end
            Core.DelayGameThread(350, function()
                local found = FindMatchingMapInfoVM(Core, entry or mapDataName, nil)
                if not Core.IsValidObj(found) and Core.IsValidObj(sc) then
                    if Core.SafeCall(sc, "HandleCustomGameMapSelectionBehavior") then
                        Core.DelayGameThread(450, function()
                            local found2 = FindMatchingMapInfoVM(Core, entry or mapDataName, nil)
                            CloseAnyOpenMapBrowser(Core)
                            ApplyMatchedMapToSetupScene(ctx, sc, mapDataName, found2, onDone)
                        end)
                        return
                    end
                end
                ApplyMatchedMapToSetupScene(ctx, sc, mapDataName, found, onDone)
            end)
        end)
    end

    local setupScene = FindLiveSetupScene(Core, ctx.Log)
    if Core.IsValidObj(setupScene) then
        ProcessLiveSetupScene(setupScene)
        return true
    end

    local playBtn = FindLiveLobbyPlayButton(Core, ctx.Log)
    if Core.IsValidObj(playBtn) then
        local okOpen = Core.SafeCall(playBtn, "OpenLobbySetupScene")
        ctx.Log("[LobbyMap] Live PlayButton:OpenLobbySetupScene() -> " .. tostring(okOpen) .. " (" .. Core.GetObjFullName(playBtn) .. ")")
        if okOpen then
            Core.DelayGameThread(320, function()
                local sc = FindLiveSetupScene(Core, ctx.Log)
                ProcessLiveSetupScene(sc)
            end)
            return true
        end
    else
        ctx.Log("[LobbyMap] Live PlayButton not found via SceneManager (open Custom Lobby screen first).")
    end

    if onDone then onDone(false) end
    return false
end

--- Updates the live Custom Lobby's map via `SetupScene` + genuine engine-built `GameMapInfo` VM + `ApplyLobbyConfig()`.
function Maps.ApplyMapToCustomLobby(ctx, entry, onCommitted)
    local Core = ctx.Core
    local mapDataName = DeriveMapDataName(Core, entry)
    if #mapDataName == 0 then
        if onCommitted then onCommitted(false) end
        return false, "Could not determine MapData asset name for target map."
    end

    if ctx.Engine:GetHostContext(false) ~= "lobby" then
        if onCommitted then onCommitted(false) end
        return true, string.format("Queued map '%s' (%s) for Custom Lobby.", tostring(entry.name or mapDataName), mapDataName)
    end

    local started = CommitSetupSceneMap(ctx, entry, mapDataName, onCommitted)
    ctx.Log(string.format("[LobbyMap] Applying '%s' (%s) via SetupScene -> started=%s",
        tostring(entry.name or mapDataName), mapDataName, tostring(started)))

    if started then
        return true, string.format("Updating Lobby map to '%s'...", tostring(entry.name or mapDataName))
    end
    return false, "Could not open Custom Lobby Setup (make sure you are on the Custom Lobby screen)."
end

--- Starts the match from the Custom Lobby via LIVE `PortalWarsUILobbyPlayButtonWidget:RequestStartGame()`.
function Maps.StartLobbyMatch(ctx)
    local Core = ctx.Core
    local playBtn = FindLiveLobbyPlayButton(Core, ctx.Log)
    if not Core.IsValidObj(playBtn) then
        return false, "Live Lobby Play button not found (make sure you are on the Custom Lobby screen)."
    end

    local isLead = Core.SafeGet(playBtn, "bIsLeader")
    local isCfg = Core.SafeGet(playBtn, "bIsModeConfigured")
    ctx.Log(string.format("[LobbyStart] Target PlayButton: %s (bIsLeader=%s, bIsModeConfigured=%s)",
        Core.GetObjFullName(playBtn), tostring(isLead), tostring(isCfg)))

    local okStart, errStart = Core.SafeCall(playBtn, "RequestStartGame")
    if okStart then
        ctx.Log("[LobbyStart] RequestStartGame() succeeded on LIVE PlayButton.")
        return true, "Starting match from Custom Lobby..."
    end

    local actBtn = Core.SafeGet(playBtn, "ActionButton")
    if Core.IsValidObj(actBtn) then
        if Core.SafeCall(actBtn, "TriggerOnClicked") or Core.SafeCall(actBtn, "BP_OnClicked") then
            ctx.Log("[LobbyStart] ActionButton clicked on " .. Core.GetObjFullName(actBtn))
            return true, "Starting match from Custom Lobby..."
        end
    end
    return false, "RequestStartGame failed: " .. tostring(errStart)
end

--- Cleanly ends the current match so all connected P2P players return together to the Custom Lobby.
--- Uses verified Splitgate 2 UFunctions on `GameMode.GameFlowComponent` and `GameMode.ExperienceStateMachine`.
function Maps.EndCurrentMatchCleanly(ctx)
    local Core = ctx.Core
    local gm = ctx.Engine:GetGameMode(true)
    if not Core.IsValidObj(gm) then
        return false, "No active GameMode found."
    end

    local actions = {}
    local flow = Core.SafeGet(gm, "GameFlowComponent")
    local esm = Core.SafeGet(gm, "ExperienceStateMachine")

    -- 1) Verified from UE4SS.log: ExperienceStateMachine:BroadcastExperienceOutcome() + TransitionToNextExperience()
    --    and GameFlowComponent:RunNextPhase()!
    if Core.IsValidObj(esm) then
        local okTag, curTag = Core.SafeCall(esm, "GetCurrentExperienceBlockTag")
        ctx.Log("[EndMatch] ESM current block=" .. Core.ToLuaString(okTag and curTag or nil))
        if Core.SafeCall(esm, "BroadcastExperienceOutcome") then
            actions[#actions + 1] = "ESM:BroadcastExperienceOutcome"
        end
        if Core.SafeCall(esm, "TransitionToNextExperience") then
            actions[#actions + 1] = "ESM:TransitionToNextExperience"
        end
    end

    if Core.IsValidObj(flow) then
        if Core.SafeCall(flow, "RunNextPhase") then
            actions[#actions + 1] = "GameFlow:RunNextPhase"
        end
        -- Step one more phase after 1.5s if the match hasn't ended yet (e.g. InRound -> EndOfRound -> EndOfMatch)
        Core.DelayGameThread(1500, function()
            local gs = ctx.Engine:GetGameState(false)
            if Core.IsValidObj(gs) and Core.IsValidObj(flow) then
                local okEnded, ended = Core.SafeCall(gs, "HasMatchEnded")
                if not (okEnded and ended == true) then
                    local ok2 = Core.SafeCall(flow, "RunNextPhase")
                    ctx.Log("[EndMatch] Follow-up GameFlow:RunNextPhase() -> " .. tostring(ok2))
                end
            end
        end)
    end

    if #actions > 0 then
        local summary = table.concat(actions, " + ")
        ctx.Log("[EndMatch] Triggered native match end via: " .. summary)
        return true, summary
    end

    local okT, _ = Core.SetMatchTimerSeconds(ctx.Engine, 1)
    if okT then return true, "RoundTimer(1s)" end

    return false, "No supported GameFlow/ExperienceStateMachine end method succeeded."
end

--- Polled by main.lua (500ms loop) ONLY while a multiplayer Auto-Lobby-Playlist switch is queued.
function Maps.PollAutoLobbyTravel(ctx)
    local job = ctx.state.pending_lobby_travel
    if not job then return end

    local now = os.clock()
    if (now - (job.queued_at or now)) > 65.0 then
        ctx.Log("[AutoPlaylist] Timed out waiting to return to Custom Lobby; cancelling queued map switch.")
        ctx.state.pending_lobby_travel = nil
        return
    end

    local hostCtx = ctx.Engine:GetHostContext(false)
    if job.stage == "ending_match" then
        if hostCtx == "lobby" then
            job.stage = "lobby_settle"
            job.lobby_arrived_at = now
            ctx.Log(string.format("[AutoPlaylist] Returned to Custom Lobby! Applying '%s' in 0.6s...",
                tostring(job.entry.name or job.entry.path)))
        end
    elseif job.stage == "lobby_settle" then
        if hostCtx ~= "lobby" then
            ctx.state.pending_lobby_travel = nil
            return
        end
        if (now - (job.lobby_arrived_at or now)) >= 0.6 then
            job.stage = "applying"
            local okApply, msgApply = Maps.ApplyMapToCustomLobby(ctx, job.entry, function(commitOk)
                ctx.Log("[AutoPlaylist] ApplyMapToCustomLobby callback -> commitOk=" .. tostring(commitOk))
                if ctx.state.pending_lobby_travel ~= job then return end
                job.stage = "launching"
                job.applied_at = os.clock()
            end)
            ctx.Log("[AutoPlaylist] ApplyMapToCustomLobby -> " .. tostring(okApply) .. " (" .. tostring(msgApply) .. ")")
            if okApply then
                ctx.Notify(tostring(msgApply))
            else
                ctx.Notify("Auto-Playlist could not update Lobby map (" .. tostring(msgApply) .. ").")
                ctx.state.pending_lobby_travel = nil
            end
        end
    elseif job.stage == "launching" then
        if hostCtx ~= "lobby" then
            ctx.state.pending_lobby_travel = nil
            return
        end
        if (now - (job.applied_at or now)) >= 0.5 then
            ctx.state.pending_lobby_travel = nil
            local okStart, msgStart = Maps.StartLobbyMatch(ctx)
            ctx.Log("[AutoPlaylist] StartLobbyMatch -> " .. tostring(okStart) .. " (" .. tostring(msgStart) .. ")")
            if not okStart then
                ctx.Notify("Map updated in Lobby — click Play or type !start (" .. tostring(msgStart) .. ").")
            end
        end
    end
end

--- Auto-Server loop: when `maps_cfg.auto_playlist` is enabled and a match finishes naturally
--- and returns to the Custom Lobby, automatically rotates/votes the next map & starts!
function Maps.PollAutoServer(ctx)
    if not (ctx.maps_cfg and ctx.maps_cfg.auto_playlist == true) then
        ctx.state.auto_was_in_match = false
        return
    end
    local hostCtx = ctx.Engine:GetHostContext(false)
    if hostCtx == "match" then
        ctx.state.auto_was_in_match = true
        return
    end
    if hostCtx == "lobby" and ctx.state.auto_was_in_match and not ctx.state.pending_lobby_travel and not ctx.state.vote.active then
        ctx.state.auto_was_in_match = false
        ctx.Log("[AutoServer] Match ended naturally -> Custom Lobby reached; triggering auto-rotation!")
        ctx.Core.DelayGameThread(1500, function()
            if ctx.Engine:GetHostContext(false) ~= "lobby" then return end
            if ctx.maps_cfg.auto_playlist_vote == true then
                ctx.Notify("[AutoServer] Match finished! Starting automatic map vote...")
                pcall(Maps.StartVote, ctx, nil)
            else
                ctx.Notify("[AutoServer] Match finished! Rotating to next map & auto-starting...")
                local ok, msg = Maps.AdvancePlaylist(ctx, 1, nil, true)
                if not ok then ctx.Log("[AutoServer] AdvancePlaylist failed: " .. tostring(msg)) end
            end
        end)
    end
end

--- Direct zero-lobby in-match travel: updates HUD/Lobby GameMapInfo, sends `ClientTravel` (TRAVEL_Relative)
--- to every connected remote human PlayerController, and calls `OpenLevel(?listen)` on Host.
--- Skips the Winner Screen & Lobby completely!
function Maps.DirectTravel(ctx, entry, playlistIdx, catPos)
    local Core = ctx.Core
    if not ctx.Engine:IsListenServerHost(true) then
        return false, "Only the listen-server host can initiate direct map travel."
    end

    local now = os.clock()
    if now < (ctx.state.travel_cooldown_until or 0) then
        return false, "Map travel is already in progress."
    end

    local world = ctx.Engine:GetWorld(true)
    local gs = ctx.Engine:GetGameState(true)
    local gm = ctx.Engine:GetGameMode(true)
    local travelCtx = Core.IsValidObj(gs) and gs
        or (Core.IsValidObj(gm) and gm)
        or (Core.IsValidObj(world) and world)
        or nil
    if not Core.IsValidObj(travelCtx) then
        return false, "No valid active match WorldContext found."
    end

    ctx.state.travel_cooldown_until = now + 4.0
    SavePlaylistCursor(ctx, playlistIdx, catPos)

    local mapLabel = (type(entry) == "table" and (entry.name or entry.path)) or tostring(entry)
    local catLabel = GetEntryCategory(entry)
    local mapPart, optPart = BuildTravelParams(Core, entry)
    local fullUrl = mapPart .. "?" .. optPart

    -- Keep LobbyVM GameMapInfo in sync so the top-left HUD displays the new map name!
    local matchedVM = FindMatchingMapInfoVM(Core, entry, nil)
    if Core.IsValidObj(matchedVM) then
        local lobbyVM = ctx.Engine:GetGameLobbyVM()
        local lobbyCfg = Core.IsValidObj(lobbyVM) and Core.SafeGet(lobbyVM, "LobbyConfig") or nil
        local gCfg = Core.IsValidObj(lobbyCfg) and Core.SafeGet(lobbyCfg, "GameConfig") or nil
        if Core.IsValidObj(gCfg) then
            Core.SafeSet(gCfg, "GameMapInfo", matchedVM)
            Core.SafeCall(gCfg, "K2_BroadcastFieldValueChanged", FName("GameMapInfo"))
        end
    end

    -- Notify all connected remote human PlayerControllers via ClientTravel (TRAVEL_Relative = 2)
    local remoteSent = 0
    for _, p in ipairs(Core.GetConnectedMatchPlayers(ctx.Engine)) do
        if not p.is_host and not p.is_bot and Core.IsValidObj(p.pc) then
            local okCT = Core.SafeCall(p.pc, "ClientTravel", fullUrl, 2, false, { A = 0, B = 0, C = 0, D = 0 })
                or Core.SafeCall(p.pc, "ClientTravel", mapPart, 2, false, { A = 0, B = 0, C = 0, D = 0 })
            if okCT then remoteSent = remoteSent + 1 end
        end
    end

    ctx.Notify(string.format("[Direct] Loading '%s' [%s] (clients=%d, no lobby/winner screen)...",
        tostring(mapLabel), tostring(catLabel), remoteSent))
    ctx.Log(string.format("[DirectTravel] Level='%s' Options='%s' remoteClientTravel=%d hudVMUpdated=%s",
        mapPart, optPart, remoteSent, tostring(Core.IsValidObj(matchedVM))))

    Core.DelayGameThread(180, function()
        local curCtx = Core.IsValidObj(travelCtx) and travelCtx
            or ctx.Engine:GetGameState(false)
            or ctx.Engine:GetWorld(false)
        if not Core.IsValidObj(curCtx) then return end
        local gsLib = ctx.Engine:GetGameplayStatics()
        if Core.IsValidObj(gsLib) then
            local okOpen, errOpen = Core.SafeCall(gsLib, "OpenLevel", curCtx, FName(mapPart), true, optPart)
            if okOpen then
                ctx.Engine:ClearMatchCaches()
                ctx.Log("[DirectTravel] OpenLevel triggered -> " .. fullUrl)
                return
            end
            ctx.Log("[DirectTravel] OpenLevel failed: " .. tostring(errOpen))
        end
    end)

    return true, "Direct travel initiated for " .. mapPart
end

function Maps.SoloOpenLevel(ctx, entry, playlistIdx, catPos)
    return Maps.DirectTravel(ctx, entry, playlistIdx, catPos)
end

function Maps.TravelToEntry(ctx, entry, playlistIdx, catPos, autoStartInLobby)
    local Core = ctx.Core
    local hostCtx = ctx.Engine:GetHostContext(true)
    if hostCtx == "none" then
        return false, "Only the Match Host or Custom Lobby Leader can change maps."
    end

    -- Case 1: Custom Lobby -> update the Custom Lobby map directly!
    if hostCtx == "lobby" then
        SavePlaylistCursor(ctx, playlistIdx, catPos)
        local ok, msg = Maps.ApplyMapToCustomLobby(ctx, entry, function(commitOk)
            if autoStartInLobby and commitOk then
                Core.DelayGameThread(800, function()
                    local okS, msgS = Maps.StartLobbyMatch(ctx)
                    if not okS then ctx.Notify(tostring(msgS)) end
                end)
            end
        end)
        if ok then
            ctx.Notify(msg)
        end
        return ok, msg
    end

    -- Case 2: Active Match -> check travel mode ("direct" vs "lobby")
    local mode = tostring((ctx.maps_cfg and ctx.maps_cfg.travel_mode) or "lobby"):lower()
    if mode == "direct" or mode == "openlevel" then
        return Maps.DirectTravel(ctx, entry, playlistIdx, catPos)
    end

    -- Default Multiplayer Mode: Auto-Lobby-Playlist!
    -- Ends the current match cleanly so ALL players return to the Custom Lobby together,
    -- updates the lobby map, and launches the new map automatically.
    local now = os.clock()
    if now < (ctx.state.travel_cooldown_until or 0) then
        return false, "Map switch is already in progress."
    end
    ctx.state.travel_cooldown_until = now + 5.0
    SavePlaylistCursor(ctx, playlistIdx, catPos)

    local mapLabel = (type(entry) == "table" and (entry.name or entry.path)) or tostring(entry)
    local catLabel = GetEntryCategory(entry)

    -- Do NOT mutate LobbyVM.LobbyConfig before returning to Custom Lobby
    -- (so SetupScene's InitialGameLobbyConfig preserves the old map for ApplyLobbyConfig's diff check!).
    ctx.state.pending_lobby_travel = {
        entry = (type(entry) == "table") and entry or { name = mapLabel, path = tostring(entry) },
        playlistIdx = playlistIdx,
        catPos = catPos,
        queued_at = now,
        stage = "ending_match",
    }

    ctx.Notify(string.format("Switching to '%s' [%s] via Lobby (bringing all players)...", tostring(mapLabel), tostring(catLabel)))
    ctx.Log(string.format("[AutoPlaylist] Queued Lobby map switch -> '%s' [%s]; ending match cleanly.", tostring(mapLabel), tostring(catLabel)))

    Core.DelayGameThread(600, function()
        local okEnd, howEnd = Maps.EndCurrentMatchCleanly(ctx)
        if not okEnd then
            ctx.state.pending_lobby_travel = nil
            ctx.Notify("Could not end match automatically (" .. tostring(howEnd) .. "). Use !mapsolo for solo testing.")
        end
    end)

    return true, "Auto-Lobby map switch initiated for " .. tostring(mapLabel)
end

function Maps.AdvancePlaylist(ctx, step, forcedCategory, autoStartInLobby)
    local allMaps = (ctx.maps_cfg and ctx.maps_cfg.maps) or {}
    if #allMaps == 0 then return false, "maps.json has no maps configured." end

    local detectedCat, curGlobalIdx = DetectCurrentCategory(ctx)
    local targetCat = NormalizeCategory(forcedCategory) or detectedCat
    local pool = GetMapsInCategory(ctx, targetCat)
    if #pool == 0 then
        pool = GetMapsInCategory(ctx, nil)
    end
    if #pool == 0 then
        return false, "No maps available in category '" .. tostring(targetCat) .. "'."
    end

    local curCatPos = nil
    if curGlobalIdx then
        for pos, item in ipairs(pool) do
            if item.index == curGlobalIdx then
                curCatPos = pos
                break
            end
        end
    end
    if not curCatPos then
        local saved = ctx.maps_cfg.category_indices and tonumber(ctx.maps_cfg.category_indices[targetCat])
        curCatPos = saved or 0
    end

    local nextPos = ((curCatPos - 1 + (step or 1)) % #pool) + 1
    if curCatPos == 0 then nextPos = 1 end
    local chosen = pool[nextPos]
    return Maps.TravelToEntry(ctx, chosen.map, chosen.index, nextPos, autoStartInLobby == true)
end

function Maps.StartVote(ctx, forcedCategory)
    local detectedCat, curGlobalIdx = DetectCurrentCategory(ctx)
    local targetCat = NormalizeCategory(forcedCategory) or detectedCat
    local pool = GetMapsInCategory(ctx, targetCat)
    if #pool < 2 then
        pool = GetMapsInCategory(ctx, nil)
        targetCat = "all"
    end
    if #pool < 2 then return false, "Need at least 2 maps in maps.json to vote." end
    if ctx.state.vote.active then return false, "A map vote is already active!" end

    local candidates = {}
    for _, item in ipairs(pool) do
        if #pool < 4 or item.index ~= curGlobalIdx then
            candidates[#candidates + 1] = item
        end
    end
    if #candidates < 2 then candidates = pool end

    for i = #candidates, 2, -1 do
        local j = math.random(1, i)
        candidates[i], candidates[j] = candidates[j], candidates[i]
    end

    local opts = {}
    local parts = {}
    local num = math.min(3, #candidates)
    for slot = 1, num do
        local item = candidates[slot]
        opts[slot] = { slot = slot, map = item.map, index = item.index }
        parts[#parts + 1] = string.format("!%d=%s", slot, tostring(item.map.name or item.map.path))
    end

    local dur = math.max(5, tonumber(ctx.maps_cfg.vote_duration_seconds) or 30)
    ctx.state.vote.id = (ctx.state.vote.id or 0) + 1
    local voteId = ctx.state.vote.id
    ctx.state.vote.active = true
    ctx.state.vote.options = opts
    ctx.state.vote.votes = {}

    ctx.Notify(string.format("MAP VOTE [%s] (%ds): Type %s", targetCat:upper(), dur, table.concat(parts, " | ")))

    ctx.Core.DelayGameThread(dur * 1000, function()
        if not ctx.state.vote.active or ctx.state.vote.id ~= voteId then return end
        ctx.state.vote.active = false

        local counts = {}
        for slot = 1, #opts do counts[slot] = 0 end
        local total = 0
        for _, chosen in pairs(ctx.state.vote.votes) do
            if counts[chosen] ~= nil then
                counts[chosen] = counts[chosen] + 1
                total = total + 1
            end
        end

        local winSlot, bestCnt = 1, -1
        local summary = {}
        for slot = 1, #opts do
            summary[#summary + 1] = string.format("[%d] %s (%d)", slot, tostring(opts[slot].map.name), counts[slot])
            if counts[slot] > bestCnt then
                bestCnt = counts[slot]
                winSlot = slot
            end
        end

        local winner = opts[winSlot]
        ctx.Notify(string.format("Vote ended (%d total): %s -> Winner: %s!", total, table.concat(summary, " | "), tostring(winner.map.name)))
        local okT, msgT = Maps.TravelToEntry(ctx, winner.map, winner.index, nil, true)
        if not okT then ctx.Log("Vote winner travel failed: " .. tostring(msgT)) end
    end)

    return true, nil
end

local function CastVote(ctx, slot, senderCtx)
    if not ctx.state.vote.active then return end
    local opt = ctx.state.vote.options[slot]
    if not opt then return end
    local voterKey = (senderCtx and #tostring(senderCtx.unique_id or "") > 0 and senderCtx.unique_id)
        or (senderCtx and senderCtx.name) or "host"
    ctx.state.vote.votes[voterKey] = slot
    ctx.Notify(string.format("%s voted for [%d] %s.", tostring(senderCtx and senderCtx.name or "Player"), slot, tostring(opt.map.name)))
end

local function ResolveMapEntry(ctx, query)
    local list = (ctx.maps_cfg and ctx.maps_cfg.maps) or {}
    if query:sub(1, 1) == "/" then
        return query, nil
    end
    local idx = tonumber(query)
    if idx and list[idx] then
        return list[idx], idx
    end
    local qLow = query:lower()
    local exact, partial = nil, nil
    for i, m in ipairs(list) do
        local mn = tostring(m.name or ""):lower()
        local mp = tostring(m.path or ""):lower()
        if mn == qLow then exact = i; break
        elseif not partial and (mn:find(qLow, 1, true) or mp:find(qLow, 1, true)) then partial = i end
    end
    local chosen = exact or partial
    if chosen then return list[chosen], chosen end
    return nil, nil
end

function Maps.Register(ctx)
    local Core = ctx.Core

    ctx.RegisterCommand("map", function(args, senderCtx)
        local list = (ctx.maps_cfg and ctx.maps_cfg.maps) or {}
        if #args < 1 then
            local a = GetMapsInCategory(ctx, "arena")
            local s = GetMapsInCategory(ctx, "simulation")
            local o = GetMapsInCategory(ctx, "onslaught")
            local curCat = DetectCurrentCategory(ctx)
            ctx.Notify(string.format("Maps: arena(%d), simulation(%d), onslaught(%d) [current=%s]. Use !map <arena|sim|onslaught|name>",
                #a, #s, #o, tostring(curCat)))
            ctx.Log("Usage: !map <name|index|arena|simulation|onslaught|/Map/Path>")
            for i, m in ipairs(list) do
                ctx.Log(string.format("  [%d] [%s] %s -> %s", i, GetEntryCategory(m), tostring(m.name), tostring(m.path)))
            end
            return
        end

        -- Check for optional trailing `start` flag (e.g. `!map core start` in Custom Lobby)
        local autoStart = false
        local cleanArgs = {}
        for i = 1, #args do cleanArgs[i] = args[i] end
        if #cleanArgs >= 2 and cleanArgs[#cleanArgs]:lower() == "start" then
            autoStart = true
            table.remove(cleanArgs)
        end

        local q = Core.Trim(table.concat(cleanArgs, " "))

        -- Category listing: `!map arena`, `!map simulation`, `!map onslaught` (public read-only!)
        local catFilter = NormalizeCategory(q)
        if catFilter then
            local pool = GetMapsInCategory(ctx, catFilter)
            local names = {}
            for _, item in ipairs(pool) do
                names[#names + 1] = tostring(item.map.name)
                ctx.Log(string.format("  [%d] [%s] %s -> %s", item.index, catFilter, tostring(item.map.name), tostring(item.map.path)))
            end
            ctx.Notify(string.format("%s maps (%d): %s", catFilter:upper(), #pool, table.concat(names, ", ")))
            return
        end

        -- Changing the map requires whitelist (or host_only if overridden via config.command_permissions.map)
        local travelTier = ctx.GetRequiredTier("map", "whitelist")
        if travelTier == "public" then travelTier = "whitelist" end
        if not ctx.HasTierPermission(senderCtx, travelTier) then
            local who = tostring(senderCtx and senderCtx.name or "?")
            ctx.Notify(string.format("%s: No permission to change map (Host / Whitelist only).", who))
            return
        end

        local entry, idx = ResolveMapEntry(ctx, q)
        if entry then
            local ok, msg = Maps.TravelToEntry(ctx, entry, idx, nil, autoStart)
            if not ok then ctx.Notify("Map change failed: " .. tostring(msg)) end
            return
        end

        ctx.Notify("Map '" .. q .. "' not found. Type !map arena | !map simulation | !map onslaught.")
    end, { perm = "public", context = "both", desc = "List maps (whitelist to change)" })

    ctx.RegisterCommand("mapdirect", function(args)
        if #args < 1 then ctx.Notify("Usage: !mapdirect <name|index|/Map/Path>"); return end
        local q = Core.Trim(table.concat(args, " "))
        local entry, idx = ResolveMapEntry(ctx, q)
        if not entry then
            ctx.Notify("Map '" .. q .. "' not found.")
            return
        end
        local ok, msg = Maps.DirectTravel(ctx, entry, idx, nil)
        if not ok then ctx.Notify("mapdirect failed: " .. tostring(msg)) end
    end, { perm = "whitelist", context = "match", desc = "Direct zero-lobby map travel (ClientTravel + OpenLevel)" })

    ctx.RegisterCommand("mapsolo", function(args)
        if #args < 1 then ctx.Notify("Usage: !mapsolo <name|index|/Map/Path>"); return end
        local q = Core.Trim(table.concat(args, " "))
        local entry, idx = ResolveMapEntry(ctx, q)
        if not entry then
            ctx.Notify("Map '" .. q .. "' not found.")
            return
        end
        local ok, msg = Maps.DirectTravel(ctx, entry, idx, nil)
        if not ok then ctx.Notify("mapsolo failed: " .. tostring(msg)) end
    end, { perm = "whitelist", context = "match", hidden = true, alias_of = "mapdirect" })

    ctx.RegisterCommand("autoplaylist", function(args)
        local sub = args[1] and Core.Trim(args[1]):lower() or "status"
        if sub == "on" or sub == "enable" then
            ctx.maps_cfg.auto_playlist = true
            ctx.maps_cfg.auto_playlist_vote = false
            ctx.SaveMapsConfig()
            ctx.Notify("Auto-Playlist ENABLED (auto-rotates map & starts next match after each match).")
        elseif sub == "vote" then
            ctx.maps_cfg.auto_playlist = true
            ctx.maps_cfg.auto_playlist_vote = true
            ctx.SaveMapsConfig()
            ctx.Notify("Auto-Playlist VOTE MODE ENABLED (starts map vote & auto-launches winner after each match).")
        elseif sub == "off" or sub == "disable" then
            ctx.maps_cfg.auto_playlist = false
            ctx.SaveMapsConfig()
            ctx.Notify("Auto-Playlist DISABLED.")
        elseif sub == "direct" or sub == "lobby" then
            ctx.maps_cfg.travel_mode = sub
            ctx.SaveMapsConfig()
            ctx.Notify("Map travel mode set to '" .. sub .. "' (saved to maps.json).")
        else
            ctx.Notify(string.format("Auto-Playlist: %s (vote=%s) | TravelMode=%s. Usage: !autoplaylist <on|vote|off|direct|lobby>",
                tostring(ctx.maps_cfg.auto_playlist == true),
                tostring(ctx.maps_cfg.auto_playlist_vote == true),
                tostring(ctx.maps_cfg.travel_mode or "lobby")))
        end
    end, { perm = "host_only", context = "both", desc = "Configure Auto-Server playlist & travel mode" })

    ctx.RegisterCommand("nextmap", function(args)
        local forcedCat = (args and args[1]) and NormalizeCategory(args[1]) or nil
        local ok, msg = Maps.AdvancePlaylist(ctx, 1, forcedCat)
        if not ok then ctx.Notify("nextmap failed: " .. tostring(msg)) end
    end, { perm = "whitelist", context = "both", desc = "Switch to next map in playlist" })

    ctx.RegisterCommand("start", function()
        local ok, msg = Maps.StartLobbyMatch(ctx)
        ctx.Notify(msg or (ok and "Starting match..." or "Failed to start match."))
    end, { perm = "whitelist", context = "lobby", desc = "Start the Custom Lobby match" })

    ctx.RegisterCommand("restart", function()
        if not ctx.Engine:IsListenServerHost(true) then
            ctx.Notify("restart failed: Only the host can restart the match.")
            return
        end
        local gm = ctx.Engine:GetGameMode(true)
        if Core.IsValidObj(gm) then
            if Core.SafeCall(gm, "RestartGame") or Core.SafeCall(gm, "ResetLevel") then
                ctx.Notify("Match restarted!")
                return
            end
        end
        ctx.Notify("restart failed: GameMode did not support RestartGame.")
    end, { perm = "whitelist", context = "match", desc = "Restart current match" })

    ctx.RegisterCommand("endmatch", function()
        if not ctx.Engine:IsListenServerHost(true) then
            ctx.Notify("endmatch failed: Only the listen-server host can end the match.")
            return
        end
        local ok, msg = Maps.AdvancePlaylist(ctx, 1, nil)
        if not ok then
            local okEnd, howEnd = Maps.EndCurrentMatchCleanly(ctx)
            ctx.Notify(okEnd and ("Match ending (" .. tostring(howEnd) .. ").") or ("endmatch failed: " .. tostring(howEnd)))
        end
    end, { perm = "host_only", context = "match", desc = "End match and rotate to next map via Lobby" })

    ctx.RegisterCommand("vote", function(args)
        local forcedCat = (args and args[1]) and NormalizeCategory(args[1]) or nil
        local ok, err = Maps.StartVote(ctx, forcedCat)
        if not ok then ctx.Notify("Vote failed: " .. tostring(err)) end
    end, { perm = "whitelist", context = "both", desc = "Start a map vote" })

    ctx.RegisterCommand("1", function(_, senderCtx) CastVote(ctx, 1, senderCtx) end, { perm = "public", context = "both", hidden = true })
    ctx.RegisterCommand("2", function(_, senderCtx) CastVote(ctx, 2, senderCtx) end, { perm = "public", context = "both", hidden = true })
    ctx.RegisterCommand("3", function(_, senderCtx) CastVote(ctx, 3, senderCtx) end, { perm = "public", context = "both", hidden = true })
end

return Maps
