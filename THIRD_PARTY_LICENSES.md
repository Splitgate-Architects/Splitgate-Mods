# Third-Party Licenses & Notices

This project includes or builds upon the following open-source software:

---

## RE-UE4SS (Unreal Engine 4/5 Scripting System)
- **Project:** [UE4SS-RE/RE-UE4SS](https://github.com/UE4SS-RE/RE-UE4SS)
- **Version:** v4.0.0 (`Git SHA #30afe5ff`)
- **License:** MIT License (`Copyright (c) 2022 Narknon`) — see [`ue4ss/LICENSE`](ue4ss/LICENSE).
- **Modifications:** Pre-configured with `PortalWars2` struct/vtable layouts (`MemberVariableLayout.ini`, `VTableLayout.ini`), AOB signatures (`UE4SS_Signatures/GUObjectArray.lua`), and patched `UE4SS.dll` (via `scripts/install_patch.bat` / `scripts/patch_ue4ss_splitgate2.py`) to support Splitgate 2's shuffled `EClassCastFlags`, `FOptionalProperty::ValueProperty` offset, and encrypted `UObject::ProcessEvent` calling convention.

---

## json.lua
- **Project:** [rxi/json.lua](https://github.com/rxi/json.lua)
- **Location:** `ue4ss/SplitgateMods/shared/json.lua`
- **License:** MIT License (`Copyright (c) 2020 rxi`)

---

## Windows System Libraries (Linked by Native Plugins)
- `betterbots_director.dll` (`ue4ss/SplitgateMods/BetterBots/native/betterbots_director.cpp`) uses standard Win32 APIs only.
- `bettermusic_audio.dll` (`ue4ss/SplitgateMods/BetterMusic/native/bettermusic_audio.cpp`) links standard Windows SDK libraries (`ole32.lib`, `mfplay.lib`, `user32.lib`).
- `fastboot_splash.dll` (`ue4ss/SplitgateMods/FastBoot/native/fastboot_splash.cpp`) uses standard Win32 / GDI+ APIs.
- `labofficals_native.dll` (`ue4ss/SplitgateMods/LabOfficals/native/labofficals_native.cpp`) uses standard Win32 APIs only.
- `maploader_native.dll` (`ue4ss/SplitgateMods/MapLoader/native/maploader_native.cpp`) uses standard Win32 APIs.
- `wallrun_native.dll` (`ue4ss/SplitgateMods/WallRun/native/wallrun_native.cpp`) uses standard Win32 APIs only.
