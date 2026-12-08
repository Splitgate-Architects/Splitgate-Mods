-- ============================================================================
-- LobbyHost Module 1: maps.lua
-- Official Maps + Gamemodes + MapLoader Custom Maps + Playlists + Voting +
-- RTV + Nominate + Lobby-Fast-Bounce + Match-Flow
--
-- Commands:
--   /map, /gamemode (/gm), /playlist (/pl), /nextmap, /skipmap,
--   /votemap, /vote, /1, /2, /3, /4, /rtv (/rockthevote),
--   /nominate (/nom), /start, /restart, /endmatch
-- ============================================================================

local Maps = {
    _v2 = true,
}

local DEFAULT_PLAYLISTS_CFG = {
    version = 3,
    active_playlist = "arena_all",
    auto_mode = "off",
    playlist_cursors = {
        arena_all = 0,
        simulation = 0,
        onslaught = 0,
        custom = 0,
        mixed = 0,
    },
    playlists = {
        arena_all = {
            label = "Arena All",
            description = "All official Arena maps",
            default_mode = "",
            include_categories = { "arena" },
            include_custom = false,
            entries = {},
        },
        simulation = {
            label = "Simulation",
            description = "All official Simulation maps",
            default_mode = "",
            include_categories = { "simulation" },
            include_custom = false,
            entries = {},
        },
        onslaught = {
            label = "Onslaught",
            description = "All official 24-player Multi-Team maps",
            default_mode = "",
            include_categories = { "onslaught" },
            include_custom = false,
            entries = {},
        },
        custom = {
            label = "Community Custom Maps",
            description = "Installed MapLoader custom Lab maps",
            default_mode = "",
            include_categories = {},
            include_custom = true,
            entries = {},
        },
        mixed = {
            label = "Arena + Community Mix",
            description = "Official Arena maps + installed MapLoader custom maps",
            default_mode = "",
            include_categories = { "arena" },
            include_custom = true,
            entries = {},
        },
    },
    maps = {},
}

local CATEGORY_ALIASES = {
    arena = "arena",
    a = "arena",
    simulation = "simulation",
    sim = "simulation",
    onslaught = "onslaught",
    multiteam = "onslaught",
    ["multi-team"] = "onslaught",
    mt = "onslaught",
    big = "onslaught",
    custom = "custom",
    community = "custom",
    ugc = "custom",
    lab = "custom",
}

local GAME_MODE_ALIASES = {
    tdm = "Team Deathmatch",
    dm = "Team Deathmatch",
    deathmatch = "Team Deathmatch",
    ffa = "Free For All",
    freeforall = "Free For All",
    ctf = "Capture The Flag",
    flag = "Capture The Flag",
    koth = "King of the Hill",
    hill = "King of the Hill",
    dom = "Domination",
    domination = "Domination",
    swat = "SWAT",
    shotty = "Shotty Snipers",
    shottysnipers = "Shotty Snipers",
    snipers = "Shotty Snipers",
    fiesta = "Fiesta",
    instagib = "Instagib",
    insta = "Instagib",
    hotzone = "Hotzone",
    hz = "Hotzone",
    firecracker = "Firecracker",
    fc = "Firecracker",
    takedown = "Takedown",
    td = "Takedown",
    splitball = "Splitball",
    sb = "Splitball",
    odd = "Splitball",
    oddball = "Splitball",
    gungame = "Gun Game",
    gg = "Gun Game",
    infection = "Infection",
    zombies = "Infection",
}

local TransientCache = {
    global_sub = nil,
    official_map_vms = {},
    custom_map_vms = {},
    mode_vms = {},
    timer_base_class = nil,
    round_timer_class = nil,
    apply_job_id = 0,
    apply_in_flight = false,
}

local CustomCatalogCache = {
    loaded_at = -100,
    maps = {},
}

local AutoReturnSchedule = {
    pending_at = 0,
    triggered = false,
}

local FastSkipState = {
    active = false,
    started_at = 0,
    postgame_seen_at = 0,
    last_step_at = 0,
    steps = 0,
    flow_step_tried = false,
    proxy_shortened = false,
    fallback_host_return_tried = false,
}

local function ResetFastSkipState()
    FastSkipState.active = false
    FastSkipState.started_at = 0
    FastSkipState.postgame_seen_at = 0
    FastSkipState.last_step_at = 0
    FastSkipState.steps = 0
    FastSkipState.flow_step_tried = false
    FastSkipState.proxy_shortened = false
    FastSkipState.fallback_host_return_tried = false
end

local function NormalizeCategory(raw)
    if type(raw) ~= "string" then return nil end
    return CATEGORY_ALIASES[raw:lower():match("^%s*(.-)%s*$")]
end

local function InferCategoryFromEntry(entry)
    if type(entry) == "table" then
        if entry.is_custom or entry.type == "custom" or (type(entry.file_id) == "string" and #entry.file_id > 0) then
            return "custom"
        end
        local c = NormalizeCategory(entry.category)
        if c then return c end
    end
    local low = tostring((type(entry) == "table" and entry.path) or entry or ""):lower()
    if low:find("/map_simulation/", 1, true) or low:find("simulation", 1, true) then
        return "simulation"
    end
    if low:find("multiteam_", 1, true) or low:find("onslaught", 1, true) then
        return "onslaught"
    end
    return "arena"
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

local function IsCustomMapEntry(entry)
    return type(entry) == "table" and (entry.is_custom == true or entry.type == "custom" or (type(entry.file_id) == "string" and #entry.file_id > 0))
end

local function GetMapKey(entry)
    if type(entry) ~= "table" then return tostring(entry or ""):lower() end
    if IsCustomMapEntry(entry) then
        return "ugc:" .. tostring(entry.file_id or ""):lower()
    end
    if type(entry.map_data) == "string" and #entry.map_data > 0 then
        return "off:" .. entry.map_data:lower()
    end
    return "path:" .. tostring(entry.path or entry.name or ""):lower()
end

--------------------------------------------------------------------------------
-- 1. Cache & GC Hygiene
--------------------------------------------------------------------------------

function Maps.ClearCaches()
    TransientCache.global_sub = nil
    TransientCache.official_map_vms = {}
    TransientCache.custom_map_vms = {}
    TransientCache.mode_vms = {}
    TransientCache.apply_in_flight = false
    TransientCache.apply_job_id = (TransientCache.apply_job_id or 0) + 1
end

function Maps.OnTransition(ctx, prevCtx, newCtx, prevKey, newKey)
    Maps.ClearCaches("transition:" .. tostring(prevCtx) .. "->" .. tostring(newCtx))
    ctx.Core.RunLuaGC(false)

    AutoReturnSchedule.pending_at = 0
    AutoReturnSchedule.triggered = false
    ResetFastSkipState()

    -- Reset per-match RTV state on entering a new match or leaving to menu
    if newCtx == "match" or newCtx == "none" then
        ctx.state.rtv_voters = {}
    end

    if newCtx == "lobby" then
        ctx.state.lobby_returned_at = os.clock()
    end

    -- Cancel an active in-match vote cleanly if the session drops back to Main Menu
    if ctx.state.vote and ctx.state.vote.active and newCtx == "none" then
        Maps.CancelVote(ctx, "Session returned to Main Menu.")
    end
end

--------------------------------------------------------------------------------
-- 2. Playlists & MapLoader Custom Maps Catalog
--------------------------------------------------------------------------------

function Maps.LoadPlaylists(ctx)
    local Core = ctx.Core
    local path = ctx.mod_dir .. "playlists.json"
    local cfg = Core.LoadJsonConfig(path, DEFAULT_PLAYLISTS_CFG, ctx.Log)
    cfg.playlists = cfg.playlists or {}
    cfg.playlist_cursors = cfg.playlist_cursors or {}
    cfg.maps = cfg.maps or {}
    ctx.playlists_cfg = cfg
    return cfg
end

function Maps.SavePlaylists(ctx)
    local cfg = ctx.playlists_cfg or {}
    local cleanMaps = {}
    for _, m in ipairs(cfg.maps or {}) do
        if type(m) == "table" then
            local copy = {}
            for _, k in ipairs({ "name", "category", "type", "path", "options", "map_data", "max_players" }) do
                if m[k] ~= nil then copy[k] = m[k] end
            end
            cleanMaps[#cleanMaps + 1] = copy
        end
    end
    local cleanCursors = {}
    for k, v in pairs(cfg.playlist_cursors or {}) do
        if type(v) == "number" then cleanCursors[tostring(k)] = math.floor(v) end
    end
    local payload = {
        version = cfg.version or 3,
        active_playlist = tostring(cfg.active_playlist or "arena_all"),
        auto_mode = tostring(cfg.auto_mode or "off"),
        playlist_cursors = cleanCursors,
        playlists = cfg.playlists or DEFAULT_PLAYLISTS_CFG.playlists,
        maps = cleanMaps,
    }
    local ok, err = ctx.Core.WriteJsonFile(ctx.mod_dir .. "playlists.json", payload)
    if not ok then
        ctx.Log("ERROR saving playlists.json: " .. tostring(err))
    end
end

function Maps.LoadCustomMaps(ctx, force)
    local mapsCfg = (ctx.config and ctx.config.maps) or {}
    if mapsCfg.include_maploader_custom_maps == false then
        return {}
    end

    local now = os.clock()
    if not force and (now - CustomCatalogCache.loaded_at) < 2.0 then
        return CustomCatalogCache.maps
    end
    CustomCatalogCache.loaded_at = now

    local statusPath = tostring(ctx.mods_root or "SplitgateMods") .. "/MapLoader/_runtime/status.json"
    if not ctx.Core.FileExists(statusPath) then
        CustomCatalogCache.maps = {}
        return {}
    end

    local st, _ = ctx.Core.ReadJsonFile(statusPath)
    if type(st) ~= "table" or type(st.maps) ~= "table" then
        CustomCatalogCache.maps = {}
        return {}
    end

    local out = {}
    for _, m in ipairs(st.maps) do
        if type(m) == "table" then
            local name = ctx.Core.Trim(tostring(m.name or ""))
            local fid = ctx.Core.Trim(tostring(m.file_id or ""))
            if #name > 0 and #fid > 0 then
                out[#out + 1] = {
                    name = name,
                    author = ctx.Core.Trim(tostring(m.author or "")),
                    file_id = fid,
                    rel = tostring(m.rel or ""),
                    size = tonumber(m.size) or 0,
                    category = "custom",
                    type = "custom",
                    is_custom = true,
                }
            end
        end
    end
    CustomCatalogCache.maps = out
    return out
end

local function GetAllCombinedMaps(ctx, forceCustomReload)
    local official = (ctx.playlists_cfg and ctx.playlists_cfg.maps) or {}
    local custom = Maps.LoadCustomMaps(ctx, forceCustomReload)
    local all = {}
    for i, m in ipairs(official) do
        if type(m) == "table" then
            all[#all + 1] = { index = i, map = m, is_custom = false }
        end
    end
    for _, cm in ipairs(custom) do
        all[#all + 1] = { index = #all + 1, map = cm, is_custom = true }
    end
    return all, official, custom
end

local function FindMapByQuery(ctx, query)
    local Core = ctx.Core
    local q = Core.Trim(tostring(query or ""))
    if #q == 0 then return nil end

    local all = GetAllCombinedMaps(ctx, false)
    local idx = tonumber(q)
    if idx and all[idx] then
        return all[idx].map, all[idx].index
    end

    local qLow = q:lower()
    local exact, prefix, partial = nil, nil, nil
    for _, item in ipairs(all) do
        local m = item.map
        local mn = tostring(m.name or ""):lower()
        local md = tostring(m.map_data or ""):lower()
        local fid = tostring(m.file_id or ""):lower()
        local mp = tostring(m.path or ""):lower()
        if mn == qLow or (#fid > 0 and fid == qLow) or (#md > 0 and md == qLow) then
            exact = item
            break
        elseif not prefix and (mn:sub(1, #qLow) == qLow) then
            prefix = item
        elseif not partial and (mn:find(qLow, 1, true) or (#fid > 0 and fid:find(qLow, 1, true)) or (#mp > 0 and mp:find(qLow, 1, true))) then
            partial = item
        end
    end
    local picked = exact or prefix or partial
    if picked then
        return picked.map, picked.index
    end
    return nil, nil
end

local function ResolvePlaylistKey(ctx, rawName)
    local playlists = (ctx.playlists_cfg and ctx.playlists_cfg.playlists) or {}
    local q = ctx.Core.Trim(tostring(rawName or "")):lower()
    if #q == 0 then return nil end
    if playlists[q] then return q end
    for k, pl in pairs(playlists) do
        if k:lower() == q or tostring(pl.label or ""):lower() == q then
            return k
        end
    end
    for k, pl in pairs(playlists) do
        if k:lower():find(q, 1, true) or tostring(pl.label or ""):lower():find(q, 1, true) then
            return k
        end
    end
    return nil
end

function Maps.ResolvePlaylistEntries(ctx, playlistName)
    local cfg = ctx.playlists_cfg or {}
    local playlists = cfg.playlists or {}
    local key = ResolvePlaylistKey(ctx, playlistName) or cfg.active_playlist or "arena_all"
    local pl = playlists[key]
    if type(pl) ~= "table" then
        return {}, key, nil
    end

    local _, official, custom = GetAllCombinedMaps(ctx, false)
    local resolved = {}
    local seenKeys = {}
    local defaultMode = ctx.Core.Trim(tostring(pl.default_mode or ""))

    local function AddItem(mapEntry, modeOverride)
        if type(mapEntry) ~= "table" then return end
        local mk = GetMapKey(mapEntry)
        if seenKeys[mk] then return end
        seenKeys[mk] = true
        local mode = ctx.Core.Trim(tostring(modeOverride or ""))
        if #mode == 0 then mode = defaultMode end
        resolved[#resolved + 1] = {
            map = mapEntry,
            mode = (#mode > 0) and mode or nil,
        }
    end

    -- 1) Explicit entries
    if type(pl.entries) == "table" then
        for _, ent in ipairs(pl.entries) do
            if type(ent) == "string" then
                local m = FindMapByQuery(ctx, ent)
                if m then AddItem(m, nil) end
            elseif type(ent) == "table" then
                local q = ent.file_id or ent.map or ent.name or ""
                local m = FindMapByQuery(ctx, q)
                if m then AddItem(m, ent.mode) end
            end
        end
    end

    -- 2) Category includes (official maps)
    if type(pl.include_categories) == "table" and #pl.include_categories > 0 then
        local catSet = {}
        for _, c in ipairs(pl.include_categories) do
            local nc = NormalizeCategory(c)
            if nc then catSet[nc] = true end
        end
        for _, m in ipairs(official) do
            if catSet[InferCategoryFromEntry(m)] then
                AddItem(m, nil)
            end
        end
    end

    -- 3) Custom MapLoader maps
    if pl.include_custom == true then
        for _, cm in ipairs(custom) do
            AddItem(cm, nil)
        end
    end

    return resolved, key, pl
end

--------------------------------------------------------------------------------
-- 3. Engine GlobalDataSubsystem, Gamemodes, Official & Custom Map VMs
--------------------------------------------------------------------------------

local CachedSubLib = nil
local CachedGlobalDataClass = nil

local function GetGlobalDataSubsystem(Core)
    if Core.IsValidObj(TransientCache.global_sub) then
        return TransientCache.global_sub
    end

    local lp = Core.GetLocalPlayer(false)
    local pc = Core.GetLocalPlayerController(false)
    local ctxObj = Core.IsValidObj(pc) and pc or lp

    if Core.IsValidObj(ctxObj) then
        if not Core.IsValidObj(CachedSubLib) then
            local okL, lib = pcall(StaticFindObject, "/Script/Engine.Default__SubsystemBlueprintLibrary")
            if okL and Core.IsValidObj(lib) then CachedSubLib = lib end
        end
        if not Core.IsValidObj(CachedGlobalDataClass) then
            local okC, cls = pcall(StaticFindObject, "/Script/PortalWarsUI.PortalWarsUIGlobalDataSubsystem")
            if okC and Core.IsValidObj(cls) then CachedGlobalDataClass = cls end
        end
        if Core.IsValidObj(CachedSubLib) and Core.IsValidObj(CachedGlobalDataClass) then
            local okG, sub = Core.SafeCall(CachedSubLib, "GetGameInstanceSubsystem", ctxObj, CachedGlobalDataClass)
            if not (okG and Core.IsValidObj(sub)) then
                okG, sub = Core.SafeCall(CachedSubLib, "GetEngineSubsystem", CachedGlobalDataClass)
            end
            if okG and Core.IsValidObj(sub) and not Core.IsCDO(sub) then
                TransientCache.global_sub = sub
                return sub
            end
        end
    end

    local sub = Core.FindFirstNonDefaultOf("PortalWarsUIGlobalDataSubsystem")
    if Core.IsValidObj(sub) then
        TransientCache.global_sub = sub
        return sub
    end
    return nil
end

local function IsBattleRoyaleName(nameStr)
    local low = tostring(nameStr or ""):lower()
    return low:find("battle royale", 1, true) ~= nil or low:find("battleroyale", 1, true) ~= nil
end

local function ScoreGameModeVariant(assetName)
    local low = tostring(assetName or ""):lower()
    local penalty = #low
    if low:find("1round", 1, true) or low:find("test", 1, true) or low:find("custom", 1, true) then
        penalty = penalty + 200
    end
    if low:find("ranked", 1, true) or low:find("comp", 1, true) then
        penalty = penalty + 100
    end
    return penalty
end

function Maps.ListOfficialGameModes(ctx)
    local Core = ctx.Core
    local gSub = GetGlobalDataSubsystem(Core)
    if not Core.IsValidObj(gSub) then return {} end

    local arr = Core.SafeGet(gSub, "GameModeViewModels")
    if not arr then return {} end

    local byLabel = {}
    for _, vm in ipairs(Core.SnapshotTArray(arr)) do
        if Core.IsValidObj(vm) and not Core.IsCDO(vm) then
            local name = Core.Trim(Core.ToLuaString(Core.SafeGet(vm, "ModeName")))
            local extName = Core.Trim(Core.ToLuaString(Core.SafeGet(vm, "ExtendedModeName")))
            local aid = Core.SafeGet(vm, "GameVariantAssetId")
            local assetName = aid and Core.Trim(Core.ToLuaString(Core.SafeGet(aid, "PrimaryAssetName"))) or ""
            local canSel = Core.SafeGet(vm, "bCanBeSelectedByPlayer")
            local locked = Core.SafeGet(vm, "bSelectionLocked")

            local label = (#name > 0) and name or ((#extName > 0) and extName or assetName)
            if #label > 0 and canSel ~= false and locked ~= true
                and not IsBattleRoyaleName(label) and not IsBattleRoyaleName(extName) and not IsBattleRoyaleName(assetName)
            then
                local key = label:lower()
                local score = ScoreGameModeVariant(assetName)
                local existing = byLabel[key]
                if not existing or score < existing.score then
                    byLabel[key] = {
                        vm = vm,
                        name = label,
                        extended_name = extName,
                        asset_name = assetName,
                        score = score,
                    }
                end
            end
        end
    end

    local out = {}
    for _, item in pairs(byLabel) do
        out[#out + 1] = item
    end
    table.sort(out, function(a, b) return a.name:lower() < b.name:lower() end)
    return out
end

local function FindMatchingGameModeVM(ctx, query)
    local Core = ctx.Core
    local raw = Core.Trim(tostring(query or ""))
    if #raw == 0 then return nil, nil end

    local low = raw:lower()
    local expanded = GAME_MODE_ALIASES[low:gsub("[%s_%-]", "")] or GAME_MODE_ALIASES[low] or raw
    local expLow = expanded:lower()

    local cached = TransientCache.mode_vms[expLow]
    if Core.IsValidObj(cached) then
        local cn = Core.Trim(Core.ToLuaString(Core.SafeGet(cached, "ModeName")))
        return cached, (#cn > 0 and cn or expanded)
    end

    local modes = Maps.ListOfficialGameModes(ctx)
    local exact, prefix, partial = nil, nil, nil
    for _, item in ipairs(modes) do
        local n = item.name:lower()
        local en = item.extended_name:lower()
        local an = item.asset_name:lower()
        local cleanAn = an:gsub("^gamevariant_", ""):gsub("^variant_", "")
        if n == expLow or en == expLow or an == expLow or cleanAn == expLow
            or n == low or en == low or cleanAn == low
        then
            exact = item
            break
        elseif not prefix and (n:sub(1, #expLow) == expLow or en:sub(1, #expLow) == expLow or n:sub(1, #low) == low) then
            prefix = item
        elseif not partial and (n:find(expLow, 1, true) or en:find(expLow, 1, true) or an:find(expLow, 1, true)
            or n:find(low, 1, true) or en:find(low, 1, true) or an:find(low, 1, true))
        then
            partial = item
        end
    end

    local picked = exact or prefix or partial
    if picked and Core.IsValidObj(picked.vm) then
        TransientCache.mode_vms[expLow] = picked.vm
        return picked.vm, picked.name
    end
    return nil, nil
end

local function FindOfficialMapInfoVM(Core, entry)
    local mapDataName = DeriveMapDataName(Core, entry):lower()
    local mapPath = (type(entry) == "table") and tostring(entry.path or ""):lower() or ""
    local mapName = (type(entry) == "table") and tostring(entry.name or ""):lower() or tostring(entry or ""):lower()
    if #mapDataName == 0 and #mapPath == 0 and #mapName == 0 then return nil end

    local cacheKey = (#mapDataName > 0) and mapDataName or mapName
    local cached = TransientCache.official_map_vms[cacheKey]
    if Core.IsValidObj(cached) then
        return cached
    end

    local mapFolderToken = mapPath:match("^/map_([^/]+)") or ""
    local shortDataToken = mapDataName:gsub("^mapdata_", ""):gsub("^multiteam_", "")

    local function ScoreVM(vm)
        if not Core.IsValidObj(vm) or Core.IsCDO(vm) then return 0 end
        local ugc = Core.Trim(Core.ToLuaString(Core.SafeGet(vm, "UgcId")))
        if #ugc > 0 then return 0 end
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

    -- 1) Primary: GlobalDataSubsystem.GameMapViewModels
    local gSub = GetGlobalDataSubsystem(Core)
    if Core.IsValidObj(gSub) then
        local gmVMs = Core.SafeGet(gSub, "GameMapViewModels")
        if gmVMs then
            ConsiderList(Core.SnapshotTArray(gmVMs))
        end
    end

    -- 2) Secondary fallback: PortalWarsUIGameMapInfoViewModel instances
    if bestScore < 90 then
        local okAll, allInfos = pcall(FindAllOf, "PortalWarsUIGameMapInfoViewModel")
        if okAll and type(allInfos) == "table" then
            ConsiderList(allInfos)
        end
    end

    if Core.IsValidObj(bestVM) then
        TransientCache.official_map_vms[cacheKey] = bestVM
    end
    return bestVM
end

local function FindLiveMapBrowserSceneAndVM(Core)
    local pc = Core.GetLocalPlayerController(false)
    if Core.IsValidObj(pc) then
        local hud = Core.SafeGet(pc, "MyHUD")
        local sm = Core.IsValidObj(hud) and Core.SafeGet(hud, "SceneManager") or nil
        local root = Core.IsValidObj(sm) and Core.SafeGet(sm, "SceneRoot") or nil
        if Core.IsValidObj(root) then
            local seen = {}
            local foundScene = nil
            local function Visit(scene, depth)
                if foundScene or depth > 4 or not Core.IsValidObj(scene) or Core.IsTemplateWidget(scene) then return end
                local k = Core.GetAddressKey(scene)
                if seen[k] then return end
                seen[k] = true
                if Core.IsA(scene, "/Script/PortalWarsUI.PortalWarsUIMapBrowserScene")
                    or Core.GetObjFullName(scene):find("WBP_S_MapBrowser_C", 1, true)
                then
                    foundScene = scene
                    return
                end
                local subStack = Core.SafeGet(scene, "SceneStackWidget")
                if Core.IsValidObj(subStack) then
                    local subArr = Core.SafeGet(subStack, "SortedScenes")
                    if subArr then
                        for _, sub in ipairs(Core.SnapshotTArray(subArr)) do
                            Visit(sub, depth + 1)
                            if foundScene then return end
                        end
                    end
                end
            end
            local layers = Core.SafeGet(root, "SortedSceneLayers")
            if layers then
                for _, layer in ipairs(Core.SnapshotTArray(layers)) do
                    local stacks = Core.IsValidObj(layer) and Core.SafeGet(layer, "SortedSceneStacks") or nil
                    if stacks then
                        for _, stack in ipairs(Core.SnapshotTArray(stacks)) do
                            local scenes = Core.IsValidObj(stack) and Core.SafeGet(stack, "SortedScenes") or nil
                            if scenes then
                                for _, sc in ipairs(Core.SnapshotTArray(scenes)) do
                                    Visit(sc, 0)
                                    if foundScene then break end
                                end
                            end
                            if foundScene then break end
                        end
                    end
                    if foundScene then break end
                end
            end
            if Core.IsValidObj(foundScene) then
                local dc = Core.SafeGet(foundScene, "DataContext")
                if Core.IsValidObj(dc) then return foundScene, dc end
                local okD, dc2 = Core.SafeCall(foundScene, "GetDataContext")
                if okD and Core.IsValidObj(dc2) then return foundScene, dc2 end
                return foundScene, nil
            end
        end
    end

    local mbScene = Core.FindLiveWidgetOfAny({ "PortalWarsUIMapBrowserScene", "WBP_S_MapBrowser_C" })
    local mbVM = Core.IsValidObj(mbScene) and Core.SafeGet(mbScene, "DataContext") or nil
    if not Core.IsValidObj(mbVM) then
        mbVM = Core.FindFirstNonDefaultOf("PortalWarsUIMapBrowserViewModel")
    end
    return mbScene, mbVM
end

local function FindLoadedCustomMapInfoVM(Core, fileId)
    local fidLow = Core.Trim(tostring(fileId or "")):lower()
    if #fidLow == 0 then return nil end

    local cached = TransientCache.custom_map_vms[fidLow]
    if Core.IsValidObj(cached) then
        local cu = Core.Trim(Core.ToLuaString(Core.SafeGet(cached, "UgcId"))):lower()
        if cu == fidLow then
            return cached
        end
        TransientCache.custom_map_vms[fidLow] = nil
    end

    local function CheckList(items)
        if not items then return nil end
        for _, vm in ipairs(items) do
            if Core.IsValidObj(vm) and not Core.IsCDO(vm) then
                local ugc = Core.Trim(Core.ToLuaString(Core.SafeGet(vm, "UgcId"))):lower()
                if ugc == fidLow then
                    TransientCache.custom_map_vms[fidLow] = vm
                    return vm
                end
            end
        end
        return nil
    end

    -- 1) Check MapBrowserViewModel.UGCCommunityProvider
    local _, mbVM = FindLiveMapBrowserSceneAndVM(Core)
    if Core.IsValidObj(mbVM) then
        local commProv = Core.SafeGet(mbVM, "UGCCommunityProvider") or Core.SafeGet(mbVM, "SelectedProvider")
        if Core.IsValidObj(commProv) then
            local curEntries = Core.SafeGet(commProv, "CurrentPageEntries")
            local hit = curEntries and CheckList(Core.SnapshotTArray(curEntries)) or nil
            if hit then return hit end

            local allPages = Core.SafeGet(commProv, "AllPageEntries")
            if allPages then
                for _, page in ipairs(Core.SnapshotTArray(allPages)) do
                    local entries = page and (Core.SafeGet(page, "Entries") or Core.SafeGet(page, "PageEntries")) or nil
                    local hitP = entries and CheckList(Core.SnapshotTArray(entries)) or nil
                    if hitP then return hitP end
                end
            end
        end
    end

    -- 2) Fallback across loaded PortalWarsUIGameMapInfoViewModel instances
    local okAll, allInfos = pcall(FindAllOf, "PortalWarsUIGameMapInfoViewModel")
    if okAll and type(allInfos) == "table" then
        local hit = CheckList(allInfos)
        if hit then return hit end
    end

    return nil
end

local function CloseAnyOpenMapBrowser(Core)
    local mbScene = FindLiveMapBrowserSceneAndVM(Core)
    if Core.IsValidObj(mbScene) then
        Core.SafeCall(mbScene, "CloseScene")
    end
end

local function FindLiveLobbyPlayButton(Core, logFn)
    local lw = Core.FindLiveLobbyWidgets(logFn)
    if lw and Core.IsValidObj(lw.play_button) then
        return lw.play_button
    end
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
    local lw = Core.FindLiveLobbyWidgets(logFn)
    if lw and Core.IsValidObj(lw.setup_scene) then
        return lw.setup_scene
    end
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
        for _, vm in ipairs(vms) do
            if Core.IsValidObj(vm) and not Core.IsCDO(vm) then
                local cfg = Core.SafeGet(vm, "GameLobbyConfig")
                if Core.IsValidObj(cfg) then
                    return vm
                end
            end
        end
    end
    return nil
end

local function SwitchMapBrowserToUGCCommunity(Core, mbVM, filterName)
    if not Core.IsValidObj(mbVM) then return false end
    -- EPortalWarsUIMapBrowserProviderType::UGCCommunity == 3
    local _ = Core.SafeCall(mbVM, "SwitchToUGCCommunityProvider")
        or Core.SafeCall(mbVM, "SwitchToCommunityProvider")
        or Core.SafeCall(mbVM, "SwitchToProvider", 3)
        or Core.SafeCall(mbVM, "SetSelectedProviderType", 3)
        or Core.SafeCall(mbVM, "SelectProvider", 3)

    Core.SafeSet(mbVM, "SelectedProviderType", 3)
    local commProv = Core.SafeGet(mbVM, "UGCCommunityProvider")
    if Core.IsValidObj(commProv) then
        Core.SafeSet(mbVM, "SelectedProvider", commProv)
    end
    Core.SafeCall(mbVM, "K2_BroadcastFieldValueChanged", FName("SelectedProviderType"))
    Core.SafeCall(mbVM, "K2_BroadcastFieldValueChanged", FName("SelectedProvider"))

    if type(filterName) == "string" and #filterName > 0 then
        Core.SafeCall(mbVM, "SetFilterString", filterName)
    end
    return true
end

--------------------------------------------------------------------------------
-- 4. Unified SetupScene Commit (Official Map + Custom Map + Gamemode)
--------------------------------------------------------------------------------

function Maps.ApplyLobbySelection(ctx, mapEntry, modeQuery, onDone)
    local Core = ctx.Core
    if ctx.Engine:GetHostContext(false) ~= "lobby" then
        if onDone then onDone(false, "Not in Custom Lobby.") end
        return false, "Not in Custom Lobby."
    end

    local modeVM, modeLabel = nil, nil
    if type(modeQuery) == "string" and #Core.Trim(modeQuery) > 0 then
        modeVM, modeLabel = FindMatchingGameModeVM(ctx, modeQuery)
        if not Core.IsValidObj(modeVM) then
            local errMsg = "Gamemode '" .. tostring(modeQuery) .. "' not found."
            if onDone then onDone(false, errMsg) end
            return false, errMsg
        end
    end

    TransientCache.apply_job_id = (TransientCache.apply_job_id or 0) + 1
    local jobId = TransientCache.apply_job_id
    TransientCache.apply_in_flight = true

    local function Finish(ok, msg)
        if jobId == TransientCache.apply_job_id then
            TransientCache.apply_in_flight = false
        end
        if onDone then onDone(ok, msg) end
    end

    local function CommitToSetupScene(setupScene, mapVM)
        if jobId ~= TransientCache.apply_job_id then return end
        if not Core.IsValidObj(setupScene) then
            Finish(false, "Live SetupScene not available.")
            return
        end

        local setupVM = nil
        local okDC, dc = Core.SafeCall(setupScene, "GetDataContext")
        if okDC and Core.IsValidObj(dc) then setupVM = dc end
        if not Core.IsValidObj(setupVM) then setupVM = FindLiveSetupVM(Core) end

        local cfg = Core.IsValidObj(setupVM) and Core.SafeGet(setupVM, "GameLobbyConfig") or nil
        local gCfg = Core.IsValidObj(cfg) and Core.SafeGet(cfg, "GameConfig") or nil
        if not Core.IsValidObj(gCfg) then
            Finish(false, "SetupVM.GameLobbyConfig.GameConfig invalid.")
            return
        end

        local appliedParts = {}
        if mapEntry then
            if not Core.IsValidObj(mapVM) then
                CloseAnyOpenMapBrowser(Core)
                Core.SafeCall(setupScene, "CloseScene")
                Finish(false, "Could not resolve engine MapInfo VM for '" .. tostring(mapEntry.name or mapEntry.file_id or "?") .. "'.")
                return
            end
            if Core.SafeSet(gCfg, "GameMapInfo", mapVM) then
                Core.SafeCall(gCfg, "K2_BroadcastFieldValueChanged", FName("GameMapInfo"))
                appliedParts[#appliedParts + 1] = tostring(mapEntry.name or "Map")
            end
        end

        if Core.IsValidObj(modeVM) then
            if Core.SafeSet(gCfg, "GameModeInfo", modeVM) then
                Core.SafeCall(gCfg, "K2_BroadcastFieldValueChanged", FName("GameModeInfo"))
                appliedParts[#appliedParts + 1] = tostring(modeLabel or modeQuery)
            end
        end

        local okApply = Core.SafeCall(setupScene, "ApplyLobbyConfig")
        ctx.DebugLog(string.format("[SetupApply] parts=[%s] ApplyLobbyConfig=%s",
            table.concat(appliedParts, ", "), tostring(okApply)))

        CloseAnyOpenMapBrowser(Core)
        Core.DelayGameThread(220, function()
            if Core.IsValidObj(setupScene) then
                Core.SafeCall(setupScene, "CloseScene")
            end
            if jobId ~= TransientCache.apply_job_id then return end
            Finish(okApply == true, okApply and ("Applied " .. table.concat(appliedParts, " + ")) or "ApplyLobbyConfig failed.")
        end)
    end

    local function ProcessLiveSetupScene(setupScene)
        if jobId ~= TransientCache.apply_job_id then return end
        if not Core.IsValidObj(setupScene) then
            Finish(false, "Live SetupScene not available.")
            return
        end

        -- Mode-only change (no map change)
        if not mapEntry then
            CommitToSetupScene(setupScene, nil)
            return
        end

        -- Official Map
        if not IsCustomMapEntry(mapEntry) then
            local matched = FindOfficialMapInfoVM(Core, mapEntry)
            if Core.IsValidObj(matched) then
                CommitToSetupScene(setupScene, matched)
                return
            end
            if not Core.SafeCall(setupScene, "InitGameMapSelection") then
                Core.SafeCall(setupScene, "HandleCustomGameMapSelectionBehavior")
            end
            Core.DelayGameThread(350, function()
                if jobId ~= TransientCache.apply_job_id then return end
                local _, mbVM = FindLiveMapBrowserSceneAndVM(Core)
                if Core.IsValidObj(mbVM) then
                    Core.SafeCall(mbVM, "SwitchToBuiltinProvider")
                    if mapEntry.name then
                        Core.SafeCall(mbVM, "SetFilterString", tostring(mapEntry.name))
                    end
                end
                Core.DelayGameThread(350, function()
                    if jobId ~= TransientCache.apply_job_id then return end
                    local found = FindOfficialMapInfoVM(Core, mapEntry)
                    if Core.IsValidObj(mbVM) then Core.SafeCall(mbVM, "SetFilterString", "") end
                    CommitToSetupScene(setupScene, found)
                end)
            end)
            return
        end

        -- Custom MapLoader Map (requires real UGC VM with matching UgcId for P2P .bin streaming!)
        local cachedCustom = FindLoadedCustomMapInfoVM(Core, mapEntry.file_id)
        if Core.IsValidObj(cachedCustom) then
            CommitToSetupScene(setupScene, cachedCustom)
            return
        end

        if not Core.SafeCall(setupScene, "InitGameMapSelection") then
            Core.SafeCall(setupScene, "HandleCustomGameMapSelectionBehavior")
        end

        local function PollCustomVM(attempt)
            if jobId ~= TransientCache.apply_job_id then return end
            local found = FindLoadedCustomMapInfoVM(Core, mapEntry.file_id)
            local _, mbVM = FindLiveMapBrowserSceneAndVM(Core)
            if Core.IsValidObj(found) then
                if Core.IsValidObj(mbVM) then Core.SafeCall(mbVM, "SetFilterString", "") end
                CommitToSetupScene(setupScene, found)
                return
            end
            if attempt >= 5 then
                if Core.IsValidObj(mbVM) then Core.SafeCall(mbVM, "SetFilterString", "") end
                CommitToSetupScene(setupScene, nil)
                return
            end
            if attempt == 1 and Core.IsValidObj(mbVM) then
                SwitchMapBrowserToUGCCommunity(Core, mbVM, mapEntry.name)
            end
            Core.DelayGameThread(350, function()
                PollCustomVM(attempt + 1)
            end)
        end

        Core.DelayGameThread(350, function()
            PollCustomVM(1)
        end)
    end

    local setupScene = FindLiveSetupScene(Core, ctx.Log)
    if Core.IsValidObj(setupScene) then
        ProcessLiveSetupScene(setupScene)
        return true, "Applying selection in Custom Lobby..."
    end

    local playBtn = FindLiveLobbyPlayButton(Core, ctx.Log)
    if Core.IsValidObj(playBtn) then
        if Core.SafeCall(playBtn, "OpenLobbySetupScene") then
            Core.DelayGameThread(320, function()
                if jobId ~= TransientCache.apply_job_id then return end
                local sc = FindLiveSetupScene(Core, ctx.Log)
                ProcessLiveSetupScene(sc)
            end)
            return true, "Opening Custom Lobby Setup..."
        end
    end

    TransientCache.apply_in_flight = false
    Finish(false, "Could not open Custom Lobby Setup (make sure you are on the Custom Lobby screen).")
    return false, "Could not open Custom Lobby Setup (make sure you are on the Custom Lobby screen)."
end

--------------------------------------------------------------------------------
-- 5. Match-Flow: Lobby Start, Safe Pre-Match Timer Shortening, EndMatch
--------------------------------------------------------------------------------

function Maps.StartLobbyMatch(ctx)
    local Core = ctx.Core
    local playBtn = FindLiveLobbyPlayButton(Core, ctx.Log)
    if not Core.IsValidObj(playBtn) then
        return false, "Live Lobby Play button not found (open Custom Lobby screen)."
    end

    if Core.SafeCall(playBtn, "RequestStartGame") then
        ctx.Log("[MatchFlow] RequestStartGame() triggered on PlayButton.")
        return true, "Starting match from Custom Lobby..."
    end

    local actBtn = Core.SafeGet(playBtn, "ActionButton")
    if Core.IsValidObj(actBtn) then
        if Core.SafeCall(actBtn, "TriggerOnClicked") or Core.SafeCall(actBtn, "BP_OnClicked") then
            ctx.Log("[MatchFlow] PlayButton.ActionButton clicked.")
            return true, "Starting match from Custom Lobby..."
        end
    end
    return false, "RequestStartGame failed."
end

local function ReadExperienceBlockTag(ctx)
    local Core = ctx.Core
    local gs = ctx.Engine:GetGameState(false)
    if Core.IsValidObj(gs) then
        local expTag = Core.SafeGet(gs, "CurrentExperienceBlock")
        if expTag ~= nil then
            local tn = Core.SafeGet(expTag, "TagName")
            local s = Core.Trim(Core.ToLuaString(tn or expTag))
            if #s > 0 and s ~= "None" then return s end
        end
    end
    local gm = ctx.Engine:GetGameMode(false)
    local esm = Core.IsValidObj(gm) and Core.SafeGet(gm, "ExperienceStateMachine") or nil
    if Core.IsValidObj(esm) then
        local okT, curTag = Core.SafeCall(esm, "GetCurrentExperienceBlockTag")
        if okT and curTag ~= nil then
            local tn = Core.SafeGet(curTag, "TagName")
            local s = Core.Trim(Core.ToLuaString(tn or curTag))
            if #s > 0 and s ~= "None" then return s end
        end
    end
    return ""
end

local function IsPreMatchExperienceBlock(tagStr)
    local s = tostring(tagStr or ""):lower()
    if #s == 0 then return false end
    -- Reject active gameplay & post-match blocks unconditionally
    for _, deny in ipairs({
        "inround", "inmatch", "inprogress", "gameplay", "active",
        "postround", "postmatch", "postgame", "outro", "endofmatch", "overtime",
    }) do
        if s:find(deny, 1, true) then return false end
    end
    for _, allow in ipairs({
        "pregame", "pre_game", "prematch", "pre_match",
        "preround", "pre_round", "warmup", "countdown",
        "waitingto", "intro", "starting",
    }) do
        if s:find(allow, 1, true) then return true end
    end
    return false
end

local function GetTimerBaseClass(Core)
    if Core.IsValidObj(TransientCache.timer_base_class) then return TransientCache.timer_base_class end
    local ok, cls = pcall(StaticFindObject, "/Script/GameFramework1047.GF1047TimerComponentBase")
    if ok and Core.IsValidObj(cls) then TransientCache.timer_base_class = cls; return cls end
    return nil
end

local function GetRoundTimerClass(Core)
    if Core.IsValidObj(TransientCache.round_timer_class) then return TransientCache.round_timer_class end
    local ok, cls = pcall(StaticFindObject, "/Script/GameFramework1047.GF1047RoundTimerComponent")
    if ok and Core.IsValidObj(cls) then TransientCache.round_timer_class = cls; return cls end
    return nil
end

function Maps.ShortenPreMatchTimer(ctx)
    local Core = ctx.Core
    local gs = ctx.Engine:GetGameState(true)
    if not Core.IsValidObj(gs) then
        return false, "No active GameState."
    end

    local blockTag = ReadExperienceBlockTag(ctx)
    if not IsPreMatchExperienceBlock(blockTag) then
        return false, string.format("Not in Pre-Game/Pre-Round phase (CurrentExperienceBlock='%s').",
            #blockTag > 0 and blockTag or "unknown")
    end

    local timerCls = GetTimerBaseClass(Core)
    if not Core.IsValidObj(timerCls) then
        return false, "GF1047TimerComponentBase class not found."
    end

    local compList = {}
    local seen = {}
    local gm = ctx.Engine:GetGameMode(false)
    for _, ownerActor in ipairs({ gs, gm }) do
        if Core.IsValidObj(ownerActor) then
            local okOne, oneComp = Core.SafeCall(ownerActor, "GetComponentByClass", timerCls)
            if okOne and Core.IsValidObj(oneComp) and not Core.IsCDO(oneComp) then
                local addr = Core.GetAddressKey(oneComp)
                if not seen[addr] then
                    seen[addr] = true
                    compList[#compList + 1] = oneComp
                end
            end
        end
    end
    local okComps, comps = Core.SafeCall(gs, "K2_GetComponentsByClass", timerCls)
    if okComps and comps then
        for _, comp in ipairs(Core.SnapshotTArray(comps)) do
            if Core.IsValidObj(comp) and not Core.IsCDO(comp) then
                local addr = Core.GetAddressKey(comp)
                if not seen[addr] then
                    seen[addr] = true
                    compList[#compList + 1] = comp
                end
            end
        end
    end

    local shortenSec = math.max(1, math.floor(tonumber((ctx.config.maps or {}).prematch_shorten_seconds) or 3))
    local fallbackTime = nil
    local okSrvT, srvT = Core.SafeCall(gs, "GetServerWorldTimeSeconds")
    if okSrvT and type(srvT) == "number" then
        fallbackTime = srvT
    else
        local world = ctx.Engine:GetWorld(false)
        if Core.IsValidObj(world) then
            local okWT, wt = Core.SafeCall(world, "GetTimeSeconds")
            if okWT and type(wt) == "number" then
                fallbackTime = wt
            else
                local ts = Core.SafeGet(world, "TimeSeconds")
                if type(ts) == "number" then
                    fallbackTime = ts
                end
            end
        end
    end

    local changed = 0
    local diagParts = {}
    for _, comp in ipairs(compList) do
        if Core.IsValidObj(comp) and not Core.IsCDO(comp) then
            local okT, tVal = Core.SafeCall(comp, "GetCurrentTime")
            local curTime = (okT and type(tVal) == "number") and tVal or fallbackTime
            local td = Core.SafeGet(comp, "TimerData")
            if type(curTime) == "number" and td ~= nil then
                local endTime = tonumber(Core.SafeGet(td, "EndTime")) or 0
                local hasEnded = Core.SafeGet(td, "bHasEnded")
                local rem = endTime - curTime
                diagParts[#diagParts + 1] = string.format("end=%.1f,rem=%.1f", endTime, rem)
                if (hasEnded == false or hasEnded == 0 or hasEnded == nil) and rem > shortenSec then
                    local okMut = pcall(function()
                        td.EndTime = math.floor(curTime) + shortenSec
                    end)
                    if okMut then
                        local okPause = pcall(function() td.bIsPaused = false end)
                        if not okPause then
                            pcall(function() td.bIsPaused = 0 end)
                        end
                        Core.SafeSet(comp, "TimerData", td)
                        Core.SafeCall(comp, "OnRep_TimerData")
                        changed = changed + 1
                    end
                end
            else
                diagParts[#diagParts + 1] = string.format("cur=%s,td=%s", tostring(curTime), tostring(td ~= nil))
            end
        end
    end

    if changed > 0 then
        Core.SafeCall(gs, "ForceNetUpdate")
        return true, string.format("Pre-Match countdown shortened to %ds (%s).", shortenSec, blockTag)
    end
    ctx.DebugLog(string.format("[Start] No Pre-Match countdown shortened (comps=%d, curTime=%s, block='%s', details=[%s])",
        #compList, tostring(fallbackTime), blockTag, table.concat(diagParts, "; ")))
    return false, string.format("No active countdown >%ds found (block='%s').", shortenSec, blockTag)
end

function Maps.ExtendMatchTimer(ctx, addMinutes)
    local Core = ctx.Core
    local gs = ctx.Engine:GetGameState(true)
    if not Core.IsValidObj(gs) then
        return false, "No active match GameState."
    end

    local rtCls = GetRoundTimerClass(Core)
    if not Core.IsValidObj(rtCls) then
        return false, "GF1047RoundTimerComponent class not found."
    end

    local rtComps = {}
    local seenRT = {}
    local gm = ctx.Engine:GetGameMode(false)
    for _, ownerActor in ipairs({ gs, gm }) do
        if Core.IsValidObj(ownerActor) then
            local okOne, oneComp = Core.SafeCall(ownerActor, "GetComponentByClass", rtCls)
            if okOne and Core.IsValidObj(oneComp) and not Core.IsCDO(oneComp) then
                local addr = Core.GetAddressKey(oneComp)
                if not seenRT[addr] then
                    seenRT[addr] = true
                    rtComps[#rtComps + 1] = oneComp
                end
            end
        end
    end
    local okComps, comps = Core.SafeCall(gs, "K2_GetComponentsByClass", rtCls)
    if okComps and comps then
        for _, comp in ipairs(Core.SnapshotTArray(comps)) do
            if Core.IsValidObj(comp) and not Core.IsCDO(comp) then
                local addr = Core.GetAddressKey(comp)
                if not seenRT[addr] then
                    seenRT[addr] = true
                    rtComps[#rtComps + 1] = comp
                end
            end
        end
    end
    if #rtComps == 0 then
        return false, "No RoundTimerComponent on GameState."
    end

    local addSec = math.max(60, math.floor((tonumber(addMinutes) or 5) * 60))
    local extended = 0
    for _, comp in ipairs(rtComps) do
        if Core.IsValidObj(comp) and not Core.IsCDO(comp) then
            local td = Core.SafeGet(comp, "TimerData")
            if td ~= nil then
                local endTime = tonumber(Core.SafeGet(td, "EndTime")) or 0
                if endTime > 0 then
                    local okMut = pcall(function()
                        td.EndTime = math.floor(endTime + addSec)
                        td.bHasEnded = false
                    end)
                    if okMut then
                        Core.SafeSet(comp, "TimerData", td)
                        Core.SafeCall(comp, "OnRep_TimerData")
                        extended = extended + 1
                    end
                end
            end
        end
    end

    if extended > 0 then
        Core.SafeCall(gs, "ForceNetUpdate")
        return true, string.format("Match extended by +%d min!", math.floor(addSec / 60))
    end
    return false, "No active RoundTimer found to extend."
end

local function SafeSetBoolOrBit(Core, obj, propName, boolVal)
    if not Core.IsValidObj(obj) then return false end
    local cur = Core.SafeGet(obj, propName)
    if type(cur) == "number" then
        return Core.SafeSet(obj, propName, boolVal and 1 or 0)
    end
    local ok = Core.SafeSet(obj, propName, boolVal == true)
    if ok then return true end
    return Core.SafeSet(obj, propName, boolVal and 1 or 0)
end

local function DisableTiebreakerAndIntermission(ctx, gm)
    local Core = ctx.Core
    local function PatchOpt(opt)
        if Core.IsValidObj(opt) and not Core.IsCDO(opt) then
            SafeSetBoolOrBit(Core, opt, "bAllowTiebreaker", false)
            SafeSetBoolOrBit(Core, opt, "bAllowIntermission", false)
        end
    end

    if Core.IsValidObj(gm) then
        PatchOpt(Core.SafeGet(gm, "BaseModeOptions"))
    end
    local gs = ctx.Engine:GetGameState(false)
    local oc = Core.IsValidObj(gs) and Core.SafeGet(gs, "OptionContainer") or nil
    local opts = Core.IsValidObj(oc) and Core.SafeGet(oc, "Options") or nil
    if opts then
        for _, opt in ipairs(Core.SnapshotTArray(opts)) do
            if Core.IsValidObj(opt) and Core.IsA(opt, "/Script/GameFramework1047.GF1047GameOptions_GameMode") then
                PatchOpt(opt)
            end
        end
    end
end

local function IsExperienceStillLoading(ctx)
    local Core = ctx.Core
    local gs = ctx.Engine:GetGameState(false)
    local emc = Core.IsValidObj(gs) and Core.SafeGet(gs, "ExperienceManagerComponent") or nil
    if Core.IsValidObj(emc) then
        local okL, loaded = Core.SafeCall(emc, "IsExperienceLoaded")
        if okL and loaded == false then
            return true
        end
    end
    return false
end

function Maps.EndCurrentMatchCleanly(ctx, fastSkip)
    local Core = ctx.Core
    local gm = ctx.Engine:GetGameMode(true)
    if not Core.IsValidObj(gm) then
        return false, "No active GameMode found."
    end

    local skipCfg = tostring((ctx.config.maps or {}).skip_winner_screen or "on_switch"):lower()
    local wantFastSkip = (fastSkip ~= nil) and (fastSkip == true) or (skipCfg ~= "off")

    -- Prevent tiebreaker/intermission async-load collisions on round-based modes (Splitball, CTF, Takedown, etc.)
    DisableTiebreakerAndIntermission(ctx, gm)

    local actions = {}
    local flow = Core.SafeGet(gm, "GameFlowComponent")
    local esm = Core.SafeGet(gm, "ExperienceStateMachine")

    -- CRITICAL: NEVER invoke ESM:TransitionToNextExperience() and GameFlow:RunNextPhase() in the same frame!
    if Core.IsValidObj(esm) then
        if Core.SafeCall(esm, "BroadcastExperienceOutcome") then
            actions[#actions + 1] = "ESM:BroadcastExperienceOutcome"
        end
        if Core.SafeCall(esm, "TransitionToNextExperience") then
            actions[#actions + 1] = "ESM:TransitionToNextExperience"
        end
    end

    if #actions == 0 and Core.IsValidObj(flow) then
        if Core.SafeCall(flow, "RunNextPhase") then
            actions[#actions + 1] = "GameFlow:RunNextPhase"
        end
    end

    if #actions > 0 then
        local summary = table.concat(actions, " + ")
        if wantFastSkip then
            local now = os.clock()
            ResetFastSkipState()
            FastSkipState.active = true
            FastSkipState.started_at = now
            FastSkipState.last_step_at = now
        end
        ctx.Log("[MatchFlow] Triggered clean match end: " .. summary .. (wantFastSkip and " [FastSkip armed]" or ""))
        return true, summary
    end

    return false, "No GameFlow/ESM end method succeeded."
end

--------------------------------------------------------------------------------
-- 6. Lobby-Fast-Bounce Travel & Playlist Rotation
--------------------------------------------------------------------------------

local function SavePlaylistCursor(ctx, playlistKey, cursorPos)
    if type(playlistKey) ~= "string" or #playlistKey == 0 then return end
    if type(cursorPos) ~= "number" or cursorPos < 1 then return end
    ctx.playlists_cfg.playlist_cursors = ctx.playlists_cfg.playlist_cursors or {}
    ctx.playlists_cfg.playlist_cursors[playlistKey] = math.floor(cursorPos)
    Maps.SavePlaylists(ctx)
end

function Maps.TravelToEntry(ctx, entry, modeName, autoStartInLobby, cursorInfo)
    local Core = ctx.Core
    local hostCtx = ctx.Engine:GetHostContext(true)
    if hostCtx == "none" then
        return false, "Only the Match Host or Custom Lobby Leader can change maps."
    end

    if cursorInfo and cursorInfo.playlist_key and cursorInfo.pos then
        SavePlaylistCursor(ctx, cursorInfo.playlist_key, cursorInfo.pos)
    end

    local mapLabel = (type(entry) == "table" and (entry.name or entry.file_id or entry.path)) or tostring(entry)
    local modeSuffix = (type(modeName) == "string" and #Core.Trim(modeName) > 0) and (" [" .. Core.Trim(modeName) .. "]") or ""

    -- Case 1: Custom Lobby
    if hostCtx == "lobby" then
        local launchDelayMs = math.max(200, math.floor((tonumber((ctx.config.maps or {}).lobby_launch_delay_seconds) or 0.5) * 1000))
        local ok, msg = Maps.ApplyLobbySelection(ctx, entry, modeName, function(commitOk, commitMsg)
            if not commitOk then
                ctx.Broadcast("Lobby map update failed: " .. tostring(commitMsg))
                return
            end
            ctx.Broadcast(string.format("Lobby map set to '%s'%s.", tostring(mapLabel), modeSuffix))
            if autoStartInLobby then
                Core.DelayGameThread(launchDelayMs, function()
                    if ctx.Engine:GetHostContext(false) == "lobby" then
                        local okS, msgS = Maps.StartLobbyMatch(ctx)
                        if not okS then ctx.Broadcast(tostring(msgS)) end
                    end
                end)
            end
        end)
        if not ok then return false, msg end
        return true, string.format("Updating Lobby map to '%s'%s...", tostring(mapLabel), modeSuffix)
    end

    -- Case 2: Active Match -> Lobby-Fast-Bounce (100% P2P safe for official + custom maps!)
    local now = os.clock()
    if now < (ctx.state.travel_cooldown_until or 0) then
        return false, "A map switch is already in progress."
    end
    ctx.state.travel_cooldown_until = now + 5.0

    ctx.state.pending_lobby_travel = {
        entry = entry,
        mode = modeName,
        queued_at = now,
        stage = "ending_match",
        lobby_arrived_at = 0,
        applied_at = 0,
    }

    ctx.Broadcast(string.format("Switching to '%s'%s via Lobby...", tostring(mapLabel), modeSuffix))
    Core.RecordEvent(ctx.mod_name, "map_bounce", { map = tostring(mapLabel), mode = tostring(modeName or "") })

    Core.DelayGameThread(200, function()
        if not ctx.state.pending_lobby_travel then return end
        local okEnd, howEnd = Maps.EndCurrentMatchCleanly(ctx)
        if not okEnd then
            ctx.state.pending_lobby_travel = nil
            ctx.Broadcast("Could not end match automatically (" .. tostring(howEnd) .. ").")
        end
    end)

    return true, "Lobby-Fast-Bounce initiated for " .. tostring(mapLabel)
end

local function PeekNextPlaylistItem(ctx)
    local cfg = ctx.playlists_cfg or {}
    local activeKey = cfg.active_playlist or "arena_all"
    local items, resolvedKey = Maps.ResolvePlaylistEntries(ctx, activeKey)
    if #items == 0 then
        return nil, resolvedKey, 0, 0
    end
    local curPos = tonumber((cfg.playlist_cursors or {})[resolvedKey]) or 0
    local nextPos = (curPos % #items) + 1
    return items[nextPos], resolvedKey, nextPos, #items
end

function Maps.AdvancePlaylist(ctx, step, autoStartInLobby)
    local cfg = ctx.playlists_cfg or {}
    local activeKey = cfg.active_playlist or "arena_all"
    local items, resolvedKey = Maps.ResolvePlaylistEntries(ctx, activeKey)
    if #items == 0 then
        return false, "Playlist '" .. tostring(resolvedKey) .. "' has no available maps."
    end

    local curPos = tonumber((cfg.playlist_cursors or {})[resolvedKey]) or 0
    local nextPos = ((curPos - 1 + (step or 1)) % #items) + 1
    if curPos <= 0 then nextPos = 1 end

    local item = items[nextPos]
    local modeToUse = item.mode or ctx.state.pending_next_mode
    ctx.state.pending_next_mode = nil
    return Maps.TravelToEntry(ctx, item.map, modeToUse, autoStartInLobby == true, {
        playlist_key = resolvedKey,
        pos = nextPos,
    })
end

--------------------------------------------------------------------------------
-- 7. Piqueserver Map Voting (/votemap, /vote, /1-/4), /rtv, /nominate
--------------------------------------------------------------------------------

function Maps.CancelVote(ctx, reason)
    if not (ctx.state.vote and ctx.state.vote.active) then return false end
    ctx.state.vote.active = false
    ctx.state.vote.options = {}
    ctx.state.vote.votes = {}
    if reason and #reason > 0 then
        ctx.Broadcast("Map vote cancelled: " .. tostring(reason))
    end
    return true
end

local function FinishVote(ctx)
    local v = ctx.state.vote
    if not v or not v.active then return end
    v.active = false

    local opts = v.options or {}
    if #opts == 0 then return end

    local counts = {}
    for slot = 1, #opts do counts[slot] = 0 end
    local total = 0
    for _, chosen in pairs(v.votes or {}) do
        if counts[chosen] ~= nil then
            counts[chosen] = counts[chosen] + 1
            total = total + 1
        end
    end

    local winSlot, bestCnt = 1, -1
    local summary = {}
    for slot = 1, #opts do
        summary[#summary + 1] = string.format("[%d] %s (%d)", slot, tostring(opts[slot].label), counts[slot])
        if counts[slot] > bestCnt then
            bestCnt = counts[slot]
            winSlot = slot
        end
    end

    local winner = opts[winSlot]
    ctx.Broadcast(string.format("Vote ended (%d total): %s -> Winner: %s!",
        total, table.concat(summary, " | "), tostring(winner.label)))

    ctx.state.nominations = {}
    ctx.state.rtv_voters = {}

    if winner.is_extend then
        local extMin = math.max(1, math.floor(tonumber((ctx.config.maps or {}).extend_minutes) or 5))
        local okExt, msgExt = Maps.ExtendMatchTimer(ctx, extMin)
        ctx.Broadcast(okExt and msgExt or ("Extend failed: " .. tostring(msgExt)))
        return
    end

    local modeToUse = winner.mode or ctx.state.pending_next_mode
    ctx.state.pending_next_mode = nil
    local okT, msgT = Maps.TravelToEntry(ctx, winner.map, modeToUse, true, nil)
    if not okT then
        ctx.Broadcast("Vote winner travel failed: " .. tostring(msgT))
    end
end

function Maps.StartVote(ctx, targetPlaylistOrCat)
    local hostCtx = ctx.Engine:GetHostContext(true)
    if hostCtx == "none" then
        return false, "Must be Custom Lobby Leader or Match Host to start a map vote."
    end
    if ctx.state.vote and ctx.state.vote.active then
        return false, "A map vote is already active!"
    end

    local poolItems = {}
    local poolLabel = "playlist"
    local q = ctx.Core.Trim(tostring(targetPlaylistOrCat or ""))
    if #q > 0 then
        local plKey = ResolvePlaylistKey(ctx, q)
        if plKey then
            poolItems = Maps.ResolvePlaylistEntries(ctx, plKey)
            poolLabel = plKey
        else
            local cat = NormalizeCategory(q)
            if cat == "custom" then
                for _, cm in ipairs(Maps.LoadCustomMaps(ctx, false)) do
                    poolItems[#poolItems + 1] = { map = cm, mode = nil }
                end
                poolLabel = "custom"
            elseif cat then
                for _, m in ipairs((ctx.playlists_cfg and ctx.playlists_cfg.maps) or {}) do
                    if InferCategoryFromEntry(m) == cat then
                        poolItems[#poolItems + 1] = { map = m, mode = nil }
                    end
                end
                poolLabel = cat
            end
        end
    end

    if #poolItems == 0 then
        local activeKey = (ctx.playlists_cfg and ctx.playlists_cfg.active_playlist) or "arena_all"
        poolItems = Maps.ResolvePlaylistEntries(ctx, activeKey)
        poolLabel = activeKey
    end
    if #poolItems < 2 then
        for _, m in ipairs((ctx.playlists_cfg and ctx.playlists_cfg.maps) or {}) do
            poolItems[#poolItems + 1] = { map = m, mode = nil }
        end
        poolLabel = "all"
    end
    if #poolItems < 2 then
        return false, "Need at least 2 maps to start a vote."
    end

    local curPath = ctx.Engine:GetCurrentMapPath() or ""
    local candidates = {}
    local usedKeys = {}

    local function PushCandidate(item)
        if type(item) ~= "table" or type(item.map) ~= "table" then return end
        local mk = GetMapKey(item.map)
        if usedKeys[mk] then return end
        usedKeys[mk] = true
        candidates[#candidates + 1] = item
    end

    -- 1) Prioritize player nominations first (up to 3)
    local chosen = {}
    local chosenKeys = {}
    for _, nom in ipairs(ctx.state.nominations or {}) do
        if #chosen < 3 and type(nom) == "table" and type(nom.map) == "table" then
            local mk = GetMapKey(nom.map)
            if not chosenKeys[mk] then
                chosenKeys[mk] = true
                chosen[#chosen + 1] = { map = nom.map, mode = nom.mode, nominated = true }
            end
        end
    end

    -- 2) Build shuffled remaining pool (skipping current map when pool >= 4)
    for _, item in ipairs(poolItems) do
        local mk = GetMapKey(item.map)
        local isCurrent = (#curPath > 0 and type(item.map.path) == "string" and PathsMatch(curPath, item.map.path))
        if not chosenKeys[mk] and not (#poolItems >= 4 and isCurrent) then
            PushCandidate(item)
        end
    end
    for i = #candidates, 2, -1 do
        local j = math.random(1, i)
        candidates[i], candidates[j] = candidates[j], candidates[i]
    end

    for _, item in ipairs(candidates) do
        if #chosen >= 3 then break end
        chosen[#chosen + 1] = item
    end

    if #chosen == 0 then
        return false, "No map candidates available."
    end

    local opts = {}
    local parts = {}
    for slot = 1, #chosen do
        local item = chosen[slot]
        local customTag = IsCustomMapEntry(item.map) and " [Custom]" or ""
        local nomTag = item.nominated and "*" or ""
        local lbl = tostring(item.map.name or "Map") .. customTag
        opts[slot] = {
            slot = slot,
            label = lbl,
            map = item.map,
            mode = item.mode,
            is_extend = false,
        }
        parts[#parts + 1] = string.format("/%d=%s%s", slot, lbl, nomTag)
    end

    -- CRITICAL: Slot 4 = Extend ONLY during an active match, NEVER in Custom Lobby!
    local isInMatch = (hostCtx == "match")
    if isInMatch then
        local extMin = math.max(1, math.floor(tonumber((ctx.config.maps or {}).extend_minutes) or 5))
        local extSlot = #opts + 1
        opts[extSlot] = {
            slot = extSlot,
            label = string.format("Extend (+%dm)", extMin),
            is_extend = true,
        }
        parts[#parts + 1] = string.format("/%d=Extend (+%dm)", extSlot, extMin)
    end

    local dur = math.max(5, tonumber((ctx.config.maps or {}).vote_duration_seconds) or 30)
    ctx.state.vote.id = (ctx.state.vote.id or 0) + 1
    ctx.state.vote.active = true
    ctx.state.vote.is_in_match = isInMatch
    ctx.state.vote.ends_at = os.clock() + dur
    ctx.state.vote.options = opts
    ctx.state.vote.votes = {}

    ctx.Broadcast(string.format("MAP VOTE [%s] (%ds): %s", poolLabel:upper(), dur, table.concat(parts, " | ")))
    return true, nil
end

local function GetVoterKey(senderCtx)
    if type(senderCtx) == "table" then
        if type(senderCtx.eos_id) == "string" and #senderCtx.eos_id > 0 then
            return senderCtx.eos_id:lower()
        end
        if type(senderCtx.name) == "string" and #senderCtx.name > 0 then
            return "name:" .. senderCtx.name:lower()
        end
    end
    return "host"
end

local function CastVote(ctx, slotOrQuery, senderCtx)
    local v = ctx.state.vote
    if not v or not v.active then
        ctx.Whisper(senderCtx, "No map vote is currently active.")
        return
    end

    local opts = v.options or {}
    local slot = tonumber(slotOrQuery)
    if not slot and type(slotOrQuery) == "string" then
        local q = ctx.Core.Trim(slotOrQuery):lower()
        for i, opt in ipairs(opts) do
            if opt.label:lower() == q or opt.label:lower():find(q, 1, true)
                or (opt.is_extend and (q == "extend" or q == "ext"))
            then
                slot = i
                break
            end
        end
    end

    if not slot or not opts[slot] then
        ctx.Whisper(senderCtx, string.format("Invalid vote option. Use /vote <1-%d> or /1-/%d.", #opts, #opts))
        return
    end

    local voterKey = GetVoterKey(senderCtx)
    local prevSlot = v.votes[voterKey]
    v.votes[voterKey] = slot

    local voteCount = 0
    local totalVoters = 0
    for _, ch in pairs(v.votes) do
        totalVoters = totalVoters + 1
        if ch == slot then voteCount = voteCount + 1 end
    end

    local verb = (prevSlot and prevSlot ~= slot) and "switched to" or "voted for"
    ctx.Broadcast(string.format("%s %s [%d] %s (%d).",
        tostring(senderCtx and senderCtx.name or "Host"),
        verb, slot, tostring(opts[slot].label), voteCount))

    -- Early finish if at least 2 humans and all connected humans have voted
    local humans = ctx.GetHumanCount()
    if humans >= 2 and totalVoters >= humans then
        local now = os.clock()
        if (v.ends_at - now) > 5.0 then
            v.ends_at = now + 5.0
            ctx.Broadcast("All players voted — finalizing in 5s!")
        end
    end
end

--------------------------------------------------------------------------------
-- 8. 250 ms O(1) Tick (Vote Expiry + FastSkip PostGame + Lobby-Fast-Bounce)
--------------------------------------------------------------------------------

local function PollFastSkipPostGame(ctx, now)
    local Core = ctx.Core
    if not FastSkipState.active then
        local skipCfg = tostring((ctx.config.maps or {}).skip_winner_screen or "on_switch"):lower()
        if skipCfg ~= "always" then
            return
        end
        local tagLow = ReadExperienceBlockTag(ctx):lower()
        if tagLow:find("postgame", 1, true) or tagLow:find("postmatch", 1, true) then
            ResetFastSkipState()
            FastSkipState.active = true
            FastSkipState.started_at = now
            FastSkipState.postgame_seen_at = now
            FastSkipState.last_step_at = now
        else
            return
        end
    end

    if (now - (FastSkipState.started_at or now)) > 12.0 then
        ResetFastSkipState()
        return
    end
    if IsExperienceStillLoading(ctx) then
        return
    end
    if (now - (FastSkipState.started_at or now)) < 0.45 then
        return
    end
    if (now - (FastSkipState.last_step_at or 0)) < 0.50 then
        return
    end
    FastSkipState.last_step_at = now

    local gm = ctx.Engine:GetGameMode(false)
    if not Core.IsValidObj(gm) then return end

    local flow = Core.SafeGet(gm, "GameFlowComponent")
    local esm = Core.SafeGet(gm, "ExperienceStateMachine")
    local blockTag = ReadExperienceBlockTag(ctx):lower()
    local isPostGame = (blockTag:find("postgame", 1, true) ~= nil)
        or (blockTag:find("postmatch", 1, true) ~= nil)

    if not isPostGame then
        -- Multi-round or intermission guard: re-disable tiebreaker/intermission and advance ESM cleanly (never GameFlow in same tick)
        DisableTiebreakerAndIntermission(ctx, gm)
        if Core.IsValidObj(esm) then
            Core.SafeCall(esm, "TransitionToNextExperience")
        elseif Core.IsValidObj(flow) then
            Core.SafeCall(flow, "RunNextPhase")
        end
        return
    end

    if FastSkipState.postgame_seen_at == 0 then
        FastSkipState.postgame_seen_at = now
        return -- Allow EXP_PostGame_Generic_C one tick to settle cleanly
    end

    local postElapsed = now - FastSkipState.postgame_seen_at
    if postElapsed < 0.35 then
        return
    end

    -- Stage 1 (O(1)): Step ESM past PostGame
    if (FastSkipState.steps or 0) == 0 then
        FastSkipState.steps = 1
        if Core.IsValidObj(esm) then
            Core.SafeCall(esm, "TransitionToNextExperience")
        end
        ctx.Log(string.format("[FastSkip] Stage 1: ESM:TransitionToNextExperience() in PostGame (block='%s').",
            #blockTag > 0 and blockTag or "unknown"))
        return
    end

    -- Stage 1b (O(1), >= 1.1s in PostGame): Step GameFlow once if still in PostGame
    if postElapsed >= 1.1 and not FastSkipState.flow_step_tried then
        FastSkipState.flow_step_tried = true
        if Core.IsValidObj(flow) then
            Core.SafeCall(flow, "RunNextPhase")
        end
        ctx.Log("[FastSkip] Stage 1b: GameFlow:RunNextPhase() in PostGame.")
        return
    end

    -- Stage 2 (>= 2.0s in PostGame): shorten any active RunClientAction_Proxy timeouts
    if postElapsed >= 2.0 and not FastSkipState.proxy_shortened then
        FastSkipState.proxy_shortened = true
        local okP, proxies = pcall(FindAllOf, "GF1047GamePhase_RunClientAction_Proxy")
        local shortened = 0
        if okP and type(proxies) == "table" then
            for _, proxy in ipairs(proxies) do
                if Core.IsValidObj(proxy) and not Core.IsCDO(proxy) then
                    local okT = Core.SafeSet(proxy, "Timeout", 0.01)
                    Core.SafeSet(proxy, "TimeoutEndTime", 0.0)
                    Core.SafeCall(proxy, "ForceNetUpdate")
                    if okT then shortened = shortened + 1 end
                end
            end
        end
        if Core.IsValidObj(flow) then
            Core.SafeCall(flow, "RunNextPhase")
        end
        ctx.Log(string.format("[FastSkip] Stage 2: shortened %d RunClientAction_Proxy timeout(s).", shortened))
        return
    end

    -- Stage 3 (>= 3.0s in PostGame): clean host return to Custom Lobby
    if postElapsed >= 3.0 and not FastSkipState.fallback_host_return_tried then
        FastSkipState.fallback_host_return_tried = true
        local okRet, errRet = Core.SafeCall(gm, "ReturnToMainMenuHost")
        ctx.Log(string.format("[FastSkip] Stage 3: gm:ReturnToMainMenuHost() -> ok=%s (%s)",
            tostring(okRet), tostring(errRet or "ok")))
    end
end

function Maps.Tick(ctx, tickCount, hostCtx)
    local now = os.clock()

    -- 1) Active map vote deadline
    if ctx.state.vote and ctx.state.vote.active and now >= (ctx.state.vote.ends_at or 0) then
        FinishVote(ctx)
        return
    end

    -- 1b) Fast Winner-Screen / PostGame skip while in match
    if hostCtx == "match" then
        PollFastSkipPostGame(ctx, now)
    end

    -- 2) Pending Lobby-Fast-Bounce state machine
    local job = ctx.state.pending_lobby_travel
    if job then
        if (now - (job.queued_at or now)) > 65.0 then
            ctx.Log("[Maps] Lobby-Fast-Bounce timed out waiting for Custom Lobby.")
            ctx.state.pending_lobby_travel = nil
            return
        end

        if job.stage == "ending_match" then
            if hostCtx == "lobby" then
                job.stage = "lobby_settle"
                job.lobby_arrived_at = now
            end
        elseif job.stage == "lobby_settle" then
            if hostCtx ~= "lobby" then
                ctx.state.pending_lobby_travel = nil
                return
            end
            local settleSec = tonumber((ctx.config.maps or {}).lobby_settle_seconds) or 0.6
            if (now - (job.lobby_arrived_at or now)) >= settleSec then
                job.stage = "applying"
                local modeToApply = job.mode or ctx.state.pending_next_mode
                ctx.state.pending_next_mode = nil
                local okApply, msgApply = Maps.ApplyLobbySelection(ctx, job.entry, modeToApply, function(commitOk, commitMsg)
                    if ctx.state.pending_lobby_travel ~= job then return end
                    if commitOk then
                        job.stage = "launching"
                        job.applied_at = os.clock()
                    else
                        ctx.Broadcast("Lobby map update failed: " .. tostring(commitMsg))
                        ctx.state.pending_lobby_travel = nil
                    end
                end)
                if not okApply then
                    ctx.Broadcast("Lobby map update failed: " .. tostring(msgApply))
                    ctx.state.pending_lobby_travel = nil
                end
            end
        elseif job.stage == "launching" then
            if hostCtx ~= "lobby" then
                ctx.state.pending_lobby_travel = nil
                return
            end
            local launchDelay = tonumber((ctx.config.maps or {}).lobby_launch_delay_seconds) or 0.5
            if (now - (job.applied_at or now)) >= launchDelay then
                ctx.state.pending_lobby_travel = nil
                local okStart, msgStart = Maps.StartLobbyMatch(ctx)
                if not okStart then
                    ctx.Broadcast("Map updated in Lobby — click Play or type /start (" .. tostring(msgStart) .. ").")
                end
            end
        end
        return
    end

    -- 3) Track natural match end -> Custom Lobby return
    if hostCtx == "match" then
        ctx.state.auto_was_in_match = true
        AutoReturnSchedule.pending_at = 0
        AutoReturnSchedule.triggered = false
        return
    end

    if hostCtx == "lobby" then
        local autoMode = tostring((ctx.playlists_cfg and ctx.playlists_cfg.auto_mode) or "off"):lower()

        -- Apply queued in-match /gamemode change on Lobby return even if auto_mode == "off"
        if autoMode == "off" and type(ctx.state.pending_next_mode) == "string" and #ctx.state.pending_next_mode > 0
            and not TransientCache.apply_in_flight
        then
            local settle = tonumber((ctx.config.maps or {}).lobby_settle_seconds) or 0.6
            if (now - (ctx.state.lobby_returned_at or now)) >= settle then
                local queuedMode = ctx.state.pending_next_mode
                ctx.state.pending_next_mode = nil
                Maps.ApplyLobbySelection(ctx, nil, queuedMode, function(okM, msgM)
                    if okM then ctx.Broadcast("Applied queued gamemode: " .. tostring(msgM)) end
                end)
            end
        end

        if (autoMode == "on" or autoMode == "vote") and ctx.state.auto_was_in_match
            and not (ctx.state.vote and ctx.state.vote.active)
        then
            if AutoReturnSchedule.pending_at == 0 then
                local delay = tonumber((ctx.config.maps or {}).auto_rotation_delay_seconds) or 1.5
                AutoReturnSchedule.pending_at = now + delay
                AutoReturnSchedule.triggered = false
            elseif not AutoReturnSchedule.triggered and now >= AutoReturnSchedule.pending_at then
                AutoReturnSchedule.triggered = true
                ctx.state.auto_was_in_match = false
                if autoMode == "vote" then
                    ctx.Broadcast("Match finished! Starting automatic map vote...")
                    Maps.StartVote(ctx, nil)
                else
                    ctx.Broadcast("Match finished! Rotating to next map...")
                    Maps.AdvancePlaylist(ctx, 1, true)
                end
            end
        end
    end
end

--------------------------------------------------------------------------------
-- 9. Commands & Inspect Registration
--------------------------------------------------------------------------------

function Maps.Reload(ctx, reason)
    Maps.ClearCaches("reload:" .. tostring(reason or ""))
    Maps.LoadPlaylists(ctx)
    local custom = Maps.LoadCustomMaps(ctx, true)
    return string.format("pl=%s auto=%s official=%d custom=%d",
        tostring(ctx.playlists_cfg.active_playlist),
        tostring(ctx.playlists_cfg.auto_mode),
        #((ctx.playlists_cfg and ctx.playlists_cfg.maps) or {}),
        #custom)
end

function Maps.GetInspectData(ctx)
    local cfg = ctx.playlists_cfg or {}
    local custom = Maps.LoadCustomMaps(ctx, false)
    local nextItem, activeKey, nextPos, totalItems = PeekNextPlaylistItem(ctx)
    local modes = Maps.ListOfficialGameModes(ctx)
    return {
        status = "active",
        active_playlist = activeKey,
        auto_mode = cfg.auto_mode or "off",
        skip_winner_screen = tostring((ctx.config.maps or {}).skip_winner_screen or "on_switch"),
        official_map_count = #(cfg.maps or {}),
        custom_map_count = #custom,
        official_mode_count = #modes,
        next_map = nextItem and nextItem.map and nextItem.map.name or nil,
        next_cursor = string.format("%d/%d", nextPos or 0, totalItems or 0),
        pending_next_mode = ctx.state.pending_next_mode,
        pending_lobby_travel = ctx.state.pending_lobby_travel and {
            stage = ctx.state.pending_lobby_travel.stage,
            target = ctx.state.pending_lobby_travel.entry and ctx.state.pending_lobby_travel.entry.name or nil,
        } or nil,
        vote = ctx.state.vote and {
            active = ctx.state.vote.active == true,
            is_in_match = ctx.state.vote.is_in_match == true,
            option_count = #(ctx.state.vote.options or {}),
        } or nil,
        rtv_count = (function()
            local c = 0
            for _ in pairs(ctx.state.rtv_voters or {}) do c = c + 1 end
            return c
        end)(),
        nominations_count = #(ctx.state.nominations or {}),
    }
end

local function HandleFastSkipCommand(ctx, argRaw, senderCtx)
    local Core = ctx.Core
    ctx.config.maps = ctx.config.maps or {}
    local cur = tostring(ctx.config.maps.skip_winner_screen or "on_switch"):lower()

    if not argRaw or #Core.Trim(argRaw) == 0 then
        ctx.Whisper(senderCtx, string.format("Winner-Screen FastSkip = '%s' (options: on_switch | always | off).", cur))
        return
    end

    if not ctx.HasTierPermission(senderCtx, "host") then
        ctx.Whisper(senderCtx, "Permission denied: /fastskip requires Host.")
        return
    end

    local low = Core.Trim(argRaw):lower()
    local val = nil
    if low == "on_switch" or low == "switch" or low == "on" then
        val = "on_switch"
    elseif low == "always" or low == "all" then
        val = "always"
    elseif low == "off" or low == "disable" then
        val = "off"
    else
        ctx.Whisper(senderCtx, string.format("Unknown mode '%s'. Usage: /fastskip <on_switch|always|off> (current=%s)", low, cur))
        return
    end

    ctx.config.maps.skip_winner_screen = val
    local okSave = ctx.SaveConfig and ctx.SaveConfig()
    ctx.Broadcast(string.format("Winner-Screen FastSkip set to '%s'%s.", val, okSave and " (saved)" or ""))
end

function Maps.Register(ctx)
    local Core = ctx.Core
    Maps.LoadPlaylists(ctx)
    local customInit = Maps.LoadCustomMaps(ctx, true)
    ctx.Log(string.format("Maps module loaded (official=%d, custom=%d, playlist=%s, auto=%s).",
        #((ctx.playlists_cfg and ctx.playlists_cfg.maps) or {}),
        #customInit,
        tostring(ctx.playlists_cfg.active_playlist),
        tostring(ctx.playlists_cfg.auto_mode)))

    -- /map [category|custom|name|index] [mode:<mode>] [start]
    ctx.RegisterCommand("map", function(args, senderCtx)
        local all, official, custom = GetAllCombinedMaps(ctx, false)
        if #args < 1 then
            local aCnt, sCnt, oCnt = 0, 0, 0
            for _, m in ipairs(official) do
                local c = InferCategoryFromEntry(m)
                if c == "arena" then aCnt = aCnt + 1
                elseif c == "simulation" then sCnt = sCnt + 1
                elseif c == "onslaught" then oCnt = oCnt + 1 end
            end
            ctx.Whisper(senderCtx, string.format(
                "Maps: arena(%d), simulation(%d), onslaught(%d), custom(%d). Use /map <category|custom|name>",
                aCnt, sCnt, oCnt, #custom))
            return
        end

        local cleanArgs = {}
        local modeArg = nil
        local autoStart = false
        for _, tok in ipairs(args) do
            local low = tok:lower()
            if low == "start" then
                autoStart = true
            elseif low:sub(1, 5) == "mode:" then
                modeArg = Core.Trim(tok:sub(6))
            else
                cleanArgs[#cleanArgs + 1] = tok
            end
        end

        local q = Core.Trim(table.concat(cleanArgs, " "))
        local catFilter = NormalizeCategory(q)
        if catFilter and not modeArg and not autoStart then
            if catFilter == "custom" then
                custom = Maps.LoadCustomMaps(ctx, true)
                if #custom == 0 then
                    ctx.Whisper(senderCtx, "No MapLoader custom maps found in MapLoader/_runtime/status.json.")
                    return
                end
                local names = {}
                for i, cm in ipairs(custom) do
                    names[#names + 1] = string.format("%s (%s)", cm.name, #cm.author > 0 and cm.author or "Community")
                    if i >= 20 then
                        names[#names + 1] = string.format("... +%d more", #custom - 20)
                        break
                    end
                end
                ctx.Whisper(senderCtx, string.format("Custom Maps (%d): %s", #custom, table.concat(names, ", ")))
                return
            end

            local names = {}
            for _, m in ipairs(official) do
                if InferCategoryFromEntry(m) == catFilter then
                    names[#names + 1] = tostring(m.name)
                end
            end
            ctx.Whisper(senderCtx, string.format("%s Maps (%d): %s", catFilter:upper(), #names, table.concat(names, ", ")))
            return
        end

        -- Map change requires Admin (or override in config.command_permissions.map)
        local travelTier = ctx.GetRequiredTier("map", "admin")
        if travelTier == "public" then travelTier = "admin" end
        if not ctx.HasTierPermission(senderCtx, travelTier) then
            ctx.Whisper(senderCtx, string.format("Permission denied: changing maps requires %s.", travelTier))
            return
        end

        if #q == 0 then
            ctx.Whisper(senderCtx, "Usage: /map <name|index> [mode:<mode>] [start]")
            return
        end

        local entry, idx = FindMapByQuery(ctx, q)
        if not entry then
            ctx.Whisper(senderCtx, "Map '" .. q .. "' not found. Try /map arena | sim | onslaught | custom.")
            return
        end

        if modeArg then
            local mvm = FindMatchingGameModeVM(ctx, modeArg)
            if not Core.IsValidObj(mvm) then
                ctx.Whisper(senderCtx, "Gamemode '" .. modeArg .. "' not found. Use /gamemode to list modes.")
                return
            end
        end

        local ok, msg = Maps.TravelToEntry(ctx, entry, modeArg, autoStart, nil)
        if not ok then
            ctx.Whisper(senderCtx, "Map change failed: " .. tostring(msg))
        elseif senderCtx and senderCtx.is_local then
            ctx.ChatLocal(msg)
        end
    end, {
        perm = "public",
        usage = "/map [arena|sim|onslaught|custom|<name>] [mode:<mode>] [start]",
        desc = "List maps (Public) or switch map/gamemode via Lobby-Fast-Bounce (Admin)",
        module = "maps",
    })

    -- /gamemode [name] (alias /gm)
    ctx.RegisterCommand("gamemode", function(args, senderCtx)
        if #args < 1 then
            local modes = Maps.ListOfficialGameModes(ctx)
            if #modes == 0 then
                ctx.Whisper(senderCtx, "GameModeViewModels not loaded yet (try from Custom Lobby / Menu).")
                return
            end
            local names = {}
            for _, m in ipairs(modes) do names[#names + 1] = m.name end
            ctx.Whisper(senderCtx, string.format("Gamemodes (%d): %s", #names, table.concat(names, ", ")))
            return
        end

        local changeTier = ctx.GetRequiredTier("gamemode", "admin")
        if changeTier == "public" then changeTier = "admin" end
        if not ctx.HasTierPermission(senderCtx, changeTier) then
            ctx.Whisper(senderCtx, string.format("Permission denied: changing gamemode requires %s.", changeTier))
            return
        end

        local q = Core.Trim(table.concat(args, " "))
        local modeVM, modeName = FindMatchingGameModeVM(ctx, q)
        if not Core.IsValidObj(modeVM) then
            ctx.Whisper(senderCtx, "Gamemode '" .. q .. "' not found. Type /gamemode to list all modes.")
            return
        end

        local hostCtx = ctx.Engine:GetHostContext(true)
        if hostCtx == "lobby" then
            local ok, msg = Maps.ApplyLobbySelection(ctx, nil, modeName, function(commitOk, commitMsg)
                if commitOk then
                    ctx.Broadcast("Gamemode changed to '" .. tostring(modeName) .. "'.")
                else
                    ctx.Whisper(senderCtx, "Gamemode change failed: " .. tostring(commitMsg))
                end
            end)
            if not ok then ctx.Whisper(senderCtx, msg) end
        elseif hostCtx == "match" then
            ctx.state.pending_next_mode = modeName
            ctx.Broadcast("Gamemode '" .. tostring(modeName) .. "' queued for next Lobby return / rotation.")
        else
            ctx.Whisper(senderCtx, "Open Custom Lobby first to change gamemode.")
        end
    end, {
        perm = "public",
        aliases = { "gm" },
        usage = "/gamemode [name]",
        desc = "List official gamemodes (Public) or set lobby/next gamemode (Admin)",
        module = "maps",
    })

    -- /playlist [list|set <name>|auto <on|vote|off>] (alias /pl)
    ctx.RegisterCommand("playlist", function(args, senderCtx)
        local sub = args[1] and Core.Trim(args[1]):lower() or "list"
        local cfg = ctx.playlists_cfg or {}

        if sub == "list" or sub == "status" then
            local names = {}
            for k, pl in pairs(cfg.playlists or {}) do
                local resolved = Maps.ResolvePlaylistEntries(ctx, k)
                local mark = (k == cfg.active_playlist) and "*" or ""
                names[#names + 1] = string.format("%s%s(%d)", mark, k, #resolved)
            end
            table.sort(names)
            ctx.Whisper(senderCtx, string.format("Active: %s | Auto: %s | Playlists: %s",
                tostring(cfg.active_playlist), tostring(cfg.auto_mode or "off"), table.concat(names, ", ")))
            return
        end

        if sub == "set" then
            local setTier = ctx.GetRequiredTier("playlist", "admin")
            if setTier == "public" then setTier = "admin" end
            if not ctx.HasTierPermission(senderCtx, setTier) then
                ctx.Whisper(senderCtx, "Permission denied: /playlist set requires Admin.")
                return
            end
            local target = args[2] and Core.Trim(table.concat(args, " ", 2)) or ""
            local resolvedKey = ResolvePlaylistKey(ctx, target)
            if not resolvedKey then
                ctx.Whisper(senderCtx, "Playlist '" .. target .. "' not found. Use /playlist list.")
                return
            end
            cfg.active_playlist = resolvedKey
            Maps.SavePlaylists(ctx)
            local resolved = Maps.ResolvePlaylistEntries(ctx, resolvedKey)
            ctx.Broadcast(string.format("Active playlist set to '%s' (%d maps).", resolvedKey, #resolved))
            return
        end

        if sub == "auto" then
            if not ctx.HasTierPermission(senderCtx, "host") then
                ctx.Whisper(senderCtx, "Permission denied: /playlist auto requires Host.")
                return
            end
            local mode = args[2] and Core.Trim(args[2]):lower() or ""
            if mode == "on" or mode == "enable" then
                cfg.auto_mode = "on"
            elseif mode == "vote" then
                cfg.auto_mode = "vote"
            elseif mode == "off" or mode == "disable" then
                cfg.auto_mode = "off"
            else
                ctx.Whisper(senderCtx, string.format("Current auto_mode=%s. Usage: /playlist auto <on|vote|off>", tostring(cfg.auto_mode or "off")))
                return
            end
            Maps.SavePlaylists(ctx)
            ctx.Broadcast("Playlist auto-rotation set to '" .. cfg.auto_mode .. "'.")
            return
        end

        if sub == "fastskip" then
            HandleFastSkipCommand(ctx, args[2], senderCtx)
            return
        end

        ctx.Whisper(senderCtx, "Usage: /playlist [list | set <name> | auto <on|vote|off> | fastskip <on_switch|always|off>]")
    end, {
        perm = "public",
        aliases = { "pl" },
        usage = "/playlist [list|set <name>|auto <on|vote|off>|fastskip <on_switch|always|off>]",
        desc = "Manage playlists, auto-rotation, and winner-screen skip",
        module = "maps",
    })

    ctx.RegisterCommand("fastskip", function(args, senderCtx)
        HandleFastSkipCommand(ctx, args[1], senderCtx)
    end, {
        perm = "host",
        usage = "/fastskip [on_switch|always|off]",
        desc = "Configure persistent Winner-Screen skip mode",
        module = "maps",
    })

    -- /nextmap [now] and /skipmap
    ctx.RegisterCommand("nextmap", function(args, senderCtx)
        local sub = args[1] and Core.Trim(args[1]):lower() or ""
        if sub == "now" or sub == "skip" then
            if not ctx.HasTierPermission(senderCtx, "admin") then
                ctx.Whisper(senderCtx, "Permission denied: /nextmap now requires Admin.")
                return
            end
            local ok, msg = Maps.AdvancePlaylist(ctx, 1, true)
            if not ok then ctx.Whisper(senderCtx, "nextmap failed: " .. tostring(msg)) end
            return
        end

        local item, plKey, nextPos, total = PeekNextPlaylistItem(ctx)
        if not item then
            ctx.Whisper(senderCtx, "Next map: <playlist empty>")
            return
        end
        local modeStr = item.mode or ctx.state.pending_next_mode or "current mode"
        ctx.Whisper(senderCtx, string.format("Next map [%s %d/%d]: %s (%s)",
            tostring(plKey), nextPos, total, tostring(item.map.name), tostring(modeStr)))
    end, {
        perm = "public",
        usage = "/nextmap [now]",
        desc = "Show next playlist map (Public) or advance immediately (Admin)",
        module = "maps",
    })

    ctx.RegisterCommand("skipmap", function(_, senderCtx)
        local ok, msg = Maps.AdvancePlaylist(ctx, 1, true)
        if not ok then ctx.Whisper(senderCtx, "skipmap failed: " .. tostring(msg)) end
    end, {
        perm = "admin",
        usage = "/skipmap",
        desc = "Immediately rotate to the next map in the active playlist",
        module = "maps",
        hide_in_remote_help = true,
    })

    -- /votemap [playlist|category]
    ctx.RegisterCommand("votemap", function(args, senderCtx)
        local target = (#args > 0) and Core.Trim(table.concat(args, " ")) or nil
        local ok, err = Maps.StartVote(ctx, target)
        if not ok then ctx.Whisper(senderCtx, "Vote failed: " .. tostring(err)) end
    end, {
        perm = "admin",
        usage = "/votemap [playlist|category]",
        desc = "Start a public map vote (Extend available in-match only)",
        module = "maps",
    })

    -- /vote <1-4|mapname|extend> and /1../4
    ctx.RegisterCommand("vote", function(args, senderCtx)
        if #args < 1 then
            local v = ctx.state.vote
            if not v or not v.active then
                ctx.Whisper(senderCtx, "No map vote is currently active.")
                return
            end
            local parts = {}
            for i, opt in ipairs(v.options or {}) do
                parts[#parts + 1] = string.format("/%d=%s", i, tostring(opt.label))
            end
            ctx.Whisper(senderCtx, "Active vote: " .. table.concat(parts, " | "))
            return
        end
        CastVote(ctx, table.concat(args, " "), senderCtx)
    end, {
        perm = "public",
        block_when_muted = true,
        usage = "/vote <1-4|name|extend>",
        desc = "Vote in the active map vote",
        module = "maps",
    })

    for slot = 1, 4 do
        local s = slot
        ctx.RegisterCommand(tostring(s), function(_, senderCtx)
            CastVote(ctx, s, senderCtx)
        end, {
            perm = "public",
            block_when_muted = true,
            hide_in_remote_help = true,
            usage = "/" .. tostring(s),
            desc = "Quick map vote slot " .. tostring(s),
            module = "maps",
        })
    end

    -- /rtv (/rockthevote)
    ctx.RegisterCommand("rtv", function(_, senderCtx)
        local hostCtx = ctx.Engine:GetHostContext(true)
        if hostCtx == "none" then
            ctx.Whisper(senderCtx, "RTV is only available in Custom Lobby or Match.")
            return
        end
        if ctx.state.vote and ctx.state.vote.active then
            ctx.Whisper(senderCtx, "A map vote is already active! Use /1-/4 to vote.")
            return
        end
        local now = os.clock()
        if now < (ctx.state.rtv_cooldown_until or 0) then
            local rem = math.ceil(ctx.state.rtv_cooldown_until - now)
            ctx.Whisper(senderCtx, string.format("RTV is on cooldown (%ds remaining).", rem))
            return
        end

        local vKey = GetVoterKey(senderCtx)
        local already = ctx.state.rtv_voters[vKey] == true
        ctx.state.rtv_voters[vKey] = true

        local rtvCount = 0
        for _ in pairs(ctx.state.rtv_voters) do rtvCount = rtvCount + 1 end
        local humans = ctx.GetHumanCount()
        local ratio = tonumber((ctx.config.maps or {}).rtv_ratio) or 0.6
        local minH = math.max(1, math.floor(tonumber((ctx.config.maps or {}).rtv_min_humans) or 1))
        local needed = math.max(minH, math.ceil(humans * ratio))

        if already and rtvCount < needed then
            ctx.Whisper(senderCtx, string.format("You already rocked the vote (%d/%d).", rtvCount, needed))
            return
        end

        ctx.Broadcast(string.format("%s wants to Rock The Vote! (%d/%d)",
            tostring(senderCtx and senderCtx.name or "Host"), rtvCount, needed))

        if rtvCount >= needed then
            ctx.state.rtv_voters = {}
            local cd = tonumber((ctx.config.maps or {}).rtv_cooldown_seconds) or 30
            ctx.state.rtv_cooldown_until = now + cd
            local okV, errV = Maps.StartVote(ctx, nil)
            if not okV then ctx.Broadcast("RTV vote failed: " .. tostring(errV)) end
        end
    end, {
        perm = "public",
        block_when_muted = true,
        aliases = { "rockthevote" },
        usage = "/rtv",
        desc = "Rock The Vote to trigger a map vote",
        module = "maps",
    })

    -- /nominate <mapname> (/nom)
    ctx.RegisterCommand("nominate", function(args, senderCtx)
        if #args < 1 then
            if #(ctx.state.nominations or {}) == 0 then
                ctx.Whisper(senderCtx, "No maps nominated yet. Usage: /nominate <mapname>")
            else
                local list = {}
                for _, n in ipairs(ctx.state.nominations) do
                    list[#list + 1] = string.format("%s (by %s)", n.map.name, n.by)
                end
                ctx.Whisper(senderCtx, "Nominated: " .. table.concat(list, ", "))
            end
            return
        end

        local q = Core.Trim(table.concat(args, " "))
        local entry = FindMapByQuery(ctx, q)
        if not entry then
            ctx.Whisper(senderCtx, "Map '" .. q .. "' not found.")
            return
        end

        local voterKey = GetVoterKey(senderCtx)
        local maxNom = math.max(1, math.floor(tonumber((ctx.config.maps or {}).max_nominations) or 3))
        local noms = ctx.state.nominations or {}

        -- Replace sender's previous nomination if any
        for i = #noms, 1, -1 do
            if noms[i].voter_key == voterKey then
                table.remove(noms, i)
            end
        end

        -- Avoid duplicate map nomination
        local mk = GetMapKey(entry)
        for _, n in ipairs(noms) do
            if GetMapKey(n.map) == mk then
                ctx.Whisper(senderCtx, "'" .. tostring(entry.name) .. "' is already nominated!")
                return
            end
        end

        if #noms >= maxNom then
            ctx.Whisper(senderCtx, string.format("Nomination list is full (max %d).", maxNom))
            return
        end

        noms[#noms + 1] = {
            voter_key = voterKey,
            by = tostring(senderCtx and senderCtx.name or "Host"),
            map = entry,
        }
        ctx.state.nominations = noms
        local customTag = IsCustomMapEntry(entry) and " [Custom]" or ""
        ctx.Broadcast(string.format("%s nominated '%s'%s for the next map vote (%d/%d).",
            tostring(senderCtx and senderCtx.name or "Host"),
            tostring(entry.name), customTag, #noms, maxNom))
    end, {
        perm = "public",
        block_when_muted = true,
        aliases = { "nom" },
        usage = "/nominate <mapname>",
        desc = "Nominate an official or custom map for the next /votemap",
        module = "maps",
    })

    -- /start
    ctx.RegisterCommand("start", function(_, senderCtx)
        local hostCtx = ctx.Engine:GetHostContext(true)
        if hostCtx == "lobby" then
            local ok, msg = Maps.StartLobbyMatch(ctx)
            if ok then
                ctx.Broadcast(msg)
            else
                ctx.Whisper(senderCtx, msg)
            end
        elseif hostCtx == "match" then
            local ok, msg = Maps.ShortenPreMatchTimer(ctx)
            if ok then
                ctx.Broadcast(msg)
            else
                ctx.Whisper(senderCtx, "Cannot /start: " .. tostring(msg))
            end
        else
            ctx.Whisper(senderCtx, "Must be Custom Lobby Leader or Match Host to use /start.")
        end
    end, {
        perm = "admin",
        usage = "/start",
        desc = "Start match from Custom Lobby or shorten Pre-Match countdown to 3s",
        module = "maps",
    })

    -- /restart
    ctx.RegisterCommand("restart", function(_, senderCtx)
        if not ctx.Engine:IsListenServerHost(true) then
            ctx.Whisper(senderCtx, "restart failed: Only the host can restart the match.")
            return
        end
        local gm = ctx.Engine:GetGameMode(true)
        if Core.IsValidObj(gm) then
            if Core.SafeCall(gm, "RestartGame") or Core.SafeCall(gm, "ResetLevel") then
                ctx.state.rtv_voters = {}
                ctx.Broadcast("Match restarted!")
                return
            end
        end
        ctx.Whisper(senderCtx, "restart failed: GameMode did not support RestartGame/ResetLevel.")
    end, {
        perm = "admin",
        usage = "/restart",
        desc = "Restart the active match",
        module = "maps",
    })

    -- /endmatch
    ctx.RegisterCommand("endmatch", function(_, senderCtx)
        if not ctx.Engine:IsListenServerHost(true) then
            ctx.Whisper(senderCtx, "endmatch failed: Only the host can end the match.")
            return
        end
        local autoMode = tostring((ctx.playlists_cfg and ctx.playlists_cfg.auto_mode) or "off"):lower()
        if autoMode == "on" then
            local ok, msg = Maps.AdvancePlaylist(ctx, 1, true)
            if ok then return end
        elseif autoMode == "vote" then
            ctx.state.auto_was_in_match = true
        end

        local okEnd, howEnd = Maps.EndCurrentMatchCleanly(ctx)
        if okEnd then
            ctx.Broadcast("Match ending (" .. tostring(howEnd) .. ").")
        else
            ctx.Whisper(senderCtx, "endmatch failed: " .. tostring(howEnd))
        end
    end, {
        perm = "host",
        usage = "/endmatch",
        desc = "Cleanly end match via ESM + GameFlow (auto-rotates if enabled)",
        module = "maps",
    })
end

return Maps
