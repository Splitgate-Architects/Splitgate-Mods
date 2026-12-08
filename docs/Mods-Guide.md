![image](https://raw.githubusercontent.com/Splitgate-Architects/Splitgate-Mods/refs/heads/master/assets/github_cover_small.png)

# Mods Guide

All **16 Splitgate Reborn mods** (14 active + 2 optional) are standalone plugins under `ue4ss/SplitgateMods/`, controlled by `SplitgateMods/mods.txt` and configured via plain `.json` files. Press **`F9`** at any time to live-reload config changes.

---

## Host & Map Lab Mods

> Host-Only mods run on the lobby host's PC — friends joining your P2P custom lobby do **not** need any mods installed.

### LobbyHost
- **Type:** `Host-Only` | **Default:** `ON (1)` | **Version:** `v2.0` | **Commands:** [LobbyHost Commands](Commands.md#lobbyhost)

`LobbyHost` is the unified P2P listen-server suite combining map rotation, moderation, match control, replicated gameplay mutators, runtime prop & physics spawning, and host performance optimization into one conflict-free plugin. It includes 4-tier permissions (`Public` < `Trusted` < `Admin` < `Host`), incremental `PortalWars2.log` EOS-ID parsing for rename-safe bans, Piqueserver-style `/votemap` & `/rtv`, 2-stage AFK handling, live bot spawning, `/spawn` props (such as the Oasis beachball, basketballs, and arena ramps visible to unmodded clients), and zero-freeze CVar telemetry.

- **Config files (`SplitgateMods/LobbyHost/`):**
  - `config.json` — General permissions, remote `/help`, AFK timeouts, auto-balance, spawner limits (`modules.spawner`), and feature toggles.
  - `maps.json` & `playlists.json` — Official + `MapLoader` custom map pool and playlist rotations.
  - `banlist.json`, `whitelist.json`, `trusted.json` — Persistent EOS-ID bans, Admin whitelist, and Trusted players.
  - `mutators.json` — Named gameplay presets (`normal`, `lowgrav`, `turbo`, `moon`, `heavy`) for `/mode`.
  - `spawn_presets.json` — 13 curated physics & static prop presets (`beachball`, `basketball`, `ramp`, `crate`, etc.) for `/spawn`.
  - `perf_config.json` — Large-match auto-scaling, human-only bandwidth scaling, and `/perf` telemetry thresholds.

### BetterBots
- **Type:** `Host-Only` | **Default:** `ON (1)` | **Version:** `v2.0.0` | **Native DLL:** `betterbots_director.dll` | **Commands:** [BetterBots Commands](Commands.md#betterbots)

`BetterBots` 2.0 replaces stock bot behavior on the host with a low-priority multithreaded C++ AI Director, portal-wall graphs, Human Playbook imitation, host-side bot cosmetics visible to unmodded players, and merged bot renaming + reactive chatter (`BotChatter` is now built directly into `BetterBots`). Switch between `hybrid` (recommended), `custom_cpp`, and `vanilla_unlocked` brain modes live via `/bots mode`.

- **Config files (`SplitgateMods/BetterBots/`):**
  - `config.json` — `ai.brain_mode`, skill tuning, skins, playbook learning, and chatter intervals.
  - `bot_names.json` & `phrases.json` — Custom bot display names and event-driven chat lines.
  - `maps/*.json` — 36 per-map portal-wall graphs and learned human playbook data.

### LabBudget
- **Type:** `Map Lab` | **Default:** `ON (1)` | **Commands:** [Core Reload & Inspect](Commands.md#reborn-core)

`LabBudget` raises the global object placement budget inside *The Lab* Map Editor from `5,000` to `10,000`+ using a one-shot `StaticFindObject` patch on `CC1047Config.BudgetLimit`. Once applied, it idles at 0% CPU until you trigger `F9` or `/reload LabBudget`.

- **Config (`SplitgateMods/LabBudget/config.json`):** `enabled` (`true`), `budget_limit` (`10000`), `debug_logging` (`false`).

### LabOfficals
- **Type:** `Map Lab` | **Default:** `ON (1)` | **Version:** `v1.0.0` | **Native DLL:** `labofficals_native.dll` | **Commands:** [LabOfficals Commands](Commands.md#labofficals)

`LabOfficals` unlocks *The Lab* editor on Official Arena maps by patching `UCF1047EditTimeSpawnSelectionComponent::ChoosePlayerStart` to fall back to standard `AGF1047PlayerStart` / `APlayerStart` spawns when no creative spawn actors exist. It preserves `mapDataAssetName` when saving `.bin` files so remixed official maps work natively for unmodded P2P friends.

- **Config (`SplitgateMods/LabOfficals/config.json`):** `enabled` (`true`) and fallback/HUD options; inspect live state via `/laboff diff` or `/inspect LabOfficals`.

### MapLoader
- **Type:** `Client / Lab` | **Default:** `ON (1)` | **Version:** `v1.1.0` | **Native DLL:** `maploader_native.dll` | **Commands:** [Core Reload & Inspect](Commands.md#reborn-core)

`MapLoader` scans local `.bin` custom Lab maps from `MapLoader/maps/` and injects them into the in-game **Community** maps tab through `CloudSaveSubsystem` / `BakedUgc` hooks. It never modifies `CloudSaveManifest.json`, works for new players without an existing CloudSave `OwnerId`, and lets unmodded clients join when you host those maps.

- **Config & Maps (`SplitgateMods/MapLoader/`):**
  - `config.json` — `keep_baked_maps`, recursive folder scanning, and manifest refresh options.
  - `maps/` — Drop `.bin` files (and optional `<map>.json` metadata sidecars) here.

---

## Client-Side Mods (Active by Default)

> Client-Side mods run locally on your PC to improve performance, UI, audio, matchmaking, and casting.

### BetterPerf
- **Type:** `Client-Side` | **Default:** `ON (1)` | **Version:** `v1.2.2` | **Commands:** [BetterPerf Commands](Commands.md#betterperf)

`BetterPerf` gives you instant client-side graphics scalability presets (`off`, `ultra`, `high`, `medium`, `low`, `extralow`) targeting real Splitgate 2 GPU bottlenecks (such as volumetric fog, motion blur/bloom, and cosmetic/widget CVars) without placebo tweaks. It also includes `UCC1047ObjectRegistry` draw-distance culling for massive custom Lab maps, cosmetic actor throttling, and a built-in `/bench` A/B frame-time benchmarker.

- **Config files (`SplitgateMods/BetterPerf/`):**
  - `config.json` — `preset` (`"off"`), `save_preset_on_command`, `streaming_pool_mb`, `postprocess`, `custom_maps` (block culling & `protect_edit_mode`), `cosmetics`, `bench`, and `cvar_overrides`.
  - `presets/*.json` — Saved user/community presets managed with `/bperf export` and `/bperf load`.

### BetterMusic
- **Type:** `Client-Side` | **Default:** `ON (1)` | **Version:** `v1.0.0` | **Native DLL:** `bettermusic_audio.dll` | **Commands:** [BetterMusic Commands](Commands.md#bettermusic)

`BetterMusic` plays your own `.mp3`, `.flac`, `.wav`, `.m4a`, `.aac`, and `.wma` tracks directly inside the game process via **Windows Media Foundation (`mfplay.dll`)**, so Discord streams, OBS, and the Windows Volume Mixer capture your soundtrack automatically. It syncs with in-game Wwise music mute state and supports `modern` (continuous) and `classic` (menus/lobbies only) modes, plus **`F1`** (Skip), **`F2`** (Cycle Pack), and **`F3`** (Pause/Resume) hotkeys.

- **Config & Packs (`SplitgateMods/BetterMusic/`):**
  - `config.json` — `mode` (`"modern"` / `"classic"`), `active_packs`, menu/match volume levels, and hotkeys (`F1`, `F2`, `F3`).
  - `music/<PackName>/` — Audio folders (supports optional `menu/` and `match/` subfolders).

### BetterUI
- **Type:** `Client-Side` | **Default:** `ON (1)` | **Commands:** [BetterUI Commands](Commands.md#betterui)

`BetterUI` overhauls the FrontEnd for the P2P era with O(1) widget caching: it hides dead live-service panels (newsfeed, expired XP boosts, obsolete currencies) and restores functional **SETTINGS** and **CAREER** (`MyStats` & `Leaderboard`) tabs. Match performance is tracked locally in `local_stats.json` (UI themes live in `CustomThemes`).

- **Config & Data (`SplitgateMods/BetterUI/`):** `config.json` (panel visibility & tab settings) and `local_stats.json` (local career stats store).

### QuickMatch
- **Type:** `Client-Side` | **Default:** `ON (1)` | **Commands:** [QuickMatch Commands](Commands.md#quickmatch)

`QuickMatch` repurposes the upper Home Screen Play card into a one-click **QUICK MATCH** button while leaving the bottom `PLAY` button vanilla. When clicked, it silently queries `SBP_CustomLobbyBrowser_V2`, filters open public lobbies, ranks them by your region priority chain, player count, and in-progress bonus, and joins automatically.

- **Config (`SplitgateMods/QuickMatch/config.json`):** Region priority order, lobby filters, and `/quickmatch` test options.

### BetterChat
- **Type:** `Client-Side` | **Default:** `ON (1)` | **Commands:** [BetterChat Commands](Commands.md#betterchat)

`BetterChat` adapts the text chat box size and screen placement automatically across `main_menu`, `lobby`, `loadout`, `ingame`, and `settings` contexts. It adds terminal-style **Up / Down** input recall and persists chat history locally so `/history` works across restarts without mid-match disk hitches.

- **Config & Logs (`SplitgateMods/BetterChat/`):** `config.json` (per-screen layout profiles & history limits), `chat_history.json`, `sent_history.json`, and `chat_log.txt`.

### BetterSpectator *(v2.0.0 — Esports / Caster Edition)*
- **Type:** `Client-Side` | **Default:** `ON (1)` | **Commands:** [BetterSpectator Commands](Commands.md#betterspectator)

`BetterSpectator` turns Spectator Mode into a full esports observer suite while staying dormant (~0.01 ms idle) during normal gameplay and leaving all native SGAR spectator controls (`LMB`/`RMB`, `WASD`, `Q`/`E`, `F`, `H`, `Tab`, `Shift`/`Ctrl`, `F1`–`F8`) untouched:

- **Unlimited Dynamic Slots (>8 Players):** Classic `[1]`–`[4]` / `[5]`–`[8]` for 4v4, and sequential 8-slot banks for larger lobbies (8v8, 12v12, FFA/BR) — `[1]`–`[8]` (`1`–`8`), `[C1]`–`[C8]` (`Ctrl+1`–`8`), `[A1]`–`[A8]` (`Alt+1`–`8`), `[25+]` (`/spec`) with team-grouped roster (`L`) and bot spectating unlocked.
- **Leak-Free X-Ray Team Outlines (`X`):** Native CustomDepth team outlines with guaranteed restoration on exit (`ForceRestoreAll` + bounded 5s post-exit cleanup guard so enemy outlines never leak into active gameplay).
- **Camera Modes & Per-Map Bookmarks:** Cycle `1P` → `3P Orbit` → `3P Follow` (`V`), adjust Free-Cam base fly speed (`+`/`-`), set optional Spectator-only FOV (`spectator_fov`), and save/recall per-map camera positions for both Official and Custom/Lab maps (`^` → `1`–`9` / `Numpad 1`–`9` to jump, `^` → `Shift+1`–`9` / `Shift+Numpad 1`–`9` or `/spec cam save` to save).
- **Auto-Director 2.0 (`G`), Killer-Cam (`K`) & Objective-Cam (`O`):** Weighted action scoring (damage, enemy proximity, killstreaks, Splitball/Bomb/Capture-Zone/Power-Weapon carriers) with minimum hold & post-kill death-linger, instant Killer/Objective jumps, and optional OBS telemetry JSON export (`obs_export.enabled`, off by default).

- **Config & Data (`SplitgateMods/BetterSpectator/`):** `config.json`, `cameras/<MapKey>.json` (per-map bookmarks), and optional `_live/match_state.json` (only when `obs_export.enabled: true`).

### FastBoot
- **Type:** `Client-Side` | **Default:** `ON (1)` | **Native DLL:** `fastboot_splash.dll` | **Commands:** [Core Reload & Inspect](Commands.md#reborn-core)

`FastBoot` skips startup warnings, intro Bink videos, and the "Press Any Key" screen while rendering a custom Win32/GDI+ splash overlay (`spinner.png`) over the black UE5 startup window. Once the Main Menu loads, it fades out and shuts down completely (**0% CPU** during gameplay).

- **Config & Assets (`SplitgateMods/FastBoot/`):** `config.json` and `spinner.png`.

### LoadingScreen
- **Type:** `Client-Side` | **Default:** `ON (1)` | **Commands:** [LoadingScreen Commands](Commands.md#loadingscreen)

`LoadingScreen` replaces loading screen and title key-art textures at runtime using `.png` or `.jpg` images via `ImportFileAsTexture2D` (zero `.pak` edits). By default (`boot_only: true`), it patches both template and live widgets at startup and stops its watcher for zero in-match overhead.

- **Config & Artwork (`SplitgateMods/LoadingScreen/`):** `config.json` (`boot_only`, randomization, image selection) and `loading/` (`loading.png` or multiple images).

### ModInfo
- **Type:** `Client-Side` | **Default:** `ON (1)` | **Commands:** [Core Reload & Inspect](Commands.md#reborn-core)

`ModInfo` displays your active mod count watermark in the Main Menu (`Splitgate Reborn v2.1 - ({count} Mods Loaded)`) using an O(1) `SceneManager` lookup.

- **Config (`SplitgateMods/ModInfo/config.json`):**
  - `format` / `format_singular` — Display string templates (`"Splitgate Reborn v2.1 - ({count} Mods Loaded)"`).
  - `hide_version_number` (`true`), `home_tab_only` (`true`), `hide_on_other_screens` (`true`) — Control visibility cleanly across menus and matches.
  - `exclude_mods` — List of stock UE4SS helper mods (such as `Keybinds`) excluded from the count.

---

## Optional Client Mods (Disabled by Default — `mods.txt = 0`)

> Enable these in `ue4ss/SplitgateMods/mods.txt` by changing `: 0` to `: 1`.

### CustomThemes
- **Type:** `Client-Side` | **Default:** `OFF (0)` | **Commands:** [CustomThemes Commands](Commands.md#customthemes)

`CustomThemes` is a standalone modular JSON UI color engine (extracted from `BetterUI`) supporting both FrontEnd menus and **The Lab Dark Mode**. You can switch themes live with `/theme <name>` or restore stock colors losslessly with `/theme vanilla` / `/theme off`.

- **Config & Themes (`SplitgateMods/CustomThemes/`):** `config.json` (`enabled: false` by default) and `themes/` (`default.json`, `lab_dark.json`, `reborn.json`).

### WallRun
- **Type:** `Client-Side` | **Default:** `OFF (0)` | **Native DLL:** `wallrun_native.dll` | **Commands:** [WallRun Commands](Commands.md#wallrun)

`WallRun` restores Splitgate 2's experimental `1047.char.EnableWallRun` and `1047.char.EnableWallJump` CVars in-process alongside 1P camera roll, speed FOV kick, weapon tilt, 3P body lean, and wall footstep SFX.

- **Config (`SplitgateMods/WallRun/config.json`):** `enable_toggle_hotkey` (`false` by default), `toggle_hotkey` (`""`), camera roll/FOV intensity, and SFX toggles.
