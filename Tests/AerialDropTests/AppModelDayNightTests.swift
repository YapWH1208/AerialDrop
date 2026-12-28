import AppKit
import SwiftUI
import Foundation
import XCTest
@testable import AerialDrop

@MainActor
final class AppModelDayNightTests: XCTestCase {
    func testDayNightRecoveryRetriesCapturedChoicesAndRetainsProtectionUntilSuccess() async throws {
        let h = try DayNightModelHarness()
        defer { h.cleanup() }
        await h.model.reload()
        h.choosePair()
        h.service.activationError = AerialDropError.nativeWallpaperRefreshFailed("temporary failure")
        await h.model.activateDayNightWallpaper()
        let failure = try XCTUnwrap(h.model.activeAlert)
        let retry = AppAlertAction.retryDayNight(h.model.dayNightDraft)
        XCTAssertEqual(failure.actions, [retry, .openWallpaperSettings])

        h.model.performAlertAction(retry, fromAlertID: failure.id)
        h.model.performAlertAction(retry, fromAlertID: failure.id)
        await waitForRecovery { h.model.activeAlert != nil && h.model.activeAlert?.id != failure.id }
        XCTAssertEqual(h.service.typedRequests.count, 2)
        XCTAssertTrue(h.model.isDayNightRecoveryPending)
        XCTAssertEqual(try AppPreferences.pendingDayNightAssetIDs(defaults: h.defaults), h.pair.memberAssetIDs)

        let secondFailure = try XCTUnwrap(h.model.activeAlert)
        h.service.activationError = nil
        h.model.performAlertAction(retry, fromAlertID: secondFailure.id)
        await waitForRecovery { h.service.typedRequests.count == 3 && !h.model.isWorking }
        XCTAssertNil(h.model.activeAlert)
        XCTAssertFalse(h.model.isDayNightRecoveryPending)
        XCTAssertTrue(try AppPreferences.pendingDayNightAssetIDs(defaults: h.defaults).isEmpty)
    }

    func testDayNightRecoveryDoesNotSilentlyApplyChangedChoices() async throws {
        let h = try DayNightModelHarness()
        defer { h.cleanup() }
        await h.model.reload()
        h.choosePair()
        h.service.activationError = AerialDropError.nativeWallpaperRefreshFailed("temporary failure")
        await h.model.activateDayNightWallpaper()
        let failure = try XCTUnwrap(h.model.activeAlert)
        let retry = AppAlertAction.retryDayNight(h.model.dayNightDraft)
        h.model.dayWallpaperID = h.thirdID

        h.model.performAlertAction(retry, fromAlertID: failure.id)
        await waitForRecovery { h.model.activeAlert?.title == "Day/Night Choices Changed" }

        XCTAssertEqual(h.service.typedRequests.count, 1)
        XCTAssertEqual(h.model.dayWallpaperID, h.thirdID)
        XCTAssertEqual(try h.store.dayNightPair(), h.pair)
        XCTAssertTrue(h.model.isDayNightRecoveryPending)
    }

    private func waitForRecovery(_ condition: () -> Bool) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(condition())
    }

    func testDayNightSectionAttentionTracksSetupAndChangedDraft() async throws {
        let h = try DayNightModelHarness()
        defer { h.cleanup() }
        await h.model.reload()

        XCTAssertEqual(h.model.dayNightSectionAttentionToken, "setup:-:-")

        h.model.dayWallpaperID = h.dayID
        XCTAssertEqual(h.model.dayNightSectionAttentionToken, "setup:\(h.dayID):-")

        h.choosePair()
        XCTAssertEqual(h.model.dayNightSectionAttentionToken, "setup:\(h.dayID):\(h.nightID)")

        try h.store.configureDayNightPair(h.pair)
        await h.model.reload()
        XCTAssertNil(h.model.dayNightSectionAttentionToken)

        h.model.dayWallpaperID = h.thirdID
        XCTAssertEqual(
            h.model.dayNightSectionAttentionToken,
            "draft:\(h.dayID):\(h.nightID):\(h.thirdID):\(h.nightID)"
        )
    }

    func testFreshDayNightSetupWaitsForTwoImportsButKeepsSavedChoicesReachable() async throws {
        let h = try DayNightModelHarness()
        defer { h.cleanup() }
        _ = try h.store.removeWallpaper(id: h.thirdID)
        await h.model.reload()
        XCTAssertEqual(h.model.dayNightSectionAttentionToken, "setup:-:-")

        _ = try h.store.removeWallpaper(id: h.nightID)
        await h.model.reload()
        XCTAssertNil(h.model.dayNightSectionAttentionToken)
        XCTAssertTrue(h.model.canEditDayNightChoices)
        _ = try h.store.removeWallpaper(id: h.dayID)
        await h.model.reload()
        XCTAssertNil(h.model.dayNightSectionAttentionToken)
        XCTAssertTrue(h.model.dayNightStatusMessage.contains("Import two"))

        h.model.dayWallpaperID = h.dayID
        await h.model.reload()
        XCTAssertEqual(h.model.dayNightSectionAttentionToken, "setup:\(h.dayID):-")
        XCTAssertFalse(h.model.dayNightMediaRecoveryMessages.isEmpty)
        XCTAssertTrue(h.model.canEditDayNightChoices)
        XCTAssertFalse(h.model.canApplyDayNightWallpaper)
    }

    func testDayNightSectionAttentionPrioritizesRecoveryAndUnavailableSupport() async throws {
        let h = try DayNightModelHarness()
        defer { h.cleanup() }
        await h.model.reload()

        h.defaults.set([42], forKey: AppPreferences.pendingDayNightAssetIDsKey)
        await h.model.reload()
        XCTAssertEqual(h.model.dayNightSectionAttentionToken, "recovery:unreadable")

        h.defaults.removeObject(forKey: AppPreferences.pendingDayNightAssetIDsKey)
        h.service.supportError = AerialDropError.dayNightUnavailable("macOS 26")
        await h.model.reload()
        XCTAssertNil(h.model.dayNightSectionAttentionToken)
    }

    func testPartialDayNightSelectionSurfacesEditorAttentionButFixedMemberStaysCompact() async throws {
        let h = try DayNightModelHarness()
        defer { h.cleanup() }
        try h.store.configureDayNightPair(h.pair)
        h.choosePair()
        h.service.activeIDs = [ManifestStore.dayNightSubcategoryID, h.thirdID]
        h.service.selectionInspection = AerialSelectionInspection(targets: [
            .init(
                target: .allSpacesAndDisplays,
                rawAssetIDs: [ManifestStore.dayNightSubcategoryID],
                recognizedSelection: .automatic(groupID: ManifestStore.dayNightSubcategoryID)
            ),
            .init(target: .systemDefault, rawAssetIDs: [h.thirdID], recognizedSelection: .single(assetID: h.thirdID))
        ])
        await h.model.reload()

        XCTAssertTrue(h.model.dayNightStatusMessage.contains("selected on some targets"))
        let attentionToken = try XCTUnwrap(h.model.dayNightSectionAttentionToken)
        var expansion = DayNightSectionExpansionPreference()
        XCTAssertTrue(DayNightSectionExpansionState.reconcile(attentionToken: attentionToken, preference: &expansion))

        h.service.selectionInspection = nil
        h.service.selected = .fixedVariant(assetID: h.nightID)
        h.service.activeIDs = [h.nightID]
        await h.model.reload()
        XCTAssertNil(h.model.dayNightSectionAttentionToken)
    }

    func testCompactSummaryKeepsCurrentPairAndSavedDraftMediaActionableAfterCollapseAndRelaunch() async throws {
        let h = try DayNightModelHarness()
        defer { h.cleanup() }
        try h.store.configureDayNightPair(h.pair)
        h.service.selected = .automatic(groupID: ManifestStore.dayNightSubcategoryID)
        h.service.activeIDs = [ManifestStore.dayNightSubcategoryID]
        h.defaults.set(["dayAssetID": h.thirdID, "nightAssetID": h.nightID], forKey: AppPreferences.dayNightDraftKey)
        await h.model.reload()

        try FileManager.default.removeItem(at: h.paths.videoURL(for: h.thirdID))
        await h.model.reload()
        let savedDraftMessage = "Saved choices: The Day video or preview is missing. Reimport it or choose another wallpaper."
        XCTAssertEqual(h.model.dayNightMediaRecoveryMessages, [savedDraftMessage])

        try FileManager.default.removeItem(at: h.paths.videoURL(for: h.dayID))
        await h.model.reload()
        let recoveryMessages = [
            "Current pair: The Day video or preview is missing. Reimport it or choose another wallpaper.",
            savedDraftMessage
        ]
        XCTAssertEqual(h.model.dayNightMediaRecoveryMessages, recoveryMessages)
        XCTAssertTrue(h.model.dayNightStatusMessage.hasPrefix("Automatic is selected"))

        var preference = AppPreferences.dayNightSectionExpansionPreference(defaults: h.defaults)
        DayNightSectionExpansionState.recordUserChoice(
            expanded: false,
            attentionToken: h.model.dayNightSectionAttentionToken,
            preference: &preference
        )
        AppPreferences.setDayNightSectionExpansionPreference(preference, defaults: h.defaults)

        let reopened = AppModel(paths: h.paths, catalogueCompatibilityOverride: {}, systemService: h.service, automaticallyReload: false, preferencesDefaults: h.defaults)
        await reopened.reload()
        var reopenedPreference = AppPreferences.dayNightSectionExpansionPreference(defaults: h.defaults)
        XCTAssertFalse(DayNightSectionExpansionState.reconcile(
            attentionToken: reopened.dayNightSectionAttentionToken,
            preference: &reopenedPreference
        ))
        XCTAssertEqual(reopened.dayNightMediaRecoveryMessages, recoveryMessages)
    }

    func testReplacingExternallyMissingPairMediaPersistsAndActivates() async throws {
        for (missingDay, missingNight) in [(true, false), (false, true), (true, true)] {
            let h = try DayNightModelHarness()
            defer { h.cleanup() }
            let fourthID = "77777777-2222-4333-8444-555555555555"
            try Data("video".utf8).write(to: h.paths.videoURL(for: fourthID))
            try Data("thumbnail".utf8).write(to: h.paths.thumbnailURL(for: fourthID))
            try h.store.addWallpaper(id: fourthID, title: fourthID)
            try h.store.configureDayNightPair(h.pair)
            h.choosePair()
            h.service.selected = .automatic(groupID: ManifestStore.dayNightSubcategoryID)
            h.service.activeIDs = [ManifestStore.dayNightSubcategoryID]
            if missingDay { try FileManager.default.removeItem(at: h.paths.videoURL(for: h.dayID)) }
            if missingNight { try FileManager.default.removeItem(at: h.paths.thumbnailURL(for: h.nightID)) }
            await h.model.reload()
            XCTAssertFalse(h.model.canApplyDayNightWallpaper)
            XCTAssertFalse(h.model.dayNightMediaRecoveryMessages.isEmpty)

            if missingDay { h.model.dayWallpaperID = h.thirdID }
            if missingNight { h.model.nightWallpaperID = missingDay ? fourthID : h.thirdID }
            let replacement = DayNightWallpaperPair(
                dayAssetID: missingDay ? h.thirdID : h.dayID,
                nightAssetID: missingNight ? (missingDay ? fourthID : h.thirdID) : h.nightID
            )
            XCTAssertEqual(h.model.dayNightDraft, .init(dayAssetID: replacement.dayAssetID, nightAssetID: replacement.nightAssetID))
            XCTAssertTrue(h.model.canApplyDayNightWallpaper)
            h.service.onTypedActivation = {
                XCTAssertEqual(try h.store.dayNightPair(), replacement)
                XCTAssertEqual(try AppPreferences.pendingDayNightAssetIDs(defaults: h.defaults), h.pair.memberAssetIDs.union(replacement.memberAssetIDs))
            }
            await h.model.activateDayNightWallpaper()
            XCTAssertNil(h.model.activeAlert)
            XCTAssertEqual(h.service.typedRequests, [.automatic(groupID: ManifestStore.dayNightSubcategoryID)])
            XCTAssertEqual(h.service.verifyingPairs, [replacement])
            XCTAssertTrue(try AppPreferences.pendingDayNightAssetIDs(defaults: h.defaults).isEmpty)
            let reopened = AppModel(paths: h.paths, catalogueCompatibilityOverride: {}, systemService: h.service, automaticallyReload: false, preferencesDefaults: h.defaults)
            await reopened.reload()
            XCTAssertEqual(reopened.dayNightDraft, .init(dayAssetID: replacement.dayAssetID, nightAssetID: replacement.nightAssetID))
            XCTAssertEqual(reopened.registeredDayNightPair, replacement)
        }
    }

    func testReplacingInAppDeletedInactivePairMemberPreservesOtherChoice() async throws {
        for deleteDay in [true, false] {
            let h = try DayNightModelHarness()
            defer { h.cleanup() }
            try h.store.configureDayNightPair(h.pair)
            h.choosePair()
            h.service.selected = .single(assetID: h.thirdID)
            h.service.activeIDs = [h.thirdID]
            await h.model.reload()
            let removedID = deleteDay ? h.dayID : h.nightID
            await h.model.removeWallpaper(h.wallpaper(removedID))
            XCTAssertNil(try h.store.dayNightPair())
            XCTAssertFalse(h.model.canApplyDayNightWallpaper)
            XCTAssertTrue(h.model.dayNightMediaRecoveryMessages.contains { $0.contains("missing") })
            if deleteDay { h.model.dayWallpaperID = h.thirdID }
            else { h.model.nightWallpaperID = h.thirdID }
            let replacement = DayNightWallpaperPair(
                dayAssetID: deleteDay ? h.thirdID : h.dayID,
                nightAssetID: deleteDay ? h.nightID : h.thirdID
            )
            XCTAssertEqual(h.model.dayNightDraft, .init(dayAssetID: replacement.dayAssetID, nightAssetID: replacement.nightAssetID))
            XCTAssertTrue(h.model.canApplyDayNightWallpaper)
            await h.model.activateDayNightWallpaper()
            XCTAssertNil(h.model.activeAlert)
            XCTAssertEqual(h.service.verifyingPairs, [replacement])
            XCTAssertTrue(try AppPreferences.pendingDayNightAssetIDs(defaults: h.defaults).isEmpty)
            let reopened = AppModel(paths: h.paths, catalogueCompatibilityOverride: {}, systemService: h.service, automaticallyReload: false, preferencesDefaults: h.defaults)
            await reopened.reload()
            XCTAssertEqual(reopened.registeredDayNightPair, replacement)
            XCTAssertEqual(reopened.dayNightDraft, .init(dayAssetID: replacement.dayAssetID, nightAssetID: replacement.nightAssetID))
        }
    }

    func testMissingChoicesCanBeReplacedWhileDayNightSupportIsUnavailable() async throws {
        for (missingDay, missingNight) in [(true, false), (false, true), (true, true)] {
            for missingEntry in [true, false] {
                let h = try DayNightModelHarness()
                defer { h.cleanup() }
                let fourthID = "77777777-2222-4333-8444-555555555555"
                try Data("video".utf8).write(to: h.paths.videoURL(for: fourthID))
                try Data("thumbnail".utf8).write(to: h.paths.thumbnailURL(for: fourthID))
                try h.store.addWallpaper(id: fourthID, title: fourthID)
                h.choosePair()
                if !missingEntry { try h.store.configureDayNightPair(h.pair) }
                if missingEntry {
                    if missingDay { h.model.dayWallpaperID = UUID().uuidString }
                    if missingNight { h.model.nightWallpaperID = UUID().uuidString }
                } else {
                    if missingDay { try FileManager.default.removeItem(at: h.paths.videoURL(for: h.dayID)) }
                    if missingNight { try FileManager.default.removeItem(at: h.paths.thumbnailURL(for: h.nightID)) }
                }
                h.service.supportError = AerialDropError.dayNightUnavailable("Unverified native format")
                await h.model.reload()

                XCTAssertNotNil(h.model.dayNightUnavailableReason)
                XCTAssertEqual(h.model.dayNightMediaRecoveryMessages.count, (missingDay ? 1 : 0) + (missingNight ? 1 : 0))
                XCTAssertTrue(h.model.canEditDayNightChoices)
                XCTAssertFalse(h.model.canApplyDayNightWallpaper)
                let manifestBeforeEditing = try Data(contentsOf: h.paths.manifest)

                if missingDay { h.model.dayWallpaperID = h.thirdID }
                if missingNight { h.model.nightWallpaperID = missingDay ? fourthID : h.thirdID }
                let replacementPair = DayNightWallpaperPair(
                    dayAssetID: missingDay ? h.thirdID : h.dayID,
                    nightAssetID: missingNight ? (missingDay ? fourthID : h.thirdID) : h.nightID
                )
                let replacement = DayNightWallpaperDraft(
                    dayAssetID: replacementPair.dayAssetID,
                    nightAssetID: replacementPair.nightAssetID
                )
                XCTAssertEqual(h.model.dayNightDraft, replacement)
                if missingEntry {
                    XCTAssertTrue(h.model.dayNightMediaRecoveryMessages.isEmpty)
                } else {
                    XCTAssertEqual(try h.store.dayNightPair(), h.pair)
                    XCTAssertTrue(h.model.dayNightMediaRecoveryMessages.allSatisfy { $0.hasPrefix("Current pair:") })
                }
                XCTAssertEqual(try AppPreferences.dayNightDraft(defaults: h.defaults), replacement)
                XCTAssertEqual(try Data(contentsOf: h.paths.manifest), manifestBeforeEditing)

                h.model.isWorking = true
                XCTAssertFalse(h.model.canEditDayNightChoices)
                h.model.dayWallpaperID = nil
                XCTAssertEqual(h.model.dayNightDraft, replacement)
                h.model.isWorking = false

                await h.model.activateDayNightWallpaper()
                XCTAssertFalse(h.model.canApplyDayNightWallpaper)
                XCTAssertEqual(try Data(contentsOf: h.paths.manifest), manifestBeforeEditing)
                XCTAssertTrue(h.service.typedRequests.isEmpty)

                let reopened = AppModel(paths: h.paths, catalogueCompatibilityOverride: {}, systemService: h.service, automaticallyReload: false, preferencesDefaults: h.defaults)
                await reopened.reload()
                XCTAssertEqual(reopened.dayNightDraft, replacement)
                XCTAssertTrue(reopened.canEditDayNightChoices)
                XCTAssertFalse(reopened.canApplyDayNightWallpaper)

                h.service.supportError = nil
                await reopened.reload()
                XCTAssertTrue(reopened.canApplyDayNightWallpaper)
                await reopened.activateDayNightWallpaper()
                XCTAssertEqual(try h.store.dayNightPair(), replacementPair)
                XCTAssertEqual(h.service.typedRequests, [.automatic(groupID: ManifestStore.dayNightSubcategoryID)])
            }
        }
    }

    func testDayNightStatusNormalizesSingleAndFixedPairMemberSelections() async throws {
        let h = try DayNightModelHarness()
        defer { h.cleanup() }
        try h.store.configureDayNightPair(h.pair)
        h.choosePair()

        let targetForms: [[AerialSelectionRequest]] = [
            [.single(assetID: h.dayID), .single(assetID: h.dayID)],
            [.single(assetID: h.dayID), .fixedVariant(assetID: h.dayID)]
        ]
        for forms in targetForms {
            h.service.activeIDs = [h.dayID]
            h.service.selectionInspection = AerialSelectionInspection(targets: [
                .init(target: .allSpacesAndDisplays, rawAssetIDs: [h.dayID], recognizedSelection: forms[0]),
                .init(target: .systemDefault, rawAssetIDs: [h.dayID], recognizedSelection: forms[1])
            ])
            await h.model.reload()
            XCTAssertEqual(
                h.model.dayNightStatusMessage,
                "Day is selected on all Spaces and displays. Automatic switching is off."
            )
        }

        h.service.activeIDs = [h.dayID, h.nightID]
        h.service.selectionInspection = AerialSelectionInspection(targets: [
            .init(target: .allSpacesAndDisplays, rawAssetIDs: [h.dayID], recognizedSelection: .single(assetID: h.dayID)),
            .init(target: .systemDefault, rawAssetIDs: [h.nightID], recognizedSelection: .fixedVariant(assetID: h.nightID))
        ])
        await h.model.reload()
        XCTAssertEqual(
            h.model.dayNightStatusMessage,
            "Day/Night selections vary across Spaces and displays. Automatic switching is off."
        )

        h.service.activeIDs = [h.dayID, h.thirdID]
        h.service.selectionInspection = AerialSelectionInspection(targets: [
            .init(target: .allSpacesAndDisplays, rawAssetIDs: [h.dayID], recognizedSelection: .single(assetID: h.dayID)),
            .init(target: .systemDefault, rawAssetIDs: [h.thirdID], recognizedSelection: .single(assetID: h.thirdID))
        ])
        await h.model.reload()
        XCTAssertEqual(
            h.model.dayNightStatusMessage,
            "Day/Night is selected on some targets. Apply again to select Automatic everywhere."
        )
    }

    func testSavingRolesPersistsWithoutRegisteringOrActivating() async throws {
        let h = try DayNightModelHarness()
        defer { h.cleanup() }
        await h.model.reload()
        let before = try Data(contentsOf: h.paths.manifest)
        h.choosePair()
        XCTAssertEqual(try AppPreferences.dayNightDraft(defaults: h.defaults), h.model.dayNightDraft)
        XCTAssertEqual(try Data(contentsOf: h.paths.manifest), before)
        XCTAssertNil(try h.store.dayNightPair())
        XCTAssertTrue(h.service.typedRequests.isEmpty)
        let reopened = AppModel(paths: h.paths, catalogueCompatibilityOverride: {}, systemService: h.service, automaticallyReload: false, preferencesDefaults: h.defaults)
        XCTAssertEqual(reopened.dayWallpaperID, h.dayID)
        XCTAssertEqual(reopened.nightWallpaperID, h.nightID)
    }

    func testApplyRegistersPairBeforeActivationAndClearsProtectionOnlyOnSuccess() async throws {
        let h = try DayNightModelHarness()
        defer { h.cleanup() }
        await h.model.reload()
        h.choosePair()
        h.service.onTypedActivation = {
            XCTAssertEqual(try h.store.dayNightPair(), h.pair)
            XCTAssertEqual(try AppPreferences.pendingDayNightAssetIDs(defaults: h.defaults), h.pair.memberAssetIDs)
            XCTAssertTrue(h.model.isWorking)
            XCTAssertEqual(h.model.operationLabel, "Applying Day/Night wallpaper…")
        }
        await h.model.activateDayNightWallpaper()
        XCTAssertEqual(h.service.typedRequests, [.automatic(groupID: ManifestStore.dayNightSubcategoryID)])
        XCTAssertEqual(try h.store.dayNightPair(), h.pair)
        XCTAssertTrue(try AppPreferences.pendingDayNightAssetIDs(defaults: h.defaults).isEmpty)
        XCTAssertFalse(h.model.isDayNightRecoveryPending)
        XCTAssertEqual(h.model.dayNightStatusMessage, "Automatic is selected on all Spaces and displays.")
        XCTAssertFalse(h.model.isWorking)
        XCTAssertNil(h.model.activeAlert)
    }

    func testFailedApplyRetainsOldAndNewMembersAcrossRelaunch() async throws {
        let h = try DayNightModelHarness()
        defer { h.cleanup() }
        try h.store.configureDayNightPair(h.pair)
        await h.model.reload()
        h.model.dayWallpaperID = h.thirdID
        h.model.nightWallpaperID = h.nightID
        h.service.activationError = AerialDropError.nativeWallpaperRefreshFailed("simulated failure")
        await h.model.activateDayNightWallpaper()
        let protected: Set<String> = [h.dayID, h.nightID, h.thirdID]
        XCTAssertEqual(try AppPreferences.pendingDayNightAssetIDs(defaults: h.defaults), protected)
        XCTAssertEqual(try h.store.dayNightPair()?.dayAssetID, h.thirdID)
        XCTAssertTrue(h.model.isDayNightRecoveryPending)
        XCTAssertEqual(h.model.activeAlert?.title, "Couldn’t Apply Day/Night Wallpaper")
        let reopened = AppModel(paths: h.paths, catalogueCompatibilityOverride: {}, systemService: h.service, automaticallyReload: false, preferencesDefaults: h.defaults)
        await reopened.reload()
        XCTAssertTrue(reopened.isDayNightRecoveryPending)
        XCTAssertEqual(reopened.removalReadiness(for: [h.dayID]), .verifiedActive)
        await reopened.removeWallpaper(h.wallpaper(h.dayID), allowingUnverifiedSelection: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: h.paths.videoURL(for: h.dayID).path))
    }

    func testImportPreservesPendingFormerPairMemberWithMissingThumbnail() async throws {
        let h = try DayNightModelHarness()
        defer { h.cleanup() }
        try h.store.configureDayNightPair(h.pair)
        try FileManager.default.removeItem(at: h.paths.thumbnailURL(for: h.dayID))
        h.service.selected = .fixedVariant(assetID: h.dayID)
        h.service.activeIDs = [h.dayID]
        await h.model.reload()
        h.model.dayWallpaperID = h.thirdID
        h.model.nightWallpaperID = h.nightID
        h.service.activationError = AerialDropError.nativeWallpaperRefreshFailed("simulated failure")
        await h.model.activateDayNightWallpaper()

        let replacement = DayNightWallpaperPair(dayAssetID: h.thirdID, nightAssetID: h.nightID)
        let pending = h.pair.memberAssetIDs.union(replacement.memberAssetIDs)
        XCTAssertEqual(try h.store.dayNightPair(), replacement)
        XCTAssertEqual(try AppPreferences.pendingDayNightAssetIDs(defaults: h.defaults), pending)

        let processor = SuspendedVideoProcessor()
        let model = AppModel(
            paths: h.paths, catalogueCompatibilityOverride: {}, systemService: h.service,
            videoProcessor: processor, automaticallyReload: false,
            automaticActivationEnabled: { false }, preferencesDefaults: h.defaults,
            availableCapacityProvider: { _ in nil }
        )
        await model.reload()
        model.selectedVideo = h.home.appending(path: "source.mov")
        model.isSelectedVideoValid = true
        model.title = "Imported"
        model.sourceResolution = CGSize(width: 1920, height: 1080)
        model.importSelectedVideo()
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while await processor.request(at: 0) == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        guard await processor.request(at: 0) != nil else {
            XCTFail("The import never reached its suspended encode")
            return
        }
        try await processor.completeEncode(0)
        await waitForRecovery { !model.isWorking }

        XCTAssertEqual(model.stage, .finished)
        XCTAssertEqual(model.importOutcome?.activationResult, .installedOnly)
        XCTAssertTrue(model.wallpapers.contains { $0.id == h.dayID })
        XCTAssertTrue(FileManager.default.fileExists(atPath: h.paths.videoURL(for: h.dayID).path))
        XCTAssertEqual(try AppPreferences.pendingDayNightAssetIDs(defaults: h.defaults), pending)

        let imported = try XCTUnwrap(model.importOutcome?.wallpaper)
        model.rename(imported, to: "Renamed")
        await waitForRecovery { !model.isWorking }
        XCTAssertEqual(model.wallpapers.first { $0.id == imported.id }?.title, "Renamed")
        XCTAssertTrue(model.wallpapers.contains { $0.id == h.dayID })

        await model.removeWallpaper(imported)
        XCTAssertFalse(model.wallpapers.contains { $0.id == imported.id })
        XCTAssertTrue(model.wallpapers.contains { $0.id == h.dayID })

        await model.removeWallpaper(h.wallpaper(h.dayID), allowingUnverifiedSelection: true)
        XCTAssertTrue(try h.store.importedWallpapers().contains { $0.id == h.dayID })
        XCTAssertTrue(FileManager.default.fileExists(atPath: h.paths.videoURL(for: h.dayID).path))
    }

    func testAutomaticAndFixedSelectionsProtectBothMembers() async throws {
        let h = try DayNightModelHarness()
        defer { h.cleanup() }
        try h.store.configureDayNightPair(h.pair)
        for selected in [ManifestStore.dayNightSubcategoryID, h.dayID, h.nightID,
                         ManifestStore.dayNightSubcategoryID.lowercased(), h.nightID.lowercased()] {
            h.service.activeIDs = [selected]
            await h.model.reload()
            XCTAssertEqual(h.model.removalReadiness(for: h.pair.memberAssetIDs), .verifiedActive)
            XCTAssertTrue(h.pair.memberAssetIDs.isSubset(of: h.model.activeAerialAssetIDs))
            let before = try Data(contentsOf: h.paths.manifest)
            await h.model.removeWallpaper(h.wallpaper(h.nightID), allowingUnverifiedSelection: true)
            XCTAssertEqual(try Data(contentsOf: h.paths.manifest), before)
        }
    }

    func testUnknownSelectionCannotRemovePairOrPendingVideosEvenWithAcknowledgement() async throws {
        let h = try DayNightModelHarness()
        defer { h.cleanup() }
        try h.store.configureDayNightPair(h.pair)
        h.service.selectionReadError = AerialDropError.wallpaperSelectionUnknownForRemoval
        await h.model.reload()
        let before = try Data(contentsOf: h.paths.manifest)
        await h.model.removeWallpaper(h.wallpaper(h.dayID), allowingUnverifiedSelection: true)
        await h.model.removeAllWallpapers(confirmedIDs: Set(h.model.wallpapers.map(\.id)), allowingUnverifiedSelection: true)
        XCTAssertEqual(try Data(contentsOf: h.paths.manifest), before)
        XCTAssertTrue(FileManager.default.fileExists(atPath: h.paths.videoURL(for: h.dayID).path))
    }

    func testFreshSingleReplacesPairAndReleasesPendingProtection() async throws {
        let h = try DayNightModelHarness()
        defer { h.cleanup() }
        try h.store.configureDayNightPair(h.pair)
        try AppPreferences.protectDayNightAssetIDs(h.pair.memberAssetIDs, defaults: h.defaults)
        await h.model.reload()
        await h.model.activateWallpaper(h.wallpaper(h.thirdID))
        XCTAssertEqual(h.service.typedRequests, [.single(assetID: h.thirdID)])
        XCTAssertTrue(h.service.legacyRequests.isEmpty)
        XCTAssertTrue(try AppPreferences.pendingDayNightAssetIDs(defaults: h.defaults).isEmpty)
        XCTAssertEqual(h.model.removalReadiness(for: [h.dayID]), .verifiedInactive)
        await h.model.removeWallpaper(h.wallpaper(h.dayID))
        XCTAssertNil(try h.store.dayNightPair())
        XCTAssertFalse(FileManager.default.fileExists(atPath: h.paths.videoURL(for: h.dayID).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: h.paths.videoURL(for: h.nightID).path))
    }

    func testPairedMemberManualActivationUsesFixedVariant() async throws {
        let h = try DayNightModelHarness()
        defer { h.cleanup() }
        try h.store.configureDayNightPair(h.pair)
        await h.model.reload()
        await h.model.activateWallpaper(h.wallpaper(h.nightID))
        XCTAssertEqual(h.service.typedRequests, [.fixedVariant(assetID: h.nightID)])
        XCTAssertEqual(h.service.verifyingPairs, [h.pair])
        XCTAssertEqual(h.model.dayNightStatusMessage, "Night is selected on all Spaces and displays. Automatic switching is off.")
    }

    func testPostImportSingleUsesFreshTransitionWhenPairExists() async throws {
        let h = try DayNightModelHarness()
        defer { h.cleanup() }
        try h.store.configureDayNightPair(h.pair)
        await h.model.reload()
        let result = await h.model.applyPostImportWallpaperSetting(to: h.wallpaper(h.thirdID), automaticallyActivate: true)
        XCTAssertEqual(result, .activatedEverywhere)
        XCTAssertEqual(h.service.typedRequests, [.single(assetID: h.thirdID)])
        XCTAssertTrue(try AppPreferences.pendingDayNightAssetIDs(defaults: h.defaults).isEmpty)
    }

    func testLegacySinglePathStaysAvailableWhenDayNightUnsupported() async throws {
        let h = try DayNightModelHarness()
        defer { h.cleanup() }
        h.service.supportError = AerialDropError.dayNightUnavailable("macOS 26")
        await h.model.reload()
        h.choosePair()
        XCTAssertFalse(h.model.canApplyDayNightWallpaper)
        await h.model.activateDayNightWallpaper()
        XCTAssertNil(try h.store.dayNightPair())
        XCTAssertTrue(h.service.typedRequests.isEmpty)
        await h.model.activateWallpaper(h.wallpaper(h.dayID))
        XCTAssertEqual(h.service.legacyRequests, [h.dayID])
    }

    func testSameVideoAndMissingSavedVideoBlockApplyWithoutMutation() async throws {
        let h = try DayNightModelHarness()
        defer { h.cleanup() }
        await h.model.reload()
        h.model.dayWallpaperID = h.dayID
        h.model.nightWallpaperID = h.dayID
        XCTAssertEqual(h.model.dayNightApplyBlockerMessage, "Choose different wallpapers for Day and Night.")
        let before = try Data(contentsOf: h.paths.manifest)
        await h.model.activateDayNightWallpaper()
        XCTAssertEqual(try Data(contentsOf: h.paths.manifest), before)
        XCTAssertTrue(try AppPreferences.pendingDayNightAssetIDs(defaults: h.defaults).isEmpty)
        h.model.nightWallpaperID = UUID().uuidString
        XCTAssertTrue(h.model.dayNightApplyBlockerMessage?.contains("saved Night wallpaper is missing") == true)
        XCTAssertNotNil(h.model.nightWallpaperID)
    }

    func testExternalSelectionRefreshDistinguishesSavedDraftFromActualMode() async throws {
        let h = try DayNightModelHarness()
        defer { h.cleanup() }
        try h.store.configureDayNightPair(h.pair)
        h.choosePair()
        h.service.selected = .automatic(groupID: ManifestStore.dayNightSubcategoryID)
        h.service.activeIDs = [ManifestStore.dayNightSubcategoryID]
        await h.model.reload()
        XCTAssertTrue(h.model.dayNightStatusMessage.hasPrefix("Automatic is selected"))
        h.model.dayWallpaperID = h.thirdID
        XCTAssertTrue(h.model.dayNightStatusMessage.contains("Apply your saved choices"))
        h.service.selected = .single(assetID: h.thirdID)
        h.service.activeIDs = [h.thirdID]
        await h.model.refreshCataloguePreservingContent()
        XCTAssertEqual(h.model.dayNightStatusMessage, "Choices are saved. Apply Day/Night to change the wallpaper.")
    }

    func testMalformedProtectionFailsClosedAndFreshSingleRecoversIt() async throws {
        let h = try DayNightModelHarness()
        defer { h.cleanup() }
        h.defaults.set([42], forKey: AppPreferences.pendingDayNightAssetIDsKey)
        await h.model.reload()
        XCTAssertTrue(h.model.isDayNightRecoveryPending)
        let before = try Data(contentsOf: h.paths.manifest)
        await h.model.removeWallpaper(h.wallpaper(h.dayID), allowingUnverifiedSelection: true)
        XCTAssertEqual(try Data(contentsOf: h.paths.manifest), before)
        await h.model.activateWallpaper(h.wallpaper(h.thirdID))
        XCTAssertEqual(h.service.typedRequests, [.single(assetID: h.thirdID)])
        XCTAssertTrue(try AppPreferences.pendingDayNightAssetIDs(defaults: h.defaults).isEmpty)
        XCTAssertFalse(h.model.isDayNightRecoveryPending)
    }

    func testSelectedOrdinaryWallpaperCanRecoverPersistedProtectionAfterRelaunch() async throws {
        let h = try DayNightModelHarness()
        defer { h.cleanup() }
        try h.store.removeWallpaper(id: h.dayID)
        try h.store.removeWallpaper(id: h.nightID)
        try AppPreferences.protectDayNightAssetIDs(h.pair.memberAssetIDs, defaults: h.defaults)
        h.service.activeIDs = [h.thirdID]
        h.service.selected = .single(assetID: h.thirdID)
        let reopened = AppModel(paths: h.paths, catalogueCompatibilityOverride: {}, systemService: h.service, automaticallyReload: false, preferencesDefaults: h.defaults)
        await reopened.reload()
        let wallpaper = h.wallpaper(h.thirdID)
        XCTAssertNil(try h.store.dayNightPair())
        XCTAssertEqual(try h.store.importedWallpapers().map(\.id), [h.thirdID])
        XCTAssertTrue(reopened.isDayNightRecoveryPending)
        XCTAssertNil(reopened.activationFailure)
        XCTAssertFalse(reopened.isWallpaperAlreadySelected(wallpaper))
        XCTAssertEqual(reopened.removalReadiness(for: [h.thirdID]), .verifiedActive)
        let before = try Data(contentsOf: h.paths.manifest)
        await reopened.removeWallpaper(wallpaper, allowingUnverifiedSelection: true)
        XCTAssertEqual(try Data(contentsOf: h.paths.manifest), before)
        XCTAssertTrue(FileManager.default.fileExists(atPath: wallpaper.videoURL.path))
        XCTAssertEqual(try AppPreferences.pendingDayNightAssetIDs(defaults: h.defaults), h.pair.memberAssetIDs)
        await reopened.activateWallpaper(wallpaper)
        XCTAssertEqual(h.service.typedRequests, [.single(assetID: h.thirdID)])
        XCTAssertTrue(h.service.legacyRequests.isEmpty)
        XCTAssertTrue(try AppPreferences.pendingDayNightAssetIDs(defaults: h.defaults).isEmpty)
        XCTAssertFalse(reopened.isDayNightRecoveryPending)
        XCTAssertTrue(reopened.isWallpaperAlreadySelected(wallpaper))
        XCTAssertNil(reopened.activationFailure)
    }

    func testSelectedOrdinaryWallpaperCanRecoverMalformedProtectionAfterRelaunch() async throws {
        let h = try DayNightModelHarness()
        defer { h.cleanup() }
        try h.store.removeWallpaper(id: h.dayID)
        try h.store.removeWallpaper(id: h.nightID)
        h.defaults.set([42], forKey: AppPreferences.pendingDayNightAssetIDsKey)
        XCTAssertTrue(h.defaults.synchronize())
        h.service.activeIDs = [h.thirdID]
        h.service.selected = .single(assetID: h.thirdID)
        let reopened = AppModel(paths: h.paths, catalogueCompatibilityOverride: {}, systemService: h.service, automaticallyReload: false, preferencesDefaults: h.defaults)
        await reopened.reload()
        let wallpaper = h.wallpaper(h.thirdID)
        XCTAssertNil(try h.store.dayNightPair())
        XCTAssertEqual(try h.store.importedWallpapers().map(\.id), [h.thirdID])
        XCTAssertTrue(reopened.isDayNightRecoveryPending)
        XCTAssertNil(reopened.activationFailure)
        XCTAssertFalse(reopened.isWallpaperAlreadySelected(wallpaper))
        XCTAssertEqual(reopened.removalReadiness(for: [h.thirdID]), .unknown)
        let before = try Data(contentsOf: h.paths.manifest)
        await reopened.removeWallpaper(wallpaper, allowingUnverifiedSelection: true)
        XCTAssertEqual(try Data(contentsOf: h.paths.manifest), before)
        XCTAssertTrue(FileManager.default.fileExists(atPath: wallpaper.videoURL.path))
        XCTAssertThrowsError(try AppPreferences.pendingDayNightAssetIDs(defaults: h.defaults))
        await reopened.activateWallpaper(wallpaper)
        XCTAssertEqual(h.service.typedRequests, [.single(assetID: h.thirdID)])
        XCTAssertTrue(h.service.legacyRequests.isEmpty)
        XCTAssertTrue(try AppPreferences.pendingDayNightAssetIDs(defaults: h.defaults).isEmpty)
        XCTAssertFalse(reopened.isDayNightRecoveryPending)
        XCTAssertTrue(reopened.isWallpaperAlreadySelected(wallpaper))
        XCTAssertNil(reopened.activationFailure)
    }

    func testRestoreCannotRemovePreviouslyCachedPendingMember() async throws {
        let h = try DayNightModelHarness()
        defer { h.cleanup() }
        let backup = try XCTUnwrap(h.store.latestBackup()) // before third import
        try AppPreferences.protectDayNightAssetIDs([h.thirdID], defaults: h.defaults)
        await h.model.reload()
        let before = try Data(contentsOf: h.paths.manifest)
        await h.model.restoreLatestBackup(backup)
        XCTAssertEqual(try Data(contentsOf: h.paths.manifest), before)
        XCTAssertEqual(h.model.activeAlert?.title, "Restore Failed")
    }

    func testLatePairedRemovalKeepsBothFilesProtectedAcrossRelaunch() async throws {
        let h = try DayNightModelHarness()
        defer { h.cleanup() }
        try h.store.configureDayNightPair(h.pair)
        await h.model.reload()
        h.service.onSelectionRead = {
            if try !h.store.importedWallpapers().contains(where: { $0.id == h.dayID }) {
                h.service.activeIDs = [h.nightID]
                h.service.selected = .fixedVariant(assetID: h.nightID)
            }
        }
        await h.model.removeWallpapers([h.wallpaper(h.dayID)])
        XCTAssertNil(try h.store.dayNightPair())
        XCTAssertFalse(try h.store.importedWallpapers().contains(where: { $0.id == h.dayID }))
        XCTAssertTrue(FileManager.default.fileExists(atPath: h.paths.videoURL(for: h.dayID).path))
        XCTAssertTrue(h.model.activeAlert?.message.contains("Removed 1 of 1") == true)
        XCTAssertEqual(try AppPreferences.pendingDayNightAssetIDs(defaults: h.defaults), h.pair.memberAssetIDs)
        let reopened = AppModel(paths: h.paths, catalogueCompatibilityOverride: {}, systemService: h.service, automaticallyReload: false, preferencesDefaults: h.defaults)
        await reopened.reload()
        XCTAssertTrue(reopened.isDayNightRecoveryPending)
        XCTAssertEqual(reopened.removalReadiness(for: [h.dayID]), .verifiedActive)
        await reopened.removeWallpaper(h.wallpaper(h.nightID), allowingUnverifiedSelection: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: h.paths.videoURL(for: h.nightID).path))
    }

    func testOrphanGroupCannotBeBypassedWithRemovalAcknowledgement() async throws {
        let h = try DayNightModelHarness()
        defer { h.cleanup() }
        h.service.activeIDs = [ManifestStore.dayNightSubcategoryID]
        await h.model.reload()
        let before = try Data(contentsOf: h.paths.manifest)
        await h.model.removeWallpaper(h.wallpaper(h.dayID), allowingUnverifiedSelection: true)
        await h.model.removeAllWallpapers(confirmedIDs: Set(h.model.wallpapers.map(\.id)), allowingUnverifiedSelection: true)
        XCTAssertEqual(try Data(contentsOf: h.paths.manifest), before)
        XCTAssertTrue(h.model.isSelectionStatusUnknown)
    }

    func testLateOrphanGroupRetainsMediaAndBlocksFurtherRemoval() async throws {
        let h = try DayNightModelHarness()
        defer { h.cleanup() }
        await h.model.reload()
        h.service.onSelectionRead = {
            if try !h.store.importedWallpapers().contains(where: { $0.id == h.dayID }) {
                h.service.activeIDs = [ManifestStore.dayNightSubcategoryID]
            }
        }
        await h.model.removeWallpaper(h.wallpaper(h.dayID), allowingUnverifiedSelection: true)
        XCTAssertFalse(try h.store.importedWallpapers().contains(where: { $0.id == h.dayID }))
        XCTAssertTrue(FileManager.default.fileExists(atPath: h.paths.videoURL(for: h.dayID).path))
        XCTAssertTrue(h.model.isSelectionStatusUnknown)
        let before = try Data(contentsOf: h.paths.manifest)
        await h.model.removeWallpaper(h.wallpaper(h.nightID), allowingUnverifiedSelection: true)
        XCTAssertEqual(try Data(contentsOf: h.paths.manifest), before)
    }

    func testFailedManualAndPostImportActivationKeepProtectionUntilRetry() async throws {
        let h = try DayNightModelHarness()
        defer { h.cleanup() }
        try h.store.configureDayNightPair(h.pair)
        await h.model.reload()
        h.service.activationError = AerialDropError.nativeWallpaperRefreshFailed("simulated failure")
        await h.model.activateWallpaper(h.wallpaper(h.nightID))
        XCTAssertEqual(try AppPreferences.pendingDayNightAssetIDs(defaults: h.defaults), h.pair.memberAssetIDs)
        XCTAssertTrue(h.model.isDayNightRecoveryPending)
        XCTAssertNotNil(h.model.activationFailure)
        let result = await h.model.applyPostImportWallpaperSetting(to: h.wallpaper(h.thirdID), automaticallyActivate: true)
        XCTAssertEqual(result, .activationFailed)
        XCTAssertEqual(try AppPreferences.pendingDayNightAssetIDs(defaults: h.defaults), h.pair.memberAssetIDs.union([h.thirdID]))
        h.service.activationError = nil
        await h.model.activateWallpaper(h.wallpaper(h.thirdID))
        XCTAssertTrue(try AppPreferences.pendingDayNightAssetIDs(defaults: h.defaults).isEmpty)
        XCTAssertFalse(h.model.isDayNightRecoveryPending)
    }

    func testConcurrentProtectionIsNotClearedAfterSuccessfulActivation() async throws {
        let h = try DayNightModelHarness()
        defer { h.cleanup() }
        await h.model.reload()
        h.choosePair()
        h.service.onTypedActivation = {
            try AppPreferences.protectDayNightAssetIDs([h.thirdID], defaults: h.defaults)
        }
        await h.model.activateDayNightWallpaper()
        XCTAssertEqual(try AppPreferences.pendingDayNightAssetIDs(defaults: h.defaults), h.pair.memberAssetIDs.union([h.thirdID]))
        XCTAssertTrue(h.model.isDayNightRecoveryPending)
        XCTAssertEqual(h.model.activeAlert?.title, "Couldn’t Apply Day/Night Wallpaper")
    }

    func testMalformedRecoveryDoesNotClearNewProtectionDuringActivation() async throws {
        let h = try DayNightModelHarness()
        defer { h.cleanup() }
        h.defaults.set([42], forKey: AppPreferences.pendingDayNightAssetIDsKey)
        await h.model.reload()
        h.service.onTypedActivation = {
            h.defaults.set([h.dayID], forKey: AppPreferences.pendingDayNightAssetIDsKey)
            XCTAssertTrue(h.defaults.synchronize())
        }
        await h.model.activateWallpaper(h.wallpaper(h.thirdID))
        XCTAssertEqual(try AppPreferences.pendingDayNightAssetIDs(defaults: h.defaults), [h.dayID])
        XCTAssertTrue(h.model.isDayNightRecoveryPending)
        XCTAssertNotNil(h.model.activationFailure)
    }

    func testLateRestoreRetainsPreviousPairProtectionAfterGroupDisappears() async throws {
        let h = try DayNightModelHarness()
        defer { h.cleanup() }
        try h.store.configureDayNightPair(h.pair)
        let backup = try XCTUnwrap(h.store.latestBackup()) // all assets, before group registration
        await h.model.reload()
        h.service.onSelectionRead = {
            if try h.store.dayNightPair() == nil {
                h.service.activeIDs = [h.dayID]
                h.service.selected = .fixedVariant(assetID: h.dayID)
            }
        }
        await h.model.restoreLatestBackup(backup)
        XCTAssertNil(try h.store.dayNightPair())
        XCTAssertEqual(h.model.activeAlert?.title, "Restore Needs Attention")
        XCTAssertEqual(try AppPreferences.pendingDayNightAssetIDs(defaults: h.defaults), h.pair.memberAssetIDs)
        XCTAssertEqual(h.model.removalReadiness(for: [h.nightID]), .verifiedActive)
    }
}

@MainActor
private final class DayNightModelHarness {
    let dayID = "11111111-2222-4333-8444-555555555555"
    let nightID = "AAAAAAAA-BBBB-4CCC-8DDD-EEEEEEEEEEEE"
    let thirdID = "99999999-2222-4333-8444-555555555555"
    let home: URL
    let paths: WallpaperPaths
    let store: ManifestStore
    let defaults: UserDefaults
    private let suite: String?
    let service = DayNightFakeService()
    let model: AppModel
    var pair: DayNightWallpaperPair { .init(dayAssetID: dayID, nightAssetID: nightID) }

    init(preferences: UserDefaults? = nil) throws {
        home = FileManager.default.temporaryDirectory.appending(path: "AerialDropDayNightModel-\(UUID().uuidString)")
        paths = WallpaperPaths(homeDirectory: home)
        store = ManifestStore(paths: paths)
        if let preferences {
            suite = nil
            defaults = preferences
        } else {
            let suiteName = "AerialDropDayNightModelTests.\(UUID().uuidString)"
            suite = suiteName
            defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        }
        try store.prepareDirectories()
        try JSONSerialization.data(withJSONObject: ["version": 1, "initialAssetCount": 0, "assets": [], "categories": []])
            .write(to: paths.manifest)
        for id in [dayID, nightID, thirdID] {
            try Data("video".utf8).write(to: paths.videoURL(for: id))
            try Data("thumbnail".utf8).write(to: paths.thumbnailURL(for: id))
            try store.addWallpaper(id: id, title: id)
        }
        model = AppModel(paths: paths, catalogueCompatibilityOverride: {}, systemService: service, automaticallyReload: false, preferencesDefaults: defaults)
    }

    func cleanup() {
        if let suite {
            defaults.removePersistentDomain(forName: suite)
            _ = defaults.synchronize()
        }
        try? FileManager.default.removeItem(at: home)
    }
    func choosePair() { model.dayWallpaperID = dayID; model.nightWallpaperID = nightID }
    func wallpaper(_ id: String) -> ManagedWallpaper {
        .init(id: id, title: id, videoURL: paths.videoURL(for: id), thumbnailURL: paths.thumbnailURL(for: id), resolution: nil)
    }
}

@MainActor
private final class DayNightFakeService: WallpaperServicing {
    var activeIDs: Set<String> = []
    var selected: AerialSelectionRequest?
    var selectionInspection: AerialSelectionInspection?
    var typedRequests: [AerialSelectionRequest] = []
    var verifyingPairs: [DayNightWallpaperPair?] = []
    var legacyRequests: [String] = []
    var supportError: Error?
    var selectionReadError: Error?
    var activationError: Error?
    var onTypedActivation: (() throws -> Void)?
    var onSelectionRead: (() throws -> Void)?
    func activeAerialAssetIDs() throws -> Set<String> {
        try onSelectionRead?()
        if let selectionReadError { throw selectionReadError }
        return activeIDs
    }
    func inspectAerialSelections() throws -> AerialSelectionInspection {
        if let selectionInspection { return selectionInspection }
        return .init(targets: [.init(target: .allSpacesAndDisplays, rawAssetIDs: try activeAerialAssetIDs(), recognizedSelection: selected),
            .init(target: .systemDefault, rawAssetIDs: activeIDs, recognizedSelection: selected)])
    }
    func validateDayNightSupport() throws { if let supportError { throw supportError } }
    func activateAerial(assetID: String) async throws {
        legacyRequests.append(assetID)
        if let activationError { throw activationError }
        activeIDs = [assetID]; selected = .single(assetID: assetID)
    }
    func activateAerial(_ selection: AerialSelectionRequest, verifyingPair: DayNightWallpaperPair?) async throws {
        typedRequests.append(selection); verifyingPairs.append(verifyingPair)
        try onTypedActivation?()
        if let activationError { throw activationError }
        activeIDs = [selection.assetID]; selected = selection
    }
    func refresh() async { }
    func openWallpaperSettings() { }
    func openFolder(_: URL) { }
    func revealInFinder(_: URL) { }
}

@MainActor
final class DayNightPickerSmokeTests: XCTestCase {
    func testMissingIDsCanBeReplacedWhenNativeSupportIsUnavailable() async throws {
        try await checkRecovery(missingEntry: true)
    }

    func testMissingMediaCanBeReplacedWhenNativeSupportIsAvailable() async throws {
        try await checkRecovery(missingEntry: false)
    }

    private func checkRecovery(missingEntry: Bool) async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["AERIALDROP_RUN_GUI_SMOKE"] == "1",
                          "Set AERIALDROP_RUN_GUI_SMOKE=1 in a logged-in macOS desktop session.")
        guard CGSessionCopyCurrentDictionary() != nil else {
            XCTFail("The requested picker smoke test needs a WindowServer session.")
            return
        }

        if NSApp == nil {
            let application = NSApplication.shared
            application.setActivationPolicy(.accessory)
            application.finishLaunching()
        }

        let fixture = try DayNightModelHarness(preferences: PickerSmokePreferences())
        defer { fixture.cleanup() }
        let fourthID = "77777777-2222-4333-8444-555555555555"
        let fourthTitle = "Fixture Night Replacement"
        try Data("video".utf8).write(to: fixture.paths.videoURL(for: fourthID))
        try Data("thumbnail".utf8).write(to: fixture.paths.thumbnailURL(for: fourthID))
        try fixture.store.addWallpaper(id: fourthID, title: fourthTitle)

        if missingEntry {
            fixture.model.dayWallpaperID = UUID().uuidString
            fixture.model.nightWallpaperID = UUID().uuidString
            fixture.service.supportError = AerialDropError.dayNightUnavailable("Fixture native support disabled")
        } else {
            fixture.choosePair()
            try FileManager.default.removeItem(at: fixture.paths.videoURL(for: fixture.dayID))
            try FileManager.default.removeItem(at: fixture.paths.thumbnailURL(for: fixture.nightID))
        }
        await fixture.model.reload()
        XCTAssertEqual(fixture.model.dayNightMediaRecoveryMessages.count, 2)
        let originalDraft = fixture.model.dayNightDraft
        let manifestBefore = try Data(contentsOf: fixture.paths.manifest)
        var expansion = AppPreferences.dayNightSectionExpansionPreference(defaults: fixture.defaults)
        DayNightSectionExpansionState.recordUserChoice(
            expanded: false,
            attentionToken: fixture.model.dayNightSectionAttentionToken,
            preference: &expansion
        )
        AppPreferences.setDayNightSectionExpansionPreference(expansion, defaults: fixture.defaults)

        let host = NSHostingView(rootView: PickerSmokeView(defaults: fixture.defaults)
            .environment(fixture.model)
            .transaction { $0.disablesAnimations = true })
        let window = NSWindow(contentRect: NSRect(x: 150, y: 150, width: 850, height: 450),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "AerialDrop picker fixture \(UUID().uuidString)"
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }

        let app = AXUIElementCreateApplication(getpid())
        AXUIElementSetMessagingTimeout(app, 3)
        let windowElement = try await wait("picker fixture visibility") {
            (attribute(app, kAXWindowsAttribute) as? [AXUIElement])?.first {
                attribute($0, kAXTitleAttribute) as? String == window.title
            }
        }
        let edit = try await wait("Edit") { find(windowElement, id: "day-night-edit") }
        XCTAssertEqual(attribute(edit, kAXValueAttribute) as? String, "Collapsed")
        try press(edit)
        let day = try await wait("Day picker") { find(windowElement, id: "day-night-choice-day") }
        let night = try await wait("Night picker") { find(windowElement, id: "day-night-choice-night") }
        XCTAssertEqual(attribute(day, kAXRoleAttribute) as? String, kAXPopUpButtonRole)
        XCTAssertEqual(attribute(night, kAXRoleAttribute) as? String, kAXPopUpButtonRole)
        XCTAssertEqual(attribute(day, kAXEnabledAttribute) as? Bool, true)
        XCTAssertEqual(attribute(night, kAXEnabledAttribute) as? Bool, true)
        XCTAssertEqual(attribute(day, kAXValueAttribute) as? String, missingEntry ? "Wallpaper Missing" : fixture.dayID)
        XCTAssertEqual(attribute(night, kAXValueAttribute) as? String, missingEntry ? "Wallpaper Missing" : fixture.nightID)
        let apply = try await wait("Apply") { find(windowElement, id: "day-night-apply") }
        XCTAssertEqual(attribute(apply, kAXEnabledAttribute) as? Bool, false)
        XCTAssertEqual(fixture.model.dayNightDraft, originalDraft)
        XCTAssertEqual(try AppPreferences.dayNightDraft(defaults: fixture.defaults), originalDraft)
        XCTAssertEqual(try Data(contentsOf: fixture.paths.manifest), manifestBefore)

        try await choose(fixture.thirdID, menu: day,
                         expectedSelection: missingEntry ? "Wallpaper Missing" : fixture.dayID,
                         fixtureTitles: [fixture.thirdID, fourthTitle])
        _ = try await wait("saved Day choice") {
            fixture.model.dayWallpaperID == fixture.thirdID ? true : nil
        }
        XCTAssertEqual(fixture.model.nightWallpaperID, originalDraft.nightAssetID)
        XCTAssertEqual(try AppPreferences.dayNightDraft(defaults: fixture.defaults).nightAssetID, originalDraft.nightAssetID)
        let updatedNight = try await wait("Night after Day selection") {
            find(windowElement, id: "day-night-choice-night")
        }
        try await choose(fourthTitle, menu: updatedNight,
                         expectedSelection: missingEntry ? "Wallpaper Missing" : fixture.nightID,
                         fixtureTitles: [fixture.thirdID, fourthTitle])
        _ = try await wait("saved Night choice") {
            fixture.model.nightWallpaperID == fourthID ? true : nil
        }
        XCTAssertEqual(try AppPreferences.dayNightDraft(defaults: fixture.defaults),
                       .init(dayAssetID: fixture.thirdID, nightAssetID: fourthID))
        XCTAssertTrue(fixture.model.dayNightMediaRecoveryMessages.isEmpty)
        _ = try await wait("Apply state after replacements") { () -> Bool? in
            guard let updatedApply = find(windowElement, id: "day-night-apply"),
                  attribute(updatedApply, kAXEnabledAttribute) as? Bool == !missingEntry else { return nil }
            return true
        }
        XCTAssertEqual(try Data(contentsOf: fixture.paths.manifest), manifestBefore)
        XCTAssertTrue(fixture.service.typedRequests.isEmpty)
        XCTAssertTrue(fixture.service.legacyRequests.isEmpty)
    }

    private func choose(_ title: String, menu: AXUIElement, expectedSelection: String,
                        fixtureTitles: Set<String>) async throws {
        let observer = PickerSmokeMenuObserver(choice: title, fixtureTitles: fixtureTitles)
        NotificationCenter.default.addObserver(observer, selector: #selector(PickerSmokeMenuObserver.menuDidBegin(_:)),
                                               name: NSMenu.didBeginTrackingNotification, object: nil)
        defer { NotificationCenter.default.removeObserver(observer) }
        try press(menu)
        _ = try await wait("tracked native menu item \(title)") {
            observer.chose || observer.unexpectedMenu ? true : nil
        }
        guard !observer.unexpectedMenu else { throw PickerSmokeError(message: "Unexpected picker menu contents.") }
        XCTAssertEqual(observer.selectedTitle, expectedSelection)
    }

    private func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }

    private func find(_ element: AXUIElement, id: String, depth: Int = 0) -> AXUIElement? {
        guard depth < 20 else { return nil }
        if attribute(element, kAXIdentifierAttribute) as? String == id { return element }
        let children = attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
        return children.lazy.compactMap { self.find($0, id: id, depth: depth + 1) }.first
    }

    private func press(_ element: AXUIElement) throws {
        let result = AXUIElementPerformAction(element, kAXPressAction as CFString)
        guard result == .success else {
            throw PickerSmokeError(message: "AXPress failed with \(result).")
        }
    }

    private func wait<Value>(_ description: String, until condition: () -> Value?) async throws -> Value {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(4)
        while clock.now < deadline {
            if let value = condition() { return value }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw PickerSmokeError(message: "Timed out waiting for \(description).")
    }
}

private struct PickerSmokeView: View {
    let defaults: UserDefaults
    @State private var isExpanded = false

    var body: some View {
        DayNightWallpaperSection(isExpanded: $isExpanded, expansionDefaults: defaults)
            .frame(width: 850, height: 450)
    }
}

private final class PickerSmokePreferences: UserDefaults {
    private var values: [String: Any] = [:]
    override func object(forKey key: String) -> Any? { values[key] }
    override func set(_ value: Any?, forKey key: String) { values[key] = value }
    override func removeObject(forKey key: String) { values.removeValue(forKey: key) }
    override func synchronize() -> Bool { true }
}

private struct PickerSmokeError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

@MainActor
private final class PickerSmokeMenuObserver: NSObject {
    let choice: String
    let fixtureTitles: Set<String>
    private(set) var chose = false
    private(set) var unexpectedMenu = false
    private(set) var selectedTitle: String?

    init(choice: String, fixtureTitles: Set<String>) {
        self.choice = choice
        self.fixtureTitles = fixtureTitles
    }

    @objc func menuDidBegin(_ notification: Notification) {
        guard let menu = notification.object as? NSMenu else { return }
        let timer = Timer(timeInterval: 0.01, target: self, selector: #selector(selectItem(_:)),
                          userInfo: menu, repeats: false)
        RunLoop.main.add(timer, forMode: .eventTracking)
        RunLoop.main.add(timer, forMode: .common)
    }

    @objc private func selectItem(_ timer: Timer) {
        guard let menu = timer.userInfo as? NSMenu else { return }
        defer { menu.cancelTracking() }
        guard !fixtureTitles.isDisjoint(with: menu.items.map(\.title)) else {
            unexpectedMenu = true
            return
        }
        selectedTitle = menu.items.first(where: { $0.state == .on })?.title
        guard let index = menu.items.firstIndex(where: { $0.title == choice && $0.isEnabled }) else { return }
        menu.performActionForItem(at: index)
        chose = true
    }
}
