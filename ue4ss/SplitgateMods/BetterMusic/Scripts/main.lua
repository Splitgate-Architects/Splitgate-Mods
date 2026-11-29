-- ============================================================================
-- BetterMusic (SplitgateMods) — Client-Side Custom Soundtrack Mod
-- Target: Splitgate 2 / Splitgate: Arena Reloaded (PortalWars2, UE 5.5.4)
--
-- Features (Step 2 — Playback, Subfolder Pack Auto-Scanner & JSON Layer):
--   1) Zero-Manual-Tracklist Subfolder Packs (`music/<PackName>/`, optional
--      `menu/` & `match/` subfolders), scanned ONCE at startup and cached in RAM.
--   2) Native in-process Windows Media Foundation DLL (`bettermusic_audio.dll`,
--      loaded via `package.loadlib` with zero UE4SS ABI coupling):
--        * Audio originates directly from `PortalWars2-Win64-Shipping.exe`
--          (captured by Discord Game Stream, OBS App Audio & Windows Mixer!)
--        * 0 FPS drops (dedicated STA audio thread), smooth 25 ms fades,
--          native .mp3/.wav/.flac/.m4a/.aac/.wma decode, auto-exits with game.
--   3) `classic` mode (Main Menu, Lobby, Post-Match; silent during active match)
--      & `modern` mode (continuous playback with `menu_volume`/`ingame_volume`,
--      optional `menu_packs`/`match_packs`, `menu/` & `match/` subfolders, and
--      smart `switch_track_on_match_start` transitions).
--   4) Featured / Signature Intro Track (`play_featured_track_first` +
--      `featured_track` + `featured_track_once_per_session`) + anti-repeat shuffle.
--   5) Surgical Vanilla Music Muting (Wwise `DebugMusic-Mute` + `stop_music` +
--      reversible `BP_Settings_Audio` Music Volume) — SFX/footsteps untouched!
--   6) Strict O(1) GameThread polling (`Core.LoopGameThread`, ZERO `FindAllOf`
--      in idle/gameplay loops).
--   7) Hotkeys (`N` skip, `F6` cycle pack, `F8` reload/rescan), O(1) Chat
--      Commands (`!music classic|modern|off|skip|pack|vol|packs|status|rescan`),
--      and Console Commands (`bettermusic_inspect`, `bettermusic_reload`, ...).
-- ============================================================================

local MOD_NAME = "BetterMusic"

local function BootstrapShared()
    local base = nil
    for entry in (package.path or ""):gmatch("[^;]+") do
        local norm = entry:gsub("\\", "/")
        local root = norm:match("^(.-/SplitgateMods)/" .. MOD_NAME .. "/[Ss]cripts/")
            or norm:match("^(.-/Mods)/" .. MOD_NAME .. "/[Ss]cripts/")
        if root and #root > 0 then base = root; break end
    end
    base = base or "SplitgateMods"
    package.path = base .. "/shared/?.lua;" .. base .. "/" .. MOD_NAME .. "/Scripts/?.lua;" .. (package.path or "")
    return base .. "/" .. MOD_NAME .. "/"
end

local MOD_DIR = BootstrapShared()
local MOD_DIR_WIN = MOD_DIR:gsub("/", "\\"):gsub("\\+$", "")
local RUNTIME_DIR = MOD_DIR .. "_runtime/"
local CMD_PATH = RUNTIME_DIR .. "cmd.txt"
local STATUS_PATH = RUNTIME_DIR .. "status.txt"
local TRACKS_PATH = RUNTIME_DIR .. "tracks.json"

local Core = require("sg2_core")

local function Log(msg)
    print("[" .. MOD_NAME .. "] " .. tostring(msg) .. "\n")
end

--------------------------------------------------------------------------------
-- 1. Configuration & Runtime State
--------------------------------------------------------------------------------

local DEFAULT_CONFIG = {
    enabled = true,
    mode = "classic", -- "classic" | "modern" | "off"
    active_packs = { "all" },
    menu_packs = {},  -- empty = inherit active_packs
    match_packs = {}, -- empty = inherit active_packs
    switch_track_on_match_start = true,
    menu_volume = 0.45,
    ingame_volume = 0.18,
    sync_master_volume = true,
    fade_ms = 600,
    play_during_loading = true,
    pause_instead_of_stop_in_classic = true,
    shuffle = true,
    play_featured_track_first = false,
    featured_track = "",
    featured_track_once_per_session = true,
    mute_vanilla_music = true,
    vanilla_mute_method = "both", -- "both" | "wwise" | "settings"
    enable_hotkeys = true,
    skip_hotkey = "N",
    cycle_pack_hotkey = "F6",
    reload_hotkey = "F8",
    chat_command_prefix = "!",
    show_now_playing_hud = true,
    show_ingame_track_toast = true,
    poll_interval_ms = 350,
    debug_logging = false,
}

local Config = {}
local ConfigRev = 0
local EngineCtx = Core.CreateEngineContext(Log)

-- Daemon IPC state
local Daemon = {
    started = false,
    ready = false,
    cmdSeq = 0,
    lastStatusSeq = 0,
    nextTrackId = 0,
    activeTrackId = 0,
    playbackState = "stopped", -- "stopped" | "playing" | "paused"
    manualPaused = false,
    currentVolSent = -1.0,
    startedAt = 0.0,
    lastRescanWaitAt = 0.0,
    lastStatusPollAt = 0.0,
    fnNotifyCmd = nil,
    fnHasStatusUpdate = nil,
    ramStatusPolling = false,
}

-- In-RAM Music Library (loaded ONCE from _runtime/tracks.json; zero gameplay disk I/O!)
local Library = {
    loaded = false,
    packs = {},        -- sorted array of pack names
    tracks = {},       -- flat array of all track records
    byPack = {},       -- packLower -> { name = realName, tracks = { ... } }
    byRelLower = {},   -- relLower -> track
    scannedAt = 0,
}

-- Playlist / Shuffle / Featured state
local Queue = {
    bag = {},
    bagIdx = 0,
    poolTag = "",
    packsKey = "",
    currentTrack = nil,
    lastPlayedRel = "",
    featuredPlayedSession = false,
    trackRev = 0,
}

-- O(1) Cached UE5 Pointers (Subsystems, Audio, SceneRoot, Chat)
local Cached = {
    subLib = nil,
    gameInstance = nil,
    gameFlowMgr = nil,
    loadingMgr = nil,
    musicSub = nil,
    akStatics = nil,
    debugMusicMute = nil,
    debugMusicNeutral = nil,
    audioMusicDef = nil,
    audioMusicValCDO = nil,
    audioMusicValLive = nil,
    audioMasterValCDO = nil,
    audioMasterValLive = nil,
    triedAudioSettingScan = false,

    -- SceneRoot cache (rebuilt ONLY when SceneRoot address changes!)
    rootAddr = "",
    root = nil,
    isFrontEnd = false,
    mainMenu = nil,
    playTab = nil,
    lobbyScene = nil,
    endOfMatchScene = nil,
    textChatVM = nil,

    -- Match Post-Match cache
    lastGsAddr = "",
    mvpComp = nil,

    -- PlayerDataSubsystem for O(1) in-match chat commands
    playerDataSub = nil,
    chatVmAddr = "",
    lastChatCount = 0,
    seenChatEntries = {},
}

-- Vanilla music mute state
local VanillaMute = {
    active = false,
    originalMusicVol = nil, -- saved before setting to 0 so !music off restores cleanly
    lastMasterScale = 1.0,
    lastAppliedGsAddr = "",
    lastMuteReapplyAt = -10.0,
}

-- Game state tracking
local CurrentGameState = "boot" -- "boot" | "loading" | "main_menu" | "lobby" | "in_match" | "post_match"
local LastNonLoadingState = "boot"
local LastHotkeyClock = {}

-- Shared state table for Step 3 (Now Playing HUD) & diagnostics
local SharedState = {
    version = "1.0.0",
    enabled = true,
    mode = "classic",
    game_state = "boot",
    playback_state = "stopped",
    active_packs = { "all" },
    current_track = nil,
    track_rev = 0,
    pack_count = 0,
    track_count = 0,
}
_G.SplitgateMods_BetterMusic = SharedState

local function DebugLog(msg)
    if Config.debug_logging then
        Log("[DEBUG] " .. tostring(msg))
    end
end

local function Clamp(v, lo, hi)
    local n = tonumber(v) or lo
    if n < lo then return lo end
    if n > hi then return hi end
    return n
end

local function NormalizeRelPath(p)
    if type(p) ~= "string" then return "" end
    local s = Core.Trim(p):gsub("\\", "/"):gsub("^/+", "")
    return s
end

local function NormalizeMode(m)
    local s = Core.Trim(tostring(m or "classic")):lower()
    if s == "modern" or s == "rl" or s == "rocket" or s == "continuous" then return "modern" end
    if s == "off" or s == "none" or s == "disabled" then return "off" end
    return "classic"
end

local function NormalizePacksArray(val, fallbackAll)
    if type(val) == "string" then
        val = { val }
    end
    if type(val) ~= "table" then
        return fallbackAll and { "all" } or {}
    end
    local out = {}
    for _, p in ipairs(val) do
        local t = Core.Trim(tostring(p or ""))
        if #t > 0 then out[#out + 1] = t end
    end
    if #out == 0 and fallbackAll then return { "all" } end
    return out
end

local function GetActivePacksArray()
    return NormalizePacksArray(Config.active_packs, true)
end

local function GetPacksForPool(poolFilter)
    if poolFilter == "match" then
        local mp = NormalizePacksArray(Config.match_packs, false)
        if #mp > 0 then return mp end
    elseif poolFilter == "menu" then
        local mp = NormalizePacksArray(Config.menu_packs, false)
        if #mp > 0 then return mp end
    end
    return GetActivePacksArray()
end

local function FormatActivePacksLabel(list)
    local ap = list or GetActivePacksArray()
    return table.concat(ap, ", ")
end

local function GetPacksKeyForPool(poolFilter)
    local ap = GetPacksForPool(poolFilter)
    local low = {}
    for _, p in ipairs(ap) do
        low[#low + 1] = p:lower()
    end
    table.sort(low)
    return (poolFilter or "shared") .. ":" .. table.concat(low, "|")
end

local function SyncSharedState()
    SharedState.enabled = (Config.enabled ~= false)
    SharedState.mode = NormalizeMode(Config.mode)
    SharedState.game_state = CurrentGameState
    SharedState.playback_state = Daemon.playbackState
    SharedState.active_packs = GetActivePacksArray()
    SharedState.current_track = Queue.currentTrack
    SharedState.track_rev = Queue.trackRev
    SharedState.pack_count = #Library.packs
    SharedState.track_count = #Library.tracks
end

local function LoadConfig()
    Config = Core.LoadJsonConfig(MOD_DIR .. "config.json", DEFAULT_CONFIG, Log)
    Config.mode = NormalizeMode(Config.mode)
    Config.active_packs = GetActivePacksArray()
    Config.menu_packs = NormalizePacksArray(Config.menu_packs, false)
    Config.match_packs = NormalizePacksArray(Config.match_packs, false)
    Config.menu_volume = Clamp(Config.menu_volume, 0.0, 1.0)
    Config.ingame_volume = Clamp(Config.ingame_volume, 0.0, 1.0)
    Config.fade_ms = math.floor(Clamp(Config.fade_ms, 0, 5000))
    ConfigRev = ConfigRev + 1
    SyncSharedState()
end

local function SaveConfig()
    local payload = {
        enabled = Config.enabled ~= false,
        mode = NormalizeMode(Config.mode),
        active_packs = GetActivePacksArray(),
        menu_packs = NormalizePacksArray(Config.menu_packs, false),
        match_packs = NormalizePacksArray(Config.match_packs, false),
        switch_track_on_match_start = Config.switch_track_on_match_start ~= false,
        menu_volume = Clamp(Config.menu_volume, 0.0, 1.0),
        ingame_volume = Clamp(Config.ingame_volume, 0.0, 1.0),
        sync_master_volume = Config.sync_master_volume ~= false,
        fade_ms = math.floor(Clamp(Config.fade_ms, 0, 5000)),
        play_during_loading = Config.play_during_loading ~= false,
        pause_instead_of_stop_in_classic = Config.pause_instead_of_stop_in_classic ~= false,
        shuffle = Config.shuffle ~= false,
        play_featured_track_first = Config.play_featured_track_first == true,
        featured_track = tostring(Config.featured_track or ""),
        featured_track_once_per_session = Config.featured_track_once_per_session ~= false,
        mute_vanilla_music = Config.mute_vanilla_music ~= false,
        vanilla_mute_method = tostring(Config.vanilla_mute_method or "both"),
        enable_hotkeys = Config.enable_hotkeys ~= false,
        skip_hotkey = tostring(Config.skip_hotkey or "N"),
        cycle_pack_hotkey = tostring(Config.cycle_pack_hotkey or "F6"),
        reload_hotkey = tostring(Config.reload_hotkey or "F8"),
        chat_command_prefix = tostring(Config.chat_command_prefix or "!"),
        show_now_playing_hud = Config.show_now_playing_hud ~= false,
        show_ingame_track_toast = Config.show_ingame_track_toast ~= false,
        poll_interval_ms = math.floor(Clamp(Config.poll_interval_ms, 150, 2000)),
        debug_logging = Config.debug_logging == true,
    }
    local ok, err = Core.WriteJsonFile(MOD_DIR .. "config.json", payload)
    if not ok then
        Log("WARNING: Failed saving config.json: " .. tostring(err))
    end
end

--------------------------------------------------------------------------------
-- 2. Native In-Process Audio DLL IPC (Discord/OBS/Mixer Game-Audio Native!)
--------------------------------------------------------------------------------

local function SendDaemonCommand(cmdName, ...)
    if not Daemon.started then return false end
    Daemon.cmdSeq = Daemon.cmdSeq + 1
    local parts = { tostring(Daemon.cmdSeq), tostring(cmdName) }
    local args = { ... }
    for i = 1, #args do
        local s = tostring(args[i] or ""):gsub("[\r\n]", " ")
        parts[#parts + 1] = s
    end
    local line = table.concat(parts, "|") .. "\n"
    local ok = Core.WriteFile(CMD_PATH, line)
    if ok then
        Daemon.lastStatusPollAt = 0.0
        if Daemon.fnNotifyCmd then
            pcall(Daemon.fnNotifyCmd)
        end
        DebugLog("IPC -> " .. Core.Trim(line))
    end
    return ok
end

local function StartAudioDaemon()
    if Daemon.started then return end
    local dllPath = MOD_DIR_WIN .. "\\bettermusic_audio.dll"
    if not Core.FileExists(MOD_DIR .. "bettermusic_audio.dll") then
        Log("ERROR: Missing bettermusic_audio.dll in " .. MOD_DIR)
        return
    end

    Daemon.lastStatusSeq = 0
    Daemon.ready = false
    Daemon.started = true
    Daemon.startedAt = os.clock()
    Daemon.lastBootstrapPingAt = 0.0
    Daemon.fnNotifyCmd = nil
    Daemon.fnHasStatusUpdate = nil
    Daemon.ramStatusPolling = false

    -- Clear stale status.txt from previous game sessions BEFORE starting the DLL
    -- so PollDaemonStatus() can never latch onto an old high sequence number and ignore 1|READY!
    pcall(os.remove, STATUS_PATH)
    if Core.FileExists(STATUS_PATH) then
        Core.WriteFile(STATUS_PATH, "")
    end

    -- Seed cmdSeq strictly higher than any previous cmd.txt (works for BOTH cold boot AND Lua hot-reload!)
    local oldCmd = Core.ReadFile(CMD_PATH)
    if type(oldCmd) == "string" then
        local prevSeq = tonumber(oldCmd:match("^(%d+)|"))
        if prevSeq and prevSeq >= Daemon.cmdSeq then
            Daemon.cmdSeq = prevSeq + 1
        end
    end
    pcall(os.remove, CMD_PATH)

    local okLoad, startFn, loadErr = pcall(package.loadlib, dllPath, "bm_start")
    if not okLoad or type(startFn) ~= "function" then
        Log("ERROR: Could not load bettermusic_audio.dll (" .. tostring(loadErr or startFn) .. ")")
        Daemon.started = false
        return
    end

    -- Bind optional zero-Lua-ABI RAM IPC exports (instant cmd wakeup + zero-disk-I/O status polling)
    local okN, fnNotify = pcall(package.loadlib, dllPath, "bm_notify_cmd")
    if okN and type(fnNotify) == "function" then
        Daemon.fnNotifyCmd = fnNotify
    end
    local okH, fnHas = pcall(package.loadlib, dllPath, "bm_has_status_update")
    local okT, fnT = pcall(package.loadlib, dllPath, "bm_ram_test_true")
    local okF, fnF = pcall(package.loadlib, dllPath, "bm_ram_test_false")
    if okH and type(fnHas) == "function" and okT and type(fnT) == "function" and okF and type(fnF) == "function" then
        local ok1, r1 = pcall(fnT, true)
        local ok2, r2 = pcall(fnF, true)
        if ok1 and r1 == true and ok2 and r2 == nil then
            Daemon.fnHasStatusUpdate = fnHas
            Daemon.ramStatusPolling = true
        end
    end

    local okStart, startErr = pcall(startFn)
    if okStart then
        Log("Started native in-process audio engine (bettermusic_audio.dll -> Splitgate 2 audio stream, ramIPC="
            .. tostring(Daemon.ramStatusPolling) .. ", eventWake=" .. tostring(Daemon.fnNotifyCmd ~= nil) .. ").")
    else
        Log("ERROR: bm_start() failed: " .. tostring(startErr))
        Daemon.started = false
    end
end

local function ParseTrackDisplayFallback(baseName)
    local clean = Core.Trim(tostring(baseName or ""))
    clean = clean:gsub("^%d%d?%d?[%.%)%s_%-]+", "")
    local artist, title = clean:match("^(.-)%s+%-%s+(.+)$")
    if artist and title then
        artist = Core.Trim(artist:gsub("_", " "))
        title = Core.Trim(title:gsub("_", " "))
        return artist, title, "♪ " .. artist .. " – " .. title
    end
    title = Core.Trim(clean:gsub("_", " "))
    return "", title, "♪ " .. title
end

local function LoadTracksIndexFromDisk()
    local data, err = Core.ReadJsonFile(TRACKS_PATH)
    if type(data) ~= "table" then
        DebugLog("tracks.json not ready yet: " .. tostring(err))
        return false
    end

    local rawTracks = data.tracks
    -- PowerShell ConvertTo-Json turns a single-element array into a single object in PS 5.1; handle both!
    if type(rawTracks) == "table" and rawTracks.path ~= nil then
        rawTracks = { rawTracks }
    elseif type(rawTracks) ~= "table" then
        rawTracks = {}
    end

    local newTracks = {}
    local newByPack = {}
    local newByRel = {}
    local packNamesSet = {}
    local packNames = {}

    for _, t in ipairs(rawTracks) do
        if type(t) == "table" and type(t.path) == "string" and #t.path > 0 then
            local pack = Core.Trim(tostring(t.pack or "Default"))
            if #pack == 0 then pack = "Default" end
            local pool = Core.Trim(tostring(t.pool or "shared")):lower()
            if pool ~= "menu" and pool ~= "match" then pool = "shared" end
            local rel = NormalizeRelPath(t.rel or t.filename or t.path)
            local artist = tostring(t.artist or "")
            local title = tostring(t.title or "")
            local display = tostring(t.display or "")
            if #display == 0 then
                artist, title, display = ParseTrackDisplayFallback(t.filename or rel)
            end

            local rec = {
                pack = pack,
                pack_lower = pack:lower(),
                pool = pool,
                rel = rel,
                rel_lower = rel:lower(),
                path = t.path,
                filename = tostring(t.filename or ""),
                artist = artist,
                title = title,
                display = display,
            }
            newTracks[#newTracks + 1] = rec
            newByRel[rec.rel_lower] = rec

            if not newByPack[rec.pack_lower] then
                newByPack[rec.pack_lower] = { name = pack, tracks = {} }
            end
            local bucket = newByPack[rec.pack_lower].tracks
            bucket[#bucket + 1] = rec

            if not packNamesSet[rec.pack_lower] then
                packNamesSet[rec.pack_lower] = true
                packNames[#packNames + 1] = pack
            end
        end
    end

    table.sort(packNames, function(a, b) return a:lower() < b:lower() end)

    Library.loaded = true
    Library.packs = packNames
    Library.tracks = newTracks
    Library.byPack = newByPack
    Library.byRelLower = newByRel
    Library.scannedAt = tonumber(data.scanned_at) or os.time()

    -- Invalidate shuffle bag on rescan
    Queue.bag = {}
    Queue.bagIdx = 0
    Queue.packsKey = ""
    SyncSharedState()

    if #newTracks == 0 then
        Log("Music scan complete: 0 audio files found in SplitgateMods/BetterMusic/music/. Drop .mp3 packs into subfolders (e.g. music/Splitgate 1/) and run '!music rescan' or press " .. tostring(Config.reload_hotkey or "F8") .. ".")
    else
        local summary = {}
        for _, pn in ipairs(packNames) do
            local b = newByPack[pn:lower()]
            summary[#summary + 1] = string.format("%s (%d)", pn, b and #b.tracks or 0)
        end
        Log(string.format("Cached %d track(s) across %d pack(s) in RAM: %s",
            #newTracks, #packNames, table.concat(summary, ", ")))
    end
    return true
end

--------------------------------------------------------------------------------
-- 3. Playlist, Active Packs, Featured-First & Anti-Repeat Shuffle Logic
--------------------------------------------------------------------------------

local function ResolveFeaturedTrack()
    if Config.play_featured_track_first ~= true then return nil end
    local want = NormalizeRelPath(Config.featured_track or ""):lower()
    if #want == 0 then return nil end

    -- 1) Exact relative path match (e.g. "Splitgate 2/Community_Remix.mp3")
    if Library.byRelLower[want] then
        return Library.byRelLower[want]
    end

    -- 2) Extension-insensitive / filename fallback match
    local wantNoExt = want:gsub("%.[^/%.]+$", "")
    for _, t in ipairs(Library.tracks) do
        local relNoExt = t.rel_lower:gsub("%.[^/%.]+$", "")
        local fnLow = t.filename:lower()
        if relNoExt == wantNoExt or fnLow == want or fnLow == wantNoExt or t.rel_lower:sub(-(#want + 1)) == ("/" .. want) then
            return t
        end
    end
    return nil
end

local function CollectEligibleTracks(poolFilter)
    if #Library.tracks == 0 then return {}, false end

    local activePacks = GetPacksForPool(poolFilter)
    local useAll = false
    local allowedSet = {}
    for _, p in ipairs(activePacks) do
        local low = p:lower()
        if low == "all" or low == "*" then
            useAll = true
            break
        end
        allowedSet[low] = true
    end

    local packMatches = {}
    for _, t in ipairs(Library.tracks) do
        if useAll or allowedSet[t.pack_lower] then
            packMatches[#packMatches + 1] = t
        end
    end

    -- If user configured a pack name that doesn't exist yet, fall back to all tracks so music still works
    if #packMatches == 0 and not useAll then
        DebugLog("Active packs '" .. FormatActivePacksLabel(activePacks) .. "' matched 0 tracks; falling back to all packs.")
        packMatches = Library.tracks
    end

    if poolFilter ~= "menu" and poolFilter ~= "match" then
        return packMatches, false
    end

    local dedicated = {}
    local poolMatches = {}
    for _, t in ipairs(packMatches) do
        if t.pool == poolFilter then
            dedicated[#dedicated + 1] = t
            poolMatches[#poolMatches + 1] = t
        elseif t.pool == "shared" then
            poolMatches[#poolMatches + 1] = t
        end
    end

    -- Graceful fallback if a pack only has menu/ tracks while in match (or vice versa)
    if #poolMatches > 0 then
        return poolMatches, (#dedicated > 0)
    end
    return packMatches, false
end

local function IsTrackAllowedForPool(track, poolFilter)
    if not track then return false end
    local eligible = CollectEligibleTracks(poolFilter)
    for _, t in ipairs(eligible) do
        if t.rel_lower == track.rel_lower then
            return true
        end
    end
    return false
end

local function HasDedicatedPoolOrPacks(poolFilter)
    if poolFilter == "match" and #NormalizePacksArray(Config.match_packs, false) > 0 then
        return true
    end
    if poolFilter == "menu" and #NormalizePacksArray(Config.menu_packs, false) > 0 then
        return true
    end
    local _, hasDedicated = CollectEligibleTracks(poolFilter)
    return hasDedicated
end

local function ShuffleListInPlace(list)
    for i = #list, 2, -1 do
        local j = math.random(1, i)
        list[i], list[j] = list[j], list[i]
    end
end

local function RebuildShuffleBag(poolFilter, excludeRelLower)
    local eligible = CollectEligibleTracks(poolFilter)
    local bag = {}
    for _, t in ipairs(eligible) do
        if not excludeRelLower or t.rel_lower ~= excludeRelLower or #eligible == 1 then
            bag[#bag + 1] = t
        end
    end

    if Config.shuffle ~= false and #bag > 1 then
        ShuffleListInPlace(bag)
        -- Avoid repeating the song that just finished at the boundary of a reshuffle
        if #Queue.lastPlayedRel > 0 and bag[1] and bag[1].rel_lower == Queue.lastPlayedRel then
            local swapIdx = math.random(2, #bag)
            bag[1], bag[swapIdx] = bag[swapIdx], bag[1]
        end
    end

    Queue.bag = bag
    Queue.bagIdx = 0
    Queue.poolTag = poolFilter or "shared"
    Queue.packsKey = GetPacksKeyForPool(poolFilter)
end

local function PickNextTrack(poolFilter, isInitialStart)
    if #Library.tracks == 0 then return nil end

    -- 1) Optional Featured / Signature Intro Track on startup
    if isInitialStart and Config.play_featured_track_first == true then
        local allowFeatured = (Config.featured_track_once_per_session == false) or (not Queue.featuredPlayedSession)
        if allowFeatured then
            local feat = ResolveFeaturedTrack()
            if feat then
                Queue.featuredPlayedSession = true
                -- Pre-build the following shuffle bag excluding the featured track so it never repeats immediately
                RebuildShuffleBag(poolFilter, feat.rel_lower)
                Log("Playing featured signature track first: " .. feat.display .. " [" .. feat.pack .. "]")
                return feat
            else
                Log("WARNING: featured_track '" .. tostring(Config.featured_track) .. "' not found in music/ library.")
            end
        end
    end

    local curPacksKey = GetPacksKeyForPool(poolFilter)
    if Queue.packsKey ~= curPacksKey or Queue.poolTag ~= (poolFilter or "shared") or Queue.bagIdx >= #Queue.bag then
        RebuildShuffleBag(poolFilter, nil)
    end

    if #Queue.bag == 0 then return nil end
    Queue.bagIdx = Queue.bagIdx + 1
    return Queue.bag[Queue.bagIdx]
end

--------------------------------------------------------------------------------
-- 4. O(1) Engine Subsystems, Vanilla Music Muting & Master Volume Sync
--------------------------------------------------------------------------------

local function GetSubsystemLib()
    if Core.IsValidObj(Cached.subLib) then return Cached.subLib end
    local ok, lib = pcall(StaticFindObject, "/Script/Engine.Default__SubsystemBlueprintLibrary")
    if ok and Core.IsValidObj(lib) then
        Cached.subLib = lib
        return lib
    end
    return nil
end

local function GetGameInstanceO1()
    if Core.IsValidObj(Cached.gameInstance) then return Cached.gameInstance end
    local lp = Core.GetLocalPlayer(false, Log)
    if Core.IsValidObj(lp) then
        local gi = Core.SafeGet(lp, "GameInstance")
        if Core.IsValidObj(gi) then
            Cached.gameInstance = gi
            return gi
        end
    end
    local pc = Core.GetLocalPlayerController(false, Log)
    local gsLib = EngineCtx:GetGameplayStatics()
    if Core.IsValidObj(gsLib) and Core.IsValidObj(pc) then
        local ok, gi = Core.SafeCall(gsLib, "GetGameInstance", pc)
        if ok and Core.IsValidObj(gi) then
            Cached.gameInstance = gi
            return gi
        end
    end
    return nil
end

local function GetGameInstanceSubsystemO1(cacheField, classPath)
    if Core.IsValidObj(Cached[cacheField]) then return Cached[cacheField] end
    local subLib = GetSubsystemLib()
    local ctx = Core.GetLocalPlayerController(false) or GetGameInstanceO1()
    if not Core.IsValidObj(subLib) or not Core.IsValidObj(ctx) then return nil end
    local okC, cls = pcall(StaticFindObject, classPath)
    if not (okC and Core.IsValidObj(cls)) then return nil end
    local okS, sub = Core.SafeCall(subLib, "GetGameInstanceSubsystem", ctx, cls)
    if okS and Core.IsValidObj(sub) then
        Cached[cacheField] = sub
        return sub
    end
    return nil
end

local function ResolveAudioAssetsO1()
    if not Core.IsValidObj(Cached.akStatics) then
        local ok, obj = pcall(StaticFindObject, "/Script/AkAudio.Default__AkGameplayStatics")
        if ok and Core.IsValidObj(obj) then Cached.akStatics = obj end
    end
    if not Core.IsValidObj(Cached.debugMusicMute) then
        local ok, obj = pcall(StaticFindObject, "/Game/Audio/WwiseAudio/States/Default_Work_Unit/DebugMixStates/DebugMusic/DebugMusic-Mute.DebugMusic-Mute")
        if ok and Core.IsValidObj(obj) then Cached.debugMusicMute = obj end
    end
    if not Core.IsValidObj(Cached.debugMusicNeutral) then
        local ok, obj = pcall(StaticFindObject, "/Game/Audio/WwiseAudio/States/Default_Work_Unit/DebugMixStates/DebugMusic/DebugMusic-Neutral.DebugMusic-Neutral")
        if ok and Core.IsValidObj(obj) then Cached.debugMusicNeutral = obj end
    end
    if not Core.IsValidObj(Cached.audioMusicDef) then
        local ok, obj = pcall(StaticFindObject, "/Game/Settings/Audio/BP_Settings_Audio.Default__BP_Settings_Audio_C:Music Volume Setting")
        if ok and Core.IsValidObj(obj) then Cached.audioMusicDef = obj end
    end
    if not Core.IsValidObj(Cached.audioMusicValCDO) then
        local ok, obj = pcall(StaticFindObject, "/Game/Settings/Audio/BP_Settings_Audio.Default__BP_Settings_Audio_C:Music Volume Setting.Music Volume")
        if ok and Core.IsValidObj(obj) then Cached.audioMusicValCDO = obj end
    end
    if not Core.IsValidObj(Cached.audioMasterValCDO) then
        local ok, obj = pcall(StaticFindObject, "/Game/Settings/Audio/BP_Settings_Audio.Default__BP_Settings_Audio_C:Master Volume Setting.Master Volume")
        if ok and Core.IsValidObj(obj) then Cached.audioMasterValCDO = obj end
    end
end

--- One-time menu-only lookup for live `/Engine/Transient.BP_Settings_Audio_C` numeric values
--- (STRICTLY skipped during active gameplay, identical to BetterFOV!).
local function EnsureLiveAudioSettingValues(allowScan)
    if Core.IsValidObj(Cached.audioMusicValLive) and Core.IsValidObj(Cached.audioMasterValLive) then
        return
    end
    if not allowScan or Cached.triedAudioSettingScan then return end
    if CurrentGameState == "in_match" then return end

    Cached.triedAudioSettingScan = true
    local okAll, objs = pcall(FindAllOf, "Core1047SettingValue_Numeric")
    if okAll and type(objs) == "table" then
        for _, obj in ipairs(objs) do
            if Core.IsValidObj(obj) then
                local full = Core.GetObjFullName(obj)
                if full:find("/Engine/Transient.", 1, true) and full:find("BP_Settings_Audio", 1, true) then
                    if full:find("Music Volume", 1, true) then
                        Cached.audioMusicValLive = obj
                        DebugLog("Cached live Music Volume setting: " .. full)
                    elseif full:find("Master Volume", 1, true) then
                        Cached.audioMasterValLive = obj
                        DebugLog("Cached live Master Volume setting: " .. full)
                    end
                end
            end
        end
    end
end

local function ReadMasterVolumeScaleO1()
    if Config.sync_master_volume == false then return 1.0 end
    local masterObj = Core.IsValidObj(Cached.audioMasterValLive) and Cached.audioMasterValLive or Cached.audioMasterValCDO
    if not Core.IsValidObj(masterObj) then return VanillaMute.lastMasterScale end

    local val = Core.SafeGet(masterObj, "Value")
    local maxV = Core.SafeGet(masterObj, "MaxValue")
    if type(val) == "number" then
        local denom = (type(maxV) == "number" and maxV > 1.5) and maxV or ((val > 1.5) and 100.0 or 1.0)
        local scale = Clamp(val / denom, 0.0, 1.0)
        VanillaMute.lastMasterScale = scale
        return scale
    end
    return VanillaMute.lastMasterScale
end

local function StopVanillaMusicSubsystemEvent()
    local mSub = GetGameInstanceSubsystemO1("musicSub", "/Script/PortalWarsAudio.PortalWarsMusicSubsystem")
    if not Core.IsValidObj(mSub) then return false end
    local akComp = Core.SafeGet(mSub, "AudioComponent")
    local stopEv = Core.SafeGet(mSub, "MusicStopEvent")
    if Core.IsValidObj(akComp) and Core.IsValidObj(stopEv) then
        local ok = Core.SafeCall(akComp, "PostAkEvent", stopEv, 0, nil, "")
        if not ok then
            ok = Core.SafeCall(akComp, "PostAkEvent", stopEv)
        end
        if not ok then
            ok = Core.SafeCall(akComp, "Stop")
        end
        return ok == true
    elseif Core.IsValidObj(akComp) then
        return Core.SafeCall(akComp, "Stop") == true
    end
    return false
end

local function ApplyVanillaMusicMute(shouldMute, reason)
    if Config.mute_vanilla_music == false then
        shouldMute = false
    end

    ResolveAudioAssetsO1()
    local method = Core.Trim(tostring(Config.vanilla_mute_method or "both")):lower()
    local useWwise = (method == "both" or method == "wwise" or method == "auto")
    local useSettings = (method == "both" or method == "settings" or method == "auto")

    local lp = Core.GetLocalPlayer(false)

    -- 1) Wwise DebugMusic Mix State + Stop Event
    if useWwise then
        if Core.IsValidObj(Cached.akStatics) then
            if shouldMute then
                if Core.IsValidObj(Cached.debugMusicMute) then
                    Core.SafeCall(Cached.akStatics, "SetState", Cached.debugMusicMute, FName("DebugMusic"), FName("Mute"))
                else
                    Core.SafeCall(Cached.akStatics, "SetState", nil, FName("DebugMusic"), FName("Mute"))
                end
            else
                if Core.IsValidObj(Cached.debugMusicNeutral) then
                    Core.SafeCall(Cached.akStatics, "SetState", Cached.debugMusicNeutral, FName("DebugMusic"), FName("Neutral"))
                else
                    Core.SafeCall(Cached.akStatics, "SetState", nil, FName("DebugMusic"), FName("Neutral"))
                end
            end
        end
        if shouldMute then
            StopVanillaMusicSubsystemEvent()
        end
    end

    -- 2) Native BP_Settings_Audio Music Volume (reversible on !music off)
    if useSettings and Core.IsValidObj(Cached.audioMusicDef) and Core.IsValidObj(lp) then
        local targetValObj = Core.IsValidObj(Cached.audioMusicValLive) and Cached.audioMusicValLive or Cached.audioMusicValCDO
        if Core.IsValidObj(targetValObj) then
            if shouldMute then
                local curV = Core.SafeGet(targetValObj, "Value")
                if VanillaMute.originalMusicVol == nil and type(curV) == "number" and curV > 0.01 then
                    VanillaMute.originalMusicVol = curV
                end
                if type(curV) ~= "number" or curV > 0.01 then
                    Core.SafeSet(targetValObj, "Value", 0.0)
                    Core.SafeCall(Cached.audioMusicDef, "ApplySettingsValue", lp, targetValObj)
                end
            else
                if VanillaMute.originalMusicVol ~= nil then
                    Core.SafeSet(targetValObj, "Value", VanillaMute.originalMusicVol)
                    Core.SafeCall(Cached.audioMusicDef, "ApplySettingsValue", lp, targetValObj)
                end
            end
        end
    end

    if VanillaMute.active ~= shouldMute then
        VanillaMute.active = shouldMute
        Log(string.format("Vanilla music %s (%s, method=%s).",
            shouldMute and "MUTED" or "RESTORED", tostring(reason or "auto"), method))
    end
    VanillaMute.lastMuteReapplyAt = os.clock()
end

--------------------------------------------------------------------------------
-- 5. Strict O(1) Game State Detection (boot / loading / main_menu / lobby / in_match / post_match)
--------------------------------------------------------------------------------

local VIS_COLLAPSED = 1
local VIS_HIDDEN    = 2

local function IsWidgetVisible(w)
    if not Core.IsValidObj(w) then return false end
    local okV, vis = Core.SafeCall(w, "GetVisibility")
    if okV and type(vis) == "number" then
        return vis ~= VIS_COLLAPSED and vis ~= VIS_HIDDEN
    end
    local prop = Core.SafeGet(w, "Visibility")
    if type(prop) == "number" then
        return prop ~= VIS_COLLAPSED and prop ~= VIS_HIDDEN
    end
    return true
end

local function ResetSceneCache()
    Cached.rootAddr = ""
    Cached.root = nil
    Cached.isFrontEnd = false
    Cached.mainMenu = nil
    Cached.playTab = nil
    Cached.lobbyScene = nil
    Cached.endOfMatchScene = nil
    Cached.textChatVM = nil
end

local function RebuildSceneCache(root, hudFull)
    ResetSceneCache()
    Cached.rootAddr = Core.GetAddressKey(root)
    Cached.root = root
    Cached.isFrontEnd = (hudFull:find("HUD_FrontEnd", 1, true) ~= nil)
        or (hudFull:find("FrontEndHUD", 1, true) ~= nil)

    local seen = {}
    local function VisitScene(scene, depth)
        if depth > 4 or not Core.IsValidObj(scene) or Core.IsCDO(scene) then return end
        local k = Core.GetAddressKey(scene)
        if seen[k] then return end
        seen[k] = true

        local sFull = Core.GetObjFullName(scene)
        if sFull:find("WBP_S_MainMenu_C", 1, true) then
            Cached.mainMenu = scene
            local chatW = Core.SafeGet(scene, "WBP_TextChat")
            if Core.IsValidObj(chatW) then
                local cvm = Core.SafeGet(chatW, "DataContext")
                if Core.IsValidObj(cvm) then Cached.textChatVM = cvm end
            end
        elseif sFull:find("WBP_S_InGameTextChat_C", 1, true) then
            local chatW = Core.SafeGet(scene, "TextChatWidget")
            if Core.IsValidObj(chatW) then
                local cvm = Core.SafeGet(chatW, "DataContext")
                if Core.IsValidObj(cvm) then Cached.textChatVM = cvm end
            end
        elseif sFull:find("SBP_PlayTab_C", 1, true) then
            Cached.playTab = scene
            local lw = Core.SafeGet(scene, "SBP_Lobby")
            if Core.IsValidObj(lw) then Cached.lobbyScene = lw end
        elseif sFull:find("SBP_Lobby", 1, true) or sFull:find("CustomLobby", 1, true) then
            Cached.lobbyScene = scene
        elseif sFull:find("EndOfMatch", 1, true) or sFull:find("PostMatch", 1, true) then
            Cached.endOfMatchScene = scene
        end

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
                local stacksArr = Core.SafeGet(layer, "SortedSceneStacks")
                if stacksArr then
                    for _, stack in ipairs(Core.SnapshotTArray(stacksArr)) do
                        if Core.IsValidObj(stack) then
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
end

local function DetectGameStateO1()
    -- 1) O(1) LoadingScreenManager check
    local lsm = GetGameInstanceSubsystemO1("loadingMgr", "/Script/CommonLoadingScreen.LoadingScreenManager")
    if Core.IsValidObj(lsm) then
        local okLS, showing = Core.SafeCall(lsm, "GetLoadingScreenDisplayStatus")
        if okLS and showing == true then
            return "loading"
        end
    end

    local pc = Core.GetLocalPlayerController(false, Log)
    if not Core.IsValidObj(pc) then
        return (LastNonLoadingState == "boot") and "boot" or "loading"
    end

    local hud = Core.SafeGet(pc, "MyHUD")
    if not Core.IsValidObj(hud) then
        return (LastNonLoadingState == "boot") and "boot" or "loading"
    end

    -- Refresh cached SceneRoot pointers ONLY when SceneRoot address changes (O(1) steady-state!)
    local sm = Core.SafeGet(hud, "SceneManager")
    local root = Core.IsValidObj(sm) and Core.SafeGet(sm, "SceneRoot") or nil
    if Core.IsValidObj(root) then
        local rAddr = Core.GetAddressKey(root)
        if rAddr ~= Cached.rootAddr then
            RebuildSceneCache(root, Core.GetObjFullName(hud))
            Core.RunLuaGC(false)
            DebugLog("SceneRoot changed -> rebuilt O(1) scene cache (isFrontEnd=" .. tostring(Cached.isFrontEnd) .. ")")
        end
    end

    -- 2) Check Match GameState (O(1) via GameplayStatics:GetGameState(pc); GetGameState already guarantees Score >= 50)
    local gs = EngineCtx:GetGameState(false)
    local isMatchGS = Core.IsValidObj(gs)
    if isMatchGS then
        local gsAddr = Core.GetAddressKey(gs)
        if gsAddr ~= Cached.lastGsAddr then
            Cached.lastGsAddr = gsAddr
            Cached.mvpComp = nil
            Core.RunLuaGC(false)
        end

        -- 2a) Post-Match check via CurrentExperienceBlock tag (proven in BetterUI stats_tracker.lua!)
        local expTagObj = Core.SafeGet(gs, "CurrentExperienceBlock")
        local expTag = expTagObj and Core.ToLuaString(Core.SafeGet(expTagObj, "TagName")):lower() or ""
        if expTag:find("postgame", 1, true)
            or expTag:find("endofmatch", 1, true)
            or expTag:find("gameover", 1, true)
            or expTag:find("matchover", 1, true)
        then
            return "post_match"
        end

        -- 2b) Post-Match check via cached GF1047ScoreMVPComponent
        if Cached.mvpComp == nil then
            Cached.mvpComp = false
            local okCls, mvpClass = pcall(StaticFindObject, "/Script/GameFramework1047.GF1047ScoreMVPComponent")
            if okCls and Core.IsValidObj(mvpClass) then
                local okM, comp = Core.SafeCall(gs, "GetComponentByClass", mvpClass)
                if okM and Core.IsValidObj(comp) then
                    Cached.mvpComp = comp
                end
            end
        end
        if Core.IsValidObj(Cached.mvpComp) and Core.IsValidObj(Core.SafeGet(Cached.mvpComp, "MVPSelectedPlayerState")) then
            return "post_match"
        end

        -- 2c) Post-Match check via visible EndOfMatch / PostMatch UI scene
        if Core.IsValidObj(Cached.endOfMatchScene) and IsWidgetVisible(Cached.endOfMatchScene) then
            return "post_match"
        end

        return "in_match"
    end

    -- Clear match-only caches when back in FrontEnd
    if Cached.lastGsAddr ~= "" then
        Cached.lastGsAddr = ""
        Cached.mvpComp = nil
    end

    -- 3) FrontEnd: Distinguish boot vs main_menu vs lobby
    local gfm = GetGameInstanceSubsystemO1("gameFlowMgr", "/Script/PortalWarsCore.PortalWarsGameFlowManager")
    local flowState = Core.IsValidObj(gfm) and tonumber(Core.SafeGet(gfm, "GameFlowState")) or nil

    -- EPortalWarsGameFlowState: Lobby=9, OutOfSession=8, Login=1, InGame=10, PracticeRange=6, Race=7
    if flowState == 9 then
        return "lobby"
    end

    if Cached.isFrontEnd then
        -- Check SBP_PlayTab_C -> PlayTabSwitcher (0=HomeScreen, 1=Lobby) — proven in BetterChat!
        if Core.IsValidObj(Cached.playTab) and IsWidgetVisible(Cached.playTab) then
            local switcher = Core.SafeGet(Cached.playTab, "PlayTabSwitcher")
            if Core.IsValidObj(switcher) then
                local okIdx, idx = Core.SafeCall(switcher, "GetActiveWidgetIndex")
                if okIdx and idx == 1 then
                    return "lobby"
                end
            end
        end
        if Core.IsValidObj(Cached.lobbyScene) and IsWidgetVisible(Cached.lobbyScene) then
            return "lobby"
        end
        if Core.IsValidObj(Cached.mainMenu) then
            return "main_menu"
        end
        -- FrontEnd HUD exists during login/bootflow
        return (flowState == 8) and "main_menu" or "boot"
    end

    return (LastNonLoadingState == "boot") and "boot" or "loading"
end

--------------------------------------------------------------------------------
-- 6. Playback State Machine (Classic / Modern / Off + Smooth Volume Control)
--------------------------------------------------------------------------------

local function ComputeEffectiveVolume(forState)
    local baseVol = (forState == "in_match")
        and Clamp(Config.ingame_volume, 0.0, 1.0)
        or Clamp(Config.menu_volume, 0.0, 1.0)
    local masterScale = ReadMasterVolumeScaleO1()
    return Clamp(baseVol * masterScale, 0.0, 1.0)
end

local function ShouldPlayInState(mode, state)
    if Config.enabled == false or mode == "off" then return false end
    if state == "main_menu" or state == "lobby" or state == "post_match" then
        return true
    end
    if state == "loading" then
        return Config.play_during_loading ~= false and (LastNonLoadingState ~= "boot")
    end
    if state == "in_match" then
        return mode == "modern"
    end
    return false
end

local function PoolForState(state)
    if state == "in_match" then return "match" end
    return "menu"
end

local function PlayTrack(track, targetVol, fadeMs)
    if not track or not Daemon.ready then return false end
    Daemon.nextTrackId = Daemon.nextTrackId + 1
    Daemon.activeTrackId = Daemon.nextTrackId
    Queue.currentTrack = track
    Queue.lastPlayedRel = track.rel_lower
    Queue.trackRev = Queue.trackRev + 1
    Daemon.playbackState = "playing"
    Daemon.manualPaused = false
    Daemon.currentVolSent = targetVol

    local ok = SendDaemonCommand(
        "PLAY",
        Daemon.activeTrackId,
        string.format("%.4f", targetVol),
        tostring(fadeMs or 250),
        track.path
    )
    SyncSharedState()
    if ok then
        Log(string.format("Now Playing [%s | %s]: %s (vol=%.0f%%)",
            track.pack, CurrentGameState, track.display, targetVol * 100.0))
    end
    return ok
end

local function PlayNextTrack(reason, isInitialStart)
    if not Daemon.ready or not Library.loaded or #Library.tracks == 0 then
        return false
    end
    local pool = PoolForState(CurrentGameState)
    local nextTrack = PickNextTrack(pool, isInitialStart == true)
    if not nextTrack then return false end

    local vol = ComputeEffectiveVolume(CurrentGameState)
    local fadeMs = math.min(400, Config.fade_ms or 400)
    DebugLog("PlayNextTrack (" .. tostring(reason) .. ") -> " .. nextTrack.rel)
    return PlayTrack(nextTrack, vol, fadeMs)
end

local function UpdatePlaybackForState(forceVolumeUpdate)
    local mode = NormalizeMode(Config.mode)
    local activeEnabled = (Config.enabled ~= false) and (mode ~= "off")

    -- Keep vanilla music muted while BetterMusic is active & has tracks (or configured to mute)
    local wantMuteVanilla = activeEnabled and (Config.mute_vanilla_music ~= false) and (#Library.tracks > 0)
    if wantMuteVanilla ~= VanillaMute.active then
        ApplyVanillaMusicMute(wantMuteVanilla, "state_sync")
    elseif wantMuteVanilla then
        -- Re-assert Wwise state cleanly on match transitions or every ~30s in case Wwise resets it
        local now = os.clock()
        if Cached.lastGsAddr ~= VanillaMute.lastAppliedGsAddr or (now - VanillaMute.lastMuteReapplyAt) >= 30.0 then
            VanillaMute.lastAppliedGsAddr = Cached.lastGsAddr
            ApplyVanillaMusicMute(true, "reassert")
        end
    end

    if not Daemon.ready or not Library.loaded then return end

    if not activeEnabled then
        if Daemon.playbackState ~= "stopped" then
            SendDaemonCommand("STOP", tostring(math.min(350, Config.fade_ms or 300)))
            Daemon.playbackState = "stopped"
            Daemon.manualPaused = false
            Daemon.currentVolSent = 0.0
            SyncSharedState()
        end
        return
    end

    if Daemon.manualPaused then return end

    local wantPlay = ShouldPlayInState(mode, CurrentGameState)
    local fadeMs = Config.fade_ms or 600

    if wantPlay then
        local targetVol = ComputeEffectiveVolume(CurrentGameState)

        if Daemon.playbackState == "stopped" then
            PlayNextTrack("state_" .. CurrentGameState, Queue.currentTrack == nil)
        elseif Daemon.playbackState == "paused" then
            if Config.pause_instead_of_stop_in_classic ~= false and Queue.currentTrack ~= nil then
                Daemon.playbackState = "playing"
                Daemon.currentVolSent = targetVol
                SendDaemonCommand("RESUME", string.format("%.4f", targetVol), tostring(fadeMs))
                SyncSharedState()
                Log("Resumed: " .. Queue.currentTrack.display)
            else
                PlayNextTrack("resume_fresh_" .. CurrentGameState, false)
            end
        elseif Daemon.playbackState == "playing" then
            -- Smart Menu <-> Match track switch when menu/match packs or subfolders are separated
            local pool = PoolForState(CurrentGameState)
            local needPoolSwitch = false
            if forceVolumeUpdate and Config.switch_track_on_match_start ~= false and CurrentGameState ~= "loading" and Queue.currentTrack ~= nil then
                if not IsTrackAllowedForPool(Queue.currentTrack, pool) then
                    needPoolSwitch = true
                elseif pool == "match" and HasDedicatedPoolOrPacks("match") and Queue.currentTrack.pool == "menu" then
                    needPoolSwitch = true
                elseif pool == "menu" and HasDedicatedPoolOrPacks("menu") and Queue.currentTrack.pool == "match" then
                    needPoolSwitch = true
                end
            end

            if needPoolSwitch then
                PlayNextTrack("pool_switch_" .. pool, false)
            elseif forceVolumeUpdate or math.abs(targetVol - Daemon.currentVolSent) >= 0.015 then
                Daemon.currentVolSent = targetVol
                SendDaemonCommand("VOL", string.format("%.4f", targetVol), tostring(fadeMs))
            end
        end
    else
        -- Should be silent in this state (e.g. classic mode during in_match, or boot)
        if Daemon.playbackState == "playing" then
            if mode == "classic" and Config.pause_instead_of_stop_in_classic ~= false then
                Daemon.playbackState = "paused"
                Daemon.currentVolSent = 0.0
                SendDaemonCommand("PAUSE", tostring(fadeMs))
                SyncSharedState()
                DebugLog("Paused music for state: " .. CurrentGameState)
            else
                Daemon.playbackState = "stopped"
                Daemon.currentVolSent = 0.0
                SendDaemonCommand("STOP", tostring(fadeMs))
                SyncSharedState()
                DebugLog("Stopped music for state: " .. CurrentGameState)
            end
        end
    end
end

local function PollDaemonStatus()
    if not Daemon.started then return end

    if Daemon.ready and Library.loaded and Daemon.ramStatusPolling and Daemon.fnHasStatusUpdate then
        -- ZERO disk I/O on GameThread! Only reads status.txt when C++ atomic dirty flag flips true.
        local okDirty, isDirty = pcall(Daemon.fnHasStatusUpdate, true)
        if okDirty and not isDirty then
            return
        end
    else
        -- Fallback disk-poll throttling when RAM status flag is unavailable or during initial bootstrap
        if Daemon.ready and Library.loaded and Daemon.playbackState ~= "playing" and Daemon.lastRescanWaitAt <= 0 then
            return
        end
        local nowPoll = os.clock()
        if Daemon.ready and Library.loaded and Daemon.lastRescanWaitAt <= 0 and (nowPoll - (Daemon.lastStatusPollAt or 0.0)) < 1.0 then
            return
        end
        Daemon.lastStatusPollAt = nowPoll
    end

    local raw = Core.ReadFile(STATUS_PATH)
    if type(raw) ~= "string" or #raw == 0 then
        -- Self-healing startup watchdog: if DLL was already running (e.g. Lua reload) or missed READY, ping it
        if not Daemon.ready then
            local now = os.clock()
            if (now - Daemon.startedAt) >= 1.5 and (now - (Daemon.lastBootstrapPingAt or 0)) >= 2.0 then
                Daemon.lastBootstrapPingAt = now
                SendDaemonCommand("PING")
            end
        end
        return
    end
    raw = Core.Trim(raw)

    local seqStr, state, tidStr, detail = raw:match("^(%d+)|([^|]+)|([^|]+)|?(.*)$")
    local seq = tonumber(seqStr)
    if not seq then return end

    -- During initial bootstrap, ALWAYS accept READY/SCANNED/pong regardless of any stale sequence number,
    -- and ignore stale non-bootstrap states (PLAYING/PAUSED/ENDED) so lastStatusSeq can never be poisoned!
    local isBootstrapReady = (not Daemon.ready) and (state == "READY" or state == "SCANNED" or detail == "pong")
    if not Daemon.ready and not isBootstrapReady then
        local now = os.clock()
        if (now - Daemon.startedAt) >= 1.5 and (now - (Daemon.lastBootstrapPingAt or 0)) >= 2.0 then
            Daemon.lastBootstrapPingAt = now
            SendDaemonCommand("PING")
        end
        return
    end

    if not isBootstrapReady and seq <= Daemon.lastStatusSeq then return end
    Daemon.lastStatusSeq = seq

    local tid = tonumber(tidStr) or 0
    DebugLog(string.format("IPC <- #%d %s (id=%d, detail=%s)", seq, tostring(state), tid, tostring(detail)))

    if state == "READY" or state == "SCANNED" or isBootstrapReady then
        Daemon.ready = true
        Daemon.lastRescanWaitAt = 0
        LoadTracksIndexFromDisk()
        UpdatePlaybackForState(true)
    elseif state == "ENDED" then
        if tid == Daemon.activeTrackId and Daemon.playbackState == "playing" and not Daemon.manualPaused then
            Daemon.playbackState = "stopped"
            local mode = NormalizeMode(Config.mode)
            if ShouldPlayInState(mode, CurrentGameState) then
                PlayNextTrack("track_ended", false)
            else
                SyncSharedState()
            end
        end
    elseif state == "FAILED" then
        if tid == Daemon.activeTrackId then
            Log("WARNING: Playback failed for track #" .. tostring(tid) .. " (" .. tostring(detail) .. ") - skipping.")
            Daemon.playbackState = "stopped"
            if #Library.tracks > 1 and ShouldPlayInState(NormalizeMode(Config.mode), CurrentGameState) then
                Core.DelayGameThread(400, function()
                    PlayNextTrack("fallback_after_fail", false)
                end)
            else
                SyncSharedState()
            end
        end
    end
end

--------------------------------------------------------------------------------
-- 7. User Actions (Skip, Cycle Pack, Set Pack, Set Mode, Volume, Rescan)
--------------------------------------------------------------------------------

local function ActionSkip(source)
    if not Daemon.ready or #Library.tracks == 0 then
        Log("Skip ignored (" .. tostring(source) .. "): no tracks loaded.")
        return
    end
    local mode = NormalizeMode(Config.mode)
    if mode == "off" or Config.enabled == false then
        Log("Skip ignored: BetterMusic is off.")
        return
    end
    if not ShouldPlayInState(mode, CurrentGameState) then
        Log("Skip ignored: silent in '" .. CurrentGameState .. "' under '" .. mode .. "' mode.")
        return
    end
    Daemon.manualPaused = false
    PlayNextTrack("skip_" .. tostring(source), false)
end

local function ActionCyclePack(source)
    if #Library.packs == 0 then
        Log("Pack cycle ignored (" .. tostring(source) .. "): no music packs found.")
        return
    end

    -- Cycle order: "all" -> pack[1] -> pack[2] -> ... -> "all"
    local cur = GetActivePacksArray()
    local nextPack = "all"
    if #cur == 1 and cur[1]:lower() == "all" then
        nextPack = Library.packs[1]
    elseif #cur == 1 then
        local curLow = cur[1]:lower()
        local foundIdx = 0
        for i, p in ipairs(Library.packs) do
            if p:lower() == curLow then foundIdx = i; break end
        end
        if foundIdx > 0 and foundIdx < #Library.packs then
            nextPack = Library.packs[foundIdx + 1]
        else
            nextPack = "all"
        end
    else
        nextPack = "all"
    end

    Config.active_packs = { nextPack }
    SaveConfig()
    Queue.packsKey = ""
    SyncSharedState()
    Log(string.format("Active pack switched (%s) -> [%s]", tostring(source), nextPack))

    if Daemon.ready and ShouldPlayInState(NormalizeMode(Config.mode), CurrentGameState) and not Daemon.manualPaused then
        PlayNextTrack("pack_cycle", false)
    end
end

local function ResolvePackTokens(rawArgStr)
    local trimmed = Core.Trim(tostring(rawArgStr or ""))
    local low = trimmed:lower()
    if low == "all" or low == "*" then
        return { "all" }, true
    end
    local tokens = {}
    if trimmed:find('"', 1, true) or trimmed:find(",", 1, true) then
        if trimmed:find(",", 1, true) then
            for part in (trimmed .. ","):gmatch("(.-),") do
                local p = Core.Trim(part):gsub('^"', ""):gsub('"$', "")
                if #p > 0 then tokens[#tokens + 1] = p end
            end
        else
            tokens = Core.SplitArgs(trimmed)
        end
    else
        tokens = { trimmed }
    end

    local matched = {}
    local seen = {}
    for _, tok in ipairs(tokens) do
        local tLow = tok:lower()
        local foundName = nil
        if Library.byPack[tLow] then
            foundName = Library.byPack[tLow].name
        else
            for _, pn in ipairs(Library.packs) do
                if pn:lower():find(tLow, 1, true) then
                    foundName = pn
                    break
                end
            end
        end
        if foundName and not seen[foundName:lower()] then
            seen[foundName:lower()] = true
            matched[#matched + 1] = foundName
        end
    end
    return matched, (#matched > 0)
end

local function ActionSetScopedPacks(configKey, label, rawArgStr, source)
    local trimmed = Core.Trim(tostring(rawArgStr or ""))
    local low = trimmed:lower()
    if #trimmed == 0 or low == "auto" or low == "clear" or low == "default" or low == "none" then
        Config[configKey] = {}
        SaveConfig()
        Queue.packsKey = ""
        Log(string.format("%s reset (%s) -> inherits active_packs [%s]", label, tostring(source), FormatActivePacksLabel()))
        UpdatePlaybackForState(true)
        return
    end
    local matched, ok = ResolvePackTokens(trimmed)
    if not ok then
        Log(string.format("No music pack matched '%s' for %s. Available: %s",
            trimmed, label, #Library.packs > 0 and table.concat(Library.packs, ", ") or "<none>"))
        return
    end
    Config[configKey] = matched
    SaveConfig()
    Queue.packsKey = ""
    Log(string.format("%s updated (%s) -> [%s]", label, tostring(source), FormatActivePacksLabel(matched)))
    UpdatePlaybackForState(true)
end

local function ActionSetPacks(rawArgStr, source)
    local trimmed = Core.Trim(tostring(rawArgStr or ""))
    if #trimmed == 0 then
        Log("Current active_packs: [" .. FormatActivePacksLabel() .. "]")
        return
    end
    local matched, ok = ResolvePackTokens(trimmed)
    if not ok then
        Log(string.format("No music pack matched '%s'. Available packs: %s",
            trimmed, #Library.packs > 0 and table.concat(Library.packs, ", ") or "<none>"))
        return
    end
    Config.active_packs = matched
    SaveConfig()
    Queue.packsKey = ""
    SyncSharedState()
    Log(string.format("Active packs updated (%s) -> [%s]", tostring(source), FormatActivePacksLabel()))

    if Daemon.ready and ShouldPlayInState(NormalizeMode(Config.mode), CurrentGameState) and not Daemon.manualPaused then
        PlayNextTrack("pack_set", false)
    end
end

local function ActionSetMode(newMode, source)
    local norm = NormalizeMode(newMode)
    Config.mode = norm
    if norm ~= "off" then
        Config.enabled = true
    end
    SaveConfig()
    SyncSharedState()
    Log(string.format("Mode set (%s) -> '%s'", tostring(source), norm))
    UpdatePlaybackForState(true)
end

local function ActionRescanAndReload(source)
    Log("Reloading config.json & rescanning music/ (" .. tostring(source) .. ")...")
    LoadConfig()
    if Daemon.started then
        Daemon.lastRescanWaitAt = os.clock()
        SendDaemonCommand("RESCAN")
    else
        StartAudioDaemon()
    end
    UpdatePlaybackForState(true)
end

local function InspectBetterMusic()
    ResolveAudioAssetsO1()
    Log("================ BetterMusic Inspect ================")
    Log(string.format("  Config      : enabled=%s | mode=%s | active_packs=[%s]",
        tostring(Config.enabled), tostring(Config.mode), FormatActivePacksLabel()))
    Log(string.format("  Volumes     : menu=%.0f%% | ingame=%.0f%% | masterSync=%s (scale=%.2f) | fade=%dms",
        (Config.menu_volume or 0) * 100, (Config.ingame_volume or 0) * 100,
        tostring(Config.sync_master_volume), ReadMasterVolumeScaleO1(), Config.fade_ms or 0))
    Log(string.format("  State       : gameState=%s | playback=%s | manualPaused=%s | daemonReady=%s",
        tostring(CurrentGameState), tostring(Daemon.playbackState), tostring(Daemon.manualPaused), tostring(Daemon.ready)))
    Log(string.format("  Now Playing : %s",
        Queue.currentTrack and (Queue.currentTrack.display .. " [" .. Queue.currentTrack.pack .. " | " .. Queue.currentTrack.pool .. "]") or "<none>"))
    Log(string.format("  Library     : %d track(s) across %d pack(s) [%s]",
        #Library.tracks, #Library.packs, #Library.packs > 0 and table.concat(Library.packs, ", ") or "none"))
    Log(string.format("  VanillaMute : active=%s | method=%s | origMusicVol=%s",
        tostring(VanillaMute.active), tostring(Config.vanilla_mute_method), tostring(VanillaMute.originalMusicVol)))
    Log(string.format("  UE5 Pointers: AkStatics=%s | DebugMute=%s | MusicSub=%s | AudioDef=%s | LiveMusicVal=%s | LiveMasterVal=%s",
        tostring(Core.IsValidObj(Cached.akStatics)),
        tostring(Core.IsValidObj(Cached.debugMusicMute)),
        tostring(Core.IsValidObj(Cached.musicSub)),
        tostring(Core.IsValidObj(Cached.audioMusicDef)),
        tostring(Core.IsValidObj(Cached.audioMusicValLive)),
        tostring(Core.IsValidObj(Cached.audioMasterValLive))))
    Log(string.format("  Subsystems  : GameFlowMgr=%s (state=%s) | LoadingMgr=%s",
        tostring(Core.IsValidObj(Cached.gameFlowMgr)),
        Core.IsValidObj(Cached.gameFlowMgr) and tostring(Core.SafeGet(Cached.gameFlowMgr, "GameFlowState")) or "nil",
        tostring(Core.IsValidObj(Cached.loadingMgr))))
    Log("=====================================================")
end

--------------------------------------------------------------------------------
-- 8. O(1) Client Chat Commands (`!music ...`)
--------------------------------------------------------------------------------

local function ResolveTextChatVMO1()
    -- Ensure PlayerDataSubsystem is cached ONCE in FrontEnd so in-match chat commands are O(1)!
    if not Core.IsValidObj(Cached.playerDataSub) and (CurrentGameState == "main_menu" or CurrentGameState == "lobby") then
        local sub = EngineCtx:GetPlayerDataSubsystem()
        if Core.IsValidObj(sub) then
            Cached.playerDataSub = sub
        end
    end

    if Core.IsValidObj(Cached.textChatVM) then
        return Cached.textChatVM
    end
    if Core.IsValidObj(Cached.mainMenu) then
        local chatW = Core.SafeGet(Cached.mainMenu, "WBP_TextChat")
        if Core.IsValidObj(chatW) then
            local vm = Core.SafeGet(chatW, "DataContext")
            if Core.IsValidObj(vm) then
                Cached.textChatVM = vm
                return vm
            end
        end
    end
    if Core.IsValidObj(Cached.playerDataSub) then
        local vm = Core.SafeGet(Cached.playerDataSub, "TextChatVM")
        if Core.IsValidObj(vm) then
            Cached.textChatVM = vm
            return vm
        end
    end
    return nil
end

local function HandleMusicChatCommand(argsStr)
    local trimmed = Core.Trim(argsStr)
    local cmd, rest = trimmed:match("^(%S+)%s*(.*)$")
    cmd = (cmd or ""):lower()
    rest = Core.Trim(rest or "")

    if cmd == "" or cmd == "status" or cmd == "info" then
        InspectBetterMusic()
    elseif cmd == "classic" or cmd == "modern" or cmd == "off" then
        ActionSetMode(cmd, "chat")
    elseif cmd == "on" then
        Config.enabled = true
        if NormalizeMode(Config.mode) == "off" then Config.mode = "classic" end
        SaveConfig()
        SyncSharedState()
        Log("Enabled BetterMusic (mode=" .. Config.mode .. ")")
        UpdatePlaybackForState(true)
    elseif cmd == "skip" or cmd == "next" then
        ActionSkip("chat")
    elseif cmd == "pause" then
        if Daemon.playbackState == "playing" then
            Daemon.manualPaused = true
            Daemon.playbackState = "paused"
            SendDaemonCommand("PAUSE", tostring(math.min(300, Config.fade_ms or 300)))
            SyncSharedState()
            Log("Paused playback (chat).")
        end
    elseif cmd == "resume" or cmd == "play" then
        Daemon.manualPaused = false
        UpdatePlaybackForState(true)
    elseif cmd == "pack" then
        if #rest == 0 then
            ActionCyclePack("chat")
        else
            ActionSetPacks(rest, "chat")
        end
    elseif cmd == "menupack" or cmd == "menupacks" then
        ActionSetScopedPacks("menu_packs", "menu_packs", rest, "chat")
    elseif cmd == "matchpack" or cmd == "matchpacks" then
        ActionSetScopedPacks("match_packs", "match_packs", rest, "chat")
    elseif cmd == "featured" then
        if #rest == 0 or rest:lower() == "off" or rest:lower() == "none" then
            Config.play_featured_track_first = false
            SaveConfig()
            Log("Featured intro track disabled (chat).")
        else
            local q = rest:lower()
            local found = nil
            for _, t in ipairs(Library.tracks) do
                if t.rel_lower:find(q, 1, true) or t.filename:lower():find(q, 1, true) then
                    found = t
                    break
                end
            end
            if found then
                Config.featured_track = found.rel
                Config.play_featured_track_first = true
                SaveConfig()
                Log("Featured intro track set -> '" .. found.rel .. "' (play_featured_track_first=true).")
            else
                Log("No track matched '" .. rest .. "' for featured track.")
            end
        end
    elseif cmd == "packs" or cmd == "list" then
        if #Library.packs == 0 then
            Log("No packs found in SplitgateMods/BetterMusic/music/.")
        else
            local parts = {}
            for _, pn in ipairs(Library.packs) do
                local b = Library.byPack[pn:lower()]
                parts[#parts + 1] = string.format("%s (%d)", pn, b and #b.tracks or 0)
            end
            Log("Available packs: " .. table.concat(parts, ", ") .. " | Active: [" .. FormatActivePacksLabel() .. "]")
        end
    elseif cmd == "vol" or cmd == "volume" then
        local target, valStr = rest:match("^(%a+)%s+(%S+)$")
        if not target then
            valStr = rest
            target = (CurrentGameState == "in_match") and "ingame" or "menu"
        end
        local num = tonumber(valStr)
        if num then
            if num > 1.0 then num = num / 100.0 end
            num = Clamp(num, 0.0, 1.0)
            if target:lower() == "ingame" or target:lower() == "match" then
                Config.ingame_volume = num
                Log(string.format("In-game volume set -> %.0f%%", num * 100))
            else
                Config.menu_volume = num
                Log(string.format("Menu volume set -> %.0f%%", num * 100))
            end
            SaveConfig()
            UpdatePlaybackForState(true)
        else
            Log("Usage: !music vol <0-100> | !music vol menu <0-100> | !music vol ingame <0-100>")
        end
    elseif cmd == "rescan" or cmd == "reload" then
        ActionRescanAndReload("chat")
    elseif cmd == "debug" or cmd == "inspect" then
        InspectBetterMusic()
    end
end

local function HandleChatBusEntry(entry)
    if type(entry) ~= "table" or not entry.is_local then return end
    local msg = Core.Trim(tostring(entry.msg or ""))
    if #msg == 0 then return end
    local prefix = (type(Config.chat_command_prefix) == "string" and #Config.chat_command_prefix > 0)
        and Config.chat_command_prefix or "!"
    if msg:sub(1, #prefix) == prefix then
        local body = Core.Trim(msg:sub(#prefix + 1))
        local head, tail = body:match("^(%S+)%s*(.*)$")
        if head and head:lower() == "music" then
            pcall(HandleMusicChatCommand, tail or "")
        end
    end
end

local function PollChatCommandsO1()
    if not Cached.chatBus then
        Cached.chatBus = Core.CreateChatBusSubscriber({
            mod_name = MOD_NAME,
            engine = EngineCtx,
            resolve_vm = ResolveTextChatVMO1,
        })
    end
    Cached.chatBus.Poll(HandleChatBusEntry)
end

--------------------------------------------------------------------------------
-- 9. Main O(1) GameThread Loop, Hotkeys & Console Commands
--------------------------------------------------------------------------------

local function MainTick()
    PollDaemonStatus()

    local newState = DetectGameStateO1()
    local stateChanged = (newState ~= CurrentGameState)
    if stateChanged then
        DebugLog(string.format("GameState: %s -> %s", CurrentGameState, newState))
        CurrentGameState = newState
        if newState ~= "loading" then
            LastNonLoadingState = newState
        end
        SyncSharedState()
    end

    -- One-time menu-only audio setting pointer cache (NEVER runs in active gameplay!)
    if CurrentGameState == "main_menu" or CurrentGameState == "lobby" then
        EnsureLiveAudioSettingValues(true)
    end

    UpdatePlaybackForState(stateChanged)
    pcall(PollChatCommandsO1)
    return false
end

local function RegisterDebouncedHotkey(keyName, tag, callback)
    local kc = Core.ResolveKeyEnum(keyName)
    if not kc then return end
    pcall(function()
        RegisterKeyBind(kc, function()
            ExecuteInGameThread(function()
                local now = os.clock()
                if (now - (LastHotkeyClock[tag] or -10)) < 0.25 then return end
                LastHotkeyClock[tag] = now
                local ok, err = pcall(callback)
                if not ok then Log("ERROR in hotkey '" .. tag .. "': " .. tostring(err)) end
            end)
        end)
    end)
end

-- Seed RNG
math.randomseed(os.time() + math.floor(os.clock() * 1000))
math.random(); math.random(); math.random()

LoadConfig()

-- Console Commands
pcall(function()
    RegisterConsoleCommandHandler("bettermusic_inspect", function()
        ExecuteInGameThread(function() pcall(InspectBetterMusic) end)
        return true
    end)
    RegisterConsoleCommandHandler("bettermusic_reload", function()
        ExecuteInGameThread(function() pcall(ActionRescanAndReload, "console") end)
        return true
    end)
    RegisterConsoleCommandHandler("bettermusic_skip", function()
        ExecuteInGameThread(function() pcall(ActionSkip, "console") end)
        return true
    end)
    RegisterConsoleCommandHandler("bettermusic_pack", function(_, args)
        local joined = (type(args) == "table") and table.concat(args, " ") or ""
        ExecuteInGameThread(function()
            if #Core.Trim(joined) == 0 then
                pcall(ActionCyclePack, "console")
            else
                pcall(ActionSetPacks, joined, "console")
            end
        end)
        return true
    end)
    RegisterConsoleCommandHandler("bettermusic_mode", function(_, args)
        local m = (type(args) == "table" and args[1]) or ""
        ExecuteInGameThread(function()
            if #Core.Trim(m) > 0 then
                pcall(ActionSetMode, m, "console")
            else
                pcall(InspectBetterMusic)
            end
        end)
        return true
    end)
end)

-- Hotkeys
if Config.enable_hotkeys ~= false then
    if type(Config.skip_hotkey) == "string" and #Config.skip_hotkey > 0 then
        RegisterDebouncedHotkey(Config.skip_hotkey, "skip", function() ActionSkip("hotkey") end)
    end
    if type(Config.cycle_pack_hotkey) == "string" and #Config.cycle_pack_hotkey > 0 then
        RegisterDebouncedHotkey(Config.cycle_pack_hotkey, "cycle_pack", function() ActionCyclePack("hotkey") end)
    end
    if type(Config.reload_hotkey) == "string" and #Config.reload_hotkey > 0 then
        RegisterDebouncedHotkey(Config.reload_hotkey, "reload", function() ActionRescanAndReload("hotkey") end)
    end
end

-- Startup: launch silent audio daemon + start O(1) GameThread poller
Core.DelayGameThread(1000, function()
    local ok, err = pcall(StartAudioDaemon)
    if not ok then Log("ERROR starting audio daemon: " .. tostring(err)) end
end)

local pollMs = math.max(150, math.floor(tonumber(Config.poll_interval_ms) or 350))
Core.LoopGameThread(pollMs, function()
    local ok, err = pcall(MainTick)
    if not ok then Log("ERROR in MainTick: " .. tostring(err)) end
    return false
end)

Log(string.format("Ready (mode=%s, active_packs=[%s], vol=menu %.0f%%/ingame %.0f%%, hotkeys: skip=%s, pack=%s, reload=%s, poll=%dms).",
    tostring(Config.mode),
    FormatActivePacksLabel(),
    (Config.menu_volume or 0.45) * 100,
    (Config.ingame_volume or 0.18) * 100,
    tostring(Config.skip_hotkey or "off"),
    tostring(Config.cycle_pack_hotkey or "off"),
    tostring(Config.reload_hotkey or "off"),
    pollMs))
