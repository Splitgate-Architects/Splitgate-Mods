![image](https://raw.githubusercontent.com/Splitgate-Architects/Splitgate-Mods/refs/heads/master/assets/github_cover_small.png)

# Mod Development

This guide covers creating standalone Lua mods on **Reborn Core (`sg2_core.lua v2.1.0`)**, building the **6 native C++ sidecar DLLs**, and understanding how Splitgate Reborn adapts UE4SS v4.0.0 for `PortalWars2`.

---

## 1. Mod Folder Structure

All community mods live under `ue4ss/SplitgateMods/` (configured via `+ModsFolderPaths = SplitgateMods` and `ControllingModsTxt = SplitgateMods/mods.txt` in `ue4ss/UE4SS-settings.ini`):

```text
ue4ss/SplitgateMods/
├── mods.txt                 # Controls active (1) and disabled (0) mods
├── shared/
│   ├── sg2_core.lua         # Reborn Core v2.1.0 (71 exported Core.* APIs)
│   ├── reborn_core.json     # Global command prefix, F9 hotkey, profiler settings
│   └── json.lua             # Pure-Lua JSON encoder/decoder
└── MyMod/
    ├── Scripts/
    │   └── main.lua         # Mod entrypoint
    └── config.json          # Mod configuration (auto-merged with defaults)
```

Add `MyMod : 1` above `Keybinds : 1` in `SplitgateMods/mods.txt` to activate your mod (do not create `enabled.txt`).

---

## 2. Reborn Core (`sg2_core.lua v2.1.0`) Key APIs

Every mod must be **100% standalone** — depend only on `shared/sg2_core.lua` and `shared/json.lua`, with zero mod-to-mod imports.

| API | Purpose |
| :--- | :--- |
| `Core.RegisterCommand(modName, cmd, fn, opts)` | Registers a `/` chat command (`aliases`, `usage`, `description`, `debugOnly`). |
| `Core.RegisterReload(modName, fn)` | Hooks into **`F9`**, `/reload`, and `/reload <ModName>` for live config reloads. |
| `Core.RegisterInspect(modName, fn)` | Hooks into `/inspect <ModName>` and `/inspect all` (writes JSON to `SplitgateMods/_inspect/`). |
| `Core.OnWorldTransition(modName, fn)` | Runs on level/lobby transitions so mods can clear cached `UObject` pointers and run staggered GC. |
| `Core.RecordEvent(modName, msg, data)` | Appends to your mod's 30-entry blackbox ring buffer included in `/inspect` snapshots. |
| `Core.ChatLocal(modName, msg, opts)` | Prints client-only feedback into the live chat box (zero RPCs, zero ChatBus echo). |
| `Core.LoopGameThread(ms, fn, opts)` | Runs a GameThread timer with automatic `phase_ms` staggering (`>= 100 ms`) and `/prof` instrumentation (return `true` to stop). |
| `Core.LoadJsonConfig(path, defaults, logFn)` | Loads JSON config and merges missing default keys safely. |
| `Core.SafeGet` / `Core.SafeSet` / `Core.SafeCall` | Crash-safe UE5 reflection wrappers (`Core.IsValidObj`, `Core.SnapshotTArray`, `Core.IsCDO`). |
| `Core.GetLocalPlayer` / `Core.CreateEngineContext` / `Core.IsChatInputFocused` | Shared `LocalPlayer` cache, cached `GameState`/`World`/`GameMode` lookups, and hotkey chat-focus guard. |

### `PortalWars2` Engine Guardrails
- **GameThread only:** Never use `LoopAsync` or `ExecuteWithDelay` + `ExecuteInGameThread` (causes `ACCESS VIOLATION 0x46`). Always use `Core.LoopGameThread` and `Core.DelayGameThread`.
- **No `FindAllOf` in polling loops:** `bForceGUObjectArrayForIteration = true` linearly scans ~300,000 `UObject`s (~15–25 ms per call). Cache pointers via `Core.CreateEngineContext` or `SceneManager`.
- **No native `RegisterHook`:** Native `UFunction::Func` pointers are encrypted; use `Core.LoopGameThread` polling or a native C++ sidecar DLL instead.
- **Keep `GraphicsAPI = opengl`:** Never switch `UE4SS-settings.ini` to `dx11` (leaks Windows USER handles).

---

## 3. Copy-Paste Starter Template (`Scripts/main.lua`)

```lua
local MOD_NAME = "MyMod"

local function BootstrapShared()
    local base = "SplitgateMods"
    for entry in (package.path or ""):gmatch("[^;]+") do
        local root = entry:gsub("\\", "/"):match("^(.-/SplitgateMods)/" .. MOD_NAME .. "/[Ss]cripts/")
        if root and #root > 0 then base = root; break end
    end
    package.path = base .. "/shared/?.lua;" .. base .. "/" .. MOD_NAME .. "/Scripts/?.lua;" .. (package.path or "")
    return base .. "/" .. MOD_NAME .. "/"
end

local MOD_DIR = BootstrapShared()
local Core = require("sg2_core")
local function Log(msg) print("[" .. MOD_NAME .. "] " .. tostring(msg) .. "\n") end

local DEFAULTS = { enabled = true, greeting = "Hello from MyMod!" }
local Config = Core.LoadJsonConfig(MOD_DIR .. "config.json", DEFAULTS, Log)
local EngineCtx = Core.CreateEngineContext(Log)

Core.RegisterCommand(MOD_NAME, "mymod", function(args, cmdCtx)
    local msg = Config.enabled and Config.greeting or "MyMod is disabled."
    if cmdCtx and cmdCtx.reply then cmdCtx.reply(msg) else Core.ChatLocal(MOD_NAME, msg) end
end, { aliases = { "mm" }, usage = "/mymod", description = "Prints MyMod greeting" })

Core.RegisterReload(MOD_NAME, function(reason)
    Config = Core.LoadJsonConfig(MOD_DIR .. "config.json", DEFAULTS, Log)
    Core.RecordEvent(MOD_NAME, "Reloaded", { reason = reason })
    return "enabled=" .. tostring(Config.enabled)
end)

Core.RegisterInspect(MOD_NAME, function()
    return { config = Config, map = EngineCtx:GetCurrentMapPath() }
end)

Core.OnWorldTransition(MOD_NAME, function()
    Core.RecordEvent(MOD_NAME, "WorldTransition")
end)

Core.RecordEvent(MOD_NAME, "Initialized")
Log("Ready (/mymod, F9 reload, /inspect " .. MOD_NAME .. ")")
```

---

## 4. Building the 6 Native C++ DLLs

Native sidecar DLLs load via Lua's `package.loadlib` with plain `extern "C"` exports and **zero** UE4SS SDK or `lua_State*` coupling.

From an **x64 Native Tools Command Prompt for VS** inside `PortalWars2\Binaries\Win64\`:

```bat
:: 1. BetterBots
cd ue4ss\SplitgateMods\BetterBots\native
cl /nologo /O2 /MT /EHsc /std:c++17 /LD /DNDEBUG betterbots_director.cpp /Fe:..\betterbots_director.dll

:: 2. BetterMusic (Windows Media Foundation)
cd ..\..\BetterMusic\native
cl /nologo /O2 /MT /EHsc /std:c++17 /LD /DNDEBUG bettermusic_audio.cpp /Fe:..\bettermusic_audio.dll ole32.lib mfplay.lib user32.lib

:: 3. FastBoot (Win32 + GDI+ Splash Overlay)
cd ..\..\FastBoot\native
cl /nologo /O2 /MT /EHsc /std:c++17 /LD /DNDEBUG fastboot_splash.cpp user32.lib gdi32.lib gdiplus.lib /Fe:..\fastboot_splash.dll

:: 4. LabOfficals
cd ..\..\LabOfficals\native
cl /nologo /O2 /MT /EHsc /std:c++17 /LD /DNDEBUG labofficals_native.cpp /Fe:..\labofficals_native.dll

:: 5. MapLoader
cd ..\..\MapLoader\native
cl /nologo /O2 /MT /EHsc /std:c++17 /LD /DNDEBUG maploader_native.cpp /Fe:..\maploader_native.dll

:: 6. WallRun
cd ..\..\WallRun\native
cl /nologo /O2 /MT /EHsc /std:c++17 /LD /DNDEBUG wallrun_native.cpp /Fe:..\wallrun_native.dll
```

*(Delete temporary `.obj`, `.exp`, and `.lib` build artifacts after compiling, and document any new system/third-party library dependencies in `THIRD_PARTY_LICENSES.md`.)*

---

## 5. Why Stock UE4SS Fails on `PortalWars2`

`PortalWars2-Win64-Shipping.exe` (UE 5.5.4) applies several engine modifications resolved by `scripts/install_patch.bat` / `scripts/patch_ue4ss_splitgate2.py` and our `.ini` files:
1. **Permuted `EClassCastFlags`:** All 64 bit positions are shuffled; the patcher injects a 64-byte lookup table and atomic ring-buffer stub (`.sg2c` / `.sg2d`).
2. **Custom Struct & Field Layouts:** Reordered fields in `FUObjectArray`, `UObjectBase`, `UStruct`, `UClass`, `UFunction`, `FField`, and `FProperty` — mapped in `ue4ss/MemberVariableLayout.ini`.
3. **`FOptionalProperty::ValueProperty` Offset:** Fixed by the patcher so `CXXHeaderDump` generation works without crashing.
4. **Shifted `FMalloc` & `UObject` VTables:** `ProcessEvent` is shifted to `0x280` — mapped in `ue4ss/VTableLayout.ini`.
5. **Encrypted `UObject::ProcessEvent`:** Expects `rdx = &encrypted_UFunction*`; handled by an ASLR-safe trampoline inside `.sg2c`.
6. **Obfuscated `FUObjectHashTables`:** Bypassed via `bForceGUObjectArrayForIteration = true` in `ue4ss/UE4SS-settings.ini` and `ue4ss/UE4SS_Signatures/GUObjectArray.lua`.

---

## 6. Open-Source & Asset Rules

- **Readable Source:** Community Lua mods should remain readable plain-text `.lua` + `.json`, and native `.dll` plugins must include their C++ source code.
- **Zero Official Assets in Git:** Never commit 1047 Games game files (`.pak`, `.utoc`, `.ucas`, `.sig`, `.umap`, `.uasset`, `.uexp`, `.ubulk`) or copyrighted audio/artwork to the repository.
