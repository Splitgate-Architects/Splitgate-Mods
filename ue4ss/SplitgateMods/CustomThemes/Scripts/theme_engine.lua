-- ============================================================================
-- CustomThemes Theme Engine (SplitgateMods/CustomThemes/Scripts/theme_engine.lua)
-- Modular, standalone-file UI Color & Theme System for Splitgate 2:
--   - Loads standalone themes from `SplitgateMods/CustomThemes/themes/<name>.json`
--   - Zero FindAllOf, 100% GameThread, strict O(1) per-scene & per-widget cache
--   - Patches verified Splitgate 2 UI color drivers:
--       1) UI1047Image / UI1047Border ColorOverrideTag -> ColorAndOpacity / BrushColor
--       2) MaterialInstanceDynamic (MID) vector parameters (PlayBtn_V3, ButtonBackground,
--          RoundedButtonBasePattern, ProgressBar, etc.)
--       3) Targeted MaterialInstanceConstant (MIC) backdrops (Settings/Lobby GradientBG,
--          RoundedBoxWithMask) promoted cleanly via GetDynamicMaterial()
--       4) Top Navigation Bar tabs (WBP_NavigationItem_Tab IMG_SelectedBG / IMG_DefaultBG)
--   - Caches original vanilla colors before first write for instant lossless restore!
-- ============================================================================

local ThemeEngine = {}
ThemeEngine.__index = ThemeEngine

local VIS_COLLAPSED = 1
local VIS_HIDDEN    = 2

local DEFAULT_PROTECTED_TAGS = {
    ["UI.Color.Menu.White"] = true,
    ["UI.Color.TeamAlly"] = true,
    ["UI.Color.TeamEnemy"] = true,
    ["UI.Color.HUD.Teammates"] = true,
    ["UI.Color.HUD.Teammates.1"] = true,
    ["UI.Color.HUD.Teammates.2"] = true,
    ["UI.Color.HUD.Teammates.3"] = true,
    ["UI.Color.HUD.Teammates.4"] = true,
    ["UI.Color.Common.DangerRed"] = true,
    ["UI.Color.Common.DangerOrange"] = true,
    ["UI.Color.Menu.PingGreen"] = true,
    ["UI.Color.Menu.PingOrange"] = true,
    ["UI.Color.Menu.PingRed"] = true,
    ["UI.Color.HUD.PowerWeapon"] = true,
    ["UI.Color.Debug.Error"] = true,
}

local DEFAULT_TAG_SLOTS = {
    ["UI.Color.Menu.Black"]                        = "@background",
    ["UI.Color.Menu.FUI"]                          = "@background_translucent",
    ["UI.Color.Menu.DarkModeBlack"]                = "@background_translucent",
    ["UI.Color.Menu.Primary"]                      = "@accent",
    ["UI.Color.Menu.Secondary"]                    = "@highlight",
    ["UI.Color.Menu.SecondaryBlue"]                = "@highlight",
    ["UI.Color.Menu.OffWhite"]                     = "@border",
    ["UI.Color.Menu.BrandBlue"]                    = "@accent",
    ["UI.Color.Menu.BrandMagenta"]                 = "@highlight",
    ["UI.Color.Menu.BrandOrange"]                  = "@cta",
    ["UI.Color.HUD.CTA"]                           = "@cta",
    ["UI.Color.Menu.Grey"]                         = "@surface",
    ["UI.Color.Menu.LightGrey"]                    = "@border",
    ["UI.Color.Lobby.Management.FFA"]              = "@highlight",
    ["UI.Color.Creative.Generic.Background"]       = "@surface",
    ["UI.Color.Creative.ProjectBrowser.Background"] = "@background",
    ["UI.Color.Creative.ProjectBrowser.Overlay"]   = "@surface",
}

-- Fallback chain if a theme omits optional core color keys
local SLOT_FALLBACKS = {
    background_translucent = "background",
    surface                = "background",
    highlight              = "accent",
    cta                    = "accent",
    border                 = "surface",
}

-- Verified master/parent UI material -> vector parameter -> default color slot mapping (used for v1 fallback & MID param discovery)
local DEFAULT_MATERIAL_RULES = {
    M_UI_PlayButtonV3 = {
        BgColor1        = "@accent",
        BgColor2        = "@background",
        BgColor3        = "@accent",
        BrandColor1     = "@highlight",
        BrandColor2     = "@highlight",
        BrandColor3     = "@accent",
        SoftCircleColor = "@highlight",
        LineColor       = false,
        OutlineColor    = false,
    },
    M_UI_ModulableRounded_Matchmaking = {
        BgColor1        = "@accent",
        BgColor2        = "@background",
        BgColor3        = "@accent",
        BrandColor1     = "@highlight",
        BrandColor2     = "@highlight",
        BrandColor3     = "@accent",
        SoftCircleColor = "@highlight",
        LineColor       = false,
        OutlineColor    = false,
    },
    MI_UI_PlayBtnModulableRounded_Gradiented_Outline = {
        MainColor        = false,
        ["Second Color"] = false,
    },
    M_UI_ButtonBackground = {
        ["Primary Color"]           = "@accent",
        ["Secondary Color"]         = "@highlight",
        ["Primary Outline Color"]   = "@highlight",
        ["Secondary Outline Color"] = "@highlight",
        ["Obliques Color"]          = "@highlight",
    },
    MI_UI_RoundedButtonBasePattern = {
        MainColor = "@highlight",
    },
    MI_UI_HighlightPattern_HoverFX = {
        ["Color 1"]          = false,
        ["Color 2"]          = false,
        ["Gradient Color 1"] = false,
        ["Gradient Color 2"] = false,
    },
    M_UI_GradientBG = {
        BgColor        = "@background",
        TopRadialColor = "@accent",
        BotRadialColor = "@background",
    },
    M_UI_CornerGlow = {
        Color = false,
    },
    M_UI_CinematicVingette = {
        Tint = false,
    },
    M_UI_RoundedBoxWithMask = {
        ["Gradient Color 1"] = "@accent",
        ["Gradient Color 2"] = "@highlight",
    },
    M_UI_Backgrounds = {
        ["Color 1"]                        = "@highlight",
        ["Color 2"]                        = "@accent",
        ["Gradient Color 1"]               = "@highlight",
        ["Gradient Color 2"]               = "@accent",
        ["Diagonal Linear Gradient Color"] = "@highlight",
    },
    M_UI_ProgressBar_BigLevel = {
        BackgroundColor = "@background",
        FillColor       = "@accent",
    },
    M_UI_ProgressBar_BasicRounded = {
        BackgroundColor   = "@background",
        FillColor         = "@accent",
        ["Brand Color 1"] = "@accent",
        ["Brand Color 2"] = "@highlight",
        ["Brand Color 3"] = "@highlight",
    },
    M_UI_Slider = {
        ["Background Color"] = "@background",
        ["Fill Color"]       = "@accent",
    },
    M_UI_Gradient = {
        Color = "@accent",
    },
}

-- Shared MIC materials safe to promote to a per-widget MID via `GetDynamicMaterial()`
-- (avoids mutating cooked MIC assets while recoloring backdrops & gradient tiles live!)
local PROMOTABLE_MIC_MASTERS = {
    M_UI_GradientBG = true,
    M_UI_RoundedBoxWithMask = true,
    M_UI_CornerGlow = true,
    M_UI_CinematicVingette = true,
}
local PROMOTABLE_MIC_NAMES = {
    MI_UI_GradientBG_CustomLobby = true,
    MI_UI_RoundedButtonBasePattern = true,
    MI_UI_Creative_Viewport_RoundedBoxCut_Right = true,
    MI_UI_PlayBtnModulableRounded_Gradiented_Outline = true,
    MI_UI_CornerGlow_BotLeft = true,
    MI_UI_CinematicVingette = true,
}

--------------------------------------------------------------------------------
-- Color Helpers (sRGB Hex -> UE5 LinearColor, NaN-safe)
--------------------------------------------------------------------------------

local function Clamp01(v)
    if type(v) ~= "number" or v ~= v then return 0.0 end
    if v < 0.0 then return 0.0 end
    if v > 1.0 then return 1.0 end
    return v
end

local function SRGBByteToLinear(byteVal)
    local s = Clamp01((tonumber(byteVal) or 0) / 255.0)
    if s <= 0.04045 then
        return s / 12.92
    end
    return ((s + 0.055) / 1.055) ^ 2.4
end

local function Near(a, b, eps)
    if type(a) ~= "number" or type(b) ~= "number" then return false end
    return math.abs(a - b) <= (eps or 0.01)
end

local function IsPureWhite(c)
    if type(c) ~= "table" then return false end
    return (c.r or 0) >= 0.99 and (c.g or 0) >= 0.99 and (c.b or 0) >= 0.99
end

local function IsNearTransparent(c)
    if type(c) ~= "table" then return true end
    return (c.a or 0) <= 0.002
end

local function ParseColorValue(val)
    if type(val) == "string" then
        local hex = val:gsub("^%s+", ""):gsub("%s+$", ""):gsub("^#", "")
        if #hex == 6 and hex:match("^[0-9a-fA-F]+$") then
            local r = tonumber(hex:sub(1, 2), 16)
            local g = tonumber(hex:sub(3, 4), 16)
            local b = tonumber(hex:sub(5, 6), 16)
            return {
                r = SRGBByteToLinear(r),
                g = SRGBByteToLinear(g),
                b = SRGBByteToLinear(b),
                a = 1.0,
                has_alpha = false,
            }
        elseif #hex == 8 and hex:match("^[0-9a-fA-F]+$") then
            local r = tonumber(hex:sub(1, 2), 16)
            local g = tonumber(hex:sub(3, 4), 16)
            local b = tonumber(hex:sub(5, 6), 16)
            local a = tonumber(hex:sub(7, 8), 16)
            return {
                r = SRGBByteToLinear(r),
                g = SRGBByteToLinear(g),
                b = SRGBByteToLinear(b),
                a = Clamp01(a / 255.0),
                has_alpha = true,
            }
        end
    elseif type(val) == "table" then
        local r = val.r or val.R
        local g = val.g or val.G
        local b = val.b or val.B
        local a = val.a or val.A
        if type(r) == "number" and type(g) == "number" and type(b) == "number" then
            -- Allow either 0..1 linear floats OR 0..255 sRGB ints
            if r > 1.0 or g > 1.0 or b > 1.0 then
                return {
                    r = SRGBByteToLinear(r),
                    g = SRGBByteToLinear(g),
                    b = SRGBByteToLinear(b),
                    a = (type(a) == "number") and Clamp01(a > 1.0 and (a / 255.0) or a) or 1.0,
                    has_alpha = (type(a) == "number"),
                }
            end
            return {
                r = Clamp01(r),
                g = Clamp01(g),
                b = Clamp01(b),
                a = (type(a) == "number") and Clamp01(a) or 1.0,
                has_alpha = (type(a) == "number"),
            }
        end
    end
    return nil
end

local function ResolveSlotOrColor(palette, rawVal, depth, warnFn, ctxLabel)
    if rawVal == nil or rawVal == false or (depth or 0) > 6 then return nil end
    if type(rawVal) == "string" then
        local trimmed = rawVal:gsub("^%s+", ""):gsub("%s+$", "")
        if #trimmed == 0 then return nil end
        local low = trimmed:lower()
        if low == "false" or low == "off" or low == "vanilla" or low == "none" then
            return nil
        end
        if trimmed:sub(1, 1) == "@" then
            local slotName = trimmed:sub(2)
            if type(palette) == "table" then
                local direct = palette[slotName]
                if direct ~= nil then
                    return ResolveSlotOrColor(palette, direct, (depth or 0) + 1, warnFn, ctxLabel)
                end
                local fb = SLOT_FALLBACKS[slotName]
                if fb then
                    return ResolveSlotOrColor(palette, "@" .. fb, (depth or 0) + 1, warnFn, ctxLabel)
                end
            end
            if warnFn then
                warnFn(string.format("Unknown palette reference '%s'%s", trimmed, ctxLabel and (" in " .. ctxLabel) or ""))
            end
            return nil
        end
        local parsed = ParseColorValue(trimmed)
        if not parsed and warnFn then
            warnFn(string.format("Invalid color value '%s'%s (expected #RRGGBB, #RRGGBBAA, '@var', or false)",
                trimmed, ctxLabel and (" in " .. ctxLabel) or ""))
        end
        return parsed
    end
    return ParseColorValue(rawVal)
end

local function SanitizeThemeName(name)
    if type(name) ~= "string" then return "" end
    local s = name:gsub("^%s+", ""):gsub("%s+$", "")
    s = s:gsub("%.json$", "")
    if #s == 0 then return "" end
    -- Disallow path traversal or directory separators
    if s:find("[/\\:]") or s:find("..", 1, true) then
        return ""
    end
    return s
end

--------------------------------------------------------------------------------
-- Safe UE5 Reflection Readers & Verify-Fallback Writers
--------------------------------------------------------------------------------

local function ReadLinearColor(c)
    if c == nil then return nil end
    local ok, r, g, b, a = pcall(function() return c.R, c.G, c.B, c.A end)
    if ok and type(r) == "number" and type(g) == "number" and type(b) == "number" and type(a) == "number" then
        return { r = Clamp01(r), g = Clamp01(g), b = Clamp01(b), a = Clamp01(a) }
    end
    return nil
end

local function ShortName(Core, obj)
    local full = Core.GetObjFullName(obj)
    return full:match("%.([^%.]+)$") or full
end

local function ClassName(Core, obj)
    if not Core.IsValidObj(obj) then return "" end
    local ok, cls = pcall(function() return obj:GetClass() end)
    if ok and Core.IsValidObj(cls) then
        return ShortName(Core, cls)
    end
    return ""
end

local function ReadColorOverrideTag(Core, w)
    local tag = Core.SafeGet(w, "ColorOverrideTag")
    if tag == nil then return "" end
    local ok, name = pcall(function() return Core.ToLuaString(tag.TagName) end)
    if ok and type(name) == "string" and #name > 0 and name ~= "None"
        and not name:find("TrivialObject:", 1, true)
        and not name:find("PropertyNotFound", 1, true)
    then
        return name
    end
    return ""
end

local FNAME_CACHE = {}
local function GetFNameCached(name)
    local cached = FNAME_CACHE[name]
    if cached ~= nil then return cached end
    local okFn, fn = pcall(FName, name)
    local res = (okFn and fn ~= nil) and fn or name
    FNAME_CACHE[name] = res
    return res
end

local IMAGE_WRITE_MODE = nil  -- nil = probe once, "direct" = table arg works, "mutate" = mutate struct + pass back
local BORDER_WRITE_MODE = nil
local MID_WRITE_MODE = nil

local function WriteImageColor(Core, img, r, g, b, a)
    if not Core.IsValidObj(img) then return false end
    if IMAGE_WRITE_MODE == "direct" then
        return Core.SafeCall(img, "SetColorAndOpacity", { R = r, G = g, B = b, A = a })
    elseif IMAGE_WRITE_MODE == "mutate" then
        local okMut = pcall(function()
            local c = img.ColorAndOpacity
            c.R = r; c.G = g; c.B = b; c.A = a
            img:SetColorAndOpacity(c)
        end)
        return okMut
    end

    Core.SafeCall(img, "SetColorAndOpacity", { R = r, G = g, B = b, A = a })
    local cur = ReadLinearColor(Core.SafeGet(img, "ColorAndOpacity"))
    if cur and Near(cur.r, r, 0.01) and Near(cur.g, g, 0.01) and Near(cur.b, b, 0.01) and Near(cur.a, a, 0.01) then
        IMAGE_WRITE_MODE = "direct"
        return true
    end
    local okMut = pcall(function()
        local c = img.ColorAndOpacity
        c.R = r; c.G = g; c.B = b; c.A = a
        img:SetColorAndOpacity(c)
    end)
    if okMut then
        IMAGE_WRITE_MODE = "mutate"
        return true
    end
    return false
end

local function WriteBorderColor(Core, border, r, g, b, a)
    if not Core.IsValidObj(border) then return false end
    if BORDER_WRITE_MODE == "direct" then
        return Core.SafeCall(border, "SetBrushColor", { R = r, G = g, B = b, A = a })
    elseif BORDER_WRITE_MODE == "mutate" then
        local okMut = pcall(function()
            local c = border.BrushColor
            c.R = r; c.G = g; c.B = b; c.A = a
            border:SetBrushColor(c)
        end)
        return okMut
    end

    Core.SafeCall(border, "SetBrushColor", { R = r, G = g, B = b, A = a })
    local cur = ReadLinearColor(Core.SafeGet(border, "BrushColor"))
    if cur and Near(cur.r, r, 0.01) and Near(cur.g, g, 0.01) and Near(cur.b, b, 0.01) and Near(cur.a, a, 0.01) then
        BORDER_WRITE_MODE = "direct"
        return true
    end
    local okMut = pcall(function()
        local c = border.BrushColor
        c.R = r; c.G = g; c.B = b; c.A = a
        border:SetBrushColor(c)
    end)
    if okMut then
        BORDER_WRITE_MODE = "mutate"
        return true
    end
    return false
end

local function ReadSlateColor(sc)
    if sc == nil then return nil end
    local ok, spec = pcall(function() return sc.SpecifiedColor end)
    if ok and spec ~= nil then
        return ReadLinearColor(spec)
    end
    return nil
end

local function ReadRichTextColor(Core, rtb)
    if not Core.IsValidObj(rtb) then return nil end
    local ok, col = pcall(function()
        if rtb.bOverrideDefaultStyle and rtb.DefaultTextStyleOverride ~= nil then
            return ReadSlateColor(rtb.DefaultTextStyleOverride.ColorAndOpacity)
        end
        if rtb.DefaultTextStyle ~= nil then
            return ReadSlateColor(rtb.DefaultTextStyle.ColorAndOpacity)
        end
        return nil
    end)
    return ok and col or nil
end

local function WriteRichTextColor(Core, rtb, r, g, b, a)
    if not Core.IsValidObj(rtb) then return false end
    local ok = pcall(function()
        if rtb.bOverrideDefaultStyle and rtb.DefaultTextStyleOverride ~= nil then
            local dso = rtb.DefaultTextStyleOverride
            if dso.ColorAndOpacity ~= nil and dso.ColorAndOpacity.SpecifiedColor ~= nil then
                local sc = dso.ColorAndOpacity.SpecifiedColor
                sc.R = r; sc.G = g; sc.B = b; sc.A = a
                if rtb.SetDefaultTextStyle then
                    rtb:SetDefaultTextStyle(dso)
                end
            end
        else
            local dts = rtb.DefaultTextStyle
            if dts ~= nil and dts.ColorAndOpacity ~= nil and dts.ColorAndOpacity.SpecifiedColor ~= nil then
                local sc = dts.ColorAndOpacity.SpecifiedColor
                sc.R = r; sc.G = g; sc.B = b; sc.A = a
                if rtb.SetDefaultColorAndOpacity then
                    rtb:SetDefaultColorAndOpacity(dts.ColorAndOpacity)
                elseif rtb.SetDefaultTextStyle then
                    rtb:SetDefaultTextStyle(dts)
                end
            end
        end
    end)
    return ok
end

local function WriteTextBlockColor(Core, tb, r, g, b, a)
    if not Core.IsValidObj(tb) then return false end
    local ok = pcall(function()
        local co = tb.ColorAndOpacity
        if co ~= nil and co.SpecifiedColor ~= nil then
            co.SpecifiedColor.R = r
            co.SpecifiedColor.G = g
            co.SpecifiedColor.B = b
            co.SpecifiedColor.A = a
            if tb.SetColorAndOpacity then
                tb:SetColorAndOpacity(co)
            end
        end
    end)
    return ok
end

local function ReadEditableTextColor(Core, et)
    if not Core.IsValidObj(et) then return nil end
    local ok, col = pcall(function()
        local ws = et.WidgetStyle
        if ws ~= nil then return ReadSlateColor(ws.ColorAndOpacity) end
        return nil
    end)
    return ok and col or nil
end

local function WriteEditableTextColor(Core, et, r, g, b, a)
    if not Core.IsValidObj(et) then return false end
    local ok = pcall(function()
        local ws = et.WidgetStyle
        if ws ~= nil and ws.ColorAndOpacity ~= nil and ws.ColorAndOpacity.SpecifiedColor ~= nil then
            local sc = ws.ColorAndOpacity.SpecifiedColor
            sc.R = r; sc.G = g; sc.B = b; sc.A = a
            if et.SetFont and ws.Font ~= nil then
                et:SetFont(ws.Font)
            end
        end
    end)
    return ok
end

local function ReadEditableTextBoxColor(Core, etb)
    if not Core.IsValidObj(etb) then return nil end
    local ok, col = pcall(function()
        local ws = etb.WidgetStyle
        if ws ~= nil then return ReadSlateColor(ws.ForegroundColor) end
        return nil
    end)
    return ok and col or nil
end

local function WriteEditableTextBoxColor(Core, etb, r, g, b, a)
    if not Core.IsValidObj(etb) then return false end
    local ok = pcall(function()
        local ws = etb.WidgetStyle
        if ws ~= nil then
            local function SetSc(scWrap)
                if scWrap ~= nil and scWrap.SpecifiedColor ~= nil then
                    scWrap.SpecifiedColor.R = r
                    scWrap.SpecifiedColor.G = g
                    scWrap.SpecifiedColor.B = b
                    scWrap.SpecifiedColor.A = a
                end
            end
            SetSc(ws.ForegroundColor)
            SetSc(ws.FocusedForegroundColor)
            SetSc(ws.ReadOnlyForegroundColor)
            if ws.TextStyle ~= nil then
                SetSc(ws.TextStyle.ColorAndOpacity)
            end
            if etb.SetHintText and etb.HintText ~= nil then
                etb:SetHintText(etb.HintText)
            end
        end
    end)
    return ok
end

local function ComputeLinearLuminance(c)
    if not c then return 0.0 end
    return 0.2126 * (c.r or 0) + 0.7152 * (c.g or 0) + 0.0722 * (c.b or 0)
end

local function ComputeAutoContrastText(bgColor, lightFallback, darkFallback)
    local lum = ComputeLinearLuminance(bgColor)
    if lum < 0.18 then
        return lightFallback or ParseColorValue("#ECEFF4")
    end
    return darkFallback or ParseColorValue("#12141A")
end

local function ReadMidVectorParam(Core, mid, paramName)
    if not Core.IsValidObj(mid) then return nil end
    local argName = GetFNameCached(paramName)
    local okGet, val = Core.SafeCall(mid, "K2_GetVectorParameterValue", argName)
    if okGet and val ~= nil then
        return ReadLinearColor(val), val
    end
    return nil, nil
end

local function WriteMidVectorParam(Core, mid, paramName, r, g, b, a)
    if not Core.IsValidObj(mid) then return false end
    local argName = GetFNameCached(paramName)

    if MID_WRITE_MODE == "direct" then
        return Core.SafeCall(mid, "SetVectorParameterValue", argName, { R = r, G = g, B = b, A = a })
    elseif MID_WRITE_MODE == "proxy" then
        local okGet, val = Core.SafeCall(mid, "K2_GetVectorParameterValue", argName)
        if okGet and val ~= nil then
            local okSet = pcall(function()
                val.R = r; val.G = g; val.B = b; val.A = a
                mid:SetVectorParameterValue(argName, val)
            end)
            if okSet then return true end
        end
    end

    Core.SafeCall(mid, "SetVectorParameterValue", argName, { R = r, G = g, B = b, A = a })
    local cur, structProxy = ReadMidVectorParam(Core, mid, paramName)
    if cur and Near(cur.r, r, 0.01) and Near(cur.g, g, 0.01) and Near(cur.b, b, 0.01) and Near(cur.a, a, 0.01) then
        MID_WRITE_MODE = "direct"
        return true
    end

    -- Fallback: mutate native FLinearColor UStruct returned by K2_GetVectorParameterValue
    -- and pass it back to C++ SetVectorParameterValue so the GPU render proxy updates!
    if structProxy ~= nil then
        local okSet = pcall(function()
            structProxy.R = r
            structProxy.G = g
            structProxy.B = b
            structProxy.A = a
            mid:SetVectorParameterValue(argName, structProxy)
        end)
        if okSet then
            MID_WRITE_MODE = "proxy"
            return true
        end
    end

    -- Secondary fallback: mutate matching VectorParameterValues entry in-place
    local vpv = Core.SafeGet(mid, "VectorParameterValues")
    if vpv ~= nil then
        for _, entry in ipairs(Core.SnapshotTArray(vpv)) do
            if entry ~= nil then
                local okMatch, isMatch = pcall(function()
                    return Core.ToLuaString(entry.ParameterInfo.Name) == paramName
                end)
                if okMatch and isMatch then
                    local okM = pcall(function()
                        entry.ParameterValue.R = r
                        entry.ParameterValue.G = g
                        entry.ParameterValue.B = b
                        entry.ParameterValue.A = a
                        mid:SetVectorParameterValue(argName, entry.ParameterValue)
                    end)
                    if okM then
                        return true
                    end
                end
            end
        end
    end
    return false
end

--------------------------------------------------------------------------------
-- Theme Engine Instance
--------------------------------------------------------------------------------

function ThemeEngine.New(opts)
    local self = setmetatable({}, ThemeEngine)
    self.Core = opts.Core
    self.Log = opts.Log or function() end
    self.DebugLog = opts.DebugLog or function() end
    self.modDir = opts.modDir or "SplitgateMods/CustomThemes/"
    self.themesDir = self.modDir .. "themes/"
    self.getNavItemsFn = opts.getNavItemsFn

    self.themeRev = 0
    self.enabled = false
    self.activeThemeId = "vanilla"
    self.activeTheme = nil      -- compiled theme table or nil (vanilla)
    self.availableThemes = {}   -- cached list of theme IDs (scanned once at startup or on `/theme list`)

    -- O(1) caches (reset automatically when SceneRoot changes)
    self.rootAddr = ""
    self.scannedScenes = {}     -- [sceneAddr] = true (each scene walked AT MOST ONCE!)
    self.lastSceneSig = ""      -- fast O(1) signature of active scene addresses
    self.lastAppliedRev = -1

    -- Tracked live targets (keyed by unique target key so original vanilla colors are saved ONCE!)
    self.trackedTargets = {}    -- [targetKey] = targetRecord
    self.trackedOrder = {}      -- flat array of targetKeys for fast <2ms re-apply / vanilla restore

    -- Creative / The Lab Dark Mode cache
    self.labRootAddr = ""
    self.labSceneAddr = ""
    self.labLastKey = ""
    self.labTargets = {}
    self.labOrder = {}
    self.labContainers = {}
    self.labContainerSeen = {}
    self.labVisitedEntries = {}

    -- Permanent UClass capability cache (keyed by UClass address) & per-root Material parent cache
    self.classInfoCache = {}
    self.matInfoCache = {}

    return self
end

function ThemeEngine:ResetCache()
    self.rootAddr = ""
    self.scannedScenes = {}
    self.lastSceneSig = ""
    self.lastAppliedRev = -1
    self.trackedTargets = {}
    self.trackedOrder = {}
    self.labRootAddr = ""
    self.labSceneAddr = ""
    self.labLastKey = ""
    self.labTargets = {}
    self.labOrder = {}
    self.labContainers = {}
    self.labContainerSeen = {}
    self.labVisitedEntries = {}
    self.matInfoCache = {}
    self.classInfoCache = {}
    self.labCachedPal = nil
    self.labCachedPalKey = nil
end

--------------------------------------------------------------------------------
-- Theme Discovery & JSON Loading (Zero Idle Disk I/O)
--------------------------------------------------------------------------------

function ThemeEngine:ListAvailableThemes(forceRescan, allowShell)
    if not forceRescan and #self.availableThemes > 0 then
        return self.availableThemes
    end

    local found = {}
    local seen = {}
    local function AddId(id)
        local clean = SanitizeThemeName(id)
        if #clean > 0 then
            local low = clean:lower()
            if low ~= "vanilla" and low ~= "off" and not seen[low] then
                seen[low] = true
                found[#found + 1] = clean
            end
        end
    end

    -- Scan `SplitgateMods/CustomThemes/themes/*.json` via shell ONLY when explicitly requested (`/theme list`)
    -- so startup never pays a Windows `cmd.exe` spawn stall.
    if allowShell ~= false then
        local winDir = self.themesDir:gsub("/", "\\"):gsub("\\+$", "")
        local okPopen, pipe = pcall(io.popen, 'cmd /c dir /b "' .. winDir .. '\\*.json" 2>nul', "r")
        if okPopen and pipe then
            for line in pipe:lines() do
                local trimmed = self.Core.Trim(line)
                if trimmed:lower():sub(-5) == ".json" then
                    AddId(trimmed:sub(1, -6))
                end
            end
            pcall(function() pipe:close() end)
        end
    end

    -- Fast zero-shell probe for known themes + active theme
    if #found == 0 then
        for _, probe in ipairs({ "default", "reborn", "lab_dark", "dark_slate", self.activeThemeId }) do
            local clean = SanitizeThemeName(probe)
            if #clean > 0 and self.Core.FileExists(self.themesDir .. clean .. ".json") then
                AddId(clean)
            end
        end
    end

    table.sort(found, function(a, b) return a:lower() < b:lower() end)
    self.availableThemes = found
    return found
end

local SCREEN_KEYS = {
    "navigation", "home", "lobby", "weapons", "locker", "career", "settings", "social", "lab"
}
-- Legacy v1 `screens.main_menu` falls back into all FrontEnd screens that were previously grouped under main_menu
local V1_MAIN_MENU_ALIASES = {
    navigation = true,
    home = true,
    weapons = true,
    locker = true,
    career = true,
    social = true,
}
local CORE_COLOR_KEYS = { "background", "surface", "accent", "highlight", "cta", "border", "muted_border", "text", "icon", "button_text" }
local GROUP_KEYS = {
    "backdrop", "frame", "panels", "play_button", "buttons", "hover",
    "tabs", "inputs", "sliders", "progress_bars", "accents", "lists", "budget"
}

local function CollectCoreColors(src, target)
    if type(src) ~= "table" then return end
    for _, k in ipairs(CORE_COLOR_KEYS) do
        if src[k] ~= nil then
            target[k] = src[k]
        end
    end
    if type(target.background) == "string" and #target.background > 0 and target.background_translucent == nil then
        local parsed = ParseColorValue(target.background)
        if parsed and not parsed.has_alpha then
            target.background_translucent = { r = parsed.r, g = parsed.g, b = parsed.b, a = 0.40, has_alpha = true }
        else
            target.background_translucent = target.background
        end
    end
end

local function CollectPalette(src, target)
    if type(src) ~= "table" then return end
    for k, v in pairs(src) do
        if type(k) == "string" and #k > 0 and (type(v) == "string" or type(v) == "table" or v == false) then
            target[k] = v
        end
    end
    if type(target.background) == "string" and #target.background > 0 and target.background_translucent == nil then
        local parsed = ParseColorValue(target.background)
        if parsed and not parsed.has_alpha then
            target.background_translucent = { r = parsed.r, g = parsed.g, b = parsed.b, a = 0.40, has_alpha = true }
        else
            target.background_translucent = target.background
        end
    end
end

local function ShallowCopyTable(t)
    local out = {}
    if type(t) == "table" then
        for k, v in pairs(t) do out[k] = v end
    end
    return out
end

local function MergeGroups(baseGroups, layerRaw)
    local merged = {}
    for _, gk in ipairs(GROUP_KEYS) do
        local g = ShallowCopyTable(baseGroups and baseGroups[gk])
        if type(layerRaw) == "table" and type(layerRaw[gk]) == "table" then
            for k, v in pairs(layerRaw[gk]) do
                g[k] = v
            end
        end
        merged[gk] = g
    end
    return merged
end

local function IsExplicitlyDisabled(rawVal)
    if rawVal == false then return true end
    if type(rawVal) == "string" then
        local low = rawVal:gsub("^%s+", ""):gsub("%s+$", ""):lower()
        return (#low == 0 or low == "false" or low == "off" or low == "vanilla" or low == "none")
    end
    return false
end

local function CompileColorLayer(baseColors, baseGroups, baseAdv, layerRaw, protected, isV2, warnFn, screenLabel)
    local colors = ShallowCopyTable(baseColors)
    local layerOverrides = {}

    if type(layerRaw) == "table" then
        if type(layerRaw.palette) == "table" then
            CollectPalette(layerRaw.palette, layerOverrides)
        end
        CollectCoreColors(layerRaw, layerOverrides)
        if type(layerRaw.colors) == "table" then
            CollectCoreColors(layerRaw.colors, layerOverrides)
        end
        for k, v in pairs(layerOverrides) do
            colors[k] = v
        end
    end

    local groups = MergeGroups(baseGroups, layerRaw)
    local layerAdv = (type(layerRaw) == "table" and type(layerRaw.advanced) == "table") and layerRaw.advanced or nil
    local isSubScreen = (baseAdv ~= nil and layerAdv ~= baseAdv)
    local prefix = screenLabel and (screenLabel .. ".") or ""

    local function ResolveGroupOpt(groupName, key, aliasKey)
        local g = groups[groupName]
        local rawVal = g and g[key]
        local usedKey = key
        if rawVal == nil and aliasKey ~= nil then
            rawVal = g and g[aliasKey]
            usedKey = aliasKey
        end
        if rawVal == nil then
            return nil, false
        end
        if IsExplicitlyDisabled(rawVal) then
            return nil, true -- explicitly disabled -> keep vanilla
        end
        local ctx = prefix .. groupName .. "." .. usedKey
        return ResolveSlotOrColor(colors, rawVal, 0, warnFn, ctx), true
    end

    local function ResolveTextOpt(rawVal, refBg, ctx)
        if rawVal == nil or IsExplicitlyDisabled(rawVal) then
            return nil, (rawVal ~= nil)
        end
        if type(rawVal) == "string" then
            local low = rawVal:gsub("^%s+", ""):gsub("%s+$", ""):lower()
            if low == "auto" then
                local lightCol = ResolveSlotOrColor(colors, colors.text or "#ECEFF4", 0)
                local darkCol  = ParseColorValue("#12141A")
                return ComputeAutoContrastText(refBg, lightCol, darkCol), true
            end
        end
        return ResolveSlotOrColor(colors, rawVal, 0, warnFn, ctx), true
    end

    -- 1) Compile UI.Color.* tag map
    local tagColors = {}
    if not isV2 then
        -- Legacy v1: auto-populate all DEFAULT_TAG_SLOTS from `colors`
        for tag, slotOrVal in pairs(DEFAULT_TAG_SLOTS) do
            if not protected[tag] then
                local c = ResolveSlotOrColor(colors, slotOrVal, 0)
                if c then tagColors[tag] = c end
            end
        end
    end

    local function SetTag(tag, col, hasKey)
        if not hasKey or protected[tag] then return end
        if col then
            tagColors[tag] = col
        else
            tagColors[tag] = nil
        end
    end

    local function ApplyTagOverrides(tbl, ctxPrefix)
        if type(tbl) ~= "table" then return end
        for tag, slotOrVal in pairs(tbl) do
            if type(tag) == "string" and #tag > 0 and not protected[tag] then
                if IsExplicitlyDisabled(slotOrVal) then
                    tagColors[tag] = nil
                else
                    local c = ResolveSlotOrColor(colors, slotOrVal, 0, warnFn, ctxPrefix .. tag)
                    if c then tagColors[tag] = c end
                end
            end
        end
    end

    -- In v2, global `advanced.tag_overrides` acts as a base BEFORE per-screen groups so editing a screen always wins!
    if isV2 and isSubScreen and baseAdv then
        ApplyTagOverrides(baseAdv.tag_overrides, "advanced.tag_overrides.")
    end

    -- Panels tags
    local panelBgCol, hasPanelBg = ResolveGroupOpt("panels", "background")
    local panelBgTransCol, hasPanelBgTrans = ResolveGroupOpt("panels", "background_translucent")
    local panelSurfaceCol, hasPanelSurface = ResolveGroupOpt("panels", "surface")
    local panelBorderCol, hasPanelBorder = ResolveGroupOpt("panels", "border")
    local panelMutedBorderCol, hasPanelMutedBorder = ResolveGroupOpt("panels", "muted_border")
    local panelGrad1Col, hasPanelGrad1 = ResolveGroupOpt("panels", "card_gradient_1")
    local panelGrad2Col, hasPanelGrad2 = ResolveGroupOpt("panels", "card_gradient_2")

    if hasPanelBg then
        SetTag("UI.Color.Menu.Black", panelBgCol, true)
        SetTag("UI.Color.Creative.ProjectBrowser.Background", panelBgCol, true)
        if not hasPanelBgTrans then
            if panelBgCol then
                local trans = panelBgCol.has_alpha and panelBgCol
                    or { r = panelBgCol.r, g = panelBgCol.g, b = panelBgCol.b, a = 0.40, has_alpha = true }
                SetTag("UI.Color.Menu.FUI", trans, true)
                SetTag("UI.Color.Menu.DarkModeBlack", trans, true)
            else
                SetTag("UI.Color.Menu.FUI", nil, true)
                SetTag("UI.Color.Menu.DarkModeBlack", nil, true)
            end
        end
    end
    if hasPanelBgTrans then
        SetTag("UI.Color.Menu.FUI", panelBgTransCol, true)
        SetTag("UI.Color.Menu.DarkModeBlack", panelBgTransCol, true)
    end
    if hasPanelSurface then
        SetTag("UI.Color.Menu.Grey", panelSurfaceCol, true)
        SetTag("UI.Color.Creative.Generic.Background", panelSurfaceCol, true)
        SetTag("UI.Color.Creative.ProjectBrowser.Overlay", panelSurfaceCol, true)
    end
    if hasPanelBorder then
        SetTag("UI.Color.Menu.OffWhite", panelBorderCol, true)
    end
    if hasPanelMutedBorder then
        SetTag("UI.Color.Menu.LightGrey", panelMutedBorderCol, true)
    end

    local btnBgCol, hasBtnBg = ResolveGroupOpt("buttons", "background")
    if hasBtnBg and not hasPanelSurface then
        SetTag("UI.Color.Menu.Grey", btnBgCol, true)
    end

    -- Accents tags
    local accPrimary, hasAccPrimary = ResolveGroupOpt("accents", "primary")
    local accSecondary, hasAccSecondary = ResolveGroupOpt("accents", "secondary")
    local accSecBlue, hasAccSecBlue = ResolveGroupOpt("accents", "secondary_blue")
    local accCta, hasAccCta = ResolveGroupOpt("accents", "cta")
    local accFfa, hasAccFfa = ResolveGroupOpt("accents", "ffa")

    if hasAccPrimary then
        SetTag("UI.Color.Menu.Primary", accPrimary, true)
        SetTag("UI.Color.Menu.BrandBlue", accPrimary, true)
    end
    if hasAccSecondary then
        SetTag("UI.Color.Menu.Secondary", accSecondary, true)
        SetTag("UI.Color.Menu.BrandMagenta", accSecondary, true)
    end
    if hasAccSecBlue then
        SetTag("UI.Color.Menu.SecondaryBlue", accSecBlue, true)
    end
    if hasAccCta then
        SetTag("UI.Color.HUD.CTA", accCta, true)
        SetTag("UI.Color.Menu.BrandOrange", accCta, true)
    end
    if hasAccFfa then
        SetTag("UI.Color.Lobby.Management.FFA", accFfa, true)
    end

    if (not isV2) and isSubScreen and baseAdv then
        ApplyTagOverrides(baseAdv.tag_overrides, "advanced.tag_overrides.")
        for tag, slotOrVal in pairs(DEFAULT_TAG_SLOTS) do
            if not protected[tag] and type(slotOrVal) == "string" and slotOrVal:sub(1, 1) == "@" then
                if layerOverrides[slotOrVal:sub(2)] ~= nil then
                    local c = ResolveSlotOrColor(colors, slotOrVal, 0)
                    if c then tagColors[tag] = c end
                end
            end
        end
    end
    if layerAdv then ApplyTagOverrides(layerAdv.tag_overrides, prefix .. "advanced.tag_overrides.") end

    -- 2) Compile Material parameter map
    local matRules = {}
    if not isV2 then
        -- Legacy v1: auto-populate DEFAULT_MATERIAL_RULES from `colors`
        for matName, paramMap in pairs(DEFAULT_MATERIAL_RULES) do
            local compiledMap = {}
            local count = 0
            for pName, slotOrVal in pairs(paramMap) do
                if slotOrVal ~= false then
                    local c = ResolveSlotOrColor(colors, slotOrVal, 0)
                    if c then
                        compiledMap[pName] = c
                        count = count + 1
                    end
                end
            end
            if count > 0 then
                matRules[matName] = compiledMap
            end
        end
    end

    local function SetMatRule(matName, pName, col, hasKey)
        if not hasKey then return end
        if col then
            matRules[matName] = matRules[matName] or {}
            matRules[matName][pName] = col
        elseif matRules[matName] then
            matRules[matName][pName] = nil
        end
    end

    local function ApplyMatOverrides(tbl, ctxPrefix)
        if type(tbl) ~= "table" then return end
        for matName, paramMap in pairs(tbl) do
            if type(matName) == "string" and type(paramMap) == "table" then
                matRules[matName] = matRules[matName] or {}
                for pName, slotOrVal in pairs(paramMap) do
                    if IsExplicitlyDisabled(slotOrVal) then
                        matRules[matName][pName] = nil
                    else
                        local c = ResolveSlotOrColor(colors, slotOrVal, 0, warnFn, ctxPrefix .. matName .. "." .. pName)
                        if c then matRules[matName][pName] = c end
                    end
                end
            end
        end
    end

    -- In v2, global `advanced.material_overrides` is a base BEFORE per-screen groups
    if isV2 and isSubScreen and baseAdv then
        ApplyMatOverrides(baseAdv.material_overrides, "advanced.material_overrides.")
    end

    -- Backdrop materials (Settings / Lobby full-screen gradient & corner glows)
    local bdBg, hasBdBg = ResolveGroupOpt("backdrop", "background")
    local bdGradTop, hasBdGradTop = ResolveGroupOpt("backdrop", "gradient_top")
    local bdGradBot, hasBdGradBot = ResolveGroupOpt("backdrop", "gradient_bottom")
    local bdCornerGlow, hasBdCornerGlow = ResolveGroupOpt("backdrop", "corner_glow")
    local bdCornerTint, hasBdCornerTint = ResolveGroupOpt("backdrop", "corner_glow_tint")
    local bdCornerSec, hasBdCornerSec = ResolveGroupOpt("backdrop", "corner_glow_secondary")

    -- Fallback: allow panels.background / panels.gradient_top / panels.gradient_bottom to drive M_UI_GradientBG when backdrop omits them
    local panelGradTop, hasPanelGradTop = ResolveGroupOpt("panels", "gradient_top")
    local panelGradBot, hasPanelGradBot = ResolveGroupOpt("panels", "gradient_bottom")

    if hasBdBg then
        SetMatRule("M_UI_GradientBG", "BgColor", bdBg, true)
    elseif (not isV2) and hasPanelBg then
        SetMatRule("M_UI_GradientBG", "BgColor", panelBgCol, true)
    end
    if hasBdGradTop then
        SetMatRule("M_UI_GradientBG", "TopRadialColor", bdGradTop, true)
    elseif hasPanelGradTop then
        SetMatRule("M_UI_GradientBG", "TopRadialColor", panelGradTop, true)
    end
    if hasBdGradBot then
        SetMatRule("M_UI_GradientBG", "BotRadialColor", bdGradBot, true)
    elseif hasPanelGradBot then
        SetMatRule("M_UI_GradientBG", "BotRadialColor", panelGradBot, true)
    elseif (not isV2) and hasPanelBg then
        SetMatRule("M_UI_GradientBG", "BotRadialColor", panelBgCol, true)
    end
    if hasBdCornerGlow then
        SetMatRule("M_UI_CornerGlow", "Color", bdCornerGlow, true)
    end

    -- Frame materials (MainMenu Vignette)
    local frameVignette, hasFrameVignette = ResolveGroupOpt("frame", "vignette")
    if hasFrameVignette then
        SetMatRule("M_UI_CinematicVingette", "Tint", frameVignette, true)
    end

    -- Panel card gradients
    if hasPanelGrad1 then
        SetMatRule("M_UI_RoundedBoxWithMask", "Gradient Color 1", panelGrad1Col, true)
        SetMatRule("M_UI_Backgrounds", "Color 1", panelGrad1Col, true)
        SetMatRule("M_UI_Backgrounds", "Gradient Color 1", panelGrad1Col, true)
        SetMatRule("M_UI_Backgrounds", "Diagonal Linear Gradient Color", panelGrad1Col, true)
    end
    if hasPanelGrad2 then
        SetMatRule("M_UI_RoundedBoxWithMask", "Gradient Color 2", panelGrad2Col, true)
        SetMatRule("M_UI_Backgrounds", "Color 2", panelGrad2Col, true)
        SetMatRule("M_UI_Backgrounds", "Gradient Color 2", panelGrad2Col, true)
    end

    -- Standard Buttons (`WBP_Common_ButtonBase`)
    local btnPrimaryCol, hasBtnPrimary = ResolveGroupOpt("buttons", "primary", "active")
    local btnSecondaryCol, hasBtnSecondary = ResolveGroupOpt("buttons", "secondary")
    local btnOutlineCol, hasBtnOutline = ResolveGroupOpt("buttons", "outline", "border")
    local btnSecOutlineCol, hasBtnSecOutline = ResolveGroupOpt("buttons", "secondary_outline")
    local btnObliquesCol, hasBtnObliques = ResolveGroupOpt("buttons", "obliques")
    local btnPatternCol, hasBtnPattern = ResolveGroupOpt("buttons", "pattern")

    if hasBtnPrimary then
        SetMatRule("M_UI_ButtonBackground", "Primary Color", btnPrimaryCol, true)
        if not isV2 then
            SetMatRule("M_UI_PlayButtonV3", "BgColor1", btnPrimaryCol, true)
            SetMatRule("M_UI_PlayButtonV3", "BgColor3", btnPrimaryCol, true)
            SetMatRule("M_UI_ModulableRounded_Matchmaking", "BgColor1", btnPrimaryCol, true)
            SetMatRule("M_UI_ModulableRounded_Matchmaking", "BgColor3", btnPrimaryCol, true)
        end
    end
    if hasBtnBg and not isV2 then
        SetMatRule("M_UI_PlayButtonV3", "BgColor2", btnBgCol, true)
        SetMatRule("M_UI_ModulableRounded_Matchmaking", "BgColor2", btnBgCol, true)
    end
    if hasBtnSecondary then
        SetMatRule("M_UI_ButtonBackground", "Secondary Color", btnSecondaryCol, true)
    end
    if hasBtnOutline then
        SetMatRule("M_UI_ButtonBackground", "Primary Outline Color", btnOutlineCol, true)
        if not hasBtnSecOutline then
            SetMatRule("M_UI_ButtonBackground", "Secondary Outline Color", btnOutlineCol, true)
        end
    end
    if hasBtnSecOutline then
        SetMatRule("M_UI_ButtonBackground", "Secondary Outline Color", btnSecOutlineCol, true)
    end
    if hasBtnObliques then
        SetMatRule("M_UI_ButtonBackground", "Obliques Color", btnObliquesCol, true)
    end
    if hasBtnPattern then
        SetMatRule("MI_UI_RoundedButtonBasePattern", "MainColor", btnPatternCol, true)
    end

    -- Hero Play / Action Button (`M_UI_PlayButtonV3`, `M_UI_ModulableRounded_Matchmaking`, `ActionButton.Outline`)
    local pbBg1, hasPbBg1 = ResolveGroupOpt("play_button", "bg_1")
    local pbBg2, hasPbBg2 = ResolveGroupOpt("play_button", "bg_2")
    local pbBg3, hasPbBg3 = ResolveGroupOpt("play_button", "bg_3")
    local pbBrand1, hasPbBrand1 = ResolveGroupOpt("play_button", "brand_1")
    local pbBrand2, hasPbBrand2 = ResolveGroupOpt("play_button", "brand_2")
    local pbBrand3, hasPbBrand3 = ResolveGroupOpt("play_button", "brand_3")
    local pbGlow, hasPbGlow = ResolveGroupOpt("play_button", "circle_glow")
    local pbLine, hasPbLine = ResolveGroupOpt("play_button", "line")
    local pbOutline, hasPbOutline = ResolveGroupOpt("play_button", "outline")
    local pbOuter1, hasPbOuter1 = ResolveGroupOpt("play_button", "outer_outline_1")
    local pbOuter2, hasPbOuter2 = ResolveGroupOpt("play_button", "outer_outline_2")

    local function SetPlayBtnParam(pName, col, hasKey)
        if not hasKey then return end
        SetMatRule("M_UI_PlayButtonV3", pName, col, true)
        SetMatRule("M_UI_ModulableRounded_Matchmaking", pName, col, true)
    end
    SetPlayBtnParam("BgColor1", pbBg1, hasPbBg1)
    SetPlayBtnParam("BgColor2", pbBg2, hasPbBg2)
    SetPlayBtnParam("BgColor3", pbBg3, hasPbBg3)
    SetPlayBtnParam("BrandColor1", pbBrand1, hasPbBrand1)
    SetPlayBtnParam("BrandColor2", pbBrand2, hasPbBrand2)
    SetPlayBtnParam("BrandColor3", pbBrand3, hasPbBrand3)
    SetPlayBtnParam("SoftCircleColor", pbGlow, hasPbGlow)
    SetPlayBtnParam("LineColor", pbLine, hasPbLine)
    SetPlayBtnParam("OutlineColor", pbOutline, hasPbOutline)
    SetMatRule("MI_UI_PlayBtnModulableRounded_Gradiented_Outline", "MainColor", pbOuter1, hasPbOuter1)
    SetMatRule("MI_UI_PlayBtnModulableRounded_Gradiented_Outline", "Second Color", pbOuter2, hasPbOuter2)

    -- Hover Effect (`WBP_Common_HoverEffect`)
    local hoverOutline, hasHoverOutline = ResolveGroupOpt("hover", "outline")
    local hoverPattern, hasHoverPattern = ResolveGroupOpt("hover", "pattern")
    if hasHoverPattern then
        SetMatRule("MI_UI_HighlightPattern_HoverFX", "Color 1", hoverPattern, true)
        SetMatRule("MI_UI_HighlightPattern_HoverFX", "Color 2", hoverPattern, true)
        SetMatRule("MI_UI_HighlightPattern_HoverFX", "Gradient Color 1", hoverPattern, true)
        SetMatRule("MI_UI_HighlightPattern_HoverFX", "Gradient Color 2", hoverPattern, true)
    end

    -- Sliders (`M_UI_Slider`)
    local sliderBg, hasSliderBg = ResolveGroupOpt("sliders", "background")
    local sliderFill, hasSliderFill = ResolveGroupOpt("sliders", "fill")
    SetMatRule("M_UI_Slider", "Background Color", sliderBg, hasSliderBg)
    SetMatRule("M_UI_Slider", "Fill Color", sliderFill, hasSliderFill)

    -- Progress Bars (`M_UI_ProgressBar_*`)
    local progBg, hasProgBg = ResolveGroupOpt("progress_bars", "background")
    local progFill, hasProgFill = ResolveGroupOpt("progress_bars", "fill")
    local progB1, hasProgB1 = ResolveGroupOpt("progress_bars", "brand_1")
    local progB2, hasProgB2 = ResolveGroupOpt("progress_bars", "brand_2")
    local progB3, hasProgB3 = ResolveGroupOpt("progress_bars", "brand_3")
    SetMatRule("M_UI_ProgressBar_BigLevel", "BackgroundColor", progBg, hasProgBg)
    SetMatRule("M_UI_ProgressBar_BigLevel", "FillColor", progFill, hasProgFill)
    SetMatRule("M_UI_ProgressBar_BasicRounded", "BackgroundColor", progBg, hasProgBg)
    SetMatRule("M_UI_ProgressBar_BasicRounded", "FillColor", progFill, hasProgFill)
    SetMatRule("M_UI_ProgressBar_BasicRounded", "Brand Color 1", progB1, hasProgB1)
    SetMatRule("M_UI_ProgressBar_BasicRounded", "Brand Color 2", progB2, hasProgB2)
    SetMatRule("M_UI_ProgressBar_BasicRounded", "Brand Color 3", progB3, hasProgB3)

    if hasAccPrimary then
        SetMatRule("M_UI_Gradient", "Color", accPrimary, true)
    end

    if (not isV2) and isSubScreen and baseAdv then
        ApplyMatOverrides(baseAdv.material_overrides, "advanced.material_overrides.")
        for matName, paramMap in pairs(DEFAULT_MATERIAL_RULES) do
            for pName, slotOrVal in pairs(paramMap) do
                if type(slotOrVal) == "string" and slotOrVal:sub(1, 1) == "@" then
                    if layerOverrides[slotOrVal:sub(2)] ~= nil then
                        local c = ResolveSlotOrColor(colors, slotOrVal, 0)
                        if c then
                            matRules[matName] = matRules[matName] or {}
                            matRules[matName][pName] = c
                        end
                    end
                end
            end
        end
    end
    if layerAdv then ApplyMatOverrides(layerAdv.material_overrides, prefix .. "advanced.material_overrides.") end

    -- 3) Tabs, Button Text/Icon, Inputs, Section Titles, Side Text & Resolved Group Palette
    local tabActiveBg, hasTabActiveBg = ResolveGroupOpt("tabs", "active_background")
    local tabInactiveBg, hasTabInactiveBg = ResolveGroupOpt("tabs", "inactive_background")
    local navSelected = tabActiveBg
    local navDefault = tabInactiveBg
    if not hasTabActiveBg then
        local fallbackSel = (layerAdv and layerAdv.nav_selected)
            or (baseAdv and baseAdv.nav_selected)
            or ((not isV2) and "@accent" or nil)
        navSelected = ResolveSlotOrColor(colors, fallbackSel, 0)
    end
    if not hasTabInactiveBg then
        local fallbackDef = (layerAdv and layerAdv.nav_default)
            or (baseAdv and baseAdv.nav_default)
            or ((not isV2) and "@surface" or nil)
        navDefault = ResolveSlotOrColor(colors, fallbackDef, 0)
    end

    local refBtnBg = (matRules.M_UI_ButtonBackground and matRules.M_UI_ButtonBackground["Primary Color"])
        or btnBgCol
        or ResolveSlotOrColor(colors, "@accent", 0)
        or ResolveSlotOrColor(colors, "@background", 0)
    local rawBtnText = (groups.buttons and groups.buttons.text ~= nil) and groups.buttons.text or colors.button_text
    local buttonText = ResolveTextOpt(rawBtnText, refBtnBg, prefix .. "buttons.text")

    local buttonIcon = ResolveGroupOpt("buttons", "icon")
    local inputBg    = ResolveGroupOpt("inputs", "background")
    local inputText  = ResolveGroupOpt("inputs", "text")
    local inputIcon  = ResolveGroupOpt("inputs", "icon")

    local labText = nil
    if type(colors.text) == "string" and #colors.text > 0 then
        labText = ResolveSlotOrColor(colors, colors.text, 0)
    end

    local refTabBg = ResolveGroupOpt("tabs", "background")
        or tabActiveBg
        or navSelected
        or ResolveSlotOrColor(colors, "@accent", 0)
    local rawTabText = groups.tabs and groups.tabs.text
    local tabText = ResolveTextOpt(rawTabText, refTabBg, prefix .. "tabs.text")

    local rawSectionTitle = groups.panels and groups.panels.title_text
    local sectionTitleText = ResolveTextOpt(rawSectionTitle, panelBgCol or ResolveSlotOrColor(colors, "@background", 0), prefix .. "panels.title_text")

    local rawSideText = groups.frame and groups.frame.side_text
    local sideText = ResolveTextOpt(rawSideText, ResolveSlotOrColor(colors, "@background", 0), prefix .. "frame.side_text")

    local iconColor = nil
    if type(colors.icon) == "string" and #colors.icon > 0 then
        iconColor = ResolveSlotOrColor(colors, colors.icon, 0)
    end

    -- Pre-resolve all grouped slots once for O(1) Lab & FrontEnd lookup
    local resolvedGroups = {
        backdrop = {
            background            = bdBg,
            gradient_top          = bdGradTop,
            gradient_bottom       = bdGradBot,
            corner_glow           = bdCornerGlow,
            corner_glow_tint      = bdCornerTint,
            corner_glow_secondary = bdCornerSec,
        },
        frame = {
            vignette  = frameVignette,
            side_text = sideText,
        },
        panels = {
            background             = panelBgCol,
            background_translucent = panelBgTransCol,
            surface                = panelSurfaceCol,
            header                 = ResolveGroupOpt("panels", "header"),
            border                 = panelBorderCol,
            muted_border           = panelMutedBorderCol,
            title_text             = sectionTitleText,
            gradient_top           = panelGradTop,
            gradient_bottom        = panelGradBot,
            card_gradient_1        = panelGrad1Col,
            card_gradient_2        = panelGrad2Col,
        },
        buttons = {
            background        = btnBgCol,
            primary           = btnPrimaryCol,
            active            = btnPrimaryCol,
            secondary         = btnSecondaryCol,
            outline           = btnOutlineCol,
            border            = btnOutlineCol,
            secondary_outline = btnSecOutlineCol,
            obliques          = btnObliquesCol,
            pattern           = btnPatternCol,
            text              = buttonText,
            icon              = buttonIcon,
            active_icon       = ResolveGroupOpt("buttons", "active_icon"),
            gradient_1        = ResolveGroupOpt("buttons", "gradient_1"),
            gradient_2        = ResolveGroupOpt("buttons", "gradient_2"),
        },
        hover = {
            outline = hoverOutline,
            pattern = hoverPattern,
        },
        tabs = {
            active_background   = tabActiveBg,
            inactive_background = tabInactiveBg,
            background          = ResolveGroupOpt("tabs", "background"),
            text                = tabText,
        },
        inputs = {
            background = inputBg,
            text       = inputText,
            icon       = inputIcon,
        },
        lists = {
            text                  = ResolveGroupOpt("lists", "text"),
            icon                  = ResolveGroupOpt("lists", "icon"),
            selected_background   = ResolveGroupOpt("lists", "selected_background"),
            selected_border       = ResolveGroupOpt("lists", "selected_border"),
            tile_label_background = ResolveGroupOpt("lists", "tile_label_background"),
            tile_label_text       = ResolveGroupOpt("lists", "tile_label_text"),
        },
        budget = {
            background     = ResolveGroupOpt("budget", "background"),
            bar_background = ResolveGroupOpt("budget", "bar_background"),
            bar_fill       = ResolveGroupOpt("budget", "bar_fill"),
            bar_tip        = ResolveGroupOpt("budget", "bar_tip"),
            title_text     = ResolveGroupOpt("budget", "title_text"),
            value_text     = ResolveGroupOpt("budget", "value_text"),
        },
    }

    return {
        enabled = true,
        isV2 = isV2,
        colorsRaw = colors,
        groupsRaw = groups,
        groups = resolvedGroups,
        protected = protected,
        tagColors = tagColors,
        matRules = matRules,
        navSelected = navSelected,
        navDefault = navDefault,
        buttonText = buttonText,
        buttonIcon = buttonIcon,
        tabText = tabText,
        sectionTitleText = sectionTitleText,
        sideText = sideText,
        inputBg = inputBg,
        inputText = inputText,
        inputIcon = inputIcon,
        hoverOutline = hoverOutline,
        hasHoverOutline = hasHoverOutline,
        hoverPattern = hoverPattern,
        hasHoverPattern = hasHoverPattern,
        cornerGlowTint = bdCornerTint,
        hasCornerGlowTint = hasBdCornerTint,
        cornerGlowSecondary = bdCornerSec,
        hasCornerGlowSecondary = hasBdCornerSec,
        labText = labText,
        iconColor = iconColor,
    }
end

function ThemeEngine:CompileTheme(themeId, raw)
    local protected = {}
    for k, v in pairs(DEFAULT_PROTECTED_TAGS) do
        protected[k] = v
    end
    local rootAdv = (type(raw.advanced) == "table") and raw.advanced or nil
    if rootAdv and type(rootAdv.protected_tags) == "table" then
        for _, tag in ipairs(rootAdv.protected_tags) do
            if type(tag) == "string" and #tag > 0 then
                protected[tag] = true
            end
        end
    end

    local schemaVer = tonumber(raw.schema_version) or 1
    local isV2 = (schemaVer >= 2) or (type(raw.palette) == "table" and type(raw.colors) ~= "table")

    local warnCount = 0
    local function Warn(msg)
        warnCount = warnCount + 1
        if warnCount <= 12 then
            self.Log("WARNING [" .. tostring(themeId) .. "]: " .. tostring(msg))
        end
    end

    -- Build shared base layer:
    --   - In v2: `raw.palette` + optional `raw.defaults` (and root-level groups if provided)
    --   - In v1: `raw.colors` + root-level groups
    local baseInput = raw
    if isV2 and type(raw.defaults) == "table" then
        baseInput = ShallowCopyTable(raw.defaults)
        if type(raw.palette) == "table" then
            baseInput.palette = ShallowCopyTable(raw.palette)
            if type(raw.defaults.palette) == "table" then
                for k, v in pairs(raw.defaults.palette) do baseInput.palette[k] = v end
            end
        end
        if rootAdv and baseInput.advanced == nil then
            baseInput.advanced = rootAdv
        end
    end

    local globalLayer = CompileColorLayer({}, nil, rootAdv, baseInput, protected, isV2, Warn, "defaults")

    -- Compile per-screen layers ONCE at load time (0.00ms runtime overhead!)
    local screens = {}
    local rawScreens = (type(raw.screens) == "table") and raw.screens or nil
    local legacyMainMenuSpec = rawScreens and rawScreens.main_menu
    local compiledLegacyMainMenu = nil
    if legacyMainMenuSpec == false then
        compiledLegacyMainMenu = { enabled = false }
    elseif type(legacyMainMenuSpec) == "table" then
        if legacyMainMenuSpec.enabled == false then
            compiledLegacyMainMenu = { enabled = false }
        else
            compiledLegacyMainMenu = CompileColorLayer(
                globalLayer.colorsRaw, globalLayer.groupsRaw, rootAdv,
                legacyMainMenuSpec, protected, isV2, Warn, "screens.main_menu")
        end
    end

    for _, sk in ipairs(SCREEN_KEYS) do
        local spec = rawScreens and rawScreens[sk]
        if spec == nil and V1_MAIN_MENU_ALIASES[sk] and compiledLegacyMainMenu ~= nil then
            screens[sk] = compiledLegacyMainMenu
        elseif spec == false then
            screens[sk] = { enabled = false }
        elseif spec == nil or spec == true then
            screens[sk] = globalLayer
        elseif type(spec) == "table" then
            if spec.enabled == false then
                screens[sk] = { enabled = false }
            else
                screens[sk] = CompileColorLayer(
                    globalLayer.colorsRaw, globalLayer.groupsRaw, rootAdv,
                    spec, protected, isV2, Warn, "screens." .. sk)
            end
        else
            screens[sk] = globalLayer
        end
    end

    -- Keep `screens.main_menu` alias populated for any external inspection/compat
    screens.main_menu = compiledLegacyMainMenu or screens.home or globalLayer

    if warnCount > 12 then
        self.Log(string.format("WARNING [%s]: ...and %d more color warning(s) suppressed.", tostring(themeId), warnCount - 12))
    end

    return {
        id = themeId,
        name = tostring(raw.name or themeId),
        author = tostring(raw.author or ""),
        schema_version = schemaVer,
        isV2 = isV2,
        protected = protected,
        tagColors = globalLayer.tagColors,
        matRules = globalLayer.matRules,
        navSelected = globalLayer.navSelected,
        navDefault = globalLayer.navDefault,
        buttonText = globalLayer.buttonText,
        buttonIcon = globalLayer.buttonIcon,
        labText = globalLayer.labText,
        screens = screens,
        assets = (type(raw.assets) == "table") and raw.assets or {},
    }
end

function ThemeEngine:LoadTheme(themeName, enabled)
    local prevRev = self.themeRev
    self.themeRev = prevRev + 1
    self.lastAppliedRev = -1

    local cleanId = SanitizeThemeName(tostring(themeName or "vanilla"))
    local low = cleanId:lower()
    if enabled == false or #cleanId == 0 or low == "vanilla" or low == "off" then
        self.enabled = false
        self.activeThemeId = "vanilla"
        self.activeTheme = nil
        self.Log("Theme set to 'vanilla' (stock UI colors).")
        return true, "vanilla"
    end

    local path = self.themesDir .. cleanId .. ".json"
    if not self.Core.FileExists(path) then
        self.enabled = false
        self.activeThemeId = "vanilla"
        self.activeTheme = nil
        self.Log("WARNING: Theme file not found: " .. path .. " -> falling back to vanilla.")
        return false, "Theme '" .. cleanId .. "' not found (" .. path .. ")."
    end

    local raw, err = self.Core.ReadJsonFile(path)
    if type(raw) ~= "table" then
        self.enabled = false
        self.activeThemeId = "vanilla"
        self.activeTheme = nil
        self.Log("WARNING: Failed to parse theme '" .. cleanId .. "': " .. tostring(err) .. " -> falling back to vanilla.")
        return false, "Malformed JSON in theme '" .. cleanId .. "': " .. tostring(err)
    end

    self.activeTheme = self:CompileTheme(cleanId, raw)
    self.activeThemeId = cleanId
    self.enabled = true
    self.Log(string.format("Loaded theme '%s' (%s by %s, schema v%d).",
        cleanId,
        self.activeTheme.name,
        (#self.activeTheme.author > 0) and self.activeTheme.author or "unknown",
        self.activeTheme.schema_version))
    return true, self.activeTheme.name
end

--------------------------------------------------------------------------------
-- Target Registration & Apply / Vanilla Restore
--------------------------------------------------------------------------------

function ThemeEngine:RegisterTarget(key, rec)
    if self.trackedTargets[key] ~= nil then
        return self.trackedTargets[key]
    end
    self.trackedTargets[key] = rec
    self.trackedOrder[#self.trackedOrder + 1] = key
    return rec
end

function ThemeEngine:ResolveColorForTarget(rec, theme)
    if not theme then return nil end
    local layer = (theme.screens and theme.screens[rec.screen or "home"]) or theme
    if not layer or layer.enabled == false then return nil end

    if rec.kind == "image_color" or rec.kind == "border_color" then
        if rec.role == "nav_selected" then
            return layer.navSelected
        elseif rec.role == "nav_default" then
            return layer.navDefault
        elseif rec.role == "button_icon" then
            if layer.buttonIcon then return layer.buttonIcon end
            if rec.tag and #rec.tag > 0 and not layer.protected[rec.tag] then
                return layer.tagColors[rec.tag]
            end
            return nil
        elseif rec.role == "input_bg" then
            if layer.inputBg then return layer.inputBg end
            if rec.tag and #rec.tag > 0 and not layer.protected[rec.tag] then
                return layer.tagColors[rec.tag]
            end
            return nil
        elseif rec.role == "input_icon" then
            if layer.inputIcon then return layer.inputIcon end
            if rec.tag and #rec.tag > 0 and not layer.protected[rec.tag] then
                return layer.tagColors[rec.tag]
            end
            return nil
        elseif rec.role == "hover_outline" then
            if layer.hasHoverOutline then return layer.hoverOutline end
            if rec.tag and #rec.tag > 0 and not layer.protected[rec.tag] then
                return layer.tagColors[rec.tag]
            end
            return nil
        elseif rec.role == "hover_pattern" then
            if layer.hasHoverPattern then return layer.hoverPattern end
            if rec.tag and #rec.tag > 0 and not layer.protected[rec.tag] then
                return layer.tagColors[rec.tag]
            end
            return nil
        elseif rec.role == "backdrop_corner_glow" then
            if layer.hasCornerGlowTint then return layer.cornerGlowTint end
            if rec.tag and #rec.tag > 0 and not layer.protected[rec.tag] then
                return layer.tagColors[rec.tag]
            end
            return nil
        elseif rec.role == "backdrop_corner_glow_secondary" then
            if layer.hasCornerGlowSecondary then return layer.cornerGlowSecondary end
            return nil
        elseif rec.tag and #rec.tag > 0 then
            if layer.protected[rec.tag] then return nil end
            return layer.tagColors[rec.tag]
        end
        return nil
    elseif rec.kind == "mid_param" then
        -- Priority: parent MIC override -> master Material rule -> exact material name
        local c = nil
        if rec.parentMat and layer.matRules[rec.parentMat] then
            c = layer.matRules[rec.parentMat][rec.param]
        end
        if not c and rec.masterMat and layer.matRules[rec.masterMat] then
            c = layer.matRules[rec.masterMat][rec.param]
        end
        if not c and rec.matName and layer.matRules[rec.matName] then
            c = layer.matRules[rec.matName][rec.param]
        end
        return c
    elseif rec.kind == "richtext_color" or rec.kind == "textblock_color" then
        if rec.role == "tab_text" then
            return layer.tabText
        elseif rec.role == "button_text" then
            return layer.buttonText
        elseif rec.role == "section_title" then
            return layer.sectionTitleText
        elseif rec.role == "side_text" then
            return layer.sideText
        end
        return nil
    elseif rec.kind == "editable_text_color" or rec.kind == "editable_textbox_color" then
        if rec.role == "input_text" then
            return layer.inputText
        end
        return nil
    end
    return nil
end

function ThemeEngine:ApplySingleTarget(rec, theme)
    local Core = self.Core
    if rec.appliedRev == self.themeRev then return false end
    if not Core.IsValidObj(rec.obj) then return false end

    local desired = nil
    if theme then
        desired = self:ResolveColorForTarget(rec, theme)
    end

    if desired then
        local a = desired.has_alpha and desired.a or (rec.orig and rec.orig.a or 1.0)
        if rec.modified and rec.appliedR ~= nil
            and Near(rec.appliedR, desired.r, 0.002)
            and Near(rec.appliedG, desired.g, 0.002)
            and Near(rec.appliedB, desired.b, 0.002)
            and Near(rec.appliedA, a, 0.002)
        then
            rec.appliedRev = self.themeRev
            return false
        end
        local okW = false
        if rec.kind == "image_color" then
            okW = WriteImageColor(Core, rec.obj, desired.r, desired.g, desired.b, a)
        elseif rec.kind == "border_color" then
            okW = WriteBorderColor(Core, rec.obj, desired.r, desired.g, desired.b, a)
        elseif rec.kind == "mid_param" then
            okW = WriteMidVectorParam(Core, rec.obj, rec.param, desired.r, desired.g, desired.b, a)
        elseif rec.kind == "richtext_color" then
            okW = WriteRichTextColor(Core, rec.obj, desired.r, desired.g, desired.b, a)
        elseif rec.kind == "textblock_color" then
            okW = WriteTextBlockColor(Core, rec.obj, desired.r, desired.g, desired.b, a)
        elseif rec.kind == "editable_text_color" then
            okW = WriteEditableTextColor(Core, rec.obj, desired.r, desired.g, desired.b, a)
        elseif rec.kind == "editable_textbox_color" then
            okW = WriteEditableTextBoxColor(Core, rec.obj, desired.r, desired.g, desired.b, a)
        end
        if okW then
            rec.modified = true
            rec.appliedRev = self.themeRev
            rec.appliedR, rec.appliedG, rec.appliedB, rec.appliedA = desired.r, desired.g, desired.b, a
            return true
        end
        return false
    else
        -- Restore original vanilla color ONLY if we previously modified this target
        if not rec.modified or not rec.orig then
            rec.appliedRev = self.themeRev
            return false
        end
        local o = rec.orig
        local okW = false
        if rec.kind == "image_color" then
            okW = WriteImageColor(Core, rec.obj, o.r, o.g, o.b, o.a)
        elseif rec.kind == "border_color" then
            okW = WriteBorderColor(Core, rec.obj, o.r, o.g, o.b, o.a)
        elseif rec.kind == "mid_param" then
            okW = WriteMidVectorParam(Core, rec.obj, rec.param, o.r, o.g, o.b, o.a)
        elseif rec.kind == "richtext_color" then
            okW = WriteRichTextColor(Core, rec.obj, o.r, o.g, o.b, o.a)
        elseif rec.kind == "textblock_color" then
            okW = WriteTextBlockColor(Core, rec.obj, o.r, o.g, o.b, o.a)
        elseif rec.kind == "editable_text_color" then
            okW = WriteEditableTextColor(Core, rec.obj, o.r, o.g, o.b, o.a)
        elseif rec.kind == "editable_textbox_color" then
            okW = WriteEditableTextBoxColor(Core, rec.obj, o.r, o.g, o.b, o.a)
        end
        if okW then
            rec.modified = false
            rec.appliedRev = self.themeRev
            rec.appliedR, rec.appliedG, rec.appliedB, rec.appliedA = nil, nil, nil, nil
            return true
        end
        return false
    end
end

function ThemeEngine:ReapplyAllTracked()
    local theme = self.enabled and self.activeTheme or nil
    local changed = 0
    local aliveOrder = {}
    local Core = self.Core

    for _, key in ipairs(self.trackedOrder) do
        local rec = self.trackedTargets[key]
        if rec and Core.IsValidObj(rec.obj) then
            aliveOrder[#aliveOrder + 1] = key
            if self:ApplySingleTarget(rec, theme) then
                changed = changed + 1
            end
        else
            self.trackedTargets[key] = nil
        end
    end
    self.trackedOrder = aliveOrder
    return changed
end

--------------------------------------------------------------------------------
-- One-Time Per-Scene Widget & Material Discovery (ZERO idle tree scans!)
--------------------------------------------------------------------------------

-- Pure O(1) UClass ancestry walk via GetSuperStruct() (ZERO GUObjectArray scan unlike UObject:IsA(string)!)
local function BuildClassAncestrySet(Core, cls)
    local names = {}
    local firstShort = ""
    local cur = cls
    local depth = 0
    while Core.IsValidObj(cur) and depth < 20 do
        local okN, n = pcall(function() return cur:GetFName():ToString() end)
        if not okN or type(n) ~= "string" or #n == 0 or n == "None" then
            n = ShortName(Core, cur)
        end
        if depth == 0 then firstShort = n end
        if #n > 0 then
            names[n] = true
            if n == "Widget" or n == "Object" or n == "MaterialInterface" then
                break
            end
        end
        local okSup, sup = pcall(function() return cur:GetSuperStruct() end)
        if okSup and Core.IsValidObj(sup) and sup ~= cur then
            cur = sup
            depth = depth + 1
        else
            break
        end
    end
    return names, firstShort
end

local function IsClassMaterialInstance(Core, obj)
    local okCls, cls = pcall(function() return obj:GetClass() end)
    if not okCls or not Core.IsValidObj(cls) then return false, false, false end
    local names = BuildClassAncestrySet(Core, cls)
    return names["MaterialInstance"] == true,
        names["MaterialInstanceDynamic"] == true,
        names["MaterialInstanceConstant"] == true
end

local function GetMasterAndParentMaterial(Core, mat)
    local matName = ShortName(Core, mat)
    local parent = Core.SafeGet(mat, "Parent")
    local parentName = Core.IsValidObj(parent) and ShortName(Core, parent) or nil
    local masterName = parentName or matName
    local cur = parent
    local depth = 0
    while Core.IsValidObj(cur) and depth < 4 do
        masterName = ShortName(Core, cur)
        local isMI = IsClassMaterialInstance(Core, cur)
        if isMI then
            depth = depth + 1
            cur = Core.SafeGet(cur, "Parent")
        else
            break
        end
    end
    return matName, parentName, masterName
end

function ThemeEngine:GetWidgetClassInfo(w)
    local Core = self.Core
    local okCls, cls = pcall(function() return w:GetClass() end)
    if not okCls or not Core.IsValidObj(cls) then return nil end
    local clsAddr = Core.GetAddressKey(cls)
    local cached = self.classInfoCache[clsAddr]
    if cached ~= nil then return cached end

    local names, clsShort = BuildClassAncestrySet(Core, cls)
    local isImage = names["Image"] == true
    local isBorder = (not isImage) and (names["Border"] == true)
    local isRichText = names["RichTextBlock"] == true
    local isTextBlock = (not isRichText) and (names["TextBlock"] == true)
    local isPanel = names["PanelWidget"] == true
    local isUserWidget = names["UserWidget"] == true
    local isButton = (names["CommonButtonBase"] == true) or (names["Button"] == true)

    cached = {
        clsShort = clsShort,
        isUserWidget = isUserWidget,
        isScene = names["UI1047Scene"] == true,
        isImage = isImage,
        is1047Image = names["UI1047Image"] == true,
        isBorder = isBorder,
        is1047Border = names["UI1047Border"] == true,
        isRichText = isRichText,
        isTextBlock = isTextBlock,
        isEditableText = names["EditableText"] == true,
        isEditableTextBox = (names["EditableTextBox"] == true) or (names["MultiLineEditableTextBox"] == true),
        isExpandableArea = names["ExpandableArea"] == true,
        isPanel = isPanel,
        isContent = names["ContentWidget"] == true,
        isDynEntry = names["DynamicEntryBoxBase"] == true,
        isListView = names["ListViewBase"] == true,
        isGakClass = clsShort:find("wbp_GakElement", 1, true) ~= nil,
        isTabClass = clsShort:find("Tab", 1, true) ~= nil and clsShort:find("PlayTab", 1, true) == nil,
        isBtnClass = isButton or (clsShort:find("Button", 1, true) ~= nil and clsShort:find("HoverEffect", 1, true) == nil),
        isHoverEffectClass = clsShort:find("HoverEffect", 1, true) ~= nil,
        isSectionTitleClass = (clsShort:find("SectionTitle", 1, true) ~= nil) or (clsShort:find("LobbyTeamContainer", 1, true) ~= nil),
        isSideDetailsClass = clsShort:find("SideDetails", 1, true) ~= nil,
        isSettingsBgClass = clsShort:find("Settings_MainBackground", 1, true) ~= nil,
    }
    self.classInfoCache[clsAddr] = cached
    return cached
end

function ThemeEngine:GetMaterialInfoCached(matObj)
    local Core = self.Core
    local matAddr = Core.GetAddressKey(matObj)
    local cached = self.matInfoCache[matAddr]
    if cached ~= nil then
        return cached
    end
    local _, isMID, isMIC = IsClassMaterialInstance(Core, matObj)
    if not isMID and not isMIC then
        cached = { valid = false }
    else
        local matName, parentName, masterName = GetMasterAndParentMaterial(Core, matObj)
        cached = {
            valid = true,
            isMID = isMID,
            isMIC = isMIC,
            matName = matName,
            parentName = parentName,
            masterName = masterName,
        }
    end
    self.matInfoCache[matAddr] = cached
    return cached
end

local function ClassifySceneScreen(clsShort)
    if type(clsShort) ~= "string" then return "home" end
    if clsShort == "WBP_S_MainMenu_C" then
        return "navigation"
    elseif clsShort:find("Settings", 1, true) ~= nil
        or clsShort:find("InputMapping", 1, true) ~= nil
        or clsShort:find("InGameOptions", 1, true) ~= nil
    then
        return "settings"
    elseif clsShort:find("CreativeUI", 1, true) ~= nil then
        return "lab"
    elseif clsShort:find("Lobby", 1, true) ~= nil
        or clsShort:find("MapBrowser", 1, true) ~= nil
        or clsShort:find("ProjectBrowser", 1, true) ~= nil
    then
        return "lobby"
    elseif clsShort:find("Weapons", 1, true) ~= nil
        or clsShort:find("Loadout", 1, true) ~= nil
    then
        return "weapons"
    elseif clsShort:find("Locker", 1, true) ~= nil then
        return "locker"
    elseif clsShort:find("Career", 1, true) ~= nil
        or clsShort:find("Leaderboard", 1, true) ~= nil
        or clsShort:find("Challenge", 1, true) ~= nil
        or clsShort:find("Progression", 1, true) ~= nil
    then
        return "career"
    elseif clsShort:find("Social", 1, true) ~= nil then
        return "social"
    end
    return "home"
end

function ThemeEngine:RegisterMaterialTargets(widgetObj, isImage, matObj, theme, screenKey)
    local Core = self.Core
    if not Core.IsValidObj(matObj) then return 0 end

    local mi = self:GetMaterialInfoCached(matObj)
    if not mi or not mi.valid then return 0 end
    local isMIC = mi.isMIC
    local matName, parentName, masterName = mi.matName, mi.parentName, mi.masterName

    local layer = (theme and theme.screens and theme.screens[screenKey or "home"]) or theme

    -- Determine which material parameter names are relevant for this material
    local paramSet = {}
    local hasAnyRule = false
    local hasActiveLayerRule = false
    local function MergeParamKeys(tbl, isActiveLayer)
        if type(tbl) ~= "table" then return end
        for pName, val in pairs(tbl) do
            if not isActiveLayer or val ~= nil then
                paramSet[pName] = true
                hasAnyRule = true
                if isActiveLayer and val ~= nil then
                    hasActiveLayerRule = true
                end
            end
        end
    end
    MergeParamKeys(DEFAULT_MATERIAL_RULES[parentName], false)
    MergeParamKeys(DEFAULT_MATERIAL_RULES[masterName], false)
    MergeParamKeys(DEFAULT_MATERIAL_RULES[matName], false)
    if layer and type(layer.matRules) == "table" then
        MergeParamKeys(layer.matRules[parentName], true)
        MergeParamKeys(layer.matRules[masterName], true)
        MergeParamKeys(layer.matRules[matName], true)
    end
    if not hasAnyRule then return 0 end

    local targetMid = matObj
    if isMIC then
        -- Only promote whitelisted backdrop/gradient MICs to a per-widget MID when the active screen actually themes them!
        if not hasActiveLayerRule then return 0 end
        local canPromote = isImage and (PROMOTABLE_MIC_MASTERS[masterName] or PROMOTABLE_MIC_NAMES[matName] or PROMOTABLE_MIC_NAMES[parentName])
        if not canPromote then return 0 end
        local okDyn, dynMat = Core.SafeCall(widgetObj, "GetDynamicMaterial")
        local dynIsMID = false
        if okDyn and Core.IsValidObj(dynMat) then
            local _, isMidCls = IsClassMaterialInstance(Core, dynMat)
            dynIsMID = (isMidCls == true)
        end
        if not dynIsMID then
            return 0
        end
        targetMid = dynMat
        -- Keep parentName/masterName from the MIC we promoted from
        parentName = matName
    end

    local midAddr = Core.GetAddressKey(targetMid)
    local applied = 0

    for pName, _ in pairs(paramSet) do
        local key = "mid:" .. midAddr .. ":" .. pName
        local rec = self.trackedTargets[key]
        if not rec then
            local orig = ReadMidVectorParam(Core, targetMid, pName)
            if orig then
                -- Guard: on M_UI_Backgrounds, white (#FFFFFF) Gradient Color 1/2 is a neutral tint mask
                -- (its real color comes from ColorOverrideTag on the UI1047Image) — leave white masks alone!
                local skipWhiteMask = (masterName == "M_UI_Backgrounds" and IsPureWhite(orig))
                if not skipWhiteMask then
                    rec = self:RegisterTarget(key, {
                        kind = "mid_param",
                        screen = screenKey or "home",
                        obj = targetMid,
                        param = pName,
                        matName = matName,
                        parentMat = parentName,
                        masterMat = masterName,
                        orig = orig,
                        modified = false,
                    })
                end
            end
        end
        if rec and theme then
            if self:ApplySingleTarget(rec, theme) then
                applied = applied + 1
            end
        end
    end

    return applied
end

function ThemeEngine:ScanSceneOnce(sceneObj, theme)
    local Core = self.Core
    if not Core.IsValidObj(sceneObj) or Core.IsTemplateWidget(sceneObj) then return 0 end

    local sceneCi = self:GetWidgetClassInfo(sceneObj)
    local screenKey = ClassifySceneScreen(sceneCi and sceneCi.clsShort or "")
    local screenLayer = (theme and theme.screens and theme.screens[screenKey]) or theme
    -- Fast 0.00ms skip if this screen is explicitly disabled in the active theme!
    if screenLayer and screenLayer.enabled == false then
        return 0
    end

    local sAddr = Core.GetAddressKey(sceneObj)
    if self.scannedScenes[sAddr] then return 0 end
    self.scannedScenes[sAddr] = true

    local seenW = {}
    local visitedCount = 0
    local applied = 0

    local function Visit(w, depth, inButton, inTab, inHover, inSectionTitle, inSideDetails, inSettingsBg)
        if depth > 14 or not Core.IsValidObj(w) then return end
        local wAddr = Core.GetAddressKey(w)
        if seenW[wAddr] then return end
        seenW[wAddr] = true
        visitedCount = visitedCount + 1

        local ci = self:GetWidgetClassInfo(w)
        if not ci or ci.isGakClass then return end

        local childInTab = inTab or ci.isTabClass
        local childInButton = inButton or ci.isBtnClass
        local childInHover = inHover or ci.isHoverEffectClass
        local childInSectionTitle = inSectionTitle or ci.isSectionTitleClass
        local childInSideDetails = inSideDetails or ci.isSideDetailsClass
        local childInSettingsBg = inSettingsBg or ci.isSettingsBgClass

        if ci.isRichText or ci.isTextBlock then
            local role = nil
            local keyPrefix = nil
            if childInTab then
                role = "tab_text"; keyPrefix = "tabtxt:"
            elseif childInButton then
                role = "button_text"; keyPrefix = "btntxt:"
            elseif childInSideDetails then
                role = "side_text"; keyPrefix = "sidetxt:"
            elseif childInSectionTitle then
                local sName = ShortName(Core, w)
                if sName == "Title" or sName == "Text_Title" or sName:find("Title", 1, true) ~= nil then
                    role = "section_title"; keyPrefix = "sectxt:"
                end
            end

            if role ~= nil then
                local key = keyPrefix .. wAddr
                local rec = self.trackedTargets[key]
                if not rec then
                    local orig = nil
                    if ci.isRichText then
                        orig = ReadRichTextColor(Core, w)
                            or { r = 1.0, g = 1.0, b = 1.0, a = 1.0 }
                    else
                        orig = ReadSlateColor(Core.SafeGet(w, "ColorAndOpacity"))
                            or { r = 1.0, g = 1.0, b = 1.0, a = 1.0 }
                    end
                    rec = self:RegisterTarget(key, {
                        kind = ci.isRichText and "richtext_color" or "textblock_color",
                        screen = screenKey,
                        role = role,
                        obj = w,
                        orig = orig,
                        modified = false,
                    })
                end
                local wantsApply = (role == "tab_text" and screenLayer and screenLayer.tabText)
                    or (role == "button_text" and screenLayer and screenLayer.buttonText)
                    or (role == "section_title" and screenLayer and screenLayer.sectionTitleText)
                    or (role == "side_text" and screenLayer and screenLayer.sideText)
                if rec and wantsApply and self:ApplySingleTarget(rec, theme) then
                    applied = applied + 1
                end
            end
            return
        end

        -- Embedded UI1047Scene (e.g. SBP_HomeScreen / SBP_Lobby inside SBP_PlayTab):
        -- skip if hidden/collapsed; otherwise scan as its own cached scene!
        if depth > 0 and ci.isScene then
            local okV, vis = Core.SafeCall(w, "GetVisibility")
            if (not okV or (vis ~= VIS_COLLAPSED and vis ~= VIS_HIDDEN))
                and Core.SafeGet(w, "bIsHiddenBySelf") ~= true
            then
                applied = applied + self:ScanSceneOnce(w, theme)
            end
            return
        end

        if ci.isEditableText or ci.isEditableTextBox then
            local key = "inptxt:" .. wAddr
            local rec = self.trackedTargets[key]
            if not rec then
                local orig = ci.isEditableText and ReadEditableTextColor(Core, w) or ReadEditableTextBoxColor(Core, w)
                orig = orig or { r = 1.0, g = 1.0, b = 1.0, a = 1.0 }
                rec = self:RegisterTarget(key, {
                    kind = ci.isEditableText and "editable_text_color" or "editable_textbox_color",
                    screen = screenKey,
                    role = "input_text",
                    obj = w,
                    orig = orig,
                    modified = false,
                })
            end
            if rec and screenLayer and screenLayer.inputText and self:ApplySingleTarget(rec, theme) then
                applied = applied + 1
            end
            return
        end

        if ci.isImage then
            local tag = ci.is1047Image and ReadColorOverrideTag(Core, w) or ""
            local role = nil
            if childInHover then
                local sName = ShortName(Core, w)
                if sName:find("Outline", 1, true) ~= nil then
                    role = "hover_outline"
                elseif sName == "Pattern" then
                    role = "hover_pattern"
                end
            elseif childInSettingsBg then
                local sName = ShortName(Core, w)
                if sName == "MainBG_CornerGlow" then
                    role = "backdrop_corner_glow"
                elseif sName == "MainBG_CornerGlow_1" then
                    role = "backdrop_corner_glow_secondary"
                end
            elseif childInButton then
                local sName = ShortName(Core, w)
                if sName:find("Icon", 1, true) ~= nil then
                    role = "button_icon"
                end
            end

            if role ~= nil or (#tag > 0 and not DEFAULT_PROTECTED_TAGS[tag]) then
                local key = "img:" .. wAddr
                local rec = self.trackedTargets[key]
                if not rec then
                    local orig = ReadLinearColor(Core.SafeGet(w, "ColorAndOpacity"))
                    if orig and not IsNearTransparent(orig) then
                        rec = self:RegisterTarget(key, {
                            kind = "image_color",
                            screen = screenKey,
                            role = role,
                            obj = w,
                            tag = (#tag > 0 and not DEFAULT_PROTECTED_TAGS[tag]) and tag or nil,
                            orig = orig,
                            modified = false,
                        })
                    end
                end
                if rec and theme and self:ApplySingleTarget(rec, theme) then
                    applied = applied + 1
                end
            end

            -- Check CachedDynamicMaterial first (only on UI1047Image), then Brush.ResourceObject
            local matObj = ci.is1047Image and Core.SafeGet(w, "CachedDynamicMaterial") or nil
            if not Core.IsValidObj(matObj) then
                local br = Core.SafeGet(w, "Brush")
                if br ~= nil then
                    local okR, res = pcall(function() return br.ResourceObject end)
                    if okR and Core.IsValidObj(res) then matObj = res end
                end
            end
            if Core.IsValidObj(matObj) then
                applied = applied + self:RegisterMaterialTargets(w, true, matObj, theme, screenKey)
            end
            return
        elseif ci.isBorder then
            if ci.is1047Border then
                local tag = ReadColorOverrideTag(Core, w)
                if #tag > 0 and not DEFAULT_PROTECTED_TAGS[tag] then
                    local key = "brd:" .. wAddr
                    local rec = self.trackedTargets[key]
                    if not rec then
                        local orig = ReadLinearColor(Core.SafeGet(w, "BrushColor"))
                        if orig and not IsNearTransparent(orig) then
                            rec = self:RegisterTarget(key, {
                                kind = "border_color",
                                screen = screenKey,
                                obj = w,
                                tag = tag,
                                orig = orig,
                                modified = false,
                            })
                        end
                    end
                    if rec and theme and self:ApplySingleTarget(rec, theme) then
                        applied = applied + 1
                    end
                end
            end

            local bg = Core.SafeGet(w, "Background")
            if bg ~= nil then
                local okR, res = pcall(function() return bg.ResourceObject end)
                if okR and Core.IsValidObj(res) then
                    applied = applied + self:RegisterMaterialTargets(w, false, res, theme, screenKey)
                end
            end
        end

        -- Recurse into UserWidget WidgetTree
        if ci.isUserWidget then
            local wt = Core.SafeGet(w, "WidgetTree")
            if Core.IsValidObj(wt) then
                local rw = Core.SafeGet(wt, "RootWidget")
                if Core.IsValidObj(rw) then
                    Visit(rw, depth + 1, childInButton, childInTab, childInHover, childInSectionTitle, childInSideDetails, childInSettingsBg)
                end
            end
        end

        -- Recurse into PanelWidget children
        local visitedChild = false
        if ci.isPanel then
            local slotsArr = Core.SafeGet(w, "Slots")
            if slotsArr ~= nil then
                for _, slot in ipairs(Core.SnapshotTArray(slotsArr)) do
                    if Core.IsValidObj(slot) then
                        local content = Core.SafeGet(slot, "Content")
                        if Core.IsValidObj(content) then
                            visitedChild = true
                            Visit(content, depth + 1, childInButton, childInTab, childInHover, childInSectionTitle, childInSideDetails, childInSettingsBg)
                        end
                    end
                end
            end
            if not visitedChild then
                local okCnt, cnt = Core.SafeCall(w, "GetChildrenCount")
                if okCnt and type(cnt) == "number" and cnt > 0 then
                    for i = 0, cnt - 1 do
                        local okAt, child = Core.SafeCall(w, "GetChildAt", i)
                        if okAt and Core.IsValidObj(child) then
                            visitedChild = true
                            Visit(child, depth + 1, childInButton, childInTab, childInHover, childInSectionTitle, childInSideDetails, childInSettingsBg)
                        end
                    end
                end
            end
        end

        -- Recurse into DynamicEntryBox active widgets
        if ci.isDynEntry then
            local pool = Core.SafeGet(w, "EntryWidgetPool")
            if pool ~= nil then
                local okA, activeArr = pcall(function() return pool.ActiveWidgets end)
                if okA and activeArr ~= nil then
                    for _, entryW in ipairs(Core.SnapshotTArray(activeArr)) do
                        if Core.IsValidObj(entryW) then
                            visitedChild = true
                            Visit(entryW, depth + 1, childInButton, childInTab, childInHover, childInSectionTitle, childInSideDetails, childInSettingsBg)
                        end
                    end
                end
            end
        end

        -- Recurse into ListView / TileView displayed entries
        if ci.isListView then
            local okDisp, dispArr = Core.SafeCall(w, "GetDisplayedEntryWidgets")
            if okDisp and dispArr ~= nil then
                for _, entryW in ipairs(Core.SnapshotTArray(dispArr)) do
                    if Core.IsValidObj(entryW) then
                        visitedChild = true
                        Visit(entryW, depth + 1, childInButton, childInTab, childInHover, childInSectionTitle, childInSideDetails, childInSettingsBg)
                    end
                end
            end
        end

        -- Recurse into ContentWidget (Border, Button, SizeBox, ScaleBox, etc.)
        if not visitedChild and ci.isContent then
            local okC, content = Core.SafeCall(w, "GetContent")
            if okC and Core.IsValidObj(content) then
                Visit(content, depth + 1, childInButton, childInTab, childInHover, childInSectionTitle, childInSideDetails, childInSettingsBg)
            end
        end
    end

    Visit(sceneObj, 0, false, false, false, false, false, false)
    -- If scene had no sub-widgets yet (e.g. still initializing on first frame), allow re-check on next scene change
    if visitedCount <= 1 then
        self.scannedScenes[sAddr] = nil
    end
    return applied
end

function ThemeEngine:ApplyToNavItems(mainMenu, theme)
    local Core = self.Core
    if not Core.IsValidObj(mainMenu) or type(self.getNavItemsFn) ~= "function" then
        return 0
    end
    local navLayer = (theme and theme.screens and (theme.screens.navigation or theme.screens.main_menu)) or theme
    if navLayer and navLayer.enabled == false then
        return 0
    end
    local items = self.getNavItemsFn(mainMenu, false)
    if type(items) ~= "table" or #items == 0 then return 0 end

    local applied = 0
    for _, item in ipairs(items) do
        if Core.IsValidObj(item) then
            for _, spec in ipairs({
                { prop = "IMG_SelectedBG", role = "nav_selected" },
                { prop = "IMG_DefaultBG",  role = "nav_default" },
            }) do
                local img = Core.SafeGet(item, spec.prop)
                if Core.IsValidObj(img) then
                    local key = "nav:" .. Core.GetAddressKey(img)
                    local rec = self.trackedTargets[key]
                    if not rec then
                        local orig = ReadLinearColor(Core.SafeGet(img, "ColorAndOpacity"))
                        if orig then
                            rec = self:RegisterTarget(key, {
                                kind = "image_color",
                                screen = "navigation",
                                role = spec.role,
                                obj = img,
                                orig = orig,
                                modified = false,
                            })
                        end
                    end
                    if rec and theme and self:ApplySingleTarget(rec, theme) then
                        applied = applied + 1
                    end
                end
            end

            local txt = Core.SafeGet(item, "TXT_TabName")
            if Core.IsValidObj(txt) then
                local key = "tabtxt:" .. Core.GetAddressKey(txt)
                local rec = self.trackedTargets[key]
                if not rec then
                    local orig = ReadRichTextColor(Core, txt) or { r = 1.0, g = 1.0, b = 1.0, a = 1.0 }
                    rec = self:RegisterTarget(key, {
                        kind = "richtext_color",
                        screen = "navigation",
                        role = "tab_text",
                        obj = txt,
                        orig = orig,
                        modified = false,
                    })
                end
                if rec and navLayer and navLayer.tabText and self:ApplySingleTarget(rec, theme) then
                    applied = applied + 1
                end
            end
        end
    end
    return applied
end

--------------------------------------------------------------------------------
-- Fast O(1) FrontEnd / PauseMenu Entry Point (Called from CustomThemes ApplyAll)
--------------------------------------------------------------------------------

local function CollectActiveSceneList(Core, fe)
    local scenes = {}
    local seen = {}
    local sigParts = {}

    local function AddScene(sc, depth)
        if depth > 4 or not Core.IsValidObj(sc) or Core.IsCDO(sc) then return end
        local addr = Core.GetAddressKey(sc)
        if seen[addr] then return end
        seen[addr] = true

        local okV, vis = Core.SafeCall(sc, "GetVisibility")
        if okV and (vis == VIS_COLLAPSED or vis == VIS_HIDDEN) then return end
        if Core.SafeGet(sc, "bIsHiddenBySelf") == true then return end

        scenes[#scenes + 1] = sc
        sigParts[#sigParts + 1] = addr

        local subStack = Core.SafeGet(sc, "SceneStackWidget")
        if Core.IsValidObj(subStack) then
            local subArr = Core.SafeGet(subStack, "SortedScenes")
            if subArr and Core.GetTArrayCount(subArr) ~= 0 then
                for _, sub in ipairs(Core.SnapshotTArray(subArr)) do
                    AddScene(sub, depth + 1)
                end
            end
        end
    end

    local function WalkLayer(layer)
        if not Core.IsValidObj(layer) then return end
        local stacksArr = Core.SafeGet(layer, "SortedSceneStacks")
        if not stacksArr or Core.GetTArrayCount(stacksArr) == 0 then return end
        for _, stack in ipairs(Core.SnapshotTArray(stacksArr)) do
            if Core.IsValidObj(stack) then
                local scenesArr = Core.SafeGet(stack, "SortedScenes")
                if scenesArr and Core.GetTArrayCount(scenesArr) ~= 0 then
                    for _, sc in ipairs(Core.SnapshotTArray(scenesArr)) do
                        AddScene(sc, 0)
                    end
                end
            end
        end
    end

    -- Only theme FrontEnd Main & PauseMenu layers (keeps Popup alerts / in-game HUD untouched!)
    WalkLayer(fe.mainLayer)
    WalkLayer(fe.pauseLayer)
    -- Also track embedded HomeScreen / Lobby scenes inside PlayTab so switching Home <-> Lobby updates sceneSig!
    if Core.IsValidObj(fe.home) then AddScene(fe.home, 1) end
    if Core.IsValidObj(fe.playTab) then
        local lobbySc = Core.SafeGet(fe.playTab, "SBP_Lobby")
        if Core.IsValidObj(lobbySc) then AddScene(lobbySc, 1) end
    end

    return scenes, table.concat(sigParts, "|")
end

function ThemeEngine:ApplyToFrontEnd(fe, force)
    local Core = self.Core
    if not fe or not Core.IsValidObj(fe.root) then return 0 end

    if fe.rootAddr ~= self.rootAddr then
        self:ResetCache()
        self.rootAddr = fe.rootAddr
    end

    local theme = self.enabled and self.activeTheme or nil

    -- Fast O(1) idle skip when theme is vanilla and nothing was ever modified
    if not force and not theme and self.lastAppliedRev == self.themeRev and #self.trackedOrder == 0 then
        return 0
    end

    local scenes, sceneSig = CollectActiveSceneList(Core, fe)

    -- Ultra-fast O(1) idle hit: no scene change AND current ThemeRev already applied!
    if not force and sceneSig == self.lastSceneSig and self.lastAppliedRev == self.themeRev then
        return 0
    end

    local tStart = os.clock()
    local totalChanged = 0
    local revChanged = (self.lastAppliedRev ~= self.themeRev) or (force == true)

    -- On explicit reload/force, re-check open scenes for newly populated DynamicEntryBox/ListView items
    -- (trackedTargets stays intact so original vanilla colors are NEVER lost!)
    if force then
        self.scannedScenes = {}
    end

    -- 1) If theme changed (or forced reload / switch to vanilla), reapply or restore all tracked targets (<2ms!)
    local t0 = os.clock()
    if revChanged then
        totalChanged = totalChanged + self:ReapplyAllTracked()
    end
    local reapplyMs = (os.clock() - t0) * 1000.0

    -- 2) If a theme is active, scan any newly opened scenes ONCE and register/theme their widgets & MIDs
    local t1 = os.clock()
    local navMs = 0.0
    if theme then
        for _, sc in ipairs(scenes) do
            if not self.scannedScenes[Core.GetAddressKey(sc)] then
                totalChanged = totalChanged + self:ScanSceneOnce(sc, theme)
            end
        end
        local t2 = os.clock()
        if Core.IsValidObj(fe.mainMenu) then
            totalChanged = totalChanged + self:ApplyToNavItems(fe.mainMenu, theme)
        end
        navMs = (os.clock() - t2) * 1000.0
    end
    local scanMs = (os.clock() - t1) * 1000.0 - navMs

    self.lastSceneSig = sceneSig
    self.lastAppliedRev = self.themeRev

    local elapsedMs = (os.clock() - tStart) * 1000.0
    if elapsedMs >= 30.0 then
        self.Log(string.format("ApplyToFrontEnd: %.1fms (reapply=%.1fms scan=%.1fms nav=%.1fms | theme='%s', updated=%d, tracked=%d, scenes=%d).",
            elapsedMs, reapplyMs, scanMs, navMs, self.activeThemeId, totalChanged, #self.trackedOrder, #scenes))
    elseif totalChanged > 0 then
        self.DebugLog(string.format("Theme '%s' updated %d target(s) in %.1fms (tracked=%d, scenes=%d).",
            self.activeThemeId, totalChanged, elapsedMs, #self.trackedOrder, #scenes))
    end
    return totalChanged
end

--------------------------------------------------------------------------------
-- The Lab (Creative Mode: WBP_S_CreativeUI_C) Dark Mode Engine
--------------------------------------------------------------------------------

local LAB_FALLBACK_DARK = {
    panel_bg             = ParseColorValue("#12141A"),
    panel_header         = ParseColorValue("#1A1D26"),
    panel_border         = ParseColorValue("#4A5268"),
    panel_title          = ParseColorValue("#ECEFF4"),
    panel_grad_top       = ParseColorValue("#4D88FF"),
    panel_grad_bot       = ParseColorValue("#3A70EF"),
    btn_bg               = ParseColorValue("#1A1D26"),
    btn_active           = ParseColorValue("#3A70EF"),
    btn_text             = nil,
    btn_icon             = ParseColorValue("#D8DCE8"),
    btn_active_icon      = ParseColorValue("#FFFFFF"),
    btn_grad_1           = nil,
    btn_grad_2           = nil,
    tab_bg               = nil,
    tab_text             = nil,
    input_bg             = ParseColorValue("#1A1D26"),
    input_text           = ParseColorValue("#ECEFF4"),
    input_icon           = ParseColorValue("#D8DCE8"),
    list_text            = ParseColorValue("#ECEFF4"),
    list_icon            = ParseColorValue("#D8DCE8"),
    list_selected_bg     = ParseColorValue("#4D88FF"),
    list_selected_border = ParseColorValue("#4D88FF"),
    tile_label_bg        = ParseColorValue("#1A1D26"),
    tile_label_text      = ParseColorValue("#ECEFF4"),
    budget_bg            = ParseColorValue("#12141A"),
    budget_bar_bg        = ParseColorValue("#12141A"),
    budget_bar_fill      = ParseColorValue("#3A70EF"),
    budget_bar_tip       = nil,
    budget_title         = ParseColorValue("#ECEFF4"),
    budget_value         = nil,
}

function ThemeEngine:BuildLabPalette()
    local theme = self.enabled and self.activeTheme or nil
    local layer = (theme and theme.screens and theme.screens.lab) or theme
    if not layer or layer.enabled == false then
        return LAB_FALLBACK_DARK
    end
    local function PickTagOrFallback(tagName, fb)
        local c = layer.tagColors and layer.tagColors[tagName] or nil
        if c then return { r = c.r, g = c.g, b = c.b, a = c.has_alpha and c.a or 1.0, has_alpha = c.has_alpha == true } end
        return fb
    end
    local g = layer.groups or {}
    local gRaw = layer.groupsRaw or {}
    local gp = g.panels or {}
    local gb = g.buttons or {}
    local gt = g.tabs or {}
    local gi = g.inputs or {}
    local gl = g.lists or {}
    local gbg = g.budget or {}

    local function Opt(groupName, key, resolvedVal, fallbackVal)
        local rawTbl = gRaw[groupName]
        local rawVal = rawTbl and rawTbl[key]
        if rawVal ~= nil and IsExplicitlyDisabled(rawVal) then
            return nil -- explicitly `false` -> keep vanilla!
        end
        if resolvedVal ~= nil then return resolvedVal end
        return fallbackVal
    end

    local baseBg        = PickTagOrFallback("UI.Color.Menu.Black", LAB_FALLBACK_DARK.panel_bg)
    local baseSurface   = PickTagOrFallback("UI.Color.Menu.Grey", LAB_FALLBACK_DARK.panel_header)
    local baseAccent    = PickTagOrFallback("UI.Color.Menu.Primary", LAB_FALLBACK_DARK.btn_active)
    local baseHighlight = PickTagOrFallback("UI.Color.Menu.Secondary", LAB_FALLBACK_DARK.panel_grad_top)
    local baseBorder    = PickTagOrFallback("UI.Color.Menu.OffWhite", LAB_FALLBACK_DARK.panel_border)
    local baseText      = layer.labText or LAB_FALLBACK_DARK.panel_title
    local baseIcon      = layer.iconColor or baseText or LAB_FALLBACK_DARK.btn_icon

    return {
        panel_bg             = Opt("panels", "background", gp.background, baseBg),
        panel_header         = Opt("panels", "header", gp.header, baseSurface),
        panel_border         = Opt("panels", "border", gp.border, baseBorder),
        panel_title          = Opt("panels", "title_text", gp.title_text, baseText),
        panel_grad_top       = Opt("panels", "gradient_top", gp.gradient_top, baseHighlight),
        panel_grad_bot       = Opt("panels", "gradient_bottom", gp.gradient_bottom, baseAccent),
        btn_bg               = Opt("buttons", "background", gb.background, baseSurface),
        btn_active           = Opt("buttons", "active", gb.active, baseAccent),
        btn_text             = Opt("buttons", "text", gb.text, nil),
        btn_icon             = Opt("buttons", "icon", gb.icon, baseIcon),
        btn_active_icon      = Opt("buttons", "active_icon", gb.active_icon, gb.icon or baseText),
        btn_grad_1           = Opt("buttons", "gradient_1", gb.gradient_1, nil),
        btn_grad_2           = Opt("buttons", "gradient_2", gb.gradient_2, nil),
        tab_bg               = Opt("tabs", "background", gt.background, nil),
        tab_text             = Opt("tabs", "text", gt.text, nil),
        input_bg             = Opt("inputs", "background", gi.background, baseSurface),
        input_text           = Opt("inputs", "text", gi.text, baseText),
        input_icon           = Opt("inputs", "icon", gi.icon, baseIcon),
        list_text            = Opt("lists", "text", gl.text, baseText),
        list_icon            = Opt("lists", "icon", gl.icon, baseIcon),
        list_selected_bg     = Opt("lists", "selected_background", gl.selected_background, baseHighlight),
        list_selected_border = Opt("lists", "selected_border", gl.selected_border, baseHighlight),
        tile_label_bg        = Opt("lists", "tile_label_background", gl.tile_label_background, baseSurface),
        tile_label_text      = Opt("lists", "tile_label_text", gl.tile_label_text, baseText),
        budget_bg            = Opt("budget", "background", gbg.background, gp.background or baseBg),
        budget_bar_bg        = Opt("budget", "bar_background", gbg.bar_background, gp.background or baseBg),
        budget_bar_fill      = Opt("budget", "bar_fill", gbg.bar_fill, baseAccent),
        budget_bar_tip       = Opt("budget", "bar_tip", gbg.bar_tip, nil),
        budget_title         = Opt("budget", "title_text", gbg.title_text, baseText),
        budget_value         = Opt("budget", "value_text", gbg.value_text, nil),
    }
end

function ThemeEngine:ApplyLabTarget(rec, pal, enabled)
    local Core = self.Core
    if not Core.IsValidObj(rec.obj) then return false end

    local c = enabled and pal[rec.slot] or nil
    if not c then
        if not rec.modified or not rec.orig then return false end
        local o = rec.orig
        if rec.kind == "border_color" then
            if WriteBorderColor(Core, rec.obj, o.r, o.g, o.b, o.a) then
                rec.modified = false
                return true
            end
        elseif rec.kind == "image_color" then
            if WriteImageColor(Core, rec.obj, o.r, o.g, o.b, o.a) then
                rec.modified = false
                return true
            end
        elseif rec.kind == "richtext_color" then
            if WriteRichTextColor(Core, rec.obj, o.r, o.g, o.b, o.a) then
                rec.modified = false
                return true
            end
        elseif rec.kind == "editable_text_color" then
            if WriteEditableTextColor(Core, rec.obj, o.r, o.g, o.b, o.a) then
                rec.modified = false
                return true
            end
        elseif rec.kind == "editable_textbox_color" then
            if WriteEditableTextBoxColor(Core, rec.obj, o.r, o.g, o.b, o.a) then
                rec.modified = false
                return true
            end
        elseif rec.kind == "mid_param" then
            if WriteMidVectorParam(Core, rec.obj, rec.param, o.r, o.g, o.b, o.a) then
                rec.modified = false
                return true
            end
        end
        return false
    end

    local a = (c.has_alpha and c.a) or rec.alpha or (rec.orig and rec.orig.a) or 1.0

    if rec.kind == "border_color" then
        if WriteBorderColor(Core, rec.obj, c.r, c.g, c.b, a) then
            rec.modified = true
            return true
        end
    elseif rec.kind == "image_color" then
        if WriteImageColor(Core, rec.obj, c.r, c.g, c.b, a) then
            rec.modified = true
            return true
        end
    elseif rec.kind == "richtext_color" then
        if WriteRichTextColor(Core, rec.obj, c.r, c.g, c.b, 1.0) then
            rec.modified = true
            return true
        end
    elseif rec.kind == "editable_text_color" then
        if WriteEditableTextColor(Core, rec.obj, c.r, c.g, c.b, 1.0) then
            rec.modified = true
            return true
        end
    elseif rec.kind == "editable_textbox_color" then
        if WriteEditableTextBoxColor(Core, rec.obj, c.r, c.g, c.b, 1.0) then
            rec.modified = true
            return true
        end
    elseif rec.kind == "mid_param" then
        if WriteMidVectorParam(Core, rec.obj, rec.param, c.r, c.g, c.b, a) then
            rec.modified = true
            return true
        end
    end
    return false
end

function ThemeEngine:ApplyToCreativeUI(creativeScene, rootAddr, labDarkMode, force)
    local Core = self.Core
    if not Core.IsValidObj(creativeScene) then return 0 end

    local sceneAddr = Core.GetAddressKey(creativeScene)
    if rootAddr ~= self.labRootAddr or sceneAddr ~= self.labSceneAddr then
        self.labRootAddr = rootAddr
        self.labSceneAddr = sceneAddr
        self.labLastKey = ""
        self.labTargets = {}
        self.labOrder = {}
        self.labContainers = {}
        self.labContainerSeen = {}
        self.labVisitedEntries = {}
    end

    local theme = self.enabled and self.activeTheme or nil
    local labScreen = (theme and theme.screens) and theme.screens.lab or nil
    local enabled = (self.enabled == true) and (theme ~= nil) and (labDarkMode == true)
    if enabled and labScreen and labScreen.enabled == false then
        enabled = false
    end
    local stateKey = tostring(enabled) .. ":" .. tostring(self.themeRev) .. ":" .. tostring(self.enabled)
    local isIdleTick = (not force) and (self.labLastKey == stateKey)
    if isIdleTick and (not enabled or #self.labContainers == 0) then
        return 0
    end
    if not enabled and #self.labOrder == 0 then
        self.labLastKey = stateKey
        return 0
    end

    local pal
    if enabled then
        if self.labCachedPalKey ~= stateKey or not self.labCachedPal then
            self.labCachedPal = self:BuildLabPalette()
            self.labCachedPalKey = stateKey
        end
        pal = self.labCachedPal
    else
        pal = LAB_FALLBACK_DARK
    end
    local changed = 0
    local newlyAddedKeys = {}

    local function RegisterLabTarget(key, rec)
        if self.labTargets[key] == nil then
            self.labTargets[key] = rec
            self.labOrder[#self.labOrder + 1] = key
            newlyAddedKeys[#newlyAddedKeys + 1] = key
        end
        return self.labTargets[key]
    end

    local function RegisterLabContainer(w, wAddr, isListView)
        if self.labContainerSeen[wAddr] == nil then
            self.labContainerSeen[wAddr] = true
            self.labContainers[#self.labContainers + 1] = { obj = w, isListView = isListView }
        end
    end

    local seenW = {}

    local function VisitLab(w, ownerName, depth)
        if depth > 14 or not Core.IsValidObj(w) then return end
        local wAddr = Core.GetAddressKey(w)
        if seenW[wAddr] then return end
        seenW[wAddr] = true

        local ci = self:GetWidgetClassInfo(w)
        if not ci or ci.isGakClass then return end

        local nextOwner = ownerName
        local wt = nil
        if ci.isUserWidget then
            wt = Core.SafeGet(w, "WidgetTree")
            if Core.IsValidObj(wt) then
                nextOwner = ShortName(Core, w)
            end
        end

        if ci.isBorder then
            local sName = ShortName(Core, w)
            local tag = ci.is1047Border and ReadColorOverrideTag(Core, w) or ""
            local slot = nil
            local alpha = nil
            local isBudget = ownerName:find("WBP_Budget", 1, true) ~= nil
            local isViewportBtn = ownerName:find("Button_Viewport", 1, true) ~= nil
            local isCreativeTab = ownerName:find("Creative_Tab", 1, true) ~= nil
            local isCatalogTile = ownerName:find("CatalogTopLevelCategoryEntry", 1, true) ~= nil

            if sName == "Header" then
                slot = "panel_header"
            elseif isBudget and sName == "Background" then
                slot = "budget_bg"
            elseif sName == "Background_1" or sName == "FillBackground" then
                slot = "panel_bg"
            elseif sName == "HeaderBorder" or sName == "Tip" then
                slot = "panel_border"
            elseif sName == "BackgroundGradientBottom" then
                slot = "panel_grad_bot"; alpha = 0.22
            elseif sName == "BackgroundGradientTop" then
                slot = "panel_grad_top"; alpha = 0.18
            elseif isCatalogTile and sName == "Background" then
                slot = "tile_label_bg"
            elseif isCreativeTab and sName == "BackColorBorder" then
                slot = "tab_bg"
            elseif isViewportBtn and (sName == "Background" or sName == "Background_Round") then
                if tag == "UI.Color.Menu.White" then
                    slot = "btn_active"
                else
                    slot = "btn_bg"
                end
            elseif sName == "Background" or sName == "Background_Round" then
                if tag == "UI.Color.Menu.Black" then
                    slot = "panel_bg"
                elseif tag == "UI.Color.Menu.White" then
                    slot = "btn_active"
                end
            elseif tag == "UI.Color.Menu.Black" then
                slot = "panel_bg"
            end

            if slot then
                local orig = ReadLinearColor(Core.SafeGet(w, "BrushColor"))
                if orig and not IsNearTransparent(orig) then
                    RegisterLabTarget("lbrd:" .. wAddr, {
                        kind = "border_color",
                        obj = w,
                        slot = slot,
                        alpha = alpha,
                        orig = orig,
                        modified = false,
                    })
                end
            end

            -- Optional gradient shader on Lab viewport buttons (MI_UI_Creative_Viewport_RoundedBoxCut_Right)
            if (pal.btn_grad_1 or pal.btn_grad_2) and sName == "Background" then
                local bg = Core.SafeGet(w, "Background")
                if bg ~= nil then
                    local okR, res = pcall(function() return bg.ResourceObject end)
                    if okR and Core.IsValidObj(res) then
                        local mi = self:GetMaterialInfoCached(res)
                        if mi and mi.valid and (mi.matName == "MI_UI_Creative_Viewport_RoundedBoxCut_Right"
                            or mi.parentName == "MI_UI_Creative_Viewport_RoundedBoxCut_Right"
                            or mi.masterName == "M_UI_RoundedBoxWithMask")
                        then
                            local targetMid = res
                            if mi.isMIC then
                                local okDyn, dynMat = Core.SafeCall(w, "GetDynamicMaterial")
                                if okDyn and Core.IsValidObj(dynMat) then
                                    local _, isMidCls = IsClassMaterialInstance(Core, dynMat)
                                    if isMidCls then targetMid = dynMat else targetMid = nil end
                                else
                                    targetMid = nil
                                end
                            end
                            if Core.IsValidObj(targetMid) then
                                local midAddr = Core.GetAddressKey(targetMid)
                                for pName, slotName in pairs({ ["Gradient Color 1"] = "btn_grad_1", ["Gradient Color 2"] = "btn_grad_2" }) do
                                    local orig = ReadMidVectorParam(Core, targetMid, pName)
                                    if orig then
                                        RegisterLabTarget("lmid:" .. midAddr .. ":" .. pName, {
                                            kind = "mid_param",
                                            obj = targetMid,
                                            param = pName,
                                            slot = slotName,
                                            orig = orig,
                                            modified = false,
                                        })
                                    end
                                end
                            end
                        end
                    end
                end
            end
        elseif ci.isImage then
            if ci.is1047Image then
                local sName = ShortName(Core, w)
                local tag = ReadColorOverrideTag(Core, w)
                local isOutlinerEntry = ownerName:find("Outliner_Entry", 1, true) ~= nil
                local isOutlinerBtn = ownerName:find("Button_Outliner", 1, true) ~= nil
                local isSearchInput = ownerName:find("DialogTextInput", 1, true) ~= nil
                local isDropdown = ownerName:find("Creative_Dropdown", 1, true) ~= nil
                local isToggleBtn = ownerName:find("Button_Toggle", 1, true) ~= nil
                local isViewportBtn = ownerName:find("Button_Viewport", 1, true) ~= nil

                local imgSlot = nil
                local imgAlpha = nil
                if (sName == "ExpandIcon" or sName == "Grouped" or (isOutlinerBtn and sName == "Icon"))
                    and tag == "UI.Color.Menu.Black"
                then
                    imgSlot = "list_icon"
                elseif isViewportBtn and sName == "IconImage" then
                    imgSlot = (tag == "UI.Color.Menu.Black") and "btn_active_icon" or "btn_icon"
                elseif sName == "IconImage" and tag == "UI.Color.Menu.Black" then
                    imgSlot = "btn_active_icon"
                elseif isToggleBtn and sName == "BG" then
                    imgSlot = "btn_active"
                elseif isToggleBtn and sName == "IMG_Icon" then
                    imgSlot = "btn_icon"
                elseif isDropdown and sName == "IMG_Background" then
                    imgSlot = "btn_bg"
                elseif isDropdown and (sName == "Droparrow" or sName == "Icon") then
                    imgSlot = "btn_icon"
                elseif isSearchInput and sName == "Rounded" and tag == "UI.Color.Menu.Black" then
                    imgSlot = "input_bg"
                elseif isSearchInput and sName == "IMG_Icon" then
                    imgSlot = "input_icon"
                elseif isOutlinerEntry and sName == "Background" and tag == "UI.Color.Menu.Secondary" then
                    imgSlot = "list_selected_bg"; imgAlpha = 0.35
                elseif isOutlinerEntry and sName == "Outline" and tag == "UI.Color.Menu.Secondary" then
                    imgSlot = "list_selected_border"
                end

                if imgSlot then
                    local orig = ReadLinearColor(Core.SafeGet(w, "ColorAndOpacity"))
                    if orig then
                        RegisterLabTarget("limg:" .. wAddr, {
                            kind = "image_color",
                            obj = w,
                            slot = imgSlot,
                            alpha = imgAlpha,
                            orig = orig,
                            modified = false,
                        })
                    end
                end

                local mid = Core.SafeGet(w, "CachedDynamicMaterial")
                if Core.IsValidObj(mid) then
                    local mi = self:GetMaterialInfoCached(mid)
                    if mi and mi.valid and mi.isMID
                        and (mi.masterName == "M_UI_ProgressBar_BigLevel" or mi.parentName == "MI_UI_WhiteTip")
                    then
                        local midAddr = Core.GetAddressKey(mid)
                        for pName, slotName in pairs({
                            BackgroundColor = "budget_bar_bg",
                            FillColor = "budget_bar_fill",
                            TipColor = "budget_bar_tip",
                        }) do
                            local orig = ReadMidVectorParam(Core, mid, pName)
                            if orig then
                                RegisterLabTarget("lmid:" .. midAddr .. ":" .. pName, {
                                    kind = "mid_param",
                                    obj = mid,
                                    param = pName,
                                    slot = slotName,
                                    orig = orig,
                                    modified = false,
                                })
                            end
                        end
                    end
                end
            end
            return
        elseif ci.isRichText then
            local sName = ShortName(Core, w)
            local tag = ReadColorOverrideTag(Core, w)
            local rtSlot = nil
            if sName == "PanelTitle" then
                rtSlot = "panel_title"
            elseif ownerName:find("WBP_Budget", 1, true) ~= nil and sName == "Title" then
                rtSlot = "budget_title"
            elseif ownerName:find("WBP_Budget", 1, true) ~= nil and (sName == "ProgressText" or sName == "TotalText") then
                rtSlot = "budget_value"
            elseif ownerName:find("CatalogTopLevelCategoryEntry", 1, true) ~= nil and sName == "Title" then
                rtSlot = "tile_label_text"
            elseif ownerName:find("Creative_Dropdown", 1, true) ~= nil and sName == "Title" then
                rtSlot = "btn_text"
            elseif sName == "TabNameText" then
                rtSlot = "tab_text"
            elseif tag == "UI.Color.Menu.Black" then
                rtSlot = "list_text"
            end

            if rtSlot then
                local orig = ReadRichTextColor(Core, w)
                    or { r = 0.0086, g = 0.0056, b = 0.0452, a = 1.0 }
                RegisterLabTarget("lrtb:" .. wAddr, {
                    kind = "richtext_color",
                    obj = w,
                    slot = rtSlot,
                    orig = orig,
                    modified = false,
                })
            end
            return
        elseif ci.isEditableText then
            local orig = ReadEditableTextColor(Core, w)
                or { r = 0.0086, g = 0.0056, b = 0.0452, a = 1.0 }
            RegisterLabTarget("let:" .. wAddr, {
                kind = "editable_text_color",
                obj = w,
                slot = "list_text",
                orig = orig,
                modified = false,
            })
            return
        elseif ci.isEditableTextBox then
            local orig = ReadEditableTextBoxColor(Core, w)
                or { r = 0.0086, g = 0.0056, b = 0.0452, a = 1.0 }
            RegisterLabTarget("letb:" .. wAddr, {
                kind = "editable_textbox_color",
                obj = w,
                slot = "input_text",
                orig = orig,
                modified = false,
            })
            return
        elseif ci.isTextBlock then
            return
        end

        if Core.IsValidObj(wt) then
            local rw = Core.SafeGet(wt, "RootWidget")
            if Core.IsValidObj(rw) then VisitLab(rw, nextOwner, depth + 1) end
        end

        local visitedChild = false
        if ci.isPanel then
            local slotsArr = Core.SafeGet(w, "Slots")
            if slotsArr ~= nil then
                for _, slot in ipairs(Core.SnapshotTArray(slotsArr)) do
                    if Core.IsValidObj(slot) then
                        local content = Core.SafeGet(slot, "Content")
                        if Core.IsValidObj(content) then
                            visitedChild = true
                            VisitLab(content, nextOwner, depth + 1)
                        end
                    end
                end
            end
        end

        if ci.isExpandableArea then
            local hc = Core.SafeGet(w, "HeaderContent")
            if Core.IsValidObj(hc) then visitedChild = true; VisitLab(hc, nextOwner, depth + 1) end
            local bc = Core.SafeGet(w, "BodyContent")
            if Core.IsValidObj(bc) then visitedChild = true; VisitLab(bc, nextOwner, depth + 1) end
        end

        if ci.isDynEntry then
            RegisterLabContainer(w, wAddr, false)
            local pool = Core.SafeGet(w, "EntryWidgetPool")
            if pool ~= nil then
                local okA, activeArr = pcall(function() return pool.ActiveWidgets end)
                if okA and activeArr ~= nil then
                    for _, entryW in ipairs(Core.SnapshotTArray(activeArr)) do
                        if Core.IsValidObj(entryW) then
                            visitedChild = true
                            self.labVisitedEntries[Core.GetAddressKey(entryW)] = true
                            VisitLab(entryW, nextOwner, depth + 1)
                        end
                    end
                end
            end
        end

        if ci.isListView then
            RegisterLabContainer(w, wAddr, true)
            local okDisp, dispArr = Core.SafeCall(w, "GetDisplayedEntryWidgets")
            if okDisp and dispArr ~= nil then
                for _, entryW in ipairs(Core.SnapshotTArray(dispArr)) do
                    if Core.IsValidObj(entryW) then
                        visitedChild = true
                        self.labVisitedEntries[Core.GetAddressKey(entryW)] = true
                        VisitLab(entryW, nextOwner, depth + 1)
                    end
                end
            end
        end

        if not visitedChild and ci.isContent then
            local okC, content = Core.SafeCall(w, "GetContent")
            if okC and Core.IsValidObj(content) then
                VisitLab(content, nextOwner, depth + 1)
            end
        end
    end

    -- Fast O(1) incremental poll for newly spawned/scrolled Outliner, Details & Catalog list rows (< 0.2ms!)
    if isIdleTick then
        local containers = self.labContainers
        local writeIdx = 0
        for i = 1, #containers do
            local cRec = containers[i]
            if Core.IsValidObj(cRec.obj) then
                writeIdx = writeIdx + 1
                if writeIdx ~= i then
                    containers[writeIdx] = cRec
                end
                local entries = nil
                if cRec.isListView then
                    local okD, arr = Core.SafeCall(cRec.obj, "GetDisplayedEntryWidgets")
                    if okD and arr ~= nil and Core.GetArrayNum(arr) > 0 then entries = Core.SnapshotTArray(arr) end
                else
                    local pool = Core.SafeGet(cRec.obj, "EntryWidgetPool")
                    if pool ~= nil then
                        local okA, arr = pcall(function() return pool.ActiveWidgets end)
                        if okA and arr ~= nil and Core.GetArrayNum(arr) > 0 then entries = Core.SnapshotTArray(arr) end
                    end
                end
                if entries then
                    for _, entryW in ipairs(entries) do
                        if Core.IsValidObj(entryW) then
                            local eAddr = Core.GetAddressKey(entryW)
                            if not self.labVisitedEntries[eAddr] then
                                self.labVisitedEntries[eAddr] = true
                                VisitLab(entryW, ShortName(Core, entryW), 1)
                            end
                        end
                    end
                end
            end
        end
        for i = #containers, writeIdx + 1, -1 do
            containers[i] = nil
        end
        for _, key in ipairs(newlyAddedKeys) do
            local rec = self.labTargets[key]
            if rec and Core.IsValidObj(rec.obj) and self:ApplyLabTarget(rec, pal, true) then
                changed = changed + 1
            end
        end
        return changed
    end

    -- Full one-time scan of WBP_S_CreativeUI_C (or on explicit `force` reload, ONLY when enabled!)
    if enabled and (#self.labOrder == 0 or force) then
        if force then
            self.labVisitedEntries = {}
        end
        VisitLab(creativeScene, ShortName(Core, creativeScene), 0)
    end

    local aliveOrder = {}
    for _, key in ipairs(self.labOrder) do
        local rec = self.labTargets[key]
        if rec and Core.IsValidObj(rec.obj) then
            aliveOrder[#aliveOrder + 1] = key
            if self:ApplyLabTarget(rec, pal, enabled) then
                changed = changed + 1
            end
        else
            self.labTargets[key] = nil
        end
    end
    self.labOrder = aliveOrder
    self.labLastKey = stateKey

    if changed > 0 then
        self.Log(string.format("The Lab Dark Mode (%s): updated %d widget(s).",
            enabled and "ON" or "OFF", changed))
    end
    return changed
end

return ThemeEngine
