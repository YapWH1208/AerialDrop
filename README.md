<p align="center">
  <a href="https://yapwh1208.github.io/AerialDrop/">
    <img src="docs/assets/icon.png" width="96" alt="AerialDrop website">
  </a>
</p>

<h1 align="center">AerialDrop</h1>

<p align="center">
  <strong>Turn your videos into native macOS wallpapers and screen savers.</strong><br>
  Import an MP4 or MOV, then quit AerialDrop. macOS handles playback.
</p>

<p align="center">
  <a href="https://github.com/YapWH1208/AerialDrop/releases"><img src="https://img.shields.io/github/v/release/YapWH1208/AerialDrop?color=0A84FF" alt="Latest release"></a>
  <a href="#compatibility"><img src="https://img.shields.io/badge/macOS-26%2B-143D68?logo=apple&amp;logoColor=white" alt="macOS 26 or later"></a>
  <a href="https://github.com/YapWH1208/AerialDrop/actions/workflows/ci.yml"><img src="https://github.com/YapWH1208/AerialDrop/actions/workflows/ci.yml/badge.svg" alt="Build and test status"></a>
</p>

<p align="center">
  <a href="https://yapwh1208.github.io/AerialDrop/#install"><strong>Download for Mac</strong></a> ·
  <a href="#installation">Install</a> ·
  <a href="#quick-start">Quick start</a> ·
  <a href="#faq">FAQ</a>
</p>

<p align="center">
  <img src="docs/assets/screenshots/import-preview.png" width="700" alt="AerialDrop previewing a mountain lake video with the wallpaper name and quality controls below">
</p>

## Installation

Requires **Apple silicon and macOS 26 or later**. Homebrew picks the newest compatible release.

> [!WARNING]
> AerialDrop is ad-hoc signed and **not notarized by Apple**. Homebrew and the install script clear the app’s download quarantine, bypassing the usual first-launch Gatekeeper check. Only install builds you trust from the [official repository](https://github.com/YapWH1208/AerialDrop).

```sh
brew install --cask yapwh1208/tap/aerialdrop
```

Prefer a ZIP? [Choose your macOS version](https://yapwh1208.github.io/AerialDrop/#install), unzip the download, and drag `AerialDrop.app` into **Applications**. A manual download keeps the quarantine flag, so Gatekeeper may ask you to approve the first launch.

<details>
<summary><strong>Install with the shell script</strong></summary>

```sh
curl -fsSL -o install.sh https://raw.githubusercontent.com/YapWH1208/AerialDrop/main/install.sh &&
  bash install.sh
```

The [installer](install.sh) checks the ZIP’s SHA-256 checksum against the release metadata before installing in `/Applications`. It stops if it can’t verify a compatible release or would downgrade your installed version without an explicit pin.

| Command | What it does |
| --- | --- |
| `bash install.sh --print-version` | Show the compatible version without installing anything |
| `bash install.sh 1.1.10` | Pin a specific release if it’s compatible |
| `bash install.sh --open` | Launch after installation |
| `bash install.sh --install-dir ~/Applications` | Install for your account |
| `bash install.sh --force` | Replace the installed app without asking |

</details>

<details>
<summary><strong>Build from source</strong></summary>

Use full Xcode with Swift 6.2+ and the macOS 26 SDK or later. These commands clone the repo, select the newest compatible release tag, and build `dist/AerialDrop.app`.

```sh
git clone https://github.com/YapWH1208/AerialDrop.git &&
  cd AerialDrop &&
  version="$(bash install.sh --print-version)" &&
  git switch --detach "v$version" &&
  ./Scripts/build-app.sh
```

Open the bundle with `open -n dist/AerialDrop.app`. To work on the Swift package, use `swift build`, `swift test`, and `swift build -c release`. The release executable lands in `.build/release/AerialDrop`.

`Scripts/build-app.sh` clears `.build` and replaces the app bundle. `./build-and-open.sh` clears both `.build` and `dist` before building and launching. Set `DEVELOPER_DIR` to select a different Xcode installation.

</details>

<details>
<summary><strong>Update AerialDrop</strong></summary>

Updater-enabled releases check at launch when due and about once a day while open. Choose **AerialDrop → Check for Updates** to check now, or manage automatic checks in **Settings → Updates**.

Choose **Install Update** to verify the download and relaunch after any import or catalogue operation finishes. Your wallpapers and preferences live outside the app bundle. If the app can’t update in place, move it to a writable Applications folder or reinstall using the same method.

For Homebrew installs, run `brew update && brew upgrade --cask aerialdrop`.

</details>

## Quick start

1. **Set up Apple Aerials once.** Open **System Settings → Wallpaper** and download one of Apple’s Aerial wallpapers. If AerialDrop is waiting for the catalogue, choose **Check Again**.
2. **Frame your video.** Drop an MP4 or MOV (H.264 or HEVC) into the [Import pane](docs/assets/screenshots/import-empty-state.png) or click **Choose Video…**. Preview the 16:9 crop, then set the name, quality, and resolution. Your original file stays untouched.
3. **Decide whether to change your wallpaper.** Use **Set as wallpaper after importing** to switch between the two actions below. Click the button or press <kbd>⌘</kbd> + <kbd>Return</kbd>.

| Import action | What happens |
| --- | --- |
| **Import & Set Everywhere** (checked by default) | Changes the wallpaper on every Space and display |
| **Import Only** (unchecked) | Adds the video to your Library and keeps your current wallpaper |

Once the import finishes, find your video under **System Settings → Wallpaper → AerialDrop**. With the wallpaper applied, lock your Mac to see it play. When you unlock, macOS slows the video to a still desktop.

## Features

- **Short clips work too.** AerialDrop fills an 80-second loop by repeating shorter clips. A 10-second clip plays eight times. A two-minute video uses its first 80 seconds.
- **Fine-tune the crop.** Pan across wide shots to keep your subject in frame. Lower the resolution to save space. AerialDrop never upscales your video.
- **Manage your library.** Preview, rename, search, sort, and remove imports. Choose **Set as Wallpaper** to use one later or **Apply Everywhere** if it’s active on only some Spaces or displays.
- **Pair day and night scenes.** On [supported macOS 27 builds](#compatibility), assign two videos to follow the sun’s position. Natural switching with AerialDrop closed remains unverified.

## FAQ

<details>
<summary><strong>Can I leave the Import screen or cancel an import?</strong></summary>

**Continue Import** returns to your draft. During encoding, Library shows progress and an estimated time when available. Choose **View Import** to return, or press <kbd>Esc</kbd> to cancel before installation starts.

If you quit during encoding, **Cancel Import and Quit** cleans up unfinished files. Once installation starts, **Quit After Import** waits for verification.

</details>

<details>
<summary><strong>What if my wallpaper doesn’t appear?</strong></summary>

AerialDrop checks the catalogue entry, video, and preview before clearing your draft. If the catalogue is unavailable, choose **Check Import Status** once it’s readable again. This rechecks the import without encoding again or changing your wallpaper.

The **Active** badge reflects the saved selection. Check **System Settings → Wallpaper** and lock your Mac to confirm playback. If a video or preview is missing, use **Reimport Video…** from Library to create a new entry from your original. If only the preview was missing, the previous video stays in Library until you remove it.

</details>

<details>
<summary><strong>How do I set up a Day/Night pair?</strong></summary>

1. In **Library → Day/Night Wallpaper**, choose **Edit** if the controls are collapsed. Pick two different imports for **Day** and **Night**. This saves a draft.
2. Choose **Apply Day/Night Wallpaper** to request **Automatic** across all Spaces and displays. Timing follows solar position, independently of Light or Dark appearance.
3. For a fixed scene, choose **Use Day only** or **Use Night only** on its card. Reapply the pair to return to Automatic.

You can edit saved choices on an unverified system if the catalogue is readable. Replace any missing videos or previews before applying. If activation can’t be verified, both the previous and new pair stay protected across relaunch. Retry the pair or apply another import. **Remove Anyway** can’t bypass this protection.

</details>

<details>
<summary><strong>How do I repair the catalogue or restore a backup?</strong></summary>

In **Maintenance**, choose **Validate Current Catalogue** to check the files on disk. **Repair Catalogue Compatibility** can update an older catalogue when Apple’s records match. If they conflict, use a built-in wallpaper and check for an AerialDrop update.

Choose **Restore Catalogue Backup**, select a snapshot by date and operation, then confirm it. A restore can recover catalogue entries only. It can’t recover deleted videos, thumbnails, or the active selection.

AerialDrop refuses a restore if the snapshot changed, newer Apple data would be lost, or an active wallpaper would be removed. If verification fails after a write, AerialDrop keeps the safety backup. Reload the Library before trying again.

</details>

<details>
<summary><strong>How do I remove imported wallpapers?</strong></summary>

Switch away from any wallpaper you want to remove. Select the imports in Library and press <kbd>Delete</kbd>, or choose **Maintenance → Remove All AerialDrop Wallpapers**. If only some were removed, **Retry Remaining…** checks the active wallpaper again. Review the full count, including any items hidden by search, before confirming.

</details>

## Compatibility

Single wallpapers work on macOS 26 and later. Applying a Day/Night pair requires macOS 27 with `WallpaperAerialsExtension` build `313.0.4.401` or `313.1.14.401`. See the [Day/Night test notes](TESTING.md#macos-27-daynight-native-acceptance) for observed behavior and remaining checks.

The [download page](https://yapwh1208.github.io/AerialDrop/#install), installer, Homebrew tap, and signed update feed use the same [release policy](docs/release-compatibility.json). A ZIP picked directly from [GitHub Releases](https://github.com/YapWH1208/AerialDrop/releases) skips automatic compatibility selection.

<details>
<summary><strong>How does AerialDrop choose a compatible release?</strong></summary>

Each stable release lists its supported processors, minimum macOS version, and optional maximum. If a future release requires macOS 27, a Mac running macOS 26 will keep getting the newest eligible version. The installer skips drafts, prereleases, unlisted versions, and assets without a valid download URL and checksum.

Before tagging a release, add its policy entry alongside the version and changelog changes. CI checks the package minimum, tag, app version, and binary architectures. Removing an entry also disables explicit pins for that version. Publish a new signed feed to update in-app eligibility and run `brew update` after the Homebrew tap refreshes.

</details>

> [!IMPORTANT]
> AerialDrop writes to Apple’s private Aerial catalogue and restarts `WallpaperAgent` and `WallpaperAerialsExtension`. A macOS update can replace the catalogue or change its format. You may need to reapply your wallpaper, reimport the original video, or update AerialDrop.

## How it works

AerialDrop encodes a silent HEVC Main10 video at 30 fps in Rec. 709, with a 15 fps base layer. It encodes short clips once and repeats them on whole-frame boundaries. It then generates a HEIF preview from the first frame and registers both files in the Aerial catalogue.

Choose **Maintenance → Open Aerial Storage Folder** to find your imports. Before changing the catalogue or selection, AerialDrop backs up the file and checks for concurrent changes. Both paths are relative to `~/Library/Application Support/com.apple.wallpaper/`.

| System file | Backup folder |
| --- | --- |
| `aerials/manifest/entries.json` · Wallpaper catalogue | `aerials/AerialDropBackups/` |
| `Store/Index.plist` · Wallpaper selection | `Store/AerialDropBackups/` |

## Documentation

[Website](https://yapwh1208.github.io/AerialDrop/) · [Architecture](ARCHITECTURE.md) · [Testing](TESTING.md) · [Maintaining releases](TESTING.md#maintaining-updater-releases) · [Changelog](CHANGELOG.md) · [Release highlights](release-note.md)

## License

[![MIT license](https://img.shields.io/badge/license-MIT-0D9488)](LICENSE) © Yap Wei Herng
