![image](https://raw.githubusercontent.com/Splitgate-Architects/Splitgate-Mods/refs/heads/master/assets/github_cover_small.png)

# Commands & Hotkeys

All Splitgate Reborn mods share **Reborn Core (`sg2_core.lua v2.1.0`)**, so every command uses the **`/`** prefix (`allow_legacy_bang_prefix: false`).

---

## Hotkeys

| Key | Mod | Action |
| :---: | :--- | :--- |
| **`F9`** | Reborn Core | Universal live reload for `reborn_core.json` and all active mod configs |
| **`F1`** | `BetterMusic` | Skip current track |
| **`F2`** | `BetterMusic` | Cycle active music pack |
| **`F3`** | `BetterMusic` | Pause or resume playback |
| **`Up` / `Down`** | `BetterChat` | Cycle sent chat and command input history |
| **`1`–`8`** / **`Ctrl+1`–`8`** / **`Alt+1`–`8`** | `BetterSpectator` | Switch to unlimited player slots `[1]`–`[8]`, `[C1]`–`[C8]` (9–16), `[A1]`–`[A8]` (17–24) *(spectator only)* |
| **`^` → `1`–`9`** / **`Numpad 1`–`9`** | `BetterSpectator` | Jump to saved per-map camera bookmark `1`–`9` (Official & Custom maps; `` ` `` on US layout) *(spectator only)* |
| **`^` → `Shift+1`–`9`** / **`Shift+Numpad 1`–`9`** | `BetterSpectator` | Save current camera view as per-map bookmark `1`–`9` *(spectator only)* |
| **`X`** | `BetterSpectator` | Toggle CustomDepth X-Ray team outlines *(spectator only)* |
| **`V`** | `BetterSpectator` | Cycle camera view (`1P` → `3P Orbit` → `3P Follow` → `1P`) *(spectator only)* |
| **`G`** | `BetterSpectator` | Toggle Auto-Director 2.0 *(spectator only)* |
| **`K`** / **`O`** | `BetterSpectator` | Jump to **Killer-Cam** (`K`) or **Objective-Cam** (`O`: Splitball, Bomb, Zone, Power-Weapon) *(spectator only)* |
| **`L`** | `BetterSpectator` | Print team-grouped player roster with exact slot prefixes *(spectator only)* |
| **`+` / `-`** | `BetterSpectator` | Adjust Free-Cam base fly speed (`0.25x`–`4.0x`, active in Free-Cam only) *(spectator only)* |

*(Optional: `WallRun` supports a configurable `toggle_hotkey` in `WallRun/config.json`, disabled by default.)*

---

## Reborn Core

| Command | Aliases | Description |
| :--- | :--- | :--- |
| `/help [Mod]` | — | Lists all registered `/` commands locally, or shows subcommands, aliases, and built-ins for a specific mod. |
| `/mods` | — | Lists all active mods registered with Reborn Core (synced with `mods.txt`). |
| `/reload [Mod\|all]` | — | Reloads `shared/reborn_core.json` and one or all active mods live (`F9`). |
| `/inspect <Mod\|core\|all> [mode]` | — | Writes JSON diagnostic snapshots (config, state, 30-event blackbox, or engine stats for `core`) to `SplitgateMods/_inspect/`. |
| `/prof [on\|off\|reset\|status]` | — | Controls the v2.1.0 cross-VM micro-profiler (`0.000 ms` fast-path when `off`). |

---

## LobbyHost

*100% Host-Only with 4 permission tiers (`Public` < `Trusted` < `Admin` < `Host`).*

| Command | Aliases | Description |
| :--- | :--- | :--- |
| `/help [command]` | — | *(Public, Remote)* Whispers available public/role commands to unmodded remote players. |
| `/map [category\|custom\|name\|index]` | — | *(Public list / Admin switch)* Lists official & `MapLoader` custom maps or travels to a map (+ optional `mode:<mode>` & `start`). |
| `/gamemode [name]` | `/gm` | *(Public list / Admin switch)* Lists official gamemodes or switches the active gamemode. |
| `/playlist [list\|set <name>\|auto <on\|vote\|off>\|fastskip ...]` | `/pl` | *(Public list / Admin set / Host auto & fastskip)* Manages map rotation playlists (`playlists.json`), auto-rotation/auto-vote, and fast-skip. |
| `/fastskip [always\|on_switch\|off]` | — | *(Host)* Configures post-match winner screen fast-skip behavior. |
| `/nextmap [now]` | — | *(Public view / Admin `now`)* Shows or immediately switches to the next queued map in rotation. |
| `/skipmap` | — | *(Admin)* Immediately skips to the next map in rotation. |
| `/votemap [playlist\|category]` | — | *(Admin)* Starts a 3-map public vote (option `4 = Extend` during active matches). |
| `/vote <1-4\|mapname\|extend>` | `/1`, `/2`, `/3`, `/4` | *(Public)* Casts or changes your vote during an active `/votemap`. |
| `/rtv` | `/rockthevote` | *(Public)* Votes to trigger an immediate `/votemap` once the threshold is reached. |
| `/nominate <mapname>` | `/nom` | *(Public)* Nominates an official or `MapLoader` custom map for the next vote. |
| `/start` | — | *(Admin)* Starts or shortens the pre-match countdown. |
| `/restart` | — | *(Admin)* Restarts the current match. |
| `/endmatch` | — | *(Host)* Cleanly ends the active match and advances rotation. |
| `/players` | `/who` | *(Public basic / Host + EOS-ID)* Lists connected players (`#id`, name, team, role tags, bots/spectators). |
| `/say <text>` | — | *(Admin)* Broadcasts a `[Server]` message to lobby/match chat. |
| `/kick <#id\|name> [reason]` | — | *(Admin)* Server-side kick with 3-second verification. |
| `/ban <#id\|name> [reason]` | — | *(Host)* Rename-safe permanent EOS-ID ban saved to `banlist.json`. |
| `/tempban <#id\|name> <min> [reason]` | `/tban` | *(Admin)* Rename-safe timed EOS-ID ban saved to `banlist.json`. |
| `/unban <name\|eos_id>` | — | *(Host)* Removes a ban entry from `banlist.json`. |
| `/banlist` | `/bans` | *(Admin)* Lists active bans in `banlist.json`. |
| `/votekick <#id\|name> [reason]` | `/vk` | *(Public)* Starts a Piqueserver-style votekick (kick + 30 min tempban; Host/Admin/Trusted immune). |
| `/y` | `/yes` | *(Public)* Votes yes on an active votekick. |
| `/cancel` | — | *(Admin)* Cancels an active votekick or map vote. |
| `/togglevotekick` | `/tvk` | *(Admin)* Enables or disables votekicks for the current session. |
| `/whitelist <add\|remove\|list> [target]` | `/wl` | *(Host)* Manages the `Admin` whitelist (`whitelist.json`). |
| `/trust <add\|remove\|list> [target]` | — | *(Admin)* Manages `Trusted` players (`trusted.json`; immune to votekick & spectator-AFK kick). |
| `/public` | — | *(Host)* Sets lobby privacy to Public. |
| `/private` | — | *(Host)* Sets lobby privacy to Private. |
| `/privacy [public\|private\|closed]` | — | *(Host)* Displays or changes the Custom Lobby join policy. |
| `/code [share]` | — | *(Public view / Admin `share`)* Whispers the lobby join code or broadcasts it to chat. |
| `/lock` | — | *(Host)* Locks the lobby to newly joining non-admins. |
| `/unlock` | — | *(Host)* Unlocks the lobby. |
| `/tm <#id\|name> [min]` | `/mute` | *(Admin)* Applies a timed lobby voice + `LobbyHost` command/vote mute. |
| `/unmute <#id\|name>` | — | *(Admin)* Removes a player's mute. |
| `/report <#id\|name> <reason>` | — | *(Public)* Logs a player report to `reports.log` and alerts the host locally. |
| `/forcespec [#id\|name]` | — | *(Public self / Admin others)* Moves a player cleanly into Spectator mode. |
| `/spec` *(Remote; local opt-in)* | — | *(Public self)* Remote spectator toggle for unmodded clients (`register_local_spec_command = false` by default). |
| `/play [#id\|name] [1\|2]` | — | *(Public self / Admin others)* Returns a spectator back into active play. |
| `/time <set\|add\|remove> <mm:ss>` | — | *(Admin)* Sets, adds, or subtracts remaining match time (`mm:ss`). |
| `/timeleft` | `/tl` | *(Public)* Displays remaining match time (`MM:SS`) and overtime/pause status. |
| `/pause` | — | *(Admin)* Pauses the active match (`TimeDilation` + match timer). |
| `/unpause` | — | *(Admin)* Resumes a paused match. |
| `/balance [auto <on\|off>]` | `/bal` | *(Admin)* Balances Team 1 & Team 2 immediately or toggles `auto_balance`. |
| `/shuffle` | `/scramble` | *(Admin)* Randomly shuffles teams. |
| `/team <#id\|name> <1\|2\|spec>` | — | *(Admin)* Moves a player to Team 1, Team 2, or Spectator. |
| `/swap <#A> <#B>` | — | *(Admin)* Swaps two players' teams/slots. |
| `/bot <set\|add\|remove\|clear> [0-64]` | `/spawnbots`, `/addbot`, `/addbots`, `/botadd`, `/botsadd`, `/removebot`, `/removebots`, `/botremove`, `/botsremove` | *(Admin)* Unified live bot control (spawn, add, remove, or clear bots). |
| `/kd [player]` | `/stats`, `/ratio` | *(Public)* Shows Kills, Deaths, Assists, K/D ratio, and Score. |
| `/grav [0.05-10.0]` | — | *(Admin)* Sets replicated GAS `GravityMultiplier`. |
| `/speed [0.1-10.0]` | — | *(Admin)* Sets replicated GAS `MaxSpeedModifier` + `MaxAccelerationModifier`. |
| `/jump [0.1-10.0]` | — | *(Admin)* Sets replicated GAS `JumpZVelocityMultiplier`. |
| `/jetpack [0.1-20.0]` | — | *(Admin)* Sets replicated GAS `ThrusterRechargeRateMultiplier` + `ThrusterInfo`. |
| `/damage [0.1-20.0]` | — | *(Admin)* Sets replicated GAS `OutgoingDamageMultiplier`. |
| `/hp [1-1000]` | — | *(Admin)* Sets replicated GAS `MaxHealth` + `Health`. |
| `/hwallrun [on\|off]` | — | *(Admin)* Toggles host-side wall-running. |
| `/hwalljump [on\|off]` | — | *(Admin)* Toggles host-side wall-jumping. |
| `/mode [preset]` | — | *(Public list / Admin apply)* Lists or applies mutator presets from `mutators.json`. |
| `/resetmods` | — | *(Admin)* Resets all active mutators back to vanilla (`1.0x`, `100 HP`). |
| `/limit` | — | *(Host)* Applies host Lab `BudgetLimit` and localization name limits. |
| `/perf [status\|telemetry\|inspect\|on\|off\|large\|auto]` | — | *(Host)* Displays host FPS, GT/RT/GPU ms, NetTick, and CVar diff status; toggles host performance profiles. |
| `/spawn <preset\|mesh_path> [scale] [mode]` | — | *(Admin)* Spawns a replicated physics or static prop in front of you (visible to unmodded clients). |
| `/spawnlist` | `/spawns` | *(Admin)* Lists all curated prop presets (`spawn_presets.json`) and active spawn count. |
| `/undospawn` | `/undo` | *(Admin)* Removes the most recently spawned prop. |
| `/clearspawns` | `/clearprops` | *(Admin)* Removes all spawned props in the current match. |

---

## BetterBots

| Command | Aliases | Description |
| :--- | :--- | :--- |
| `/bots [mode\|skill\|skins\|playbook\|chat\|names\|bench\|stats\|scan\|apply\|on\|off]` | `/bb` | Configures `BetterBots` 2.0 brain mode (`hybrid`, `custom_cpp`, `vanilla_unlocked`), skill, skins, playbook, names, chat, and diagnostics. |
| `/botchat [on\|off\|test\|names]` | — | Toggles event-driven bot chat, tests chat lines, or manages custom bot names. |

---

## BetterPerf

| Command | Aliases | Description |
| :--- | :--- | :--- |
| `/bperf [off\|ultra\|high\|medium\|low\|extralow\|export\|load\|presets\|delete\|default\|status\|custommaps\|cosmetics\|cvars]` | `/bp`, `/betterperf` | Applies scalability tiers, manages custom `presets/*.json`, and configures Lab-map culling, cosmetics throttling, and CVars. |
| `/bench [tier_or_custom] [baseline] [seconds] \| stop \| status` | — | Runs an in-game A/B frame-time benchmark comparing presets against your baseline. |

---

## BetterMusic

| Command | Aliases | Description |
| :--- | :--- | :--- |
| `/music [status\|classic\|modern\|on\|off\|skip\|pause\|resume\|packs\|pack <name>\|menupack <name>\|matchpack <name>\|featured\|vol <0-100>\|rescan]` | — | Controls playback mode, packs, volume, and folder rescanning for `bettermusic_audio.dll`. |

---

## BetterUI

| Command | Aliases | Description |
| :--- | :--- | :--- |
| `/ui [settings\|career\|stats <live\|reset>]` | `/betterui` | Opens restored **Settings** / **Career** tabs or inspects/resets local match stats. |

---

## BetterChat

| Command | Aliases | Description |
| :--- | :--- | :--- |
| `/history [N \| search <text> \| sent [N] \| clear [sent\|all] \| info]` | `/chatlog`, `/chathistory` | Queries, searches, or clears persistent received/sent chat logs. |

---

## BetterSpectator

*All commands & hotkeys require active Spectator Mode. Native SGAR spectator keys (`LMB`/`RMB`, `WASD`, `Q`/`E`, `F`, `H`, `Tab`, `Shift`/`Ctrl` hold speed, `F1`–`F8`) remain untouched.*

| Command | Aliases | Description |
| :--- | :--- | :--- |
| `/spec [list [team]]` | `/spectate`, `slots`, `roster` | Prints the team-grouped player roster with exact `[1]`/`[C1]`/`[A1]`/`[25]` slot prefixes. |
| `/spec <1-N \| c1-c8 \| a1-a8 \| name>` | — | Jumps directly to any player slot (unlimited, incl. bots) or partial/full player name. |
| `/spec next` / `/spec prev` | `previous` | Cycles to the next or previous living player. |
| `/spec team <1\|2>` | — | Jumps to or cycles through living players on Team 1 or Team 2. |
| `/spec xray` | — | Toggles CustomDepth X-Ray team outlines through walls (cleanly restored on exit). |
| `/spec 3p` / `/spec tpmode` | `tp`, `thirdperson` | Cycles `1P` → `3P Orbit` → `3P Follow` → `1P` or flips the 3P mode (`orbit`/`follow`). |
| `/spec freecam` / `/spec speed [0.25-4.0]` | `fc` | Enters Free-Cam or shows/sets the Free-Cam base fly speed multiplier. |
| `/spec auto` | `director` | Toggles Smart Auto-Director 2.0 (damage, proximity, killstreaks, objectives, min-hold & death-linger). |
| `/spec killer` / `/spec obj` | `k`, `objective`, `o` | Jumps to **Killer-Cam** or **Objective-Cam** (Splitball, Bomb, active Capture Zone, or Power-Weapon carrier). |
| `/spec cam <save\|del\|list\|name>` | `camera`, `bm` | Saves, recalls, lists, or deletes per-map camera bookmarks (`cameras/<MapKey>.json`, Official & Custom maps). |
| `/spec fov [0\|60-130]` | — | Shows or sets Spectator-only FOV (`0` = vanilla, restored on exit). |
| `/spec namescale <0.75-2.5>` | — | Adjusts overhead spectator nameplate scaling. |

---

## QuickMatch

| Command | Aliases | Description |
| :--- | :--- | :--- |
| `/quickmatch [test\|region]` | `/qm` | Triggers a Quick Match lobby search, runs a dry test scan, or checks region settings. |

---

## LoadingScreen

| Command | Aliases | Description |
| :--- | :--- | :--- |
| `/loading next` | — | Cycles to the next custom loading screen image in `LoadingScreen/loading/`. |

---

## LabOfficals

| Command | Aliases | Description |
| :--- | :--- | :--- |
| `/laboff [status\|apply\|toggle\|diff]` | `/labofficals` | Shows native hook status, toggles Official-map Lab editing, re-applies editor state, or writes a diff snapshot. |

---

## CustomThemes

*(Disabled by default — set `CustomThemes : 1` in `SplitgateMods/mods.txt` to enable.)*

| Command | Aliases | Description |
| :--- | :--- | :--- |
| `/theme [on\|off\|vanilla\|<name>\|list\|lab <on\|off>\|status]` | `/themes`, `/customthemes` | Lists or applies UI color themes (`default`, `lab_dark`, `reborn`), toggles Lab dark mode, or restores vanilla colors. |

---

## WallRun

*(Disabled by default — set `WallRun : 1` in `SplitgateMods/mods.txt` to enable.)*

| Command | Aliases | Description |
| :--- | :--- | :--- |
| `/wallrun [on\|off\|toggle\|status\|fx\|jetpack]` | — | Toggles native wall-running, inspects status, or adjusts wallrun FX / jetpack behavior. |
| `/walljump [on\|off\|toggle]` | — | Toggles native wall-jumping. |

---

*(Note: `FastBoot`, `ModInfo`, `LabBudget`, and `MapLoader` do not register custom slash commands; use `F9` / `/reload <Mod>` and `/inspect <Mod>`.)*
