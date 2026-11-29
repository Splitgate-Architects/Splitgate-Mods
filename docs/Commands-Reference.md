# Commands & Hotkeys Reference

All **In-Game Chat Commands** use `!` by default (configurable in each mod's `config.json`).  
**Console Commands** are typed into the UE4SS GUI console.

---

## 1. Keyboard Shortcuts (Hotkeys)

| Key | Plugin | Action | Configurable In |
| :---: | :--- | :--- | :--- |
| **`N`** | `BetterMusic` | Skip to next track | `BetterMusic/config.json` (`skip_hotkey`) |
| **`F5`** | `WallRun` | Reload `WallRun/config.json` | `WallRun/config.json` (`reload_hotkey`) |
| **`F6`** | `BetterMusic` | Cycle active music pack | `BetterMusic/config.json` (`cycle_pack_hotkey`) |
| **`F7`** | `LabBudget` | Reload `LabBudget/config.json` & apply budget | `LabBudget/config.json` (`reload_hotkey`) |
| **`F8`** | `BetterMusic` | Reload config & rescan `music/` folder | `BetterMusic/config.json` (`reload_hotkey`) |
| **`F9`** | `BetterChat` | Reload `BetterChat/config.json` & resize chat | `BetterChat/config.json` (`reload_hotkey`) |
| **`1`–`8`** | `BetterSpectator` | Switch to player slot 1–8 *(when spectating)* | `BetterSpectator/config.json` |
| **`X`** | `BetterSpectator` | Toggle X-Ray team outlines *(when spectating)* | `BetterSpectator/config.json` |
| **`V`** | `BetterSpectator` | Toggle 3P player-locked camera *(when spectating)* | `BetterSpectator/config.json` |
| **`G`** | `BetterSpectator` | Toggle Auto-Director *(when spectating)* | `BetterSpectator/config.json` |

---

## 2. Host Suite (`HostAdmin`, `HostMaps`, `HostMutators`, `HostDiagnostics`)

All `HostBus` commands work in **chat** with `!command` **and** in the **UE4SS console** with `ha_command` (e.g. `!map` = `ha_map`).

### Moderation & Core (`HostAdmin`)
| Command | Who Can Use | Description |
| :--- | :--- | :--- |
| `!players` | Host / Admin | Lists all connected players, `#id`, team, and status. |
| `!kick <#id\|name> [reason]` | Host / Admin | Kicks a player from the lobby. |
| `!ban <#id\|name> [reason]` | Host / Admin | Bans a player and saves them to `banlist.json` (auto-kicks on rejoin). |
| `!unban <UniqueId\|name>` | Host / Admin | Removes a player from `banlist.json`. |
| `!lock` / `!unlock` | Host / Admin | Locks or unlocks the lobby to new joining players. |
| `!team <#id\|name> <1\|2>` | Host / Admin | Moves a player to Team 1 or Team 2. |
| `!spec <#id\|name>` / `!play <#id\|name>` | Host / Admin | Moves a player to Spectator or back into play. |
| `!whitelist <add\|remove\|list> [target]` *(alias: `!wl`)* | **Host Only** | Grants or revokes command permissions for friends. |
| `!help` / `!mods` / `!reload` | Host / Admin | Lists commands, active mods, or reloads host configs. |

### Maps & Voting (`HostMaps`)
| Command | Who Can Use | Description |
| :--- | :--- | :--- |
| `!map [name\|index\|category\|/path]` | Host / Admin | Lists maps or travels to a map (`arena`, `simulation`, `onslaught`). |
| `!mapdirect <path>` / `!mapsolo <path>` | Host / Admin | Direct travel / solo travel to a map path. |
| `!nextmap [category]` | Host / Admin | Advances to the next map in the playlist. |
| `!autoplaylist [on\|off]` | Host / Admin | Toggles automatic map rotation when a match ends. |
| `!start` / `!restart` / `!endmatch` | Host / Admin | Starts, restarts, or ends the match and rotates. |
| `!vote [category]` | Host / Admin | Starts a timed map vote in chat. |
| `!1`, `!2`, `!3` | **Everyone (Public)** | Casts your vote during an active `!vote`. |

### Live Mutators (`HostMutators`)
| Command | Description |
| :--- | :--- |
| `!grav <mult>` / `!speed <mult>` / `!jump <mult>` / `!jetpack <mult>` | Adjusts movement/gravity multipliers live. |
| `!damage <mult>` / `!hp <mult>` | Adjusts weapon damage or max health multipliers. |
| `!wallrun <on\|off>` / `!walljump <on\|off>` | Enables or disables wall-running / wall-jumping for the lobby. |
| `!mode [preset]` / `!resetmods` | Applies a preset (`normal`, `lowgrav`, `turbo`, `moon`, `heavy`) or resets to `1.0x`. |
| `!time <seconds>` / `!bots <0-64>` / `!limit` | Sets match time, spawns/removes bots, or applies host limits. |

### Diagnostics (`HostDiagnostics`)
- **Chat:** `!inspect [deep|lobby]`
- **Console:** `ha_inspect_deep`, `ha_inspect_lobby`, `ha_test_servertravel`

---

## 3. `HostPerformance`, `BetterBots` & `BotChatter` *(Host)*

| Plugin | Chat Commands | Console Commands |
| :--- | :--- | :--- |
| **`HostPerformance`** | `!perf [inspect\|reload\|on\|off\|large\|auto]` | `hostperf_inspect`, `hostperf_reload`, `hostperf_restore`, `hostperf_force_large` |
| **`BetterBots`** | `!bots mode <custom\|hybrid\|vanilla>`, `!bots bench`, `!bots stats`, `!bots inspect`, `!bots scan`, `!bots reload`, `!bots on\|off` *(aliases: `!bb ...`)* | `betterbots_mode`, `betterbots_skill`, `betterbots_bench`, `betterbots_director_stats`, `betterbots_inspect`, `betterbots_scan_map`, `betterbots_reload`, `betterbots_apply`, `betterbots_restore` |
| **`BotChatter`** | `!botchat on\|off`, `!botreload`, `!bottest`, `!botnames` | `bc_reload`, `bc_test`, `bc_rename` |

---

## 4. Client Plugins (`BetterMusic`, `BetterUI`, `BetterSpectator`, etc.)

| Plugin | Chat Commands | Console Commands |
| :--- | :--- | :--- |
| **`BetterMusic`** | `!music [status\|classic\|modern\|on\|off\|skip\|pause\|resume\|packs\|pack <name>\|menupack <name>\|matchpack <name>\|featured\|vol <0-100>\|rescan\|inspect]` | `bettermusic_inspect`, `bettermusic_reload`, `bettermusic_skip`, `bettermusic_pack`, `bettermusic_mode` |
| **`BetterUI`** | `!inspect ui`, `!betterui reload`, `!betterui settings`, `!betterui career` | `betterui_inspect`, `betterui_reload`, `betterui_open_settings`, `betterui_stats_inspect`, `betterui_stats_test`, `betterui_stats_mock`, `betterui_match_stats` |
| **`BetterSpectator`** | `/spec <slot\|name>`, `!spec <slot\|name>` | Registered spectator slot/toggle commands |
| **`WallRun`** | *(Use `HostMutators` `!wallrun`/`!walljump` in lobbies)* | `wallrun_status`, `wallrun_inspect`, `wallrun_reload`, `wallrun_on`, `wallrun_off`, `wallrun_toggle`, `walljump_on`, `walljump_off`, `walljump_toggle`, `wallrun_fx_toggle`, `wallrun_jetpack_toggle` |
| **`BetterChat`** | — | `betterchat_reload`, `betterchat_inspect` |
| **`LabBudget`** | — | `labbudget_reload` |
| **`FastBoot`** | — | `fastboot_inspect`, `fastboot_reload` |
| **`LoadingScreen`** | — | `loadingscreen_inspect`, `loadingscreen_reload`, `loadingscreen_next` |
| **`ModInfo`** | — | `modinfo_inspect`, `modinfo_reload` |
