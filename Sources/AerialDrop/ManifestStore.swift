import Darwin
import Foundation
import CoreFoundation

enum CatalogueRepairNeeded: LocalizedError {
    case required

    var errorDescription: String? {
        "macOS may not load this catalogue. Choose Repair Catalogue Compatibility in the Maintenance menu."
    }
}

enum ManifestCompatibilityRepairError: LocalizedError {
    case committed(String)
    case superseded(String)
    case outcomeUnknown(String)

    var errorDescription: String? {
        switch self {
        case .committed(let message), .superseded(let message), .outcomeUnknown(let message):
            return message
        }
    }
}

struct ManifestStore {
    // Stable IDs let the app find and manage only its own catalogue entries.
    static let categoryID = "A0D92C42-1E4D-47E5-9AB6-9C76B7914DF1"
    static let subcategoryID = "7C7A90BF-3993-41F3-8CDA-4CD741FD0B18"
    static let dayNightSubcategoryID = "763FFF88-F451-45B2-9F95-337F7FB6CB7B"
    static let categoryName = "AerialDrop"

    private static let dayNightName = "AerialDrop Day & Night"
    private static let solarAzimuth = 180
    private static let daySolarAltitude = 35
    private static let nightSolarAltitude = -35

    private let fileManager = FileManager.default
    let paths: WallpaperPaths
    private let bundledManifestReader: () throws -> Data
    private let beforeCompatibilityWrite: (() throws -> Void)?
    private let afterCompatibilityWrite: (() throws -> Void)?
    private let compatibilityWriter: (Data, URL) throws -> Void
    private let afterImportCompatibilityCheck: (() throws -> Void)?
    private let importWriter: (Data, URL) throws -> Void

    init(
        paths: WallpaperPaths = WallpaperPaths(),
        bundledManifestReader: @escaping () throws -> Data = {
            try Data(contentsOf: URL(fileURLWithPath:
                "/System/Library/ExtensionKit/Extensions/WallpaperAerialsExtension.appex/Contents/Resources/entries.json"))
        },
        beforeCompatibilityWrite: (() throws -> Void)? = nil,
        afterCompatibilityWrite: (() throws -> Void)? = nil,
        compatibilityWriter: @escaping (Data, URL) throws -> Void = { try $0.write(to: $1, options: .atomic) },
        afterImportCompatibilityCheck: (() throws -> Void)? = nil,
        importWriter: @escaping (Data, URL) throws -> Void = { try $0.write(to: $1, options: .atomic) }
    ) {
        self.paths = paths
        self.bundledManifestReader = bundledManifestReader
        self.beforeCompatibilityWrite = beforeCompatibilityWrite
        self.afterCompatibilityWrite = afterCompatibilityWrite
        self.compatibilityWriter = compatibilityWriter
        self.afterImportCompatibilityCheck = afterImportCompatibilityCheck
        self.importWriter = importWriter
    }

    /// Inspects snapshots without modifying the catalogue or restarting services.
    func assessCatalogueCompatibility() throws -> AerialCatalogueCompatibility.Assessment {
        try requireManifest()
        return try AerialCatalogueCompatibility.assess(
            installed: Data(contentsOf: paths.manifest), bundled: bundledManifestReader()
        )
    }

    /// Promotes only the manifest version after validating both catalogue snapshots.
    /// A concurrent writer can still race the final compare and atomic replacement;
    /// never restore over an unexpected post-write catalogue.
    @discardableResult
    func repairCatalogueCompatibility() throws -> Bool {
        try requireManifest()
        let originalData = try Data(contentsOf: paths.manifest)
        let bundledData = try bundledManifestReader()
        let assessment = try AerialCatalogueCompatibility.assess(installed: originalData, bundled: bundledData)
        guard case .promotion(let version) = assessment else {
            guard try Data(contentsOf: paths.manifest) == originalData,
                  try bundledManifestReader() == bundledData else {
                throw AerialDropError.manifestChangedDuringOperation
            }
            return false
        }

        let originalRoot = try loadRoot(from: originalData)
        var candidateRoot = originalRoot
        candidateRoot["version"] = version
        // This repair alone may change the top-level version. The regular
        // foreign-data comparison still checks every other field and entry.
        var expectedRoot = originalRoot
        expectedRoot["version"] = version
        try validateCandidate(candidateRoot, preservingForeignEntriesFrom: expectedRoot, fileValidation: .optional)
        let candidateData = try JSONSerialization.data(
            withJSONObject: candidateRoot, options: [.prettyPrinted, .withoutEscapingSlashes]
        )
        _ = try loadRoot(from: candidateData)

        guard try Data(contentsOf: paths.manifest) == originalData,
              try bundledManifestReader() == bundledData else {
            throw AerialDropError.manifestChangedDuringOperation
        }
        try fileManager.createDirectory(at: paths.backups, withIntermediateDirectories: true)
        let backup = try backupManifest(data: originalData, operation: "compatibility")
        try beforeCompatibilityWrite?()
        guard try bundledManifestReader() == bundledData,
              try Data(contentsOf: paths.manifest) == originalData else {
            throw AerialDropError.manifestChangedDuringOperation
        }
        do {
            try compatibilityWriter(candidateData, paths.manifest)
            try afterCompatibilityWrite?()
        } catch {
            // Atomic replacement can have completed even if the operation later
            // reports an error. Classify the observed state, retain the backup,
            // and never try to roll back over another writer's changes.
            let observed: Data
            do {
                observed = try Data(contentsOf: paths.manifest)
            } catch {
                throw ManifestCompatibilityRepairError.outcomeUnknown(
                    "The compatibility update could not be verified. Reload the catalogue; the safety backup \(backup.lastPathComponent) was retained."
                )
            }
            if observed == candidateData {
                throw ManifestCompatibilityRepairError.committed(
                    "The compatibility update was written but could not be fully verified. Reload the catalogue; the safety backup \(backup.lastPathComponent) was retained."
                )
            }
            if observed != originalData {
                throw ManifestCompatibilityRepairError.superseded(
                    "The catalogue changed during compatibility repair. Reload it; the safety backup \(backup.lastPathComponent) was retained."
                )
            }
            throw ManifestCompatibilityRepairError.outcomeUnknown(
                "The compatibility update failed and the previous catalogue remains on disk. Reload it; the safety backup \(backup.lastPathComponent) was retained. \(error.localizedDescription)"
            )
        }
        let writtenData: Data
        do {
            writtenData = try Data(contentsOf: paths.manifest)
        } catch {
            throw ManifestCompatibilityRepairError.outcomeUnknown(
                "The compatibility update could not be verified. Reload the catalogue; the safety backup \(backup.lastPathComponent) was retained."
            )
        }
        guard writtenData == candidateData else {
            throw ManifestCompatibilityRepairError.superseded(
                "The catalogue changed after compatibility repair. Reload it; the safety backup \(backup.lastPathComponent) was retained."
            )
        }
        do {
            try validateCandidate(
                loadRoot(from: writtenData), preservingForeignEntriesFrom: expectedRoot, fileValidation: .optional
            )
        } catch {
            throw ManifestCompatibilityRepairError.outcomeUnknown(
                "The compatibility update could not be validated. Reload the catalogue; the safety backup \(backup.lastPathComponent) was retained."
            )
        }
        return true
    }

    func prepareDirectories() throws {
        try fileManager.createDirectory(at: paths.manifestDirectory, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: paths.videos, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: paths.thumbnails, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: paths.backups, withIntermediateDirectories: true)
    }

    func requireManifest() throws {
        guard fileManager.fileExists(atPath: paths.manifest.path) else {
            throw AerialDropError.missingManifest(paths.manifest)
        }
    }

    func importedWallpapers(requiringManifest: Bool = false) throws -> [ManagedWallpaper] {
        // A disappeared catalogue cannot establish that a pending import is
        // absent. Distinguish a missing file from other read errors in one read.
        let data: Data
        do {
            data = try Data(contentsOf: paths.manifest)
        } catch CocoaError.fileReadNoSuchFile {
            if requiringManifest { throw AerialDropError.missingManifest(paths.manifest) }
            return []
        }
        let root = try loadRoot(from: data)
        try validateBaseManifest(root)
        guard let assets = root["assets"] as? [[String: Any]] else {
            throw AerialDropError.malformedManifest("missing top-level assets array")
        }
        try validateManagedIDs(in: assets)
        _ = try managedDayNightPair(in: root)

        return assets.compactMap { asset in
            guard
                let categories = asset["categories"] as? [String],
                categories.contains(Self.categoryID),
                let id = asset["id"] as? String
            else { return nil }

            let title = (asset["accessibilityLabel"] as? String)
                ?? (asset["localizedNameKey"] as? String)
                ?? id

            let resolution: CGSize? = {
                if let w = asset["width"] as? Int, let h = asset["height"] as? Int, w > 0, h > 0 {
                    return CGSize(width: w, height: h)
                }
                return nil
            }()

            let preferredOrder = (asset["preferredOrder"] as? NSNumber)?.intValue

            return ManagedWallpaper(
                id: id,
                title: title,
                videoURL: paths.videoURL(for: id),
                thumbnailURL: paths.thumbnailURL(for: id),
                resolution: resolution,
                preferredOrder: preferredOrder
            )
        }
        .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    /// The pair currently registered in the native Aerial catalogue. Editable
    /// UI draft choices are persisted separately and do not appear here until
    /// the user explicitly applies them.
    func dayNightPair(requiringInstalledAssetIDs requiredIDs: Set<String> = []) throws -> DayNightWallpaperPair? {
        if requiredIDs.isEmpty, !fileManager.fileExists(atPath: paths.manifest.path) { return nil }
        try requireManifest()
        let root = try loadRoot(from: Data(contentsOf: paths.manifest))
        // Resolve membership and roles from one snapshot. Only the selected media
        // must be installed, so unrelated incomplete entries cannot block activation.
        try validateCandidate(root, preservingForeignEntriesFrom: root, fileValidation: .optional)
        if !requiredIDs.isEmpty {
            guard try requiredIDs.isSubset(of: managedAssetIDs(in: root)),
                  let assets = root["assets"] as? [[String: Any]] else {
                throw AerialDropError.wallpaperNotFound
            }
            try requireUniqueAssetIDs(requiredIDs, in: assets)
            try requireInstalledFiles(for: requiredIDs)
        }
        return try managedDayNightPair(in: root)
    }

    func validateCurrentManifest(requireManagedFiles: Bool = true) throws {
        try requireManifest()
        let data = try Data(contentsOf: paths.manifest)
        let root = try loadRoot(from: data)
        try validateCandidate(
            root,
            preservingForeignEntriesFrom: root,
            fileValidation: requireManagedFiles ? .required() : .optional
        )
    }

    /// A restorable catalogue backup, including the exact bytes selected for confirmation.
    struct BackupInfo: Equatable {
        let url: URL
        let date: Date
        let operation: String
        let content: Data?

        init(url: URL, date: Date, operation: String) {
            self.url = url
            self.date = date
            self.operation = operation
            content = try? Data(contentsOf: url)
        }
    }

    /// Lightweight history metadata. The selected entry captures its bytes
    /// only when the user proceeds to confirmation.
    struct BackupEntry: Identifiable, Equatable {
        let url: URL
        let date: Date
        let operation: String

        var id: URL { url }

        func snapshot() -> BackupInfo {
            BackupInfo(url: url, date: date, operation: operation)
        }
    }

    /// AerialDrop manifest history, newest first, without loading backup contents.
    /// A missing backup directory is empty history; other read errors remain
    /// visible so the UI can offer a retry instead of claiming no backups exist.
    /// Backups written within the same millisecond share a timestamp, so they
    /// are ordered by the file's modification date (the actual write order);
    /// the full backup name breaks any remaining ties so that directory
    /// enumeration order never decides the winner.
    func backupHistory() throws -> [BackupEntry] {
        let names: [String]
        do {
            names = try fileManager.contentsOfDirectory(atPath: paths.backups.path)
        } catch CocoaError.fileReadNoSuchFile {
            return []
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss-SSS"

        let candidates: [(entry: BackupEntry, modified: Date, name: String)] = try names.compactMap { name in
            guard name.hasPrefix("entries-"), name.hasSuffix(".json") else { return nil }
            let core = String(name.dropFirst("entries-".count).dropLast(".json".count))
            guard core.count > 20 else { return nil }
            let timestamp = String(core.prefix(19))
            let operation = String(core.dropFirst(20))
            guard let date = formatter.date(from: timestamp) else { return nil }
            let url = paths.backups.appending(path: name)
            let modified = try url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate ?? date
            return (BackupEntry(url: url, date: date, operation: operation), modified, name)
        }

        return candidates
            .sorted { lhs, rhs in
                guard lhs.entry.date == rhs.entry.date else { return lhs.entry.date > rhs.entry.date }
                guard lhs.modified == rhs.modified else { return lhs.modified > rhs.modified }
                return lhs.name > rhs.name
            }
            .map(\.entry)
    }

    /// Compatibility helper that snapshots only the newest backup.
    func latestBackup() -> BackupInfo? {
        guard let newest = try? backupHistory().first else { return nil }
        return newest.snapshot()
    }

    /// Replaces the current manifest with the backup's content, after backing
    /// up the current manifest and refusing when foreign (non-AerialDrop)
    /// catalogue data changed since the backup. Managed assets whose installed
    /// files are missing are tolerated — they surface as "Video missing" in
    /// the Library and can be removed there.
    /// A nil selection reader means active status is unknown: restoring may
    /// update metadata, but must not remove a managed catalogue entry. The
    /// reader is rechecked before and after the write. If post-write validation
    /// fails, rollback is avoided because an external catalogue writer could
    /// race it; the current catalogue outcome is reported and the safety backup
    /// is retained.
    func restoreBackup(
        _ info: BackupInfo,
        protectingActiveAssetIDs activeIDs: (() throws -> Set<String>)? = nil
    ) throws {
        do {
            guard let confirmedContent = info.content else {
                throw AerialDropError.backupRestoreRejected("The selected backup could not be read. Select the backup again and retry.")
            }
            let backupData = try Data(contentsOf: info.url)
            guard backupData == confirmedContent else {
                throw AerialDropError.backupRestoreRejected("The selected backup changed after confirmation. Select the backup again and retry.")
            }
            let backupRoot = try loadRoot(from: backupData)
            var removedIDs = Set<String>()
            var currentPair: DayNightWallpaperPair?
            var restoredPair: DayNightWallpaperPair?
            func verifyActiveSelection() throws {
                let changesPair = currentPair != restoredPair
                guard !removedIDs.isEmpty || changesPair else { return }
                guard let activeIDs else {
                    throw AerialDropError.wallpaperSelectionUnknownForRestore
                }
                let selectedIDs: Set<String>
                do {
                    selectedIDs = try activeIDs()
                } catch {
                    throw AerialDropError.wallpaperSelectionUnknownForRestore
                }
                let removesSelectedAsset = !removedIDs.isDisjointFromAerialIDs(selectedIDs)
                let changedPairMemberIDs = (currentPair?.memberAssetIDs ?? [])
                    .union(restoredPair?.memberAssetIDs ?? [])
                let changesActivePair = changesPair
                    && (selectedIDs.containsAerialID(Self.dayNightSubcategoryID)
                        || !selectedIDs.isDisjointFromAerialIDs(changedPairMemberIDs))
                guard !removesSelectedAsset, !changesActivePair else {
                    throw AerialDropError.activeWallpaperCannotBeRemovedByRestore
                }
            }
            try mutateManifest(
                operation: "restore",
                fileValidation: { .optional },
                commitValidation: verifyActiveSelection
            ) { root in
                try validateBaseManifest(backupRoot)
                currentPair = try managedDayNightPair(in: root)
                restoredPair = try managedDayNightPair(in: backupRoot)
                removedIDs = try managedAssetIDs(in: root)
                    .subtracting(managedAssetIDs(in: backupRoot))
                try verifyActiveSelection()
                root = backupRoot
            }
        } catch let error as AerialDropError {
            if case .backupRestoreRejected = error { throw error }
            if case .backupRestoreCommitted = error { throw error }
            if case .backupRestoreSuperseded = error { throw error }
            if case .backupRestoreOutcomeUnknown = error { throw error }
            throw AerialDropError.backupRestoreRejected(reason(for: error))
        } catch {
            throw AerialDropError.backupRestoreRejected(error.localizedDescription)
        }
    }

    private func reason(for error: AerialDropError) -> String {
        switch error {
        case .foreignManifestDataChanged:
            return "The catalogue has changed since this backup was created, and restoring it would remove newer changes."
        case .manifestChangedDuringOperation:
            return "The catalogue changed while the restore was being prepared. Try again."
        default:
            return error.localizedDescription
        }
    }

    func addWallpaper(
        id: String,
        title: String,
        width: Int = 0,
        height: Int = 0,
        requiringCompatibleCatalogue: Bool = false,
        protectedAssetIDs: () -> Set<String>? = { nil }
    ) throws {
        try validateManagedID(id)
        try requireManifest()
        try prepareDirectories()

        try requireInstalledFiles(for: [id])

        var preservingIncompletePair = false
        var retainedMissingAssetIDs = Set<String>()
        try mutateManifest(
            operation: "import",
            fileValidation: { preservingIncompletePair ? .optional : .required(except: retainedMissingAssetIDs) },
            requiringInstalledFilesFor: [id],
            protectedAssetIDs: protectedAssetIDs,
            requiringCompatibleCatalogue: requiringCompatibleCatalogue
        ) { root in
            guard var assets = root["assets"] as? [[String: Any]] else {
                throw AerialDropError.malformedManifest("missing top-level assets array")
            }
            guard var categories = root["categories"] as? [[String: Any]] else {
                throw AerialDropError.malformedManifest("missing top-level categories array")
            }

            let pair = try managedDayNightPair(in: root)
            if let pair, pair.memberAssetIDs.contains(where: { member in
                !fileManager.fileExists(atPath: paths.videoURL(for: member).path)
                    || !fileManager.fileExists(atPath: paths.thumbnailURL(for: member).path)
            }), !assets.contains(where: { ($0["id"] as? String) == id }) {
                // Keep the incomplete registered pair and every other entry until
                // an explicit pair replacement protects the old and new members.
                try validateCandidate(root, preservingForeignEntriesFrom: root, fileValidation: .optional)
                preservingIncompletePair = true
            } else {
                assets.removeAll { ($0["id"] as? String) == id }
                assets = try normalizeManagedAssets(
                    assets, preserving: pair,
                    protectedAssetIDs: protectedAssetIDs(),
                    retainedMissingAssetIDs: &retainedMissingAssetIDs
                )
            }

            let managedCount = assets.filter {
                (($0["categories"] as? [String]) ?? []).contains(Self.categoryID)
            }.count
            assets.append(makeAsset(
                id: id,
                title: title,
                preferredOrder: managedCount,
                width: width,
                height: height,
                pair: pair
            ))

            categories = rebuildManagedCategory(
                categories,
                assets: assets,
                preferredRepresentativeAssetID: id,
                pair: pair,
                preferPreviewBackedRepresentatives: preservingIncompletePair || !retainedMissingAssetIDs.isEmpty
            )

            root["assets"] = assets
            root["categories"] = categories
            root["initialAssetCount"] = assets.count
        }
    }

    /// Registers two existing imported assets as the one native solar group.
    /// This mutation is called only by an explicit Apply action; it does not own
    /// or persist the UI's editable draft selections.
    /// Before replacing a registered pair, the caller must persist protection
    /// for these source IDs until a fresh native activation is verified. Native
    /// services may still cache the previous pair after a failed refresh.
    func configureDayNightPair(
        _ pair: DayNightWallpaperPair,
        protectingPreviousPairMembers protectPreviousMembers: ((Set<String>) throws -> Void)? = nil
    ) throws {
        try validateManagedID(pair.dayAssetID)
        try validateManagedID(pair.nightAssetID)
        guard pair.dayAssetID != pair.nightAssetID else {
            throw AerialDropError.malformedManifest("Day and Night must use different imported wallpapers")
        }
        try requireManifest()
        try prepareDirectories()

        try mutateManifest(
            operation: "configure-day-night",
            fileValidation: { .optional },
            requiringInstalledFilesFor: pair.memberAssetIDs
        ) { root in
            // An existing member's media may have disappeared. Validate its
            // metadata without requiring every installed file, and retain all
            // catalogue entries instead of normalizing away missing assets.
            try validateCandidate(root, preservingForeignEntriesFrom: root, fileValidation: .optional)
            guard var assets = root["assets"] as? [[String: Any]] else {
                throw AerialDropError.malformedManifest("missing top-level assets array")
            }
            guard var categories = root["categories"] as? [[String: Any]] else {
                throw AerialDropError.malformedManifest("missing top-level categories array")
            }
            let previousPair = try managedDayNightPair(in: root)

            let managedIDs = Set(assets.compactMap { asset -> String? in
                guard ((asset["categories"] as? [String]) ?? []).contains(Self.categoryID) else { return nil }
                return asset["id"] as? String
            })
            guard pair.memberAssetIDs.isSubset(of: managedIDs) else {
                throw AerialDropError.wallpaperNotFound
            }
            try requireUniqueAssetIDs(pair.memberAssetIDs, in: assets)
            try requireInstalledFiles(for: pair.memberAssetIDs)

            if let previousPair, previousPair != pair {
                guard let protectPreviousMembers else {
                    throw AerialDropError.dayNightPairChangeRequiresProtection
                }
                try protectPreviousMembers(previousPair.memberAssetIDs.union(pair.memberAssetIDs))
            }

            assets = assets.map { asset in
                guard let id = asset["id"] as? String,
                      ((asset["categories"] as? [String]) ?? []).contains(Self.categoryID) else {
                    return asset
                }
                var updated = asset
                updated["subcategories"] = [pair.memberAssetIDs.contains(id)
                    ? Self.dayNightSubcategoryID : Self.subcategoryID]
                if id == pair.dayAssetID {
                    updated["variant"] = solarVariant(altitude: Self.daySolarAltitude)
                } else if id == pair.nightAssetID {
                    updated["variant"] = solarVariant(altitude: Self.nightSolarAltitude)
                } else {
                    updated.removeValue(forKey: "variant")
                }
                return updated
            }
            let existingRepresentative = categories.first {
                ($0["id"] as? String) == Self.categoryID
            }?["representativeAssetID"] as? String
            categories = rebuildManagedCategory(
                categories,
                assets: assets,
                preferredRepresentativeAssetID: existingRepresentative,
                pair: pair,
                preferPreviewBackedRepresentatives: true
            )

            root["assets"] = assets
            root["categories"] = categories
            root["initialAssetCount"] = assets.count
        }
    }

    private func requireInstalledFiles(for assetIDs: Set<String>) throws {
        for id in assetIDs {
            for url in [paths.videoURL(for: id), paths.thumbnailURL(for: id)] {
                guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
                    throw AerialDropError.installedFileMissing(url)
                }
            }
        }
    }

    func renameWallpaper(
        id: String,
        title: String,
        protectedAssetIDs: () -> Set<String>? = { nil }
    ) throws {
        try validateManagedID(id)
        try requireManifest()

        var retainedMissingAssetIDs = Set<String>()
        try mutateManifest(
            operation: "rename",
            fileValidation: { .required(except: retainedMissingAssetIDs) },
            requiringInstalledFilesFor: [id],
            protectedAssetIDs: protectedAssetIDs
        ) { root in
            guard var assets = root["assets"] as? [[String: Any]] else {
                throw AerialDropError.malformedManifest("missing top-level assets array")
            }
            guard var categories = root["categories"] as? [[String: Any]] else {
                throw AerialDropError.malformedManifest("missing top-level categories array")
            }
            guard let index = assets.firstIndex(where: { ($0["id"] as? String) == id }),
                  ((assets[index]["categories"] as? [String]) ?? []).contains(Self.categoryID) else {
                throw AerialDropError.wallpaperNotFound
            }
            // Renaming must not silently drop its own target during normalization.
            try requireInstalledFiles(for: [id])

            let pair = try managedDayNightPair(in: root)
            var asset = assets[index]
            asset["localizedNameKey"] = title
            asset["accessibilityLabel"] = title
            assets[index] = asset

            let normalized = try normalizeManagedAssets(
                assets, preserving: pair,
                protectedAssetIDs: protectedAssetIDs(),
                retainedMissingAssetIDs: &retainedMissingAssetIDs
            )
            let remainingIDs = normalized.compactMap { asset -> String? in
                guard ((asset["categories"] as? [String]) ?? []).contains(Self.categoryID) else { return nil }
                return asset["id"] as? String
            }
            let existingRepresentative = categories.first {
                ($0["id"] as? String) == Self.categoryID
            }?["representativeAssetID"] as? String
            let representative = existingRepresentative.flatMap { remainingIDs.contains($0) ? $0 : nil }
                ?? remainingIDs.first
            categories = rebuildManagedCategory(
                categories,
                assets: normalized,
                preferredRepresentativeAssetID: representative,
                pair: pair,
                preferPreviewBackedRepresentatives: !retainedMissingAssetIDs.isEmpty
            )
            root["assets"] = normalized
            root["categories"] = categories
            root["initialAssetCount"] = normalized.count
        }
    }

    @discardableResult
    func removeWallpaper(
        id: String,
        pendingDayNightAssetIDs: () -> Set<String>? = { [] },
        protectingActiveAssetIDs activeIDs: (() throws -> Set<String>)? = nil
    ) throws -> [MediaCleanupFailure] {
        try validateManagedID(id)
        try requireManifest()

        var removedPair: DayNightWallpaperPair?
        var currentPair: DayNightWallpaperPair?
        func verifyActiveSelection() throws {
            guard removedPair != nil || activeIDs != nil else { return }
            guard let activeIDs else {
                throw AerialDropError.wallpaperSelectionUnknownForRemoval
            }
            let selectedIDs: Set<String>
            do {
                selectedIDs = try activeIDs()
            } catch {
                throw AerialDropError.wallpaperSelectionUnknownForRemoval
            }
            let protectedIDs = removedPair?.memberAssetIDs ?? [id]
            let invalidatesSelectedGroup = selectedIDs.containsAerialID(Self.dayNightSubcategoryID)
                && (removedPair != nil || currentPair == nil)
            guard !invalidatesSelectedGroup, selectedIDs.isDisjointFromAerialIDs(protectedIDs) else {
                throw AerialDropError.activeWallpaperCannotBeRemoved
            }
        }

        var retainedMissingAssetIDs = Set<String>()
        try mutateManifest(
            operation: "remove",
            fileValidation: { .required(except: retainedMissingAssetIDs) },
            protectedAssetIDs: pendingDayNightAssetIDs,
            commitValidation: verifyActiveSelection
        ) { root in
            guard var assets = root["assets"] as? [[String: Any]] else {
                throw AerialDropError.malformedManifest("missing top-level assets array")
            }
            guard var categories = root["categories"] as? [[String: Any]] else {
                throw AerialDropError.malformedManifest("missing top-level categories array")
            }

            let pair = try managedDayNightPair(in: root)
            currentPair = pair
            if let pair, pair.memberAssetIDs.contains(id) {
                removedPair = pair
                for survivingID in pair.memberAssetIDs where survivingID != id {
                    for url in [paths.videoURL(for: survivingID), paths.thumbnailURL(for: survivingID)] {
                        guard fileManager.fileExists(atPath: url.path) else {
                            throw AerialDropError.installedFileMissing(url)
                        }
                    }
                }
                try verifyActiveSelection()
            }

            let oldCount = assets.count
            assets.removeAll { ($0["id"] as? String) == id }
            guard assets.count != oldCount else {
                throw AerialDropError.wallpaperNotFound
            }
            let remainingPair = removedPair == nil ? pair : nil
            assets = try normalizeManagedAssets(
                assets, preserving: remainingPair,
                // An explicit removal must never prune unrelated incomplete entries.
                protectedAssetIDs: nil,
                retainedMissingAssetIDs: &retainedMissingAssetIDs
            )

            let remainingIDs = assets.compactMap { asset -> String? in
                guard
                    ((asset["categories"] as? [String]) ?? []).contains(Self.categoryID),
                    let assetID = asset["id"] as? String
                else { return nil }
                return assetID
            }

            categories = rebuildManagedCategory(
                categories,
                assets: assets,
                preferredRepresentativeAssetID: remainingIDs.first,
                pair: remainingPair,
                preferPreviewBackedRepresentatives: !retainedMissingAssetIDs.isEmpty
            )

            root["assets"] = assets
            root["categories"] = categories
            root["initialAssetCount"] = assets.count
        }

        return removeMedia(for: [id])
    }

    @discardableResult
    func removeAllManaged(
        expectingAssetIDs expectedIDs: Set<String>? = nil,
        protectingActiveAssetIDs activeIDs: (() throws -> Set<String>)? = nil
    ) throws -> [MediaCleanupFailure] {
        let removedIDs = try expectedIDs ?? Set(importedWallpapers().map(\.id))
        guard !removedIDs.isEmpty else { return [] }

        try requireManifest()
        var removesPair = false
        func verifyActiveSelection() throws {
            guard removesPair || activeIDs != nil else { return }
            guard let activeIDs else {
                throw AerialDropError.wallpaperSelectionUnknownForRemoval
            }
            let selectedIDs: Set<String>
            do {
                selectedIDs = try activeIDs()
            } catch {
                throw AerialDropError.wallpaperSelectionUnknownForRemoval
            }
            guard !selectedIDs.containsAerialID(Self.dayNightSubcategoryID),
                  removedIDs.isDisjointFromAerialIDs(selectedIDs) else {
                throw AerialDropError.activeWallpaperCannotBeRemoved
            }
        }

        try mutateManifest(
            operation: "remove-all",
            commitValidation: verifyActiveSelection
        ) { root in
            guard var assets = root["assets"] as? [[String: Any]] else {
                throw AerialDropError.malformedManifest("missing top-level assets array")
            }
            guard var categories = root["categories"] as? [[String: Any]] else {
                throw AerialDropError.malformedManifest("missing top-level categories array")
            }

            removesPair = try managedDayNightPair(in: root) != nil
            guard try managedAssetIDs(in: root) == removedIDs else {
                throw AerialDropError.manifestChangedDuringOperation
            }
            try verifyActiveSelection()

            assets.removeAll {
                (($0["categories"] as? [String]) ?? []).contains(Self.categoryID)
            }
            categories.removeAll { ($0["id"] as? String) == Self.categoryID }

            root["assets"] = assets
            root["categories"] = categories
            root["initialAssetCount"] = assets.count
        }

        return removeMedia(for: removedIDs)
    }

    struct MediaCleanupFailure {
        let url: URL
        let reason: String
    }

    /// Only called after a verified catalogue commit. Unlinking a file never
    /// recursively deletes a directory that happens to have a media filename.
    private func removeMedia(for ids: Set<String>) -> [MediaCleanupFailure] {
        var failures: [MediaCleanupFailure] = []
        for id in ids.sorted() {
            for url in [paths.videoURL(for: id), paths.thumbnailURL(for: id)] {
                guard unlink(url.path) != 0 else { continue }
                let code = errno
                guard code != ENOENT else { continue }
                let error = NSError(domain: NSPOSIXErrorDomain, code: Int(code))
                failures.append(MediaCleanupFailure(url: url, reason: error.localizedDescription))
            }
        }
        return failures
    }

    private func makeAsset(
        id: String,
        title: String,
        preferredOrder: Int,
        width: Int = 0,
        height: Int = 0,
        pair: DayNightWallpaperPair? = nil
    ) -> [String: Any] {
        let shotID = customShotID(for: id)
        var asset: [String: Any] = [
            "id": id,
            "shotID": shotID,
            "localizedNameKey": title,
            "accessibilityLabel": title,
            "includeInShuffle": true,
            "showInTopLevel": true,
            "preferredOrder": preferredOrder,
            "categories": [Self.categoryID],
            "subcategories": [pair?.memberAssetIDs.contains(id) == true
                ? Self.dayNightSubcategoryID
                : Self.subcategoryID],
            // Tahoe custom entries observed in a working catalogue use one freeze/transition marker.
            "pointsOfInterest": ["0": "\(shotID)_0"],
            "previewImage": paths.thumbnailURL(for: id).absoluteString,
            "url-4K-SDR-240FPS": paths.videoURL(for: id).absoluteString
        ]
        if width > 0 && height > 0 {
            asset["width"] = width
            asset["height"] = height
        }
        if id == pair?.dayAssetID {
            asset["variant"] = solarVariant(altitude: Self.daySolarAltitude)
        } else if id == pair?.nightAssetID {
            asset["variant"] = solarVariant(altitude: Self.nightSolarAltitude)
        }
        return asset
    }

    private func makeCategory(
        representativeAssetID id: String,
        managedAssetIDs: [String],
        pair: DayNightWallpaperPair?,
        preferPreviewBackedRepresentatives: Bool = false
    ) -> [String: Any] {
        let preview = paths.thumbnailURL(for: id).absoluteString
        let ordinaryIDs = managedAssetIDs.filter { pair?.memberAssetIDs.contains($0) != true }
        let preferredOrdinaryID = ordinaryIDs.contains(id) ? id : nil
        let previewBackedOrdinaryIDs = preferPreviewBackedRepresentatives
            ? ordinaryIDs.filter(hasManagedPreview(for:))
            : []
        let ordinaryRepresentative: String?
        if preferPreviewBackedRepresentatives {
            ordinaryRepresentative = preferredOrdinaryID.flatMap {
                hasManagedPreview(for: $0) ? $0 : nil
            } ?? previewBackedOrdinaryIDs.first ?? ordinaryIDs.first
        } else {
            ordinaryRepresentative = preferredOrdinaryID ?? ordinaryIDs.first
        }
        var subcategories = [[String: Any]]()
        if let ordinaryRepresentative {
            subcategories.append([
                "id": Self.subcategoryID,
                "localizedNameKey": Self.categoryName,
                "localizedDescriptionKey": Self.categoryName,
                "preferredOrder": subcategories.count,
                "previewImage": paths.thumbnailURL(for: ordinaryRepresentative).absoluteString,
                "representativeAssetID": ordinaryRepresentative
            ])
        }
        if let pair {
            subcategories.append([
                "id": Self.dayNightSubcategoryID,
                "localizedNameKey": Self.dayNightName,
                "localizedDescriptionKey": Self.dayNightName,
                "preferredOrder": subcategories.count,
                "previewImage": paths.thumbnailURL(for: pair.dayAssetID).absoluteString,
                "representativeAssetID": pair.dayAssetID,
                "combineVariants": true
            ])
        }
        return [
            "id": Self.categoryID,
            "localizedNameKey": Self.categoryName,
            "localizedDescriptionKey": Self.categoryName,
            "preferredOrder": 0,
            "previewImage": preview,
            "representativeAssetID": id,
            "subcategories": subcategories
        ]
    }

    private func solarVariant(altitude: Int) -> [String: Any] {
        [
            "solar": [
                "altitude": altitude,
                "azimuth": Self.solarAzimuth
            ]
        ]
    }

    private func customShotID(for id: String) -> String {
        "CUSTOM_\(id.replacing("-", with: "_"))"
    }

    private func rebuildManagedCategory(
        _ categories: [[String: Any]],
        assets: [[String: Any]],
        preferredRepresentativeAssetID: String?,
        pair: DayNightWallpaperPair?,
        preferPreviewBackedRepresentatives: Bool = false
    ) -> [[String: Any]] {
        let managedIDs = assets.compactMap { asset -> String? in
            guard ((asset["categories"] as? [String]) ?? []).contains(Self.categoryID) else { return nil }
            return asset["id"] as? String
        }
        var rebuilt = categories.filter { ($0["id"] as? String) != Self.categoryID }
        let existingRepresentative = preferredRepresentativeAssetID.flatMap {
            managedIDs.contains($0) ? $0 : nil
        }
        let previewBackedIDs = preferPreviewBackedRepresentatives
            ? managedIDs.filter(hasManagedPreview(for:))
            : []
        let representative: String?
        if preferPreviewBackedRepresentatives {
            representative = existingRepresentative.flatMap {
                hasManagedPreview(for: $0) ? $0 : nil
            } ?? previewBackedIDs.first ?? existingRepresentative ?? managedIDs.first
        } else {
            representative = existingRepresentative ?? managedIDs.first
        }
        guard let representative else {
            return rebuilt
        }
        rebuilt.append(makeCategory(
            representativeAssetID: representative,
            managedAssetIDs: managedIDs,
            pair: pair,
            preferPreviewBackedRepresentatives: preferPreviewBackedRepresentatives
        ))
        return rebuilt
    }

    private func hasManagedPreview(for id: String) -> Bool {
        fileManager.fileExists(atPath: paths.thumbnailURL(for: id).path)
    }

    /// Keep playable videos listed even without a preview, so they remain
    /// available for playback and explicit removal after a reimport or rename.
    /// Only prune missing videos known to be inactive and outside pending recovery.
    private func normalizeManagedAssets(
        _ assets: [[String: Any]],
        preserving pair: DayNightWallpaperPair?,
        protectedAssetIDs: Set<String>?,
        retainedMissingAssetIDs: inout Set<String>
    ) throws -> [[String: Any]] {
        let pairAssetIDs = pair?.memberAssetIDs ?? []
        try requireInstalledFiles(for: pairAssetIDs)
        let protectedIdentities = protectedAssetIDs?.aerialIdentities
        let retained = assets.filter { asset in
            guard ((asset["categories"] as? [String]) ?? []).contains(Self.categoryID) else {
                return true
            }
            guard let id = asset["id"] as? String else { return false }
            if pairAssetIDs.contains(id) { return true }
            let hasVideo = fileManager.fileExists(atPath: paths.videoURL(for: id).path)
            if hasVideo && hasManagedPreview(for: id) { return true }
            if !hasVideo, let protectedIdentities, !protectedIdentities.contains(id.aerialIdentity) { return false }
            retainedMissingAssetIDs.insert(id)
            return true
        }

        var managedOrder = 0
        return retained.map { asset in
            guard
                let assetID = asset["id"] as? String,
                ((asset["categories"] as? [String]) ?? []).contains(Self.categoryID)
            else { return asset }

            let assetTitle = (asset["accessibilityLabel"] as? String)
                ?? (asset["localizedNameKey"] as? String)
                ?? assetID
            let assetWidth = (asset["width"] as? Int) ?? 0
            let assetHeight = (asset["height"] as? Int) ?? 0
            defer { managedOrder += 1 }
            return makeAsset(
                id: assetID,
                title: assetTitle,
                preferredOrder: managedOrder,
                width: assetWidth,
                height: assetHeight,
                pair: pair
            )
        }
    }

    private enum ManagedFileValidation {
        case required(except: Set<String> = [])
        case optional
    }

    private func mutateManifest(
        operation: String,
        fileValidation: () -> ManagedFileValidation = { .required() },
        requiringInstalledFilesFor requiredAssetIDs: Set<String> = [],
        protectedAssetIDs: () -> Set<String>? = { [] },
        commitValidation: (() throws -> Void)? = nil,
        requiringCompatibleCatalogue: Bool = false,
        mutation: (inout [String: Any]) throws -> Void
    ) throws {
        let originalData = try Data(contentsOf: paths.manifest)
        let bundledData = try requiringCompatibleCatalogue ? bundledManifestReader() : nil
        if let bundledData {
            guard try AerialCatalogueCompatibility.assess(installed: originalData, bundled: bundledData) == .current else {
                throw CatalogueRepairNeeded.required
            }
        }
        func checkCompatibilitySnapshot(_ expected: Data) throws {
            guard let bundledData else { return }
            guard try Data(contentsOf: paths.manifest) == expected,
                  try bundledManifestReader() == bundledData else {
                throw AerialDropError.manifestChangedDuringOperation
            }
        }
        let originalRoot = try loadRoot(from: originalData)
        try validateBaseManifest(originalRoot)
        // Candidate-only validation misses unsafe IDs whose entries are removed or dropped
        // during normalization. Reject them before any path lookup or catalogue mutation.
        let originalManagedIDs = try managedAssetIDs(in: originalRoot)

        var candidateRoot = originalRoot
        try mutation(&candidateRoot)
        let managedFileValidation = fileValidation()
        try validateCandidate(
            candidateRoot,
            preservingForeignEntriesFrom: originalRoot,
            fileValidation: managedFileValidation
        )
        let removedIDs = try originalManagedIDs.subtracting(managedAssetIDs(in: candidateRoot))
        func verifyRemovalProtection() throws {
            // Protection may have changed since normalization chose which entries to keep.
            guard removedIDs.isEmpty || protectedAssetIDs()?.isDisjointFromAerialIDs(removedIDs) == true else {
                throw AerialDropError.activeWallpaperCannotBeRemoved
            }
        }

        guard JSONSerialization.isValidJSONObject(candidateRoot) else {
            throw AerialDropError.malformedManifest("generated JSON is invalid")
        }
        let candidateData = try JSONSerialization.data(
            withJSONObject: candidateRoot,
            options: [.prettyPrinted, .withoutEscapingSlashes]
        )
        _ = try loadRoot(from: candidateData)

        // Do not overwrite a catalogue changed by Wallper or macOS while import was running.
        let latestData = try Data(contentsOf: paths.manifest)
        guard latestData == originalData else {
            throw AerialDropError.manifestChangedDuringOperation
        }

        try commitValidation?()
        try checkCompatibilitySnapshot(originalData)
        try verifyRemovalProtection()
        try requireInstalledFiles(for: requiredAssetIDs)
        let backup = try backupManifest(data: originalData, operation: operation)
        // Backup creation takes time. Check the write prerequisites again,
        // and remove only our new backup if the operation has become unsafe.
        do {
            try commitValidation?()
            try checkCompatibilitySnapshot(originalData)
            try verifyRemovalProtection()
            try requireInstalledFiles(for: requiredAssetIDs)
            // Always compare last, including ordinary writes without a bundled snapshot.
            guard try Data(contentsOf: paths.manifest) == originalData else {
                throw AerialDropError.manifestChangedDuringOperation
            }
        } catch {
            try fileManager.removeItem(at: backup)
            throw error
        }
        func outcomeAfterWriteFailure() -> AerialDropError {
            guard let current = try? Data(contentsOf: paths.manifest) else {
                return .manifestMutationOutcomeUnknown("Reload the catalogue. The safety backup \(backup.lastPathComponent) was retained.")
            }
            if current == candidateData {
                return .manifestMutationCommitted("Reload the catalogue. The safety backup \(backup.lastPathComponent) was retained.")
            }
            if current != originalData {
                return .manifestMutationSuperseded("Reload the catalogue. The safety backup \(backup.lastPathComponent) was retained.")
            }
            return .manifestMutationOutcomeUnknown("Reload the catalogue. The safety backup \(backup.lastPathComponent) was retained.")
        }
        do {
            if requiringCompatibleCatalogue {
                try importWriter(candidateData, paths.manifest)
            } else {
                try candidateData.write(to: paths.manifest, options: .atomic)
            }
        } catch {
            if requiringCompatibleCatalogue { throw outcomeAfterWriteFailure() }
            throw error
        }
        do {
            try commitValidation?()
            try checkCompatibilitySnapshot(candidateData)
            try verifyRemovalProtection()
        } catch {
            do {
                let latestData = try Data(contentsOf: paths.manifest)
                if latestData == candidateData {
                    if operation != "restore" {
                        throw AerialDropError.manifestMutationCommitted(
                            "Set another wallpaper before trying again. The safety backup \(backup.lastPathComponent) is available for recovery."
                        )
                    }
                    throw AerialDropError.backupRestoreCommitted(
                        "AerialDrop left the restored catalogue in place because undoing the write could overwrite a concurrent macOS catalogue update. The safety backup \(backup.lastPathComponent) was retained. Open Wallpaper Settings to check the active wallpaper; the backup remains available if a later restore passes the foreign-data checks."
                    )
                }
                if operation != "restore" {
                    throw AerialDropError.manifestMutationSuperseded(
                        "Reload the Library and check the current wallpaper before trying again. The safety backup \(backup.lastPathComponent) is available for recovery."
                    )
                }
                throw AerialDropError.backupRestoreSuperseded(
                    "AerialDrop kept the current catalogue untouched and retained the safety backup \(backup.lastPathComponent). Reload the Library to inspect the current entries."
                )
            } catch let outcome as AerialDropError {
                throw outcome
            } catch {
                if operation != "restore" {
                    throw AerialDropError.manifestMutationOutcomeUnknown(
                        "Reload the catalogue and check the current wallpaper before trying again. The safety backup \(backup.lastPathComponent) is available for recovery."
                    )
                }
                throw AerialDropError.backupRestoreOutcomeUnknown(
                    "AerialDrop could not read the catalogue after active-wallpaper verification failed. It did not attempt a rollback that could overwrite a concurrent update. The safety backup \(backup.lastPathComponent) was retained. Reload the catalogue before restoring again."
                )
            }
        }

        do {
            if requiringCompatibleCatalogue { try afterImportCompatibilityCheck?() }
            let writtenData = try Data(contentsOf: paths.manifest)
            guard writtenData == candidateData else {
                throw AerialDropError.manifestChangedDuringOperation
            }
            let writtenRoot = try loadRoot(from: writtenData)
            try validateCandidate(
                writtenRoot,
                preservingForeignEntriesFrom: originalRoot,
                fileValidation: managedFileValidation
            )
            try requireInstalledFiles(for: requiredAssetIDs)
        } catch {
            if requiringCompatibleCatalogue || !requiredAssetIDs.isEmpty { throw outcomeAfterWriteFailure() }
            throw error
        }
    }

    private func loadRoot(from data: Data) throws -> [String: Any] {
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: data, options: [.mutableContainers])
        } catch {
            throw AerialDropError.malformedManifest("invalid JSON: \(error.localizedDescription)")
        }
        guard let root = object as? [String: Any] else {
            throw AerialDropError.malformedManifest("top level is not a JSON object")
        }
        return root
    }

    private func validateBaseManifest(_ root: [String: Any]) throws {
        guard let assets = root["assets"] as? [[String: Any]] else {
            throw AerialDropError.malformedManifest("missing top-level assets array")
        }
        guard root["categories"] is [[String: Any]] else {
            throw AerialDropError.malformedManifest("missing top-level categories array")
        }
        guard root["version"] != nil else {
            throw AerialDropError.malformedManifest("missing top-level version")
        }
        guard let count = integerValue(root["initialAssetCount"]) else {
            throw AerialDropError.malformedManifest("missing or invalid top-level initialAssetCount")
        }
        guard (0...assets.count).contains(count) else {
            throw AerialDropError.malformedManifest(
                "initialAssetCount must be between 0 and the assets array count (\(assets.count))"
            )
        }
    }

    private func validateCandidate(
        _ candidate: [String: Any],
        preservingForeignEntriesFrom original: [String: Any],
        fileValidation: ManagedFileValidation = .required()
    ) throws {
        try validateBaseManifest(candidate)

        guard
            let originalAssets = original["assets"] as? [[String: Any]],
            let originalCategories = original["categories"] as? [[String: Any]],
            let candidateAssets = candidate["assets"] as? [[String: Any]],
            let candidateCategories = candidate["categories"] as? [[String: Any]]
        else {
            throw AerialDropError.malformedManifest("catalogue arrays could not be validated")
        }

        let originalForeignAssets = originalAssets.filter {
            !(($0["categories"] as? [String]) ?? []).contains(Self.categoryID)
        }
        let candidateForeignAssets = candidateAssets.filter {
            !(($0["categories"] as? [String]) ?? []).contains(Self.categoryID)
        }
        try requireSemanticEquality(
            originalForeignAssets,
            candidateForeignAssets,
            description: "non-AerialDrop assets"
        )

        let originalForeignCategories = originalCategories.filter {
            ($0["id"] as? String) != Self.categoryID
        }
        let candidateForeignCategories = candidateCategories.filter {
            ($0["id"] as? String) != Self.categoryID
        }
        try requireSemanticEquality(
            originalForeignCategories,
            candidateForeignCategories,
            description: "non-AerialDrop categories"
        )

        let managedKeys: Set<String> = ["assets", "categories", "initialAssetCount"]
        try requireSemanticEquality(
            original.filter { !managedKeys.contains($0.key) },
            candidate.filter { !managedKeys.contains($0.key) },
            description: "foreign top-level catalogue data"
        )

        let managedAssets = candidateAssets.filter {
            (($0["categories"] as? [String]) ?? []).contains(Self.categoryID)
        }
        try validateManagedIDs(in: candidateAssets)
        try validateDayNightIdentityCollisions(in: candidate)
        if managedAssets.isEmpty {
            guard !candidateCategories.contains(where: { ($0["id"] as? String) == Self.categoryID }) else {
                throw AerialDropError.malformedManifest("AerialDrop category exists without assets")
            }
            return
        }

        for asset in managedAssets {
            try validateManagedAsset(asset, fileValidation: fileValidation)
        }

        guard let category = candidateCategories.first(where: { ($0["id"] as? String) == Self.categoryID }) else {
            throw AerialDropError.malformedManifest("AerialDrop category is missing")
        }
        let pair = try managedDayNightPair(in: candidate)
        try validateManagedCategory(
            category,
            managedAssets: managedAssets,
            pair: pair
        )
    }

    private func validateManagedAsset(_ asset: [String: Any], fileValidation: ManagedFileValidation) throws {
        guard let id = asset["id"] as? String else {
            throw AerialDropError.malformedManifest("AerialDrop asset is missing 'id'")
        }
        try validateManagedID(id)
        let requiredStrings = [
            "id", "shotID", "localizedNameKey", "accessibilityLabel",
            "previewImage", "url-4K-SDR-240FPS"
        ]
        for key in requiredStrings where (asset[key] as? String)?.isEmpty != false {
            throw AerialDropError.malformedManifest("AerialDrop asset is missing '\(key)'")
        }
        guard (asset["previewImage"] as? String) == paths.thumbnailURL(for: id).absoluteString,
              (asset["url-4K-SDR-240FPS"] as? String) == paths.videoURL(for: id).absoluteString
        else {
            throw AerialDropError.malformedManifest("AerialDrop asset paths are invalid")
        }
        if case .required(let exceptions) = fileValidation, !exceptions.contains(id) {
            guard fileManager.fileExists(atPath: paths.thumbnailURL(for: id).path),
                  fileManager.fileExists(atPath: paths.videoURL(for: id).path)
            else {
                throw AerialDropError.malformedManifest("AerialDrop asset paths or installed files are invalid")
            }
        }
        guard (asset["categories"] as? [String])?.contains(Self.categoryID) == true else {
            throw AerialDropError.malformedManifest("AerialDrop asset has the wrong category")
        }
        guard let subcategories = asset["subcategories"] as? [String],
              subcategories.count == 1,
              subcategories[0] == Self.subcategoryID || subcategories[0] == Self.dayNightSubcategoryID else {
            throw AerialDropError.malformedManifest("AerialDrop asset has the wrong subcategory")
        }
        if subcategories[0] == Self.subcategoryID, asset["variant"] != nil {
            throw AerialDropError.malformedManifest("ordinary AerialDrop asset contains unexpected variant metadata")
        }
        guard let points = asset["pointsOfInterest"] as? [String: String], points["0"] != nil else {
            throw AerialDropError.malformedManifest("AerialDrop asset is missing its transition point")
        }
    }

    private func validateManagedCategory(
        _ category: [String: Any],
        managedAssets: [[String: Any]],
        pair: DayNightWallpaperPair?
    ) throws {
        let validAssetIDs = Set(managedAssets.compactMap { $0["id"] as? String })
        guard
            let representative = category["representativeAssetID"] as? String,
            validAssetIDs.contains(representative),
            category["previewImage"] as? String == paths.thumbnailURL(for: representative).absoluteString,
            let subcategories = category["subcategories"] as? [[String: Any]]
        else {
            throw AerialDropError.malformedManifest("AerialDrop category metadata is incomplete")
        }

        let ordinaryIDs = validAssetIDs.subtracting(pair?.memberAssetIDs ?? [])
        let expectedSubcategoryCount = (ordinaryIDs.isEmpty ? 0 : 1) + (pair == nil ? 0 : 1)
        guard subcategories.count == expectedSubcategoryCount else {
            throw AerialDropError.malformedManifest("AerialDrop category has unexpected subcategories")
        }
        for (index, subcategory) in subcategories.enumerated() {
            guard integerValue(subcategory["preferredOrder"]) == index else {
                throw AerialDropError.malformedManifest("AerialDrop subcategory order is invalid")
            }
        }

        let ordinarySubcategories = subcategories.filter { ($0["id"] as? String) == Self.subcategoryID }
        if ordinaryIDs.isEmpty {
            guard ordinarySubcategories.isEmpty else {
                throw AerialDropError.malformedManifest("ordinary AerialDrop subcategory exists without ordinary assets")
            }
        } else {
            guard ordinarySubcategories.count == 1,
                  let ordinary = ordinarySubcategories.first,
                  let ordinaryRepresentative = ordinary["representativeAssetID"] as? String,
                  ordinaryIDs.contains(ordinaryRepresentative),
                  ordinary["previewImage"] as? String == paths.thumbnailURL(for: ordinaryRepresentative).absoluteString,
                  integerValue(ordinary["preferredOrder"]) != nil else {
                throw AerialDropError.malformedManifest("ordinary AerialDrop subcategory metadata is incomplete")
            }
        }

        let groupSubcategories = subcategories.filter { ($0["id"] as? String) == Self.dayNightSubcategoryID }
        guard groupSubcategories.count == (pair == nil ? 0 : 1) else {
            throw AerialDropError.malformedManifest("AerialDrop Day & Night subcategory is duplicated or missing")
        }
    }

    private enum SolarRole {
        case day
        case night
    }

    private func managedDayNightPair(in root: [String: Any]) throws -> DayNightWallpaperPair? {
        guard let assets = root["assets"] as? [[String: Any]],
              let categories = root["categories"] as? [[String: Any]] else {
            throw AerialDropError.malformedManifest("catalogue arrays could not be read for Day & Night")
        }
        try validateDayNightIdentityCollisions(in: root)

        let managedAssets = assets.filter {
            (($0["categories"] as? [String]) ?? []).contains(Self.categoryID)
        }
        let managedCategories = categories.filter { ($0["id"] as? String) == Self.categoryID }
        guard managedCategories.count <= 1 else {
            throw AerialDropError.malformedManifest("AerialDrop category is duplicated")
        }

        let ownedSubcategories = (managedCategories.first?["subcategories"] as? [[String: Any]]) ?? []
        let groups = ownedSubcategories.filter { ($0["id"] as? String) == Self.dayNightSubcategoryID }
        let groupMembers = managedAssets.filter {
            (($0["subcategories"] as? [String]) ?? []).contains(Self.dayNightSubcategoryID)
        }

        guard !groups.isEmpty else {
            guard groupMembers.isEmpty,
                  managedAssets.allSatisfy({ $0["variant"] == nil }) else {
                throw AerialDropError.malformedManifest("AerialDrop Day & Night metadata is partial")
            }
            return nil
        }
        guard groups.count == 1, let group = groups.first else {
            throw AerialDropError.malformedManifest("AerialDrop Day & Night subcategory is duplicated")
        }
        guard groupMembers.count == 2 else {
            throw AerialDropError.malformedManifest("AerialDrop Day & Night must contain exactly two assets")
        }

        let expectedGroupKeys: Set<String> = [
            "id", "localizedNameKey", "localizedDescriptionKey", "preferredOrder",
            "previewImage", "representativeAssetID", "combineVariants"
        ]
        guard Set(group.keys) == expectedGroupKeys,
              group["localizedNameKey"] as? String == Self.dayNightName,
              group["localizedDescriptionKey"] as? String == Self.dayNightName,
              booleanValue(group["combineVariants"]) == true,
              integerValue(group["preferredOrder"]) != nil else {
            throw AerialDropError.malformedManifest("AerialDrop Day & Night subcategory metadata is invalid")
        }

        var dayID: String?
        var nightID: String?
        for asset in groupMembers {
            guard let id = asset["id"] as? String,
                  asset["subcategories"] as? [String] == [Self.dayNightSubcategoryID] else {
                throw AerialDropError.malformedManifest("AerialDrop Day & Night member has invalid subcategories")
            }
            switch try solarRole(in: asset) {
            case .day:
                guard dayID == nil else {
                    throw AerialDropError.malformedManifest("AerialDrop Day & Night has duplicate Day members")
                }
                dayID = id
            case .night:
                guard nightID == nil else {
                    throw AerialDropError.malformedManifest("AerialDrop Day & Night has duplicate Night members")
                }
                nightID = id
            }
        }

        guard let dayID, let nightID, dayID != nightID else {
            throw AerialDropError.malformedManifest("AerialDrop Day & Night roles are incomplete")
        }
        guard group["representativeAssetID"] as? String == dayID,
              group["previewImage"] as? String == paths.thumbnailURL(for: dayID).absoluteString else {
            throw AerialDropError.malformedManifest("AerialDrop Day & Night representative must be the Day asset")
        }

        let pair = DayNightWallpaperPair(dayAssetID: dayID, nightAssetID: nightID)
        try requireUniqueAssetIDs(pair.memberAssetIDs, in: assets)
        for asset in managedAssets where !pair.memberAssetIDs.contains(asset["id"] as? String ?? "") {
            guard asset["variant"] == nil,
                  asset["subcategories"] as? [String] == [Self.subcategoryID] else {
                throw AerialDropError.malformedManifest("unpaired AerialDrop asset contains Day & Night metadata")
            }
        }
        return pair
    }

    private func solarRole(in asset: [String: Any]) throws -> SolarRole {
        guard let variant = asset["variant"] as? [String: Any],
              Set(variant.keys) == ["solar"],
              let solar = variant["solar"] as? [String: Any],
              Set(solar.keys) == ["altitude", "azimuth"],
              let altitude = integerValue(solar["altitude"]),
              let azimuth = integerValue(solar["azimuth"]),
              azimuth == Self.solarAzimuth else {
            throw AerialDropError.malformedManifest("AerialDrop Day & Night member has invalid solar metadata")
        }
        switch altitude {
        case Self.daySolarAltitude:
            return .day
        case Self.nightSolarAltitude:
            return .night
        default:
            throw AerialDropError.malformedManifest("AerialDrop Day & Night member has an unsupported solar altitude")
        }
    }

    private func validateDayNightIdentityCollisions(in root: [String: Any]) throws {
        guard let assets = root["assets"] as? [[String: Any]],
              let categories = root["categories"] as? [[String: Any]] else { return }
        for asset in assets {
            let isManaged = ((asset["categories"] as? [String]) ?? []).contains(Self.categoryID)
            if (asset["id"] as? String)?.aerialIdentity == Self.dayNightSubcategoryID
                || (!isManaged && ((asset["subcategories"] as? [String]) ?? []).contains { $0.aerialIdentity == Self.dayNightSubcategoryID }) {
                throw AerialDropError.malformedManifest("AerialDrop Day & Night identity collides with a foreign asset")
            }
        }
        for category in categories where (category["id"] as? String) != Self.categoryID {
            let subcategories = (category["subcategories"] as? [[String: Any]]) ?? []
            if (category["id"] as? String)?.aerialIdentity == Self.dayNightSubcategoryID
                || subcategories.contains(where: { ($0["id"] as? String)?.aerialIdentity == Self.dayNightSubcategoryID }) {
                throw AerialDropError.malformedManifest("AerialDrop Day & Night identity collides with a foreign category")
            }
        }
    }

    private func integerValue(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return Int(exactly: number.doubleValue)
    }

    private func booleanValue(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    // Native selection identifies assets by UUID alone, without a category.
    private func requireUniqueAssetIDs(_ ids: Set<String>, in assets: [[String: Any]]) throws {
        let required = ids.aerialIdentities
        var seen = Set<String>()
        for asset in assets {
            guard let key = (asset["id"] as? String)?.aerialIdentity, required.contains(key) else { continue }
            guard seen.insert(key).inserted else {
                throw AerialDropError.malformedManifest("Selected asset IDs must be unique across the catalogue")
            }
        }
        guard seen == required else { throw AerialDropError.wallpaperNotFound }
    }

    private func validateManagedIDs(in assets: [[String: Any]]) throws {
        var seen = Set<String>()
        for asset in assets where ((asset["categories"] as? [String]) ?? []).contains(Self.categoryID) {
            guard let id = asset["id"] as? String else {
                throw AerialDropError.malformedManifest("AerialDrop asset is missing 'id'")
            }
            try validateManagedID(id)
            guard seen.insert(id.aerialIdentity).inserted else {
                throw AerialDropError.malformedManifest("AerialDrop asset ID '\(id)' is duplicated")
            }
        }
    }

    private func managedAssetIDs(in root: [String: Any]) throws -> Set<String> {
        guard let assets = root["assets"] as? [[String: Any]] else {
            throw AerialDropError.malformedManifest("missing top-level assets array")
        }
        try validateManagedIDs(in: assets)
        return Set(assets.compactMap { asset in
            guard ((asset["categories"] as? [String]) ?? []).contains(Self.categoryID) else { return nil }
            return asset["id"] as? String
        })
    }

    /// Managed IDs become filename components. Safe legacy IDs need not be UUIDs.
    private func validateManagedID(_ id: String) throws {
        guard !id.isEmpty, id != ".", id != "..",
              !id.contains("/"), !id.contains("\\"), !id.contains("\0") else {
            throw AerialDropError.malformedManifest("AerialDrop asset ID is not a safe filename component")
        }
    }

    private func requireSemanticEquality(_ lhs: Any, _ rhs: Any, description: String) throws {
        guard JSONSerialization.isValidJSONObject(["value": lhs]),
              JSONSerialization.isValidJSONObject(["value": rhs]) else {
            throw AerialDropError.malformedManifest("could not compare \(description)")
        }
        let left = try JSONSerialization.data(withJSONObject: ["value": lhs], options: [.sortedKeys])
        let right = try JSONSerialization.data(withJSONObject: ["value": rhs], options: [.sortedKeys])
        guard left == right else {
            throw AerialDropError.foreignManifestDataChanged(description)
        }
    }

    @discardableResult
    private func backupManifest(data: Data, operation: String) throws -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss-SSS"
        let timestamp = formatter.string(from: Date())
        var backup = paths.backups.appendingPathComponent("entries-\(timestamp)-\(operation).json")
        var suffix = 1
        while fileManager.fileExists(atPath: backup.path) {
            backup = paths.backups.appendingPathComponent("entries-\(timestamp)-\(operation)-\(suffix).json")
            suffix += 1
        }
        try data.write(to: backup, options: .atomic)
        return backup
    }
}
