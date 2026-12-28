import Foundation

enum LibrarySortOrder: String, CaseIterable {
    case title
    case recentlyAdded
}

extension [ManagedWallpaper] {
    /// The Library's ordering: title (localized, the manifest's natural order)
    /// or Recently Added (import order descending, titles breaking ties).
    func sortedForLibrary(_ order: LibrarySortOrder) -> [ManagedWallpaper] {
        switch order {
        case .title:
            return self
        case .recentlyAdded:
            return sorted { lhs, rhs in
                let lhsOrder = lhs.preferredOrder ?? Int.min
                let rhsOrder = rhs.preferredOrder ?? Int.min
                if lhsOrder != rhsOrder {
                    return lhsOrder > rhsOrder
                }
                return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
            }
        }
    }
}

/// A user-facing alert with a workflow- and outcome-scoped title, so the
/// user can tell what happened (and whether it was a failure) at a glance
/// instead of reading a body under a generic app-name heading.
struct AppAlert: Identifiable, Equatable {
    let id: UUID
    let title: String
    let message: String
    let actions: [AppAlertAction]

    init(
        id: UUID = UUID(),
        title: String,
        message: String,
        actions: [AppAlertAction] = []
    ) {
        self.id = id
        self.title = title
        self.message = message
        self.actions = actions
    }
}

/// A recovery command containing only immutable values from the failed
/// operation. The model executes these commands after checking the alert ID,
/// so a stale dismissal or repeated click cannot affect a newer alert.
enum AppAlertAction: Identifiable, Equatable {
    case retryDayNight(DayNightWallpaperDraft)
    case retryRestore(ManifestStore.BackupInfo)
    case reloadCatalogue
    case openWallpaperSettings
    case openStorageFolder
    case copyRemainingPaths([URL])

    var id: String {
        switch self {
        case .retryDayNight: "retry-day-night"
        case .retryRestore: "retry-restore"
        case .reloadCatalogue: "reload-catalogue"
        case .openWallpaperSettings: "open-wallpaper-settings"
        case .openStorageFolder: "open-storage-folder"
        case .copyRemainingPaths: "copy-remaining-paths"
        }
    }

    var label: String {
        switch self {
        case .retryDayNight, .retryRestore: "Try Again"
        case .reloadCatalogue: "Reload Catalogue"
        case .openWallpaperSettings: "Open Wallpaper Settings"
        case .openStorageFolder: "Open Aerial Storage Folder"
        case .copyRemainingPaths: "Copy All Remaining Paths"
        }
    }
}

/// Transient recovery context for a confirmed batch. Unknown catalogue status
/// retains every requested ID until a successful read can identify survivors.
struct BulkRemovalRecovery: Identifiable, Equatable {
    let id: UUID
    let requestedIDs: Set<String>
    let remainingIDs: Set<String>
    let catalogueVerified: Bool

    init(id: UUID = UUID(), requestedIDs: Set<String>, remainingIDs: Set<String>, catalogueVerified: Bool) {
        self.id = id
        self.requestedIDs = requestedIDs
        self.remainingIDs = remainingIDs
        self.catalogueVerified = catalogueVerified
    }
}

struct ManagedWallpaper: Identifiable, Hashable {
    let id: String
    let title: String
    let videoURL: URL
    let thumbnailURL: URL
    var resolution: CGSize? = nil
    /// Import order from the manifest (higher = added more recently), used
    /// for the Library's "Recently Added" sort. Nil for entries without it.
    var preferredOrder: Int? = nil

    var videoExists: Bool { isRegularFile(videoURL) }
    var thumbnailExists: Bool { isRegularFile(thumbnailURL) }

    private func isRegularFile(_ url: URL) -> Bool {
        // A card or preview can retain the same URL across a media change.
        var url = url
        url.removeCachedResourceValue(forKey: .isRegularFileKey)
        return (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
    }
}

/// File-type gate shared by picker/drop entry points and the processor's
/// defensive validation. Codec validation still happens asynchronously.
func isSupportedImportVideo(_ url: URL) -> Bool {
    let fileExtension = url.pathExtension.lowercased()
    return fileExtension == "mp4" || fileExtension == "mov"
}

enum CatalogueState: Equatable {
    case loading
    case ready
    case unavailable(String)
    case unreadable(String)
    case importUnverified(String)
}

enum CatalogueRefreshState: Equatable {
    case idle
    case refreshing
    case failed(String)
}

/// Result of reading macOS's private wallpaper-selection store immediately
/// before a destructive action is presented or executed.
enum RemovalReadiness: Equatable {
    case verifiedInactive
    case verifiedActive
    case unknown
}

enum ImportActivationResult: Equatable {
    case activatedEverywhere
    case installedOnly
    case recovered
    case activationFailed
    case compatibilityNeedsAttention
}

struct ImportOutcome: Equatable {
    let wallpaper: ManagedWallpaper
    let activationResult: ImportActivationResult
}

enum ImportStage: Equatable {
    case idle
    case validating
    case preparingFolders
    case processingVideo
    case generatingThumbnail
    case updatingManifest
    case refreshingSystem
    case finished

    var label: String {
        switch self {
        case .idle: return "Ready"
        case .validating: return "Validating video…"
        case .preparingFolders: return "Preparing wallpaper folders…"
        case .processingVideo: return "Building an 80-second native HEVC Aerial stream…"
        case .generatingThumbnail: return "Generating thumbnail…"
        case .updatingManifest: return "Updating the Aerial manifest…"
        case .refreshingSystem: return "Finishing catalogue installation…"
        case .finished: return "Imported"
        }
    }

    var progress: Double {
        switch self {
        case .idle: return 0
        case .validating: return 0.15
        case .preparingFolders: return 0.3
        case .processingVideo: return 0.55
        case .generatingThumbnail: return 0.7
        case .updatingManifest: return 0.82
        case .refreshingSystem: return 0.95
        case .finished: return 1
        }
    }

    var icon: String {
        switch self {
        case .idle: return "square.and.arrow.down"
        case .validating: return "checkmark.seal"
        case .preparingFolders: return "folder"
        case .processingVideo: return "film"
        case .generatingThumbnail: return "photo"
        case .updatingManifest: return "rectangle.stack.badge.plus"
        case .refreshingSystem: return "arrow.triangle.2.circlepath"
        case .finished: return "checkmark.circle.fill"
        }
    }

    var allowsCancellation: Bool {
        switch self {
        case .validating, .preparingFolders, .processingVideo, .generatingThumbnail:
            return true
        case .idle, .updatingManifest, .refreshingSystem, .finished:
            return false
        }
    }
}

enum AerialDropError: LocalizedError {
    case unsupportedOS
    case unsupportedFile
    case missingManifest(URL)
    case malformedManifest(String)
    case noVideoTrack
    case exportSessionUnavailable
    case exportFailed(String)
    case thumbnailFailed
    case invalidTitle
    case wallpaperNotFound
    case videoTooShort
    case incompatibleExportCodec
    case incompatibleSourceCodec
    case passthroughUnavailable
    case installedFileMissing(URL)
    case nativeVideoTooShort(Double)
    case nativeVideoDoesNotStartAtZero(Double)
    case nativeVideoWrongFrameRate(Float)
    case nativeVideoNotMain10(Int)
    case nativeVideoNotFullRange
    case main10EncodingUnavailable
    case insufficientImportStorage(requiredBytes: Int64, availableBytes: Int64)
    case manifestChangedDuringOperation
    case foreignManifestDataChanged(String)
    case missingWallpaperSelectionStore(URL)
    case malformedWallpaperSelectionStore(String)
    case wallpaperSelectionStoreChangedDuringOperation
    case foreignWallpaperSelectionDataChanged(String)
    case wallpaperSelectionVerificationFailed(String)
    case activeWallpaperCannotBeRemoved
    case wallpaperSelectionUnknownForRemoval
    case activeWallpaperCannotBeRemovedByRestore
    case wallpaperSelectionUnknownForRestore
    case backupRestoreRejected(String)
    case backupRestoreCommitted(String)
    case backupRestoreSuperseded(String)
    case backupRestoreOutcomeUnknown(String)
    case manifestMutationCommitted(String)
    case manifestMutationSuperseded(String)
    case manifestMutationOutcomeUnknown(String)
    case dayNightPairChangeRequiresProtection
    case dayNightUnavailable(String)
    case nativeWallpaperRefreshFailed(String)
    case wallpaperActivationInProgress
    case dayNightPreferencesInvalid
    case dayNightPreferencesWriteFailed

    var errorDescription: String? {
        switch self {
        case .unsupportedOS:
            return "AerialDrop requires macOS Tahoe 26 or newer."
        case .unsupportedFile:
            return "Choose an MP4 or MOV video."
        case .missingManifest(let url):
            return "The Tahoe Aerial manifest was not found at:\n\(url.path)\n\nOpen System Settings → Wallpaper and download at least one Apple Aerial wallpaper first."
        case .malformedManifest(let reason):
            return "The Aerial manifest is not in the expected format: \(reason)"
        case .noVideoTrack:
            return "The selected file does not contain a readable video track."
        case .exportSessionUnavailable:
            return "macOS could not create a video export session for this file."
        case .exportFailed(let reason):
            let hint = reason.contains("OSStatus")
                ? " Try freeing up disk space and using a lower quality or resolution."
                : ""
            return "Video conversion failed: \(reason)\(hint)"
        case .thumbnailFailed:
            return "A thumbnail could not be generated from the video."
        case .invalidTitle:
            return "Enter a wallpaper name."
        case .wallpaperNotFound:
            return "The managed wallpaper entry was not found."
        case .videoTooShort:
            return "The selected video is too short to use as an Aerial wallpaper."
        case .incompatibleExportCodec:
            return "The exported MOV is not HEVC, so it was not installed."
        case .incompatibleSourceCodec:
            return "The source video must use H.264 or HEVC. Convert or re-export the video in that format, then import it again."
        case .passthroughUnavailable:
            return "macOS could not export this source as a native HEVC MOV."
        case .installedFileMissing(let url):
            return "A required installed file is missing:\n\(url.path)"
        case .nativeVideoTooShort(let seconds):
            return "The native Aerial export is only \(seconds.formatted(.number.precision(.fractionLength(3)))) seconds long; at least 79.5 seconds are required."
        case .nativeVideoDoesNotStartAtZero(let seconds):
            return "The native Aerial export begins at \(seconds.formatted(.number.precision(.fractionLength(6)))) seconds instead of timestamp zero."
        case .nativeVideoWrongFrameRate(let frameRate):
            return "The native Aerial export is \(frameRate.formatted(.number.precision(.fractionLength(3)))) fps instead of 30 fps."
        case .nativeVideoNotMain10(let bits):
            return "The native Aerial export is only \(bits)-bit. Tahoe custom Aerial playback requires the 10-bit HEVC Main10 media format."
        case .nativeVideoNotFullRange:
            return "The native Aerial export is limited-range video. Tahoe custom Aerial playback requires full-range 10-bit HEVC."
        case .main10EncodingUnavailable:
            return "This Mac could not initialize the HEVC Main10 encoder required for reliable Tahoe Aerial playback."
        case .insufficientImportStorage(let requiredBytes, let availableBytes):
            let required = ByteCountFormatter.string(
                fromByteCount: requiredBytes,
                countStyle: .file
            )
            let available = ByteCountFormatter.string(
                fromByteCount: availableBytes,
                countStyle: .file
            )
            return "Import needs about \(required) of free space while AerialDrop builds the wallpaper, but only \(available) is available. Free up space or choose a lower quality or resolution, then try again."
        case .manifestChangedDuringOperation:
            return "The Aerial catalogue changed while AerialDrop was working. Nothing else was overwritten. Close System Settings and any other wallpaper app, then try again."
        case .foreignManifestDataChanged(let description):
            return "AerialDrop refused to write because the change would alter \(description)."
        case .missingWallpaperSelectionStore(let url):
            return "The Tahoe wallpaper selection store was not found at:\n\(url.path)\n\nOpen System Settings → Wallpaper once, then try again."
        case .malformedWallpaperSelectionStore(let reason):
            return "The Tahoe wallpaper selection store is not in the expected format: \(reason)"
        case .wallpaperSelectionStoreChangedDuringOperation:
            return "The wallpaper selection changed while AerialDrop was working. Nothing else was overwritten. Close System Settings and try again."
        case .foreignWallpaperSelectionDataChanged(let description):
            return "AerialDrop refused to write because the change would alter \(description)."
        case .wallpaperSelectionVerificationFailed(let expectedID):
            return "AerialDrop wrote the wallpaper selection, but macOS did not confirm the expected Aerial (\(expectedID)). Your backup was kept and no automatic restore was attempted."
        case .activeWallpaperCannotBeRemoved:
            return "Choose another wallpaper before removing the AerialDrop wallpaper that is currently active."
        case .wallpaperSelectionUnknownForRemoval:
            return "AerialDrop couldn’t verify which wallpaper is active. Check again, open Wallpaper Settings, or explicitly choose Remove Anyway before continuing."
        case .activeWallpaperCannotBeRemovedByRestore:
            return "This backup omits an AerialDrop wallpaper that is currently active. Choose another wallpaper in Wallpaper Settings, then try restoring again."
        case .wallpaperSelectionUnknownForRestore:
            return "AerialDrop couldn’t verify which wallpaper is active. Open Wallpaper Settings and reload the catalogue before restoring a backup that removes wallpapers."
        case .backupRestoreRejected(let reason):
            return "The backup could not be restored. \(reason) Nothing was changed."
        case .backupRestoreCommitted(let reason):
            return "The catalogue restore was written, but AerialDrop couldn’t confirm the active wallpaper. \(reason)"
        case .backupRestoreSuperseded(let reason):
            return "The Aerial catalogue changed during restore. \(reason)"
        case .backupRestoreOutcomeUnknown(let reason):
            return "The catalogue restore status could not be verified. \(reason)"
        case .manifestMutationCommitted(let reason):
            return "The catalogue was updated, but video cleanup was stopped. Your files and backup were kept. \(reason)"
        case .manifestMutationSuperseded(let reason):
            return "The catalogue changed again before video cleanup finished. Your files and backup were kept. \(reason)"
        case .manifestMutationOutcomeUnknown(let reason):
            return "Video cleanup stopped because the current catalogue could not be checked. Your files and backup were kept. \(reason)"
        case .dayNightPairChangeRequiresProtection:
            return "The previous Day/Night videos must be protected until the new wallpaper is verified. Try applying the wallpaper again."
        case .dayNightUnavailable(let reason):
            return reason
        case .nativeWallpaperRefreshFailed(let reason):
            return "The wallpaper reload could not be verified. \(reason)"
        case .wallpaperActivationInProgress:
            return "Wait for the current wallpaper change to finish, then try again."
        case .dayNightPreferencesInvalid:
            return "The saved Day/Night settings could not be read. Apply another wallpaper before removing any videos."
        case .dayNightPreferencesWriteFailed:
            return "The Day/Night settings could not be saved. Your videos are kept; try applying again."
        }
    }
}
