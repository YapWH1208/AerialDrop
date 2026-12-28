import AppKit
import AVFoundation
import Foundation
import Observation
import UniformTypeIdentifiers

enum CatalogueCompatibilityStatus: Equatable {
    case current
    case repairAvailable
    case unavailable(String)

    var issueMessage: String? {
        switch self {
        case .current: nil
        case .repairAvailable: CatalogueRepairNeeded.required.localizedDescription
        case .unavailable(let message): message
        }
    }
}

@MainActor
@Observable
final class AppModel {
    var selectedVideo: URL?
    var title = ""
    var wallpapers: [ManagedWallpaper] = []
    // Identical catalogue rows can point at files that were removed or restored
    // externally. Invalidate visible media checks without statting the entire Library.
    private var mediaRevision = 0
    var catalogueState: CatalogueState = .loading
    var catalogueRefreshState: CatalogueRefreshState = .idle
    private(set) var catalogueCompatibilityStatus: CatalogueCompatibilityStatus?
    var stage: ImportStage = .idle
    var isWorking = false
    var activeAlert: AppAlert?
    var showingFileImporter = false
    var importProgress: Double = 0
    var importOutcome: ImportOutcome?
    var isSelectedVideoValid = false
    var cropOffset: Double = 0.5
    var conversionQuality: ConversionOptions.Quality = .standard
    var outputHeightCap: Int? = nil
    var sourceResolution: CGSize?
    var sourceDuration: Double?
    private(set) var isPreparingSelectedVideo = false
    private(set) var sourcePreparationError: String?
    var activeAerialAssetIDs: Set<String> = []
    /// True when the wallpaper selection store could not be read, so Active
    /// badges may be out of date. Destructive actions require an explicit
    /// acknowledgement while this is true.
    var isSelectionStatusUnknown = false
    var activationFailure: ManagedWallpaper?
    var activationFailureMessage: String?
    private(set) var dayNightDraft = DayNightWallpaperDraft()
    private(set) var registeredDayNightPair: DayNightWallpaperPair?
    private(set) var dayNightUnavailableReason: String? = "Checking Day/Night support…"
    private(set) var isDayNightRecoveryPending = false
    private var dayNightPreferenceError: String?
    private var aerialSelectionInspection: AerialSelectionInspection?
    private var rawAerialAssetIDs: Set<String> = []
    /// Human-readable label of the Library operation currently in progress
    /// (activation, removal, remove-all, restore), shown as busy feedback.
    /// Nil while idle or during an import, which has its own progress UI.
    private(set) var operationLabel: String?
    private(set) var bulkRemovalRecovery: BulkRemovalRecovery?
    /// ID of the most recently completed import; the Library selects and
    /// scrolls to this wallpaper when it appears. Cleared once applied.
    var pendingLibraryHighlightID: String?

    private var selectionVersion = 0
    private var importTask: Task<Void, Never>?
    private var importGeneration = 0
    /// Even a verified write can be superseded during the system refresh.
    /// Keep the draft and activation result until the Library confirms the entry.
    private struct PendingImport {
        let id: String
        let result: ImportActivationResult
        var activationError: Error?
    }
    private var pendingImport: PendingImport?
    private var encodeStartedAt: Date?

    private let paths: WallpaperPaths
    private let manifestStore: ManifestStore
    private let catalogueCompatibilityOverride: (() throws -> Void)?
    private let videoProcessor: any VideoProcessing
    private let systemService: any WallpaperServicing
    private let automaticActivationEnabled: () -> Bool
    private let preferencesDefaults: UserDefaults
    private let availableCapacityProvider: (URL) -> Int64?

    init(
        paths: WallpaperPaths = WallpaperPaths(),
        manifestStore: ManifestStore? = nil,
        catalogueCompatibilityOverride: (() throws -> Void)? = nil,
        systemService: (any WallpaperServicing)? = nil,
        videoProcessor: any VideoProcessing = VideoProcessor(),
        automaticallyReload: Bool = true,
        automaticActivationEnabled: @escaping () -> Bool = {
            AppPreferences.isSetWallpaperAfterImportEnabled()
        },
        preferencesDefaults: UserDefaults = .standard,
        availableCapacityProvider: @escaping (URL) -> Int64? = { url in
            let values = try? url.resourceValues(forKeys: [
                .volumeAvailableCapacityForImportantUsageKey,
                .volumeAvailableCapacityKey
            ])
            if let important = values?.volumeAvailableCapacityForImportantUsage {
                return important
            }
            if let available = values?.volumeAvailableCapacity {
                return Int64(available)
            }
            return nil
        }
    ) {
        self.paths = paths
        let store = manifestStore ?? ManifestStore(paths: paths)
        self.manifestStore = store
        self.catalogueCompatibilityOverride = catalogueCompatibilityOverride
        self.systemService = systemService ?? SystemWallpaperService(
            selectionStore: WallpaperSelectionStore(paths: paths), manifestStore: store
        )
        self.videoProcessor = videoProcessor
        self.automaticActivationEnabled = automaticActivationEnabled
        self.preferencesDefaults = preferencesDefaults
        self.availableCapacityProvider = availableCapacityProvider
        do {
            dayNightDraft = try AppPreferences.dayNightDraft(defaults: preferencesDefaults)
        } catch {
            dayNightPreferenceError = error.localizedDescription
        }
        if automaticallyReload {
            Task { await reload() }
        }
    }

    var dayWallpaperID: String? {
        get { dayNightDraft.dayAssetID }
        set { saveDayNightDraft(.init(dayAssetID: newValue, nightAssetID: dayNightDraft.nightAssetID)) }
    }

    var nightWallpaperID: String? {
        get { dayNightDraft.nightAssetID }
        set { saveDayNightDraft(.init(dayAssetID: dayNightDraft.dayAssetID, nightAssetID: newValue)) }
    }

    /// Editing only saves a draft; native support is checked when applying it.
    var canEditDayNightChoices: Bool { !isWorking }

    private func saveDayNightDraft(_ draft: DayNightWallpaperDraft) {
        guard canEditDayNightChoices else { return }
        do {
            try AppPreferences.setDayNightDraft(draft, defaults: preferencesDefaults)
            dayNightDraft = draft
            dayNightPreferenceError = nil
        } catch {
            activeAlert = AppAlert(title: "Couldn’t Save Day/Night Choices", message: error.localizedDescription)
        }
    }

    var dayNightApplyBlockerMessage: String? {
        if let dayNightUnavailableReason { return dayNightUnavailableReason }
        if let dayNightPreferenceError { return dayNightPreferenceError }
        guard let day = dayNightDraft.dayAssetID, let night = dayNightDraft.nightAssetID else {
            return "Choose a wallpaper for Day and Night. Import two different videos if needed."
        }
        guard day != night else { return "Choose different wallpapers for Day and Night." }
        for (role, id) in [("Day", day), ("Night", night)] {
            if let issue = dayNightMediaIssue(for: id, role: role) { return issue }
        }
        return nil
    }

    /// Keeps missing-media recovery visible in the compact Library summary,
    /// including when a previously registered pair no longer matches the draft.
    var dayNightMediaRecoveryMessages: [String] {
        var messages: [String] = []
        if let pair = registeredDayNightPair {
            for (role, id) in [("Day", pair.dayAssetID), ("Night", pair.nightAssetID)] {
                if let issue = dayNightMediaIssue(for: id, role: role) {
                    messages.append("Current pair: \(issue)")
                }
            }
        }

        let draftMatchesRegisteredPair = registeredDayNightPair.map {
            $0.dayAssetID == dayNightDraft.dayAssetID && $0.nightAssetID == dayNightDraft.nightAssetID
        } ?? false
        if !draftMatchesRegisteredPair {
            for (role, id) in [("Day", dayNightDraft.dayAssetID), ("Night", dayNightDraft.nightAssetID)] {
                guard let id, let issue = dayNightMediaIssue(for: id, role: role) else { continue }
                messages.append("Saved choices: \(issue)")
            }
        }
        return messages
    }

    private func dayNightMediaIssue(for id: String, role: String) -> String? {
        _ = mediaRevision
        guard let wallpaper = wallpapers.first(where: { $0.id == id }) else {
            return "The saved \(role) wallpaper is missing. Choose another wallpaper."
        }
        guard wallpaper.videoExists, wallpaper.thumbnailExists else {
            return "The \(role) video or preview is missing. Reimport it or choose another wallpaper."
        }
        return nil
    }

    var canApplyDayNightWallpaper: Bool {
        catalogueState == .ready && !isWorking && dayNightApplyBlockerMessage == nil
    }

    var dayNightStatusMessage: String {
        if isDayNightRecoveryPending {
            return "A wallpaper change still needs verification. Previous videos are protected; apply Day/Night or another wallpaper in AerialDrop to retry."
        }
        if let dayNightUnavailableReason { return dayNightUnavailableReason }
        if isSelectionStatusUnknown { return "The current wallpaper selection could not be checked." }
        if let pair = registeredDayNightPair {
            if aerialSelectionInspection?.matches(.automatic(groupID: ManifestStore.dayNightSubcategoryID)) == true {
                let sameDraft = pair.dayAssetID == dayNightDraft.dayAssetID && pair.nightAssetID == dayNightDraft.nightAssetID
                return sameDraft
                    ? "Automatic is selected on all Spaces and displays."
                    : "Automatic is selected. Apply your saved choices to change the current pair."
            }
            if let message = dayNightPairMemberSelectionMessage(for: pair) {
                return message
            }
            if activeAerialAssetIDs.containsAerialID(ManifestStore.dayNightSubcategoryID) {
                return "Day/Night is selected on some targets. Apply again to select Automatic everywhere."
            }
        }
        switch (dayNightDraft.dayAssetID, dayNightDraft.nightAssetID) {
        case (nil, nil):
            if wallpapers.count < 2 { return "Import two different videos to set up Day and Night." }
            return "Choose wallpapers for Day and Night to get started."
        case (.some, nil):
            return "Day choice saved. Choose a Night wallpaper."
        case (nil, .some):
            return "Night choice saved. Choose a Day wallpaper."
        case (.some, .some):
            return "Choices are saved. Apply Day/Night to change the wallpaper."
        }
    }

    private func dayNightPairMemberSelectionMessage(for pair: DayNightWallpaperPair) -> String? {
        guard let inspection = aerialSelectionInspection, !inspection.targets.isEmpty else { return nil }
        let selectedMemberIDs = inspection.targets.compactMap { target -> String? in
            guard let selection = target.recognizedSelection else { return nil }
            switch selection {
            case .single(let assetID), .fixedVariant(let assetID):
                return pair.memberID(matching: assetID)
            case .automatic:
                return nil
            }
        }

        if selectedMemberIDs.count == inspection.targets.count {
            if Set(selectedMemberIDs).count == 1, let selectedID = selectedMemberIDs.first {
                let role = selectedID == pair.dayAssetID ? "Day" : "Night"
                return "\(role) is selected on all Spaces and displays. Automatic switching is off."
            }
            return "Day/Night selections vary across Spaces and displays. Automatic switching is off."
        }
        guard !selectedMemberIDs.isEmpty else { return nil }
        return "Day/Night is selected on some targets. Apply again to select Automatic everywhere."
    }

    /// A stable token for setup or selection recovery that should surface in
    /// the compact Library section. A nil token means the summary is healthy
    /// or Day/Night support is unavailable without pending recovery.
    var dayNightSectionAttentionToken: String? {
        if isDayNightRecoveryPending {
            let protectedIDs = (try? AppPreferences.pendingDayNightAssetIDs(defaults: preferencesDefaults))?.sorted()
                ?? ["unreadable"]
            return "recovery:\(protectedIDs.joined(separator: ":"))"
        }
        if isSelectionStatusUnknown, let pair = registeredDayNightPair {
            return "selection:\(pair.dayAssetID):\(pair.nightAssetID)"
        }
        guard dayNightUnavailableReason == nil else { return nil }
        if let pair = registeredDayNightPair {
            guard pair.dayAssetID == dayNightDraft.dayAssetID,
                  pair.nightAssetID == dayNightDraft.nightAssetID else {
                return "draft:\(pair.dayAssetID):\(pair.nightAssetID):\(dayNightDraft.dayAssetID ?? "-"):\(dayNightDraft.nightAssetID ?? "-")"
            }
            if dayNightSelectionNeedsAttention(for: pair) {
                return "selection:\(pair.dayAssetID):\(pair.nightAssetID)"
            }
            if let blocker = dayNightApplyBlockerMessage {
                return "blocked:\(pair.dayAssetID):\(pair.nightAssetID):\(blocker)"
            }
            return nil
        }
        if dayNightDraft == DayNightWallpaperDraft(), dayNightPreferenceError == nil,
           wallpapers.count < 2 { return nil }
        return "setup:\(dayNightDraft.dayAssetID ?? "-"):\(dayNightDraft.nightAssetID ?? "-")"
    }

    private func dayNightSelectionNeedsAttention(for pair: DayNightWallpaperPair) -> Bool {
        let relatedIDs = pair.memberAssetIDs.union([ManifestStore.dayNightSubcategoryID])
        guard !activeAerialAssetIDs.isDisjointFromAerialIDs(relatedIDs) else { return false }
        guard let inspection = aerialSelectionInspection, !inspection.targets.isEmpty else { return true }

        if inspection.matches(.automatic(groupID: ManifestStore.dayNightSubcategoryID))
            || inspection.matches(.fixedVariant(assetID: pair.dayAssetID))
            || inspection.matches(.fixedVariant(assetID: pair.nightAssetID)) {
            return false
        }

        let selectedMemberIDs = inspection.targets.compactMap { target -> String? in
            guard let selection = target.recognizedSelection else { return nil }
            switch selection {
            case .single(let assetID), .fixedVariant(let assetID):
                return pair.memberID(matching: assetID)
            case .automatic:
                return nil
            }
        }
        let allTargetsSelectOneMember = selectedMemberIDs.count == inspection.targets.count
            && Set(selectedMemberIDs).count == 1
        return !allTargetsSelectOneMember
    }

    func applyDayNightWallpaper() {
        guard !isWorking else { return }
        Task { await activateDayNightWallpaper() }
    }

    func activateDayNightWallpaper() async {
        await activateDayNightWallpaper(expectedDraft: dayNightDraft)
    }

    private func activateDayNightWallpaper(expectedDraft: DayNightWallpaperDraft) async {
        guard !isWorking else { return }
        guard dayNightDraft == expectedDraft else {
            activeAlert = AppAlert(
                title: "Day/Night Choices Changed",
                message: "Your Day/Night choices changed after this recovery action was created. Review the current choices, then apply them again."
            )
            return
        }
        isWorking = true
        operationLabel = "Applying Day/Night wallpaper…"
        defer { isWorking = false; operationLabel = nil }
        do {
            try ensureCatalogueCompatibility(repair: true)
            try systemService.validateDayNightSupport()
            dayNightUnavailableReason = nil
            if let blocker = dayNightApplyBlockerMessage { throw AerialDropError.dayNightUnavailable(blocker) }
            guard let day = expectedDraft.dayAssetID, let night = expectedDraft.nightAssetID else {
                throw AerialDropError.wallpaperNotFound
            }
            let pair = DayNightWallpaperPair(dayAssetID: day, nightAssetID: night)
            // Persist before either native store changes. The callback adds any
            // previous mapping discovered by the actual manifest mutation.
            try AppPreferences.protectDayNightAssetIDs(pair.memberAssetIDs, defaults: preferencesDefaults)
            isDayNightRecoveryPending = true
            try manifestStore.configureDayNightPair(pair, protectingPreviousPairMembers: { ids in
                try AppPreferences.protectDayNightAssetIDs(ids, defaults: self.preferencesDefaults)
            })
            let expectedProtection = try AppPreferences.pendingDayNightAssetIDs(defaults: preferencesDefaults)
            try await systemService.activateAerial(.automatic(groupID: ManifestStore.dayNightSubcategoryID), verifyingPair: pair)
            try ensureCatalogueCompatibility(repair: false, requireCurrent: true)
            try AppPreferences.clearPendingDayNightAssetIDs(expectingAssetIDs: expectedProtection, defaults: preferencesDefaults)
            dismissActivationFailure()
            await reload()
        } catch {
            await reload()
            activeAlert = AppAlert(
                title: "Couldn’t Apply Day/Night Wallpaper",
                message: error.localizedDescription,
                actions: [.retryDayNight(expectedDraft), .openWallpaperSettings]
            )
        }
    }

    private func refreshDayNightState() {
        do {
            dayNightDraft = try AppPreferences.dayNightDraft(defaults: preferencesDefaults)
            dayNightPreferenceError = nil
        } catch { dayNightPreferenceError = "Saved Day/Night choices could not be read. Choose Day and Night again." }
        do {
            isDayNightRecoveryPending = try !AppPreferences.pendingDayNightAssetIDs(defaults: preferencesDefaults).isEmpty
        } catch { isDayNightRecoveryPending = true }
        do {
            registeredDayNightPair = try manifestStore.dayNightPair()
            try systemService.validateDayNightSupport()
            dayNightUnavailableReason = nil
        } catch { dayNightUnavailableReason = error.localizedDescription }
    }

    /// Form-level import prerequisites, shared by `canImport` and
    /// `importBlockerMessage` so the gating and its inline explanation
    /// cannot drift apart.
    private enum ImportReadiness {
        case ready
        case missingVideo
        case validating
        case preparationFailed
        case missingTitle
    }

    private var importReadiness: ImportReadiness {
        if selectedVideo == nil { return .missingVideo }
        if sourcePreparationError != nil { return .preparationFailed }
        if isPreparingSelectedVideo || !isSelectedVideoValid { return .validating }
        if title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return .missingTitle }
        return .ready
    }

    var canImport: Bool {
        catalogueState == .ready && !isWorking && pendingImport == nil && importReadiness == .ready
    }

    /// The current reason Import cannot run, for inline display next to the
    /// form instead of hover-only toolbar help. Nil exactly when importing
    /// may proceed, or while another surface (catalogue gate, progress UI)
    /// already explains the wait.
    var importBlockerMessage: String? {
        guard catalogueState == .ready, !isWorking else { return nil }
        switch importReadiness {
        case .ready: return nil
        case .missingVideo: return "Choose a video to configure."
        case .validating: return "Preparing the selected video…"
        case .preparationFailed: return sourcePreparationError
        case .missingTitle: return "Enter a wallpaper name to enable Import."
        }
    }

    var hasActiveManagedWallpaper: Bool {
        wallpapers.contains { activeAerialAssetIDs.containsAerialID($0.id) }
    }

    /// Presentation-only selection details. Safety checks continue to use the
    /// expanded active IDs and `isWallpaperAlreadySelected(_:)` independently.
    func wallpaperPresentationState(for wallpaper: ManagedWallpaper) -> WallpaperPresentationState {
        let pendingAssetIDs = try? AppPreferences.pendingDayNightAssetIDs(defaults: preferencesDefaults)
        return .resolve(
            wallpaperID: wallpaper.id,
            pair: registeredDayNightPair,
            rawSelectionAssetIDs: rawAerialAssetIDs,
            inspection: aerialSelectionInspection,
            selectionStatusUnknown: isSelectionStatusUnknown,
            pendingAssetIDs: pendingAssetIDs,
            recoveryPending: isDayNightRecoveryPending || !(pendingAssetIDs?.isEmpty ?? false)
        )
    }

    func wallpaperActionAvailability(for wallpaper: ManagedWallpaper) -> WallpaperActionAvailability {
        _ = mediaRevision
        return WallpaperActionAvailability(
            wallpaper: wallpaper,
            isActive: activeAerialAssetIDs.containsAerialID(wallpaper.id),
            isAlreadySelected: isWallpaperAlreadySelected(wallpaper),
            isSelectionStatusUnknown: isSelectionStatusUnknown,
            isWorking: isWorking
        )
    }

    /// Pair membership protects both videos from removal, while setting a
    /// member requests its fixed variant rather than Automatic playback.
    func isWallpaperAlreadySelected(_ wallpaper: ManagedWallpaper) -> Bool {
        // An interrupted transition must remain retryable even when an ordinary
        // wallpaper already matches the current selection.
        guard !isDayNightRecoveryPending,
              let pending = try? AppPreferences.pendingDayNightAssetIDs(defaults: preferencesDefaults),
              pending.isEmpty else { return false }
        guard registeredDayNightPair?.memberAssetIDs.contains(wallpaper.id) == true else {
            // An ID can be protected on one Space without being selected everywhere.
            if !isSelectionStatusUnknown, let inspection = aerialSelectionInspection, !inspection.targets.isEmpty {
                return inspection.matches(.single(assetID: wallpaper.id))
            }
            return activeAerialAssetIDs.containsAerialID(wallpaper.id)
        }
        guard !isSelectionStatusUnknown else { return false }
        return aerialSelectionInspection?.matches(.fixedVariant(assetID: wallpaper.id)) == true
    }

    var isImportCancellable: Bool {
        isWorking && stage.allowsCancellation
    }

    /// Maps the real encode fraction into the progress band occupied by the
    /// video-processing stage; other stages use their fixed milestones. The
    /// encode band starts at the preparing-folders milestone (0.3) and ends
    /// below the thumbnail milestone (0.7), so the bar never moves backward
    /// across stage transitions.
    var displayProgress: Double {
        if stage == .processingVideo {
            return 0.3 + min(importProgress, 0.95) * 0.4
        }
        return stage.progress
    }

    /// The encode ETA extrapolates from the throttled 1% progress steps, so a
    /// stalled encoder would otherwise present an absurd, ever-growing
    /// countdown. No credible encode of an 80-second segment exceeds this.
    static let maxEncodeETA: TimeInterval = 1800

    /// Estimated seconds remaining in the encode stage, derived from the
    /// progress rate observed since encoding started. Nil outside the encode
    /// stage or while the estimate is not yet meaningful.
    var encodeETA: TimeInterval? {
        guard stage == .processingVideo,
              let start = encodeStartedAt,
              importProgress > 0.05 else { return nil }
        let elapsed = Date().timeIntervalSince(start)
        guard elapsed > 3 else { return nil }
        let fraction = min(max(importProgress, 0.01), 0.95)
        let eta = elapsed * (1 - fraction) / fraction
        return min(eta, Self.maxEncodeETA)
    }

    func chooseVideo(_ url: URL) {
        guard !isWorking, pendingImport == nil else { return }
        selectionVersion += 1
        let version = selectionVersion
        // Always follow the chosen file: a name left over from a previously
        // selected source is confusing when the source is replaced.
        title = url.deletingPathExtension().lastPathComponent
        selectedVideo = url
        importOutcome = nil
        cropOffset = 0.5
        // Seed from the most recent import so repeated importers keep their
        // quality/resolution choices; crop stays per-video (content-specific).
        conversionQuality = AppPreferences.lastConversionQuality(defaults: preferencesDefaults) ?? .standard
        outputHeightCap = AppPreferences.lastOutputHeightCap(defaults: preferencesDefaults)
        sourceResolution = nil
        sourceDuration = nil
        isSelectedVideoValid = false
        sourcePreparationError = nil
        isPreparingSelectedVideo = true
        prepareSelectedVideo(url, version: version)
    }

    func retrySelectedVideoPreparation() {
        guard !isWorking, let selectedVideo else { return }
        selectionVersion += 1
        let version = selectionVersion
        sourceResolution = nil
        sourceDuration = nil
        isSelectedVideoValid = false
        sourcePreparationError = nil
        isPreparingSelectedVideo = true
        prepareSelectedVideo(selectedVideo, version: version)
    }

    private func prepareSelectedVideo(_ url: URL, version: Int) {
        Task {
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }

            do {
                try await videoProcessor.validate(source: url)
            } catch {
                guard version == selectionVersion else { return }
                isPreparingSelectedVideo = false
                sourcePreparationError = error.localizedDescription
                isSelectedVideoValid = false
                return
            }

            guard version == selectionVersion else { return }
            // Prefer the duration the encoder can actually use (skipping
            // leading unrenderable samples) so the Loop row states the same
            // trim-versus-repeat decision the encode will make.
            let effective = await videoProcessor.effectiveSourceDuration(for: url)
            guard version == selectionVersion else { return }
            let fallback: Double?
            if effective == nil {
                fallback = try? await AVURLAsset(url: url).load(.duration).seconds
                guard version == selectionVersion else { return }
            } else {
                fallback = nil
            }
            let seconds = effective ?? fallback
            guard let seconds, seconds.isFinite, seconds > 0 else {
                failSelectedVideoPreparation(
                    "AerialDrop couldn’t read this video’s duration. Try again or replace the video.",
                    version: version
                )
                return
            }

            let displaySize: CGSize
            do {
                displaySize = try await videoProcessor.sourceDisplaySize(for: url)
            } catch {
                guard version == selectionVersion else { return }
                failSelectedVideoPreparation(error.localizedDescription, version: version)
                return
            }
            guard version == selectionVersion else { return }
            guard displaySize.width.isFinite, displaySize.height.isFinite,
                  displaySize.width > 0, displaySize.height > 0 else {
                failSelectedVideoPreparation(
                    "AerialDrop couldn’t read this video’s dimensions. Try again or replace the video.",
                    version: version
                )
                return
            }

            sourceDuration = seconds
            sourceResolution = displaySize
            // A remembered cap that this source would not downscale shows no
            // picker selection; fall back to Original for it.
            outputHeightCap = applicableHeightCap(outputHeightCap, sourceSize: displaySize)
            sourcePreparationError = nil
            isPreparingSelectedVideo = false
            isSelectedVideoValid = true
        }
    }

    private func failSelectedVideoPreparation(_ message: String, version: Int) {
        guard version == selectionVersion else { return }
        isPreparingSelectedVideo = false
        isSelectedVideoValid = false
        sourcePreparationError = message
    }

    func cancelImport() {
        guard isImportCancellable else { return }
        importTask?.cancel()
    }

    var importQuitChoice: ImportQuitChoice? {
        guard isWorking, stage != .idle, stage != .finished else { return nil }
        return isImportCancellable ? .cancelImport : .finishInstallation
    }

    /// The import can cross the commit boundary while the alert is visible.
    /// cancelImport checks the live stage again. Wait for cleanup or verification
    /// to finish before replying to AppKit in either case.
    func prepareToQuit(_ choice: ImportQuitChoice, resume: @escaping @MainActor () -> Void) -> Bool {
        guard let importTask else { return false }
        if choice == .cancelImport { cancelImport() }
        Task {
            await importTask.value
            resume()
        }
        return true
    }

    func importSelectedVideo(automaticallyActivate: Bool? = nil) {
        guard !isWorking, catalogueState == .ready, pendingImport == nil,
              !isPreparingSelectedVideo, sourcePreparationError == nil,
              isSelectedVideoValid, let source = selectedVideo else { return }
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty else {
            activeAlert = AppAlert(
                title: "Couldn’t Import the Video",
                message: AerialDropError.invalidTitle.localizedDescription
            )
            return
        }

        // Remember the choices this import commits to, so the next video
        // starts from them.
        AppPreferences.setLastConversionQuality(conversionQuality, defaults: preferencesDefaults)
        AppPreferences.setLastOutputHeightCap(outputHeightCap, defaults: preferencesDefaults)
        let options = ConversionOptions(
            cropOffset: cropOffset,
            outputHeightCap: outputHeightCap,
            quality: conversionQuality
        )
        let selectedSourceResolution = sourceResolution
        let shouldActivate = automaticallyActivate ?? automaticActivationEnabled()

        // Reserve the operation before scheduling its task, and invalidate any late
        // metadata work still associated with the editable source selection.
        selectionVersion += 1
        importGeneration += 1
        let generation = importGeneration
        isWorking = true
        stage = .validating
        importProgress = 0
        importOutcome = nil
        pendingLibraryHighlightID = nil
        encodeStartedAt = nil
        operationLabel = nil
        showingFileImporter = false
        dismissActivationFailure()
        importTask = Task {
            defer {
                if generation == importGeneration {
                    isWorking = false
                    importTask = nil
                    encodeStartedAt = nil
                }
            }

            let access = source.startAccessingSecurityScopedResource()
            defer { if access { source.stopAccessingSecurityScopedResource() } }

            let id = UUID().uuidString.uppercased()
            let videoDestination = paths.videoURL(for: id)
            let thumbnailDestination = paths.thumbnailURL(for: id)
            let encodedSize: CGSize

            do {
                try Task.checkCancellation()
                try requireTahoe()
                try ensureCatalogueCompatibility(repair: false)
                stage = .validating
                try await videoProcessor.validate(source: source)
                try Task.checkCancellation()

                stage = .preparingFolders
                try manifestStore.requireManifest()
                try manifestStore.prepareDirectories()

                let importSourceSize: CGSize
                if let selectedSourceResolution {
                    importSourceSize = selectedSourceResolution
                } else {
                    importSourceSize = try await videoProcessor.sourceDisplaySize(for: source)
                }
                try Task.checkCancellation()
                try requireImportStorageCapacity(
                    sourceSize: importSourceSize,
                    options: options
                )

                stage = .processingVideo
                encodeStartedAt = Date()
                encodedSize = try await videoProcessor.makeNativeMOV(
                    from: source,
                    destination: videoDestination,
                    options: options
                ) { fraction in
                    Task { @MainActor in
                        guard generation == self.importGeneration,
                              self.isWorking, self.stage == .processingVideo,
                              self.importTask?.isCancelled == false,
                              fraction.isFinite else { return }
                        self.importProgress = max(self.importProgress, min(max(fraction, 0), 0.95))
                    }
                }
                try Task.checkCancellation()

                stage = .generatingThumbnail
                try await videoProcessor.generateThumbnail(from: videoDestination, destination: thumbnailDestination)

                try Task.checkCancellation()
                stage = .updatingManifest
                try ensureCatalogueCompatibility(repair: true)
                try manifestStore.addWallpaper(
                    id: id,
                    title: cleanTitle,
                    width: Int(encodedSize.width),
                    height: Int(encodedSize.height),
                    requiringCompatibleCatalogue: catalogueCompatibilityOverride == nil,
                    protectedAssetIDs: readNormalizationProtection
                )
            } catch AerialDropError.manifestMutationCommitted,
                    AerialDropError.manifestMutationSuperseded,
                    AerialDropError.manifestMutationOutcomeUnknown {
                // Preserve both files. Never repeat a write or activate
                // the desktop automatically after interrupted verification.
                guard generation == importGeneration else { return }
                await verifyImport(PendingImport(id: id, result: .recovered))
                return
            } catch {
                try? FileManager.default.removeItem(at: videoDestination)
                try? FileManager.default.removeItem(at: thumbnailDestination)
                guard generation == importGeneration else { return }
                stage = .idle
                importProgress = 0
                guard !Task.isCancelled else { return }
                activeAlert = AppAlert(
                    title: "Couldn’t Import the Video",
                    message: error.localizedDescription
                )
                return
            }

            // The catalogue owns both files from here on.
            await applyPostImportWallpaperSetting(
                to: ManagedWallpaper(
                    id: id,
                    title: cleanTitle,
                    videoURL: videoDestination,
                    thumbnailURL: thumbnailDestination,
                    resolution: encodedSize
                ),
                automaticallyActivate: shouldActivate
            )
        }
    }

    private func verifyImport(_ pending: PendingImport) async {
        pendingImport = pending
        stage = .idle
        importProgress = 0
        await reload()
    }

    private func finishImportDraft() {
        stage = .finished
        selectedVideo = nil
        title = ""
        isSelectedVideoValid = false
        sourceResolution = nil
        sourceDuration = nil
        sourcePreparationError = nil
    }

    /// Called only with a freshly read catalogue. A failed read must keep both
    /// the draft and any previous completion available for the next check.
    private func reconcileImport() {
        if let pending = pendingImport {
            pendingImport = nil
            dismissActivationFailure()
            guard let saved = wallpapers.first(where: { $0.id.aerialIdentity == pending.id.aerialIdentity }) else {
                activeAlert = AppAlert(
                    title: "Import Not Found in Library",
                    message: "The catalogue no longer contains this import. Your settings are still here. You can retry the import."
                )
                return
            }
            guard saved.videoExists, saved.thumbnailExists else {
                activeAlert = AppAlert(
                    title: "Import Missing Files",
                    message: "The Library entry exists, but its video or preview is missing. Retry the import to create a new entry."
                )
                return
            }
            // Only offer activation retry for a verified, usable entry. If the
            // read was delayed, use the compatibility of this fresh catalogue.
            var result = pending.result
            if let error = pending.activationError {
                recordActivationFailure(for: saved, error: error)
            } else if result == .recovered || result == .installedOnly,
                      let message = catalogueCompatibilityStatus?.issueMessage {
                if result == .installedOnly {
                    activeAlert = AppAlert(
                        title: "Catalogue Needs Attention", message: message, actions: [.openWallpaperSettings]
                    )
                }
                result = .compatibilityNeedsAttention
            }
            importOutcome = ImportOutcome(wallpaper: saved, activationResult: result)
            pendingLibraryHighlightID = saved.id
            finishImportDraft()
            return
        }
        guard let outcome = importOutcome else { return }
        let id = outcome.wallpaper.id.aerialIdentity
        let current = wallpapers.first { $0.id.aerialIdentity == id }
        importOutcome = current.map { ImportOutcome(wallpaper: $0, activationResult: outcome.activationResult) }
        if pendingLibraryHighlightID?.aerialIdentity == id { pendingLibraryHighlightID = current?.id }
    }

    /// Fails before encoding when the destination volume cannot hold the
    /// pipeline's conservative peak working set. If macOS cannot report a
    /// capacity value, import proceeds and the encoder retains its existing
    /// actionable failure path.
    func requireImportStorageCapacity(
        sourceSize: CGSize,
        options: ConversionOptions
    ) throws {
        let requiredBytes = requiredImportStorageBytes(
            sourceSize: sourceSize,
            options: options
        )
        guard let availableBytes = availableCapacityProvider(paths.videos) else {
            return
        }
        guard availableBytes >= requiredBytes else {
            throw AerialDropError.insufficientImportStorage(
                requiredBytes: requiredBytes,
                availableBytes: max(0, availableBytes)
            )
        }
    }

    func rename(_ wallpaper: ManagedWallpaper, to newTitle: String) {
        guard !isWorking else { return }
        let cleanTitle = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty, cleanTitle != wallpaper.title else { return }
        isWorking = true
        operationLabel = "Renaming “\(wallpaper.title)”…"
        Task {
            defer {
                isWorking = false
                operationLabel = nil
            }
            do {
                try manifestStore.renameWallpaper(
                    id: wallpaper.id, title: cleanTitle, protectedAssetIDs: readNormalizationProtection
                )
                await reload()
            } catch {
                activeAlert = AppAlert(
                    title: "Couldn’t Rename Wallpaper",
                    message: error.localizedDescription
                )
            }
        }
    }

    func remove(
        _ wallpaper: ManagedWallpaper,
        allowingUnverifiedSelection: Bool = false
    ) {
        guard !isWorking else { return }
        Task {
            await removeWallpaper(
                wallpaper,
                allowingUnverifiedSelection: allowingUnverifiedSelection
            )
        }
    }

    func remove(
        _ wallpapers: [ManagedWallpaper],
        allowingUnverifiedSelection: Bool = false
    ) {
        guard !isWorking else { return }
        Task {
            await removeWallpapers(
                wallpapers,
                allowingUnverifiedSelection: allowingUnverifiedSelection
            )
        }
    }

    func removeWallpaper(
        _ wallpaper: ManagedWallpaper,
        allowingUnverifiedSelection: Bool = false
    ) async {
        guard !isWorking else { return }
        isWorking = true
        operationLabel = "Removing “\(wallpaper.title)”…"
        let previousPair = try? manifestStore.dayNightPair()
        defer {
            isWorking = false
            operationLabel = nil
        }
        do {
            try requireRemovalReadiness(
                for: [wallpaper.id],
                allowingUnverifiedSelection: allowingUnverifiedSelection
            )
            if pendingLibraryHighlightID == wallpaper.id {
                pendingLibraryHighlightID = nil
            }
            let failures = try manifestStore.removeWallpaper(
                id: wallpaper.id,
                pendingDayNightAssetIDs: readPendingDayNightAssetIDs,
                protectingActiveAssetIDs: {
                    try self.removalProtectionIDs(allowingUnverifiedSelection: allowingUnverifiedSelection)
                }
            )
            await systemService.refresh()
            await reload()
            reportCleanupFailures(failures)
        } catch {
            let message = preservePairAfterPartialMutation(previousPair, error: error)
            await reload()
            activeAlert = AppAlert(
                title: "Couldn’t Remove Wallpaper",
                message: message
            )
        }
    }

    func removeAll(confirmedIDs: Set<String>, allowingUnverifiedSelection: Bool = false) {
        guard !isWorking else { return }
        Task {
            await removeAllWallpapers(
                confirmedIDs: confirmedIDs,
                allowingUnverifiedSelection: allowingUnverifiedSelection
            )
        }
    }

    /// Removes several wallpapers in one confirmed operation. Each removal is
    /// its own backed-up manifest mutation; a failure partway through keeps
    /// the already-removed items removed and still refreshes the catalogue.
    func removeWallpapers(
        _ wallpapers: [ManagedWallpaper],
        allowingUnverifiedSelection: Bool = false
    ) async {
        guard !isWorking else { return }
        let ids = Set(wallpapers.map(\.id))
        guard !ids.isEmpty else { return }
        isWorking = true
        operationLabel = "Removing \(ids.count) wallpapers…"
        bulkRemovalRecovery = nil
        defer {
            isWorking = false
            operationLabel = nil
        }
        do {
            try requireRemovalReadiness(
                for: ids,
                allowingUnverifiedSelection: allowingUnverifiedSelection
            )
            let initiallyInstalledIDs = ids.intersection(Set(try manifestStore.importedWallpapers().map(\.id)))
            var firstError: Error?
            var failures: [ManifestStore.MediaCleanupFailure] = []
            var removedCount = 0
            for id in ids.sorted() {
                let previousPair = try? manifestStore.dayNightPair()
                do {
                    try requireRemovalReadiness(for: [id], allowingUnverifiedSelection: allowingUnverifiedSelection)
                    failures += try manifestStore.removeWallpaper(
                        id: id,
                        pendingDayNightAssetIDs: readPendingDayNightAssetIDs,
                        protectingActiveAssetIDs: {
                            try self.removalProtectionIDs(allowingUnverifiedSelection: allowingUnverifiedSelection)
                        }
                    )
                    removedCount += 1
                } catch {
                    let message = preservePairAfterPartialMutation(previousPair, error: error)
                    firstError = firstError ?? AerialDropError.dayNightUnavailable(message)
                }
            }
            await systemService.refresh()
            await reload()
            clearRemovedBulkHighlight(in: ids)
            if firstError != nil || catalogueState != .ready {
                recordBulkRemovalRecovery(requestedIDs: ids)
                // State exactly how far the bulk removal got so the outcome
                // never contradicts the confirmed "Remove N" promise.
                let message: String
                if catalogueState == .ready {
                    removedCount = initiallyInstalledIDs.subtracting(Set(self.wallpapers.map(\.id))).count
                    message = "Removed \(removedCount) of \(ids.count) wallpapers. \(firstError?.localizedDescription ?? "")"
                } else {
                    message = "The removal status could not be checked. \(firstError?.localizedDescription ?? "Reload the catalogue before retrying.")"
                }
                activeAlert = AppAlert(
                    title: "Couldn’t Remove Wallpapers",
                    message: failures.isEmpty ? message : message + "\n\n" + cleanupMessage(failures),
                    actions: [.reloadCatalogue, .openWallpaperSettings] + cleanupActions(failures)
                )
            } else {
                reportCleanupFailures(failures)
            }
        } catch {
            await reload()
            clearRemovedBulkHighlight(in: ids)
            recordBulkRemovalRecovery(requestedIDs: ids)
            activeAlert = AppAlert(
                title: "Couldn’t Remove Wallpapers",
                message: error.localizedDescription,
                actions: [.reloadCatalogue, .openWallpaperSettings]
            )
        }
    }

    private func reportCleanupFailures(_ failures: [ManifestStore.MediaCleanupFailure]) {
        guard !failures.isEmpty else { return }
        activeAlert = AppAlert(
            title: "Wallpaper Files Remain",
            message: cleanupMessage(failures),
            actions: cleanupActions(failures)
        )
    }

    private static let cleanupPreviewLimit = 3

    private func cleanupActions(_ failures: [ManifestStore.MediaCleanupFailure]) -> [AppAlertAction] {
        guard !failures.isEmpty else { return [] }
        var actions: [AppAlertAction] = [.openStorageFolder]
        if failures.count > Self.cleanupPreviewLimit {
            actions.append(.copyRemainingPaths(failures.map(\.url)))
        }
        return actions
    }

    private func cleanupMessage(_ failures: [ManifestStore.MediaCleanupFailure]) -> String {
        let details = failures.prefix(Self.cleanupPreviewLimit).map { failure in
            let folder = failure.url.deletingLastPathComponent().lastPathComponent
            return "\(folder)/\(failure.url.lastPathComponent) — \(failure.reason)"
        }
        let more = failures.count > details.count ? "\nAnd \(failures.count - details.count) more." : ""
        return "AerialDrop updated the catalogue but couldn’t delete these files. Check the videos and thumbnails folders in Aerial Storage.\n\n"
            + details.joined(separator: "\n") + more
    }

    var bulkRemovalRetryWallpapers: [ManagedWallpaper] {
        guard catalogueState == .ready, let recovery = bulkRemovalRecovery,
              recovery.catalogueVerified else { return [] }
        return wallpapers.filter { recovery.remainingIDs.contains($0.id) }
    }

    func dismissBulkRemovalRecovery() {
        guard !isWorking else { return }
        bulkRemovalRecovery = nil
    }

    private func recordBulkRemovalRecovery(requestedIDs: Set<String>) {
        let verified = catalogueState == .ready
        let remaining = verified ? requestedIDs.intersection(Set(wallpapers.map(\.id))) : requestedIDs
        bulkRemovalRecovery = remaining.isEmpty ? nil : BulkRemovalRecovery(
            requestedIDs: requestedIDs,
            remainingIDs: remaining,
            catalogueVerified: verified
        )
    }

    private func reconcileBulkRemovalRecovery() {
        guard catalogueState == .ready, let recovery = bulkRemovalRecovery else { return }
        let remaining = recovery.remainingIDs.intersection(Set(wallpapers.map(\.id)))
        bulkRemovalRecovery = remaining.isEmpty ? nil : BulkRemovalRecovery(
            id: recovery.id,
            requestedIDs: recovery.requestedIDs,
            remainingIDs: remaining,
            catalogueVerified: true
        )
    }

    private func clearRemovedBulkHighlight(in requestedIDs: Set<String>) {
        guard catalogueState == .ready, let highlight = pendingLibraryHighlightID,
              requestedIDs.contains(highlight), !wallpapers.contains(where: { $0.id == highlight }) else { return }
        pendingLibraryHighlightID = nil
    }

    func removeAllWallpapers(
        confirmedIDs: Set<String>,
        allowingUnverifiedSelection: Bool = false
    ) async {
        guard !isWorking, !confirmedIDs.isEmpty else { return }
        isWorking = true
        operationLabel = "Removing all AerialDrop wallpapers…"
        let previousPair = try? manifestStore.dayNightPair()
        defer {
            isWorking = false
            operationLabel = nil
        }
        do {
            try requireRemovalReadiness(
                for: confirmedIDs,
                allowingUnverifiedSelection: allowingUnverifiedSelection
            )
            pendingLibraryHighlightID = nil
            let failures = try manifestStore.removeAllManaged(expectingAssetIDs: confirmedIDs) {
                try self.removalProtectionIDs(allowingUnverifiedSelection: allowingUnverifiedSelection)
            }
            await systemService.refresh()
            await reload()
            reportCleanupFailures(failures)
        } catch {
            let message = preservePairAfterPartialMutation(previousPair, error: error)
            await reload()
            activeAlert = AppAlert(
                title: "Couldn’t Remove Wallpapers",
                message: message
            )
        }
    }

    private func readLibrary() throws {
        wallpapers = try manifestStore.importedWallpapers(requiringManifest: true)
        mediaRevision += 1
        refreshCatalogueCompatibilityStatus()
        reconcileImport()
    }

    func reload() async {
        sweepOrphanedTempSegments()
        catalogueRefreshState = .idle
        catalogueState = .loading
        do {
            try readLibrary()
            catalogueState = .ready
        } catch {
            wallpapers = []
            if pendingImport != nil {
                catalogueState = .importUnverified(error.localizedDescription)
            } else if case AerialDropError.missingManifest = error {
                catalogueState = .unavailable(error.localizedDescription)
            } else {
                catalogueState = .unreadable(error.localizedDescription)
            }
            catalogueCompatibilityStatus = nil
        }
        do {
            try refreshActiveSelection()
            isSelectionStatusUnknown = false
        } catch {
            isSelectionStatusUnknown = true
        }
        refreshDayNightState()
        reconcileBulkRemovalRecovery()
    }

    /// Refreshes a catalogue that is already on screen without replacing it
    /// with the blocking loading or unavailable states. A failed foreground
    /// read keeps the last known content and exposes a retryable status.
    func refreshCataloguePreservingContent() async {
        guard !isWorking else { return }
        guard catalogueRefreshState != .refreshing else { return }
        guard catalogueState == .ready else {
            await reload()
            return
        }

        sweepOrphanedTempSegments()
        catalogueRefreshState = .refreshing
        // Give SwiftUI a render opportunity before the small synchronous
        // private-catalogue read so progress is perceptible on slower disks.
        await Task.yield()
        guard catalogueRefreshState == .refreshing else { return }

        let refreshError: Error?
        do {
            try readLibrary()
            refreshError = nil
        } catch {
            refreshError = error
        }

        do {
            try refreshActiveSelection()
            isSelectionStatusUnknown = false
        } catch {
            isSelectionStatusUnknown = true
        }

        refreshDayNightState()
        if let refreshError {
            catalogueRefreshState = .failed(refreshError.localizedDescription)
        } else {
            catalogueRefreshState = .idle
            reconcileBulkRemovalRecovery()
        }
    }

    /// Removes leftover AerialDrop encode temp files (e.g. after the app was
    /// quit mid-import). Only touches files matching AerialDrop's own temp
    /// naming, never other apps' catalogue files.
    private func sweepOrphanedTempSegments() {
        guard !isWorking else { return }
        guard let files = try? FileManager.default.contentsOfDirectory(atPath: paths.videos.path) else { return }
        for name in files where name.hasPrefix(".AerialDrop-") && name.hasSuffix(".mov") {
            try? FileManager.default.removeItem(at: paths.videos.appending(path: name))
        }
    }

    func setWallpaper(_ wallpaper: ManagedWallpaper) {
        guard !isWorking else { return }
        Task {
            await activateWallpaper(wallpaper)
        }
    }

    /// The awaited counterpart to `setWallpaper`, kept internal for focused
    /// model tests while UI callers retain the non-blocking action method.
    func activateWallpaper(_ wallpaper: ManagedWallpaper) async {
        guard !isWorking else { return }
        isWorking = true
        operationLabel = "Applying “\(wallpaper.title)”…"
        defer {
            isWorking = false
            operationLabel = nil
        }
        do {
            try await activateSingleWallpaperSafely(wallpaper)
            dismissActivationFailure()
            if importOutcome?.wallpaper.id == wallpaper.id {
                importOutcome = ImportOutcome(
                    wallpaper: wallpaper,
                    activationResult: .activatedEverywhere
                )
            }
            await reload()
        } catch {
            recordActivationFailure(for: wallpaper, error: error)
        }
    }

    func retryActivation() {
        guard !isWorking, let wallpaper = activationFailure else { return }
        dismissActivationFailure()
        setWallpaper(wallpaper)
    }

    /// Applies the default-on post-import choice independently of media work,
    /// making a failed activation recoverable without rolling back installation.
    @discardableResult
    func applyPostImportWallpaperSetting(
        to wallpaper: ManagedWallpaper,
        automaticallyActivate: Bool? = nil
    ) async -> ImportActivationResult? {
        stage = .refreshingSystem
        let pending: PendingImport
        if automaticallyActivate ?? automaticActivationEnabled() {
            do {
                try await activateSingleWallpaperSafely(wallpaper)
                pending = PendingImport(id: wallpaper.id, result: .activatedEverywhere)
            } catch {
                pending = PendingImport(id: wallpaper.id, result: .activationFailed, activationError: error)
            }
        } else {
            await systemService.refresh()
            pending = PendingImport(id: wallpaper.id, result: .installedOnly)
        }
        await verifyImport(pending)
        return importOutcome?.activationResult
    }

    private func refreshActiveSelection() throws {
        activeAerialAssetIDs = try expandedActiveAerialAssetIDs()
        // Legacy injectable services may not provide typed inspection. A nil
        // result never establishes Automatic mode or clears pending protection.
        aerialSelectionInspection = try? systemService.inspectAerialSelections()
    }

    private func expandedActiveAerialAssetIDs() throws -> Set<String> {
        var ids = try systemService.activeAerialAssetIDs()
        rawAerialAssetIDs = ids
        let pair = try manifestStore.dayNightPair()
        if ids.containsAerialID(ManifestStore.dayNightSubcategoryID), pair == nil {
            throw AerialDropError.wallpaperSelectionUnknownForRemoval
        }
        if let pair, ids.containsAerialID(ManifestStore.dayNightSubcategoryID)
            || !ids.isDisjointFromAerialIDs(pair.memberAssetIDs) {
            ids.formUnion(pair.memberAssetIDs)
        }
        return ids
    }

    private func protectedAerialAssetIDs() throws -> Set<String> {
        try expandedActiveAerialAssetIDs().union(
            AppPreferences.pendingDayNightAssetIDs(defaults: preferencesDefaults)
        )
    }

    private func readNormalizationProtection() -> Set<String>? {
        // Unknown selection or pending state keeps incomplete entries during import and rename.
        try? protectedAerialAssetIDs()
    }

    private func readPendingDayNightAssetIDs() -> Set<String>? {
        try? AppPreferences.pendingDayNightAssetIDs(defaults: preferencesDefaults)
    }

    private func removalProtectionIDs(allowingUnverifiedSelection: Bool) throws -> Set<String> {
        do { return try protectedAerialAssetIDs() }
        catch {
            // Keep the existing acknowledgement for ordinary single wallpapers.
            // It can never bypass known pair, orphan-group or pending protection.
            let pending = try AppPreferences.pendingDayNightAssetIDs(defaults: preferencesDefaults)
            guard allowingUnverifiedSelection, pending.isEmpty,
                  try manifestStore.dayNightPair() == nil,
                  !rawAerialAssetIDs.containsAerialID(ManifestStore.dayNightSubcategoryID) else { throw error }
            return []
        }
    }

    private func preservePairAfterPartialMutation(_ previous: DayNightWallpaperPair?, error: Error) -> String {
        guard let mutation = error as? AerialDropError else { return error.localizedDescription }
        switch mutation {
        case .manifestMutationCommitted, .manifestMutationSuperseded, .manifestMutationOutcomeUnknown,
             .backupRestoreCommitted, .backupRestoreSuperseded, .backupRestoreOutcomeUnknown:
            let current = try? manifestStore.dayNightPair()
            let ids = (previous?.memberAssetIDs ?? []).union(current?.memberAssetIDs ?? [])
            guard !ids.isEmpty else { return error.localizedDescription }
            isDayNightRecoveryPending = true
            do {
                try AppPreferences.protectDayNightAssetIDs(ids, defaults: preferencesDefaults)
                return error.localizedDescription
            } catch let persistenceError {
                return "\(error.localizedDescription)\n\(persistenceError.localizedDescription)"
            }
        default: return error.localizedDescription
        }
    }

    private func activateSingleWallpaperSafely(_ wallpaper: ManagedWallpaper) async throws {
        try ensureCatalogueCompatibility(repair: true)
        let pair = try manifestStore.dayNightPair(requiringInstalledAssetIDs: [wallpaper.id])
        let pending: Set<String>?
        let malformedProtection: NSObject?
        do {
            pending = try AppPreferences.pendingDayNightAssetIDs(defaults: preferencesDefaults)
            malformedProtection = nil
        } catch {
            pending = nil
            guard let stored = preferencesDefaults.object(forKey: AppPreferences.pendingDayNightAssetIDsKey) as? NSObject else {
                throw error
            }
            malformedProtection = stored
        }
        guard pair != nil || pending == nil || pending?.isEmpty == false else {
            try await systemService.activateAerial(assetID: wallpaper.id)
            try ensureCatalogueCompatibility(repair: false, requireCurrent: true)
            return
        }
        if let pending {
            try AppPreferences.protectDayNightAssetIDs(
                pending.union(pair?.memberAssetIDs ?? []).union([wallpaper.id]), defaults: preferencesDefaults
            )
        }
        isDayNightRecoveryPending = true
        let request: AerialSelectionRequest = pair?.memberAssetIDs.contains(wallpaper.id) == true
            ? .fixedVariant(assetID: wallpaper.id) : .single(assetID: wallpaper.id)
        let expectedProtection = pending == nil ? nil : try AppPreferences.pendingDayNightAssetIDs(defaults: preferencesDefaults)
        try await systemService.activateAerial(request, verifyingPair: request == .single(assetID: wallpaper.id) ? nil : pair)
        try ensureCatalogueCompatibility(repair: false, requireCurrent: true)
        try AppPreferences.clearPendingDayNightAssetIDs(
            expectingAssetIDs: expectedProtection,
            expectingMalformedValue: malformedProtection,
            defaults: preferencesDefaults
        )
        isDayNightRecoveryPending = false
    }

    /// Refreshes the selection immediately before removal UI is presented.
    /// Callers use the result to distinguish a safe confirmation from the
    /// stronger acknowledgement required when the private store is unreadable.
    func removalReadiness(for wallpaperIDs: Set<String>) -> RemovalReadiness {
        do {
            try refreshActiveSelection()
            isSelectionStatusUnknown = false
            let pending = try AppPreferences.pendingDayNightAssetIDs(defaults: preferencesDefaults)
            return activeAerialAssetIDs.union(pending).isDisjointFromAerialIDs(wallpaperIDs)
                ? .verifiedInactive
                : .verifiedActive
        } catch {
            isSelectionStatusUnknown = true
            return .unknown
        }
    }

    func reportActiveWallpaperRemovalBlock() {
        activeAlert = AppAlert(
            title: "Can’t Remove Active Wallpaper",
            message: isDayNightRecoveryPending
                ? "These videos are protected while a Day/Night wallpaper change is unverified. Apply another wallpaper in AerialDrop, then try removing them."
                : AerialDropError.activeWallpaperCannotBeRemoved.localizedDescription
        )
    }

    /// Rechecks at execution time so a selection change between presentation
    /// and confirmation cannot bypass the active-wallpaper guard.
    private func requireRemovalReadiness(
        for wallpaperIDs: Set<String>,
        allowingUnverifiedSelection: Bool
    ) throws {
        let pending = try AppPreferences.pendingDayNightAssetIDs(defaults: preferencesDefaults)
        guard pending.isDisjointFromAerialIDs(wallpaperIDs) else {
            throw AerialDropError.activeWallpaperCannotBeRemoved
        }
        switch removalReadiness(for: wallpaperIDs) {
        case .verifiedInactive:
            return
        case .verifiedActive:
            throw AerialDropError.activeWallpaperCannotBeRemoved
        case .unknown:
            let pair = try manifestStore.dayNightPair()
            guard allowingUnverifiedSelection,
                  pair?.memberAssetIDs.isDisjointFromAerialIDs(wallpaperIDs) != false,
                  !rawAerialAssetIDs.containsAerialID(ManifestStore.dayNightSubcategoryID) else {
                throw AerialDropError.wallpaperSelectionUnknownForRemoval
            }
        }
    }

    func dismissActivationFailure() {
        activationFailure = nil
        activationFailureMessage = nil
    }

    private func recordActivationFailure(for wallpaper: ManagedWallpaper, error: Error) {
        activationFailure = wallpaper
        activationFailureMessage = error.localizedDescription
    }

    private func refreshCatalogueCompatibilityStatus() {
        do {
            if let catalogueCompatibilityOverride {
                try catalogueCompatibilityOverride()
                catalogueCompatibilityStatus = .current
            } else {
                switch try manifestStore.assessCatalogueCompatibility() {
                case .current: catalogueCompatibilityStatus = .current
                case .promotion: catalogueCompatibilityStatus = .repairAvailable
                }
            }
        } catch {
            catalogueCompatibilityStatus = .unavailable(error.localizedDescription)
        }
    }

    private func ensureCatalogueCompatibility(repair: Bool, requireCurrent: Bool = false) throws {
        if let catalogueCompatibilityOverride {
            try catalogueCompatibilityOverride()
            return
        }
        if case .promotion = try manifestStore.assessCatalogueCompatibility() {
            if repair {
                try manifestStore.repairCatalogueCompatibility()
            } else if requireCurrent {
                throw CatalogueRepairNeeded.required
            }
        }
    }

    func repairCatalogueCompatibility() {
        guard !isWorking else { return }
        Task { await performCatalogueCompatibilityRepair() }
    }

    func performCatalogueCompatibilityRepair() async {
        guard !isWorking else { return }
        isWorking = true
        operationLabel = "Checking catalogue…"
        defer { isWorking = false; operationLabel = nil }
        do {
            let changed = try manifestStore.repairCatalogueCompatibility()
            await systemService.refresh()
            try ensureCatalogueCompatibility(repair: false, requireCurrent: true)
            await reload()
            activeAlert = AppAlert(
                title: changed ? "Catalogue Updated" : "Catalogue Already Current",
                message: "The catalogue passed AerialDrop’s compatibility checks. Check Wallpaper Settings to confirm playback."
            )
        } catch {
            await reload()
            activeAlert = AppAlert(title: "Couldn’t Repair Catalogue", message: error.localizedDescription,
                                   actions: [.openWallpaperSettings])
        }
    }

    func validateCatalogue() {
        do {
            try manifestStore.validateCurrentManifest()
            try ensureCatalogueCompatibility(repair: false, requireCurrent: true)
            activeAlert = AppAlert(
                title: "Catalogue Valid",
                message: "The catalogue passed AerialDrop’s checks. Check Wallpaper Settings to confirm playback."
            )
        } catch {
            activeAlert = AppAlert(
                title: "Catalogue Problem",
                message: error.localizedDescription
            )
        }
    }

    func openWallpaperSettings() {
        systemService.openWallpaperSettings()
    }

    func dismissAlert(id: AppAlert.ID) {
        guard activeAlert?.id == id else { return }
        activeAlert = nil
    }

    /// Consumes only the alert that displayed the action. Clearing it before
    /// starting asynchronous work makes repeated clicks harmless, while the ID
    /// check prevents an old alert from dismissing or acting on a newer one.
    func performAlertAction(_ action: AppAlertAction, fromAlertID id: AppAlert.ID) {
        guard !isWorking, activeAlert?.id == id, activeAlert?.actions.contains(action) == true else { return }
        activeAlert = nil
        switch action {
        case .retryDayNight(let draft):
            Task { await activateDayNightWallpaper(expectedDraft: draft) }
        case .retryRestore(let backup):
            Task { await restoreLatestBackup(backup) }
        case .reloadCatalogue:
            Task { await refreshCataloguePreservingContent() }
        case .openWallpaperSettings:
            openWallpaperSettings()
        case .openStorageFolder:
            openStorageFolder()
        case .copyRemainingPaths(let urls):
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            if !pasteboard.setString(urls.map(\.path).joined(separator: "\n"), forType: .string) {
                activeAlert = AppAlert(
                    title: "Couldn’t Copy File Paths",
                    message: "Try copying the paths again or open Aerial Storage to check the remaining files.",
                    actions: [.copyRemainingPaths(urls), .openStorageFolder]
                )
            }
        }
    }

    /// The newest AerialDrop catalogue backup, for the restore confirmation.
    func latestBackupInfo() -> ManifestStore.BackupInfo? {
        manifestStore.latestBackup()
    }

    /// Lightweight history; only the chosen entry is read for confirmation.
    func backupHistory() throws -> [ManifestStore.BackupEntry] {
        try manifestStore.backupHistory()
    }

    /// Replaces the current catalogue with the confirmed AerialDrop backup,
    /// or the newest backup when no explicit snapshot is supplied. The
    /// restore is refused (with nothing changed) if foreign catalogue data
    /// changed since the backup.
    func restoreLatestBackup(_ confirmedBackup: ManifestStore.BackupInfo? = nil) async {
        guard !isWorking else { return }
        isWorking = true
        operationLabel = "Restoring catalogue backup…"
        let previousPair = try? manifestStore.dayNightPair()
        var attemptedBackup: ManifestStore.BackupInfo?
        defer {
            isWorking = false
            operationLabel = nil
        }
        do {
            guard let info = confirmedBackup ?? manifestStore.latestBackup() else {
                activeAlert = AppAlert(
                    title: "No Backups Found",
                    message: "No AerialDrop backups were found."
                )
                return
            }
            attemptedBackup = info
            do {
                try refreshActiveSelection()
                isSelectionStatusUnknown = false
            } catch {
                isSelectionStatusUnknown = true
            }
            do {
                try manifestStore.restoreBackup(info, protectingActiveAssetIDs: {
                    do {
                        return try self.protectedAerialAssetIDs()
                    } catch {
                        self.isSelectionStatusUnknown = true
                        throw error
                    }
                })
            } catch let error as AerialDropError {
                let attentionTitle: String
                switch error {
                case .backupRestoreCommitted:
                    attentionTitle = "Restore Needs Attention"
                case .backupRestoreSuperseded:
                    attentionTitle = "Catalogue Changed During Restore"
                case .backupRestoreOutcomeUnknown:
                    attentionTitle = "Restore Status Unknown"
                default:
                    throw error
                }
                let message = preservePairAfterPartialMutation(previousPair, error: error)
                await reload()
                activeAlert = AppAlert(
                    title: attentionTitle,
                    message: message,
                    actions: [.reloadCatalogue, .openWallpaperSettings]
                )
                return
            }
            await systemService.refresh()
            await reload()
            activeAlert = AppAlert(
                title: "Catalogue Restored",
                message: "Restored the Aerial catalogue backup from \(info.date.formatted(date: .abbreviated, time: .shortened)) (\(info.operation))."
            )
        } catch {
            var actions: [AppAlertAction] = [.reloadCatalogue]
            if let restoreError = error as? AerialDropError,
               case .backupRestoreRejected = restoreError {
                // A retry may only carry the bytes the user confirmed. If the
                // file disappeared or changed, the user must select it again.
                if let attemptedBackup, let content = attemptedBackup.content,
                   (try? Data(contentsOf: attemptedBackup.url)) == content {
                    actions.insert(.retryRestore(attemptedBackup), at: 0)
                }
                actions.append(.openWallpaperSettings)
            }
            activeAlert = AppAlert(
                title: "Restore Failed",
                message: error.localizedDescription,
                actions: actions
            )
        }
    }

    func openStorageFolder() {
        systemService.openFolder(paths.base)
    }

    func revealInFinder(_ wallpaper: ManagedWallpaper) {
        systemService.revealInFinder(wallpaper.videoURL)
    }

    private func requireTahoe() throws {
        if ProcessInfo.processInfo.operatingSystemVersion.majorVersion < 26 {
            throw AerialDropError.unsupportedOS
        }
    }
}
