![image](https://raw.githubusercontent.com/Splitgate-Architects/Splitgate-Mods/refs/heads/master/assets/github_cover_small.png)

# Splitgate Reborn (`Splitgate-Mods`)

**UE4SS v4.0.0 framework, native C++ plugins, and community Lua mods for Splitgate 2 / Splitgate: Arena Reloaded (`PortalWars2`, UE 5.5.4 P2P build, v2.1.0)** by **[Splitgate Architects](https://github.com/Splitgate-Architects)**.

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

## Feature Highlights

Splitgate Reborn turns `PortalWars2` into a modular, community-driven modding platform without touching any `.pak` game files:

- **Unified Reborn Core (`sg2_core.lua v2.1.0`):** Single `/` command system (`/help`, `/mods`, `/reload`, `/inspect`, `/prof`), **`F9`** universal live config reload, event-driven `Core.OnWorldTransition` cleanup, and a zero-overhead cross-VM micro-profiler.
- **Zero-Install P2P Hosting (`LobbyHost` v2.0 + `BetterBots` 2.0):** Full listen-server moderation, EOS-ID bans, map rotation & `/votemap`, replicated GAS mutators, host performance telemetry, and a multithreaded C++ AI Director — all working automatically for unmodded friends who join your lobby.
- **Client Performance & Benchmarking (`BetterPerf` v1.2.2):** Six scalability presets (`off` to `extralow`), custom JSON `presets/`, Lab-map culling, and live `/bench` A/B frame-time testing.
- **Map Lab & Community Maps (`LabOfficals`, `LabBudget`, `MapLoader`):** Edit Official Arena maps in *The Lab* (`labofficals_native.dll`), double the object budget (`10,000`), and drop `.bin` community maps directly into `MapLoader/maps/`.
- **Modernized FrontEnd, Audio & Casting:** Decluttered menus with restored **Settings** & **Career** tabs (`BetterUI`), one-click **Quick Match** (`QuickMatch`), Windows Media Foundation custom music packs (`BetterMusic`, **`F1`–`F3`**), caster tools (`BetterSpectator`), context-aware chat history (`BetterChat`), and optional `CustomThemes` & `WallRun`.

---

## Quick Navigation

| Guide | What You'll Find |
| :--- | :--- |
| **[Getting Started](docs/Getting-Started.md)** | 3-step installation, `mods.txt` toggling, `F9` / `/help`, user folders cheat sheet, and Discord bug reports (`/inspect`). |
| **[Mods Guide](docs/Mods-Guide.md)** | Descriptions, features, and `.json` config options for all 14 active and 2 optional mods. |
| **[Commands & Hotkeys](docs/Commands.md)** | Complete reference tables for every `/command`, alias, and hotkey across Reborn Core and all mods. |
| **[Mod Development](docs/Mod-Development.md)** | Reborn Core `v2.1.0` APIs, copy-paste Lua starter template, and MSVC x64 build commands for all 6 native C++ DLLs. |
| **[AI Workflow](docs/AI-Workflow.md)** | How Splitgate Reborn uses `CXXHeaderDump`, FModel exports, `/inspect` snapshots, and Blueprint-First planning with AI. |

---

## Mod Overview (v2.1.0)

Controlled via `ue4ss/SplitgateMods/mods.txt` (`14` active `1`, `2` optional `0`).

| Mod | Type | Default | What It Does | Links |
| :--- | :--- | :---: | :--- | :--- |
| 🛡️ **`LobbyHost`** | Host-Only | `ON (1)` | Unified host suite: map rotation & `/votemap`, EOS bans/moderation, match & bot control, replicated mutators, and `/perf` telemetry. | [Guide](docs/Mods-Guide.md#lobbyhost) · [Commands](docs/Commands.md#lobbyhost) |
| 🤖 **`BetterBots`**| Host-Only | `ON (1)` | Multithreaded C++ AI Director (`betterbots_director.dll`), portal-wall graphs, playbook imitation, bot skins, custom names, and reactive bot chat. | [Guide](docs/Mods-Guide.md#betterbots) · [Commands](docs/Commands.md#betterbots) |
| 🧱 **`LabBudget`** | Map Lab | `ON (1)` | Raises *The Lab* Map Editor global object budget cap (`5,000` -> `10,000` via `config.json`). | [Guide](docs/Mods-Guide.md#labbudget) · [Core](docs/Commands.md#reborn-core) |
| 🗺️ **`LabOfficals`** | Map Lab | `ON (1)` | Unlocks *The Lab* editor on Official Arena maps (`labofficals_native.dll`) while preserving `mapDataAssetName` on save. | [Guide](docs/Mods-Guide.md#labofficals) · [Commands](docs/Commands.md#labofficals) |
| 🗺️ **`MapLoader`** | Client / Lab | `ON (1)` | Loads `.bin` community maps from `MapLoader/maps/` into the Community tab (`maploader_native.dll`) without editing `CloudSaveManifest.json`. | [Guide](docs/Mods-Guide.md#maploader) · [Core](docs/Commands.md#reborn-core) |
| ⚡ **`BetterPerf`** | Client-Side | `ON (1)` | Scalability tiers (`off`–`extralow`), custom `presets/`, Lab-map culling, cosmetic throttling, and live `/bench` A/B benchmarking. | [Guide](docs/Mods-Guide.md#betterperf) · [Commands](docs/Commands.md#betterperf) |
| 🎵 **`BetterMusic`** | Client-Side | `ON (1)` | Windows Media Foundation (`mfplay.dll`) custom music player (`F1` Skip, `F2` Cycle Pack, `F3` Pause/Resume) with menu/match packs. | [Guide](docs/Mods-Guide.md#bettermusic) · [Commands](docs/Commands.md#bettermusic) |
| 🎨 **`BetterUI`** | Client-Side | `ON (1)` | Declutters dead live-service UI, restores **Settings** and **Career** tabs, and tracks local match stats (`local_stats.json`). | [Guide](docs/Mods-Guide.md#betterui) · [Commands](docs/Commands.md#betterui) |
| 🚀 **`QuickMatch`** | Client-Side | `ON (1)` | One-click **QUICK MATCH** button on the Play screen that filters and joins the best public P2P lobby by region priority. | [Guide](docs/Mods-Guide.md#quickmatch) · [Commands](docs/Commands.md#quickmatch) |
| 💬 **`BetterChat`** | Client-Side | `ON (1)` | Per-screen chat sizing/positioning, Up/Down input history, and persistent `/history` chat logs. | [Guide](docs/Mods-Guide.md#betterchat) · [Commands](docs/Commands.md#betterchat) |
| 🎥 **`BetterSpectator`** | Client-Side | `ON (1)` | Caster suite: `1`–`8` player slots (incl. bots), X-Ray outlines (`X`), 3P lock camera (`V`), and Auto-Director (`G`). | [Guide](docs/Mods-Guide.md#betterspectator) · [Commands](docs/Commands.md#betterspectator) |
| ⚡ **`FastBoot`** | Client-Side | `ON (1)` | Skips boot videos and "Press Any Key" with a custom native splash (`fastboot_splash.dll`), then unloads itself at the Main Menu. | [Guide](docs/Mods-Guide.md#fastboot) · [Core](docs/Commands.md#reborn-core) |
| 🌅 **`LoadingScreen`** | Client-Side | `ON (1)` | Replaces loading screens and splash art at runtime from `.png` / `.jpg` files in `LoadingScreen/loading/`. | [Guide](docs/Mods-Guide.md#loadingscreen) · [Commands](docs/Commands.md#loadingscreen) |
|ℹ️ **`ModInfo`** | Client-Side | `ON (1)` | Displays `Splitgate Reborn v2.1 - (X Mods Loaded)` in the Main Menu bottom-right corner. | [Guide](docs/Mods-Guide.md#modinfo) · [Core](docs/Commands.md#reborn-core) |
| 🖌️ **`CustomThemes`** | Client-Side | `OFF (0)` | Modular JSON UI color engine (`themes/default.json`, `lab_dark.json`, `reborn.json`) for FrontEnd menus & The Lab Dark Mode. | [Guide](docs/Mods-Guide.md#customthemes) · [Commands](docs/Commands.md#customthemes) |
| 🏃 **`WallRun`** | Client-Side | `OFF (0)` | Experimental native wall-running & wall-jumping (`wallrun_native.dll`) with 1P camera roll, FOV kick, and wall footsteps. | [Guide](docs/Mods-Guide.md#wallrun) · [Commands](docs/Commands.md#wallrun) |

---

## Quick Installation

1. Download **`Splitgate-Reborn-v2.1.0.zip`** from [Releases](../../releases/latest).
2. Extract the contents of `Splitgate Reborn\` directly into `<Splitgate 2>\PortalWars2\Binaries\Win64\` (so `dwmapi.dll` and `ue4ss\` sit next to `PortalWars2-Win64-Shipping.exe`).
3. Launch the game!

For manual source/UE4SS patching, `mods.txt` setup, custom content folders, and troubleshooting, see **[Getting Started](docs/Getting-Started.md)**.

---

## Code vs. Assets Separation

To keep this repository clean, legal, and lightweight:
- **GitHub Repository:** Contains all Lua mods, configs, C++ plugin source code, engine layouts, and release/build scripts.
- **GitHub Releases:** Bundles the ready-to-play release ZIP (including MIT-licensed `dwmapi.dll` and patched `UE4SS.dll`) + `SHA256SUMS.txt` for verification.
- **Community Discord:** Optional copyrighted/large media packs (custom music packs for `BetterMusic/music/`, custom `LoadingScreen` artwork, community `.bin` maps) are shared separately on the **[Splitgate Architects Discord](https://discord.gg/zd3NVtknQV)**.

---

## License

Licensed under the [MIT License](LICENSE). Third-party notices are listed in [THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md).

## Disclaimer

Splitgate Reborn is an independent community modding project and is not affiliated with, endorsed by, or supported by 1047 Games. Designed exclusively for peer-to-peer custom games and local use on the `PortalWars2` P2P build; no official game assets or binaries are redistributed in this repository.
