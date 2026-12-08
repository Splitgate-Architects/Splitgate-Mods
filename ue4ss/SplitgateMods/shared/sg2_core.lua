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
--   - Reborn Core (v2.1.0): Central Slash Commands (/), Universal Reload (F9),
--     /inspect + In-Memory Blackbox, O(1) Chat Focus Guard, Local-Only Chat,
--     Phase-Staggered Timers, Single-Epoch Worker IPC, Shared LP Cache &
--     Central OnWorldTransition Cleanup + Staggered Lua GC
-- ============================================================================

local json = require("json")

local Core = {
    json = json,
    _version = "2.1.0",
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

local _cachedModsRoot = nil

--- Resolves the absolute SplitgateMods/ (or Mods/) root directory once and caches it.
function Core.ResolveModsRoot()
    if type(_cachedModsRoot) == "string" and #_cachedModsRoot > 0 then
        return _cachedModsRoot
    end
    local candidates = {}
    if type(package) == "table" and type(package.path) == "string" then
        for entry in package.path:gmatch("[^;]+") do
            local norm = entry:gsub("\\", "/")
            local root = norm:match("^(.-/SplitgateMods)/")
                or norm:match("^(.-/Mods)/")
            if root and #root > 0 then
                candidates[#candidates + 1] = root
            end
        end
    end
    candidates[#candidates + 1] = "SplitgateMods"
    candidates[#candidates + 1] = "ue4ss/SplitgateMods"
    candidates[#candidates + 1] = "Mods"

    for _, root in ipairs(candidates) do
        if Core.FileExists(root .. "/shared/sg2_core.lua")
            or Core.FileExists(root .. "/mods.txt")
        then
            _cachedModsRoot = root
            return root
        end
    end
    _cachedModsRoot = candidates[1]
    return _cachedModsRoot
end

function Core.ResolveSharedDir()
    return Core.ResolveModsRoot() .. "/shared/"
end

function Core.ResolveInspectDir()
    return Core.ResolveModsRoot() .. "/_inspect/"
end

local _ensuredDirs = {}

--- Ensures a directory exists on disk (checks via non-intrusive probe first so Windows never flashes cmd.exe).
function Core.EnsureDir(dirPath)
    local norm = tostring(dirPath or ""):gsub("\\", "/"):gsub("/+$", "")
    if #norm == 0 then return false end
    if _ensuredDirs[norm] then return true end
    local probe = norm .. "/.sg2_dir_probe"
    local f = io.open(probe, "wb")
    if f then
        f:close()
        pcall(os.remove, probe)
        _ensuredDirs[norm] = true
        return true
    end
    local winPath = norm:gsub("/", "\\")
    pcall(os.execute, 'mkdir "' .. winPath .. '" 2>NUL')
    local f2 = io.open(probe, "wb")
    if f2 then
        f2:close()
        pcall(os.remove, probe)
        _ensuredDirs[norm] = true
        return true
    end
    return false
end

--- Recursively sanitizes any Lua value into JSON-safe primitives/tables (converts UObjects, strips functions, breaks cycles).
function Core.SanitizeForJson(val, depth, seen)
    depth = depth or 0
    if val == nil then return nil end
    local t = type(val)
    if t == "boolean" or t == "string" then
        return val
    elseif t == "number" then
        if val ~= val or val == math.huge or val == -math.huge then
            return tostring(val)
        end
        return val
    elseif t == "table" then
        if depth >= 10 then return "<max_depth>" end
        seen = seen or {}
        if seen[val] then return "<cycle>" end
        seen[val] = true
        local out = {}
        local isArr = true
        local maxIdx = 0
        local count = 0
        for k, _ in pairs(val) do
            count = count + 1
            if type(k) ~= "number" or k < 1 or math.floor(k) ~= k then
                isArr = false
            elseif k > maxIdx then
                maxIdx = k
            end
        end
        if isArr and count > 0 and maxIdx == count then
            for i = 1, maxIdx do
                out[i] = Core.SanitizeForJson(val[i], depth + 1, seen)
            end
        else
            for k, v in pairs(val) do
                local vt = type(v)
                if vt ~= "function" and vt ~= "thread" then
                    local sk = (type(k) == "string" or type(k) == "number") and tostring(k) or Core.ToLuaString(k)
                    out[sk] = Core.SanitizeForJson(v, depth + 1, seen)
                end
            end
        end
        seen[val] = nil
        return out
    elseif t == "userdata" then
        if Core.IsValidObj(val) then
            return Core.GetObjFullName(val)
        end
        return Core.ToLuaString(val)
    end
    return nil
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

Core.GetSharedVar = HB_GetVar
Core.SetSharedVar = HB_SetVar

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

--- Zero-allocation numeric UObject pointer address (returns 0 on nil/invalid).
function Core.GetAddress(obj)
    if obj == nil then return 0 end
    local ok, addr = pcall(_callGetAddress, obj)
    if ok and type(addr) == "number" then return addr end
    return 0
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
    if not Core.IsValidObj(obj) then return true end
    local full = Core.GetObjFullName(obj)
    if full:find("Default__", 1, true) ~= nil
        or full:find("WidgetBlueprintGeneratedClass ", 1, true) ~= nil
        or full:find("BlueprintGeneratedClass ", 1, true) ~= nil
    then
        return true
    end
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

--- Returns true for function keys F1..F24 (which never produce printable chat text).
function Core.IsFunctionKeyName(keyName)
    if type(keyName) ~= "string" then return false end
    local n = tonumber(Core.Trim(keyName):upper():match("^F(%d+)$"))
    return n ~= nil and n >= 1 and n <= 24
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
    local sharedLp = HB_GetVar("SG2_CORE_LP")
    if Core.IsValidObj(sharedLp) then
        CachedLocalPlayer = sharedLp
        return sharedLp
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
        HB_SetVar("SG2_CORE_LP", lp)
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
            is_host_gs_addr = "",
            is_host_val = nil,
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
        self.cache.is_host_gs_addr = ""
        self.cache.is_host_val = nil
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
        if not Core.IsValidObj(gs) then
            return false
        end
        local gsAddr = self.cache.gs_addr or ""
        if gsAddr == "" then
            gsAddr = Core.GetAddressKey(gs)
        end
        if not forceScan and gsAddr ~= "" and gsAddr == self.cache.is_host_gs_addr and self.cache.is_host_val ~= nil then
            return self.cache.is_host_val
        end
        local res = false
        local full = Core.GetObjFullName(gs)
        if not full:find("MainMenu", 1, true) then
            local authGM = Core.SafeGet(gs, "AuthorityGameMode")
            if Core.IsValidObj(authGM) and not Core.IsCDO(authGM) then
                res = true
            else
                local okAuth, hasAuth = Core.SafeCall(gs, "HasAuthority")
                if okAuth and hasAuth == true then
                    res = true
                elseif Core.SafeGet(gs, "Role") == 3 then
                    res = true
                end
            end
        end
        self.cache.is_host_gs_addr = gsAddr
        self.cache.is_host_val = res
        return res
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
        local sub = self:GetPlayerDataSubsystem(forceScan)
        if Core.IsValidObj(sub) then
            local lvm = Core.SafeGet(sub, "GameLobbyVM")
            if Core.IsValidObj(lvm) then
                self.cache.game_lobby_vm = lvm
                return lvm
            end
            self.cache.game_lobby_vm = nil
            return nil
        end
        if Core.IsValidObj(self.cache.game_lobby_vm) then return self.cache.game_lobby_vm end
        -- NEVER run linear GUObjectArray scans on idle polls when GameLobbyVM is absent!
        if not forceScan then return nil end
        local lvm = Core.FindFirstNonDefaultOf("PortalWarsUIGameLobbyViewModel")
        if Core.IsValidObj(lvm) then
            self.cache.game_lobby_vm = lvm
            return lvm
        end
        return nil
    end

    function ctx:IsCustomLobbyLeader(skipGsCheck)
        -- Clients connected to a foreign match still have a cached/live GameLobbyVM: never treat them as lobby leader!
        if not skipGsCheck then
            local gs = self:GetGameState(false)
            if Core.IsValidObj(gs) and not self:IsListenServerHost(false) then
                return false
            end
        end
        local lvm = self:GetGameLobbyVM(false)
        if not Core.IsValidObj(lvm) then return false end
        local lobbyType = Core.SafeGet(lvm, "GameLobbyType")
        if type(lobbyType) == "number" and lobbyType ~= 1 then
            return false
        end
        local playerCount = Core.SafeGet(lvm, "PlayerCount")
        if type(playerCount) == "number" and playerCount < 1 then
            return false
        end
        local localLP = Core.SafeGet(lvm, "LocalLobbyPlayer")
        local leaderLP = Core.SafeGet(lvm, "LobbyLeader")
        if not Core.IsValidObj(localLP) or not Core.IsValidObj(leaderLP) then
            return false
        end
        if Core.GetAddressKey(localLP) ~= Core.GetAddressKey(leaderLP) then
            return false
        end
        return Core.SafeGet(localLP, "bIsLobbyLeader") == true
    end

    --- Returns `"match"` when hosting a live match, `"lobby"` when leader of a Custom Lobby
    --- outside a match, or `"none"` otherwise.
    function ctx:GetHostContext(forceScan)
        local gs = self:GetGameState(forceScan)
        if Core.IsValidObj(gs) then
            return self:IsListenServerHost(false) and "match" or "none"
        end
        if self:IsCustomLobbyLeader(true) then return "lobby" end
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
            -- Outside of a match (Custom Lobby): strict lobby-leader guard
            if not self:IsCustomLobbyLeader() then return false end
            local okFirst = TrySendCustomLobbyChatLine(lines[1], channelTagName)
            if okFirst then
                for i = 2, #lines do
                    local lineCopy = lines[i]
                    Core.DelayGameThread((i - 1) * 80, function()
                        if self:IsCustomLobbyLeader() then
                            TrySendCustomLobbyChatLine(lineCopy, channelTagName)
                        end
                    end)
                end
            end
            return okFirst
        end

        -- Inside a match: strict Listen-Server-Host guard (never chat-spam or leak in foreign matches)
        if not self:IsListenServerHost(false) then return false end
        local sender = ResolveChatSender(fromPlayerState, gs)
        local okFirst = SendSingleBroadcastLine(gs, sender, lines[1], channelTagName)
        for i = 2, #lines do
            local lineCopy = lines[i]
            local delayMs = (i - 1) * 60
            Core.DelayGameThread(delayMs, function()
                local curGS = Core.IsValidObj(gs) and gs or self:GetGameState(false)
                if Core.IsValidObj(curGS) and self:IsListenServerHost(false) then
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
        if not self:IsListenServerHost(false) then
            return false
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
                if Core.IsValidObj(targetPC) and self:IsListenServerHost(false) then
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

-- Dedicated upvalue boolean for guaranteed 0.000ms fast-path when profiler_enabled == false.
local _profEnabled = false
local _prof = {
    KEY_RESET_SEQ = "SG2_PROF_RESET_SEQ",
    KEY_MODS = "SG2_PROF_MODS",
    PREFIX_MOD = "SG2_PROF_MOD_",
    MAX_BUCKETS = 60,
    PUBLISH_INTERVAL_SEC = 1.0,

    window_sec = 5.0,
    window_buckets = 5,
    local_reset_seq = 0,
    window_start_clock = 0.0,
    last_publish_clock = 0.0,
    self_publish_ms = 0.0,
    registered_in_list = false,
    detected_mod_name = nil,
    loops = {},
    tag_counts = {},

    engine = {
        stat_sub = nil,
        stat_sub_scanned = false,
        stat_fn_name = nil,
        sub_lib = nil,
        stat_sub_class = nil,
        perf_widget = nil,
        perf_widget_scanned = false,
        last_frame_count = nil,
        last_clock = nil,
        fps_samples = {},
        last_sample = nil,
    },
}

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
--- Optional 3rd param `opts`: `{ tag = "LoopName", mod = "ModName", no_stagger = false }`.
local _localLoopIdx = 0

local function CancelWrapperHandle(self)
    if not self then return end
    self.cancelled = true
    if self.loop_entry then
        self.loop_entry.active = false
    end
    if self.inner ~= nil and type(CancelDelayedAction) == "function" then
        pcall(CancelDelayedAction, self.inner)
        self.inner = nil
    end
end

function Core.LoopGameThread(delayMs, fn, opts)
    local ms = math.max(50, math.floor(tonumber(delayMs) or 1000))
    local loopEntry = _prof.RegisterLoop and _prof.RegisterLoop(ms, fn, opts) or nil
    if type(LoopInGameThreadWithDelay) == "function" then
        local noStagger = (type(opts) == "table" and opts.no_stagger == true)
        local phaseMs = 0
        if ms >= 100 and not noStagger then
            local idx = (tonumber(HB_GetVar("SG2_CORE_LOOP_IDX")) or _localLoopIdx) + 1
            _localLoopIdx = idx
            HB_SetVar("SG2_CORE_LOOP_IDX", idx)
            local slots = math.max(1, math.floor((ms - 16) / 16))
            phaseMs = math.min(ms - 16, (((idx * 37) % slots) + 1) * 16)
        end
        if loopEntry then
            loopEntry.phase_ms = phaseMs
        end

        if phaseMs > 0 then
            local wrapperHandle = {
                cancelled = false,
                phase_ms = phaseMs,
                inner = nil,
                loop_entry = loopEntry,
                cancel = CancelWrapperHandle,
            }
            Core.DelayGameThread(phaseMs, function()
                if wrapperHandle.cancelled then return end
                local innerHandle = nil
                innerHandle = LoopInGameThreadWithDelay(ms, function()
                    if wrapperHandle.cancelled then
                        if loopEntry then loopEntry.active = false end
                        if innerHandle ~= nil and type(CancelDelayedAction) == "function" then
                            pcall(CancelDelayedAction, innerHandle)
                        end
                        return true
                    end
                    if not _profEnabled then
                        local ok, shouldStop = pcall(fn)
                        if ok and shouldStop == true then
                            wrapperHandle.cancelled = true
                            if loopEntry then loopEntry.active = false end
                            if innerHandle ~= nil and type(CancelDelayedAction) == "function" then
                                pcall(CancelDelayedAction, innerHandle)
                            end
                            return true
                        end
                        return false
                    end

                    local t0 = os.clock()
                    local ok, shouldStop = pcall(fn)
                    local dtMs = (os.clock() - t0) * 1000.0
                    if loopEntry and _prof.RecordSample then
                        _prof.RecordSample(loopEntry, dtMs, t0)
                    end
                    if ok and shouldStop == true then
                        wrapperHandle.cancelled = true
                        if loopEntry then loopEntry.active = false end
                        if innerHandle ~= nil and type(CancelDelayedAction) == "function" then
                            pcall(CancelDelayedAction, innerHandle)
                        end
                        return true
                    end
                    return false
                end)
                wrapperHandle.inner = innerHandle
                if wrapperHandle.cancelled and innerHandle ~= nil and type(CancelDelayedAction) == "function" then
                    pcall(CancelDelayedAction, innerHandle)
                    wrapperHandle.inner = nil
                end
            end)
            return wrapperHandle
        end

        local handle = nil
        handle = LoopInGameThreadWithDelay(ms, function()
            if not _profEnabled then
                local ok, shouldStop = pcall(fn)
                if ok and shouldStop == true then
                    if loopEntry then loopEntry.active = false end
                    if handle ~= nil and type(CancelDelayedAction) == "function" then
                        pcall(CancelDelayedAction, handle)
                    end
                    return true
                end
                return false
            end

            local t0 = os.clock()
            local ok, shouldStop = pcall(fn)
            local dtMs = (os.clock() - t0) * 1000.0
            if loopEntry and _prof.RecordSample then
                _prof.RecordSample(loopEntry, dtMs, t0)
            end
            if ok and shouldStop == true then
                if loopEntry then loopEntry.active = false end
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
            if not _profEnabled then
                pcall(fn)
                return
            end
            local t0 = os.clock()
            pcall(fn)
            local dtMs = (os.clock() - t0) * 1000.0
            if loopEntry and _prof.RecordSample then
                _prof.RecordSample(loopEntry, dtMs, t0)
            end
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

-- (SharedVariable helpers HB_GetVar / HB_SetVar are defined early in Section 2B)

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
local CB_KEY_HEARTBEAT    = "SG2_CB_HEARTBEAT"
local CB_KEY_SEQ          = "SG2_CB_SEQ"
local CB_PREFIX_SLOT      = "SG2_CB_MSG_"
local CB_RING_SIZE        = 64
local CB_KEY_IGN_SEQ      = "SG2_CB_IGN_SEQ"
local CB_PREFIX_IGN       = "SG2_CB_IGN_"
local CB_IGN_RING_SIZE    = 32

-- Cross-VM LocalChat Log Bus (captures Core.ChatLocal mod replies for chat history without touching ChatBus commands)
local LC_KEY_SEQ          = "SG2_LC_SEQ"
local LC_PREFIX_SLOT      = "SG2_LC_MSG_"
local LC_RING_SIZE        = 64
local _lcFallbackSeq      = 0
local _lcFallbackRing     = {}

local function PublishLocalChatLine(modName, lineText)
    local msg = Core.Trim(tostring(lineText or ""))
    if #msg == 0 then return end
    local payload = {
        mod = tostring(modName or ""),
        msg = msg,
        ts = os.date("%Y-%m-%d %H:%M:%S"),
    }
    if _G ~= nil and _G.ModRef ~= nil then
        local okEnc, encoded = pcall(json.encode, payload, false)
        if okEnc and type(encoded) == "string" then
            local nextSeq = (tonumber(HB_GetVar(LC_KEY_SEQ)) or 0) + 1
            local slotIdx = ((nextSeq - 1) % LC_RING_SIZE) + 1
            HB_SetVar(LC_PREFIX_SLOT .. tostring(slotIdx), encoded)
            HB_SetVar(LC_KEY_SEQ, nextSeq)
        end
    else
        _lcFallbackSeq = _lcFallbackSeq + 1
        local slotIdx = ((_lcFallbackSeq - 1) % LC_RING_SIZE) + 1
        _lcFallbackRing[slotIdx] = payload
    end
end

local function ReadChatEntryChannelMeta(entryVM)
    local chVM = Core.SafeGet(entryVM, "ChannelVM")
    if not Core.IsValidObj(chVM) then return "", "" end
    local chName = Core.Trim(Core.ToLuaString(Core.SafeGet(chVM, "ChannelName")))
    local chTag = ""
    local okT, tagStr = pcall(function()
        local ct = chVM.ChannelTag
        if ct ~= nil and ct.TagName ~= nil then
            return ct.TagName:ToString()
        end
        return ""
    end)
    if okT and type(tagStr) == "string" then
        chTag = Core.Trim(tagStr)
    end
    return chName, chTag
end

local function MarkChatBusLocalIgnore(msgText)
    local s = Core.Trim(tostring(msgText or ""))
    if #s == 0 or _G == nil or _G.ModRef == nil then return end
    local seq = (tonumber(HB_GetVar(CB_KEY_IGN_SEQ)) or 0) + 1
    local slotIdx = ((seq - 1) % CB_IGN_RING_SIZE) + 1
    HB_SetVar(CB_PREFIX_IGN .. tostring(slotIdx), s)
    HB_SetVar(CB_KEY_IGN_SEQ, seq)
end

local function ConsumeChatBusLocalIgnore(msgText)
    local s = Core.Trim(tostring(msgText or ""))
    if #s == 0 or _G == nil or _G.ModRef == nil then return false end
    local curSeq = tonumber(HB_GetVar(CB_KEY_IGN_SEQ)) or 0
    if curSeq <= 0 then return false end
    local startSeq = math.max(1, curSeq - CB_IGN_RING_SIZE + 1)
    for idx = curSeq, startSeq, -1 do
        local slotIdx = ((idx - 1) % CB_IGN_RING_SIZE) + 1
        local k = CB_PREFIX_IGN .. tostring(slotIdx)
        local v = HB_GetVar(k)
        if type(v) == "string" and v == s then
            HB_SetVar(k, "")
            return true
        end
    end
    return false
end

--- Centralized cross-VM ChatBus participant (zero-reflection O(1) integer check for subscribers!).
--- Guarantees ONLY ONE Lua VM polls `TextChatVM.ChatEntries:GetArrayNum()` across the entire mod suite
--- (HostAdmin or RebornCore claims ownership synchronously; if neither is active, the first subscriber elects itself).
function Core.CreateChatBusSubscriber(opts)
    opts = opts or {}
    local modName = tostring(opts.mod_name or "Mod")
    local engine = opts.engine
    local resolveVmFn = opts.resolve_vm
    local isPrimary = (opts.is_primary == true)
    local canTakeoverStale = (opts.can_takeover_stale == true)

    local sub = {
        mod_name = modName,
        is_publisher = false,
        _checked_election = false,
        _last_seq = tonumber(HB_GetVar(CB_KEY_SEQ)) or 0,
        _last_hb_write = -10.0,
        _vm_addr = "",
        _last_chat_cnt = 0,
        _seen_addrs = {},
        _local_vm_addr = "",
        _local_last_cnt = 0,
    }

    if isPrimary and (_G and _G.ModRef ~= nil) then
        sub.is_publisher = true
        HB_SetVar(CB_KEY_OWNER, modName)
        HB_SetVar(CB_KEY_HEARTBEAT, os.clock())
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
        local now = os.clock()
        if (now - sub._last_hb_write) >= 1.0 then
            sub._last_hb_write = now
            HB_SetVar(CB_KEY_HEARTBEAT, now)
        end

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
                        if not ConsumeChatBusLocalIgnore(msg) then
                            local senderName = Core.Trim(Core.ToLuaString(Core.SafeGet(entryVM, "SenderPlayerName")))
                            local rawLocal = Core.SafeGet(entryVM, "bSenderIsLocalPlayer")
                            local isLocal = (rawLocal == true or rawLocal == 1)
                            local chName, chTag = ReadChatEntryChannelMeta(entryVM)
                            local okEnc, encoded = pcall(json.encode, {
                                addr = addrKey,
                                msg = msg,
                                sender = senderName,
                                is_local = isLocal,
                                channel = chName,
                                channel_tag = chTag,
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
                        if not ConsumeChatBusLocalIgnore(msg) then
                            local senderName = Core.Trim(Core.ToLuaString(Core.SafeGet(entryVM, "SenderPlayerName")))
                            local rawLocal = Core.SafeGet(entryVM, "bSenderIsLocalPlayer")
                            local isLocal = (rawLocal == true or rawLocal == 1)
                            local chName, chTag = ReadChatEntryChannelMeta(entryVM)
                            pcall(onEntry, {
                                addr = addrKey,
                                msg = msg,
                                sender = senderName,
                                is_local = isLocal,
                                channel = chName,
                                channel_tag = chTag,
                            })
                        end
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

        if not sub.is_publisher then
            if not sub._checked_election then
                sub._checked_election = true
                local owner = HB_GetVar(CB_KEY_OWNER)
                if type(owner) ~= "string" or #owner == 0 then
                    sub.is_publisher = true
                    HB_SetVar(CB_KEY_OWNER, modName)
                    HB_SetVar(CB_KEY_HEARTBEAT, os.clock())
                end
            elseif canTakeoverStale then
                local hb = tonumber(HB_GetVar(CB_KEY_HEARTBEAT)) or 0
                if hb > 0 and (os.clock() - hb) > 3.5 then
                    sub.is_publisher = true
                    HB_SetVar(CB_KEY_OWNER, modName)
                    HB_SetVar(CB_KEY_HEARTBEAT, os.clock())
                end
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

--- Lightweight cross-VM subscriber for `Core.ChatLocal` mod replies (O(1) integer sequence check per tick).
--- Used by BetterChat to include local mod responses in persistent chat logs without looping ChatBus commands.
function Core.CreateLocalChatSubscriber(opts)
    opts = opts or {}
    local startFromZero = (opts.include_existing == true)
    local sub = {
        _last_seq = startFromZero and 0 or (tonumber(HB_GetVar(LC_KEY_SEQ)) or _lcFallbackSeq or 0),
    }

    function sub.Poll(onEntry)
        if type(onEntry) ~= "function" then return end
        if _G ~= nil and _G.ModRef ~= nil then
            local curSeq = tonumber(HB_GetVar(LC_KEY_SEQ)) or 0
            if curSeq <= sub._last_seq then return end
            local startSeq = math.max(sub._last_seq + 1, curSeq - LC_RING_SIZE + 1)
            sub._last_seq = curSeq
            for s = startSeq, curSeq do
                local slotIdx = ((s - 1) % LC_RING_SIZE) + 1
                local raw = HB_GetVar(LC_PREFIX_SLOT .. tostring(slotIdx))
                if type(raw) == "string" and #raw > 0 then
                    local okDec, item = pcall(json.decode, raw)
                    if okDec and type(item) == "table" and type(item.msg) == "string" and #item.msg > 0 then
                        pcall(onEntry, item)
                    end
                end
            end
        else
            local curSeq = _lcFallbackSeq
            if curSeq <= sub._last_seq then return end
            local startSeq = math.max(sub._last_seq + 1, curSeq - LC_RING_SIZE + 1)
            sub._last_seq = curSeq
            for s = startSeq, curSeq do
                local slotIdx = ((s - 1) % LC_RING_SIZE) + 1
                local item = _lcFallbackRing[slotIdx]
                if type(item) == "table" and type(item.msg) == "string" and #item.msg > 0 then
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

--------------------------------------------------------------------------------
-- 8. Reborn Core (v2.0): Shared Config, Local-Only Chat, Focus Guard,
--    In-Memory Blackbox & Cross-VM Slash Commands / Reload (F12) / Inspect
--------------------------------------------------------------------------------

local DEFAULT_REBORN_CONFIG = {
    command_prefix = "/",
    allow_legacy_bang_prefix = false,
    universal_reload_hotkey = "F9",
    local_chat_feedback = true,
    inspect_timestamp_files = false,
    blackbox_max_events = 30,
    debug_commands = false,
    profiler_enabled = false,
    profiler_window_sec = 5.0,
}

local RC_KEY_COORD        = "SG2_RC_COORD"
local RC_KEY_CFG_REV      = "SG2_RC_CFG_REV"
local RC_KEY_CFG_JSON     = "SG2_RC_CFG_JSON"
local RC_KEY_MODS         = "SG2_RC_MODS"
local RC_KEY_REG_REV      = "SG2_RC_REG_REV"
local RC_PREFIX_MANIFEST  = "SG2_RC_MANIFEST_"
local RC_PREFIX_CMD_SEQ   = "SG2_RC_CMD_SEQ_"
local RC_PREFIX_CMD_ITEM  = "SG2_RC_CMD_ITEM_"
local RC_KEY_RELOAD_SEQ   = "SG2_RC_RELOAD_SEQ"
local RC_KEY_RELOAD_REQ   = "SG2_RC_RELOAD_REQ"
local RC_PREFIX_REL_ACK   = "SG2_RC_REL_ACK_"
local RC_PREFIX_REL_RES   = "SG2_RC_REL_RES_"
local RC_KEY_INSPECT_SEQ  = "SG2_RC_INSPECT_SEQ"
local RC_KEY_INSPECT_REQ  = "SG2_RC_INSPECT_REQ"
local RC_PREFIX_INS_ACK   = "SG2_RC_INS_ACK_"
local RC_PREFIX_INS_DATA  = "SG2_RC_INS_DATA_"
local RC_KEY_EPOCH        = "SG2_RC_EPOCH"
local RC_KEY_WORLD_SEQ    = "SG2_RC_WORLD_SEQ"
local RC_KEY_WORLD_INFO   = "SG2_RC_WORLD_INFO"
local RC_KEY_VM_IDX       = "SG2_RC_VM_IDX"

local function RC_BumpEpoch()
    if _G == nil or _G.ModRef == nil then return 0 end
    local nextEp = (tonumber(HB_GetVar(RC_KEY_EPOCH)) or 0) + 1
    HB_SetVar(RC_KEY_EPOCH, nextEp)
    return nextEp
end

local _rcConfig = nil
local _rcConfigRev = -1
local _rcEngine = nil

local function GetRebornEngine()
    if not _rcEngine then
        _rcEngine = Core.CreateEngineContext(function(msg)
            if _rcConfig and _rcConfig.debug_commands then
                print("[RebornCore] " .. tostring(msg) .. "\n")
            end
        end)
    end
    return _rcEngine
end

local function SyncRebornConfigFromShared()
    if _G == nil or _G.ModRef == nil then return false end
    local rev = tonumber(HB_GetVar(RC_KEY_CFG_REV))
    if not rev or rev == _rcConfigRev then return false end
    local raw = HB_GetVar(RC_KEY_CFG_JSON)
    if type(raw) == "string" and #raw > 0 then
        local okDec, decoded = pcall(json.decode, raw)
        if okDec and type(decoded) == "table" then
            _rcConfig = Core.MergeDefaults(decoded, DEFAULT_REBORN_CONFIG)
            _rcConfigRev = rev
            if _prof.ApplyStateFromConfig then
                _prof.ApplyStateFromConfig(_rcConfig, true)
            end
            return true
        end
    end
    return false
end

local function PublishRebornConfigToShared(cfg)
    if _G == nil or _G.ModRef == nil then return end
    local okEnc, encoded = pcall(json.encode, cfg, false)
    if okEnc and type(encoded) == "string" then
        local nextRev = (tonumber(HB_GetVar(RC_KEY_CFG_REV)) or 0) + 1
        HB_SetVar(RC_KEY_CFG_JSON, encoded)
        HB_SetVar(RC_KEY_CFG_REV, nextRev)
        _rcConfigRev = nextRev
        RC_BumpEpoch()
    end
end

--- Loads or reloads `SplitgateMods/shared/reborn_core.json` from disk and publishes it across all Lua VMs.
function Core.ReloadRebornConfig(logFn)
    local path = Core.ResolveSharedDir() .. "reborn_core.json"
    local cfg = Core.LoadJsonConfig(path, DEFAULT_REBORN_CONFIG, logFn)
    if type(cfg.command_prefix) ~= "string" or #Core.Trim(cfg.command_prefix) == 0 then
        cfg.command_prefix = "/"
    else
        cfg.command_prefix = Core.Trim(cfg.command_prefix)
    end
    cfg.blackbox_max_events = math.max(5, math.min(200, math.floor(tonumber(cfg.blackbox_max_events) or 30)))
    cfg.profiler_enabled = (cfg.profiler_enabled == true)
    cfg.profiler_window_sec = math.max(1.0, math.min(60.0, tonumber(cfg.profiler_window_sec) or 5.0))
    _rcConfig = cfg
    PublishRebornConfigToShared(cfg)
    if _prof.ApplyStateFromConfig then
        _prof.ApplyStateFromConfig(cfg, false)
    end
    return cfg
end

--- Returns the cached shared Reborn Core config (`reborn_core.json`), syncing O(1) via SharedVariables.
function Core.GetRebornConfig()
    SyncRebornConfigFromShared()
    if _rcConfig ~= nil then
        return _rcConfig
    end
    return Core.ReloadRebornConfig()
end

--------------------------------------------------------------------------------
-- 8A. O(1) Live TextChat UI Resolver, Focus Guard & Local-Only Chat Output
--------------------------------------------------------------------------------

local _chatUICache = {
    rootAddr = "",
    root = nil,
    mainMenuChat = nil,
    inGameChat = nil,
    chatVM = nil,
    entryVMClass = nil,
    channelVMClass = nil,
    localChannelVM = nil,
    localChannelVmOuterAddr = "",
    lastResolveAttempt = -10.0,
}

local function IsTruthyUI(v)
    return v == true or (type(v) == "number" and v ~= 0)
end

local function IsWidgetVisibleUI(w)
    if not Core.IsValidObj(w) then return false end
    local okV, vis = Core.SafeCall(w, "GetVisibility")
    if okV and type(vis) == "number" then
        return vis ~= 1 and vis ~= 2
    end
    local prop = Core.SafeGet(w, "Visibility")
    if type(prop) == "number" then
        return prop ~= 1 and prop ~= 2
    end
    return true
end

--- Resolves live `WBP_TextChat_C` widget, `TextChatVM`, and `ChatEntriesList` in O(1) via cached `SceneManager`.
--- Works in Main Menu, Custom Lobby, Loadout, and In-Match with ZERO `FindAllOf` scans.
function Core.GetLiveChatUI(forceRefresh)
    local pc = Core.GetLocalPlayerController(false)
    local hud = Core.IsValidObj(pc) and Core.SafeGet(pc, "MyHUD") or nil
    local sm = Core.IsValidObj(hud) and Core.SafeGet(hud, "SceneManager") or nil
    local root = Core.IsValidObj(sm) and Core.SafeGet(sm, "SceneRoot") or nil
    local rootAddr = Core.IsValidObj(root) and Core.GetAddressKey(root) or ""

    local needWalk = (forceRefresh == true)
        or (rootAddr ~= "" and rootAddr ~= _chatUICache.rootAddr)
        or (rootAddr ~= "" and not Core.IsValidObj(_chatUICache.mainMenuChat) and not Core.IsValidObj(_chatUICache.inGameChat))

    if needWalk and Core.IsValidObj(root) then
        local now = os.clock()
        if forceRefresh or rootAddr ~= _chatUICache.rootAddr or (now - _chatUICache.lastResolveAttempt) >= 0.5 then
            _chatUICache.lastResolveAttempt = now
            if rootAddr ~= _chatUICache.rootAddr then
                _chatUICache.rootAddr = rootAddr
                _chatUICache.root = root
                _chatUICache.mainMenuChat = nil
                _chatUICache.inGameChat = nil
                _chatUICache.chatVM = nil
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
                                            if Core.IsValidObj(scene) and not Core.IsTemplateWidget(scene) then
                                                local full = Core.GetObjFullName(scene)
                                                if full:find("WBP_S_MainMenu_C", 1, true) then
                                                    local cw = Core.SafeGet(scene, "WBP_TextChat")
                                                    if Core.IsValidObj(cw) then
                                                        _chatUICache.mainMenuChat = cw
                                                    end
                                                elseif full:find("WBP_S_InGameTextChat_C", 1, true) then
                                                    local cw = Core.SafeGet(scene, "TextChatWidget")
                                                    if Core.IsValidObj(cw) then
                                                        _chatUICache.inGameChat = cw
                                                    end
                                                end
                                            end
                                        end
                                    end
                                end
                            end
                        end
                    end
                end
            end
        end
    end

    -- Prefer active In-Game chat when present, otherwise MainMenu/Lobby chat
    local activeChat = nil
    if Core.IsValidObj(_chatUICache.inGameChat) then
        activeChat = _chatUICache.inGameChat
    elseif Core.IsValidObj(_chatUICache.mainMenuChat) then
        activeChat = _chatUICache.mainMenuChat
    end

    local vm = _chatUICache.chatVM
    if not Core.IsValidObj(vm) then
        if Core.IsValidObj(activeChat) then
            local dc = Core.SafeGet(activeChat, "DataContext")
            if Core.IsValidObj(dc) then vm = dc end
        end
        if not Core.IsValidObj(vm) then
            vm = GetRebornEngine():GetTextChatVM(false)
        end
        if Core.IsValidObj(vm) then
            _chatUICache.chatVM = vm
        end
    end

    local listView = Core.IsValidObj(activeChat) and Core.SafeGet(activeChat, "ChatEntriesList") or nil
    return {
        rootAddr = rootAddr,
        root = root,
        chatWidget = activeChat,
        mainMenuChat = _chatUICache.mainMenuChat,
        inGameChat = _chatUICache.inGameChat,
        chatVM = vm,
        listView = Core.IsValidObj(listView) and listView or nil,
    }
end

--- O(1) lookup of the live chat editable text box (`TextBox` or `MultilineTextBox`), `WBP_TextChatInput`, and `WBP_TextChat`.
function Core.GetLiveChatInputBox(forceRefresh)
    local ui = Core.GetLiveChatUI(forceRefresh == true)
    local cw = ui.chatWidget
    if not Core.IsValidObj(cw) then return nil, nil, nil end

    local inputW = Core.SafeGet(cw, "WBP_TextChatInput")
    if not Core.IsValidObj(inputW) then return nil, nil, cw end

    local textInput = Core.SafeGet(inputW, "TextInput")
    if Core.IsValidObj(textInput) then
        local tb = Core.SafeGet(textInput, "TextBox")
        if Core.IsValidObj(tb) then return tb, inputW, cw end
        local mtb = Core.SafeGet(textInput, "MultilineTextBox")
        if Core.IsValidObj(mtb) then return mtb, inputW, cw end
    end
    return nil, inputW, cw
end

--- O(1) check returning true ONLY when the local player's keyboard focus is actively inside the chat text box.
--- Does NOT trigger on `bDisplayFullChatWindow` / `bIsAlreadyOpen` (which stay true whenever Main Menu chat is visible).
function Core.IsChatInputFocused()
    local ui = Core.GetLiveChatUI(false)
    local cw = ui.chatWidget
    if not Core.IsValidObj(cw) then return false end

    local inputW = Core.SafeGet(cw, "WBP_TextChatInput")
    if not Core.IsValidObj(inputW) then return false end

    local textInput = Core.SafeGet(inputW, "TextInput")
    if Core.IsValidObj(textInput) then
        local tb = Core.SafeGet(textInput, "TextBox")
        if Core.IsValidObj(tb) then
            local okK, hk = Core.SafeCall(tb, "HasKeyboardFocus")
            if okK and hk == true then return true end
            return false
        end
        local mtb = Core.SafeGet(textInput, "MultilineTextBox")
        if Core.IsValidObj(mtb) then
            local okK, hk = Core.SafeCall(mtb, "HasKeyboardFocus")
            if okK and hk == true then return true end
            return false
        end
        local okTF, tf = Core.SafeCall(textInput, "HasKeyboardFocus")
        if okTF and tf == true then return true end
        return false
    end

    local okK, hasKbd = Core.SafeCall(inputW, "HasKeyboardFocus")
    if okK and hasKbd == true then return true end
    return false
end

local function WrapLocalChatLines(prefix, message, maxLen)
    local limit = maxLen or 175
    local out = {}
    local raw = tostring(message or "")
    local pfx = tostring(prefix or "")
    local bodyLimit = math.max(40, limit - #pfx)

    for paragraph in (raw .. "\n"):gmatch("(.-)\n") do
        local line = Core.Trim(paragraph)
        if #line > 0 then
            local usePfx = pfx
            if #usePfx > 0 and line:sub(1, #usePfx) == usePfx then
                usePfx = ""
            end
            while #line > bodyLimit do
                local cut = bodyLimit
                local sp = line:sub(1, bodyLimit):match(".*()%s+")
                if sp and sp > math.floor(bodyLimit * 0.4) then
                    cut = sp - 1
                end
                out[#out + 1] = usePfx .. Core.Trim(line:sub(1, cut))
                line = Core.Trim(line:sub(cut + 1))
                usePfx = (#pfx > 0) and "  " or ""
            end
            if #line > 0 then
                out[#out + 1] = usePfx .. line
            end
        end
    end
    return out
end

local function SetGameplayTagProp(obj, propName, tagStr)
    if not Core.IsValidObj(obj) then return false end
    local fn = FName(tagStr)
    local okInPlace = pcall(function()
        local cur = obj[propName]
        cur.TagName = fn
    end)
    if okInPlace then return true end
    return Core.SafeSet(obj, propName, { TagName = fn })
end

local function EnsureNamedChannelVM(chatVM, channelName, channelTag, colorTag)
    if not Core.IsValidObj(chatVM) then return nil end
    local vmAddr = Core.GetAddressKey(chatVM)
    local nameStr = Core.Trim(tostring(channelName or "Local"))
    if #nameStr == 0 then nameStr = "Local" end
    local tagStr = Core.Trim(tostring(channelTag or "UI.Chat.Text.Channel.Local"))
    local colStr = Core.Trim(tostring(colorTag or "UI.Color.Menu.PingGreen"))
    local cacheKey = vmAddr .. "|" .. nameStr .. "|" .. colStr

    _chatUICache.namedChannels = _chatUICache.namedChannels or {}
    if _chatUICache.namedChannelsVmAddr ~= vmAddr then
        _chatUICache.namedChannels = {}
        _chatUICache.namedChannelsVmAddr = vmAddr
    end
    local cached = _chatUICache.namedChannels[cacheKey]
    if Core.IsValidObj(cached) then
        return cached
    end

    if type(StaticConstructObject) == "function" then
        if not Core.IsValidObj(_chatUICache.channelVMClass) then
            local okC, cls = pcall(StaticFindObject, "/Script/PortalWarsUI.PortalWarsUITextChatChannelViewModel")
            if okC and Core.IsValidObj(cls) then _chatUICache.channelVMClass = cls end
        end
        if Core.IsValidObj(_chatUICache.channelVMClass) then
            local okNew, ch = pcall(StaticConstructObject, _chatUICache.channelVMClass, chatVM)
            if okNew and Core.IsValidObj(ch) then
                SetGameplayTagProp(ch, "ChannelTag", tagStr)
                Core.SafeSet(ch, "ChannelName", Core.MakeFText(nameStr))
                SetGameplayTagProp(ch, "ChannelColorTag", colStr)
                SetGameplayTagProp(ch, "ChannelAltColorTag", colStr)
                _chatUICache.namedChannels[cacheKey] = ch
                return ch
            end
        end
    end

    local outCh = Core.SafeGet(chatVM, "OutgoingChannelVM")
    if Core.IsValidObj(outCh) then return outCh end
    return nil
end

local function EnsureLocalChannelVM(chatVM)
    return EnsureNamedChannelVM(chatVM, "Local", "UI.Chat.Text.Channel.Local", "UI.Color.Menu.PingGreen")
end

--- Injects structured local-only entries directly into a live `WBP_TextChat.ChatEntriesList` (`UListView`).
--- Never mutates `TextChatVM.ChatEntries` and never triggers network RPCs or ChatBus loops.
--- Each item in `entries`: `{ msg, sender?, is_local?, channel?, channel_tag?, color_tag? }`.
function Core.InjectChatEntries(entries, opts)
    if type(StaticConstructObject) ~= "function" then return false, 0 end
    if type(entries) ~= "table" or #entries == 0 then return false, 0 end
    opts = opts or {}

    local chatWidget = opts.chat_widget
    local listView = opts.list_view
    local chatVM = opts.chat_vm

    if not (Core.IsValidObj(chatWidget) and Core.IsValidObj(listView)) then
        local ui = Core.GetLiveChatUI(false)
        if not (Core.IsValidObj(ui.chatWidget) and Core.IsValidObj(ui.listView)) then
            ui = Core.GetLiveChatUI(true)
        end
        if not Core.IsValidObj(chatWidget) then chatWidget = ui.chatWidget end
        if not Core.IsValidObj(listView) then listView = ui.listView end
        if not Core.IsValidObj(chatVM) then chatVM = ui.chatVM end
    elseif not Core.IsValidObj(chatVM) then
        local dc = Core.SafeGet(chatWidget, "DataContext")
        if Core.IsValidObj(dc) then
            chatVM = dc
        else
            local ui = Core.GetLiveChatUI(false)
            chatVM = ui.chatVM
        end
    end

    if not (Core.IsValidObj(chatWidget) and Core.IsValidObj(listView)) then
        return false, 0
    end

    local outer = Core.IsValidObj(chatVM) and chatVM or chatWidget
    if not Core.IsValidObj(_chatUICache.entryVMClass) then
        local okC, cls = pcall(StaticFindObject, "/Script/PortalWarsUI.PortalWarsUITextChatEntryViewModel")
        if okC and Core.IsValidObj(cls) then _chatUICache.entryVMClass = cls end
    end
    if not Core.IsValidObj(_chatUICache.entryVMClass) then
        return false, 0
    end

    local emptyText = Core.MakeFText("")
    local added = 0

    for _, item in ipairs(entries) do
        local msgText = (type(item) == "table") and tostring(item.msg or "") or tostring(item or "")
        if #msgText > 0 then
            local okNew, entry = pcall(StaticConstructObject, _chatUICache.entryVMClass, outer)
            if okNew and Core.IsValidObj(entry) then
                local chName = (type(item) == "table" and item.channel) or opts.default_channel or "Local"
                local chTag = (type(item) == "table" and item.channel_tag) or opts.default_channel_tag or "UI.Chat.Text.Channel.Local"
                local colTag = (type(item) == "table" and item.color_tag) or opts.default_color_tag or "UI.Color.Menu.PingGreen"
                local chanVM = EnsureNamedChannelVM(chatVM, chName, chTag, colTag)
                if Core.IsValidObj(chanVM) then
                    Core.SafeSet(entry, "ChannelVM", chanVM)
                end
                local isLocal = (type(item) == "table" and item.is_local == true) or false
                local sender = (type(item) == "table" and type(item.sender) == "string") and item.sender or ""
                Core.SafeSet(entry, "bSenderIsLocalPlayer", isLocal)
                Core.SafeSet(entry, "SenderPlayerName", (#sender > 0) and Core.MakeFText(sender) or emptyText)
                Core.SafeSet(entry, "Message", Core.MakeFText(msgText))
                local okAdd = Core.SafeCall(listView, "AddItem", entry)
                if okAdd then
                    added = added + 1
                end
            end
        end
    end

    if added > 0 then
        if opts.scroll_to_bottom ~= false then
            Core.SafeCall(listView, "ScrollToBottom")
        end
        if opts.notify == true then
            Core.SafeCall(chatWidget, "OnMessageReceived")
        end
    end
    return added > 0, added
end

local function InjectLocalListViewLines(lines)
    local entries = {}
    for _, line in ipairs(lines) do
        entries[#entries + 1] = {
            msg = line,
            sender = "",
            is_local = false,
            channel = "Local",
            channel_tag = "UI.Chat.Text.Channel.Local",
            color_tag = "UI.Color.Menu.PingGreen",
        }
    end
    local ok = Core.InjectChatEntries(entries, {
        notify = true,
        scroll_to_bottom = true,
    })
    return ok
end

local function InjectClientLocalRpcLines(lines)
    local pc = Core.GetLocalPlayerController(false)
    if not Core.IsValidObj(pc) then return false end
    local tag = { TagName = FName("UI.Chat.Text.Channel.Local") }
    local senderPS = Core.SafeGet(pc, "PlayerState")
    local sentAny = false
    for _, line in ipairs(lines) do
        MarkChatBusLocalIgnore(line)
        if Core.SafeCall(pc, "ClientSendChatMessage", tag, senderPS, Core.MakeFText(line)) then
            sentAny = true
        end
    end
    return sentAny
end

--- Client-local-only chat feedback (works in Main Menu, Custom Lobby, and In-Match; ZERO server/multicast RPCs!).
--- Injects directly into local `WBP_TextChat.ChatEntriesList` so other players NEVER see it and ChatBus NEVER loops.
--- Respects `reborn_core.json` -> `local_chat_feedback` unless `opts.always_show == true` (used for command replies).
function Core.ChatLocal(modName, message, opts)
    opts = opts or {}
    local cfg = Core.GetRebornConfig()
    local show = (opts.always_show == true) or (cfg.local_chat_feedback ~= false)

    local tag = (type(modName) == "string" and #Core.Trim(modName) > 0) and ("[" .. Core.Trim(modName) .. "] ") or ""
    local lines = WrapLocalChatLines(tag, message, opts.max_len or 175)
    if #lines == 0 then return false end

    local shownInUI = false
    if show then
        shownInUI = InjectLocalListViewLines(lines)
        if not shownInUI then
            shownInUI = InjectClientLocalRpcLines(lines)
        end
    end

    if shownInUI and opts.no_history ~= true then
        for _, line in ipairs(lines) do
            PublishLocalChatLine(modName, line)
        end
    end

    if cfg.debug_commands == true or (show and not shownInUI) then
        for _, line in ipairs(lines) do
            print("[ChatLocal] " .. line .. "\n")
        end
    end
    return shownInUI
end

--------------------------------------------------------------------------------
-- 8B. In-Memory Blackbox Ring Buffer (0 Disk I/O During Gameplay)
--------------------------------------------------------------------------------

local _blackboxByMod = {}

--- Records a lightweight timestamped event into the mod's in-memory blackbox ring buffer (0 disk I/O).
function Core.RecordEvent(modName, message, extraData)
    local key = tostring(modName or "Mod")
    local buf = _blackboxByMod[key]
    if not buf then
        buf = {}
        _blackboxByMod[key] = buf
    end
    local maxEvents = 30
    if _rcConfig and type(_rcConfig.blackbox_max_events) == "number" then
        maxEvents = math.max(5, math.min(200, math.floor(_rcConfig.blackbox_max_events)))
    end
    local entry = {
        ts = os.date("!%Y-%m-%dT%H:%M:%SZ"),
        clock = math.floor(os.clock() * 1000) / 1000,
        msg = tostring(message or ""),
    }
    if extraData ~= nil then
        entry.data = Core.SanitizeForJson(extraData, 0)
    end
    buf[#buf + 1] = entry
    while #buf > maxEvents do
        table.remove(buf, 1)
    end
end

--- Returns a chronological copy of the in-memory blackbox events recorded for `modName`.
function Core.GetBlackboxEvents(modName)
    local buf = _blackboxByMod[tostring(modName or "Mod")]
    if not buf then return {} end
    local out = {}
    for i = 1, #buf do
        out[i] = buf[i]
    end
    return out
end

--------------------------------------------------------------------------------
-- 8C. Cross-VM Central Command, Reload (F12) & Inspect Coordinator
--------------------------------------------------------------------------------

local _rc = {
    initialized = false,
    is_coordinator = false,
    owner_mod = nil,
    loop_started = false,
    hotkey_bound = "",
    last_hotkey_clock = -10.0,
    chat_bus = nil,
    seen_chat_addrs = {},
    processing_chat = false,

    -- Local VM registrations (supports 1+ modName per VM cleanly)
    local_mods = {},          -- [modName] = { commands = {}, reload = fn, inspect = fn, ... }
    local_cmd_seq = {},       -- [modName] = lastSeq
    last_reload_seq = 0,
    last_inspect_seq = 0,
    last_epoch = -1,
    last_world_seq = 0,
    vm_idx = 0,
    worker_interval_ms = 0,

    -- World transition tracking (coordinator)
    wt_initialized = false,
    last_wt_check = 0.0,
    last_wt_gs_addr = 0,
    last_wt_world_addr = 0,
    last_wt_in_match = false,
    last_wt_ctx = "boot",

    -- Coordinator synced registry across ALL VMs
    last_reg_rev = -1,
    reg_mods = {},            -- ordered array of modNames
    reg_manifests = {},       -- [modName] = manifest table
    cmd_routes = {},          -- [cmdLower] = { mod, name, usage, description, debugOnly, is_alias, alias_of }

    -- Coordinator async operation trackers (reload / inspect completion)
    pending_reload = nil,
    pending_inspect = nil,
}

local function RC_Log(msg)
    print("[RebornCore] " .. tostring(msg) .. "\n")
end

local function RC_DebugLog(msg)
    local cfg = Core.GetRebornConfig()
    if cfg and cfg.debug_commands then
        RC_Log("[DEBUG] " .. tostring(msg))
    end
end

local function RC_EnsureLocalMod(modName)
    local name = Core.Trim(tostring(modName or "Mod"))
    if #name == 0 then name = "Mod" end
    local entry = _rc.local_mods[name]
    if not entry then
        entry = {
            name = name,
            commands = {},      -- [canonicalCmd] = { handler, aliases, usage, description, debugOnly }
            alias_map = {},     -- [aliasLower] = canonicalCmd
            has_commands = false,
            cmd_seq_key = RC_PREFIX_CMD_SEQ .. name,
            world_transitions = {},
            reload = nil,
            inspect = nil,
        }
        _rc.local_mods[name] = entry
        _rc.local_cmd_seq[name] = tonumber(HB_GetVar(entry.cmd_seq_key)) or 0
    end
    return entry
end

local function RC_PublishManifest(modName)
    if _G == nil or _G.ModRef == nil then return end
    local entry = _rc.local_mods[modName]
    if not entry then return end

    local cmdsMeta = {}
    for cmdName, info in pairs(entry.commands) do
        cmdsMeta[cmdName] = {
            name = cmdName,
            aliases = info.aliases or {},
            usage = info.usage or "",
            description = info.description or "",
            debugOnly = info.debugOnly == true,
        }
    end
    local manifest = {
        mod = modName,
        has_reload = (type(entry.reload) == "function"),
        has_inspect = (type(entry.inspect) == "function"),
        commands = cmdsMeta,
    }
    local okEnc, encoded = pcall(json.encode, manifest, false)
    if okEnc and type(encoded) == "string" then
        HB_SetVar(RC_PREFIX_MANIFEST .. modName, encoded)
    end

    local existing = HB_SplitCsv(HB_GetVar(RC_KEY_MODS))
    local found = false
    for _, m in ipairs(existing) do
        if m == modName then found = true; break end
    end
    if not found then
        existing[#existing + 1] = modName
        HB_SetVar(RC_KEY_MODS, table.concat(existing, ","))
    end

    local nextRev = (tonumber(HB_GetVar(RC_KEY_REG_REV)) or 0) + 1
    HB_SetVar(RC_KEY_REG_REV, nextRev)
end

local function RC_SyncRegistry(force)
    if _G == nil or _G.ModRef == nil then
        -- Single-VM fallback (rare)
        _rc.reg_mods = {}
        _rc.reg_manifests = {}
        _rc.cmd_routes = {}
        for modName, entry in pairs(_rc.local_mods) do
            _rc.reg_mods[#_rc.reg_mods + 1] = modName
            local cmdsMeta = {}
            for cmdName, info in pairs(entry.commands) do
                cmdsMeta[cmdName] = {
                    name = cmdName,
                    aliases = info.aliases or {},
                    usage = info.usage or "",
                    description = info.description or "",
                    debugOnly = info.debugOnly == true,
                }
                _rc.cmd_routes[cmdName] = {
                    mod = modName, name = cmdName, usage = info.usage or "",
                    description = info.description or "", debugOnly = info.debugOnly == true,
                }
                for _, al in ipairs(info.aliases or {}) do
                    _rc.cmd_routes[al] = {
                        mod = modName, name = cmdName, usage = info.usage or "",
                        description = info.description or "", debugOnly = info.debugOnly == true,
                        is_alias = true, alias_of = cmdName,
                    }
                end
            end
            _rc.reg_manifests[modName] = {
                mod = modName,
                has_reload = type(entry.reload) == "function",
                has_inspect = type(entry.inspect) == "function",
                commands = cmdsMeta,
            }
        end
        table.sort(_rc.reg_mods)
        return true
    end

    local rev = tonumber(HB_GetVar(RC_KEY_REG_REV)) or 0
    if not force and rev == _rc.last_reg_rev then return false end
    _rc.last_reg_rev = rev

    local mods = HB_SplitCsv(HB_GetVar(RC_KEY_MODS))
    local manifests = {}
    local routes = {}

    for _, m in ipairs(mods) do
        local raw = HB_GetVar(RC_PREFIX_MANIFEST .. m)
        if type(raw) == "string" and #raw > 0 then
            local okDec, data = pcall(json.decode, raw)
            if okDec and type(data) == "table" then
                manifests[m] = data
                if type(data.commands) == "table" then
                    for cmdName, meta in pairs(data.commands) do
                        local key = tostring(cmdName):lower()
                        routes[key] = {
                            mod = m,
                            name = key,
                            usage = tostring(meta.usage or ""),
                            description = tostring(meta.description or ""),
                            debugOnly = meta.debugOnly == true,
                        }
                        if type(meta.aliases) == "table" then
                            for _, al in ipairs(meta.aliases) do
                                local alKey = Core.Trim(tostring(al or "")):gsub("^[/!]+", ""):lower()
                                if #alKey > 0 and not routes[alKey] then
                                    routes[alKey] = {
                                        mod = m,
                                        name = key,
                                        usage = tostring(meta.usage or ""),
                                        description = tostring(meta.description or ""),
                                        debugOnly = meta.debugOnly == true,
                                        is_alias = true,
                                        alias_of = key,
                                    }
                                end
                            end
                        end
                    end
                end
            end
        end
    end

    _rc.reg_mods = mods
    _rc.reg_manifests = manifests
    _rc.cmd_routes = routes
    return true
end

local function RC_ResolveModNameCI(query)
    RC_SyncRegistry(false)
    local q = Core.Trim(tostring(query or "")):lower()
    if #q == 0 then return nil end
    for _, m in ipairs(_rc.reg_mods) do
        if m:lower() == q then return m end
    end
    return nil
end

local function RC_CollectSharedEngineContext()
    local eng = GetRebornEngine()
    local gs = eng:GetGameState(false)
    local world = eng:GetWorld(false)
    local pc = Core.GetLocalPlayerController(false)
    local lp = Core.GetLocalPlayer(false)
    local ui = Core.GetLiveChatUI(false)
    local mapPath = eng:GetCurrentMapPath()
    local hostCtx = eng:GetHostContext(false)

    RC_SyncRegistry(false)
    local regList = {}
    for i = 1, #_rc.reg_mods do regList[i] = _rc.reg_mods[i] end
    table.sort(regList)

    local pcClass = "nil"
    if Core.IsValidObj(pc) then
        local okCls, cls = pcall(function() return pc:GetClass() end)
        pcClass = (okCls and Core.IsValidObj(cls)) and Core.GetObjFullName(cls) or Core.GetObjFullName(pc)
    end

    return {
        timestamp_utc = os.date("!%Y-%m-%dT%H:%M:%SZ"),
        timestamp_local = os.date("%Y-%m-%d %H:%M:%S"),
        uptime_sec = math.floor(os.clock() * 100) / 100,
        core_version = Core._version,
        coordinator_mod = tostring(HB_GetVar(RC_KEY_COORD) or _rc.owner_mod or "local"),
        reborn_config = Core.DeepCopy(Core.GetRebornConfig()),
        world_name = Core.IsValidObj(world) and Core.GetObjFullName(world) or nil,
        map_path = mapPath,
        map_display = mapPath and Core.FormatMapNameFromPath(mapPath) or "MainMenu",
        in_match = Core.IsValidObj(gs),
        host_context = hostCtx,
        is_listen_server_host = eng:IsListenServerHost(false),
        is_custom_lobby_leader = eng:IsCustomLobbyLeader(),
        local_player_valid = Core.IsValidObj(lp),
        player_controller_valid = Core.IsValidObj(pc),
        player_controller_class = pcClass,
        scene_root_valid = Core.IsValidObj(ui.root),
        scene_root_addr = ui.rootAddr or "",
        text_chat_vm_valid = Core.IsValidObj(ui.chatVM),
        text_chat_widget_valid = Core.IsValidObj(ui.chatWidget),
        active_mods_txt = Core.ReadActiveModsFromTxt(Core.ResolveModsRoot()),
        registered_reborn_mods = regList,
        rc_epoch = tonumber(HB_GetVar(RC_KEY_EPOCH)) or 0,
        world_seq = tonumber(HB_GetVar(RC_KEY_WORLD_SEQ)) or 0,
    }
end

local function RC_RunLocalModReload(modName, reason)
    local entry = _rc.local_mods[modName]
    if not entry or type(entry.reload) ~= "function" then
        return { ok = false, skipped = true, status = "no reload handler" }
    end
    local ok, res = pcall(entry.reload, reason or "reload")
    if ok then
        local status = (type(res) == "string" and #Core.Trim(res) > 0) and Core.Trim(res) or "ok"
        Core.RecordEvent(modName, "Reloaded (" .. tostring(reason or "reload") .. "): " .. status)
        return { ok = true, status = status }
    else
        local errStr = tostring(res)
        Core.RecordEvent(modName, "Reload ERROR: " .. errStr)
        RC_Log("ERROR reloading " .. modName .. ": " .. errStr)
        return { ok = false, err = errStr }
    end
end

local function RC_RunLocalModInspect(modName, modeArg)
    local entry = _rc.local_mods[modName]
    local mode = Core.Trim(tostring(modeArg or ""))
    local out = {
        mod = modName,
        mode = mode,
        snapshot = nil,
        blackbox = Core.GetBlackboxEvents(modName),
        error = nil,
    }
    if not entry or type(entry.inspect) ~= "function" then
        out.error = "no inspect handler registered"
        return out
    end
    local ok, snap = pcall(entry.inspect, mode)
    if ok then
        out.snapshot = Core.SanitizeForJson(snap, 0)
    else
        out.error = tostring(snap)
        Core.RecordEvent(modName, "Inspect ERROR: " .. out.error)
    end
    return out
end

local function RC_ExecuteLocalCommand(modName, cmdName, args, rawArgs, senderInfo)
    local entry = _rc.local_mods[modName]
    if not entry then return false end
    local key = tostring(cmdName or ""):lower()
    local canonical = entry.commands[key] and key or entry.alias_map[key]
    if not canonical then return false end
    local info = entry.commands[canonical]
    if not info or type(info.handler) ~= "function" then return false end

    local cmdCtx = {
        mod = modName,
        command = canonical,
        raw_command = key,
        raw_args = tostring(rawArgs or ""),
        sender = senderInfo or {},
        reply = function(msg)
            Core.ChatLocal(modName, msg, { always_show = true })
        end,
    }
    local ok, err = pcall(info.handler, args or {}, cmdCtx)
    if not ok then
        local errStr = tostring(err)
        Core.RecordEvent(modName, "Command '/" .. key .. "' ERROR: " .. errStr)
        RC_Log("ERROR in /" .. key .. " (" .. modName .. "): " .. errStr)
        Core.ChatLocal(modName, "Error in /" .. key .. ": " .. errStr, { always_show = true })
    end
    return true
end

local function RC_EnqueueRemoteCommand(targetMod, cmdName, args, rawArgs, senderInfo)
    local cleanArgs = {}
    for i = 1, #(args or {}) do cleanArgs[i] = tostring(args[i]) end
    local okEnc, encoded = pcall(json.encode, {
        cmd = tostring(cmdName or ""):lower(),
        args = cleanArgs,
        raw_args = tostring(rawArgs or ""),
        sender = {
            name = tostring(senderInfo and senderInfo.name or ""),
            is_local = (senderInfo and senderInfo.is_local == true) or false,
        },
    }, false)
    if not okEnc or type(encoded) ~= "string" then return false end
    local seqKey = RC_PREFIX_CMD_SEQ .. targetMod
    local nextSeq = (tonumber(HB_GetVar(seqKey)) or 0) + 1
    HB_SetVar(RC_PREFIX_CMD_ITEM .. targetMod .. "_" .. tostring(nextSeq), encoded)
    HB_SetVar(seqKey, nextSeq)
    RC_BumpEpoch()
    return true
end

local function RC_FinalizeReload(pending)
    local okMods, errMods = {}, {}
    local targetIsSingle = (pending.target ~= "*")

    for _, m in ipairs(pending.expected) do
        local res = pending.results[m]
        if not res and _G and _G.ModRef then
            local ack = tonumber(HB_GetVar(RC_PREFIX_REL_ACK .. m)) or 0
            if ack >= pending.seq then
                local raw = HB_GetVar(RC_PREFIX_REL_RES .. m)
                if type(raw) == "string" and #raw > 0 then
                    local okD, dec = pcall(json.decode, raw)
                    if okD and type(dec) == "table" then res = dec end
                end
            end
        end
        if res then
            if res.ok then
                okMods[#okMods + 1] = { mod = m, status = res.status or "ok" }
            elseif not res.skipped then
                errMods[#errMods + 1] = m .. " (" .. tostring(res.err or "error") .. ")"
            end
        else
            errMods[#errMods + 1] = m .. " (timeout)"
        end
    end

    if targetIsSingle then
        if #okMods > 0 then
            local it = okMods[1]
            local suffix = (it.status and it.status ~= "ok") and (" — " .. it.status) or ""
            Core.ChatLocal("Reborn", "Reloaded " .. it.mod .. suffix, { always_show = true })
            RC_Log("Reloaded " .. it.mod .. suffix)
        elseif #errMods > 0 then
            Core.ChatLocal("Reborn", "Reload failed: " .. table.concat(errMods, ", "), { always_show = true })
            RC_Log("Reload failed: " .. table.concat(errMods, ", "))
        else
            Core.ChatLocal("Reborn", "No reload handler for " .. pending.target, { always_show = true })
        end
    else
        local names = {}
        for _, it in ipairs(okMods) do names[#names + 1] = it.mod end
        local summary = string.format("Reloaded %d mod(s): %s", #names, #names > 0 and table.concat(names, ", ") or "none")
        if #errMods > 0 then
            summary = summary .. " | Errors: " .. table.concat(errMods, ", ")
        end
        Core.ChatLocal("Reborn", summary, { always_show = true })
        RC_Log(summary)
    end
end

local function RC_StartReload(targetModOrAll, reason)
    RC_SyncRegistry(true)
    local rawTarget = Core.Trim(tostring(targetModOrAll or "all"))
    local isAll = (#rawTarget == 0 or rawTarget:lower() == "all" or rawTarget == "*")

    -- Always reload shared reborn_core.json first on full reload
    if isAll then
        Core.ReloadRebornConfig(RC_DebugLog)
    end

    local expected = {}
    local targetKey = "*"
    if isAll then
        for _, m in ipairs(_rc.reg_mods) do
            local mf = _rc.reg_manifests[m]
            if mf and mf.has_reload then
                expected[#expected + 1] = m
            end
        end
    else
        local resolved = RC_ResolveModNameCI(rawTarget)
        if not resolved then
            local avail = {}
            for _, m in ipairs(_rc.reg_mods) do
                if _rc.reg_manifests[m] and _rc.reg_manifests[m].has_reload then
                    avail[#avail + 1] = m
                end
            end
            table.sort(avail)
            Core.ChatLocal("Reborn", string.format("Unknown mod '%s'. Reloadable: %s",
                rawTarget, #avail > 0 and table.concat(avail, ", ") or "none"), { always_show = true })
            return false
        end
        targetKey = resolved
        expected[1] = resolved
    end

    if #expected == 0 then
        Core.ChatLocal("Reborn", "No mods with reload handlers are registered.", { always_show = true })
        return false
    end

    local nextSeq = (tonumber(HB_GetVar(RC_KEY_RELOAD_SEQ)) or 0) + 1
    _rc.last_reload_seq = nextSeq

    local pending = {
        seq = nextSeq,
        target = targetKey,
        reason = tostring(reason or "command"),
        expected = expected,
        results = {},
        started_at = os.clock(),
    }

    -- Run any local VM handlers immediately on this tick
    local hasRemote = false
    for _, m in ipairs(expected) do
        if _rc.local_mods[m] then
            pending.results[m] = RC_RunLocalModReload(m, pending.reason)
        else
            hasRemote = true
        end
    end

    if hasRemote and _G and _G.ModRef then
        local okEnc, reqJson = pcall(json.encode, {
            seq = nextSeq,
            target = targetKey,
            reason = pending.reason,
        }, false)
        if okEnc and type(reqJson) == "string" then
            HB_SetVar(RC_KEY_RELOAD_REQ, reqJson)
            HB_SetVar(RC_KEY_RELOAD_SEQ, nextSeq)
            RC_BumpEpoch()
        end
        _rc.pending_reload = pending
    else
        RC_FinalizeReload(pending)
    end
    return true
end

local function RC_BuildInspectFilename(tag)
    local cfg = Core.GetRebornConfig()
    local safeTag = tostring(tag or "all"):gsub("[^%w_%-]", "_")
    if cfg and cfg.inspect_timestamp_files == true then
        return string.format("inspect_%s_%s.json", safeTag, os.date("%Y%m%d_%H%M%S"))
    end
    return string.format("inspect_%s.json", safeTag)
end

local function RC_FinalizeInspect(pending)
    local inspectDir = Core.ResolveInspectDir()
    Core.EnsureDir(inspectDir)
    local engineCtx = RC_CollectSharedEngineContext()

    local collected = {}
    local okCount, errCount = 0, 0
    for _, m in ipairs(pending.expected) do
        local data = pending.results[m]
        if not data and _G and _G.ModRef then
            local ack = tonumber(HB_GetVar(RC_PREFIX_INS_ACK .. m)) or 0
            if ack >= pending.seq then
                local raw = HB_GetVar(RC_PREFIX_INS_DATA .. m)
                if type(raw) == "string" and #raw > 0 then
                    local okD, dec = pcall(json.decode, raw)
                    if okD and type(dec) == "table" then data = dec end
                end
            end
        end
        if not data then
            data = {
                mod = m,
                mode = pending.mode,
                snapshot = nil,
                blackbox = {},
                error = "inspect timeout (mod VM did not respond within window)",
            }
        end
        if data.error ~= nil then
            errCount = errCount + 1
        else
            okCount = okCount + 1
        end
        collected[m] = data
    end

    local filename, payload
    if pending.target == "*" then
        filename = RC_BuildInspectFilename("all")
        local modsOut = {}
        for _, m in ipairs(pending.expected) do
            local d = collected[m]
            modsOut[m] = {
                snapshot = d.snapshot,
                blackbox = d.blackbox or {},
                error = d.error,
            }
        end
        payload = {
            inspect_type = "all",
            mode = pending.mode,
            engine_context = engineCtx,
            mods = modsOut,
        }
    else
        local m = pending.target
        local d = collected[m]
        filename = RC_BuildInspectFilename(m)
        payload = {
            inspect_type = "single",
            mod = m,
            mode = pending.mode,
            engine_context = engineCtx,
            snapshot = d.snapshot,
            blackbox = d.blackbox or {},
            error = d.error,
        }
    end

    local outPath = inspectDir .. filename
    local okW, errW = Core.WriteJsonFile(outPath, Core.SanitizeForJson(payload, 0))
    if okW then
        local relHint = "_inspect/" .. filename
        local extra = (pending.target == "*")
            and string.format(" (%d mod(s)%s)", okCount, errCount > 0 and (", " .. errCount .. " err") or "")
            or ((payload.error ~= nil) and (" (error: " .. tostring(payload.error) .. ")") or "")
        Core.ChatLocal("Reborn", "Inspect saved -> " .. relHint .. extra, { always_show = true })
        RC_Log("Inspect written: " .. outPath .. extra)
    else
        Core.ChatLocal("Reborn", "Inspect write failed: " .. tostring(errW), { always_show = true })
        RC_Log("ERROR writing inspect file " .. outPath .. ": " .. tostring(errW))
    end
end

--------------------------------------------------------------------------------
-- 8D. Zero-Overhead Cross-VM Micro-Profiler (`/prof`, `/inspect core`)
--------------------------------------------------------------------------------

function _prof.Round3(v)
    if type(v) ~= "number" or v ~= v or v == math.huge or v == -math.huge then
        return 0
    end
    return math.floor(v * 1000.0 + 0.5) / 1000.0
end

function _prof.ResolveVmModName()
    if type(_rc.owner_mod) == "string" and #_rc.owner_mod > 0 then
        return _rc.owner_mod
    end
    if type(_prof.detected_mod_name) == "string" and #_prof.detected_mod_name > 0 then
        return _prof.detected_mod_name
    end
    if type(package) == "table" and type(package.path) == "string" then
        for entry in package.path:gmatch("[^;]+") do
            local norm = entry:gsub("\\", "/")
            local m = norm:match("/SplitgateMods/([^/]+)/")
                or norm:match("/Mods/([^/]+)/")
            if type(m) == "string" and #m > 0 and m:lower() ~= "shared" then
                _prof.detected_mod_name = m
                return m
            end
        end
    end
    return "UnknownVM"
end

function _prof.BuildLoopTag(ms, fn, opts)
    local baseTag = nil
    if type(opts) == "table" and type(opts.tag) == "string" and #Core.Trim(opts.tag) > 0 then
        baseTag = Core.Trim(opts.tag)
        if not baseTag:find("@", 1, true) then
            baseTag = baseTag .. "@" .. tostring(ms) .. "ms"
        end
    elseif type(debug) == "table" and type(debug.getinfo) == "function" then
        local okInfo, info = pcall(debug.getinfo, fn, "S")
        if okInfo and type(info) == "table" and type(info.short_src) == "string" then
            local file = info.short_src:match("([^/\\]+)$") or info.short_src
            local line = tonumber(info.linedefined) or 0
            baseTag = string.format("%s:%d@%dms", file, line, ms)
        end
    end
    if not baseTag then
        baseTag = string.format("loop#%d@%dms", #_prof.loops + 1, ms)
    end
    local seen = (_prof.tag_counts[baseTag] or 0) + 1
    _prof.tag_counts[baseTag] = seen
    if seen > 1 then
        return baseTag .. "#" .. tostring(seen)
    end
    return baseTag
end

function _prof.RegisterLoop(ms, fn, opts)
    local bSec, bCalls, bTotal, bMax = {}, {}, {}, {}
    for i = 1, _prof.MAX_BUCKETS do
        bSec[i] = 0
        bCalls[i] = 0
        bTotal[i] = 0.0
        bMax[i] = 0.0
    end
    local entry = {
        tag = _prof.BuildLoopTag(ms, fn, opts),
        interval_ms = ms,
        active = true,
        b_sec = bSec,
        b_calls = bCalls,
        b_total_ms = bTotal,
        b_max_ms = bMax,
        session_calls = 0,
        session_total_ms = 0.0,
        session_max_spike_ms = 0.0,
    }
    _prof.loops[#_prof.loops + 1] = entry
    return entry
end

function _prof.ResetLocal(newResetSeq)
    local now = os.clock()
    for i = 1, #_prof.loops do
        local lp = _prof.loops[i]
        for b = 1, _prof.MAX_BUCKETS do
            lp.b_sec[b] = 0
            lp.b_calls[b] = 0
            lp.b_total_ms[b] = 0.0
            lp.b_max_ms[b] = 0.0
        end
        lp.session_calls = 0
        lp.session_total_ms = 0.0
        lp.session_max_spike_ms = 0.0
    end
    _prof.window_start_clock = now
    _prof.last_publish_clock = 0.0
    _prof.self_publish_ms = 0.0
    if type(newResetSeq) == "number" then
        _prof.local_reset_seq = newResetSeq
    end
    if _rc.is_coordinator then
        local eng = _prof.engine
        eng.last_frame_count = nil
        eng.last_clock = nil
        eng.fps_samples = {}
    end
end

function _prof.ApplyStateFromConfig(cfg, _fromShared)
    local enabled = (type(cfg) == "table" and cfg.profiler_enabled == true)
    local win = math.max(1.0, math.min(60.0, tonumber(type(cfg) == "table" and cfg.profiler_window_sec) or 5.0))
    _prof.window_sec = win
    _prof.window_buckets = math.max(1, math.min(_prof.MAX_BUCKETS, math.floor(win + 0.5)))

    local remoteResetSeq = tonumber(HB_GetVar(_prof.KEY_RESET_SEQ)) or 0
    if remoteResetSeq > _prof.local_reset_seq or (enabled and not _profEnabled) then
        _prof.ResetLocal(remoteResetSeq)
    end
    _profEnabled = enabled
end

function _prof.RecordSample(entry, dtMs, nowClock)
    local sec = math.floor(nowClock)
    local slot = (sec % _prof.window_buckets) + 1
    if entry.b_sec[slot] ~= sec then
        entry.b_sec[slot] = sec
        entry.b_calls[slot] = 1
        entry.b_total_ms[slot] = dtMs
        entry.b_max_ms[slot] = dtMs
    else
        entry.b_calls[slot] = entry.b_calls[slot] + 1
        entry.b_total_ms[slot] = entry.b_total_ms[slot] + dtMs
        if dtMs > entry.b_max_ms[slot] then
            entry.b_max_ms[slot] = dtMs
        end
    end

    entry.session_calls = entry.session_calls + 1
    entry.session_total_ms = entry.session_total_ms + dtMs
    if dtMs > entry.session_max_spike_ms then
        entry.session_max_spike_ms = dtMs
    end

    if (nowClock - _prof.last_publish_clock) >= _prof.PUBLISH_INTERVAL_SEC then
        _prof.PublishLocal(nowClock, false)
    end
end

function _prof.PublishLocal(nowClock, force)
    local now = nowClock or os.clock()
    _prof.last_publish_clock = now
    if _G == nil or _G.ModRef == nil then return nil end

    local p0 = os.clock()
    local modName = _prof.ResolveVmModName()
    local curSec = math.floor(now)
    local winBuckets = _prof.window_buckets
    local effWin = math.max(0.25, math.min(winBuckets, now - _prof.window_start_clock))

    local loopsOut = {}
    local modCalls = 0
    local modTotalMs = 0.0
    local modMaxSpikeMs = 0.0
    local modSessionMaxSpikeMs = 0.0
    local activeLoops = 0

    for i = 1, #_prof.loops do
        local lp = _prof.loops[i]
        if lp.active then activeLoops = activeLoops + 1 end
        local wCalls = 0
        local wTotalMs = 0.0
        local wMaxSpikeMs = 0.0
        for b = 1, winBuckets do
            local bs = lp.b_sec[b]
            if bs > 0 and (curSec - bs) < winBuckets then
                wCalls = wCalls + lp.b_calls[b]
                wTotalMs = wTotalMs + lp.b_total_ms[b]
                if lp.b_max_ms[b] > wMaxSpikeMs then
                    wMaxSpikeMs = lp.b_max_ms[b]
                end
            end
        end

        modCalls = modCalls + wCalls
        modTotalMs = modTotalMs + wTotalMs
        if wMaxSpikeMs > modMaxSpikeMs then
            modMaxSpikeMs = wMaxSpikeMs
        end
        if lp.session_max_spike_ms > modSessionMaxSpikeMs then
            modSessionMaxSpikeMs = lp.session_max_spike_ms
        end

        local avgMs = (wCalls > 0) and (wTotalMs / wCalls) or 0.0
        loopsOut[#loopsOut + 1] = {
            tag = lp.tag,
            interval_ms = lp.interval_ms,
            phase_ms = lp.phase_ms or 0,
            active = lp.active == true,
            calls_per_sec = _prof.Round3(wCalls / effWin),
            avg_ms = _prof.Round3(avgMs),
            max_spike_ms = _prof.Round3(wMaxSpikeMs),
            total_ms_per_sec = _prof.Round3(wTotalMs / effWin),
            session_calls = lp.session_calls,
            session_max_spike_ms = _prof.Round3(lp.session_max_spike_ms),
        }
    end

    table.sort(loopsOut, function(a, b)
        if a.total_ms_per_sec ~= b.total_ms_per_sec then
            return a.total_ms_per_sec > b.total_ms_per_sec
        end
        return a.max_spike_ms > b.max_spike_ms
    end)

    local okMem, luaKb = pcall(collectgarbage, "count")
    luaKb = (okMem and type(luaKb) == "number") and _prof.Round3(luaKb) or 0

    local summary = {
        mod = modName,
        reset_seq = _prof.local_reset_seq,
        updated_clock = _prof.Round3(now),
        window_sec = _prof.Round3(effWin),
        lua_kb = luaKb,
        self_publish_ms = _prof.Round3(_prof.self_publish_ms),
        active_loops = activeLoops,
        total_loops = #_prof.loops,
        calls_per_sec = _prof.Round3(modCalls / effWin),
        total_ms_per_sec = _prof.Round3(modTotalMs / effWin),
        avg_ms = _prof.Round3((modCalls > 0) and (modTotalMs / modCalls) or 0.0),
        max_spike_ms = _prof.Round3(modMaxSpikeMs),
        session_max_spike_ms = _prof.Round3(modSessionMaxSpikeMs),
        loops = loopsOut,
    }

    local okEnc, encoded = pcall(json.encode, summary, false)
    if okEnc and type(encoded) == "string" then
        HB_SetVar(_prof.PREFIX_MOD .. modName, encoded)
    end

    if not _prof.registered_in_list then
        local list = HB_SplitCsv(HB_GetVar(_prof.KEY_MODS))
        local found = false
        for _, m in ipairs(list) do
            if m == modName then found = true; break end
        end
        if not found then
            list[#list + 1] = modName
            HB_SetVar(_prof.KEY_MODS, table.concat(list, ","))
        end
        _prof.registered_in_list = true
    end

    if _rc.is_coordinator and not force then
        _prof.SampleEngineStats(false)
    end

    _prof.self_publish_ms = (os.clock() - p0) * 1000.0
    return summary
end

function _prof.ReadPerfStatValue(sub, enumId)
    if not Core.IsValidObj(sub) then return nil end
    local eng = _prof.engine
    if eng.stat_fn_name == false then return nil end

    local val = nil
    if type(eng.stat_fn_name) == "string" then
        local ok, res = Core.SafeCall(sub, eng.stat_fn_name, enumId)
        if ok and type(res) == "number" then
            val = res
        end
    else
        for _, candidate in ipairs({ "GetStat", "GetCachedStat" }) do
            local ok, res = Core.SafeCall(sub, candidate, enumId)
            if ok and type(res) == "number" then
                eng.stat_fn_name = candidate
                val = res
                break
            end
        end
        if not eng.stat_fn_name then
            eng.stat_fn_name = false
            return nil
        end
    end

    if type(val) ~= "number" or val ~= val then return nil end
    if enumId >= 3 and enumId <= 7 and val > 0 and val < 0.5 then
        val = val * 1000.0
    end
    return val
end

function _prof.ReadWidgetNumber(widget, propName)
    if not Core.IsValidObj(widget) then return nil end
    local tb = Core.SafeGet(widget, propName)
    if not Core.IsValidObj(tb) then return nil end
    local okT, txt = Core.SafeCall(tb, "GetText")
    local s = okT and Core.ToLuaString(txt) or Core.ToLuaString(Core.SafeGet(tb, "Text"))
    if type(s) ~= "string" or #s == 0 then return nil end
    local num = tonumber(s:match("([%d]+%.?[%d]*)"))
    return num
end

function _prof.ResolvePerfStatSubsystem(forceResolve)
    local eng = _prof.engine
    if Core.IsValidObj(eng.stat_sub) then
        return eng.stat_sub
    end
    if eng.stat_sub_scanned and not forceResolve then
        return nil
    end

    local engCtx = GetRebornEngine()
    local pc = Core.GetLocalPlayerController(false)
    local gs = engCtx:GetGameState(false)
    local world = engCtx:GetWorld(false)
    local lp = Core.GetLocalPlayer(false)
    local ctxObj = Core.IsValidObj(pc) and pc
        or (Core.IsValidObj(gs) and gs
        or (Core.IsValidObj(world) and world or lp))

    if Core.IsValidObj(ctxObj) then
        if not Core.IsValidObj(eng.sub_lib) then
            local okL, lib = pcall(StaticFindObject, "/Script/Engine.Default__SubsystemBlueprintLibrary")
            if okL and Core.IsValidObj(lib) then eng.sub_lib = lib end
        end
        if not Core.IsValidObj(eng.stat_sub_class) then
            local okC, cls = pcall(StaticFindObject, "/Script/GameFramework1047.GF1047PerformanceStatSubsystem")
            if okC and Core.IsValidObj(cls) then eng.stat_sub_class = cls end
        end
        if Core.IsValidObj(eng.sub_lib) and Core.IsValidObj(eng.stat_sub_class) then
            local okS, sub = Core.SafeCall(eng.sub_lib, "GetGameInstanceSubsystem", ctxObj, eng.stat_sub_class)
            if okS and Core.IsValidObj(sub) then
                eng.stat_sub = sub
                eng.stat_sub_scanned = true
                return sub
            end
        end
    end

    if Core.IsValidObj(ctxObj) or forceResolve then
        eng.stat_sub_scanned = true
        local sub = Core.FindFirstNonDefaultOf("GF1047PerformanceStatSubsystem")
        if Core.IsValidObj(sub) then
            eng.stat_sub = sub
            return sub
        end
    end
    return nil
end

function _prof.SampleEngineStats(forceResolve)
    local eng = _prof.engine
    local engCtx = GetRebornEngine()
    local ksl = engCtx:GetKismetSystemLibrary()

    -- 1) Rolling FPS / frame time via UKismetSystemLibrary:GetFrameCount()
    if Core.IsValidObj(ksl) then
        local okFC, fc = Core.SafeCall(ksl, "GetFrameCount")
        local nowClk = os.clock()
        if okFC and type(fc) == "number" then
            if type(eng.last_frame_count) == "number" and type(eng.last_clock) == "number" then
                local dt = nowClk - eng.last_clock
                local df = fc - eng.last_frame_count
                if dt >= 0.25 and df > 0 then
                    local fps = math.max(1.0, math.min(1000.0, df / dt))
                    local samples = eng.fps_samples
                    samples[#samples + 1] = fps
                    while #samples > 30 do
                        table.remove(samples, 1)
                    end
                end
            end
            eng.last_frame_count = fc
            eng.last_clock = nowClk
        end
    end

    local avgFps, lowFps, minFps = nil, nil, nil
    if #eng.fps_samples > 0 then
        local sum = 0.0
        local sorted = {}
        for i = 1, #eng.fps_samples do
            local v = eng.fps_samples[i]
            sum = sum + v
            sorted[i] = v
        end
        table.sort(sorted)
        local lowCount = math.max(1, math.ceil(#sorted * 0.05))
        local lowSum = 0.0
        for i = 1, lowCount do
            lowSum = lowSum + sorted[i]
        end
        avgFps = _prof.Round3(sum / #sorted)
        lowFps = _prof.Round3(lowSum / lowCount)
        minFps = _prof.Round3(sorted[1])
    end

    -- 2) Native UGF1047PerformanceStatSubsystem (EGF1047PerformanceStat: 0,1,3,4,5,6,7)
    local sub = _prof.ResolvePerfStatSubsystem(forceResolve)
    local clientFps, serverFps, frameMs, gtMs, rtMs, rhiMs, gpuMs = nil, nil, nil, nil, nil, nil, nil
    local source = "KSL:GetFrameCount"
    if Core.IsValidObj(sub) then
        clientFps = _prof.ReadPerfStatValue(sub, 0)
        serverFps = _prof.ReadPerfStatValue(sub, 1)
        frameMs = _prof.ReadPerfStatValue(sub, 3)
        gtMs = _prof.ReadPerfStatValue(sub, 4)
        rtMs = _prof.ReadPerfStatValue(sub, 5)
        rhiMs = _prof.ReadPerfStatValue(sub, 6)
        gpuMs = _prof.ReadPerfStatValue(sub, 7)
        if clientFps ~= nil or frameMs ~= nil or gtMs ~= nil or rtMs ~= nil or rhiMs ~= nil or gpuMs ~= nil then
            source = "UGF1047PerformanceStatSubsystem"
        end
    end

    -- 3) On-demand fallback via UPortalWarsUIPerformanceStatsUserWidget if subsystem methods are stripped
    if forceResolve and gtMs == nil then
        if not Core.IsValidObj(eng.perf_widget) and not eng.perf_widget_scanned then
            eng.perf_widget_scanned = true
            local w = Core.FindLiveWidgetOf("PortalWarsUIPerformanceStatsUserWidget")
            if Core.IsValidObj(w) then
                eng.perf_widget = w
            end
        end
        if Core.IsValidObj(eng.perf_widget) then
            local wFps = _prof.ReadWidgetNumber(eng.perf_widget, "ClientFPSText")
            local wFrame = _prof.ReadWidgetNumber(eng.perf_widget, "FrameTimeText")
            local wGt = _prof.ReadWidgetNumber(eng.perf_widget, "GameThreadTimeText")
            local wRt = _prof.ReadWidgetNumber(eng.perf_widget, "RenderThreadTimeText")
            local wRhi = _prof.ReadWidgetNumber(eng.perf_widget, "RHITTimeText")
            local wGpu = _prof.ReadWidgetNumber(eng.perf_widget, "GPUTimeText")
            if clientFps == nil then clientFps = wFps end
            if frameMs == nil then frameMs = wFrame end
            if gtMs == nil then gtMs = wGt end
            if rtMs == nil then rtMs = wRt end
            if rhiMs == nil then rhiMs = wRhi end
            if gpuMs == nil then gpuMs = wGpu end
            if wGt ~= nil or wFrame ~= nil or wFps ~= nil then
                source = "PerformanceStatsWidget+KSL"
            end
        end
    end

    -- 4) O(1) Match ServerPerformanceStatComponent fallback for server FPS
    local gs = engCtx:GetGameState(false)
    if serverFps == nil and Core.IsValidObj(gs) then
        local spsc = Core.SafeGet(gs, "ServerPerformanceStatComponent")
        if Core.IsValidObj(spsc) then
            local sFPS = Core.SafeGet(spsc, "FPS")
            if type(sFPS) == "number" and sFPS > 0 then
                serverFps = sFPS
            end
        end
    end

    if clientFps == nil and avgFps ~= nil then
        clientFps = avgFps
    end
    local kslFrameMs = (avgFps and avgFps > 0) and _prof.Round3(1000.0 / avgFps) or nil
    if frameMs == nil and kslFrameMs ~= nil then
        frameMs = kslFrameMs
    end

    local sample = {
        source = source,
        stat_subsystem_found = Core.IsValidObj(sub),
        stat_fn_name = (type(eng.stat_fn_name) == "string") and eng.stat_fn_name or nil,
        perf_widget_found = Core.IsValidObj(eng.perf_widget),
        client_fps = clientFps and _prof.Round3(clientFps) or nil,
        server_fps = serverFps and _prof.Round3(serverFps) or nil,
        ksl_avg_fps = avgFps,
        ksl_low_fps = lowFps,
        ksl_min_fps = minFps,
        ksl_sample_count = #eng.fps_samples,
        frame_ms = frameMs and _prof.Round3(frameMs) or nil,
        game_thread_ms = gtMs and _prof.Round3(gtMs) or nil,
        render_thread_ms = rtMs and _prof.Round3(rtMs) or nil,
        rhi_thread_ms = rhiMs and _prof.Round3(rhiMs) or nil,
        gpu_ms = gpuMs and _prof.Round3(gpuMs) or nil,
    }
    eng.last_sample = sample
    return sample
end

function _prof.CollectAggregatedSnapshot(forceEngineResolve)
    local now = os.clock()
    if _profEnabled then
        _prof.PublishLocal(now, true)
    end

    local engStats = _prof.SampleEngineStats(forceEngineResolve == true)
    RC_SyncRegistry(false)

    local seen = {}
    local candidates = {}
    for _, m in ipairs(_rc.reg_mods) do
        if not seen[m] then
            seen[m] = true
            candidates[#candidates + 1] = m
        end
    end
    for _, m in ipairs(HB_SplitCsv(HB_GetVar(_prof.KEY_MODS))) do
        if not seen[m] then
            seen[m] = true
            candidates[#candidates + 1] = m
        end
    end
    table.sort(candidates)

    local curResetSeq = tonumber(HB_GetVar(_prof.KEY_RESET_SEQ)) or _prof.local_reset_seq or 0
    local modsRanked = {}
    local missingVms = {}

    local totalCallsPerSec = 0.0
    local totalMsPerSec = 0.0
    local totalLuaKb = 0.0
    local totalLoops = 0
    local activeLoops = 0
    local worstSpikeMs = 0.0
    local worstSpikeMod = ""
    local worstSpikeLoop = ""

    for _, modName in ipairs(candidates) do
        local raw = HB_GetVar(_prof.PREFIX_MOD .. modName)
        local decoded = nil
        if type(raw) == "string" and #raw > 0 then
            local okD, dec = pcall(json.decode, raw)
            if okD and type(dec) == "table" then
                decoded = dec
            end
        end

        if decoded and (curResetSeq <= 0 or not _profEnabled or (tonumber(decoded.reset_seq) or 0) == curResetSeq) then
            local age = math.max(0.0, now - (tonumber(decoded.updated_clock) or now))
            decoded.stale_sec = _prof.Round3(age)
            modsRanked[#modsRanked + 1] = decoded

            totalCallsPerSec = totalCallsPerSec + (tonumber(decoded.calls_per_sec) or 0)
            totalMsPerSec = totalMsPerSec + (tonumber(decoded.total_ms_per_sec) or 0)
            totalLuaKb = totalLuaKb + (tonumber(decoded.lua_kb) or 0)
            totalLoops = totalLoops + (tonumber(decoded.total_loops) or 0)
            activeLoops = activeLoops + (tonumber(decoded.active_loops) or 0)

            local sp = tonumber(decoded.max_spike_ms) or 0
            if sp > worstSpikeMs then
                worstSpikeMs = sp
                worstSpikeMod = modName
                if type(decoded.loops) == "table" then
                    local bestL = nil
                    for _, lp in ipairs(decoded.loops) do
                        if (tonumber(lp.max_spike_ms) or 0) >= sp then
                            bestL = lp.tag
                            break
                        end
                    end
                    worstSpikeLoop = bestL or ""
                end
            end
        else
            missingVms[#missingVms + 1] = modName
        end
    end

    table.sort(modsRanked, function(a, b)
        local ta = tonumber(a.total_ms_per_sec) or 0
        local tb = tonumber(b.total_ms_per_sec) or 0
        if ta ~= tb then return ta > tb end
        return (tonumber(a.max_spike_ms) or 0) > (tonumber(b.max_spike_ms) or 0)
    end)

    local refFps = engStats.client_fps or engStats.ksl_avg_fps
    local luaMsPerFrame = (refFps and refFps > 0) and _prof.Round3(totalMsPerSec / refFps) or nil
    local luaPctRt = _prof.Round3(totalMsPerSec / 10.0)
    local luaPctGt = nil
    if engStats.game_thread_ms and engStats.game_thread_ms > 0 and luaMsPerFrame ~= nil then
        luaPctGt = _prof.Round3((luaMsPerFrame / engStats.game_thread_ms) * 100.0)
    end

    return {
        profiler_enabled = _profEnabled,
        window_sec = _prof.window_sec,
        reset_seq = curResetSeq,
        summary = {
            profiled_vms = #modsRanked,
            total_mods_registered = #candidates,
            missing_vms = missingVms,
            total_loops = totalLoops,
            active_loops = activeLoops,
            total_calls_per_sec = _prof.Round3(totalCallsPerSec),
            total_lua_ms_per_sec = _prof.Round3(totalMsPerSec),
            lua_ms_per_frame = luaMsPerFrame,
            lua_pct_of_realtime = luaPctRt,
            lua_pct_of_gamethread = luaPctGt,
            worst_spike_ms = _prof.Round3(worstSpikeMs),
            worst_spike_mod = worstSpikeMod,
            worst_spike_loop = worstSpikeLoop,
            total_lua_kb = _prof.Round3(totalLuaKb),
            total_lua_mb = _prof.Round3(totalLuaKb / 1024.0),
        },
        engine_stats = engStats,
        mods_ranked = modsRanked,
    }
end

function _prof.FmtOpt(val, fmt)
    if type(val) ~= "number" then return "n/a" end
    return string.format(fmt or "%.2f", val)
end

function _prof.WriteCoreInspect(modeArg)
    local inspectDir = Core.ResolveInspectDir()
    Core.EnsureDir(inspectDir)
    local mode = Core.Trim(tostring(modeArg or ""))
    local engineCtx = RC_CollectSharedEngineContext()
    local profSnap = _prof.CollectAggregatedSnapshot(true)

    local filename = RC_BuildInspectFilename("core")
    local payload = {
        inspect_type = "core",
        mode = mode,
        engine_context = engineCtx,
        profiler = profSnap,
        blackbox = Core.GetBlackboxEvents("RebornCore"),
    }

    local outPath = inspectDir .. filename
    local okW, errW = Core.WriteJsonFile(outPath, Core.SanitizeForJson(payload, 0))
    if okW then
        local sum = profSnap.summary or {}
        local hint = string.format(" (prof=%s, %d/%d VMs, %.2f ms/s)",
            tostring(profSnap.profiler_enabled),
            tonumber(sum.profiled_vms) or 0,
            tonumber(sum.total_mods_registered) or 0,
            tonumber(sum.total_lua_ms_per_sec) or 0)
        Core.ChatLocal("Reborn", "Inspect saved -> _inspect/" .. filename .. hint, { always_show = true })
        RC_Log("Inspect written: " .. outPath .. hint)
        return true
    end
    Core.ChatLocal("Reborn", "Inspect write failed: " .. tostring(errW), { always_show = true })
    RC_Log("ERROR writing inspect file " .. outPath .. ": " .. tostring(errW))
    return false
end

function _prof.HandleCommand(args)
    local sub = Core.Trim(tostring((args and args[1]) or "status")):lower()
    if sub == "on" or sub == "start" or sub == "enable" then
        local nextReset = (tonumber(HB_GetVar(_prof.KEY_RESET_SEQ)) or 0) + 1
        HB_SetVar(_prof.KEY_RESET_SEQ, nextReset)
        local cfg = Core.GetRebornConfig()
        cfg.profiler_enabled = true
        _rcConfig = cfg
        PublishRebornConfigToShared(cfg)
        _prof.ApplyStateFromConfig(cfg, false)
        Core.RecordEvent("RebornCore", "Profiler enabled", { window_sec = _prof.window_sec, reset_seq = nextReset })
        Core.ChatLocal("Profiler", string.format(
            "Micro-profiler ON (window=%.1fs). Wait ~5s then run /prof status or /inspect core.",
            _prof.window_sec), { always_show = true })
        return
    elseif sub == "off" or sub == "stop" or sub == "disable" then
        local cfg = Core.GetRebornConfig()
        cfg.profiler_enabled = false
        _rcConfig = cfg
        PublishRebornConfigToShared(cfg)
        _prof.ApplyStateFromConfig(cfg, false)
        Core.RecordEvent("RebornCore", "Profiler disabled")
        Core.ChatLocal("Profiler", "Micro-profiler OFF (0.000ms fast-path restored).", { always_show = true })
        return
    elseif sub == "reset" or sub == "clear" then
        local nextReset = (tonumber(HB_GetVar(_prof.KEY_RESET_SEQ)) or 0) + 1
        HB_SetVar(_prof.KEY_RESET_SEQ, nextReset)
        local cfg = Core.GetRebornConfig()
        PublishRebornConfigToShared(cfg)
        _prof.ResetLocal(nextReset)
        Core.RecordEvent("RebornCore", "Profiler counters reset", { reset_seq = nextReset })
        Core.ChatLocal("Profiler", "Micro-profiler counters reset across all VMs.", { always_show = true })
        return
    elseif sub == "status" or sub == "show" or sub == "report" then
        local snap = _prof.CollectAggregatedSnapshot(true)
        local eng = snap.engine_stats or {}
        local sum = snap.summary or {}
        if not snap.profiler_enabled then
            Core.ChatLocal("Profiler", string.format(
                "OFF (0.000ms fast-path) | FPS=%s (low %s) | Frame=%sms | GT=%sms | Run /prof on to measure.",
                _prof.FmtOpt(eng.client_fps, "%.1f"),
                _prof.FmtOpt(eng.ksl_low_fps, "%.1f"),
                _prof.FmtOpt(eng.frame_ms, "%.2f"),
                _prof.FmtOpt(eng.game_thread_ms, "%.2f")), { always_show = true })
            return
        end

        local gtPctStr = sum.lua_pct_of_gamethread and string.format(", %.1f%% GT", sum.lua_pct_of_gamethread) or ""
        local lines = {
            string.format("Engine (%s): FPS=%s (low %s) | Frame=%sms | GT=%sms | RT=%sms | RHI=%sms | GPU=%sms",
                tostring(eng.source or "n/a"),
                _prof.FmtOpt(eng.client_fps, "%.1f"),
                _prof.FmtOpt(eng.ksl_low_fps, "%.1f"),
                _prof.FmtOpt(eng.frame_ms, "%.2f"),
                _prof.FmtOpt(eng.game_thread_ms, "%.2f"),
                _prof.FmtOpt(eng.render_thread_ms, "%.2f"),
                _prof.FmtOpt(eng.rhi_thread_ms, "%.2f"),
                _prof.FmtOpt(eng.gpu_ms, "%.2f")),
            string.format("Lua Total (%d/%d VMs, %d/%d loops): %.2f ms/s (%.2f%% RT%s) | Peak=%.2fms (%s) | RAM=%.2f MB",
                tonumber(sum.profiled_vms) or 0,
                tonumber(sum.total_mods_registered) or 0,
                tonumber(sum.active_loops) or 0,
                tonumber(sum.total_loops) or 0,
                tonumber(sum.total_lua_ms_per_sec) or 0,
                tonumber(sum.lua_pct_of_realtime) or 0,
                gtPctStr,
                tonumber(sum.worst_spike_ms) or 0,
                #(sum.worst_spike_mod or "") > 0 and sum.worst_spike_mod or "-",
                tonumber(sum.total_lua_mb) or 0),
        }

        local ranked = snap.mods_ranked or {}
        local showN = math.min(6, #ranked)
        for i = 1, showN do
            local m = ranked[i]
            lines[#lines + 1] = string.format("#%d %s: %.2f ms/s | avg %.2fms | spike %.2fms | %.1f/s | %.0f KB",
                i,
                tostring(m.mod or "?"),
                tonumber(m.total_ms_per_sec) or 0,
                tonumber(m.avg_ms) or 0,
                tonumber(m.max_spike_ms) or 0,
                tonumber(m.calls_per_sec) or 0,
                tonumber(m.lua_kb) or 0)
        end
        lines[#lines + 1] = "Full breakdown -> /inspect core"
        Core.ChatLocal("Profiler", table.concat(lines, "\n"), { always_show = true })
        return
    end

    Core.ChatLocal("Profiler", "Usage: /prof [on|off|reset|status]", { always_show = true })
end

local function RC_StartInspect(targetModOrAll, modeArg)
    RC_SyncRegistry(true)
    local rawTarget = Core.Trim(tostring(targetModOrAll or ""))
    local mode = Core.Trim(tostring(modeArg or ""))

    if #rawTarget == 0 then
        local avail = {}
        for _, m in ipairs(_rc.reg_mods) do
            if _rc.reg_manifests[m] and _rc.reg_manifests[m].has_inspect then
                avail[#avail + 1] = m
            end
        end
        table.sort(avail)
        local p = Core.GetRebornConfig().command_prefix or "/"
        Core.ChatLocal("Reborn", string.format("Usage: %sinspect <ModName|core|all> [mode] | Available: core%s",
            p, #avail > 0 and (", " .. table.concat(avail, ", ")) or ""), { always_show = true })
        return false
    end

    if rawTarget:lower() == "core" then
        return _prof.WriteCoreInspect(mode)
    end

    local isAll = (rawTarget:lower() == "all" or rawTarget == "*")
    local expected = {}
    local targetKey = "*"
    if isAll then
        for _, m in ipairs(_rc.reg_mods) do
            local mf = _rc.reg_manifests[m]
            if mf and mf.has_inspect then
                expected[#expected + 1] = m
            end
        end
        table.sort(expected)
    else
        local resolved = RC_ResolveModNameCI(rawTarget)
        if not resolved then
            local avail = {}
            for _, m in ipairs(_rc.reg_mods) do
                if _rc.reg_manifests[m] and _rc.reg_manifests[m].has_inspect then
                    avail[#avail + 1] = m
                end
            end
            table.sort(avail)
            Core.ChatLocal("Reborn", string.format("Unknown mod '%s'. Inspectable: %s",
                rawTarget, #avail > 0 and table.concat(avail, ", ") or "none"), { always_show = true })
            return false
        end
        targetKey = resolved
        expected[1] = resolved
    end

    if #expected == 0 then
        Core.ChatLocal("Reborn", "No mods with inspect handlers are registered.", { always_show = true })
        return false
    end

    local nextSeq = (tonumber(HB_GetVar(RC_KEY_INSPECT_SEQ)) or 0) + 1
    _rc.last_inspect_seq = nextSeq

    local pending = {
        seq = nextSeq,
        target = targetKey,
        mode = mode,
        expected = expected,
        results = {},
        started_at = os.clock(),
    }

    local hasRemote = false
    for _, m in ipairs(expected) do
        if _rc.local_mods[m] then
            pending.results[m] = RC_RunLocalModInspect(m, mode)
        else
            hasRemote = true
        end
    end

    if hasRemote and _G and _G.ModRef then
        local okEnc, reqJson = pcall(json.encode, {
            seq = nextSeq,
            target = targetKey,
            mode = mode,
        }, false)
        if okEnc and type(reqJson) == "string" then
            HB_SetVar(RC_KEY_INSPECT_REQ, reqJson)
            HB_SetVar(RC_KEY_INSPECT_SEQ, nextSeq)
            RC_BumpEpoch()
        end
        _rc.pending_inspect = pending
    else
        RC_FinalizeInspect(pending)
    end
    return true
end

local function RC_HandleHelp(args)
    RC_SyncRegistry(true)
    local cfg = Core.GetRebornConfig()
    local p = cfg.command_prefix or "/"
    local showDebug = (cfg.debug_commands == true)
    local query = Core.Trim(tostring((args and args[1]) or ""))

    if #query > 0 then
        local targetMod = RC_ResolveModNameCI(query)
        -- Also allow `/help music` or `/help ui` by matching a command name
        if not targetMod then
            local route = _rc.cmd_routes[query:gsub("^[/!]+", ""):lower()]
            if route then targetMod = route.mod end
        end
        if not targetMod then
            Core.ChatLocal("Reborn", "No registered mod or command named '" .. query .. "'. Try " .. p .. "mods", { always_show = true })
            return
        end
        local mf = _rc.reg_manifests[targetMod]
        local lines = { string.format("=== %s Help ===", targetMod) }
        local cmdNames = {}
        if mf and type(mf.commands) == "table" then
            for cn, meta in pairs(mf.commands) do
                if showDebug or not meta.debugOnly then
                    cmdNames[#cmdNames + 1] = cn
                end
            end
        end
        table.sort(cmdNames)
        for _, cn in ipairs(cmdNames) do
            local meta = mf.commands[cn]
            local usage = (type(meta.usage) == "string" and #meta.usage > 0) and meta.usage or (p .. cn)
            local alStr = ""
            if type(meta.aliases) == "table" and #meta.aliases > 0 then
                local alFmt = {}
                for _, al in ipairs(meta.aliases) do alFmt[#alFmt + 1] = p .. al end
                alStr = " (aliases: " .. table.concat(alFmt, ", ") .. ")"
            end
            local desc = (type(meta.description) == "string" and #meta.description > 0) and (" — " .. meta.description) or ""
            lines[#lines + 1] = usage .. alStr .. desc
        end
        local caps = {}
        if mf and mf.has_reload then caps[#caps + 1] = p .. "reload " .. targetMod end
        if mf and mf.has_inspect then caps[#caps + 1] = p .. "inspect " .. targetMod end
        if #caps > 0 then
            lines[#lines + 1] = "Built-in: " .. table.concat(caps, " | ")
        end
        Core.ChatLocal("Reborn", table.concat(lines, "\n"), { always_show = true })
        return
    end

    local hk = tostring(cfg.universal_reload_hotkey or "F9")
    local hkStr = (#Core.Trim(hk) > 0) and (" (" .. hk .. ")") or ""
    local lines = {
        string.format("Core: %shelp [Mod], %smods, %sprof [on|off|reset|status], %sreload [Mod|all]%s, %sinspect <Mod|core|all> [mode]", p, p, p, p, hkStr, p),
    }

    local modList = {}
    for _, m in ipairs(_rc.reg_mods) do modList[#modList + 1] = m end
    table.sort(modList)

    local modCmdParts = {}
    for _, m in ipairs(modList) do
        local mf = _rc.reg_manifests[m]
        if mf and type(mf.commands) == "table" then
            local cList = {}
            for cn, meta in pairs(mf.commands) do
                if showDebug or not meta.debugOnly then
                    cList[#cList + 1] = p .. cn
                end
            end
            table.sort(cList)
            if #cList > 0 then
                modCmdParts[#modCmdParts + 1] = m .. ": " .. table.concat(cList, ", ")
            end
        end
    end
    if #modCmdParts > 0 then
        lines[#lines + 1] = "Mods: " .. table.concat(modCmdParts, " | ")
    end
    Core.ChatLocal("Reborn", table.concat(lines, "\n"), { always_show = true })
end

local function RC_HandleMods()
    RC_SyncRegistry(true)
    local regList = {}
    for _, m in ipairs(_rc.reg_mods) do regList[#regList + 1] = m end
    table.sort(regList)
    local activeTxt = Core.ReadActiveModsFromTxt(Core.ResolveModsRoot())
    local msg = string.format("Reborn Core Mods (%d): %s", #regList, #regList > 0 and table.concat(regList, ", ") or "none")
    if #activeTxt > 0 and #activeTxt ~= #regList then
        msg = msg .. string.format(" | mods.txt active (%d): %s", #activeTxt, table.concat(activeTxt, ", "))
    end
    Core.ChatLocal("Reborn", msg, { always_show = true })
end

local function RC_DispatchChatLine(entry)
    if type(entry) ~= "table" then return end
    if entry.is_local ~= true then return end

    local addrKey = tostring(entry.addr or "")
    if #addrKey > 0 and _rc.seen_chat_addrs[addrKey] then return end
    local msg = Core.Trim(tostring(entry.msg or ""))
    if #msg == 0 then return end
    if #addrKey > 0 then _rc.seen_chat_addrs[addrKey] = true end

    local cfg = Core.GetRebornConfig()
    local prefix = cfg.command_prefix or "/"
    local matchedPrefix = nil
    if msg:sub(1, #prefix) == prefix then
        matchedPrefix = prefix
    elseif cfg.allow_legacy_bang_prefix == true and prefix ~= "!" and msg:sub(1, 1) == "!" then
        matchedPrefix = "!"
    end
    if not matchedPrefix then return end

    local body = Core.Trim(msg:sub(#matchedPrefix + 1))
    if #body == 0 then return end

    local tokens = Core.SplitArgs(body)
    if #tokens == 0 then return end
    local cmdName = tokens[1]:lower()
    local args = {}
    for i = 2, #tokens do args[#args + 1] = tokens[i] end
    local rawArgs = Core.Trim(body:sub(#tokens[1] + 1))

    -- Built-in Reborn Core commands (strictly on primary prefix so legacy `!help`/`!mods`/`!reload` stay on HostBus!)
    if matchedPrefix == prefix then
        if cmdName == "help" then
            RC_HandleHelp(args)
            return
        elseif cmdName == "mods" then
            RC_HandleMods()
            return
        elseif cmdName == "prof" then
            _prof.HandleCommand(args)
            return
        elseif cmdName == "reload" then
            RC_StartReload(args[1] or "all", "command")
            return
        elseif cmdName == "inspect" then
            RC_StartInspect(args[1] or "", table.concat(args, " ", 2))
            return
        end
    end

    -- Registered mod slash commands
    RC_SyncRegistry(false)
    local route = _rc.cmd_routes[cmdName]
    if not route then return end
    if route.debugOnly and cfg.debug_commands ~= true then
        Core.ChatLocal("Reborn", "Command '" .. prefix .. cmdName .. "' requires debug_commands=true in shared/reborn_core.json.", { always_show = true })
        return
    end

    local senderInfo = { name = tostring(entry.sender or ""), is_local = true }
    if _rc.local_mods[route.mod] then
        RC_ExecuteLocalCommand(route.mod, route.name, args, rawArgs, senderInfo)
    else
        RC_EnqueueRemoteCommand(route.mod, route.name, args, rawArgs, senderInfo)
    end
end

local function RC_PollPendingCoordinatorOps()
    local now = os.clock()

    if _rc.pending_reload then
        local p = _rc.pending_reload
        local allDone = true
        for _, m in ipairs(p.expected) do
            if not p.results[m] then
                local ack = tonumber(HB_GetVar(RC_PREFIX_REL_ACK .. m)) or 0
                if ack >= p.seq then
                    local raw = HB_GetVar(RC_PREFIX_REL_RES .. m)
                    local okD, dec = pcall(json.decode, raw or "")
                    p.results[m] = (okD and type(dec) == "table") and dec or { ok = true, status = "ok" }
                else
                    allDone = false
                end
            end
        end
        if allDone or (now - p.started_at) >= 0.85 then
            _rc.pending_reload = nil
            RC_FinalizeReload(p)
        end
    end

    if _rc.pending_inspect then
        local p = _rc.pending_inspect
        local allDone = true
        for _, m in ipairs(p.expected) do
            if not p.results[m] then
                local ack = tonumber(HB_GetVar(RC_PREFIX_INS_ACK .. m)) or 0
                if ack >= p.seq then
                    local raw = HB_GetVar(RC_PREFIX_INS_DATA .. m)
                    local okD, dec = pcall(json.decode, raw or "")
                    if okD and type(dec) == "table" then
                        p.results[m] = dec
                    else
                        p.results[m] = { mod = m, mode = p.mode, snapshot = nil, blackbox = {}, error = "failed to decode IPC inspect payload" }
                    end
                else
                    allDone = false
                end
            end
        end
        if allDone or (now - p.started_at) >= 2.5 then
            _rc.pending_inspect = nil
            RC_FinalizeInspect(p)
        end
    end
end

local function RC_DispatchLocalWorldTransition(info)
    -- Clear shared ChatUI widget refs so stale UObjects aren't retained across worlds
    _chatUICache.rootAddr = ""
    _chatUICache.root = nil
    _chatUICache.mainMenuChat = nil
    _chatUICache.inGameChat = nil
    _rc.seen_chat_addrs = {}

    for modName, entry in pairs(_rc.local_mods) do
        if type(entry.world_transitions) == "table" then
            for i = 1, #entry.world_transitions do
                local ok, err = pcall(entry.world_transitions[i], info)
                if not ok then
                    Core.RecordEvent(modName, "OnWorldTransition ERROR: " .. tostring(err))
                    RC_Log("ERROR in OnWorldTransition (" .. modName .. "): " .. tostring(err))
                end
            end
        end
    end

    -- Staggered full Lua GC behind the loading screen across all VMs (prevents simultaneous pauses)
    local gcDelay = math.max(60, ((_rc.vm_idx or 1) % 16) * 60)
    Core.DelayGameThread(gcDelay, function()
        pcall(collectgarbage, "collect")
    end)
end

local function RC_PollWorldTransitionCoordinator(nowClock)
    local now = nowClock or os.clock()
    if (now - _rc.last_wt_check) < 0.50 then return end
    _rc.last_wt_check = now

    local eng = GetRebornEngine()
    local gs = eng:GetGameState(false)
    local world = eng:GetWorld(false)
    local gsAddr = Core.GetAddress(gs)
    local worldAddr = Core.GetAddress(world)
    local inMatch = Core.IsValidObj(gs)
    local newCtx = inMatch and "match" or "menu"

    if not _rc.wt_initialized then
        _rc.wt_initialized = true
        _rc.last_wt_gs_addr = gsAddr
        _rc.last_wt_world_addr = worldAddr
        _rc.last_wt_in_match = inMatch
        _rc.last_wt_ctx = newCtx
        return
    end

    if gsAddr == _rc.last_wt_gs_addr and worldAddr == _rc.last_wt_world_addr and inMatch == _rc.last_wt_in_match then
        return
    end

    local prevCtx = _rc.last_wt_ctx or "menu"
    _rc.last_wt_gs_addr = gsAddr
    _rc.last_wt_world_addr = worldAddr
    _rc.last_wt_in_match = inMatch
    _rc.last_wt_ctx = newCtx

    local nextSeq = (tonumber(HB_GetVar(RC_KEY_WORLD_SEQ)) or _rc.last_world_seq or 0) + 1
    _rc.last_world_seq = nextSeq

    local info = {
        seq = nextSeq,
        prev_ctx = prevCtx,
        new_ctx = newCtx,
        in_match = inMatch,
        map_path = eng:GetCurrentMapPath() or "",
        gs_addr = gsAddr,
        world_addr = worldAddr,
    }

    if _G ~= nil and _G.ModRef ~= nil then
        local okEnc, encoded = pcall(json.encode, info, false)
        if okEnc and type(encoded) == "string" then
            HB_SetVar(RC_KEY_WORLD_INFO, encoded)
        end
        HB_SetVar(RC_KEY_WORLD_SEQ, nextSeq)
        RC_BumpEpoch()
    end

    RC_DispatchLocalWorldTransition(info)
end

local function RC_PollWorkerQueues()
    if _G == nil or _G.ModRef == nil then return end
    local ep = tonumber(HB_GetVar(RC_KEY_EPOCH)) or 0
    if ep == _rc.last_epoch then return end
    _rc.last_epoch = ep

    SyncRebornConfigFromShared()

    -- 1) Incoming slash commands routed to any command-bearing mod in this VM
    for modName, entry in pairs(_rc.local_mods) do
        if entry.has_commands == true then
            local curSeq = tonumber(HB_GetVar(entry.cmd_seq_key)) or 0
            local lastSeq = _rc.local_cmd_seq[modName] or 0
            if curSeq > lastSeq then
                _rc.local_cmd_seq[modName] = curSeq
                for s = lastSeq + 1, curSeq do
                    local itemKey = RC_PREFIX_CMD_ITEM .. modName .. "_" .. tostring(s)
                    local raw = HB_GetVar(itemKey)
                    HB_SetVar(itemKey, "")
                    if type(raw) == "string" and #raw > 0 then
                        local okD, env = pcall(json.decode, raw)
                        if okD and type(env) == "table" and type(env.cmd) == "string" then
                            RC_ExecuteLocalCommand(modName, env.cmd, env.args or {}, env.raw_args or "", env.sender or {})
                        end
                    end
                end
            end
        end
    end

    -- 2) Universal / targeted reload request
    local relSeq = tonumber(HB_GetVar(RC_KEY_RELOAD_SEQ)) or 0
    if relSeq > _rc.last_reload_seq then
        _rc.last_reload_seq = relSeq
        local raw = HB_GetVar(RC_KEY_RELOAD_REQ)
        local okD, req = pcall(json.decode, raw or "")
        if okD and type(req) == "table" then
            for modName, _ in pairs(_rc.local_mods) do
                if req.target == "*" or req.target == modName then
                    local res = RC_RunLocalModReload(modName, req.reason or "reload")
                    local okE, enc = pcall(json.encode, res, false)
                    if okE and type(enc) == "string" then
                        HB_SetVar(RC_PREFIX_REL_RES .. modName, enc)
                    end
                    HB_SetVar(RC_PREFIX_REL_ACK .. modName, relSeq)
                end
            end
        end
    end

    -- 3) Universal / targeted inspect request
    local insSeq = tonumber(HB_GetVar(RC_KEY_INSPECT_SEQ)) or 0
    if insSeq > _rc.last_inspect_seq then
        _rc.last_inspect_seq = insSeq
        local raw = HB_GetVar(RC_KEY_INSPECT_REQ)
        local okD, req = pcall(json.decode, raw or "")
        if okD and type(req) == "table" then
            for modName, _ in pairs(_rc.local_mods) do
                if req.target == "*" or req.target == modName then
                    local data = RC_RunLocalModInspect(modName, req.mode or "")
                    local okE, enc = pcall(json.encode, data, false)
                    if okE and type(enc) == "string" then
                        HB_SetVar(RC_PREFIX_INS_DATA .. modName, enc)
                    else
                        local fallback = json.encode({
                            mod = modName,
                            mode = req.mode or "",
                            snapshot = nil,
                            blackbox = Core.GetBlackboxEvents(modName),
                            error = "JSON encode error: " .. tostring(enc),
                        }, false)
                        HB_SetVar(RC_PREFIX_INS_DATA .. modName, fallback)
                    end
                    HB_SetVar(RC_PREFIX_INS_ACK .. modName, insSeq)
                end
            end
        end
    end

    -- 4) World/Lobby transition notification
    local wSeq = tonumber(HB_GetVar(RC_KEY_WORLD_SEQ)) or 0
    if wSeq > _rc.last_world_seq then
        _rc.last_world_seq = wSeq
        local raw = HB_GetVar(RC_KEY_WORLD_INFO)
        local okD, info = pcall(json.decode, raw or "")
        if not okD or type(info) ~= "table" then
            info = { seq = wSeq, prev_ctx = "unknown", new_ctx = "unknown", in_match = false, map_path = "", gs_addr = 0, world_addr = 0 }
        end
        RC_DispatchLocalWorldTransition(info)
    end
end

local function RC_BindUniversalReloadHotkey()
    local cfg = Core.GetRebornConfig()
    local hk = Core.Trim(tostring(cfg.universal_reload_hotkey or "F9"))
    if #hk == 0 then return end
    local kc = Core.ResolveKeyEnum(hk)
    if not kc then
        RC_Log("WARNING: Unknown universal_reload_hotkey '" .. hk .. "' in shared/reborn_core.json.")
        return
    end
    local isFnKey = Core.IsFunctionKeyName(hk)
    local okBind = pcall(function()
        RegisterKeyBind(kc, function()
            ExecuteInGameThread(function()
                -- Re-check active config in case universal_reload_hotkey was cleared on reload
                local curCfg = Core.GetRebornConfig()
                local curHk = Core.Trim(tostring(curCfg.universal_reload_hotkey or ""))
                if #curHk == 0 or curHk:upper() ~= hk:upper() then return end

                local now = os.clock()
                if (now - _rc.last_hotkey_clock) < 0.80 then return end
                if not isFnKey and Core.IsChatInputFocused() then return end
                _rc.last_hotkey_clock = now
                RC_StartReload("all", "hotkey:" .. hk)
            end)
        end)
    end)
    if okBind then
        _rc.hotkey_bound = hk
    end
end

local function RC_EnsureInitialized(modName)
    if _rc.initialized then return end
    _rc.initialized = true
    _rc.owner_mod = modName
    _rc.last_reload_seq = tonumber(HB_GetVar(RC_KEY_RELOAD_SEQ)) or 0
    _rc.last_inspect_seq = tonumber(HB_GetVar(RC_KEY_INSPECT_SEQ)) or 0
    _rc.last_world_seq = tonumber(HB_GetVar(RC_KEY_WORLD_SEQ)) or 0
    _rc.vm_idx = (tonumber(HB_GetVar(RC_KEY_VM_IDX)) or 0) + 1
    HB_SetVar(RC_KEY_VM_IDX, _rc.vm_idx)

    -- Synchronously elect the FIRST registering mod VM as the single Reborn Coordinator.
    -- Because UE4SS loads mods sequentially on the GameThread, this is 100% race-free.
    local existingCoord = HB_GetVar(RC_KEY_COORD)
    if _G == nil or _G.ModRef == nil or type(existingCoord) ~= "string" or #existingCoord == 0 then
        _rc.is_coordinator = true
        HB_SetVar(RC_KEY_COORD, modName)

        Core.ReloadRebornConfig(RC_Log)
        RC_BindUniversalReloadHotkey()

        -- Claim ChatBus publisher only if HostAdmin (or another primary) hasn't already claimed it
        local existingCbOwner = HB_GetVar(CB_KEY_OWNER)
        local claimPrimary = (type(existingCbOwner) ~= "string" or #existingCbOwner == 0)
        _rc.chat_bus = Core.CreateChatBusSubscriber({
            mod_name = "RebornCore:" .. modName,
            engine = GetRebornEngine(),
            is_primary = claimPrimary,
            can_takeover_stale = true,
            resolve_vm = function()
                if Core.IsValidObj(_chatUICache.chatVM) then return _chatUICache.chatVM end
                local ui = Core.GetLiveChatUI(false)
                if Core.IsValidObj(ui.chatVM) then return ui.chatVM end
                return GetRebornEngine():GetTextChatVM(false)
            end,
        })

        local cfg = Core.GetRebornConfig()
        RC_Log(string.format("Coordinator active on '%s' (prefix='%s', reload_hotkey='%s', chat_feedback=%s, chatBusPrimary=%s).",
            modName,
            tostring(cfg.command_prefix or "/"),
            tostring(#_rc.hotkey_bound > 0 and _rc.hotkey_bound or "off"),
            tostring(cfg.local_chat_feedback ~= false),
            tostring(claimPrimary)))
    else
        _rc.is_coordinator = false
        SyncRebornConfigFromShared()
        if _rcConfig == nil then
            Core.GetRebornConfig()
        end
    end

    if not _rc.loop_started then
        _rc.loop_started = true
        if _rc.is_coordinator then
            Core.LoopGameThread(150, function()
                if not _rc.processing_chat then
                    _rc.processing_chat = true
                    pcall(_rc.chat_bus.Poll, RC_DispatchChatLine)
                    _rc.processing_chat = false
                end
                pcall(RC_PollPendingCoordinatorOps)
                pcall(RC_PollWorldTransitionCoordinator)
                return false
            end, { tag = "Core:Coordinator" })
        else
            -- Defer worker loop start 1 tick so all top-level RegisterCommand calls run first.
            -- Passive mods without slash commands use 350ms cadence; all workers use 1-integer SG2_RC_EPOCH check.
            Core.DelayGameThread(1, function()
                local hasAnyCommands = false
                for _, entry in pairs(_rc.local_mods) do
                    if entry.has_commands == true then
                        hasAnyCommands = true
                        break
                    end
                end
                local workerMs = hasAnyCommands and 200 or 350
                _rc.worker_interval_ms = workerMs
                Core.LoopGameThread(workerMs, function()
                    pcall(RC_PollWorkerQueues)
                    return false
                end, { tag = "Core:Worker" })
            end)
        end
    end
end

--- Registers a slash command for `modName` on the central Reborn Core command router.
--- `options`: `{ aliases = {...}, usage = "/cmd ...", description = "...", debugOnly = false }`
--- `handler(args, ctx)` runs on the GameThread; `ctx` provides `{ mod, command, raw_command, raw_args, sender, reply }`.
function Core.RegisterCommand(modName, commandName, handler, options)
    assert(type(modName) == "string" and #modName > 0, "Core.RegisterCommand requires modName")
    assert(type(commandName) == "string" and #commandName > 0, "Core.RegisterCommand requires commandName")
    assert(type(handler) == "function", "Core.RegisterCommand requires handler function")

    options = options or {}
    local canonical = Core.Trim(commandName):gsub("^[/!]+", ""):lower()
    if #canonical == 0 then return false end

    RC_EnsureInitialized(modName)
    local entry = RC_EnsureLocalMod(modName)

    local cleanAliases = {}
    if type(options.aliases) == "table" then
        for _, al in ipairs(options.aliases) do
            local k = Core.Trim(tostring(al or "")):gsub("^[/!]+", ""):lower()
            if #k > 0 and k ~= canonical then
                cleanAliases[#cleanAliases + 1] = k
                entry.alias_map[k] = canonical
            end
        end
    end

    entry.has_commands = true
    entry.commands[canonical] = {
        handler = handler,
        aliases = cleanAliases,
        usage = tostring(options.usage or ""),
        description = tostring(options.description or ""),
        debugOnly = (options.debugOnly == true),
    }

    RC_PublishManifest(modName)
    if _rc.is_coordinator then RC_SyncRegistry(true) end
    return true
end

--- Registers a live config/state reload handler for `modName` (triggered by `/reload`, `/reload <Mod>`, and `F12`).
--- `reloadFn(reason)` may optionally return a concise status string.
function Core.RegisterReload(modName, reloadFn)
    assert(type(modName) == "string" and #modName > 0, "Core.RegisterReload requires modName")
    assert(type(reloadFn) == "function", "Core.RegisterReload requires reloadFn function")

    RC_EnsureInitialized(modName)
    local entry = RC_EnsureLocalMod(modName)
    entry.reload = reloadFn
    RC_PublishManifest(modName)
    if _rc.is_coordinator then RC_SyncRegistry(true) end
    return true
end

--- Registers an inspect snapshot callback for `modName` (triggered by `/inspect <Mod> [mode]` and `/inspect all`).
--- `inspectFn(modeArg)` must return a plain Lua table describing live state/config/pointers.
function Core.RegisterInspect(modName, inspectFn)
    assert(type(modName) == "string" and #modName > 0, "Core.RegisterInspect requires modName")
    assert(type(inspectFn) == "function", "Core.RegisterInspect requires inspectFn function")

    RC_EnsureInitialized(modName)
    local entry = RC_EnsureLocalMod(modName)
    entry.inspect = inspectFn
    RC_PublishManifest(modName)
    if _rc.is_coordinator then RC_SyncRegistry(true) end
    return true
end

--- Registers a centralized world/lobby transition callback `fn(info)` for `modName`.
--- `info` contains `{ seq, prev_ctx, new_ctx, in_match, map_path, gs_addr, world_addr }`.
function Core.OnWorldTransition(modName, fn)
    assert(type(modName) == "string" and #modName > 0, "Core.OnWorldTransition requires modName")
    assert(type(fn) == "function", "Core.OnWorldTransition requires callback function")

    RC_EnsureInitialized(modName)
    local entry = RC_EnsureLocalMod(modName)
    entry.world_transitions[#entry.world_transitions + 1] = fn
    return true
end

--- Programmatically triggers `/reload [target]` (useful if a mod wants to invoke reload directly).
function Core.TriggerReload(targetModOrAll, reason)
    if _rc.is_coordinator then
        return RC_StartReload(targetModOrAll or "all", reason or "api")
    end
    local target = Core.Trim(tostring(targetModOrAll or "all"))
    if #target > 0 and _rc.local_mods[target] then
        local res = RC_RunLocalModReload(target, reason or "api")
        if res.ok then
            Core.ChatLocal("Reborn", "Reloaded " .. target .. ((res.status and res.status ~= "ok") and (" — " .. res.status) or ""), { always_show = true })
        end
        return res.ok
    end
    return false
end

--- Programmatically triggers `/inspect <target> [mode]`.
function Core.TriggerInspect(targetModOrAll, modeArg)
    if _rc.is_coordinator then
        return RC_StartInspect(targetModOrAll or "all", modeArg or "")
    end
    return false
end

return Core
