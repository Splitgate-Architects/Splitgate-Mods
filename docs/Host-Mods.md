# Host & Map Lab Mods

These plugins run on the **lobby host's** PC (or inside **The Lab** Map Editor).  
Friends who join your P2P custom lobby **do not need any mods installed** to see and play with these features.

---

## 🛡️ `HostAdmin` — Moderation & Core Host Hub

`HostAdmin` is the central moderation plugin (and primary provider of `Core.HostBus`). It lets P2P hosts manage players using simple `!` chat commands or `ha_<command>` console commands:
- View connected players (`!players`), kick or permanently ban troublemakers (`!kick`, `!ban`, `!unban` via `banlist.json`).
- Lock or unlock the lobby (`!lock`, `!unlock`), move players between teams (`!team`), or move players to spectator/play (`!spec`, `!play`).
- Grant command permissions to trusted friends via `whitelist.json` (`!whitelist add <player>` / `!wl`).

**Config:** `SplitgateMods/HostAdmin/` (`config.json`, `banlist.json`, `whitelist.json`)

---

## 🗺️ `HostMaps` — Map Rotation & Public Voting

Connected to `Core.HostBus` (works standalone too if `HostAdmin` is off):
- Jump to any map by name, index, or category (`!map`, `!mapdirect`, `!mapsolo`, `!nextmap`).
- Enable automatic playlist rotation between matches (`!autoplaylist on|off`).
- Start, restart, or end matches (`!start`, `!restart`, `!endmatch`).
- Run a timed **public map vote** (`!vote`): anyone in the lobby can type `!1`, `!2`, or `!3` in chat to vote.

**Config:** `SplitgateMods/HostMaps/maps.json`

---

## ⚙️ `HostMutators` — Live Gameplay Mutators

Connected to `Core.HostBus` (works standalone too):
- Adjust physics and rules live: `!grav`, `!speed`, `!jump`, `!jetpack`, `!damage`, `!hp`, `!wallrun`, `!walljump`.
- Apply one-command presets (`!mode lowgrav`, `!mode turbo`, `!mode moon`, `!mode heavy`, `!mode normal`) or reset everything (`!resetmods`).
- Adjust match timer (`!time`), dynamic bot count (`!bots`), or host limits (`!limit`).

**Config:** `SplitgateMods/HostMutators/mutators.json` *(or `HostAdmin/mutators.json`)*

---

## ⚡ `HostPerformance` — Listen-Server Optimizer

A 100% host-only optimizer designed for smooth P2P hosting with **zero bot nerfs** (never slows down AI ticks or disables bot portals):
- Automatically scales host-side client offload when match population exceeds the threshold (default `8` players) and restores defaults in smaller matches or menus.
- Control via `!perf [inspect|reload|on|off|large|auto]` or console (`hostperf_inspect`, `hostperf_reload`, `hostperf_restore`, `hostperf_force_large`).

**Config:** `SplitgateMods/HostPerformance/config.json`

---

## 🔎 `HostDiagnostics` — Host Debug & Inspection Tools

Disabled by default (`HostDiagnostics : 0` in `mods.txt`). Provides deep host inspection commands for mod authors and troubleshooters (`!inspect [deep|lobby]`, `ha_inspect_deep`, `ha_inspect_lobby`, `ha_test_servertravel`).

---

## 🧠 `BetterBots` — Multithreaded C++ Bot AI Engine

Replaces or enhances stock AI bots on the host using a dedicated multithreaded C++ engine (`betterbots_director.dll`) and precomputed Map-Portal-Graphs (`maps/<MapName>.json`):
- **Three Brain Modes (`brain_mode`):**
  1. `custom_cpp`: Runs our multithreaded C++ Utility-AI / FSM + AI-LOD (Hot/Warm/Cold) + portal flanks/peeks/escapes + human-like aim & unstuck watchdog.
  2. `hybrid`: Keeps stock HTN combat active while injecting C++ Map-Portal-Graph portal tactics.
  3. `vanilla_unlocked`: Stage 1 stock unlocker baseline.
- **Controls:** `!bots mode custom|hybrid|vanilla`, `!bots bench`, `!bots stats`, `!bots inspect`, `!bots scan`, `!bots reload`, `!bots on|off` (or `!bb ...` to avoid conflict with `!bots <count>`).

**Config:** `SplitgateMods/BetterBots/config.json` & `maps/`

---

## 🤖 `BotChatter` — Custom Bot Names & AI Lobby Chat

Gives AI bots unique names from `bot_names.json` and makes them send context-aware chat messages (pre-match, kills, deaths, revenge, streaks, match-end, and replies to players) visible to everyone in the lobby.
- **Host Controls:** `!botchat on|off`, `!botreload`, `!bottest`, `!botnames` (console: `bc_reload`, `bc_test`, `bc_rename`).

**Config:** `SplitgateMods/BotChatter/` (`config.json`, `bot_names.json`, `phrases.json`)

---

## 🧱 `LabBudget` — Expanded Map Editor Budget

Raises the global object budget cap inside **The Lab** (Map Editor) from `5,000` to `10,000`+ (`SplitgateMods/LabBudget/config.json`). Press **`F7`** in-game (or run `labbudget_reload`) to apply changes without restarting. *(Off by default in `mods.txt` — set `LabBudget : 1` when building large maps.)*
