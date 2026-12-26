# Testing AerialDrop

## Local checks

On macOS Tahoe 26 with the macOS 26 SDK, Swift 6.2+, and an Xcode installation
whose license has been accepted, run `swift build`, `swift test`, and
`swift build -c release`. Run the distribution checks:

```sh
python3 Scripts/release_compatibility.py validate
python3 Scripts/test-release-compatibility.py
bash Scripts/test-install.sh
node Scripts/test-site-compatibility.js
node Scripts/test-site-interactions.js
Scripts/check-docs-version.sh
```

After `Scripts/build-app.sh`, run
`python3 Scripts/release_compatibility.py validate --bundle dist/AerialDrop.app`.
For a release, also pass `--tag v<version>` to validate the tag against the
source version. The installer
smoke test uses a temporary directory and never contacts GitHub or installs into
Applications. Wallpaper store and `AppModel` failure/relaunch/race tests use
temporary home directories and test fixtures; they must never modify real
wallpaper data.

The Day/Night picker smoke tests are optional because they require a logged-in
graphical macOS session with WindowServer access. Run them separately under a
time limit in that session, for example:

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
swift build --build-tests && \
test_bundle="$(swift build --show-bin-path)/AerialDropTests.xctest" && \
/usr/bin/timeout -k 5 60 env AERIALDROP_RUN_GUI_SMOKE=1 \
  "$(xcrun --find xctest)" -XCTest AerialDropTests.DayNightPickerSmokeTests "$test_bundle"
```

They use an isolated temporary catalogue, in-memory preferences and a fake
wallpaper service. They open the real menus and replace missing choices; they do
not apply a system wallpaper. Without the environment variable, they skip before
initializing AppKit. GUI availability and accessibility behavior on each macOS
version should be verified before adding these checks to required CI. The
watchdog supervises XCTest directly, so a stuck native menu cannot outlive a
timed-out SwiftPM parent. If `/usr/bin/timeout` is unavailable, use an
equivalent process-level watchdog.

The Python, Bash, and browser selectors share
`Tests/DistributionFixtures/compatibility.json`. It covers current and future
OS requirements, numeric version ordering, inclusive maximum OS bounds,
architecture mismatches, exact pins, and unpublished or invalid assets. The
installer suite also covers metadata/checksum failures, replacement safety,
automatic downgrade refusal, and the read-only `--print-version` option.
The separate `YapWH1208/homebrew-tap` repository tests its static cask generator
against the same upstream policy and fixture.

For the website, serve `docs/` locally and check the labelled macOS selector
with the keyboard. Change OS while metadata is loading, then simulate failed
policy and release requests: direct ZIP links and copied version-specific
commands must never retain a previous selection. When browser Client Hints are
available, verify macOS 26 or 27 is detected and a manual choice takes
precedence; otherwise, select a version manually. The site does not infer the
version from the user-agent string. Disable JavaScript and confirm the
installation guidance still offers the compatible installer.

Run this matrix on macOS Tahoe 26 with at least one short and one longer MP4/MOV
source. Use a separate test account for the setup-required checks; do not move or
edit a real Aerial catalogue to simulate failure. Reimport sources with this
version before evaluating native playback.

## In-app updates

Run these checks after building the app bundle. The publisher tests simulate
GitHub responses. Both Python suites use the pinned signer and disposable keys
to exercise real signature verification.

```sh
swift test --filter AppUpdatesTests
export SPARKLE_SIGN_TOOL="$PWD/.build/artifacts/sparkle/Sparkle/bin/sign_update"
python3 Scripts/test-publish-app-update.py
python3 Scripts/test-sparkle-appcast.py
```

Run the native smoke test in a disposable Tahoe VM or macOS account with Xcode
and network access for SwiftPM. Use the generated key and loopback feed for these
test builds. The launch steps use a dedicated bundle ID and wallpaper home.

From the repository root in the disposable environment, archive the current
committed tree and generate a key in the scratch directory.

```sh
TEST_ROOT=$(mktemp -d /private/tmp/aerialdrop-update.XXXXXX)
TEST_BUNDLE_ID="local.aerialdrop.$(basename "$TEST_ROOT")"
printf 'Scratch directory: %s\n' "$TEST_ROOT"
git archive HEAD | tar -x -C "$TEST_ROOT"
cd "$TEST_ROOT"
. Scripts/select-xcode.sh
umask 077
export AERIALDROP_UPDATE_PUBLIC_KEY
AERIALDROP_UPDATE_PUBLIC_KEY=$(swift -e '
  import CryptoKit
  import Foundation
  let key = Curve25519.Signing.PrivateKey()
  try key.rawRepresentation.base64EncodedString().write(
    toFile: CommandLine.arguments[1], atomically: true, encoding: .utf8
  )
  print(key.publicKey.rawRepresentation.base64EncodedString())
' "$TEST_ROOT/private-ed-key")
mkdir -p feed installed
```

Patch the scratch copy to use a temporary wallpaper home and an optional
90-second busy state for testing restart deferral without importing media.
Both builds share the test bundle ID, feed URL, and signing key.

```sh
python3 - <<'PYCODE'
import json
from pathlib import Path

entry = Path("Sources/AerialDrop/AerialDropApp.swift")
source = entry.read_text()
home = json.dumps(str(Path.cwd() / "wallpaper-home"))
original = "let model = AppModel()"
assert source.count(original) == 1
entry.write_text(source.replace(original, f"""let model = AppModel(
            paths: WallpaperPaths(homeDirectory: URL(fileURLWithPath: {home}))
        )
        if ProcessInfo.processInfo.environment["AERIALDROP_SMOKE_BUSY"] == "1" {{
            model.isWorking = true
            Task {{ @MainActor in
                try? await Task.sleep(for: .seconds(90))
                model.isWorking = false
            }}
        }}"""))
PYCODE

for release in 1 2; do
  SMOKE_RELEASE="$release" python3 - <<'PYCODE'
import os
import re
from pathlib import Path

version = Path("Sources/AerialDrop/AppVersion.swift")
source = version.read_text()
release = os.environ["SMOKE_RELEASE"]
for name, value in {"shortVersion": f"90.0.{release}", "buildNumber": f"900{release}"}.items():
    source, count = re.subn(rf'(static let {name} = )"[^"]+"', rf'\g<1>"{value}"', source)
    assert count == 1
version.write_text(source)
PYCODE
  Scripts/build-app.sh
  plist=dist/AerialDrop.app/Contents/Info.plist
  /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $TEST_BUNDLE_ID" "$plist"
  /usr/libexec/PlistBuddy -c 'Set :SUFeedURL http://localhost:8765/appcast.xml' "$plist"
  /usr/libexec/PlistBuddy -c 'Add :NSAppTransportSecurity dict' "$plist"
  /usr/libexec/PlistBuddy -c 'Add :NSAppTransportSecurity:NSAllowsLocalNetworking bool true' "$plist"
  codesign --force --sign - dist/AerialDrop.app
  codesign --verify --deep --strict dist/AerialDrop.app
  if [ "$release" = 1 ]; then
    ditto dist/AerialDrop.app "$TEST_ROOT/older/AerialDrop.app"
    ditto "$TEST_ROOT/older/AerialDrop.app" "$TEST_ROOT/installed/AerialDrop.app"
  else
    ditto -c -k --sequesterRsrc --keepParent dist/AerialDrop.app feed/AerialDrop-9002.zip
  fi
done
SPARKLE_BIN="$PWD/.build/artifacts/sparkle/Sparkle/bin"
"$SPARKLE_BIN/generate_appcast" --ed-key-file "$TEST_ROOT/private-ed-key" \
  --download-url-prefix http://localhost:8765/ --maximum-deltas 0 feed
"$SPARKLE_BIN/sign_update" --ed-key-file "$TEST_ROOT/private-ed-key" --verify feed/appcast.xml
python3 -m http.server 8765 --bind localhost --directory feed
```

Leave the server running and set `TEST_ROOT` to the printed scratch path in a
second terminal. Launch with `open -n "$TEST_ROOT/installed/AerialDrop.app"`.
Inspect the server requests and appcast enclosure URL. For repeat runs, quit
all test instances and restore the app from `older/AerialDrop.app`. Use a fresh
scratch directory when testing first-launch preferences.

1. Start the older build without a prior check timestamp. Confirm **Install
   Update** is initially hidden and appears inline after a compatible update is
   found. Verify the check opens no window and requests no ZIP.
2. Disable automatic checks in **Settings → Updates**, relaunch, and verify the
   choice persists. Check from both Settings and the AerialDrop menu. Exercise a
   current build, an offline server, and a feed requiring a newer macOS.
3. Quit and reopen the older build with
   `open -n --env AERIALDROP_SMOKE_BUSY=1 "$TEST_ROOT/installed/AerialDrop.app"`.
   Check for updates and click **Install Update**. Verify inline progress and
   **Waiting for current work to finish**. When the 90 seconds elapse, confirm
   one-click relaunch into build 9002 and check the test preferences.
4. Restore the older build. Repeat the busy launch and start installation. While
   the first instance is still waiting, open a second instance with `open -n`
   and use **Check for Updates** there. Confirm the second instance cancels the
   prepared installer and exposes **Install Update**. Quit both instances after
   cancellation and reopen the older build with automatic checks still off.
   Confirm the offer persists. Stop the feed server and click Install to verify
   it needs a fresh check. Restart the server and verify a new click can install.
5. Restore the older build to test rejection. Change a copy of the signed
   appcast without re-signing it and confirm an explicit check fails. Restore
   the signed feed, change the ZIP, and confirm installation fails with the
   older build still installed.

Record OS and build, observed requests, and results. Remove the disposable
scratch directory, including its private key, after testing.

## Maintaining updater releases

The release workflow uses a dedicated Sparkle Ed25519 key. From the Sparkle
tools in `.build/artifacts/sparkle/Sparkle/bin/`, run `generate_keys --account
aerialdrop-release` and record the public key in the GitHub Actions repository
variable `AERIALDROP_UPDATE_PUBLIC_KEY`. Use `generate_keys --account
aerialdrop-release -x <private-file>` to export the private seed to a protected
location. Set `AERIALDROP_UPDATE_PRIVATE_KEY` as a GitHub Actions secret from
that file. Keep an offline backup of the key and keep the export outside the
repository. Losing the key requires a fresh manual install to establish trust
in a replacement signing key. [Sparkle signing documentation](https://sparkle-project.org/documentation/)

Before tagging the first updater-enabled release, coordinate `auto_updates true`
in the separate Homebrew tap so Homebrew accounts for versions installed from
inside the app. Existing installs receive the updater through their usual
installation method. [Homebrew self-updating apps](https://docs.brew.sh/FAQ#how-does-brew-upgrade-handle-apps-that-update-themselves)

Advance the marketing version and build number through the usual release
process and add the compatibility row. The workflow accepts `v1.1.10` as the
legacy predecessor without an appcast. Later stable releases contribute signed
history. Publish a new signed feed to apply changes to release eligibility.
History can drop a release or narrow its declared compatibility, including its
maximum macOS version. Widening a maximum, expanding an older ZIP's supported
architectures, or lowering its signed minimum macOS requires a newly validated
build. A missing or changed historical ZIP requires fresh signing or manual
reconciliation of the historical release and feed.

The signing job saves the exact ZIP, appcast, release notes, and predecessor
metadata. The publish job accepts temporary draft asset URLs by comparing their asset
metadata, and checks the uploaded bytes before making the draft public. For a
recoverable upload failure, rerun the failed publish job with the original signed
artifact; retries verify exact uploaded bytes against it. Fresh runs against an
already-public release verify signatures with the pinned public key before
notifying Homebrew. If GitHub left an empty `starter` asset, remove that
incomplete asset from the draft before retrying. A changed predecessor requires
fresh signing and manual reconciliation of any existing draft assets.
[GitHub release asset uploads](https://docs.github.com/en/rest/releases/assets#upload-a-release-asset)

## Catalogue compatibility and recovery

Automated compatibility and repair tests use synthetic bundled catalogues and
temporary home directories. Run `swift test --filter AerialCatalogueCompatibilityTests`,
`swift test --filter ManifestCatalogueRepairTests`, and
`swift test --filter ManifestCatalogueImportGuardTests` for the focused checks.
They cover eligible promotion, current/newer versions, conflicting or missing
Apple records, foreign-data preservation, backups, and concurrent changes; they
do not establish which catalogue the native extension loaded or whether video plays.

For native acceptance, use a disposable macOS 27.2.x account or VM with a
recoverable baseline and nonpersonal test media. Record the OS and extension
build, the installed and bundled catalogue versions, and the prior selection.
Use a test catalogue whose bundled records are compatible; do not change a
normal account's catalogue to create a mismatch.

1. When an older installed catalogue is available, check discovery and playback
   of a fixed imported video before repair, then use **Maintenance → Repair
   Catalogue Compatibility**. Confirm Library remains available, including when
   that item is already marked Active, and that the original catalogue was backed up.
2. Check the same video after repair in System Settings → Wallpaper, then play it
   on the desktop and lock screen. Exercise lock/unlock, quit and relaunch the
   app, reboot, and inspect the extension logs. Record which catalogue-loading
   message is observed; an on-disk selection or **Catalogue Valid** alone is
   not a playback result.
3. In isolated fixtures or the disposable environment, verify that a differing
   Apple record, missing bundled entry, unreadable source, or concurrent update
   fails safely without replacing foreign data. Confirm current/newer versions
   are not downgraded and explicit repair can refresh an already-current catalogue.
   If a catalogue changes during recovery, retain the safety backup and do not
   overwrite the newer data. A pre-repair backup may be refused by restore because
   the catalogue version is foreign data.

A prior manual observation on macOS 27.2.1 showed that imports appeared and
played after the downloaded manifest was promoted to version 2. The same imports
were not tested at version 1, so this was not a controlled before/after comparison.

## Onboarding and import UX

1. On a test account that has not downloaded an Apple Aerial, build and open
   AerialDrop. Confirm Library and Import both show **Set Up Apple Aerials**, explain the
   missing catalogue, and offer **Open Wallpaper Settings** and **Check Again**.
   File selection must remain unavailable until setup succeeds. Confirm the initial
   catalogue check has a named loading state instead of an empty pane. A malformed
   fixture should show **Couldn’t Read Library** and **Retry** in both panes.
2. Download an Apple Aerial in System Settings → Wallpaper, return to AerialDrop,
   and choose **Check Again**. Confirm the ready-but-empty Library shows its import
   action before the compact Day/Night section, without a search field. Fresh
   setup should stay compact until two imports are available. Confirm **Edit**
   still works and saved choices remain recoverable. Open Import and confirm
   **Choose or drop a video** is neutral and has no warning row. After at least one
   import, confirm Library search appears.
3. Select a valid source. Confirm the Import pane shows a still-frame preview with
   a crop mask matching the source type, and that resolution, duration, and file
   size appear. Change crop, quality, and output resolution; confirm the preview
   mask and controls stay in sync. Confirm the toolbar shows **Replace Video…**
   after selection, then replace the source and verify the preview
   follows it. Navigate to Library and confirm **Continue Import** returns to the draft.
   With the disclosure collapsed, confirm the Wallpaper Details section always shows
   a **Loop** row: “First 80 seconds of the source, looped” for sources longer than 80 s,
   “Whole video, repeated to fill 80 seconds” for shorter ones. With a portrait or 4:3
   source, confirm the caption “Cropped to a centered 16:9 window. Pre-crop the video
   to 16:9 to control what is kept.” appears under the preview.
   With a fixture whose still-frame generation fails, confirm the preview ends at
   **Preview Unavailable**, announces the failure with VoiceOver, and offers
   **Retry Preview** and **Replace Video…**. Confirm a source that passed validation
   can still be imported while its still preview is unavailable. Replace a source
   while its preview is still loading and confirm late metadata or a late still
   from the old source cannot replace the new preview.
   With delayed dimensions/duration, Import must remain disabled until both are
   ready. With unreadable metadata, retain the file and options, show Try Again
   and Replace Video, and announce readiness once after successful retry.
   Replace a source during preparation; its late result must never enable Import
   or overwrite the replacement's metadata. Still-preview failure alone must not
   block an otherwise prepared source.
4. At the minimum and default window sizes, confirm the footer stays visible
   while scrolling. **Set as wallpaper after importing** should default to on,
   explain that activation covers all Spaces and displays and retain its value
   after relaunch. Turn it off and confirm **Import & Set Everywhere** changes
   to **Import Only**. Check the accessible button name for both choices.
5. Focus the wallpaper name and press Return. Confirm editing ends without starting
   an import. Press Command-Return or click the footer button and confirm import
   begins with the displayed activation choice.
6. During validation, encoding, or thumbnail generation, confirm progress and
   **Cancel** remain in the Import pane when its form is scrolled. Confirm both
   Escape and the inline action return to editable state without an error alert.
   Switch to Library during the same run: the status stays above the grid and shows
   the stage, percentage, available encode estimate, **View Import**, and **Cancel**.
   At **Updating the Aerial manifest** and later, confirm Cancel is absent and the
   status says installation is finishing and cannot be cancelled. Returning with
   **View Import**, pressing Import again, or dropping a second source must
   not replace the running source or its committed crop, quality, resolution,
   name, and activation choice. Cancel, retry, and confirm old encode progress
   callbacks cannot change the new attempt's progress.
7. With automatic activation enabled, confirm completion says the wallpaper was
   imported and activated everywhere. With it disabled, confirm completion says
   the wallpaper was installed without changing the current wallpaper. In both
   states, confirm the result is the primary content without an empty source chooser or
   stale configuration above it. Verify **View in Library** navigates to Library and
   **Import Another** opens the file chooser. Rename and then remove the latest
   import. Confirm the completion first updates its name and then disappears.
   In an isolated fixture, interrupt verification after the catalogue write.
   A saved entry must resolve to the original ID without a second encode. If the
   catalogue is unreadable, restore it and choose **Check Import Status**.
8. With VoiceOver enabled, confirm meaningful stage changes are announced in the
   Import pane without announcing every percentage update. In Library, confirm the
   status exposes one labeled progress value, stage, available estimate, and named
   actions without duplicate percentage announcements. Completion moves focus to the
   result summary, and the activation scope and completion actions have clear labels.

## Maintenance and recovery

1. With several backups present, open Maintenance -> Restore Catalogue Backup.
   Confirm dates and operations are listed newest first with the newest selected.
   Select an older backup, reload the list and confirm that choice stays selected.
   Cancel and verify the catalogue and backups are unchanged. Reopen, choose the
   older backup and Continue; confirm its date and operation are shown after the
   chooser closes. Keep Current Catalogue must also leave everything unchanged.
   Restore that choice and confirm the success alert and foreign Apple entries.
   With no backups, show an empty explanation; an unreadable selected backup must
   keep the chooser open with Reload Backups available. Keyboard and VoiceOver
   must identify the selected date/operation and reach Cancel and Continue.
   If a newer backup appears after confirmation, the original confirmed backup
   must still be used. If that confirmed file changes, restoration must fail
   without writing a new manifest or backup.
2. Confirm a restore is refused with nothing changed when the catalogue contains foreign changes newer than the backup (e.g. an Apple Aerial was added in System Settings after the backup).
   A backup that omits the currently active AerialDrop wallpaper must also be
   refused. If active status cannot be read, a restore that removes managed
   entries must be refused until status can be verified. A restore that keeps
   the active entry remains available. If an AerialDrop wallpaper becomes
   active after the restore write, confirm the app retains the committed
   catalogue and its safety backup, reports that the restore needs attention,
   and leaves any concurrent catalogue update untouched. If the manifest
   cannot be read after this check, the app reports an unknown restore status
   and retains the safety backup. Restoring the newest
   safety backup should recover the previous catalogue when it still passes
   the foreign-data checks.
3. After removing a wallpaper, restoring the latest backup brings its entry back marked Video missing (its video file was deleted by the removal) and removing it again is permitted.
4. During encoding, press Command-Q and verify **Keep Importing** resumes.
   Repeat and choose **Cancel Import and Quit**. Verify unfinished media is
   cleaned up before exit. During installation, verify **Quit After Import**
   waits for verification and the prompt offers no cancellation.
5. Import a video with an unsupported codec wrapped in a .mov container and confirm
   the alert is titled after the workflow (**Couldn’t Import the Video**) and its
   message explains the H.264/HEVC conversion step. Run Maintenance → Validate Current
   Catalogue and confirm a **Catalogue Valid** success alert, not a generic one.
6. Confirm the Import pane shows the encoded resolution and an estimated file size before importing, and that quality/resolution changes update the estimate live.
7. In a disposable Tahoe VM or test volume with less free space than the displayed
   import requires, start an import. Confirm AerialDrop stops before **Building an
   80-second native HEVC Aerial stream**, reports the required and available space,
   and recommends freeing space or lowering quality/resolution. Confirm lowering a
   setting enough to satisfy the requirement permits a retry.
8. At the minimum window size, scroll the Import form to its bottom during encoding. Confirm the status banner, available time estimate, and Cancel remain visible above the scrolling form. Switch to Library and back; only Library should offer View Import. During final installation, confirm Cancel disappears and the banner explains why.
   Confirm the Import progress shows an estimated time remaining during the encode stage.
   It must advance monotonically even if encoding pauses and resumes under
   writer backpressure.
9. Confirm a warning appears when the wallpaper name matches an existing wallpaper.
10. After an import completes, View in Library selects and scrolls to the new wallpaper.
11. During Set as Wallpaper, Remove, Remove All, and Restore Catalogue Backup, confirm a progress banner with a label stays visible until the operation finishes (both in the Library grid and the preview sheet).

## Import and Library polish

1. Confirm the import progress bar never moves backward across stages (the encode start does not drop below the previous stage, and the thumbnail stage continues from a higher value).
   Import portrait recordings rotated 90° in both directions, an upside-down
   recording, a mirrored recording, and a downscaled ultrawide source with the
   crop at left, center, and right. Confirm the encoded frame fills the output
   without displaced black bands and the preview's crop matches it.
2. With a fade-in-from-black source, confirm the Import preview shows a later, visible frame instead of a black box.
3. Confirm the completion card offers Open Wallpaper Settings alongside Import Another and View in Library.
4. Confirm the toolbar's Wallpaper Settings button shows a wallpaper icon (not a gear) and still opens System Settings -> Wallpaper.
5. Drag an MP4/MOV onto the Library pane and confirm the neutral drop highlight says
   **Drop an MP4 or MOV video** and opens the file in the Import flow. Drop another
   file type and confirm an immediate **Couldn’t Use This File** alert explains that
   an MP4 or MOV is required.
6. Choose a video, rename it, then choose a different video; confirm the name field follows the new file.
7. For 2:1, 20:9 and ultrawide sources, drag the crop slider between presets and confirm no crop segment is highlighted while the position is between presets, and the preview mask matches the encoded result. A 16:9 source must not show an unnecessary horizontal crop control. With VoiceOver, confirm its value reads **Left**, **Centered**, **Right**, or the intermediate percentage from the left edge.
8. Focus a wallpaper card with the keyboard and press Delete: the existing removal
   confirmation appears. Press Delete while typing in the search field and confirm
   nothing is removed.
9. Plain-click a card, Command-click nonadjacent cards, then Shift-click a later card.
   Confirm plain click replaces the selection, Command-click toggles one card, and
   Shift-click selects the inclusive visible range from the anchor. Confirm
   Command-Shift adds a range. Change search/sort and verify hidden selections and
   stale anchors do not affect the next range. For three items the selection
   banner and each selected card should offer **Remove 3 Wallpapers…**.
   Confirm the dialog names the count, removes exactly the
   selected wallpapers, and is disabled (with help) when one is known to be active.
   With keyboard focus on a card, press Shift-Right repeatedly and then
   Shift-Left; the range should grow and contract from the focused end while
   keeping the original anchor. Repeat vertically and after filtering, and
   confirm arrow keys do not wrap past the first or last visible card.
   Simulate a partial batch failure in an isolated fixture. Keep surviving visible
   requested items selected and offer Retry Remaining; exclude already removed
   entries. Retry must confirm the full remaining count and the number hidden
   by search. Recheck active/pending protection and any unknown-selection acknowledgement
   on every retry. A failed catalogue read retains recovery until a successful
   reload proves what remains; successful completion clears it.
10. Rename a wallpaper to another wallpaper’s title and confirm the duplicate-name
    warning appears in the rename alert.
11. Switch the visible Library sort menu between **Title** and **Recently Added**:
    its closed label tracks the selected order, the newest imports appear first in
    Recently Added, and the choice survives a relaunch.
    Before hovering a card, confirm **Preview** is visible. Select a card and move
    the pointer away; confirm its activation and more actions remain visible, then
    use keyboard focus to verify they remain available without hover.
12. On the onboarding screen (missing catalogue), confirm **Open Wallpaper Settings**
    shows the same photo icon as the toolbar’s Wallpaper Settings button.
13. Open the Settings window and confirm the AerialDrop version and build number are
    shown at the bottom.
14. Open a wallpaper preview on a slow disk and confirm a loading indicator appears
    before the loop starts; move the installed video away mid-session and confirm the
    preview explains the failure instead of showing a dead player. Remove only a
    fixture thumbnail and reload. Confirm video playback remains available,
    rename and activation are disabled, and **Reimport Video…** is available.
    With a split ordinary selection, verify **Apply Everywhere** is available
    from the card and preview while removal remains blocked for both active IDs.
15. With an unreadable selection store (test account), confirm the Library shows the
    “Active status may be out of date” note. Start single, selected, and remove-all
    operations. Each must explain that the active wallpaper cannot be verified and
    offer **Check Again**, **Open Wallpaper Settings**, an explicit removal action
    and a safe keep/cancel action. Confirm batch and Remove All actions include
    the count even in this warning. Verify cancellation leaves all files intact. Restore
    readability with a managed wallpaper active and confirm removal is blocked even
    after the earlier acknowledgement.
16. Give a wallpaper a title long enough to truncate in its card. Confirm hovering the
    title reveals the full native Help text, VoiceOver reads the full card name, and
    the preview-sheet title wraps without truncation.
17. With several wallpapers visible, switch away from AerialDrop and return. Confirm
    the grid and scroll position remain on screen while **Refreshing catalogue…** is
    shown. In a disposable test account with a deliberately unavailable test
    catalogue, confirm the last loaded grid remains visible, a failure banner offers
    **Try Again**, and restoring access lets retry clear the banner.

## Native activation and playback

1. Leave **Set as wallpaper after importing** enabled (the default), import a
   source, and confirm the new Aerial becomes active across all Spaces and
   displays without System Settings opening. Check that the Library badge marks
   that item **Active**.
2. Disable the inline setting, import a different source, and
   confirm the catalogue refreshes without changing the active wallpaper or
   opening System Settings.
3. In Library, use both the card menu and preview-sheet **Set as Wallpaper**
   actions. Confirm the accessible **Active** badge moves to the selected
   Aerial. Change wallpaper externally in System Settings, return to
   AerialDrop, and confirm the badge refreshes.
4. Open an installed wallpaper preview and confirm **Pause Preview** and **Play Preview**
   immediately control the loop. Enable Reduced Motion before opening the preview and
   confirm it starts paused. Confirm Done/Escape closes the sheet and keyboard focus can
   reach every action.
5. Confirm removal of the active managed Aerial and **Remove All** while a managed
   Aerial is active are disabled before confirmation, with help explaining how to
   recover. Confirm **Set as Wallpaper** is disabled for the active item and for a
   degraded item whose installed video is missing. Switch to an Apple Aerial, then
   confirm managed removal is permitted. If an activation failure occurs,
   confirm the imported item stays installed and the alert offers **Try Again**
   and **Open Wallpaper Settings**.
6. Repeat activation with multiple Spaces and displays. Lock and unlock several
   times, quit with Command-Q, relaunch, then reboot and confirm the selected
   Aerial remains usable.
   In a disposable test account, change just one Space or display back to a
   different wallpaper immediately after activation; AerialDrop must report
   activation failure rather than claiming it applied everywhere.

Expected:

- No `VideoSampleReadingErrors Code=4` entries in the
  `WallpaperAerialsExtension` log during unlock transitions.
- The desktop fades back to the static frame without a black window, and the
  lock screen plays the video at speed.
- Short sources (< 80 s) import without loop-boundary sync-sample validation
  errors.
- The wallpaper store
  (`~/Library/Application Support/com.apple.wallpaper/Store/Index.plist`) has
  verified native Aerial `Type = linked` records for the selected AerialDrop
  asset. A recoverable binary backup exists under `Store/AerialDropBackups` for
  each activation attempt.

## macOS 27 Day/Night native acceptance

The fixture `Tests/AerialDropTests/Fixtures/MacOS27SolarAutomaticSelection.plist`
and its companion note record an observed native Automatic selection contract.
On macOS 27.2.1 with WallpaperAerialsExtension `313.1.14.401`, a
current-account trial selected Automatic, fixed Day, and fixed Night in System
Settings. The user subsequently reported that the test build worked after lock
and unlock. A natural solar transition with AerialDrop closed has not yet been
observed, and test-video logs included image lookup and re-download errors whose
impact is unclear. Continue this acceptance matrix on a disposable macOS 27
account with an allowlisted `WallpaperAerialsExtension` build (`313.0.4.401` or
`313.1.14.401`) and nonpersonal test videos. Use the default installed catalogue
through the app's owned-entry writer. Do not enable native catalogue override
preferences or simulate solar changes with Light/Dark appearance or a clock
change. Arrange intended Spaces/displays before taking a recovery baseline.

1. Disable **Set as wallpaper after importing**, then import two visibly
   different test videos. In Library, choose them in the Day/Night selectors.
   Confirm distinct imported IDs and persisted draft choices after relaunch.
   Saving choices must leave the catalogue and native selection unchanged;
   editing a draft must not alter any previously registered pair.
2. Choose **Apply Day/Night Wallpaper**. Confirm the default installed catalogue
   contains the owned combined group with the exact member IDs and Day
   `+35/180` and Night `-35/180` solar anchors. Each global/system-default and
   intended Space target must store that group ID with Automatic variant
   options. Verify unrelated catalogue/store data is preserved and the strict
   refresh establishes fresh trusted native actors. Confirm actual playback,
   then relaunch and check saved choices versus actual Automatic status.
3. Use **Use Day only**, then **Use Night only**.
   In Automatic, both members' card/menu and preview actions must be enabled
   while removal remains blocked for both. In fixed Day, only Day's Set action
   is disabled; Night remains selectable and both members remain protected.
   Repeat for fixed Night. An unknown selection or pending verification must
   keep an explicit fixed-member retry reachable.
   Confirm each visibly renders/plays and stores its member ID with matching
   fixed variant options. Use **Apply Day/Night Wallpaper** to return to
   Automatic. Where native System Settings exposes the group, also check its
   Day, Night and Automatic choices and the app's external-selection refresh.
4. With Automatic active, quit AerialDrop and wait for a real natural solar
   transition. Confirm macOS changes between the two imported videos without
   AerialDrop running. Reopen the app and confirm it reports the current pair
   and mode accurately.
5. Repeat Automatic playback with multiple Spaces and displays. Lock and unlock
   several times, inspect the lock screen and desktop playback, and check the
   `WallpaperAerialsExtension` log for `VideoSampleReadingErrors Code=4`.
6. Use isolated tests for malformed data, preference failures and post-write
   selection races; never corrupt real wallpaper stores to simulate failure.
   In the test account, check external selection changes and any naturally
   occurring activation failure. Pending protection must survive relaunch and
   block removal of all previous/new members, including Remove Anyway. If a
   former member is missing a preview, verify that installing another video
   with automatic activation off leaves the former member in the Library.
   Renaming or removing an unrelated video must also keep that entry. A fresh
   ordinary wallpaper apply recovers the pending state. After relaunch, the
   selected ordinary wallpaper's card/menu and preview Set actions must remain
   enabled while protection is pending or malformed, even when no pair exists
   and it is the only import. Successful reapply clears protection and disables
   the already-selected action again. Failed changes retain media and
   catalogue/selection backups and must not automatically overwrite
   newer native state. Verify the Library reports actual partial outcomes.
7. On macOS 26, confirm the existing single-wallpaper activation path still
   works and Day/Night application is unavailable. Use injected capability
   tests for any non-allowlisted build, including newer builds; pair application
   must be gated with a clear explanation while ordinary single activation
   remains available. In a disposable account, check that **Edit** still opens
   the Day and Night menus and that a missing saved entry or media can be replaced
   in either role. Confirm the choices survive relaunch, Apply remains disabled,
   and editing alone leaves the catalogue and system selection unchanged. Never
   modify an installed system extension for this test.
8. Check Library Day/Night menus, Apply, fixed-member actions, and pending/
   recovery messages with keyboard navigation and VoiceOver. Confirm previews
   distinguish the two members and communicate their Day/Night roles.
   In a small window, confirm the compact summary shows thumbnails and names for
   the registered pair and separately labels different saved choices. Use **Edit**
   and **Done** to reach the selectors and Apply button. Confirm a manual collapse
   survives Library navigation and relaunch; initial setup, a changed draft, or
   pending recovery opens the editor when attention is needed, while a healthy pair
   stays compact. Keep the sidebar, full instructions, selectors, Apply button, and
   cards visible or reachable by scrolling.
   With no active Day/Night pair, confirm an empty draft prompts for both
   wallpapers and a partial draft identifies the saved role and the missing
   role. For draft prompts, only a complete draft should suggest Apply. Actual
   native selection and recovery messages must still take precedence.
   In a disposable test account, remove an inactive selected member or its
   video or preview, then select another imported wallpaper for the missing
   role and apply again. Repeat for Day and Night, and confirm the other choice
   and unrelated incomplete entries remain intact after relaunch.
   With only the registered pair in Library, remove one member's video or
   preview externally, import another test video, and use it to replace the
   missing member. Confirm the registered pair remains intact until Apply.
   Search for a matching title and for a title with no results, then clear the
   search. Confirm the section remains usable, card keyboard navigation and
   post-import scrolling still work, and operation/bulk-selection banners remain
   above the scroll area. Repeat with an empty Library in an isolated account;
   a manually expanded section must stay expanded after the first import.

The following capture helper is read-only. It does not enable switching, alter
preferences, or change the current wallpaper. Use it only to make a minimized
fixture from a native selection already captured in the disposable test account.
Copy the test account's `Index.plist` to a temporary location, then run the
helper from the repository root with explicit input and a new output file:

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
  swift Scripts/capture-dynamic-aerial-fixture.swift \
  --input /tmp/copied-Index.plist \
  --output /tmp/native-automatic-selection.plist
```

The helper validates the decoded native `Configuration` and `EncodedOptionValues`
trees, then re-encodes them inside a minimal linked selection. Their fields and
values are preserved; opaque original bytes are excluded because binary plists
can carry hidden, unreferenced objects. It omits dates, Space/display identifiers,
paths, other providers, and unrelated store data. It refuses unsupported or
non-Automatic selections, extra unknown payload fields, symlink/nonregular inputs,
and existing output files. It does not infer the selected group identifier from
the catalogue or manufacture an Automatic payload.

For contract updates, record the OS version/build and selected test subcategory's
ID, `representativeAssetID`, member IDs, and `variant.solar` anchors in a
companion note. Establish whether the captured `assetID` names the subcategory,
representative, or another member. Omit personal titles and paths. Capture after
a natural solar transition with AerialDrop closed. A matching stored ID or
successful fixture parse alone does not establish imported-pair playback; the
manual acceptance matrix above remains required.

Run `bash Scripts/test-dynamic-aerial-fixture.sh` for the helper's offline
validation and privacy checks. Its inputs are synthetic test cases, not captured
native macOS fixtures, and it never accesses real wallpaper storage.

## Website installation flow

Run `bash Scripts/test-install.sh` first. It exercises compact and pretty
release JSON, exact asset names, invalid digests and installer arguments, and
two local mocked installs without downloading a release or touching Applications.

1. Run `Scripts/check-docs-version.sh` and confirm every static/no-JS release fallback
   matches `AppVersion.shortVersion`.
2. Serve `docs/` locally and inspect the page at 320, 390, 768, and 1440 CSS pixels.
   Confirm the document itself never scrolls horizontally. Long terminal commands,
   the install-method rail, and the stepper may scroll inside their own regions, and
   their Copy/action controls must remain reachable.
3. At 320 and 390 pixels, open the mobile menu and reach **Install** by keyboard.
   In the installer, use Left/Right arrows and Home/End to change methods and confirm
   the active tab, focus, panel, and Copy command stay synchronized. Select Build
   from source at desktop width, resize to 320/390, and keep its tab visible without
   moving focus or scrolling the page vertically.
4. Block the GitHub release request or disable JavaScript. Confirm the page still
   presents the current bundled release version and valid download/install commands,
   with no stale version token in visible copy.
   Separately block app.js and make it throw before initialization: every main
   section must remain readable. Check Reduced Motion with normal scripts too.
5. Before copying the first install command, confirm signing/notarization and each
   method's quarantine behavior are visible. Copy by keyboard and pointer: keep
   focus and the Copy label, and show one polite persistent result beside that
   command. Deny clipboard access and fail the legacy fallback; manual-copy
   instructions must stay visible. Rapid repeated copies must keep the newest
   result. The offline interaction harness covers promise races and fallback focus.
6. Every bundle verification displays and copies `ls -d` with an expected path that
   matches its output. An isolated missing bundle reports No such file or directory.
   Never run installation or delete a real app to test this case.
