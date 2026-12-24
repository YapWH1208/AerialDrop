# Architecture

```text
Source MP4/MOV
    ↓ validate H.264 or HEVC input
Build an 80-second video-only composition
    ↓ repeat or trim source; normalize timeline to zero
AVAssetReader: 10-bit full-range YUV
    ↓
AVAssetWriter: HEVC Main10, 30 fps, Rec.709 MOV, temporal sub-layers (base 15 fps)
    ↓ validate duration / codec / bit depth / range / first PTS / frame-zero decode
    ↓ validate a sync sample at every loop boundary
Generate HEIF preview at timestamp zero
    ↓
Register video, preview and UUID metadata in entries.json
    ↓
If enabled, safely update Index.plist linked Aerial selection everywhere
    ↓ backup + compare-before-write + binary atomic write + verification
Restart WallpaperAgent and WallpaperAerialsExtension
    ↓
macOS native pipeline
Screen saver → Lock Screen → native slowdown → static desktop
```

There is no app-managed desktop player. AerialDrop may be quit after setup.

`ManifestStore` owns `entries.json`; `WallpaperSelectionStore` separately owns the private `Store/Index.plist` linked-selection format. Unknown store data is preserved, selection writes are backed up, and each global and Space target is verified after activation. Verification failures deliberately do not auto-restore over newer macOS state. Catalogue restore uses the confirmed backup bytes and refuses to remove an active managed entry (or any managed entry when active status is unknown). If selection validation fails after the restore write, the pre-write safety backup is retained and the UI reloads the current catalogue. A concurrent macOS catalogue update remains untouched; the safety backup can be restored if it still passes the foreign-data checks.

Both stores compare the original bytes again after making a backup, immediately before replacement. Single and Day/Night activation check catalogue membership and media files before preparing the selection, again after the selection backup, and after refresh. macOS can still change either store between the final checks and replacement.

Removing an entry preserves unrelated incomplete entries. Import and rename retain incomplete entries when their IDs are active, pending Day/Night recovery, or cannot be checked. Active and pending UUIDs compare by value regardless of letter case. Legacy identifiers remain case-sensitive, and paths and catalogue entries keep their original spelling. Remove All captures the exact set of managed IDs when the confirmation opens and refuses to proceed if that set changes, even after a Library refresh. After a verified removal, AerialDrop tries to unlink each requested video and thumbnail individually. Missing files need no action. Other failures leave the catalogue change in place and show a warning with an option to open the storage folder. If the warning cannot list every file, users can copy all remaining paths.

`AerialCatalogueCompatibility` compares the installed catalogue with the read-only manifest bundled in `WallpaperAerialsExtension`. An equal or newer installed version needs no promotion. Before raising an older installed version, it validates the catalogue graph and requires bundled foreign records and supported metadata to match; missing or conflicting records fail closed. `ManifestStore` limits the foreign-data exception to the version field for this repair, backs up the exact previous bytes, and rechecks both snapshots before its atomic replacement. It retains the backup and reports uncertain or superseded writes instead of automatically rolling back. Because the version is otherwise protected as foreign data, a pre-promotion backup may not pass a later restore check. Comparison and replacement cannot eliminate a race with an independent macOS writer.

The compatibility assessment during Library reload does not write either catalogue. A Maintenance repair remains available even when a wallpaper is marked Active. Imports check compatibility before encoding and recheck the snapshots at the catalogue write; uncertain post-write outcomes retain the media. Activation and explicit repair refresh the native processes, then check the stored state. These checks do not prove the extension loaded the catalogue or rendered frames. Automated tests inject bundled-catalogue fixtures and temporary homes; native playback still needs separate acceptance.

The manifest's `initialAssetCount` must be an integer from zero through the number of assets. It need not equal the total: Apple's macOS 27 catalogue declares 4 with 164 assets. Reading and validating a catalogue preserve its bytes; existing managed import, rename and removal operations continue to normalize the count to their resulting asset count.

The macOS 27 Day/Night catalogue adapter registers two distinct imported assets
under one stable, AerialDrop-owned combined subcategory. It reuses their UUIDs
and installed media, with solar anchors at altitude +35° for Day and −35° for
Night (azimuth 180°). The manifest records the registered pair; editable choices
are separate from registration. Import, rename and reimport preserve these roles.
Malformed roles or missing paired media fail validation instead of silently
dissolving the group.

Removing either paired asset requires a fresh selection check and dissolves an
inactive pair while returning its surviving member to the ordinary category.
Selecting the group or either fixed member protects both members. Restore also
protects their role mapping, even when the backup retains both UUIDs. Checks run
again after the catalogue write; a late selection change retains media and the
safety backup and reports the partial outcome. Replacing a registered pair
requires the caller to persist protection for its previous and new members until
a fresh native activation is verified, since native services can cache old roles.

`AerialSelectionRequest` separates ordinary single selection, fixed Day/Night
member selection, and Automatic group selection. `WallpaperSelectionStore`
checks each target's decoded configuration and variant options; raw configuration
references remain visible even when the options are unfamiliar. Its nonmutating
preflight checks target topology and preservation before registering a pair.

Day/Night creation is enabled only on verified macOS 27 with an observed Aerial
extension build (`313.0.4.401` or `313.1.14.401`), a valid catalogue and supported
selection topology. Unrecognized builds and unverified macOS releases retain the
ordinary single-wallpaper path. Typed activation
uses a strict reload barrier: identify current-user native processes by executable,
kernel start time and launchd membership; terminate the exact Aerials processes
before the agent; retire extensions started during that transition; then verify a
fresh agent across two catalogue/selection checks. Lookup commands and restart
polling are bounded. Failure keeps backups and cannot release pending member
protection. The legacy best-effort refresh remains separate from this proof.

`DayNightWallpaperDraft` persists the Library's editable role IDs through
`AppPreferences`, independently of the registered manifest pair. Selecting a
video saves only that draft; Apply validates support and media, persists a
conservative member guard, registers the pair and requests Automatic activation.
Status comes from decoded native selections, so a saved draft is not reported as
active. Applying a paired member manually requests its fixed variant; applying
an ordinary wallpaper replaces Automatic through the fresh reload barrier.

Pending member protection survives relaunch and includes previous/new pair IDs
until native activation succeeds. Clearing compares the expected member set or
exact malformed snapshot before writing, preventing a concurrent recovery guard
from being discarded. Preference flush/readback failures retain the conservative
union or unknown state. Late catalogue removal/restore failures also retain
previous/current pair protection after the on-disk roles disappear. Orphan group
references and unknown pair protection cannot be bypassed by the ordinary
unverified-removal acknowledgement. Supplied selection callbacks recheck
ordinary removals too; partial failures retain media and expose the reloaded
catalogue outcome.

Automated fixtures and injected services verify these contracts without touching
real wallpaper storage. They do not establish native playback or solar switching.
A user reported that the test build worked after lock and unlock on macOS 27.2.1;
natural solar transitions after quit remain unobserved. Broader runtime acceptance
is tracked in `TESTING.md`.
