-- ============================================================================
-- FastBoot (SplitgateMods)
-- Minimizes Splitgate 2 / Splitgate: Arena Reloaded startup time into Main Menu:
--   1) Patches WBP_S_PreLoginBootFlow_C CDO timers (8s Epilepsy + 3s Logo -> 0.01s)
--   2) Finds the live WBP_S_PreLoginBootFlow_C instance reliably via C++
--      `NamedSlot` (`BootFlowContent` -> Outer -> Outer), immune to Blueprint _C
--      FindAllOf cache misses, and skips Epilepsy + 1047 Logo + Intro Video
--   3) Stops pre-login Bink movies on /Game/Movies/Bink/BinkMediaPlayer
--   4) Auto-bypasses "Press Any Key" / Welcome prompt via C++
--      UPortalWarsUILoginViewModel:Login() when LoginState == Welcome (1)
--   5) Shuts down immediately once WBP_S_MainMenu_C appears (0% CPU in-game!)
--   6) Console helper `fastboot_inspect` for live startup widget diagnostics
-- ============================================================================

local MOD_NAME = "FastBoot"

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
local Core = require("sg2_core")

local function Log(msg)
    print("[" .. MOD_NAME .. "] " .. tostring(msg) .. "\n")
end

local DEFAULT_CONFIG = {
    enabled = true,
    skip_bootflow_screens = true,
    stop_intro_bink_movies = true,
    auto_skip_login_prompt = true,
    max_boot_seconds = 30.0,
    poll_interval_ms = 250,
    debug_logging = false,
}

-- EPortalWarsUILoginState (verified from PortalWarsUI_enums.hpp)
local LOGIN_STATE_NAMES = {
    [0] = "Unknown",
    [1] = "Welcome",
    [2] = "InProgress",
    [3] = "InQueue",
    [4] = "Error",
    [5] = "ServersOffline",
    [6] = "Success",
}

local Config = {}
local BootStartClock = nil
local LoopDone = false
local PatchedBootFlowCDO = false
local BootFlowStateByAddr = {}  -- addr -> { seenAt, step, lastActAt }
local StoppedBinkUrls = {}      -- url -> true
local LastLoginAttemptAt = -10

local function LoadConfig()
    Config = Core.LoadJsonConfig(MOD_DIR .. "config.json", DEFAULT_CONFIG, Log)
end

local function DebugLog(msg)
    if Config.debug_logging then
        Log("[DEBUG] " .. tostring(msg))
    end
end

local function WalkOuter(obj, steps)
    local cur = obj
    for _ = 1, steps do
        if not Core.IsValidObj(cur) then return nil end
        local ok, parent = Core.SafeCall(cur, "GetOuter")
        if not (ok and Core.IsValidObj(parent)) then return nil end
        cur = parent
    end
    return cur
end

local function PatchBootFlowDurations(obj, label)
    if not Core.IsValidObj(obj) then return false end
    local changed = false
    local fields = {
        { name = "EpilepsyScreenDuration",               target = 0.01 },
        { name = "LogoScreenDuration",                   target = 0.01 },
        { name = "LogoMovieStallTimeOutDuration",        target = 0.10 },
        { name = "IntroMovieStallTimeOutDuration",       target = 0.10 },
        { name = "IntroMovieStartedStallTimeOutDuration",target = 0.10 },
    }
    for _, f in ipairs(fields) do
        local cur = Core.SafeGet(obj, f.name)
        if type(cur) == "number" and cur > f.target + 0.005 then
            if Core.SafeSet(obj, f.name, f.target) then
                changed = true
            end
        end
    end
    if changed then
        Log(string.format("Shortened bootflow timers on [%s] %s", tostring(label), Core.GetObjFullName(obj)))
    end
    return changed
end

--- Step 1: O(1) CDO patch for WBP_S_PreLoginBootFlow_C.
local function TryPatchBootFlowCDO()
    if PatchedBootFlowCDO then return true end
    local ok, cdo = pcall(StaticFindObject, "/Game/UI/Bootflow/WBP_S_PreLoginBootFlow.Default__WBP_S_PreLoginBootFlow_C")
    if ok and Core.IsValidObj(cdo) then
        PatchBootFlowDurations(cdo, "CDO")
        PatchedBootFlowCDO = true
        return true
    end
    return false
end

--- Step 2: Stop pre-login Bink logo/intro movies on singleton /Game/Movies/Bink/BinkMediaPlayer.
local function StopBootBinkMovies()
    if Config.stop_intro_bink_movies == false then return 0 end
    local stopped = 0

    local okAsset, mp = pcall(StaticFindObject, "/Game/Movies/Bink/BinkMediaPlayer.BinkMediaPlayer")
    if not (okAsset and Core.IsValidObj(mp)) then return 0 end

    local okUrl, rawUrl = Core.SafeCall(mp, "GetUrl")
    local url = (okUrl and rawUrl) and Core.ToLuaString(rawUrl) or Core.ToLuaString(Core.SafeGet(mp, "URL"))
    local low = url:lower()
    local isBootMovie = low:find("1047mainlogo", 1, true)
        or low:find("intro", 1, true)
        or low:find("bootflow", 1, true)
        or (low:find("logo", 1, true) and not low:find("title", 1, true))

    if isBootMovie then
        local okP, playing = Core.SafeCall(mp, "IsPlaying")
        if (okP and playing == true) or not StoppedBinkUrls[url] then
            Core.SafeCall(mp, "Stop")
            Core.SafeCall(mp, "CloseUrl")
            if not StoppedBinkUrls[url] then
                StoppedBinkUrls[url] = true
                Log("Stopped boot Bink movie: " .. url)
            end
            stopped = stopped + 1
        end
    end
    return stopped
end

--- Finds all live WBP_S_PreLoginBootFlow_C widgets via C++ `NamedSlot` (`BootFlowContent`).
--- Walking C++ `NamedSlot -> WidgetTree -> WBP_S_PreLoginBootFlow_C` is 100% immune to Blueprint _C FindAllOf misses!
local function FindLiveBootFlowWidgets()
    local found = {}
    local seen = {}

    local okNS, slots = pcall(FindAllOf, "NamedSlot")
    if okNS and type(slots) == "table" then
        for _, slot in ipairs(slots) do
            if Core.IsValidObj(slot) and not Core.IsCDO(slot) then
                local full = Core.GetObjFullName(slot)
                -- Strictly require a live transient instance (exclude static /Game/...:WidgetTree. templates!)
                if full:find("/Engine/Transient.", 1, true)
                    and not full:find(":WidgetTree.", 1, true)
                    and full:find("WBP_S_PreLoginBootFlow_C", 1, true)
                    and full:find("BootFlowContent", 1, true)
                then
                    local bf = WalkOuter(slot, 2)
                    if Core.IsValidObj(bf) and not Core.IsCDO(bf) then
                        local bfFull = Core.GetObjFullName(bf)
                        if bfFull:find("/Engine/Transient.", 1, true)
                            and not bfFull:find(":WidgetTree.", 1, true)
                        then
                            local addr = Core.GetAddressKey(bf)
                            if not seen[addr] then
                                seen[addr] = true
                                found[#found + 1] = bf
                            end
                        end
                    end
                end
            end
        end
    end
    return found
end

--- Step 3: Skip live WBP_S_PreLoginBootFlow_C (Epilepsy Warning + 1047 Logo + Intro Video).
local function SkipLiveBootFlow(now)
    if Config.skip_bootflow_screens == false then return false end

    local liveList = FindLiveBootFlowWidgets()
    if #liveList == 0 then return false end

    for _, bf in ipairs(liveList) do
        local addr = Core.GetAddressKey(bf)
        PatchBootFlowDurations(bf, "LiveBootFlow")

        local st = BootFlowStateByAddr[addr]
        if not st then
            st = { seenAt = now, step = 0, lastActAt = 0 }
            BootFlowStateByAddr[addr] = st
            Log("Detected live BootFlow widget: " .. Core.GetObjFullName(bf)
                .. " (BootFlowState=" .. tostring(Core.SafeGet(bf, "BootFlowState")) .. ")")
        end

        -- Wait 0.40s after first seeing the widget so Construct finishes cleanly,
        -- then invoke GoToLogin() ONCE (calling it twice would trigger a duplicate scene transition!).
        local age = now - st.seenAt
        local sinceLast = now - st.lastActAt

        if st.step == 0 and age >= 0.40 then
            st.lastActAt = now
            st.step = 1
            local okCall, errCall = Core.SafeCall(bf, "GoToLogin")
            Log(string.format("Invoked GoToLogin() on BootFlow (ok=%s%s)",
                tostring(okCall), okCall and "" or (", err=" .. tostring(errCall))))
        elseif st.step == 1 and sinceLast >= 2.50 then
            -- Safety fallback ONLY if BootFlow is still alive 2.5s later
            st.lastActAt = now
            st.step = 2
            local okCall, errCall = Core.SafeCall(bf, "SkipBootFlow")
            Log(string.format("Fallback SkipBootFlow() on BootFlow (ok=%s%s)",
                tostring(okCall), okCall and "" or (", err=" .. tostring(errCall))))
        end
    end
    return true
end

--- Step 4: Auto-bypass "Press Any Key" / Welcome prompt via C++ UPortalWarsUILoginViewModel:Login().
local function TryAutoLogin(now)
    if Config.auto_skip_login_prompt == false then return false end
    local okL, vms = pcall(FindAllOf, "PortalWarsUILoginViewModel")
    if not (okL and type(vms) == "table") then return false end

    for _, vm in ipairs(vms) do
        if Core.IsValidObj(vm) and not Core.IsCDO(vm) then
            local state = Core.SafeGet(vm, "LoginState")
            local stateNum = tonumber(state)
            DebugLog(string.format("LoginVM %s state=%s (%s)",
                Core.GetAddressKey(vm), tostring(state), tostring(LOGIN_STATE_NAMES[stateNum] or "?")))

            -- EPortalWarsUILoginState::Welcome == 1 ("Press Any Key" / Press To Continue)
            if stateNum == 1 and (now - LastLoginAttemptAt) >= 2.0 then
                LastLoginAttemptAt = now
                local okCall = Core.SafeCall(vm, "Login")
                Log(string.format("Bypassed Welcome/Login prompt via PortalWarsUILoginViewModel:Login() (ok=%s)", tostring(okCall)))
                return true
            end
        end
    end
    return false
end

--- Step 5: Detect LIVE Main Menu reached (O(1) SceneManager fast-path first, then FindAllOf fallback).
local function IsMainMenuReached()
    -- 1) O(1) SceneManager check (avoids 3 full GUObjectArray scans every 250ms during boot!)
    local pc = Core.GetLocalPlayerController(false)
    if Core.IsValidObj(pc) then
        local hud = Core.SafeGet(pc, "MyHUD")
        local sm = Core.IsValidObj(hud) and Core.SafeGet(hud, "SceneManager") or nil
        local root = Core.IsValidObj(sm) and Core.SafeGet(sm, "SceneRoot") or nil
        if Core.IsValidObj(root) then
            local layersArr = Core.SafeGet(root, "SortedSceneLayers")
            if layersArr then
                for _, layer in ipairs(Core.SnapshotTArray(layersArr)) do
                    local stacksArr = Core.IsValidObj(layer) and Core.SafeGet(layer, "SortedSceneStacks") or nil
                    if stacksArr then
                        for _, stack in ipairs(Core.SnapshotTArray(stacksArr)) do
                            local scenesArr = Core.IsValidObj(stack) and Core.SafeGet(stack, "SortedScenes") or nil
                            if scenesArr then
                                for _, sc in ipairs(Core.SnapshotTArray(scenesArr)) do
                                    if Core.IsValidObj(sc) then
                                        local sFull = Core.GetObjFullName(sc)
                                        if sFull:find("WBP_S_MainMenu_C", 1, true)
                                            and sFull:find("/Engine/Transient.", 1, true)
                                            and not sFull:find(":WidgetTree.", 1, true)
                                        then
                                            return true, sFull
                                        end
                                    end
                                end
                            end
                        end
                    end
                end
            end
            -- SceneRoot is live and has no WBP_S_MainMenu_C yet -> skip SizeBox scan!
            return false, nil
        end
    end

    local mm = Core.FindFirstNonDefaultOf("WBP_S_MainMenu_C")
    if Core.IsValidObj(mm) then
        local full = Core.GetObjFullName(mm)
        if full:find("/Engine/Transient.", 1, true) and not full:find(":WidgetTree.", 1, true) then
            return true, full
        end
    end
    local okSB, boxes = pcall(FindAllOf, "SizeBox")
    if okSB and type(boxes) == "table" then
        for _, sb in ipairs(boxes) do
            if Core.IsValidObj(sb) and not Core.IsCDO(sb) then
                local full = Core.GetObjFullName(sb)
                if full:find("WBP_S_MainMenu_C_", 1, true)
                    and full:find("/Engine/Transient.", 1, true)
                    and not full:find(":WidgetTree.", 1, true)
                then
                    return true, full
                end
            end
        end
    end
    return false, nil
end

--- Diagnostic helper: `fastboot_inspect` (100% read-only property inspection).
local function InspectStartupWidgets()
    Log("=== FastBoot Diagnostic Inspect ===")
    local okAsset, assetMP = pcall(StaticFindObject, "/Game/Movies/Bink/BinkMediaPlayer.BinkMediaPlayer")
    if okAsset and Core.IsValidObj(assetMP) then
        Log("  Asset BinkMediaPlayer: URL=" .. Core.ToLuaString(Core.SafeGet(assetMP, "URL")))
    end

    local bfs = FindLiveBootFlowWidgets()
    Log(string.format("  Live BootFlow (via NamedSlot): %d", #bfs))
    for _, bf in ipairs(bfs) do
        Log(string.format("    %s | State=%s Epilepsy=%s Logo=%s",
            Core.GetObjFullName(bf),
            tostring(Core.SafeGet(bf, "BootFlowState")),
            tostring(Core.SafeGet(bf, "EpilepsyScreenDuration")),
            tostring(Core.SafeGet(bf, "LogoScreenDuration"))))
    end

    local okL, vms = pcall(FindAllOf, "PortalWarsUILoginViewModel")
    local lCnt = (okL and type(vms) == "table") and #vms or 0
    Log(string.format("  PortalWarsUILoginViewModel: %d", lCnt))
    if lCnt > 0 then
        for _, o in ipairs(vms) do
            if Core.IsValidObj(o) and not Core.IsCDO(o) then
                local st = Core.SafeGet(o, "LoginState")
                Log(string.format("    %s | LoginState=%s (%s)",
                    Core.GetObjFullName(o), tostring(st), tostring(LOGIN_STATE_NAMES[tonumber(st)] or "?")))
            end
        end
    end

    local reached, mmName = IsMainMenuReached()
    Log("  MainMenuReached: " .. tostring(reached) .. (mmName and (" (" .. mmName .. ")") or ""))
    Log("===================================")
end

local function BootTick()
    if LoopDone or not Config.enabled then
        LoopDone = true
        return
    end

    local now = os.clock()
    if not BootStartClock then
        BootStartClock = now
    end

    local maxSec = math.max(5.0, tonumber(Config.max_boot_seconds) or 30.0)
    local elapsed = now - BootStartClock

    -- 1) Stop immediately once Main Menu is reached (0% CPU!)
    local reached, mmName = IsMainMenuReached()
    if reached then
        LoopDone = true
        Log(string.format("Main Menu reached in %.1fs (%s) - stopping FastBoot watcher (0%% CPU).", elapsed, tostring(mmName)))
        return
    end

    -- 2) Timeout guard
    if elapsed >= maxSec then
        LoopDone = true
        Log(string.format("Boot window expired (%.1fs >= %.1fs) - stopping FastBoot watcher.", elapsed, maxSec))
        return
    end

    -- 3) Apply startup skips
    TryPatchBootFlowCDO()
    StopBootBinkMovies()
    SkipLiveBootFlow(now)
    TryAutoLogin(now)
end

LoadConfig()

pcall(function()
    RegisterConsoleCommandHandler("fastboot_inspect", function()
        ExecuteInGameThread(function()
            pcall(InspectStartupWidgets)
        end)
        return true
    end)
end)

pcall(function()
    RegisterConsoleCommandHandler("fastboot_reload", function()
        ExecuteInGameThread(function()
            LoadConfig()
            Log(string.format("Reloaded config (enabled=%s, max_boot_seconds=%.0f).",
                tostring(Config.enabled), tonumber(Config.max_boot_seconds) or 30))
        end)
        return true
    end)
end)

local function RunPatchBootCDO()
    pcall(TryPatchBootFlowCDO)
end

local function RunBootTick()
    if LoopDone then return true end
    local ok, err = pcall(BootTick)
    if not ok then
        Log("ERROR in BootTick: " .. tostring(err))
    end
    return LoopDone == true
end

if Config.enabled then
    Core.DelayGameThread(500, RunPatchBootCDO)

    local interval = math.max(150, tonumber(Config.poll_interval_ms) or 250)
    Core.LoopGameThread(interval, RunBootTick)

    Log(string.format("Ready (active for up to %.0fs until Main Menu, poll=%dms, console='fastboot_inspect').",
        tonumber(Config.max_boot_seconds) or 30, interval))
else
    Log("Disabled in config.json.")
end
