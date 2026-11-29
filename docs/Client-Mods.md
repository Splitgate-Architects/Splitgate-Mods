# Client-Side Mods

These plugins run locally on **your own PC** to upgrade the UI, audio, spectator tools, movement feel, and startup speed. You can mix and match them freely in `SplitgateMods/mods.txt`.

---

## 🎨 `BetterUI` — Clean Main Menu, Working Settings & Career Stats

`BetterUI` upgrades the FrontEnd UI for the P2P era:
- **Declutters the Home Screen:** Hides dead live-service panels like the newsfeed, expired XP bonus banners, party XP boost banners, and dead currencies/progression bars.
- **Restores Top Bar Tabs:** Adds working **SETTINGS** and **CAREER** tabs to the main navigation bar.
- **Local Career Stats:** Tracks your matches and stats locally in `local_stats.json` so the Career screen (`MyStats` & `Leaderboard`) works offline/P2P.
- **Chat Commands:** `!inspect ui`, `!betterui reload`, `!betterui settings`, `!betterui career`.

**Config:** `SplitgateMods/BetterUI/config.json`

---

## 🎵 `BetterMusic` — Custom In-Game Soundtrack Player

`BetterMusic` plays your own music packs inside `PortalWars2` using a native Windows audio engine (`bettermusic_audio.dll`), so **Discord streams, OBS, and Windows Volume Mixer** capture it automatically.

- **Subfolder Music Packs:** Drop `.mp3`, `.flac`, `.wav`, `.m4a`, `.aac`, or `.wma` files into `SplitgateMods/BetterMusic/music/<PackName>/` (supports optional `menu/` and `match/` subfolders).
- **Two Modes:** `modern` *(continuous playback with separate `menu_volume`/`ingame_volume`)* and `classic` *(menus/lobbies only, silent in-match)*.
- **Controls:** Skip (`N`), cycle pack (`F6`), reload/rescan (`F8`), or `!music` chat commands (`!music skip`, `!music vol 50`, `!music pack <name>`, etc.).

**Config:** `SplitgateMods/BetterMusic/config.json`

---

## 🎥 `BetterSpectator` — Caster & Spectator Suite

*(Disabled by default — set `BetterSpectator : 1` in `mods.txt` to enable.)*  
A dedicated spectator & tournament-casting toolkit that activates only when spectating:
- **Deterministic Player Slots (`1`–`8`):** Team 1 on `[1]`–`[4]`, Team 2 on `[5]`–`[8]` with instant hotkey or `/spec` / `!spec` switching (plus Bot Spectating unlock).
- **X-Ray Team Outlines (`X`):** Toggles native CustomDepth stencil team outlines through walls.
- **Player-Locked 3P Camera (`V`):** Orbitable / over-the-shoulder third-person camera behind the spectated player.
- **Auto-Director (`G`):** Automatic camera switching without conflicting with `WASD` free-cam movement.

**Config:** `SplitgateMods/BetterSpectator/config.json`

---

## 🏃 `WallRun` — Native Wall-Running & Wall-Jumping

*(Disabled by default — set `WallRun : 1` in `mods.txt` to enable.)*  
Restores Splitgate 2's native wall-running and wall-jumping mechanics via `wallrun_native.dll` with smooth 1P camera tilt, speed FOV boost, 3P body lean, rhythmic wall footsteps, and optional `custom_physics` multipliers. Press **`F5`** to reload `config.json` live.

**Config:** `SplitgateMods/WallRun/config.json`

---

## 💬 `BetterChat` — Customizable Text Chat Window

Resize, scale, reposition (`offset_x`, `offset_y`), and adjust message fade timings (`entry_preview_time`, `delay_for_entry_outro`) across Main Menu, Lobby, Matches, and The Lab. Press **`F9`** (or `betterchat_reload`) to preview changes live.

**Config:** `SplitgateMods/BetterChat/config.json`

---

## ⚡ `FastBoot` — Instant Startup

Skips the Epilepsy Warning, studio logo, intro Bink movies, and the "Press Any Key" prompt — then shuts down automatically once the Main Menu loads (**0% CPU** during gameplay).

**Config:** `SplitgateMods/FastBoot/config.json`

---

## 🖼️ `LoadingScreen` — Custom Loading & Splash Artwork

Replaces the loading screen and title splash backdrop at runtime using any `.png` or `.jpg` file — no `.pak` modding needed. Supports both a single `image_file` or a randomized `image_files` list (`loading_character_001.png`, etc.). Use `loadingscreen_next` in console to cycle images.

**Config:** `SplitgateMods/LoadingScreen/config.json`

---

## ℹ️ `ModInfo` — Active Mod Counter Watermark

Appends your active mod count to the bottom-right version string in the Main Menu (e.g. `3.1-643074 (11 Mods Loaded)`). Set `in_game_mode` to `"hide"` (default), `"vanilla"`, or `"show"`.

**Config:** `SplitgateMods/ModInfo/config.json`
