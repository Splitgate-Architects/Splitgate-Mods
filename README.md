![image](https://raw.githubusercontent.com/Splitgate-Architects/Splitgate-Mods/refs/heads/master/assets/github_cover_small.png)

# Splitgate Reborn

**UE4SS v4.0.0 framework, native C++ plugins, and community Lua mods for Splitgate 2 / Splitgate: Arena Reloaded (`PortalWars2`, UE 5.5.4 P2P build)** by **[Splitgate Architects](https://github.com/Splitgate-Architects)**.

> [!CAUTION]
> The underlying code for this project was built with AI assistance (Google Antigravity / Gemini) and verified in-game.

> [!IMPORTANT]
> **P2P & Custom Games Only:** This project is built strictly for **peer-to-peer (P2P) custom lobbies, Map Editor ("The Lab"), and local quality-of-life improvements** on the P2P build of *Splitgate: Arena Reloaded* (where official servers and Merlin Anti-Cheat are disabled).

## Images
<table>
  <tr>
    <th><img src="https://raw.githubusercontent.com/Splitgate-Architects/Splitgate-Mods/refs/heads/master/assets/menu_start.png"></th>
    <th><img src="https://raw.githubusercontent.com/Splitgate-Architects/Splitgate-Mods/refs/heads/master/assets/menu_career.png"></th>
    <th><img src="https://raw.githubusercontent.com/Splitgate-Architects/Splitgate-Mods/refs/heads/master/assets/menu_career_stats.png"></th>
  </tr>
  <tr>
    <td><b>Start</b></td>
    <td><b>Career</b></td>
    <td><b>Stats</b></td>
  </tr>
</table>

## What's Inside?

Splitgate Reborn turns `PortalWars2` into an easily moddable, customizable community experience without modifying any `.pak` game files:

### Host-Only & Lab Mods *(work automatically for unmodded players who join your lobby)*
- **🛡️ `HostAdmin`** — Core P2P lobby moderation: kick/ban/whitelist, lobby lock, team/spectator switching, and the central `Core.HostBus`.
- **🗺️ `HostMaps`** — Category-aware map rotation (`arena`, `simulation`, `onslaught`), auto-playlist, and public `!vote` (`!1`/`!2`/`!3`).
- **⚙️ `HostMutators`** — Live gameplay mutators (`!grav`, `!speed`, `!jump`, `!jetpack`, `!damage`, `!hp`, `!wallrun`, `!walljump`) and presets (`!mode`).
- **⚡ `HostPerformance`** — Listen-server performance optimizer with automatic large-match scaling (zero bot nerfs).
- **🔎 `HostDiagnostics`** — Optional deep host inspection tools (disabled by default in `mods.txt`).
- **🧠 `BetterBots`** — Multithreaded C++ Utility-AI / FSM & Map-Portal-Graph bot engine (`betterbots_director.dll`) with switchable `custom_cpp`, `hybrid`, and `vanilla_unlocked` brain modes.
- **🤖 `BotChatter`** — Gives AI bots custom names and realistic, context-aware lobby chat & replies to players.
- **🧱 `LabBudget`** — Raises "The Lab" Map Editor global object budget cap (`5,000` -> `10,000`+ via `config.json`, live reload with `F7`).

### Client-Side Mods *(local UI, audio, spectator, and gameplay enhancements)*
- **🎨 `BetterUI`** — Cleans up dead live-service clutter and restores working **Settings** and **Career** (local stats & match history) tabs in the top bar.
- **🎵 `BetterMusic`** — Native in-process custom soundtrack player (`.mp3`, `.flac`, `.wav`, `.m4a`) with subfolder music packs, menu/match modes, and live chat/hotkey controls.
- **🎥 `BetterSpectator`** — Caster & spectator suite: 1–8 player slot switching, X-Ray team outlines (`X`), 3P player-locked camera (`V`), and Auto-Director (`G`).
- **🏃 `WallRun`** — Re-enables native wall-running & wall-jumping with smooth camera roll, speed FOV kick, 3P body lean, and wall footsteps.
- **💬 `BetterChat`** — Customizes chat window size, UI scale, screen position, and message fade timings.
- **⚡ `FastBoot`** — Skips startup splash screens, intro Bink videos, and the "Press Any Key" prompt (0% CPU once in Main Menu).
- **🖼️ `LoadingScreen`** — Replaces loading screens and title splash art at runtime from randomized `.png` / `.jpg` files.
- **ℹ️ `ModInfo`** — Shows your active mod count next to the bottom-right game version string.

## Quick Installation

### Option A: Release ZIP (Easiest — Recommended for Players)
1. Download the latest **`Splitgate-Reborn-vX.Y.Z.zip`** from [Releases](../../releases/latest).
2. Extract the contents directly into your game's `Win64` folder:
   ```text
   <Splitgate 2>\PortalWars2\Binaries\Win64\
   ```
   You should see `dwmapi.dll` and the `ue4ss\` folder next to `PortalWars2-Win64-Shipping.exe`.
3. Launch the game and play!

### Option B: Manual / Developer Setup (From Source)
1. Download official **UE4SS v4.0.0** (`UE4SS_v4.0.0.zip`, `Git SHA #30afe5ff`, standard release) from [RE-UE4SS Releases](https://github.com/UE4SS-RE/RE-UE4SS/releases/tag/v4.0.0) and extract it to `<Splitgate 2>\PortalWars2\Binaries\Win64\`.
2. Copy `ue4ss\` and `install_patch.bat` from this repository into `PortalWars2\Binaries\Win64\` (overwrite when asked).
3. Double-click **`install_patch.bat`** to patch `ue4ss\UE4SS.dll` locally (creates a `UE4SS.dll.orig` backup automatically).
4. Launch the game.

> **Tip:** To keep your original Steam install untouched, you can copy the game folder and create a `steam_appid.txt` containing `2918300` inside `PortalWars2\Binaries\Win64\`.

## Documentation & Wiki

Full guides, configuration tips, and every chat/console command are documented in our **[`docs/` Wiki](docs/README.md)**:

- **[Wiki Home](docs/README.md)** — Overview and navigation
- **[Getting Started](docs/Getting-Started.md)** — Installation, toggling mods in `mods.txt`, adding custom music/loading screens, and troubleshooting
- **[Host Mods Guide](docs/Host-Mods.md)** — `HostAdmin`, `HostMaps`, `HostMutators`, `HostPerformance`, `HostDiagnostics`, `BetterBots`, `BotChatter`, `LabBudget`
- **[Client Mods Guide](docs/Client-Mods.md)** — `BetterUI`, `BetterMusic`, `BetterSpectator`, `WallRun`, `BetterChat`, `FastBoot`, `LoadingScreen`, `ModInfo`
- **[Commands & Hotkeys Reference](docs/Commands-Reference.md)** — Complete list of all `!` chat commands, console commands, and hotkeys
- **[Mod Development & Building](docs/Mod-Development.md)** — How `SplitgateMods/` works, `sg2_core.lua`, building native C++ DLLs, and why stock UE4SS needs our patch

## Code vs. Assets Separation

To keep this repository clean, legal, and lightweight:
- **GitHub Repository:** Contains all Lua mods, configs, C++ plugin source code, engine layouts, and patchers.
- **GitHub Releases:** Bundles the ready-to-play release ZIP (including MIT-licensed `dwmapi.dll` and patched `UE4SS.dll`) + `SHA256SUMS.txt` for verification.
- **Community Discord:** Optional copyrighted/large media packs (custom music packs for `BetterMusic/music/`, custom `LoadingScreen` artwork) are shared separately on the **[Splitgate Architects Discord](https://discord.gg/zd3NVtknQV)**.

## License

Licensed under the [MIT License](LICENSE). Third-party notices are listed in [THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md).

> **Disclaimer:** *Splitgate Reborn* is an unofficial, community-made open-source project and is not affiliated with, endorsed, or sponsored by 1047 Games. *Splitgate* and related trademarks belong to their respective owners.
