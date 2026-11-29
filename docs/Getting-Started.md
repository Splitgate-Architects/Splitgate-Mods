# Getting Started

This guide walks you through installing **Splitgate Reborn**, turning plugins on or off, adding custom music/artwork, and verifying files.

---

## 1. Installation

### Method 1: Release ZIP (Recommended for Players)
1. Download `Splitgate-Reborn-vX.Y.Z.zip` from the [GitHub Releases](../../../releases/latest) page.
2. Open your game's `Win64` folder:
   ```text
   <Splitgate 2>\PortalWars2\Binaries\Win64\
   ```
   *(In Steam: Right-click game -> Manage -> Browse local files -> `PortalWars2\Binaries\Win64\`.)*
3. Extract the ZIP directly into `Win64\`. When Windows asks to replace files, click **Yes**.
4. You should now see `dwmapi.dll` and the `ue4ss\` folder right next to `PortalWars2-Win64-Shipping.exe`.
5. Launch the game!

### Method 2: Manual Setup (If Patching UE4SS Yourself)
1. Download official **UE4SS v4.0.0** (`UE4SS_v4.0.0.zip`, `Git SHA #30afe5ff`, standard release) from [RE-UE4SS](https://github.com/UE4SS-RE/RE-UE4SS/releases/tag/v4.0.0).
2. Extract it into `<Splitgate 2>\PortalWars2\Binaries\Win64\`.
3. Copy `ue4ss\` and `install_patch.bat` from this repository into `Win64\` (overwrite when asked).
4. Double-click **`install_patch.bat`** inside `Win64\`. It safely patches `ue4ss\UE4SS.dll` and creates a `UE4SS.dll.orig` backup.
5. Launch the game.

---

## 2. Enabling or Disabling Mods (`mods.txt`)

All Splitgate Reborn plugins are controlled from **one file**:
```text
PortalWars2\Binaries\Win64\ue4ss\SplitgateMods\mods.txt
```

- Set a plugin to **`1`** to turn it **ON**.
- Set a plugin to **`0`** to turn it **OFF**.

Example:
```ini
HostAdmin : 1
BotChatter : 1
BetterMusic : 1
WallRun : 0
```

> [!WARNING]
> Do **not** enable the disabled mods under `[UE4SS Core Mods]` at the bottom of `mods.txt` (like `CheatManagerEnablerMod` or `BPModLoaderMod`) — they are incompatible with Splitgate 2 and will crash the game on match start.

---

## 3. Adding Your Own Music & Loading Screen

Copyrighted music and large artwork are **not** included in the GitHub repository. You can drop in your own files anytime:

- **Custom Music (`BetterMusic`):**
  Create folders inside `ue4ss\SplitgateMods\BetterMusic\music\<PackName>\` and drop `.mp3`, `.flac`, `.wav`, `.m4a`, `.aac`, or `.wma` files inside.
  Add `<PackName>` to `"active_packs"` in `BetterMusic\config.json` (or use `!music rescan` in chat).
- **Custom Loading Screen (`LoadingScreen`):**
  Drop any image named `loading.png` into `ue4ss\SplitgateMods\LoadingScreen\` (or change `"image_file"` in `LoadingScreen\config.json`).

---

## 4. Verifying Checksums (Optional Security Check)

Every GitHub Release includes a `SHA256SUMS.txt` file listing the SHA-256 hashes of the ZIP and every `.dll` file. To verify a file on Windows, open PowerShell and run:
```powershell
Get-FileHash -Algorithm SHA256 .\dwmapi.dll
```
Compare the output with the matching line in `SHA256SUMS.txt`.

---

## 5. Troubleshooting

- **The game crashes on match start:** Make sure you did not enable extra stock UE4SS core mods at the bottom of `SplitgateMods/mods.txt`.
- **UE4SS console window is hidden:** By default, `GuiConsoleEnabled = 0` and `ConsoleEnabled = 0` in `UE4SS-settings.ini` for maximum performance. To open the debug console, set `GuiConsoleEnabled = 1` and `GuiConsoleVisible = 1` (keep `GraphicsAPI = opengl` — `dx11` can leak Windows handles).
- **Running from a copied game folder:** If you launch `PortalWars2-Win64-Shipping.exe` directly from a backup/copied folder, create a text file named `steam_appid.txt` containing `2918300` inside `PortalWars2\Binaries\Win64\`.
- **`install_patch.bat` says byte mismatch:** Make sure you downloaded **UE4SS v4.0.0 (`Git SHA #30afe5ff`, standard release)**, not an experimental/dev build.
