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
--   6) Reborn Core: `/reload FastBoot` (`F10`) & `/inspect FastBoot`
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
    hide_title_logo = false,
    hide_loading_spinner = false,
    native_splash = false,
    native_splash_spinner = true,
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
local HiddenWidgetAddrs = {}    -- addr -> true
local PatchedTitleLogoTpl = false
local PatchedSpinnerTpl = false
local LastLoginAttemptAt = -10
local BootActionsTaken = {}
local MainMenuReachedAt = nil
local MainMenuSceneName = nil
local LastError = nil

local function RecordBootAction(msg, extra)
    BootActionsTaken[#BootActionsTaken + 1] = msg
    Core.RecordEvent(MOD_NAME, msg, extra)
end
local SplashShowFn = nil
local SplashHideFn = nil
local SplashEnableSpinnerFn = nil
local SplashDisableSpinnerFn = nil
local SplashLoaded = false

local function InitNativeSplash()
    if SplashLoaded then return end
    SplashLoaded = true
    local dllPath = (MOD_DIR .. "fastboot_splash.dll"):gsub("/", "\\")
    if not Core.FileExists(MOD_DIR .. "fastboot_splash.dll") then return end
    local ok1, fnShow = pcall(package.loadlib, dllPath, "fb_splash_show")
    local ok2, fnHide = pcall(package.loadlib, dllPath, "fb_splash_hide")
    local ok3, fnEnSp = pcall(package.loadlib, dllPath, "fb_splash_enable_spinner")
    local ok4, fnDisSp = pcall(package.loadlib, dllPath, "fb_splash_disable_spinner")
    if ok1 and type(fnShow) == "function" then SplashShowFn = fnShow end
    if ok2 and type(fnHide) == "function" then SplashHideFn = fnHide end
    if ok3 and type(fnEnSp) == "function" then SplashEnableSpinnerFn = fnEnSp end
    if ok4 and type(fnDisSp) == "function" then SplashDisableSpinnerFn = fnDisSp end
end

local function ShowNativeSplash()
    if Config.native_splash ~= true then return end
    InitNativeSplash()
    if Config.native_splash_spinner == false then
        if SplashDisableSpinnerFn then pcall(SplashDisableSpinnerFn) end
    else
        if SplashEnableSpinnerFn then pcall(SplashEnableSpinnerFn) end
    end
    if SplashShowFn then
        pcall(SplashShowFn)
        Log("Showing native splash overlay.")
    end
end

local function HideNativeSplash()
    if SplashHideFn then
        pcall(SplashHideFn)
    end
end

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

--- Helper: Collapses and fades out a UWidget (ESlateVisibility::Collapsed = 1).
local function HideWidget(widget, label)
    if not Core.IsValidObj(widget) then return false end
    local addr = Core.GetAddressKey(widget)
    if HiddenWidgetAddrs[addr] then return false end

    local okCall = Core.SafeCall(widget, "SetVisibility", 1)
    local okVis = Core.SafeSet(widget, "Visibility", 1)
    Core.SafeSet(widget, "RenderOpacity", 0.0)
    if okCall or okVis then
        HiddenWidgetAddrs[addr] = true
        Log(string.format("Hid [%s] %s", tostring(label), Core.GetObjFullName(widget)))
        return true
    end
    return false
end

--- Optional: Hide Splitgate title logo on splash/login screen (and boot logo widgets).
local function HideTitleLogo()
    if Config.hide_title_logo ~= true then return end

    if not PatchedTitleLogoTpl then
        local okBrand, titleBink = pcall(StaticFindObject,
            "/Game/UI/Common/Widgets/WBP_Brand_PatternAndGradient.WBP_Brand_PatternAndGradient_C:WidgetTree.WBP_SplitgateTitleBink")
        if okBrand and Core.IsValidObj(titleBink) then
            HideWidget(titleBink, "Template:TitleLogo")
            PatchedTitleLogoTpl = true
        end
        local okTitle, splitTitle = pcall(StaticFindObject,
            "/Game/UI/Common/Widgets/WBP_SplitgateTitleBink.WBP_SplitgateTitleBink_C:WidgetTree.Splitgate_Title")
        if okTitle and Core.IsValidObj(splitTitle) then
            HideWidget(splitTitle, "Template:Splitgate_Title")
        end
    end

    for _, clsName in ipairs({ "WBP_SplitgateTitleBink_C", "WBP_LogoBink_C" }) do
        local okList, list = pcall(FindAllOf, clsName)
        if okList and type(list) == "table" then
            for _, w in ipairs(list) do
                if Core.IsValidObj(w) and not Core.IsCDO(w) then
                    local full = Core.GetObjFullName(w)
                    if full:find("/Engine/Transient.", 1, true) and not full:find(":WidgetTree.", 1, true) then
                        HideWidget(w, "Live:" .. clsName)
                    end
                end
            end
        end
    end
end

--- Optional: Hide loading screen spinner icon (during boot/loading screen).
local function HideLoadingSpinner()
    if Config.hide_loading_spinner ~= true then return end

    if not PatchedSpinnerTpl then
        for _, tplPath in ipairs({
            "/Game/UI/Loading/WBP_S_LoadingSpinnerSplitgate2.WBP_S_LoadingSpinnerSplitgate2_C:WidgetTree.WBP_LoadingSpinnerSplitgate2_InlineWidget",
            "/Game/UI/Loading/WBP_S_LoadingSpinner_BotRight.WBP_S_LoadingSpinner_BotRight_C:WidgetTree.WBP_LoadingSpinnerSplitgate2_InlineWidget",
        }) do
            local okTpl, tplSpinner = pcall(StaticFindObject, tplPath)
            if okTpl and Core.IsValidObj(tplSpinner) then
                HideWidget(tplSpinner, "Template:LoadingSpinner")
                PatchedSpinnerTpl = true
            end
        end
    end

    for _, clsName in ipairs({
        "WBP_LoadingSpinnerSplitgate2_InlineWidget_C",
        "WBP_S_LoadingSpinner_BotRight_C",
        "WBP_S_LoadingSpinnerSplitgate2_C",
    }) do
        local okList, spinners = pcall(FindAllOf, clsName)
        if okList and type(spinners) == "table" then
            for _, w in ipairs(spinners) do
                if Core.IsValidObj(w) and not Core.IsCDO(w) then
                    local full = Core.GetObjFullName(w)
                    if full:find("/Engine/Transient.", 1, true) and not full:find(":WidgetTree.", 1, true) then
                        HideWidget(w, "Live:" .. clsName)
                    end
                end
            end
        end
    end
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

        -- Wait 0.15s after first seeing the widget so Construct finishes cleanly,
        -- then invoke GoToLogin() ONCE (calling it twice would trigger a duplicate scene transition!).
        local age = now - st.seenAt
        local sinceLast = now - st.lastActAt

        if st.step == 0 and age >= 0.15 then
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

--- Reborn Core Inspect Snapshot (`/inspect FastBoot`)
local function BuildInspectSnapshot()
    local binkUrl = nil
    local okAsset, assetMP = pcall(StaticFindObject, "/Game/Movies/Bink/BinkMediaPlayer.BinkMediaPlayer")
    if okAsset and Core.IsValidObj(assetMP) then
        binkUrl = Core.ToLuaString(Core.SafeGet(assetMP, "URL"))
    end

    local bfs = FindLiveBootFlowWidgets()
    local liveBootFlows = {}
    for _, bf in ipairs(bfs) do
        liveBootFlows[#liveBootFlows + 1] = {
            name = Core.GetObjFullName(bf),
            boot_flow_state = Core.SafeGet(bf, "BootFlowState"),
            epilepsy_duration = Core.SafeGet(bf, "EpilepsyScreenDuration"),
            logo_duration = Core.SafeGet(bf, "LogoScreenDuration"),
        }
    end

    local loginStates = {}
    local okL, vms = pcall(FindAllOf, "PortalWarsUILoginViewModel")
    if okL and type(vms) == "table" then
        for _, o in ipairs(vms) do
            if Core.IsValidObj(o) and not Core.IsCDO(o) then
                local st = Core.SafeGet(o, "LoginState")
                loginStates[#loginStates + 1] = {
                    name = Core.GetObjFullName(o),
                    state = st,
                    state_name = LOGIN_STATE_NAMES[tonumber(st)] or "?",
                }
            end
        end
    end

    local reached, mmName = IsMainMenuReached()
    local stoppedUrls = {}
    for u, _ in pairs(StoppedBinkUrls) do stoppedUrls[#stoppedUrls + 1] = u end
    table.sort(stoppedUrls)

    return {
        config = {
            enabled = Config.enabled ~= false,
            skip_bootflow_screens = Config.skip_bootflow_screens ~= false,
            stop_intro_bink_movies = Config.stop_intro_bink_movies ~= false,
            auto_skip_login_prompt = Config.auto_skip_login_prompt ~= false,
            hide_title_logo = Config.hide_title_logo == true,
            hide_loading_spinner = Config.hide_loading_spinner == true,
            native_splash = Config.native_splash == true,
            max_boot_seconds = Config.max_boot_seconds,
            poll_interval_ms = Config.poll_interval_ms,
        },
        state = {
            watcher_stopped = LoopDone == true,
            cdo_patched = PatchedBootFlowCDO == true,
            main_menu_reached = reached == true,
            main_menu_reached_elapsed_sec = MainMenuReachedAt,
            main_menu_scene = mmName or MainMenuSceneName,
            bink_url = binkUrl,
            stopped_bink_urls = stoppedUrls,
            live_bootflows = liveBootFlows,
            login_vms = loginStates,
            boot_actions_taken = BootActionsTaken,
        },
        last_error = LastError,
    }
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
        MainMenuReachedAt = math.floor(elapsed * 100) / 100
        MainMenuSceneName = mmName
        HideNativeSplash()
        local msg = string.format("Main Menu reached in %.1fs - watcher stopped (0%% CPU)", elapsed)
        Log(msg .. " (" .. tostring(mmName) .. ")")
        RecordBootAction(msg)
        return
    end

    -- 2) Timeout guard
    if elapsed >= maxSec then
        LoopDone = true
        HideNativeSplash()
        local msg = string.format("Boot window expired (%.1fs >= %.1fs) - watcher stopped", elapsed, maxSec)
        Log(msg)
        RecordBootAction(msg)
        return
    end

    -- 3) Apply startup skips & optional visual hides
    if not PatchedBootFlowCDO and TryPatchBootFlowCDO() then
        RecordBootAction("Patched BootFlow CDO timers")
    end
    if StopBootBinkMovies() > 0 then
        RecordBootAction("Stopped boot Bink movie")
    end
    HideTitleLogo()
    HideLoadingSpinner()
    SkipLiveBootFlow(now)
    if TryAutoLogin(now) then
        RecordBootAction("Auto-bypassed Welcome login prompt")
    end
end

LoadConfig()

Core.RegisterReload(MOD_NAME, function()
    LoadConfig()
    HiddenWidgetAddrs = {}
    PatchedTitleLogoTpl = false
    PatchedSpinnerTpl = false
    Log(string.format("Reloaded config (enabled=%s, hide_title_logo=%s, hide_loading_spinner=%s, max_boot_seconds=%.0f).",
        tostring(Config.enabled), tostring(Config.hide_title_logo), tostring(Config.hide_loading_spinner), tonumber(Config.max_boot_seconds) or 30))
    return string.format("enabled=%s, watcher_stopped=%s", tostring(Config.enabled ~= false), tostring(LoopDone))
end)

Core.RegisterInspect(MOD_NAME, function()
    return BuildInspectSnapshot()
end)

local function RunPatchBootCDO()
    pcall(TryPatchBootFlowCDO)
    pcall(HideTitleLogo)
    pcall(HideLoadingSpinner)
end

local function RunBootTick()
    if LoopDone then return true end
    local ok, err = pcall(BootTick)
    if not ok then
        LastError = "BootTick error: " .. tostring(err)
        Log("ERROR in BootTick: " .. tostring(err))
        Core.RecordEvent(MOD_NAME, LastError)
    end
    return LoopDone == true
end

Core.RecordEvent(MOD_NAME, "Initialized", { enabled = Config.enabled ~= false, max_boot_seconds = Config.max_boot_seconds })

if Config.enabled then
    ShowNativeSplash()
    Core.DelayGameThread(100, RunPatchBootCDO)

    local interval = math.max(50, tonumber(Config.poll_interval_ms) or 100)
    Core.LoopGameThread(interval, RunBootTick)

    Log(string.format("Ready (active for up to %.0fs until Main Menu, poll=%dms | /reload FastBoot, /inspect FastBoot).",
        tonumber(Config.max_boot_seconds) or 30, interval))
else
    LoopDone = true
    Log("Disabled in config.json.")
end
