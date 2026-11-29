# Splitgate Reborn Wiki

Welcome to the official documentation for **Splitgate Reborn** (`Splitgate-Mods`) — a lightweight, open-source modding framework and plugin suite for **Splitgate 2 / Splitgate: Arena Reloaded** (`PortalWars2` P2P build).

Everything here is designed to be **simple, safe, and modular**: you can turn any plugin on or off with a single number, customize settings in plain `.json` files, and never touch the game's original `.pak` files.

---

## Wiki Pages

| Page | What You'll Learn |
| :--- | :--- |
| **[Getting Started](Getting-Started.md)** | How to install, enable/disable mods, add your own music or loading screens, and fix common issues. |
| **[Host & Lab Mods](Host-Mods.md)** | Plugins for P2P lobby hosts and Map Lab creators (`HostAdmin`, `HostMaps`, `HostMutators`, `HostPerformance`, `HostDiagnostics`, `BetterBots`, `BotChatter`, `LabBudget`). |
| **[Client Mods](Client-Mods.md)** | Plugins for your own game (`BetterUI`, `BetterMusic`, `BetterSpectator`, `WallRun`, `BetterChat`, `FastBoot`, `LoadingScreen`, `ModInfo`). |
| **[Commands & Hotkeys Reference](Commands-Reference.md)** | Every `!` chat command, console command, and keyboard shortcut in one place. |
| **[Mod Development & Technical Notes](Mod-Development.md)** | How `SplitgateMods/` works, building the native C++ DLLs, and how our UE4SS patch works. |

---

## Plugin Overview at a Glance

| Plugin | Type | Default (`mods.txt`) | Works for Unmodded Friends? | What It Does |
| :--- | :--- | :---: | :---: | :--- |
| **`HostAdmin`** | Host-Only | ON (`1`) | Yes | Kick/ban/whitelist, lobby lock, team/spectator switching. |
| **`HostMaps`** | Host-Only | ON (`1`) | Yes | Map rotation, auto-playlist, and public `!vote` (`!1`/`!2`/`!3`). |
| **`HostMutators`** | Host-Only | ON (`1`) | Yes | Live physics/gameplay mutators (`!grav`, `!speed`, `!mode`, etc.). |
| **`HostPerformance`** | Host-Only | ON (`1`) | Yes | Host listen-server optimizer with auto large-match scaling. |
| **`HostDiagnostics`** | Host-Only | OFF (`0`) | Yes | Developer/debug inspection commands (`!inspect`, `ha_inspect_deep`). |
| **`BetterBots`** | Host-Only | ON (`1`) | Yes | Multithreaded C++ Utility-AI & Map-Portal-Graph bot engine. |
| **`BotChatter`** | Host-Only | ON (`1`) | Yes | Custom bot names and realistic, reactive AI bot chat in lobbies. |
| **`LabBudget`** | Host / Editor | OFF (`0`) | N/A | Raises "The Lab" Map Editor object budget limit (`5,000` -> `10,000`+). |
| **`BetterUI`** | Client-Side | ON (`1`) | Local only | Cleans up the Main Menu and restores working **Settings** and **Career** tabs. |
| **`BetterMusic`** | Client-Side | ON (`1`) | Local only | Plays your own `.mp3`/`.flac` music packs inside the game. |
| **`BetterSpectator`** | Client-Side | OFF (`0`) | Local only | Caster suite: 1–8 slot switching, X-Ray outlines (`X`), 3P cam (`V`), Auto-Director (`G`). |
| **`WallRun`** | Client-Side | OFF (`0`) | Local only | Re-enables native wall-running & wall-jumping with camera roll and footsteps. |
| **`BetterChat`** | Client-Side | ON (`1`) | Local only | Resizes, scales, and repositions the text chat box. |
| **`FastBoot`** | Client-Side | ON (`1`) | Local only | Skips startup splash screens, intro videos, and "Press Any Key". |
| **`LoadingScreen`** | Client-Side | ON (`1`) | Local only | Replaces loading screens and title splash art with randomized `.png`/`.jpg`s. |
| **`ModInfo`** | Client-Side | ON (`1`) | Local only | Shows how many mods are loaded next to the bottom-right version number. |
