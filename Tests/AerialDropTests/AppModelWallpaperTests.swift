import Foundation
import Observation
import XCTest
@testable import AerialDrop

@MainActor
final class AppModelWallpaperTests: XCTestCase {
    func testStaleAlertDismissalAndActionPreserveNewerFailure() {
        let service = FakeWallpaperService()
        let model = makeModel(service: service)
        let first = AppAlert(title: "First", message: "First failure", actions: [.openWallpaperSettings])
        let replacement = AppAlert(title: "Second", message: "New failure", actions: [.reloadCatalogue])
        model.activeAlert = replacement

        model.dismissAlert(id: first.id)
        model.performAlertAction(.openWallpaperSettings, fromAlertID: first.id)

        XCTAssertEqual(model.activeAlert, replacement)
        XCTAssertEqual(service.openSettingsCallCount, 0)
    }

    func testAlertActionMustBeOfferedAndCanOnlyRunOnce() {
        let service = FakeWallpaperService()
        let model = makeModel(service: service)
        let alert = AppAlert(title: "Recovery", message: "Open settings", actions: [.openWallpaperSettings])
        model.activeAlert = alert
        model.performAlertAction(.reloadCatalogue, fromAlertID: alert.id)
        XCTAssertEqual(model.activeAlert, alert)

        model.performAlertAction(.openWallpaperSettings, fromAlertID: alert.id)
        model.performAlertAction(.openWallpaperSettings, fromAlertID: alert.id)

        XCTAssertNil(model.activeAlert)
        XCTAssertEqual(service.openSettingsCallCount, 1)
    }

    func testRestoreRetryRetainsExactSnapshotWhenANewerBackupAppears() async throws {
        let home = makeTemporaryHome()
        let wallpaper = makeWallpaper(id: "RESTORE-RETRY-SNAPSHOT")
        try installManagedWallpaper(wallpaper, in: home)
        let store = ManifestStore(paths: WallpaperPaths(homeDirectory: home))
        let confirmed = try XCTUnwrap(store.latestBackup())
        let service = FakeWallpaperService(activeIDs: [wallpaper.id])
        let model = makeModel(service: service, home: home)
        await model.restoreLatestBackup(confirmed)
        let failure = try XCTUnwrap(model.activeAlert)
        let retry = AppAlertAction.retryRestore(confirmed)
        XCTAssertTrue(failure.actions.contains(retry))

        try store.renameWallpaper(id: wallpaper.id, title: "A newer backup exists")
        XCTAssertNotEqual(store.latestBackup()?.url, confirmed.url)
        service.activeIDs = []
        model.performAlertAction(retry, fromAlertID: failure.id)
        await waitUntil { model.activeAlert?.title == "Catalogue Restored" && !model.isWorking }

        XCTAssertTrue(model.wallpapers.isEmpty)
        XCTAssertEqual(service.refreshCallCount, 1)
    }

    func testChangedConfirmedBackupRequiresReselectionInsteadOfRetry() async throws {
        let home = makeTemporaryHome()
        try installManagedWallpaper(makeWallpaper(id: "RESTORE-RESELECT"), in: home)
        let paths = WallpaperPaths(homeDirectory: home)
        let store = ManifestStore(paths: paths)
        let confirmed = try XCTUnwrap(store.latestBackup())
        let before = try Data(contentsOf: paths.manifest)
        try Data("changed backup".utf8).write(to: confirmed.url)
        let model = makeModel(service: FakeWallpaperService(), home: home)

        await model.restoreLatestBackup(confirmed)

        XCTAssertEqual(model.activeAlert?.title, "Restore Failed")
        XCTAssertFalse(model.activeAlert?.actions.contains(.retryRestore(confirmed)) ?? true)
        XCTAssertTrue(model.activeAlert?.actions.contains(.reloadCatalogue) == true)
        XCTAssertEqual(try Data(contentsOf: paths.manifest), before)
    }

    func testImportRequiresAValidatedSelectedVideo() {
        let model = makeModel(service: FakeWallpaperService())
        model.catalogueState = .ready
        model.selectedVideo = URL(fileURLWithPath: "/tmp/source.mov")
        model.title = "Source"

        XCTAssertFalse(model.canImport)

        model.isSelectedVideoValid = true

        XCTAssertTrue(model.canImport)

        model.catalogueState = .unavailable("Set up Apple Aerials")

        XCTAssertFalse(model.canImport)
    }

    func testImportBlockerMessagePromptsForMissingTitleThenClears() {
        let model = makeModel(service: FakeWallpaperService())
        model.catalogueState = .ready
        model.selectedVideo = URL(fileURLWithPath: "/tmp/source.mov")
        model.isSelectedVideoValid = true
        model.title = "   "

        XCTAssertEqual(model.importBlockerMessage, "Enter a wallpaper name to enable Import.")

        model.title = "Coastline"
        XCTAssertNil(model.importBlockerMessage)
    }

    func testImportBlockerMessageCoversMissingVideoValidationAndWaitStates() {
        let model = makeModel(service: FakeWallpaperService())
        model.catalogueState = .ready

        XCTAssertEqual(model.importBlockerMessage, "Choose a video to configure.")

        model.selectedVideo = URL(fileURLWithPath: "/tmp/source.mov")
        XCTAssertEqual(model.importBlockerMessage, "Preparing the selected video…")

        model.isSelectedVideoValid = true
        model.title = "Coastline"
        XCTAssertNil(model.importBlockerMessage)

        model.title = ""
        model.isWorking = true
        XCTAssertNil(model.importBlockerMessage)
    }

    func testReloadReportsMissingCatalogueInsteadOfReadyEmpty() async {
        let model = makeModel(service: FakeWallpaperService())

        await model.reload()

        guard case .unavailable(let message) = model.catalogueState else {
            return XCTFail("Expected an unavailable catalogue state")
        }
        XCTAssertTrue(message.contains("Aerial manifest was not found"))
        XCTAssertTrue(model.wallpapers.isEmpty)
    }

    func testReloadReportsValidEmptyCatalogueAsReady() async throws {
        let home = makeTemporaryHome()
        try installEmptyManifest(in: home)
        let model = makeModel(service: FakeWallpaperService(), home: home)

        await model.reload()

        XCTAssertEqual(model.catalogueState, .ready)
        XCTAssertTrue(model.wallpapers.isEmpty)
    }

    func testReloadDistinguishesMalformedCatalogueFromFirstRunSetup() async throws {
        let home = makeTemporaryHome()
        let paths = WallpaperPaths(homeDirectory: home)
        try FileManager.default.createDirectory(
            at: paths.manifestDirectory,
            withIntermediateDirectories: true
        )
        try Data("not-json".utf8).write(to: paths.manifest)
        let model = makeModel(service: FakeWallpaperService(), home: home)

        await model.reload()

        guard case .unreadable(let message) = model.catalogueState else {
            return XCTFail("An existing malformed file needs a read error and retry")
        }
        XCTAssertTrue(message.contains("expected format"))
        XCTAssertTrue(model.wallpapers.isEmpty)
        try installEmptyManifest(in: home)
        await model.reload()
        XCTAssertEqual(model.catalogueState, .ready)
    }

    func testReloadRejectsStructurallyIncompleteCatalogue() async throws {
        let home = makeTemporaryHome()
        try installEmptyManifest(in: home)
        let paths = WallpaperPaths(homeDirectory: home)
        try Data("{\"version\":1}".utf8).write(to: paths.manifest)
        let model = makeModel(service: FakeWallpaperService(), home: home)

        await model.reload()

        guard case .unreadable = model.catalogueState else {
            return XCTFail("A catalogue without assets/categories/count must not be ready")
        }
        XCTAssertFalse(model.canImport)
    }

    func testForegroundRefreshKeepsContentWhenCatalogueStructureIsInvalid() async throws {
        let home = makeTemporaryHome()
        let wallpaper = makeWallpaper(id: "C0D3X-STRUCTURE")
        try installManagedWallpaper(wallpaper, in: home)
        let model = makeModel(service: FakeWallpaperService(), home: home)
        await model.reload()
        let paths = WallpaperPaths(homeDirectory: home)
        try Data("{\"version\":1}".utf8).write(to: paths.manifest)

        await model.refreshCataloguePreservingContent()

        XCTAssertEqual(model.catalogueState, .ready)
        XCTAssertEqual(model.wallpapers.map(\.id), [wallpaper.id])
        guard case .failed = model.catalogueRefreshState else {
            return XCTFail("Invalid structure must be reported as a refresh failure")
        }
    }

    func testForegroundRefreshReplacesReadyContentWithoutLoadingState() async throws {
        let home = makeTemporaryHome()
        let first = makeWallpaper(id: "C0D3X-0300")
        let second = makeWallpaper(id: "C0D3X-0301")
        try installManagedWallpaper(first, in: home)
        let model = makeModel(service: FakeWallpaperService(), home: home)
        await model.reload()
        XCTAssertEqual(model.wallpapers.map(\.id), [first.id])

        try installManagedWallpapers([first, second], in: home)
        await model.refreshCataloguePreservingContent()

        XCTAssertEqual(model.catalogueState, .ready)
        XCTAssertEqual(Set(model.wallpapers.map(\.id)), Set([first.id, second.id]))
        XCTAssertEqual(model.catalogueRefreshState, .idle)
    }

    func testForegroundRefreshKeepsLastKnownContentOnCatalogueFailure() async throws {
        let home = makeTemporaryHome()
        let wallpaper = makeWallpaper(id: "C0D3X-0302")
        try installManagedWallpaper(wallpaper, in: home)
        let model = makeModel(service: FakeWallpaperService(), home: home)
        await model.reload()

        let paths = WallpaperPaths(homeDirectory: home)
        try Data("not-json".utf8).write(to: paths.manifest, options: .atomic)
        await model.refreshCataloguePreservingContent()

        XCTAssertEqual(model.catalogueState, .ready)
        XCTAssertEqual(model.wallpapers.map(\.id), [wallpaper.id])
        guard case .failed(let message) = model.catalogueRefreshState else {
            return XCTFail("Expected a failed foreground refresh state")
        }
        XCTAssertTrue(message.contains("expected format"))

        try installManagedWallpaper(wallpaper, in: home)
        await model.refreshCataloguePreservingContent()

        XCTAssertEqual(model.catalogueRefreshState, .idle)
        XCTAssertEqual(model.wallpapers.map(\.id), [wallpaper.id])
    }

    func testForegroundRefreshUpdatesSelectionStatusIndependently() async throws {
        let home = makeTemporaryHome()
        try installEmptyManifest(in: home)
        let service = FakeWallpaperService(activeIDs: ["FIRST-AERIAL"])
        let model = makeModel(service: service, home: home)
        await model.reload()

        service.activeIDs = ["SECOND-AERIAL"]
        await model.refreshCataloguePreservingContent()

        XCTAssertEqual(model.activeAerialAssetIDs, ["SECOND-AERIAL"])
        XCTAssertFalse(model.isSelectionStatusUnknown)
        XCTAssertEqual(model.catalogueRefreshState, .idle)

        service.selectionReadError = TestError.storeUnreadable
        await model.refreshCataloguePreservingContent()

        XCTAssertEqual(model.activeAerialAssetIDs, ["SECOND-AERIAL"])
        XCTAssertTrue(model.isSelectionStatusUnknown)
        XCTAssertEqual(model.catalogueRefreshState, .idle)
    }

    func testChoosingANewSourceReplacesTheNameWithTheNewFileStem() {
        let model = makeModel(service: FakeWallpaperService())
        model.title = "Custom Name"
        let url = URL(fileURLWithPath: "/tmp/beach.mp4")

        model.chooseVideo(url)

        XCTAssertEqual(model.title, "beach")
        XCTAssertEqual(model.selectedVideo, url)
    }

    func testChoosingANewSourceSeedsRememberedConversionChoices() throws {
        let suiteName = "AerialDropSeedingTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        AppPreferences.setLastConversionQuality(.maximum, defaults: defaults)
        AppPreferences.setLastOutputHeightCap(1440, defaults: defaults)
        let model = makeModel(service: FakeWallpaperService(), preferencesDefaults: defaults)

        model.chooseVideo(URL(fileURLWithPath: "/tmp/beach.mp4"))

        XCTAssertEqual(model.conversionQuality, .maximum)
        XCTAssertEqual(model.outputHeightCap, 1440)
        // Crop stays per-video.
        XCTAssertEqual(model.cropOffset, 0.5)
    }

    func testChoosingANewSourceWithoutRememberedChoicesFallsBackToDefaults() {
        let model = makeModel(service: FakeWallpaperService())

        model.chooseVideo(URL(fileURLWithPath: "/tmp/beach.mp4"))

        XCTAssertEqual(model.conversionQuality, .standard)
        XCTAssertNil(model.outputHeightCap)
    }

    func testDisplayProgressIsMonotonicAcrossEveryStageTransition() {
        let model = makeModel(service: FakeWallpaperService())

        var previous = -1.0
        for stage in [
            ImportStage.validating,
            .preparingFolders,
            .processingVideo,
            .generatingThumbnail,
            .updatingManifest,
            .refreshingSystem,
            .finished
        ] {
            model.stage = stage
            for fraction in [0.0, 0.01, 0.5, 0.95] {
                model.importProgress = fraction
                let current = model.displayProgress
                XCTAssertGreaterThanOrEqual(
                    current, previous,
                    "Progress regressed at \(stage) with importProgress \(fraction): \(previous) -> \(current)"
                )
                previous = current
            }
        }
        XCTAssertEqual(model.displayProgress, 1)
    }

    func testImportCancellationAvailabilityStopsAtCatalogueCommitBoundary() {
        let model = makeModel(service: FakeWallpaperService())
        model.isWorking = true

        for stage in [
            ImportStage.validating,
            .preparingFolders,
            .processingVideo,
            .generatingThumbnail
        ] {
            model.stage = stage
            XCTAssertTrue(model.isImportCancellable, "Expected \(stage) to be cancellable")
        }

        for stage in [
            ImportStage.updatingManifest,
            .refreshingSystem,
            .finished
        ] {
            model.stage = stage
            XCTAssertFalse(model.isImportCancellable, "Expected \(stage) to be non-cancellable")
        }
    }

    func testImportStoragePreflightAllowsSufficientAndUnavailableCapacity() throws {
        let sourceSize = CGSize(width: 3_840, height: 2_160)
        let options = ConversionOptions(quality: .maximum)
        let requiredBytes = requiredImportStorageBytes(
            sourceSize: sourceSize,
            options: options
        )
        var checkedURL: URL?
        let sufficientModel = makeModel(
            service: FakeWallpaperService(),
            availableCapacityProvider: { url in
                checkedURL = url
                return requiredBytes
            }
        )

        XCTAssertNoThrow(
            try sufficientModel.requireImportStorageCapacity(
                sourceSize: sourceSize,
                options: options
            )
        )
        XCTAssertEqual(checkedURL?.lastPathComponent, "videos")

        let unknownModel = makeModel(
            service: FakeWallpaperService(),
            availableCapacityProvider: { _ in nil }
        )
        XCTAssertNoThrow(
            try unknownModel.requireImportStorageCapacity(
                sourceSize: sourceSize,
                options: options
            )
        )
    }

    func testImportStoragePreflightReportsRequiredAndAvailableCapacity() {
        let sourceSize = CGSize(width: 3_840, height: 2_160)
        let options = ConversionOptions(quality: .maximum)
        let requiredBytes = requiredImportStorageBytes(
            sourceSize: sourceSize,
            options: options
        )
        let availableBytes = requiredBytes - 1
        let model = makeModel(
            service: FakeWallpaperService(),
            availableCapacityProvider: { _ in availableBytes }
        )

        XCTAssertThrowsError(
            try model.requireImportStorageCapacity(
                sourceSize: sourceSize,
                options: options
            )
        ) { error in
            guard let aerialError = error as? AerialDropError,
                  case .insufficientImportStorage(let actualRequired, let actualAvailable) = aerialError else {
                return XCTFail("Expected insufficientImportStorage, got \(error)")
            }
            XCTAssertEqual(actualRequired, requiredBytes)
            XCTAssertEqual(actualAvailable, availableBytes)
            XCTAssertTrue(error.localizedDescription.contains("lower quality or resolution"))
        }
    }

    func testManualActivationRefreshesTheActiveAerialID() async throws {
        let service = FakeWallpaperService()
        let home = makeTemporaryHome()
        let wallpaper = makeWallpaper(id: "C0D3X-0001")
        try installManagedWallpaper(wallpaper, in: home)
        let model = makeModel(service: service, home: home)

        await model.activateWallpaper(wallpaper)

        XCTAssertEqual(service.activatedAssetIDs, [wallpaper.id])
        XCTAssertEqual(model.activeAerialAssetIDs, Set([wallpaper.id]))
        XCTAssertFalse(model.isWorking)
        XCTAssertNil(model.activeAlert)
    }

    func testActivationExposesOperationLabelWhileWorking() async throws {
        let service = FakeWallpaperService()
        let (enteredStream, enteredContinuation) = AsyncStream<Void>.makeStream()
        let (releaseStream, releaseContinuation) = AsyncStream<Void>.makeStream()
        service.enteredContinuation = enteredContinuation
        service.releaseStream = releaseStream
        let home = makeTemporaryHome()
        let wallpaper = makeWallpaper(id: "C0D3X-0012")
        try installManagedWallpaper(wallpaper, in: home)
        let model = makeModel(service: service, home: home)

        let task = Task { await model.activateWallpaper(wallpaper) }

        var iterator = enteredStream.makeAsyncIterator()
        await iterator.next()
        XCTAssertEqual(model.operationLabel, "Applying “Test Aerial”…")
        XCTAssertTrue(model.isWorking)

        releaseContinuation.finish()
        await task.value

        XCTAssertNil(model.operationLabel)
        XCTAssertFalse(model.isWorking)
        XCTAssertEqual(model.activeAerialAssetIDs, Set([wallpaper.id]))
    }

    func testActivationFailureKeepsExistingActiveStateAndOffersRecovery() async throws {
        let service = FakeWallpaperService(activeIDs: ["CURRENT-AERIAL"])
        service.activationError = TestError.activationFailed
        let home = makeTemporaryHome()
        let wallpaper = makeWallpaper(id: "C0D3X-0002")
        try installManagedWallpaper(wallpaper, in: home)
        let model = makeModel(service: service, home: home)
        await model.reload()

        await model.activateWallpaper(wallpaper)

        XCTAssertEqual(service.activatedAssetIDs, ["C0D3X-0002"])
        XCTAssertEqual(model.activeAerialAssetIDs, Set(["CURRENT-AERIAL"]))
        XCTAssertEqual(model.activationFailure, wallpaper)
        XCTAssertEqual(model.activationFailureMessage, TestError.activationFailed.localizedDescription)
        XCTAssertNil(model.activeAlert)
        XCTAssertFalse(model.isWorking)
    }

    func testSuccessfulActivationClearsTheRetryTarget() async throws {
        let service = FakeWallpaperService()
        let home = makeTemporaryHome()
        let wallpaper = makeWallpaper(id: "C0D3X-0003")
        try installManagedWallpaper(wallpaper, in: home)
        let model = makeModel(service: service, home: home)
        model.activationFailure = wallpaper

        await model.activateWallpaper(wallpaper)

        XCTAssertNil(model.activationFailure)
        XCTAssertNil(model.activationFailureMessage)
        XCTAssertEqual(model.activeAerialAssetIDs, Set([wallpaper.id]))
    }

    func testEnabledPostImportSettingActivatesTheNewAerial() async throws {
        let service = FakeWallpaperService()
        let home = makeTemporaryHome()
        try installManagedWallpaper(makeWallpaper(id: "C0D3X-0004"), in: home)
        let model = makeModel(service: service, home: home, automaticActivationEnabled: { true })
        await model.reload()
        let wallpaper = try XCTUnwrap(model.wallpapers.first)

        let result = await model.applyPostImportWallpaperSetting(to: wallpaper)

        XCTAssertEqual(result, .activatedEverywhere)
        XCTAssertEqual(
            model.importOutcome,
            ImportOutcome(wallpaper: wallpaper, activationResult: .activatedEverywhere)
        )
        XCTAssertEqual(service.activatedAssetIDs, [wallpaper.id])
        XCTAssertEqual(service.refreshCallCount, 0)
        XCTAssertEqual(model.activeAerialAssetIDs, Set([wallpaper.id]))
    }

    func testCompletedImportSetsPendingLibraryHighlight() async throws {
        let service = FakeWallpaperService()
        let home = makeTemporaryHome()
        let wallpaper = makeWallpaper(id: "C0D3X-0014")
        try installManagedWallpaper(wallpaper, in: home)
        let model = makeModel(service: service, home: home)

        _ = await model.applyPostImportWallpaperSetting(to: wallpaper)

        XCTAssertEqual(model.pendingLibraryHighlightID, wallpaper.id)
    }

    func testRestoreLatestBackupBringsBackARemovedWallpaper() async {
        let wallpaper = makeWallpaper(id: "C0D3X-0016")
        let service = FakeWallpaperService()
        let home = makeTemporaryHome()
        try! installManagedWallpaper(wallpaper, in: home)
        let model = makeModel(service: service, home: home)
        await model.reload()
        XCTAssertEqual(model.wallpapers.count, 1)

        await model.removeWallpaper(wallpaper)
        XCTAssertTrue(model.wallpapers.isEmpty)

        await model.restoreLatestBackup()

        XCTAssertEqual(model.wallpapers.count, 1)
        XCTAssertEqual(model.wallpapers.first?.id, wallpaper.id)
        // The video file was deleted by the removal, so the entry is degraded.
        XCTAssertEqual(model.wallpapers.first?.videoExists, false)
        XCTAssertEqual(model.activeAlert?.title, "Catalogue Restored")
        XCTAssertTrue(model.activeAlert?.message.contains("Restored") == true)
        XCTAssertFalse(model.isWorking)
    }

    func testRestoreRefusesToRemoveActiveWallpaperBeforeBackupOrWrite() async throws {
        let home = makeTemporaryHome()
        let wallpaper = makeWallpaper(id: "RESTORE-ACTIVE")
        try installManagedWallpaper(wallpaper, in: home)
        let paths = WallpaperPaths(homeDirectory: home)
        let before = try Data(contentsOf: paths.manifest)
        let backups = try FileManager.default.contentsOfDirectory(atPath: paths.backups.path)
        let service = FakeWallpaperService(activeIDs: [wallpaper.id])
        let model = makeModel(service: service, home: home)

        await model.restoreLatestBackup()

        XCTAssertEqual(model.activeAlert?.title, "Restore Failed")
        XCTAssertEqual(try Data(contentsOf: paths.manifest), before)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: paths.backups.path).sorted(), backups.sorted())
        XCTAssertEqual(service.refreshCallCount, 0)
    }

    func testRestoreRefusesWallpaperActivatedDuringPreparation() async throws {
        let home = makeTemporaryHome()
        let wallpaper = makeWallpaper(id: "RESTORE-BECAME-ACTIVE")
        try installManagedWallpaper(wallpaper, in: home)
        let paths = WallpaperPaths(homeDirectory: home)
        let before = try Data(contentsOf: paths.manifest)
        let backups = Set(try FileManager.default.contentsOfDirectory(atPath: paths.backups.path))
        let service = FakeWallpaperService()
        var selectionReads = 0
        service.selectionReadHook = {
            selectionReads += 1
            if selectionReads == 4 { service.activeIDs = [wallpaper.id] }
        }
        let model = makeModel(service: service, home: home)

        await model.restoreLatestBackup()

        XCTAssertEqual(selectionReads, 4)
        XCTAssertEqual(model.activeAlert?.title, "Restore Failed")
        XCTAssertEqual(try Data(contentsOf: paths.manifest), before)
        XCTAssertEqual(
            Set(try FileManager.default.contentsOfDirectory(atPath: paths.backups.path)),
            backups
        )
        XCTAssertEqual(service.refreshCallCount, 0)
    }

    func testRestoreRetainsSafetyBackupWhenWallpaperActivatesAfterWrite() async throws {
        let home = makeTemporaryHome()
        let wallpaper = makeWallpaper(id: "RESTORE-ACTIVATED-AFTER-WRITE")
        try installManagedWallpaper(wallpaper, in: home)
        let paths = WallpaperPaths(homeDirectory: home)
        let previousCatalogue = try Data(contentsOf: paths.manifest)
        let service = FakeWallpaperService()
        var selectionReads = 0
        service.selectionReadHook = {
            selectionReads += 1
            if selectionReads == 5 {
                service.activeIDs = [wallpaper.id]
            }
        }
        let model = makeModel(service: service, home: home)

        await model.restoreLatestBackup()

        XCTAssertEqual(selectionReads, 6)
        XCTAssertEqual(model.activeAlert?.title, "Restore Needs Attention")
        XCTAssertEqual(model.activeAlert?.actions, [.reloadCatalogue, .openWallpaperSettings])
        XCTAssertTrue(model.activeAlert?.message.contains("safety backup") == true)
        XCTAssertTrue(model.wallpapers.isEmpty)
        XCTAssertEqual(model.activeAerialAssetIDs, [wallpaper.id])
        XCTAssertEqual(service.refreshCallCount, 0)
        let safetyBackup = try XCTUnwrap(model.latestBackupInfo())
        XCTAssertEqual(safetyBackup.operation, "restore")
        XCTAssertEqual(try Data(contentsOf: safetyBackup.url), previousCatalogue)
    }

    func testRestoreReportsConcurrentCatalogueAndReloadsCurrentEntries() async throws {
        let home = makeTemporaryHome()
        let wallpaper = makeWallpaper(id: "RESTORE-CONCURRENT-CATALOGUE")
        try installManagedWallpaper(wallpaper, in: home)
        let paths = WallpaperPaths(homeDirectory: home)
        let previousCatalogue = try Data(contentsOf: paths.manifest)
        var concurrentRoot = try XCTUnwrap(
            JSONSerialization.jsonObject(with: previousCatalogue) as? [String: Any]
        )
        concurrentRoot["concurrentUpdate"] = true
        let concurrentData = try JSONSerialization.data(withJSONObject: concurrentRoot, options: [.prettyPrinted])
        let manifestURL = paths.manifest
        let service = FakeWallpaperService()
        var selectionReads = 0
        service.selectionReadHook = {
            selectionReads += 1
            if selectionReads == 5 {
                service.activeIDs = [wallpaper.id]
                try? concurrentData.write(to: manifestURL, options: .atomic)
            }
        }
        let model = makeModel(service: service, home: home)

        await model.restoreLatestBackup()

        XCTAssertEqual(selectionReads, 6)
        XCTAssertEqual(model.activeAlert?.title, "Catalogue Changed During Restore")
        XCTAssertEqual(model.activeAlert?.actions, [.reloadCatalogue, .openWallpaperSettings])
        XCTAssertTrue(model.activeAlert?.message.contains("kept the current catalogue untouched") == true)
        XCTAssertEqual(model.wallpapers.map(\.id), [wallpaper.id])
        XCTAssertEqual(model.activeAerialAssetIDs, [wallpaper.id])
        XCTAssertEqual(try Data(contentsOf: manifestURL), concurrentData)
        XCTAssertEqual(service.refreshCallCount, 0)
        let safetyBackup = try XCTUnwrap(model.latestBackupInfo())
        XCTAssertEqual(safetyBackup.operation, "restore")
        XCTAssertEqual(try Data(contentsOf: safetyBackup.url), previousCatalogue)
    }

    func testRestoreReportsUnknownStatusWhenCatalogueDisappearsAfterWrite() async throws {
        let home = makeTemporaryHome()
        let wallpaper = makeWallpaper(id: "RESTORE-UNKNOWN-AFTER-WRITE")
        try installManagedWallpaper(wallpaper, in: home)
        let paths = WallpaperPaths(homeDirectory: home)
        let previousCatalogue = try Data(contentsOf: paths.manifest)
        let manifestURL = paths.manifest
        let service = FakeWallpaperService()
        var selectionReads = 0
        service.selectionReadHook = {
            selectionReads += 1
            if selectionReads == 5 {
                service.activeIDs = [wallpaper.id]
                try? FileManager.default.removeItem(at: manifestURL)
            }
        }
        let model = makeModel(service: service, home: home)

        await model.restoreLatestBackup()

        XCTAssertEqual(selectionReads, 6)
        XCTAssertEqual(model.activeAlert?.title, "Restore Status Unknown")
        XCTAssertEqual(model.activeAlert?.actions, [.reloadCatalogue, .openWallpaperSettings])
        XCTAssertTrue(model.activeAlert?.message.contains("safety backup") == true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: manifestURL.path))
        XCTAssertTrue(model.wallpapers.isEmpty)
        if case .unavailable = model.catalogueState { } else {
            XCTFail("Expected catalogue state to be unavailable after its manifest disappeared")
        }
        XCTAssertEqual(service.refreshCallCount, 0)
        let safetyBackup = try XCTUnwrap(model.latestBackupInfo())
        XCTAssertEqual(safetyBackup.operation, "restore")
        XCTAssertEqual(try Data(contentsOf: safetyBackup.url), previousCatalogue)
    }

    func testRestoreRefusesRemovalWhenSelectionCannotBeRead() async throws {
        let home = makeTemporaryHome()
        try installManagedWallpaper(makeWallpaper(id: "RESTORE-UNKNOWN"), in: home)
        let paths = WallpaperPaths(homeDirectory: home)
        let before = try Data(contentsOf: paths.manifest)
        let service = FakeWallpaperService()
        service.selectionReadError = TestError.storeUnreadable
        let model = makeModel(service: service, home: home)

        await model.restoreLatestBackup()

        XCTAssertEqual(model.activeAlert?.title, "Restore Failed")
        XCTAssertTrue(model.isSelectionStatusUnknown)
        XCTAssertEqual(try Data(contentsOf: paths.manifest), before)
        XCTAssertEqual(service.refreshCallCount, 0)
    }

    func testRestoreKeepsActiveAssetIncludedInConfirmedBackup() async throws {
        let home = makeTemporaryHome()
        let active = makeWallpaper(id: "RESTORE-KEPT")
        let other = makeWallpaper(id: "RESTORE-OTHER")
        try installManagedWallpapers([active, other], in: home)
        let service = FakeWallpaperService(activeIDs: [active.id])
        let model = makeModel(service: service, home: home)

        await model.restoreLatestBackup()

        XCTAssertEqual(model.activeAlert?.title, "Catalogue Restored")
        XCTAssertEqual(model.wallpapers.map(\.id), [active.id])
        XCTAssertEqual(model.activeAerialAssetIDs, [active.id])
        XCTAssertEqual(service.refreshCallCount, 1)
    }

    func testRestoreUsesConfirmedBackupEvenAfterNewerBackupAppears() async throws {
        let home = makeTemporaryHome()
        let first = makeWallpaper(id: "RESTORE-FIRST")
        try installManagedWallpaper(first, in: home)
        let paths = WallpaperPaths(homeDirectory: home)
        let store = ManifestStore(paths: paths)
        let confirmed = try XCTUnwrap(store.latestBackup())
        try Data("video".utf8).write(to: paths.videoURL(for: "RESTORE-LATER"))
        try Data("preview".utf8).write(to: paths.thumbnailURL(for: "RESTORE-LATER"))
        try store.addWallpaper(id: "RESTORE-LATER", title: "Later")
        XCTAssertNotEqual(store.latestBackup()?.url, confirmed.url)
        let service = FakeWallpaperService()
        let model = makeModel(service: service, home: home)

        await model.restoreLatestBackup(confirmed)

        XCTAssertEqual(model.activeAlert?.title, "Catalogue Restored")
        XCTAssertTrue(model.wallpapers.isEmpty)
        XCTAssertEqual(service.refreshCallCount, 1)
    }

    func testBrowsingHistoryIsReadOnlyAndOlderChoiceSurvivesNewerBackup() async throws {
        let home = makeTemporaryHome()
        let wallpaper = makeWallpaper(id: "RESTORE-HISTORY-CHOICE")
        try installManagedWallpaper(wallpaper, in: home)
        let paths = WallpaperPaths(homeDirectory: home)
        let store = ManifestStore(paths: paths)
        try store.renameWallpaper(id: wallpaper.id, title: "Second title")
        try store.renameWallpaper(id: wallpaper.id, title: "Third title")
        let service = FakeWallpaperService()
        let model = makeModel(service: service, home: home)
        let before = try Data(contentsOf: paths.manifest)
        let filesBefore = try FileManager.default.contentsOfDirectory(atPath: paths.backups.path)

        let history = try model.backupHistory()
        XCTAssertEqual(history.count, 3)
        let choice = history[1].snapshot()
        XCTAssertNotNil(choice.content)
        XCTAssertNotEqual(choice.url, history[0].url)
        // Browsing and choosing, then cancelling, cannot mutate the catalogue.
        XCTAssertEqual(try Data(contentsOf: paths.manifest), before)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: paths.backups.path)), Set(filesBefore))
        XCTAssertEqual(service.refreshCallCount, 0)

        try store.renameWallpaper(id: wallpaper.id, title: "Fourth title")
        await model.restoreLatestBackup(choice)

        XCTAssertEqual(model.activeAlert?.title, "Catalogue Restored")
        XCTAssertEqual(model.wallpapers.first?.title, wallpaper.title)
        XCTAssertEqual(service.refreshCallCount, 1)
    }

    func testRemovingTheHighlightedWallpaperClearsThePendingHighlight() async {
        let wallpaper = makeWallpaper(id: "C0D3X-0015")
        let service = FakeWallpaperService()
        let home = makeTemporaryHome()
        try! installManagedWallpaper(wallpaper, in: home)
        let model = makeModel(service: service, home: home)
        model.pendingLibraryHighlightID = wallpaper.id

        await model.removeWallpaper(wallpaper)

        XCTAssertNil(model.pendingLibraryHighlightID)
        XCTAssertTrue(model.wallpapers.isEmpty)
    }

    func testDisabledPostImportSettingRefreshesWithoutChangingWallpaper() async throws {
        let service = FakeWallpaperService(activeIDs: ["CURRENT-AERIAL"])
        let home = makeTemporaryHome()
        try installManagedWallpaper(makeWallpaper(id: "C0D3X-0005"), in: home)
        let model = makeModel(service: service, home: home, automaticActivationEnabled: { false })
        await model.reload()
        let wallpaper = try XCTUnwrap(model.wallpapers.first)

        let result = await model.applyPostImportWallpaperSetting(to: wallpaper)

        XCTAssertEqual(result, .installedOnly)
        XCTAssertEqual(
            model.importOutcome,
            ImportOutcome(wallpaper: wallpaper, activationResult: .installedOnly)
        )
        XCTAssertTrue(service.activatedAssetIDs.isEmpty)
        XCTAssertEqual(service.refreshCallCount, 1)
        XCTAssertEqual(model.activeAerialAssetIDs, Set(["CURRENT-AERIAL"]))
    }

    func testFailedPostImportActivationKeepsTheInstalledWallpaperRecoverable() async throws {
        let service = FakeWallpaperService(activeIDs: ["CURRENT-AERIAL"])
        service.activationError = TestError.activationFailed
        let home = makeTemporaryHome()
        try installManagedWallpaper(makeWallpaper(id: "C0D3X-0009"), in: home)
        let model = makeModel(service: service, home: home, automaticActivationEnabled: { true })
        await model.reload()
        let wallpaper = try XCTUnwrap(model.wallpapers.first)

        let result = await model.applyPostImportWallpaperSetting(to: wallpaper)

        XCTAssertEqual(result, .activationFailed)
        XCTAssertEqual(
            model.importOutcome,
            ImportOutcome(wallpaper: wallpaper, activationResult: .activationFailed)
        )
        XCTAssertEqual(service.activatedAssetIDs, [wallpaper.id])
        XCTAssertEqual(model.activeAerialAssetIDs, Set(["CURRENT-AERIAL"]))
        XCTAssertEqual(model.activationFailure, wallpaper)
        XCTAssertEqual(model.activationFailureMessage, TestError.activationFailed.localizedDescription)
    }

    func testActiveWallpaperCannotBeRemoved() async {
        let wallpaper = makeWallpaper(id: "C0D3X-0006")
        let service = FakeWallpaperService(activeIDs: [wallpaper.id])
        let model = makeModel(service: service)

        await model.removeWallpaper(wallpaper)

        XCTAssertEqual(model.activeAlert?.title, "Couldn’t Remove Wallpaper")
        XCTAssertEqual(model.activeAlert?.message, AerialDropError.activeWallpaperCannotBeRemoved.localizedDescription)
        XCTAssertEqual(service.refreshCallCount, 0)
    }

    func testActiveManagedWallpaperAvailabilityMatchesLoadedLibrary() {
        let wallpaper = makeWallpaper(id: "C0D3X-0011")
        let model = makeModel(service: FakeWallpaperService())
        model.wallpapers = [wallpaper]

        model.activeAerialAssetIDs = ["APPLE-AERIAL"]
        XCTAssertFalse(model.hasActiveManagedWallpaper)

        model.activeAerialAssetIDs = [wallpaper.id]
        XCTAssertTrue(model.hasActiveManagedWallpaper)
    }

    func testUnknownSelectionStatusKeepsRemovalRecoveryReachable() {
        let wallpaper = makeWallpaper(id: "C0D3X-0013")

        XCTAssertFalse(
            WallpaperActionAvailability(
                wallpaper: wallpaper,
                isActive: true,
                isAlreadySelected: true,
                isSelectionStatusUnknown: false,
                isWorking: false
            ).canRemove
        )
        XCTAssertTrue(
            WallpaperActionAvailability(
                wallpaper: wallpaper,
                isActive: true,
                isAlreadySelected: true,
                isSelectionStatusUnknown: true,
                isWorking: false
            ).canRemove
        )
    }

    func testWallpaperAlreadySelectedAutomaticAllowsBothFixedActionsAndProtectsRemoval() async throws {
        let h = try await makeRegisteredPairSelectionModel()

        for wallpaper in [h.day, h.night] {
            XCTAssertFalse(h.model.isWallpaperAlreadySelected(wallpaper))
            XCTAssertTrue(actionAvailability(for: wallpaper, model: h.model).canSetAsWallpaper)
            XCTAssertFalse(actionAvailability(for: wallpaper, model: h.model).canRemove)
            XCTAssertEqual(h.model.removalReadiness(for: [wallpaper.id]), .verifiedActive)
        }
        XCTAssertTrue(h.service.activatedAssetIDs.isEmpty)
    }

    func testWallpaperAlreadySelectedFixedDayDisablesOnlyDayAndProtectsBothMembers() async throws {
        let h = try await makeRegisteredPairSelectionModel()
        h.service.activeIDs = [h.day.id]
        h.service.selectionInspection = selectionInspection(.fixedVariant(assetID: h.day.id))
        await h.model.reload()

        XCTAssertTrue(h.model.isWallpaperAlreadySelected(h.day))
        XCTAssertFalse(actionAvailability(for: h.day, model: h.model).canSetAsWallpaper)
        XCTAssertFalse(h.model.isWallpaperAlreadySelected(h.night))
        XCTAssertTrue(actionAvailability(for: h.night, model: h.model).canSetAsWallpaper)
        for wallpaper in [h.day, h.night] {
            XCTAssertTrue(h.model.activeAerialAssetIDs.contains(wallpaper.id))
            XCTAssertFalse(actionAvailability(for: wallpaper, model: h.model).canRemove)
            XCTAssertEqual(h.model.removalReadiness(for: [wallpaper.id]), .verifiedActive)
        }
    }

    func testWallpaperAlreadySelectedPendingFixedMatchKeepsRetryReachable() async throws {
        let h = try await makeRegisteredPairSelectionModel()
        h.service.activeIDs = [h.day.id]
        h.service.selectionInspection = selectionInspection(.fixedVariant(assetID: h.day.id))
        h.defaults.set([h.day.id, h.night.id], forKey: AppPreferences.pendingDayNightAssetIDsKey)
        await h.model.reload()

        XCTAssertTrue(h.model.isDayNightRecoveryPending)
        XCTAssertFalse(h.model.isWallpaperAlreadySelected(h.day))
        XCTAssertTrue(actionAvailability(for: h.day, model: h.model).canSetAsWallpaper)
        XCTAssertFalse(actionAvailability(for: h.day, model: h.model).canRemove)
        XCTAssertEqual(h.model.removalReadiness(for: [h.day.id, h.night.id]), .verifiedActive)
    }

    func testWallpaperAlreadySelectedMalformedProtectionKeepsRetryReachable() async throws {
        let h = try await makeRegisteredPairSelectionModel()
        h.service.activeIDs = [h.day.id]
        h.service.selectionInspection = selectionInspection(.fixedVariant(assetID: h.day.id))
        await h.model.reload()
        XCTAssertTrue(h.model.isWallpaperAlreadySelected(h.day))

        // A newly malformed guard must prevent disabling retry even before
        // the next refresh updates the observable recovery flag.
        h.defaults.set("unreadable protection", forKey: AppPreferences.pendingDayNightAssetIDsKey)
        XCTAssertFalse(h.model.isWallpaperAlreadySelected(h.day))
        await h.model.reload()
        XCTAssertTrue(h.model.isDayNightRecoveryPending)
        XCTAssertTrue(actionAvailability(for: h.day, model: h.model).canSetAsWallpaper)
        XCTAssertEqual(h.model.removalReadiness(for: [h.day.id]), .unknown)
    }

    func testWallpaperAlreadySelectedFailedRefreshDoesNotReuseStaleFixedInspection() async throws {
        let h = try await makeRegisteredPairSelectionModel()
        h.service.activeIDs = [h.day.id]
        h.service.selectionInspection = selectionInspection(.fixedVariant(assetID: h.day.id))
        await h.model.reload()
        XCTAssertTrue(h.model.isWallpaperAlreadySelected(h.day))

        h.service.selectionReadError = TestError.storeUnreadable
        await h.model.reload()

        XCTAssertTrue(h.model.isSelectionStatusUnknown)
        XCTAssertTrue(h.model.activeAerialAssetIDs.contains(h.day.id))
        XCTAssertFalse(h.model.isWallpaperAlreadySelected(h.day))
        let availability = actionAvailability(for: h.day, model: h.model)
        XCTAssertTrue(availability.canSetAsWallpaper)
        XCTAssertTrue(availability.canRemove) // Existing recovery acknowledgement remains reachable.
        XCTAssertEqual(h.model.removalReadiness(for: [h.day.id]), .unknown)
    }

    func testWallpaperAlreadySelectedUnknownTypedModeAllowsExplicitReapply() async throws {
        let h = try await makeRegisteredPairSelectionModel()
        h.service.activeIDs = [h.day.id]
        h.service.selectionInspection = nil
        await h.model.reload()

        XCTAssertFalse(h.model.isSelectionStatusUnknown)
        XCTAssertFalse(h.model.isWallpaperAlreadySelected(h.day))
        XCTAssertTrue(actionAvailability(for: h.day, model: h.model).canSetAsWallpaper)
        XCTAssertFalse(actionAvailability(for: h.day, model: h.model).canRemove)
    }

    func testWallpaperAlreadySelectedMixedFixedTargetsAllowBothActions() async throws {
        let h = try await makeRegisteredPairSelectionModel()
        h.service.activeIDs = [h.day.id, h.night.id]
        h.service.selectionInspection = AerialSelectionInspection(targets: [
            AerialTargetSelection(target: .allSpacesAndDisplays, rawAssetIDs: [h.day.id],
                                  recognizedSelection: .fixedVariant(assetID: h.day.id)),
            AerialTargetSelection(target: .systemDefault, rawAssetIDs: [h.night.id],
                                  recognizedSelection: .fixedVariant(assetID: h.night.id))
        ])
        await h.model.reload()

        for wallpaper in [h.day, h.night] {
            XCTAssertFalse(h.model.isWallpaperAlreadySelected(wallpaper))
            XCTAssertTrue(actionAvailability(for: wallpaper, model: h.model).canSetAsWallpaper)
            XCTAssertFalse(actionAvailability(for: wallpaper, model: h.model).canRemove)
        }
    }

    func testWallpaperAlreadySelectedLegacyOrdinaryActiveDisablesSet() async throws {
        let home = makeTemporaryHome()
        let wallpaper = makeWallpaper(id: UUID().uuidString)
        try installManagedWallpaper(wallpaper, in: home)
        let model = makeModel(service: FakeWallpaperService(activeIDs: [wallpaper.id]), home: home,
                              preferencesDefaults: makeSelectionTestDefaults())
        await model.reload()
        let installed = try XCTUnwrap(model.wallpapers.first)

        XCTAssertNil(model.registeredDayNightPair)
        XCTAssertTrue(model.isWallpaperAlreadySelected(installed))
        XCTAssertFalse(actionAvailability(for: installed, model: model).canSetAsWallpaper)
        XCTAssertFalse(actionAvailability(for: installed, model: model).canRemove)
    }

    func testRemoveAllBlocksOnlyActiveManagedWallpapers() async {
        let wallpaper = makeWallpaper(id: "C0D3X-0007")
        let service = FakeWallpaperService(activeIDs: [wallpaper.id])
        let home = makeTemporaryHome()
        try! installManagedWallpaper(wallpaper, in: home)
        let model = makeModel(service: service, home: home)

        await model.removeAllWallpapers(confirmedIDs: [wallpaper.id])

        XCTAssertEqual(model.activeAlert?.title, "Couldn’t Remove Wallpapers")
        XCTAssertEqual(model.activeAlert?.message, AerialDropError.activeWallpaperCannotBeRemoved.localizedDescription)
        XCTAssertEqual(service.refreshCallCount, 0)
    }

    func testBulkRemoveRemovesOnlyTheSelectedWallpapers() async throws {
        let home = makeTemporaryHome()
        let first = makeWallpaper(id: "C0D3X-0100")
        let second = makeWallpaper(id: "C0D3X-0101")
        let third = makeWallpaper(id: "C0D3X-0102")
        try installManagedWallpapers([first, second, third], in: home)
        let service = FakeWallpaperService()
        let model = makeModel(service: service, home: home)
        await model.reload()
        XCTAssertEqual(model.wallpapers.count, 3)

        await model.removeWallpapers([first, second])

        XCTAssertEqual(model.wallpapers.map(\.id), [third.id])
        XCTAssertEqual(service.refreshCallCount, 1)
        XCTAssertNil(model.activeAlert)
        XCTAssertFalse(model.isWorking)
    }

    func testBulkRemoveRefusesAnActiveWallpaperWithoutRemovingAnything() async throws {
        let home = makeTemporaryHome()
        let first = makeWallpaper(id: "C0D3X-0110")
        let second = makeWallpaper(id: "C0D3X-0111")
        try installManagedWallpapers([first, second], in: home)
        let service = FakeWallpaperService(activeIDs: [first.id])
        let model = makeModel(service: service, home: home)
        await model.reload()

        await model.removeWallpapers([first, second])

        XCTAssertEqual(model.wallpapers.count, 2)
        XCTAssertEqual(model.activeAlert?.title, "Couldn’t Remove Wallpapers")
        XCTAssertEqual(model.activeAlert?.message, AerialDropError.activeWallpaperCannotBeRemoved.localizedDescription)
        XCTAssertEqual(service.refreshCallCount, 0)
    }

    func testPartialBulkRemovalKeepsSurvivorsAndRetryRechecksSelection() async throws {
        let home = makeTemporaryHome()
        let first = makeWallpaper(id: "BULK-RETRY-A")
        let second = makeWallpaper(id: "BULK-RETRY-B")
        try installManagedWallpapers([first, second], in: home)
        let paths = WallpaperPaths(homeDirectory: home)
        let store = ManifestStore(paths: paths)
        let service = FakeWallpaperService()
        service.selectionReadHook = {
            if let ids = try? store.importedWallpapers().map(\.id), !ids.contains(first.id) {
                service.activeIDs = [second.id]
            }
        }
        let model = makeModel(service: service, home: home)
        await model.reload()
        model.pendingLibraryHighlightID = second.id

        await model.removeWallpapers([first, second])

        let recovery = try XCTUnwrap(model.bulkRemovalRecovery)
        XCTAssertEqual(recovery.requestedIDs, [first.id, second.id])
        XCTAssertEqual(recovery.remainingIDs, [second.id])
        XCTAssertTrue(recovery.catalogueVerified)
        XCTAssertEqual(model.bulkRemovalRetryWallpapers.map(\.id), [second.id])
        XCTAssertEqual(model.pendingLibraryHighlightID, second.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.videoURL(for: first.id).path))

        // A retry cannot inherit permission to remove an active item or an
        // earlier acknowledgement when current selection is unreadable.
        service.selectionReadHook = nil
        await model.removeWallpapers(model.bulkRemovalRetryWallpapers, allowingUnverifiedSelection: true)
        XCTAssertEqual(model.bulkRemovalRecovery?.remainingIDs, [second.id])
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.videoURL(for: second.id).path))
        service.activeIDs = []
        service.selectionReadError = TestError.storeUnreadable
        await model.removeWallpapers(model.bulkRemovalRetryWallpapers)
        XCTAssertEqual(model.bulkRemovalRecovery?.remainingIDs, [second.id])
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.videoURL(for: second.id).path))

        service.selectionReadError = nil
        await model.removeWallpapers(model.bulkRemovalRetryWallpapers)
        XCTAssertTrue(model.wallpapers.isEmpty)
        XCTAssertNil(model.bulkRemovalRecovery)
        XCTAssertNil(model.pendingLibraryHighlightID)
    }

    func testUnknownBulkOutcomeRetainsRequestUntilSuccessfulCatalogueRead() async throws {
        let home = makeTemporaryHome()
        let first = makeWallpaper(id: "BULK-UNKNOWN-A")
        let second = makeWallpaper(id: "BULK-UNKNOWN-B")
        try installManagedWallpapers([first, second], in: home)
        let paths = WallpaperPaths(homeDirectory: home)
        let store = ManifestStore(paths: paths)
        let service = FakeWallpaperService()
        service.selectionReadHook = {
            if let ids = try? store.importedWallpapers().map(\.id), !ids.contains(first.id) {
                service.activeIDs = [second.id]
            }
        }
        var currentCatalogue: Data?
        service.refreshHook = {
            currentCatalogue = try? Data(contentsOf: paths.manifest)
            try? FileManager.default.removeItem(at: paths.manifest)
        }
        let model = makeModel(service: service, home: home)
        await model.reload()
        model.pendingLibraryHighlightID = second.id

        await model.removeWallpapers([first, second])

        XCTAssertEqual(model.bulkRemovalRecovery?.remainingIDs, [first.id, second.id])
        XCTAssertEqual(model.bulkRemovalRecovery?.catalogueVerified, false)
        XCTAssertTrue(model.bulkRemovalRetryWallpapers.isEmpty)
        XCTAssertEqual(model.pendingLibraryHighlightID, second.id)
        service.refreshHook = nil
        service.selectionReadHook = nil
        try XCTUnwrap(currentCatalogue).write(to: paths.manifest)
        await model.reload()

        XCTAssertEqual(model.bulkRemovalRecovery?.remainingIDs, [second.id])
        XCTAssertEqual(model.bulkRemovalRecovery?.catalogueVerified, true)
        XCTAssertEqual(model.bulkRemovalRetryWallpapers.map(\.id), [second.id])
    }

    func testSuccessfulBulkMutationWithFailedReloadDoesNotClaimVerifiedCompletion() async throws {
        let home = makeTemporaryHome()
        let wallpaper = makeWallpaper(id: "BULK-READ-FAILURE")
        try installManagedWallpaper(wallpaper, in: home)
        let paths = WallpaperPaths(homeDirectory: home)
        let service = FakeWallpaperService()
        var committedCatalogue: Data?
        service.refreshHook = {
            committedCatalogue = try? Data(contentsOf: paths.manifest)
            try? FileManager.default.removeItem(at: paths.manifest)
        }
        let model = makeModel(service: service, home: home)
        await model.reload()

        await model.removeWallpapers([wallpaper])

        XCTAssertEqual(model.bulkRemovalRecovery?.remainingIDs, [wallpaper.id])
        XCTAssertEqual(model.bulkRemovalRecovery?.catalogueVerified, false)
        XCTAssertTrue(model.activeAlert?.message.contains("status could not be checked") == true)
        service.refreshHook = nil
        try XCTUnwrap(committedCatalogue).write(to: paths.manifest)
        await model.reload()
        XCTAssertNil(model.bulkRemovalRecovery)
    }

    func testBulkRemoveReportsPartialFailureCounts() async throws {
        let home = makeTemporaryHome()
        let first = makeWallpaper(id: "C0D3X-0130")
        let second = makeWallpaper(id: "C0D3X-0131")
        try installManagedWallpapers([first, second], in: home)
        // An entry whose manifest record has vanished underneath the app:
        // its removal throws wallpaperNotFound while the others succeed.
        let ghost = makeWallpaper(id: "C0D3X-0132")
        let service = FakeWallpaperService()
        let model = makeModel(service: service, home: home)
        await model.reload()

        await model.removeWallpapers([first, second, ghost])

        XCTAssertTrue(model.wallpapers.isEmpty)
        XCTAssertEqual(model.activeAlert?.title, "Couldn’t Remove Wallpapers")
        XCTAssertEqual(model.activeAlert?.message.contains("Removed 2 of 3 wallpapers"), true)
        XCTAssertEqual(service.refreshCallCount, 1)
    }

    func testBulkRemoveClearsThePendingHighlightForRemovedWallpapers() async throws {
        let home = makeTemporaryHome()
        let first = makeWallpaper(id: "C0D3X-0120")
        let second = makeWallpaper(id: "C0D3X-0121")
        try installManagedWallpapers([first, second], in: home)
        let model = makeModel(service: FakeWallpaperService(), home: home)
        await model.reload()
        model.pendingLibraryHighlightID = first.id

        await model.removeWallpapers([first])

        XCTAssertNil(model.pendingLibraryHighlightID)
    }

    func testRemoveAllDoesNotTreatAnAppleAerialAsManaged() async {
        let wallpaper = makeWallpaper(id: "C0D3X-0008")
        let service = FakeWallpaperService(activeIDs: ["APPLE-AERIAL"])
        let home = makeTemporaryHome()
        try! installManagedWallpaper(wallpaper, in: home)
        let model = makeModel(service: service, home: home)

        await model.removeAllWallpapers(confirmedIDs: [wallpaper.id])

        XCTAssertNil(model.activeAlert)
        XCTAssertEqual(service.refreshCallCount, 1)
        XCTAssertTrue(model.wallpapers.isEmpty)
    }

    func testLibrarySortOrderByRecentlyAddedAndTitle() {
        let alpha = makeWallpaper(id: "C0D3X-0200")
        let mid = makeWallpaper(id: "C0D3X-0201")
        let newest = makeWallpaper(id: "C0D3X-0202")
        let wallpapers = [
            ManagedWallpaper(id: mid.id, title: "Mid", videoURL: mid.videoURL, thumbnailURL: mid.thumbnailURL, preferredOrder: 1),
            ManagedWallpaper(id: newest.id, title: "Newest", videoURL: newest.videoURL, thumbnailURL: newest.thumbnailURL, preferredOrder: 2),
            ManagedWallpaper(id: alpha.id, title: "Alpha", videoURL: alpha.videoURL, thumbnailURL: alpha.thumbnailURL, preferredOrder: 0)
        ]

        XCTAssertEqual(wallpapers.sortedForLibrary(.title).map(\.title), ["Mid", "Newest", "Alpha"])
        XCTAssertEqual(wallpapers.sortedForLibrary(.recentlyAdded).map(\.title), ["Newest", "Mid", "Alpha"])
    }

    func testLibrarySortOrderHandlesMissingPreferredOrder() {
        let ordered = makeWallpaper(id: "C0D3X-0210")
        let legacy = makeWallpaper(id: "C0D3X-0211")
        let wallpapers = [
            ManagedWallpaper(id: legacy.id, title: "Legacy", videoURL: legacy.videoURL, thumbnailURL: legacy.thumbnailURL, preferredOrder: nil),
            ManagedWallpaper(id: ordered.id, title: "Ordered", videoURL: ordered.videoURL, thumbnailURL: ordered.thumbnailURL, preferredOrder: 0)
        ]

        XCTAssertEqual(wallpapers.sortedForLibrary(.recentlyAdded).map(\.title), ["Ordered", "Legacy"])
    }

    func testReloadMarksSelectionStatusUnknownWhenTheStoreIsUnreadable() async throws {
        let home = makeTemporaryHome()
        try installEmptyManifest(in: home)
        let service = FakeWallpaperService()
        service.selectionReadError = TestError.storeUnreadable
        let model = makeModel(service: service, home: home)

        await model.reload()

        XCTAssertEqual(model.catalogueState, .ready)
        XCTAssertTrue(model.isSelectionStatusUnknown)

        service.selectionReadError = nil
        await model.reload()

        XCTAssertFalse(model.isSelectionStatusUnknown)
    }

    func testRemovalReadinessRefreshesTheSelectionBeforeConfirmation() {
        let wallpaper = makeWallpaper(id: "C0D3X-0010")
        let service = FakeWallpaperService()
        let model = makeModel(service: service)

        XCTAssertEqual(
            model.removalReadiness(for: [wallpaper.id]),
            .verifiedInactive
        )
        XCTAssertFalse(model.isSelectionStatusUnknown)

        service.activeIDs = [wallpaper.id]
        XCTAssertEqual(
            model.removalReadiness(for: [wallpaper.id]),
            .verifiedActive
        )
        XCTAssertEqual(model.activeAerialAssetIDs, [wallpaper.id])

        service.selectionReadError = TestError.storeUnreadable
        XCTAssertEqual(model.removalReadiness(for: [wallpaper.id]), .unknown)
        XCTAssertTrue(model.isSelectionStatusUnknown)
    }

    func testMissingOrdinaryWallpaperDoesNotBlockOtherActivationOrRemoval() async throws {
        let home = makeTemporaryHome()
        let intact = makeWallpaper(id: "C0D3X-MISSING-001")
        let missing = makeWallpaper(id: "C0D3X-MISSING-002")
        try installManagedWallpapers([intact, missing], in: home)
        let paths = WallpaperPaths(homeDirectory: home)
        try FileManager.default.removeItem(at: paths.videoURL(for: missing.id))

        let service = FakeWallpaperService()
        let model = makeModel(service: service, home: home)
        await model.reload()

        XCTAssertEqual(model.catalogueState, .ready)
        let loadedIntact = try XCTUnwrap(model.wallpapers.first { $0.id == intact.id })
        let loadedMissing = try XCTUnwrap(model.wallpapers.first { $0.id == missing.id })
        XCTAssertFalse(loadedMissing.videoExists)

        await model.activateWallpaper(loadedIntact)
        XCTAssertEqual(service.activatedAssetIDs, [intact.id])
        XCTAssertNil(model.activationFailure)

        await model.removeWallpaper(loadedMissing)
        XCTAssertNil(model.activeAlert)
        XCTAssertEqual(model.wallpapers.map(\.id), [intact.id])
    }

    func testRemovalStopsWhenTheSelectionStoreIsUnreadableWithoutAcknowledgement() async {
        let wallpaper = makeWallpaper(id: "C0D3X-0010")
        let service = FakeWallpaperService()
        let home = makeTemporaryHome()
        try! installManagedWallpaper(wallpaper, in: home)
        let model = makeModel(service: service, home: home)
        await model.reload()
        XCTAssertEqual(model.removalReadiness(for: [wallpaper.id]), .verifiedInactive)

        // Simulate the private store becoming unreadable after the safe dialog
        // was presented but before its destructive action executes.
        service.selectionReadError = TestError.storeUnreadable

        await model.removeWallpaper(wallpaper)

        XCTAssertEqual(model.activeAlert?.title, "Couldn’t Remove Wallpaper")
        XCTAssertEqual(
            model.activeAlert?.message,
            AerialDropError.wallpaperSelectionUnknownForRemoval.localizedDescription
        )
        XCTAssertEqual(model.wallpapers.map(\.id), [wallpaper.id])
        XCTAssertEqual(service.refreshCallCount, 0)
    }

    func testRemovalProceedsAfterExplicitUnknownSelectionAcknowledgement() async {
        let wallpaper = makeWallpaper(id: "C0D3X-0010")
        let service = FakeWallpaperService(activeIDs: [wallpaper.id])
        service.selectionReadError = TestError.storeUnreadable
        let home = makeTemporaryHome()
        try! installManagedWallpaper(wallpaper, in: home)
        let model = makeModel(service: service, home: home)

        await model.removeWallpaper(
            wallpaper,
            allowingUnverifiedSelection: true
        )

        XCTAssertNil(model.activeAlert)
        XCTAssertEqual(service.refreshCallCount, 1)
        XCTAssertTrue(model.wallpapers.isEmpty)
    }

    func testBulkRemovalRequiresUnknownSelectionAcknowledgement() async throws {
        let home = makeTemporaryHome()
        let first = makeWallpaper(id: "C0D3X-0140")
        let second = makeWallpaper(id: "C0D3X-0141")
        try installManagedWallpapers([first, second], in: home)
        let service = FakeWallpaperService()
        service.selectionReadError = TestError.storeUnreadable
        let model = makeModel(service: service, home: home)
        await model.reload()

        await model.removeWallpapers([first, second])

        XCTAssertEqual(model.wallpapers.count, 2)
        XCTAssertEqual(service.refreshCallCount, 0)
        XCTAssertEqual(
            model.activeAlert?.message,
            AerialDropError.wallpaperSelectionUnknownForRemoval.localizedDescription
        )

        model.activeAlert = nil
        await model.removeWallpapers(
            [first, second],
            allowingUnverifiedSelection: true
        )

        XCTAssertTrue(model.wallpapers.isEmpty)
        XCTAssertEqual(service.refreshCallCount, 1)
        XCTAssertNil(model.activeAlert)
    }

    func testRemoveAllRequiresUnknownSelectionAcknowledgement() async {
        let wallpaper = makeWallpaper(id: "C0D3X-0142")
        let home = makeTemporaryHome()
        try! installManagedWallpaper(wallpaper, in: home)
        let service = FakeWallpaperService()
        service.selectionReadError = TestError.storeUnreadable
        let model = makeModel(service: service, home: home)
        await model.reload()

        await model.removeAllWallpapers(confirmedIDs: [wallpaper.id])

        XCTAssertEqual(model.wallpapers.map(\.id), [wallpaper.id])
        XCTAssertEqual(service.refreshCallCount, 0)
        XCTAssertEqual(
            model.activeAlert?.message,
            AerialDropError.wallpaperSelectionUnknownForRemoval.localizedDescription
        )

        model.activeAlert = nil
        await model.removeAllWallpapers(confirmedIDs: [wallpaper.id], allowingUnverifiedSelection: true)

        XCTAssertTrue(model.wallpapers.isEmpty)
        XCTAssertEqual(service.refreshCallCount, 1)
        XCTAssertNil(model.activeAlert)
    }

    func testImportFailureProducesATitledAlert() async throws {
        let home = makeTemporaryHome()
        try installEmptyManifest(in: home)
        let suiteName = "AerialDropImportAlertTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let model = makeModel(
            service: FakeWallpaperService(),
            home: home,
            preferencesDefaults: defaults
        )
        model.catalogueState = .ready
        model.isSelectedVideoValid = true
        model.selectedVideo = URL(fileURLWithPath: "/tmp/aerialdrop-nothing-here.mov")
        model.title = "Ghost"

        model.importSelectedVideo()
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while model.activeAlert == nil, ContinuousClock.now < deadline {
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(10))
        }

        XCTAssertEqual(model.activeAlert?.title, "Couldn’t Import the Video")
        XCTAssertFalse(model.activeAlert?.message.isEmpty ?? true)
        XCTAssertFalse(model.isWorking)
        XCTAssertEqual(model.stage, .idle)
    }

    func testValidateCatalogueFailureProducesATitledAlert() {
        let model = makeModel(service: FakeWallpaperService())

        model.validateCatalogue()

        XCTAssertEqual(model.activeAlert?.title, "Catalogue Problem")
        XCTAssertFalse(model.activeAlert?.message.isEmpty ?? true)
    }

    func testValidateCatalogueSuccessProducesATitledAlert() throws {
        let home = makeTemporaryHome()
        try installEmptyManifest(in: home)
        let model = makeModel(service: FakeWallpaperService(), home: home)

        model.validateCatalogue()

        XCTAssertEqual(model.activeAlert?.title, "Catalogue Valid")
    }

    func testRepairIsAvailableForAnAlreadySelectedWallpaper() async throws {
        let home = makeTemporaryHome()
        let wallpaper = makeWallpaper(id: "ACTIVE-REPAIR")
        try installManagedWallpaper(wallpaper, in: home)
        let paths = WallpaperPaths(homeDirectory: home)
        var bundled = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: paths.manifest)) as? [String: Any])
        bundled["version"] = 2
        let bundledData = try JSONSerialization.data(withJSONObject: bundled)
        let store = ManifestStore(paths: paths, bundledManifestReader: { bundledData })
        let service = FakeWallpaperService(activeIDs: [wallpaper.id])
        let model = AppModel(paths: paths, manifestStore: store, systemService: service, automaticallyReload: false)

        await model.reload()
        XCTAssertTrue(model.isWallpaperAlreadySelected(wallpaper))
        await model.performCatalogueCompatibilityRepair()

        XCTAssertEqual(model.activeAlert?.title, "Catalogue Updated")
        XCTAssertEqual(service.refreshCallCount, 1)
        XCTAssertEqual(try store.assessCatalogueCompatibility(), .current)
        XCTAssertTrue(model.isWallpaperAlreadySelected(wallpaper))
        await model.performCatalogueCompatibilityRepair()
        XCTAssertEqual(model.activeAlert?.title, "Catalogue Already Current")
        XCTAssertEqual(service.refreshCallCount, 2)
    }

    func testReloadReportsEligibleRepairWithoutChangingCatalogue() async throws {
        let home = makeTemporaryHome()
        let wallpaper = makeWallpaper(id: "READ-ONLY-STATUS")
        try installManagedWallpaper(wallpaper, in: home)
        let paths = WallpaperPaths(homeDirectory: home)
        let original = try Data(contentsOf: paths.manifest)
        var bundled = try XCTUnwrap(JSONSerialization.jsonObject(with: original) as? [String: Any])
        bundled["version"] = 2
        let bundledData = try JSONSerialization.data(withJSONObject: bundled)
        let store = ManifestStore(paths: paths, bundledManifestReader: { bundledData })
        let model = AppModel(paths: paths, manifestStore: store, systemService: FakeWallpaperService(), automaticallyReload: false)
        await model.reload()
        XCTAssertEqual(model.catalogueCompatibilityStatus, .repairAvailable)
        XCTAssertEqual(try Data(contentsOf: paths.manifest), original)
        model.validateCatalogue()
        XCTAssertEqual(model.activeAlert?.title, "Catalogue Problem")
        XCTAssertEqual(model.activeAlert?.message, CatalogueRepairNeeded.required.localizedDescription)
        await model.refreshCataloguePreservingContent()
        XCTAssertEqual(model.catalogueCompatibilityStatus, .repairAvailable)
        XCTAssertEqual(try Data(contentsOf: paths.manifest), original)
    }

    func testCompatibilityReadFailureKeepsLoadedLibraryAndReportsStatus() async throws {
        let home = makeTemporaryHome()
        let wallpaper = makeWallpaper(id: "UNREADABLE-STATUS")
        try installManagedWallpaper(wallpaper, in: home)
        let paths = WallpaperPaths(homeDirectory: home)
        let store = ManifestStore(paths: paths, bundledManifestReader: { throw TestError.storeUnreadable })
        let model = AppModel(paths: paths, manifestStore: store, systemService: FakeWallpaperService(), automaticallyReload: false)
        await model.reload()
        XCTAssertEqual(model.wallpapers.map(\.id), [wallpaper.id])
        XCTAssertEqual(model.catalogueCompatibilityStatus, .unavailable(TestError.storeUnreadable.localizedDescription))
        await model.refreshCataloguePreservingContent()
        XCTAssertEqual(model.wallpapers.map(\.id), [wallpaper.id])
        XCTAssertEqual(model.catalogueCompatibilityStatus, .unavailable(TestError.storeUnreadable.localizedDescription))
    }

    func testRepairConflictKeepsCatalogueUnchanged() async throws {
        let home = makeTemporaryHome()
        let wallpaper = makeWallpaper(id: "CONFLICT-REPAIR")
        try installManagedWallpaper(wallpaper, in: home)
        let paths = WallpaperPaths(homeDirectory: home)
        let original = try Data(contentsOf: paths.manifest)
        var bundled = try XCTUnwrap(JSONSerialization.jsonObject(with: original) as? [String: Any])
        bundled["version"] = 2
        var assets = try XCTUnwrap(bundled["assets"] as? [[String: Any]])
        assets[0]["url-4K-SDR-240FPS"] = "https://example.invalid/different.mov"
        bundled["assets"] = assets
        let bundledData = try JSONSerialization.data(withJSONObject: bundled)
        let store = ManifestStore(paths: paths, bundledManifestReader: { bundledData })
        let service = FakeWallpaperService(activeIDs: [wallpaper.id])
        let model = AppModel(paths: paths, manifestStore: store, systemService: service, automaticallyReload: false)

        await model.performCatalogueCompatibilityRepair()

        XCTAssertEqual(model.activeAlert?.title, "Couldn’t Repair Catalogue")
        XCTAssertEqual(service.refreshCallCount, 0)
        XCTAssertEqual(try Data(contentsOf: paths.manifest), original)
    }

    func testImportPreflightStopsBeforeEncodingWhenCompatibilityCheckFails() async throws {
        let home = makeTemporaryHome()
        try installEmptyManifest(in: home)
        let processor = SuspendedVideoProcessor()
        let model = AppModel(
            paths: WallpaperPaths(homeDirectory: home),
            catalogueCompatibilityOverride: { throw TestError.storeUnreadable },
            systemService: FakeWallpaperService(), videoProcessor: processor,
            automaticallyReload: false
        )
        await model.reload()
        model.selectedVideo = home.appending(path: "source.mov")
        model.isSelectedVideoValid = true
        model.title = "Example"
        model.importSelectedVideo()
        await waitUntil { model.activeAlert != nil }
        XCTAssertEqual(model.activeAlert?.title, "Couldn’t Import the Video")
        let request = await processor.request(at: 0)
        XCTAssertNil(request)
    }

    func testImportKeepsMediaWhenCompatibilityChangesAfterManifestWrite() async throws {
        let home = makeTemporaryHome()
        try installEmptyManifest(in: home)
        let paths = WallpaperPaths(homeDirectory: home)
        let initial = try Data(contentsOf: paths.manifest)
        var changedRoot = try XCTUnwrap(JSONSerialization.jsonObject(with: initial) as? [String: Any])
        changedRoot["version"] = 2
        let changed = try JSONSerialization.data(withJSONObject: changedRoot)
        let store = ManifestStore(paths: paths, bundledManifestReader: {
            let data = try Data(contentsOf: paths.manifest)
            let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let assets = try XCTUnwrap(root["assets"] as? [[String: Any]])
            return assets.isEmpty ? initial : changed
        })
        let processor = SuspendedVideoProcessor()
        let model = AppModel(paths: paths, manifestStore: store, systemService: FakeWallpaperService(),
                             videoProcessor: processor, automaticallyReload: false,
                             availableCapacityProvider: { _ in nil })
        await model.reload()
        model.selectedVideo = home.appending(path: "source.mov")
        model.isSelectedVideoValid = true
        model.title = "Race"
        model.sourceResolution = CGSize(width: 1920, height: 1080)
        model.importSelectedVideo()
        let request = try await waitForEncode(processor, index: 0)
        try await processor.completeEncode(0)
        await waitUntil { !model.isWorking }

        let id = request.destination.deletingPathExtension().lastPathComponent
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.videoURL(for: id).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.thumbnailURL(for: id).path))
        XCTAssertEqual(try store.importedWallpapers().map(\.id), [id])
        XCTAssertNil(model.activeAlert)
        XCTAssertNotNil(model.latestBackupInfo())
        XCTAssertEqual(model.importOutcome?.wallpaper.id, id)
        XCTAssertEqual(model.importOutcome?.activationResult, .compatibilityNeedsAttention)
        XCTAssertFalse(model.canImport)
    }

    func testInstalledOnlyCompatibilityFailureDoesNotOfferActivationRetry() async throws {
        let home = makeTemporaryHome()
        let wallpaper = makeWallpaper(id: "NO-AUTO-ACTIVATION")
        try installManagedWallpaper(wallpaper, in: home)
        let service = FakeWallpaperService()
        let model = AppModel(
            paths: WallpaperPaths(homeDirectory: home),
            catalogueCompatibilityOverride: { throw TestError.storeUnreadable },
            systemService: service, automaticallyReload: false
        )
        let result = await model.applyPostImportWallpaperSetting(
            to: wallpaper, automaticallyActivate: false
        )
        XCTAssertEqual(result, .compatibilityNeedsAttention)
        XCTAssertNil(model.activationFailure)
        XCTAssertEqual(model.activeAlert?.title, "Catalogue Needs Attention")
        XCTAssertTrue(service.activatedAssetIDs.isEmpty)
    }

    func testImportReservesBusyStateAndCapturesDraftBeforeTaskStarts() async throws {
        let home = makeTemporaryHome()
        let existing = makeWallpaper(id: "BUSY-EXISTING")
        try installManagedWallpaper(existing, in: home)
        let service = FakeWallpaperService()
        let processor = SuspendedVideoProcessor()
        let source = home.appending(path: "source.mov")
        let sourceSize = CGSize(width: 1920, height: 1080)
        let options = ConversionOptions(cropOffset: 0.25, outputHeightCap: 720, quality: .high)
        var automaticallyActivate = false
        let model = makeModel(
            service: service,
            home: home,
            automaticActivationEnabled: { automaticallyActivate },
            availableCapacityProvider: { _ in requiredImportStorageBytes(sourceSize: sourceSize, options: options) },
            videoProcessor: processor
        )
        await model.reload()
        model.selectedVideo = source
        model.isSelectedVideoValid = true
        model.title = "Captured Name"
        model.sourceResolution = sourceSize
        model.cropOffset = options.cropOffset
        model.outputHeightCap = options.outputHeightCap
        model.conversionQuality = options.quality

        model.importSelectedVideo()
        XCTAssertTrue(model.isWorking)
        XCTAssertEqual(model.stage, .validating)
        model.importSelectedVideo()
        model.chooseVideo(home.appending(path: "replacement.mov"))
        XCTAssertEqual(model.selectedVideo, source)
        XCTAssertEqual(model.title, "Captured Name")

        // Change editable state before the scheduled task runs: the committed import
        // must use the snapshot, including its storage estimate and activation choice.
        model.title = "Edited Later"
        model.sourceResolution = CGSize(width: 7680, height: 4320)
        model.cropOffset = 1
        model.outputHeightCap = nil
        model.conversionQuality = .maximum
        automaticallyActivate = true
        let request = try await waitForEncode(processor, index: 0)
        XCTAssertEqual(request.source, source)
        XCTAssertEqual(request.options, options)
        let before = try Data(contentsOf: WallpaperPaths(homeDirectory: home).manifest)

        model.rename(existing, to: "Busy Rename")
        model.remove(existing)
        model.remove([existing])
        model.removeAll(confirmedIDs: [existing.id])
        model.setWallpaper(existing)
        await model.removeWallpaper(existing)
        await model.removeWallpapers([existing])
        await model.removeAllWallpapers(confirmedIDs: [existing.id])
        await model.activateWallpaper(existing)
        await model.restoreLatestBackup()
        XCTAssertEqual(try Data(contentsOf: WallpaperPaths(homeDirectory: home).manifest), before)
        XCTAssertTrue(service.activatedAssetIDs.isEmpty)
        XCTAssertEqual(service.refreshCallCount, 0)
        XCTAssertTrue(model.isWorking)

        try await processor.completeEncode(0)
        await waitUntil { !model.isWorking }

        XCTAssertEqual(model.stage, .finished)
        XCTAssertEqual(model.importOutcome?.wallpaper.title, "Captured Name")
        XCTAssertEqual(model.importOutcome?.activationResult, .installedOnly)
        XCTAssertNil(model.selectedVideo)
        XCTAssertTrue(service.activatedAssetIDs.isEmpty)
        XCTAssertEqual(service.refreshCallCount, 1)
        let requestCount = await processor.requestCount
        XCTAssertEqual(requestCount, 1)
    }

    func testCancelledImportCallbacksCannotChangeFinishedOrNewImport() async throws {
        let home = makeTemporaryHome()
        try installEmptyManifest(in: home)
        let processor = SuspendedVideoProcessor()
        let model = makeModel(service: FakeWallpaperService(), home: home, videoProcessor: processor)
        await model.reload()
        model.selectedVideo = home.appending(path: "source.mov")
        model.title = "Source"
        model.isSelectedVideoValid = true
        model.sourceResolution = CGSize(width: 1920, height: 1080)
        model.importSelectedVideo()
        _ = try await waitForEncode(processor, index: 0)
        await processor.sendProgress(0.4, for: 0)
        await waitUntil { model.importProgress == 0.4 }
        await processor.sendProgress(0.2, for: 0)
        await drainMainActorCallbacks()
        XCTAssertEqual(model.importProgress, 0.4)

        model.cancelImport()
        await processor.sendProgress(0.9, for: 0)
        await drainMainActorCallbacks()
        XCTAssertEqual(model.importProgress, 0.4)
        await processor.failEncode(0)
        await waitUntil { !model.isWorking }
        XCTAssertEqual(model.stage, .idle)
        XCTAssertEqual(model.importProgress, 0)
        XCTAssertNil(model.activeAlert)

        await processor.sendProgress(0.8, for: 0)
        await drainMainActorCallbacks()
        XCTAssertEqual(model.importProgress, 0)
        model.importSelectedVideo()
        _ = try await waitForEncode(processor, index: 1)
        await processor.sendProgress(0.8, for: 0)
        await processor.sendProgress(0.2, for: 1)
        await waitUntil { model.importProgress == 0.2 }
        await drainMainActorCallbacks()
        XCTAssertEqual(model.importProgress, 0.2)
        XCTAssertTrue(model.isWorking)
        XCTAssertEqual(model.stage, .processingVideo)
        model.cancelImport()
        await processor.failEncode(1)
        await waitUntil { !model.isWorking }
    }

    func testCancellingReservedImportBeforeTaskStartsAvoidsMediaWork() async throws {
        let home = makeTemporaryHome()
        try installEmptyManifest(in: home)
        let processor = SuspendedVideoProcessor()
        let model = makeModel(service: FakeWallpaperService(), home: home, videoProcessor: processor)
        model.catalogueState = .ready
        model.selectedVideo = home.appending(path: "source.mov")
        model.title = "Source"
        model.isSelectedVideoValid = true

        model.importSelectedVideo()
        model.cancelImport()
        await waitUntil { !model.isWorking }

        let validationCount = await processor.validationCount
        let requestCount = await processor.requestCount
        XCTAssertEqual(validationCount, 0)
        XCTAssertEqual(requestCount, 0)
        XCTAssertEqual(model.stage, .idle)
        XCTAssertNil(model.activeAlert)
    }

    func testImportWaitsForEssentialSourceMetadata() async throws {
        let home = makeTemporaryHome()
        try installEmptyManifest(in: home)
        let processor = SuspendedVideoProcessor(suspendDuration: true)
        let model = makeModel(service: FakeWallpaperService(), home: home, videoProcessor: processor)
        await model.reload()
        let source = home.appending(path: "source.mov")
        model.chooseVideo(source)
        await waitUntilAsync { await processor.hasPendingDuration(for: source) }

        XCTAssertTrue(model.isPreparingSelectedVideo)
        XCTAssertFalse(model.isSelectedVideoValid)
        XCTAssertFalse(model.canImport)
        model.importSelectedVideo()
        let requestCount = await processor.requestCount
        XCTAssertEqual(requestCount, 0)

        await processor.completeDuration(99, for: source)
        await waitUntil { model.isSelectedVideoValid }

        XCTAssertFalse(model.isPreparingSelectedVideo)
        XCTAssertEqual(model.sourceDuration, 99)
        XCTAssertEqual(model.sourceResolution, CGSize(width: 1920, height: 1080))
        XCTAssertTrue(model.canImport)
    }

    func testImportRemainsBlockedWhileGeometryIsLoading() async throws {
        let home = makeTemporaryHome()
        try installEmptyManifest(in: home)
        let processor = SuspendedVideoProcessor(suspendDisplaySize: true)
        let model = makeModel(service: FakeWallpaperService(), home: home, videoProcessor: processor)
        await model.reload()
        let source = home.appending(path: "source.mov")

        model.chooseVideo(source)
        await waitUntilAsync { await processor.hasPendingDisplaySize(for: source) }

        XCTAssertTrue(model.isPreparingSelectedVideo)
        XCTAssertEqual(model.sourceDuration, nil)
        XCTAssertEqual(model.sourceResolution, nil)
        XCTAssertFalse(model.isSelectedVideoValid)
        XCTAssertFalse(model.canImport)
        model.importSelectedVideo()
        let requestCount = await processor.requestCount
        XCTAssertEqual(requestCount, 0)

        await processor.completeDisplaySize(CGSize(width: 2000, height: 1000), for: source)
        await waitUntil { model.isSelectedVideoValid }

        XCTAssertEqual(model.sourceDuration, 80)
        XCTAssertEqual(model.sourceResolution, CGSize(width: 2000, height: 1000))
        XCTAssertTrue(model.canImport)
    }

    func testReplacementPreventsStaleSourceMetadataPublication() async throws {
        let home = makeTemporaryHome()
        try installEmptyManifest(in: home)
        let processor = SuspendedVideoProcessor(suspendDuration: true)
        let model = makeModel(service: FakeWallpaperService(), home: home, videoProcessor: processor)
        await model.reload()
        let first = home.appending(path: "first.mov")
        let replacement = home.appending(path: "replacement.mov")

        model.chooseVideo(first)
        await waitUntilAsync { await processor.hasPendingDuration(for: first) }
        model.chooseVideo(replacement)
        await waitUntilAsync { await processor.hasPendingDuration(for: replacement) }

        await processor.completeDuration(35, for: first)
        await drainMainActorCallbacks()
        XCTAssertEqual(model.selectedVideo, replacement)
        XCTAssertNil(model.sourceDuration)
        XCTAssertFalse(model.isSelectedVideoValid)

        await processor.completeDuration(80, for: replacement)
        await waitUntil { model.isSelectedVideoValid }
        XCTAssertEqual(model.selectedVideo, replacement)
        XCTAssertEqual(model.sourceDuration, 80)
    }

    func testPreparationFailureKeepsSelectionAndRetryCanRecover() async throws {
        let home = makeTemporaryHome()
        try installEmptyManifest(in: home)
        let processor = SuspendedVideoProcessor(displaySizeShouldFail: true)
        let model = makeModel(service: FakeWallpaperService(), home: home, videoProcessor: processor)
        await model.reload()
        let source = home.appending(path: "source.mov")

        model.chooseVideo(source)
        await waitUntil { model.sourcePreparationError != nil }

        XCTAssertEqual(model.selectedVideo, source)
        XCTAssertFalse(model.isPreparingSelectedVideo)
        XCTAssertFalse(model.isSelectedVideoValid)
        XCTAssertFalse(model.canImport)
        XCTAssertEqual(model.importBlockerMessage, TestError.storeUnreadable.localizedDescription)

        await processor.setDisplaySizeShouldFail(false)
        model.retrySelectedVideoPreparation()
        await waitUntil { model.isSelectedVideoValid }

        XCTAssertEqual(model.selectedVideo, source)
        XCTAssertNil(model.sourcePreparationError)
        XCTAssertTrue(model.canImport)
    }

    private func waitForEncode(_ processor: SuspendedVideoProcessor, index: Int) async throws -> SuspendedVideoProcessor.Request {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while ContinuousClock.now < deadline {
            if let request = await processor.request(at: index) { return request }
            await Task.yield()
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("The import never reached its suspended encode")
        throw CancellationError()
    }

    private func waitUntil(_ condition: () -> Bool) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !condition(), ContinuousClock.now < deadline {
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(condition())
    }

    private func waitUntilAsync(_ condition: () async -> Bool) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !(await condition()), ContinuousClock.now < deadline {
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(5))
        }
        let completed = await condition()
        XCTAssertTrue(completed)
    }

    private func drainMainActorCallbacks() async {
        for _ in 0..<10 { await Task.yield() }
    }

    private func makeModel(
        service: FakeWallpaperService,
        home: URL? = nil,
        automaticActivationEnabled: @escaping () -> Bool = { true },
        preferencesDefaults: UserDefaults = UserDefaults.standard,
        availableCapacityProvider: @escaping (URL) -> Int64? = { _ in nil },
        videoProcessor: any VideoProcessing = VideoProcessor()
    ) -> AppModel {
        let temporaryHome = home ?? makeTemporaryHome()
        return AppModel(
            paths: WallpaperPaths(homeDirectory: temporaryHome),
            catalogueCompatibilityOverride: {},
            systemService: service,
            videoProcessor: videoProcessor,
            automaticallyReload: false,
            automaticActivationEnabled: automaticActivationEnabled,
            preferencesDefaults: preferencesDefaults,
            availableCapacityProvider: availableCapacityProvider
        )
    }

    private func makeTemporaryHome() -> URL {
        let temporaryHome = FileManager.default.temporaryDirectory
            .appending(path: "AerialDropAppModelTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try! FileManager.default.createDirectory(at: temporaryHome, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: temporaryHome)
        }
        return temporaryHome
    }

    private func makeSelectionTestDefaults() -> UserDefaults {
        let suiteName = "AerialDropWallpaperSelectionTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }
        return defaults
    }

    private func selectionInspection(_ selection: AerialSelectionRequest) -> AerialSelectionInspection {
        AerialSelectionInspection(targets: [.allSpacesAndDisplays, .systemDefault, .space("TEST-SPACE")].map {
            AerialTargetSelection(target: $0, rawAssetIDs: [selection.assetID], recognizedSelection: selection)
        })
    }

    private func makeRegisteredPairSelectionModel() async throws -> (
        model: AppModel, service: FakeWallpaperService,
        day: ManagedWallpaper, night: ManagedWallpaper, defaults: UserDefaults
    ) {
        let home = makeTemporaryHome()
        let dayID = UUID().uuidString
        let nightID = UUID().uuidString
        try installManagedWallpapers([makeWallpaper(id: dayID), makeWallpaper(id: nightID)], in: home)
        try ManifestStore(paths: WallpaperPaths(homeDirectory: home)).configureDayNightPair(
            DayNightWallpaperPair(dayAssetID: dayID, nightAssetID: nightID)
        )
        let service = FakeWallpaperService(activeIDs: [ManifestStore.dayNightSubcategoryID])
        service.selectionInspection = selectionInspection(.automatic(groupID: ManifestStore.dayNightSubcategoryID))
        let defaults = makeSelectionTestDefaults()
        let model = makeModel(service: service, home: home, preferencesDefaults: defaults)
        await model.reload()
        let day = try XCTUnwrap(model.wallpapers.first { $0.id == dayID })
        let night = try XCTUnwrap(model.wallpapers.first { $0.id == nightID })
        return (model, service, day, night, defaults)
    }

    private func actionAvailability(for wallpaper: ManagedWallpaper, model: AppModel) -> WallpaperActionAvailability {
        model.wallpaperActionAvailability(for: wallpaper)
    }

    /// Installs several managed wallpapers into one manifest (the single-item
    /// helper resets the manifest on every call, so it cannot build a set).
    private func installManagedWallpapers(_ wallpapers: [ManagedWallpaper], in home: URL) throws {
        let paths = WallpaperPaths(homeDirectory: home)
        let store = ManifestStore(paths: paths)
        try store.prepareDirectories()
        try installEmptyManifest(in: home)
        for wallpaper in wallpapers {
            try Data("video".utf8).write(to: paths.videoURL(for: wallpaper.id))
            try Data("thumbnail".utf8).write(to: paths.thumbnailURL(for: wallpaper.id))
            try store.addWallpaper(
                id: wallpaper.id,
                title: wallpaper.title,
                width: Int(wallpaper.resolution?.width ?? 0),
                height: Int(wallpaper.resolution?.height ?? 0)
            )
        }
    }

    private func installManagedWallpaper(_ wallpaper: ManagedWallpaper, in home: URL) throws {
        let paths = WallpaperPaths(homeDirectory: home)
        let store = ManifestStore(paths: paths)
        try store.prepareDirectories()
        try installEmptyManifest(in: home)
        try Data("video".utf8).write(to: paths.videoURL(for: wallpaper.id))
        try Data("thumbnail".utf8).write(to: paths.thumbnailURL(for: wallpaper.id))
        try store.addWallpaper(
            id: wallpaper.id,
            title: wallpaper.title,
            width: Int(wallpaper.resolution?.width ?? 0),
            height: Int(wallpaper.resolution?.height ?? 0)
        )
    }

    private func installEmptyManifest(in home: URL) throws {
        let paths = WallpaperPaths(homeDirectory: home)
        try FileManager.default.createDirectory(
            at: paths.manifestDirectory,
            withIntermediateDirectories: true
        )
        let manifest: [String: Any] = [
            "version": 1,
            "initialAssetCount": 0,
            "assets": [],
            "categories": []
        ]
        try JSONSerialization.data(withJSONObject: manifest).write(to: paths.manifest, options: .atomic)
    }

    private func makeWallpaper(id: String) -> ManagedWallpaper {
        ManagedWallpaper(
            id: id,
            title: "Test Aerial",
            videoURL: URL(fileURLWithPath: "/tmp/\(id).mov"),
            thumbnailURL: URL(fileURLWithPath: "/tmp/\(id).png"),
            resolution: CGSize(width: 3_840, height: 2_160)
        )
    }
}

actor SuspendedVideoProcessor: VideoProcessing {
    struct Request: Sendable {
        let source: URL
        let destination: URL
        let options: ConversionOptions
    }

    private var requests: [Request] = []
    private var encodeContinuations: [Int: CheckedContinuation<CGSize, Error>] = [:]
    private var progressCallbacks: [Int: @Sendable (Double) -> Void] = [:]
    private var durationContinuations: [URL: CheckedContinuation<Double?, Never>] = [:]
    private var displaySizeContinuations: [URL: CheckedContinuation<CGSize, Error>] = [:]
    private let suspendDuration: Bool
    private let suspendDisplaySize: Bool
    private let duration: Double?
    private let displaySize: CGSize
    private var displaySizeShouldFail: Bool
    private(set) var validationCount = 0
    var requestCount: Int { requests.count }

    init(
        suspendDuration: Bool = false,
        suspendDisplaySize: Bool = false,
        duration: Double? = 80,
        displaySize: CGSize = CGSize(width: 1920, height: 1080),
        displaySizeShouldFail: Bool = false
    ) {
        self.suspendDuration = suspendDuration
        self.suspendDisplaySize = suspendDisplaySize
        self.duration = duration
        self.displaySize = displaySize
        self.displaySizeShouldFail = displaySizeShouldFail
    }

    func validate(source: URL) async throws {
        validationCount += 1
    }

    func effectiveSourceDuration(for source: URL) async -> Double? {
        guard suspendDuration else { return duration }
        return await withCheckedContinuation { durationContinuations[source] = $0 }
    }

    func hasPendingDuration(for source: URL) -> Bool {
        durationContinuations[source] != nil
    }

    func completeDuration(_ duration: Double, for source: URL) {
        durationContinuations.removeValue(forKey: source)?.resume(returning: duration)
    }

    func sourceDisplaySize(for source: URL) async throws -> CGSize {
        if displaySizeShouldFail { throw TestError.storeUnreadable }
        if suspendDisplaySize {
            return try await withCheckedThrowingContinuation {
                displaySizeContinuations[source] = $0
            }
        }
        return displaySize
    }

    func hasPendingDisplaySize(for source: URL) -> Bool {
        displaySizeContinuations[source] != nil
    }

    func completeDisplaySize(_ size: CGSize, for source: URL) {
        displaySizeContinuations.removeValue(forKey: source)?.resume(returning: size)
    }

    func setDisplaySizeShouldFail(_ shouldFail: Bool) {
        displaySizeShouldFail = shouldFail
    }

    func makeNativeMOV(
        from source: URL,
        destination: URL,
        options: ConversionOptions,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> CGSize {
        let index = requests.count
        requests.append(Request(source: source, destination: destination, options: options))
        progressCallbacks[index] = progress
        return try await withCheckedThrowingContinuation { encodeContinuations[index] = $0 }
    }

    func generateThumbnail(from video: URL, destination: URL) async throws {
        try Data("thumbnail".utf8).write(to: destination)
    }

    func request(at index: Int) -> Request? {
        requests.indices.contains(index) ? requests[index] : nil
    }

    func sendProgress(_ fraction: Double, for index: Int) {
        progressCallbacks[index]?(fraction)
    }

    func completeEncode(_ index: Int) throws {
        try Data("video".utf8).write(to: requests[index].destination)
        encodeContinuations.removeValue(forKey: index)?.resume(returning: CGSize(width: 1920, height: 1080))
    }

    func failEncode(_ index: Int) {
        encodeContinuations.removeValue(forKey: index)?.resume(throwing: CancellationError())
    }
}

@MainActor
private final class FakeWallpaperService: WallpaperServicing {
    var activeIDs: Set<String>
    var activatedAssetIDs: [String] = []
    var refreshCallCount = 0
    var openSettingsCallCount = 0
    var refreshHook: (() -> Void)?
    var activationError: Error?

    var selectionReadError: Error?
    var selectionReadHook: (() -> Void)?
    var selectionInspection: AerialSelectionInspection?

    /// Optional test hooks: resumes a continuation as soon as activation starts,
    /// then blocks until the release stream finishes (see the operation-label test).
    var enteredContinuation: AsyncStream<Void>.Continuation?
    var releaseStream: AsyncStream<Void>?

    init(activeIDs: Set<String> = []) {
        self.activeIDs = activeIDs
    }

    func activeAerialAssetIDs() throws -> Set<String> {
        selectionReadHook?()
        if let selectionReadError {
            throw selectionReadError
        }
        return activeIDs
    }

    func inspectAerialSelections() throws -> AerialSelectionInspection {
        guard let selectionInspection else { throw TestError.storeUnreadable }
        return selectionInspection
    }

    func activateAerial(assetID: String) async throws {
        activatedAssetIDs.append(assetID)
        enteredContinuation?.yield()
        if let releaseStream {
            for await _ in releaseStream { break }
        }
        if let activationError {
            throw activationError
        }
        activeIDs = [assetID]
    }

    func refresh() async {
        refreshCallCount += 1
        refreshHook?()
    }

    func openWallpaperSettings() { openSettingsCallCount += 1 }

    func openFolder(_: URL) { }

    func revealInFinder(_: URL) { }
}

private enum TestError: LocalizedError {
    case activationFailed
    case storeUnreadable

    var errorDescription: String? {
        switch self {
        case .activationFailed:
            "The simulated wallpaper activation failed."
        case .storeUnreadable:
            "The simulated wallpaper selection store could not be read."
        }
    }
}

extension AppModelWallpaperTests {
    func testActivationRefusesVideoLostAfterReload() async throws {
        let home = makeTemporaryHome()
        try installManagedWallpaper(makeWallpaper(id: UUID().uuidString), in: home)
        let service = FakeWallpaperService()
        let model = makeModel(service: service, home: home, preferencesDefaults: makeSelectionTestDefaults())
        await model.reload()
        let loaded = try XCTUnwrap(model.wallpapers.first)
        try FileManager.default.removeItem(at: loaded.videoURL)
        await model.activateWallpaper(loaded)
        XCTAssertTrue(service.activatedAssetIDs.isEmpty)
        XCTAssertNotNil(model.activationFailure)
    }

    func testActivationRejectsMissingThumbnailAndRemovedEntryWithRemainingFiles() async throws {
        let home = makeTemporaryHome()
        let service = FakeWallpaperService()
        try installManagedWallpaper(makeWallpaper(id: UUID().uuidString), in: home)
        let model = makeModel(service: service, home: home, preferencesDefaults: makeSelectionTestDefaults())
        await model.reload()
        let wallpaper = try XCTUnwrap(model.wallpapers.first)
        try FileManager.default.removeItem(at: wallpaper.thumbnailURL)
        await model.activateWallpaper(wallpaper)
        XCTAssertEqual(model.activationFailureMessage,
                       AerialDropError.installedFileMissing(wallpaper.thumbnailURL).localizedDescription)

        try Data("preview".utf8).write(to: wallpaper.thumbnailURL)
        try installEmptyManifest(in: home)
        await model.activateWallpaper(wallpaper)
        XCTAssertEqual(model.activationFailureMessage, AerialDropError.wallpaperNotFound.localizedDescription)
        let result = await model.applyPostImportWallpaperSetting(to: wallpaper, automaticallyActivate: true)
        XCTAssertNil(result)
        XCTAssertEqual(model.activeAlert?.title, "Import Not Found in Library")
        XCTAssertNil(model.activationFailure, "Do not offer activation retry for a missing entry")
        XCTAssertTrue(service.activatedAssetIDs.isEmpty)
    }

    func testRenameRetainsActiveIncompleteWallpaperAndUnknownSelection() async throws {
        for unknown in [false, true] {
            let home = makeTemporaryHome()
            let active = makeWallpaper(id: "ACTIVE")
            let other = makeWallpaper(id: "OTHER")
            try installManagedWallpapers([active, other], in: home)
            let paths = WallpaperPaths(homeDirectory: home)
            try FileManager.default.removeItem(at: paths.thumbnailURL(for: active.id))
            let service = FakeWallpaperService(activeIDs: [active.id])
            if unknown { service.selectionReadError = TestError.storeUnreadable }
            let model = makeModel(service: service, home: home, preferencesDefaults: makeSelectionTestDefaults())
            await model.reload()
            model.rename(other, to: "Renamed")
            await waitUntil { !model.isWorking }
            XCTAssertNil(model.activeAlert)
            XCTAssertEqual(Set(model.wallpapers.map(\.id)), [active.id, other.id])
            XCTAssertEqual(model.wallpapers.first { $0.id == other.id }?.title, "Renamed")
        }
    }

    func testRemoveAllOffersEveryFailedPathWhenPreviewIsTruncated() async throws {
        let home = makeTemporaryHome()
        let paths = WallpaperPaths(homeDirectory: home)
        let wallpapers = [makeWallpaper(id: "FIRST"), makeWallpaper(id: "SECOND")]
        try installManagedWallpapers(wallpapers, in: home)
        let blocked = wallpapers.flatMap { [paths.videoURL(for: $0.id), paths.thumbnailURL(for: $0.id)] }
        for url in blocked {
            try FileManager.default.removeItem(at: url)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        }
        let model = makeModel(service: FakeWallpaperService(), home: home, preferencesDefaults: makeSelectionTestDefaults())
        await model.removeAllWallpapers(confirmedIDs: Set(wallpapers.map(\.id)))

        let alert = try XCTUnwrap(model.activeAlert)
        XCTAssertTrue(alert.actions.contains(.copyRemainingPaths(blocked)))
        XCTAssertTrue(alert.message.contains("videos/FIRST.mov"))
        XCTAssertTrue(alert.message.contains("thumbnails/FIRST.png"))
        XCTAssertTrue(alert.message.contains("And 1 more"))
        XCTAssertTrue(model.wallpapers.isEmpty)
        XCTAssertNil(model.bulkRemovalRecovery)
    }

    func testRemovalReportsLeftoverMediaWithoutRetryingCommittedEntries() async throws {
        enum Removal { case single, selected, all }
        for operation in [Removal.single, .selected, .all] {
            let home = makeTemporaryHome()
            let paths = WallpaperPaths(homeDirectory: home)
            let first = makeWallpaper(id: "FIRST")
            let second = makeWallpaper(id: "SECOND")
            try installManagedWallpapers([first, second], in: home)
            let blocked = paths.videoURL(for: first.id)
            try FileManager.default.removeItem(at: blocked)
            try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: false)
            let marker = blocked.appending(path: "keep.txt")
            try Data("keep".utf8).write(to: marker)
            let service = FakeWallpaperService()
            let model = makeModel(service: service, home: home, preferencesDefaults: makeSelectionTestDefaults())
            await model.reload()
            switch operation {
            case .single: await model.removeWallpaper(first)
            case .selected: await model.removeWallpapers([first, second])
            case .all: await model.removeAllWallpapers(confirmedIDs: [first.id, second.id])
            }
            let alert = try XCTUnwrap(model.activeAlert)
            XCTAssertEqual(alert.title, "Wallpaper Files Remain")
            XCTAssertTrue(alert.message.contains(blocked.lastPathComponent))
            XCTAssertEqual(alert.actions, [.openStorageFolder])
            XCTAssertEqual(try Data(contentsOf: marker), Data("keep".utf8))
            XCTAssertFalse(FileManager.default.fileExists(atPath: paths.thumbnailURL(for: first.id).path))
            XCTAssertEqual(model.wallpapers.map(\.id), operation == .single ? [second.id] : [])
            XCTAssertEqual(FileManager.default.fileExists(atPath: paths.videoURL(for: second.id).path), operation == .single)
            XCTAssertEqual(service.refreshCallCount, 1)
            XCTAssertNil(model.bulkRemovalRecovery)
        }
    }
}

extension AppModelWallpaperTests {
    func testRecheckRemoveAllWhileConfirmationOpen() async throws {
        let home = makeTemporaryHome()
        let service = FakeWallpaperService()
        let first = makeWallpaper(id: "A")
        try installManagedWallpaper(first, in: home)
        let model = makeModel(service: service, home: home, preferencesDefaults: makeSelectionTestDefaults())
        await model.reload()
        let displayed = Set(model.wallpapers.map(\.id))
        XCTAssertEqual(displayed, ["A"])
        XCTAssertEqual(model.removalReadiness(for: displayed), .verifiedInactive)
        let paths = WallpaperPaths(homeDirectory: home)
        let store = ManifestStore(paths: paths)
        try Data("movie".utf8).write(to: paths.videoURL(for: "B"))
        try Data("preview".utf8).write(to: paths.thumbnailURL(for: "B"))
        try store.addWallpaper(id: "B", title: "B")
        let original = try Data(contentsOf: paths.manifest)
        // A foreground refresh must not expand an already presented confirmation.
        await model.reload()
        XCTAssertEqual(Set(model.wallpapers.map(\.id)), ["A", "B"])
        await model.removeAllWallpapers(confirmedIDs: displayed)
        XCTAssertEqual(try Data(contentsOf: paths.manifest), original)
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.videoURL(for: "B").path))
        XCTAssertEqual(model.activeAlert?.message, AerialDropError.manifestChangedDuringOperation.localizedDescription)
        XCTAssertEqual(service.refreshCallCount, 0)
        model.activeAlert = nil
        await model.removeAllWallpapers(confirmedIDs: Set(model.wallpapers.map(\.id)))
        XCTAssertTrue(model.wallpapers.isEmpty)
        XCTAssertNil(model.activeAlert)
    }

    func testRecheckDirectRemovalProtectsEquivalentUUID() async throws {
        let home = makeTemporaryHome()
        let id = "ABCDE123-ABCD-4321-ABCD-123456ABCDEF"
        try installManagedWallpaper(makeWallpaper(id: id), in: home)
        let service = FakeWallpaperService(activeIDs: [id.lowercased()])
        let model = makeModel(service: service, home: home, preferencesDefaults: makeSelectionTestDefaults())
        await model.reload()
        let wallpaper = try XCTUnwrap(model.wallpapers.first)
        XCTAssertEqual(model.removalReadiness(for: [id]), .verifiedActive)
        XCTAssertTrue(model.hasActiveManagedWallpaper)
        XCTAssertTrue(model.isWallpaperAlreadySelected(wallpaper))
        XCTAssertEqual(model.wallpaperPresentationState(for: wallpaper).selection, .selectedWithUnknownScope)
        await model.removeWallpaper(wallpaper)
        XCTAssertTrue(wallpaper.videoExists)
        XCTAssertTrue(wallpaper.thumbnailExists)
        XCTAssertEqual(model.wallpapers.map(\.id), [id])
    }
}

extension AppModelWallpaperTests {
    func testInterruptedImportFindsSavedIDWithoutReencodingOrActivating() async throws {
        let h = try await interruptedImport { _ in throw TestError.storeUnreadable }
        XCTAssertEqual(h.model.wallpapers.map(\.id), [h.id])
        XCTAssertEqual(h.model.pendingLibraryHighlightID, h.id)
        XCTAssertEqual(h.model.importOutcome?.activationResult, .recovered)
        XCTAssertNil(h.model.activeAlert)
        XCTAssertNil(h.model.selectedVideo)
        XCTAssertFalse(h.model.canImport)
        h.model.importSelectedVideo()
        XCTAssertFalse(h.model.isWorking)
        XCTAssertTrue(h.service.activatedAssetIDs.isEmpty)
        let count = await h.processor.requestCount
        XCTAssertEqual(count, 1)
        let entries = try h.store.importedWallpapers()
        XCTAssertEqual(entries.map(\.id), [h.id])
        XCTAssertTrue(entries.allSatisfy { $0.videoExists && $0.thumbnailExists })
    }

    func testMissingCatalogueBlocksDraftUntilImportStatusCanBeChecked() async throws {
        var saved: Data?
        let h = try await interruptedImport { paths in
            saved = try Data(contentsOf: paths.manifest)
            try FileManager.default.removeItem(at: paths.manifest)
        }
        guard case .importUnverified = h.model.catalogueState else {
            return XCTFail("The pending write needs an explicit status check")
        }
        let source = try XCTUnwrap(h.model.selectedVideo)
        h.model.chooseVideo(source.deletingLastPathComponent().appending(path: "Other.mov"))
        XCTAssertEqual(h.model.selectedVideo, source)
        XCTAssertFalse(h.model.canImport)
        h.model.importSelectedVideo()
        XCTAssertFalse(h.model.isWorking)
        try XCTUnwrap(saved).write(to: h.store.paths.manifest)
        await h.model.refreshCataloguePreservingContent()
        XCTAssertEqual(h.model.importOutcome?.wallpaper.id, h.id)
        XCTAssertEqual(h.model.wallpapers.map(\.id), [h.id])
        XCTAssertFalse(h.model.canImport)
        XCTAssertTrue(h.service.activatedAssetIDs.isEmpty)
    }

    func testSupersededImportAllowsRetryAfterVerifiedAbsenceEvenWithSameName() async throws {
        let h = try await interruptedImport { paths in
            let url = paths.manifest
            var root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            var assets = try XCTUnwrap(root["assets"] as? [[String: Any]])
            assets[0]["id"] = UUID().uuidString
            root["assets"] = assets
            try JSONSerialization.data(withJSONObject: root).write(to: url)
        }
        XCTAssertEqual(h.model.wallpapers.map(\.title), ["Coast"])
        XCTAssertNotEqual(h.model.wallpapers.first?.id, h.id)
        XCTAssertNil(h.model.importOutcome)
        XCTAssertEqual(h.model.activeAlert?.title, "Import Not Found in Library")
        XCTAssertTrue(h.model.canImport)
        XCTAssertTrue(FileManager.default.fileExists(atPath: h.store.paths.videoURL(for: h.id).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: h.store.paths.thumbnailURL(for: h.id).path))
    }

    private func interruptedImport(afterWrite: @escaping (WallpaperPaths) throws -> Void) async throws -> (
        model: AppModel, store: ManifestStore, service: FakeWallpaperService, processor: SuspendedVideoProcessor, id: String
    ) {
        let home = makeTemporaryHome()
        try installEmptyManifest(in: home)
        let paths = WallpaperPaths(homeDirectory: home)
        let initial = try Data(contentsOf: paths.manifest)
        let store = ManifestStore(paths: paths, bundledManifestReader: { initial },
                                  afterImportCompatibilityCheck: { try afterWrite(paths) })
        let processor = SuspendedVideoProcessor()
        let service = FakeWallpaperService()
        let model = AppModel(paths: paths, manifestStore: store, systemService: service, videoProcessor: processor,
                             automaticallyReload: false, automaticActivationEnabled: { true },
                             preferencesDefaults: makeSelectionTestDefaults(), availableCapacityProvider: { _ in nil })
        await model.reload()
        model.chooseVideo(home.appending(path: "Coast.mov"))
        await waitUntil { model.canImport }
        model.importSelectedVideo()
        let request = try await waitForEncode(processor, index: 0)
        try await processor.completeEncode(0)
        await waitUntil { !model.isWorking }
        return (model, store, service, processor, request.destination.deletingPathExtension().lastPathComponent)
    }

    func testPartialOrdinarySelectionAllowsApplyingEitherWallpaperButProtectsBoth() async throws {
        let home = makeTemporaryHome()
        try installManagedWallpapers([makeWallpaper(id: "A"), makeWallpaper(id: "B")], in: home)
        let service = FakeWallpaperService(activeIDs: ["A", "B"])
        service.selectionInspection = AerialSelectionInspection(targets: [
            .init(target: .allSpacesAndDisplays, rawAssetIDs: ["A"], recognizedSelection: .single(assetID: "A")),
            .init(target: .systemDefault, rawAssetIDs: ["A"], recognizedSelection: .single(assetID: "A")),
            .init(target: .space("two"), rawAssetIDs: ["B"], recognizedSelection: .single(assetID: "B"))
        ])
        let model = makeModel(service: service, home: home, preferencesDefaults: makeSelectionTestDefaults())
        await model.reload()
        XCTAssertEqual(model.wallpapers.count, 2)
        for wallpaper in model.wallpapers {
            XCTAssertEqual(model.wallpaperPresentationState(for: wallpaper).activationTitle, "Apply Everywhere")
            let availability = actionAvailability(for: wallpaper, model: model)
            XCTAssertTrue(availability.canSetAsWallpaper)
            XCTAssertFalse(availability.canRemove)
            XCTAssertEqual(model.removalReadiness(for: [wallpaper.id]), .verifiedActive)
        }
        let chosen = try XCTUnwrap(model.wallpapers.first)
        service.selectionInspection = selectionInspection(.single(assetID: chosen.id))
        await model.activateWallpaper(chosen)
        XCTAssertEqual(service.activatedAssetIDs, [chosen.id])
        XCTAssertFalse(actionAvailability(for: chosen, model: model).canSetAsWallpaper)
    }

    func testMissingFilesDisableOnlyDependentActionsForAffectedEntry() async throws {
        let home = makeTemporaryHome()
        try installManagedWallpapers(["A", "B", "C"].map { makeWallpaper(id: $0) }, in: home)
        let model = makeModel(service: FakeWallpaperService(), home: home, preferencesDefaults: makeSelectionTestDefaults())
        await model.reload()
        let a = try XCTUnwrap(model.wallpapers.first { $0.id == "A" })
        let b = try XCTUnwrap(model.wallpapers.first { $0.id == "B" })
        let c = try XCTUnwrap(model.wallpapers.first { $0.id == "C" })
        try FileManager.default.removeItem(at: a.thumbnailURL)
        try FileManager.default.removeItem(at: b.videoURL)
        let missingPreview = actionAvailability(for: a, model: model)
        XCTAssertTrue(missingPreview.videoExists)
        XCTAssertEqual(missingPreview.missingMediaLabel, "Preview file missing")
        let missingVideo = actionAvailability(for: b, model: model)
        XCTAssertEqual(missingVideo.missingMediaLabel, "Video missing")
        for actions in [missingPreview, missingVideo] {
            XCTAssertFalse(actions.canSetAsWallpaper)
            XCTAssertFalse(actions.canRename)
            XCTAssertTrue(actions.canRemove)
            XCTAssertTrue(actions.setWallpaperHelp.contains("Reimport"))
        }
        let intact = actionAvailability(for: c, model: model)
        XCTAssertTrue(intact.canSetAsWallpaper)
        XCTAssertTrue(intact.canRename)
        XCTAssertNil(intact.missingMediaLabel)
    }

    func testReloadInvalidatesVisibleActionsWhenOnlyMediaChanges() async throws {
        let home = makeTemporaryHome()
        try installManagedWallpaper(makeWallpaper(id: "COAST"), in: home)
        let model = makeModel(service: FakeWallpaperService(), home: home, preferencesDefaults: makeSelectionTestDefaults())
        await model.reload()
        let wallpaper = try XCTUnwrap(model.wallpapers.first)
        let refreshed = expectation(description: "A visible card rechecks its media")
        let before = withObservationTracking {
            model.wallpaperActionAvailability(for: wallpaper)
        } onChange: {
            refreshed.fulfill()
        }
        XCTAssertTrue(before.canSetAsWallpaper)
        try FileManager.default.removeItem(at: wallpaper.thumbnailURL)
        await model.refreshCataloguePreservingContent()
        XCTAssertEqual(XCTWaiter.wait(for: [refreshed], timeout: 0), .completed)
        XCTAssertEqual(model.wallpapers, [wallpaper])
        XCTAssertFalse(model.wallpaperActionAvailability(for: wallpaper).canSetAsWallpaper)
        try Data("restored".utf8).write(to: wallpaper.thumbnailURL)
        await model.reload()
        XCTAssertTrue(model.wallpaperActionAvailability(for: wallpaper).canSetAsWallpaper)
    }

    func testCompletionTracksVerifiedRenameRemovalAndReadFailures() async throws {
        let home = makeTemporaryHome()
        try installManagedWallpaper(makeWallpaper(id: "COAST"), in: home)
        let model = makeModel(service: FakeWallpaperService(), home: home, preferencesDefaults: makeSelectionTestDefaults())
        let paths = WallpaperPaths(homeDirectory: home)
        await model.reload()
        let original = try XCTUnwrap(model.wallpapers.first)
        await model.applyPostImportWallpaperSetting(to: original, automaticallyActivate: false)
        let data = try Data(contentsOf: paths.manifest)
        try Data("{}".utf8).write(to: paths.manifest)
        await model.refreshCataloguePreservingContent()
        XCTAssertEqual(model.importOutcome?.wallpaper, original)
        await model.reload()
        XCTAssertEqual(model.importOutcome?.wallpaper, original)
        try data.write(to: paths.manifest)
        await model.reload()
        model.rename(original, to: "Sunset")
        await waitUntil { !model.isWorking }
        XCTAssertEqual(model.importOutcome?.wallpaper.title, "Sunset")
        XCTAssertEqual(model.importOutcome?.activationResult, .installedOnly)
        await model.removeWallpaper(original)
        XCTAssertNil(model.importOutcome)
        XCTAssertNil(model.pendingLibraryHighlightID)
    }

    func testRestoringCatalogueWithoutLastImportClearsCompletionAndHighlight() async throws {
        let home = makeTemporaryHome()
        try installManagedWallpaper(makeWallpaper(id: "RECENT"), in: home)
        let model = makeModel(service: FakeWallpaperService(), home: home, preferencesDefaults: makeSelectionTestDefaults())
        await model.reload()
        let recent = try XCTUnwrap(model.wallpapers.first)
        await model.applyPostImportWallpaperSetting(to: recent, automaticallyActivate: false)
        XCTAssertEqual(model.importOutcome?.wallpaper.id, recent.id)
        let beforeImport = try XCTUnwrap(model.latestBackupInfo())
        await model.restoreLatestBackup(beforeImport)
        XCTAssertTrue(model.wallpapers.isEmpty)
        XCTAssertNil(model.importOutcome)
        XCTAssertNil(model.pendingLibraryHighlightID)
    }

    func testQuitCancelsEncodeAndWaitsForCleanup() async throws {
        let home = makeTemporaryHome()
        try installEmptyManifest(in: home)
        let processor = SuspendedVideoProcessor()
        let model = makeModel(service: FakeWallpaperService(), home: home, preferencesDefaults: makeSelectionTestDefaults(),
                              videoProcessor: processor)
        await model.reload()
        model.chooseVideo(home.appending(path: "Coast.mov"))
        await waitUntil { model.canImport }
        model.importSelectedVideo()
        let request = try await waitForEncode(processor, index: 0)
        let choice = try XCTUnwrap(model.importQuitChoice)
        XCTAssertEqual(choice, .cancelImport)
        var ready = false
        XCTAssertTrue(model.prepareToQuit(choice) { ready = true })
        XCTAssertFalse(ready)
        try await processor.completeEncode(0)
        await waitUntil { ready }
        XCTAssertFalse(model.isWorking)
        XCTAssertFalse(FileManager.default.fileExists(atPath: request.destination.path))
        XCTAssertNil(model.importOutcome)
        XCTAssertNil(model.importQuitChoice)
    }

    func testQuitWaitsForInstallationEvenIfPromptOpenedDuringEncoding() async throws {
        let home = makeTemporaryHome()
        try installEmptyManifest(in: home)
        let processor = SuspendedVideoProcessor()
        let service = FakeWallpaperService()
        let barrier = AsyncStream<Void>.makeStream()
        service.releaseStream = barrier.stream
        defer { barrier.continuation.finish() }
        let model = makeModel(service: service, home: home, preferencesDefaults: makeSelectionTestDefaults(),
                              videoProcessor: processor)
        await model.reload()
        model.chooseVideo(home.appending(path: "Coast.mov"))
        await waitUntil { model.canImport }
        model.importSelectedVideo()
        _ = try await waitForEncode(processor, index: 0)
        let earlyChoice = try XCTUnwrap(model.importQuitChoice)
        try await processor.completeEncode(0)
        await waitUntil { !service.activatedAssetIDs.isEmpty }
        XCTAssertEqual(model.importQuitChoice, .finishInstallation)
        XCTAssertEqual(model.importQuitChoice?.title, "Quit After Import")
        var ready = false
        XCTAssertTrue(model.prepareToQuit(earlyChoice) { ready = true })
        await drainMainActorCallbacks()
        XCTAssertFalse(ready)
        barrier.continuation.finish()
        await waitUntil { ready }
        XCTAssertEqual(model.importOutcome?.activationResult, .activatedEverywhere)
        XCTAssertFalse(model.isWorking)
    }

    func testImportActionUsesTheDisplayedScopeEvenIfThePreferenceDiffers() async throws {
        XCTAssertEqual(ImportActivationView.actionTitle(activate: true), "Import & Set Everywhere")
        XCTAssertEqual(ImportActivationView.actionTitle(activate: false), "Import Only")
        for activate in [false, true] {
            let home = makeTemporaryHome()
            try installEmptyManifest(in: home)
            let processor = SuspendedVideoProcessor()
            let service = FakeWallpaperService()
            let model = makeModel(service: service, home: home, automaticActivationEnabled: { !activate },
                                  preferencesDefaults: makeSelectionTestDefaults(), videoProcessor: processor)
            await model.reload()
            model.chooseVideo(home.appending(path: "Coast.mov"))
            await waitUntil { model.canImport }
            model.importSelectedVideo(automaticallyActivate: activate)
            _ = try await waitForEncode(processor, index: 0)
            try await processor.completeEncode(0)
            await waitUntil { !model.isWorking }
            XCTAssertEqual(service.activatedAssetIDs.count, activate ? 1 : 0)
            XCTAssertEqual(model.importOutcome?.activationResult, activate ? .activatedEverywhere : .installedOnly)
        }
    }
}

extension AppModelWallpaperTests {
    func testInterruptedImportKeepsDraftWhenVideoOrPreviewDisappears() async throws {
        for missingVideo in [true, false] {
            let h = try await interruptedImport { paths in
                let wallpaper = try XCTUnwrap(ManifestStore(paths: paths).importedWallpapers().first)
                try FileManager.default.removeItem(at: missingVideo ? wallpaper.videoURL : wallpaper.thumbnailURL)
            }
            let wallpaper = try XCTUnwrap(h.model.wallpapers.first)
            XCTAssertEqual(wallpaper.id, h.id)
            XCTAssertEqual(wallpaper.videoExists, !missingVideo)
            XCTAssertEqual(wallpaper.thumbnailExists, missingVideo)
            XCTAssertFalse(h.model.wallpaperActionAvailability(for: wallpaper).canSetAsWallpaper)
            XCTAssertNil(h.model.importOutcome)
            XCTAssertNil(h.model.pendingLibraryHighlightID)
            XCTAssertEqual(h.model.activeAlert?.title, "Import Missing Files")
            XCTAssertEqual(h.model.stage, .idle)
            XCTAssertTrue(h.model.canImport)
            XCTAssertTrue(h.service.activatedAssetIDs.isEmpty)
        }
    }

    func testImportOnlyKeepsDraftWhenRefreshReplacesCatalogue() async throws {
        let home = makeTemporaryHome()
        try installEmptyManifest(in: home)
        let paths = WallpaperPaths(homeDirectory: home)
        let initial = try Data(contentsOf: paths.manifest)
        let store = ManifestStore(paths: paths, bundledManifestReader: { initial })
        let processor = SuspendedVideoProcessor()
        let service = FakeWallpaperService()
        service.refreshHook = {
            XCTAssertEqual(try? store.importedWallpapers().count, 1)
            do {
                try initial.write(to: paths.manifest, options: .atomic)
            } catch { XCTFail(error.localizedDescription) }
        }
        let model = AppModel(paths: paths, manifestStore: store, systemService: service, videoProcessor: processor,
                             automaticallyReload: false, automaticActivationEnabled: { false },
                             preferencesDefaults: makeSelectionTestDefaults(), availableCapacityProvider: { _ in nil })
        await model.reload()
        let source = home.appending(path: "Coast.mov")
        model.chooseVideo(source)
        await waitUntil { model.canImport }
        model.title = "Evening Coast"
        model.cropOffset = 0.25
        model.importSelectedVideo(automaticallyActivate: false)
        let request = try await waitForEncode(processor, index: 0)
        try await processor.completeEncode(0)
        await waitUntil { !model.isWorking }
        XCTAssertEqual(service.refreshCallCount, 1)
        XCTAssertTrue(model.wallpapers.isEmpty)
        XCTAssertNil(model.importOutcome)
        XCTAssertNil(model.pendingLibraryHighlightID)
        XCTAssertEqual(model.activeAlert?.title, "Import Not Found in Library")
        XCTAssertEqual(model.stage, .idle)
        XCTAssertEqual(model.selectedVideo, source)
        XCTAssertEqual(model.title, "Evening Coast")
        XCTAssertEqual(model.cropOffset, 0.25)
        XCTAssertTrue(model.canImport)
        XCTAssertTrue(FileManager.default.fileExists(atPath: request.destination.path))

        model.activeAlert = nil
        service.refreshHook = nil
        model.importSelectedVideo(automaticallyActivate: false)
        _ = try await waitForEncode(processor, index: 1)
        try await processor.completeEncode(1)
        await waitUntil { !model.isWorking }
        XCTAssertEqual(model.wallpapers.map(\.title), ["Evening Coast"])
        XCTAssertEqual(model.importOutcome?.activationResult, .installedOnly)
        XCTAssertNil(model.selectedVideo)
        XCTAssertTrue(service.activatedAssetIDs.isEmpty)
    }

    func testUnreadableRefreshWaitsForStatusCheckWithoutRepeatingImport() async throws {
        let home = makeTemporaryHome()
        try installEmptyManifest(in: home)
        let paths = WallpaperPaths(homeDirectory: home)
        let initial = try Data(contentsOf: paths.manifest)
        let store = ManifestStore(paths: paths, bundledManifestReader: { initial })
        let processor = SuspendedVideoProcessor()
        let service = FakeWallpaperService()
        var saved: Data?
        service.refreshHook = {
            do {
                saved = try Data(contentsOf: paths.manifest)
                try Data("{}".utf8).write(to: paths.manifest, options: .atomic)
            } catch { XCTFail(error.localizedDescription) }
        }
        let model = AppModel(paths: paths, manifestStore: store, systemService: service, videoProcessor: processor,
                             automaticallyReload: false, preferencesDefaults: makeSelectionTestDefaults(),
                             availableCapacityProvider: { _ in nil })
        await model.reload()
        let source = home.appending(path: "Coast.mov")
        model.chooseVideo(source)
        await waitUntil { model.canImport }
        model.importSelectedVideo(automaticallyActivate: false)
        let request = try await waitForEncode(processor, index: 0)
        try await processor.completeEncode(0)
        await waitUntil { !model.isWorking }
        guard case .importUnverified = model.catalogueState else {
            return XCTFail("A failed refresh must keep the draft blocked pending verification")
        }
        XCTAssertEqual(model.selectedVideo, source)
        XCTAssertNil(model.importOutcome)
        XCTAssertNil(model.activeAlert)
        XCTAssertFalse(model.canImport)
        model.importSelectedVideo()
        try XCTUnwrap(saved).write(to: paths.manifest, options: .atomic)
        await model.reload()
        XCTAssertEqual(model.importOutcome?.wallpaper.videoURL, request.destination)
        XCTAssertEqual(model.importOutcome?.activationResult, .installedOnly)
        XCTAssertNil(model.selectedVideo)
        XCTAssertTrue(service.activatedAssetIDs.isEmpty)
        XCTAssertEqual(service.refreshCallCount, 1)
        let count = await processor.requestCount
        XCTAssertEqual(count, 1)
    }

    func testReimportKeepsOriginalVideoListedUntilExplicitRemoval() async throws {
        let home = makeTemporaryHome()
        let paths = WallpaperPaths(homeDirectory: home)
        let id = UUID().uuidString
        try installManagedWallpaper(makeWallpaper(id: id), in: home)
        try FileManager.default.removeItem(at: paths.thumbnailURL(for: id))
        let processor = SuspendedVideoProcessor()
        let model = makeModel(service: FakeWallpaperService(), home: home,
                              preferencesDefaults: makeSelectionTestDefaults(), videoProcessor: processor)
        await model.reload()
        let old = try XCTUnwrap(model.wallpapers.first)
        XCTAssertTrue(old.videoExists)
        XCTAssertFalse(old.thumbnailExists)
        model.chooseVideo(home.appending(path: "Coast.mov"))
        await waitUntil { model.canImport }
        model.importSelectedVideo(automaticallyActivate: false)
        _ = try await waitForEncode(processor, index: 0)
        try await processor.completeEncode(0)
        await waitUntil { !model.isWorking }
        let newID = try XCTUnwrap(model.importOutcome?.wallpaper.id)
        XCTAssertNotEqual(id, newID)
        XCTAssertEqual(Set(model.wallpapers.map(\.id)), [id, newID])
        XCTAssertEqual(try Data(contentsOf: old.videoURL), Data("video".utf8))
        XCTAssertTrue(model.wallpaperActionAvailability(for: old).canRemove)
        await model.removeWallpaper(old)
        XCTAssertNil(model.activeAlert)
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.videoURL.path))
        XCTAssertFalse(old.videoExists)
        XCTAssertEqual(model.wallpapers.map(\.id), [newID])
        XCTAssertTrue(model.wallpapers.allSatisfy { $0.videoExists && $0.thumbnailExists })
    }
}
