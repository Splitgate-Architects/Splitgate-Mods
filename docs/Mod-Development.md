# Mod Development & Technical Notes

This page is for mod authors and contributors who want to build new Lua mods, compile the native C++ DLLs, or understand how **Splitgate Reborn** adapts UE4SS for `PortalWars2`.

---

## 1. Architecture (`SplitgateMods/` & `sg2_core.lua`)

- **Isolated Directory:** `UE4SS-settings.ini` configures `+ModsFolderPaths = SplitgateMods` and `ControllingModsTxt = SplitgateMods/mods.txt`, keeping all custom mods separate from UE4SS core files.
- **Shared Core (`SplitgateMods/shared/sg2_core.lua`):**
  - Safe JSON config loading (`LoadJsonConfig` with automatic default-key merging).
  - Crash-safe UE5 reflection (`SafeGet`, `SafeSet`, `SafeCall`) and `SnapshotTArray` (prevents `TArray` reallocation crashes).
  - `Core.CreateHostBus` and `Core.CreateChatBusSubscriber` so modular host plugins (`HostAdmin`, `HostMaps`, `HostMutators`, `HostDiagnostics`, `HostPerformance`, `BetterBots`) share one clean chat/console command bus.
- **Open-Source Policy:** All Lua mods distributed on our Discord `#m-library` must be readable plain-text `.lua` + `.json` files (and any native `.dll` must include its C++ source code).

### Important Rules for Splitgate 2 Mod Authors
- **Do NOT hook native C++ `UFunction` pointers with `RegisterHook`:** Splitgate 2 encrypts native `UFunction::Func` pointers at `UFunction + 0xF8`. Calling `UFunction`s/RPCs from Lua (`obj:Func(...)`) works natively thanks to our `ProcessEvent` patch, but hooking native C++ functions directly can crash. Use `Core.LoopGameThread(...)` property polling or `Core.DelayGameThread(...)` instead.
- **Keep `GraphicsAPI = opengl`:** Never set `GraphicsAPI = dx11` in `UE4SS-settings.ini` (`dx11` can leak Windows USER handles and crash with `Error 0x486`).

---

## 2. Building the Native C++ Plugins

All three native DLLs are loaded directly via Lua's `package.loadlib` with **zero** UE4SS C++ SDK or `lua_State*` coupling, making them resilient across UE4SS updates.

From an **x64 Native Tools Command Prompt for VS**:

### `betterbots_director.dll` (`BetterBots/native/betterbots_director.cpp`)
```bat
cd ue4ss\SplitgateMods\BetterBots\native
cl /nologo /O2 /MT /EHsc /std:c++17 /LD /DNDEBUG betterbots_director.cpp /Fe:..\betterbots_director.dll
```

### `bettermusic_audio.dll` (`BetterMusic/native/bettermusic_audio.cpp`)
```bat
cd ue4ss\SplitgateMods\BetterMusic\native
cl /nologo /O2 /MT /EHsc /std:c++17 /LD /DNDEBUG bettermusic_audio.cpp /Fe:..\bettermusic_audio.dll ole32.lib mfplay.lib user32.lib
```

### `wallrun_native.dll` (`WallRun/native/wallrun_native.cpp`)
```bat
cd ue4ss\SplitgateMods\WallRun\native
cl /nologo /O2 /MT /EHsc /std:c++17 /LD /DNDEBUG wallrun_native.cpp /Fe:..\wallrun_native.dll
```

---

## 3. Why Stock UE4SS Fails on `PortalWars2`

`PortalWars2-Win64-Shipping.exe` (UE 5.5.4) includes several engine customizations that `install_patch.bat` / `scripts/patch_ue4ss_splitgate2.py` + our `.ini` files resolve:

1. **Permuted `EClassCastFlags`:** All 64 bit positions of `EClassCastFlags` are shuffled. Our patcher injects a 64-byte lookup table and atomic ring-buffer stub (`.sg2c` / `.sg2d`) at UE4SS's 4 central CastFlags getters.
2. **Custom Struct & Field Layouts:** Reordered fields in `FUObjectArray`, `UObjectBase`, `UStruct`, `UClass`, `UFunction`, `FField`, and `FProperty` — mapped in `ue4ss/MemberVariableLayout.ini`.
3. **`FOptionalProperty::ValueProperty` Offset:** Fixed directly by the patcher so CXX Header Dumping does not crash.
4. **Shifted `FMalloc` & `UObject` VTables:** `ProcessEvent` is shifted to `0x280` — mapped in `ue4ss/VTableLayout.ini`.
5. **Encrypted `UObject::ProcessEvent` Calling Convention:** Expects `rdx = &encrypted_UFunction*`. Our patcher injects an ASLR-safe trampoline inside `.sg2c` using the game's own runtime encryptor.
6. **Obfuscated `FUObjectHashTables`:** Bypassed via `bForceGUObjectArrayForIteration = true` in `UE4SS-settings.ini` and `UE4SS_Signatures/GUObjectArray.lua`.
