-- ============================================================================
-- LoadingScreen (SplitgateMods)
-- Replaces Splitgate 2's loading screen & title key-art (`T_UI_Splash_ArenaReloaded`)
-- purely at runtime from standard PNG/JPG files — NO .pak / .utoc / .sig needed!
--
-- Features:
--   1. Multi-image & Randomizer support:
--        - Configure `"image_files": ["a.png", "b.jpg", ...]` in `config.json`, OR
--        - Drop `loading.png`, `loading1.png`..`loading20.png` (or `loading_1.png`..)
--          into `SplitgateMods/LoadingScreen/` for automatic discovery.
--        - `randomize` (default `true`): picks a random image (never repeats twice in a row).
--        - `randomize_per_load` (default `false`): when `boot_only=false`, switches to a
--          different random image on each new loading screen (using cached UTexture2Ds).
--   2. Zero-stutter architecture:
--        - Imports each image ONCE into a UE5 UTexture2D via `ImportFileAsTexture2D`
--          and caches it in RAM (`AddToRoot()`).
--        - Patches BOTH static Blueprint templates via O(1) `StaticFindObject`:
--            - `WBP_LoadingContainer_C:WidgetTree.WBP_LoadingContainer_Base.KeyArt`
--            - `WBP_Brand_PatternAndGradient_C:WidgetTree.IMG_KeyArt`
--        - Finds & swaps the already-spawned live `IMG_KeyArt` ONCE using a fast
--          name-only filter, then caches the live pointer.
--   3. Reborn Core: `/loading next`, `/reload LoadingScreen` (`F10`), `/inspect LoadingScreen`
-- ============================================================================

local MOD_NAME = "LoadingScreen"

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

math.randomseed(os.time() + math.floor(os.clock() * 1000))
math.random()
math.random()

local DEFAULT_CONFIG = {
    enabled = true,
    image_file = "loading.png",
    image_files = {},
    randomize = true,
    randomize_per_load = false,
    boot_only = true,
    replace_loading_screen = true,
    replace_splash_backdrop = true,
    poll_interval_ms = 2000,
    debug_logging = false,
}

local IMAGE_EXTENSIONS = { ".png", ".jpg", ".jpeg" }

local Config = {}
local ConfigRev = 0
local Ctx = Core.CreateEngineContext(Log)

local ImagePool = {}
local SelectedIndex = 0
local SelectedImagePath = nil

local TextureCache = {}
local CustomTexture = nil
local LastImportClock = -10
local AppliedObjects = {}
local PatchedLoadingTplRev = -1
local PatchedBackdropTplRev = -1
local CachedLiveLoadingImg = nil
local CachedLiveBrandImg = nil
local BootStartClock = nil
local BootDone = false
local HasAppliedOnce = false
local LastError = nil

local function DebugLog(msg)
    if Config.debug_logging then
        Log("[DEBUG] " .. tostring(msg))
    end
end

local function ResolveSingleImagePath(entry)
    local img = Core.Trim(tostring(entry or ""))
    if #img == 0 then return nil end
    if img:match("^[A-Za-z]:[/\\]") or img:sub(1, 2) == "\\\\" then
        return (img:gsub("\\", "/"))
    end
    return (MOD_DIR .. img):gsub("\\", "/")
end

local function BuildImagePool()
    ImagePool = {}
    local seen = {}

    local function addCandidate(entry, warnMissing)
        local p = ResolveSingleImagePath(entry)
        if not p then return end
        local key = p:lower()
        if seen[key] then return end
        if Core.FileExists(p) then
            seen[key] = true
            ImagePool[#ImagePool + 1] = p
        elseif warnMissing then
            Log("WARNING: Configured image not found: " .. p)
        end
    end

    if type(Config.image_files) == "table" and #Config.image_files > 0 then
        for _, entry in ipairs(Config.image_files) do
            if type(entry) == "string" then
                addCandidate(entry, true)
            end
        end
    end

    if #ImagePool == 0 then
        local primary = Core.Trim(tostring(Config.image_file or "loading.png"))
        if #primary == 0 then primary = "loading.png" end
        addCandidate(primary, false)

        for i = 1, 20 do
            for _, ext in ipairs(IMAGE_EXTENSIONS) do
                addCandidate("loading" .. tostring(i) .. ext, false)
                addCandidate("loading_" .. tostring(i) .. ext, false)
            end
        end
    end

    if #ImagePool == 0 then
        SelectedIndex = 0
        SelectedImagePath = ResolveSingleImagePath(Config.image_file or "loading.png")
    end
end

local function SelectImage(pickNew)
    if #ImagePool == 0 then
        SelectedIndex = 0
        SelectedImagePath = ResolveSingleImagePath(Config.image_file or "loading.png")
        return SelectedImagePath
    end

    local nextIdx = 1
    if #ImagePool == 1 then
        nextIdx = 1
    elseif Config.randomize == false then
        if pickNew and SelectedIndex >= 1 then
            nextIdx = (SelectedIndex % #ImagePool) + 1
        elseif SelectedIndex >= 1 and SelectedIndex <= #ImagePool then
            nextIdx = SelectedIndex
        else
            nextIdx = 1
        end
    else
        if pickNew and SelectedIndex >= 1 and SelectedIndex <= #ImagePool then
            local r = math.random(1, #ImagePool - 1)
            if r >= SelectedIndex then
                r = r + 1
            end
            nextIdx = r
        elseif SelectedIndex >= 1 and SelectedIndex <= #ImagePool and not pickNew then
            nextIdx = SelectedIndex
        else
            nextIdx = math.random(1, #ImagePool)
        end
    end

    if nextIdx ~= SelectedIndex or not SelectedImagePath then
        SelectedIndex = nextIdx
        SelectedImagePath = ImagePool[SelectedIndex]
        CustomTexture = nil
        PatchedLoadingTplRev = -1
        PatchedBackdropTplRev = -1
        CachedLiveLoadingImg = nil
        CachedLiveBrandImg = nil
        if #ImagePool > 1 then
            Log(string.format("Selected image [%d/%d]: '%s'", SelectedIndex, #ImagePool, SelectedImagePath))
        end
    end

    return SelectedImagePath
end

local function ResolveImagePath()
    if SelectedImagePath and #SelectedImagePath > 0 then
        return SelectedImagePath
    end
    return ResolveSingleImagePath(Config.image_file or "loading.png")
end

local function LoadConfig()
    Config = Core.LoadJsonConfig(MOD_DIR .. "config.json", DEFAULT_CONFIG, Log)
    ConfigRev = ConfigRev + 1
    SelectedIndex = 0
    SelectedImagePath = nil
    BuildImagePool()
    SelectImage(true)
end

--------------------------------------------------------------------------------
-- 1. Runtime PNG/JPG -> UTexture2D Import (cached per image path)
--------------------------------------------------------------------------------

local function EnsureCustomTexture(forceReload)
    local path = ResolveImagePath()
    if not path then return nil end

    if not forceReload then
        if Core.IsValidObj(CustomTexture) then
            return CustomTexture
        end
        local cached = TextureCache[path]
        if Core.IsValidObj(cached) then
            CustomTexture = cached
            return cached
        end
    end

    local now = os.clock()
    if not forceReload and (now - LastImportClock) < 4.0 then
        return nil
    end

    if not Core.FileExists(path) then
        Log("WARNING: Image file not found: " .. path)
        return nil
    end

    local okLib, krl = pcall(StaticFindObject, "/Script/Engine.Default__KismetRenderingLibrary")
    if not okLib or not Core.IsValidObj(krl) then
        DebugLog("KismetRenderingLibrary CDO not available yet.")
        return nil
    end

    LastImportClock = now
    local worldCtx = Ctx:GetGameEngine() or krl
    local okImp, tex = Core.SafeCall(krl, "ImportFileAsTexture2D", worldCtx, path)
    if okImp and Core.IsValidObj(tex) then
        CustomTexture = tex
        TextureCache[path] = tex
        -- Re-bind immediately to both permanent Blueprint templates & live KeyArt so GC keeps it alive!
        PatchedLoadingTplRev = -1
        PatchedBackdropTplRev = -1
        CachedLiveLoadingImg = nil
        CachedLiveBrandImg = nil
        pcall(function() tex:AddToRoot() end)
        pcall(function() tex.NeverStream = true end)
        pcall(function() tex.LODGroup = 15 end) -- TEXTUREGROUP_UI
        local okX, szX = Core.SafeCall(tex, "Blueprint_GetSizeX")
        local okY, szY = Core.SafeCall(tex, "Blueprint_GetSizeY")
        Log(string.format("Imported custom loading texture (%sx%s): '%s' -> %s",
            okX and tostring(szX) or "?",
            okY and tostring(szY) or "?",
            path, Core.GetObjFullName(tex)))
        return tex
    end

    Log("WARNING: ImportFileAsTexture2D failed for '" .. path .. "' (err=" .. tostring(tex) .. ")")
    return nil
end

--------------------------------------------------------------------------------
-- 2. O(1) Template Patching & Cached Live Image Swap (Zero Stutter!)
--------------------------------------------------------------------------------

local function ApplyTextureToImage(img, tex, force, label)
    if not Core.IsValidObj(img) or not Core.IsValidObj(tex) then return false end
    local addr = Core.GetAddressKey(img)
    local texAddr = Core.GetAddressKey(tex)
    local stamp = tostring(ConfigRev) .. ":" .. texAddr
    if not force and AppliedObjects[addr] == stamp then
        return false
    end

    local ok = Core.SafeCall(img, "SetBrushFromTexture", tex, false)
    if not ok then
        ok = Core.SafeCall(img, "SetBrushResourceObject", tex)
    end
    if not ok then
        local brush = Core.SafeGet(img, "Brush")
        if brush then
            ok = Core.SafeSet(brush, "ResourceObject", tex)
        end
    end

    if ok then
        AppliedObjects[addr] = stamp
        Log(string.format("Swapped [%s] -> %s", label or "Image", Core.GetObjFullName(img)))
        return true
    end
    return false
end

local function PatchStaticTemplates(tex, force)
    local changed = 0

    if Config.replace_loading_screen ~= false and (force or PatchedLoadingTplRev ~= ConfigRev) then
        local okLC, lcBase = pcall(StaticFindObject,
            "/Game/UI/Loading/WBP_LoadingContainer.WBP_LoadingContainer_C:WidgetTree.WBP_LoadingContainer_Base")
        if okLC and Core.IsValidObj(lcBase) then
            if Core.SafeSet(lcBase, "KeyArt", tex) then
                PatchedLoadingTplRev = ConfigRev
                changed = changed + 1
                Log("Patched [Template] WBP_LoadingContainer_Base.KeyArt -> custom texture")
            end
        end
    end

    if Config.replace_splash_backdrop ~= false and (force or PatchedBackdropTplRev ~= ConfigRev) then
        local okBP, imgKeyArt = pcall(StaticFindObject,
            "/Game/UI/Common/Widgets/WBP_Brand_PatternAndGradient.WBP_Brand_PatternAndGradient_C:WidgetTree.IMG_KeyArt")
        if okBP and Core.IsValidObj(imgKeyArt) then
            if ApplyTextureToImage(imgKeyArt, tex, force, "Template:IMG_KeyArt") then
                PatchedBackdropTplRev = ConfigRev
                changed = changed + 1
            end
        end
    end

    return changed
end

local function ScanAndSwapLiveKeyArt(tex, force)
    -- If both static templates are patched AND our cached live LoadingScreen image is still valid,
    -- do ZERO FindAllOf scans (0% stutter in Main Menu and In-Game)!
    if not force
        and (Config.replace_loading_screen == false or (PatchedLoadingTplRev == ConfigRev and Core.IsValidObj(CachedLiveLoadingImg)))
        and (Config.replace_splash_backdrop == false or PatchedBackdropTplRev == ConfigRev)
    then
        return 0
    end

    local changed = 0
    -- Single fast name-only scan on UI1047Image (NEVER touches .Brush on unrelated widgets!)
    local okImgs, imgs = pcall(FindAllOf, "UI1047Image")
    if okImgs and type(imgs) == "table" then
        for _, img in ipairs(imgs) do
            if Core.IsValidObj(img) then
                local full = Core.GetObjFullName(img)
                if full:sub(-11) == ".IMG_KeyArt" and not full:find(":WidgetTree.", 1, true) then
                    if Config.replace_loading_screen ~= false
                        and (full:find("WBP_LoadingContainer", 1, true) or full:find("WBP_DefaultLoading", 1, true))
                    then
                        CachedLiveLoadingImg = img
                        if ApplyTextureToImage(img, tex, force, "Live:LoadingKeyArt") then
                            changed = changed + 1
                        end
                    elseif Config.replace_splash_backdrop ~= false
                        and full:find("WBP_Brand_PatternAndGradient", 1, true)
                    then
                        CachedLiveBrandImg = img
                        if ApplyTextureToImage(img, tex, force, "Live:BrandKeyArt") then
                            changed = changed + 1
                        end
                    end
                end
            end
        end
    end

    return changed
end

local function FindActiveTargets()
    local lcBase = nil
    local imgKeyArt = nil

    if Config.replace_loading_screen ~= false then
        local okLC, obj = pcall(StaticFindObject,
            "/Game/UI/Loading/WBP_LoadingContainer.WBP_LoadingContainer_C:WidgetTree.WBP_LoadingContainer_Base")
        if okLC and Core.IsValidObj(obj) then lcBase = obj end
    end

    if Config.replace_splash_backdrop ~= false then
        local okBP, obj = pcall(StaticFindObject,
            "/Game/UI/Common/Widgets/WBP_Brand_PatternAndGradient.WBP_Brand_PatternAndGradient_C:WidgetTree.IMG_KeyArt")
        if okBP and Core.IsValidObj(obj) then imgKeyArt = obj end
    end

    return lcBase, imgKeyArt
end

local LastNonLoadHud = nil
local LastNonLoadHudAddr = 0

local function ApplyAll(reason, force)
    if not Config.enabled then return 0 end

    if not force and Config.boot_only == false then
        local pc = Core.GetLocalPlayerController(false, Log)
        if Core.IsValidObj(pc) then
            local hud = Core.SafeGet(pc, "MyHUD")
            if Core.IsValidObj(hud) then
                local hudAddr = Core.GetAddress(hud)
                if hudAddr ~= 0 and hudAddr == LastNonLoadHudAddr and Core.IsValidObj(LastNonLoadHud) then
                    if Core.IsValidObj(Core.SafeGet(pc, "AcknowledgedPawn")) or Core.IsValidObj(Core.SafeGet(pc, "Pawn")) then
                        return 0
                    end
                else
                    local hudFull = Core.GetObjFullName(hud)
                    if not hudFull:find("FrontEnd", 1, true) and not hudFull:find("Loading", 1, true) then
                        LastNonLoadHud = hud
                        LastNonLoadHudAddr = hudAddr
                        if Core.IsValidObj(Core.SafeGet(pc, "AcknowledgedPawn")) or Core.IsValidObj(Core.SafeGet(pc, "Pawn")) then
                            return 0
                        end
                    end
                end
            end
        end
    end

    -- Fast O(1) check: if NEITHER loading/backdrop template is currently loaded in memory
    -- (e.g. during active gameplay when no loading screen exists), do NOTHING!
    -- This prevents UE5's periodic GC from triggering 4096x2048 PNG re-imports mid-match.
    local lcBase, imgKeyArt = FindActiveTargets()
    local hasLiveLoading = Core.IsValidObj(CachedLiveLoadingImg)
    if not force and not lcBase and not imgKeyArt and not hasLiveLoading then
        return 0
    end

    -- Optional per-load randomization: when a new loading screen spawns (boot_only=false),
    -- pick a different random image from ImagePool before applying.
    if not force
        and Config.boot_only == false
        and Config.randomize_per_load == true
        and HasAppliedOnce
        and #ImagePool >= 2
        and lcBase ~= nil
        and not hasLiveLoading
    then
        SelectImage(true)
        force = true
    end

    -- If our texture is still valid and all loaded templates + live widget are already patched, skip everything!
    local needLoadingTpl = (lcBase ~= nil) and (force or PatchedLoadingTplRev ~= ConfigRev)
    local needBackdropTpl = (imgKeyArt ~= nil) and (force or PatchedBackdropTplRev ~= ConfigRev)
    local needLiveScan = (lcBase ~= nil) and (force or not hasLiveLoading)
    if not force and Core.IsValidObj(CustomTexture) and not needLoadingTpl and not needBackdropTpl and not needLiveScan then
        return 0
    end

    local tex = EnsureCustomTexture(force and reason == "console reload")
    if not Core.IsValidObj(tex) then return 0 end

    local count = 0
    count = count + PatchStaticTemplates(tex, force)
    count = count + ScanAndSwapLiveKeyArt(tex, force)

    if count > 0 or PatchedLoadingTplRev == ConfigRev or PatchedBackdropTplRev == ConfigRev then
        HasAppliedOnce = true
    end

    if force and count == 0 then
        Log("(" .. tostring(reason) .. ") Texture ready, all templates & live KeyArt already applied.")
    end
    return count
end

--------------------------------------------------------------------------------
-- 3. Reborn Core Inspect Snapshot & Slash Command (`/loading next`)
--------------------------------------------------------------------------------

local function BuildInspectSnapshot()
    local activePath = ResolveImagePath()
    local cachedTextures = {}
    for path, tex in pairs(TextureCache) do
        cachedTextures[#cachedTextures + 1] = {
            path = path,
            valid = Core.IsValidObj(tex),
            object = Core.IsValidObj(tex) and Core.GetObjFullName(tex) or nil,
        }
    end

    local loadingTplKeyArt = nil
    local okLC, lcBase = pcall(StaticFindObject,
        "/Game/UI/Loading/WBP_LoadingContainer.WBP_LoadingContainer_C:WidgetTree.WBP_LoadingContainer_Base")
    if okLC and Core.IsValidObj(lcBase) then
        local ka = Core.SafeGet(lcBase, "KeyArt")
        loadingTplKeyArt = Core.IsValidObj(ka) and Core.GetObjFullName(ka) or "nil"
    end

    local backdropTplRes = nil
    local okBP, imgKA = pcall(StaticFindObject,
        "/Game/UI/Common/Widgets/WBP_Brand_PatternAndGradient.WBP_Brand_PatternAndGradient_C:WidgetTree.IMG_KeyArt")
    if okBP and Core.IsValidObj(imgKA) then
        local brush = Core.SafeGet(imgKA, "Brush")
        local res = brush and Core.SafeGet(brush, "ResourceObject") or nil
        backdropTplRes = Core.IsValidObj(res) and Core.GetObjFullName(res) or "nil"
    end

    return {
        config = {
            enabled = Config.enabled ~= false,
            image_file = Config.image_file,
            randomize = Config.randomize ~= false,
            randomize_per_load = Config.randomize_per_load == true,
            boot_only = Config.boot_only ~= false,
            replace_loading_screen = Config.replace_loading_screen ~= false,
            replace_splash_backdrop = Config.replace_splash_backdrop ~= false,
        },
        state = {
            config_rev = ConfigRev,
            pool_count = #ImagePool,
            selected_index = SelectedIndex,
            active_image = activePath,
            active_exists = activePath ~= nil and Core.FileExists(activePath) or false,
            available_images = ImagePool,
            custom_texture_valid = Core.IsValidObj(CustomTexture),
            custom_texture = Core.IsValidObj(CustomTexture) and Core.GetObjFullName(CustomTexture) or nil,
            cached_textures = cachedTextures,
            watcher_stopped = BootDone == true,
            has_applied_once = HasAppliedOnce == true,
            live_loading_img_valid = Core.IsValidObj(CachedLiveLoadingImg),
            live_brand_img_valid = Core.IsValidObj(CachedLiveBrandImg),
            template_loading_keyart = loadingTplKeyArt,
            template_backdrop_res = backdropTplRes,
        },
        last_error = LastError,
    }
end

local function HandleLoadingCommand(args)
    local sub = (args and args[1] and tostring(args[1]):lower()) or ""
    if sub == "next" then
        if #ImagePool == 0 then
            Core.ChatLocal(MOD_NAME, "No loading images found in LoadingScreen folder.", { always_show = true })
            return
        end
        local chosen = SelectImage(true)
        local n = ApplyAll("command next", true)
        local shortName = tostring(chosen or ""):match("[^/\\]+$") or tostring(chosen)
        Core.RecordEvent(MOD_NAME, "Switched loading image -> " .. shortName, { index = SelectedIndex, applied = n })
        Core.ChatLocal(MOD_NAME, string.format("Next loading screen [%d/%d]: %s", SelectedIndex, #ImagePool, shortName), { always_show = true })
    else
        local active = tostring(ResolveImagePath() or ""):match("[^/\\]+$") or "none"
        Core.ChatLocal(MOD_NAME, string.format("Active [%d/%d]: %s | Usage: /loading next", SelectedIndex, #ImagePool, active), { always_show = true })
    end
end

--------------------------------------------------------------------------------
-- 4. Startup, Reborn Core Registration & Zero-Stutter Persistent Watcher
--------------------------------------------------------------------------------

LoadConfig()

local function CheckBootOnlyComplete()
    if Config.boot_only == false or BootDone then return BootDone end
    local now = os.clock()
    if not BootStartClock then BootStartClock = now end

    local loadingDone = (Config.replace_loading_screen == false)
        or (PatchedLoadingTplRev == ConfigRev and CachedLiveLoadingImg ~= nil)
    local backdropDone = (Config.replace_splash_backdrop == false)
        or (PatchedBackdropTplRev == ConfigRev)

    if (loadingDone and backdropDone) or (now - BootStartClock) >= 15.0 then
        BootDone = true
        Log("Boot loading screen applied - stopping watcher (boot_only=true, 0% CPU).")
        Core.RecordEvent(MOD_NAME, "Boot loading screen applied - watcher stopped (0% CPU)")
        return true
    end
    return false
end

local function RunStartup()
    local ok, err = pcall(ApplyAll, "startup", false)
    if not ok then
        LastError = "Startup error: " .. tostring(err)
        Log("ERROR in startup: " .. tostring(err))
        Core.RecordEvent(MOD_NAME, LastError)
    end
    CheckBootOnlyComplete()
end

local function RunPoll()
    if BootDone and Config.boot_only ~= false then return true end
    local ok, err = pcall(ApplyAll, "poll", false)
    if not ok then
        LastError = "Poll error: " .. tostring(err)
        Log("ERROR in poll: " .. tostring(err))
        Core.RecordEvent(MOD_NAME, LastError)
    end
    return CheckBootOnlyComplete() == true
end

Core.RegisterCommand(MOD_NAME, "loading", HandleLoadingCommand, {
    usage = "/loading next",
    description = "Cycle to the next custom loading screen image",
})

Core.RegisterReload(MOD_NAME, function(reason)
    TextureCache = {}
    CustomTexture = nil
    HasAppliedOnce = false
    LoadConfig()
    local n = ApplyAll("reload:" .. tostring(reason or "reload"), true)
    return string.format("pool=%d, applied=%d", #ImagePool, tonumber(n) or 0)
end)

Core.RegisterInspect(MOD_NAME, function()
    return BuildInspectSnapshot()
end)

Core.DelayGameThread(150, RunStartup)

local pollMs = math.max(1000, tonumber(Config.poll_interval_ms) or 2000)
Core.LoopGameThread(pollMs, RunPoll)

Core.RecordEvent(MOD_NAME, "Initialized", { pool = #ImagePool, active = ResolveImagePath() })

Log(string.format("Ready (pool=%d, active='%s', randomize=%s | /loading next, /reload LoadingScreen, /inspect LoadingScreen).",
    #ImagePool,
    tostring(ResolveImagePath() or "loading.png"),
    tostring(Config.randomize ~= false)
))
