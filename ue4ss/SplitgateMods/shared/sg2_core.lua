-- ============================================================================
-- SplitgateMods Shared Core Library (sg2_core.lua)
-- Target: Splitgate 2 / Splitgate: Arena Reloaded (PortalWars2, UE 5.5.4)
--
-- Provides:
--   - Mod directory & shared module path resolution (SplitgateMods/ & Mods/)
--   - Safe JSON config loading (auto-create & default-key merge)
--   - Crash-safe UE5 reflection & TArray snapshotting (no nested ForEach)
--   - Cached O(1) GameState / World / GameMode / HostPC / TextChatVM accessors
--   - Verified Lobby Chat broadcast (MulticastChatMessage) & safe bot checks
-- ============================================================================

local json = require("json")

local Core = {
    json = json,
    _version = "1.3.0",
}

--------------------------------------------------------------------------------
-- 1. String & Table Helpers
--------------------------------------------------------------------------------

function Core.Trim(s)
    if type(s) ~= "string" then return "" end
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

function Core.SplitArgs(str)
    local args = {}
    if type(str) ~= "string" then return args end
    local i, len = 1, #str
    while i <= len do
        while i <= len and str:sub(i, i):match("%s") do i = i + 1 end
        if i > len then break end
        if str:sub(i, i) == '"' then
            i = i + 1
            local start = i
            while i <= len and str:sub(i, i) ~= '"' do i = i + 1 end
            args[#args + 1] = str:sub(start, i - 1)
            i = i + 1
        else
            local start = i
            while i <= len and not str:sub(i, i):match("%s") do i = i + 1 end
            args[#args + 1] = str:sub(start, i - 1)
        end
    end
    return args
end

function Core.DeepCopy(tbl)
    if type(tbl) ~= "table" then return tbl end
    local out = {}
    for k, v in pairs(tbl) do
        out[k] = Core.DeepCopy(v)
    end
    return out
end

local function IsArrayTable(t)
    if type(t) ~= "table" then return false end
    local n = 0
    for k, _ in pairs(t) do
        if type(k) ~= "number" or k <= 0 or math.floor(k) ~= k then
            return false
        end
        n = n + 1
    end
    return n > 0
end

--- Deep-merges missing keys from `defaults` into `target` without overwriting user values
--- or clobbering user arrays. Returns `target, changed`.
function Core.MergeDefaults(target, defaults)
    if type(target) ~= "table" then
        return Core.DeepCopy(defaults), true
    end
    if type(defaults) ~= "table" then
        return target, false
    end
    local changed = false
    for k, dv in pairs(defaults) do
        local tv = target[k]
        if tv == nil then
            target[k] = Core.DeepCopy(dv)
            changed = true
        elseif type(tv) == "table" and type(dv) == "table" and not IsArrayTable(dv) and not IsArrayTable(tv) then
            local _, subChanged = Core.MergeDefaults(tv, dv)
            if subChanged then changed = true end
        end
    end
    return target, changed
end

--------------------------------------------------------------------------------
-- 2. File I/O & JSON Config Loading
--------------------------------------------------------------------------------

function Core.FileExists(path)
    local f = io.open(path, "rb")
    if f then
        f:close()
        return true
    end
    return false
end

function Core.ReadFile(path)
    local f, err = io.open(path, "rb")
    if not f then return nil, err end
    local content = f:read("*a")
    f:close()
    return content, nil
end

function Core.WriteFile(path, content)
    local f, err = io.open(path, "wb")
    if not f then return false, err end
    f:write(content)
    f:close()
    return true, nil
end

function Core.ReadJsonFile(path)
    local text, err = Core.ReadFile(path)
    if not text then return nil, err end
    local ok, data = pcall(json.decode, text)
    if not ok then return nil, "JSON parse error in " .. tostring(path) .. ": " .. tostring(data) end
    return data, nil
end

function Core.WriteJsonFile(path, tbl)
    local ok, encoded = pcall(json.encode, tbl, true)
    if not ok then return false, "JSON encode error for " .. tostring(path) .. ": " .. tostring(encoded) end
    return Core.WriteFile(path, encoded .. "\n")
end

--- Resolves the absolute directory of a mod under SplitgateMods/ or Mods/.
function Core.ResolveModDir(modName)
    local candidates = {}
    if type(package) == "table" and type(package.path) == "string" then
        for entry in package.path:gmatch("[^;]+") do
            local norm = entry:gsub("\\", "/")
            local dir = norm:match("^(.-/SplitgateMods/" .. modName .. ")/[Ss]cripts/")
                or norm:match("^(.-/SplitgateMods/" .. modName .. ")/")
                or norm:match("^(.-/Mods/" .. modName .. ")/[Ss]cripts/")
                or norm:match("^(.-/Mods/" .. modName .. ")/")
            if dir and #dir > 0 then
                candidates[#candidates + 1] = dir .. "/"
            end
        end
    end
    candidates[#candidates + 1] = "SplitgateMods/" .. modName .. "/"
    candidates[#candidates + 1] = "ue4ss/SplitgateMods/" .. modName .. "/"
    candidates[#candidates + 1] = "Mods/" .. modName .. "/"

    for _, dir in ipairs(candidates) do
        if Core.FileExists(dir .. "config.json")
            or Core.FileExists(dir .. "Scripts/main.lua")
        then
            return dir
        end
    end
    return candidates[1]
end

--- Loads a JSON config file safely:
--- 1) If `userPath` does not exist, creates it from `fallbackDefaults`.
--- 2) If `userPath` exists, merges any newly added default keys without overwriting user settings.
function Core.LoadJsonConfig(userPath, fallbackDefaults, logFn)
    local defaults = Core.DeepCopy(fallbackDefaults or {})

    if not Core.FileExists(userPath) then
        local okW, errW = Core.WriteJsonFile(userPath, defaults)
        if logFn then
            if okW then
                logFn("Created default config: " .. tostring(userPath))
            else
                logFn("WARNING: Could not write initial config " .. tostring(userPath) .. ": " .. tostring(errW))
            end
        end
        return Core.DeepCopy(defaults), true
    end

    local userData, userErr = Core.ReadJsonFile(userPath)
    if type(userData) ~= "table" then
        if logFn then
            logFn("WARNING: Could not parse " .. tostring(userPath) .. " (" .. tostring(userErr) .. "); using defaults in memory.")
        end
        return Core.DeepCopy(defaults), false
    end

    local merged, changed = Core.MergeDefaults(userData, defaults)
    if changed then
        Core.WriteJsonFile(userPath, merged)
        if logFn then
            logFn("Updated " .. tostring(userPath) .. " with new default fields.")
        end
    end
    return merged, false
end

--- Backwards-compatible alias accepting either (path, defaults, logFn) or (path, templatePath, defaults, logFn).
function Core.LoadOrInitJsonConfig(userPath, arg2, arg3, arg4)
    if type(arg2) == "table" then
        return Core.LoadJsonConfig(userPath, arg2, arg3)
    end
    return Core.LoadJsonConfig(userPath, arg3, arg4)
end

--------------------------------------------------------------------------------
-- 3. Crash-Safe UE5 Reflection & TArray Helpers (Zero-Closure Hot Paths!)
--------------------------------------------------------------------------------

local function _callIsValid(o) return o:IsValid() end
local function _callGetFullName(o) return o:GetFullName() end
local function _callGetAddress(o) return o:GetAddress() end
local function _getProp(o, k) return o[k] end
local function _setProp(o, k, v) o[k] = v end
local function _callMethod(o, m, ...)
    local fn = o[m]
    -- In RE-UE4SS v4, bound UFunctions on UObject proxies are callable userdata,
    -- not Lua 'function' values. Only reject nil.
    if fn == nil then
        error("missing method '" .. tostring(m) .. "'")
    end
    return fn(o, ...)
end
local function _toStringVal(v)
    if v.ToString then return v:ToString() end
    return tostring(v)
end
local function _makeFText(s) return FText(s) end
local function _getArrayNum(a) return a:GetArrayNum() end
local function _isA(o, cls) return o:IsA(cls) end
local function _unwrapElem(elem)
    if elem and elem.get then return elem:get() end
    return elem
end

function Core.IsValidObj(obj)
    if obj == nil then return false end
    local ok, valid = pcall(_callIsValid, obj)
    return ok and valid == true
end

function Core.GetObjFullName(obj)
    if not Core.IsValidObj(obj) then return "<invalid>" end
    local ok, name = pcall(_callGetFullName, obj)
    if ok and type(name) == "string" then return name end
    return "<unknown>"
end

--- Splitgate 2 safe CDO / Blueprint class filter (never uses HasAnyFlags(0x30), which false-matches live actors!)
function Core.IsCDO(obj)
    if not Core.IsValidObj(obj) then return true end
    local full = Core.GetObjFullName(obj)
    return full:find("Default__", 1, true) ~= nil
        or full:find("WidgetBlueprintGeneratedClass ", 1, true) ~= nil
        or full:find("BlueprintGeneratedClass ", 1, true) ~= nil
end

function Core.GetAddressKey(obj)
    if obj == nil then return "nil" end
    local ok, addr = pcall(_callGetAddress, obj)
    if ok and addr then return string.format("0x%X", addr) end
    return tostring(obj)
end

function Core.SafeGet(obj, propName)
    if not Core.IsValidObj(obj) then return nil end
    local ok, val = pcall(_getProp, obj, propName)
    if ok then return val end
    return nil
end

function Core.SafeSet(obj, propName, value)
    if not Core.IsValidObj(obj) then return false, "invalid object" end
    local ok, err = pcall(_setProp, obj, propName, value)
    return ok, err
end

function Core.SafeCall(obj, methodName, ...)
    if not Core.IsValidObj(obj) then return false, "invalid object" end
    local ok, r1, r2 = pcall(_callMethod, obj, methodName, ...)
    if not ok then return false, tostring(r1) end
    return true, r1, r2
end

function Core.IsA(obj, classPath)
    if not Core.IsValidObj(obj) then return false end
    local ok, res = pcall(_isA, obj, classPath)
    return ok and res == true
end

function Core.GetArrayNum(arr)
    if arr == nil then return nil end
    local ok, cnt = pcall(_getArrayNum, arr)
    if ok and type(cnt) == "number" then return cnt end
    return nil
end

function Core.ToLuaString(val)
    if val == nil then return "" end
    local t = type(val)
    if t == "string" then return val end
    if t == "number" or t == "boolean" then return tostring(val) end
    local ok, res = pcall(_toStringVal, val)
    if ok and type(res) == "string" then return res end
    return tostring(val)
end

function Core.MakeFText(str)
    local ok, ft = pcall(_makeFText, tostring(str or ""))
    if ok and ft ~= nil then return ft end
    return tostring(str or "")
end

local _snapOut = nil
local function _snapForEachCb(_, elem)
    local okGet, unwrapped = pcall(_unwrapElem, elem)
    _snapOut[#_snapOut + 1] = okGet and unwrapped or elem
end
local function _snapRunForEach(arr)
    if arr.ForEach == nil then error("no ForEach") end
    arr:ForEach(_snapForEachCb)
end
local function _snapRunIndex(arr, out)
    local n = #arr
    for i = 1, n do out[#out + 1] = arr[i] end
end

--- Safely snapshots a UE5 TArray into a plain Lua array BEFORE returning,
--- preventing crashes from nested TArray:ForEach or TArray reallocation mid-iteration.
function Core.SnapshotTArray(arr)
    local out = {}
    if arr == nil then return out end
    local prevOut = _snapOut
    _snapOut = out
    local okFE = pcall(_snapRunForEach, arr)
    _snapOut = prevOut
    if okFE then return out end
    pcall(_snapRunIndex, arr, out)
    return out
end

local _tarrayHasElem = false
local function _tarrayFirstCb()
    _tarrayHasElem = true
    return true
end
local function _tarrayForEach(arr)
    arr:ForEach(_tarrayFirstCb)
end

--- Fast zero-table-allocation TArray non-empty check (returns 1 if non-empty, 0 if empty, -1 on fallback).
function Core.GetTArrayCount(arr)
    if arr == nil then return 0 end
    _tarrayHasElem = false
    local ok = pcall(_tarrayForEach, arr)
    if ok then
        return _tarrayHasElem and 1 or 0
    end
    return -1
end

--- Returns true if `obj` is a CDO, Blueprint class, or static Blueprint WidgetTree template (`/Game/...:WidgetTree.`).
function Core.IsTemplateWidget(obj)
    if Core.IsCDO(obj) then return true end
    local full = Core.GetObjFullName(obj)
    if full:find(":WidgetTree.", 1, true) ~= nil and full:find("/Engine/Transient.", 1, true) == nil then
        return true
    end
    return false
end

--- Finds a LIVE runtime UI widget/scene instance (strictly under `/Engine/Transient.`, never static `/Game/` templates).
function Core.FindLiveWidgetOf(className)
    local okAll, objs = pcall(FindAllOf, className)
    if okAll and type(objs) == "table" then
        local fallback = nil
        for _, obj in ipairs(objs) do
            if Core.IsValidObj(obj) and not Core.IsTemplateWidget(obj) then
                local full = Core.GetObjFullName(obj)
                if full:find("/Engine/Transient.", 1, true) ~= nil then
                    return obj
                end
                if not fallback then fallback = obj end
            end
        end
        if Core.IsValidObj(fallback) then return fallback end
    end
    return nil
end

function Core.FindLiveWidgetOfAny(classNames)
    for _, cls in ipairs(classNames) do
        local obj = Core.FindLiveWidgetOf(cls)
        if Core.IsValidObj(obj) then return obj end
    end
    return nil
end

--- O(1) SceneManager walk (same proven path as BetterChat) to locate live Custom Lobby UI widgets:
--- returns `{ lobby_scene, play_button, setup_scene, main_menu }`.
function Core.FindLiveLobbyWidgets(logFn)
    local res = {
        main_menu = nil,
        lobby_scene = nil,
        play_button = nil,
        setup_scene = nil,
    }
    local pc = Core.GetLocalPlayerController(false, logFn)
    if not Core.IsValidObj(pc) then return res end
    local hud = Core.SafeGet(pc, "MyHUD")
    if not Core.IsValidObj(hud) then return res end
    local sm = Core.SafeGet(hud, "SceneManager")
    if not Core.IsValidObj(sm) then return res end
    local root = Core.SafeGet(sm, "SceneRoot")
    if not Core.IsValidObj(root) then return res end

    local function FindPlayButtonInWidgetTree(container)
        if not Core.IsValidObj(container) then return nil end
        for _, prop in ipairs({ "WBP_LobbyPlayButton", "LobbyPlayButton", "PlayButton", "CustomLobbyPlayButton" }) do
            local candidate = Core.SafeGet(container, prop)
            if Core.IsValidObj(candidate) and not Core.IsTemplateWidget(candidate) then
                return candidate
            end
        end
        local wt = Core.SafeGet(container, "WidgetTree")
        if Core.IsValidObj(wt) then
            local allW = Core.SafeGet(wt, "AllWidgets")
            if allW then
                for _, w in ipairs(Core.SnapshotTArray(allW)) do
                    if Core.IsValidObj(w) and not Core.IsTemplateWidget(w) then
                        local wFull = Core.GetObjFullName(w)
                        if wFull:find("PlayButton", 1, true) ~= nil then
                            return w
                        end
                    end
                end
            end
        end
        return nil
    end

    local seen = {}
    local function VisitScene(scene, depth)
        if depth > 4 or not Core.IsValidObj(scene) or Core.IsTemplateWidget(scene) then return end
        local k = Core.GetAddressKey(scene)
        if seen[k] then return end
        seen[k] = true

        local sFull = Core.GetObjFullName(scene)
        if sFull:find("WBP_S_MainMenu_C", 1, true) then
            res.main_menu = scene
        elseif sFull:find("CustomLobbySetup", 1, true) or sFull:find("CustomGameLobbySetup", 1, true) then
            res.setup_scene = scene
        end

        if sFull:find("SBP_PlayTab_C", 1, true) then
            local lobbyW = Core.SafeGet(scene, "SBP_Lobby")
            if Core.IsValidObj(lobbyW) and not Core.IsTemplateWidget(lobbyW) then
                res.lobby_scene = lobbyW
                if not Core.IsValidObj(res.play_button) then
                    res.play_button = FindPlayButtonInWidgetTree(lobbyW)
                end
            end
        elseif sFull:find("SBP_Lobby", 1, true) then
            res.lobby_scene = scene
            if not Core.IsValidObj(res.play_button) then
                res.play_button = FindPlayButtonInWidgetTree(scene)
            end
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

    return res
end

function Core.FindFirstNonDefaultOf(className)
    local okOne, one = pcall(FindFirstOf, className)
    if not (okOne and Core.IsValidObj(one)) then
        -- No instances of this class exist at all in GUObjectArray; skip redundant FindAllOf scan!
        return nil
    end
    if not Core.IsCDO(one) then
        return one
    end
    -- First match was a CDO/template; scan for a live non-CDO instance
    local okAll, objs = pcall(FindAllOf, className)
    if okAll and type(objs) == "table" then
        for _, obj in ipairs(objs) do
            if Core.IsValidObj(obj) and not Core.IsCDO(obj) then
                return obj
            end
        end
    end
    return nil
end

function Core.FindFirstNonDefaultOfAny(classNames)
    for _, cls in ipairs(classNames) do
        local obj = Core.FindFirstNonDefaultOf(cls)
        if Core.IsValidObj(obj) then return obj end
    end
    return nil
end

function Core.ResolveKeyEnum(keyName)
    if type(keyName) ~= "string" or #keyName == 0 or type(Key) ~= "table" then return nil end
    return Key[keyName:upper()]
end

--------------------------------------------------------------------------------
-- 4. Splitgate 2 Player & Map Helpers
--------------------------------------------------------------------------------

local function _checkIsAIOwnerOrPawn(ps)
    local owner = ps:GetOwner()
    if Core.IsValidObj(owner) and owner:IsA("/Script/AIModule.AIController") then return true end
    local pawn = ps.PawnPrivate
    if Core.IsValidObj(pawn) then
        local ctrl = pawn.Controller
        if Core.IsValidObj(ctrl) and ctrl:IsA("/Script/AIModule.AIController") then return true end
    end
    return false
end

function Core.IsBotPlayerState(ps)
    if not Core.IsValidObj(ps) then return false end
    local bBot = Core.SafeGet(ps, "bIsABot")
    if bBot == true or bBot == 1 then return true end
    local okAI, isAI = pcall(_checkIsAIOwnerOrPawn, ps)
    return okAI and isAI == true
end

function Core.GetPlayerNameSafe(ps)
    if not Core.IsValidObj(ps) then return "<Unknown>" end
    local ok, name = Core.SafeCall(ps, "GetPlayerName")
    if ok and name then
        local s = Core.Trim(Core.ToLuaString(name))
        if #s > 0 then return s end
    end
    local pnp = Core.SafeGet(ps, "PlayerNamePrivate")
    if pnp then
        local s = Core.Trim(Core.ToLuaString(pnp))
        if #s > 0 then return s end
    end
    return "<Unknown>"
end

--- Crash-safe player identifier (never touches FUniqueNetIdRepl!).
--- NOTE: APlayerState::PlayerId is a temporary per-match session int in UE5.
--- For persistent lists (whitelist, banlist), prefer `Core.GetStablePlayerKey(ps)`.
function Core.GetSafePlayerId(ps)
    if not Core.IsValidObj(ps) then return "" end
    local pid = Core.SafeGet(ps, "PlayerId")
    if type(pid) == "number" and pid ~= 0 then
        return "PID_" .. tostring(pid)
    end
    local name = Core.GetPlayerNameSafe(ps)
    if name ~= "<Unknown>" then
        return "NAME_" .. name:lower()
    end
    if type(pid) == "number" then
        return "PID_" .. tostring(pid)
    end
    return ""
end

--- Stable, cross-match player key based on lowercase player name (never uses temporary session PlayerId).
function Core.GetStablePlayerKey(ps)
    if not Core.IsValidObj(ps) then return "" end
    local name = Core.GetPlayerNameSafe(ps)
    if name ~= "<Unknown>" and #name > 0 then
        return name:lower()
    end
    return ""
end

function Core.FormatMapNameFromPath(fullPath)
    if type(fullPath) ~= "string" then return "this map" end
    local plugin = fullPath:match("/MAP_([A-Za-z0-9_]+)/")
    if plugin and #plugin > 0 then
        plugin = plugin:gsub("^Creative_", "")
        return (plugin:gsub("_", " "))
    end
    local base = fullPath:match("/([A-Za-z0-9_]+)_Main")
    if base and #base > 0 then
        return (base:gsub("_", " "))
    end
    return "this map"
end

--------------------------------------------------------------------------------
-- 5. Cached Splitgate 2 Engine Context (O(1) per-mod singleton cache)
--------------------------------------------------------------------------------

--- Cached O(1) LocalPlayer lookup: UPortalWarsLocalPlayer lives for the entire game session!
--- Using PortalWarsLocalPlayer -> PlayerController -> GameplayStatics:GetGameState(pc) avoids
--- linear GUObjectArray scans (FindAllOf) on the GameThread that cause 30fps micro-stutters.
local CachedLocalPlayer = nil
local CachedGameInstance = nil
local CachedGameplayStatics = nil
local CachedSubLib = nil
local CachedPdsClass = nil
local LastLocalPlayerScan = -100.0
local LastLuaGcTime = -100.0
local LoggedLpDiag = false

function Core.RunLuaGC(force)
    local now = os.clock()
    if not force and (now - LastLuaGcTime) < 5.0 then return false end
    LastLuaGcTime = now
    if force then
        pcall(collectgarbage, "collect")
    else
        -- Smooth incremental GC step on scene/match transitions (avoids simultaneous stop-the-world pauses across VMs!)
        pcall(collectgarbage, "step", 256)
    end
    return true
end

function Core.GetLocalPlayer(forceScan, logFn)
    -- CachedLocalPlayer was already verified non-CDO when cached; avoid GetObjFullName on every O(1) hit!
    if Core.IsValidObj(CachedLocalPlayer) then
        return CachedLocalPlayer
    end
    local now = os.clock()
    if not forceScan and (now - LastLocalPlayerScan) < 12.0 then
        return nil
    end
    LastLocalPlayerScan = now

    local t0 = os.clock()
    local lp = nil

    -- 1) Primary: PortalWarsUIPlayerDataSubsystem -> GetOuter() (already proven 100% reliable on SG2!)
    local sub = Core.FindFirstNonDefaultOf("PortalWarsUIPlayerDataSubsystem")
    if Core.IsValidObj(sub) then
        local okO, outer = Core.SafeCall(sub, "GetOuter")
        if okO and Core.IsValidObj(outer) and not Core.IsCDO(outer) then
            lp = outer
        end
    end

    -- 2) Secondary: concrete PortalWarsLocalPlayer
    if not Core.IsValidObj(lp) then
        lp = Core.FindFirstNonDefaultOf("PortalWarsLocalPlayer")
    end

    -- 3) Tertiary: concrete PortalWarsGameInstance -> LocalPlayers[1]
    if not Core.IsValidObj(lp) then
        local gi = Core.IsValidObj(CachedGameInstance) and CachedGameInstance
            or Core.FindFirstNonDefaultOf("PortalWarsGameInstance")
        if Core.IsValidObj(gi) then
            CachedGameInstance = gi
            local lps = Core.SafeGet(gi, "LocalPlayers")
            if lps then
                local snap = Core.SnapshotTArray(lps)
                if #snap > 0 and Core.IsValidObj(snap[1]) and not Core.IsCDO(snap[1]) then
                    lp = snap[1]
                end
            end
        end
    end

    if Core.IsValidObj(lp) then
        CachedLocalPlayer = lp
        if logFn and not LoggedLpDiag then
            LoggedLpDiag = true
            local dtMs = (os.clock() - t0) * 1000.0
            local pc = Core.SafeGet(lp, "PlayerController")
            logFn(string.format("Cached LocalPlayer in %.1fms: %s (PC=%s)",
                dtMs, Core.GetObjFullName(lp), Core.IsValidObj(pc) and Core.GetObjFullName(pc) or "nil"))
        end
        return lp
    end
    return nil
end

function Core.GetLocalPlayerController(forceScan, logFn)
    local lp = Core.GetLocalPlayer(forceScan, logFn)
    if not Core.IsValidObj(lp) then return nil end
    local pc = Core.SafeGet(lp, "PlayerController")
    if Core.IsValidObj(pc) then
        return pc
    end
    -- Fallback via GameplayStatics:GetPlayerController(lp, 0) in case UPlayer::PlayerController offset differs
    if not Core.IsValidObj(CachedGameplayStatics) then
        local okLib, gsLib = pcall(StaticFindObject, "/Script/Engine.Default__GameplayStatics")
        if okLib and Core.IsValidObj(gsLib) then CachedGameplayStatics = gsLib end
    end
    if Core.IsValidObj(CachedGameplayStatics) then
        local okP, gpc = Core.SafeCall(CachedGameplayStatics, "GetPlayerController", lp, 0)
        if okP and Core.IsValidObj(gpc) then
            return gpc
        end
    end
    return nil
end

function Core.CreateEngineContext(logFn)
    local ctx = {
        cache = {
            ksl = nil,
            gs_lib = nil,
            bot_spawner_cdo = nil,
            game_engine = nil,
            game_state = nil,
            gs_addr = "",
            gs_scored_addr = "",
            non_match_gs_addr = "",
            world = nil,
            world_addr = "",
            game_mode = nil,
            host_pc = nil,
            text_chat_vm = nil,
            ui_player_sub = nil,
            game_lobby_vm = nil,
            last_engine_scan = -100,
            last_gs_scan = -100,
            last_gm_scan = -100,
            last_vm_scan = -100,
            last_pds_scan = -100,
            last_lobby_vm_scan = -100,
        },
        log = logFn or function() end,
    }

    function ctx:GetKismetSystemLibrary()
        if Core.IsValidObj(self.cache.ksl) then return self.cache.ksl end
        local ok, lib = pcall(StaticFindObject, "/Script/Engine.Default__KismetSystemLibrary")
        if ok and Core.IsValidObj(lib) then self.cache.ksl = lib; return lib end
        return nil
    end

    function ctx:GetGameplayStatics()
        if Core.IsValidObj(self.cache.gs_lib) then return self.cache.gs_lib end
        local ok, lib = pcall(StaticFindObject, "/Script/Engine.Default__GameplayStatics")
        if ok and Core.IsValidObj(lib) then self.cache.gs_lib = lib; return lib end
        return nil
    end

    function ctx:GetGameEngine()
        if Core.IsValidObj(self.cache.game_engine) then return self.cache.game_engine end
        local now = os.clock()
        if (now - self.cache.last_engine_scan) < 4.0 then return nil end
        self.cache.last_engine_scan = now
        local eng = Core.FindFirstNonDefaultOfAny({ "PortalWarsGameEngine", "Core1047GameEngine", "GameEngine", "Engine" })
        if Core.IsValidObj(eng) then
            self.cache.game_engine = eng
            return eng
        end
        return nil
    end

    function ctx:ScoreGameState(cand)
        if not Core.IsValidObj(cand) or Core.IsCDO(cand) then return -1 end
        local score = 1
        if Core.IsA(cand, "/Script/PortalWarsCore.PortalWarsGameStateBaseV2") then score = score + 100 end
        if Core.IsA(cand, "/Script/GameFramework1047.GF1047GameStateBase") then score = score + 50 end
        if score < 50 then
            local full = Core.GetObjFullName(cand)
            if full:find("PortalWarsGameState", 1, true) then
                score = score + 100
            elseif full:find("GF1047GameState", 1, true) then
                score = score + 50
            end
        end
        local pa = Core.SafeGet(cand, "PlayerArray")
        if pa then
            local cnt = Core.GetArrayNum(pa)
            if cnt and cnt > 0 then
                score = score + 20 + math.min(cnt, 20)
            end
        end
        return score
    end

    function ctx:PickBestGameState(list)
        if type(list) ~= "table" then return nil, -1 end
        local best, bestScore = nil, -1
        for _, cand in ipairs(list) do
            local sc = self:ScoreGameState(cand)
            if sc > bestScore then
                best, bestScore = cand, sc
            end
        end
        return best, bestScore
    end

    function ctx:ClearMatchCaches()
        local hadMatch = (self.cache.gs_addr ~= nil and self.cache.gs_addr ~= "")
        self.cache.game_state = nil
        self.cache.gs_addr = ""
        self.cache.gs_scored_addr = ""
        self.cache.world = nil
        self.cache.world_addr = ""
        self.cache.game_mode = nil
        self.cache.host_pc = nil
        self.cache.last_gm_scan = -100
        if hadMatch then
            Core.RunLuaGC(false)
        end
    end

    function ctx:SetActiveGameState(gs)
        local addr = Core.IsValidObj(gs) and Core.GetAddressKey(gs) or ""
        if addr ~= self.cache.gs_addr then
            self:ClearMatchCaches()
            self.cache.game_state = Core.IsValidObj(gs) and gs or nil
            self.cache.gs_addr = addr
            if Core.IsValidObj(gs) and self:ScoreGameState(gs) >= 50 then
                self.cache.gs_scored_addr = addr
                self.cache.non_match_gs_addr = ""
                self.log("Locked onto match GameState: " .. Core.GetObjFullName(gs))
            end
        end
    end

    function ctx:GetGameState(forceScan)
        if not forceScan and Core.IsValidObj(self.cache.game_state) then
            if self.cache.gs_addr ~= "" and self.cache.gs_addr == self.cache.gs_scored_addr then
                return self.cache.game_state
            end
            if self:ScoreGameState(self.cache.game_state) >= 50 then
                self.cache.gs_scored_addr = self.cache.gs_addr
                return self.cache.game_state
            end
        end

        local gsLib = self:GetGameplayStatics()

        -- 0) O(1) Zero-Scan Primary Path (0.001ms, ZERO FindAllOf!):
        --    Cached ULocalPlayer / PlayerController -> GameplayStatics:GetGameState(...)
        local lp = Core.GetLocalPlayer(forceScan, self.log)
        local localPC = Core.GetLocalPlayerController(forceScan, self.log)
        local ctxObj = Core.IsValidObj(localPC) and localPC or lp
        if Core.IsValidObj(ctxObj) then
            local pcGS = nil
            if Core.IsValidObj(gsLib) then
                local okG, fg = Core.SafeCall(gsLib, "GetGameState", ctxObj)
                if okG and Core.IsValidObj(fg) then pcGS = fg end
            end
            if not Core.IsValidObj(pcGS) and Core.IsValidObj(localPC) then
                local okW, pw = Core.SafeCall(localPC, "GetWorld")
                if okW and Core.IsValidObj(pw) then
                    local wgs = Core.SafeGet(pw, "GameState")
                    if Core.IsValidObj(wgs) then pcGS = wgs end
                end
            end
            if Core.IsValidObj(pcGS) then
                local pcGsAddr = Core.GetAddressKey(pcGS)
                if not forceScan and pcGsAddr == self.cache.non_match_gs_addr then
                    if Core.IsValidObj(self.cache.game_state) then
                        self:ClearMatchCaches()
                    end
                    return nil
                end
                if not Core.IsCDO(pcGS) then
                    local sc = self:ScoreGameState(pcGS)
                    if sc >= 50 then
                        self:SetActiveGameState(pcGS)
                        return pcGS
                    elseif not forceScan then
                        -- Active non-match GameState (e.g. MainMenuGameState): cache address & skip all FindAllOf scans!
                        self.cache.non_match_gs_addr = pcGsAddr
                        if Core.IsValidObj(self.cache.game_state) then
                            self:ClearMatchCaches()
                        end
                        return nil
                    end
                end
            end
        end

        local now = os.clock()
        if not forceScan and (now - self.cache.last_gs_scan) < 12.0 then
            return Core.IsValidObj(self.cache.game_state) and self.cache.game_state or nil
        end
        self.cache.last_gs_scan = now

        local tScan = os.clock()
        -- 1) Fallback (only when O(1) LocalPlayer path returned no GameState or explicit forceScan):
        --    Try direct concrete PortalWarsGameStateV2 first (1 single scan, 100% reliable on Eden/Containment/etc.)!
        local okPW, allPW = pcall(FindAllOf, "PortalWarsGameStateV2")
        if okPW and type(allPW) == "table" then
            local picked, sc = self:PickBestGameState(allPW)
            if Core.IsValidObj(picked) and sc >= 50 then
                self:SetActiveGameState(picked)
                local dtMs = (os.clock() - tScan) * 1000.0
                if dtMs >= 8.0 then
                    self.log(string.format("[Perf] Fallback PortalWarsGameStateV2 scan took %.1fms", dtMs))
                end
                return picked
            end
        end

        -- 2) Secondary World -> GameState scan ONLY on explicit forceScan (never burn extra scans on idle polls!)
        if forceScan then
            local okWorlds, worlds = pcall(FindAllOf, "World")
            if okWorlds and type(worlds) == "table" then
                local cands, seen = {}, {}
                for _, w in ipairs(worlds) do
                    if Core.IsValidObj(w) then
                        local full = Core.GetObjFullName(w)
                        if not full:find("Default__", 1, true)
                            and not full:find("Sublevels", 1, true)
                            and not full:find("/Temp/Untitled", 1, true)
                            and not full:find("MainMenu", 1, true)
                        then
                            local wgs = Core.SafeGet(w, "GameState")
                            if not Core.IsValidObj(wgs) and Core.IsValidObj(gsLib) then
                                local okG, fg = Core.SafeCall(gsLib, "GetGameState", w)
                                if okG and Core.IsValidObj(fg) then wgs = fg end
                            end
                            if Core.IsValidObj(wgs) and not Core.IsCDO(wgs) then
                                local k = Core.GetAddressKey(wgs)
                                if not seen[k] then seen[k] = true; cands[#cands + 1] = wgs end
                            end
                        end
                    end
                end
                local picked, sc = self:PickBestGameState(cands)
                if Core.IsValidObj(picked) and sc >= 50 then
                    self:SetActiveGameState(picked)
                    return picked
                end
            end

            for _, gsClass in ipairs({ "PortalWarsGameStateBaseV2", "GF1047GameStateBase", "GameStateBase" }) do
                local okG2, allG2 = pcall(FindAllOf, gsClass)
                if okG2 and type(allG2) == "table" then
                    local picked, sc = self:PickBestGameState(allG2)
                    if Core.IsValidObj(picked) and sc >= 50 then
                        self:SetActiveGameState(picked)
                        return picked
                    end
                end
            end
        end

        -- 3) On explicit forceScan (user command): GameMode.GameState + PlayerState/PC fallback
        if forceScan then
            local gm = Core.IsValidObj(self.cache.game_mode) and self.cache.game_mode
                or Core.FindFirstNonDefaultOfAny({ "PortalWarsGameModeV2_BP_C", "PortalWarsGameModeV2", "PortalWarsGameModeBaseV2" })
            if Core.IsValidObj(gm) then
                self.cache.game_mode = gm
                local gmGS = Core.SafeGet(gm, "GameState")
                if Core.IsValidObj(gmGS) and self:ScoreGameState(gmGS) >= 50 then
                    self:SetActiveGameState(gmGS)
                    return gmGS
                end
            end

            if Core.IsValidObj(gsLib) then
                local cands, seen = {}, {}
                for _, clsName in ipairs({ "PlayerState", "PortalWarsPlayerController" }) do
                    local okL, objs = pcall(FindAllOf, clsName)
                    if okL and type(objs) == "table" then
                        for _, obj in ipairs(objs) do
                            if Core.IsValidObj(obj) and not Core.IsCDO(obj) then
                                local okG, fg = Core.SafeCall(gsLib, "GetGameState", obj)
                                if okG and Core.IsValidObj(fg) then
                                    local k = Core.GetAddressKey(fg)
                                    if not seen[k] then seen[k] = true; cands[#cands + 1] = fg end
                                end
                            end
                        end
                    end
                    local picked, sc = self:PickBestGameState(cands)
                    if Core.IsValidObj(picked) and sc >= 50 then
                        self:SetActiveGameState(picked)
                        return picked
                    end
                end
            end
        end

        return Core.IsValidObj(self.cache.game_state) and self.cache.game_state or nil
    end

    local function ExtractWorldFromActor(actor)
        if not Core.IsValidObj(actor) then return nil end
        local okW, gw = Core.SafeCall(actor, "GetWorld")
        if okW and Core.IsValidObj(gw) then return gw end
        local okOuter, lvl = Core.SafeCall(actor, "GetOuter")
        if okOuter and Core.IsValidObj(lvl) then
            local okOuterW, ow = Core.SafeCall(lvl, "GetOuter")
            if okOuterW and Core.IsValidObj(ow) and Core.GetObjFullName(ow):find("World ", 1, true) then
                return ow
            end
        end
        return nil
    end

    function ctx:GetWorld(forceScan)
        local gs = self:GetGameState(forceScan)
        if Core.IsValidObj(gs) then
            if Core.IsValidObj(self.cache.world) then return self.cache.world end
            local w = ExtractWorldFromActor(gs)
            if Core.IsValidObj(w) then
                self.cache.world = w
                self.cache.world_addr = Core.GetAddressKey(w)
                return w
            end
        end

        -- 1b) Fallback via live GameMode actor
        local gm = Core.IsValidObj(self.cache.game_mode) and self.cache.game_mode or (forceScan and self:GetGameMode(true) or nil)
        if Core.IsValidObj(gm) then
            local w = ExtractWorldFromActor(gm)
            if Core.IsValidObj(w) then
                self.cache.world = w
                self.cache.world_addr = Core.GetAddressKey(w)
                return w
            end
        end

        -- 2) Scored UWorld fallback on explicit forceScan (STRICTLY requires live GameState or AuthorityGameMode, sc >= 1!)
        if forceScan then
            local gsLib = self:GetGameplayStatics()
            local okWorlds, worlds = pcall(FindAllOf, "World")
            if okWorlds and type(worlds) == "table" then
                local bestW, bestScore = nil, 0
                for _, w in ipairs(worlds) do
                    if Core.IsValidObj(w) then
                        local full = Core.GetObjFullName(w)
                        if not full:find("Default__", 1, true)
                            and not full:find("Sublevels", 1, true)
                            and not full:find("/Temp/Untitled", 1, true)
                        then
                            local sc = 0
                            local wgs = Core.SafeGet(w, "GameState")
                            if Core.IsValidObj(wgs) then
                                sc = self:ScoreGameState(wgs)
                            elseif Core.IsValidObj(gsLib) then
                                local okG, ggs = Core.SafeCall(gsLib, "GetGameState", w)
                                if okG and Core.IsValidObj(ggs) then sc = self:ScoreGameState(ggs) end
                            end
                            local wgm = Core.SafeGet(w, "AuthorityGameMode")
                            if Core.IsValidObj(wgm) and not Core.IsCDO(wgm) then
                                sc = sc + 10
                            end
                            if sc > bestScore then bestW, bestScore = w, sc end
                        end
                    end
                end
                if Core.IsValidObj(bestW) and bestScore >= 1 then
                    self.cache.world = bestW
                    self.cache.world_addr = Core.GetAddressKey(bestW)
                    return bestW
                end
            end
        end

        return Core.IsValidObj(self.cache.world) and self.cache.world or nil
    end

    function ctx:GetGameMode(forceScan)
        local gs = self:GetGameState(forceScan)
        if Core.IsValidObj(self.cache.game_mode) then return self.cache.game_mode end
        if Core.IsValidObj(gs) then
            local gm = Core.SafeGet(gs, "AuthorityGameMode")
            if Core.IsValidObj(gm) and not Core.IsCDO(gm) then
                self.cache.game_mode = gm
                return gm
            end
            local gsLib = self:GetGameplayStatics()
            if Core.IsValidObj(gsLib) then
                local okGM, gm2 = Core.SafeCall(gsLib, "GetGameMode", gs)
                if okGM and Core.IsValidObj(gm2) and not Core.IsCDO(gm2) then
                    self.cache.game_mode = gm2
                    return gm2
                end
            end
        end
        -- NEVER run GUObjectArray FindAllOf/FindFirstOf scans on idle polls (clients/MainMenu have no GameMode)!
        if not forceScan then return nil end
        local now = os.clock()
        self.cache.last_gm_scan = now
        local gm = Core.FindFirstNonDefaultOfAny({ "PortalWarsGameModeV2_BP_C", "PortalWarsGameModeV2", "PortalWarsGameModeBaseV2", "GF1047GameModeBase" })
        if Core.IsValidObj(gm) then self.cache.game_mode = gm; return gm end
        return nil
    end

    function ctx:GetHostPlayerController(forceScan)
        local gs = self:GetGameState(forceScan)
        if Core.IsValidObj(self.cache.host_pc) then return self.cache.host_pc end
        local gsLib = self:GetGameplayStatics()
        local wctx = Core.IsValidObj(gs) and gs or self:GetWorld(forceScan)
        if Core.IsValidObj(gsLib) and Core.IsValidObj(wctx) then
            local okPC, pc = Core.SafeCall(gsLib, "GetPlayerController", wctx, 0)
            if okPC and Core.IsValidObj(pc) then
                self.cache.host_pc = pc
                return pc
            end
        end
        local w = self:GetWorld(forceScan)
        if Core.IsValidObj(w) then
            local gi = Core.SafeGet(w, "OwningGameInstance")
            local lps = Core.IsValidObj(gi) and Core.SafeGet(gi, "LocalPlayers") or nil
            if lps then
                local snap = Core.SnapshotTArray(lps)
                if #snap > 0 and Core.IsValidObj(snap[1]) then
                    local pc = Core.SafeGet(snap[1], "PlayerController")
                    if Core.IsValidObj(pc) then
                        self.cache.host_pc = pc
                        return pc
                    end
                end
            end
        end
        return nil
    end

    function ctx:GetWorldSettings()
        local w = self:GetWorld()
        if Core.IsValidObj(w) then
            local lvl = Core.SafeGet(w, "PersistentLevel")
            if Core.IsValidObj(lvl) then
                local ws = Core.SafeGet(lvl, "WorldSettings")
                if Core.IsValidObj(ws) then return ws end
            end
            local okWS, ws = Core.SafeCall(w, "K2_GetWorldSettings")
            if okWS and Core.IsValidObj(ws) then return ws end
        end
        return nil
    end

    function ctx:IsListenServerHost(forceScan)
        local gs = self:GetGameState(forceScan)
        if Core.IsValidObj(gs) then
            local okAuth, hasAuth = Core.SafeCall(gs, "HasAuthority")
            if okAuth and hasAuth == true then return true end
            if Core.SafeGet(gs, "Role") == 3 then return true end
            local authGM = Core.SafeGet(gs, "AuthorityGameMode")
            if Core.IsValidObj(authGM) and not Core.IsCDO(authGM) then return true end
        end
        if Core.IsValidObj(self:GetGameMode(forceScan)) then return true end
        local pc = self:GetHostPlayerController(forceScan)
        if Core.IsValidObj(pc) then
            local okA, hasA = Core.SafeCall(pc, "HasAuthority")
            if okA and hasA == true then return true end
        end
        return false
    end

    function ctx:GetPlayerDataSubsystem(forceScan)
        if Core.IsValidObj(self.cache.ui_player_sub) then return self.cache.ui_player_sub end
        -- O(1) LocalPlayerSubsystem path via SubsystemBlueprintLibrary (ZERO GUObjectArray scan!)
        local lp = Core.GetLocalPlayer(false)
        if Core.IsValidObj(lp) then
            if not Core.IsValidObj(CachedSubLib) then
                local okL, lib = pcall(StaticFindObject, "/Script/Engine.Default__SubsystemBlueprintLibrary")
                if okL and Core.IsValidObj(lib) then CachedSubLib = lib end
            end
            if not Core.IsValidObj(CachedPdsClass) then
                local okC, cls = pcall(StaticFindObject, "/Script/PortalWarsUI.PortalWarsUIPlayerDataSubsystem")
                if okC and Core.IsValidObj(cls) then CachedPdsClass = cls end
            end
            if Core.IsValidObj(CachedSubLib) and Core.IsValidObj(CachedPdsClass) then
                local okS, sub = Core.SafeCall(CachedSubLib, "GetLocalPlayerSubSystemFromPlayerController", Core.GetLocalPlayerController(false), CachedPdsClass)
                if not (okS and Core.IsValidObj(sub)) then
                    okS, sub = Core.SafeCall(CachedSubLib, "GetLocalPlayerSubsystem", lp, CachedPdsClass)
                end
                if okS and Core.IsValidObj(sub) then
                    self.cache.ui_player_sub = sub
                    return sub
                end
            end
        end
        local now = os.clock()
        if not forceScan and (now - (self.cache.last_pds_scan or -100)) < 15.0 then return nil end
        self.cache.last_pds_scan = now
        local sub = Core.FindFirstNonDefaultOf("PortalWarsUIPlayerDataSubsystem")
        if Core.IsValidObj(sub) then
            self.cache.ui_player_sub = sub
            return sub
        end
        return nil
    end

    function ctx:GetGameLobbyVM(forceScan)
        if Core.IsValidObj(self.cache.game_lobby_vm) then return self.cache.game_lobby_vm end
        local sub = self:GetPlayerDataSubsystem(forceScan)
        if Core.IsValidObj(sub) then
            local lvm = Core.SafeGet(sub, "GameLobbyVM")
            if Core.IsValidObj(lvm) then
                self.cache.game_lobby_vm = lvm
                return lvm
            end
        end
        -- NEVER run linear GUObjectArray scans on idle polls when GameLobbyVM is absent!
        if not forceScan then return nil end
        local lvm = Core.FindFirstNonDefaultOf("PortalWarsUIGameLobbyViewModel")
        if Core.IsValidObj(lvm) then
            self.cache.game_lobby_vm = lvm
            return lvm
        end
        return nil
    end

    function ctx:IsCustomLobbyLeader()
        local lvm = self:GetGameLobbyVM(false)
        if not Core.IsValidObj(lvm) then return false end
        local sub = self:GetPlayerDataSubsystem(false)
        if Core.IsValidObj(sub) then
            local okL, isLeader = Core.SafeCall(sub, "IsLocalPlayerLobbyLeader")
            if okL and isLeader == true then return true end
        end
        local localLP = Core.SafeGet(lvm, "LocalLobbyPlayer")
        if Core.IsValidObj(localLP) then
            if Core.SafeGet(localLP, "bIsLobbyLeader") == true then return true end
            local leaderLP = Core.SafeGet(lvm, "LobbyLeader")
            if Core.IsValidObj(leaderLP) and Core.GetAddressKey(localLP) == Core.GetAddressKey(leaderLP) then
                return true
            end
        end
        return false
    end

    --- Returns `"match"` when hosting a live match, `"lobby"` when leader of a Custom Lobby
    --- outside a match, or `"none"` otherwise.
    function ctx:GetHostContext(forceScan)
        if self:IsListenServerHost(forceScan) then return "match" end
        if self:IsCustomLobbyLeader() then return "lobby" end
        return "none"
    end

    function ctx:GetTextChatVM(forceScan)
        if Core.IsValidObj(self.cache.text_chat_vm) then return self.cache.text_chat_vm end
        local sub = self:GetPlayerDataSubsystem(false)
        if Core.IsValidObj(sub) then
            local vm = Core.SafeGet(sub, "TextChatVM")
            if Core.IsValidObj(vm) then self.cache.text_chat_vm = vm; return vm end
        end
        local now = os.clock()
        if not forceScan and (now - self.cache.last_vm_scan) < 15.0 then return nil end
        self.cache.last_vm_scan = now
        local vm = Core.FindFirstNonDefaultOf("PortalWarsUITextChatViewModel")
        if Core.IsValidObj(vm) then self.cache.text_chat_vm = vm; return vm end
        return nil
    end

    function ctx:GetCurrentMapPath()
        local gs = self:GetGameState()
        if Core.IsValidObj(gs) then
            local full = Core.GetObjFullName(gs)
            local pkg = full:match("%s+(/[^%.%s]+)")
            if pkg and #pkg > 1 then return pkg end
        end
        local w = self:GetWorld()
        if Core.IsValidObj(w) then
            local full = Core.GetObjFullName(w)
            local pkg = full:match("%s+(/[^%.%s]+)")
            if pkg and #pkg > 1 then return pkg end
        end
        return nil
    end

    function ctx:GetCurrentMapDisplayName()
        local path = self:GetCurrentMapPath()
        if path then return Core.FormatMapNameFromPath(path) end
        return "this map"
    end

    local function ResolveChatSender(fromPlayerState, gs)
        local sender = fromPlayerState
        if not Core.IsValidObj(sender) then
            local pc = ctx:GetHostPlayerController()
            if Core.IsValidObj(pc) then sender = Core.SafeGet(pc, "PlayerState") end
        end
        if not Core.IsValidObj(sender) and Core.IsValidObj(gs) then
            local pa = Core.SafeGet(gs, "PlayerArray")
            if pa then
                for _, ps in ipairs(Core.SnapshotTArray(pa)) do
                    if Core.IsValidObj(ps) and not Core.IsBotPlayerState(ps) then
                        sender = ps
                        break
                    end
                end
            end
        end
        return sender
    end

    local function SplitChatLines(message, maxLen)
        local limit = maxLen or 160
        local out = {}
        local raw = tostring(message or "")
        for paragraph in (raw .. "\n"):gmatch("(.-)\n") do
            local line = Core.Trim(paragraph)
            while #line > limit do
                local cut = limit
                local sp = line:sub(1, limit):match(".*()%s+")
                if sp and sp > math.floor(limit * 0.4) then
                    cut = sp - 1
                end
                out[#out + 1] = Core.Trim(line:sub(1, cut))
                line = Core.Trim(line:sub(cut + 1))
            end
            if #line > 0 then
                out[#out + 1] = line
            end
        end
        return out
    end

    local function SendSingleBroadcastLine(gs, sender, line, channelTagName)
        local tag = { TagName = FName(channelTagName or "UI.Chat.Text.Channel.Lobby") }
        local textMsg = Core.MakeFText(line)
        local ok, err = Core.SafeCall(gs, "MulticastChatMessage", tag, sender, textMsg)
        if ok then return true end

        -- Fallback: per-controller ClientSendChatMessage (iterate PlayerArray first to avoid FindAllOf!)
        local sentAny = false
        local pa = Core.SafeGet(gs, "PlayerArray")
        if pa then
            for _, ps in ipairs(Core.SnapshotTArray(pa)) do
                if Core.IsValidObj(ps) and not Core.IsBotPlayerState(ps) then
                    local okO, owner = Core.SafeCall(ps, "GetOwner")
                    if okO and Core.IsValidObj(owner) and not Core.IsCDO(owner) then
                        if Core.SafeCall(owner, "ClientSendChatMessage", tag, sender, textMsg) then
                            sentAny = true
                        end
                    end
                end
            end
        end
        if not sentAny then
            local okPCs, pcs = pcall(FindAllOf, "PortalWarsPlayerController")
            if okPCs and type(pcs) == "table" then
                for _, pc in ipairs(pcs) do
                    if Core.IsValidObj(pc) and not Core.IsCDO(pc) then
                        if Core.SafeCall(pc, "ClientSendChatMessage", tag, sender, textMsg) then
                            sentAny = true
                        end
                    end
                end
            end
        end
        if not sentAny then
            ctx.log("WARNING: BroadcastLobbyChat failed (" .. tostring(err) .. ")")
        end
        return sentAny
    end

    local function FindFunctionOnClass(obj, fnName)
        if not Core.IsValidObj(obj) then return nil end
        local okCls, cls = pcall(function() return obj:GetClass() end)
        if not (okCls and Core.IsValidObj(cls)) then return nil end
        local cur = cls
        local depth = 0
        while Core.IsValidObj(cur) and depth < 10 do
            depth = depth + 1
            local found = nil
            pcall(function()
                if cur.ForEachFunction then
                    cur:ForEachFunction(function(fn)
                        if not found and Core.IsValidObj(fn) then
                            local okN, n = pcall(function() return fn:GetFName():ToString() end)
                            if okN and n == fnName then found = fn end
                        end
                    end)
                end
            end)
            if found then return found end
            local okSup, sup = pcall(function() return cur:GetSuperStruct() end)
            if okSup and Core.IsValidObj(sup) and sup ~= cur then cur = sup else break end
        end
        return nil
    end

    local function TrySendCustomLobbyChatLine(line, channelTagName)
        local tag = { TagName = FName(channelTagName or "UI.Chat.Text.Channel.Lobby") }
        local textMsg = Core.MakeFText(line)
        local sendNames = {
            "SendTextMessage", "SendMessage", "SendChatMessage",
            "SubmitMessage", "SubmitChatMessage", "SendOutgoingMessage",
            "SendLobbyMessage", "SendLobbyChatMessage", "TrySendMessage",
            "TrySendChatMessage", "BroadcastChatMessage",
        }

        -- 1) Live PortalWarsUITextChatWidget (WBP_TextChat -> verified UFn: SendMessage(FText))
        local chatWidget = Core.FindLiveWidgetOf("PortalWarsUITextChatWidget")
        if Core.IsValidObj(chatWidget) then
            if Core.SafeCall(chatWidget, "SendMessage", textMsg) then
                return true
            end
            for _, fnName in ipairs(sendNames) do
                if FindFunctionOnClass(chatWidget, fnName) then
                    if Core.SafeCall(chatWidget, fnName, textMsg)
                        or Core.SafeCall(chatWidget, fnName, line)
                        or Core.SafeCall(chatWidget, fnName, tag, textMsg)
                        or Core.SafeCall(chatWidget, fnName, tag, line)
                    then
                        return true
                    end
                end
            end
        end

        -- 2) Live OF1047ChatSubsystem
        local chatSub = Core.FindFirstNonDefaultOf("OF1047ChatSubsystem")
        if not Core.IsValidObj(chatSub) then
            local lvm = ctx:GetGameLobbyVM()
            chatSub = Core.IsValidObj(lvm) and Core.SafeGet(lvm, "CachedChatSubsystem") or nil
        end
        if Core.IsValidObj(chatSub) then
            for _, fnName in ipairs(sendNames) do
                if FindFunctionOnClass(chatSub, fnName) then
                    if Core.SafeCall(chatSub, fnName, line)
                        or Core.SafeCall(chatSub, fnName, textMsg)
                        or Core.SafeCall(chatSub, fnName, tag, line)
                        or Core.SafeCall(chatSub, fnName, tag, textMsg)
                    then
                        return true
                    end
                end
            end
        end

        -- 3) PortalWarsUIChatHelpers BlueprintFunctionLibrary
        local okH, chatHelpers = pcall(StaticFindObject, "/Script/PortalWarsUI.Default__PortalWarsUIChatHelpers")
        if okH and Core.IsValidObj(chatHelpers) then
            local world = ctx:GetWorld(false) or chatWidget or chatSub
            for _, fnName in ipairs(sendNames) do
                if FindFunctionOnClass(chatHelpers, fnName) then
                    if Core.SafeCall(chatHelpers, fnName, world, line)
                        or Core.SafeCall(chatHelpers, fnName, world, textMsg)
                        or Core.SafeCall(chatHelpers, fnName, world, tag, textMsg)
                    then
                        return true
                    end
                end
            end
        end

        return false
    end

    function ctx:BroadcastLobbyChat(fromPlayerState, message, channelTagName)
        local lines = SplitChatLines(message, 160)
        if #lines == 0 then return false end

        local gs = self:GetGameState(false)
        if not Core.IsValidObj(gs) then
            gs = self:GetGameState(true)
        end
        if not Core.IsValidObj(gs) then
            -- Outside of a match (Custom Lobby): try sending through TextChatVM / CachedChatSubsystem
            local okFirst = TrySendCustomLobbyChatLine(lines[1], channelTagName)
            if okFirst then
                for i = 2, #lines do
                    local lineCopy = lines[i]
                    Core.DelayGameThread((i - 1) * 80, function()
                        TrySendCustomLobbyChatLine(lineCopy, channelTagName)
                    end)
                end
            end
            return okFirst
        end

        local sender = ResolveChatSender(fromPlayerState, gs)
        local okFirst = SendSingleBroadcastLine(gs, sender, lines[1], channelTagName)
        for i = 2, #lines do
            local lineCopy = lines[i]
            local delayMs = (i - 1) * 60
            Core.DelayGameThread(delayMs, function()
                local curGS = Core.IsValidObj(gs) and gs or self:GetGameState(false)
                if Core.IsValidObj(curGS) then
                    local curSender = Core.IsValidObj(sender) and sender or ResolveChatSender(nil, curGS)
                    SendSingleBroadcastLine(curGS, curSender, lineCopy, channelTagName)
                end
            end)
        end
        return okFirst
    end

    function ctx:SendPlayerChat(targetPC, fromPlayerState, message, channelTagName)
        if not Core.IsValidObj(targetPC) then
            return self:BroadcastLobbyChat(fromPlayerState, message, channelTagName)
        end
        local gs = self:GetGameState(false)
        local sender = ResolveChatSender(fromPlayerState, gs)
        local tag = { TagName = FName(channelTagName or "UI.Chat.Text.Channel.Lobby") }
        local lines = SplitChatLines(message, 160)
        if #lines == 0 then return false end

        local okFirst = Core.SafeCall(targetPC, "ClientSendChatMessage", tag, sender, Core.MakeFText(lines[1]))
        for i = 2, #lines do
            local lineCopy = lines[i]
            Core.DelayGameThread((i - 1) * 60, function()
                if Core.IsValidObj(targetPC) then
                    Core.SafeCall(targetPC, "ClientSendChatMessage", tag, sender, Core.MakeFText(lineCopy))
                end
            end)
        end
        return okFirst
    end

    return ctx
end

--------------------------------------------------------------------------------
-- 6. Single-Threaded GameThread Timers (Zero Async Lua VM Race Conditions!)
--------------------------------------------------------------------------------

--- Schedules a one-shot callback strictly on the Unreal GameThread after `delayMs` ms.
--- Uses UE4SS v4's native `ExecuteInGameThreadWithDelay` (no concurrent Lua async thread!).
function Core.DelayGameThread(delayMs, fn)
    local ms = math.max(1, math.floor(tonumber(delayMs) or 100))
    if type(ExecuteInGameThreadWithDelay) == "function" then
        return ExecuteInGameThreadWithDelay(ms, function()
            pcall(fn)
        end)
    end
    return ExecuteWithDelay(ms, function()
        ExecuteInGameThread(function()
            pcall(fn)
        end)
    end)
end

--- Schedules a repeating callback strictly on the Unreal GameThread every `delayMs` ms.
--- Return `true` from `fn` to cancel the loop cleanly via `CancelDelayedAction`.
--- Uses UE4SS v4's native `LoopInGameThreadWithDelay` (zero async Lua VM heap corruption!).
function Core.LoopGameThread(delayMs, fn)
    local ms = math.max(50, math.floor(tonumber(delayMs) or 1000))
    if type(LoopInGameThreadWithDelay) == "function" then
        local handle = nil
        handle = LoopInGameThreadWithDelay(ms, function()
            local ok, shouldStop = pcall(fn)
            if ok and shouldStop == true then
                if handle ~= nil and type(CancelDelayedAction) == "function" then
                    pcall(CancelDelayedAction, handle)
                end
                return true
            end
            return false
        end)
        return handle
    end
    return LoopAsync(ms, function()
        ExecuteInGameThread(function()
            pcall(fn)
        end)
        return false
    end)
end

--------------------------------------------------------------------------------
-- 7. Shared Match Helpers & Cross-VM Host Command Bus (UE4SS ModRef IPC)
--------------------------------------------------------------------------------

--- Lightweight O(1) snapshot of connected match players (PlayerState + Controller).
--- Never calls FindAllOf; safe to use from any Host mod (HostAdmin, HostMaps, etc.).
function Core.GetConnectedMatchPlayers(engineCtx)
    local out = {}
    if not engineCtx then return out end
    local gs = engineCtx:GetGameState(false)
    if not Core.IsValidObj(gs) then return out end
    local arr = Core.SafeGet(gs, "PlayerArray")
    if not arr then return out end

    for _, ps in ipairs(Core.SnapshotTArray(arr)) do
        if Core.IsValidObj(ps) and not Core.IsCDO(ps) then
            local isBot = Core.IsBotPlayerState(ps)
            local pc = nil
            local okO, owner = Core.SafeCall(ps, "GetOwner")
            if okO and Core.IsValidObj(owner) then
                pc = owner
            elseif not isBot then
                local pawn = Core.SafeGet(ps, "PawnPrivate")
                if Core.IsValidObj(pawn) then
                    local ctrl = Core.SafeGet(pawn, "Controller")
                    if Core.IsValidObj(ctrl) then pc = ctrl end
                end
            end
            local isHost = false
            if not isBot and Core.IsValidObj(pc) then
                local okL, isLocal = Core.SafeCall(pc, "IsLocalPlayerController")
                isHost = (okL and isLocal == true)
            end
            out[#out + 1] = {
                ps = ps,
                pc = pc,
                name = Core.GetPlayerNameSafe(ps),
                unique_id = Core.GetSafePlayerId(ps),
                is_bot = isBot,
                is_host = isHost,
            }
        end
    end
    return out
end

--- Sets remaining match timer seconds across RoundTimerComponent, RoundTimer options, and GameState.
--- Shared by HostMutators (!time) and HostMaps (EndCurrentMatchCleanly fallback).
function Core.SetMatchTimerSeconds(engineCtx, seconds)
    local secs = tonumber(seconds)
    if not secs or secs < 0 then return false, "Usage: !time <seconds>" end
    if not engineCtx then return false, "No engine context." end

    local world = engineCtx:GetWorld()
    local worldTime = 0.0
    if Core.IsValidObj(world) then
        local okT, t = Core.SafeCall(world, "GetTimeSeconds")
        if okT and type(t) == "number" then
            worldTime = t
        else
            local ts = Core.SafeGet(world, "TimeSeconds")
            if type(ts) == "number" then worldTime = ts end
        end
    end

    local updated = {}
    local okTimers, timers = pcall(FindAllOf, "GF1047RoundTimerComponent")
    if okTimers and timers then
        local n = 0
        for _, comp in ipairs(timers) do
            if Core.IsValidObj(comp) and not Core.IsCDO(comp) then
                local td = Core.SafeGet(comp, "TimerData")
                if td ~= nil then
                    local okSet = pcall(function()
                        td.EndTime = math.floor(worldTime + secs)
                        td.bHasEnded = (secs <= 0)
                        td.bIsPaused = false
                    end)
                    if okSet then n = n + 1 end
                end
            end
        end
        if n > 0 then updated[#updated + 1] = "RoundTimer(" .. n .. ")" end
    end

    local okOpts, opts = pcall(FindAllOf, "GF1047GameOptions_RoundTimer")
    if okOpts and opts then
        local n = 0
        for _, o in ipairs(opts) do
            if Core.IsValidObj(o) and Core.SafeSet(o, "RoundLength", secs) then n = n + 1 end
        end
        if n > 0 then updated[#updated + 1] = "RoundTimerOptions(" .. n .. ")" end
    end

    local gs = engineCtx:GetGameState()
    if Core.IsValidObj(gs) then
        if Core.SafeSet(gs, "RemainingTime", math.floor(secs)) then
            updated[#updated + 1] = "RemainingTime=" .. tostring(math.floor(secs))
        end
        if Core.SafeGet(gs, "ServerDefaultTimerBaseTime") ~= nil then
            Core.SafeSet(gs, "ServerDefaultTimerBaseTime", worldTime + secs)
        end
    end

    if #updated == 0 then return false, "No active timer found." end
    return true, "Match time set to " .. tostring(secs) .. "s (" .. table.concat(updated, ", ") .. ")."
end

local EXCLUDED_UE4SS_CORE_MODS = {
    consolecommandsmod = true,
    keybinds = true,
    cheatmanagerenablermod = true,
    consoleenablermod = true,
    splitsscreenmod = true,
    splitscreenmod = true,
    linetracemod = true,
    bpml_genericfunctions = true,
    bpmodloadermod = true,
    jsbluaprofilermod = true,
}

--- Parses SplitgateMods/mods.txt and returns the ordered list of active user mods.
function Core.ReadActiveModsFromTxt(modDirOrRoot)
    local norm = tostring(modDirOrRoot or "SplitgateMods"):gsub("\\", "/")
    local modsRoot = norm:match("^(.-/SplitgateMods)")
        or norm:match("^(.-/Mods)")
        or norm:match("^(.*)/[^/]+/$")
        or norm:gsub("/+$", "")
    local txtPath = modsRoot .. "/mods.txt"
    local text = Core.ReadFile(txtPath)
    if not text then return {} end

    local active, seen = {}, {}
    for rawLine in text:gmatch("[^\r\n]+") do
        local line = Core.Trim(rawLine)
        if #line > 0 and line:sub(1, 1) ~= ";" and line:sub(1, 1) ~= "#" and line:sub(1, 2) ~= "//" then
            local name, val = line:match("^([^:]+):%s*([^;#]+)")
            if name and val then
                name = Core.Trim(name)
                val = Core.Trim(val):lower()
                local k = name:lower()
                if (val == "1" or val == "true") and #name > 0 and not seen[k] and not EXCLUDED_UE4SS_CORE_MODS[k] then
                    seen[k] = true
                    if Core.FileExists(modsRoot .. "/" .. name .. "/Scripts/main.lua") then
                        active[#active + 1] = name
                    end
                end
            end
        end
    end
    return active
end

-- UE4SS ModRef SharedVariable primitive wrappers (only string/number/boolean/UObject allowed!)
local function _hbGet(mr, k) return mr:GetSharedVariable(k) end
local function _hbSet(mr, k, v) mr:SetSharedVariable(k, v) end

local function HB_GetVar(key)
    local mr = _G and _G.ModRef
    if mr == nil then return nil end
    local ok, val = pcall(_hbGet, mr, key)
    if ok then return val end
    return nil
end

local function HB_SetVar(key, val)
    local mr = _G and _G.ModRef
    if mr == nil then return false end
    local ok = pcall(_hbSet, mr, key, val)
    return ok
end

local function HB_SplitCsv(str)
    local out = {}
    if type(str) ~= "string" or #str == 0 then return out end
    for item in str:gmatch("[^,]+") do
        local t = Core.Trim(item)
        if #t > 0 then out[#out + 1] = t end
    end
    return out
end

local HB_KEY_PROVIDER     = "SG2_HB_PROVIDER"
local HB_KEY_CFG_REV      = "SG2_HB_CFG_REV"
local HB_KEY_CFG_JSON     = "SG2_HB_CFG_JSON"
local HB_KEY_MODS_LIST    = "SG2_HB_MODS_LIST"
local HB_KEY_REG_REV      = "SG2_HB_REGISTRY_REV"
local HB_KEY_RELOAD_SEQ   = "SG2_HB_RELOAD_SEQ"
local HB_PREFIX_META      = "SG2_HB_MOD_META_"
local HB_PREFIX_STATUS    = "SG2_HB_STATUS_"
local HB_PREFIX_CMD_SEQ   = "SG2_HB_CMD_SEQ_"
local HB_PREFIX_CMD_ITEM  = "SG2_HB_CMD_"

-- Centralized ChatBus SharedVariables (1 TextChatVM poller across ALL mods -> O(1) integer check for all others!)
local CB_KEY_OWNER        = "SG2_CB_OWNER"
local CB_KEY_SEQ          = "SG2_CB_SEQ"
local CB_PREFIX_SLOT      = "SG2_CB_MSG_"
local CB_RING_SIZE        = 64

--- Centralized cross-VM ChatBus participant (zero-reflection O(1) integer check for subscribers!).
--- Guarantees ONLY ONE Lua VM polls `TextChatVM.ChatEntries:GetArrayNum()` across the entire mod suite
--- (HostAdmin claims ownership synchronously; if HostAdmin is disabled, the first active subscriber elects itself).
function Core.CreateChatBusSubscriber(opts)
    opts = opts or {}
    local modName = tostring(opts.mod_name or "Mod")
    local engine = opts.engine
    local resolveVmFn = opts.resolve_vm
    local isPrimary = (opts.is_primary == true)

    local sub = {
        mod_name = modName,
        is_publisher = false,
        _checked_election = false,
        _last_seq = tonumber(HB_GetVar(CB_KEY_SEQ)) or 0,
        _vm_addr = "",
        _last_chat_cnt = 0,
        _seen_addrs = {},
        _local_vm_addr = "",
        _local_last_cnt = 0,
    }

    if isPrimary and (_G and _G.ModRef ~= nil) then
        sub.is_publisher = true
        HB_SetVar(CB_KEY_OWNER, modName)
    end

    local function ResolveVM()
        if type(resolveVmFn) == "function" then
            local ok, vm = pcall(resolveVmFn)
            if ok and Core.IsValidObj(vm) then return vm end
        end
        if engine and engine.GetTextChatVM then
            return engine:GetTextChatVM()
        end
        return nil
    end

    local function PublishNewChatEntries()
        local vm = ResolveVM()
        if not Core.IsValidObj(vm) then return end

        local entries = Core.SafeGet(vm, "ChatEntries")
        if entries == nil then return end

        local cnt = Core.GetArrayNum(entries)
        if not cnt then return end

        local vmAddr = Core.GetAddressKey(vm)
        if vmAddr ~= sub._vm_addr then
            sub._vm_addr = vmAddr
            sub._last_chat_cnt = cnt
            sub._seen_addrs = {}
            return
        end
        if cnt < sub._last_chat_cnt then
            sub._last_chat_cnt = cnt
            return
        end
        if cnt == sub._last_chat_cnt then return end

        local prev = sub._last_chat_cnt
        sub._last_chat_cnt = cnt
        local snap = Core.SnapshotTArray(entries)
        local curSeq = tonumber(HB_GetVar(CB_KEY_SEQ)) or 0

        for i = prev + 1, #snap do
            local entryVM = snap[i]
            if Core.IsValidObj(entryVM) then
                local addrKey = Core.GetAddressKey(entryVM)
                if not sub._seen_addrs[addrKey] then
                    local msg = Core.Trim(Core.ToLuaString(Core.SafeGet(entryVM, "Message")))
                    if #msg > 0 then
                        sub._seen_addrs[addrKey] = true
                        local senderName = Core.Trim(Core.ToLuaString(Core.SafeGet(entryVM, "SenderPlayerName")))
                        local rawLocal = Core.SafeGet(entryVM, "bSenderIsLocalPlayer")
                        local isLocal = (rawLocal == true or rawLocal == 1)
                        local okEnc, encoded = pcall(json.encode, {
                            addr = addrKey,
                            msg = msg,
                            sender = senderName,
                            is_local = isLocal,
                        }, false)
                        if okEnc and type(encoded) == "string" then
                            curSeq = curSeq + 1
                            local slotIdx = ((curSeq - 1) % CB_RING_SIZE) + 1
                            HB_SetVar(CB_PREFIX_SLOT .. tostring(slotIdx), encoded)
                            HB_SetVar(CB_KEY_SEQ, curSeq)
                        end
                    end
                end
            end
        end
    end

    local function PollLocalFallback(onEntry)
        local vm = ResolveVM()
        if not Core.IsValidObj(vm) then return end
        local entries = Core.SafeGet(vm, "ChatEntries")
        if entries == nil then return end
        local cnt = Core.GetArrayNum(entries)
        if not cnt then return end

        local vmAddr = Core.GetAddressKey(vm)
        if vmAddr ~= sub._local_vm_addr then
            sub._local_vm_addr = vmAddr
            sub._local_last_cnt = cnt
            sub._seen_addrs = {}
            return
        end
        if cnt < sub._local_last_cnt then
            sub._local_last_cnt = cnt
            return
        end
        if cnt == sub._local_last_cnt then return end

        local prev = sub._local_last_cnt
        sub._local_last_cnt = cnt
        local snap = Core.SnapshotTArray(entries)
        for i = prev + 1, #snap do
            local entryVM = snap[i]
            if Core.IsValidObj(entryVM) then
                local addrKey = Core.GetAddressKey(entryVM)
                if not sub._seen_addrs[addrKey] then
                    local msg = Core.Trim(Core.ToLuaString(Core.SafeGet(entryVM, "Message")))
                    if #msg > 0 then
                        sub._seen_addrs[addrKey] = true
                        local senderName = Core.Trim(Core.ToLuaString(Core.SafeGet(entryVM, "SenderPlayerName")))
                        local rawLocal = Core.SafeGet(entryVM, "bSenderIsLocalPlayer")
                        local isLocal = (rawLocal == true or rawLocal == 1)
                        pcall(onEntry, {
                            addr = addrKey,
                            msg = msg,
                            sender = senderName,
                            is_local = isLocal,
                        })
                    end
                end
            end
        end
    end

    --- Polls for new chat entries and invokes `onEntry({ addr, msg, sender, is_local })` for each unseen message.
    function sub.Poll(onEntry)
        if _G == nil or _G.ModRef == nil then
            if type(onEntry) == "function" then
                PollLocalFallback(onEntry)
            end
            return
        end

        if not sub.is_publisher and not sub._checked_election then
            sub._checked_election = true
            local owner = HB_GetVar(CB_KEY_OWNER)
            if type(owner) ~= "string" or #owner == 0 then
                sub.is_publisher = true
                HB_SetVar(CB_KEY_OWNER, modName)
            end
        end

        if sub.is_publisher then
            PublishNewChatEntries()
        end

        local curSeq = tonumber(HB_GetVar(CB_KEY_SEQ)) or 0
        if curSeq <= sub._last_seq then return end

        local startSeq = math.max(sub._last_seq + 1, curSeq - CB_RING_SIZE + 1)
        sub._last_seq = curSeq
        if type(onEntry) ~= "function" then return end

        for s = startSeq, curSeq do
            local slotIdx = ((s - 1) % CB_RING_SIZE) + 1
            local raw = HB_GetVar(CB_PREFIX_SLOT .. tostring(slotIdx))
            if type(raw) == "string" and #raw > 0 then
                local okDec, item = pcall(json.decode, raw)
                if okDec and type(item) == "table" and type(item.msg) == "string" and #item.msg > 0 then
                    pcall(onEntry, item)
                end
            end
        end
    end

    return sub
end

local DEFAULT_BUS_CONFIG = {
    enabled = true,
    command_prefix = "!",
    chat_feedback = true,
    notify_denied = true,
    chat_channel = "UI.Chat.Text.Channel.Lobby",
    chat_prefix = "[HostAdmin] ",
    command_permissions = {},
    whitelist_names = {},
    admin_unique_ids = {},
}

--- Creates a cross-VM Host Command & Permission Bus participant using UE4SS ModRef SharedVariables.
--- Guarantees ONLY ONE TextChatVM poller across all active Host* mods, centralized permission/whitelist
--- checks, dynamic !help / !mods aggregation, unified chat feedback, and !reload broadcast.
--- If the primary provider (HostAdmin) is disabled in mods.txt, the first active Host* sub-mod
--- automatically elects itself on its first tick as a Host-only fallback provider (zero errors).
function Core.CreateHostBus(opts)
    opts = opts or {}
    local modName = tostring(opts.mod_name or "HostMod")
    local modDir = tostring(opts.mod_dir or ("SplitgateMods/" .. modName .. "/"))
    local logFn = opts.log or function(msg) print("[" .. modName .. "] " .. tostring(msg) .. "\n") end
    local engine = opts.engine or Core.CreateEngineContext(logFn)

    local bus = {
        Core = Core,
        Engine = engine,
        Log = logFn,
        mod_name = modName,
        mod_dir = modDir,
        is_primary_provider = (opts.is_primary_provider == true),
        is_provider = false,
        is_fallback_provider = false,
        Commands = {},
        CommandMeta = {},
        AllCommandMeta = {},
        RemoteRoutes = {},
        RegisteredMods = {},
        BusConfig = Core.DeepCopy(DEFAULT_BUS_CONFIG),
        _resolve_sender = opts.resolve_sender,
        _on_reload = opts.on_reload,
        _get_status_summary = opts.get_status_summary,
        _last_cfg_rev = -1,
        _last_reg_rev = -1,
        _last_cmd_seq = tonumber(HB_GetVar(HB_PREFIX_CMD_SEQ .. modName)) or 0,
        _last_reload_seq = tonumber(HB_GetVar(HB_KEY_RELOAD_SEQ)) or 0,
        _checked_fallback = false,
        _registered_console = {},
        _chat_state = {
            seen_chat_entries = {},
            chat_vm_addr = "",
            last_chat_cnt = 0,
            processing_chat_batch = false,
        },
    }

    function bus.GetCommandPrefix()
        local p = bus.BusConfig and bus.BusConfig.command_prefix
        if type(p) == "string" and #p > 0 then return p end
        return "!"
    end

    function bus.GetChatPrefix()
        local p = bus.BusConfig and bus.BusConfig.chat_prefix
        if type(p) == "string" and #p > 0 then return p end
        return "[HostAdmin] "
    end

    function bus.GetChatChannel()
        local ch = bus.BusConfig and bus.BusConfig.chat_channel
        if type(ch) == "string" and #ch > 0 then return ch end
        return "UI.Chat.Text.Channel.Lobby"
    end

    function bus.Notify(message)
        local msg = tostring(message or "")
        logFn(msg)
        if not bus.is_provider then
            bus.SyncConfig()
        end
        if bus.BusConfig.chat_feedback ~= false then
            local prefix = bus.GetChatPrefix()
            local outLines = {}
            for line in (msg .. "\n"):gmatch("(.-)\n") do
                local trimmed = Core.Trim(line)
                if #trimmed > 0 then
                    outLines[#outLines + 1] = prefix .. trimmed
                end
            end
            if #outLines > 0 then
                engine:BroadcastLobbyChat(nil, table.concat(outLines, "\n"), bus.GetChatChannel())
            end
        end
    end

    function bus.NotifyLines(lines)
        if type(lines) ~= "table" or #lines == 0 then return end
        bus.Notify(table.concat(lines, "\n"))
    end

    function bus.Reply(_, message)
        bus.Notify(message)
    end

    function bus.PublishConfig(hostCfg, whitelistTbl)
        local cfg = hostCfg or {}
        local wlNames = {}
        for _, entry in ipairs((whitelistTbl and whitelistTbl.players) or {}) do
            if type(entry) == "string" then
                local s = Core.Trim(entry):lower()
                if #s > 0 then wlNames[#wlNames + 1] = s end
            elseif type(entry) == "table" then
                local n = Core.Trim(tostring(entry.name or "")):lower()
                local u = Core.Trim(tostring(entry.unique_id or "")):lower()
                if #n > 0 then wlNames[#wlNames + 1] = n end
                if #u > 0 and u ~= n then wlNames[#wlNames + 1] = u end
            end
        end

        local legacyIds = {}
        for _, id in ipairs(cfg.admin_unique_ids or {}) do
            local s = Core.Trim(tostring(id or "")):lower()
            if #s > 0 then legacyIds[#legacyIds + 1] = s end
        end

        local perms = {}
        if type(cfg.command_permissions) == "table" then
            for k, v in pairs(cfg.command_permissions) do
                if type(v) == "string" then
                    perms[tostring(k):lower()] = Core.Trim(v):lower()
                end
            end
        end

        local payload = {
            enabled = (cfg.enabled ~= false),
            command_prefix = (type(cfg.command_prefix) == "string" and #cfg.command_prefix > 0) and cfg.command_prefix or "!",
            chat_feedback = (cfg.chat_feedback ~= false),
            notify_denied = (cfg.notify_denied ~= false),
            chat_channel = (type(cfg.chat_channel) == "string" and #cfg.chat_channel > 0) and cfg.chat_channel or "UI.Chat.Text.Channel.Lobby",
            chat_prefix = (cfg.messages and type(cfg.messages.chat_prefix) == "string" and #cfg.messages.chat_prefix > 0)
                and cfg.messages.chat_prefix or "[HostAdmin] ",
            command_permissions = perms,
            whitelist_names = wlNames,
            admin_unique_ids = legacyIds,
        }
        bus.BusConfig = payload

        local okEnc, encoded = pcall(json.encode, payload, false)
        if okEnc and type(encoded) == "string" then
            local nextRev = (tonumber(HB_GetVar(HB_KEY_CFG_REV)) or 0) + 1
            HB_SetVar(HB_KEY_CFG_JSON, encoded)
            HB_SetVar(HB_KEY_CFG_REV, nextRev)
            bus._last_cfg_rev = nextRev
        end
    end

    function bus.SyncConfig()
        local rev = tonumber(HB_GetVar(HB_KEY_CFG_REV))
        if not rev or rev == bus._last_cfg_rev then return false end
        local raw = HB_GetVar(HB_KEY_CFG_JSON)
        if type(raw) == "string" and #raw > 0 then
            local okDec, decoded = pcall(json.decode, raw)
            if okDec and type(decoded) == "table" then
                bus.BusConfig = Core.MergeDefaults(decoded, DEFAULT_BUS_CONFIG)
                bus._last_cfg_rev = rev
                return true
            end
        end
        return false
    end

    function bus.IsAdminUniqueId(uid, name)
        local uLow = (type(uid) == "string") and Core.Trim(uid):lower() or ""
        local nLow = (type(name) == "string") and Core.Trim(name):lower() or ""
        if #uLow == 0 and #nLow == 0 then return false end

        for _, eLow in ipairs((bus.BusConfig and bus.BusConfig.whitelist_names) or {}) do
            if type(eLow) == "string" and #eLow > 0 then
                if eLow == nLow or eLow == uLow or ("name_" .. eLow) == uLow then
                    return true
                end
            end
        end
        for _, idLow in ipairs((bus.BusConfig and bus.BusConfig.admin_unique_ids) or {}) do
            if type(idLow) == "string" and #idLow > 0 then
                if idLow == uLow or idLow == nLow or idLow == ("name_" .. nLow) then
                    return true
                end
            end
        end
        return false
    end

    function bus.IsWhitelisted(name, uid)
        return bus.IsAdminUniqueId(uid, name)
    end

    function bus.IsHostSender(senderCtx)
        if not senderCtx then return false end
        return senderCtx.is_console == true or senderCtx.is_keybind == true or senderCtx.is_host == true
    end

    function bus.HasAdminAuthority(senderCtx)
        if not senderCtx then return false end
        if bus.IsHostSender(senderCtx) then return true end
        if senderCtx.is_whitelisted == true then return true end
        return bus.IsAdminUniqueId(senderCtx.unique_id, senderCtx.name)
    end

    function bus.GetRequiredTier(cmdName, defaultTier)
        local key = tostring(cmdName or ""):lower()
        local tier = nil
        local overrides = bus.BusConfig and bus.BusConfig.command_permissions
        if type(overrides) == "table" and type(overrides[key]) == "string" then
            local ov = Core.Trim(overrides[key]):lower()
            if ov == "public" or ov == "whitelist" or ov == "host_only" then
                tier = ov
            end
        end
        if not tier then
            local meta = bus.AllCommandMeta[key] or bus.CommandMeta[key]
            tier = (meta and meta.perm) or defaultTier or "whitelist"
        end
        -- In Host-only fallback mode (HostAdmin : 0), whitelist commands require Host
        if bus.is_fallback_provider and tier == "whitelist" then
            return "host_only"
        end
        return tier
    end

    function bus.HasTierPermission(senderCtx, tier)
        if tier == "public" then return true end
        if tier == "host_only" then return bus.IsHostSender(senderCtx) end
        return bus.HasAdminAuthority(senderCtx)
    end

    function bus.RegisterCommand(name, handler, cmdOpts)
        local cmd = tostring(name):lower()
        local perm = "whitelist"
        if cmdOpts then
            if type(cmdOpts.perm) == "string" then
                perm = cmdOpts.perm:lower()
            elseif cmdOpts.public then
                perm = "public"
            elseif cmdOpts.host_only then
                perm = "host_only"
            end
        end
        local meta = {
            name = cmd,
            mod = modName,
            perm = perm,
            context = (cmdOpts and cmdOpts.context) or "match",
            public_no_args = (cmdOpts and cmdOpts.public_no_args == true) or false,
            hidden = (cmdOpts and cmdOpts.hidden == true) or false,
            alias_of = (cmdOpts and cmdOpts.alias_of) or nil,
            desc = (cmdOpts and cmdOpts.desc) or "",
        }
        bus.Commands[cmd] = handler
        bus.CommandMeta[cmd] = meta
        bus.AllCommandMeta[cmd] = meta
        bus.RemoteRoutes[cmd] = { mod = modName, meta = meta }
    end

    function bus.PublishStatus(summaryStr)
        local s = summaryStr
        if s == nil and type(bus._get_status_summary) == "function" then
            local okS, res = pcall(bus._get_status_summary)
            if okS and type(res) == "string" then s = res end
        end
        HB_SetVar(HB_PREFIX_STATUS .. modName, tostring(s or ""))
    end

    function bus.PublishManifest()
        local manifest = {
            mod = modName,
            commands = {},
        }
        for cmd, meta in pairs(bus.CommandMeta) do
            manifest.commands[cmd] = {
                name = meta.name,
                perm = meta.perm,
                context = meta.context,
                public_no_args = meta.public_no_args,
                hidden = meta.hidden,
                alias_of = meta.alias_of,
                desc = meta.desc,
            }
        end
        local okEnc, encoded = pcall(json.encode, manifest, false)
        if okEnc and type(encoded) == "string" then
            HB_SetVar(HB_PREFIX_META .. modName, encoded)
        end

        local existing = HB_SplitCsv(HB_GetVar(HB_KEY_MODS_LIST))
        local found = false
        for _, m in ipairs(existing) do
            if m == modName then found = true; break end
        end
        if not found then
            existing[#existing + 1] = modName
            HB_SetVar(HB_KEY_MODS_LIST, table.concat(existing, ","))
        end

        bus.PublishStatus()
        local nextRev = (tonumber(HB_GetVar(HB_KEY_REG_REV)) or 0) + 1
        HB_SetVar(HB_KEY_REG_REV, nextRev)
    end

    function bus.SyncRegistry()
        local rev = tonumber(HB_GetVar(HB_KEY_REG_REV))
        if not rev or rev == bus._last_reg_rev then return false end
        bus._last_reg_rev = rev

        local mods = HB_SplitCsv(HB_GetVar(HB_KEY_MODS_LIST))
        bus.RegisteredMods = mods
        local newRoutes = {}
        local newAllMeta = {}

        -- Populate remote mods first, then overlay local commands so local ownership is authoritative
        for _, m in ipairs(mods) do
            if m ~= modName then
                local raw = HB_GetVar(HB_PREFIX_META .. m)
                if type(raw) == "string" and #raw > 0 then
                    local okDec, data = pcall(json.decode, raw)
                    if okDec and type(data) == "table" and type(data.commands) == "table" then
                        for cmd, meta in pairs(data.commands) do
                            local key = tostring(cmd):lower()
                            meta.name = key
                            meta.mod = m
                            newRoutes[key] = { mod = m, meta = meta }
                            newAllMeta[key] = meta
                        end
                    end
                end
            end
        end
        for cmd, meta in pairs(bus.CommandMeta) do
            newRoutes[cmd] = { mod = modName, meta = meta }
            newAllMeta[cmd] = meta
        end

        bus.RemoteRoutes = newRoutes
        bus.AllCommandMeta = newAllMeta
        return true
    end

    function bus.RegisterConsoleCommands(consolePrefix)
        local pfx = consolePrefix or "ha_"
        local count = 0
        for cmdName, handler in pairs(bus.Commands) do
            local meta = bus.CommandMeta[cmdName]
            local isVoteNum = (cmdName == "1" or cmdName == "2" or cmdName == "3")
            if not isVoteNum and not (meta and meta.alias_of) then
                local consoleCmd = pfx .. cmdName
                if not bus._registered_console[consoleCmd] then
                    local ok = pcall(function()
                        RegisterConsoleCommandHandler(consoleCmd, function(_, Parameters)
                            ExecuteInGameThread(function()
                                local args = {}
                                if type(Parameters) == "table" then
                                    for i = 1, #Parameters do args[i] = Parameters[i] end
                                end
                                local okRun, errRun = pcall(handler, args, {
                                    is_console = true,
                                    is_host = true,
                                    is_whitelisted = true,
                                    name = "Console",
                                    unique_id = "",
                                })
                                if not okRun then logFn("ERROR in " .. consoleCmd .. ": " .. tostring(errRun)) end
                            end)
                            return true
                        end)
                    end)
                    if ok then
                        bus._registered_console[consoleCmd] = true
                        count = count + 1
                    end
                end
            end
        end
        return count
    end

    function bus.BroadcastReload()
        local nextSeq = (tonumber(HB_GetVar(HB_KEY_RELOAD_SEQ)) or 0) + 1
        bus._last_reload_seq = nextSeq
        HB_SetVar(HB_KEY_RELOAD_SEQ, nextSeq)
        return nextSeq
    end

    function bus.CollectBusStatusSummaries()
        bus.SyncRegistry()
        local parts = {}
        local mods = (#bus.RegisteredMods > 0) and bus.RegisteredMods or { modName }
        for _, m in ipairs(mods) do
            local st = HB_GetVar(HB_PREFIX_STATUS .. m)
            if type(st) == "string" and #Core.Trim(st) > 0 then
                parts[#parts + 1] = Core.Trim(st)
            end
        end
        return parts
    end

    function bus.EnqueueRemoteCommand(targetMod, cmdName, args, senderCtx)
        local cleanArgs = {}
        for i = 1, #(args or {}) do
            cleanArgs[i] = tostring(args[i])
        end
        local cleanSender = {
            name = tostring(senderCtx and senderCtx.name or ""),
            unique_id = tostring(senderCtx and senderCtx.unique_id or ""),
            is_host = (senderCtx and senderCtx.is_host == true) or false,
            is_console = (senderCtx and senderCtx.is_console == true) or false,
            is_keybind = (senderCtx and senderCtx.is_keybind == true) or false,
            is_bot = false,
            host_context = tostring(senderCtx and senderCtx.host_context or ""),
            is_whitelisted = bus.HasAdminAuthority(senderCtx),
        }
        local okEnc, encoded = pcall(json.encode, {
            cmd = cmdName,
            args = cleanArgs,
            sender = cleanSender,
        }, false)
        if not okEnc or type(encoded) ~= "string" then
            logFn("ERROR encoding IPC command '" .. tostring(cmdName) .. "' for " .. tostring(targetMod))
            return false
        end
        local seqKey = HB_PREFIX_CMD_SEQ .. targetMod
        local nextSeq = (tonumber(HB_GetVar(seqKey)) or 0) + 1
        HB_SetVar(HB_PREFIX_CMD_ITEM .. targetMod .. "_" .. tostring(nextSeq), encoded)
        HB_SetVar(seqKey, nextSeq)
        return true
    end

    function bus.DispatchCommand(cmdName, args, senderCtx)
        bus.SyncRegistry()
        local key = tostring(cmdName or ""):lower()
        local route = bus.RemoteRoutes[key]
        if not route then return false end

        local prefix = bus.GetCommandPrefix()
        local meta = route.meta
        local cmdContext = (meta and meta.context) or "match"
        local hostCtx = (senderCtx and senderCtx.host_context) or engine:GetHostContext(false)

        if not (senderCtx and (senderCtx.is_console or senderCtx.is_keybind)) then
            if cmdContext == "match" and hostCtx ~= "match" then
                bus.Notify(string.format("%s%s can only be used during an active match.", prefix, key))
                return true
            elseif cmdContext == "lobby" and hostCtx ~= "lobby" then
                bus.Notify(string.format("%s%s can only be used in the Custom Lobby.", prefix, key))
                return true
            end
        end

        local requiredTier = bus.GetRequiredTier(key, meta and meta.perm or "whitelist")
        if #(args or {}) == 0 and meta and meta.public_no_args and requiredTier ~= "host_only" then
            requiredTier = "public"
        end

        if not bus.HasTierPermission(senderCtx, requiredTier) then
            local who = tostring(senderCtx and senderCtx.name or "?")
            local needLabel = (requiredTier == "host_only") and "Host only" or "Host / Whitelist"
            logFn(string.format("Denied '%s%s' from '%s' (requires %s).", prefix, key, who, needLabel))
            if bus.BusConfig.notify_denied ~= false then
                bus.Notify(string.format("%s: No permission for '%s%s' (%s).", who, prefix, key, needLabel))
            end
            return true
        end

        if route.mod == modName then
            local handler = bus.Commands[key]
            if not handler then return false end
            local ok, err = pcall(handler, args or {}, senderCtx)
            if not ok then
                logFn(string.format("ERROR executing '%s': %s", key, tostring(err)))
                bus.Notify(string.format("Error running '%s%s': %s", prefix, key, tostring(err)))
            end
            return true
        end

        bus.EnqueueRemoteCommand(route.mod, key, args or {}, senderCtx)
        return true
    end

    function bus.HandleCommandString(rawText, senderCtx)
        if bus.BusConfig.enabled == false then return false end
        local text = Core.Trim(rawText or "")
        if #text == 0 then return false end

        local prefix = bus.GetCommandPrefix()
        if #prefix > 0 then
            if text:sub(1, #prefix) ~= prefix then return false end
            text = Core.Trim(text:sub(#prefix + 1))
        end

        local tokens = Core.SplitArgs(text)
        if #tokens == 0 then return false end

        local cmdName = tokens[1]:lower()
        local args = {}
        for i = 2, #tokens do args[#args + 1] = tokens[i] end
        return bus.DispatchCommand(cmdName, args, senderCtx)
    end

    function bus.RegisterBuiltinBusCommands()
        bus.RegisterCommand("help", function(_, senderCtx)
            bus.SyncRegistry()
            local p = bus.GetCommandPrefix()
            local hostCtx = (senderCtx and senderCtx.host_context) or engine:GetHostContext(false)
            local pubList, wlList, hostList = {}, {}, {}

            for cmdName, meta in pairs(bus.AllCommandMeta or {}) do
                local ctxOk = (meta.context == "both")
                    or (hostCtx == "match" and meta.context == "match")
                    or (hostCtx == "lobby" and meta.context == "lobby")
                    or (hostCtx == "none")
                if not meta.hidden and not meta.alias_of and ctxOk then
                    local tier = bus.GetRequiredTier(cmdName, meta.perm)
                    if tier == "public" then
                        pubList[#pubList + 1] = p .. cmdName
                    elseif tier == "whitelist" then
                        wlList[#wlList + 1] = p .. cmdName
                    else
                        hostList[#hostList + 1] = p .. cmdName
                    end
                end
            end
            table.sort(pubList)
            table.sort(wlList)
            table.sort(hostList)

            local hasVoteNums = (bus.AllCommandMeta["1"] ~= nil)
            local modeTag = (hostCtx == "lobby") and "[Lobby] " or ((hostCtx == "match") and "[Match] " or "")
            local lines = {}
            if #pubList > 0 then
                local voteHint = hasVoteNums and (" (vote: " .. p .. "1/" .. p .. "2/" .. p .. "3)") or ""
                lines[#lines + 1] = modeTag .. "Public: " .. table.concat(pubList, ", ") .. voteHint
            end
            if bus.HasTierPermission(senderCtx, "whitelist") and #wlList > 0 then
                lines[#lines + 1] = modeTag .. "Whitelist: " .. table.concat(wlList, ", ")
            end
            if bus.HasTierPermission(senderCtx, "host_only") and #hostList > 0 then
                lines[#lines + 1] = modeTag .. "Host: " .. table.concat(hostList, ", ")
            end
            bus.NotifyLines(lines)
        end, { perm = "public", context = "both", desc = "Show available commands from all active host mods" })

        bus.RegisterCommand("mods", function()
            bus.SyncRegistry()
            local mods = Core.ReadActiveModsFromTxt(modDir)
            if #mods == 0 then
                mods = (#bus.RegisteredMods > 0) and bus.RegisteredMods or { modName }
            end
            bus.Notify(string.format("Active Host Mods (%d): %s", #mods, table.concat(mods, ", ")))
        end, { perm = "public", context = "both", desc = "List active host mods" })

        bus.RegisterCommand("reload", function()
            if type(bus._on_reload) == "function" then
                pcall(bus._on_reload, "command")
            end
            bus.PublishStatus()
            bus.BroadcastReload()

            bus.SyncRegistry()
            local hasRemote = false
            for _, m in ipairs(bus.RegisteredMods) do
                if m ~= modName then hasRemote = true; break end
            end
            if hasRemote then
                Core.DelayGameThread(280, function()
                    local parts = bus.CollectBusStatusSummaries()
                    bus.Notify(string.format("Reloaded all active host mod configs (%s).",
                        #parts > 0 and table.concat(parts, ", ") or "ok"))
                end)
            else
                local parts = bus.CollectBusStatusSummaries()
                bus.Notify(string.format("Reloaded configs (%s).",
                    #parts > 0 and table.concat(parts, ", ") or "ok"))
            end
        end, { perm = "host_only", context = "both", desc = "Reload configs across all active host mods" })
    end

    local function ProcessChatEntryData(entry)
        if type(entry) ~= "table" then return end
        local cs = bus._chat_state
        local addrKey = tostring(entry.addr or "")
        if #addrKey > 0 and cs.seen_chat_entries[addrKey] then return end

        local msg = Core.Trim(tostring(entry.msg or ""))
        if #msg == 0 then return end
        if #addrKey > 0 then cs.seen_chat_entries[addrKey] = true end

        local chatPrefix = bus.GetChatPrefix()
        if msg:sub(1, #chatPrefix) == chatPrefix then return end

        local prefix = bus.GetCommandPrefix()
        if msg:sub(1, #prefix) ~= prefix then return end

        local senderName = Core.Trim(tostring(entry.sender or ""))
        local isLocal = (entry.is_local == true)

        -- Allow local player to run `!inspect lobby` even outside a lobby/match for debugging
        local escPfx = prefix:gsub("(%W)", "%%%1")
        local isLobbyInspect = isLocal and msg:lower():find("^" .. escPfx .. "inspect%s+lobby") ~= nil

        local hostCtx = engine:GetHostContext(false)
        if hostCtx == "none" and not isLobbyInspect then return end

        local senderCtx = nil
        if isLocal then
            local hostPC = (hostCtx == "match") and engine:GetHostPlayerController() or nil
            local hostPS = Core.IsValidObj(hostPC) and Core.SafeGet(hostPC, "PlayerState") or nil
            local lvm = engine:GetGameLobbyVM()
            local localLP = Core.IsValidObj(lvm) and Core.SafeGet(lvm, "LocalLobbyPlayer") or nil
            local resolvedName = (#senderName > 0) and senderName
                or (Core.IsValidObj(hostPS) and Core.GetPlayerNameSafe(hostPS))
                or "Host"
            senderCtx = {
                is_console = false,
                is_keybind = false,
                is_host = true,
                is_bot = false,
                is_whitelisted = true,
                host_context = (hostCtx ~= "none") and hostCtx or "lobby",
                pc = hostPC,
                ps = hostPS,
                lpvm = localLP,
                name = resolvedName,
                unique_id = Core.IsValidObj(hostPS) and Core.GetSafePlayerId(hostPS) or ("NAME_" .. resolvedName:lower()),
            }
        else
            senderCtx = {
                is_console = false,
                is_keybind = false,
                is_host = false,
                is_bot = false,
                host_context = hostCtx,
                name = senderName,
                unique_id = "NAME_" .. senderName:lower(),
            }
            if type(bus._resolve_sender) == "function" then
                local okR, resolved = pcall(bus._resolve_sender, senderName, hostCtx)
                if okR and type(resolved) == "table" then
                    senderCtx.pc = resolved.pc
                    senderCtx.ps = resolved.ps
                    senderCtx.lpvm = resolved.lpvm
                    senderCtx.unique_id = resolved.unique_id or senderCtx.unique_id
                    senderCtx.is_host = (resolved.is_host == true)
                    senderCtx.is_bot = (resolved.is_bot == true)
                end
            else
                -- Lightweight fallback lookup for match players when HostAdmin is disabled
                for _, p in ipairs(Core.GetConnectedMatchPlayers(engine)) do
                    if p.name:lower() == senderName:lower() then
                        senderCtx.pc = p.pc
                        senderCtx.ps = p.ps
                        senderCtx.unique_id = p.unique_id
                        senderCtx.is_host = p.is_host
                        senderCtx.is_bot = p.is_bot
                        break
                    end
                end
            end
            if senderCtx.is_bot then return end
            senderCtx.is_whitelisted = bus.IsAdminUniqueId(senderCtx.unique_id, senderCtx.name)
        end

        bus.HandleCommandString(msg, senderCtx)
    end

    local chatBus = Core.CreateChatBusSubscriber({
        mod_name = modName,
        engine = engine,
        is_primary = bus.is_primary_provider,
    })

    local function PollChatListener()
        local cs = bus._chat_state
        if cs.processing_chat_batch then return end
        cs.processing_chat_batch = true
        chatBus.Poll(ProcessChatEntryData)
        cs.processing_chat_batch = false
    end

    --- Allows primary provider (HostAdmin) to keep publishing ChatBus events even if moderation/commands are disabled.
    function bus.PublishChatOnly()
        if chatBus.is_publisher then
            chatBus.Poll(nil)
        end
    end

    local function DrainIncomingCommands()
        local curSeq = tonumber(HB_GetVar(HB_PREFIX_CMD_SEQ .. modName)) or 0
        if curSeq <= bus._last_cmd_seq then return end

        local startSeq = bus._last_cmd_seq + 1
        bus._last_cmd_seq = curSeq
        for s = startSeq, curSeq do
            local itemKey = HB_PREFIX_CMD_ITEM .. modName .. "_" .. tostring(s)
            local raw = HB_GetVar(itemKey)
            HB_SetVar(itemKey, "")
            if type(raw) == "string" and #raw > 0 then
                local okDec, env = pcall(json.decode, raw)
                if okDec and type(env) == "table" and type(env.cmd) == "string" then
                    local handler = bus.Commands[env.cmd:lower()]
                    if handler then
                        local okRun, errRun = pcall(handler, env.args or {}, env.sender or {})
                        if not okRun then
                            logFn(string.format("ERROR executing IPC '%s': %s", env.cmd, tostring(errRun)))
                            bus.Notify(string.format("Error running '%s%s': %s", bus.GetCommandPrefix(), env.cmd, tostring(errRun)))
                        end
                    end
                end
            end
        end
    end

    local function CheckFallbackElection()
        if bus._checked_fallback or bus.is_provider then return end
        bus._checked_fallback = true
        local provider = HB_GetVar(HB_KEY_PROVIDER)
        if type(provider) == "string" and #provider > 0 then
            bus.SyncConfig()
            return
        end
        -- No primary provider (HostAdmin : 0): elect this first active Host* mod as Host-only fallback provider!
        bus.is_provider = true
        bus.is_fallback_provider = true
        HB_SetVar(HB_KEY_PROVIDER, modName)
        bus.PublishConfig(DEFAULT_BUS_CONFIG, { players = {} })
        bus.RegisterBuiltinBusCommands()
        bus.RegisterConsoleCommands("ha_")
        bus.PublishManifest()
        bus.SyncRegistry()
        logFn("HostAdmin is inactive — elected '" .. modName .. "' as Host-only fallback Command Bus provider.")
    end

    --- Call on every GameThread poll tick (100% O(1), zero FindAllOf!).
    function bus.PollTick()
        if not bus.is_provider then
            CheckFallbackElection()
        end

        if bus.is_provider then
            if bus.BusConfig.enabled == false then return end
            bus.SyncRegistry()
            PollChatListener()
        else
            bus.SyncConfig()
            local relSeq = tonumber(HB_GetVar(HB_KEY_RELOAD_SEQ)) or 0
            if relSeq > bus._last_reload_seq then
                bus._last_reload_seq = relSeq
                if type(bus._on_reload) == "function" then
                    pcall(bus._on_reload, "bus_reload")
                end
                bus.PublishStatus()
            end
            DrainIncomingCommands()
        end
    end

    -- Primary provider claims ownership synchronously during startup so load order cannot override it.
    if bus.is_primary_provider then
        bus.is_provider = true
        HB_SetVar(HB_KEY_PROVIDER, modName)
        bus.RegisterBuiltinBusCommands()
    end

    return bus
end

return Core
