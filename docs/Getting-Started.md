![image](https://raw.githubusercontent.com/Splitgate-Architects/Splitgate-Mods/refs/heads/master/assets/github_cover_small.png)

# Getting Started

This guide gets you up and running with **Splitgate Reborn v2.1.0** in a couple of minutes, shows you where to drop custom content, and explains how to generate diagnostic reports.

---

## 1. 3-Step Installation (Players)

1. **Download the Release ZIP:** Grab **`Splitgate-Reborn-v2.1.0.zip`** from [GitHub Releases](../../../releases/latest).
2. **Extract into `Win64\`:** Open your game's `Win64` folder (`<Splitgate 2>\PortalWars2\Binaries\Win64\` — in Steam: right-click the game -> *Manage* -> *Browse local files* -> `PortalWars2\Binaries\Win64\`) and extract the contents of `Splitgate Reborn\` directly into `Win64\`, overwriting when asked.
   - Verify that `dwmapi.dll` and the `ue4ss\` folder sit right next to `PortalWars2-Win64-Shipping.exe`.
3. **Check `mods.txt` (optional) & Launch:** All mods are toggled in `ue4ss\SplitgateMods\mods.txt` (`1` = ON, `0` = OFF). Out of the box, 14 mods are enabled (`1`) and 2 optional mods (`CustomThemes`, `WallRun`) are disabled (`0`). Launch the game!

> [!WARNING]
> Keep `Keybinds : 1` at the bottom of `SplitgateMods/mods.txt`, and **never** enable disabled stock UE4SS core mods (such as `CheatManagerEnablerMod` or `BPModLoaderMod`) — they crash Splitgate 2 on match start.

### Manual / Developer Setup (From Source)
1. Download official **UE4SS v4.0.0** (`UE4SS_v4.0.0.zip`, `Git SHA #30afe5ff`, standard release) from [RE-UE4SS Releases](https://github.com/UE4SS-RE/RE-UE4SS/releases/tag/v4.0.0) and extract it into `PortalWars2\Binaries\Win64\`.
2. Copy `ue4ss\` and `scripts\install_patch.bat` from this repository into `PortalWars2\Binaries\Win64\` (overwrite when asked).
3. Run **`install_patch.bat`** inside `Win64\` to patch `ue4ss\UE4SS.dll` locally (automatically saves a `UE4SS.dll.orig` backup), then launch the game.

> **Tip:** If you launch from a copied backup folder outside Steam, create a `steam_appid.txt` containing `2918300` inside `PortalWars2\Binaries\Win64\`. Every GitHub Release ZIP also ships with `SHA256SUMS.txt` so you can verify DLL hashes in PowerShell via `Get-FileHash -Algorithm SHA256 .\Splitgate-Reborn-v2.1.0.zip`.

---

## 2. Basic Controls

- **`F9` (Universal Live Reload):** Reloads `shared/reborn_core.json` and every active mod's `.json` configuration live in-game without restarting.
- **`/help` (In-Game Chat):** Lists all registered `/` slash commands directly in chat. Use `/help <ModName>` for subcommands and aliases, or `/mods` to see all active Reborn mods.

*(See [Commands & Hotkeys](Commands.md) for the complete command reference.)*

---

## 3. User Folders Cheat Sheet

All custom content folders live inside `PortalWars2\Binaries\Win64\ue4ss\SplitgateMods\`:

| Folder | What Goes Inside | How to Use |
| :--- | :--- | :--- |
| **`BetterMusic/music/`** | `<PackName>/` subfolders with `.mp3`, `.flac`, `.wav`, `.m4a`, `.aac`, or `.wma` tracks (supports `menu/` & `match/` subfolders). | Add `<PackName>` to `active_packs` in `BetterMusic/config.json` or run `/music rescan` (`F1` Skip, `F2` Cycle Pack, `F3` Pause/Resume). |
| **`LoadingScreen/loading/`** | Custom `.png` or `.jpg` images (e.g. `loading.png`). | Configure `LoadingScreen/config.json` and cycle live with `/loading next`. |
| **`MapLoader/maps/`** | Community *The Lab* `.bin` map files (+ optional `<map>.json` metadata). | Appears automatically in the **Community** maps tab without touching `CloudSaveManifest.json`. |
| **`BetterPerf/presets/`** | Custom scalability `.json` profiles saved by you or shared by the community. | Save with `/bperf export <name>` and load with `/bperf load <name>`. |
| **`CustomThemes/themes/`** | UI color theme `.json` files (built-in: `default.json`, `lab_dark.json`, `reborn.json`). | First set `CustomThemes : 1` in `mods.txt`, then run `/theme <name>` or `/theme lab on`. |

---

## 4. Troubleshooting & Bug Reports

### Common Issues
- **Windows Defender / Antivirus flags `dwmapi.dll` or a sidecar `.dll`:** Unsigned proxy and plugin DLLs can trigger false positives. Add a Windows Defender exclusion for `<Splitgate 2>\PortalWars2\Binaries\Win64\` and verify your release archive against `SHA256SUMS.txt`.
- **Game crashes on match start:** Check `SplitgateMods/mods.txt` and ensure no stock UE4SS core mods (`CheatManagerEnablerMod`, `BPModLoaderMod`, etc.) were enabled, and keep `Keybinds : 1` at the bottom.
- **`install_patch.bat` reports a byte mismatch:** Verify you downloaded **RE-UE4SS v4.0.0 (`Git SHA #30afe5ff`, standard release)** rather than a newer/experimental build.
- **Debugging with the UE4SS console:** `GuiConsoleEnabled = 0` and `ConsoleEnabled = 0` by default in `ue4ss\UE4SS-settings.ini` for max FPS. If you enable `GuiConsoleEnabled = 1`, keep `GraphicsAPI = opengl` (`dx11` can leak Windows USER handles).

### Creating a Diagnostic Report for Discord
If a mod misbehaves or you want to report a bug:

1. Type **`/inspect <ModName>`** in game chat (for example `/inspect BetterPerf`, `/inspect LobbyHost`, `/inspect core`, or `/inspect all`).
2. Reborn Core writes a clean JSON snapshot (config, live runtime state, and the last 30 blackbox events) to:
   ```text
   PortalWars2\Binaries\Win64\ue4ss\SplitgateMods\_inspect\inspect_<ModName>.json
   ```
3. Attach that JSON file together with **`ue4ss\UE4SS.log`** (and if it crashed, `%LOCALAPPDATA%\PortalWars2\Saved\Logs\PortalWars2.log`) when posting on the **Splitgate Architects Discord**.
